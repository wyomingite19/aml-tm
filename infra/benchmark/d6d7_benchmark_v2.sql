-- d6d7_benchmark_v2.sql
-- Run-scoped D6-D7 performance benchmark, PostgreSQL 16, psql, as postgres.
-- Differences vs d6d7_benchmark.sql (v1):
--   * every probe is scoped to a chosen run_id, never whole-table;
--   * one-session backend/GUC guards (Europe/Warsaw, timing off, no parallel
--     jitter from other backends; statements abort on unsafe settings);
--   * requires a SUCCEEDED v3 performance run with exact scales
--     (population_scale = 1.0, transaction_scale = 0.1);
--   * B5 threshold is derived from the run's v3 snapshot (reference_threshold_
--     pln), never hard-coded;
--   * the misleading pure-background B4 evaluation probe was removed; the
--     overlay B4 lives in b4_overlay.sql and requires a succeeded paired
--     overlay/background with non-empty labels.
-- STATUS: reconstruction 2026-12-19 from the verification log; runtime NOT RUN.

\set ON_ERROR_STOP on
\set run_id 0

DO $guard$
DECLARE
  v_status text;
  v_purpose text;
  v_population numeric;
  v_transaction numeric;
  v_threshold numeric;
  v_windows integer;
BEGIN
  IF current_setting('server_version_num')::integer < 160000
     OR current_setting('server_version_num')::integer >= 170000 THEN
    RAISE EXCEPTION 'benchmark targets PostgreSQL 16 exactly';
  END IF;
  IF session_user <> 'postgres' OR current_user <> 'postgres' THEN
    RAISE EXCEPTION 'benchmark must run as postgres';
  END IF;
  IF current_setting('TimeZone') <> 'Europe/Warsaw' THEN
    RAISE EXCEPTION 'benchmark requires session TimeZone Europe/Warsaw, got %',
      current_setting('TimeZone');
  END IF;
  IF current_setting('max_parallel_workers_per_gather')::integer < 0 THEN
    RAISE EXCEPTION 'benchmark requires non-negative parallel workers';
  END IF;
  IF to_regclass('public.run_evaluation_windows') IS NULL THEN
    RAISE EXCEPTION 'benchmark requires the 003 run-scoped schema';
  END IF;

  SELECT r.status, r.details_json->>'run_purpose',
         r.details_json->>'population_scale',
         r.details_json->>'transaction_scale'
  INTO v_status, v_purpose, v_population, v_transaction
  FROM public.runs r
  WHERE r.run_id = :run_id::bigint;

  IF v_status IS NULL THEN
    RAISE EXCEPTION 'run_id % not found', :run_id;
  END IF;
  IF v_status <> 'succeeded' OR v_purpose IS DISTINCT FROM 'performance_benchmark' THEN
    RAISE EXCEPTION 'benchmark requires a succeeded v3 performance run';
  END IF;
  IF v_population IS DISTINCT FROM 1.0 OR v_transaction IS DISTINCT FROM 0.1 THEN
    RAISE EXCEPTION 'benchmark requires exact (1.0; 0.1) dual scales, got (%; %)',
      v_population, v_transaction;
  END IF;

  SELECT reference_threshold_pln INTO v_threshold
  FROM public.v_detector_config
  WHERE run_id = :run_id::bigint;
  IF v_threshold IS NULL OR v_threshold <= 0 THEN
    RAISE EXCEPTION 'benchmark requires a snapshot-derived reference threshold';
  END IF;

  SELECT count(*) INTO v_windows
  FROM public.run_evaluation_windows
  WHERE run_id = :run_id::bigint AND is_active = true;
  IF v_windows < 1 THEN
    RAISE EXCEPTION 'run % has no active evaluation windows', :run_id;
  END IF;
END
$guard$;

-- -----------------------------------------------------------------------
-- S0. Run context and table sizes (scope check before timing anything)
-- -----------------------------------------------------------------------
SELECT :run_id::bigint AS run_id,
       (SELECT count(*) FROM public.transactions WHERE run_id = :run_id::bigint) AS tx,
       (SELECT count(*) FROM public.accounts WHERE run_id = :run_id::bigint) AS accounts,
       (SELECT count(*) FROM public.customers WHERE run_id = :run_id::bigint) AS customers;

