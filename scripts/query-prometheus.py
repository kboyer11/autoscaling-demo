#!/usr/bin/env python3
"""Summarize one experiment run from Prometheus.

Queries a time window (the k6 run) and writes the headline numbers to a JSON
file: peak pods, latency, error rate, peak requests/sec, CPU and DB pool.
Standard library only, so the harness needs no virtualenv.

Example:
    python3 scripts/query-prometheus.py --start 2026-12-08T10:00:00Z \\
        --end 2026-12-08T10:08:00Z --out results/exp1-baseline/<ts>/prom-metrics.json
"""

from __future__ import annotations

import argparse
import json
import math
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from datetime import UTC, datetime

# Same selectors as the Grafana dashboard. Health checks and /metrics are excluded.
SELECTORS = {
    "$API": 'namespace="surge", job="api", route=~"/api/.*"',
    "$API_ANY": 'namespace="surge", job="api"',
    "$CPU": 'namespace="surge", container="api"',
}

# Each query is evaluated once, at the end of the window. $D is the window length
# (e.g. 480s), so "[$D]" covers exactly the run. Subqueries ("[$D:5s]") take the
# peak of a short-window value across the run.
QUERIES: dict[str, tuple[str, str]] = {
    "peak_pods": (
        'max_over_time(kube_deployment_status_replicas_available{namespace="surge", deployment="api"}[$D])',
        "Most API pods ready at once",
    ),
    "min_pods": (
        'min_over_time(kube_deployment_status_replicas_available{namespace="surge", deployment="api"}[$D])',
        "Fewest API pods ready at once (0 means no pod was ready, e.g. readiness flapping)",
    ),
    "avg_pods": (
        'avg_over_time(kube_deployment_status_replicas_available{namespace="surge", deployment="api"}[$D])',
        "Average API pods ready during the run (cost: pod-hours = avg_pods x run hours)",
    ),
    "peak_desired_pods": (
        'max_over_time(kube_horizontalpodautoscaler_status_desired_replicas{namespace="surge"}[$D])',
        "Most pods the autoscaler asked for (no value when there is no autoscaler)",
    ),
    "requests_total": (
        "sum(increase(http_requests_total{$API}[$D]))",
        "Requests the API answered during the run. An estimate: increase() extrapolates to the "
        "window edges, so it can read ~10% high on short runs. k6's exact count is in summary.json",
    ),
    "peak_rps": (
        "max_over_time(sum(rate(http_requests_total{$API}[30s]))[$D:5s])",
        "Highest requests/sec served (30s average)",
    ),
    "error_rate_5xx": (
        '(sum(increase(http_requests_total{$API, status=~"5.."}[$D])) or vector(0))'
        " / sum(increase(http_requests_total{$API}[$D]))",
        "Share of API responses that were 5xx (k6's failure rate is in summary.json)",
    ),
    "p50_seconds": (
        "histogram_quantile(0.50, sum by (le) (increase(http_request_duration_seconds_bucket{$API}[$D])))",
        "API latency p50 over the whole run",
    ),
    "p95_seconds": (
        "histogram_quantile(0.95, sum by (le) (increase(http_request_duration_seconds_bucket{$API}[$D])))",
        "API latency p95 over the whole run",
    ),
    "p99_seconds": (
        "histogram_quantile(0.99, sum by (le) (increase(http_request_duration_seconds_bucket{$API}[$D])))",
        "API latency p99 over the whole run",
    ),
    "peak_p95_seconds": (
        "max_over_time(histogram_quantile(0.95, sum by (le) "
        "(rate(http_request_duration_seconds_bucket{$API}[30s])))[$D:5s])",
        "Worst 30s window of API latency p95",
    ),
    "peak_cpu_cores": (
        "max_over_time(sum(rate(container_cpu_usage_seconds_total{$CPU}[1m]))[$D:15s])",
        "Highest total CPU used by all API pods (cores)",
    ),
    "peak_in_flight": (
        "max_over_time(sum(http_requests_in_flight{$API_ANY})[$D:5s])",
        "Most requests being processed at once, all pods",
    ),
    "peak_db_pool_waiting": (
        "max_over_time(sum(db_pool_requests_waiting{$API_ANY})[$D:5s])",
        "Most requests waiting for a DB connection at once",
    ),
    "api_restarts": (
        "sum(increase(kube_pod_container_status_restarts_total{$CPU}[$D])) or vector(0)",
        "API container restarts during the run (liveness failures, OOM kills)",
    ),
}


