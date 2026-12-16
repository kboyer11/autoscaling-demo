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


def _already_seeded(conn: psycopg.Connection) -> bool:
    """True if both tables exist and the last seed row is there.

    The seed is a single INSERT, so if item SEED_ITEMS exists, all of them do.
    Costs ~1 ms, against ~220 ms of Postgres CPU for the full idempotent INSERT,
    which every new pod used to run. Ten pods starting together under load made
    Postgres hit its CPU limit (Experiment 3, ADR 0013)."""
    row = conn.execute("SELECT to_regclass('items') IS NOT NULL AND to_regclass('orders') IS NOT NULL").fetchone()
    if not row[0]:
        return False
    return conn.execute("SELECT 1 FROM items WHERE id = %s", (settings.seed_items,)).fetchone() is not None


def migrate_and_seed(retries: int = 30, delay: float = 1.0) -> bool:
    """Create tables and seed items. Idempotent and safe to run from many pods.

    Returns True if it did the work, False if the data was already there."""
    for attempt in range(1, retries + 1):
        try:
            with psycopg.connect(settings.database_url, autocommit=True) as conn:
                # Fast path for scale-up: no lock and no INSERT when another pod
                # already did it.
                if _already_seeded(conn):
                    log.info("schema and %d items already present; skipping seed", settings.seed_items)
                    return False
                # One transaction holding a transaction-level lock, released by
                # COMMIT. A session lock (pg_advisory_lock) breaks behind
                # PgBouncer's transaction pooling: the lock and the unlock can
                # run on different Postgres connections (Experiment 6, ADR 0017).
                with conn.transaction():
                    conn.execute("SELECT pg_advisory_xact_lock(%s)", (MIGRATION_LOCK_ID,))
                    conn.execute(SCHEMA)
                    # generate_series seeds 10k rows in one round trip (~220 ms of
                    # Postgres time, measured, even when every row already exists).
                    conn.execute(
                        """
                        INSERT INTO items (id, name, price_cents)
                        SELECT g, 'item-' || g, 100 + (g * 37) %% 9900
                        FROM generate_series(1, %s) AS g
                        ON CONFLICT (id) DO NOTHING
                        """,
                        (settings.seed_items,),
                    )
            log.info("schema ready, %d items seeded", settings.seed_items)
            return True
        except psycopg.OperationalError as exc:
            if attempt == retries:
                raise
            log.warning("database not ready (attempt %d/%d): %s", attempt, retries, exc)
            time.sleep(delay)


def get_item(item_id: int) -> dict | None:
    with pool.connection() as conn:
        return conn.execute("SELECT id, name, price_cents FROM items WHERE id = %s", (item_id,)).fetchone()


def create_order(item_id: int, quantity: int) -> dict:
    with pool.connection() as conn:
        return conn.execute(
            "INSERT INTO orders (item_id, quantity) VALUES (%s, %s) RETURNING id, item_id, quantity, created_at",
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
