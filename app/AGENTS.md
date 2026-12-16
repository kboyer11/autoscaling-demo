# app/AGENTS.md

Rules for the FastAPI service. The root [AGENTS.md](../AGENTS.md) applies too; its Hard Rules always win.

## Module map

| File | Responsibility |
|---|---|
| `main.py` | App, lifespan (migrate → open pool → serve → close), all routes |
| `config.py` | `Settings` dataclass loaded **only** from environment variables |
| `db.py` | psycopg pool, schema + seed (`migrate_and_seed`), queries, `ping` |
| `cache.py` | Redis client, read-through helpers, `ping` |
| `metrics.py` | Prometheus metrics, `DbPoolCollector`, raw-ASGI `MetricsMiddleware` (also sets `X-Served-By`) |
| `tests/` | pytest integration tests against real Postgres + Redis |
| `Dockerfile` | `builder` → `runtime` (shipped) → `test` (pytest on top of runtime) |

Modules import each other by top-level name (`import db`), because the working directory in the container is `/app`. Keep it that way; don't turn `app/` into a package without a reason recorded in an ADR.

## API contract (from HANDOFF.md §5)

| Endpoint | Behavior | Don't break |
|---|---|---|
| `GET /healthz` | Always `200 {"status":"ok"}` if the process is up | Must **not** check DB/Redis. A DB outage must never trigger liveness restarts. Must stay `async def` and non-blocking, so it never waits behind `/api/work` for a thread (ADR 0010; a test enforces it). |
| `GET /readyz` | `200` only if DB (`SELECT 1` via the pool, 2s timeout) and Redis (`PING`) both answer; else `503` with per-check booleans | Never raises; always returns JSON |
| `GET /api/work?iterations=N` | PBKDF2-SHA256, default `WORK_ITERATIONS`, bounded `1 ≤ N ≤ 5,000,000` | Stays CPU-bound and synchronous; it's the HPA's signal |
| `GET /api/items/{id}` | Redis → miss → Postgres → set Redis (TTL `CACHE_TTL_SECONDS`); `X-Cache: HIT/MISS`; 404 if absent | Redis errors degrade to a DB read, never a 5xx |
| `POST /api/orders` | Body `{item_id ≥ 1, quantity 1..1000 (default 1)}` → `201` with the row; unknown item → `404` | It's the DB-write stressor for Exp 6 |
| `GET /metrics` | Prometheus exposition | Metric names/labels are a contract (root AGENTS.md §9) |

Every response, including 404s for unknown paths, carries `X-Served-By`.

## Configuration

Environment variables only. No config files, no CLI flags, no defaults that look like real credentials.

| Variable | Default | Meaning |
|---|---|---|
| `DATABASE_URL` | dev-only local URL | psycopg conninfo. **Contains a password: never log it.** |
| `REDIS_URL` | `redis://localhost:6379/0` | |
| `DB_POOL_SIZE` | `10` | Pool min **and** max (fixed size, see below) |
| `DB_POOL_TIMEOUT` | `5` | Seconds a request waits for a free connection |
| `WORK_ITERATIONS` | `100000` | Default PBKDF2 rounds for `/api/work` |
| `CACHE_TTL_SECONDS` | `60` | Redis TTL for items |
| `SEED_ITEMS` | `10000` | Items seeded on startup |
| `POD_NAME` | hostname | Value of `X-Served-By` (Kubernetes: downward API) |
| `LOG_LEVEL` | `INFO` | |

Adding a variable: add it to `config.py`, `.env.example` (with a safe placeholder), `docker-compose.yml` if dev needs it, the k8s manifests in the same phase, and this table.

## Design rules (each has a reason: keep them)

- **Endpoints are `def`, not `async def`** (ADR 0001). FastAPI runs them in the threadpool, so CPU work and blocking psycopg calls can't freeze the event loop. Don't "modernize" them to async.
- **One uvicorn worker** (ADR 0001). Never add `--workers N` or gunicorn.
- **Fixed-size pool** (`min_size == max_size == DB_POOL_SIZE`). Postgres sees exactly `pods × DB_POOL_SIZE` connections, and Exp 6 depends on that arithmetic.
- **Schema setup runs on startup in one transaction under `pg_advisory_xact_lock(7340001)`** (ADR 0002, ADR 0017). Not the session-level `pg_advisory_lock`: behind PgBouncer's transaction pooling its unlock can land on a different Postgres connection. It must stay idempotent (`IF NOT EXISTS`, `ON CONFLICT DO NOTHING`) and safe when ten pods start at once.
- **Metrics use the route template**, read from `scope["route"]` after the app runs. Unmatched paths are `route="unmatched"`. Never label with raw paths or ids.
- **Middleware is raw ASGI**, not `BaseHTTPMiddleware` (cheaper per request, no streaming issues).
- **Graceful shutdown:** uvicorn is PID 1 via exec-form `CMD` and gets `--timeout-graceful-shutdown 20`, which must stay below the Kubernetes `terminationGracePeriodSeconds` (default 30) minus the `preStop` sleep. If you change one number, re-check the other two.
- **Pool opens with `wait=False`**: the process starts serving, and `/readyz` gates traffic until the pool works.

