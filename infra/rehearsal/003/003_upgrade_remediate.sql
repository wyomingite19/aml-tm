-- 003_upgrade_remediate.sql
-- Fixture-only remediation on aml_tm_003_disposable_upgrade: adds the legacy
-- classification column and classifies ONLY NULL-snapshot run 9102 with an
-- explicit waiver. Run AFTER the expected 003 denial and its read-back, in the
-- same quiescent window, BEFORE rerunning 003_overlay_ready.sql.
-- Do not rerun this script: its guard requires the column to be absent.
-- STATUS: reconstruction 2026-12-19 from the verification log; runtime NOT RUN.

\set ON_ERROR_STOP on

DO $guard$
BEGIN
  IF current_database() <> 'aml_tm_003_disposable_upgrade' THEN
    RAISE EXCEPTION '003 upgrade remediation requires aml_tm_003_disposable_upgrade, not %', current_database();
  END IF;
  IF session_user <> 'postgres' OR current_user <> 'postgres' THEN
    RAISE EXCEPTION '003 upgrade remediation must start as postgres';
  END IF;
  IF current_setting('server_version_num')::integer < 160000
     OR current_setting('server_version_num')::integer >= 170000 THEN
    RAISE EXCEPTION '003 upgrade remediation targets PostgreSQL 16 exactly';
  END IF;
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'runs'
      AND column_name = 'is_legacy_no_snapshot'
  ) THEN
    RAISE EXCEPTION 'is_legacy_no_snapshot already exists; remediation was already applied';
  END IF;
  IF to_regclass('public.case_transactions') IS NOT NULL
     OR to_regprocedure('public.enforce_run_metadata_v3()') IS NOT NULL THEN
    RAISE EXCEPTION '003 objects already exist; remediation requires the denied-rollback state';
  END IF;
END
$guard$;

BEGIN;

ALTER TABLE public.runs
  ADD COLUMN is_legacy_no_snapshot boolean;

UPDATE public.runs
SET is_legacy_no_snapshot = true,
    details_json = details_json || jsonb_build_object(
      'legacy_waiver', 'disposable upgrade fixture only'
    )
WHERE run_id = 9102
  AND config_snapshot IS NULL
  AND is_legacy_no_snapshot IS NULL;

DO $assert$
BEGIN
  IF EXISTS (SELECT 1 FROM public.runs WHERE run_id = 9101 AND is_legacy_no_snapshot IS NOT NULL) THEN
    RAISE EXCEPTION 'run 9101 must retain NULL classification';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.runs
    WHERE run_id = 9102 AND is_legacy_no_snapshot = true
      AND details_json->>'legacy_waiver' = 'disposable upgrade fixture only'
  ) THEN
    RAISE EXCEPTION 'run 9102 was not classified with the fixture waiver';
  END IF;
END
$assert$;

COMMIT;

SELECT '003 disposable fixture remediation committed for run_id 9102 only' AS result;
