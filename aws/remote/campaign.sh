#!/usr/bin/env bash
# Runs the benchmark matrix on the load host of one AWS pair. Called by aws/bench.ps1 over SSH.
#   campaign.sh plan                 print the matrix plan (DRY_RUN) for ~/matrix.env
#   campaign.sh start <sut-ip>       configure, then launch the matrix in the background and return
#   campaign.sh status               one line: state, finished runs / total, last log line
# When the matrix ends (success or not), the app host is shut down (which terminates it) and this host
# shuts itself down GRACE_MIN minutes later (which stops it; its disk keeps the results until
# bench.ps1 fetch/cleanup terminates it).
set -euo pipefail
B=$HOME/bench STATUS=$HOME/campaign.status LOG=$HOME/campaign.log
# shellcheck disable=SC1091
source "$HOME/matrix.env"
: "${GRACE_MIN:=60}"

# Pin Postgres, the stub and k6 to separate cores (SMT siblings stay together): half the cores for
# Postgres, the rest split between the stub and k6. On a 4-vCPU host: DB 2 vCPUs, stub 1, k6 1.
cpusets() {
  local -a cores=() rest=(); local c ncores half db=""
  mapfile -t cores < <(lscpu -p=CORE | grep -v '^#' | sort -un)
  ncores=${#cores[@]}; half=$(( ncores > 1 ? ncores / 2 : 1 ))
  for c in "${cores[@]:0:half}"; do db+="$(lscpu -p=CPU,CORE | grep -v '^#' | awk -F, -v c="$c" '$2==c{printf "%s,",$1}')"; done
  for c in "${cores[@]:half}"; do mapfile -t -O "${#rest[@]}" rest < <(lscpu -p=CPU,CORE | grep -v '^#' | awk -F, -v c="$c" '$2==c{print $1}'); done
  (( ${#rest[@]} >= 2 )) || { echo "need at least 4 vCPUs on the load host" >&2; exit 1; }
  local ns=$(( ${#rest[@]} / 2 ))
  DB_CPUSET=${db%,} STUB_CPUSET=$(IFS=,; echo "${rest[*]:0:ns}") K6_CPUSET=$(IFS=,; echo "${rest[*]:ns}")
  DB_CPUS=$(tr ',' '\n' <<<"$DB_CPUSET" | wc -l) STUB_CPUS=$ns
  export DB_CPUSET STUB_CPUSET K6_CPUSET DB_CPUS STUB_CPUS
}

case ${1:-} in
plan)
  DRY_RUN=1 bash "$B/load/run.sh" | grep -E '^(plan|est_seconds)'
  ;;
start)
  sut_ip=${2:?usage: campaign.sh start <sut-private-ip>}
  [[ $(cat "$STATUS" 2>/dev/null) == running* ]] && { echo "already running"; exit 0; }
  mkdir -p ~/.ssh && chmod 700 ~/.ssh
  cat > ~/.ssh/config <<CFG
Host sut
  HostName $sut_ip
  User $USER
  IdentityFile ~/.ssh/bench_key
  StrictHostKeyChecking accept-new
  ServerAliveInterval 30
  ControlMaster auto
  ControlPath ~/.ssh/cm-%r@%h:%p
  ControlPersist 10m
CFG
  chmod 600 ~/.ssh/config ~/.ssh/bench_key
  ssh -o BatchMode=yes sut true
  DOCKER_HOST=ssh://sut docker info >/dev/null # remote Docker works (needs the docker group on the app host)
  cpusets
  my_ip=$(hostname -I | awk '{print $1}')
  { echo "export SUT_DOCKER_HOST=ssh://sut SUT_ADDR=$sut_ip ENV_ADDR=$my_ip"
    echo "export DB_CPUSET=$DB_CPUSET STUB_CPUSET=$STUB_CPUSET K6_CPUSET=$K6_CPUSET DB_CPUS=$DB_CPUS STUB_CPUS=$STUB_CPUS"
  } > "$HOME/hosts.env"
  # Record both machines next to the results.
  mkdir -p "$B/results/_aws"
  { echo "# load host $(hostname)"; cat "$HOME/hosts.env"; uname -a; lscpu
    echo; echo "# app host"; ssh sut 'uname -a; lscpu'; } > "$B/results/_aws/hosts-$(hostname).txt"
  echo "running" > "$STATUS"
  nohup setsid bash "$0" _run > "$LOG" 2>&1 < /dev/null &
  echo "started; DB_CPUSET=$DB_CPUSET STUB_CPUSET=$STUB_CPUSET K6_CPUSET=$K6_CPUSET"
  ;;
_run)
  # shellcheck disable=SC1091
  source "$HOME/hosts.env"
  ulimit -n 1048576 2>/dev/null || ulimit -n 65535 || true
  rc=0; bash "$B/load/run.sh" || rc=$?
  echo "done $rc $(date -Is)" > "$STATUS"
  echo "matrix finished with exit code $rc; shutting down the app host, this host in $GRACE_MIN min"
  ssh -o BatchMode=yes sut 'sudo shutdown -h now' || true
  sudo shutdown -h "+$GRACE_MIN"
  ;;
status)
  st=$(cat "$STATUS" 2>/dev/null || echo "not-started")
  done_runs=$(find "$B/results" -name k6-summary.json 2>/dev/null | wc -l)
  total=$(grep -m1 -oP '= \K[0-9]+(?= runs)' "$LOG" 2>/dev/null || echo "?")
  failed=$(find "$B/results" -name FAILED 2>/dev/null | wc -l)
  echo "$st | runs $done_runs/$total | failed $failed | $(grep -v '^ ' "$LOG" 2>/dev/null | tail -1)"
  ;;
*) echo "usage: campaign.sh plan|start <sut-ip>|status" >&2; exit 2 ;;
esac
