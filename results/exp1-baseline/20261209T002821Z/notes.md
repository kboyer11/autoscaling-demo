# exp1-baseline / 20261209T002821Z

Profile: standard (ramp to 300 VUs over 8 minutes). Image: surge-api:8afca8f-dirty-1796776060. Window: 2026-12-09T00:28:21Z to 2026-12-09T00:36:25Z (UTC).
k6 ran on the same machine as the cluster, so they shared CPU. Docker had 22 CPUs and 15.3 GiB (more than the 4 CPU / 8 GB budget); the API pod is capped at 0.25 CPU either way. The working tree was uncommitted (Phase 4 harness in progress; app code unchanged from 8afca8f).

## What happened

One API pod could not keep up, and then Kubernetes made it worse by restarting it.

From summary.json (k6):
- 10,294 requests, 21.3/sec on average. 300 VUs at peak.
- 56.24% failed (5,789 requests). Both thresholds failed.
- Latency p50 8.4 ms, p95 14,611 ms, p99 16,822 ms, max 20,419 ms. The low p50 is misleading: most failures were instant 503s.

Responses by status, from k6's metrics in Prometheus for this run (testid exp1-baseline/20261209T002821Z):
- 4,060 × 200 and 445 × 201 (all answered by the one pod, api-58f4f6dcc5-2g5hz)
- 5,671 × 503 from Traefik: no ready pod to send to
- 118 × 502 from Traefik: connection to the pod broke, during restarts

From prom-metrics.json (the API's own view):
- Peak 11.7 requests/sec served. Peak CPU 0.238 cores, against the 0.25 limit.
- Up to 36 requests in progress at once. Requests the pod accepted waited a long time: API p50 3.24 s, p95 21.5 s, p99 28.3 s.
- No requests waited for a DB connection (peak 0). The bottleneck was CPU, not the database.
- Fewest ready pods: 0. Restarts: 5 (kubectl shows restartCount 5).

Timeline (Prometheus, 15-30s resolution):
- 00:29:30, about 30-60 VUs: k6 p95 0.29 s, still under the 0.5 s threshold.
- 00:30:00, about 60-90 VUs: k6 p95 1.14 s. The pod is saturated.
- 00:30:30, about 90-120 VUs: first 503s.
- 00:31:21, about 150 VUs: first restart. Then 00:32:51, 00:33:51, 00:35:06, 00:35:51.
- From 00:33:00 on, k6 p95 stays around 16 s.
- After the load stopped, the pod was in CrashLoopBackOff: Kubernetes waits longer after each restart (10 s, 20 s, 40 s ...), so it stayed down for a while with no traffic at all.

Why the restarts happened (kubectl events): readiness probes timed out (`/readyz`, 3 s), so Traefik stopped routing to the pod and returned 503. Then liveness probes timed out too (`/healthz`, 2 s, 3 failures in a row), and the kubelet killed the container ("failed liveness probe, will be restarted"). The container exited cleanly (exit code 0); it was not crashing.

## Surprises

The liveness probe turned overload into an outage. The pod was slow but alive; restarting it threw away the requests in progress, then left no pod at all during restart and back-off.

Hypothesis (not yet tested): `/healthz` and `/readyz` are plain `def` endpoints, so FastAPI runs them on the same thread pool as the CPU-heavy `/api/work` requests. With 36 requests ahead of it, the probe can't get a thread within its timeout. On top of that, the 0.25 CPU limit throttles the whole process.

## Next

- Decide how health checks should behave under overload (ADR 0010, proposed).
- Experiment 2 adds pods with an HPA. More pods spread the load, but a single pod can still be overloaded during scale-up, so the probe problem matters there too.
