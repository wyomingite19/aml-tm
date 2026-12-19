# Migration 003 upgrade-path rehearsal (disposable)

STATUS: reconstruction 2026-12-19 from the verification log. The original
`003_upgrade_bundle_v1.tar.gz` artifacts are lost; these scripts are a fresh
reconstruction, not the reviewed originals. All runtime results are NOT RUN
for these bytes. Do not treat the 2026-12-19 runtime PASS evidence as covering
this reconstruction.

Target only the disposable database `aml_tm_003_disposable_upgrade` on
`aml-db-003-rehearsal`, PostgreSQL 16, as `postgres`. Never use production
`aml`, the cloned reference `aml`, or any database containing production
`run_id=2`.

## Stage order (stop on any error)

1. Create the database and apply the baseline:
   `gcloud sql databases create aml_tm_003_disposable_upgrade --instance=aml-db-003-rehearsal --project=aml-tm`
   then, in one psql session (`ON_ERROR_STOP on`):
   ```sql
   \i 001_init.sql
   \i 002_run_scope.sql
   \i 003_upgrade_fixtures.sql
   ```
   Expected: `COMMIT` for 001, 002 and the fixtures, then
   `003 upgrade fixtures committed` with runs 9101 (direct v3 snapshot) and
   9102 (unclassified NULL snapshot).

2. In a SEPARATE psql session, apply `003_overlay_ready.sql`. Expected: the
   migration aborts at the legacy precheck with an error listing run 9102
   only. The session enters aborted-transaction state; exit with `\q`.
   Do not run anything else in that session.

3. In a new session, run `003_upgrade_after_denial.sql`. Expected:
   `003 upgrade denial rollback verified; remediation remains separate`.

4. Run `003_upgrade_remediate.sql`. Expected: `DO`, `BEGIN`, `ALTER TABLE`,
   `DO`, `COMMIT`, then
   `003 disposable fixture remediation committed for run_id 9102 only`.
   Never rerun this script; its guard requires the column to be absent.

5. In a fresh session, confirm the remediated run states:
   `SELECT run_id, config_snapshot IS NOT NULL AS has_snapshot,
           is_legacy_no_snapshot,
           details_json->>'legacy_waiver' AS waiver
    FROM public.runs ORDER BY run_id;`
   Expected: 9101 has_snapshot=t, NULL classification, NULL waiver;
   9102 has_snapshot=f, classification=t, waiver present.

6. Apply `003_overlay_ready.sql` again, then `003_verify.sql`. Expected:
   `COMMIT`, then `003 catalog verification passed; behavioral tests remain
   separate`.

7. Run `003_upgrade_verify.sql`. Expected:
   `003 upgrade legacy, fallback, location and unmatched-window checks passed`.

8. Run the full disposable behavioral suite
   `003_disposable.sql` (hash-matched copy of the reviewed original) and its
   preserved-fixture read-back. Expected:
   `003 disposable behavioral tests passed on PostgreSQL 16` plus `ROLLBACK`.

## Notes

- The expected denial in stage 2 comes from run 9102 being unclassified; the
  remediation classifies only that run with the fixture-only waiver.
- The upgraded-schema disposable run in stage 8 preserves both runs and every
  fixture row; run 9101 is active again afterwards.
- Record every stage's output and these files' hashes in the verification log.
  Real application-login tests and benchmarks remain separate gates.
