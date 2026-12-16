# k8s/AGENTS.md

Rules for the kind cluster, Kustomize manifests, Helm installs (`helm-values/`) and the Grafana dashboard (`observability/`). The root [AGENTS.md](../AGENTS.md) applies too; its Hard Rules always win.

## Safety first: the context guard

Every command in this area runs against the local kind cluster only. Before any `kubectl` or `helm` call:

```bash
test "$(kubectl config current-context)" = "kind-surge" || { echo "Refusing: not on kind-surge"; exit 1; }
```

In scripts and Makefile targets, prefer passing `--context kind-surge` (kubectl) / `--kube-context kind-surge` (helm) explicitly. Never run `kubectl delete` with `--all-namespaces`, `-A`, or without a namespace. `cluster-down` is `kind delete cluster --name surge` and nothing broader.

## Layout

```
k8s/
├── cluster/kind-config.yaml     # 1 control-plane + 2 workers, 127.0.0.1:8080 → NodePort 30080
├── base/                        # everything shared by all experiments
│   ├── kustomization.yaml
│   ├── namespace.yaml           # surge, with Pod Security "restricted" enforced
│   ├── api.yaml                 # Deployment + Service + Ingress
│   ├── api-servicemonitor.yaml  # Prometheus scrapes /metrics every 5s (needs `make monitoring` first)
│   ├── postgres.yaml            # StatefulSet + Service
│   └── redis.yaml               # Deployment + Service
└── overlays/
    ├── exp1-baseline/           # replicas: 1, no HPA
    ├── exp2-hpa-cpu/            # + HPA: min 1, max 10, 60% CPU
    ├── exp3-hpa-tuned/          # exp2 + 40% target + faster probes
    ├── exp3-min2/               # exp3 + minReplicas 2 (cost vs latency)
    ├── exp4-keda-rps/           # ScaledObject; our HPA must NOT exist
    ├── exp5-chaos/              # same as exp3; chaos runs from scripts/ (graceful-shutdown settings are in the base)
    ├── exp6-db-bottleneck/      # exp3 + Postgres max_connections 50
    └── exp6-pgbouncer/          # exp6-db-bottleneck + PgBouncer between api and postgres
```

One file per component, holding all of its objects. Create overlay directories as phases need them. Delete a directory's `.gitkeep` once it contains real files.

## Kustomize rules

- Apply with `kubectl apply -k k8s/overlays/<exp>`. Never apply `base/` directly for an experiment.
- **One variable per experiment.** Each overlay should differ from its predecessor only in what the experiment tests. If an overlay needs an unrelated tweak, it belongs in `base/` (and then every experiment gets it).
- Overlays patch with strategic-merge or JSON6902 patches; don't copy whole base files into overlays.
- Every overlay sets `namespace: surge`. The base's namespace only applies to base files, so a resource added in an overlay (like `hpa.yaml`) otherwise lands in `default`.
- An overlay with an HPA removes `/spec/replicas` from the API Deployment, so a re-apply doesn't reset the HPA's pod count. `deploy.sh` deletes `hpa/api` when the overlay has no HPA, because `kubectl apply` never deletes.
- `exp4-keda-rps` must **remove** any HPA (a `$patch: delete` or by not inheriting it). KEDA creates and owns its own HPA; two HPAs on one Deployment fight.
- Images: `newTag` set to the built tag (git short SHA, or `<sha>-dirty-<unix-ts>` for an uncommitted tree) via `kustomize edit set image` in the `deploy` target, or `images:` in the kustomization. Never `:latest`. `imagePullPolicy: IfNotPresent`.
- Labels: `app.kubernetes.io/name`, `app.kubernetes.io/component` (`api`, `postgres`, `redis`, `pgbouncer`), `app.kubernetes.io/part-of: surge`. Selectors stay stable across overlays.

## The API Deployment (fixed numbers, from HANDOFF.md)

| Setting | Value | Why |
|---|---|---|
| `resources.requests.cpu` | `100m` | Small on purpose, so scaling triggers on a laptop. HPA % is relative to this. |
| `resources.limits.cpu` | `250m` | Caps each pod; makes saturation visible |
| memory request / limit | `128Mi` / `256Mi` | |
| replicas (base) | `1` | Overlays/HPA decide more |
| liveness | `GET /healthz`, timeout 5s, failureThreshold 6 | Never points at `/readyz`. Must tolerate a busy pod; `/healthz` stays `async def` (ADR 0010) |
| readiness | `GET /readyz` | Tighten timings in Exp 3, not before |
| `lifecycle.preStop` | `sleep 5` | Gives Traefik/endpoints time to stop routing before SIGTERM |
| `terminationGracePeriodSeconds` | `30` (default) | Must exceed `preStop` (5) + uvicorn graceful timeout (20) |
| env `POD_NAME` | downward API `metadata.name` | Feeds `X-Served-By` |
| ports | `8000` named `http` | ServiceMonitor scrapes the named port |

`preStop` uses an `exec` of `sleep 5` (the Debian slim base includes coreutils). Verify it works by deleting a pod under light load and checking for failed requests.

Changing any of these numbers changes experiment results: record why in the overlay (comment) and in the relevant ADR/notes.

## Security baseline for every workload we own

```yaml
spec:
  automountServiceAccountToken: false
  securityContext:
    runAsNonRoot: true
    seccompProfile: { type: RuntimeDefault }
  containers:
    - securityContext:
        allowPrivilegeEscalation: false
        readOnlyRootFilesystem: true      # add emptyDir mounts for paths that must be writable
        capabilities: { drop: ["ALL"] }
```

