-- 003_rollback_after.sql
-- Verify full 003 transactional rollback against the session-local catalog
-- snapshot, then verify the committed 001/002 fixture data. Run in the same
-- psql session as 003_rollback_before.sql and the temporary migration.
-- STATUS: NOT RUN.

\set ON_ERROR_STOP on

DO $verify$
DECLARE
  v_diff text;
BEGIN
  IF current_database() <> 'aml_tm_003_disposable_rollback' THEN
    RAISE EXCEPTION '003 rollback verification requires aml_tm_003_disposable_rollback, not %', current_database();
  END IF;
  IF session_user <> 'postgres' OR current_user <> 'postgres' THEN
    RAISE EXCEPTION '003 rollback verification must run as postgres';
  END IF;
  IF current_setting('server_version_num')::integer < 160000
     OR current_setting('server_version_num')::integer >= 170000 THEN
    RAISE EXCEPTION '003 rollback verification targets PostgreSQL 16 exactly';
  END IF;
  IF to_regclass('pg_temp.r003_catalog_before') IS NULL
     OR to_regclass('pg_temp.r003_catalog_current') IS NULL THEN
    RAISE EXCEPTION '003 rollback verification requires the same-session catalog snapshot';
  END IF;

  -- EXCEPT considers NULL values equal, so NULL ACLs remain distinct from
  -- explicit empty ACLs. Both directions detect removed, added and changed
  -- definitions, ownership, comments, constraints, indexes and privileges.
  WITH diff AS (
    (
      SELECT 'before_only'::text AS direction,
             b.category, b.identity, b.definition, b.acl
      FROM pg_temp.r003_catalog_before b
      EXCEPT
      SELECT 'before_only'::text,
             c.category, c.identity, c.definition, c.acl
      FROM pg_temp.r003_catalog_current c
    )
    UNION ALL
    (
      SELECT 'after_only'::text AS direction,
             c.category, c.identity, c.definition, c.acl
      FROM pg_temp.r003_catalog_current c
      EXCEPT
      SELECT 'after_only'::text,
             b.category, b.identity, b.definition, b.acl
      FROM pg_temp.r003_catalog_before b
    )
  )
  SELECT string_agg(
           d.direction || ' ' || d.category || ' ' || d.identity ||
           ' | ' || COALESCE(d.definition, '<NULL>') ||
           ' | ACL=' || COALESCE(d.acl, '<NULL>'),
           E'\n'
         )
  INTO v_diff
  FROM (
    SELECT direction, category, identity, definition, acl
    FROM diff
    LIMIT 10
  ) AS d;

  IF v_diff IS NOT NULL THEN
    RAISE EXCEPTION '003 rollback catalog difference detected: %', v_diff;
  END IF;

  -- Explicit absence checks supplement the catalog diff with focused errors.
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public'
      AND ((table_name = 'runs' AND column_name = 'is_legacy_no_snapshot')
        OR (table_name = 'transactions' AND column_name = 'location_id'))
  ) THEN
    RAISE EXCEPTION '003 rollback left a new column behind';
  END IF;

  IF to_regclass('public.case_transactions') IS NOT NULL
     OR to_regclass('public.run_evaluation_windows') IS NOT NULL
     OR to_regclass('public.run_simulation_config') IS NOT NULL
     OR to_regclass('public.idx_transactions_run_account_location') IS NOT NULL
     OR to_regclass('public.idx_transactions_run_src_account_location') IS NOT NULL
     OR to_regprocedure('public.enforce_run_metadata_v3()') IS NOT NULL
     OR to_regprocedure('public.freeze_run_identity_v3()') IS NOT NULL
     OR to_regprocedure('public.enforce_tx_labels_case_id_v3()') IS NOT NULL
     OR to_regprocedure('public.enforce_alert_window_v3()') IS NOT NULL THEN
    RAISE EXCEPTION '003 rollback left a table, view, index or function behind';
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
    RAISE EXCEPTION '003 rollback left a trigger behind';
  END IF;

  IF to_regclass('public.evaluation_windows') IS NULL
     OR to_regclass('public.evaluation_units') IS NULL
     OR to_regclass('public.v_workload') IS NULL
     OR to_regclass('public.v_detector_config') IS NULL
     OR to_regprocedure('public.enforce_active_run()') IS NULL
     OR NOT EXISTS (
       SELECT 1 FROM pg_trigger
       WHERE tgrelid = 'public.alerts'::regclass
         AND tgname = 'alerts_active_run_guard'
         AND NOT tgisinternal
     ) THEN
    RAISE EXCEPTION '003 rollback damaged the 002 baseline objects';
  END IF;

  IF (SELECT count(*) FROM public.runs) <> 1
     OR (SELECT count(*) FROM public.customers) <> 1
     OR (SELECT count(*) FROM public.accounts) <> 1
     OR (SELECT count(*) FROM public.transactions) <> 1
     OR (SELECT count(*) FROM public.cases) <> 1
     OR (SELECT count(*) FROM public.tx_labels) <> 1
     OR (SELECT count(*) FROM public.investigations) <> 1
     OR (SELECT count(*) FROM public.alerts) <> 1
     OR (SELECT count(*) FROM public.metrics) <> 0
     OR (SELECT count(*) FROM public.evaluation_windows) <> 13 THEN
    RAISE EXCEPTION '003 rollback changed fixture row counts';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.runs
    WHERE run_id = 9201
      AND config_snapshot IS NOT NULL
      AND config_snapshot->>'window_start' = '2026-10-03'
      AND is_active = true
      AND status = 'succeeded'
      AND details_json->>'source' = 'pre-003 full rollback fixture'
  ) THEN
    RAISE EXCEPTION '003 rollback changed direct-snapshot run 9201';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.customers
    WHERE run_id = 9201 AND customer_id = 9201
      AND type = 'person' AND segment = 'legacy'
      AND opened_at = '2020-01-01' AND country = 'PL'
      AND profile_json->>'source' = 'pre-003 full rollback fixture'
  ) OR NOT EXISTS (
    SELECT 1 FROM public.accounts
    WHERE run_id = 9201 AND account_id = 9201 AND customer_id = 9201
      AND currency = 'PLN' AND opened_at = '2020-01-01' AND dormant = false
  ) OR NOT EXISTS (
    SELECT 1 FROM public.transactions
    WHERE run_id = 9201 AND tx_id = 9201
      AND account_dst = 9201 AND account_src IS NULL
      AND amount = 100.00 AND currency = 'PLN'
      AND channel = 'branch' AND kind = 'cash_deposit'
  ) OR NOT EXISTS (
    SELECT 1 FROM public.cases
    WHERE run_id = 9201 AND case_id = 9201
      AND typology = 'T1' AND seed = 9201 AND start_day = 1 AND end_day = 1
      AND params_json->>'variant' = 'legacy'
  ) OR NOT EXISTS (
    SELECT 1 FROM public.tx_labels
    WHERE run_id = 9201 AND tx_id = 9201 AND case_id = 9201
      AND is_laundering = true AND typology = 'T1'
  ) OR NOT EXISTS (
    SELECT 1 FROM public.investigations
    WHERE run_id = 9201 AND investigation_id = 9201
      AND rationale = 'pre-003 full rollback unmatched alert fixture'
  ) OR NOT EXISTS (
    SELECT 1 FROM public.alerts
    WHERE run_id = 9201 AND alert_id = 9201 AND investigation_id = 9201
      AND engine = 'R' AND account_id = 9201
      AND window_start = '1999-01-01' AND score = 1.0
      AND reason = 'legacy unmatched window fixture'
  ) THEN
    RAISE EXCEPTION '003 rollback changed legacy fixture values';
  END IF;

  IF (SELECT value->'thresholds'->>'reference_threshold_pln'
      FROM public.config WHERE key = 'simulation') IS DISTINCT FROM '999999'
     OR (SELECT value->'thresholds'->>'r2_threshold_pln'
      FROM public.config WHERE key = 'simulation') IS DISTINCT FROM '999999'
     OR (SELECT value->'high_risk_countries'->'codes'->>0
      FROM public.config WHERE key = 'simulation') IS DISTINCT FROM 'ZZ' THEN
    RAISE EXCEPTION '003 rollback changed global config sentinel values';
  END IF;
END
$verify$;

SELECT (SELECT count(*) FROM pg_temp.r003_catalog_before) AS catalog_rows_compared,
       '003 full transactional rollback catalog and fixture verification passed' AS result;
