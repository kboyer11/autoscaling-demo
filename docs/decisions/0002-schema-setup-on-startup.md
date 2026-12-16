# 0002: Create schema and seed data on app startup, guarded by an advisory lock

**Status:** accepted (Phase 1). May move to a Kubernetes Job in Phase 6 if it slows pod startup.

## Context
`/api/items/{id}` needs ~10k seeded rows. When the HPA scales from 1 to 10 pods, ten pods start at nearly the same moment. Ten concurrent `CREATE TABLE IF NOT EXISTS` statements can still collide inside Postgres (unique violation on the type catalog).

## Decision
Every pod runs an idempotent `migrate_and_seed()` in the FastAPI lifespan:
- it takes `pg_advisory_lock(7340001)`, so only one pod runs setup at a time (since Phase 9: `pg_advisory_xact_lock` inside one transaction, which also works behind PgBouncer, ADR 0017);
- `CREATE TABLE IF NOT EXISTS` plus a single `INSERT ... SELECT generate_series ... ON CONFLICT DO NOTHING`;
- it retries for ~30s while Postgres is still starting.

Once the data exists this takes milliseconds.

## Alternatives considered
- **Separate migration Job / init container:** the "proper" production pattern, but it adds ordering logic (`kubectl wait` on the Job) before the API can start. Overkill for two tables.
- **Alembic:** real migration history; unnecessary for a fixed demo schema.
- **Postgres `docker-entrypoint-initdb.d` script:** only runs on an empty volume and doesn't exist the same way for the k8s StatefulSet.

## Consequences
- Simple: deploying the app is enough, with no extra step.
- Each pod startup costs one extra DB round trip. Phase 6 measures startup time and revisits this if needed.
