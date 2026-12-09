# 0011: Experiment 2 scales on CPU with the HPA's default behavior

**Status:** accepted (Phase 5)

## Context
Experiment 1 showed one pod serves about 16 requests/sec of the test mix at its 0.25 CPU limit, while the standard profile peaks near 55-60. `/api/work` is CPU-bound, so CPU tracks load closely. The question for Experiment 2 is how far Kubernetes' standard autoscaler gets with no tuning.

## Decision
- A HorizontalPodAutoscaler (`autoscaling/v2`) on the API Deployment: 1 to 10 pods, target 60% average CPU utilization.
- Utilization is measured against the CPU request (100m), so 60% means about 60m per pod. Pods can still burst to their 250m limit while new pods start.
- The HPA's `behavior` is left at the defaults: scale up by up to 100% or 4 pods per 15 s, whichever is more, with no wait; scale down only after 5 minutes of lower usage. Experiment 3 tunes these, so this run is the untuned reference.
- The overlay removes `replicas` from the Deployment. Otherwise every `kubectl apply` would reset a scaled-up Deployment to 1 pod.
- `deploy.sh` deletes the HPA when the chosen overlay doesn't define one, because `kubectl apply` never deletes objects. Without that, rerunning Experiment 1 after Experiment 2 would still autoscale.

## Alternatives considered
- Higher target (80-90%): fewer pods, but pods are already near their limit before help arrives.
- Lower target (30-40%): faster relief, but more pods than needed and more churn.
- `minReplicas: 2`: removes the single-pod bottleneck at the start of a ramp, at the cost of always running 2 pods. Saved for Experiment 3, so this experiment changes only one thing.

## Consequences
- 10 pods at their limits is 2.5 CPUs. That fits the 4 CPU budget next to Postgres, Redis and monitoring, but k6 shares the same machine.
- Each run takes about 15 minutes, because the runner waits for the 5-minute scale-down.
- 10 pods × a pool of 10 connections = 100, Postgres's default `max_connections`. In the first run the last pods couldn't fill their pools ("too many clients already"). No request waited for a connection, but raising `maxReplicas` without addressing this would hit the database ceiling (Experiment 6).
- The HPA reacts to CPU averaged over the last metrics-server sample (every 15 s), and new pods need a startup and readiness delay before they take traffic. That delay is what Experiment 3 tries to shrink.
