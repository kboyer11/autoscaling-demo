#!/usr/bin/env bash
# Deploy an experiment overlay with a specific API image tag.
#
# Usage: bash scripts/deploy.sh <overlay> <image-tag>
#   overlay:   a directory under k8s/overlays/ (e.g. exp1-baseline)
#   image-tag: a surge-api tag already loaded into kind (make build does this)
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

OVERLAY="${1:-}"
TAG="${2:-}"
[ -n "$OVERLAY" ] && [ -n "$TAG" ] || die "usage: deploy.sh <overlay> <image-tag>"
# Allow-list the overlay: it must be an existing directory, not arbitrary input.
[ -d "$ROOT/k8s/overlays/$OVERLAY" ] || die "unknown overlay '$OVERLAY' (see k8s/overlays/)"
[[ "$TAG" =~ ^[A-Za-z0-9._-]+$ ]] || die "invalid image tag '$TAG'"
[ -f "$ROOT/.env" ] || die ".env not found. Run: cp .env.example .env"

require_cluster
# The base includes a ServiceMonitor, which only exists once monitoring is installed.
k get crd servicemonitors.monitoring.coreos.com >/dev/null 2>&1 \
  || die "monitoring is not installed (no ServiceMonitor CRD). Run: make monitoring"

# Scratch dir inside the repo (gitignored). Relative paths keep this working
# with the Windows kubectl binary under Git Bash as well as in WSL/Linux.
BUILD_DIR="$ROOT/.build"
mkdir -p "$BUILD_DIR"
SECRET_FILE="$BUILD_DIR/postgres-credentials.env"
trap 'rm -f "$SECRET_FILE"' EXIT

log "Applying namespace"
k apply -f "$ROOT/k8s/base/namespace.yaml"

# Only the three Postgres keys go into the Secret, not all of .env.
# The value is never printed: kubectl's dry-run YAML goes straight into apply.
log "Creating/updating Secret postgres-credentials from .env"
grep -E '^POSTGRES_(USER|PASSWORD|DB)=' "$ROOT/.env" > "$SECRET_FILE"
[ "$(wc -l < "$SECRET_FILE")" -eq 3 ] || die ".env must define POSTGRES_USER, POSTGRES_PASSWORD and POSTGRES_DB"
(cd "$BUILD_DIR" && kubectl --context "$KUBE_CONTEXT" -n "$NAMESPACE" create secret generic postgres-credentials \
  --from-env-file=postgres-credentials.env --dry-run=client -o yaml) | k apply -f -

# A generated kustomization layered on the overlay sets the image tag, so the
# committed manifests never need editing per build.
cat > "$BUILD_DIR/kustomization.yaml" <<EOF
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ../k8s/overlays/$OVERLAY
images:
  - name: surge-api
    newTag: "$TAG"
  - name: surge-pgbouncer
    newTag: "$TAG"
EOF

RENDERED="$(k kustomize "$BUILD_DIR")"
has_kind() { grep -q "^kind: $1\$" <<<"$RENDERED"; }
keda_installed() { k get crd scaledobjects.keda.sh >/dev/null 2>&1; }

if has_kind ScaledObject && ! keda_installed; then
  die "overlay $OVERLAY needs KEDA, which is not installed. Run: make keda"
fi

# `kubectl apply` never deletes, so remove the autoscaler a previous experiment
# left behind, before applying: otherwise exp1 after exp2 is silently
# autoscaled, and two HPAs on one Deployment fight. KEDA's admission webhook
# also rejects a ScaledObject while our HPA still targets the Deployment.
if ! has_kind HorizontalPodAutoscaler && k -n "$NAMESPACE" get hpa api >/dev/null 2>&1; then
  log "Removing HPA api left over from another experiment"
  k -n "$NAMESPACE" delete hpa api
fi
if ! has_kind ScaledObject && keda_installed && k -n "$NAMESPACE" get scaledobject api >/dev/null 2>&1; then
  # KEDA deletes the HPA it created (keda-hpa-api) along with it.
  log "Removing ScaledObject api left over from Experiment 4"
  k -n "$NAMESPACE" delete scaledobject api --wait
fi

# Same for PgBouncer (Experiment 6): a leftover one would keep running unused.
if ! grep -q '^  name: pgbouncer$' <<<"$RENDERED" && k -n "$NAMESPACE" get deployment pgbouncer >/dev/null 2>&1; then
  log "Removing PgBouncer left over from Experiment 6"
  k -n "$NAMESPACE" delete deployment,service pgbouncer
  k -n "$NAMESPACE" delete configmap -l app.kubernetes.io/name=pgbouncer --ignore-not-found
fi

log "Applying overlay $OVERLAY with image surge-api:$TAG"
k apply -f - <<<"$RENDERED"

log "Waiting for rollouts"
k -n "$NAMESPACE" rollout status statefulset/postgres --timeout=180s
k -n "$NAMESPACE" rollout status deployment/redis --timeout=120s
if k -n "$NAMESPACE" get deployment pgbouncer >/dev/null 2>&1; then
  k -n "$NAMESPACE" rollout status deployment/pgbouncer --timeout=120s
fi
k -n "$NAMESPACE" rollout status deployment/api --timeout=180s

k -n "$NAMESPACE" get pods,svc,ingress
