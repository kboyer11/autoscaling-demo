# scripts/AGENTS.md

Rules for automation scripts. The root [AGENTS.md](../AGENTS.md) applies too; its Hard Rules always win.

## Inventory (current and planned)

| Script | Phase | Purpose |
|---|---|---|
| `check-prereqs.sh` | 0 ✅ | Report every tool + Docker daemon status with platform-specific install hints. Exit 1 if anything is missing/broken. |
| `lib.sh` | 2 ✅ | Shared helpers: `k`/`hm` wrappers that pin `--context kind-surge`, `log`/`die`, `image_tag` |
| `cluster-up.sh` | 2 ✅ | Create the kind cluster and install Traefik (idempotent) |
| `deploy.sh <overlay> <tag>` | 2 ✅ | Postgres Secret from `.env`, remove the autoscaler (HPA or ScaledObject) and PgBouncer when the overlay doesn't use them, apply the overlay with an image tag, wait for rollouts |
| `monitoring-up.sh` | 3 ✅ | metrics-server, kube-prometheus-stack, Grafana admin Secret (password generated into `.env` if missing), dashboard ConfigMap |
| `keda-up.sh` | 7 ✅ | KEDA via Helm into namespace `keda`; waits for the external metrics API |
| `grafana.sh` | 3 ✅ | Port-forward Grafana to `127.0.0.1:GRAFANA_PORT` and print the URL and user (never the password) |
| `run-experiment.sh <overlay> <profile> <image-tag>` | 4 ✅ | Apply overlay → wait for rollout → record start → run k6 → record end → wait for scale-down → query Prometheus → write `results/<exp>/<ts>/` |
| `chaos.sh` | 8 ✅ | Delete a random ready API pod every 20s for a bounded duration; keep-one on by default; log each kill and skip |
| `query-prometheus.py` | 4 ✅ | For a time window: peak replicas, p95/p99, error rate, peak RPS → `prom-metrics.json` |
| `make-results-table.py` | 10 | Latest run per experiment → markdown table between `<!-- RESULTS:START -->` / `<!-- RESULTS:END -->` in README |

## Bash standards

- Shebang `#!/usr/bin/env bash`, then `set -euo pipefail` (check-prereqs deliberately uses `set -uo pipefail` because it must keep going after failures, so document any such exception at the top).
- Quote every expansion: `"$var"`, `"$(cmd)"`, `"${arr[@]}"`. Never `eval`. Never build commands from unvalidated input.
- Validate arguments up front and print a usage line on error. Allow-list values (e.g. the overlay must be an existing directory under `k8s/overlays/`, and the profile an existing file under `loadtest/profiles/`).
- Must pass `shellcheck` cleanly; if a warning is intentionally ignored, add `# shellcheck disable=SCxxxx` with a reason.
- **Portable** across WSL/Linux (GNU) and macOS (BSD): avoid `sed -i` without a suffix argument, `date -d`, `readlink -f`, `grep -P`. Use `date -u +%Y-%m-%dT%H:%M:%SZ` for timestamps, or do date math in Python.
- Resolve paths relative to the repo root (`ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"`) so scripts work from any working directory.
- Use `trap … EXIT` to clean up background processes (port-forwards, chaos loops, k6) even on Ctrl-C or failure.
- Color only when stdout is a TTY (see `check-prereqs.sh`), so CI logs stay clean.
- LF line endings. New scripts need the executable bit: tell the owner to run `git update-index --chmod=+x scripts/<name>`. Makefile calls scripts via `bash scripts/<name>.sh` so the bit is not load-bearing.
- No `sudo`, no `curl | bash`, no installing software. Print a hint instead.
- Don't `set -x` around commands that expand secrets.

## Python standards

- Python 3.12+, **standard library only** (`urllib.request`, `json`, `argparse`, `datetime`) unless a dependency is clearly justified and recorded in `docs/versions.md`. The owner shouldn't need a venv to run the harness.
- `argparse` with `--help`; type hints; a `main()` guarded by `if __name__ == "__main__":`; non-zero exit on failure.
- Prometheus queries go to the port-forwarded `http://127.0.0.1:<port>` only. URL-encode PromQL with `urllib.parse.urlencode`. Set timeouts on every request.
- Use timezone-aware UTC datetimes. The run window is recorded in UTC ISO-8601 and passed through unchanged.
- Output JSON with stable key order (`sort_keys=True`, `indent=2`) so diffs are readable.

## Cluster safety (every script that touches Kubernetes)

- Run the context guard first, or pass `--context kind-surge` to every `kubectl`:
  ```bash
  test "$(kubectl config current-context)" = "kind-surge" || { echo "Refusing: not on kind-surge" >&2; exit 1; }
  ```
- Namespaces are explicit (`-n surge`). Never `-A`, never `--all`, never cluster-scoped deletes.

### chaos.sh specifics
- Targets only pods matching the API label selector in namespace `surge`. Never Postgres, Redis, PgBouncer, or other namespaces.
- Bounded: takes a duration and/or kill count and exits when done; the experiment runner also kills it on exit via `trap`.
- Uses a normal `kubectl delete pod` (graceful), since the experiment measures graceful shutdown. A `--force --grace-period=0` mode, if ever added, must be opt-in and labeled as a different experiment.
- Logs each kill as `timestamp pod-name` to the results folder and prints a final count; the count is reported in `notes.md`.
- Supports a `--keep-one` safeguard that skips a kill when only one API pod is Ready. Document in the script header whether it's on by default and why.

## run-experiment.sh specifics
- Records: overlay, profile, image tag, git SHA (and whether the tree was dirty), Docker CPU/RAM, start/end UTC timestamps, whether chaos ran, and Postgres "too many clients" refusals and client connections at the end (Exp 6).
- Waits for rollout **before** starting k6, and for scale-down (HPA default stabilization ≈ 5 min) **after**, or records that it didn't wait. Timing choices must be visible in the output.
- Writes everything to `results/<exp>/<UTC-timestamp>/`: `summary.json`, `summary.html`, `prom-metrics.json`, `run-meta.json`, `notes.md` (template the owner fills in), and the chaos log if any.
- Never overwrites a previous results folder. Never edits numbers after the fact.
- Port-forwards it opens (Prometheus for remote write and queries) bind to localhost and are torn down by `trap`.
- If k6 thresholds fail, the run is still saved. The script exits non-zero *after* saving, so CI can fail while the evidence remains.

## Testing scripts

- Run `check-prereqs.sh` in both Git Bash and WSL after changing it; behavior differs (platform detection, Docker stub).
- For harness scripts, do a dry run with the `smoke` profile before the `standard` profile.
- `bash -n script.sh` for syntax, and `shellcheck` if available.
