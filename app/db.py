"""Postgres access: one connection pool per pod, plus schema setup and seeding."""

import logging
import time

import psycopg
from psycopg.rows import dict_row
from psycopg_pool import ConnectionPool

from config import settings

log = logging.getLogger("surge.db")

# Arbitrary constant: every pod takes the same advisory lock, so only one pod
# runs schema setup at a time even when ten start at once.
MIGRATION_LOCK_ID = 7_340_001

SCHEMA = """
CREATE TABLE IF NOT EXISTS items (
    id          INTEGER PRIMARY KEY,
    name        TEXT NOT NULL,
    price_cents INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS orders (
    id         BIGSERIAL PRIMARY KEY,
    item_id    INTEGER NOT NULL REFERENCES items(id),
    quantity   INTEGER NOT NULL CHECK (quantity > 0),
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
"""

# min_size == max_size on purpose: every pod holds exactly DB_POOL_SIZE
# connections, so "pods x pool size" is the real connection count Postgres
# sees. That makes the Experiment 6 bottleneck predictable.
pool = ConnectionPool(
    conninfo=settings.database_url,
    min_size=settings.db_pool_size,
    max_size=settings.db_pool_size,
    timeout=settings.db_pool_timeout,
    kwargs={"row_factory": dict_row},
    open=False,
    name="surge",
)


def migrate_and_seed(retries: int = 30, delay: float = 1.0) -> None:
    """Create tables and seed items. Idempotent and safe to run from many pods."""
    for attempt in range(1, retries + 1):
        try:
            with psycopg.connect(settings.database_url, autocommit=True) as conn:
                conn.execute("SELECT pg_advisory_lock(%s)", (MIGRATION_LOCK_ID,))
                try:
                    conn.execute(SCHEMA)
                    # generate_series seeds 10k rows in one round trip (~50 ms).
                    conn.execute(
                        """
                        INSERT INTO items (id, name, price_cents)
                        SELECT g, 'item-' || g, 100 + (g * 37) %% 9900
                        FROM generate_series(1, %s) AS g
                        ON CONFLICT (id) DO NOTHING
                        """,
                        (settings.seed_items,),
                    )
                finally:
                    conn.execute("SELECT pg_advisory_unlock(%s)", (MIGRATION_LOCK_ID,))
            log.info("schema ready, %d items seeded", settings.seed_items)
            return
        except psycopg.OperationalError as exc:
            if attempt == retries:
                raise
            log.warning("database not ready (attempt %d/%d): %s", attempt, retries, exc)
            time.sleep(delay)


def get_item(item_id: int) -> dict | None:
    with pool.connection() as conn:
        return conn.execute(
            "SELECT id, name, price_cents FROM items WHERE id = %s", (item_id,)
        ).fetchone()


def create_order(item_id: int, quantity: int) -> dict:
    with pool.connection() as conn:
        return conn.execute(
            "INSERT INTO orders (item_id, quantity) VALUES (%s, %s) "
            "RETURNING id, item_id, quantity, created_at",
            (item_id, quantity),
        ).fetchone()


def ping(timeout: float = 2.0) -> bool:
    try:
        with pool.connection(timeout=timeout) as conn:
            conn.execute("SELECT 1")
        return True
    except Exception as exc:  # noqa: BLE001 - readiness must never raise
        log.warning("db ping failed: %s", exc)
        return False
