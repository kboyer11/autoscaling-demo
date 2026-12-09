# exp1-baseline / 20261209T005755Z

Profile: standard (ramp to 300 VUs over 8 minutes). Image: surge-api:610073f-dirty-1796777841. Window: 2026-12-09T00:57:56Z to 2026-12-09T01:06:02Z (UTC).
k6 ran on the same machine as the cluster, so they shared CPU. Docker had 22 CPUs and 15.3 GiB; the API pod is capped at 0.25 CPU either way. The working tree was uncommitted: this run tests the ADR 0010 fix (`/healthz` is `async def`; liveness timeout 2 s to 5 s, failureThreshold 3 to 6) on top of commit 610073f.

This is the rerun of [20261209T002821Z](../20261209T002821Z/notes.md), with only the health-check change.

## What happened

The pod was still overloaded, but it was never restarted, and it answered far more requests.

From summary.json (k6):
- 9,515 requests, 19.6/sec on average. 300 VUs at peak.
- 30.56% failed (2,908 requests). Both thresholds failed.
- Latency p50 1,946 ms, p95 12,641 ms, p99 15,019 ms, max 19,828 ms.

Responses by status, from k6's metrics in Prometheus for this run (testid exp1-baseline/20261209T005755Z):
- 5,955 × 200 and 652 × 201, all from the one pod (api-679c94ffd7-82cxz)
- 2,891 × 503 from Traefik while readiness had the pod out of rotation
- 17 × 502

From prom-metrics.json:
- Peak 18.7 requests/sec served. Peak CPU 0.238 cores, against the 0.25 limit.
- Up to 93 requests in progress at once. API p50 3.34 s, p95 12.1 s, p99 26.4 s.
- No requests waited for a DB connection (peak 0).
- Restarts: 0 (kubectl restartCount 0). Fewest ready pods: 0, from readiness only.

Probe events for the pod (kubectl): 0 liveness failures. 25 readiness timeouts. 4 startup-probe "connection refused" at boot, before uvicorn was listening, which is normal.

Timeline (Prometheus, 30 s steps):
- 00:59:30, about 60 VUs: k6 p95 0.48 s, just under the threshold.
- 01:00:00, about 90 VUs: k6 p95 0.73 s. The pod is saturated, serving about 14-16 requests/sec from here on.
- 01:01:30, about 190 VUs: first 503s, as readiness starts timing out.
- From 01:03:30 on, k6 p95 stays around 13-14 s. Readiness drops the pod out for short stretches at 01:02:30, 01:03:30 and 01:05:00.
- After the load: the pod is Ready with 0 restarts. No CrashLoopBackOff.

## Compared with the first run

| | 20261209T002821Z (before) | 20261209T005755Z (after) |
|---|---|---|
| Requests answered (200/201) | 4,505 | 6,607 |
| Failed | 56.24% | 30.56% |
| 503 / 502 | 5,671 / 118 | 2,891 / 17 |
| k6 p95 / p99 | 14.6 s / 16.8 s | 12.6 s / 15.0 s |
| Peak requests/sec served | 11.7 | 18.7 |
| Restarts | 5 | 0 |
| Liveness failures | yes (kubelet killed the pod) | 0 |

The k6 p50 rose from 8.4 ms to 1,946 ms. That's not a regression: before, most failures were instant 503s, which pulled the median down. Now more requests are actually answered, after waiting in the pod's queue.

## Surprises

- One pod at its 0.25 CPU limit serves about 16 requests/sec of this mix at saturation, not the 8-10 estimated from the smoke run. The first run never showed it because the pod kept restarting. The standard profile's peak (about 55-60 requests/sec) is about 3.5x one pod, not 6x.
- Readiness still times out under overload, because `/readyz` is a sync endpoint that pings Postgres and Redis and waits for a thread like any request. With one pod, that takes the only pod out of rotation. ADR 0010 keeps this behavior on purpose: with several pods, removing a drowning one is right. Experiment 2 will show whether that holds.

## Next

Experiment 2: the same load with an HPA (1 to 10 pods on CPU). This run is the baseline it's compared against.
