-- 003_overlay_ready.sql
-- DRAFT for offline review only. Target: PostgreSQL 16.
-- Apply once as postgres after 001_init.sql and 002_run_scope.sql.
-- No production migration, data cleanup, TRUNCATE or DELETE is authorized here.
--
-- Legacy rule: a NULL config_snapshot is usable only when
-- runs.is_legacy_no_snapshot = true and details_json contains legacy_waiver.
-- Unclassified NULL-snapshot runs abort this migration with their run_ids.
-- Existing non-NULL pre-003 snapshots remain readable in their original format;
-- their identity is frozen. Remediation must happen in a separate reviewed step
-- before this migration, not through automatic classification here.

BEGIN;

SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '60s';

DO $precheck$
BEGIN
  IF current_setting('server_version_num')::integer < 160000 THEN
    RAISE EXCEPTION '003_overlay_ready requires PostgreSQL 16 or newer';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'runs'
      AND column_name = 'config_snapshot'
  ) THEN
    RAISE EXCEPTION '003_overlay_ready requires migration 002 first';
  END IF;
  IF to_regclass('public.evaluation_windows') IS NULL
     OR to_regprocedure('public.enforce_active_run()') IS NULL THEN
    RAISE EXCEPTION '003_overlay_ready requires the complete 002 run-scope schema';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'runs'
      AND column_name = 'scale' AND is_nullable = 'YES'
  ) THEN
    RAISE EXCEPTION '003 requires nullable runs.scale from 002 for dual-scale v3 runs';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint c
    WHERE c.conrelid = 'public.cases'::regclass AND c.contype IN ('p', 'u')
      AND (SELECT array_agg(a.attname::text ORDER BY k.ord)
           FROM unnest(c.conkey) WITH ORDINALITY AS k(attnum, ord)
           JOIN pg_attribute a
             ON a.attrelid = c.conrelid AND a.attnum = k.attnum
          ) = ARRAY['run_id', 'case_id']
  ) THEN
    RAISE EXCEPTION '003 requires UNIQUE(run_id, case_id) on public.cases from 002';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint c
    WHERE c.conrelid = 'public.transactions'::regclass AND c.contype IN ('p', 'u')
      AND (SELECT array_agg(a.attname::text ORDER BY k.ord)
           FROM unnest(c.conkey) WITH ORDINALITY AS k(attnum, ord)
           JOIN pg_attribute a
             ON a.attrelid = c.conrelid AND a.attnum = k.attnum
          ) = ARRAY['run_id', 'tx_id']
  ) THEN
    RAISE EXCEPTION '003 requires UNIQUE(run_id, tx_id) on public.transactions from 002';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = 'enforce_active_run'
      AND p.prosecdef = true
  ) THEN
    RAISE EXCEPTION '003 requires SECURITY DEFINER public.enforce_active_run() from 002';
  END IF;
  IF to_regclass('public.v_active_run') IS NULL
     OR to_regclass('public.v_detector_customers') IS NULL THEN
    RAISE EXCEPTION '003 requires v_active_run and v_detector_customers from 002';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger
    WHERE tgrelid = 'public.alerts'::regclass
      AND tgname = 'alerts_active_run_guard'
      AND NOT tgisinternal
  ) THEN
    RAISE EXCEPTION '003 requires alerts_active_run_guard from 002';
  END IF;
END
$precheck$;

ALTER TABLE public.runs
  ADD COLUMN IF NOT EXISTS is_legacy_no_snapshot boolean;

DO $legacy_precheck$
DECLARE
  v_ids text;
BEGIN
  SELECT string_agg(r.run_id::text, ', ' ORDER BY r.run_id)
  INTO v_ids
  FROM public.runs r
  WHERE r.config_snapshot IS NULL
    AND r.is_legacy_no_snapshot IS DISTINCT FROM true;

  IF v_ids IS NOT NULL THEN
    RAISE EXCEPTION
      '003 requires explicit legacy classification for NULL-snapshot run_ids: %. '
      'No rows were changed. Use a separately reviewed remediation migration first.',
      v_ids;
  END IF;
END
$legacy_precheck$;

-- Rebuild dependent views without CASCADE. Unexpected dependencies abort safely.
DROP VIEW IF EXISTS public.v_workload;
DROP VIEW IF EXISTS public.evaluation_units;
DROP VIEW IF EXISTS public.v_detector_windows;
DROP VIEW IF EXISTS public.v_detector_config;
DROP VIEW IF EXISTS public.run_evaluation_windows;
DROP VIEW IF EXISTS public.run_simulation_config;

-- Observable synthetic location catalog id. NULL is required for mobile/www.
-- NOT VALID grandfathers existing legacy rows while enforcing every new write.
ALTER TABLE public.transactions
  ADD COLUMN IF NOT EXISTS location_id bigint;

COMMENT ON COLUMN public.transactions.location_id IS
  'Nullable synthetic location_catalog id. NULL for mobile/www and permitted only in grandfathered legacy atm/branch rows; new atm/branch writes require a non-NULL id.';

