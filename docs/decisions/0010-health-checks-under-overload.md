# 0010: Health checks must answer while the API is overloaded

**Status:** accepted (Phase 4 follow-up)

## Context
In Experiment 1 (`results/exp1-baseline/20261209T002821Z/`), one pod at its 0.25 CPU limit had up to 36 requests in progress. Its probes timed out: readiness (3 s) took it out of Traefik, then liveness (2 s, 3 failures) made the kubelet restart it 5 times in 8 minutes. 5,671 of 10,294 requests got a 503 because no pod was ready, and after the load stopped the pod sat in CrashLoopBackOff.

A liveness probe should mean "this process is stuck and a restart would help". Here the process was busy, not stuck, and every restart made things worse.

Hypothesis: `/healthz` was a sync `def` endpoint, so it waited for the same thread pool as the CPU-heavy `/api/work`.

## Options
- A. Make `/healthz` `async def`. It then runs on the event loop and doesn't queue behind work requests.
- B. Make liveness more tolerant: timeout 2 s to 5 s, failureThreshold 3 to 6.
- C. Shed load: cap concurrent requests (uvicorn `--limit-concurrency`) so excess requests get a fast 503 instead of a long wait.
- D. Change nothing and rely on autoscaling. Doesn't fix it: any single pod can still be overloaded during scale-up.

## Decision
A plus B. Readiness is left as it is: it still fails under overload, which takes a drowning pod out of rotation. That's the right call once there are other pods to take its traffic. C may come later as its own experiment.

## Result
Rerun with only this change (`results/exp1-baseline/20261209T005755Z/`), same profile:

| | Before | After |
|---|---|---|
| Liveness failures / restarts | several / 5 | 0 / 0 |
| Requests answered | 4,505 | 6,607 |
| Failed | 56.24% | 30.56% |
| Peak requests/sec served | 11.7 | 18.7 |
| Pod after the run | CrashLoopBackOff | Ready |

The hypothesis held: with `/healthz` off the thread pool, liveness never failed. Readiness still timed out 25 times, which caused the remaining 503s.

## Consequences
- A genuinely hung pod now takes up to about 60 s to be restarted instead of about 30 s.
- `/healthz` must stay `async def` and must never block. A test checks that it's a coroutine.
- The rerun is the Experiment 1 baseline from now on. The first run stays in `results/` as the "before".
- With one pod, readiness failing still means no pod at all. Experiment 2 shows how this plays out with several pods.
