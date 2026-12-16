# exp4-keda-rps / 20261211T205610Z

Profile: spike (0 to 300 VUs in 1 minute, hold 4 minutes, down over 1 minute). Image: surge-api:0f47f98-dirty-1797022162 (app code as in 0f47f98; the tree had the uncommitted Experiment 4 overlay). Window: 2026-12-11T20:56:10Z to 2026-12-11T21:02:14Z (UTC).
k6 ran on the same machine as the cluster. Docker had 22 CPUs and 15.3 GiB. API pods were at least 320 s old at the start.

Change from Experiment 3: the CPU HPA is replaced by KEDA scaling on requests/sec from Prometheus, 8 req/s per pod. Same 1-10 pods, same probes, same default HPA behavior. Compared with [exp3-hpa-tuned/20261210T034150Z](../../exp3-hpa-tuned/20261210T034150Z/notes.md) (same app code, min 1).

## What happened

Steady state used fewer pods for the same latency, but the spike itself went worse than with CPU. The p95 threshold failed.

From summary.json (k6): 16,840 requests, 46.4/sec. 0.55% failed. Latency p50 22.7 ms, p95 2,789.1 ms, p99 8,378.4 ms, max 12,856.9 ms.

From prom-metrics.json: min 1 pod, average 6.25, peak 8. API p95 1.91 s and p99 6.18 s over the run, worst 30 s p95 9.50 s. Peak 60.2 requests/sec. No 5xx, no restarts, no pool waits.

Timeline (15 s windows). "Signal" is the requests/sec per pod that KEDA's HPA was acting on; "served" is the requests/sec the API answered.

| t | VUs | HPA wanted | Pods ready | Signal | Served | API p95 | API p99 |
|---|---|---|---|---|---|---|---|
| 15 | 44 | 1 | 1 | 0.0 | 3.4 | 0.20 s | 0.24 s |
| 30 | 119 | 1 | 1 | 3.1 | 8.3 | 1.34 s | 2.27 s |
| 45 | 194 | 1 | 1 | 8.3 | 17.4 | no data | no data |
| 60 | 269 | 3 | 2 | 17.4 | 3.7 | 0.82 s | 0.96 s |
| 75 | 300 | 3 | 3 | 1.1 | 28.9 | 3.55 s | 4.82 s |
| 90 | 300 | 4 | 4 | 9.1 | 46.8 | 3.37 s | 4.67 s |
| 105 | 300 | 6 | 4 | 11.0 | 52.8 | 0.99 s | 2.18 s |
| 120 | 300 | 6 | 6 | 8.5 | 56.7 | 0.19 s | 0.24 s |
| 135 | 300 | 8 | 8 | 9.5 | 57.2 | 0.10 s | 0.21 s |
| 180-300 | 300 | 8 | 8 | 7.3-7.5 | 59-60 | 0.08-0.10 s | 0.10-0.21 s |

Against Experiment 3 on the same profile and app code:

| | Exp 3 (CPU, 40%) | Exp 4 (RPS, 8/pod) |
|---|---|---|
| k6 failed | 0.28% | 0.55% |
| k6 p95 / p99 / max | 576 ms / 5,802 ms / 10.6 s | 2,789 ms / 8,378 ms / 12.9 s |
| First scale-up | t=45 | t=60 |
| Scale steps | 1, 4, 6, 10 | 1, 3, 4, 6, 8 |
| Peak / average pods | 10 / 8.17 | 8 / 6.25 |
| API p95 at full load (t=180-300) | about 0.12-0.25 s | 0.08-0.10 s |

## Why the spike was slower

The signal counts requests the API answered, not requests that arrived. One pod answers at most about 17 req/s, so while 300 VUs were waiting, the signal said 17 and the HPA asked for 3 pods (17 / 8, rounded up). Three pods answered about 29 req/s, so the HPA asked for 4, and so on. Demand was about 60 req/s from t=60, but capacity had to be added before the signal could see it. It took five steps and until t=135 to reach 8 pods.

CPU doesn't have that ceiling in the same way. One overloaded pod at 250% of its CPU request against a 40% target asks for 7 pods (250 / 40, rounded up), and the default policy allows 4 at once, which is the step Experiment 3 took at t=45.

Two smaller effects:
- The signal trails the served rate by about 15 s (the HPA reads it from KEDA, which queries Prometheus's 30 s rate).
- At t=60 a pod was out of rotation, served traffic fell to 3.7 req/s, and the signal dropped to 1.1 at t=75. The HPA didn't scale down only because scale-down waits 5 minutes. A served-rate signal falls exactly when the service is struggling most.

Once at 8 pods, the steady state was good: 7.4 req/s per pod, p95 about 0.1 s, with 2 fewer pods than Experiment 3.

## Next

A signal that keeps rising when pods are saturated would fix the staircase: requests in flight per pod, or requests arriving at Traefik. That's a change to the experiment, so it's a question for the owner, not part of this run.
