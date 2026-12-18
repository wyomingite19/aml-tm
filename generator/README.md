# Generator skeleton

`populate.py` is a **compatibility smoke test**, not the calibrated background generator. It uses the `thesis_loader` role, reads the `simulation` row from `config`, and inserts one explicitly active `generator_smoke` run with customers, accounts, and transactions. Laundering cases and `tx_labels` are intentionally not implemented yet.

## Schema prerequisite

Apply `infra/migrations/002_run_scope.sql` as `postgres` before running this script. Then run `infra/migrations/002_verify.sql`. Migration `002` adds mandatory `run_id` scope, active-run guards, explicit transaction direction, Europe/Warsaw evaluation windows, and sanitized detector views. Its precheck refuses to run if run-scoped tables contain rows; it does not delete data.

The old unscoped insert statements are intentionally incompatible with `002`: they cannot silently contaminate an experimental run.

## Required environment variables

- `AML_DB_HOST`: public IP or hostname of `aml-db`
- `AML_DB_PASSWORD`: password for `thesis_loader`

Optional:

- `AML_DB_NAME` (default `aml`)
- `AML_DB_USER` (default `thesis_loader`)

Do not commit passwords or put them in this repository.

## Run

Run from an allowlisted network, such as the `aml-dev` Databricks cluster. An arbitrary home IP is not in the Cloud SQL authorized-networks list.

```bash
python -m pip install -r requirements.txt
python populate.py --customers 10 --transactions 50
```

Expected output ends with `run_id=<n>` and the inserted row counts. The script uses `seed_bg` from `config`, so repeated runs with the same code and arguments produce the same generated values, but they still insert new rows.

Only one run can be active. The smoke script refuses to start while another run is active. Before another run, archive the previous data and configuration, then explicitly deactivate and clean up the old run as `postgres`; do not use an unreviewed `TRUNCATE` as part of normal generation. Smoke runs are not prevalence, detection-quality, or performance-benchmark results.

See `infra/design/run-scope.md` for the frozen window, prevalence, benchmark, reproducibility, and anti-leak decisions.
