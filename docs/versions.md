# Pinned versions

Every version is pinned. Nothing uses `:latest`. Checked against Docker Hub and PyPI on **2026-12-04**.

## Container images

| Image | Tag | Used by |
|-------|-----|---------|
| python | `3.12.16-slim-trixie` | API image (builder + runtime) |
| postgres | `16.16-alpine` | docker compose (k8s StatefulSet from Phase 2) |
| redis | `8.12.1-alpine` | docker compose (k8s Deployment from Phase 2) |

## Python packages (`app/requirements*.txt`)

| Package | Version | Why |
|---------|---------|-----|
| fastapi | 0.165.1 | Web framework |
| uvicorn | 0.55.0 | ASGI server (1 worker per pod) |
| psycopg[binary] | 3.3.9 | Postgres driver (psycopg 3) |
| psycopg-pool | 3.3.3 | Connection pool |
| redis | 8.2.0 | Redis client |
| prometheus-client | 0.26.0 | `/metrics` |
| pytest | 9.2.0 | Tests (test image only) |
| httpx2 | 2.18.0 | Backend for FastAPI's `TestClient` (test image only) |
| ruff | 0.17.6 | Lint + format (test image only), config in `app/ruff.toml` |

## CI and quality tools (checked 2026-12-05)

Run as containers pinned by tag **and** digest in the Makefile, so `make lint` / `make scan` behave the same locally and in CI.

| Tool | Version | Used by | Why |
|------|---------|---------|-----|
| koalaman/shellcheck | v0.12.0 | `make lint` | Catches bash bugs (quoting, unset vars) |
| hadolint/hadolint | v2.15.1 | `make lint` | Dockerfile best practices |
| rhysd/actionlint | 1.7.12 | `make lint` | Validates GitHub Actions workflows |
| aquasec/trivy | 0.77.0 | `make scan` | Fails on fixable HIGH/CRITICAL CVEs in the image |
| actions/checkout | v7.0.1 (`3d3c42e5…`) | `.github/workflows/ci.yml` | Pinned to a commit SHA, not a movable tag |
| GitHub runner | `ubuntu-24.04` | CI | Fixed runner image instead of `ubuntu-latest` |

Dependabot (`.github/dependabot.yml`) proposes updates for pip packages, the Python base image (3.12 patch releases only), compose images (Postgres stays on 16) and Actions. It doesn't read the Makefile, so the tool images above are updated by hand.

## Cluster tooling

Filled in from Phase 2: kind, node image, kubectl, Helm, Traefik chart, metrics-server, kube-prometheus-stack, KEDA, k6.
