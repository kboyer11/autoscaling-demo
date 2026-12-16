# exp6-pgbouncer / 20261216T041926Z

Profile: smoke (5 VUs, 1 minute). Image: surge-api:d4e1f17-dirty-1797394325 and surge-pgbouncer:d4e1f17-dirty-1797394325 (app code as in d4e1f17 plus the transaction-level migration lock; the tree had the uncommitted Experiment 6 changes). Window: 2026-12-16T04:19:26Z to 2026-12-16T04:20:27Z (UTC).
k6 ran on the same machine as the cluster. Docker had 22 CPUs and 15.3 GiB.

## What happened

A dry run before the standard runs: PgBouncer in the cluster, and the runner's new Postgres readings.

From summary.json (k6): 216 requests, 0 failed. From run-meta.json: 0 Postgres connections refused during the run, 1 Postgres connection open at the end (PgBouncer's, shared by the API pod's 10 pool connections).

The first deploy of this overlay was broken and never got this far: the API logged in to PgBouncer as the literal user "$(POSTGRES_USER)". The patch that pointed DATABASE_URL at PgBouncer had moved it to the top of the env list, and Kubernetes only expands $(VAR) from variables defined earlier. The old pod kept serving while the new one failed readiness, so nothing broke. The patch now replaces the value in place, with a test op that fails the build if the entry moves.