ALTER TABLE public.transactions
  DROP CONSTRAINT IF EXISTS transactions_location_channel_ck;
ALTER TABLE public.transactions
  ADD CONSTRAINT transactions_location_channel_ck CHECK (
    (channel IN ('mobile', 'www') AND location_id IS NULL)
    OR
    (channel IN ('atm', 'branch') AND location_id IS NOT NULL)
  ) NOT VALID;

CREATE INDEX IF NOT EXISTS idx_transactions_run_account_location
  ON public.transactions (run_id, account_dst, location_id)
  WHERE location_id IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_transactions_run_src_account_location
  ON public.transactions (run_id, account_src, location_id)
  WHERE location_id IS NOT NULL;

-- Minimal case membership. UNIQUE(run_id, tx_id) prevents one transaction from
-- belonging to two cases. Legacy tx_labels.case_id is not automatically backfilled.
CREATE TABLE IF NOT EXISTS public.case_transactions (
  run_id bigint NOT NULL,
  case_id bigint NOT NULL,
  tx_id bigint NOT NULL,
  CONSTRAINT case_transactions_pkey PRIMARY KEY (run_id, case_id, tx_id),
  CONSTRAINT case_transactions_single_case UNIQUE (run_id, tx_id),
  CONSTRAINT case_transactions_run_case_fkey
    FOREIGN KEY (run_id, case_id)
    REFERENCES public.cases (run_id, case_id),
  CONSTRAINT case_transactions_run_tx_fkey
    FOREIGN KEY (run_id, tx_id)
    REFERENCES public.transactions (run_id, tx_id)
);

COMMENT ON TABLE public.case_transactions IS
  'Minimal run-scoped case membership. Loader INSERT/SELECT; evaluator SELECT only; detector no access.';
COMMENT ON COLUMN public.tx_labels.case_id IS
  'DEPRECATED for config_schema_version >= 3. New writes leave NULL and use case_transactions. Legacy values are not automatically migrated.';

-- Run metadata guard. INSERT requires explicit legacy classification. Version 3
-- experimental runs require a complete snapshot and dual-scale metadata. Old
-- non-NULL snapshots remain updatable as legacy without silent reclassification.
CREATE OR REPLACE FUNCTION public.enforce_run_metadata_v3()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, public
AS $function$
DECLARE
  v_version integer;
  v_population_scale numeric;
  v_transaction_scale numeric;
  v_detail_population numeric;
  v_detail_transaction numeric;
  v_sim jsonb;
  v_cal jsonb;
  v_purpose text;
  v_timezone text;
  v_window_start date;
  v_window_end date;
  v_days integer;
  v_window_days integer;
  v_evaluation_windows integer;
  v_calibration_days integer;
  v_validation_days integer;
  v_test_days integer;
  v_evasion_start integer;
  v_global_non_pl numeric;
  v_high_risk numeric;
  v_trader_external numeric;
  v_trader_non_pl numeric;
