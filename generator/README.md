# Generator skeleton

`populate.py` is a **compatibility smoke test**, not the calibrated background generator. It uses the `thesis_loader` role, reads the `simulation` row from `config`, and inserts one explicitly active `generator_smoke` run with customers, accounts, and transactions. Laundering cases and `tx_labels` are intentionally not implemented.

`background.py` is the **calibrated background generator** (version `background-003`, v3 contract). See the next section.

## Schema prerequisite

Apply `infra/migrations/002_run_scope.sql`, then `infra/migrations/003_overlay_ready.sql` as `postgres`, and run the matching verifiers. `003` adds the v3 run contract (dual scales, config snapshots, immutability guards, `case_transactions`, `location_id`, run-scoped views). `background-003` inserts v3 runs and cannot run against a bare `002` schema.

## Background generator (`background.py`, `background-003`)

Generates the legitimate background only. Laundering typologies (T1-T4), `cases` and `tx_labels` are out of scope; this script never writes them.

- Dual scale: `--population-scale` and `--transaction-scale` are separate (defaults: config `benchmark_population_scale` = 1.0, `benchmark_transaction_scale` = 0.1). A single `--scale` is rejected as ambiguous. Both scales are recorded in `runs.config_snapshot` and `runs.details_json`; the legacy `runs.scale` column stays NULL.
- Temporal validity: no transaction before `accounts.opened_at`; dormant accounts generate no activity as src, dst or cash endpoint but stay in the prevalence denominator; `dormant_reactivation_rate` (5%) of dormant accounts get one legitimate reactivation with no activity before the reactivation date. The reactivation date is deterministic generation metadata (recoverable by identical regeneration) and is not a new accounts column.
- Six legal cohorts: standard, own_accounts (own-account transfers with probability `own_account_transfer_probability`, jointly sampled same-day pairs), cash_business (deposit-heavy), payment_aggregator (bounded fan-in), international_trader (external 50%, non-PL 19%), legal_spv (clean bounded SPVs: transfers only, at most one transaction per account per day, at most `shell_max_distinct_counterparties` in [1,4] distinct counterparties, no external legs). Cohort tags live only in `customers.profile_json.legal_cohort`, never in labels or detector-visible views.
- Country calibration: explicit non-PL share (1.5%) and negative high-risk share (0.1%) among transfer/BLIK, with cohort weights. Production reads the high-risk list from `config.high_risk_countries`; `DEFAULT_CONFIG` contains the reviewed dry-run snapshot.
- Locations: `location_id` only for atm/branch (NULL for mobile/www), home-location clustering per account (branch 1-3, atm 1-2 ids), and timestamps avoid the Europe/Warsaw DST fallback hour (2026-10-25 02:00-02:59) plus `excluded_local_hours`.
- Strict config validation: the effective v3 snapshot requires all blocks (`simulation`, `thresholds`, `high_risk_countries`, `background_calibration`) with every generation-critical key; legacy `simulation.benchmark_purpose` is rejected. Production reads the blocks from the `config` table; `--dry-run` uses documented defaults.
- Volume: 17,000-22,000 tx/day at full transaction scale; shortfalls from eligibility refusals are measured (`volume_metrics.attempts`) and strict by default (`--allow-shortfall` to record instead of fail).
- Runs insert per the 003 contract: `config_snapshot` (v3), `config_hash` (SHA-256 of the effective snapshot), `code_commit` (required, 40-hex via `AML_CODE_COMMIT` or `--code-commit`), `generator_version`, `is_legacy_no_snapshot=false`, `scenario='background'`, `details_json.run_purpose` in {calibration, performance_benchmark}; `is_benchmark` follows the purpose, never the scales.
- `background_hash` format `aml-tm-background-v3`: SHA-256 over canonical C|A|T lines using ordinal account positions. DB runs hash the same ordinal endpoints as `--dry-run`, then map them to database ids only for insertion, so identical code, config and scales produce comparable hashes.
- Deterministic: one numpy PCG64 generator seeded from `simulation.seed_bg`, fixed generation order.
- Progress: a message after every 5,000-transaction flush.
- Guards: refuses when `transactions` contain rows or another run is active; the whole load is one transaction.

### Reconstruction note (2026-12-19)

This `background-003` is a fresh reconstruction from the project verification log and the 003 v3 contract, not the original implementation. Recorded background-003 evidence (hash `9620f5e...`, counts 18,755/24,661/176,823, 27/27 tests) does not transfer. All offline tests and dry-runs must be regenerated before any `SEED_BG` freeze.

### Run

```bash
python -m pip install -r requirements.txt
python background.py --population-scale 1.0 --transaction-scale 0.1
python background.py --dry-run --population-scale 1.0 --transaction-scale 0.1
```

Environment: `AML_DB_HOST`, `AML_DB_PASSWORD`, `AML_CODE_COMMIT`; optional `AML_DB_NAME`, `AML_DB_USER`, `AML_DB_SSLMODE`, `AML_RUN_PURPOSE` (default `calibration`).

### Tests

`tests/test_background.py` (stdlib unittest; run `python tests/test_background.py`, requires `numpy`): config validation (missing blocks, legacy benchmark_purpose, shell bounds, country coherence), CLI scale handling, determinism and seed sensitivity, dual scales, DB-id offset invariance, temporal validity (pre-opening, dormancy, reactivations), cohorts (reconciliation, own-account pairs, SPV boundaries, employer), location/channel rules, home clustering, DST exclusion, external-leg direction, daily volume and shortfall modes, 11-column DB batch shape, purpose domain, positive Decimal amounts.

## Required environment variables

- `AML_DB_HOST`: public IP or hostname of `aml-db`
- `AML_DB_PASSWORD`: password for `thesis_loader`
- `AML_CODE_COMMIT`: 40-hex commit this build corresponds to

Do not commit passwords or put them in this repository.

Only one run can be active. Before another run, archive the previous data and configuration, then explicitly deactivate and clean up the old run as `postgres`. Smoke and background runs are not prevalence, detection-quality, or performance-benchmark results.

See `infra/design/run-scope.md` for the frozen window, prevalence, benchmark, reproducibility, and anti-leak decisions.
