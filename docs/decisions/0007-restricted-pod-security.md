# 0007: Enforce the "restricted" Pod Security Standard on the app namespace

**Status:** accepted

## Context
Every workload should run hardened: non-root, no privilege escalation, no Linux capabilities, a seccomp profile, a read-only root filesystem. Writing that into each manifest is easy; making sure nobody (person or agent) quietly drops it later is harder.

## Decision
- The `surge` namespace carries `pod-security.kubernetes.io/enforce: restricted`. The API server then **rejects** any pod that doesn't meet the restricted standard.
- Every container (API, Postgres, Redis) sets `runAsNonRoot`, a numeric user, `allowPrivilegeEscalation: false`, `capabilities.drop: ["ALL"]`, `seccompProfile: RuntimeDefault` and `readOnlyRootFilesystem: true`, with `emptyDir` volumes only for paths that must be writable.
- Pods don't mount a service account token, and every Service except Traefik's is `ClusterIP`.

## Alternatives considered
- **Hardening by convention only:** works until one manifest forgets a field.
- **A policy engine (Kyverno, OPA Gatekeeper):** more powerful and auditable, but another component to run and explain. Built-in Pod Security Admission covers what this project needs.

## Consequences
- Verified: a pod requesting root is refused with a list of every violated rule.
- Official images need small accommodations: Postgres runs as UID 70 with writable `/var/run/postgresql` and `/tmp`, Redis as UID 999 with an `emptyDir` at `/data`.
- Any future workload in the namespace (PgBouncer in Experiment 6) must meet the same bar.
