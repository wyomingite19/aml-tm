-- 003_upgrade_verify.sql
-- Guarded behavioral verification AFTER 003_overlay_ready.sql and
-- 003_verify.sql on the remediated aml_tm_003_disposable_upgrade schema.
-- Covers: direct-snapshot vs waived-legacy calendars, no global fallbacks for
-- v3 runs, grandfathered location row, deprecated case_id survival without
-- automatic backfill, unmatched-window flagging and boundary rejection.
-- STATUS: reconstruction 2026-12-19 from the verification log; runtime NOT RUN.

\set ON_ERROR_STOP on

DO $verify$
DECLARE
  v_windows integer;
  v_threshold numeric;
  v_countries integer;
BEGIN
  IF current_database() <> 'aml_tm_003_disposable_upgrade' THEN
    RAISE EXCEPTION '003 upgrade verification requires aml_tm_003_disposable_upgrade, not %', current_database();
  END IF;
  IF session_user <> 'postgres' OR current_user <> 'postgres' THEN
    RAISE EXCEPTION '003 upgrade verification must run as postgres';
  END IF;
  IF current_setting('server_version_num')::integer < 160000
     OR current_setting('server_version_num')::integer >= 170000 THEN
    RAISE EXCEPTION '003 upgrade verification targets PostgreSQL 16 exactly';
  END IF;
  IF to_regclass('public.case_transactions') IS NULL
     OR to_regclass('public.run_evaluation_windows') IS NULL THEN
    RAISE EXCEPTION '003 upgrade verification requires the applied 003 schema';
  END IF;

  -- Direct-snapshot run 9101: its own 13 x 7-day detector calendar, no global
  -- threshold, R2-threshold or country fallbacks (global sentinels are 999999).
  SELECT count(*) INTO v_windows
  FROM public.run_evaluation_windows WHERE run_id = 9101;
  IF v_windows <> 13
     OR EXISTS (
       SELECT 1 FROM public.run_evaluation_windows
       WHERE run_id = 9101 AND window_start <> '2026-10-03'::date + ((window_nr - 1) * 7)
     ) THEN
    RAISE EXCEPTION 'run 9101 lost its direct snapshot calendar';
  END IF;
  SELECT reference_threshold_pln, cardinality(high_risk_countries)
  INTO v_threshold, v_countries
  FROM public.v_detector_config
  WHERE run_id = 9101;
  IF v_threshold IS DISTINCT FROM 67000 OR v_countries IS DISTINCT FROM 3 THEN
    RAISE EXCEPTION 'run 9101 used a global fallback instead of its snapshot';
  END IF;

  -- Waived legacy run 9102: 13-window global calendar, no snapshot identity.
  SELECT count(*) INTO v_windows
  FROM public.run_evaluation_windows WHERE run_id = 9102;
  IF v_windows <> 13 THEN
    RAISE EXCEPTION 'waived legacy run 9102 did not get the global calendar';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.run_simulation_config
    WHERE run_id = 9102 AND is_v3 = true
  ) THEN
    RAISE EXCEPTION 'run 9102 was incorrectly classified as v3';
  END IF;

  -- Grandfathered branch row without location_id remains present.
  IF NOT EXISTS (
    SELECT 1 FROM public.transactions
    WHERE run_id = 9101 AND tx_id = 9101
      AND channel = 'branch' AND location_id IS NULL
  ) THEN
    RAISE EXCEPTION 'grandfathered location row was lost';
  END IF;

  -- New branch write without location_id is rejected (CHECK 23514).
  BEGIN
    INSERT INTO public.transactions (
      run_id, occurred_at, account_src, account_dst, country_src, country_dst,
      amount, currency, channel, kind, location_id
    ) VALUES (
      9101, '2026-10-04 12:00:00+02', NULL, 9101, NULL, NULL,
      10.00, 'PLN', 'branch', 'cash_deposit', NULL
    );
    RAISE EXCEPTION 'new branch write without location_id unexpectedly succeeded';
  EXCEPTION WHEN check_violation THEN
    NULL;
  END;

  -- Deprecated tx_labels.case_id row survives; no automatic backfill occurred.
  IF NOT EXISTS (
    SELECT 1 FROM public.tx_labels
    WHERE run_id = 9101 AND tx_id = 9101 AND case_id = 9101
  ) THEN
    RAISE EXCEPTION 'deprecated case_id row was lost';
  END IF;
  IF EXISTS (SELECT 1 FROM public.case_transactions WHERE run_id = 9101) THEN
    RAISE EXCEPTION 'case membership was backfilled automatically';
  END IF;

  -- The existing unmatched alert is preserved and flagged in v_workload.
  IF NOT EXISTS (
    SELECT 1 FROM public.v_workload
    WHERE run_id = 9101 AND window_start = '1999-01-01'
      AND is_unmatched_window = true AND alerts = 1
  ) THEN
    RAISE EXCEPTION 'existing unmatched alert was not preserved and flagged';
  END IF;

  -- A new unmatched alert write is rejected by the boundary trigger (P0001).
  BEGIN
    INSERT INTO public.alerts (
      run_id, engine, account_id, window_start, score, reason
    ) VALUES (
      9101, 'R', 9101, '2000-01-01', 1.0, 'new unmatched fixture'
    );
    RAISE EXCEPTION 'new unmatched alert unexpectedly succeeded';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%outside the snapshot-derived windows%' THEN
      RAISE;
    END IF;
  END;

  -- Row counts unchanged: the fixtures survive, no fixture-only writes persist.
  IF (SELECT count(*) FROM public.transactions) <> 1
     OR (SELECT count(*) FROM public.alerts) <> 1 THEN
    RAISE EXCEPTION 'fixture counts changed during verification';
  END IF;
END
$verify$;

SELECT '003 upgrade legacy, fallback, location and unmatched-window checks passed' AS result;
