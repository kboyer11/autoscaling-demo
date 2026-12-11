# exp3-min2 / 20261210T035536Z

Profile: spike. Image: surge-api:fdb9c61-dirty-1796872143 (includes the seed fast path). Window: 2026-12-10T03:55:36Z to 2026-12-10T04:01:41Z (UTC).
k6 ran on the same machine as the cluster. Docker had 22 CPUs and 15.3 GiB. API pods were at least 320 s old at the start (pod_age_wait_seconds 0 in run-meta.json).

Change from Experiment 3: HPA minReplicas 1 to 2. Everything else the same. Compared with [exp3-hpa-tuned/20261210T034150Z](../../exp3-hpa-tuned/20261210T034150Z/notes.md), same image and profile. Replaces [20261210T032451Z](../20261210T032451Z/notes.md), which had an unexplained stall.

## What happened

Both thresholds passed, and this is the best tail of any Experiment 2 or 3 run so far.

From summary.json (k6): 17,867 requests, 49.0/sec. 0.00% failed. Latency p50 25.6 ms, p95 193.3 ms, p99 702.3 ms, max 2,355.3 ms.

From prom-metrics.json: min 2 pods, average 8.61, peak 10. API p95 156 ms and p99 512 ms over the run, worst 30 s p95 0.99 s. No 5xx, no restarts, no pool waits.

| t | VUs | HPA wanted | Pods ready | CPU | API p95 | API p99 |
|---|---|---|---|---|---|---|
| 15 | 44 | 2 | 2 | 4% | 0.06 s | 0.09 s |
| 30 | 119 | 2 | 2 | 24% | 0.30 s | 0.49 s |
| 45 | 194 | 4 | 2 | 112% | 1.38 s | 2.28 s |
| 60 | 269 | 8 | 4 | 228% | 0.20 s | 0.30 s |
| 75 | 300 | 10 | 8 | 184% | 0.09 s | 0.21 s |
| 90 | 300 | 10 | 10 | 130% | 0.14 s | 0.24 s |
| 105 | 300 | 10 | 10 | 112% | 0.12 s | 0.23 s |

Against minReplicas 1 on the same image:

| | min 1 | min 2 |
|---|---|---|
| k6 failed | 0.28% | 0.00% |
| k6 p95 / p99 / max | 576 ms / 5,802 ms / 10.6 s | 193 ms / 702 ms / 2.4 s |
| Fewest pods ready | 0 | 2 |
| Average pods during the run | 8.17 | 8.61 |
| Pods when idle | 1 | 2 |

## Cost versus latency

- The HPA reacted at the same moment in both runs (t=45). The difference is what was serving traffic until the new pods were ready: two pods never dropped out of rotation, while one pod did.
- During the run the extra pod cost little: 8.61 average pods against 8.17, about 5% more pod-time, because both runs spend most of the time at 10 pods.
- The real cost is when idle: 2 pods instead of 1, double the API's baseline footprint (200m CPU requested instead of 100m, per k8s/base/api.yaml).

These are single runs, and the HPA's timing varies between runs (see the Experiment 3 notes), so the size of the gap is not exact. The direction matches what min 1 showed twice: a single pod can drop out of rotation before help arrives.
