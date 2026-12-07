# Learning notes

Plain-English notes on what was built in each phase, how it works, and the interview questions it sets up.

---

## Phase 0: Prerequisites

**What was built.** `scripts/check-prereqs.sh` checks docker, kind, kubectl, helm, k6, make, python3, git and curl. For each tool it prints the version or a copy-pasteable install hint for the current platform (macOS, Linux, WSL, Git Bash). It also checks that the Docker *daemon* answers, not just that the binary exists, and warns if Docker has fewer than 4 CPUs / 8 GiB.

**Things worth knowing.**
- On WSL, `docker` can resolve to Docker Desktop's Windows stub, which only prints "activate WSL integration". The script calls that **BROKEN**, not OK, because the tool is on PATH but can't run.
- `.gitattributes` forces LF line endings. On Windows with `core.autocrlf=true`, shell scripts would otherwise be checked out with CRLF and fail inside Linux containers with `/usr/bin/env: 'bash\r': No such file`.

**Interview questions.**
1. *Why check the Docker daemon separately from the binary?* The CLI is only a client. Every later step (build, kind) talks to the daemon, and "installed but not running" is the most common setup failure.
2. *Why pin LF line endings?* The repo is edited on Windows but its scripts run in Linux. Git's autocrlf would silently convert them and break shebangs.
3. *Why a script instead of a README list?* It's executable documentation: it can't drift out of date without someone noticing, and CI can run it too.

---

## Phase 1: API + local dev loop

**What was built.** A FastAPI service (`app/`) with one endpoint per kind of load:

| Endpoint | What it does | Why it exists |
|---|---|---|
| `GET /api/work` | PBKDF2-SHA256 for `WORK_ITERATIONS` rounds (default 100k, ~16 ms on an unthrottled core) | Pure CPU, the signal the HPA scales on |
| `GET /api/items/{id}` | Redis → (miss) Postgres → fill Redis, 60s TTL; `X-Cache: HIT/MISS` | Realistic read path |
| `POST /api/orders` | Insert a row and return it (201); unknown item → 404 | DB writes and connection pressure for Exp 6 |
| `GET /healthz` | Always 200 | Liveness |
| `GET /readyz` | 200 only if a pool connection runs `SELECT 1` and Redis answers `PING` | Readiness |
| `GET /metrics` | Prometheus text format | Observability |

`docker-compose.yml` runs the API with Postgres 16 and Redis 8. `make dev` builds, starts and waits for `/readyz`; `make test` runs 14 pytest integration tests against the real databases.

**How the important pieces work.**
- **Metrics middleware** (`metrics.py`) is raw ASGI. It wraps `send` to capture the status code and inject `X-Served-By`, times the request, and labels metrics with the **route template** (`/api/items/{item_id}`) that FastAPI stores in the request scope. Using the raw path would create a time series per item id (a cardinality explosion). Unknown paths get `route="unmatched"`.
- **DB pool gauges** come from a custom Prometheus `Collector` that reads `pool.get_stats()` at scrape time, so the request path pays nothing.
- **The pool is fixed-size** (`min_size == max_size == DB_POOL_SIZE`). Each pod holds exactly N connections, so Postgres sees `pods × N`. That's the arithmetic Experiment 6 is built on.
- **Cache failures degrade, not fail.** A Redis error counts as a miss and the request goes to Postgres. Readiness still reports Redis down, so Kubernetes sees the problem.
- **Graceful shutdown.** uvicorn is PID 1 (exec-form `CMD`), so it receives SIGTERM directly. It stops accepting connections, waits up to 20s for in-flight requests, then runs lifespan shutdown (close the pool). Verified: a ~1s request started before `docker compose stop` still returned 200.
- **Container.** Multi-stage build (deps into a venv, copy only the venv), `python:3.12.16-slim-trixie`, runs as UID 10001. The image is 248 MB; the `test` stage adds pytest on top of the exact runtime image.

**Decisions:** [ADR 0001](decisions/0001-one-uvicorn-worker-per-pod.md) (one worker, sync endpoints), [ADR 0002](decisions/0002-schema-setup-on-startup.md) (schema on startup, advisory lock), [ADR 0003](decisions/0003-integration-tests-against-real-services.md) (real services in tests).

**A trade-off to remember.** `/readyz` borrows a real pool connection. If the pool is exhausted under load, readiness can fail, Kubernetes pulls the pod from the Service, and the load shifts to the remaining pods, which can cascade. That's arguably correct ("I can't serve DB requests right now"), but it's worth watching for in Experiments 1 and 6.