## Database rules

- Parameterized SQL only (`%s` + tuple). Never f-strings, `%` formatting or concatenation for SQL.
- A literal `%` in a parameterized query must be written `%%` (this has already bitten once: the seed query's modulo).
- Always borrow connections with `with db.pool.connection() as conn:` so they're returned even on error. Never hold a connection across CPU work or a Redis call.
- Map expected DB errors to HTTP codes explicitly (e.g. `ForeignKeyViolation` → 404). Let unexpected ones become 500 **without** leaking the message to the client.
- Exp 6 puts PgBouncer (transaction pooling) in front of Postgres. Don't introduce session-level state (`SET` without `LOCAL`, session advisory locks, `LISTEN`, temp tables) anywhere the app talks to the database. psycopg 3's prepared statements are fine: PgBouncer 1.26 tracks them (`max_prepared_statements`), so `prepare_threshold` stays at its default (ADR 0017).

## Cache rules

- Redis is an optimization, not a dependency of correctness: every Redis call is wrapped so a `RedisError` becomes a miss/no-op plus a warning log.
- Short socket timeouts (0.5s) are deliberate: a slow Redis must not stall requests.
- Cache keys are `item:{id}`. Values are JSON. Always set a TTL; never write keys without expiry.

## Security

- Validate every input with explicit bounds (`Query(ge=, le=)`, Pydantic `Field`). New endpoints need bounds before they ship.
- Never log request bodies, connection strings, or full exception messages that can contain the DSN. Log the operation and the exception type.
- Don't expose debug endpoints, `/docs` toggles or environment dumps beyond what exists.
- The container runs as UID 10001 with a read-only-friendly layout (`PYTHONDONTWRITEBYTECODE=1`, no writes to `/app`). Don't add code that writes to the filesystem; use stdout for logs.

## Tests

- Run with `make test` (or `docker compose --profile test run --rm --build tests`). They need Docker; they use the real Postgres and Redis from compose (ADR 0003).
- Every endpoint has tests for the happy path **and** its error/validation paths. A new endpoint or behavior ships with tests in the same change.
- Tests may write rows (orders) to the dev DB; they must not depend on the DB being empty and must not delete data they didn't create. `clear_item_cache` only removes `item:*` keys.
- Use `TestClient` as a context manager (session fixture) so the real lifespan runs.
- Never skip, `xfail`, or loosen a test to make a change pass. Fix the code or explain to the owner why the test is wrong.

## Dockerfile

- Base image pinned exactly (`python:3.12.16-slim-trixie`); bump it in `docs/versions.md` too.
- `runtime` stage: venv copied from `builder`, non-root `USER 10001`, exec-form `CMD`. No `USER root`, no build tools, no test deps.
- `test` stage may switch to root only to install test deps, then must return to `USER 10001`.
- Keep the image small: pod startup time is measured in Exp 3. Current size is about 265 MB (248 MB plus Debian security updates, see ADR 0004); report it if a change grows it meaningfully.
- The runtime stage runs `apt-get upgrade` so `make scan` stays clean between upstream base-image rebuilds. Don't remove it without re-running `make scan`.
- The base image is written directly in both `FROM` lines (not via `ARG`) so Dependabot can update it.
- `make lint` runs hadolint on this file; keep it clean (numeric `USER`, `WORKDIR` before relative `COPY`).

## Checklist for adding an endpoint

1. Sync `def` handler with validated, bounded inputs.
2. Uses the pool/cache helpers; no new global clients.
3. Metrics come for free through the middleware. Confirm the route template appears in `/metrics`.
4. Tests: success, validation failure, not-found/dependency-failure paths.
5. Update the contract table above and, if public, the README.
6. Consider k6 (`loadtest/`) and dashboard impact.
