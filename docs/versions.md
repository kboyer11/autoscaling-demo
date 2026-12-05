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

## Cluster tooling

Filled in from Phase 2: kind, node image, kubectl, Helm, Traefik chart, metrics-server, kube-prometheus-stack, KEDA, k6.
