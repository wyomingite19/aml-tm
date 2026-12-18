-- 002_run_scope.sql
-- Apply once as postgres, in Cloud SQL Studio or another PostgreSQL client.
-- The precheck deliberately refuses to migrate non-empty run-scoped tables.
-- No TRUNCATE, DELETE, or data-destructive operation is performed here.

BEGIN;

DO $precheck$
BEGIN
  IF EXISTS (SELECT 1 FROM public.customers)
     OR EXISTS (SELECT 1 FROM public.accounts)
     OR EXISTS (SELECT 1 FROM public.transactions)
     OR EXISTS (SELECT 1 FROM public.cases)
     OR EXISTS (SELECT 1 FROM public.tx_labels)
     OR EXISTS (SELECT 1 FROM public.investigations)
     OR EXISTS (SELECT 1 FROM public.alerts) THEN
    RAISE EXCEPTION
      '002_run_scope requires empty run-scoped tables. Archive and explicitly clear existing rows before applying this migration; no data was changed.';
  END IF;
END
$precheck$;

-- Views are rebuilt because their column lists change.
DROP VIEW IF EXISTS public.v_workload;
DROP VIEW IF EXISTS public.evaluation_units;

-- Run identity and reproducibility metadata.
ALTER TABLE public.runs
  ADD COLUMN repetition integer,
  ADD COLUMN scenario text NOT NULL DEFAULT 'baseline',
  ADD COLUMN scale numeric(6,4),
  ADD COLUMN is_benchmark boolean NOT NULL DEFAULT false,
  ADD COLUMN is_active boolean NOT NULL DEFAULT false,
  ADD COLUMN seed_bg bigint,
  ADD COLUMN config_hash text,
  ADD COLUMN background_hash text,
  ADD COLUMN code_commit text,
  ADD COLUMN generator_version text,
  ADD COLUMN config_snapshot jsonb;

ALTER TABLE public.runs
  ADD CONSTRAINT runs_repetition_positive
    CHECK (repetition IS NULL OR repetition > 0),
  ADD CONSTRAINT runs_scale_positive
    CHECK (scale IS NULL OR scale > 0);

CREATE UNIQUE INDEX runs_single_active_idx
  ON public.runs (is_active)
  WHERE is_active = true;

-- Freeze the calendar and analysis policy in the existing simulation config.
UPDATE public.config
SET value = value || jsonb_build_object(
      'window_end_inclusive', true,
      'timezone', 'Europe/Warsaw',
      'evaluation_window_days', 7,
      'prevalence_denominator', 'all_accounts',
      'primary_window_policy', 'complete_homogeneous_non_evasion',
      'benchmark_population_scale', 1.0,
      'benchmark_transaction_scale', 0.1,
      'benchmark_purpose', 'performance_only'
    ),
    updated_at = now()
WHERE key = 'simulation';

-- Add run scope. The precheck guarantees that NOT NULL is safe here.
ALTER TABLE public.customers ADD COLUMN run_id bigint;
ALTER TABLE public.accounts ADD COLUMN run_id bigint;
ALTER TABLE public.transactions ADD COLUMN run_id bigint;
ALTER TABLE public.cases ADD COLUMN run_id bigint;
ALTER TABLE public.tx_labels ADD COLUMN run_id bigint;
ALTER TABLE public.investigations ADD COLUMN run_id bigint;
ALTER TABLE public.alerts ADD COLUMN run_id bigint;

ALTER TABLE public.customers ALTER COLUMN run_id SET NOT NULL;
ALTER TABLE public.accounts ALTER COLUMN run_id SET NOT NULL;
ALTER TABLE public.transactions ALTER COLUMN run_id SET NOT NULL;
ALTER TABLE public.cases ALTER COLUMN run_id SET NOT NULL;
ALTER TABLE public.tx_labels ALTER COLUMN run_id SET NOT NULL;
ALTER TABLE public.investigations ALTER COLUMN run_id SET NOT NULL;
ALTER TABLE public.alerts ALTER COLUMN run_id SET NOT NULL;

