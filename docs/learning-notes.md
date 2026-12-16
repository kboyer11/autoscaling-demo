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

---

## Phase 3: Monitoring

**What was built.**
- metrics-server, which reports each pod's CPU and memory. The HPA reads it in Experiment 2, and it makes `kubectl top` work.
- kube-prometheus-stack in the `monitoring` namespace: Prometheus (stores metrics), Grafana (dashboards), kube-state-metrics (turns Kubernetes objects such as Deployments and HPAs into metrics) and node-exporter (node CPU).
- A ServiceMonitor for the API (`k8s/base/api-servicemonitor.yaml`).
- The "Surge: autoscaling" dashboard (`observability/grafana-dashboard.json`), with 8 panels: API pods, requests/sec by route, latency from the API, latency from k6, error rate, CPU per pod against its request and limit, DB pool, and k6 virtual users.
- Make targets: `monitoring` (install everything, safe to re-run) and `grafana` (port-forward and print the login). `make up` now runs cluster-up, monitoring and deploy in that order.

**How it works.**
- Prometheus pulls metrics: it calls each target's `/metrics` on a schedule ("scraping") and stores the numbers with a timestamp.
- A ServiceMonitor is a Kubernetes object that says "scrape the pods behind this Service, on this port and path". The Prometheus Operator watches ServiceMonitors and rewrites Prometheus's config. When the HPA adds a pod, Prometheus starts scraping it without any change from us.
- The chart normally only picks up ServiceMonitors carrying its own Helm label. `serviceMonitorSelectorNilUsesHelmValues=false` makes it pick up all of them, including ours in `surge`.
- Remote write is the reverse direction: a client pushes metrics to Prometheus. k6 will use it in Phase 4, because a load generator that runs for a few minutes is easier to push from than to scrape.
- Grafana runs a sidecar container that watches for ConfigMaps labeled `grafana_dashboard: "1"` and loads them as dashboards. Our dashboard JSON is in git and shipped as such a ConfigMap, so it's version-controlled and survives Grafana restarts.
- The latency panels use `histogram_quantile` over the API's histogram. The API counts requests into latency buckets (5 ms, 10 ms, ...). Prometheus estimates p95 from how the counts fall across buckets, summed over all pods.

**Security.**
- Dashboards open without a login, read-only. That's fine only because Grafana is reachable solely through a port-forward on 127.0.0.1; on a shared server it would need a login.
- Grafana's admin password, used only to change settings, is random, generated on first install and saved to the gitignored `.env`. It reaches Kubernetes as a Secret through temporary files, so it never appears on a command line, and scripts never print it. The chart's well-known default password is rejected (checked: HTTP 401).
- Grafana and Prometheus have no Ingress. They're reachable only through `kubectl port-forward`, which binds to 127.0.0.1.
- metrics-server's `--kubelet-insecure-tls` is the one TLS-verification bypass in the repo. kind's kubelets use self-signed certificates. It's commented as kind-only.
- The `monitoring` namespace isn't under the "restricted" Pod Security level: node-exporter needs host access to read node CPU. Our own namespace, `surge`, still is.

**Verified.**
- All Prometheus scrape targets report `up`, including the API.
- With light curl traffic, every panel query that should have data returned it: 1 available pod, about 0.9 requests/sec per route, p50 8 ms / p95 34 ms / p99 151 ms, 0% errors, 0.026 cores used against a 0.1 request and 0.25 limit, a DB pool capacity of 10. The HPA and k6 panels are empty until Experiment 2 and Phase 4.
- Without a login, Grafana shows the dashboard but refuses admin actions. The chart's default admin password is rejected (401).
- Re-running `make monitoring` keeps the same password and only updates what changed.
- Idle usage across the 3 nodes: about 2.6 GB RAM (up from 1.5 GB) and about 0.4 CPU cores.

**What broke and how it was fixed.**
- `make grafana` failed with "port 3000 already in use": a container from another project on this machine was publishing 3000. `GRAFANA_PORT` makes the port configurable (`make grafana GRAFANA_PORT=3001`), and `check-prereqs.sh` now checks it with the other ports.
- The error-rate panel showed "No data" instead of 0% when there were no errors at all: no 5xx series exists, so the division had nothing on top. `or vector(0)` fills in a zero.

**Decisions:** [ADR 0008](decisions/0008-kube-prometheus-stack-for-monitoring.md).

**Trade-offs.**
- The API is scraped every 5s rather than 15s, to see short latency spikes during scale-up. That's cheap at 1 to 10 pods.
- Retention is 2 days. Numbers worth keeping are exported to `results/` by the experiment scripts (Phase 4).
- The API's latency only covers time inside the pod. Time spent queued in Traefik or the network only shows in k6's numbers, which is why the dashboard has both.

