#!/usr/bin/env bash
# Delete a random API pod every INTERVAL seconds, for at most DURATION seconds.
# Experiment 5 runs this alongside k6 (run-experiment.sh with CHAOS=1) to measure
# how many requests fail when pods disappear under load.
#
# Usage: bash scripts/chaos.sh --duration SECONDS [--interval SECONDS] [--log FILE] [--no-keep-one]
#
# Safety: only pods with label app.kubernetes.io/name=api in namespace surge,
# only on context kind-surge (lib.sh's k wrapper), and never longer than DURATION
# (capped at 1 hour). Deletes are graceful (normal kubectl delete), because the
# experiment measures graceful shutdown: preStop, then SIGTERM, then uvicorn drains.
#
# --keep-one is ON by default: a kill is skipped when only one API pod is Ready.
# Killing the last pod measures a full outage, not losing one replica of a
# scaled service. Skips are logged too, so the run shows how often it happened.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage() { die "usage: chaos.sh --duration SECONDS [--interval SECONDS] [--log FILE] [--no-keep-one]"; }

DURATION=""
INTERVAL=20
LOG_FILE=""
KEEP_ONE=true
while [ $# -gt 0 ]; do
  case "$1" in
    --duration) DURATION="${2:-}"; shift 2 ;;
    --interval) INTERVAL="${2:-}"; shift 2 ;;
    --log) LOG_FILE="${2:-}"; shift 2 ;;
    --no-keep-one) KEEP_ONE=false; shift ;;
    --keep-one) KEEP_ONE=true; shift ;;
    *) usage ;;
  esac
done
[[ "$DURATION" =~ ^[0-9]+$ ]] && [ "$DURATION" -ge 1 ] && [ "$DURATION" -le 3600 ] \
  || die "--duration must be 1-3600 seconds"
[[ "$INTERVAL" =~ ^[0-9]+$ ]] && [ "$INTERVAL" -ge 5 ] && [ "$INTERVAL" -le 600 ] \
  || die "--interval must be 5-600 seconds"

# lib.sh lets NAMESPACE and CLUSTER_NAME come from the environment. Chaos never
# honors that: it deletes pods, so the target is fixed.
[ "$NAMESPACE" = surge ] || die "chaos.sh only runs in namespace surge (NAMESPACE=$NAMESPACE)"
[ "$KUBE_CONTEXT" = kind-surge ] || die "chaos.sh only runs on context kind-surge (got $KUBE_CONTEXT)"
require_cluster

kills=0
skips=0
record() {
  # $1 = line. Kill lines are "timestamp pod-name"; skips are comments.
  if [ -n "$LOG_FILE" ]; then printf '%s\n' "$1" >> "$LOG_FILE"; fi
}
finish() {
  log "chaos: $kills pods deleted, $skips kills skipped (keep-one)"
  record "# total: $kills deleted, $skips skipped"
  exit 0
}
# The runner stops chaos with SIGTERM when k6 ends. The sleep below runs in the
# background and is waited on, so the trap fires at once instead of after it.
trap finish TERM INT

record "# chaos.sh: every ${INTERVAL}s for at most ${DURATION}s, keep-one=$KEEP_ONE, context $KUBE_CONTEXT"
deadline=$(( $(date +%s) + DURATION ))
while :; do
  sleep "$INTERVAL" &
  wait $! || true
  [ "$(date +%s)" -lt "$deadline" ] || break

  # Ready pods that aren't already terminating: "name True" with no deletion time.
  ready=()
  while IFS= read -r p; do ready+=("$p"); done < <(
    k -n "$NAMESPACE" get pods -l app.kubernetes.io/name=api \
      -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.conditions[?(@.type=="Ready")].status}{" "}{.metadata.deletionTimestamp}{"\n"}{end}' \
      | awk '$2 == "True" && NF == 2 { print $1 }'
  )
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  if [ "${#ready[@]}" -eq 0 ] || { [ "$KEEP_ONE" = true ] && [ "${#ready[@]}" -le 1 ]; }; then
    skips=$((skips + 1))
    record "# $now skipped: ${#ready[@]} ready API pod(s)"
    continue
  fi

  pod="${ready[RANDOM % ${#ready[@]}]}"
  # --wait=false: don't block for the pod's 5 s preStop and drain, so kills stay
  # on schedule.
  if k -n "$NAMESPACE" delete pod "$pod" --wait=false >/dev/null; then
    kills=$((kills + 1))
    record "$now $pod"
    log "chaos: deleted $pod (${#ready[@]} were ready)"
  fi
done
finish
