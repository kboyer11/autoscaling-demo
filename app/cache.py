"""Redis read-through cache for item lookups."""

import json
import logging

import redis

from config import settings

log = logging.getLogger("surge.cache")

# redis-py keeps its own connection pool; short timeouts so a slow Redis
# degrades to "cache miss" instead of stalling requests.
client = redis.Redis.from_url(
    settings.redis_url,
    socket_timeout=0.5,
    socket_connect_timeout=0.5,
    decode_responses=True,
)


def _key(item_id: int) -> str:
    return f"item:{item_id}"


def get_item(item_id: int) -> dict | None:
    """Return the cached item, or None on a miss *or* a Redis error."""
    try:
        raw = client.get(_key(item_id))
    except redis.RedisError as exc:
        log.warning("cache get failed, falling back to db: %s", exc)
        return None
    return json.loads(raw) if raw else None


def set_item(item: dict) -> None:
    try:
        client.set(_key(item["id"]), json.dumps(item), ex=settings.cache_ttl_seconds)
    except redis.RedisError as exc:
        log.warning("cache set failed: %s", exc)


def ping() -> bool:
    try:
        return bool(client.ping())
    except redis.RedisError as exc:
        log.warning("redis ping failed: %s", exc)
        return False
