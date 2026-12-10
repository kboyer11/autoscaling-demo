# exp2-hpa-cpu / 20261209T015611Z

Profile: spike (0 to 300 VUs in 1 minute, hold 4 minutes, down over 1 minute). Image: surge-api:2dbb49d-dirty-1796781329. Window: 2026-12-09T01:56:11Z to 2026-12-09T02:02:47Z (UTC).
k6 ran on the same machine as the cluster. Docker had 22 CPUs and 15.3 GiB. The working tree was uncommitted (Experiment 3 work in progress; this overlay and the app code as in 2dbb49d).

Purpose: the "before" for Experiment 3 on the spike profile. Same overlay as [20261209T012342Z](../20261209T012342Z/notes.md) (HPA 1-10 pods, 60% CPU, default behavior); only the load shape differs.

## What happened

Both thresholds passed, but the first 75 seconds hurt.

From summary.json (k6): 17,761 requests, 48.8/sec. 0.00% failed. Latency p50 24.4 ms, p95 413.9 ms, p99 1,381.1 ms, max 3,342.8 ms.

From prom-metrics.json: peak 10 pods (HPA wanted at most 10), peak 60.3 requests/sec, API p95 256 ms and p99 913 ms over the run, worst 30 s p95 2.22 s. No 5xx, no restarts, no pool waits.

Timeline (Prometheus, 15 s steps; t = seconds since start; CPU = average utilization of the 100m request):

| t | VUs | HPA wanted | Pods ready | CPU | API p95 |
|---|---|---|---|---|---|
| 15 | 69 | 1 | 1 | 19% | 0.40 s |
| 30 | 144 | 3 | 1 | 51% | 2.21 s |
| 45 | 219 | 3 | 3 | 105% | 1.94 s |
| 60 | 294 | 6 | 3 | 157% | 0.91 s |
| 75 | 300 | 10 | 6 | 133% | 0.82 s |
| 90 | 300 | 10 | 10 | 104% | 0.10 s |

- API p95 was above 0.5 s from about t=30 to t=75: roughly 60 s.
- 10 pods ready by t=90. Scale steps 1, 3, 6, 10 (kubectl events).
- After that, p95 stayed 0.09-0.43 s at 10 pods. CPU sat near 90-105% of the request, so the 10-pod cap was holding back an HPA that wanted more.

## Surprises

None new. Postgres again refused connections from the last pods ("too many clients already", about 18 per minute while 10 pods ran), as in the standard run.

## Next

Compare with exp3-hpa-tuned on the same profile.
