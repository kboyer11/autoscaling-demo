# exp5-chaos / 20261216T032259Z

Profile: standard (ramp to 300 VUs over 5 minutes, sleep 3-7 s). Image: surge-api:464c80d-dirty-1797389432 (app code as in 464c80d; the tree had the uncommitted Experiment 5 changes). Window: 2026-12-16T03:22:59Z to 2026-12-16T03:31:05Z (UTC).
k6 ran on the same machine as the cluster. Docker had 22 CPUs and 15.3 GiB.
Chaos: 18 API pods deleted, 3 kills skipped (see chaos-log.txt).

Change from Experiment 3: a random ready API pod deleted every 20 s (graceful delete, keep-one on). Manifests identical to Experiment 3. Control: [exp3-hpa-tuned/20261216T030636Z](../../exp3-hpa-tuned/20261216T030636Z/notes.md), same image and profile, run 8 minutes earlier.

## What happened

No request failed, but the latency tail got worse, mostly during the ramp. Both thresholds passed.

From summary.json (k6): 16,488 requests, 34.0/sec. 0 failed. Latency p50 32.1 ms, p95 248.3 ms, p99 1,493.0 ms, max 4,768.1 ms.

From prom-metrics.json: k6_failed_requests 0. Min 1 pod, average 6.70, peak 10. API p95 205 ms and p99 501 ms over the run, worst 30 s p95 1.77 s. No 5xx, no restarts, no pool waits.

| | Control (no chaos) | Chaos |
|---|---|---|
| Pods deleted | 0 | 18 |
| Failed requests | 0 of 16,616 | 0 of 16,488 |
| k6 p95 / p99 / max | 160 ms / 207 ms / 0.9 s | 248 ms / 1,493 ms / 4.8 s |
| Worst 30 s API p95 | 0.35 s | 1.77 s |
| 10 pods ready at | t=150 | t=210 |
| Average pods | 8.22 | 6.70 |

Timeline of the slow part (15 s windows):

| t | VUs | HPA wanted | Pods ready | HPA CPU reading | API p95 | API p99 |
|---|---|---|---|---|---|---|
| 90 | 58 | 2 | 2 | 61% | 0.16 s | 0.23 s |
| 105 | 73 | 2 | 2 | 82% | 0.07 s | 0.10 s |
| 120 | 88 | 2 | 1 | none | 0.22 s | 0.33 s |
| 135 | 103 | 2 | 2 | none | 0.92 s | 1.96 s |
| 150 | 113 | 2 | 2 | none | 0.30 s | 0.63 s |
| 165 | 133 | 2 | 2 | none | 2.14 s | 2.43 s |
| 180 | 148 | 4 | 3 | 183% | 0.15 s | 0.23 s |
| 195 | 167 | 6 | 6 | 212% | 0.09 s | 0.21 s |
| 210 | 185 | 10 | 10 | 194% | 0.09 s | 0.20 s |

## Why

- Graceful shutdown worked: 18 pods were deleted mid-request and k6 saw no failures, so preStop, draining and readiness did their jobs.
- The tail came from the autoscaler, not from the deletions themselves. While the API had 2 pods, chaos deleted one every 20 s (03:24:22, 03:24:43, 03:25:04, 03:25:25 in chaos-log.txt), so both pods were soon replacements under 5 minutes old. The HPA ignores CPU from young pods that aren't ready (the same rule as ADR 0014), and it logged "did not receive metrics for targeted pods (pods might be unready)", last at 03:25:21 (t=142). With no reading it held at 2 pods from about t=120 to t=165 while traffic grew, and those two pods hit 0.9-2.1 s p95. The control was at 7 pods by t=120.
- Once at 10 pods (t=210 onwards), each deletion removed a tenth of capacity for a few seconds: API p95 stayed between 0.08 and 0.36 s, with p99 up to 0.67 s.
- Average pods were lower (6.70 vs 8.22) because scaling arrived 60 s later, not because chaos saved anything.

The first three kills were skipped (keep-one) because only one pod was ready. A manual test before this run deleted the only pod with keep-one off: 18 of 78 requests got 503 for about 9 s until the replacement was ready.
