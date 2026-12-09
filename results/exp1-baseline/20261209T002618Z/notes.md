# exp1-baseline / 20261209T002618Z

Profile: smoke. Image: surge-api:daddcce-dirty-1796533710. Window: 2026-12-09T00:26:18Z to 2026-12-09T00:27:19Z (UTC).
k6 ran on the same machine as the cluster, so they shared CPU.

## What happened

A one-minute check that the harness works end to end (deploy, k6, remote write, Prometheus queries, saved files). Not an experiment result.

From summary.json: 210 requests, 3.4/sec, at most 5 VUs. p50 48.5 ms, p95 212.4 ms, p99 325.1 ms. 0% failed. Both thresholds passed.

From prom-metrics.json: peak CPU 0.10 cores, peak 4.8 requests/sec, 0 restarts. Prometheus counted 231 requests against k6's 210: `increase()` extrapolates to the window edges.

## Surprises

None for the harness. The capacity estimate drawn from this run (0.1 CPU for 3.4 requests/sec, so about 8-10 requests/sec per pod) turned out low: the saturated pod in run 20261209T005755Z served about 16/sec.

## Next

Run the standard profile.
