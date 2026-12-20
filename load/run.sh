#!/usr/bin/env bash
# Benchmark matrix: workload x variant x JDK x CPU limit x rate, REPS repetitions each.
# Results: results/<workload>_<variant>_jdk<J>_cpu<C>_r<RATE>/run<N>/
#
# Every knob is an env var (defaults below), e.g.
#   WORKLOADS=w2 JDKS=25 CPUS=2 RATES="500 1000" REPS=3 load/run.sh
#   DRY_RUN=1 load/run.sh           # print the plan and estimated duration only
#
# Two-host mode (used by aws/bench.ps1): Postgres, the stub and k6 run here; the app under test runs on another
# Docker host, reached over SSH. Set SUT_DOCKER_HOST=ssh://user@host, SUT_ADDR (address k6 uses for the app)
# and ENV_ADDR (address the app uses for Postgres and the stub on this host). The repo must sit at the same
# path on both hosts, since each run's folder is bind-mounted on the app host and copied back afterwards.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)

: "${WORKLOADS:=w1 w2 w3}"
: "${VARIANTS:=mvc-platform mvc-virtual webflux}"
: "${JDKS:=21 25 27}"
: "${CPUS:=1 2 4}"
: "${RATES:=500 1000 2000}"
# Per-workload / per-CPU rate ladders override RATES, most specific first: RATES_W1_CPU2, then RATES_W1.
# Each curve can then be sampled around its own saturation point (W2 saturates far above W1).
: "${REPS:=5}"
: "${REP_LIST:=}"       # explicit repetition numbers, e.g. "1 3 5" (splits one matrix across several host pairs)
: "${WARMUP:=60}"       # seconds, same workload and rate as the measured window, results discarded
: "${DURATION:=120}"    # seconds, measured window
: "${COOLDOWN:=10}"     # seconds idle between runs
: "${SHUFFLE:=1}"       # 1 = shuffle config order within each repetition (seeded by repetition number)
: "${K6_RAW:=0}"        # 1 = also write per-request k6 JSON (k6.json.gz); large, and costs load-generator CPU
: "${K6_CPUSET:=}"      # e.g. 10-15: pin k6 with taskset (see README, VPS)
: "${RESULTS:=$ROOT/results}"
: "${DRY_RUN:=0}"
: "${SUT_DOCKER_HOST:=}" # two-host mode, see the header
: "${SUT_ADDR:=}"
: "${ENV_ADDR:=}"

declare -A PORT=([mvc-platform]=8081 [mvc-virtual]=8082 [webflux]=8083)
export HOST_UID=$(id -u) HOST_GID=$(id -g)
compose_files=(-f "$ROOT/docker/docker-compose.yml")
if [[ -n $SUT_DOCKER_HOST ]]; then
  [[ -n $SUT_ADDR && -n $ENV_ADDR ]] || { echo "SUT_DOCKER_HOST needs SUT_ADDR and ENV_ADDR" >&2; exit 1; }
  compose_files+=(-f "$ROOT/docker/docker-compose.split.yml") # publishes Postgres for the remote app
  export DB_HOST=$ENV_ADDR STUB_URL=http://$ENV_ADDR:8090
  sut_ssh() { ssh -o BatchMode=yes "${SUT_DOCKER_HOST#ssh://}" "$@"; }
  app_docker() { DOCKER_HOST=$SUT_DOCKER_HOST docker "$@"; }
  app_addr=$SUT_ADDR
else
  app_docker() { docker "$@"; }
  app_addr=localhost
fi
compose() { docker compose "${compose_files[@]}" "$@"; }           # Postgres and the stub (this host)
compose_app() { app_docker compose "${compose_files[@]}" "$@"; }   # the variant under test
wait_http() { for _ in $(seq 120); do curl -sf -o /dev/null "$1" && return 0; sleep 1; done; return 1; }
k6cmd=(k6); [[ -n $K6_CPUSET ]] && k6cmd=(taskset -c "$K6_CPUSET" k6)
rates_for() { # workload cpus -> the rate ladder for that curve
  local a="RATES_${1^^}_CPU$2" b="RATES_${1^^}"
  echo "${!a:-${!b:-$RATES}}"
}

