"""Prometheus metrics, plus the ASGI middleware that records them.

Labels use the *route template* (e.g. /api/items/{item_id}), never the raw
path. Raw paths would create one time series per item id and blow up
Prometheus memory (the "high cardinality" problem).
"""

import time

from prometheus_client import Counter, Gauge, Histogram
from prometheus_client.core import GaugeMetricFamily
from prometheus_client.registry import REGISTRY, Collector

from config import settings

REQUESTS = Counter(
    "http_requests_total",
    "HTTP requests handled, by route template, method and status code.",
    ["route", "method", "status"],
)

# Buckets reach 30s because an overloaded single pod (Experiment 1) really
# does produce multi-second latencies, and we want to measure them.
LATENCY = Histogram(
    "http_request_duration_seconds",
    "HTTP request latency in seconds, by route template.",
    ["route"],
    buckets=(0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10, 30),
)

IN_FLIGHT = Gauge("http_requests_in_flight", "HTTP requests currently being handled.")


class DbPoolCollector(Collector):
    """Read pool stats at scrape time instead of updating gauges on every request."""

    def __init__(self, pool):
        self.pool = pool

    def collect(self):
        stats = self.pool.get_stats()
        size = stats.get("pool_size", 0)
        available = stats.get("pool_available", 0)
        in_use = GaugeMetricFamily("db_pool_connections_in_use", "DB connections checked out of the pool.")
        in_use.add_metric([], size - available)
        waiting = GaugeMetricFamily("db_pool_requests_waiting", "Requests waiting for a free DB connection.")
        waiting.add_metric([], stats.get("requests_waiting", 0))
        max_size = GaugeMetricFamily("db_pool_max_size", "Configured maximum pool size.")
        max_size.add_metric([], self.pool.max_size)
        return [in_use, waiting, max_size]


def register_pool_collector(pool) -> None:
    REGISTRY.register(DbPoolCollector(pool))


class MetricsMiddleware:
    """Pure ASGI middleware: records metrics and adds the X-Served-By header.

    Written as raw ASGI (not Starlette's BaseHTTPMiddleware) because it is
    cheaper per request and doesn't interfere with streaming responses.
    """

    def __init__(self, app):
        self.app = app
        self.served_by = settings.pod_name.encode()

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http":
            await self.app(scope, receive, send)
            return

        status = {"code": 500}  # if the app crashes before responding, count it as 500

        async def send_wrapper(message):
            if message["type"] == "http.response.start":
                status["code"] = message["status"]
                message.setdefault("headers", [])
                message["headers"] = list(message["headers"]) + [(b"x-served-by", self.served_by)]
            await send(message)

        IN_FLIGHT.inc()
        start = time.perf_counter()
        try:
            await self.app(scope, receive, send_wrapper)
        finally:
            elapsed = time.perf_counter() - start
            IN_FLIGHT.dec()
            # FastAPI stores the matched route in the scope during routing.
            route = scope.get("route")
            template = getattr(route, "path", None) or "unmatched"
            REQUESTS.labels(template, scope["method"], str(status["code"])).inc()
            LATENCY.labels(template).observe(elapsed)
