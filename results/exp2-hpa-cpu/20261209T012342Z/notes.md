# exp2-hpa-cpu / 20261209T012342Z

Profile: standard (ramp to 300 VUs over 8 minutes). Image: surge-api:cf7d0a1-dirty-1796779251. Window: 2026-12-09T01:23:42Z to 2026-12-09T01:31:49Z (UTC).
k6 ran on the same machine as the cluster, so they shared CPU. Docker had 22 CPUs and 15.3 GiB. The working tree was uncommitted (this overlay in progress; app code as in cf7d0a1).

Change from the baseline ([exp1-baseline/20261209T005755Z](../../exp1-baseline/20261209T005755Z/notes.md)): an HPA on CPU, 1 to 10 pods, 60% target, default scaling behavior.

## What happened

The autoscaler kept up. Both thresholds passed.

From summary.json (k6):
- 16,424 requests, 33.8/sec on average. 300 VUs at peak.
- 0.00% failed.
- Latency p50 24.5 ms, p95 231.7 ms, p99 1,649.7 ms, max 4,426.3 ms.

From prom-metrics.json:
- Peak 10 pods (the maximum), and the HPA never asked for more than 10.
- Peak 61.4 requests/sec served. Peak CPU across all API pods 0.94 cores.
- API p50 17 ms, p95 163 ms, p99 950 ms over the run. Worst 30 s window p95: 2.03 s.
- No 5xx, no restarts, no requests waiting for a DB connection.

From run-meta.json: the pods scaled back to 1 within 315 s of the load ending.

Timeline (Prometheus, 15 s steps; CPU is average utilization of the 100m request):

| Time | VUs | HPA wanted | Pods ready | CPU | Req/s |
|---|---|---|---|---|---|
| 01:24:45 | 29 | 1 | 1 | 54% | 4.8 |
| 01:25:00 | 43 | 1 | 1 | 74% | 6.8 |
| 01:25:15 | 58 | 2 | 1 | 73% | 10.2 |
| 01:25:30 | 73 | 2 | 2 | 93% | 11.3 |
| 01:25:45 | 88 | 4 | 2 | 80% | 14.3 |
| 01:26:00 | 103 | 4 | 4 | 80% | 20.0 |
| 01:26:30 | 133 | 6 | 4 | 94% | 25.8 |
| 01:26:45 | 148 | 6 | 6 | 69% | 26.4 |
| 01:27:15 | 186 | 8 | 8 | 72% | 33.6 |
| 01:27:45 | 223 | 10 | 10 | 69% | 40.6 |
| 01:29:15 | 300 | 10 | 10 | 93% | 57.5 |

- The HPA added pods 2 at a time: 1, 2, 4, 6, 8, 10 over about 2.5 minutes (kubectl events: "New size: 4/6/8/10; reason: cpu resource utilization above target").
- Each new pod took 15 to 30 s from "wanted" to "ready". kubectl shows 2 or 3 startup-probe "connection refused" per pod while uvicorn starts.
- CPU stayed above the 60% target the whole ramp (69-94%). The HPA was always catching up, but the pods' headroom (a 250m limit on a 100m request) absorbed it. API p95 stayed between 0.07 and 0.18 s during the ramp.
- At 300 VUs with 10 pods, CPU averaged about 90% of the request, so the HPA would have wanted about 15 pods. The 10-pod cap held because each pod could still burst past its request.
- Scale-down: pods stayed at 10 until about 5 minutes after the load, then 10 to 5 to 2 to 1 within 45 s.

## Surprises

The worst latency came at full size, not during scale-up. At 01:29:30, with 10 pods and 300 VUs, the API's 30 s p95 jumped to 2.03 s (1.59 s at 01:29:45), then fell back to 0.09 s. It hit all pods at once (several pods had p95 of 2-3 s), and the database and cache routes were worst (orders p95 4.04 s, items 3.47 s, work 1.28 s). Per-pod CPU was about 0.095 cores, well under the limit. The cause is not determined. Because it affected every pod at once and the Postgres/Redis routes most, a shared dependency or the host is the likely place to look.

Postgres ran out of connection slots. From 01:27, as the 9th and 10th pods started, Postgres logged "sorry, too many clients already" about 18 times a minute until the scale-down. Each pod keeps a fixed pool of 10 connections (DB_POOL_SIZE), and 10 pods × 10 = 100 = Postgres's default `max_connections`, 3 of which are reserved for superusers. The last pods couldn't fill their pools and kept retrying. No request waited for a connection (peak 0), so it cost nothing visible here, but it's the ceiling Experiment 6 is about, and it arrived at 10 pods. Whether it relates to the 01:29:30 spike isn't established.

k6's latency percentiles in Prometheus are computed over the whole test so far, not per moment. During the spike the API's own 30 s p95 reached 2.03 s, while k6's p95 never went above 0.27 s. The dashboard's k6 latency panel is therefore a running total and smooths spikes away. Use the API latency panel for spikes.

## Next

Experiment 3: make scale-up faster (HPA behavior, faster pod startup) and see whether the ramp's p95 and the p99 of 1.65 s come down.
