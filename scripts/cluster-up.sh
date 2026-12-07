#!/usr/bin/env bash
# Create the kind cluster (if missing) and install Traefik. Safe to re-run.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

: "${TRAEFIK_CHART_VERSION:?set by the Makefile}"
HOST_PORT="${HOST_PORT:-8080}"
[[ "$HOST_PORT" =~ ^[0-9]+$ ]] && [ "$HOST_PORT" -ge 1024 ] && [ "$HOST_PORT" -le 65535 ] \
  || die "HOST_PORT must be a number between 1024 and 65535 (got '$HOST_PORT')"

require_tool docker
require_tool kind
require_tool kubectl
require_tool helm
docker info >/dev/null 2>&1 || die "Docker daemon is not reachable. Start Docker Desktop."

if cluster_exists; then
  log "kind cluster '$CLUSTER_NAME' already exists"
else
  log "Creating kind cluster '$CLUSTER_NAME' (1 control-plane + 2 workers)"
  # HOST_PORT (default 8080) is the laptop port mapped to Traefik. If it differs
  # from the committed config, render a copy with the new port into .build/.
  config="$ROOT/k8s/cluster/kind-config.yaml"
  if [ "$HOST_PORT" != "8080" ]; then
    mkdir -p "$ROOT/.build"
    sed "s/hostPort: 8080/hostPort: $HOST_PORT/" "$config" > "$ROOT/.build/kind-config.yaml"
    config="$ROOT/.build/kind-config.yaml"
    log "Mapping Traefik to 127.0.0.1:$HOST_PORT"
  fi
  kind create cluster --config "$config" --wait 120s
fi

log "Waiting for all nodes to be Ready"
k wait --for=condition=Ready nodes --all --timeout=180s

log "Installing Traefik chart $TRAEFIK_CHART_VERSION"
helm repo add traefik https://traefik.github.io/charts --force-update >/dev/null
helm repo update traefik >/dev/null
hm upgrade --install traefik traefik/traefik \
  --version "$TRAEFIK_CHART_VERSION" \
  --namespace traefik --create-namespace \
  --values "$ROOT/helm-values/traefik.yaml" \
  --wait --timeout 5m

log "Cluster ready:"
k get nodes -o wide
k -n traefik get pods,svc
