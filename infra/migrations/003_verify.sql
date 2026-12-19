-- 003_verify.sql
-- Read-only catalog verification after 003_overlay_ready.sql, as postgres.
-- This does NOT replace disposable PostgreSQL 16 behavioral, role-login,
-- fresh-install, upgrade or rollback tests.

\set ON_ERROR_STOP on

DO $verify$
DECLARE
  v_columns text;
  v_count integer;
BEGIN
  IF to_regclass('public.case_transactions') IS NULL THEN
    RAISE EXCEPTION 'case_transactions is missing';
  END IF;

  SELECT string_agg(column_name, ',' ORDER BY ordinal_position)
  INTO v_columns
  FROM information_schema.columns
  WHERE table_schema = 'public' AND table_name = 'case_transactions';
  IF v_columns IS DISTINCT FROM 'run_id,case_id,tx_id' THEN
    RAISE EXCEPTION 'case_transactions columns must be exactly run_id,case_id,tx_id; got %', v_columns;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.table_constraints
    WHERE constraint_schema = 'public' AND table_name = 'case_transactions'
      AND constraint_name = 'case_transactions_pkey' AND constraint_type = 'PRIMARY KEY'
  ) THEN
    RAISE EXCEPTION 'case_transactions primary key is missing';
  END IF;

  SELECT count(*) INTO v_count
  FROM information_schema.table_constraints
  WHERE constraint_schema = 'public' AND table_name = 'case_transactions'
    AND constraint_type = 'FOREIGN KEY';
  IF v_count <> 2 THEN
    RAISE EXCEPTION 'case_transactions must have exactly two run-scoped foreign keys';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint c
    WHERE c.conrelid = 'public.case_transactions'::regclass
      AND c.confrelid = 'public.cases'::regclass
      AND c.conname = 'case_transactions_run_case_fkey'
      AND c.contype = 'f'
      AND (SELECT array_agg(a.attname::text ORDER BY k.ord)
           FROM unnest(c.conkey) WITH ORDINALITY AS k(attnum, ord)
           JOIN pg_attribute a
             ON a.attrelid = c.conrelid AND a.attnum = k.attnum
          ) = ARRAY['run_id', 'case_id']
      AND (SELECT array_agg(a.attname::text ORDER BY k.ord)
           FROM unnest(c.confkey) WITH ORDINALITY AS k(attnum, ord)
           JOIN pg_attribute a
             ON a.attrelid = c.confrelid AND a.attnum = k.attnum
          ) = ARRAY['run_id', 'case_id']
  ) THEN
    RAISE EXCEPTION 'case FK must map (run_id, case_id) exactly to cases(run_id, case_id)';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint c
    WHERE c.conrelid = 'public.case_transactions'::regclass
      AND c.confrelid = 'public.transactions'::regclass
      AND c.conname = 'case_transactions_run_tx_fkey'
      AND c.contype = 'f'
      AND (SELECT array_agg(a.attname::text ORDER BY k.ord)
           FROM unnest(c.conkey) WITH ORDINALITY AS k(attnum, ord)
           JOIN pg_attribute a
             ON a.attrelid = c.conrelid AND a.attnum = k.attnum
          ) = ARRAY['run_id', 'tx_id']
      AND (SELECT array_agg(a.attname::text ORDER BY k.ord)
           FROM unnest(c.confkey) WITH ORDINALITY AS k(attnum, ord)
           JOIN pg_attribute a
             ON a.attrelid = c.confrelid AND a.attnum = k.attnum
          ) = ARRAY['run_id', 'tx_id']
  ) THEN
    RAISE EXCEPTION 'transaction FK must map (run_id, tx_id) exactly to transactions(run_id, tx_id)';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.table_constraints
    WHERE constraint_schema = 'public' AND table_name = 'case_transactions'
      AND constraint_name = 'case_transactions_single_case' AND constraint_type = 'UNIQUE'
  ) THEN
    RAISE EXCEPTION 'case_transactions_single_case unique constraint is missing';
  END IF;

  IF NOT has_table_privilege('loader', 'public.case_transactions', 'SELECT')
     OR NOT has_table_privilege('loader', 'public.case_transactions', 'INSERT') THEN
    RAISE EXCEPTION 'loader needs SELECT and INSERT on case_transactions';
  END IF;
  IF NOT has_table_privilege('evaluator', 'public.case_transactions', 'SELECT')
     OR has_table_privilege('evaluator', 'public.case_transactions', 'INSERT')
     OR has_table_privilege('evaluator', 'public.case_transactions', 'UPDATE')
     OR has_table_privilege('evaluator', 'public.case_transactions', 'DELETE') THEN
    RAISE EXCEPTION 'evaluator must have SELECT only on case_transactions';
  END IF;
  IF has_table_privilege('detector', 'public.case_transactions', 'SELECT')
     OR has_table_privilege('detector', 'public.case_transactions', 'INSERT') THEN
    RAISE EXCEPTION 'detector must have no case_transactions access';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'transactions'
      AND column_name = 'location_id' AND is_nullable = 'YES'
  ) THEN
    RAISE EXCEPTION 'transactions.location_id must exist and be nullable';
  END IF;
  IF to_regclass('public.idx_transactions_run_account_location') IS NULL
     OR to_regclass('public.idx_transactions_run_src_account_location') IS NULL THEN
    RAISE EXCEPTION 'both account_dst and account_src location indexes are required';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.transactions'::regclass
      AND conname = 'transactions_location_channel_ck'
      AND contype = 'c' AND NOT convalidated
  ) THEN
    RAISE EXCEPTION 'location CHECK must exist as NOT VALID for legacy grandfathering';
  END IF;

  IF to_regclass('public.run_simulation_config') IS NULL
     OR to_regclass('public.run_evaluation_windows') IS NULL THEN
    RAISE EXCEPTION 'snapshot-derived run views are missing';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'run_simulation_config'
      AND column_name = 'is_v3'
  ) THEN
    RAISE EXCEPTION 'run_simulation_config.is_v3 is missing';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'v_workload'
      AND column_name = 'is_unmatched_window'
  ) THEN
    RAISE EXCEPTION 'v_workload.is_unmatched_window is missing';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.runs
    WHERE config_snapshot IS NULL
      AND is_legacy_no_snapshot IS DISTINCT FROM true
  ) THEN
    RAISE EXCEPTION 'unclassified NULL-snapshot runs remain';
  END IF;

  SELECT count(*) INTO v_count
  FROM pg_trigger
  WHERE NOT tgisinternal
    AND tgname IN (
      'runs_metadata_guard', 'runs_freeze_identity',
      'tx_labels_case_id_v3_guard', 'case_transactions_active_run_guard',
      'alerts_window_boundary_guard'
    );
  IF v_count <> 5 THEN
    RAISE EXCEPTION 'expected five 003 guards, found %', v_count;
  END IF;

  IF has_table_privilege('detector', 'public.run_simulation_config', 'SELECT')
     OR has_table_privilege('detector', 'public.run_evaluation_windows', 'SELECT') THEN
    RAISE EXCEPTION 'detector must use sanitized views, not run config sources';
  END IF;

  IF NOT has_table_privilege('detector', 'public.v_detector_config', 'SELECT')
     OR NOT has_table_privilege('detector', 'public.v_active_run', 'SELECT')
     OR NOT has_table_privilege('detector', 'public.v_detector_windows', 'SELECT')
     OR NOT has_table_privilege('detector', 'public.v_detector_customers', 'SELECT') THEN
    RAISE EXCEPTION 'detector needs SELECT on all four sanitized views';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM pg_class c
    CROSS JOIN LATERAL aclexplode(c.relacl) AS a
    WHERE c.oid IN (
      'public.case_transactions'::regclass,
      'public.run_simulation_config'::regclass,
      'public.run_evaluation_windows'::regclass,
      'public.evaluation_units'::regclass,
      'public.v_workload'::regclass,
      'public.v_detector_config'::regclass,
      'public.v_detector_windows'::regclass,
      'public.v_active_run'::regclass,
      'public.v_detector_customers'::regclass
    )
    AND a.grantee = 0
  ) THEN
    RAISE EXCEPTION 'PUBLIC retains privileges on a run-scoped or detector-safe relation';
  END IF;

  IF pg_get_viewdef('public.v_detector_customers'::regclass) ILIKE '%profile_json%'
     OR pg_get_viewdef('public.v_detector_customers'::regclass) ILIKE '%legal_cohort%' THEN
    RAISE EXCEPTION 'detector customer projection leaks provider metadata';
  END IF;
END
$verify$;

SELECT
  c.conname,
  c.contype,
  c.convalidated,
  pg_get_constraintdef(c.oid) AS definition
FROM pg_constraint c
WHERE c.conrelid IN (
  'public.case_transactions'::regclass,
  'public.transactions'::regclass
)
AND c.conname IN (
  'case_transactions_pkey', 'case_transactions_single_case',
  'case_transactions_run_case_fkey', 'case_transactions_run_tx_fkey',
  'transactions_location_channel_ck'
)
ORDER BY c.conname;

SELECT
  r.run_id,
  r.status,
  r.is_legacy_no_snapshot,
  count(w.window_nr) AS snapshot_windows,
  min(w.window_start) AS first_window,
  max(w.window_end) AS last_window
FROM public.runs r
LEFT JOIN public.run_evaluation_windows w ON w.run_id = r.run_id
GROUP BY r.run_id, r.status, r.is_legacy_no_snapshot
ORDER BY r.run_id;

SELECT
  run_id,
  engine,
  window_start,
  is_unmatched_window,
  alerts
FROM public.v_workload
WHERE is_unmatched_window
ORDER BY run_id, engine, window_start;

SELECT '003 catalog verification passed; behavioral tests remain separate' AS result;
