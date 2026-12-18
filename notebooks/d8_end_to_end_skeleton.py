# Databricks notebook source
# MAGIC %md
# MAGIC # D8: End-to-end skeleton (detector)
# MAGIC
# MAGIC Proves the detector chain on the active background run:
# MAGIC 1. Connect to Cloud SQL `aml` as **thesis** (role `detector`).
# MAGIC 2. Read the active run through the sanitized `v_active_run` view.
# MAGIC 3. Apply one probe rule over all cash deposits, grouped by account-window.
# MAGIC 4. Write one investigation and one linked alert in a single transaction.
# MAGIC 5. Read both rows back and verify that ground truth stays inaccessible.
# MAGIC
# MAGIC Run on cluster `aml-dev`. The evaluator dry-run is in
# MAGIC `d8_evaluator_empty_run.py`. Cleanup instructions are in `d8_README.md`.

# COMMAND ----------

# MAGIC %pip install 'psycopg[binary]>=3.2,<4'

# COMMAND ----------

import psycopg
from psycopg.rows import dict_row

dbutils.widgets.text("db_host", "34.116.133.72", "Cloud SQL public IP")
dbutils.widgets.text("db_password", "", "thesis (detector) password")

DB_HOST = dbutils.widgets.get("db_host")
DB_PASSWORD = dbutils.widgets.get("db_password")
assert DB_PASSWORD, "Set the db_password widget before running."


def connect(user, password):
    return psycopg.connect(
        host=DB_HOST,
        dbname="aml",
        user=user,
        password=password,
        sslmode="require",
        connect_timeout=15,
        row_factory=dict_row,
    )


print("Config ready for Cloud SQL database aml as thesis (detector).")

# COMMAND ----------

# MAGIC %md
# MAGIC ## 1. Active run, probe guard, rule, and atomic write
# MAGIC
# MAGIC The probe selects the account-window with the most cash deposits across
# MAGIC the full active run. Aggregation stays in PostgreSQL; only one candidate
# MAGIC row returns to the notebook. The investigation and alert commit together.

# COMMAND ----------

with connect("thesis", DB_PASSWORD) as conn:
    with conn.cursor() as cur:
        cur.execute("SELECT 1 AS ok")
        assert cur.fetchone()["ok"] == 1, "SELECT 1 failed"
        print("CONNECT OK as thesis (detector)")

        cur.execute("SELECT run_id, status FROM v_active_run")
        active = cur.fetchall()
        assert len(active) == 1, f"Expected exactly one active run, got {len(active)}"
        assert active[0]["status"] == "succeeded", "Active run is not succeeded"
        ACTIVE_RUN_ID = int(active[0]["run_id"])
        print(f"Active run_id: {ACTIVE_RUN_ID}")

        cur.execute(
            "SELECT count(*) AS n FROM alerts "
            "WHERE run_id = %s AND reason LIKE %s",
            (ACTIVE_RUN_ID, "d8-skeleton:%"),
        )
        existing_alerts = int(cur.fetchone()["n"])
        cur.execute(
            "SELECT count(*) AS n FROM investigations "
            "WHERE run_id = %s AND rationale LIKE %s",
            (ACTIVE_RUN_ID, "d8-skeleton:%"),
        )
        existing_investigations = int(cur.fetchone()["n"])
        assert existing_alerts == 0 and existing_investigations == 0, (
            "D8 probe rows already exist for this run; clean up the previous "
            "probe before rerunning"
        )

        cur.execute(
            """
            SELECT
              t.account_dst AS account_id,
              w.window_start AS window_start,
              count(*) AS deposits,
              sum(t.amount) AS total
            FROM transactions t
            JOIN v_detector_windows w
              ON t.occurred_at >= (w.window_start::timestamp AT TIME ZONE w.timezone)
             AND t.occurred_at < (w.window_end_exclusive::timestamp AT TIME ZONE w.timezone)
            WHERE t.run_id = %s
              AND t.kind = 'cash_deposit'
              AND t.account_dst IS NOT NULL
            GROUP BY t.account_dst, w.window_start
            ORDER BY deposits DESC, total DESC, account_id ASC, window_start ASC
            LIMIT 1
            """,
            (ACTIVE_RUN_ID,),
        )
        candidate = cur.fetchone()
        assert candidate is not None, "No cash deposits found for the active run"

        account_id = int(candidate["account_id"])
        window_start = candidate["window_start"]
        deposits = int(candidate["deposits"])
        total = candidate["total"]
        reason = (
            f"d8-skeleton: max cash-deposit account-window "
            f"(deposits={deposits}, total={total}, window_start={window_start})"
        )
        rationale = (
            f"d8-skeleton: investigation for probe alert on account {account_id}, "
            f"window {window_start}"
        )
        print(
            f"Candidate: account={account_id}, window_start={window_start}, "
            f"deposits={deposits}, total={total}"
        )

        cur.execute(
            "INSERT INTO investigations (run_id, rationale) "
            "VALUES (%s, %s) RETURNING investigation_id",
            (ACTIVE_RUN_ID, rationale),
        )
        INVESTIGATION_ID = int(cur.fetchone()["investigation_id"])

        cur.execute(
            """
            INSERT INTO alerts (
              run_id, engine, account_id, window_start,
              score, reason, investigation_id
            )
            VALUES (%s, 'R', %s, CAST(%s AS date), %s, %s, %s)
            RETURNING alert_id
            """,
            (
                ACTIVE_RUN_ID,
                account_id,
                window_start,
                float(deposits),
                reason,
                INVESTIGATION_ID,
            ),
        )
        ALERT_ID = int(cur.fetchone()["alert_id"])

