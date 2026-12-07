# 0006: Traefik as the ingress controller

**Status:** accepted

## Context
Traffic from k6 must enter the cluster through one L7 load balancer that spreads requests across all ready API pods and stops routing to pods that are shutting down. ingress-nginx, the long-time default, has been retired by the Kubernetes project, so new work shouldn't start on it.

## Decision
Install Traefik v3 with its official Helm chart (pinned version), exposed as a NodePort (30080) that kind maps to `127.0.0.1:8080`. Routing uses a standard Kubernetes `Ingress` resource with `ingressClassName: traefik`. The dashboard, the TLS entry point and Gateway API support are turned off because the lab doesn't use them.

## Alternatives considered
- **ingress-nginx:** retired; no future fixes.
- **Gateway API (via Traefik or Envoy Gateway):** the newer standard, but more objects to explain for one HTTP route. Easy to adopt later because Traefik supports it.
- **Envoy-based controllers (Contour, Emissary):** capable, but heavier to run in an 8 GB budget.
- **No ingress (port-forward to a Service):** port-forward isn't a load balancer and would itself become the bottleneck under load.

## Consequences
- Load distribution is visible through the `X-Served-By` header on each response.
- Traefik watches the Service's endpoints and stops routing to a pod once it starts terminating. Our pods sleep 5s in `preStop` so they keep serving while Traefik catches up; together this gave 0 failed requests out of 152 during a rolling restart.
- Traefik has its own resource limits (1 CPU). If it ever becomes the bottleneck under load, the experiments must say so.