BEGIN
  v_version := COALESCE((NEW.config_snapshot->>'config_schema_version')::integer, 1);

  IF TG_OP = 'INSERT' THEN
    IF NEW.is_legacy_no_snapshot IS NULL THEN
      RAISE EXCEPTION 'explicit is_legacy_no_snapshot classification is required for new runs';
    END IF;
    IF NEW.is_legacy_no_snapshot = true THEN
      IF current_user <> 'postgres' THEN
        RAISE EXCEPTION 'new legacy-no-snapshot runs may be inserted only by postgres';
      END IF;
      IF NEW.config_snapshot IS NOT NULL THEN
        RAISE EXCEPTION 'a new legacy-no-snapshot run must have NULL config_snapshot';
      END IF;
      IF COALESCE(NEW.details_json->>'legacy_waiver', '') = '' THEN
        RAISE EXCEPTION 'legacy-no-snapshot run requires details_json.legacy_waiver';
      END IF;
      IF NEW.run_type <> 'legacy' OR NEW.scenario <> 'legacy' THEN
        RAISE EXCEPTION 'legacy-no-snapshot run requires run_type=legacy and scenario=legacy';
      END IF;
      RETURN NEW;
    END IF;
    IF NEW.config_snapshot IS NULL OR v_version <> 3 THEN
      RAISE EXCEPTION 'new experimental runs require a config_schema_version=3 snapshot';
    END IF;
  ELSIF v_version < 3 THEN
    IF NEW.config_snapshot IS NULL
       AND NEW.is_legacy_no_snapshot IS DISTINCT FROM true THEN
      RAISE EXCEPTION 'NULL-snapshot run % lacks explicit legacy classification', NEW.run_id;
    END IF;
    IF NEW.config_snapshot IS NULL
       AND COALESCE(NEW.details_json->>'legacy_waiver', '') = '' THEN
      RAISE EXCEPTION 'legacy-no-snapshot run % requires details_json.legacy_waiver', NEW.run_id;
    END IF;
    RETURN NEW;
  END IF;

  IF jsonb_typeof(NEW.config_snapshot) IS DISTINCT FROM 'object'
     OR jsonb_typeof(NEW.details_json) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'version 3 run % requires object config_snapshot and details_json', NEW.run_id;
  END IF;
  IF NEW.is_legacy_no_snapshot IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'version 3 experimental run % must set is_legacy_no_snapshot=false', NEW.run_id;
  END IF;
  IF NEW.config_snapshot IS NULL OR v_version <> 3 THEN
    RAISE EXCEPTION 'version 3 experimental run % requires config_schema_version=3 snapshot', NEW.run_id;
  END IF;
  IF NOT (NEW.config_snapshot ?& ARRAY[
    'simulation', 'thresholds', 'high_risk_countries', 'background_calibration'
  ]) THEN
    RAISE EXCEPTION 'version 3 run % lacks required top-level snapshot blocks', NEW.run_id;
  END IF;

  v_sim := NEW.config_snapshot->'simulation';
  v_cal := NEW.config_snapshot->'background_calibration';
  IF jsonb_typeof(v_sim) IS DISTINCT FROM 'object'
     OR jsonb_typeof(v_cal) IS DISTINCT FROM 'object'
     OR jsonb_typeof(NEW.config_snapshot->'thresholds') IS DISTINCT FROM 'object'
     OR jsonb_typeof(NEW.config_snapshot->'high_risk_countries') IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'version 3 run % requires object snapshot blocks', NEW.run_id;
  END IF;
  IF NOT (v_sim ?& ARRAY[
    'window_start', 'window_end', 'window_end_inclusive', 'seed_bg', 'timezone',
    'evaluation_windows', 'evaluation_window_days', 'phases',
    'benchmark_population_scale', 'benchmark_transaction_scale'
  ]) THEN
    RAISE EXCEPTION 'version 3 run % has an incomplete simulation snapshot', NEW.run_id;
  END IF;
  IF v_sim ? 'benchmark_purpose' THEN
    RAISE EXCEPTION 'version 3 run % must not contain legacy simulation.benchmark_purpose', NEW.run_id;
  END IF;
  IF (v_sim->>'window_end_inclusive')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'version 3 run % requires window_end_inclusive=true', NEW.run_id;
  END IF;
  IF NOT (v_sim->'phases' ?& ARRAY[
    'calibration_days', 'validation_days', 'test_days', 'evasion_start_day'
  ]) THEN
    RAISE EXCEPTION 'version 3 run % has incomplete simulation phases', NEW.run_id;
  END IF;
  IF NOT (NEW.config_snapshot->'thresholds' ?& ARRAY[
    'reference_eur_amount', 'eur_pln_rate', 'rate_date', 'rate_source',
    'rounding_rule', 'reference_threshold_pln'
  ]) THEN
    RAISE EXCEPTION 'version 3 run % has an incomplete thresholds snapshot', NEW.run_id;
  END IF;
  IF NOT (NEW.config_snapshot->'high_risk_countries' ?& ARRAY[
    'legal_basis', 'valid_as_of', 'snapshot_date', 'source', 'codes'
  ]) THEN
    RAISE EXCEPTION 'version 3 run % has an incomplete high_risk_countries snapshot', NEW.run_id;
  END IF;
  IF NOT (v_cal ?& ARRAY[
    'dormant_reactivation_rate', 'non_pl_transfer_blik_share',
    'high_risk_negative_transfer_blik_share', 'standard_non_pl_transfer_blik_share',
    'international_trader_external_share', 'international_trader_non_pl_share',
    'cash_business_sme_share', 'payment_aggregator_sme_share',
    'international_trader_sme_share', 'own_account_customer_share',
    'own_account_transfer_probability', 'travel_location_probability',
    'payment_aggregator_fanin_probability', 'payment_aggregator_max_incoming_per_day',
    'shell_max_transactions_per_day', 'shell_max_distinct_counterparties',
    'branch_location_id_start', 'branch_location_count',
    'atm_location_id_start', 'atm_location_count',
    'home_branch_min', 'home_branch_max', 'home_atm_min', 'home_atm_max',
    'excluded_local_hours', 'country_target_expected_abs_tolerance',
    'high_risk_target_expected_abs_tolerance'
  ]) THEN
    RAISE EXCEPTION 'version 3 run % has an incomplete background_calibration snapshot', NEW.run_id;
  END IF;
  IF jsonb_typeof(v_cal->'excluded_local_hours') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'version 3 run % requires excluded_local_hours array', NEW.run_id;
  END IF;

  IF COALESCE((NEW.details_json->>'config_schema_version')::integer, 0) <> 3 THEN
    RAISE EXCEPTION 'run % details_json.config_schema_version must equal 3', NEW.run_id;
  END IF;
  v_purpose := NEW.details_json->>'run_purpose';
  IF v_purpose IS NULL OR v_purpose NOT IN ('calibration', 'performance_benchmark') THEN
    RAISE EXCEPTION 'run % has invalid details_json.run_purpose', NEW.run_id;
  END IF;
  IF NEW.is_benchmark IS DISTINCT FROM (v_purpose = 'performance_benchmark') THEN
    RAISE EXCEPTION 'run % is_benchmark must agree with details_json.run_purpose', NEW.run_id;
  END IF;
  IF NEW.run_type = 'background' AND NEW.scenario IS DISTINCT FROM 'background' THEN
    RAISE EXCEPTION 'background run % must keep scenario=background; use details_json.run_purpose for purpose', NEW.run_id;
  END IF;
  IF NEW.scenario IS NULL OR btrim(NEW.scenario) = '' THEN
    RAISE EXCEPTION 'version 3 run % requires a non-empty scenario', NEW.run_id;
  END IF;
  IF NEW.scale IS NOT NULL THEN
    RAISE EXCEPTION 'version 3 run % must keep legacy runs.scale NULL and use dual scales', NEW.run_id;
  END IF;

  v_population_scale := (v_sim->>'benchmark_population_scale')::numeric;
  v_transaction_scale := (v_sim->>'benchmark_transaction_scale')::numeric;
  v_detail_population := (NEW.details_json->>'population_scale')::numeric;
  v_detail_transaction := (NEW.details_json->>'transaction_scale')::numeric;
  IF v_population_scale IS NULL OR v_population_scale <= 0 OR v_population_scale > 1
     OR v_transaction_scale IS NULL OR v_transaction_scale <= 0 OR v_transaction_scale > 1 THEN
    RAISE EXCEPTION 'run % requires dual scales in (0, 1] in config_snapshot', NEW.run_id;
  END IF;
  IF v_detail_population IS DISTINCT FROM v_population_scale
     OR v_detail_transaction IS DISTINCT FROM v_transaction_scale THEN
    RAISE EXCEPTION 'run % details_json scales must match config_snapshot', NEW.run_id;
  END IF;
  IF (v_sim->>'seed_bg')::bigint IS DISTINCT FROM NEW.seed_bg THEN
    RAISE EXCEPTION 'run % seed_bg must match simulation.seed_bg', NEW.run_id;
  END IF;

  v_window_start := (v_sim->>'window_start')::date;
  v_window_end := (v_sim->>'window_end')::date;
  IF v_window_start IS NULL OR v_window_end IS NULL OR v_window_end < v_window_start THEN
    RAISE EXCEPTION 'run % has an invalid simulation window', NEW.run_id;
  END IF;
  v_days := v_window_end - v_window_start + 1;
  v_window_days := COALESCE((v_sim->>'evaluation_window_days')::integer, 0);
  v_evaluation_windows := COALESCE((v_sim->>'evaluation_windows')::integer, 0);
  v_calibration_days := COALESCE((v_sim->'phases'->>'calibration_days')::integer, 0);
  v_validation_days := COALESCE((v_sim->'phases'->>'validation_days')::integer, 0);
  v_test_days := COALESCE((v_sim->'phases'->>'test_days')::integer, 0);
  v_evasion_start := COALESCE((v_sim->'phases'->>'evasion_start_day')::integer, 0);
  IF v_window_days <= 0 OR v_evaluation_windows <= 0
     OR v_evaluation_windows <> (v_days + v_window_days - 1) / v_window_days THEN
    RAISE EXCEPTION 'run % evaluation windows do not cover its simulation window', NEW.run_id;
  END IF;
  IF v_calibration_days <= 0 OR v_validation_days <= 0 OR v_test_days <= 0
     OR v_calibration_days + v_validation_days + v_test_days <> v_days THEN
    RAISE EXCEPTION 'run % phase days must sum to its simulation window', NEW.run_id;
  END IF;
  IF v_evasion_start <> v_calibration_days + v_validation_days + 1 THEN
    RAISE EXCEPTION 'run % evasion_start_day must follow calibration and validation', NEW.run_id;
  END IF;
  v_timezone := NULLIF(btrim(v_sim->>'timezone'), '');
  IF v_timezone IS NULL OR NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_timezone_names z WHERE z.name = v_timezone
  ) THEN
    RAISE EXCEPTION 'run % has an invalid simulation timezone', NEW.run_id;
  END IF;

  IF COALESCE((NEW.config_snapshot->'thresholds'->>'reference_threshold_pln')::numeric, 0) <= 0 THEN
    RAISE EXCEPTION 'run % requires a positive reference_threshold_pln', NEW.run_id;
  END IF;
  IF NEW.config_snapshot->'thresholds' ? 'r2_threshold_pln'
     AND COALESCE((NEW.config_snapshot->'thresholds'->>'r2_threshold_pln')::numeric, 0) <= 0 THEN
    RAISE EXCEPTION 'run % requires a positive r2_threshold_pln when present', NEW.run_id;
  END IF;
  IF jsonb_typeof(NEW.config_snapshot->'high_risk_countries'->'codes') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'run % requires high_risk_countries.codes array', NEW.run_id;
  END IF;
  IF jsonb_array_length(NEW.config_snapshot->'high_risk_countries'->'codes') = 0 THEN
    RAISE EXCEPTION 'run % requires non-empty high_risk_countries.codes', NEW.run_id;
  END IF;

  v_global_non_pl := (v_cal->>'non_pl_transfer_blik_share')::numeric;
  v_high_risk := (v_cal->>'high_risk_negative_transfer_blik_share')::numeric;
  IF v_global_non_pl IS NULL OR v_high_risk IS NULL
     OR v_high_risk < 0 OR v_high_risk > v_global_non_pl OR v_global_non_pl > 1 THEN
    RAISE EXCEPTION 'run % has invalid global country shares', NEW.run_id;
  END IF;
  v_trader_external := (v_cal->>'international_trader_external_share')::numeric;
  v_trader_non_pl := (v_cal->>'international_trader_non_pl_share')::numeric;
  IF v_trader_external IS NULL OR v_trader_external <= 0 OR v_trader_external > 1
     OR v_trader_non_pl IS NULL OR v_trader_non_pl < 0
     OR v_trader_non_pl > v_trader_external OR v_high_risk > v_trader_non_pl THEN
    RAISE EXCEPTION 'run % has invalid international_trader country shares', NEW.run_id;
  END IF;
  IF COALESCE((v_cal->>'shell_max_distinct_counterparties')::integer, 0) NOT BETWEEN 1 AND 4 THEN
    RAISE EXCEPTION 'run % requires shell_max_distinct_counterparties in [1, 4]', NEW.run_id;
  END IF;

  IF NEW.config_hash IS NULL OR NEW.config_hash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'run % requires a lowercase SHA-256 config_hash', NEW.run_id;
  END IF;
  IF NEW.code_commit IS NULL OR NEW.code_commit !~ '^[0-9a-f]{40}$' THEN
    RAISE EXCEPTION 'run % requires a full lowercase code_commit SHA', NEW.run_id;
  END IF;
  IF NEW.generator_version IS NULL OR btrim(NEW.generator_version) = ''
     OR NEW.seed IS NULL OR NEW.seed_bg IS NULL THEN
    RAISE EXCEPTION 'run % requires generator_version, seed and seed_bg', NEW.run_id;
  END IF;
  IF NEW.details_json ? 'config_hash'
     AND NEW.details_json->>'config_hash' IS DISTINCT FROM NEW.config_hash THEN
    RAISE EXCEPTION 'run % details_json.config_hash must match runs.config_hash', NEW.run_id;
  END IF;
  IF NEW.details_json ? 'generator_version'
     AND NEW.details_json->>'generator_version' IS DISTINCT FROM NEW.generator_version THEN
    RAISE EXCEPTION 'run % details_json.generator_version must match runs.generator_version', NEW.run_id;
  END IF;
  IF NEW.status = 'succeeded' AND (
    NEW.background_hash IS NULL
    OR NEW.background_hash !~ '^[0-9a-f]{64}$'
    OR NEW.finished_at IS NULL
  ) THEN
    RAISE EXCEPTION 'succeeded version 3 run % requires background_hash and finished_at', NEW.run_id;
  END IF;

  RETURN NEW;
