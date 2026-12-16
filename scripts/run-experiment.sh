#!/usr/bin/env bash
# Run one experiment end to end and save the evidence.
#
# Usage: bash scripts/run-experiment.sh <overlay> <profile> <image-tag>
#   overlay:   a directory under k8s/overlays/ (e.g. exp1-baseline)
#   profile:   a file under loadtest/profiles/ without .json (smoke, standard, heavy)
#   image-tag: a surge-api tag already loaded into kind (make build does this)
#
# Steps: deploy the overlay -> wait until the API is back at its minimum size ->
# port-forward Prometheus -> run k6 (pushing metrics to Prometheus) -> wait for
# scale-down (only if an HPA exists) -> query Prometheus for the k6 window ->
# write everything to results/<overlay>/<UTC timestamp>/.
#
# CHAOS=1 also runs scripts/chaos.sh during the load (Experiment 5): it deletes
# a random API pod every 20 s and its log is saved with the results.
#
# If k6 thresholds fail, the run is still saved, then the script exits 1.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

OVERLAY="${1:-}"
PROFILE="${2:-}"
TAG="${3:-}"
[ -n "$OVERLAY" ] && [ -n "$PROFILE" ] && [ -n "$TAG" ] \
  || die "usage: run-experiment.sh <overlay> <profile> <image-tag>"
[ -d "$ROOT/k8s/overlays/$OVERLAY" ] || die "unknown overlay '$OVERLAY' (see k8s/overlays/)"
[[ "$PROFILE" =~ ^[a-z0-9-]+$ ]] && [ -f "$ROOT/loadtest/profiles/$PROFILE.json" ] \
  || die "unknown profile '$PROFILE' (see loadtest/profiles/)"
[[ "$TAG" =~ ^[A-Za-z0-9._-]+$ ]] || die "invalid image tag '$TAG'"

PROM_PORT="${PROM_PORT:-9090}"
[[ "$PROM_PORT" =~ ^[0-9]+$ ]] && [ "$PROM_PORT" -ge 1024 ] && [ "$PROM_PORT" -le 65535 ] \
  || die "PROM_PORT must be a number between 1024 and 65535 (got '$PROM_PORT')"
# HPA scale-down waits 5 minutes after load drops (its default stabilization
# window), so allow 7 minutes for pods to return to the minimum.
SCALE_DOWN_TIMEOUT="${SCALE_DOWN_TIMEOUT:-420}"
BASE_URL="http://localhost:${HOST_PORT:-8080}"
CHAOS="${CHAOS:-0}"
[ "$CHAOS" = 0 ] || [ "$CHAOS" = 1 ] || die "CHAOS must be 0 or 1 (got '$CHAOS')"

require_cluster
require_tool k6
require_tool curl
PYTHON="$(command -v python3 || command -v python || true)"
[ -n "$PYTHON" ] || die "python3 is not installed. Run: bash scripts/check-prereqs.sh"

utc_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# Wait until the API is at exactly its minimum size, all pods ready: the HPA's
# minReplicas if one exists, otherwise the Deployment's replicas. Exactly, not
# "at most": with minReplicas 2 the HPA adds the second pod a few seconds after
# deploy, and the run must not start before it's there. Prints the seconds waited.
wait_for_min_pods() {
  local timeout="$1" waited=0 want have ready hpa
  hpa="$(k -n "$NAMESPACE" get hpa -o name 2>/dev/null | head -n 1)"
  while :; do
    if [ -n "$hpa" ]; then
      want="$(k -n "$NAMESPACE" get "$hpa" -o jsonpath='{.spec.minReplicas}')"
    else
      want="$(k -n "$NAMESPACE" get deploy/api -o jsonpath='{.spec.replicas}')"
    fi
    have="$(k -n "$NAMESPACE" get deploy/api -o jsonpath='{.status.replicas}')"
    ready="$(k -n "$NAMESPACE" get deploy/api -o jsonpath='{.status.readyReplicas}')"
    if [ "${have:-0}" -eq "${want:-1}" ] && [ "${ready:-0}" -eq "${want:-1}" ]; then break; fi
    if [ "$waited" -ge "$timeout" ]; then
      log "Still $have pods after ${waited}s (minimum $want); continuing anyway" >&2
      break
    fi
    sleep 15
    waited=$((waited + 15))
  done
  echo "$waited"
}

