#!/usr/bin/env bash
# Install KEDA into the kind cluster (namespace keda). Safe to re-run.
# Needed by Experiment 4 only; the other experiments ignore it.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

: "${KEDA_CHART_VERSION:?set by the Makefile}"

require_tool helm
require_cluster

log "Adding Helm repository kedacore"
helm repo add kedacore https://kedacore.github.io/charts --force-update >/dev/null
helm repo update kedacore >/dev/null

log "Installing KEDA chart $KEDA_CHART_VERSION"
hm upgrade --install keda kedacore/keda \
  --version "$KEDA_CHART_VERSION" \
  --namespace keda --create-namespace \
  --values "$ROOT/helm-values/keda.yaml" \
  --wait --timeout 5m

# KEDA registers itself as the cluster's external metrics API. The HPA it
# creates reads the request rate from there, so wait until it answers.
log "Waiting for the external metrics API"
for _ in $(seq 1 24); do
  if [ "$(k get apiservice v1beta1.external.metrics.k8s.io -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null)" = "True" ]; then
    k -n keda get pods
    exit 0
  fi
  sleep 5
done
die "the external metrics API (KEDA's metrics server) did not become available. Check: kubectl -n keda logs deploy/keda-operator-metrics-apiserver"
