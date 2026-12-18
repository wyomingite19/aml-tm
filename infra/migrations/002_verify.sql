-- 002_verify.sql
-- Run as postgres after 002_run_scope.sql. This script is read-only.

BEGIN;

DO $verify$
DECLARE
  v_table text;
  v_count bigint;
BEGIN
  -- Frozen calendar and window semantics.
  IF (SELECT count(*) FROM public.evaluation_windows) <> 13 THEN
    RAISE EXCEPTION 'Expected 13 evaluation windows';
  END IF;

  IF (SELECT sum(days_in_window) FROM public.evaluation_windows) <> 90 THEN
    RAISE EXCEPTION 'Expected 90 covered days';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.evaluation_windows
    WHERE window_nr = 13
      AND window_start = date '2026-12-26'
      AND window_end = date '2026-12-31'
      AND days_in_window = 6
      AND is_partial = true
  ) THEN
    RAISE EXCEPTION 'Window 13 is not the expected 6-day partial window';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.evaluation_windows
    WHERE window_nr = 5 AND is_mixed_phase = true
  ) THEN
    RAISE EXCEPTION 'Window 5 must be marked mixed-phase';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.evaluation_windows
    WHERE window_nr = 7 AND is_mixed_phase = true AND is_mixed_evasion = true
  ) THEN
    RAISE EXCEPTION 'Window 7 must be marked mixed-phase and mixed-evasion';
  END IF;

  IF (SELECT count(*) FROM public.evaluation_windows WHERE is_primary = true) <> 10 THEN
    RAISE EXCEPTION 'Expected 10 primary windows under the frozen policy';
  END IF;

  -- Run-scoped columns must be present and mandatory.
  FOREACH v_table IN ARRAY ARRAY[
    'customers', 'accounts', 'transactions', 'cases',
    'tx_labels', 'investigations', 'alerts'
  ] LOOP
    IF NOT EXISTS (
      SELECT 1
      FROM information_schema.columns c
      WHERE c.table_schema = 'public'
        AND c.table_name = v_table
        AND c.column_name = 'run_id'
        AND c.is_nullable = 'NO'
    ) THEN
      RAISE EXCEPTION 'Missing mandatory run_id on %', v_table;
    END IF;
  END LOOP;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns c
    WHERE c.table_schema = 'public'
      AND c.table_name = 'transactions'
      AND c.column_name = 'country_src'
  ) THEN
    RAISE EXCEPTION 'transactions.country_src is missing';
  END IF;

  IF EXISTS (
    SELECT 1 FROM information_schema.columns c
    WHERE c.table_schema = 'public'
      AND c.table_name = 'transactions'
      AND c.column_name = 'account_src'
      AND c.is_nullable = 'NO'
  ) THEN
    RAISE EXCEPTION 'transactions.account_src must be nullable for incoming external legs';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_indexes
    WHERE schemaname = 'public' AND indexname = 'runs_single_active_idx'
  ) THEN
    RAISE EXCEPTION 'One-active-run index is missing';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = 'enforce_active_run'
      AND p.prosecdef = true
  ) THEN
    RAISE EXCEPTION 'Active-run guard must be SECURITY DEFINER';
  END IF;

  -- The view must cover every account-window unit, without dropping dormant accounts.
  SELECT count(*) INTO v_count FROM public.evaluation_units;
  IF v_count <> (SELECT count(*) * 13 FROM public.accounts) THEN
    RAISE EXCEPTION 'evaluation_units does not cover every account-window unit';
  END IF;

  -- Detector receives sanitized projections, not base ground-truth tables.
  IF has_table_privilege('detector', 'public.config', 'SELECT')
     OR has_table_privilege('detector', 'public.runs', 'SELECT')
     OR has_table_privilege('detector', 'public.customers', 'SELECT') THEN
    RAISE EXCEPTION 'detector still has base-table access to config, runs, or customers';
  END IF;

  IF NOT has_table_privilege('detector', 'public.v_detector_config', 'SELECT')
     OR NOT has_table_privilege('detector', 'public.v_active_run', 'SELECT')
     OR NOT has_table_privilege('detector', 'public.v_detector_windows', 'SELECT')
     OR NOT has_table_privilege('detector', 'public.v_detector_customers', 'SELECT') THEN
    RAISE EXCEPTION 'detector is missing a sanitized view grant';
  END IF;

  IF has_table_privilege('loader', 'public.alerts', 'SELECT')
     OR has_table_privilege('loader', 'public.investigations', 'SELECT')
     OR has_table_privilege('loader', 'public.metrics', 'SELECT') THEN
    RAISE EXCEPTION 'loader must not read detection outputs or metrics';
  END IF;
END
$verify$;

ROLLBACK;

SELECT
  window_nr,
  start_day,
  end_day,
  window_start,
  window_end,
  days_in_window,
  phase,
  is_partial,
  is_mixed_phase,
  is_mixed_evasion,
  is_primary
FROM public.evaluation_windows
ORDER BY window_nr;
