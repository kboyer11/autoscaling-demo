# 0003: Test against real Postgres and Redis, not mocks

**Status:** accepted (Phase 1)

## Context
Each endpoint needs pytest coverage. The behavior that matters here (read-through caching, foreign-key errors becoming 404s, pool metrics, readiness checks) lives at the boundary with Postgres and Redis.

## Decision
`make test` runs pytest in a `test` stage of the API Dockerfile, via a docker compose service under the `test` profile, against the same Postgres and Redis containers as `make dev`. FastAPI's `TestClient` runs the real lifespan (migrate, seed, open pool).

## Alternatives considered
- **Mocks / fakeredis / SQLite:** faster and dependency-free, but SQLite isn't Postgres (different FK and error behavior) and mocks would test our assumptions, not the system.
- **testcontainers-python:** spins up containers from inside pytest. Nice, but it needs Docker-in-Docker or socket mounting inside the test container. Compose already provides the services.

## Consequences
- Tests need Docker running; the whole suite takes under a second once the containers are up.
- The test stage builds `FROM runtime`, so tests run against the exact image that ships, plus pytest.
- Tests share the dev database (orders accumulate). Acceptable for a demo; `make dev-reset` wipes it.