END
$function$;

-- Identity and scale metadata are immutable. Status, finished_at, is_active,
-- background_hash and non-identity details fields remain mutable for the loader.
CREATE OR REPLACE FUNCTION public.freeze_run_identity_v3()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog, public
AS $function$
BEGIN
  IF NEW.run_type IS DISTINCT FROM OLD.run_type
     OR NEW.seed IS DISTINCT FROM OLD.seed
     OR NEW.seed_bg IS DISTINCT FROM OLD.seed_bg
     OR NEW.prevalence IS DISTINCT FROM OLD.prevalence
     OR NEW.repetition IS DISTINCT FROM OLD.repetition
     OR NEW.scenario IS DISTINCT FROM OLD.scenario
     OR NEW.scale IS DISTINCT FROM OLD.scale
     OR NEW.is_benchmark IS DISTINCT FROM OLD.is_benchmark
     OR NEW.config_snapshot IS DISTINCT FROM OLD.config_snapshot
     OR NEW.config_hash IS DISTINCT FROM OLD.config_hash
     OR NEW.code_commit IS DISTINCT FROM OLD.code_commit
     OR NEW.generator_version IS DISTINCT FROM OLD.generator_version
     OR NEW.is_legacy_no_snapshot IS DISTINCT FROM OLD.is_legacy_no_snapshot
     OR NEW.started_at IS DISTINCT FROM OLD.started_at
     OR NEW.details_json->'population_scale' IS DISTINCT FROM OLD.details_json->'population_scale'
     OR NEW.details_json->'transaction_scale' IS DISTINCT FROM OLD.details_json->'transaction_scale'
     OR NEW.details_json->'run_purpose' IS DISTINCT FROM OLD.details_json->'run_purpose'
     OR NEW.details_json->'config_schema_version' IS DISTINCT FROM OLD.details_json->'config_schema_version' THEN
    RAISE EXCEPTION 'run identity, snapshot, scales and purpose are immutable for run_id %', OLD.run_id;
  END IF;
  RETURN NEW;
