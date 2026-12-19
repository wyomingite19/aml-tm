# Migration 003 full transactional rollback rehearsal

STATUS: NOT RUN. Target only a new database named
`aml_tm_003_disposable_rollback` on `aml-db-003-rehearsal`, PostgreSQL 16, as
`postgres`. Never use production `aml`, the cloned reference `aml`, the fresh or
upgrade rehearsal databases, or any database containing production `run_id=2`.

The fresh path and the remediated upgrade path have passed. This is a separate
full-transaction rollback gate. It uses a new `001`/`002` baseline with direct
snapshot fixture run `9201`; it does not reuse or modify the upgrade fixtures.

## Reviewed files and hashes

The reviewed migration remains unchanged:

```text
84d90fea15348188a30109e9e5157bde74c71ba8945895d2b414c32499206fe7  003_overlay_ready.sql
```

The temporary copy was generated offline by replacing only the final
`COMMIT;\n` with `ROLLBACK;\n`. A unified diff contains exactly that one-line
replacement. Its SHA-256 is:

```text
4b749c8a44b1dab53e6b4f4a2f923ed4f684467745de13c2ef9c1d5eb7ab8a0c  003_overlay_rollback_TEMP.sql
```

New guarded scripts:

```text
3769dfcf83f7ad3e5ce5da9e55b8faf80f41cae37dc18ce6357979115f5bfe81  003_rollback_fixtures.sql
a3ad58bc714a73c418e5cde3a4489266baf41850cbe4773320ed47d515459135  003_rollback_before.sql
d917fa7977226916a489d8456c4fc2a0e45b285340532b4e2e93350bdbe23a5e  003_rollback_after.sql
```

The baseline files already used in the rehearsal have these reviewed hashes:

```text
3948b0b778f943d110bffac6a3f8d311dc062b8b90509878974e5e6e12206cdb  001_init.sql
d50a90bb884994d0e07e53ac9a4d46436cdd61820322ee2e50d8513b677b9d0c  002_run_scope.sql CRLF Cloud Shell form
d01b33f6ff02ced614eae3830bdacd64a04b9fb17184f73fed6f899f296808a7  002_run_scope.sql reviewed LF form
```

## 1. Create a new disposable database

Do not reuse an existing database. If the create command reports that the
database already exists, stop and choose a separately reviewed name rather than
running the fixtures against unknown state.

```bash
gcloud sql databases create aml_tm_003_disposable_rollback \
  --instance=aml-db-003-rehearsal \
  --project=aml-tm
```

Verify the file hashes in Cloud Shell before connecting:

```bash
sha256sum \
  /home/wyomingite19/001_init.sql \
  /home/wyomingite19/002_run_scope.sql \
  /home/wyomingite19/003_rollback_fixtures.sql \
  /home/wyomingite19/003_rollback_before.sql \
  /home/wyomingite19/003_rollback_after.sql \
  /home/wyomingite19/003_overlay_rollback_TEMP.sql
```

The `002` hash may be either documented line-ending form. Every other hash must
match the corresponding reviewed value above. Then connect:

```bash
gcloud sql connect aml-db-003-rehearsal \
  --project=aml-tm \
  --user=postgres \
  --database=aml_tm_003_disposable_rollback \
  --port=9470
```

## 2. Commit the 001/002 baseline and rollback fixtures

Confirm the connection before applying SQL:

```sql
SELECT current_database(), session_user;
```

Expected: `aml_tm_003_disposable_rollback` and `postgres`.

In psql, apply each whole file under `ON_ERROR_STOP`:

```sql
\pset pager off
\set ON_ERROR_STOP on
\i /home/wyomingite19/001_init.sql
\i /home/wyomingite19/002_run_scope.sql
\i /home/wyomingite19/003_rollback_fixtures.sql
```

Expected: `COMMIT` for `001`, `002` and the fixtures, followed by:

```text
003 rollback fixtures committed
```

The fixture result identifies direct run `9201`. Stop on any error.

## 3. Start a fresh session for the snapshot and temporary migration

Exit with `\q` and reconnect to the same rollback database using the connect
command above. The catalog snapshot, temporary migration and verification must
then run in one new psql session so the session-local comparison remains valid.

```sql
SELECT current_database(), session_user;
\pset pager off
\set ON_ERROR_STOP on
\i /home/wyomingite19/003_rollback_before.sql
\i /home/wyomingite19/003_overlay_rollback_TEMP.sql
\i /home/wyomingite19/003_rollback_after.sql
```

Expected sequence:

1. The connection identity is the rollback database and `postgres`.
2. `003_rollback_before.sql` returns `catalog_rows_captured` with a positive
   count.
3. The temporary migration executes its DDL and ends with `ROLLBACK`, not
   `COMMIT`.
4. `003_rollback_after.sql` returns `DO`, a positive `catalog_rows_compared`
   count, and:

```text
003 full transactional rollback catalog and fixture verification passed
```

The before/after comparison covers public-schema relations, columns,
constraints, routines, triggers, rules, policies, sequence definitions,
ownership, comments, relation/column/routine/schema/database ACLs and default
ACLs. It uses session-local objects only. The after script also checks the
committed run `9201`, every fixture row, the 13 baseline windows and config
sentinel values.

If the temporary migration returns `COMMIT`, the test failed. If any statement
errors, stop and preserve the complete output. If the prompt is aborted, run
`ROLLBACK;` and `\q`; do not continue to the after script.

## 4. Independent read-back and temporary-file cleanup

After the success message, exit with `\q`. This removes the session-local
snapshot objects. Reconnect to the same database and run:

```sql
SELECT
  to_regclass('public.case_transactions') AS case_transactions,
  to_regclass('public.run_evaluation_windows') AS run_windows,
  to_regprocedure('public.enforce_run_metadata_v3()') AS metadata_function,
  (SELECT count(*) FROM information_schema.columns
   WHERE table_schema = 'public'
     AND ((table_name = 'runs' AND column_name = 'is_legacy_no_snapshot')
       OR (table_name = 'transactions' AND column_name = 'location_id'))
  ) AS new_003_columns,
  (SELECT count(*) FROM public.runs) AS runs,
  (SELECT count(*) FROM public.customers) AS customers,
  (SELECT count(*) FROM public.accounts) AS accounts,
  (SELECT count(*) FROM public.transactions) AS transactions,
  (SELECT count(*) FROM public.cases) AS cases,
  (SELECT count(*) FROM public.tx_labels) AS tx_labels,
  (SELECT count(*) FROM public.investigations) AS investigations,
  (SELECT count(*) FROM public.alerts) AS alerts,
  (SELECT count(*) FROM public.metrics) AS metrics,
  (SELECT count(*) FROM public.evaluation_windows) AS global_windows,
  (SELECT is_active FROM public.runs WHERE run_id = 9201) AS direct_run_active;
```

Expected: the first three values are NULL, `new_003_columns=0`, fixture counts
are `1,1,1,1,1,1,1,1`, `metrics=0`, `global_windows=13`, and
`direct_run_active=t`.

Only after both verification stages pass, delete the temporary migration copy
from Cloud Shell. Do not delete or modify the reviewed `003_overlay_ready.sql`.
If the test failed, preserve the temporary copy and complete output for review.

```bash
rm /home/wyomingite19/003_overlay_rollback_TEMP.sql
```

Record the exact output and hashes in the verification log. Real temporary
application-login tests and separately authorized benchmarks remain later gates.
