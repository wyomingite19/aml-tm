# Run scope and evaluation windows (decision addendum, 2026-12-18)

This addendum removes ambiguities in the implementation guide before the background generator is implemented. Identifiers remain English; prose may be Polish in project documents.

## Frozen experimental choices

- Simulation window: **2026-10-03 through 2026-12-31 inclusive**, 90 calendar days.
- Evaluation: 13 nominal 7-day tumbling windows. Window 13 starts on day 85 (2026-12-26) and contains only days 85–90 (2026-12-26 through 2026-12-31), so it is explicitly marked `is_partial = true` and has `days_in_window = 6`.
- Phases remain days 1–30 calibration, 31–45 validation, 46–90 test. Evasion starts on day 46.
- A window is marked `is_mixed_phase` when it crosses a phase boundary and `is_mixed_evasion` when it contains both sides of the evasion boundary. Window 5 and window 7 are mixed-phase; window 7 is also mixed-evasion.
- Primary comparative analysis uses complete, phase-homogeneous, non-evasion-mixed windows (`is_primary = true`). A sensitivity analysis reports all windows, including partial and mixed windows. No window is silently discarded.
- Local calendar boundaries use **Europe/Warsaw**. `occurred_at` remains `timestamptz`; window start is inclusive and `window_end_exclusive` is exclusive.
- Prevalence denominator: **all accounts belonging to the run**, including dormant accounts, times all 13 evaluation windows. Prevalence is positive account-window units divided by all account-window units, not a transaction-level illicit ratio.
- `SCALE = 0.1` for the performance benchmark means full population (`population_scale = 1.0`) and 10% of transactions (`transaction_scale = 0.1`). It is a performance benchmark only, not a prevalence or detection-quality experiment.

## Run model

- Exactly one run may be active at a time. A partial unique index enforces this in PostgreSQL.
- Every run-scoped row carries `run_id`: `customers`, `accounts`, `transactions`, `cases`, `tx_labels`, `investigations`, and `alerts`. `metrics` already had it.
- Inserts and updates to run-scoped data are guarded by a trigger requiring an active run. Historical runs may remain for audit and metrics, but experimental queries must filter by `run_id`; views expose `run_id` and `is_active` where applicable.
- Before activating another run, archive the previous run's data and configuration outside Cloud SQL, then perform an explicit, reviewed cleanup as `postgres`. The migration itself never truncates or deletes data.
- `runs.seed` is the run/overlay seed. `runs.seed_bg` stores the background seed. Each experimental run also records `repetition`, `scenario`, `scale`, `is_benchmark`, `config_snapshot`, `config_hash`, `background_hash`, `code_commit`, and `generator_version`.
- A seed alone does not freeze a dataset. The immutable identity is the combination of code commit, generator version, configuration snapshot/hash, background seed, and background content hash.

## Transaction direction and validity

- `account_src` and `account_dst` are nullable, but at least one must be present. `country_src` is added for incoming external legs.
- Internal transfer/BLIK: both accounts are present and different.
- Outgoing external transfer: source account present, destination account null, `country_dst` required.
- Incoming external transfer: source account null, destination account present, `country_src` required.
- Cash deposit: source account null, destination account present; cash withdrawal: source account present, destination account null. Cash channels are `atm` or `branch`.
- Amounts must be greater than zero. Channel/kind combinations and window boundaries are checked by generator tests as well as database constraints where practical.

## Anti-leak access model

- `detector` no longer reads base `config`, `runs`, or `customers` tables. It receives only sanitized views: `v_detector_config`, `v_active_run`, `v_detector_windows`, and `v_detector_customers`.
- Sanitized views exclude seeds, prevalence, evasion metadata, run details/hashes, and `profile_json`. Customer profile features must later be exposed through reviewed point-in-time feature views, not through a future-containing JSON aggregate.
- `detector` retains read access to run-scoped `accounts` and `transactions`, and insert/select access to `alerts` and `investigations` for the active run.
- `loader` retains the input/ground-truth write role and still has no access to alerts, investigations, metrics, or evaluation outputs. `evaluator` remains the only role joining labels, engine outputs, and metrics.

## Background freeze gate

The current `populate.py` is only a compatibility smoke script, not the final background. Before the final `SEED_BG` is frozen, the background must include calibrated customer profiles, realistic channel/kind relationships, recurring activity, and legal lookalikes (cash-intensive businesses, payment aggregators, international transfers, and own-account transfers). T1–T4 overlays are implemented only after this gate and after migration `002` passes verification.

## Acceptance gate

1. Apply `infra/migrations/002_run_scope.sql` as `postgres` in a single transaction.
2. Run `infra/migrations/002_verify.sql` as `postgres`.
3. Confirm 13 windows, 90 total covered days, a 6-day partial window 13, mixed flags on windows 5 and 7, run-scoped columns, one-active-run enforcement, and sanitized detector privileges.
4. Only then revise and send the background-generator prompt. Do not run the old smoke script against experimental data.