END
$function$;

DROP TRIGGER IF EXISTS runs_metadata_guard ON public.runs;
CREATE TRIGGER runs_metadata_guard
BEFORE INSERT OR UPDATE ON public.runs
FOR EACH ROW EXECUTE FUNCTION public.enforce_run_metadata_v3();

DROP TRIGGER IF EXISTS runs_freeze_identity ON public.runs;
CREATE TRIGGER runs_freeze_identity
BEFORE UPDATE ON public.runs
FOR EACH ROW EXECUTE FUNCTION public.freeze_run_identity_v3();

-- Deprecated tx_labels.case_id is rejected only for version 3 experimental runs.
-- Pre-003 snapshots and explicitly waived legacy runs remain readable/writable.
CREATE OR REPLACE FUNCTION public.enforce_tx_labels_case_id_v3()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $function$
DECLARE
  v_version integer;
  v_legacy boolean;
BEGIN
  IF NEW.case_id IS NULL THEN
    RETURN NEW;
  END IF;

  SELECT COALESCE((r.config_snapshot->>'config_schema_version')::integer, 1),
         r.is_legacy_no_snapshot
  INTO v_version, v_legacy
  FROM public.runs r
  WHERE r.run_id = NEW.run_id;

  IF FOUND AND v_version >= 3 AND v_legacy IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'tx_labels.case_id is deprecated for version 3 runs; use case_transactions and leave case_id NULL';
  END IF;
  RETURN NEW;
