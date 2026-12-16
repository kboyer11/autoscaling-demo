# 0017: PgBouncer in transaction mode removes the Postgres connection ceiling

**Status:** accepted (Phase 9)

## Context
Each API pod opens a fixed pool of `DB_POOL_SIZE=10` Postgres connections at startup (ADR 0001: one worker, a sync driver, a fixed pool). Total connections therefore grow with the replica count: 10 pods need 100. Experiment 2 already hit the default `max_connections=100` at 10 pods. Postgres refuses the extra connections with "sorry, too many clients already", and connections are expensive to raise: each one is a backend process with its own memory.

Experiment 6 makes the ceiling visible on purpose, then removes it without touching the API's pool or Postgres' limit.

## Decision
- Part 1 (`exp6-db-bottleneck`) is Experiment 3 with `max_connections=50`, so the ceiling sits at 5 pods while the HPA can go to 10. Everything else is unchanged.
- Part 2 (`exp6-pgbouncer`) adds one PgBouncer Deployment and points `DATABASE_URL` at it. PgBouncer runs in transaction mode with `default_pool_size=20`: it lends a server connection to a client only for one transaction, so 100 client connections share 20 to Postgres.
- The load is the standard profile, not a write-heavy one. A write-heavy mix uses little API CPU, so the CPU HPA wouldn't scale past 5 pods and the ceiling would never be reached. The standard profile reliably drives the HPA to 10.
- Two app details had to change for transaction mode:
  - Startup used a session advisory lock around the schema setup. A session lock is tied to a server connection, and PgBouncer can hand a different one to every statement. It is now `pg_advisory_xact_lock` inside one transaction with the schema and seed statements (ADR 0002).
  - psycopg 3 switches to prepared statements after 5 runs of a query. PgBouncer 1.21+ tracks prepared statements itself when `max_prepared_statements` is set (200 here), so psycopg's `prepare_threshold` stays at its default instead of being turned off.
- The image is built in this repo (`pgbouncer/Dockerfile`, Alpine 3.25.1 with Alpine's `pgbouncer=1.26.1-r0`). There is no official PgBouncer image on Docker Hub, and AGENTS.md rules out images from individual accounts. It runs as UID 10002 with a read-only root filesystem. The password file is written at startup into a memory-backed `emptyDir` from the existing Postgres Secret, so no credential is in the image or the ConfigMap.
- The API's env override is a JSON 6902 patch with a `test` op. Kubernetes expands `$(POSTGRES_USER)` only from variables defined earlier in the list; a strategic-merge patch moved `DATABASE_URL` to the top, and the API logged in as the literal text `$(POSTGRES_USER)`.

## Alternatives considered
- Raise `max_connections`: it moves the ceiling, it doesn't remove it, and every connection costs Postgres memory. At 10 pods it would need 100 plus headroom, and the next replica cap needs more again.
- Smaller per-pod pools (for example 4): fits more pods under the limit, but each pod then queues requests for a connection at high load, and the ceiling is still pods × pool.
- Session mode PgBouncer: no app changes, but a client keeps its server connection for the whole session. With fixed pools that never close, that is no better than connecting directly.
- PgCat or Odyssey: multi-threaded and with more features, but less widely used and more to explain. PgBouncer used about 0.01 cores here, so a single thread isn't a limit at this scale.

## Result
Standard profile, same image for all three Exp 6 runs (`results/exp6-db-bottleneck/20261216T043142Z/`, `results/exp6-pgbouncer/20261216T050154Z/`, `results/exp6-pgbouncer/20261216T052103Z/`):

| | Bottleneck (direct, limit 50) | PgBouncer run 1 | PgBouncer run 2 |
|---|---|---|---|
| Pods wanted / ready at peak | 10 / 6 | 10 / 10 | 10 / 10 |
| API restarts | 20.9 | 0 | 0 |
| Postgres refusals | 913 | 0 | 0 |
| Failed requests | 0 of 16,244 | 2 of 15,713 | 0 of 16,733 |
| k6 p95 / p99 | 654 / 1,915 ms | 1,455 / 4,475 ms | 112 / 188 ms |

Without PgBouncer, 4 of the 10 pods the HPA asked for crash-looped: their startup connections were refused, and the 6 that got in were overloaded. With PgBouncer, all 10 became ready. Run 1 had a 45 s stall at full load that slowed every route, including Redis-only reads, while PgBouncer and Postgres were nearly idle and the kind nodes showed high CPU pressure. It points to the host, not PgBouncer, so the run was repeated. Run 2 had no stall and passed both thresholds. Both runs are kept.

## Why scaling the API moved the bottleneck
The API scales out by adding pods, and each pod brings its own pool. Requests per pod stay flat, but connections to Postgres grow with every replica, and Postgres has a fixed limit that doesn't scale with it. Once pods × pool passed 50, the autoscaler kept adding pods the database couldn't accept. The fix is to decouple the two counts: PgBouncer accepts as many client connections as the pods open and multiplexes them onto a small fixed number of server connections, which is roughly the number of transactions actually running at once.

## Consequences
- One PgBouncer replica is a single point of failure for every request that touches the database. Two replicas behind the Service would fix that; each would hold its own 20 server connections, which still fits under 50.
- Moving to PgBouncer needs spare connections during the switch. The first attempt deadlocked: the old pods, connected directly, held all 50 slots, so PgBouncer couldn't open server connections and the new pods never became ready. The HPA was capped at 1 pod to drain them.
- After the bottleneck run, 10 pods stayed up at 4% CPU. Most likely the crash-looping pods, which report no metrics, blocked the scale-down: the HPA assumes pods with missing metrics are at 100% of target when scaling down.
- Transaction mode rules out session state: session advisory locks, `SET` without `LOCAL`, `LISTEN`, and temporary tables that outlive a transaction. The app uses none of them now.
- Follow-up: the app connects as the Postgres superuser created by the official image. A dedicated role with only the needed privileges would be safer, and would stop the app from taking the 3 slots Postgres reserves for superusers.