configs=()
for w in $WORKLOADS; do for v in $VARIANTS; do for j in $JDKS; do for c in $CPUS; do for r in $(rates_for "$w" "$c"); do
  [[ -n ${PORT[$v]:-} && -f $ROOT/load/$w.js ]] || { echo "unknown variant/workload: $v/$w" >&2; exit 1; }
  configs+=("$w $v $j $c $r")
done; done; done; done; done
[[ -n $REP_LIST ]] || REP_LIST=$(seq 1 "$REPS")
read -ra reps <<< "$REP_LIST"
total=$(( ${#configs[@]} * ${#reps[@]} ))
est=$(( total * (WARMUP + DURATION + COOLDOWN + 25) ))
echo "plan: ${#configs[@]} configs x ${#reps[@]} reps (${reps[*]}) = $total runs, ~$(( est / 3600 )) h $(( est % 3600 / 60 )) min"
echo "est_seconds=$est"
(( DRY_RUN )) && { printf '  %s\n' "${configs[@]}"; exit 0; }

# --- Images and the shared environment (Postgres + stub stay up for the whole matrix). ---
compose build -q stub-service
for j in $JDKS; do JDK=$j compose_app build -q mvc-platform webflux; done
compose_app rm -sf mvc-platform mvc-virtual webflux >/dev/null 2>&1 # only the variant under test may run
compose up -d --wait postgres stub-service
wait_http http://localhost:8090/actuator/health
# Load the whole table and index into shared_buffers so the first config doesn't pay for a cold cache.
compose exec -T postgres psql -qU bench -c "CREATE EXTENSION IF NOT EXISTS pg_prewarm" \
  -c "SELECT pg_prewarm('orders'), pg_prewarm('orders_pkey')" >/dev/null

# Kernel and core count of the host the app runs on, stored in each run's config.json.
if [[ -n $SUT_DOCKER_HOST ]]; then app_host=$(sut_ssh uname -srm) app_cpus=$(sut_ssh nproc)
else app_host=$(uname -srm) app_cpus=$(nproc); fi

current=""
trap '[[ -n $current ]] && compose_app rm -sf "$current" >/dev/null 2>&1' EXIT

# Raw cgroup v2 counters for app, stub and DB: CPU time, CPU-quota throttling, memory.
snapshot() { # $1 = before|after
  curl -s "$url/actuator/prometheus" > "$dir/prometheus-$1.txt"
  { echo "meta epoch $(date +%s.%N)"
    for s in app:"$v" stub:stub-service db:postgres; do
      if [[ ${s%%:*} == app ]]; then cid=$(compose_app ps -q "$v") dk=app_docker
      else cid=$(compose ps -q "${s#*:}") dk=docker; fi
      $dk exec "$cid" sh -c 'cat /sys/fs/cgroup/cpu.stat
        echo memory_current $(cat /sys/fs/cgroup/memory.current)
        echo memory_peak $(cat /sys/fs/cgroup/memory.peak 2>/dev/null || echo NA)' | sed "s/^/${s%%:*} /"
    done; } > "$dir/cgroup-$1.txt"
}

# Two-host mode: the app writes JFR and gc.log into the same path on its own host; bring them here.
fetch_app_files() {
  [[ -n $SUT_DOCKER_HOST ]] || return 0
  sut_ssh "tar -C '$dir' -cf - . && rm -rf '$dir'" | tar -C "$dir" -xf - \
    || echo "  warning: could not copy JFR/gc.log back from the app host" >&2
}

run_one() { # workload variant jdk cpus rate rep
  local w=$1 j=$3 c=$4 r=$5 rep=$6; v=$2
  local cfg="${w}_${v}_jdk${j}_cpu${c}_r${r}"
  dir="$RESULTS/$cfg/run$rep" url="http://$app_addr:${PORT[$v]}"
  [[ -f $dir/k6-summary.json ]] && { echo "skip $cfg/run$rep (done)"; return; }
  echo "$(date +%T) [$n/$total] $cfg/run$rep"
  rm -rf "$dir"; mkdir -p "$dir"
  [[ -n $SUT_DOCKER_HOST ]] && sut_ssh "rm -rf '$dir' && mkdir -p '$dir'"
  export JDK=$j APP_CPUS=$c RUN_DIR=$dir

  jq -n --arg workload "$w" --arg variant "$v" --argjson jdk "$j" --argjson cpus "$c" --argjson rate "$r" \
    --argjson rep "$rep" --argjson warmup "$WARMUP" --argjson duration "$DURATION" \
    --arg image "$(app_docker image inspect -f '{{.Id}}' "bench/${v%%-*}-service:jdk$j")" \
    --arg commit "$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null)$(git -C "$ROOT" diff --quiet 2>/dev/null || echo -dirty)" \
    --arg host "$app_host" --argjson host_cpus "$app_cpus" --arg load_host "$(uname -srm) ($(nproc) cpus)" \
    --arg started "$(date -Is)" '$ARGS.named' > "$dir/config.json"
  compose_app config "$v" > "$dir/compose-effective.yml" # exact limits, JVM flags, env of this run

  current=$v
  compose_app up -d --no-deps --force-recreate "$v" >/dev/null 2>&1
  if ! wait_http "$url/actuator/health"; then
    echo "  app did not become healthy, skipping"; compose_app logs --no-color "$v" > "$dir/app.log"
    touch "$dir/FAILED"; compose_app rm -sf "$v" >/dev/null 2>&1; fetch_app_files; current=""; return
  fi
  # GC/heap settings as resolved inside this container (same cgroup limits); gc.log has the runtime view.
  compose_app exec -T -e JDK_JAVA_OPTIONS= "$v" java -XX:+PrintFlagsFinal -version > "$dir/jvm-flags.txt" 2>&1

  local k6env=(-e "BASE_URL=$url" -e "RATE=$r")
  "${k6cmd[@]}" run -q "${k6env[@]}" -e "DURATION=${WARMUP}s" --summary-export "$dir/k6-warmup-summary.json" \
    "$ROOT/load/$w.js" > "$dir/k6-warmup.log" 2>&1 || true
  snapshot before
  local raw=(); (( K6_RAW )) && raw=(--out "json=$dir/k6.json.gz")
  local rc=0
  # k6's own CPU time (user sys elapsed, seconds), to show the load generator was not the bottleneck.
  local timed=(); [[ -x /usr/bin/time ]] && timed=(/usr/bin/time -f '%U %S %e' -o "$dir/k6-cpu.txt")
  "${timed[@]}" "${k6cmd[@]}" run "${k6env[@]}" -e "DURATION=${DURATION}s" --summary-export "$dir/k6-summary.tmp" "${raw[@]}" \
    "$ROOT/load/$w.js" > "$dir/k6.log" 2>&1 || rc=$?
  snapshot after
  echo "$rc" > "$dir/k6-exit-code"

  compose_app stop -t 60 "$v" >/dev/null 2>&1 # graceful: the JVM dumps recording.jfr on exit
  compose_app logs --no-color "$v" > "$dir/app.log"
  compose_app rm -f "$v" >/dev/null 2>&1; current=""
  fetch_app_files
  mv "$dir/k6-summary.tmp" "$dir/k6-summary.json" # marks the run complete
  sleep "$COOLDOWN"
}

n=0
for rep in "${reps[@]}"; do
  if (( SHUFFLE )); then mapfile -t order < <(printf '%s\n' "${configs[@]}" | shuf --random-source=<(yes "$rep"))
  else order=("${configs[@]}"); fi
  for cfg in "${order[@]}"; do n=$((n + 1)); run_one $cfg "$rep"; done
done
echo "done: $RESULTS"
