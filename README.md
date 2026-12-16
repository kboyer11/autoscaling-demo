[![CI](https://github.com/kboyer11/autoscaling-demo/actions/workflows/ci.yml/badge.svg)](https://github.com/kboyer11/autoscaling-demo/actions/workflows/ci.yml)

A FastAPI service on Kubernetes, load-tested with k6 to measure how well it autoscales. Prometheus and Grafana record each run, and the results are published here.

Status: the API, CI, the Kubernetes deployment, monitoring and the load-test harness are done. Experiments 1 to 3 have run; 4 to 6 are next.

## Experiments

| # | Experiment | Question |
|---|---|---|
| 1 | One fixed pod | How does a single pod fail under load? |
| 2 | HPA on CPU | Does adding pods fix latency, and how long does it take? |
| 3 | Tuned HPA | Can scale-up be made faster? |
| 4 | KEDA on requests/sec | Is scaling on traffic better than scaling on CPU? |
| 5 | Chaos | Does it recover from killed pods without failed requests? |
| 6 | PgBouncer | What happens when more pods overload Postgres? |

## Architecture

```
k6 / curl
   |
   v
127.0.0.1:8080
   |
   v
Traefik (ingress)
   |
   v
API pods (1..N)  ---->  Redis (cache)
   |
   v
PostgreSQL
```

- Traefik spreads requests across all ready API pods. Each response has an X-Served-By header with the pod name.
- The HPA adds or removes API pods based on CPU (KEDA uses requests/sec in Experiment 4).
- Prometheus scrapes the API, and k6 pushes its own metrics to it. Grafana shows pods, latency, errors and CPU over time.

## Stack

| Part | Choice |
|---|---|
| API | Python 3.12, FastAPI, uvicorn |
| Data | PostgreSQL 16, Redis 8 |
| Cluster | kind, Kubernetes 1.37 |
| Ingress | Traefik 3.8 |
| Autoscaling | HPA, KEDA |
| Monitoring | Prometheus, Grafana |
| Load testing | k6 |
| CI | GitHub Actions: lint, tests, image scan |

Pinned versions are in [docs/versions.md](docs/versions.md).

## Requirements

- Docker with 4 CPUs and 8 GB RAM, running on cgroup v2
- kind, kubectl, Helm, k6, make, bash
- Windows: run from WSL 2 with Docker Desktop's WSL integration turned on

Check your setup:

```
bash scripts/check-prereqs.sh
```

## Quickstart

Local, without Kubernetes:

```
make dev
make smoke
make test
make dev-down
```

On Kubernetes:

```
make up
curl -i localhost:8080/api/items/1
make status
make grafana
make exp1
make exp2
make exp3 PROFILE=spike
make exp3-min2 PROFILE=spike
make exp4 PROFILE=spike
make exp5
make exp6-bottleneck
make exp6
make cluster-down
```

`make grafana` prints the dashboard URL. No login is needed to view it.

`make exp1` runs Experiment 1 (about 8 minutes of load) and saves the results to `results/exp1-baseline/<time>/`. Use `make exp1 PROFILE=smoke` for a 1-minute check. `make exp2` adds the autoscaler and takes about 15 minutes, including the wait for pods to scale back down.

Run `make help` for all commands.

## Troubleshooting

Cluster won't start: Docker must use cgroup v2. Check with `docker info --format '{{.CgroupVersion}}'`. On Windows, run `wsl --update`, add this to `%USERPROFILE%\.wslconfig`, then run `wsl --shutdown` and restart Docker Desktop:

```
[wsl2]
kernelCommandLine = cgroup_no_v1=all
```

Port already in use: `make up HOST_PORT=9080`, `make dev API_PORT=9000` or `make grafana GRAFANA_PORT=3001`. Delete an existing cluster first with `make cluster-down`.

"Too many open files" on Linux:

```
sudo sysctl fs.inotify.max_user_watches=524288 fs.inotify.max_user_instances=512
```

## Results

<!-- RESULTS:START -->
No runs yet.
<!-- RESULTS:END -->

## Docs

- [Learning notes](docs/learning-notes.md)
- [Design decisions](docs/decisions/)
- [Pinned versions](docs/versions.md)
