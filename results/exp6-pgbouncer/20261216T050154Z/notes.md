# exp6-pgbouncer / 20261216T050154Z

Profile: standard (ramp to 300 VUs over 5 minutes, sleep 3-7 s). Image: surge-api:d4e1f17-dirty-1797394325, PgBouncer surge-pgbouncer with the same tag. Window: 2026-12-16T05:01:54Z to 2026-12-16T05:09:59Z (UTC).
k6 ran on the same machine as the cluster. Docker had 22 CPUs and 15.3 GiB.

Change from exp6-db-bottleneck: PgBouncer (transaction pooling, 20 server connections) between the API and Postgres. Postgres still has `max_connections=50`, and each API pod still has a pool of 10. Compare with [exp6-db-bottleneck/20261216T043142Z](../../exp6-db-bottleneck/20261216T043142Z/notes.md).

Start state: the runner waited 420 s for the API to drop to 1 pod and started with 2 (pre_run_wait_seconds 420). It was at 1 pod by t=30, so the ramp started from the same place as the bottleneck run.

## What happened

The connection ceiling was gone: 10 pods ready, no refusals, no restarts. But a stall late in the run gave a worse latency tail than the bottleneck run, and 2 requests failed. Both thresholds failed.

From summary.json (k6): 15,713 requests, 32.4/sec. 2 failed. Latency p50 44.2 ms, p95 1,455.4 ms, p99 4,475.3 ms, max 9,275.9 ms.

From prom-metrics.json: peak desired 10, peak ready 10, average 7.47. 0 restarts. API p95 340 ms, p99 998 ms, worst 30 s p95 1.99 s. Peak 59.5 req/s. No 5xx from the API. k6_failed_by_status: 2 × status 502 on /api/orders.

From run-meta.json: 0 "too many clients" refusals, 9 client connections open in Postgres at the end, with 10 API pods running.

| | Bottleneck (direct) | PgBouncer |
|---|---|---|
| Pods wanted / ready at peak | 10 / 6 | 10 / 10 |
| Average pods ready | 4.69 | 7.47 |
| API restarts | 20.9 | 0 |
| Postgres refusals | 913 | 0 |
| Failed requests | 0 of 16,244 | 2 of 15,713 |
| k6 p95 / p99 / max | 654 ms / 1,915 ms / 4.2 s | 1,455 ms / 4,475 ms / 9.3 s |
| API p95 / p99 | 372 ms / 1.39 s | 340 ms / 998 ms |

Timeline (15 s windows, from Prometheus; CPU pressure is the kernel's PSI "some" CPU wait on the busiest kind node):

| t | VUs | Pods ready | API req/s | API p95 | PgBouncer CPU | Postgres CPU | CPU pressure |
|---|---|---|---|---|---|---|---|
| 195 | 161 | 10 | 31.5 | 0.08 s | 0.01 | 0.02 | |
| 330 | 300 | 10 | 58.1 | 0.17 s | | 0.02 | 0.13 |
| 345 | 300 | 10 | 46.8 | 0.55 s | 0.01 | 0.02 | 0.13 |
| 360 | 300 | 10 | 36.3 | 0.45 s | 0.01 | 0.05 | 0.19 |
| 375 | 300 | 10 | 42.7 | 2.32 s | 0.01 | 0.03 | 0.42 |
| 390 | 300 | 10 | 59.2 | 0.09 s | 0.01 | 0.03 | 0.68 |
| 405 | 300 | 10 | 58.6 | 0.09 s | 0.01 | 0.02 | 0.57 |

## Why

- PgBouncer removed the ceiling. Ten pods × 10 connections = 100 client connections to PgBouncer, but PgBouncer holds at most 20 to Postgres and lends one to a pod only for the length of a transaction. New pods connected on the first try, so the HPA's 10 pods all became ready (10 by t=195, 6 never in the bottleneck run).
- The tail isn't from the database path. At the worst point (t=375) PgBouncer used 0.01 cores and wasn't throttled, Postgres used 0.03, and no request waited for a pool connection (peak_db_pool_waiting 0). Every route slowed at once, including `/api/items/{id}`, which mostly reads Redis: all three had p95 2.2-2.3 s at t=375.
- The kind nodes' CPU pressure rose to 0.42-0.68 at t=375-405, at full load with no pods starting, while all of Kubernetes used about 2 of the 22 CPUs. In the Experiment 3 control it reached 0.46 only while its pods were starting (t=195-210) and stayed at 0.12-0.17 at full load. The rerun peaked at 0.19. Something outside the cluster's own work was competing for CPU, most likely on the Windows host, where k6 also runs. I couldn't identify it, and no other container was busy, so this is a correlation, not proof.
- The 2 failures were 502s from Traefik at t≈370, inside the stall. The API sent no 5xx, so Traefik got no answer from a pod.

## Surprises

The first attempt at this run never started (no results folder). The rollout timed out because the bottleneck run had left 10 API pods holding every Postgres slot (see the bottleneck notes). I capped the HPA at 1 pod to drain them. The runner re-applies the overlay, which restores the cap of 10.

## Next

Because the stall points to the host and not to PgBouncer, I ran the same experiment again straight after this one: [20261216T052103Z](../20261216T052103Z/notes.md). It had no stall, 0 failures and k6 p95 112.5 ms. Both runs are kept.