**Interview questions.**
1. *Why are the endpoints `def` and not `async def`?* FastAPI runs `def` endpoints in a threadpool. PBKDF2 is CPU-bound and psycopg's sync API blocks, and either would freeze the event loop inside `async def`. In the threadpool, health checks stay responsive while work runs.
2. *Why separate liveness and readiness?* Liveness answers "should I be restarted?" and must not depend on the database, or a DB outage would make Kubernetes restart every healthy API pod. Readiness answers "should I get traffic?", which does depend on the DB.
3. *Why label metrics with the route template instead of the URL?* Every distinct label value is a new time series in Prometheus memory. `/api/items/1` … `/api/items/10000` would be 10k series per status code; the template is one.

---

## CI: lint, test and scan on every pull request

**What was built.** A GitHub Actions workflow (`.github/workflows/ci.yml`) with three parallel jobs that run on every PR and push to `main`:

| Job | Command | Fails when |
|---|---|---|
| Lint | `make lint` | Ruff finds a lint or formatting issue, or shellcheck, hadolint or actionlint report a problem |
| Test | `make test` | Any of the 14 integration tests fail (real Postgres + Redis via Docker Compose) |
| Scan | `make scan` | Trivy finds a HIGH or CRITICAL vulnerability with a fix available |

`.github/dependabot.yml` opens PRs for outdated pinned versions, which CI then checks.

**How it works.**
- **Same commands locally and in CI.** Each job is one make target, so a failure in CI can be reproduced exactly with the same command on your machine.
- **Tools run in pinned containers.** Ruff lives in the test image (pinned in `requirements-dev.txt`). shellcheck, hadolint, actionlint and Trivy run from images pinned by tag and digest in the Makefile. Nothing needs installing, and versions never drift.
- **Least privilege.** The workflow token can only read the repo, and the only third-party Action (`actions/checkout`) is pinned to a commit SHA. A tag like `@v7` can be moved by whoever controls it; a SHA can't.
- **Scanning without the Docker socket.** `make scan` saves the image to a tarball with `docker save` and Trivy reads the file. Giving a container the Docker socket would give it control of the host.

**What the first run found.**
- Ruff: one unsorted import and three files needing formatting. Fixed with `make format`.
- hadolint: a `COPY` without `WORKDIR`, and `USER root` instead of a numeric UID. Both fixed.
- Trivy: 7 HIGH CVEs (OpenSSL and zstd) in the official `python:3.12.16-slim-trixie` image. Even the newest build of that tag still had them, so the runtime stage now runs `apt-get upgrade`. The scan is clean; the image grew from 248 MB to 265 MB.

**Decisions:** [ADR 0004](decisions/0004-ci-runs-make-targets.md).

**Trade-offs.** `apt-get upgrade` means two builds on different days can contain different package versions. `--ignore-unfixed` lets through vulnerabilities that have no fix yet, because nothing could be done about them. The kind cluster and k6 smoke test join this workflow later.

**Interview questions.**
1. *Why do your CI jobs just call make?* So CI and local runs are identical. If CI fails, I run the same target and see the same error. It also keeps the workflow file short and avoids depending on many third-party Actions.
2. *Why pin Actions to a commit SHA?* A tag is a movable pointer. If an Action's repository is compromised, the attacker can repoint a tag at malicious code, and every workflow using that tag runs it. A SHA always refers to the exact code I reviewed.
3. *Your scan found CVEs in the official Python image. What did you do?* The fixes were already published in Debian, but the official image hadn't been rebuilt yet. I added `apt-get upgrade` to the runtime stage so the image gets the patched packages, re-scanned to confirm it was clean, and documented the trade-off in an ADR.

---

## Phase 2: Kubernetes cluster + Traefik

**What was built.**
- A kind cluster (1 control-plane + 2 workers, Kubernetes v1.37.0), defined in `k8s/cluster/kind-config.yaml`.
- Traefik v3.8.0 installed with Helm, reachable from the laptop at `127.0.0.1:8080`.
- Base manifests in `k8s/base/`: the API (Deployment + Service + Ingress), Postgres (StatefulSet + 1 Gi volume) and Redis, all in the `surge` namespace. `k8s/overlays/exp1-baseline/` is the base unchanged: 1 API pod, no autoscaling.
- Scripts: `cluster-up.sh` (create cluster, install Traefik), `deploy.sh` (Secret from `.env`, apply an overlay with a given image tag, wait for rollouts) and `lib.sh` (shared helpers).
- Make targets: `cluster-up`, `cluster-down`, `build`, `deploy`, `up`, `status`.

**How a request gets in.** `curl localhost:8080` → Docker forwards host port 8080 to port 30080 on the control-plane node container → that's Traefik's NodePort → Traefik matches the `Ingress` rule and sends the request to a ready pod behind the `api` Service.

