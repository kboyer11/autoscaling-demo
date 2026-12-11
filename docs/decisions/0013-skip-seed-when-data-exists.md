# 0013: Skip the startup seed when the data already exists

**Status:** accepted (Phase 6 follow-up). Amends ADR 0002.

## Context
ADR 0002 has every pod run `migrate_and_seed()` at startup. Once the data exists, the `INSERT ... SELECT generate_series ... ON CONFLICT DO NOTHING` inserts nothing, but Postgres still builds and checks all 10,000 rows: about 220 ms of Postgres CPU, measured idle. ADR 0002 assumed "milliseconds".

In Experiment 3 nine pods started within about 40 s. Right after they joined, Postgres was throttled at its 0.5 CPU limit (21% of periods) and API p99 reached 1.9 s. The seed query was the likely cause, but that wasn't proven.

## Decision
Before taking the advisory lock, `migrate_and_seed()` checks whether both tables exist (`to_regclass`) and whether the last seeded item is there. If so, it logs "skipping seed" and returns. Otherwise it runs the full setup from ADR 0002 as before. It returns whether it seeded, so a test can check that a second startup takes the fast path.

## Alternatives considered
- Move setup to a Kubernetes Job: the production pattern, and it would remove the startup work entirely. More moving parts (ordering, a Job per deploy) for what is a single indexed lookup.
- Raise Postgres's CPU limit: hides the cost instead of removing it, and changes the conditions of every earlier experiment.

## Result
Rerun of Experiment 3 on the spike profile with this change (`results/exp3-hpa-tuned/20261210T034150Z/`), same queries as the first run:

| | Before | After |
|---|---|---|
| Postgres CPU during scale-up (peak, 30 s rate) | 0.12 cores | 0.07 cores |
| Postgres throttled (peak) | 21% | 3% |
| API p99 after all 10 pods were ready (worst 15 s) | 1.89 s | 0.95 s |

This supports the explanation. It is one run on each side.

## Consequences
- The check only looks at the last item, so it can't tell whether a seed was half-finished. The seed is a single statement in one transaction, so a partial seed can't happen.
- If the seed size (`SEED_ITEMS`) is raised, the check fails on the new last id and the full seed runs once, as intended.
