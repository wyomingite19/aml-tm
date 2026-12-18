# D6–D7 performance benchmark (10% sample)

Decision gate: does `db-f1-micro` carry the full-scale January campaign
(10x data; 3 overlays × ≥5 repetitions × 3 engines = 45 engine passes before
the engine window ends 2027-01-16), or do we escalate to `db-g1-small`?

## How to run

Environment: **Google Cloud — Cloud SQL Studio, database `aml`, as `postgres`**
(`thesis` / detector roles are intentionally not used for benchmarking; these
queries read nothing the anti-leak design protects, and `postgres` avoids
permission noise in EXPLAIN output).

1. Open `d6d7_benchmark.sql`.
2. Run S0 once, note the table sizes.
3. Run B1–B6 **one block per Run**, three times each (cold, warm, warm).
   Record every duration from the `Execution Time:` line of EXPLAIN ANALYZE.
   Studio runs one statement per Run, so each EXPLAIN block is one Run.
4. Fill the results template below and commit it next to this file as
   `d6d7_results.md`.

## Reading the results

- Use the **median of the last two (warm) runs** as the measured time.
- Extrapolate to full scale: volume scales ~10x. Hash-join/aggregate shapes
  scale roughly linearly below memory limits; window functions a bit worse.
  If warm time at 10% is T, budget ~10–15×T at 100%.
- B4 is the per-evaluation-pass cost; multiply by ~45 passes plus engine runs.
- B6 is the Looker Studio experience proxy; if it degrades badly at full
  scale, the fallback (per the frozen decisions) is a cached/aggregate
  report rather than live queries on raw tables.

## Decision criteria (agreed with the plan, update if numbers surprise)

Escalate to `db-g1-small` (≈4x price, still trivial vs credits) if ANY of:

- B1 or B3 at full scale projects above **60 s** per engine pass,
- B4 projects above **120 s** per evaluation pass,
- B1/B3 memory (BUFFERS shared write/temp blocks) suggests spilling to disk
  (`temp` blocks above ~100k at 10% means trouble at 100%),
- B6 point lookups regress above ~2 s.

Otherwise: stay on `db-f1-micro` and log the baseline. The decision is one-way
friendly (escalating later costs one benchmark re-run, not a migration).

## Results template (`d6d7_results.md`)

```markdown
# D6–D7 results — 2026-12-20, db-f1-micro, sample=10% (run_id=2)

| Query | cold (ms) | warm 1 (ms) | warm 2 (ms) | notes (temp blocks, rows) |
|-------|-----------|-------------|-------------|---------------------------|
| B1    |           |             |             |                           |
| B2    |           |             |             |                           |
| B3    |           |             |             |                           |
| B4    |           |             |             |                           |
| B5    |           |             |             |                           |
| B6    |           |             |             |                           |

Decision: [ db-f1-micro | db-g1-small ] — rationale:
```
