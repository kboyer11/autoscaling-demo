#!/usr/bin/env bash
# Port-forward Grafana to 127.0.0.1:$GRAFANA_PORT (default 3000) until Ctrl-C.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

GRAFANA_PORT="${GRAFANA_PORT:-3000}"
[[ "$GRAFANA_PORT" =~ ^[0-9]+$ ]] && [ "$GRAFANA_PORT" -ge 1024 ] && [ "$GRAFANA_PORT" -le 65535 ] \
  || die "GRAFANA_PORT must be a number between 1024 and 65535 (got '$GRAFANA_PORT')"

require_cluster
k -n monitoring get service kube-prometheus-stack-grafana >/dev/null 2>&1 \
  || die "Grafana is not installed. Run: make monitoring"

user="$(grep -E '^GRAFANA_ADMIN_USER=' "$ROOT/.env" 2>/dev/null | tail -n 1 | cut -d= -f2- || true)"
echo
echo "  Grafana:   http://localhost:$GRAFANA_PORT/d/surge-autoscaling"
echo "  No login needed to view. To edit settings, sign in as ${user:-admin}"
echo "  with GRAFANA_ADMIN_PASSWORD from .env."
echo
echo "  Press Ctrl-C to stop."
echo

# kubectl port-forward binds to 127.0.0.1 by default; never pass --address 0.0.0.0.
k -n monitoring port-forward service/kube-prometheus-stack-grafana "$GRAFANA_PORT:80"
