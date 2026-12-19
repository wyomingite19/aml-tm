-- 003_upgrade_after_denial.sql
-- Read-back after the EXPECTED legacy-precheck denial of 003_overlay_ready.sql
-- on aml_tm_003_disposable_upgrade. Verifies the aborted transaction left no
-- 003 objects behind and the 001/002 baseline plus fixtures are unchanged.
-- STATUS: reconstruction 2026-12-19 from the verification log; runtime NOT RUN.

\set ON_ERROR_STOP on

DO $verify$
BEGIN
  IF current_database() <> 'aml_tm_003_disposable_upgrade' THEN
    RAISE EXCEPTION '003 upgrade denial read-back requires aml_tm_003_disposable_upgrade, not %', current_database();
  END IF;
  IF session_user <> 'postgres' OR current_user <> 'postgres' THEN
    RAISE EXCEPTION '003 upgrade denial read-back must run as postgres';
  END IF;
  IF current_setting('server_version_num')::integer < 160000
     OR current_setting('server_version_num')::integer >= 170000 THEN
    RAISE EXCEPTION '003 upgrade denial read-back targets PostgreSQL 16 exactly';
  END IF;

  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public'
      AND ((table_name = 'runs' AND column_name = 'is_legacy_no_snapshot')
        OR (table_name = 'transactions' AND column_name = 'location_id'))
  ) THEN
    RAISE EXCEPTION 'denied 003 left a classification or location column behind';
  END IF;

  IF to_regclass('public.case_transactions') IS NOT NULL
     OR to_regclass('public.run_simulation_config') IS NOT NULL
     OR to_regclass('public.run_evaluation_windows') IS NOT NULL
     OR to_regclass('public.idx_transactions_run_account_location') IS NOT NULL
     OR to_regclass('public.idx_transactions_run_src_account_location') IS NOT NULL
     OR to_regprocedure('public.enforce_run_metadata_v3()') IS NOT NULL
     OR to_regprocedure('public.freeze_run_identity_v3()') IS NOT NULL
     OR to_regprocedure('public.enforce_tx_labels_case_id_v3()') IS NOT NULL
     OR to_regprocedure('public.enforce_alert_window_v3()') IS NOT NULL THEN
    RAISE EXCEPTION 'denied 003 left a table, view, index or function behind';
  END IF;

  IF EXISTS (
    SELECT 1 FROM pg_trigger t
    JOIN pg_class c ON c.oid = t.tgrelid
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public'
      AND NOT t.tgisinternal
      AND t.tgname IN (
        'runs_metadata_guard', 'runs_freeze_identity',
        'tx_labels_case_id_v3_guard', 'case_transactions_active_run_guard',
        'alerts_window_boundary_guard'
      )
  ) THEN
    RAISE EXCEPTION 'denied 003 left a trigger behind';
  END IF;

  IF to_regclass('public.evaluation_windows') IS NULL
     OR to_regclass('public.evaluation_units') IS NULL
     OR to_regclass('public.v_workload') IS NULL
     OR to_regclass('public.v_detector_config') IS NULL
     OR to_regprocedure('public.enforce_active_run()') IS NULL THEN
    RAISE EXCEPTION '002 baseline objects are missing after the denial';
  END IF;

  IF (SELECT count(*) FROM public.runs) <> 2
     OR (SELECT count(*) FROM public.customers) <> 1
     OR (SELECT count(*) FROM public.accounts) <> 1
     OR (SELECT count(*) FROM public.transactions) <> 1
     OR (SELECT count(*) FROM public.cases) <> 1
     OR (SELECT count(*) FROM public.tx_labels) <> 1
     OR (SELECT count(*) FROM public.investigations) <> 1
     OR (SELECT count(*) FROM public.alerts) <> 1
     OR (SELECT count(*) FROM public.evaluation_windows) <> 13 THEN
    RAISE EXCEPTION 'fixture row counts changed after the denial';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.runs
    WHERE run_id = 9101
      AND config_snapshot IS NOT NULL
      AND (config_snapshot->>'config_schema_version')::integer = 3
      AND is_active = true AND status = 'succeeded'
  ) OR NOT EXISTS (
    SELECT 1 FROM public.runs
    WHERE run_id = 9102
      AND config_snapshot IS NULL
      AND is_active = false AND status = 'succeeded'
  ) THEN
    RAISE EXCEPTION 'fixture runs 9101/9102 changed after the denial';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.tx_labels
    WHERE run_id = 9101 AND tx_id = 9101 AND case_id = 9101
      AND is_laundering = true AND typology = 'T1'
  ) OR NOT EXISTS (
    SELECT 1 FROM public.alerts
    WHERE run_id = 9101 AND alert_id = 9101 AND window_start = '1999-01-01'
  ) THEN
    RAISE EXCEPTION 'legacy fixture values changed after the denial';
  END IF;

  IF (SELECT value->'thresholds'->>'reference_threshold_pln'
      FROM public.config WHERE key = 'simulation') IS DISTINCT FROM '999999'
     OR (SELECT value->'high_risk_countries'->'codes'->>0
      FROM public.config WHERE key = 'simulation') IS DISTINCT FROM 'ZZ' THEN
    RAISE EXCEPTION 'global config sentinels changed after the denial';
  END IF;
END
$verify$;

SELECT '003 upgrade denial rollback verified; remediation remains separate' AS result;
