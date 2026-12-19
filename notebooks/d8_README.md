# D8 runbook: end-to-end skeleton

## Scope and acceptance

D8 uses the existing active, succeeded background run. It does not generate new
transactions, labels, or cases.

The milestone passes when all of these are true:

1. `detector` reads the active run through `v_active_run` and evaluates one
   account-window probe over the full background.
2. One investigation and one linked alert commit atomically and can be read back
   as `detector`.
3. Every detector anti-leak check fails specifically with SQLSTATE `42501`.
4. `evaluator` sees one alert and one investigation in `v_workload`, full
   account-window coverage, and zero positive labels.
5. The evaluator metrics insert is visible through `v_metrics_engine` and then
   rolled back. No metrics row persists.

## 1. Publish and statically validate

1. **Environment: GitHub Desktop, repository `aml-tm`.** Review and select only
   `notebooks/d8_end_to_end_skeleton.py`,
   `notebooks/d8_evaluator_empty_run.py`, `notebooks/d8_README.md`, and the
   updated `.github/workflows/schema.yml`. Commit them to `main` with the message
   `D8: end-to-end skeleton`, then click **Push origin**. Do not stage unrelated
   changes or use terminal Git commands.
2. **Environment: GitHub Actions, workflow `schema`.** Confirm that the generator
   tests, migration verification, and Python compilation steps are green. The
   workflow now compiles both D8 notebooks as static syntax validation; this is
   not a substitute for the cloud run below.

## 2. Run the detector chain

1. **Environment: Databricks workspace `aml-tm-ws`, cluster `aml-dev`.** Update
   the Git folder or import `notebooks/d8_end_to_end_skeleton.py`, attach the
   notebook to `aml-dev`, set `db_host`, then run all cells. The notebook reads
   the detector password from scope `aml-tm`, key `thesis_db_password`; create
   that key once through Databricks UI/SDK before the first run. Do not paste
   the password into chat, source code, or widgets.
2. **Environment: same Databricks notebook.** Confirm `CONNECT OK`, `WRITE OK`,
   the persisted read-back, and `ANTI-LEAK OK`. Save the printed `D8_IDS` values:
   `run_id`, `alert_id`, `investigation_id`, and `window_start`.
3. **Environment: same Databricks notebook.** If the probe guard reports existing
   D8 rows, stop. Clean up the earlier probe using the exact-ID procedure below
   before rerunning; do not deactivate the background run.

## 3. Run the evaluator empty-run check

1. **Environment: Databricks workspace `aml-tm-ws`, cluster `aml-dev`.** Open
   `notebooks/d8_evaluator_empty_run.py`, attach it to `aml-dev`, set `db_host`,
   `run_id`, and `alert_id`, then run all cells. The notebook reads the evaluator
   password from scope `aml-tm`, key `thesis_eval_db_password`. Do not paste the
   password into chat, source code, or widgets.
2. **Environment: same Databricks notebook.** Confirm `ALERT LINK OK`,
   `WORKLOAD OK`, `METRICS DRY-RUN OK`, and `D8 EVALUATOR CHAIN OK`. The metrics
   transaction is rolled back deliberately. A consumed `metric_id` sequence value
   is expected and harmless; the verification query must return zero remaining
   metrics rows.

## 4. If the database connection fails

1. **Environment: Databricks `aml-dev` web terminal.** Run
   `curl -s https://checkip.amazonaws.com` and record the cluster egress IP.
   In a notebook cell, use `%sh curl -s https://checkip.amazonaws.com` instead.
   A psycopg timeout can mean that this IP is missing from the Cloud SQL
   authorized networks.
2. **Environment: gcloud or Cloud Shell.** Compare that IP with the authorized
   networks on `aml-db`. If a patch is needed, pass the complete new list and
   preserve every existing entry; the patch replaces the whole list. Retest from
   the same cluster before changing any notebook code.

## 5. Remove the probe rows

1. **Environment: Cloud SQL Studio, instance `aml-db`, database `aml`, user
   `postgres`.** Replace `<RUN_ID>` and run this read-only check first:

   ```sql
   SELECT a.alert_id, a.investigation_id, a.run_id,
          a.account_id, a.window_start
   FROM alerts a
   JOIN investigations i
     ON i.run_id = a.run_id
    AND i.investigation_id = a.investigation_id
   WHERE a.run_id = <RUN_ID>
     AND a.reason LIKE 'd8-skeleton:%'
     AND i.rationale LIKE 'd8-skeleton:%';
   ```

   Require exactly one row and save all five values. If the query returns zero
   or multiple rows, stop and inspect instead of deleting.

2. **Environment: same Cloud SQL Studio connection.** Replace every placeholder
   with the saved values, then run the deletes without committing yet. The alert
   must be deleted before its investigation because of the foreign key.

   ```sql
   BEGIN;

   DELETE FROM alerts
   WHERE alert_id = <ALERT_ID>
     AND investigation_id = <INVESTIGATION_ID>
     AND run_id = <RUN_ID>
     AND account_id = <ACCOUNT_ID>
     AND window_start = DATE '<WINDOW_START>'
     AND reason LIKE 'd8-skeleton:%'
   RETURNING alert_id;

   DELETE FROM investigations
   WHERE investigation_id = <INVESTIGATION_ID>
     AND run_id = <RUN_ID>
     AND rationale LIKE 'd8-skeleton:%'
   RETURNING investigation_id;
   ```

   Each `RETURNING` clause must return exactly one expected ID. Only then run
   `COMMIT;`; otherwise run `ROLLBACK;` and stop.

3. **Environment: Cloud SQL Studio, same connection.** Confirm both counts are
   zero. Do not truncate or deactivate the background run or its data.

   ```sql
   SELECT count(*) AS remaining_probe_alerts
   FROM alerts
   WHERE reason LIKE 'd8-skeleton:%';

   SELECT count(*) AS remaining_probe_investigations
   FROM investigations
   WHERE rationale LIKE 'd8-skeleton:%';
   ```

## 6. Close the milestone

1. **Environment: Databricks Account Usage Dashboard.** Record the DBU
   consumption for the D8 session in the project verification log and terminate
   `aml-dev` if no further run is planned.
2. **Environment: project verification log.** Append the actual run IDs, candidate
   account-window, row counts, anti-leak result, metrics rollback result, cleanup
   counts, and any cluster egress/IP issue. Only then mark D8 closed.