# ------------------------------------------------------------------ deploy ---

bash "$ROOT/scripts/deploy.sh" "$OVERLAY" "$TAG"

log "Waiting for the API to be at its minimum size before the run"
pre_wait="$(wait_for_min_pods "$SCALE_DOWN_TIMEOUT")"
k -n "$NAMESPACE" rollout status deployment/api --timeout=180s

# The HPA ignores CPU from a pod younger than 5 minutes (its CPU initialization
# period) whenever that pod isn't ready. A fresh, overloaded pod flaps readiness,
# so with one pod the HPA gets no reading and can't scale up at all: that stalled
# a run for 4.5 minutes. Start every HPA run with pods past that period, so runs
# begin from the same steady state.
pod_age_wait=0
if [ -n "$(k -n "$NAMESPACE" get hpa -o name 2>/dev/null)" ]; then
  MIN_POD_AGE="${MIN_POD_AGE:-320}"
  while :; do
    youngest="$(k -n "$NAMESPACE" get pods -l app.kubernetes.io/name=api -o jsonpath='{.items[*].status.startTime}' \
      | "$PYTHON" -c 'import sys, datetime as d
now = d.datetime.now(d.timezone.utc)
ages = [(now - d.datetime.fromisoformat(t.replace("Z", "+00:00"))).total_seconds() for t in sys.stdin.read().split()]
print(int(min(ages)) if ages else 0)')"
    [ "$youngest" -ge "$MIN_POD_AGE" ] && break
    if [ "$pod_age_wait" -eq 0 ]; then
      log "Waiting until every API pod is ${MIN_POD_AGE}s old (youngest: ${youngest}s), so the HPA counts its CPU"
    fi
    sleep 15
    pod_age_wait=$((pod_age_wait + 15))
  done
fi

# --------------------------------------------------------- port-forward ---

# kubectl itself goes in the background (not a function or subshell), so the
# trap's kill reaches the real process. Binds to 127.0.0.1 by default.
kubectl --context "$KUBE_CONTEXT" -n monitoring port-forward service/kube-prometheus-stack-prometheus \
  "$PROM_PORT:9090" >/dev/null 2>&1 &
PF_PID=$!
CHAOS_PID=""
cleanup() {
  if [ -n "$CHAOS_PID" ]; then kill "$CHAOS_PID" 2>/dev/null || true; fi
  kill "$PF_PID" 2>/dev/null || true
}
trap cleanup EXIT

PROM_URL="http://127.0.0.1:$PROM_PORT"
for _ in $(seq 1 30); do
  curl -fs "$PROM_URL/-/ready" >/dev/null 2>&1 && break
  sleep 1
done
curl -fs "$PROM_URL/-/ready" >/dev/null 2>&1 \
  || die "Prometheus is not reachable on $PROM_URL. Is PROM_PORT=$PROM_PORT free? Is monitoring installed (make monitoring)?"

# --------------------------------------------------------------- results ---

RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)"
RUN_REL="results/$OVERLAY/$RUN_ID"
RUN_DIR="$ROOT/$RUN_REL"
[ ! -e "$RUN_DIR" ] || die "$RUN_REL already exists; refusing to overwrite a previous run"
mkdir -p "$RUN_DIR"

# --------------------------------------------------------------------- k6 ---

if [ "$CHAOS" = 1 ]; then
  # Bounded by the profile's length; stopped as soon as k6 finishes anyway.
  load_seconds="$("$PYTHON" -c 'import json, sys
