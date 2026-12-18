# D6–D7 results — 2026-12-20, db-f1-micro, sample=10% (run_id=2)

Measured in Cloud SQL Studio as `postgres`, db `aml`, single run per query
(EXPLAIN ANALYZE, BUFFERS, TIMING OFF); warm-cache runs after S0 pre-read the
table. Table sizes from S0: transactions 175,686 rows / 60 MB; accounts 2,488;
customers 1,876; evaluation_units 32,344.

| Query | measured (ms) | temp blocks (r/w) | notes |
|-------|---------------|-------------------|-------|
| B1 customer-day agg | 1040.5 | 3464 / 4520 | 2 workers, external-merge sort ~7 MB/worker, HashAggregate spilled 5 batches ×~8 MB |
| B2 fan-in top-100 | 174.6 | 544 / 546 | external merge 4.3 MB; trivial |
| B3 30-day rolling | 518.1 | 556 / 558 | Incremental Sort, WindowAgg fully in memory |
| B4 evaluation_units | 748.4 | 0 | per-row EXISTS ×32,344; Heap Blocks exact=289,057; tx_labels (empty) 610k buffers |
| B5 structuring scan (R2 probe) | 44.5 | 0 | HashAggregate 5.9 MB in memory; 14,174 cash deposits |
| B6 point lookup | 0.052 | 0 | Bitmap Index Scan, 9 buffers |

## Extrapolation to full scale (×10 volume)

- B1: ~10–15 s per engine pass (threshold 60 s) — PASS
- B2: ~2 s — PASS
- B3: ~5–8 s — PASS
- B4: ~8–15 s per evaluation pass (threshold 120 s) — PASS; worst-growing item (per-row EXISTS scales to ~323k loops, random heap I/O)
- B5: ~0.5 s — PASS
- B6: sub-ms per lookup; degrades only if shared buffers thrash — PASS with caveat below

## Decision: **stay on db-f1-micro**

Rationale: every projection clears its threshold by at least 4x. The
full-scale transactions table (~600 MB) will exceed shared_buffers (0.6 GB
total instance RAM), so full-scan queries will run largely from disk —
acceptable at the measured per-pass costs across ~45 engine passes in the
January window.

Watch items (monitor, do not pre-act):
1. B4 shape at full scale: if an evaluation pass exceeds ~60 s, give the
   evaluator a raised `work_mem` (`SET LOCAL`) or materialize transactions
   per (account, window) before the EXISTS phase.
2. Any temp-block count above ~100k in B1/B3-class queries at full scale
   (spilling becoming the dominant cost) — re-run this benchmark and
   reconsider db-g1-small; escalation is one-way friendly.
3. Looker Studio live connectors: at full scale prefer pre-aggregated
   metrics over raw-table point queries for anything user-facing.

Baseline logged; benchmark is repeatable against any run_id by swapping the
database in the header.
