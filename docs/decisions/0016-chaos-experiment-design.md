# 0016: Experiment 5 deletes pods gracefully, keeps one, and counts failures at k6

**Status:** accepted (Phase 8)

## Context
Experiment 5 asks whether the API survives losing pods under load. The protections were built in Phase 2 and are in the base: preStop sleeps 5 s so Traefik stops routing to the pod first, then SIGTERM, then uvicorn finishes in-flight requests for up to 20 s, inside a 30 s grace period. Readiness keeps a new pod out of rotation until it answers.

Three things had to be decided: how pods are killed, what happens when only one is left, and where failures are counted.

## Decision
- `scripts/chaos.sh` deletes one random ready API pod every 20 s with a normal (graceful) `kubectl delete`. That's what happens in a node drain, a rollout or a scale-down, and it's what the protections are for. Force-killing (`--grace-period=0`) would be a different experiment.
- `--keep-one` is on by default: no kill when only one pod is ready. A manual test showed why. Deleting the only pod gave 18 of 78 requests a 503 for about 9 s. A terminating pod leaves Traefik's endpoints at once, and nothing else can take traffic until the replacement is ready. That measures an outage, not the loss of one replica.
- Failures are counted from k6's own series in Prometheus (`k6_http_reqs_total` with `expected_response="false"`, by status and error code), not from the API's metrics. A request that dies with its pod never reaches the API's counters.
- The overlay is identical to Experiment 3, and the comparison is a control run of Experiment 3 on the same profile and image, just before the chaos run.
- Chaos is hard-locked to namespace `surge` and context `kind-surge`, whatever the environment says, and bounded by the profile's length (at most 1 hour).

## Alternatives considered
- A chaos tool (Chaos Mesh, Litmus): more kinds of failure, but another operator in the cluster and more to explain. Deleting pods needs one kubectl command.
- A PodDisruptionBudget: it limits evictions (drains), not direct deletes, so it wouldn't change this experiment.
- Kill on a fixed schedule without keep-one: simpler, but the result would mix "lost a replica" with "lost the service".

## Result
Standard profile, same image (`results/exp3-hpa-tuned/20261216T030636Z/`, `results/exp5-chaos/20261216T032259Z/`):

| | Control | Chaos (18 pods deleted) |
|---|---|---|
| Failed requests | 0 of 16,616 | 0 of 16,488 |
| k6 p95 / p99 / max | 160 ms / 207 ms / 0.9 s | 248 ms / 1,493 ms / 4.8 s |
| 10 pods ready at | t=150 | t=210 |

Graceful shutdown held: no failures. The tail came from the autoscaler. With 2 pods and one deleted every 20 s, both pods were soon replacements under 5 minutes old, the HPA ignored their CPU ("did not receive metrics for targeted pods") and held at 2 pods for about 45 s while traffic grew.

## Consequences
- Frequent pod replacement blinds a CPU-based HPA at low replica counts, the same 5-minute rule as ADR 0014. In production the same thing could happen during a crash loop or a rollout at the start of a traffic spike. A higher `minReplicas` or a non-CPU signal (Experiment 4) avoids it.
- The keep-one default means the experiment never tests a single-replica service losing its pod. That case is a known outage, documented above.
