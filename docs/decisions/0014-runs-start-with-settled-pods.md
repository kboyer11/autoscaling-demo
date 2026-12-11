# 0014: Experiment runs start with pods older than 5 minutes

**Status:** accepted (Phase 6 follow-up)

## Context
The HPA ignores the CPU of a pod that is younger than 5 minutes and not ready (`--horizontal-pod-autoscaler-cpu-initialization-period`). The rule exists so startup CPU doesn't trigger scaling. But an overloaded single pod also fails readiness on and off. If that pod is young, the HPA gets no CPU reading at all and can't scale up.

That happened in `results/exp3-hpa-tuned/20261210T031056Z/`. The runner had just deployed a new image, so the only pod was about a minute old when the spike started. The HPA logged "did not receive metrics for targeted pods (pods might be unready)" 14 times and held at 1 pod for about 270 s: 31.5% of requests failed. Whether a run hit this depended on whether the deploy just before it had changed the image.

## Decision
`scripts/run-experiment.sh` waits, on overlays with an HPA, until every API pod is at least 320 s old (`MIN_POD_AGE`, 5 minutes plus margin) before starting k6. The wait is recorded as `pod_age_wait_seconds` in `run-meta.json`. Runs without an HPA skip it.

## Alternatives considered
- Lower the initialization period: it's a kube-controller-manager flag, so it changes the cluster, not the experiment, and kind needs a custom config for it.
- Start the run from `minReplicas: 2`: it does avoid this (see the exp3-min2 run), but it changes the variable being measured.
- Leave it: runs would differ depending on whether the image changed, which is not a fair comparison.

## Consequences
- A run right after a code change takes up to about 5 extra minutes.
- Experiments 2 and 3 measure "load hits a settled deployment", not "load hits a just-deployed one". A spike during a deploy is a real scenario, but it's a different experiment.
- Earlier runs didn't have this wait. The first Experiment 3 run started on a fresh pod and scaled in time, so its result stands, but it was luckier than the setup guaranteed.