units = {"s": 1, "m": 60, "h": 3600}
stages = json.load(open(sys.argv[1]))["stages"]
print(sum(int(s["duration"][:-1]) * units[s["duration"][-1]] for s in stages))' "$ROOT/loadtest/profiles/$PROFILE.json")"
  log "Chaos on: deleting a random API pod every 20s for up to ${load_seconds}s (log: $RUN_REL/chaos-log.txt)"
  bash "$ROOT/scripts/chaos.sh" --duration "$load_seconds" --log "$RUN_DIR/chaos-log.txt" &
  CHAOS_PID=$!
fi

log "Running k6: profile $PROFILE against $BASE_URL (results in $RUN_REL)"
START="$(utc_now)"
set +e
# Run from the repo root with a relative RESULTS_DIR, so paths work for the
# Windows k6 binary under Git Bash as well as on Linux/macOS.
(
  cd "$ROOT"
  PROFILE="$PROFILE" BASE_URL="$BASE_URL" RESULTS_DIR="$RUN_REL" \
  K6_PROMETHEUS_RW_SERVER_URL="$PROM_URL/api/v1/write" \
  K6_PROMETHEUS_RW_TREND_STATS="p(50),p(95),p(99),avg,max" \
    k6 run --no-usage-report \
      -o experimental-prometheus-rw \
      --tag "testid=$OVERLAY/$RUN_ID" \
      loadtest/scenario.js
)
K6_RC=$?
set -e
END="$(utc_now)"

chaos_kills=0
chaos_skips=0
if [ -n "$CHAOS_PID" ]; then
  kill -TERM "$CHAOS_PID" 2>/dev/null || true
  wait "$CHAOS_PID" 2>/dev/null || true
  CHAOS_PID=""
  # Kill lines are "timestamp pod"; skips and totals are comments.
  chaos_kills="$(grep -cv '^#' "$RUN_DIR/chaos-log.txt" || true)"
  chaos_skips="$(grep -c '^# .* skipped:' "$RUN_DIR/chaos-log.txt" || true)"
fi

# --------------------------------------------------------- after the run ---

# The database side, read right after the load ends (Experiment 6 is about it).
# Connections are read inside the Postgres pod over its local socket, so no
# password is involved. Empty when Postgres is too full to accept even this one.
pg_refused="$(k -n "$NAMESPACE" logs pod/postgres-0 -c postgres --since-time="$START" 2>/dev/null \
  | grep -c 'too many clients' || true)"
pg_conns="$(k -n "$NAMESPACE" exec pod/postgres-0 -c postgres -- \
  sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -tAc "$0"' \
  "SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'client backend' AND pid <> pg_backend_pid()" \
  2>/dev/null | tr -d '[:space:]' || true)"
log "Postgres: ${pg_refused:-0} connections refused (too many clients) during the run, ${pg_conns:-unknown} open at the end"

scale_down_waited=0
if [ -n "$(k -n "$NAMESPACE" get hpa -o name 2>/dev/null)" ]; then
  log "Waiting up to ${SCALE_DOWN_TIMEOUT}s for the autoscaler to scale back down"
  scale_down_waited="$(wait_for_min_pods "$SCALE_DOWN_TIMEOUT")"
fi
pods_after="$(k -n "$NAMESPACE" get deploy/api -o jsonpath='{.status.replicas}')"

log "Querying Prometheus for $START .. $END"
"$PYTHON" "$ROOT/scripts/query-prometheus.py" --url "$PROM_URL" \
  --start "$START" --end "$END" --testid "$OVERLAY/$RUN_ID" --out "$RUN_DIR/prom-metrics.json" \
  || log "Some Prometheus queries failed; see prom-metrics.json"

