-- 003_upgrade_fixtures.sql
-- Disposable PostgreSQL 16 upgrade-path fixtures: pre-003 baseline with a
-- direct-snapshot v3 run 9101 and an unclassified NULL-snapshot run 9102.
-- Run ONLY on aml_tm_003_disposable_upgrade on aml-db-003-rehearsal,
-- after 001_init.sql and 002_run_scope.sql, as postgres.
-- STATUS: reconstruction 2026-12-19 from the verification log; runtime NOT RUN.
-- Guard requires a baseline WITHOUT 003 objects and empty data tables.

\set ON_ERROR_STOP on

DO $guard$
BEGIN
  IF current_database() <> 'aml_tm_003_disposable_upgrade' THEN
    RAISE EXCEPTION '003 upgrade fixtures require aml_tm_003_disposable_upgrade, not %', current_database();
  END IF;
  IF session_user <> 'postgres' OR current_user <> 'postgres' THEN
    RAISE EXCEPTION '003 upgrade fixtures must start as postgres';
  END IF;
  IF current_setting('server_version_num')::integer < 160000
     OR current_setting('server_version_num')::integer >= 170000 THEN
    RAISE EXCEPTION '003 upgrade fixtures target PostgreSQL 16 exactly';
  END IF;
  IF to_regclass('public.evaluation_windows') IS NULL
     OR to_regprocedure('public.enforce_active_run()') IS NULL THEN
    RAISE EXCEPTION '003 upgrade fixtures require the complete 002 baseline';
  END IF;
  IF to_regclass('public.case_transactions') IS NOT NULL
     OR to_regclass('public.run_evaluation_windows') IS NOT NULL
     OR to_regprocedure('public.enforce_run_metadata_v3()') IS NOT NULL THEN
    RAISE EXCEPTION '003 upgrade fixtures require a baseline without 003 objects';
  END IF;
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public'
      AND ((table_name = 'runs' AND column_name = 'is_legacy_no_snapshot')
        OR (table_name = 'transactions' AND column_name = 'location_id'))
  ) THEN
    RAISE EXCEPTION '003 upgrade fixtures require absent 003 columns';
  END IF;
  IF EXISTS (SELECT 1 FROM public.runs)
     OR EXISTS (SELECT 1 FROM public.customers)
     OR EXISTS (SELECT 1 FROM public.accounts)
     OR EXISTS (SELECT 1 FROM public.transactions)
     OR EXISTS (SELECT 1 FROM public.cases)
     OR EXISTS (SELECT 1 FROM public.tx_labels)
     OR EXISTS (SELECT 1 FROM public.investigations)
     OR EXISTS (SELECT 1 FROM public.alerts) THEN
    RAISE EXCEPTION '003 upgrade fixtures require empty baseline data tables';
  END IF;
  IF (SELECT count(*) FROM public.evaluation_windows) <> 13 THEN
    RAISE EXCEPTION '003 upgrade fixtures require the 13-window 002 calendar';
  END IF;
END
$guard$;

BEGIN;

-- Run 9101: complete v3 config snapshot (direct snapshot path). Inserted under
-- the 002 baseline, which has no v3 metadata trigger yet.
INSERT INTO public.runs (
  run_id, run_type, seed, seed_bg, repetition, scenario, scale, prevalence,
  is_benchmark, is_active, status, started_at, finished_at, config_hash,
  code_commit, generator_version, details_json, config_snapshot
) VALUES (
  9101, 'background', 9101, 20261211, 1, 'background', NULL, NULL,
  false, true, 'succeeded',
  '2026-10-03 00:00:00+02', '2026-12-31 23:59:59+01',
  repeat('a', 64), repeat('b', 40), '003-upgrade-fixture',
  jsonb_build_object(
    'source', 'disposable upgrade fixture run 9101',
    'run_purpose', 'calibration',
    'population_scale', 1.0,
    'transaction_scale', 0.1,
    'config_schema_version', 3,
    'generator_version', '003-upgrade-fixture',
    'config_hash', repeat('a', 64)
  ),
  jsonb_build_object(
    'config_schema_version', 3,
    'simulation', jsonb_build_object(
      'window_start', '2026-10-03',
      'window_end', '2026-12-31',
      'window_end_inclusive', true,
      'seed_bg', 20261211,
      'timezone', 'Europe/Warsaw',
      'evaluation_windows', 13,
      'evaluation_window_days', 7,
      'benchmark_population_scale', 1.0,
      'benchmark_transaction_scale', 0.1,
      'phases', jsonb_build_object(
        'calibration_days', 30,
        'validation_days', 15,
        'test_days', 45,
        'evasion_start_day', 46
      )
    ),
    'thresholds', jsonb_build_object(
      'reference_eur_amount', 15000,
      'eur_pln_rate', 4.4595,
      'rate_date', '2026-12-15',
      'rate_source', 'Tabela NBP nr 243/A/NBP/2026',
      'rounding_rule', 'ceil_to_1000_pln',
      'reference_threshold_pln', 67000
    ),
    'high_risk_countries', jsonb_build_object(
      'legal_basis', 'disposable fixture',
      'valid_as_of', '2026-12-19',
      'snapshot_date', '2026-12-19',
      'source', 'disposable fixture',
      'codes', jsonb_build_array('AF', 'DZ', 'AO')
    ),
    'background_calibration', jsonb_build_object(
      'dormant_reactivation_rate', 0.05,
      'non_pl_transfer_blik_share', 0.015,
      'high_risk_negative_transfer_blik_share', 0.001,
      'standard_non_pl_transfer_blik_share', 0.005,
      'international_trader_external_share', 0.50,
      'international_trader_non_pl_share', 0.19,
      'cash_business_sme_share', 0.08,
      'payment_aggregator_sme_share', 0.03,
      'international_trader_sme_share', 0.10,
      'own_account_customer_share', 0.20,
      'own_account_transfer_probability', 0.10,
      'travel_location_probability', 0.02,
      'payment_aggregator_fanin_probability', 0.10,
      'payment_aggregator_max_incoming_per_day', 30,
      'shell_max_transactions_per_day', 1,
      'shell_max_distinct_counterparties', 4,
      'branch_location_id_start', 1,
      'branch_location_count', 40,
      'atm_location_id_start', 1001,
      'atm_location_count', 100,
      'home_branch_min', 1,
      'home_branch_max', 3,
      'home_atm_min', 1,
      'home_atm_max', 2,
      'excluded_local_hours', '[]'::jsonb,
      'country_target_expected_abs_tolerance', 0.001,
      'high_risk_target_expected_abs_tolerance', 0.00025
    )
  )
);

