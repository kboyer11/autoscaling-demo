# exp4-keda-rps / 20261211T210722Z

Profile: standard (ramp to 300 VUs over 5 minutes, sleep 3-7 s between requests). Image: surge-api:0f47f98-dirty-1797022162 (app code as in 0f47f98; the tree had the uncommitted Experiment 4 overlay). Window: 2026-12-11T21:07:23Z to 2026-12-11T21:15:27Z (UTC).
k6 ran on the same machine as the cluster. Docker had 22 CPUs and 15.3 GiB. Started right after the spike run had scaled back to 1 pod.

Change from Experiment 3: KEDA scales on requests/sec (8 per pod) instead of the CPU HPA. Experiment 3 never ran this profile, so the comparison is with [exp2-hpa-cpu/20261209T012342Z](../../exp2-hpa-cpu/20261209T012342Z/notes.md), which differs in CPU target (60%) and probe timing as well as the signal, and ran an older image (cf7d0a1).

## What happened

The best standard run so far, with fewer pods. Both thresholds passed.

From summary.json (k6): 16,785 requests, 34.7/sec. 0.00% failed. Latency p50 21.3 ms, p95 108.9 ms, p99 227.5 ms, max 1,440.7 ms.

From prom-metrics.json: min 1 pod, average 4.91, peak 8. API p95 117 ms and p99 240 ms over the run, worst 30 s p95 0.72 s. Peak 60.4 requests/sec. No 5xx, no restarts, no pool waits.

Timeline (30 s steps; "signal" is the requests/sec per pod KEDA's HPA was acting on):

| t | VUs | HPA wanted | Pods ready | Signal | Served | API p95 |
|---|---|---|---|---|---|---|
| 60 | 29 | 1 | 1 | 3.4 | 4.4 | 0.09 s |
| 90 | 58 | 1 | 1 | 7.1 | 8.8 | 0.91 s |
| 120 | 88 | 2 | 2 | 5.5 | 15.3 | 0.10 s |
| 150 | 113 | 3 | 3 | 9.4 | 19.9 | 0.13 s |
| 210 | 186 | 4 | 4 | 7.3 | 33.7 | 0.11 s |
| 240 | 223 | 5 | 5 | 9.7 | 40.6 | 0.12 s |
| 270 | 261 | 6 | 6 | 9.0 | 47.8 | 0.09 s |
| 330 | 300 | 8 | 8 | 7.2 | 58.7 | 0.09 s |
| 420 | 300 | 8 | 8 | 7.5 | 59.1 | 0.09 s |

| | Exp 2 (CPU, 60%) | Exp 4 (RPS, 8/pod) |
|---|---|---|
| k6 failed | 0.00% | 0.00% |
| k6 p95 / p99 / max | 231.7 ms / 1,649.7 ms / 4.4 s | 108.9 ms / 227.5 ms / 1.4 s |
| Peak pods | 10 | 8 |
| Worst 30 s API p95 | 2.03 s | 0.72 s |

Exp 2's average pods wasn't recorded (avg_pods was added later), and its Prometheus data is past retention.

## Notes

- Pods followed traffic one step at a time: 1, 2, 3, 4, 5, 6, 8, each time the per-pod rate went over 8. On a gradual ramp the served rate is the demand, so the signal is accurate.
- One blip: at t=90 the single pod had p95 0.91 s at 8.8 req/s, half of what one pod can serve. That's a single 15 s window, just before the second pod arrived; the cause isn't known.
- The p99 difference against Experiment 2 is large, but Experiment 2's run had a mid-run burst (worst 30 s p95 2.03 s) with Postgres throttled, the pattern the seed fix (ADR 0013) has since removed. Part of the gain may come from that rather than from the signal.
