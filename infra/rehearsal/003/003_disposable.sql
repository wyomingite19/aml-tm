-- 003_disposable.sql
-- PostgreSQL 16 behavioral tests for 003_overlay_ready.sql.
-- Run ONLY on a disposable database whose name starts with aml_tm_003_disposable.
-- Runs as postgres and uses existing group roles through SET ROLE; real
-- application-login inheritance is a separate rehearsal item. Cloud SQL postgres
-- is not a superuser, so on the disposable instance only it must first receive
-- the group roles without inheritance:
-- GRANT loader, evaluator, detector TO postgres WITH INHERIT FALSE, SET TRUE;
-- All fixture DML is rolled back at the end.
-- STATUS: NOT RUN. This file is a reviewable test draft, not evidence of execution.

\set ON_ERROR_STOP on

DO $guard$
DECLARE
  v_missing_roles text;
BEGIN
  IF current_database() NOT LIKE 'aml_tm_003_disposable%' THEN
    RAISE EXCEPTION 'refusing to run 003 disposable tests on database %', current_database();
  END IF;
  IF current_setting('server_version_num')::integer < 160000
     OR current_setting('server_version_num')::integer >= 170000 THEN
    RAISE EXCEPTION '003 disposable tests target PostgreSQL 16 exactly';
  END IF;
  IF current_user <> 'postgres' THEN
    RAISE EXCEPTION '003 disposable tests must start as postgres, not %', current_user;
  END IF;

  SELECT string_agg(required.role_name, ', ' ORDER BY required.role_name)
  INTO v_missing_roles
  FROM (VALUES ('loader'), ('evaluator'), ('detector')) AS required(role_name)
  WHERE NOT pg_has_role(session_user, required.role_name::name, 'SET');

  IF v_missing_roles IS NOT NULL THEN
    RAISE EXCEPTION
      '003 disposable tests require SET ROLE membership for: %. '
      'On the disposable instance only, grant the missing group roles to postgres before rerunning',
      v_missing_roles;
  END IF;
END
$guard$;

BEGIN;

-- A disposable upgrade fixture may contain an active legacy run.
UPDATE public.runs SET is_active = false WHERE is_active = true;

-- Transaction-local helper functions use unique public names and roll back with
-- the fixture. SECURITY INVOKER preserves current_user for trigger role tests.
-- Complete 90-day v3 snapshot. A different p_window_days proves that views do
-- not silently replace missing v3 values with the legacy 13 x 7 calendar.
CREATE FUNCTION public.r003_snapshot(
  p_seed bigint,
  p_start date,
  p_end date,
  p_population numeric DEFAULT 1.0,
  p_transaction numeric DEFAULT 0.1,
  p_window_days integer DEFAULT 7
)
RETURNS jsonb
LANGUAGE plpgsql
IMMUTABLE
AS $function$
DECLARE
  v_days integer := p_end - p_start + 1;
  v_windows integer;
