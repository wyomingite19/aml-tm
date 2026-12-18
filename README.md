# aml-tm

AML-TM: comparison of AML detection methods on synthetic bank transaction data.

## Stack
- Cloud SQL PostgreSQL 16 (db-f1-micro, europe-central2), instance `aml-db`, database `aml`
- Databricks on GCP (workspace `aml-tm-ws`, europe-west3), cluster `aml-dev`
- Cloud Run functions + Cloud Scheduler as lightweight triggers
- Looker Studio for BI

## Layout
- `generator/`
- `features/`
- `engines/`
- `evaluation/`
- `infra/migrations/`
- `infra/design/`
- `notebooks/`
- `bi/`

## Conventions
- Identifiers in code are English.
- SQL migrations: `infra/migrations/NNN_<name>.sql`, run as `postgres` via the Query editor.
- Apply `002_run_scope.sql` before the compatibility smoke script; run `002_verify.sql` afterwards.
- Passwords and secrets stay out of the repo.
- Experimental choices and role boundaries are documented in `infra/design/run-scope.md`.
