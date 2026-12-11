# exp3-min2 / 20261210T032451Z

Profile: spike. Image: surge-api:fdb9c61-dirty-1796872143 (includes the seed fast path). Window: 2026-12-10T03:24:51Z to 2026-12-10T03:30:55Z (UTC).
k6 ran on the same machine as the cluster. Docker had 22 CPUs and 15.3 GiB.

Change from Experiment 3: HPA minReplicas 1 to 2. Everything else the same.

## What happened

No failed requests, but the p95 threshold failed (654 ms against 500 ms), and a stall in the middle of the run makes the tail numbers unusable.

From summary.json (k6): 15,731 requests, 0.00% failed. Latency p50 35 ms, p95 654 ms, p99 2,761 ms, max 37.1 s.

From prom-metrics.json: min 2 pods, average 8.86, peak 10. API p95 501 ms and p99 1,971 ms over the run, worst 30 s p95 2.33 s. Peak 62.8 requests/sec. No 5xx, no restarts, no pool waits.

Timeline: 2 pods, 4 at t=45, 8 at t=75, 10 at t=90. API p95 was about 2.2 s at t=45-60, then about 0.1-0.2 s.

## Surprises

A stall from about 03:28:10 to 03:28:45 (t=200-240). k6's request rate series has no data from 03:28:15 to 03:28:40, the API's request rate dropped, and node CPU samples are missing, while Prometheus still saw all 30 targets up. This is where the 37.1 s max comes from. The cause is not known: it could be the host, Docker Desktop, or k6 itself, which runs on the same machine.

The pods at the start of this run were also less than 5 minutes old (pre-run wait 0 s in run-meta.json), the same condition that broke the Experiment 3 rerun. With 2 pods it didn't stop the HPA.

## Next

Rerun with the pod-age wait now in scripts/run-experiment.sh; see the next run in this folder.