- API: `runAsUser: 10001`, `runAsGroup: 10001`, read-only root FS works as-is (no file writes).
- Postgres/Redis official images: they run as their own non-root users (`postgres` 70 on alpine, `redis` 999). Set `fsGroup` so the PVC is writable; Postgres needs writable `/var/run/postgresql` (emptyDir) for read-only root FS. If an image genuinely can't run hardened, document the exception inline rather than dropping the baseline silently.
- Postgres and Redis Services are `ClusterIP`. Only Traefik is exposed (NodePort 30080 → host `127.0.0.1:8080`).
- No `hostPath`, `hostNetwork`, `hostPID`, privileged containers, or `NodePort`s other than Traefik's.
- Requests and limits on every container, including Postgres, Redis, PgBouncer.

## Secrets

- The Postgres credentials Secret is created at deploy time from the gitignored `.env`:
  `kubectl create secret generic postgres-credentials -n surge --from-env-file=.env --dry-run=client -o yaml | kubectl apply -f -`
  (Narrow it to only the keys needed if `.env` grows.) Don't use a kustomize `secretGenerator` pointing outside the kustomization root, and never commit a Secret with real data.
- The API gets `DATABASE_URL` assembled from Secret keys (env `valueFrom.secretKeyRef` plus `$(VAR)` interpolation), not a literal string in YAML.
- Grafana admin credentials: Secret created from `.env` at install time, referenced by `grafana.admin.existingSecret` in values. Never commit the chart default password.

## kind cluster

- Cluster name `surge`; config `k8s/cluster/kind-config.yaml`; node image pinned to an exact `kindest/node:vX.Y.Z@sha256:…` matching the kind release notes.
- `extraPortMappings`: `containerPort: 30080`, `hostPort: 8080`, `listenAddress: "127.0.0.1"`, defined on the control-plane node only. A NodePort is open on every node, so the mapping reaches Traefik wherever its pod runs.
- Load images with `kind load docker-image <image:tag> --name surge`. Rebuilding with the same tag and not reloading is the #1 "my change didn't deploy" bug.
- Budget: the whole cluster plus monitoring must fit **4 CPUs / 8 GB**. Keep Prometheus retention short and scrape intervals sane (15s default; 5s only for the API ServiceMonitor if the experiments need resolution). Report actual usage (`kubectl top nodes`) in the phase report.

## Helm

- Values files live in `helm-values/<release>.yaml`; chart versions are pinned in the Makefile (one variable per chart) and in `docs/versions.md`.
- Use `helm upgrade --install <release> <repo/chart> --version X.Y.Z -n <ns> --create-namespace -f helm-values/<release>.yaml --wait` so installs are idempotent.
- Official repos only: `traefik/traefik`, `prometheus-community/kube-prometheus-stack`, `metrics-server/metrics-server`, `kedacore/keda`.
- **Traefik**, not ingress-nginx (retired). Service type NodePort, `web` entrypoint on 30080. Disable the Traefik dashboard's public exposure.
- **metrics-server** on kind needs `--kubelet-insecure-tls`. This is the *only* allowed TLS-verification bypass in the repo; keep a comment saying it's kind-only.
- **kube-prometheus-stack** must set `prometheus.prometheusSpec.serviceMonitorSelectorNilUsesHelmValues=false` and `prometheus.prometheusSpec.enableRemoteWriteReceiver=true`. Disable components we don't use (e.g. Alertmanager) to save RAM, and say so in the values file.
- Don't paste huge default values files. Commit only the overrides, each with a comment saying why.

## Autoscaling objects

- HPA: `autoscaling/v2`, targets the API Deployment, `minReplicas: 1`, `maxReplicas: 10`, CPU 60% (Exp 2). Exp 3 adds `behavior` (fast scale-up: up to 100% or +N pods per 15s with 0s stabilization; conservative scale-down) and documents the numbers.
- Never set HPA and a manual `replicas` in the same overlay fighting each other: when an HPA exists, the overlay should not pin `replicas` (or should match `minReplicas`).
- KEDA `ScaledObject` (Exp 4): Prometheus trigger, query on per-pod request rate from `http_requests_total`, threshold tuned so scaling is visible within the standard profile; `minReplicaCount`/`maxReplicaCount` explicit; document scale-to-zero trade-offs in the ADR.
- After applying, `kubectl get hpa -n surge` must show real numbers, not `<unknown>`. If it shows `<unknown>`, check metrics-server and CPU requests first.

## Observability files

- `observability/grafana-dashboard.json` is provisioned via a ConfigMap labeled `grafana_dashboard: "1"` in the monitoring namespace, generated by `observability/kustomization.yaml` (`kubectl apply -k observability`, run by `make monitoring`). Export from Grafana, then strip instance-specific fields (`id`, `version`, datasource UIDs → use a `${datasource}` variable) before committing.
- Panels and queries must use the metric names in root AGENTS.md §9. When a metric changes, the dashboard changes in the same change.
- ServiceMonitor for the API selects the Service by label, scrapes port `http` path `/metrics`, and carries whatever labels the Prometheus selector needs.

## Verification for any change here

```bash
kubectl --context kind-surge apply -k k8s/overlays/<exp> --dry-run=server   # validate first
kubectl --context kind-surge apply -k k8s/overlays/<exp>
kubectl --context kind-surge -n surge rollout status deploy/api --timeout=120s
kubectl --context kind-surge -n surge get pods,svc,ingress,hpa
curl -fsS -i http://localhost:8080/api/items/1     # must go through Traefik and show X-Served-By
```

If something isn't Ready, `kubectl describe` and `kubectl logs --previous` before changing anything.
