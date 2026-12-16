# exp5-chaos / 20261216T025717Z

Profile: smoke (5 VUs, 1 minute). Image: surge-api:464c80d-dirty-1797389432 (app code as in 464c80d; the tree had the uncommitted Experiment 5 changes). Window: 2026-12-16T02:57:17Z to 2026-12-16T02:58:19Z (UTC).
k6 ran on the same machine as the cluster. Docker had 22 CPUs and 15.3 GiB.
Chaos: 1 API pod deleted, 1 kill skipped (see chaos-log.txt).

## What happened

A dry run of the harness before the standard run (scripts/AGENTS.md asks for one): chaos.sh started with k6, logged its kills and skips, and was stopped when k6 finished, and the counts reached run-meta.json and this file.

From summary.json (k6): 209 requests, 0 failed. From prom-metrics.json: k6_failed_requests 0, no failures by status. k6's series in Prometheus for this run add up to the same 209 requests, which confirms the failure query matches on the right labels.

The first kill was skipped because only one pod was ready. The second deleted one of 3 ready pods (the HPA had scaled to 3 on CPU at 02:57:51) without a failed request.

Grafana was CPU-starved during this run (see the Phase 8 learning notes). It isn't in the data path, so the numbers aren't affected.
