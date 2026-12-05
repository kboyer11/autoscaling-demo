"""Integration-test fixtures.

These tests talk to real Postgres and Redis (started by docker compose), not
mocks: the interesting failures in this project (pool exhaustion, cache
fallbacks) only show up against real services. Run them with `make test`.
"""

import os
import sys

import pytest
from fastapi.testclient import TestClient

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import cache  # noqa: E402
from main import app  # noqa: E402


@pytest.fixture(scope="session")
def client():
    # Entering the context runs the app's lifespan: migrate, seed, open pool.
    with TestClient(app) as c:
        yield c


@pytest.fixture
def clear_item_cache():
    """Start a cache test with a known-cold cache for the items it touches."""
    keys = list(cache.client.scan_iter("item:*"))
    if keys:
        cache.client.delete(*keys)
    yield
