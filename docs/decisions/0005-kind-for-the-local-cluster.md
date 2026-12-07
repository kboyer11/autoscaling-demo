# 0005: kind for the local Kubernetes cluster

**Status:** accepted

## Context
The experiments need a real multi-node Kubernetes cluster that runs on a laptop for free, starts in about a minute, can be thrown away and rebuilt identically, and also runs in GitHub Actions.

## Decision
Use kind (Kubernetes in Docker): 1 control-plane and 2 worker nodes, each a Docker container. The node image is pinned by tag and digest. Our API image is loaded straight into the nodes with `kind load docker-image`, so no registry is needed. Port 8080 on `127.0.0.1` maps to Traefik's NodePort.

## Alternatives considered
- **k3d (k3s in Docker):** lighter, but k3s swaps in its own components (SQLite, built-in Traefik and load balancer), so it's less like a standard cluster.
- **minikube:** usually a single node; multi-node support is less central to it.
- **Docker Desktop's built-in Kubernetes:** one node, version tied to Docker Desktop, can't be pinned or recreated from config.
- **A cloud cluster:** realistic, but costs money and needs teardown discipline. Kept for the optional final phase.

## Consequences
- `make cluster-up` / `make cluster-down` rebuild the whole cluster from one config file, and CI can use the same file through `helm/kind-action`.
- Nodes share the laptop's CPU with k6, so absolute numbers are laptop numbers; experiments compare against each other, not against production.
- The host needs cgroup v2 (Kubernetes 1.35+). On Windows this required updating WSL and forcing cgroup v2; see learning notes.
