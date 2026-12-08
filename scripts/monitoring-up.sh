#!/usr/bin/env bash
# Install metrics-server, kube-prometheus-stack (Prometheus + Grafana) and the
# Surge dashboard into the kind cluster. Safe to re-run.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

: "${METRICS_SERVER_CHART_VERSION:?set by the Makefile}"
: "${KPS_CHART_VERSION:?set by the Makefile}"
MONITORING_NS="monitoring"
ENV_FILE="$ROOT/.env"

require_tool helm
require_cluster
[ -f "$ENV_FILE" ] || die ".env not found. Run: cp .env.example .env"

# Reads KEY's value from .env without printing it.
env_value() { grep -E "^$1=" "$ENV_FILE" | tail -n 1 | cut -d= -f2- || true; }

# Grafana admin login. If .env has no password yet, generate a random one and
# store it there (gitignored), so the chart's well-known default is never used.
GRAFANA_USER="$(env_value GRAFANA_ADMIN_USER)"
GRAFANA_USER="${GRAFANA_USER:-admin}"
GRAFANA_PASSWORD="$(env_value GRAFANA_ADMIN_PASSWORD)"
if [ -z "$GRAFANA_PASSWORD" ]; then
  # Read a fixed number of bytes first, so nothing in the pipe dies of SIGPIPE.
  GRAFANA_PASSWORD="$(head -c 256 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9' | cut -c 1-24)"
  [ "${#GRAFANA_PASSWORD}" -eq 24 ] || die "could not generate a Grafana password"
  if grep -qE '^GRAFANA_ADMIN_PASSWORD=' "$ENV_FILE"; then
    tmp="$(mktemp "$ROOT/.env.XXXXXX")"
    awk -v pw="$GRAFANA_PASSWORD" '/^GRAFANA_ADMIN_PASSWORD=/ { print "GRAFANA_ADMIN_PASSWORD=" pw; next } { print }' \
      "$ENV_FILE" > "$tmp"
    mv "$tmp" "$ENV_FILE"
  else
    printf '\nGRAFANA_ADMIN_PASSWORD=%s\n' "$GRAFANA_PASSWORD" >> "$ENV_FILE"
  fi
  log "Generated a Grafana admin password and saved it to .env (GRAFANA_ADMIN_PASSWORD)"
fi

log "Adding Helm repositories"
helm repo add metrics-server https://kubernetes-sigs.github.io/metrics-server/ --force-update >/dev/null
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts --force-update >/dev/null
helm repo update metrics-server prometheus-community >/dev/null

log "Installing metrics-server chart $METRICS_SERVER_CHART_VERSION"
hm upgrade --install metrics-server metrics-server/metrics-server \
  --version "$METRICS_SERVER_CHART_VERSION" \
  --namespace kube-system \
  --values "$ROOT/helm-values/metrics-server.yaml" \
  --wait --timeout 3m

log "Creating namespace $MONITORING_NS and Secret grafana-admin"
k create namespace "$MONITORING_NS" --dry-run=client -o yaml | k apply -f -
# The password goes through files, not command-line arguments, so it never
# shows up in the process list. The files are removed on exit.
SECRET_DIR="$ROOT/.build/grafana-admin"
mkdir -p "$SECRET_DIR"
trap 'rm -rf "$SECRET_DIR"' EXIT
( umask 077
  printf '%s' "$GRAFANA_USER" > "$SECRET_DIR/admin-user"
  printf '%s' "$GRAFANA_PASSWORD" > "$SECRET_DIR/admin-password" )
# Relative paths keep this working with the Windows kubectl binary under Git Bash.
(cd "$SECRET_DIR" && kubectl --context "$KUBE_CONTEXT" -n "$MONITORING_NS" create secret generic grafana-admin \
  --from-file=admin-user --from-file=admin-password --dry-run=client -o yaml) | k apply -f -
rm -rf "$SECRET_DIR"

log "Installing kube-prometheus-stack chart $KPS_CHART_VERSION (first install takes a few minutes)"
hm upgrade --install kube-prometheus-stack prometheus-community/kube-prometheus-stack \
  --version "$KPS_CHART_VERSION" \
  --namespace "$MONITORING_NS" \
  --values "$ROOT/helm-values/kube-prometheus-stack.yaml" \
  --wait --timeout 10m

log "Applying the Surge Grafana dashboard"
k apply -k "$ROOT/observability"

log "Monitoring ready:"
k -n "$MONITORING_NS" get pods
log "Open Grafana with: make grafana"
