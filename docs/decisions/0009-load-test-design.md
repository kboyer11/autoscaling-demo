# 0009: Load test design: virtual users with think time, sized to one pod

**Status:** accepted (Phase 4)

## Context
Every experiment runs the same load test, so its shape decides what the results mean. One API pod is capped at 0.25 CPU. In the smoke run it used 0.1 cores to serve 3.4 requests/sec, so it tops out around 8 requests/sec. The autoscaler can add up to 10 pods, about 80 requests/sec.

Correction, measured later: at saturation one pod served about 16 requests/sec of this mix (`results/exp1-baseline/20261209T005755Z/`). The low-load smoke run overstated the cost per request. So the standard profile's peak is about 3.5x one pod, and 10 pods have room to spare. The decision below stands.

## Decision
- k6 `ramping-vus`: simulated users who each send a request, wait, and repeat. The mix is about 70% `/api/work` (CPU), 20% item reads (cache), 10% orders (DB writes).
- Think time is random between 3 and 7 seconds in `standard` and `heavy`, so 300 users send about 55 to 60 requests/sec at peak: about 7 times one pod, and within what 10 pods can serve.
- Thresholds are the same in every profile: p95 under 500 ms and under 1% failed requests. A failing threshold is a result, never a reason to loosen it.
- `scripts/run-experiment.sh` runs the whole thing and saves k6's summary, Prometheus numbers for the k6 time window, and the run conditions to `results/<overlay>/<UTC time>/`.
- k6 pushes metrics to Prometheus with the `experimental-prometheus-rw` output.

## Alternatives considered
- Constant arrival rate (k6 sends N requests/sec no matter how slow responses are): models open internet traffic better, but needs a large VU pool to keep up when the API slows, and "300 users" is easier to explain than "60 requests/sec".
- Less think time (about 1 second): 300 users would send about 250 requests/sec, more than 10 pods can serve, so no experiment could pass.
- k6's OpenTelemetry output: k6 2.4 marks the Prometheus output deprecated and recommends OpenTelemetry. That would need Prometheus's OTLP receiver and different metric names on the dashboard. Remote write is what this project's plan specifies and still works in the pinned k6 2.4.

## Consequences
- Simulated users wait for each response before sending again, so an overloaded API also lowers the request rate it receives. Latency and errors show the overload more than the request rate does.
- k6 runs on the same machine as the cluster and shares its CPU. Every run records that in `run-meta.json`.
- Moving to k6 v3 means replacing the Prometheus output with OpenTelemetry (Prometheus OTLP receiver, renamed metrics on the k6 dashboard panels).