BEGIN
  IF v_days <> 90 OR p_window_days <= 0 THEN
    RAISE EXCEPTION 'disposable fixture requires a 90-day window and positive window days';
  END IF;
  v_windows := (v_days + p_window_days - 1) / p_window_days;
  RETURN jsonb_build_object(
    'config_schema_version', 3,
    'simulation', jsonb_build_object(
      'window_start', p_start,
      'window_end', p_end,
      'window_end_inclusive', true,
      'seed_bg', p_seed,
      'timezone', 'Europe/Warsaw',
      'evaluation_windows', v_windows,
      'evaluation_window_days', p_window_days,
      'benchmark_population_scale', p_population,
      'benchmark_transaction_scale', p_transaction,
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
  );
END
$function$;

CREATE FUNCTION public.r003_details(
  p_purpose text DEFAULT 'calibration',
  p_population numeric DEFAULT 1.0,
  p_transaction numeric DEFAULT 0.1,
  p_version integer DEFAULT 3,
  p_config_hash text DEFAULT NULL
)
RETURNS jsonb
LANGUAGE sql
IMMUTABLE
AS $function$
  SELECT jsonb_strip_nulls(jsonb_build_object(
    'status', 'running',
    'run_purpose', p_purpose,
    'population_scale', p_population,
    'transaction_scale', p_transaction,
    'config_schema_version', p_version,
    'generator_version', '003-disposable-test',
    'config_hash', p_config_hash
  ));
$function$;

CREATE FUNCTION public.r003_insert_v3(
  p_snapshot jsonb,
  p_details jsonb,
  p_seed bigint DEFAULT 1,
  p_seed_bg bigint DEFAULT NULL,
  p_scenario text DEFAULT 'background',
  p_run_type text DEFAULT 'background',
  p_is_benchmark boolean DEFAULT false,
  p_config_hash text DEFAULT NULL,
  p_code_commit text DEFAULT NULL,
  p_status text DEFAULT 'running',
  p_background_hash text DEFAULT NULL,
  p_finished_at timestamptz DEFAULT NULL,
  p_active boolean DEFAULT false,
  p_scale numeric DEFAULT NULL
)
RETURNS bigint
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, public, pg_temp
AS $function$
DECLARE
  v_run_id bigint;
BEGIN
  INSERT INTO public.runs (
    run_type, seed, seed_bg, scenario, scale, is_benchmark, is_active,
    status, finished_at, background_hash, config_snapshot, config_hash,
    code_commit, generator_version, details_json, is_legacy_no_snapshot
  ) VALUES (
    p_run_type, p_seed,
    COALESCE(p_seed_bg, (p_snapshot->'simulation'->>'seed_bg')::bigint),
    p_scenario, p_scale, p_is_benchmark, p_active,
    p_status, p_finished_at, p_background_hash, p_snapshot,
    COALESCE(p_config_hash, repeat('a', 64)),
    COALESCE(p_code_commit, repeat('b', 40)),
    '003-disposable-test', p_details, false
  ) RETURNING run_id INTO v_run_id;
  RETURN v_run_id;
END
$function$;

-- Only postgres may create a new explicitly waived legacy-no-snapshot run.
INSERT INTO public.runs (
  run_type, scenario, is_benchmark, is_active,
  config_snapshot, details_json, is_legacy_no_snapshot
) VALUES (
  'legacy', 'legacy', false, false,
  NULL,
  jsonb_build_object(
    'legacy_waiver', 'disposable explicit legacy test',
    'run_purpose', 'legacy'
  ),
  true
) RETURNING run_id AS legacy_run_id \gset

SELECT set_config('r003.legacy_run_id', :legacy_run_id::text, true);

SET ROLE loader;

SELECT public.r003_insert_v3(
  p_snapshot => public.r003_snapshot(1, '2026-10-03', '2026-12-31'),
  p_details => public.r003_details(p_config_hash => repeat('a', 64)),
  p_seed => 1,
  p_config_hash => repeat('a', 64),
  p_code_commit => repeat('b', 40),
  p_active => true
) AS run_id \gset

SELECT set_config('r003.run_id', :run_id::text, true);

INSERT INTO public.customers (
  run_id, type, segment, opened_at, country, profile_json
) VALUES (
  :run_id, 'person', 'retail', '2020-01-01', 'PL',
  '{"employer":"disposable"}'::jsonb
) RETURNING customer_id \gset

INSERT INTO public.accounts (
  run_id, customer_id, currency, opened_at, dormant
) VALUES (
  :run_id, :customer_id, 'PLN', '2020-01-01', false
) RETURNING account_id \gset

INSERT INTO public.customers (
  run_id, type, segment, opened_at, country, profile_json
) VALUES (
  :run_id, 'person', 'retail', '2020-01-01', 'PL',
  '{"employer":"disposable"}'::jsonb
) RETURNING customer_id AS second_customer_id \gset

INSERT INTO public.accounts (
  run_id, customer_id, currency, opened_at, dormant
) VALUES (
  :run_id, :second_customer_id, 'PLN', '2020-01-01', false
) RETURNING account_id AS second_account_id \gset

-- tx_id: positive legacy tx_labels only. second_tx_id: case membership only.
INSERT INTO public.transactions (
  run_id, occurred_at, account_src, account_dst, country_src, country_dst,
  amount, currency, channel, kind, location_id
) VALUES (
  :run_id, '2026-10-03 12:00:00+02', NULL, :account_id, NULL, NULL,
  10.00, 'PLN', 'branch', 'cash_deposit', 1
) RETURNING tx_id \gset

INSERT INTO public.transactions (
  run_id, occurred_at, account_src, account_dst, country_src, country_dst,
  amount, currency, channel, kind, location_id
) VALUES (
  :run_id, '2026-10-03 13:00:00+02', NULL, :second_account_id, NULL, NULL,
  11.00, 'PLN', 'branch', 'cash_deposit', 1
) RETURNING tx_id AS second_tx_id \gset

INSERT INTO public.transactions (
  run_id, occurred_at, account_src, account_dst, country_src, country_dst,
  amount, currency, channel, kind, location_id
) VALUES (
  :run_id, '2026-10-03 14:00:00+02', NULL, :account_id, NULL, NULL,
  12.00, 'PLN', 'branch', 'cash_deposit', 1
) RETURNING tx_id AS third_tx_id \gset

INSERT INTO public.cases (
  run_id, typology, seed, params_json, start_day, end_day
) VALUES (
  :run_id, 'T1', 1, '{}'::jsonb, 1, 1
) RETURNING case_id \gset

INSERT INTO public.cases (
  run_id, typology, seed, params_json, start_day, end_day
) VALUES (
  :run_id, 'T1', 2, '{}'::jsonb, 1, 1
) RETURNING case_id AS second_case_id \gset

INSERT INTO public.tx_labels (
  run_id, tx_id, is_laundering, typology, case_id
) VALUES (
  :run_id, :tx_id, true, 'T1', NULL
);

INSERT INTO public.case_transactions (run_id, case_id, tx_id)
VALUES (:run_id, :case_id, :second_tx_id);

SELECT set_config('r003.account_id', :account_id::text, true);
SELECT set_config('r003.second_account_id', :second_account_id::text, true);
SELECT set_config('r003.tx_id', :tx_id::text, true);
SELECT set_config('r003.second_tx_id', :second_tx_id::text, true);
SELECT set_config('r003.third_tx_id', :third_tx_id::text, true);
SELECT set_config('r003.case_id', :case_id::text, true);
SELECT set_config('r003.second_case_id', :second_case_id::text, true);

-- New mobile/www and atm/branch writes enforce the location CHECK.
DO $test$
DECLARE
  v_run bigint := current_setting('r003.run_id')::bigint;
  v_account bigint := current_setting('r003.account_id')::bigint;
BEGIN
  BEGIN
    INSERT INTO public.transactions (
      run_id, occurred_at, account_src, account_dst, country_src, country_dst,
      amount, currency, channel, kind, location_id
    ) VALUES (
      v_run, '2026-10-03 15:00:00+02', v_account, NULL, 'PL', 'DE',
      10.00, 'PLN', 'mobile', 'transfer', 1
    );
    RAISE EXCEPTION 'mobile location violation unexpectedly succeeded';
  EXCEPTION WHEN check_violation THEN
    NULL;
  END;

  BEGIN
    INSERT INTO public.transactions (
      run_id, occurred_at, account_src, account_dst, country_src, country_dst,
      amount, currency, channel, kind, location_id
    ) VALUES (
      v_run, '2026-10-03 15:00:00+02', NULL, v_account, NULL, NULL,
      10.00, 'PLN', 'branch', 'cash_deposit', NULL
    );
    RAISE EXCEPTION 'branch location violation unexpectedly succeeded';
  EXCEPTION WHEN check_violation THEN
    NULL;
  END;
END
$test$;

-- Deprecated case_id is rejected for a version 3 run.
DO $test$
DECLARE
  v_run bigint := current_setting('r003.run_id')::bigint;
  v_tx bigint := current_setting('r003.third_tx_id')::bigint;
  v_case bigint := current_setting('r003.case_id')::bigint;
BEGIN
  BEGIN
    INSERT INTO public.tx_labels (run_id, tx_id, is_laundering, typology, case_id)
    VALUES (v_run, v_tx, true, 'T1', v_case);
    RAISE EXCEPTION 'case_id write was not rejected';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%deprecated%' THEN
      RAISE;
    END IF;
  END;
END
$test$;

-- Duplicate membership and a second case for the same transaction are rejected.
DO $test$
DECLARE
  v_run bigint := current_setting('r003.run_id')::bigint;
  v_tx bigint := current_setting('r003.second_tx_id')::bigint;
  v_case bigint := current_setting('r003.case_id')::bigint;
  v_second_case bigint := current_setting('r003.second_case_id')::bigint;
BEGIN
  BEGIN
    INSERT INTO public.case_transactions (run_id, case_id, tx_id)
    VALUES (v_run, v_case, v_tx);
    RAISE EXCEPTION 'duplicate membership unexpectedly succeeded';
  EXCEPTION WHEN unique_violation THEN
    NULL;
  END;

  BEGIN
    INSERT INTO public.case_transactions (run_id, case_id, tx_id)
    VALUES (v_run, v_second_case, v_tx);
    RAISE EXCEPTION 'multiple-case membership unexpectedly succeeded';
  EXCEPTION WHEN unique_violation THEN
    NULL;
  END;
END
$test$;

-- Loader cannot create new legacy-no-snapshot runs, even with a waiver.
DO $test$
BEGIN
  BEGIN
    INSERT INTO public.runs (
      run_type, scenario, is_benchmark, is_active,
      config_snapshot, details_json, is_legacy_no_snapshot
    ) VALUES (
      'legacy', 'legacy', false, false, NULL,
      jsonb_build_object(
        'legacy_waiver', 'loader must not use this path',
        'run_purpose', 'legacy'
      ),
      true
    );
    RAISE EXCEPTION 'loader legacy INSERT unexpectedly succeeded';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%only by postgres%' THEN
      RAISE;
    END IF;
  END;
END
$test$;

-- Incomplete snapshots and inconsistent cross-field metadata are rejected.
DO $test$
BEGIN
  BEGIN
    PERFORM public.r003_insert_v3(
      p_snapshot => public.r003_snapshot(2, '2027-01-01', '2027-03-31')
        - 'background_calibration',
      p_details => public.r003_details()
    );
    RAISE EXCEPTION 'incomplete snapshot unexpectedly succeeded';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%required top-level snapshot blocks%' THEN RAISE; END IF;
  END;

  BEGIN
    PERFORM public.r003_insert_v3(
      p_snapshot => public.r003_snapshot(2, '2027-01-01', '2027-03-31'),
      p_details => public.r003_details(p_version => 2)
    );
    RAISE EXCEPTION 'details version mismatch unexpectedly succeeded';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%details_json.config_schema_version must equal 3%' THEN RAISE; END IF;
  END;

  BEGIN
    PERFORM public.r003_insert_v3(
      p_snapshot => public.r003_snapshot(2, '2027-01-01', '2027-03-31'),
      p_details => public.r003_details(p_purpose => 'performance_only')
    );
    RAISE EXCEPTION 'invalid purpose unexpectedly succeeded';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%invalid details_json.run_purpose%' THEN RAISE; END IF;
  END;

  BEGIN
    PERFORM public.r003_insert_v3(
      p_snapshot => public.r003_snapshot(2, '2027-01-01', '2027-03-31'),
      p_details => public.r003_details(p_purpose => 'performance_benchmark'),
      p_is_benchmark => false
    );
    RAISE EXCEPTION 'purpose/benchmark mismatch unexpectedly succeeded';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%is_benchmark must agree%' THEN RAISE; END IF;
  END;

  BEGIN
    PERFORM public.r003_insert_v3(
      p_snapshot => public.r003_snapshot(2, '2027-01-01', '2027-03-31'),
      p_details => public.r003_details(p_transaction => 0.2)
    );
    RAISE EXCEPTION 'scale mismatch unexpectedly succeeded';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%details_json scales must match%' THEN RAISE; END IF;
  END;

  BEGIN
    PERFORM public.r003_insert_v3(
      p_snapshot => public.r003_snapshot(2, '2027-01-01', '2027-03-31'),
      p_details => public.r003_details(),
      p_seed_bg => 999
    );
    RAISE EXCEPTION 'seed mismatch unexpectedly succeeded';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%seed_bg must match%' THEN RAISE; END IF;
  END;

  BEGIN
    PERFORM public.r003_insert_v3(
      p_snapshot => public.r003_snapshot(2, '2027-01-01', '2027-03-31'),
      p_details => public.r003_details(),
      p_scale => 0.1
    );
    RAISE EXCEPTION 'legacy scale unexpectedly succeeded';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%must keep legacy runs.scale NULL%' THEN RAISE; END IF;
  END;

  BEGIN
    PERFORM public.r003_insert_v3(
      p_snapshot => public.r003_snapshot(2, '2027-01-01', '2027-03-31'),
      p_details => public.r003_details(),
      p_scenario => 'calibration'
    );
    RAISE EXCEPTION 'scenario mismatch unexpectedly succeeded';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%must keep scenario=background%' THEN RAISE; END IF;
  END;

  BEGIN
    PERFORM public.r003_insert_v3(
      p_snapshot => public.r003_snapshot(2, '2027-01-01', '2027-03-31'),
      p_details => public.r003_details(),
      p_config_hash => 'not-a-sha256'
    );
    RAISE EXCEPTION 'invalid config hash unexpectedly succeeded';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%lowercase SHA-256 config_hash%' THEN RAISE; END IF;
  END;

  BEGIN
    PERFORM public.r003_insert_v3(
      p_snapshot => public.r003_snapshot(2, '2027-01-01', '2027-03-31'),
      p_details => public.r003_details(p_config_hash => repeat('c', 64)),
      p_config_hash => repeat('a', 64)
    );
    RAISE EXCEPTION 'details hash mismatch unexpectedly succeeded';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%details_json.config_hash must match%' THEN RAISE; END IF;
  END;

  BEGIN
    PERFORM public.r003_insert_v3(
      p_snapshot => public.r003_snapshot(2, '2027-01-01', '2027-03-31'),
      p_details => public.r003_details(),
      p_status => 'succeeded'
    );
    RAISE EXCEPTION 'incomplete succeeded run unexpectedly succeeded';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%succeeded version 3 run%requires background_hash and finished_at%' THEN RAISE; END IF;
  END;
END
$test$;

-- Snapshot identity, purpose, scales, hashes and commit are immutable.
DO $test$
DECLARE
  v_run bigint := current_setting('r003.run_id')::bigint;
  v_field text;
BEGIN
  FOREACH v_field IN ARRAY ARRAY[
    'config_snapshot', 'run_purpose', 'population_scale', 'config_hash', 'code_commit'
  ] LOOP
    BEGIN
      CASE v_field
        WHEN 'config_snapshot' THEN
          UPDATE public.runs SET config_snapshot = jsonb_set(
            config_snapshot, '{config_schema_version}', '4'::jsonb
          ) WHERE run_id = v_run;
        WHEN 'run_purpose' THEN
          UPDATE public.runs SET details_json = jsonb_set(
            details_json, '{run_purpose}', '"performance_benchmark"'::jsonb
          ) WHERE run_id = v_run;
        WHEN 'population_scale' THEN
          UPDATE public.runs SET details_json = jsonb_set(
            details_json, '{population_scale}', '0.5'::jsonb
          ) WHERE run_id = v_run;
        WHEN 'config_hash' THEN
          UPDATE public.runs SET config_hash = repeat('c', 64) WHERE run_id = v_run;
        WHEN 'code_commit' THEN
          UPDATE public.runs SET code_commit = repeat('d', 40) WHERE run_id = v_run;
      END CASE;
      RAISE EXCEPTION 'field % changed without rejection', v_field;
    EXCEPTION WHEN OTHERS THEN
      IF SQLERRM NOT LIKE '%immutable%' THEN
        RAISE;
      END IF;
    END;
  END LOOP;
END
$test$;

-- Loader cannot read evaluator workload or detector-safe views directly.
DO $test$
DECLARE
  v_table text;
BEGIN
  FOREACH v_table IN ARRAY ARRAY[
    'evaluation_units', 'v_workload', 'v_detector_config', 'v_detector_windows'
  ] LOOP
    BEGIN
      EXECUTE format('SELECT count(*) FROM public.%I', v_table);
      RAISE EXCEPTION 'loader SELECT on % unexpectedly succeeded', v_table;
    EXCEPTION WHEN insufficient_privilege THEN
      NULL;
    END;
  END LOOP;
END
$test$;

-- A second complete snapshot uses 5-day windows: 18 rows, not legacy 13 x 7.
SELECT public.r003_insert_v3(
  p_snapshot => public.r003_snapshot(
    2, '2027-01-01', '2027-03-31', p_window_days => 5
  ),
  p_details => public.r003_details(p_config_hash => repeat('c', 64)),
  p_seed => 2,
  p_config_hash => repeat('c', 64),
  p_code_commit => repeat('d', 40)
) AS second_run_id \gset

SELECT set_config('r003.second_run_id', :second_run_id::text, true);

-- Activate the second run temporarily to create cross-run FK fixtures.
UPDATE public.runs SET is_active = false
WHERE run_id = current_setting('r003.run_id')::bigint;
UPDATE public.runs SET is_active = true
WHERE run_id = current_setting('r003.second_run_id')::bigint;

INSERT INTO public.customers (
  run_id, type, segment, opened_at, country, profile_json
) VALUES (
  :second_run_id, 'person', 'retail', '2020-01-01', 'PL', '{}'::jsonb
) RETURNING customer_id AS other_run_customer_id \gset

INSERT INTO public.accounts (
  run_id, customer_id, currency, opened_at, dormant
) VALUES (
  :second_run_id, :other_run_customer_id, 'PLN', '2020-01-01', false
) RETURNING account_id AS other_run_account_id \gset

INSERT INTO public.transactions (
  run_id, occurred_at, account_src, account_dst, country_src, country_dst,
  amount, currency, channel, kind, location_id
) VALUES (
  :second_run_id, '2027-01-01 12:00:00+01', NULL, :other_run_account_id,
  NULL, NULL, 10.00, 'PLN', 'branch', 'cash_deposit', 1
) RETURNING tx_id AS other_run_tx_id \gset

INSERT INTO public.cases (
  run_id, typology, seed, params_json, start_day, end_day
) VALUES (
  :second_run_id, 'T1', 3, '{}'::jsonb, 1, 1
) RETURNING case_id AS other_run_case_id \gset

SELECT set_config('r003.other_run_account_id', :other_run_account_id::text, true);
SELECT set_config('r003.other_run_tx_id', :other_run_tx_id::text, true);
SELECT set_config('r003.other_run_case_id', :other_run_case_id::text, true);

-- Both composite FKs reject identifiers borrowed from another run.
DO $test$
DECLARE
  v_first bigint := current_setting('r003.run_id')::bigint;
  v_second bigint := current_setting('r003.second_run_id')::bigint;
  v_first_case bigint := current_setting('r003.case_id')::bigint;
  v_first_tx bigint := current_setting('r003.second_tx_id')::bigint;
  v_second_case bigint := current_setting('r003.other_run_case_id')::bigint;
  v_second_tx bigint := current_setting('r003.other_run_tx_id')::bigint;
BEGIN
  BEGIN
    INSERT INTO public.case_transactions (run_id, case_id, tx_id)
    VALUES (v_second, v_second_case, v_first_tx);
    RAISE EXCEPTION 'cross-run transaction FK unexpectedly succeeded';
  EXCEPTION WHEN foreign_key_violation THEN
    NULL;
  END;

  BEGIN
    INSERT INTO public.case_transactions (run_id, case_id, tx_id)
    VALUES (v_second, v_first_case, v_second_tx);
    RAISE EXCEPTION 'cross-run case FK unexpectedly succeeded';
  EXCEPTION WHEN foreign_key_violation THEN
    NULL;
  END;
END
$test$;

UPDATE public.runs SET is_active = false
WHERE run_id = current_setting('r003.second_run_id')::bigint;
UPDATE public.runs SET is_active = true
WHERE run_id = current_setting('r003.run_id')::bigint;

RESET ROLE;
SET ROLE evaluator;

DO $test$
DECLARE
  v_run bigint := current_setting('r003.run_id')::bigint;
  v_case bigint := current_setting('r003.case_id')::bigint;
  v_tx bigint := current_setting('r003.second_tx_id')::bigint;
BEGIN
  IF (SELECT count(*) FROM public.case_transactions
      WHERE run_id = v_run AND case_id = v_case AND tx_id = v_tx) <> 1 THEN
    RAISE EXCEPTION 'evaluator cannot see expected membership';
  END IF;

  BEGIN
    INSERT INTO public.case_transactions (run_id, case_id, tx_id)
    VALUES (v_run, v_case, current_setting('r003.third_tx_id')::bigint);
    RAISE EXCEPTION 'evaluator membership INSERT unexpectedly succeeded';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;
END
$test$;

-- evaluation_units derives labels independently from tx_labels and membership.
DO $test$
DECLARE
  v_run bigint := current_setting('r003.run_id')::bigint;
  v_labeled integer;
BEGIN
  SELECT count(*) INTO v_labeled
  FROM public.evaluation_units
  WHERE run_id = v_run
    AND window_nr = 1
    AND account_id IN (
      current_setting('r003.account_id')::bigint,
      current_setting('r003.second_account_id')::bigint
    )
    AND label = 1;
  IF v_labeled <> 2 THEN
    RAISE EXCEPTION 'tx_labels and case_transactions label paths are not both visible';
  END IF;
END
$test$;

DO $test$
DECLARE
  v_first bigint := current_setting('r003.run_id')::bigint;
  v_second bigint := current_setting('r003.second_run_id')::bigint;
  v_legacy bigint := current_setting('r003.legacy_run_id')::bigint;
  v_first_start date;
  v_second_start date;
  v_legacy_start date;
  v_count integer;
  v_is_v3 boolean;
BEGIN
  SELECT min(window_start), count(*) INTO v_first_start, v_count
  FROM public.run_evaluation_windows WHERE run_id = v_first;
  IF v_first_start <> '2026-10-03' OR v_count <> 13 THEN
    RAISE EXCEPTION 'first run snapshot windows are incorrect';
  END IF;

  SELECT min(window_start), count(*) INTO v_second_start, v_count
  FROM public.run_evaluation_windows WHERE run_id = v_second;
  IF v_second_start <> '2027-01-01' OR v_count <> 18 THEN
    RAISE EXCEPTION 'second run used legacy calendar defaults instead of its snapshot';
  END IF;

  SELECT min(window_start), count(*) INTO v_legacy_start, v_count
  FROM public.run_evaluation_windows WHERE run_id = v_legacy;
  IF v_legacy_start <> '2026-10-03' OR v_count <> 13 THEN
    RAISE EXCEPTION 'explicit legacy global-config path is incorrect';
  END IF;

  SELECT is_v3 INTO v_is_v3 FROM public.run_simulation_config WHERE run_id = v_first;
  IF v_is_v3 IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'run_simulation_config does not expose v3 classification';
  END IF;
  SELECT is_v3 INTO v_is_v3 FROM public.run_simulation_config WHERE run_id = v_legacy;
  IF v_is_v3 IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'legacy run was incorrectly classified as v3';
  END IF;
END
$test$;

RESET ROLE;
SET ROLE detector;

-- Detector is denied base tables, labels, cases, membership and internal views.
DO $test$
DECLARE
  v_table text;
BEGIN
  FOREACH v_table IN ARRAY ARRAY[
    'runs', 'config', 'customers', 'tx_labels', 'cases', 'case_transactions',
    'run_simulation_config', 'run_evaluation_windows', 'evaluation_units', 'v_workload'
  ] LOOP
    BEGIN
      EXECUTE format('SELECT count(*) FROM public.%I', v_table);
      RAISE EXCEPTION 'detector SELECT on % unexpectedly succeeded', v_table;
    EXCEPTION WHEN insufficient_privilege THEN
      NULL;
    END;
  END LOOP;
END
$test$;

-- Detector has positive SELECT grants on every sanitized view.
DO $test$
DECLARE
  v_view text;
BEGIN
  FOREACH v_view IN ARRAY ARRAY[
    'v_detector_config', 'v_active_run', 'v_detector_windows', 'v_detector_customers'
  ] LOOP
    BEGIN
      EXECUTE format('SELECT count(*) FROM public.%I', v_view);
    EXCEPTION WHEN insufficient_privilege THEN
      RAISE EXCEPTION 'detector cannot read sanitized view %', v_view;
    END;
  END LOOP;
END
$test$;

-- Detector sees only the sanitized active-run threshold projection.
DO $test$
DECLARE
  v_threshold numeric;
  v_countries integer;
  v_window_days integer;
BEGIN
  SELECT reference_threshold_pln, cardinality(high_risk_countries), evaluation_window_days
  INTO v_threshold, v_countries, v_window_days
  FROM public.v_detector_config
  WHERE run_id = current_setting('r003.run_id')::bigint;
  IF v_threshold <> 67000 OR v_countries <> 3 OR v_window_days <> 7 THEN
    RAISE EXCEPTION 'sanitized detector config is incorrect';
  END IF;
END
$test$;

INSERT INTO public.alerts (
  run_id, engine, account_id, window_start, score, reason
) VALUES (
  :run_id, 'R', :account_id, '2026-10-03', 1.0, 'valid disposable window'
);

DO $test$
DECLARE
  v_run bigint := current_setting('r003.run_id')::bigint;
  v_account bigint := current_setting('r003.account_id')::bigint;
BEGIN
  BEGIN
    INSERT INTO public.alerts (
      run_id, engine, account_id, window_start, score, reason
    ) VALUES (
      v_run, 'R', v_account, '2026-10-04', 1.0, 'invalid disposable window'
    );
    RAISE EXCEPTION 'out-of-window alert unexpectedly succeeded';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%outside the snapshot-derived windows%' THEN
      RAISE;
    END IF;
  END;
END
$test$;

RESET ROLE;

-- Isolate the window guard from 002's active-run trigger and prove that an
-- inactive run's otherwise matching window is rejected too.
ALTER TABLE public.alerts DISABLE TRIGGER alerts_active_run_guard;
SET ROLE detector;
DO $test$
DECLARE
  v_run bigint := current_setting('r003.second_run_id')::bigint;
  v_account bigint := current_setting('r003.other_run_account_id')::bigint;
BEGIN
  BEGIN
    INSERT INTO public.alerts (
      run_id, engine, account_id, window_start, score, reason
    ) VALUES (
      v_run, 'R', v_account, '2027-01-01', 1.0, 'inactive run window'
    );
    RAISE EXCEPTION 'inactive-run alert unexpectedly succeeded';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%outside the snapshot-derived windows%' THEN
      RAISE;
    END IF;
  END;
END
$test$;
RESET ROLE;
ALTER TABLE public.alerts ENABLE TRIGGER alerts_active_run_guard;

-- Simulate a grandfathered unmatched row to verify preservation/flagging in the
-- view. The boundary trigger is re-enabled immediately; all DML rolls back.
ALTER TABLE public.alerts DISABLE TRIGGER alerts_window_boundary_guard;
INSERT INTO public.alerts (
  run_id, engine, account_id, window_start, score, reason
) VALUES (
  :run_id, 'R', :account_id, '2026-10-04', 1.0, 'grandfathered unmatched fixture'
);
ALTER TABLE public.alerts ENABLE TRIGGER alerts_window_boundary_guard;

DO $test$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.v_workload
    WHERE run_id = current_setting('r003.run_id')::bigint
      AND window_start = '2026-10-04'
      AND is_unmatched_window = true
  ) THEN
    RAISE EXCEPTION 'unmatched workload row was not preserved and flagged';
  END IF;
END
$test$;

SELECT '003 disposable behavioral tests passed on PostgreSQL 16' AS result;
ROLLBACK;
