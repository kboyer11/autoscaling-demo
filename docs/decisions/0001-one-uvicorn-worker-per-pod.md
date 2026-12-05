# 0001: One uvicorn worker per pod, with sync (threadpool) endpoints

**Status:** accepted (Phase 1)

## Context
Python has a GIL, so one process can't use many cores for Python code. The usual fix is several worker processes per container (gunicorn `-w 4`). But this project measures *Kubernetes* autoscaling, and the HPA decides based on per-pod CPU measured against the pod's CPU `request`.

## Decision
- Run exactly **one uvicorn worker per pod**. Add capacity by adding pods.
- Write endpoints as plain `def`, not `async def`. FastAPI runs `def` endpoints in a threadpool (anyio's, 40 threads by default), so the CPU-heavy PBKDF2 call in `/api/work` and blocking psycopg calls never block the event loop. `/healthz` and `/readyz` stay responsive while work runs.

## Alternatives considered
- **Several workers per pod:** the pod's CPU usage becomes the sum of hidden processes, scaling happens in two layers (workers and pods), and per-pod metrics become harder to read. It also multiplies DB connections per pod, which would muddy Experiment 6.
- **`async def` + async drivers:** good for I/O-bound work, but CPU-bound PBKDF2 inside `async def` would block the event loop and every other request on the pod.

## Consequences
- One pod ≈ one schedulable unit of capacity, so "pods" in the results table maps directly to throughput.
- The CPU limit (250m from Phase 2) caps each pod well below one core, so one worker is never the bottleneck before the limit is.
- Startup is one process, which keeps pod start fast (this matters in Experiment 3).