END
$function$;

DROP TRIGGER IF EXISTS tx_labels_case_id_v3_guard ON public.tx_labels;
CREATE TRIGGER tx_labels_case_id_v3_guard
BEFORE INSERT OR UPDATE ON public.tx_labels
FOR EACH ROW EXECUTE FUNCTION public.enforce_tx_labels_case_id_v3();

DROP TRIGGER IF EXISTS case_transactions_active_run_guard ON public.case_transactions;
CREATE TRIGGER case_transactions_active_run_guard
BEFORE INSERT OR UPDATE ON public.case_transactions
FOR EACH ROW EXECUTE FUNCTION public.enforce_active_run();

-- Per-run simulation source. Global config is selected only for an explicitly
-- waived NULL-snapshot legacy run. There is no ELSE fallback to global config.
CREATE VIEW public.run_simulation_config AS
SELECT
  r.run_id,
  r.is_active,
  r.is_legacy_no_snapshot,
  (COALESCE((r.config_snapshot->>'config_schema_version')::integer, 1) >= 3) AS is_v3,
  CASE
    WHEN r.config_snapshot IS NOT NULL THEN
      COALESCE(r.config_snapshot->'simulation', r.config_snapshot)
    WHEN r.is_legacy_no_snapshot = true THEN
      (SELECT c.value FROM public.config c WHERE c.key = 'simulation')
    ELSE NULL::jsonb
  END AS sim,
  r.config_snapshot
FROM public.runs r;

CREATE VIEW public.run_evaluation_windows AS
WITH sim AS (
  SELECT
    r.run_id,
    r.is_active,
    (r.sim->>'window_start')::date AS base_window_start,
    (r.sim->>'window_end')::date AS base_window_end,
    CASE WHEN r.is_v3 THEN (r.sim->>'evaluation_windows')::integer
         ELSE COALESCE((r.sim->>'evaluation_windows')::integer, 13) END AS evaluation_windows,
    CASE WHEN r.is_v3 THEN (r.sim->>'evaluation_window_days')::integer
         ELSE COALESCE((r.sim->>'evaluation_window_days')::integer, 7) END AS evaluation_window_days,
    CASE WHEN r.is_v3 THEN r.sim->>'timezone'
         ELSE COALESCE(r.sim->>'timezone', 'Europe/Warsaw') END AS timezone,
    CASE WHEN r.is_v3 THEN (r.sim->'phases'->>'calibration_days')::integer
         ELSE COALESCE((r.sim->'phases'->>'calibration_days')::integer, 30) END AS calibration_days,
    CASE WHEN r.is_v3 THEN (r.sim->'phases'->>'validation_days')::integer
         ELSE COALESCE((r.sim->'phases'->>'validation_days')::integer, 15) END AS validation_days,
    CASE WHEN r.is_v3 THEN (r.sim->'phases'->>'test_days')::integer
         ELSE COALESCE((r.sim->'phases'->>'test_days')::integer, 45) END AS test_days,
    CASE WHEN r.is_v3 THEN (r.sim->'phases'->>'evasion_start_day')::integer
         ELSE COALESCE((r.sim->'phases'->>'evasion_start_day')::integer, 46) END AS evasion_start_day
  FROM public.run_simulation_config r
  WHERE r.sim IS NOT NULL
), raw AS (
  SELECT
    s.*,
    (g.window_nr + 1) AS window_nr,
    (g.window_nr * s.evaluation_window_days + 1) AS start_day,
    LEAST(
      (g.window_nr + 1) * s.evaluation_window_days,
      (s.base_window_end - s.base_window_start + 1)
    ) AS end_day,
    (s.base_window_start + (g.window_nr * s.evaluation_window_days)) AS window_start,
    LEAST(
      s.base_window_start + ((g.window_nr + 1) * s.evaluation_window_days) - 1,
      s.base_window_end
    ) AS window_end
  FROM sim s
  CROSS JOIN LATERAL generate_series(0, s.evaluation_windows - 1) AS g(window_nr)
), flagged AS (
  SELECT
    r.*,
    (r.end_day - r.start_day + 1) AS days_in_window,
    ((r.end_day - r.start_day + 1) < r.evaluation_window_days) AS is_partial,
    (
      (r.start_day <= r.calibration_days AND r.end_day > r.calibration_days)
      OR
      (r.start_day <= r.calibration_days + r.validation_days
       AND r.end_day > r.calibration_days + r.validation_days)
    ) AS is_mixed_phase,
    (r.start_day < r.evasion_start_day AND r.end_day >= r.evasion_start_day)
      AS is_mixed_evasion
  FROM raw r
)
SELECT
  run_id,
  is_active,
  window_nr,
  start_day,
  end_day,
  window_start,
  window_end,
  (window_end + 1) AS window_end_exclusive,
  days_in_window,
  is_partial,
  CASE
    WHEN is_mixed_phase THEN 'mixed'
    WHEN end_day <= calibration_days THEN 'calibration'
    WHEN start_day > calibration_days + validation_days THEN 'test'
    ELSE 'validation'
  END AS phase,
  is_mixed_phase,
  is_mixed_evasion,
  (NOT is_partial AND NOT is_mixed_phase AND NOT is_mixed_evasion) AS is_primary,
  timezone