ALTER TABLE public.customers
  ADD CONSTRAINT customers_run_id_fkey
    FOREIGN KEY (run_id) REFERENCES public.runs(run_id),
  ADD CONSTRAINT customers_run_customer_key
    UNIQUE (run_id, customer_id);

ALTER TABLE public.accounts
  DROP CONSTRAINT IF EXISTS accounts_customer_id_fkey,
  ADD CONSTRAINT accounts_run_id_fkey
    FOREIGN KEY (run_id) REFERENCES public.runs(run_id),
  ADD CONSTRAINT accounts_run_customer_key
    UNIQUE (run_id, account_id),
  ADD CONSTRAINT accounts_run_customer_fkey
    FOREIGN KEY (run_id, customer_id)
    REFERENCES public.customers(run_id, customer_id);

ALTER TABLE public.cases
  ADD CONSTRAINT cases_run_id_fkey
    FOREIGN KEY (run_id) REFERENCES public.runs(run_id),
  ADD CONSTRAINT cases_run_case_key
    UNIQUE (run_id, case_id);

ALTER TABLE public.transactions
  DROP CONSTRAINT IF EXISTS transactions_account_src_fkey,
  DROP CONSTRAINT IF EXISTS transactions_account_dst_fkey,
  ADD COLUMN country_src text,
  ALTER COLUMN account_src DROP NOT NULL,
  ADD CONSTRAINT transactions_run_id_fkey
    FOREIGN KEY (run_id) REFERENCES public.runs(run_id),
  ADD CONSTRAINT transactions_run_tx_key
    UNIQUE (run_id, tx_id),
  ADD CONSTRAINT transactions_run_account_src_fkey
    FOREIGN KEY (run_id, account_src)
    REFERENCES public.accounts(run_id, account_id),
  ADD CONSTRAINT transactions_run_account_dst_fkey
    FOREIGN KEY (run_id, account_dst)
    REFERENCES public.accounts(run_id, account_id);

-- A transaction must have an observable bank account and must not be a self-loop.
ALTER TABLE public.transactions
  DROP CONSTRAINT IF EXISTS transactions_amount_check,
  ADD CONSTRAINT transactions_amount_positive CHECK (amount > 0),
  ADD CONSTRAINT transactions_endpoint_present
    CHECK (account_src IS NOT NULL OR account_dst IS NOT NULL),
  ADD CONSTRAINT transactions_no_self_loop
    CHECK (account_src IS NULL OR account_dst IS NULL OR account_src <> account_dst),
  ADD CONSTRAINT transactions_direction_valid CHECK (
    (
      kind = 'cash_deposit'
      AND account_src IS NULL
      AND account_dst IS NOT NULL
      AND channel IN ('atm', 'branch')
    )
    OR
    (
      kind = 'cash_withdrawal'
      AND account_src IS NOT NULL
      AND account_dst IS NULL
      AND channel IN ('atm', 'branch')
    )
    OR
    (
      kind = 'blik'
      AND channel IN ('mobile', 'www')
      AND (
        (account_src IS NOT NULL AND account_dst IS NOT NULL)
        OR
        (account_src IS NOT NULL AND account_dst IS NULL AND country_dst IS NOT NULL)
        OR
        (account_src IS NULL AND account_dst IS NOT NULL AND country_src IS NOT NULL)
      )
    )
    OR
    (
      kind = 'transfer'
      AND channel IN ('mobile', 'www', 'branch')
      AND (
        (account_src IS NOT NULL AND account_dst IS NOT NULL)
        OR
        (account_src IS NOT NULL AND account_dst IS NULL AND country_dst IS NOT NULL)
        OR
        (account_src IS NULL AND account_dst IS NOT NULL AND country_src IS NOT NULL)
      )
    )
  );

ALTER TABLE public.investigations
  ADD CONSTRAINT investigations_run_id_fkey
    FOREIGN KEY (run_id) REFERENCES public.runs(run_id),
  ADD CONSTRAINT investigations_run_investigation_key
    UNIQUE (run_id, investigation_id);