# Conditions that affect the numbers (AGENTS.md: results integrity).
git_sha="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
git_dirty=false
[ -z "$(git -C "$ROOT" status --porcelain 2>/dev/null)" ] || git_dirty=true
docker_info="$(docker info --format '{{.NCPU}} {{.MemTotal}}' 2>/dev/null || echo "0 0")"
read -r docker_cpus docker_mem <<<"$docker_info"
k6_version="$(k6 version 2>/dev/null | head -n 1)"

RUN_META="$RUN_DIR/run-meta.json" OVERLAY="$OVERLAY" PROFILE="$PROFILE" TAG="$TAG" \
GIT_SHA="$git_sha" GIT_DIRTY="$git_dirty" DOCKER_CPUS="$docker_cpus" DOCKER_MEM="$docker_mem" \
K6_VERSION="$k6_version" START="$START" END="$END" K6_RC="$K6_RC" PRE_WAIT="$pre_wait" POD_AGE_WAIT="$pod_age_wait" \
SCALE_DOWN_WAITED="$scale_down_waited" PODS_AFTER="${pods_after:-0}" BASE_URL="$BASE_URL" \
CHAOS="$CHAOS" CHAOS_KILLS="${chaos_kills:-0}" CHAOS_SKIPS="${chaos_skips:-0}" \
PG_REFUSED="${pg_refused:-0}" PG_CONNS="${pg_conns:-}" \
"$PYTHON" - <<'EOF'
import json
import os

e = os.environ
meta = {
    "overlay": e["OVERLAY"],
    "profile": e["PROFILE"],
    "image_tag": e["TAG"],
    "git_sha": e["GIT_SHA"],
    "git_dirty": e["GIT_DIRTY"] == "true",
    "docker_cpus": int(e["DOCKER_CPUS"]),
    "docker_memory_gib": round(int(e["DOCKER_MEM"]) / 1024**3, 1),
    "k6_version": e["K6_VERSION"],
    "k6_on_same_host": True,
    "base_url": e["BASE_URL"],
    "start": e["START"],
    "end": e["END"],
    "k6_exit_code": int(e["K6_RC"]),
    "thresholds_passed": e["K6_RC"] == "0",
    "pre_run_wait_seconds": int(e["PRE_WAIT"]),
    "pod_age_wait_seconds": int(e["POD_AGE_WAIT"]),
    "scale_down_wait_seconds": int(e["SCALE_DOWN_WAITED"]),
    "pods_after_scale_down_wait": int(e["PODS_AFTER"]),
    "chaos": e["CHAOS"] == "1",
    "chaos_pods_deleted": int(e["CHAOS_KILLS"]),
    "chaos_kills_skipped": int(e["CHAOS_SKIPS"]),
    "postgres_connections_refused": int(e["PG_REFUSED"]),
    "postgres_connections_at_end": int(e["PG_CONNS"]) if e["PG_CONNS"].isdigit() else None,
}
with open(e["RUN_META"], "w", encoding="utf-8", newline="\n") as f:
    json.dump(meta, f, indent=2, sort_keys=True)
    f.write("\n")
EOF

cat > "$RUN_DIR/notes.md" <<EOF
# $OVERLAY / $RUN_ID

Profile: $PROFILE. Image: surge-api:$TAG. Window: $START to $END (UTC).
k6 ran on the same machine as the cluster, so they shared CPU.
$( [ "$CHAOS" = 1 ] && echo "Chaos: $chaos_kills API pods deleted, $chaos_skips kills skipped (see chaos-log.txt)." )

## What happened

(Fill in. Copy numbers from summary.json and prom-metrics.json in this folder; never estimate.)

## Surprises

## Next
EOF

log "Saved $RUN_REL: summary.json, summary.html, prom-metrics.json, run-meta.json, notes.md"
case "$K6_RC" in
  0)  log "k6 thresholds passed" ;;
  99) log "k6 thresholds FAILED (run saved; that is a result, not an error)"; exit 1 ;;
  *)  die "k6 exited with code $K6_RC (run saved)" ;;
esac