**Interview questions.**
1. *How does Prometheus find a pod the HPA just created?* Through the ServiceMonitor. It selects the API Service, and Prometheus scrapes every ready pod behind that Service. A new pod joins the Service's endpoints and gets scraped from then on, with no config change.
2. *Why show latency from both the API and k6?* The API measures only the time inside the pod. k6 measures what a user sees, including queueing in Traefik and connection errors that never reach a pod. Under overload the two diverge, and that gap is part of the story.
3. *How do you keep the Grafana password out of git?* It's generated on first install, saved only to the gitignored `.env`, and passed to Kubernetes as a Secret that the chart references with `existingSecret`. The chart's default password isn't used, and I checked that it's rejected.

---

## Phase 4: Load test harness + Experiment 1

**What was built.**
- `loadtest/scenario.js`, the k6 load test used by every experiment. Each simulated user ("virtual user", VU) repeatedly sends one request and waits 3 to 7 seconds. The mix is about 70% `/api/work` (CPU), 20% item reads, 10% orders.
- Three load profiles in `loadtest/profiles/`: `smoke` (5 VUs, 1 minute), `standard` (ramps to 300 VUs over 8 minutes) and `heavy` (600 VUs, 12 minutes). Each passes only if p95 latency stays under 500 ms and under 1% of requests fail.
- `scripts/run-experiment.sh` runs an experiment end to end: deploy the overlay, port-forward Prometheus, run k6, wait for scale-down if there's an autoscaler, query Prometheus, and save everything to `results/<overlay>/<UTC time>/`.
- `scripts/query-prometheus.py` pulls the headline numbers for the run's time window: peak and minimum pods, requests/sec, latency, 5xx rate, CPU, DB pool waits, restarts.
- `make exp1`. The `PROFILE` variable picks the load (default `standard`).

**How it works.**
- k6 runs on the laptop and sends traffic through Traefik at `localhost:8080`. The script refuses any other host, because load-testing something you don't own is an attack.
- While running, k6 pushes its own metrics (latency percentiles, VUs, failures) to Prometheus with remote write, tagged with a run id. That fills the dashboard's k6 panels.
- Each run folder holds k6's `summary.json` and `summary.html`, `prom-metrics.json` from Prometheus, `run-meta.json` with the conditions (image, git commit, Docker CPUs, k6 on the same host) and `notes.md` for the write-up. Runs are never overwritten. A run that fails its thresholds is still saved, and then the script exits with an error.
- Two views of latency: k6 measures what a user sees. The API's histogram measures only time inside the pod. They disagree under overload, and that's useful.

**Sizing.** With 3 to 7 seconds of think time, 300 VUs send about 55 to 60 requests/sec. A saturated pod at its 0.25 CPU limit serves about 16 requests/sec of this mix (measured in the rerun below), so the peak is about 3.5 times one pod, well within 10 pods. The first estimate, 8 to 10 requests/sec from a low-load smoke run, was too low and is corrected in ADR 0009. See [ADR 0009](decisions/0009-load-test-design.md).

**Experiment 1 result** (`results/exp1-baseline/20261209T002821Z/`, one pod, standard profile):
- Both thresholds failed. 56.24% of 10,294 requests failed, and p95 was 14.6 s.
- The pod saturated at about 60 to 90 VUs: peak CPU 0.238 of its 0.25 limit, 11.7 requests/sec served at most.
- 5,671 responses were 503s from Traefik because no pod was ready, and 118 were 502s. Only 4,505 requests got a real answer.
- The pod was restarted 5 times, and ended in CrashLoopBackOff after the load stopped.

