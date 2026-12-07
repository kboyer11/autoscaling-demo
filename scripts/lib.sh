#!/usr/bin/env bash
# Shared helpers, sourced by other scripts: `source "$(dirname "$0")/lib.sh"`.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLUSTER_NAME="${CLUSTER_NAME:-surge}"
KUBE_CONTEXT="kind-${CLUSTER_NAME}"
NAMESPACE="${NAMESPACE:-surge}"

log() { printf '\033[36m==>\033[0m %s\n' "$*" >&2; }
die() { printf '\033[31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

# Every kubectl/helm call goes through these wrappers, which pin the context
# explicitly. Even if the user's current context points at a real cluster,
# nothing here can touch it.
k()  { kubectl --context "$KUBE_CONTEXT" "$@"; }
hm() { helm --kube-context "$KUBE_CONTEXT" "$@"; }

require_tool() {
  command -v "$1" >/dev/null 2>&1 || die "$1 is not installed. Run: bash scripts/check-prereqs.sh"
}

# Capture output first instead of piping into `grep -q`: with pipefail, grep exiting
# early can make the upstream command die of SIGPIPE and report a false "not found".
cluster_exists() {
  grep -qx "$CLUSTER_NAME" <<<"$(kind get clusters 2>/dev/null)"
}

require_cluster() {
  require_tool kind
  require_tool kubectl
  cluster_exists || die "kind cluster '$CLUSTER_NAME' not found. Run: make cluster-up"
  grep -qx "$KUBE_CONTEXT" <<<"$(kubectl config get-contexts -o name)" \
    || die "kubectl context '$KUBE_CONTEXT' not found."
}

# Image tag = git short SHA. If the working tree has uncommitted changes, add
# "-dirty-<unix time>" so a rebuilt image is never mistaken for the committed one.
image_tag() {
  local sha
  sha="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo nogit)"
  if [ -n "$(git -C "$ROOT" status --porcelain 2>/dev/null)" ]; then
    printf '%s-dirty-%s\n' "$sha" "$(date +%s)"
  else
    printf '%s\n' "$sha"
  fi
}
