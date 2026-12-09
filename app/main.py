"""Surge API: a deliberately simple service with one endpoint per kind of load.

- /api/work      CPU-bound   -> drives CPU-based autoscaling
- /api/items/id  cache + DB read
- /api/orders    DB write    -> stresses DB connections (Experiment 6)

Endpoints are plain `def`, not `async def`. FastAPI runs `def` endpoints in
a threadpool, so CPU work and blocking DB calls never freeze the event loop.
See docs/decisions/0001-one-uvicorn-worker-per-pod.md.
"""

import hashlib
import logging
import os
import time
from contextlib import asynccontextmanager

import psycopg
from fastapi import FastAPI, HTTPException, Query, Response, status
from fastapi.responses import JSONResponse
from prometheus_client import CONTENT_TYPE_LATEST, generate_latest
from pydantic import BaseModel, Field

import cache
import db
from config import settings
from metrics import MetricsMiddleware, register_pool_collector

logging.basicConfig(
    level=os.environ.get("LOG_LEVEL", "INFO"),
    format="%(asctime)s %(levelname)s %(name)s %(message)s",
)
log = logging.getLogger("surge")

MAX_ITERATIONS = 5_000_000


@asynccontextmanager
async def lifespan(_: FastAPI):
    db.migrate_and_seed()
    # wait=False: start serving immediately. /readyz reports "not ready"
    # until the pool can actually hand out a connection.
    db.pool.open(wait=False)
    log.info("started on %s (pool size %d)", settings.pod_name, settings.db_pool_size)
    yield
    # Runs after uvicorn has drained in-flight requests on SIGTERM.
    log.info("shutting down: closing db pool")
    db.pool.close()
    cache.client.close()


app = FastAPI(title="Surge API", version="0.1.0", lifespan=lifespan)
app.add_middleware(MetricsMiddleware)
register_pool_collector(db.pool)


# ---------------------------------------------------------------- health ---


@app.get("/healthz")
async def healthz():
    """Liveness: the process is up. Deliberately checks nothing else, so a
    database outage never makes Kubernetes restart healthy API pods.

    `async def` on purpose: it runs on the event loop instead of waiting for a
    thread-pool slot behind CPU-heavy /api/work requests. As a sync `def` it
    timed out under overload and the kubelet restarted a busy pod (ADR 0010).
    It must never block or do I/O."""
    return {"status": "ok"}


@app.get("/readyz")
def readyz():
    """Readiness: only route traffic here if our dependencies answer."""
    checks = {"db": db.ping(), "redis": cache.ping()}
    ready = all(checks.values())
    return JSONResponse(
        {"status": "ready" if ready else "not ready", "checks": checks},
        status_code=200 if ready else 503,
    )


# ------------------------------------------------------------------ work ---


@app.get("/api/work")
def work(iterations: int | None = Query(default=None, ge=1, le=MAX_ITERATIONS)):
    """Burn CPU with PBKDF2. Cost scales linearly with `iterations`."""
    n = iterations or settings.work_iterations
    start = time.perf_counter()
    digest = hashlib.pbkdf2_hmac("sha256", b"surge", b"autoscaling-lab", n)
    return {
        "iterations": n,
        "digest": digest.hex()[:16],
        "elapsed_ms": round((time.perf_counter() - start) * 1000, 2),
    }


# ----------------------------------------------------------------- items ---


@app.get("/api/items/{item_id}")
def get_item(item_id: int, response: Response):
    """Read-through cache: try Redis, fall back to Postgres, then fill Redis."""
    item = cache.get_item(item_id)
    if item is not None:
        response.headers["X-Cache"] = "HIT"
        return item

    item = db.get_item(item_id)
    if item is None:
        raise HTTPException(status_code=404, detail=f"item {item_id} not found")
    cache.set_item(item)
    response.headers["X-Cache"] = "MISS"
    return item


# ---------------------------------------------------------------- orders ---


class OrderIn(BaseModel):
    item_id: int = Field(ge=1)
    quantity: int = Field(default=1, ge=1, le=1000)


@app.post("/api/orders", status_code=status.HTTP_201_CREATED)
def create_order(order: OrderIn):
    try:
        return db.create_order(order.item_id, order.quantity)
    except psycopg.errors.ForeignKeyViolation:
        raise HTTPException(status_code=404, detail=f"item {order.item_id} not found") from None


# --------------------------------------------------------------- metrics ---


@app.get("/metrics", include_in_schema=False)
def metrics():
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)