FROM flagged;

-- Account-window labels use both deprecated positive tx_labels and new case
-- membership. This keeps legacy labels readable without backfilling case_id.
CREATE VIEW public.evaluation_units AS
SELECT
  r.run_id,
  r.is_active,
  a.account_id,
  w.window_nr,
  w.window_start,
  w.window_end,
  w.window_end_exclusive,
  w.days_in_window,
  w.is_partial,
  w.phase,
  w.is_mixed_phase,
  w.is_mixed_evasion,
  w.is_primary,
  (
    EXISTS (
      SELECT 1
      FROM public.tx_labels l
      JOIN public.transactions t
        ON t.run_id = l.run_id AND t.tx_id = l.tx_id
      WHERE l.run_id = r.run_id
        AND l.is_laundering = true
        AND (t.account_src = a.account_id OR t.account_dst = a.account_id)
        AND t.occurred_at >= (w.window_start::timestamp AT TIME ZONE w.timezone)
        AND t.occurred_at <  (w.window_end_exclusive::timestamp AT TIME ZONE w.timezone)
    )
    OR EXISTS (
      SELECT 1
      FROM public.case_transactions ct
      JOIN public.transactions t
        ON t.run_id = ct.run_id AND t.tx_id = ct.tx_id
      WHERE ct.run_id = r.run_id
        AND (t.account_src = a.account_id OR t.account_dst = a.account_id)
        AND t.occurred_at >= (w.window_start::timestamp AT TIME ZONE w.timezone)
        AND t.occurred_at <  (w.window_end_exclusive::timestamp AT TIME ZONE w.timezone)
    )
  )::integer AS label
FROM public.runs r
JOIN public.accounts a ON a.run_id = r.run_id
JOIN public.run_evaluation_windows w ON w.run_id = r.run_id;

-- Existing unmatched alert rows are preserved and explicitly flagged. New
-- unmatched writes are rejected by the trigger below.
CREATE VIEW public.v_workload AS
SELECT
  a.run_id,
  a.engine,
  a.window_start,
  w.window_nr,
  w.phase,
  w.is_partial,
  w.is_primary,
  (w.window_start IS NULL) AS is_unmatched_window,
  count(*) AS alerts,
  count(DISTINCT a.investigation_id) AS investigations
FROM public.alerts a
LEFT JOIN public.run_evaluation_windows w
  ON w.run_id = a.run_id
 AND w.window_start = a.window_start
GROUP BY
  a.run_id,
  a.engine,
  a.window_start,
  w.window_nr,
  w.phase,
  w.is_partial,
  w.is_primary,
  w.window_start;

CREATE OR REPLACE FUNCTION public.enforce_alert_window_v3()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $function$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM public.run_evaluation_windows w
    WHERE w.run_id = NEW.run_id
      AND w.window_start = NEW.window_start
      AND w.is_active = true
  ) THEN
    RAISE EXCEPTION 'alert window % is outside the snapshot-derived windows for run_id %',
      NEW.window_start, NEW.run_id;
  END IF;
  RETURN NEW;
END
$function$;

DROP TRIGGER IF EXISTS alerts_window_boundary_guard ON public.alerts;
CREATE TRIGGER alerts_window_boundary_guard
BEFORE INSERT OR UPDATE ON public.alerts
FOR EACH ROW EXECUTE FUNCTION public.enforce_alert_window_v3();

