# exp6-pgbouncer / 20261216T052103Z

Profile: standard (ramp to 300 VUs over 5 minutes, sleep 3-7 s). Image: surge-api:d4e1f17-dirty-1797394325, PgBouncer surge-pgbouncer with the same tag. Window: 2026-12-16T05:21:03Z to 2026-12-16T05:29:09Z (UTC).
k6 ran on the same machine as the cluster. Docker had 22 CPUs and 15.3 GiB.

Same overlay and image as [20261216T050154Z](../20261216T050154Z/notes.md), run straight after it because that run had a stall that pointed to the host, not to PgBouncer. Start state: 1 pod, no wait needed.

## What happened

The connection ceiling was gone, with no stall this time. Both thresholds passed.

From summary.json (k6): 16,733 requests, 34.5/sec. 0 failed. Latency p50 26.2 ms, p95 112.5 ms, p99 188.1 ms, max 691.1 ms.

From prom-metrics.json: peak desired 10, peak ready 10, average 7.61. 0 restarts. API p95 145 ms, p99 231 ms, worst 30 s p95 206 ms. Peak 60.6 req/s. No 5xx, k6_failed_requests 0, peak_db_pool_waiting 0.

From run-meta.json: 0 "too many clients" refusals, 4 client connections open in Postgres at the end.

All Experiment 6 runs next to the Experiment 3 control ([exp3-hpa-tuned/20261216T030636Z](../../exp3-hpa-tuned/20261216T030636Z/notes.md), Postgres limit 100, no PgBouncer):

| | Exp 3 control (limit 100) | Bottleneck (limit 50) | PgBouncer run 1 | PgBouncer run 2 |
|---|---|---|---|---|
| Pods wanted / ready at peak | 10 / 10 | 10 / 6 | 10 / 10 | 10 / 10 |
| Average pods ready | 8.22 | 4.69 | 7.47 | 7.61 |
| API restarts | 0 | 20.9 | 0 | 0 |
| Postgres refusals | not recorded | 913 | 0 | 0 |
| Failed requests | 0 of 16,616 | 0 of 16,244 | 2 of 15,713 | 0 of 16,733 |
| k6 p95 / p99 / max | 160 / 207 / 882 ms | 654 / 1,915 / 4,197 ms | 1,455 / 4,475 / 9,276 ms | 112 / 188 / 691 ms |

Timeline (15 s windows, from Prometheus):

| t | VUs | HPA wanted | Pods ready | API req/s | API p95 |
|---|---|---|---|---|---|
| 90 | 53 | 2 | 2 | 11.0 | 0.07 s |
| 135 | 98 | 7 | 4 | 17.0 | 0.07 s |
| 180 | 143 | 10 | 10 | 28.3 | 0.08 s |
| 330 | 300 | 10 | 10 | 60.6 | 0.16 s |
| 375 | 300 | 10 | 10 | 58.9 | 0.20 s |
| 420 | 300 | 10 | 10 | 60.5 | 0.15 s |

## Why

- With PgBouncer in the middle, each pod's pool of 10 connects to PgBouncer, not Postgres. PgBouncer keeps at most 20 connections to Postgres and lends one only for the length of a transaction, so 10 pods fit inside a limit of 50 with room to spare. Every pod that the HPA created became ready, and 10 were ready by t=180 (the bottleneck run never got past 6).
- PgBouncer is cheap here: it used about 0.01 cores during the run, and Postgres about 0.03.
- Run 2 is slightly faster than the Exp 3 control (p95 112 vs 160 ms). The two are different runs at different times on a shared laptop, so I'm treating that as noise, not as PgBouncer making requests faster.
- CPU pressure on the kind nodes peaked at 0.19 (run 1: 0.68). That supports the host-stall explanation for run 1.

## Surprises

None in this run.
