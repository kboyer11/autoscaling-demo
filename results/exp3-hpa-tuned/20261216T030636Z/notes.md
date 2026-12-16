# exp3-hpa-tuned / 20261216T030636Z

Profile: standard (ramp to 300 VUs over 5 minutes, sleep 3-7 s). Image: surge-api:464c80d-dirty-1797389432 (app code as in 464c80d; the tree had the uncommitted Experiment 5 changes). Window: 2026-12-16T03:06:36Z to 2026-12-16T03:14:40Z (UTC).
k6 ran on the same machine as the cluster. Docker had 22 CPUs and 15.3 GiB. Grafana's CPU limit was raised from 500m to 1 CPU about 3 minutes into this run; it isn't in the data path.

Purpose: the control for [exp5-chaos/20261216T032259Z](../../exp5-chaos/20261216T032259Z/notes.md). Same image, same manifests, same profile, no pods deleted. Experiment 3 had only run on the spike profile before.

## What happened

From summary.json (k6): 16,616 requests, 34.3/sec. 0 failed. Latency p50 43.9 ms, p95 159.8 ms, p99 207.0 ms, max 882.9 ms.

From prom-metrics.json: min 1 pod, average 8.22, peak 10. API p95 204 ms and p99 243 ms over the run, worst 30 s p95 0.35 s. No 5xx, no restarts, no pool waits.

Scaling: 2 pods at t=60, 4 at t=75, 7 at t=120, 10 at t=150. API p95 stayed under 0.4 s in every 15 s window (highest 0.38 s at t=60). Both thresholds passed.