**What broke and how it was found: the liveness-probe death spiral.** The pod didn't just get slow. The overloaded pod couldn't answer its health checks in time. The readiness probe (3 s timeout) failed first, so Traefik stopped sending it traffic and returned 503s. Then the liveness probe (2 s timeout, 3 failures in a row) failed, so the kubelet decided the pod was dead and restarted it. The restarted pod came straight back into the same flood and was killed again. After each restart Kubernetes waits longer before the next one (that's CrashLoopBackOff), so the pod spent more and more time down. The pod was busy, not broken, and restarting it threw away work and left no pod at all.

The likely cause is a hypothesis, not yet tested: `/healthz` and `/readyz` are plain `def` endpoints, so they queue for the same thread pool as the CPU-heavy work requests. With 36 requests ahead of them, they can't answer within the timeout. [ADR 0010](decisions/0010-health-checks-under-overload.md) (proposed) lists the fixes. After the chosen fix, Experiment 1 is rerun, and this first run is kept as the "before".

Also found:
- k6 2.4 warns that its Prometheus output is deprecated and will be removed in k6 v3. It still works in the pinned version. The move to OpenTelemetry is planned in ADR 0009.
- k6's median latency (8.4 ms) looked healthy during a meltdown, because most failures were instant 503s. Percentiles over all requests mix successes and failures, so the error rate always has to be read next to latency.
- Prometheus's request count runs about 10% high on short runs: `increase()` extrapolates to the window edges. k6's count is the exact one.

**Decisions:** [ADR 0009](decisions/0009-load-test-design.md) (load test design), [ADR 0010](decisions/0010-health-checks-under-overload.md) (health checks under overload, proposed).

**Trade-offs.**
- k6 shares the laptop's CPU with the cluster. Every run records that.
- This machine gives Docker 22 CPUs, more than the 4 CPU budget. The API pod is capped at 0.25 CPU, so its capacity doesn't change, but the rest of the stack had more room than a 4 CPU machine would give it.
- Simulated users wait for each response before sending the next request. When the API slows down, the request rate drops with it, so overload shows up more in latency and errors than in requests/sec.

**Interview questions.**
1. *What happened when one pod got 3.5 times more traffic than it could handle?* Latency rose to about 15 seconds at p95, then the health checks timed out. Readiness took the pod out of the load balancer, so most requests got 503s, and liveness made Kubernetes restart it 5 times. 56% of requests failed. Restarting a busy pod made things worse, not better.
2. *What's the difference between a liveness and a readiness probe, and how should they behave under load?* Readiness decides whether a pod gets traffic. Failing it under overload is reasonable when other pods can take over. Liveness decides whether to restart the container, so it should only fail when the process is truly stuck. A liveness check that queues behind real work turns "slow" into "restarting".
3. *Why is k6's p50 of 8 ms misleading here?* Over half the requests failed instantly with a 503, and those fast failures pull the median down. Latency has to be read with the error rate, or split into successful and failed requests.

---

## Phase 4 follow-up: health checks under overload

**What changed.** Two changes, from [ADR 0010](decisions/0010-health-checks-under-overload.md):
- `/healthz` is now `async def`, so it runs on the event loop instead of waiting for a thread.
- The liveness probe tolerates a busy pod: 5 s timeout instead of 2 s, and 6 failures in a row instead of 3.

A test checks that `/healthz` stays async.

**Why it works.** FastAPI runs plain `def` endpoints on a thread pool, so they don't block the event loop. The CPU-heavy `/api/work` requests were filling that pool, and `/healthz` had to wait in line behind them. As an `async def` it runs on the event loop directly, which stays responsive while the work runs in threads. That only holds while the endpoint does no blocking work, and `/healthz` does none.

**Result.** Experiment 1 rerun with only this change (`results/exp1-baseline/20261209T005755Z/`):
- Restarts went from 5 to 0. Liveness never failed.
- Failed requests went from 56.24% to 30.56%, and requests answered from 4,505 to 6,607.
- Peak requests/sec served went from 11.7 to 18.7. The first run's number was low because the pod kept restarting.
- After the run the pod was Ready, not in CrashLoopBackOff.
- Readiness still timed out 25 times. `/readyz` checks Postgres and Redis, so it stays a sync endpoint, and it waits for a thread like any request. With one pod that still means no pod at all, which caused the remaining 2,891 503s. With several pods, dropping the overloaded one is the right behavior. Experiment 2 will show it.

This rerun is the Experiment 1 baseline from now on. The first run is kept as the "before".

**Also corrected.** One pod serves about 16 requests/sec at saturation, not the 8 to 10 estimated earlier. The first run never got to show it.

**Interview question.**
- *Your liveness probe was killing healthy pods. How did you find and fix it?* The kubelet events said "failed liveness probe, will be restarted" during load, while the container logs showed a clean shutdown, not a crash. The health endpoint was a sync handler, so it queued behind CPU-heavy requests for a thread. I made it async, gave liveness more slack, and reran the same load test: restarts went from 5 to 0, and failed requests from 56% to 31%.

---

## Phase 5: Experiment 2, HPA on CPU

**What was built.**
- `k8s/overlays/exp2-hpa-cpu/`: the baseline plus a HorizontalPodAutoscaler (HPA) that keeps the API between 1 and 10 pods, aiming for 60% average CPU. Scaling behavior is left at Kubernetes' defaults, on purpose.
- `make exp2`, the same load as Experiment 1.
- `deploy.sh` now deletes a leftover HPA when the chosen overlay has none, and `query-prometheus.py` records the most pods the HPA asked for.

**How it works.**
- An HPA is a controller that adjusts a Deployment's replica count. Every 15 s it reads each pod's CPU from metrics-server and computes `desired = current pods × current CPU% / target CPU%`.
- CPU% is measured against the pod's CPU request (100m). So 60% means 60m, and a pod can still burst to its 250m limit while new pods start. That headroom is why the requests were set small.
- Default behavior: scale up immediately, by up to double or 4 pods every 15 s, whichever is more. Scale down only after usage has been lower for 5 minutes (the "stabilization window"), so a brief lull doesn't remove pods that are about to be needed again.
- The overlay removes `replicas` from the Deployment. Otherwise every `kubectl apply` would reset a scaled-up Deployment to 1.

**Result** (`results/exp2-hpa-cpu/20261209T012342Z/`, against the Experiment 1 baseline):

| | Exp 1 (1 pod) | Exp 2 (HPA) |
|---|---|---|
| Failed requests | 30.56% | 0.00% |
| k6 p95 / p99 | 12.6 s / 15.0 s | 0.23 s / 1.65 s |
| Requests served | 9,515 | 16,424 |
| Peak requests/sec served | 18.7 | 61.4 |
| Pods | 1 | 1 to 10 |

Both thresholds passed. The HPA went 1, 2, 4, 6, 8, 10 over about 2.5 minutes. Each new pod took 15 to 30 s from "wanted" to "ready". CPU stayed above target (69-94%) for the whole ramp, so the HPA was always catching up, but the pods' burst headroom covered the gap. Pods returned to 1 within 315 s of the load ending, about the 5-minute window plus a sampling interval.

**What broke or surprised.**
- Two mistakes in the overlay, caught before the run:
  - The HPA was created in the `default` namespace, because the base's `namespace: surge` doesn't apply to files the overlay adds. It showed `<unknown>` CPU because it pointed at a Deployment that doesn't exist there. Fixed by setting the namespace in the overlay.
  - `kubectl apply` never deletes objects, so rerunning Experiment 1 after this one would have quietly kept autoscaling. `deploy.sh` now removes the HPA when the overlay has none (tested).
- Postgres ran out of connections at 10 pods. Each pod keeps a pool of 10 connections, and 10 × 10 = 100, which is Postgres's default `max_connections`, with 3 reserved for admins. From the 9th pod on, Postgres logged "too many clients already" about 18 times a minute. No request had to wait for a connection, so the result didn't change, but this is the database ceiling that Experiment 6 is about, and it's already here at 10 pods.
- The worst latency came at full size, not during the ramp. At peak load with 10 pods, the API's 30 s p95 jumped to 2 s for about 30 s, on every pod at once, and worst on the database and cache routes. Pod CPU was well under its limit. The cause isn't determined. A shared dependency (Postgres, Redis) or the host itself are the suspects.
- k6's latency in Prometheus is a running total. k6 computes its p95 over the whole test so far, so its panel never showed that 2 s spike (it stayed under 0.27 s). The dashboard panel now says so. The API's own histogram gives the per-moment picture.

**Decisions:** [ADR 0011](decisions/0011-hpa-on-cpu-with-defaults.md).

**Trade-offs.**
- The 10-pod cap held only because pods could burst past their request. At peak the HPA would have wanted about 15 pods.
- Scale-down takes over 5 minutes, which is wasted capacity in a lab but protects against flapping in production.
- Pods are counted against a 4 CPU budget: 10 × 250m = 2.5 CPUs at their limits. Actual peak use across the whole cluster was 1.27 cores and 2.8 GiB of memory.

**Interview questions.**
1. *How does the HPA decide how many pods to run?* It compares the average CPU use (relative to each pod's request) with the target and scales proportionally: at 90% average against a 60% target, it wants 1.5 times the current pods. It scales up right away but waits 5 minutes before scaling down.
2. *Why did latency stay low even though CPU was above target the whole time?* The target is relative to the request (100m), but each pod can burst to 250m. So "above target" still left room, and the extra pods arrived before any pod hit its limit. If request and limit were equal, the same lag would have shown up as latency.
3. *What would happen if you raised the max from 10 to 20 pods?* Each pod opens 10 database connections, so 20 pods would want 200 against Postgres's 100. Some pods couldn't get connections, and requests would wait or fail. The fix is a connection pooler like PgBouncer, or smaller pools, which is Experiment 6.

---

## Phase 6: Experiment 3, faster scaling

**What was built.**
- `k8s/overlays/exp3-hpa-tuned/`, built on the Experiment 2 overlay with two changes:
  - CPU target 60% → 40%
  - faster probes: startup every 1 s, readiness every 2 s
- A `spike` load profile: 0 to 300 VUs in 1 minute, then hold.
- `make exp3`.

**Why the plan changed.** The plan said to tune the HPA's scale-up rules to "allow doubling every 15 s, no stabilization". Those are already Kubernetes' defaults, and Experiment 2 never hit them: it added pods as fast as the CPU readings justified. Writing the defaults out as "tuned" would have changed nothing. So Experiment 3 changes what actually sets the speed:
- when scaling starts: the target
- how soon a new pod takes traffic: the probes

The standard profile ramps too gently to show scaling speed (Experiment 2's p95 stayed under 0.2 s throughout its ramp), so Experiments 2 and 3 were compared on a new spike profile. See [ADR 0012](decisions/0012-tune-target-and-probes-not-scale-up-policy.md).

**Measured along the way.**
- A new pod is Ready 6 to 8 s after creation when the cluster is idle.
- Most of that is Python importing FastAPI and psycopg: about 1 s of CPU, stretched to 4 to 6 s by the 0.25 CPU limit (5.6 s at 0.25 CPU, 0.98 s at 1 CPU).
- Raising the limit would make startup faster but would also change each pod's serving capacity, so it wasn't done.

**Result** (spike profile, one run each):

| | Exp 2 (60%, default probes) | Exp 3 (40%, fast probes) |
|---|---|---|
| k6 p95 / p99 / max | 414 ms / 1,381 ms / 3.3 s | 201 ms / 2,955 ms / 6.2 s |
| Ramp seconds with API p95 > 0.5 s | about 60 | about 30 |
| All 10 pods ready | t=90 s | t=75 s |
| Failed requests | 0% | 0% |

Capacity arrived sooner, p95 halved, and the painful part of the ramp was about half as long. Both runs hit the 10-pod cap, so peak cost was the same. With the lower target, pods stayed at 10 a bit longer after the load.

**What broke or surprised: the database became the slow part.** Right after the last pods joined, the orders and items routes hit about 4.9 s p99 on every pod at once, while `/api/work` stayed at 1 s. No request was waiting for a pool connection. Postgres's CPU jumped about 5×, and it was throttled at its 0.5 CPU limit in 27% of periods. The earlier mid-run spike in Experiment 2's standard run shows the same Postgres throttling.

The likely trigger is nine new pods starting within about 40 s. Each one runs the 10,000-row seed query at startup and opens 10 connections, about 2 s of Postgres CPU in total. Faster scaling starts pods closer together, which concentrates that load. This is a strong correlation, not a proof. The obvious test is to skip the seed query when the data already exists and rerun.

So the tail got worse (p99 1.4 s → 3.0 s). With one run each, p99 and max are noisy, and the comparison is suggestive rather than conclusive.

**Decisions:** [ADR 0012](decisions/0012-tune-target-and-probes-not-scale-up-policy.md).

**Trade-offs.**
- A lower target means more pods for the same load. Here both runs hit the cap, so the extra cost only showed as a slower scale-down.
- Faster readiness checks also drop an overloaded pod a bit sooner. That's why failureThreshold went from 2 to 4: an overloaded pod is still dropped after about the same time (8 s vs 10 s).
- The real limit on scaling speed was Python's startup under a small CPU limit, plus a database that has to absorb every new pod's startup work.

**Interview questions.**
1. *You were asked to tune the HPA's scale-up policy. What did you do?* I checked what it was limited by first. The defaults already allow doubling every 15 s with no delay, and the HPA never hit that limit, so tuning it would have been a no-op. I changed the target (when scaling starts) and the probes (how fast new pods take traffic), and wrote down why.
2. *Scaling got faster but p99 got worse. Why?* Pods arrived closer together, and each one does startup work against Postgres: a seed query and 10 new connections. Postgres, at its CPU limit, got throttled, and every pod's database requests slowed at once. Scaling the API concentrates load on the shared dependency.
3. *Why compare on a new profile instead of the standard one?* The standard ramp was gentle enough that Experiment 2 never fell behind during it, so faster scaling had nothing to improve. A spike puts scaling speed on the critical path. Both experiments ran on it with the same image, so the comparison is fair.

---

## Phase 6 follow-up: the seed query and minReplicas 2

**What was built.**
- The startup seed is skipped when the data already exists: two quick lookups instead of a 10,000-row `INSERT ... ON CONFLICT` that cost about 220 ms of Postgres CPU per pod ([ADR 0013](decisions/0013-skip-seed-when-data-exists.md)).
- `k8s/overlays/exp3-min2/`: Experiment 3 with `minReplicas: 2`, and `make exp3-min2`.
- `query-prometheus.py` records `avg_pods`, the average pods during a run, as a cost figure.
- The runner waits until API pods are at least 5 minutes old before starting the load ([ADR 0014](decisions/0014-runs-start-with-settled-pods.md)).

**How it works.**
- The HPA skips the CPU of a pod that is younger than 5 minutes and not ready, so startup spikes don't trigger scaling. A single overloaded pod also goes unready on and off, and if it's young, the HPA has nothing to measure and stays at 1.

**Result** (spike profile, one run each, same image):

| | Exp 3, min 1 | Exp 3, min 2 |
|---|---|---|
| Failed requests | 0.28% | 0.00% |
| k6 p95 / p99 / max | 576 ms / 5,802 ms / 10.6 s | 193 ms / 702 ms / 2.4 s |
| Fewest pods ready | 0 | 2 |
| Average pods during the run | 8.17 | 8.61 |
| Pods when idle | 1 | 2 |

- With the seed skipped, Postgres stayed at 0.07 cores and at most 3% throttled while nine pods started, against 0.12 cores and 21% in the first Experiment 3 run. p99 after all pods were ready stayed under 1 s. That supports the seed explanation.
- The minimum of 2 removed the worst of the ramp. The HPA reacted at the same moment in both runs, but one pod dropped out of rotation before help arrived and two didn't. It cost about 5% more pod-time during the run, and double the API's idle footprint.

**What broke or surprised.**
- The first rerun of Experiment 3 couldn't scale for 4.5 minutes: 31.5% of requests failed. The runner had just deployed a new image, the single pod was a minute old, it flapped under the spike, and the HPA's 5-minute rule meant it never got a CPU reading. Its events said so: "did not receive metrics for targeted pods (pods might be unready)". The first Experiment 3 run escaped this by scaling at t=30, before the pod started flapping. The fix was to start every run from pods older than 5 minutes.
- The first `minReplicas: 2` run had a 35 s stall where k6's metrics and node CPU samples stopped but Prometheus's targets stayed up. It caused a 37 s max. The cause wasn't found, so the run was kept and repeated.
- Even with settled pods, when the HPA scales varies by up to 15 s between runs, depending on when metrics-server's CPU sample lands. At t=30 one run read 165% and the other read 8% with the pod in the same state.

**Decisions:** [ADR 0013](decisions/0013-skip-seed-when-data-exists.md), [ADR 0014](decisions/0014-runs-start-with-settled-pods.md).

**Interview questions.**
1. *How did you confirm the database was the cause of the p99 burst?* I removed the suspected cause, the seed query every new pod ran, and reran the same experiment. Postgres's CPU during scale-up dropped from 0.12 to 0.07 cores, throttling from 21% to 3%, and p99 after scale-up from 1.9 s to under 1 s. One run each, so it supports the explanation rather than proving it.
2. *Why did the HPA sit at one pod while that pod was at 200% CPU?* For 5 minutes after a pod starts, the HPA ignores its CPU whenever it isn't ready, so startup spikes don't cause scaling. The overloaded pod kept failing readiness, so the HPA had no data at all. A minimum of 2 pods, or starting from settled pods, avoids it.
3. *Is minReplicas 2 worth it?* For a spiky service, yes: it was the difference between dropping requests and not, for about 5% more pod-time under load. The real cost is the idle baseline, which doubles. For a service with gentle ramps, one pod is enough, as Experiment 2's standard run showed.

---

## Phase 7: Experiment 4, KEDA on requests/sec

**What was built.**
- KEDA, installed with Helm into namespace `keda` (`make keda`, also part of `make up`).
- `k8s/overlays/exp4-keda-rps/`: Experiment 3 with our CPU HPA deleted and a KEDA ScaledObject that scales on requests/sec read from Prometheus, 8 per pod, 1 to 10 pods.
- `make exp4`. `deploy.sh` now removes whichever autoscaler (HPA or ScaledObject) the chosen overlay doesn't use, before applying.

**How it works.**
- KEDA is an operator. For each ScaledObject it creates an ordinary HPA (`keda-hpa-api`) and serves that HPA an external metric: here, the result of a Prometheus query.
- The HPA treats the metric as an average per pod: pods wanted = total requests/sec ÷ 8, rounded up. Scale-up and scale-down behavior are the usual HPA defaults.
- Two HPAs on one Deployment fight, so the overlay deletes ours. KEDA's admission webhook backs that up: it refuses a ScaledObject while another HPA targets the Deployment (tested).

**Result** (one run each):

| | Exp 3, CPU (spike) | Exp 4, RPS (spike) | Exp 2, CPU (standard) | Exp 4, RPS (standard) |
|---|---|---|---|---|
| Failed | 0.28% | 0.55% | 0.00% | 0.00% |
| k6 p95 / p99 | 576 ms / 5.8 s | 2,789 ms / 8.4 s | 232 ms / 1.65 s | 109 ms / 228 ms |
| Peak pods | 10 | 8 | 10 | 8 |

- On the gradual standard ramp, pods followed traffic one step at a time and the run used 8 pods instead of 10 with the best latency so far.
- On the spike it was slower than CPU and failed the p95 threshold.

**What broke or surprised: the signal is capped by capacity.** The query counts requests the API *answered*. A saturated pod answers about 17 req/s no matter how many are waiting, so with 300 VUs arriving the HPA saw 17 and asked for 3 pods. Three pods answered 29, so it asked for 4, then 6, then 8. Each step had to arrive before the next could be seen. When a pod dropped out of rotation, the measured rate fell, so the signal pointed down at the worst moment. CPU doesn't have this problem: one overloaded pod at 250% of its request already asks for 7 pods.

Also: KEDA 2.21.1 isn't tested on Kubernetes 1.37 and says so in its log. It worked. On first install the operator restarts once by design, after writing its webhook certificates.

**Decisions:** [ADR 0015](decisions/0015-keda-on-requests-per-second.md).

**Trade-offs.**
- Fewer pods for the same steady latency (8 vs 10), in exchange for a slower reaction to sudden spikes.
- Scaling now depends on Prometheus. With no `fallback` set, a Prometheus outage freezes the pod count.
- No scale to zero: the API is its own metric source, so with no pods there's nothing to count.

**Interview questions.**
1. *Why scale on requests/sec instead of CPU?* It's the thing that actually changes when users arrive, and when each request costs about the same, it maps straight to "how many pods do I need". Here it gave the same steady latency with 2 fewer pods.
2. *Then why was it worse on the spike?* Because it measured requests served, not requests arriving. Served traffic can't exceed what the current pods can handle, so under overload the signal reports capacity, not demand, and scaling climbs a staircase. A metric that keeps rising under saturation, like requests in flight per pod or arrivals at the ingress, avoids that.
3. *Could you scale this API to zero with KEDA?* Not with this trigger. The metric comes from the API pods, so at zero pods there's no traffic to see and nothing wakes it up. You'd need a signal from in front of the service (the ingress, or KEDA's HTTP add-on, which holds requests during a cold start), and you'd accept the first requests waiting 6-8 s for a pod to start.

---

## Phase 8: Experiment 5, chaos

**What was built.**
- `scripts/chaos.sh`: deletes a random ready API pod every 20 s, gracefully, for a bounded time. It skips a kill when only one pod is ready (`--keep-one`, on by default) and logs every kill and skip. It only ever touches namespace `surge` on `kind-surge`.
- `CHAOS=1` in `run-experiment.sh` runs chaos alongside k6, saves `chaos-log.txt`, and records the counts in `run-meta.json`.
- `query-prometheus.py` now also records k6's failed requests, split by HTTP status and error code.
- `k8s/overlays/exp5-chaos/`, identical to Experiment 3, and `make exp5`.

**How it works.**
- Deleting a pod starts a sequence. The pod is removed from the Service's endpoints, so Traefik stops sending it new requests. Meanwhile preStop sleeps 5 s, to cover the moment before Traefik notices. Then the app gets SIGTERM, and uvicorn finishes the requests it already has (up to 20 s) before exiting. The Deployment starts a replacement right away.
- Failures are counted at k6, the client. A request that dies with its pod never reaches the API's own metrics, so only the client sees it.

**Result** (standard profile, same image, control run just before):

| | Control | Chaos |
|---|---|---|
| Pods deleted | 0 | 18 |
| Failed requests | 0 of 16,616 | 0 of 16,488 |
| k6 p95 / p99 / max | 160 ms / 207 ms / 0.9 s | 248 ms / 1,493 ms / 4.8 s |
| 10 pods ready at | t=150 | t=210 |

No request failed. The cost showed up as latency, mostly during the ramp.

**What broke or surprised.**
- Chaos blinded the autoscaler. With 2 pods and one deleted every 20 s, both pods were soon replacements under 5 minutes old. The HPA ignores CPU from young pods that aren't ready, so it logged "did not receive metrics for targeted pods" and stayed at 2 pods for about 45 s while traffic grew. Those two pods hit 2.1 s p95. It's the same 5-minute rule as in the Experiment 3 follow-up.
- Deleting the only pod is an outage. In a manual test with keep-one off, 18 of 78 requests got 503 for about 9 s. The terminating pod leaves Traefik's endpoints at once, so preStop can't help when there is no other pod. That's why keep-one is the default.
- Grafana stopped loading after Docker Desktop restarted. It sat at its 500m CPU limit, its internal saves timed out and retried forever, and pages took 10-30 s. Raising the limit to 1 CPU let it finish starting; afterwards it idles at 20-40m. The chart's ~25 unused default dashboards were also turned off, to cut its startup work.

**Decisions:** [ADR 0016](decisions/0016-chaos-experiment-design.md).

**Trade-offs.**
- Graceful deletes test the common case (drains, rollouts, scale-down), not crashes. A force-kill would show requests in flight being dropped, which is a different experiment.
- Keep-one makes the experiment about losing a replica, not losing the service.

**Interview questions.**
1. *Why did killing 18 pods under load fail zero requests?* Each deleted pod was removed from the load balancer first, kept serving for 5 s (preStop) while that took effect, then finished its in-flight requests before exiting. New pods only joined once their readiness check passed. Every request either went to a healthy pod or was finished by the dying one.
2. *What does preStop actually fix?* A race. When a pod is deleted, removing it from the endpoints and sending it SIGTERM happen in parallel. Without the sleep, the app could stop accepting connections while the ingress still sends it traffic, and those requests would fail. The sleep gives the ingress time to update first.
3. *Chaos didn't cause errors, so why did latency get worse?* It interfered with autoscaling. Replacement pods are new, and for its first 5 minutes the HPA ignores a pod's CPU while the pod isn't ready. With two pods both being replaced, it had no reading and didn't scale, so two pods carried a growing load. A higher minimum, or scaling on something other than CPU, avoids that.

## Phase 9: Experiment 6, database bottleneck and PgBouncer

**What was built.**
- `k8s/overlays/exp6-db-bottleneck/`: Experiment 3 with Postgres `max_connections=50`, so 10 pods × a pool of 10 exceed it. `make exp6-bottleneck`.
- `k8s/overlays/exp6-pgbouncer/`: the same, plus one PgBouncer Deployment and Service in transaction mode, with the API's `DATABASE_URL` pointed at it. `make exp6`.
- `pgbouncer/Dockerfile`: Alpine 3.25.1 with Alpine's PgBouncer 1.26.1 package, non-root, read-only root filesystem. `make build` builds and loads it next to the API image.
- `run-experiment.sh` records Postgres "too many clients" refusals during the run and open client connections at the end. `deploy.sh` removes PgBouncer when an overlay doesn't use it.
- Startup schema setup now takes `pg_advisory_xact_lock` inside one transaction instead of a session lock.

**How it works.**
- Without PgBouncer, every pod holds 10 open connections to Postgres all the time, even when idle. Pods × 10 must stay under `max_connections`.
- PgBouncer sits in between and accepts all of those client connections. In transaction mode it holds at most 20 real connections to Postgres and lends one to a client only while a transaction runs, then takes it back. Most of the time a pod's connections are idle, so 20 is plenty.
- The password file PgBouncer needs is generated at startup from the existing Postgres Secret into a memory-backed volume, so the credential never sits in the image or the ConfigMap.

**Result** (standard profile, same image):

| | Bottleneck (limit 50) | PgBouncer run 1 | PgBouncer run 2 |
|---|---|---|---|
| Pods wanted / ready at peak | 10 / 6 | 10 / 10 | 10 / 10 |
| API restarts | 20.9 | 0 | 0 |
| Postgres refusals | 913 | 0 | 0 |
| Failed requests | 0 of 16,244 | 2 of 15,713 | 0 of 16,733 |
| k6 p95 / p99 | 654 / 1,915 ms | 1,455 / 4,475 ms | 112 / 188 ms |

Without PgBouncer, the HPA asked for 10 pods but only 6 got connections; the other 4 crash-looped. With PgBouncer, all 10 became ready.

**What broke or surprised.**
- The first PgBouncer deploy logged in as the literal text `$(POSTGRES_USER)`. Kubernetes only expands `$(VAR)` from variables defined earlier in the env list, and the strategic-merge patch moved `DATABASE_URL` to the top. A JSON patch that replaces the value in place, with a `test` op that checks it's the right entry, fixed it.
- Switching to PgBouncer deadlocked. The bottleneck run left 10 pods, and the old ones still held all 50 Postgres slots, so PgBouncer couldn't open server connections and the new pods never became ready. The rollout timed out. Capping the HPA at 1 pod drained the old pods. Lesson: moving to a pooler needs free connections during the switch.
- The HPA didn't scale down after the bottleneck run: 10 pods at 4% CPU. Most likely the crash-looping pods, which report no metrics, blocked it, because the HPA assumes missing metrics mean 100% when scaling down.
- PgBouncer run 1 had a 45 s stall at full load that slowed every route, even Redis-only reads, while PgBouncer used 0.01 cores and Postgres 0.03. CPU pressure on the kind nodes jumped to 0.68 with Kubernetes using about 2 of 22 CPUs, which points to the host. I ran it again and kept both runs; run 2 had no stall.

**Decisions:** [ADR 0017](decisions/0017-pgbouncer-for-the-connection-ceiling.md). [ADR 0002](decisions/0002-schema-setup-on-startup.md) now notes the transaction-level lock.

**Trade-offs.**
- One PgBouncer replica is a single point of failure. Two would fix it at the cost of 20 more server connections.
- Transaction mode rules out session features: session advisory locks, plain `SET`, `LISTEN`, and temp tables across transactions.
- The image is built in-repo because there's no official one, which means tracking Alpine's package updates.

**Interview questions.**
1. *Why did adding API pods make things worse instead of better?* Every pod opens its own fixed pool of database connections. The API scales out, but Postgres has a fixed connection limit, so past 5 pods new pods couldn't connect at startup and crash-looped. The autoscaler kept asking for capacity the database couldn't accept.
2. *Why PgBouncer instead of raising `max_connections`?* Raising it moves the ceiling but doesn't remove it, and each Postgres connection is a process with its own memory. A pooler decouples the two numbers: clients can open as many connections as they like, and Postgres sees only about as many as there are transactions running at once.
3. *What changes in the app when you put a transaction-mode pooler in front of Postgres?* Anything tied to a session breaks, because consecutive statements can run on different server connections. Here the startup lock had to become a transaction-level advisory lock. Prepared statements needed PgBouncer's `max_prepared_statements`, which tracks them so the driver can keep using them.
