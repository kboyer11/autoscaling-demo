# exp3-hpa-tuned / 20261209T020854Z

Profile: spike (0 to 300 VUs in 1 minute, hold 4 minutes, down over 1 minute). Image: surge-api:2dbb49d-dirty-1796781329. Window: 2026-12-09T02:08:54Z to 2026-12-09T02:15:31Z (UTC).
k6 ran on the same machine as the cluster. Docker had 22 CPUs and 15.3 GiB. The working tree was uncommitted (this overlay in progress; app code as in 2dbb49d).

Change from Experiment 2: HPA target 60% to 40%, startup probe every 1 s (was 2 s), readiness every 2 s × 4 (was 5 s × 2). Compared with [exp2-hpa-cpu/20261209T015611Z](../../exp2-hpa-cpu/20261209T015611Z/notes.md), same profile and image.

## What happened

Capacity arrived sooner and p95 halved, but the slowest requests got slower. Both thresholds passed.

From summary.json (k6): 17,696 requests, 48.5/sec. 0.00% failed. Latency p50 21.6 ms, p95 201.3 ms, p99 2,955.1 ms, max 6,181.0 ms.

From prom-metrics.json: peak 10 pods, peak 60.1 requests/sec, API p95 200 ms and p99 1,523 ms over the run, worst 30 s p95 2.30 s. No 5xx, no restarts, no pool waits.

Timeline (same columns as the Experiment 2 notes):

| t | VUs | HPA wanted | Pods ready | CPU | API p95 | API p99 |
|---|---|---|---|---|---|---|
| 15 | 69 | 1 | 1 | 25% | 0.22 s | 0.37 s |
| 30 | 144 | 4 | 1 | 35% | 2.23 s | 2.54 s |
| 45 | 219 | 7 | 4 | 84% | 2.14 s | 2.47 s |
| 60 | 269 | 10 | 7 | 86% | 0.13 s | 0.23 s |
| 75 | 300 | 10 | 10 | 87% | 0.36 s | 0.98 s |
| 90 | 300 | 10 | 10 | 97% | 1.43 s | 4.35 s |
| 105 | 300 | 10 | 10 | 98% | 0.09 s | 0.18 s |

Against Experiment 2 on the same profile:

| | Exp 2 | Exp 3 |
|---|---|---|
| k6 p95 / p99 / max | 414 ms / 1,381 ms / 3.3 s | 201 ms / 2,955 ms / 6.2 s |
| Seconds with API p95 > 0.5 s during the ramp | about 60 (t=30-75) | about 30 (t=30-45) |
| All 10 pods ready at | t=90 | t=75 |
| Scale steps | 1, 3, 6, 10 | 1, 4, 7, 10 |
| Peak pods | 10 | 10 |

- The 40% target asked for more pods at each step, and the faster probes let them take traffic sooner. The painful part of the ramp was about half as long.
- Both runs hit the 10-pod cap, so peak cost was the same. The pods also stayed at 10 longer after the load: the run's scale-down wait hit its 420 s limit (run-meta.json), against 315 s for Experiment 2.

## Surprises

A latency burst right after the last pods joined (t=75-90). The database and cache routes were hit on every pod at once: p99 4.82 s for orders and 4.94 s for items, against 1.0 s for work, with 77 requests in progress across the pods at t=75. No request was waiting for a pool connection. At the same moment Postgres's CPU jumped from about 0.03 to 0.15 cores (30 s average) and it was throttled in 27% of periods against its 0.5 CPU limit. The same pattern shows in Experiment 2's standard run spike (01:29:30: Postgres throttled 18-34%).

Likely trigger, not proven: nine new pods started within about 40 s (HPA steps to 4 at 02:09:16, to 7 at 02:09:31, to 10 by about 02:09:54), and each runs the 10,000-row seed `INSERT ... ON CONFLICT` at startup (0.22 s of Postgres time each when measured idle) plus opens 10 connections. That's about 2 seconds of Postgres CPU on a 0.5 CPU limit, and Experiment 3's faster scaling starts the pods closer together. Postgres's CPU peak (02:10:00-02:10:15) follows the last pods' startup by the 4-6 s their imports take. Postgres's autovacuum also analyzed the `orders` table 20 times over these runs, but only the last time is recorded, so it can't be ruled in or out.

A smaller blip at t=240-255 (p95 0.75-0.79 s), and a p99 of 8.65 s at t=375 when only a handful of requests were left, so that one is a small-sample artifact.

These are single runs. p99 and max depend on a few hundred requests and can move a lot between runs, so the tail comparison is suggestive, not conclusive.

## Next

- Test the Postgres explanation: skip the seed query when the data is already there, then rerun Experiment 3.
- `minReplicas: 2` as a separate cost-versus-latency run.