ALTER TABLE public.tx_labels
  DROP CONSTRAINT IF EXISTS tx_labels_tx_id_fkey,
  DROP CONSTRAINT IF EXISTS tx_labels_case_id_fkey,
  ADD CONSTRAINT tx_labels_run_id_fkey
    FOREIGN KEY (run_id) REFERENCES public.runs(run_id),
  ADD CONSTRAINT tx_labels_run_tx_fkey
    FOREIGN KEY (run_id, tx_id)
    REFERENCES public.transactions(run_id, tx_id),
  ADD CONSTRAINT tx_labels_run_case_fkey
    FOREIGN KEY (run_id, case_id)
    REFERENCES public.cases(run_id, case_id);

ALTER TABLE public.alerts
  DROP CONSTRAINT IF EXISTS alerts_account_id_fkey,
  DROP CONSTRAINT IF EXISTS alerts_investigation_id_fkey,
  ADD CONSTRAINT alerts_run_id_fkey
    FOREIGN KEY (run_id) REFERENCES public.runs(run_id),
  ADD CONSTRAINT alerts_run_account_fkey
    FOREIGN KEY (run_id, account_id)
    REFERENCES public.accounts(run_id, account_id),
  ADD CONSTRAINT alerts_run_investigation_fkey
    FOREIGN KEY (run_id, investigation_id)
    REFERENCES public.investigations(run_id, investigation_id);

-- SECURITY DEFINER is intentional: detector may write alerts without reading runs.
-- The function only reads the active flag for NEW.run_id and uses a fixed search path.
CREATE OR REPLACE FUNCTION public.enforce_active_run()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, public
AS $function$
DECLARE
  v_active boolean;
BEGIN
  SELECT r.is_active INTO v_active
  FROM public.runs r
  WHERE r.run_id = NEW.run_id;

  IF v_active IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'run_id % is not active', NEW.run_id;
  END IF;

  RETURN NEW;
END
$function$;

CREATE TRIGGER customers_active_run_guard
BEFORE INSERT OR UPDATE ON public.customers
FOR EACH ROW EXECUTE FUNCTION public.enforce_active_run();

CREATE TRIGGER accounts_active_run_guard
BEFORE INSERT OR UPDATE ON public.accounts
FOR EACH ROW EXECUTE FUNCTION public.enforce_active_run();

CREATE TRIGGER transactions_active_run_guard
BEFORE INSERT OR UPDATE ON public.transactions
FOR EACH ROW EXECUTE FUNCTION public.enforce_active_run();

CREATE TRIGGER cases_active_run_guard
BEFORE INSERT OR UPDATE ON public.cases
FOR EACH ROW EXECUTE FUNCTION public.enforce_active_run();

CREATE TRIGGER tx_labels_active_run_guard
BEFORE INSERT OR UPDATE ON public.tx_labels
FOR EACH ROW EXECUTE FUNCTION public.enforce_active_run();

CREATE TRIGGER investigations_active_run_guard
BEFORE INSERT OR UPDATE ON public.investigations
FOR EACH ROW EXECUTE FUNCTION public.enforce_active_run();

CREATE TRIGGER alerts_active_run_guard
BEFORE INSERT OR UPDATE ON public.alerts
FOR EACH ROW EXECUTE FUNCTION public.enforce_active_run();

