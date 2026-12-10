# loadtest/AGENTS.md

Rules for the k6 load tests. The root [AGENTS.md](../AGENTS.md) applies too; its Hard Rules always win.

## Non-negotiable: only hit what the owner owns

k6 targets **only** the local stack: `http://localhost:8080` (Traefik in kind) or `http://localhost:8000` (compose). The base URL comes from an env var (`BASE_URL`) with a localhost default. **Never** point a load test at a public URL, a third-party API, a cloud endpoint, or anything else, even "just to compare". That is a denial-of-service attack. The cloud phase (11) needs the owner's explicit approval, and the load source then targets only the owner's own cluster.

## Files

```
loadtest/
├── scenario.js          # the one k6 script
└── profiles/
    ├── smoke.json       # ≤ 20 VUs, ~1 min, used by CI
    ├── standard.json    # ramp to ~300 VUs over ~8 min; must clearly overload 1 pod
    ├── spike.json       # 0 to 300 VUs in 1 min; shows how fast capacity arrives (Exp 2 vs 3)
    └── heavy.json       # higher, for bigger machines
```

Profiles are plain data (stages, thresholds, maybe `sleep` range), loaded by `scenario.js` via `open()` and selected with an env var (`PROFILE=standard`). Keep logic in `scenario.js`, numbers in profiles.

## Scenario rules

- Traffic mix: about **70% `GET /api/work`**, **20% `GET /api/items/{random 1..10000}`**, **10% `POST /api/orders`** (random existing item, small quantity). Changing the mix changes every experiment's meaning, so it needs an ADR.
- Executor: `ramping-vus` with stages from the profile.
- Tag requests with a stable `name` (e.g. `name: "/api/items/{id}"`) so k6 metrics don't explode into one series per id, mirroring the API's route-template labels.
- Thresholds: p95 latency and error rate (`http_req_failed`). Values live in the profile. **Never loosen a threshold to make a run pass.** A failing threshold is a finding.
- Checks: status code expected per endpoint; record `X-Served-By` to show distribution across pods (as a tag or a counter, not a high-cardinality metric per request).
- Think time: small randomized `sleep` so VUs don't synchronize; document the value.
- No secrets in the script. The API has no auth; if that ever changes, credentials come from env vars, never the file.

## Outputs

- Prometheus remote write: `-o experimental-prometheus-rw` with `K6_PROMETHEUS_RW_SERVER_URL=http://127.0.0.1:<port>/api/v1/write` (port-forward to Prometheus) and `K6_PROMETHEUS_RW_TREND_STATS="p(50),p(95),p(99),avg,max"`. k6 2.4 (pinned) still has this output but marks it deprecated, planned for removal in k6 v3 in favor of OpenTelemetry. Before bumping k6 to v3, plan the move (ADR 0009). `run-experiment.sh` passes `--no-usage-report` so k6 sends no usage statistics.
- `handleSummary()` writes `summary.json` and `summary.html` into the results directory passed by `run-experiment.sh` (env var), plus a short stdout summary.
- No external report services. Don't import remote modules from URLs at runtime unless the URL is version-pinned (e.g. `https://jslib.k6.io/<lib>/<exact-version>/index.js`); prefer vendoring or plain JS.

## Tuning guidance

- The `standard` profile must visibly overload a single pod (Exp 1) on the owner's machine with Docker limited to 4 CPUs / 8 GB. Tune VUs/`WORK_ITERATIONS` and say which knob you turned and why.
- k6 runs on the same machine as the cluster and competes for CPU. Note it in every results `notes.md`; keep the API's CPU requests small so the API saturates first.
- The `smoke` profile must finish in about a minute and pass reliably on a GitHub Actions runner (2 vCPU), because it gates CI.

## Verification

```bash
k6 run --vus 1 --iterations 5 loadtest/scenario.js          # script sanity
PROFILE=smoke k6 run loadtest/scenario.js                    # full smoke
```
Confirm in Prometheus/Grafana that k6 metrics arrive (VUs panel) before running long profiles.
