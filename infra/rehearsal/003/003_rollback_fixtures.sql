-- 003_rollback_fixtures.sql
-- Disposable PostgreSQL 16 baseline fixtures for the full 003 rollback test.
-- Run once after 001_init.sql and 002_run_scope.sql on the exact database
-- aml_tm_003_disposable_rollback. STATUS: NOT RUN.

\set ON_ERROR_STOP on

DO $guard$
BEGIN
  IF current_database() <> 'aml_tm_003_disposable_rollback' THEN
    RAISE EXCEPTION '003 rollback fixtures require aml_tm_003_disposable_rollback, not %', current_database();
  END IF;
  IF session_user <> 'postgres' OR current_user <> 'postgres' THEN
    RAISE EXCEPTION '003 rollback fixtures must start as postgres';
  END IF;
  IF current_setting('server_version_num')::integer < 160000
     OR current_setting('server_version_num')::integer >= 170000 THEN
    RAISE EXCEPTION '003 rollback fixtures target PostgreSQL 16 exactly';
  END IF;
  IF to_regclass('public.evaluation_windows') IS NULL
     OR to_regprocedure('public.enforce_active_run()') IS NULL THEN
    RAISE EXCEPTION '003 rollback fixtures require the complete 002 baseline';
  END IF;
  IF to_regclass('public.case_transactions') IS NOT NULL
     OR to_regclass('public.run_evaluation_windows') IS NOT NULL
     OR to_regprocedure('public.enforce_run_metadata_v3()') IS NOT NULL THEN
    RAISE EXCEPTION '003 rollback fixtures require a baseline without 003 objects';
  END IF;
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public'
      AND ((table_name = 'runs' AND column_name = 'is_legacy_no_snapshot')
        OR (table_name = 'transactions' AND column_name = 'location_id'))
  ) THEN
    RAISE EXCEPTION '003 rollback fixtures require absent 003 columns';
  END IF;
  IF EXISTS (SELECT 1 FROM public.runs)
     OR EXISTS (SELECT 1 FROM public.customers)
     OR EXISTS (SELECT 1 FROM public.accounts)
     OR EXISTS (SELECT 1 FROM public.transactions)
     OR EXISTS (SELECT 1 FROM public.cases)
     OR EXISTS (SELECT 1 FROM public.tx_labels)
     OR EXISTS (SELECT 1 FROM public.investigations)
     OR EXISTS (SELECT 1 FROM public.alerts)
     OR EXISTS (SELECT 1 FROM public.metrics) THEN
    RAISE EXCEPTION '003 rollback fixtures require empty baseline data tables';
  END IF;
  IF (SELECT count(*) FROM public.evaluation_windows) <> 13 THEN
    RAISE EXCEPTION '003 rollback fixtures require the 13-window 002 calendar';
  END IF;
END
$guard$;

BEGIN;

-- A direct pre-003 snapshot avoids the intentional NULL-snapshot precheck.
-- Calendar fields are deliberately omitted so 003 uses the legacy 13 x 7 path.
INSERT INTO public.runs (
  run_id, run_type, seed, seed_bg, repetition, scenario, scale, prevalence,
  is_benchmark, is_active, status, started_at, finished_at, details_json,
  config_snapshot
) VALUES (
  9201, 'legacy', 9201, 20261211, 1, 'legacy', 0.1000, 0.0100,
  false, true, 'succeeded',
  '2026-10-03 00:00:00+02', '2026-12-31 23:59:59+01',
  jsonb_build_object('source', 'pre-003 full rollback fixture'),
  jsonb_build_object(
    'window_start', '2026-10-03',
    'window_end', '2026-12-31',
    'window_end_inclusive', true,
    'seed_bg', 20261211,
    'phases', jsonb_build_object(
      'calibration_days', 30,
      'validation_days', 15,
      'test_days', 45,
      'evasion_start_day', 46
    )
  )
);

-- Sentinel values make unintended config changes visible in the final read-back.
UPDATE public.config
SET value = value || jsonb_build_object(
  'thresholds', jsonb_build_object(
    'reference_threshold_pln', 999999,
    'r2_threshold_pln', 999999
  ),
  'high_risk_countries', jsonb_build_object(
    'codes', jsonb_build_array('ZZ')
  )
),
updated_at = now()
WHERE key = 'simulation';

INSERT INTO public.customers (
  run_id, customer_id, type, segment, opened_at, country, profile_json
) VALUES (
  9201, 9201, 'person', 'legacy', '2020-01-01', 'PL',
  jsonb_build_object('source', 'pre-003 full rollback fixture')
);

INSERT INTO public.accounts (
  run_id, account_id, customer_id, currency, opened_at, dormant
) VALUES (
  9201, 9201, 9201, 'PLN', '2020-01-01', false
);

INSERT INTO public.transactions (
  run_id, tx_id, occurred_at, account_src, account_dst, country_src, country_dst,
  amount, currency, channel, kind
) VALUES (
  9201, 9201, '2026-10-03 12:00:00+02', NULL, 9201, NULL, NULL,
  100.00, 'PLN', 'branch', 'cash_deposit'
);

INSERT INTO public.cases (
  run_id, case_id, typology, seed, params_json, start_day, end_day
) VALUES (
  9201, 9201, 'T1', 9201,
  jsonb_build_object('variant', 'legacy'), 1, 1
);

INSERT INTO public.tx_labels (
  run_id, tx_id, is_laundering, typology, case_id
) VALUES (
  9201, 9201, true, 'T1', 9201
);

INSERT INTO public.investigations (
  run_id, investigation_id, rationale
) VALUES (
  9201, 9201, 'pre-003 full rollback unmatched alert fixture'
);

INSERT INTO public.alerts (
  run_id, alert_id, engine, account_id, window_start, score, reason,
  investigation_id
) VALUES (
  9201, 9201, 'R', 9201, '1999-01-01', 1.0,
  'legacy unmatched window fixture', 9201
);

COMMIT;

SELECT '003 rollback fixtures committed' AS result,
       9201 AS direct_run_id;
