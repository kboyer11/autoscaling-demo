import inspect

import cache
import db
import main

# --------------------------------------------------------------- startup ---


def test_second_startup_skips_the_seed(client):
    # The client fixture already ran startup, so the data exists. A new pod must
    # take the fast path instead of re-running the 10k-row INSERT (ADR 0013).
    assert db.migrate_and_seed() is False
    r = client.get("/api/items/10000")
    assert r.status_code == 200


# ---------------------------------------------------------------- health ---


def test_healthz(client):
    r = client.get("/healthz")
    assert r.status_code == 200
    assert r.json() == {"status": "ok"}


def test_healthz_runs_on_event_loop_not_thread_pool():
    # A sync /healthz queues behind /api/work for a thread and times out under
    # load, so the kubelet restarts busy pods (ADR 0010). Keep it async.
    assert inspect.iscoroutinefunction(main.healthz)


def test_readyz_reports_both_dependencies(client):
    r = client.get("/readyz")
    assert r.status_code == 200
    assert r.json() == {"status": "ready", "checks": {"db": True, "redis": True}}


def test_every_response_has_served_by_header(client):
    for path in ("/healthz", "/api/work?iterations=10", "/api/items/1", "/does-not-exist"):
        assert client.get(path).headers.get("x-served-by"), path


# ------------------------------------------------------------------ work ---


def test_work_uses_default_iterations(client):
    r = client.get("/api/work")
    assert r.status_code == 200
    body = r.json()
    assert body["iterations"] > 0
    assert len(body["digest"]) == 16


def test_work_custom_iterations_is_deterministic(client):
    a = client.get("/api/work", params={"iterations": 1000}).json()
    b = client.get("/api/work", params={"iterations": 1000}).json()
    assert a["iterations"] == 1000
    assert a["digest"] == b["digest"]


def test_work_rejects_bad_iterations(client):
    assert client.get("/api/work", params={"iterations": 0}).status_code == 422
    assert client.get("/api/work", params={"iterations": 10**9}).status_code == 422


# ----------------------------------------------------------------- items ---


def test_item_read_through_cache(client, clear_item_cache):
    first = client.get("/api/items/42")
    assert first.status_code == 200
    assert first.headers["x-cache"] == "MISS"
    assert first.json()["id"] == 42
    assert cache.client.exists("item:42")

    second = client.get("/api/items/42")
    assert second.headers["x-cache"] == "HIT"
    assert second.json() == first.json()


def test_item_seeded_range(client):
    assert client.get("/api/items/1").status_code == 200
    assert client.get("/api/items/10000").status_code == 200


def test_item_not_found(client):
    r = client.get("/api/items/999999")
    assert r.status_code == 404


# ---------------------------------------------------------------- orders ---


def test_create_order(client):
    r = client.post("/api/orders", json={"item_id": 7, "quantity": 3})
    assert r.status_code == 201
    body = r.json()
    assert body["id"] > 0
    assert body["item_id"] == 7
    assert body["quantity"] == 3
    assert "created_at" in body


def test_create_order_unknown_item_is_404(client):
    r = client.post("/api/orders", json={"item_id": 999999, "quantity": 1})
    assert r.status_code == 404


def test_create_order_validation(client):
    assert client.post("/api/orders", json={"item_id": 1, "quantity": 0}).status_code == 422
    assert client.post("/api/orders", json={"quantity": 1}).status_code == 422


# --------------------------------------------------------------- metrics ---


def test_metrics_exposes_counters_with_route_templates(client):
    client.get("/api/items/5")
    text = client.get("/metrics").text
    assert 'http_requests_total{method="GET",route="/api/items/{item_id}",status="200"}' in text
    # Raw ids must never become labels (cardinality explosion).
    assert 'route="/api/items/5"' not in text
    assert "http_request_duration_seconds_bucket" in text
    assert "http_requests_in_flight" in text
    assert "db_pool_connections_in_use" in text
    assert "db_pool_requests_waiting" in text


def test_metrics_counts_unmatched_routes_without_raw_path(client):
    client.get("/totally/random/path")
    assert 'route="unmatched"' in client.get("/metrics").text
