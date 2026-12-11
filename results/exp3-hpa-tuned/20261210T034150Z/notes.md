# exp3-hpa-tuned / 20261210T034150Z

Profile: spike. Image: surge-api:fdb9c61-dirty-1796872143 (main at fdb9c61 plus the seed fast path: a pod skips the 10,000-row seed when the data is already there). Window: 2026-12-10T03:41:50Z to 2026-12-10T03:47:55Z (UTC).
k6 ran on the same machine as the cluster. Docker had 22 CPUs and 15.3 GiB. The runner now waits for API pods to be at least 320 s old; here they already were (pod_age_wait_seconds 0, pre_run_wait_seconds 105 in run-meta.json).

Purpose: test whether the p99 burst in [20261209T020854Z](../20261209T020854Z/notes.md) came from new pods seeding Postgres at the same time. Replaces [20261210T031056Z](../20261210T031056Z/notes.md), where the HPA couldn't scale.

## What happened

The Postgres burst is gone, but the run failed the p95 threshold for a different reason: the single pod dropped out of rotation before the HPA reacted.

From summary.json (k6): 17,314 requests, 47.5/sec. 0.28% failed. Latency p50 34.3 ms, p95 576.0 ms, p99 5,802.0 ms, max 10,576.6 ms.

From prom-metrics.json: min 0 pods ready, average 8.17, peak 10. API p95 455 ms and p99 3,514 ms over the run, worst 30 s p95 8.14 s. No 5xx, no restarts, no pool waits.

Timeline (15 s windows; CPU is the HPA's reading as a share of the request):

| t | VUs | HPA wanted | Pods ready | CPU | API p95 | API p99 | Postgres CPU | Postgres throttled |
|---|---|---|---|---|---|---|---|---|
| 15 | 69 | 1 | 1 | 5% | 0.23 s | 0.43 s | 0.02 | 2% |
| 30 | 144 | 1 | 1 | 8% | 2.39 s | 2.48 s | 0.02 | 2% |
| 45 | 219 | 4 | 0 | 149% | no data | no data | 0.02 | 2% |
| 60 | 294 | 6 | 4 | 221% | 1.43 s | 2.29 s | 0.04 | 0% |
| 75 | 300 | 6 | 6 | 252% | 0.23 s | 0.38 s | 0.05 | 3% |
| 90 | 300 | 10 | 6 | 227% | 0.45 s | 0.83 s | 0.03 | 1% |
| 105 | 300 | 10 | 10 | 192% | 0.33 s | 0.60 s | 0.07 | 3% |
| 120 | 300 | 10 | 10 | 174% | 0.14 s | 0.23 s | 0.04 | 2% |

Same queries over the first run's window (2026-12-09T02:08:54Z):

| t | HPA wanted | Pods ready | API p99 | Postgres CPU | Postgres throttled |
|---|---|---|---|---|---|
| 30 | 4 | 1 | 3.76 s | 0.04 | 7% |
| 60 | 10 | 7 | 0.22 s | 0.09 | 11% |
| 75 | 10 | 10 | 1.89 s | 0.07 | 13% |
| 90 | 10 | 10 | 0.19 s | 0.12 | 21% |

## What this shows

- With the seed skipped, nine new pods started and Postgres stayed at 0.07 cores or less and at most 3% throttled, against 0.12 cores and 21% throttled in the first run. After all 10 pods were ready, API p99 stayed under 1 s (highest 0.95 s at t=255). The first run had 1.89 s right after its last pods joined. This supports the seed explanation. It's one run each, so it isn't proof.
- The tail in this run comes from the ramp instead. At t=30 the one pod was already at 2.4 s p95, but the HPA read 8% CPU, so it didn't scale until t=45. By then the pod was failing readiness and no pod was ready for a moment. The first run's HPA got a 165% reading at t=30 and scaled 15 s earlier. The difference is when metrics-server's CPU sample happened to land, which a run can't control. That's the case for `minReplicas: 2` ([exp3-min2/20261210T035536Z](../../exp3-min2/20261210T035536Z/notes.md)).
