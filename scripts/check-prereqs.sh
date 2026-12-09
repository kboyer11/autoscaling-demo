#!/usr/bin/env bash
# Report the status of every tool Surge needs, with install hints for anything missing.
# Exit code: 0 if everything required is present, 1 otherwise.
set -uo pipefail

if [ -t 1 ]; then
  GREEN=$'\e[32m'; RED=$'\e[31m'; YELLOW=$'\e[33m'; BOLD=$'\e[1m'; RESET=$'\e[0m'
else
  GREEN=""; RED=""; YELLOW=""; BOLD=""; RESET=""
fi

# Detect platform so the install hints are actually copy-pasteable.
PLATFORM="linux"
case "$(uname -s)" in
  Darwin) PLATFORM="macos" ;;
  Linux) grep -qi microsoft /proc/version 2>/dev/null && PLATFORM="wsl" ;;
  MINGW*|MSYS*|CYGWIN*) PLATFORM="gitbash" ;;
esac

hint() {
  local tool="$1"
  if [ "$PLATFORM" = "macos" ]; then
    case "$tool" in
      docker) echo "Install Docker Desktop or OrbStack: https://docs.docker.com/desktop/setup/install/mac-install/" ;;
      python3) echo "brew install python@3.12" ;;
      *) echo "brew install $tool" ;;
    esac
    return
  fi
  if [ "$PLATFORM" = "gitbash" ]; then
    case "$tool" in
      docker)  echo "winget install Docker.DockerDesktop" ;;
      kind)    echo "winget install Kubernetes.kind" ;;
      kubectl) echo "winget install Kubernetes.kubectl" ;;
      helm)    echo "winget install Helm.Helm" ;;
      k6)      echo "winget install GrafanaLabs.k6" ;;
      make)    echo "winget install ezwinports.make  (recommended instead: run this repo from WSL2)" ;;
      python3) echo "winget install Python.Python.3.12" ;;
      *)       echo "winget install $tool" ;;
    esac
    return
  fi
  # Linux / WSL: official install docs (no distro package is reliably current).
  case "$tool" in
    docker)
      if [ "$PLATFORM" = "wsl" ]; then
        echo "Install Docker Desktop on Windows, then enable it for this distro: Settings > Resources > WSL integration"
      else
        echo "https://docs.docker.com/engine/install/"
      fi ;;
    kind)    echo "https://kind.sigs.k8s.io/docs/user/quick-start/#installing-from-release-binaries" ;;
    kubectl) echo "https://kubernetes.io/docs/tasks/tools/install-kubectl-linux/" ;;
    helm)    echo "https://helm.sh/docs/intro/install/ (use the release binary or your package manager)" ;;
    k6)      echo "https://grafana.com/docs/k6/latest/set-up/install-k6/" ;;
    make)    echo "sudo apt-get install -y make" ;;
    python3) echo "sudo apt-get install -y python3" ;;
    git)     echo "sudo apt-get install -y git" ;;
    curl)    echo "sudo apt-get install -y curl" ;;
  esac
}

version_of() {
  case "$1" in
    docker)  docker version --format '{{.Client.Version}}' 2>/dev/null ;;
    kind)    kind version 2>/dev/null ;;
    kubectl) kubectl version --client 2>/dev/null | head -1 ;;
    helm)    helm version --short 2>/dev/null ;;
    k6)      k6 version 2>/dev/null | head -1 ;;
    make)    make --version 2>/dev/null | head -1 ;;
    python3) python3 --version 2>/dev/null ;;
    git)     git --version 2>/dev/null ;;
    curl)    curl --version 2>/dev/null | head -1 | cut -d' ' -f1-2 ;;
  esac
}

missing=0
echo "${BOLD}Surge prerequisite check${RESET} (platform: $PLATFORM)"
echo
for tool in docker kind kubectl helm k6 make python3 git curl; do
  if command -v "$tool" >/dev/null 2>&1; then
    if ver="$(version_of "$tool" 2>/dev/null)" && [ -n "$ver" ]; then
      printf "  ${GREEN}OK${RESET}       %-8s %s\n" "$tool" "$ver"
    else
      # On PATH but not runnable, e.g. Docker Desktop's stub in a WSL distro without integration.
      printf "  ${RED}BROKEN${RESET}   %-8s found at %s but does not run -> %s\n" "$tool" "$(command -v "$tool")" "$(hint "$tool")"
      missing=$((missing + 1))
    fi
  else
    printf "  ${RED}MISSING${RESET}  %-8s -> %s\n" "$tool" "$(hint "$tool")"
    missing=$((missing + 1))
  fi
done

echo
echo "${BOLD}Environment${RESET}"
echo
ok()   { printf "  ${GREEN}OK${RESET}       %s\n" "$*"; }
warn() { printf "  ${YELLOW}WARN${RESET}     %s\n" "$*"; }
fail() { printf "  ${RED}FAIL${RESET}     %s\n" "$*"; missing=$((missing + 1)); }
more() { printf "           %s\n" "$*"; }