-- Detector-safe active-run projections. No labels, case membership, provider
-- cohort tags or profile_json are exposed. Legacy rows do not fall back to a
-- global threshold or country list; unavailable legacy values remain NULL.
CREATE VIEW public.v_detector_config AS
SELECT
  r.run_id,
  (r.sim->>'window_start')::date AS window_start,
  (r.sim->>'window_end')::date AS window_end,
  CASE WHEN r.is_v3 THEN r.sim->>'timezone'
       ELSE COALESCE(r.sim->>'timezone', 'Europe/Warsaw') END AS timezone,
  CASE WHEN r.is_v3 THEN (r.sim->>'evaluation_windows')::integer
       ELSE COALESCE((r.sim->>'evaluation_windows')::integer, 13) END AS evaluation_windows,
  CASE WHEN r.is_v3 THEN (r.sim->>'evaluation_window_days')::integer
       ELSE COALESCE((r.sim->>'evaluation_window_days')::integer, 7) END AS evaluation_window_days,
  CASE WHEN r.is_v3 THEN (r.sim->'phases'->>'calibration_days')::integer
       ELSE COALESCE((r.sim->'phases'->>'calibration_days')::integer, 30) END AS calibration_days,
  CASE WHEN r.is_v3 THEN (r.sim->'phases'->>'validation_days')::integer
       ELSE COALESCE((r.sim->'phases'->>'validation_days')::integer, 15) END AS validation_days,
  CASE WHEN r.is_v3 THEN (r.sim->'phases'->>'test_days')::integer
       ELSE COALESCE((r.sim->'phases'->>'test_days')::integer, 45) END AS test_days,
  (r.config_snapshot->'thresholds'->>'reference_threshold_pln')::numeric
    AS reference_threshold_pln,
  COALESCE(
    (r.config_snapshot->'thresholds'->>'r2_threshold_pln')::numeric,
    (r.config_snapshot->'thresholds'->>'reference_threshold_pln')::numeric
  ) AS r2_threshold_pln,
  CASE
    WHEN jsonb_typeof(r.config_snapshot->'high_risk_countries'->'codes') = 'array'
    THEN ARRAY(
      SELECT jsonb_array_elements_text(r.config_snapshot->'high_risk_countries'->'codes')
    )
    ELSE NULL
  END AS high_risk_countries
FROM public.run_simulation_config r
WHERE r.is_active = true;

CREATE VIEW public.v_detector_windows AS
SELECT
  run_id,
  window_nr,
  window_start,
  window_end,
  window_end_exclusive,
  days_in_window,
  is_partial,
  phase,
  is_mixed_phase,
  timezone
FROM public.run_evaluation_windows
WHERE is_active = true;

-- Role boundaries and trigger execution paths are explicit. Group roles are
-- used by the real application logins through inheritance.
REVOKE ALL ON public.case_transactions FROM PUBLIC, detector;
GRANT SELECT, INSERT ON public.case_transactions TO loader;
GRANT SELECT ON public.case_transactions TO evaluator;

REVOKE ALL ON public.run_simulation_config, public.run_evaluation_windows
  FROM PUBLIC, detector, loader;
GRANT SELECT ON public.run_simulation_config, public.run_evaluation_windows
  TO loader, evaluator;

REVOKE ALL ON public.evaluation_units, public.v_workload FROM PUBLIC, detector, loader;
GRANT SELECT ON public.evaluation_units, public.v_workload TO evaluator;

REVOKE ALL ON public.v_detector_config, public.v_detector_windows,
  public.v_active_run, public.v_detector_customers FROM PUBLIC, loader;
GRANT SELECT ON public.v_detector_config, public.v_detector_windows,
  public.v_active_run, public.v_detector_customers TO detector;

REVOKE SELECT ON public.config, public.runs, public.customers FROM detector;
REVOKE ALL ON public.tx_labels, public.cases FROM detector;
GRANT SELECT ON public.v_detector_config, public.v_active_run,
  public.v_detector_windows, public.v_detector_customers TO detector;
GRANT SELECT ON public.accounts, public.transactions TO detector;
GRANT SELECT, INSERT ON public.alerts, public.investigations TO detector;

REVOKE ALL ON FUNCTION public.enforce_active_run() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.enforce_active_run() TO loader, detector, evaluator;
REVOKE ALL ON FUNCTION public.enforce_run_metadata_v3() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.enforce_run_metadata_v3() TO loader, evaluator;
REVOKE ALL ON FUNCTION public.freeze_run_identity_v3() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.freeze_run_identity_v3() TO loader, evaluator;
REVOKE ALL ON FUNCTION public.enforce_tx_labels_case_id_v3() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.enforce_tx_labels_case_id_v3() TO loader, evaluator;
REVOKE ALL ON FUNCTION public.enforce_alert_window_v3() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.enforce_alert_window_v3() TO detector;

ROLLBACK;