**How deploys work.**
- `make build` tags the image with the git short SHA (plus `-dirty-<time>` when there are uncommitted changes) and loads it directly into the kind nodes, so no registry is needed. `imagePullPolicy: IfNotPresent` makes Kubernetes use the loaded copy.
- `deploy.sh` writes a small generated kustomization into `.build/` that points at the chosen overlay and sets the image tag. The committed manifests never change per build.
- The Postgres password goes from the gitignored `.env` into a Kubernetes Secret at deploy time. The API's `DATABASE_URL` is assembled from Secret values with `$(VAR)` references, so the password never appears in YAML.
- Every `kubectl` and `helm` call in the scripts passes `--context kind-surge`, so they can't touch any other cluster even if your current context points elsewhere.

**Pod settings that matter later.**
- API CPU request 100m and limit 250m: small on purpose so autoscaling triggers at laptop-scale load.
- A startup probe gives the app up to 60s to reach Postgres before liveness checks begin.
- Readiness uses `/readyz`; liveness uses `/healthz`.
- `preStop` sleeps 5s so Traefik stops routing to a pod before it shuts down.

**Security.** The namespace enforces the "restricted" Pod Security Standard, so Kubernetes rejects any pod that runs as root, can escalate privileges, keeps Linux capabilities or lacks a seccomp profile. All three workloads also run with read-only root filesystems. Only Traefik is exposed, and only on `127.0.0.1`.

**Verified.**
- `curl localhost:8080/api/items/1` returns 200 through Traefik, with `X-Served-By: <pod name>` and the cache going MISS then HIT. Orders, `/api/work`, `/readyz` and `/metrics` all work.
- A root pod is refused by the API server with the list of rules it breaks.
- During a rolling restart of the API, 152 requests, 0 failures.
- Port 8080 is bound to `127.0.0.1` only.
- Idle usage across the 3 nodes: about 1.5 GB RAM and under half a CPU core.

**What broke and how it was fixed.** The first `kind create cluster` failed: the API server never started. Keeping the failed node (`--retain`) and reading the kubelet log showed *"kubelet is configured to not run on a host using cgroup v1"*. Kubernetes 1.35 and later require cgroup v2, the newer Linux mechanism for limiting container resources, but Docker Desktop was running on cgroup v1 because WSL was old (2.4, kernel 5.15). Fix: `wsl --update` (to WSL 3.0.5, kernel 6.18) plus `kernelCommandLine = cgroup_no_v1=all` in `%USERPROFILE%\.wslconfig`, then restarting WSL and Docker. `docker info` then reported cgroup v2 and the cluster came up. The alternatives were rejected: disabling the kubelet's cgroup v1 check would keep running on a deprecated setup, and Kubernetes 1.34 is end-of-life.

Also fixed: shellcheck flagged `kind get clusters | grep -q` under `pipefail`. `grep -q` exits on the first match, which can kill `kind` with SIGPIPE and make the pipeline report failure at random. The scripts now capture the output first and grep a string.

**Decisions:** [ADR 0005](decisions/0005-kind-for-the-local-cluster.md) (kind), [ADR 0006](decisions/0006-traefik-as-ingress-controller.md) (Traefik), [ADR 0007](decisions/0007-restricted-pod-security.md) (restricted Pod Security).

**Interview questions.**
1. *What happens when you delete a pod that's serving traffic?* Kubernetes marks it terminating and removes it from the Service's endpoints. Traefik sees that and stops sending it requests. The pod's `preStop` hook sleeps 5s so in-flight and late-arriving requests still get served, then uvicorn gets SIGTERM and finishes what's in progress. I measured 0 failures in 152 requests during a rolling restart.
2. *Why use a startup probe in addition to liveness and readiness?* On first start the app waits for Postgres and seeds data, which can take a while. Without a startup probe, the liveness probe could kill the pod before it ever finishes starting. The startup probe holds off liveness checks for up to 60s.
3. *How do you keep secrets out of your manifests?* The password lives only in a gitignored `.env`. The deploy script turns it into a Kubernetes Secret at deploy time, and the Deployment references the Secret's keys. The connection string is built from those references, so no manifest in git contains a credential.

**Portability.** To spare other people the cgroup problem, `scripts/check-prereqs.sh` now also checks the cgroup version (with the fix for Windows, Linux or macOS), CPU architecture, whether ports 8080 and 8000 are free (and whether this project is the one using them), and Linux inotify limits. Both host ports can be changed (`make up HOST_PORT=9080`, `make dev API_PORT=9000`). The README has Requirements and Troubleshooting sections.