print(
    f"WRITE OK: run_id={ACTIVE_RUN_ID}, alert_id={ALERT_ID}, "
    f"investigation_id={INVESTIGATION_ID}"
)

# COMMAND ----------

# MAGIC %md
# MAGIC ## 2. Persisted read-back as detector

# COMMAND ----------

with connect("thesis", DB_PASSWORD) as conn:
    with conn.cursor() as cur:
        cur.execute(
            """
            SELECT
              a.alert_id, a.run_id, a.engine, a.account_id, a.window_start,
              a.score, a.reason, a.investigation_id, i.rationale
            FROM alerts a
            JOIN investigations i
              ON i.run_id = a.run_id
             AND i.investigation_id = a.investigation_id
            WHERE a.alert_id = %s
            """,
            (ALERT_ID,),
        )
        rows = cur.fetchall()

assert len(rows) == 1, f"Expected one persisted probe row, got {len(rows)}"
row = rows[0]
assert int(row["run_id"]) == ACTIVE_RUN_ID
assert int(row["investigation_id"]) == INVESTIGATION_ID
assert int(row["account_id"]) == account_id
assert row["window_start"] == window_start
assert row["reason"].startswith("d8-skeleton:")
assert row["rationale"].startswith("d8-skeleton:")
print(row)
print(
    f"D8_IDS run_id={ACTIVE_RUN_ID} alert_id={ALERT_ID} "
    f"investigation_id={INVESTIGATION_ID} window_start={window_start}"
)

# COMMAND ----------

# MAGIC %md
# MAGIC ## 3. Anti-leak verification
# MAGIC
# MAGIC Every check must fail specifically with SQLSTATE `42501` (insufficient
# MAGIC privilege). A network error or SQL syntax error does not count as a pass.

# COMMAND ----------


def expect_denied(cur, label, sql):
    try:
        cur.execute(sql)
    except psycopg.Error as exc:
        if exc.sqlstate != "42501":
            raise
        print(f"DENIED (42501) as expected: {label}")
    else:
        raise AssertionError(f"LEAK: {label} was permitted for detector")


conn = connect("thesis", DB_PASSWORD)
conn.autocommit = True
try:
    with conn.cursor() as cur:
        checks = [
            ("runs base table", "SELECT count(*) FROM runs"),
            ("config base table", "SELECT count(*) FROM config"),
            ("customers base table", "SELECT count(*) FROM customers"),
            ("tx_labels ground truth", "SELECT count(*) FROM tx_labels"),
            ("cases ground truth", "SELECT count(*) FROM cases"),
            ("metrics base table", "SELECT count(*) FROM metrics"),
            ("evaluation_windows", "SELECT count(*) FROM evaluation_windows"),
            ("evaluation_units", "SELECT count(*) FROM evaluation_units"),
            ("v_metrics_engine", "SELECT count(*) FROM v_metrics_engine"),
            ("v_workload", "SELECT count(*) FROM v_workload"),
        ]
        for label, sql in checks:
            expect_denied(cur, label, sql)

        # The impossible ID prevents deletion even if the grant is wrong.
        expect_denied(
            cur,
            "DELETE alerts",
            "DELETE FROM alerts WHERE alert_id = -1",
        )
finally:
    conn.close()

print("ANTI-LEAK OK: all detector denial checks returned SQLSTATE 42501")

# COMMAND ----------

# MAGIC %md
# MAGIC ## 4. Next step and cleanup
# MAGIC
# MAGIC Run `d8_evaluator_empty_run.py` as **thesis_eval** with the `run_id` and
# MAGIC `alert_id` printed above. After it passes, remove the probe alert and then
# MAGIC its investigation as **postgres** in Cloud SQL Studio. Use the exact-ID
# MAGIC statements in `d8_README.md`; do not deactivate or delete the background run.