# Docker being installed isn't enough: the daemon must be reachable, and on cgroup v2.
if command -v docker >/dev/null 2>&1; then
  if [ "$PLATFORM" = "wsl" ] && [[ "$(command -v docker)" == /mnt/c/* ]]; then
    warn "docker resolves to the Windows binary ($(command -v docker))."
    more "Enable Docker Desktop > Settings > Resources > WSL integration for this distro."
  fi
  if info=$(docker info --format '{{.NCPU}} {{.MemTotal}} {{.CgroupVersion}} {{.Architecture}}' 2>/dev/null); then
    read -r ncpu mem cgroup arch <<<"$info"
    mem_gb=$(awk -v m="$mem" 'BEGIN { printf "%.1f", m / 1024 / 1024 / 1024 }')
    ok "docker daemon reachable: $ncpu CPUs, $mem_gb GiB"
    if [ "$ncpu" -lt 4 ] || awk -v m="$mem_gb" 'BEGIN { exit !(m < 7.5) }'; then
      warn "Surge targets >= 4 CPUs / 8 GiB for Docker. The cluster idles at ~1.5 GiB, but"
      more "monitoring + load tests need the full budget. Raise it in Docker Desktop settings (or .wslconfig)."
    fi

    # Kubernetes 1.35+ refuses to start its kubelet on cgroup v1.
    if [ "$cgroup" = "2" ]; then
      ok "cgroup v2 (required by Kubernetes 1.35+)"
    else
      fail "Docker is running on cgroup v${cgroup}. Kubernetes 1.35+ requires cgroup v2; the cluster will not start."
      case "$PLATFORM" in
        wsl|gitbash)
          more "Windows: run 'wsl --update', add to %USERPROFILE%\\.wslconfig:"
          more "  [wsl2]"
          more "  kernelCommandLine = cgroup_no_v1=all"
          more "then 'wsl --shutdown' and restart Docker Desktop." ;;
        macos) more "macOS: update Docker Desktop (current versions use cgroup v2)." ;;
        *)     more "Linux: use a distro that boots with cgroup v2 (Ubuntu 22.04+, Debian 11+, Fedora 31+)"
               more "or add systemd.unified_cgroup_hierarchy=1 to the kernel command line." ;;
      esac
    fi

    case "$arch" in
      x86_64|amd64)  ok "architecture: $arch" ;;
      aarch64|arm64) warn "architecture: $arch. All images are multi-arch, so this should work, but it is untested." ;;
      *)             warn "architecture: $arch is untested." ;;
    esac
  else
    fail "docker is installed but the daemon is not reachable. Start Docker Desktop / dockerd."
  fi
fi

# Ports. All are configurable: make up HOST_PORT=9080 / make dev API_PORT=9000 /
# make grafana GRAFANA_PORT=3001 / make exp1 PROM_PORT=9091.
HOST_PORT="${HOST_PORT:-8080}"
API_PORT="${API_PORT:-8000}"
GRAFANA_PORT="${GRAFANA_PORT:-3000}"
PROM_PORT="${PROM_PORT:-9090}"
# Try to connect, but give up after ~2s: on some Windows setups a connection to
# an unused port hangs instead of being refused. No answer counts as free.
# (A background job instead of `timeout`, which macOS doesn't ship.)
port_in_use() {
  local pid
  (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null &
  pid=$!
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    if ! kill -0 "$pid" 2>/dev/null; then
      wait "$pid"
      return
    fi
    sleep 0.2
  done
  kill "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  return 1
}
check_port() {
  local port="$1" purpose="$2" var="$3" ours="$4" owner
  if ! port_in_use "$port"; then
    ok "port $port is free ($purpose)"
    return
  fi
  owner="$(docker ps --filter "publish=$port" --format '{{.Names}}' 2>/dev/null | head -n 1)"
  # shellcheck disable=SC2053  # $ours is a glob pattern on purpose (e.g. "*-api-*")
  if [ -n "$owner" ] && [[ "$owner" == $ours ]]; then
    ok "port $port is in use by this project's $owner ($purpose)"
  else
    warn "port $port is already in use${owner:+ by container $owner} ($purpose)."
    more "Free it, or pick another port: $var=<port> (e.g. make ... $var=$((port + 1000)))."
  fi
}
check_port "$HOST_PORT" "kind cluster via Traefik" HOST_PORT "surge-control-plane"
check_port "$API_PORT" "docker compose dev API" API_PORT "*-api-*"
# Grafana is a kubectl port-forward, not a container, so no owner pattern matches.
check_port "$GRAFANA_PORT" "Grafana via make grafana" GRAFANA_PORT "-"
check_port "$PROM_PORT" "Prometheus during experiments" PROM_PORT "-"

# Native Linux only: multi-node kind clusters exhaust the default inotify limits
# ("too many open files"). Docker Desktop (macOS/Windows) runs its own VM, so skip there.
if [ "$PLATFORM" = "linux" ] && [ -r /proc/sys/fs/inotify/max_user_watches ]; then
  watches=$(cat /proc/sys/fs/inotify/max_user_watches)
  instances=$(cat /proc/sys/fs/inotify/max_user_instances)
  if [ "$watches" -ge 524288 ] && [ "$instances" -ge 512 ]; then
    ok "inotify limits: $watches watches, $instances instances"
  else
    warn "inotify limits are low ($watches watches, $instances instances); kind may fail with 'too many open files'."
    more "sudo sysctl fs.inotify.max_user_watches=524288 fs.inotify.max_user_instances=512"
  fi
fi

echo
if [ "$missing" -eq 0 ]; then
  echo "${GREEN}All prerequisites satisfied.${RESET}"
  exit 0
fi
echo "${RED}$missing problem(s) found.${RESET} Phase 1 (local dev) only needs docker + make; the rest is needed from Phase 2 on."
exit 1