# k6's own view, from its remote-write series for this run (label testid). Only
# k6 sees requests that never reached a pod (a 502 from Traefik, a reset
# connection), which matters when pods are deleted mid-request (Experiment 5).
# max_over_time, not increase(): k6 counters start at 0 for each run, and a
# series created by its first failure would be undercounted by increase().
K6_FAILED = 'k6_http_reqs_total{testid="$T", expected_response="false"}'
K6_QUERIES: dict[str, tuple[str, str]] = {
    "k6_failed_requests": (
        f"sum(max_over_time({K6_FAILED}[$D])) or vector(0)",
        "Requests k6 counted as failed (should match http_req_failed in summary.json)",
    ),
}
# Same, split by label. Saved as {"status=502 error_code=1502 name=/api/work": count}.
K6_BREAKDOWNS: dict[str, tuple[str, str]] = {
    "k6_failed_by_status": (
        f"sum by (status, error_code, name) (max_over_time({K6_FAILED}[$D]))",
        "Failed requests by HTTP status, k6 error code and route (status 0 means no response)",
    ),
}


def render(template: str, seconds: int, testid: str = "") -> str:
    # $API_ANY before $API, so the shorter name doesn't match inside the longer one.
    for key in sorted(SELECTORS, key=len, reverse=True):
        template = template.replace(key, SELECTORS[key])
    return template.replace("$D", f"{seconds}s").replace("$T", testid)


def parse_time(value: str) -> datetime:
    t = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if t.tzinfo is None:
        raise argparse.ArgumentTypeError(f"{value!r} has no timezone; use UTC like 2026-12-08T10:00:00Z")
    return t.astimezone(UTC)


def query_vector(base_url: str, promql: str, at: datetime) -> list[dict]:
    params = urllib.parse.urlencode({"query": promql, "time": f"{at.timestamp():.3f}"})
    with urllib.request.urlopen(f"{base_url}/api/v1/query?{params}", timeout=30) as resp:  # noqa: S310 (localhost only)
        body = json.load(resp)
    if body.get("status") != "success":
        raise RuntimeError(f"query failed: {body.get('error', body)}")
    return body["data"]["result"]


def query(base_url: str, promql: str, at: datetime) -> float | None:
    result = query_vector(base_url, promql, at)
    if not result:
        return None
    value = float(result[0]["value"][1])
    return None if math.isnan(value) or math.isinf(value) else value


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--start", required=True, type=parse_time, help="window start, UTC ISO-8601")
    parser.add_argument("--end", required=True, type=parse_time, help="window end, UTC ISO-8601")
    parser.add_argument("--out", required=True, help="JSON file to write")
    parser.add_argument("--url", default="http://127.0.0.1:9090", help="Prometheus base URL (port-forward)")
    parser.add_argument("--testid", default="", help="k6 testid tag of the run; adds k6's failure counts")
    args = parser.parse_args()

    if not args.url.startswith(("http://127.0.0.1:", "http://localhost:")):
        parser.error("--url must point at a localhost port-forward")
    seconds = int((args.end - args.start).total_seconds())
    if seconds <= 0:
        parser.error("--end must be after --start")
    # The testid is the runner's "<overlay>/<UTC timestamp>"; allow-list it, as
    # it goes into PromQL.
    if args.testid and not re.fullmatch(r"[A-Za-z0-9._/-]+", args.testid):
        parser.error("--testid may contain only letters, digits, . _ / -")
    queries = dict(QUERIES)
    if args.testid:
        queries.update(K6_QUERIES)

    metrics: dict[str, dict[str, object]] = {}
    failed = 0
    for name, (template, description) in queries.items():
        promql = render(template, seconds, args.testid)
        try:
            value = query(args.url, promql, args.end)
        except (OSError, RuntimeError, urllib.error.URLError) as exc:
            print(f"query-prometheus: {name}: {exc}", file=sys.stderr)
            value = None
            failed += 1
        metrics[name] = {"value": value, "description": description, "promql": promql}
    for name, (template, description) in (K6_BREAKDOWNS.items() if args.testid else []):
        promql = render(template, seconds, args.testid)
        try:
            rows = query_vector(args.url, promql, args.end)
            value = {
                " ".join(f"{k}={v}" for k, v in sorted(r["metric"].items())): float(r["value"][1]) for r in rows
            }
        except (OSError, RuntimeError, urllib.error.URLError) as exc:
            print(f"query-prometheus: {name}: {exc}", file=sys.stderr)
            value = None
            failed += 1
        metrics[name] = {"value": value, "description": description, "promql": promql}

    report = {
        "window": {
            "start": args.start.strftime("%Y-%m-%dT%H:%M:%SZ"),
            "end": args.end.strftime("%Y-%m-%dT%H:%M:%SZ"),
            "seconds": seconds,
        },
        "metrics": metrics,
    }
    with open(args.out, "w", encoding="utf-8", newline="\n") as f:
        json.dump(report, f, indent=2, sort_keys=True)
        f.write("\n")

    for name, m in metrics.items():
        print(f"  {name:22} {m['value']}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