-- Window metadata is derived from config, not from a hard-coded 13-row series.
CREATE VIEW public.evaluation_windows AS
WITH sim AS (
  SELECT
    (value->>'window_start')::date AS base_window_start,
    (value->>'window_end')::date AS base_window_end,
    COALESCE((value->>'evaluation_windows')::integer, 13) AS evaluation_windows,
    COALESCE((value->>'evaluation_window_days')::integer, 7) AS evaluation_window_days,
    COALESCE(value->>'timezone', 'Europe/Warsaw') AS timezone,
    COALESCE((value->'phases'->>'calibration_days')::integer, 30) AS calibration_days,
    COALESCE((value->'phases'->>'validation_days')::integer, 15) AS validation_days,
    COALESCE((value->'phases'->>'test_days')::integer, 45) AS test_days,
    COALESCE((value->'phases'->>'evasion_start_day')::integer, 46) AS evasion_start_day
  FROM public.config
  WHERE key = 'simulation'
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

-- Labels are account-window level. Both endpoints and run_id are matched.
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
  EXISTS (
    SELECT 1
    FROM public.tx_labels l
    JOIN public.transactions t
      ON t.run_id = l.run_id
     AND t.tx_id = l.tx_id
    WHERE l.run_id = r.run_id
      AND l.is_laundering = true
      AND (t.account_src = a.account_id OR t.account_dst = a.account_id)
      AND t.occurred_at >= (w.window_start::timestamp AT TIME ZONE w.timezone)
      AND t.occurred_at <  (w.window_end_exclusive::timestamp AT TIME ZONE w.timezone)
  )::integer AS label
FROM public.runs r
JOIN public.accounts a ON a.run_id = r.run_id
CROSS JOIN public.evaluation_windows w;

CREATE VIEW public.v_workload AS
SELECT
  a.run_id,
  a.engine,
  a.window_start,
  w.window_nr,
  w.phase,
  w.is_partial,
  w.is_primary,
  count(*) AS alerts,
  count(DISTINCT a.investigation_id) AS investigations
FROM public.alerts a
LEFT JOIN public.evaluation_windows w ON w.window_start = a.window_start
GROUP BY
  a.run_id,
  a.engine,
  a.window_start,
  w.window_nr,
  w.phase,
  w.is_partial,
  w.is_primary;

-- Detector-safe projections. View ownership is postgres; base-table access is revoked below.
CREATE VIEW public.v_detector_config AS
SELECT
  (value->>'window_start')::date AS window_start,
  (value->>'window_end')::date AS window_end,
  COALESCE(value->>'timezone', 'Europe/Warsaw') AS timezone,
  COALESCE((value->>'evaluation_windows')::integer, 13) AS evaluation_windows,
  COALESCE((value->>'evaluation_window_days')::integer, 7) AS evaluation_window_days,
  COALESCE((value->'phases'->>'calibration_days')::integer, 30) AS calibration_days,
  COALESCE((value->'phases'->>'validation_days')::integer, 15) AS validation_days,
  COALESCE((value->'phases'->>'test_days')::integer, 45) AS test_days
FROM public.config
WHERE key = 'simulation';

CREATE VIEW public.v_active_run AS
SELECT run_id, status, is_active
FROM public.runs
WHERE is_active = true;

CREATE VIEW public.v_detector_windows AS
SELECT
  window_nr,
  window_start,
  window_end,
  window_end_exclusive,
  days_in_window,
  is_partial,
  phase,
  is_mixed_phase,
  timezone
FROM public.evaluation_windows;

CREATE VIEW public.v_detector_customers AS
SELECT run_id, customer_id, type, segment, opened_at, country
FROM public.customers;

-- Reapply role boundaries explicitly for newly created objects.
REVOKE SELECT ON public.config, public.runs, public.customers FROM detector;
REVOKE ALL ON public.evaluation_windows, public.evaluation_units,
  public.v_workload, public.v_metrics_engine FROM detector;

GRANT SELECT ON public.v_detector_config, public.v_active_run,
  public.v_detector_windows, public.v_detector_customers TO detector;
GRANT SELECT, INSERT ON public.alerts, public.investigations TO detector;
GRANT SELECT ON public.accounts, public.transactions TO detector;

GRANT SELECT ON public.evaluation_windows TO loader, evaluator;
GRANT SELECT ON ALL TABLES IN SCHEMA public TO evaluator;

REVOKE ALL ON public.alerts, public.investigations, public.metrics,
  public.evaluation_units, public.v_metrics_engine, public.v_workload FROM loader;

COMMIT;
