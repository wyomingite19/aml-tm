# Generator skeleton

`populate.py` is a **compatibility smoke test**, not the calibrated background generator. It uses the `thesis_loader` role, reads the `simulation` row from `config`, and inserts one explicitly active `generator_smoke` run with customers, accounts, and transactions. Laundering cases and `tx_labels` are intentionally not implemented yet.

`background.py` is the **calibrated background generator** (milestone D5). See the next section.

## Schema prerequisite

Apply `infra/migrations/002_run_scope.sql` as `postgres` before running these scripts. Then run `infra/migrations/002_verify.sql`. Migration `002` adds mandatory `run_id` scope, active-run guards, explicit transaction direction, Europe/Warsaw evaluation windows, and sanitized detector views. Its precheck refuses to run if run-scoped tables contain rows; it does not delete data.

The old unscoped insert statements are intentionally incompatible with `002`: they cannot silently contaminate an experimental run.

## Background generator (D5, `background.py`, `background-002`)

Generates the legitimate background only: customers, accounts and transactions. Laundering typologies (T1–T4), `cases` and `tx_labels` come in a later milestone; this script never writes them.

- Population at `--scale 1.0`: ~17,000 persons, ~1,700 SMEs, 50–100 shell companies; ~1.25 accounts per person, 1–3 per SME.
- Transactions: 17,000–22,000/day at full scale (calibrated to the ING baseline), channel mix mobile 60 / www 20 / atm 10 / branch 10; cash operations only via atm/branch, blik only mobile/www, per the `002` direction CHECK.
- Lognormal amount distributions per owner type and kind; 8% of transfers/blik leave to an external account, 4% arrive from one (mostly PL, a few foreign jurisdictions).
- `customers.profile_json` carries pre-calibrated aggregates (median monthly turnover, amount distribution, channel mix, counterparties, employer, recurring charges); `accounts.dormant` marks ~4–8% of person/SME accounts. History before the window exists only as these attributes, never as backfilled transactions.
- Deterministic: one `numpy` PCG64 generator seeded from `config.simulation.seed_bg`, fixed generation order. The same code, config and `--scale` always produce the same dataset; `runs.background_hash` is a SHA-256 over a canonical serialization that deliberately excludes database-assigned ids.
- Hash compatibility (`background-002`): database runs map database-assigned account ids back to ordinal positions before hashing. Insert values still use database ids, so `--dry-run` and a DB run with the same code, config and scale produce comparable hashes.
- Progress: during a DB load, a message is printed after every 5,000-transaction flush and after the final batch.
- Guards: refuses to run when `transactions` already contain rows or when another run is active. The whole load is one transaction: on failure everything rolls back, including the `runs` row.

### Run

Same environment variables as `populate.py` (`AML_DB_HOST`, `AML_DB_PASSWORD`, optional `AML_DB_NAME`, `AML_DB_USER`, `AML_DB_SSLMODE`). Run from an allowlisted network such as the `aml-dev` cluster:

```bash
python -m pip install -r requirements.txt
python background.py --scale 0.1   # default: config benchmark_transaction_scale
```

A database-free sanity check that prints counts, channel mix and the background hash:

```bash
python background.py --dry-run --scale 0.1
```

### Tests

`tests/test_background.py` covers determinism (hash equality and seed sensitivity), window bounds, channel mix, the `002` direction constraints, daily volume range, profile structure, DB-id/hash equivalence and flush progress logging. No database needed. Run from the repo root with `python -m pytest tests -q` (requires `numpy`).

## Required environment variables

- `AML_DB_HOST`: public IP or hostname of `aml-db`
- `AML_DB_PASSWORD`: password for `thesis_loader`

Optional:

- `AML_DB_NAME` (default `aml`)
- `AML_DB_USER` (default `thesis_loader`)
- `AML_DB_SSLMODE` (default `require`)

Do not commit passwords or put them in this repository.

Only one run can be active. Both scripts refuse to start while another run is active. Before another run, archive the previous data and configuration, then explicitly deactivate and clean up the old run as `postgres`; do not use an unreviewed `TRUNCATE` as part of normal generation. Smoke and benchmark runs are not prevalence, detection-quality, or performance-benchmark results.

See `infra/design/run-scope.md` for the frozen window, prevalence, benchmark, reproducibility, and anti-leak decisions.
