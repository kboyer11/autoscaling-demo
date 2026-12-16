# Pinned versions

Every version is pinned. Nothing uses `:latest`. Checked against Docker Hub and PyPI on **2026-12-04**.

## Container images

| Image | Tag | Used by |
|-------|-----|---------|
| python | `3.12.16-slim-trixie` | API image (builder + runtime) |
| postgres | `16.16-alpine` | docker compose (k8s StatefulSet from Phase 2) |
| redis | `8.12.1-alpine` | docker compose (k8s Deployment from Phase 2) |
| alpine | `3.25.1` (checked 2026-12-16) | PgBouncer image (`pgbouncer/Dockerfile`), Experiment 6 |

PgBouncer itself is Alpine's package `pgbouncer=1.26.1-r0`, the current upstream release (1.26.1, October 2026). The PgBouncer project publishes no official image, and images from individual Docker Hub accounts are ruled out (AGENTS.md §8.2), so the repo builds its own from the official Alpine image.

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

## Cluster (checked 2026-12-05)

| Component | Version | Where pinned |
|-----------|---------|--------------|
| kind | v0.33.0 | install docs; must match the node image below |
| Kubernetes node image | `kindest/node:v1.37.0@sha256:a1ed56cf…` | `k8s/cluster/kind-config.yaml` (tag + digest from the kind v0.33.0 release notes) |
| Helm | v4.3.2 | install docs |
| kubectl | v1.37.3 (WSL); v1.36 bundled with Docker Desktop also works | install docs (±1 minor of the cluster is supported) |
| Traefik Helm chart | 43.1.0 (Traefik v3.8.0) | `TRAEFIK_CHART_VERSION` in the Makefile |
| k6 | v2.4.0 | install docs; `experimental-prometheus-rw` output is deprecated in 2.x and removed in v3 (ADR 0009) |

Kubernetes 1.35+ requires **cgroup v2** on the host. On Windows that means a current WSL (3.0.5, kernel 6.18) with `kernelCommandLine = cgroup_no_v1=all` in `%USERPROFILE%\.wslconfig`. `docker info --format '{{.CgroupVersion}}'` must print `2`.

## Monitoring (checked 2026-12-07)

| Component | Version | Where pinned | Why |
|-----------|---------|--------------|-----|
| metrics-server Helm chart | 3.14.0 (metrics-server v0.9.0) | `METRICS_SERVER_CHART_VERSION` in the Makefile | Pod CPU for the HPA and `kubectl top` |
| kube-prometheus-stack Helm chart | 94.5.0 (Prometheus Operator v0.95.2) | `KPS_CHART_VERSION` in the Makefile | Prometheus, Grafana, kube-state-metrics and node-exporter in one maintained chart |
| bundled: grafana chart | 14.7.1 | pinned by the kube-prometheus-stack chart | Dashboards |
| bundled: kube-state-metrics chart | 9.1.1 | pinned by the kube-prometheus-stack chart | Deployment and HPA replica counts |
| bundled: prometheus-node-exporter chart | 6.0.0 | pinned by the kube-prometheus-stack chart | Node CPU, to spot laptop saturation |

Both charts come from their official repositories (kubernetes-sigs, prometheus-community). The image versions inside them are pinned by the chart version.

## Autoscaling (checked 2026-12-11)

| Component | Version | Where pinned | Why |
|-----------|---------|--------------|-----|
| KEDA Helm chart | 2.21.1 (KEDA v2.21.1) | `KEDA_CHART_VERSION` in the Makefile | Experiment 4: scale on requests/sec from Prometheus |

From the official kedacore repository; latest release when checked. KEDA 2.21 is tested on Kubernetes 1.34-1.36, and the operator logs "hasn't been tested on Kubernetes v1.37.0" on this cluster. There is no newer release yet. The Experiment 4 runs are what show it works here.
