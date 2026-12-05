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
# Docker being installed isn't enough: the daemon must be reachable.
if command -v docker >/dev/null 2>&1; then
  if [ "$PLATFORM" = "wsl" ] && [[ "$(command -v docker)" == /mnt/c/* ]]; then
    echo "  ${YELLOW}WARN${RESET}     docker resolves to the Windows binary ($(command -v docker))."
    echo "           Enable Docker Desktop > Settings > Resources > WSL integration for this distro."
  fi
  if info=$(docker info --format '{{.NCPU}} {{.MemTotal}}' 2>/dev/null); then
    read -r ncpu mem <<<"$info"
    mem_gb=$(awk -v m="$mem" 'BEGIN { printf "%.1f", m / 1024 / 1024 / 1024 }')
    printf "  ${GREEN}OK${RESET}       docker daemon reachable: %s CPUs, %s GiB\n" "$ncpu" "$mem_gb"
    if [ "$ncpu" -lt 4 ] || awk -v m="$mem_gb" 'BEGIN { exit !(m < 7.5) }'; then
      echo "  ${YELLOW}WARN${RESET}     Surge targets >= 4 CPUs / 8 GiB for Docker. Raise it in Docker Desktop settings (or .wslconfig)."
    fi
  else
    echo "  ${RED}FAIL${RESET}     docker is installed but the daemon is not reachable. Start Docker Desktop / dockerd."
    missing=$((missing + 1))
  fi
fi

echo
if [ "$missing" -eq 0 ]; then
  echo "${GREEN}All prerequisites satisfied.${RESET}"
  exit 0
fi
echo "${RED}$missing problem(s) found.${RESET} Phase 1 (local dev) only needs docker + make; the rest is needed from Phase 2 on."
exit 1
