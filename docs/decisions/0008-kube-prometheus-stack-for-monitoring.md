# 0008: kube-prometheus-stack for monitoring, trimmed for a laptop

**Status:** accepted (Phase 3)

## Context
Every experiment is judged by measurements over time: pod count, requests/sec, latency, errors, CPU and the DB pool. Those need a time-series database and a dashboard. The HPA also needs pod CPU from metrics-server. Everything has to fit in 4 CPUs / 8 GB next to the cluster and the load test.

## Decision
- metrics-server from its official chart, with `--kubelet-insecure-tls` because kind's kubelets use self-signed certificates. This is the only TLS bypass in the repo.
- kube-prometheus-stack from its official chart. It installs Prometheus, Grafana, kube-state-metrics and node-exporter, and the Prometheus Operator, which lets us declare scrape targets as ServiceMonitor objects.
- Prometheus finds every ServiceMonitor in the cluster (`serviceMonitorSelectorNilUsesHelmValues=false`) and accepts remote write so k6 can push its metrics.
- The API is scraped every 5s; everything else every 15s. Retention is 2 days.
- Off: Alertmanager, default alert rules, and the etcd, scheduler, controller-manager and kube-proxy scrapes, which kind makes unreachable.
- Dashboards open without a login (anonymous, read-only Viewer role). This is acceptable only because Grafana is reachable solely through a port-forward on 127.0.0.1. The admin account, for settings, uses a password generated into `.env` and passed as a Secret. The dashboard lives in git and is loaded from a ConfigMap.

## Alternatives considered
- Prometheus and Grafana charts installed separately: more wiring for the same result, and no ServiceMonitor support without the operator.
- Grafana Cloud or another hosted service: needs an account and sends data off the laptop.
- metrics-server only: enough for the HPA, but shows no latency, errors or history.

## Consequences
- Idle usage of the whole cluster rose from about 1.5 GB to about 2.6 GB.
- The base manifests now include a ServiceMonitor, so monitoring must be installed before the app (`make up` does this in order, and `deploy.sh` checks for it).
- Dashboard changes are made in `observability/grafana-dashboard.json`, not in the Grafana UI.
