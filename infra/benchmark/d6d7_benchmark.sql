-- D6–D7 performance benchmark on the 10% sample (db: aml, run_id=2 data, ~175.7k tx).
-- Purpose: measure whether db-f1-micro can carry the full-scale campaign
-- (10x volume; 3 overlays x >=5 repetitions x 3 engines = 45 engine passes
-- inside the engine window ending 2027-01-16).
-- Environment: Google Cloud — Cloud SQL Studio, database aml, as postgres.
-- Method: run each query 3 times (cold, warm, warm); record ALL durations,
-- report median of the last two (warm cache). Timing comes from
-- EXPLAIN (ANALYZE, BUFFERS, TIMING OFF) to keep overhead low.

-- ---------------------------------------------------------------------------
-- S0. Context and table sizes (run once, before anything else)
-- ---------------------------------------------------------------------------
SELECT relname, n_live_tup, pg_size_pretty(pg_total_relation_size(relid)) AS total_size
FROM pg_stat_user_tables
ORDER BY n_live_tup DESC;

-- ---------------------------------------------------------------------------
-- B1. Customer-day aggregation (core engine-feature workload).
-- Inflow + outflow per account per day; UNION branch scans everything twice.
-- ---------------------------------------------------------------------------
EXPLAIN (ANALYZE, BUFFERS, TIMING OFF)
WITH flows AS (
    SELECT account_src AS account_id, occurred_at::date AS day, -amount AS amount
    FROM transactions
    WHERE account_src IS NOT NULL
    UNION ALL
    SELECT account_dst AS account_id, occurred_at::date AS day, amount
    FROM transactions
    WHERE account_dst IS NOT NULL
)
SELECT account_id, day, count(*) AS tx, sum(amount) AS net_amount
FROM flows
GROUP BY 1, 2;

-- ---------------------------------------------------------------------------
-- B2. Fan-in per account (graph-engine candidate workload).
-- Incoming transfer/blik count + distinct senders, top 100.
-- ---------------------------------------------------------------------------
EXPLAIN (ANALYZE, BUFFERS, TIMING OFF)
SELECT account_dst,
       count(*) AS inflow,
       count(DISTINCT account_src) AS distinct_src,
       sum(amount) AS inflow_value
FROM transactions
WHERE kind IN ('transfer', 'blik')
  AND account_dst IS NOT NULL
GROUP BY 1
ORDER BY distinct_src DESC
LIMIT 100;

-- ---------------------------------------------------------------------------
-- B3. 30-day rolling turnover per account (window functions; R6-type feature).
-- ---------------------------------------------------------------------------
EXPLAIN (ANALYZE, BUFFERS, TIMING OFF)
WITH daily AS (
    SELECT account_src AS account_id, occurred_at::date AS day, sum(amount) AS s
    FROM transactions
    WHERE account_src IS NOT NULL
    GROUP BY 1, 2
)
SELECT account_id, day, s AS day_outflow,
       sum(s) OVER (
           PARTITION BY account_id
           ORDER BY day::timestamp
           RANGE BETWEEN '29 days'::interval PRECEDING AND CURRENT ROW
       ) AS rolling_30d_outflow
FROM daily;

-- ---------------------------------------------------------------------------
-- B4. Evaluation-unit materialization (per-row EXISTS over 13 windows).
-- The label is 0 everywhere (background only), but the query shape is the
-- real evaluation cost: this is what evaluator runs per engine pass.
-- ---------------------------------------------------------------------------
EXPLAIN (ANALYZE, BUFFERS, TIMING OFF)
SELECT phase, count(*) AS units, sum(label) AS positives
FROM evaluation_units
GROUP BY 1;

-- ---------------------------------------------------------------------------
-- B5. Rule-engine probe (R2-like structuring scan over 7-day windows).
-- Moderate version: cash deposits per account-day aggregated, then windowed.
-- ---------------------------------------------------------------------------
EXPLAIN (ANALYZE, BUFFERS, TIMING OFF)
WITH cash AS (
    SELECT account_dst AS account_id, occurred_at::date AS day, amount
    FROM transactions
    WHERE kind = 'cash_deposit'
)
SELECT account_id, day, count(*) AS deposits, sum(amount) AS total
FROM cash
GROUP BY 1, 2
HAVING count(*) >= 3
   AND sum(amount) BETWEEN 0.8 * 15000 AND 15000;

-- ---------------------------------------------------------------------------
-- B6. Point lookups (Looker Studio live-connector pattern: many small reads)
-- ---------------------------------------------------------------------------
EXPLAIN (ANALYZE, BUFFERS, TIMING OFF)
SELECT * FROM transactions WHERE account_src = 5 AND occurred_at >= '2026-12-01' ORDER BY occurred_at DESC LIMIT 100;
-- repeat with account_src = 500, 1500, 2000 (mix of cache states)
