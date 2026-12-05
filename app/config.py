"""All configuration comes from environment variables (12-factor style).

Kubernetes injects these from ConfigMaps/Secrets; docker compose from .env.
"""

import os
import socket
from dataclasses import dataclass


@dataclass(frozen=True)
class Settings:
    database_url: str
    redis_url: str
    db_pool_size: int
    db_pool_timeout: float
    work_iterations: int
    cache_ttl_seconds: int
    seed_items: int
    pod_name: str


def load_settings() -> Settings:
    return Settings(
        database_url=os.environ.get("DATABASE_URL", "postgresql://surge:surge@localhost:5432/surge"),
        redis_url=os.environ.get("REDIS_URL", "redis://localhost:6379/0"),
        db_pool_size=int(os.environ.get("DB_POOL_SIZE", "10")),
        # How long a request waits for a free DB connection before failing.
        db_pool_timeout=float(os.environ.get("DB_POOL_TIMEOUT", "5")),
        work_iterations=int(os.environ.get("WORK_ITERATIONS", "100000")),
        cache_ttl_seconds=int(os.environ.get("CACHE_TTL_SECONDS", "60")),
        seed_items=int(os.environ.get("SEED_ITEMS", "10000")),
        # In Kubernetes the hostname is the pod name; POD_NAME (downward API) wins if set.
        pod_name=os.environ.get("POD_NAME") or socket.gethostname(),
    )


settings = load_settings()
