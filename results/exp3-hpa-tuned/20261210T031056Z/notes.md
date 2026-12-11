# exp3-hpa-tuned / 20261210T031056Z

Profile: spike. Image: surge-api:fdb9c61-dirty-1796872143 (main at fdb9c61 plus the seed fast path: a pod skips the 10,000-row seed when the data is already there). Window: 2026-12-10T03:10:57Z to 2026-12-10T03:17:02Z (UTC).
k6 ran on the same machine as the cluster. Docker had 22 CPUs and 15.3 GiB.

Purpose: test whether the p99 burst in [20261209T020854Z](../20261209T020854Z/notes.md) came from new pods seeding Postgres at the same time.

## What happened

The run doesn't answer that question. The HPA couldn't scale for the first 4.5 minutes, so the run measured that instead. It failed both thresholds.

From summary.json (k6): 10,204 requests, 31.5% failed. Latency p50 243 ms, p95 15.6 s, p99 17.5 s, max 20.8 s.

From prom-metrics.json: min 0 pods ready, average 2.52, peak 10. API p95 24.1 s over the run, worst 30 s p95 29.0 s. No 5xx, no restarts, no pool waits. Since the API returned no 5xx, the failed requests never got an answer from a pod (timeouts, or no ready pod behind Traefik).

Timeline: the HPA wanted 1 pod for about the first 270 s while the one pod's CPU sat at 170-240% of its request. Scaling started at about t=285 (4, then 7, then 10).

## Why

The runner deployed a new ReplicaSet at 03:09:54, so the only pod was about a minute old when the load started. Under the spike it went ready and unready over and over. The HPA ignores CPU from a pod that is younger than 5 minutes and not ready (its CPU initialization period), so with one pod it had no reading at all. HPA events show "failed to get cpu utilization: did not receive metrics for targeted pods (pods might be unready)" 14 times, the last at 03:14:18.

The earlier Experiment 3 run escaped this by luck: the HPA scaled at t=30, before the pod started flapping.

There were also 5 "FailedGetScale ... Unauthorized" events on the HPA, the last at 03:13:00. Node clocks matched the host. Cause unknown; it didn't recur after 03:13.

## Fix

scripts/run-experiment.sh now waits until every API pod is at least 320 s old before starting k6 on an HPA overlay, so every run starts from the same state. Rerun with the fix: see the next run in this folder.

## Next

Not a valid test of the seed fast path. Kept because it shows a real failure mode: an HPA on CPU can't rescue a single fresh pod that is too overloaded to stay ready.
