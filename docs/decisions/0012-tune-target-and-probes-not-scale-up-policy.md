# 0012: Experiment 3 tunes the CPU target and probes, not the scale-up policy

**Status:** accepted (Phase 6)

## Context
The plan for Experiment 3 was "aggressive scale-up behavior (e.g. allow doubling every 15 s, no stabilization on scale-up)". Kubernetes' default HPA behavior already does that: scale up immediately, by up to 100% or 4 pods per 15 s, whichever is more. In Experiment 2 the HPA never hit that limit. It added pods as fast as the CPU readings justified (1, 2, 4, 6, 8, 10), so the same settings written out explicitly would change nothing.

Two other things set how fast capacity arrives:
- When scaling starts. The HPA scales in proportion to how far average CPU is above the target. During a ramp the pods sat at 69-94% against a 60% target, always somewhat behind.
- How fast a new pod takes traffic. Idle, a new pod is Ready 6-8 s after it's created. Python's imports take about 1 s of CPU but 4-6 s under the 0.25 CPU limit (measured: 5.6 s at 0.25 CPU, 0.98 s at 1 CPU). The probes add more: startup checks every 2 s, then readiness every 5 s.

The standard profile ramps over 5 minutes, gently enough that Experiment 2's p95 stayed under 0.2 s throughout the ramp. Scale-up speed barely shows on it.

## Decision
- Experiment 3 = Experiment 2 plus:
  - CPU target 60% to 40%
  - startup probe every 1 s (was 2 s, same 60 s budget)
  - readiness every 2 s with failureThreshold 4 (was 5 s × 2). New pods join sooner, and an overloaded pod is still dropped after about the same time (8 s vs 10 s).
- Scale-up policies stay at the defaults, and the ADR says why.
- A new `spike` profile (0 to 300 VUs in 1 minute) compares Experiments 2 and 3. The standard results stay as they are.
- The probe changes live in the Experiment 3 overlay, not the base, so Experiment 2 is unchanged and needs no rerun.

## Alternatives considered
- Write out the default policies as "tuned": no measurable effect, and misleading.
- Raise the CPU limit so startup is faster: also raises each pod's serving capacity, which would invalidate the comparison with earlier experiments.
- Boost CPU only at startup (in-place pod resize): needs an extra controller. Too much machinery for a few seconds.
- `minReplicas: 2`: a cost trade-off, not a speed change. Runs separately.

## Result
One run each on the spike profile (`results/exp2-hpa-cpu/20261209T015611Z/`, `results/exp3-hpa-tuned/20261209T020854Z/`):

| | Exp 2 | Exp 3 |
|---|---|---|
| k6 p95 / p99 / max | 414 ms / 1,381 ms / 3.3 s | 201 ms / 2,955 ms / 6.2 s |
| Ramp seconds with API p95 > 0.5 s | about 60 | about 30 |
| All 10 pods ready | t=90 s | t=75 s |

The goal held: capacity arrived sooner and the painful part of the ramp was about half as long. The tail got worse. Right after the last pods joined, database and cache routes hit about 4.9 s p99 on every pod at once, while Postgres was CPU-throttled at its 0.5 CPU limit. The likely trigger is nine pods starting within about 40 s, each running the startup seed query and opening 10 connections. That isn't proven, and with one run each the p99 comparison is suggestive only.

Follow-up: skipping the seed when the data exists removed the Postgres burst on a rerun ([ADR 0013](0013-skip-seed-when-data-exists.md)).

## Consequences
- A lower target runs more pods for the same load. The results report peak pods next to latency, so the cost is visible.
- The probes check more often: about 0.5 requests/sec per pod from the kubelet instead of 0.2. That's negligible next to the load.
