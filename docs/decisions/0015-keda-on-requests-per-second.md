# 0015: Experiment 4 scales on requests/sec with KEDA

**Status:** accepted (Phase 7)

## Context
Experiments 2 and 3 scale on CPU, which is an indirect signal: metrics-server samples it, the HPA reads it every 15 s, and in Experiment 3 one run read 8% CPU from a pod that was already at 2.4 s p95. The load test changes requests/sec directly, so the plan is to scale on that and compare.

The API already exports `http_requests_total` and Prometheus scrapes it every 5 s.

## Decision
- Install KEDA (chart 2.21.1) and add a ScaledObject with a Prometheus trigger:
  - query `sum(rate(http_requests_total{namespace="surge", job="api", route=~"/api/.*"}[30s]))`: requests answered per second, all pods, /api routes only so probes and scrapes don't count
  - threshold 8 req/s per pod: about half of the 16 req/s one pod handled in Experiment 1, leaving room for traffic to double while new pods start
  - 1 to 10 pods, the same as Experiments 2 and 3
- The overlay builds on Experiment 3 (same probes) and deletes our HPA. KEDA creates its own (`keda-hpa-api`), with the default scaling behavior, so the signal is the only change.
- `deploy.sh` removes whichever autoscaler the overlay doesn't use before applying. KEDA's admission webhook rejects a ScaledObject while another HPA targets the Deployment, and apply alone never deletes.

## Alternatives considered
- Prometheus Adapter plus a plain HPA on a custom metric: no extra operator, but adapter rules are harder to read than one ScaledObject, and the plan names KEDA.
- Scale to zero (`minReplicaCount: 0`): the metric comes from the API itself, so with no pod there are no requests to count and nothing would wake it. It would need a signal from in front of the API (Traefik's metrics or KEDA's HTTP add-on), and the first requests would wait for a cold start (6-8 s). Not worth it for an API that should answer at once.
- A `fallback` replica count for when Prometheus is unreachable: worth having in production. Left out so this experiment changes only the signal; Experiment 5 (chaos) is the place to test failures.

## Result
Spike profile (`results/exp4-keda-rps/20261211T205610Z/`) against Experiment 3 on the same app code (`results/exp3-hpa-tuned/20261210T034150Z/`):

| | Exp 3 (CPU) | Exp 4 (RPS) |
|---|---|---|
| k6 failed | 0.28% | 0.55% |
| k6 p95 / p99 | 576 ms / 5,802 ms | 2,789 ms / 8,378 ms |
| First scale-up | t=45 | t=60 |
| Peak / average pods | 10 / 8.17 | 8 / 6.25 |

Standard profile (`results/exp4-keda-rps/20261211T210722Z/`) against Experiment 2 (`results/exp2-hpa-cpu/20261209T012342Z/`, which also differs in target, probes and image):

| | Exp 2 (CPU) | Exp 4 (RPS) |
|---|---|---|
| k6 failed | 0.00% | 0.00% |
| k6 p95 / p99 | 232 ms / 1,650 ms | 109 ms / 228 ms |
| Peak pods | 10 | 8 |

## When RPS beats CPU, and when it doesn't
- Gradual ramp: pods followed traffic step by step (1, 2, 3, 4, 5, 6, 8) and the run used 8 pods instead of 10, with the best latency of any standard run. When the service keeps up, the rate it serves is the demand, and requests/sec maps directly to "how many pods".
- Sudden spike: worse than CPU. The metric counts requests answered, and a saturated pod answers at most about 17 req/s however many are waiting. The HPA could only add capacity in steps (1, 3, 4, 6, 8) as each step raised the measured rate. When a pod dropped out of rotation, the signal fell, which is backwards.
- RPS also assumes requests cost about the same. Here the route mix is fixed. With a mix of cheap cache hits and heavy `/api/work` calls, the same rate could mean very different load, and CPU would be the better signal.

## Consequences
- One more operator in the cluster (three small pods in `keda`, about 1-25m CPU and 9-30 MiB each, measured).
- Scaling now depends on Prometheus being up. Without a fallback, a Prometheus outage freezes the pod count.
- KEDA 2.21.1 isn't tested upstream on Kubernetes 1.37 (it logs a warning). It worked in both runs.
- A demand signal that keeps rising under saturation (requests in flight per pod, or arrivals at Traefik) would likely fix the spike case. Not part of this experiment.