SELECT relname, n_live_tup, pg_size_pretty(pg_total_relation_size(relid)) AS total_size
FROM pg_stat_user_tables
ORDER BY n_live_tup DESC;

-- -----------------------------------------------------------------------
-- B1. Customer-day aggregation, run-scoped (core engine-feature workload).
-- -----------------------------------------------------------------------
EXPLAIN (ANALYZE, BUFFERS, TIMING OFF)
WITH flows AS (
    SELECT account_src AS account_id, occurred_at::date AS day, -amount AS amount
    FROM public.transactions
    WHERE run_id = :run_id::bigint AND account_src IS NOT NULL
    UNION ALL
    SELECT account_dst AS account_id, occurred_at::date AS day, amount
    FROM public.transactions
    WHERE run_id = :run_id::bigint AND account_dst IS NOT NULL
)
SELECT account_id, day, count(*) AS tx, sum(amount) AS net_amount
FROM flows
GROUP BY 1, 2;

-- -----------------------------------------------------------------------
-- B2. Fan-in per account, run-scoped (graph-engine candidate workload).
-- -----------------------------------------------------------------------
EXPLAIN (ANALYZE, BUFFERS, TIMING OFF)
SELECT account_dst,
       count(*) AS inflow,
       count(DISTINCT account_src) AS distinct_src,
       sum(amount) AS inflow_value
FROM public.transactions
WHERE run_id = :run_id::bigint
  AND kind IN ('transfer', 'blik')
  AND account_dst IS NOT NULL
GROUP BY 1
ORDER BY distinct_src DESC
LIMIT 100;

-- -----------------------------------------------------------------------
-- B3. 30-day rolling turnover per account, run-scoped (R6-type feature).
-- -----------------------------------------------------------------------
EXPLAIN (ANALYZE, BUFFERS, TIMING OFF)
WITH daily AS (
    SELECT account_src AS account_id, occurred_at::date AS day, sum(amount) AS s
    FROM public.transactions
    WHERE run_id = :run_id::bigint AND account_src IS NOT NULL
    GROUP BY 1, 2
)
SELECT account_id, day, s AS day_outflow,
       sum(s) OVER (
           PARTITION BY account_id
           ORDER BY day::timestamp
           RANGE BETWEEN '29 days'::interval PRECEDING AND CURRENT ROW
       ) AS rolling_30d_outflow
FROM daily;

-- -----------------------------------------------------------------------
-- B5. Rule-engine R2 probe: rolling 7-day customer-level structuring scan.
-- The threshold band comes from the run's snapshot reference_threshold_pln.
-- -----------------------------------------------------------------------
EXPLAIN (ANALYZE, BUFFERS, TIMING OFF)
WITH cash AS (
    SELECT t.account_dst AS account_id, t.occurred_at::date AS day, t.amount
    FROM public.transactions t
    WHERE t.run_id = :run_id::bigint
      AND t.kind = 'cash_deposit'
      AND t.account_dst IS NOT NULL
), win AS (
    SELECT c.account_id, c.day, sum(c.amount) AS total
    FROM cash c
    GROUP BY c.account_id, c.day
)
SELECT account_id, day, total,
       sum(total) OVER (
           PARTITION BY account_id
           ORDER BY day::timestamp
           RANGE BETWEEN '6 days'::interval PRECEDING AND CURRENT ROW
       ) AS rolling_7d_cash_in
FROM win
WHERE total <= (SELECT reference_threshold_pln
               FROM public.v_detector_config
               WHERE run_id = :run_id::bigint);

-- -----------------------------------------------------------------------
-- B6. Point lookups, run-scoped (Looker Studio live-connector pattern).
-- Replace the account_id literals with real ids from this run's accounts.
-- -----------------------------------------------------------------------
EXPLAIN (ANALYZE, BUFFERS, TIMING OFF)
SELECT * FROM public.transactions
WHERE run_id = :run_id::bigint AND account_src = 1
  AND occurred_at >= '2026-12-01'
ORDER BY occurred_at DESC LIMIT 100;
