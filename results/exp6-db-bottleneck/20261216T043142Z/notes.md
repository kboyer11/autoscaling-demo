# exp6-db-bottleneck / 20261216T043142Z

Profile: standard (ramp to 300 VUs over 5 minutes, sleep 3-7 s). Image: surge-api:d4e1f17-dirty-1797394325 (the tree had the uncommitted Experiment 6 changes). Window: 2026-12-16T04:31:42Z to 2026-12-16T04:39:47Z (UTC).
k6 ran on the same machine as the cluster. Docker had 22 CPUs and 15.3 GiB.

Change from Experiment 3: Postgres `max_connections=50` instead of the default 100. Each API pod keeps a fixed pool of 10, so 10 pods need 100. Control: [exp3-hpa-tuned/20261216T030636Z](../../exp3-hpa-tuned/20261216T030636Z/notes.md), same profile, image 464c80d-dirty-1797389432 (the only app difference is the startup schema lock, ADR 0017).

## What happened

The HPA asked for 10 pods, but only 6 ever became ready. The other 4 crash-looped because Postgres refused their connections. No request failed, but latency was worse than the control. The p95 threshold failed.

From summary.json (k6): 16,244 requests, 33.5/sec. 0 failed. Latency p50 36.6 ms, p95 654.0 ms, p99 1,914.8 ms, max 4,197.4 ms.

From prom-metrics.json: peak desired 10, peak ready 6, average 4.69. 20.9 API restarts. API p95 372 ms, p99 1.39 s, worst 30 s p95 1.97 s. Peak 59.5 req/s. No 5xx, k6_failed_requests 0.

From run-meta.json: 913 "too many clients" refusals in the Postgres log during the run. postgres_connections_at_end is empty: the runner's own psql check was refused too.

| | Control (limit 100) | Limit 50 |
|---|---|---|
| Pods wanted / ready at peak | 10 / 10 | 10 / 6 |
| Average pods ready | 8.22 | 4.69 |
| API restarts | 0 | 20.9 |
| Failed requests | 0 of 16,616 | 0 of 16,244 |
| k6 p95 / p99 / max | 160 ms / 207 ms / 0.9 s | 654 ms / 1,915 ms / 4.2 s |
| Worst 30 s API p95 | 0.35 s | 1.97 s |
| Peak req/s | 59.7 | 59.5 |

Timeline (15 s windows, from Prometheus):

| t | VUs | HPA wanted | Pods ready | Not ready | Restarts | HPA CPU reading | API p95 |
|---|---|---|---|---|---|---|---|
| 120 | 88 | 2 | 2 | 0 | 0 | 78% | 0.08 s |
| 150 | 118 | 7 | 4 | 3 | 0 | 122% | 0.08 s |
| 180 | 143 | 10 | 6 | 4 | 0 | 95% | 0.07 s |
| 255 | 235 | 10 | 6 | 4 | 8 | 100% | 0.89 s |
| 315 | 300 | 10 | 6 | 4 | 13 | 140% | 0.22 s |
| 345 | 300 | 10 | 6 | 4 | 16 | 158% | 0.91 s |
| 390 | 300 | 10 | 6 | 4 | 16 | 158% | 2.28 s |
| 480 | 26 | 10 | 6 | 4 | 20 | 126% | 0.05 s |

## Why

- The ceiling is in the database, not the API. Six pods with a pool of 10 can open at most 60 connections, and Postgres has 50 slots, so the first pods took every slot. (The app connects as the Postgres superuser, so it can use the 3 slots normally reserved for superusers.) A new pod runs the schema check at startup, gets "sorry, too many clients already", retries, and is restarted when its startup probe runs out. That loop made the 20.9 restarts. The ready pods' pools also keep retrying the connections they never got, which adds to the 913 refusals.
- Requests didn't fail because only ready pods get traffic, and the 6 ready pods kept their connections. They were just overloaded: the HPA's CPU reading stayed at 126-163% of target for the last 3 minutes, and p95 spiked to 0.9-2.3 s.
- Adding API pods past 5 can't add database capacity. The autoscaler did its job and asked for 10 pods. The database was the limit.

## Surprises

- After the run, the deployment stayed at 10 pods (pods_after_scale_down_wait 10) even though CPU was 4% of target. Most likely the crash-looping pods blocked it: they never report metrics, and the HPA assumes pods with missing metrics are at 100% of target when scaling down.
- That stuck state broke the next deploy. The PgBouncer rollout created 5 new pods, but the 6 old pods still held all 50 Postgres slots, so PgBouncer couldn't open server connections either. The new pods failed their startup probes and the rollout timed out after 5 minutes with nothing measured. I capped the HPA at 1 pod (`kubectl patch hpa api` maxReplicas 1), the old pods drained, and the PgBouncer run started from 1 pod like this one. The lesson: moving to a pooler needs free connections during the switch, or a scale-down first.

## Next

Rerun with PgBouncer between the API and Postgres (exp6-pgbouncer), same limit of 50.
