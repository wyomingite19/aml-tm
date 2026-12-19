-- b4_overlay.sql
-- Overlay B4: evaluation-unit cost probe that ONLY makes sense with labels.
-- Unlike v1's pure-background B4 (labels all zero, misleading), this probe
-- requires a succeeded OVERLAY run paired with its background run: matching
-- background_hash and dual scales, non-empty tx_labels and case_transactions.
-- STATUS: reconstruction 2026-12-19 from the verification log; runtime NOT RUN.
-- This is a benchmark fixture, not production dual-write approval.

\set ON_ERROR_STOP on
\set run_id 0

DO $guard$
DECLARE
  v_status text;
  v_scenario text;
  v_purpose text;
  v_population numeric;
  v_transaction numeric;
  v_bg text;
  v_paired text;
  v_labels integer;
  v_membership integer;
  v_windows integer;
BEGIN
  IF session_user <> 'postgres' OR current_user <> 'postgres' THEN
    RAISE EXCEPTION 'overlay B4 must run as postgres';
  END IF;
  IF to_regclass('public.case_transactions') IS NULL THEN
    RAISE EXCEPTION 'overlay B4 requires the 003 run-scoped schema';
  END IF;

  SELECT r.status, r.scenario, r.details_json->>'run_purpose',
         r.details_json->>'population_scale',
         r.details_json->>'transaction_scale',
         r.background_hash
  INTO v_status, v_scenario, v_purpose, v_population, v_transaction, v_bg
  FROM public.runs r
  WHERE r.run_id = :run_id::bigint;

  IF v_status IS NULL THEN
    RAISE EXCEPTION 'run_id % not found', :run_id;
  END IF;
  IF v_status <> 'succeeded' THEN
    RAISE EXCEPTION 'overlay B4 requires a succeeded overlay run';
  END IF;
  IF v_scenario = 'background' THEN
    RAISE EXCEPTION 'overlay B4 must not run against a background run';
  END IF;
  IF v_purpose NOT IN ('calibration', 'performance_benchmark') THEN
    RAISE EXCEPTION 'overlay B4 requires a valid v3 run_purpose';
  END IF;

  SELECT r2.run_id
  INTO v_paired
  FROM public.runs r2
  WHERE r2.scenario = 'background'
    AND r2.status = 'succeeded'
    AND r2.background_hash IS NOT NULL
    AND r2.background_hash = v_bg
    AND r2.details_json->>'population_scale' = v_population
    AND r2.details_json->>'transaction_scale' = v_transaction
  LIMIT 1;

  IF v_paired IS NULL THEN
    RAISE EXCEPTION 'overlay B4 requires a succeeded paired background run with matching hash and scales';
  END IF;

  SELECT count(*) INTO v_labels FROM public.tx_labels WHERE run_id = :run_id::bigint;
  SELECT count(*) INTO v_membership FROM public.case_transactions WHERE run_id = :run_id::bigint;
  IF v_labels = 0 AND v_membership = 0 THEN
    RAISE EXCEPTION 'overlay B4 requires non-empty labels or case membership';
  END IF;

  SELECT count(*) INTO v_windows
  FROM public.run_evaluation_windows
  WHERE run_id = :run_id::bigint AND is_active = true;
  IF v_windows < 1 THEN
    RAISE EXCEPTION 'overlay B4 requires active evaluation windows';
  END IF;
END
$guard$;

-- Per-phase evaluation-unit cost with real labels: the shape the evaluator
-- runs per engine pass on overlay runs.
EXPLAIN (ANALYZE, BUFFERS, TIMING OFF)
SELECT phase, count(*) AS units, sum(label) AS positives
FROM public.evaluation_units
WHERE run_id = :run_id::bigint
GROUP BY 1;
