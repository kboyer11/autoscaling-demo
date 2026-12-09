# 0010: Health checks must answer while the API is overloaded

**Status:** proposed (Phase 4). The owner picks the fix; Experiment 1 is rerun after it, since it changes the base.

## Context
In Experiment 1 (`results/exp1-baseline/20261209T002821Z/`), one pod at its 0.25 CPU limit had up to 36 requests in progress. Its probes timed out: readiness (3 s) took it out of Traefik, then liveness (2 s, 3 failures) made the kubelet restart it 5 times in 8 minutes. 5,671 of 10,294 requests got a 503 because no pod was ready, and after the load stopped the pod sat in CrashLoopBackOff.

A liveness probe should mean "this process is stuck and a restart would help". Here the process was busy, not stuck, and every restart made things worse.

Likely cause (hypothesis): `/healthz` and `/readyz` are sync `def` endpoints, so they wait for the same thread pool as the CPU-heavy `/api/work`. The CPU limit also throttles the whole process.

## Options
- A. Make `/healthz` `async def`. It then runs on the event loop and doesn't queue behind work requests. Smallest change; tests the hypothesis directly.
- B. Make liveness more tolerant: timeout 2 s to 5 s, failureThreshold 3 to 6. Fewer false kills, but slower to catch a truly stuck pod.
- C. Shed load: cap concurrent requests (uvicorn `--limit-concurrency`) so excess requests get a fast 503 instead of a 20 s wait. Changes what users see, so it's a bigger design decision.
- D. Change nothing and rely on autoscaling. Doesn't fix it: any single pod can still be overloaded during scale-up.

## Recommendation
A plus B, then rerun Experiment 1 to measure the difference. Leave readiness failing under overload: taking a drowning pod out of rotation is reasonable once there are other pods to take its traffic. Consider C later as its own experiment.

## Consequences
- A changes base code, so every experiment gets it, and Experiment 1 must be rerun so later experiments compare against the fixed baseline. The first run stays in `results/` as the "before".
- B means a genuinely hung pod takes up to about 60 s to be restarted instead of about 30 s.
