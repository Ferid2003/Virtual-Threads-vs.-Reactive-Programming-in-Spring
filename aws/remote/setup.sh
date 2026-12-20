#!/usr/bin/env bash
# One-time setup of a fresh Ubuntu 24.04 EC2 host. Run by aws/bench.ps1 over SSH as the default user.
#   setup.sh sut    the app host: Docker, then builds the app images for every JDK in ~/matrix.env
#   setup.sh load   Postgres + stub + k6 host: Docker, k6, jq, builds the stub image, pulls Postgres
# The JDKs (21/25/27) come as eclipse-temurin Docker images, so nothing Java is installed on the host itself.
set -euo pipefail
role=${1:?usage: setup.sh sut|load}
cd "$HOME/bench"
# shellcheck disable=SC1091
source "$HOME/matrix.env"
apt() { sudo DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 -qq "$@" >/dev/null; }

cloud-init status --wait >/dev/null 2>&1 || true
# No background package updates while measuring.
sudo systemctl disable --now unattended-upgrades.service apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 || true

apt update
apt install -y jq curl ca-certificates gnupg git time python3-venv
command -v docker >/dev/null || curl -fsSL https://get.docker.com | sudo sh >/dev/null
sudo usermod -aG docker "$USER"

# Many short-lived connections at a few thousand req/s.
sudo tee /etc/sysctl.d/90-bench.conf >/dev/null <<'SYS'
net.core.somaxconn = 4096
net.ipv4.tcp_max_syn_backlog = 4096
net.ipv4.ip_local_port_range = 1024 65000
net.ipv4.tcp_tw_reuse = 1
SYS
sudo sysctl -q --system
echo "$USER soft nofile 1048576
$USER hard nofile 1048576" | sudo tee /etc/security/limits.d/90-bench.conf >/dev/null

git config --global --add safe.directory "$HOME/bench"
git config core.fileMode false # the repo was packed on Windows, which has no exec bits
chmod +x load/*.sh aws/remote/*.sh

export HOST_UID=$(id -u) HOST_GID=$(id -g)
# sudo -H: Docker's per-user state (~/.docker/buildx) must not end up owned by root, or the later builds
# that load/run.sh runs as this user fail with "permission denied" on its lock file.
dc() { sudo -H --preserve-env=JDK,HOST_UID,HOST_GID docker compose -f docker/docker-compose.yml "$@"; }
if [[ $role == sut ]]; then
  for j in $JDKS; do JDK=$j dc build -q mvc-platform webflux; done
else
  if ! command -v k6 >/dev/null; then
    # Grafana's apt repo; if that fails, the latest release binary from GitHub.
    if curl -fsSL https://dl.k6.io/key.gpg | sudo gpg --batch --yes --dearmor -o /usr/share/keyrings/k6-archive-keyring.gpg; then
      echo "deb [signed-by=/usr/share/keyrings/k6-archive-keyring.gpg] https://dl.k6.io/deb stable main" \
        | sudo tee /etc/apt/sources.list.d/k6.list >/dev/null
      apt update && apt install -y k6 || true
    fi
    if ! command -v k6 >/dev/null; then
      tag=$(curl -fsSL https://api.github.com/repos/grafana/k6/releases/latest | jq -r .tag_name)
      curl -fsSL "https://github.com/grafana/k6/releases/download/$tag/k6-$tag-linux-amd64.tar.gz" \
        | sudo tar -xz -C /usr/local/bin --strip-components=1 "k6-$tag-linux-amd64/k6"
    fi
  fi
  dc build -q stub-service
  dc pull -q postgres
fi
[[ -d $HOME/.docker ]] && sudo chown -R "$(id -u):$(id -g)" "$HOME/.docker" # belt and braces
echo "setup $role done: $(docker --version 2>/dev/null || sudo docker --version), $(command -v k6 >/dev/null && k6 version | head -1)"