-- Run 9102: NULL snapshot, deliberately unclassified. 003 must abort on it.
INSERT INTO public.runs (
  run_id, run_type, seed, seed_bg, repetition, scenario, scale,
  is_benchmark, is_active, status, started_at, finished_at, details_json,
  config_snapshot
) VALUES (
  9102, 'legacy', 9102, 20261211, 1, 'legacy', 0.1000,
  false, false, 'succeeded',
  '2026-10-03 00:00:00+02', '2026-12-31 23:59:59+01',
  jsonb_build_object('source', 'disposable upgrade fixture run 9102'),
  NULL
);

-- Global sentinels prove the legacy run reads global config without falling
-- back silently anywhere else.
UPDATE public.config
SET value = value || jsonb_build_object(
  'thresholds', jsonb_build_object(
    'reference_threshold_pln', 999999,
    'r2_threshold_pln', 999998
  ),
  'high_risk_countries', jsonb_build_object(
    'codes', jsonb_build_array('ZZ')
  )
),
updated_at = now()
WHERE key = 'simulation';

-- One legacy fixture row per table, all under the active run 9101.
INSERT INTO public.customers (
  run_id, customer_id, type, segment, opened_at, country, profile_json
) VALUES (
  9101, 9101, 'person', 'legacy', '2020-01-01', 'PL',
  jsonb_build_object('source', 'disposable upgrade fixture')
);

INSERT INTO public.accounts (
  run_id, account_id, customer_id, currency, opened_at, dormant
) VALUES (
  9101, 9101, 9101, 'PLN', '2020-01-01', false
);

-- Branch transaction WITHOUT location_id: grandfathered pre-003 row.
INSERT INTO public.transactions (
  run_id, tx_id, occurred_at, account_src, account_dst, country_src, country_dst,
  amount, currency, channel, kind
) VALUES (
  9101, 9101, '2026-10-03 12:00:00+02', NULL, 9101, NULL, NULL,
  100.00, 'PLN', 'branch', 'cash_deposit'
);

INSERT INTO public.cases (
  run_id, case_id, typology, seed, params_json, start_day, end_day
) VALUES (
  9101, 9101, 'T1', 9101, jsonb_build_object('variant', 'legacy'), 1, 1
);

-- Deprecated tx_labels.case_id set on purpose: it must survive 003 untouched
-- and must NOT be backfilled into case_transactions.
INSERT INTO public.tx_labels (
  run_id, tx_id, is_laundering, typology, case_id
) VALUES (
  9101, 9101, true, 'T1', 9101
);

INSERT INTO public.investigations (
  run_id, investigation_id, rationale
) VALUES (
  9101, 9101, 'disposable upgrade fixture unmatched alert'
);

-- Unmatched window on purpose: must remain flagged in v_workload after 003.
INSERT INTO public.alerts (
  run_id, alert_id, engine, account_id, window_start, score, reason,
  investigation_id
) VALUES (
  9101, 9101, 'R', 9101, '1999-01-01', 1.0,
  'legacy unmatched window fixture', 9101
);

COMMIT;

SELECT '003 upgrade fixtures committed' AS result,
       9101 AS direct_run_id,
       9102 AS unclassified_run_id;
