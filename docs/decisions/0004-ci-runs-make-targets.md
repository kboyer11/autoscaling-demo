# 0004: CI runs the same make targets as local development

**Status:** accepted

## Context
Every PR should be checked before merge: style, tests and known vulnerabilities. CI pipelines often drift from what developers run locally ("passes on my machine, fails in CI"), and each GitHub Action is another third-party dependency with access to the build.

## Decision
- The workflow is three parallel jobs that each call one make target: `make lint`, `make test`, `make scan`.
- Every tool runs in a container pinned by tag and digest (Ruff in the test image; shellcheck, hadolint, actionlint and Trivy from the Makefile). The only Action used is `actions/checkout`, pinned to a commit SHA.
- Workflow permissions are `contents: read`, and checkout doesn't keep credentials.
- Trivy fails the build on HIGH or CRITICAL vulnerabilities **that have a fix available** (`--ignore-unfixed`). The image is scanned from a `docker save` tarball, so Trivy never gets the Docker socket.
- The runtime stage runs `apt-get upgrade` so Debian security fixes released after the base image was built are applied (the first scan found 7 HIGH OpenSSL/zstd CVEs in the official image).

## Alternatives considered
- **Marketplace actions for each tool (ruff-action, trivy-action…):** less YAML, but more third-party code in CI and different behavior from local runs.
- **Failing on every CVE, including unfixed ones:** blocks merges on issues nobody can act on yet.
- **Waiting for upstream base image rebuilds instead of `apt-get upgrade`:** reproducible builds, but known-fixed CVEs ship in the meantime.

## Consequences
- A red CI check can always be reproduced locally with the same command.
- `apt-get upgrade` makes the image depend on the build date (+17 MB, 248 → 265 MB). Acceptable for a lab; a production setup would rebuild on a schedule and pin by digest.
- Trivy downloads its vulnerability database each CI run (cached locally in a Docker volume).
