# Databricks notebook source
# MAGIC %md
# MAGIC # D8: Evaluator empty-run check
# MAGIC
# MAGIC Runs after `d8_end_to_end_skeleton.py` as **thesis_eval** (role
# MAGIC `evaluator`). Verifies the persisted alert-investigation link, workload
# MAGIC visibility, and empty ground truth. It then inserts one zero-metric row
# MAGIC inside a transaction and rolls it back, proving the metrics write path
# MAGIC without leaving test data behind.
# MAGIC
# MAGIC Run on cluster `aml-dev`. Use the `D8_IDS` output from the detector notebook.

# COMMAND ----------

# MAGIC %pip install 'psycopg[binary]>=3.2,<4'

# COMMAND ----------

import psycopg
from psycopg.rows import dict_row

dbutils.widgets.text("db_host", "34.116.133.72", "Cloud SQL public IP")
dbutils.widgets.text("db_password", "", "thesis_eval (evaluator) password")
dbutils.widgets.text("run_id", "", "D8 active background run_id")
dbutils.widgets.text("alert_id", "", "D8 probe alert_id")

DB_HOST = dbutils.widgets.get("db_host")
DB_PASSWORD = dbutils.widgets.get("db_password")
RUN_ID_TEXT = dbutils.widgets.get("run_id")
ALERT_ID_TEXT = dbutils.widgets.get("alert_id")
assert DB_PASSWORD, "Set the db_password widget before running."
assert RUN_ID_TEXT and ALERT_ID_TEXT, "Set both run_id and alert_id widgets."
RUN_ID = int(RUN_ID_TEXT)
ALERT_ID = int(ALERT_ID_TEXT)
assert RUN_ID > 0 and ALERT_ID > 0, "run_id and alert_id must be positive"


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


print("Config ready for Cloud SQL database aml as thesis_eval (evaluator).")

# COMMAND ----------

# MAGIC %md
# MAGIC ## 1. Alert, investigation, workload, and empty-label checks

# COMMAND ----------

with connect("thesis_eval", DB_PASSWORD) as conn:
    with conn.cursor() as cur:
        cur.execute("SELECT 1 AS ok")
        assert cur.fetchone()["ok"] == 1, "SELECT 1 failed"
        print("CONNECT OK as thesis_eval (evaluator)")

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
        alert_rows = cur.fetchall()
        assert len(alert_rows) == 1, "D8 alert-investigation row not found"
        alert = alert_rows[0]
        assert int(alert["run_id"]) == RUN_ID, "alert_id belongs to another run"
        assert alert["engine"] == "R"
        assert alert["reason"].startswith("d8-skeleton:")
        assert alert["rationale"].startswith("d8-skeleton:")
        WINDOW_START = alert["window_start"]
        print(f"ALERT LINK OK: alert_id={ALERT_ID}, run_id={RUN_ID}")

        cur.execute(
            "SELECT count(*) AS units, COALESCE(sum(label), 0) AS positives "
            "FROM evaluation_units WHERE run_id = %s",
            (RUN_ID,),
        )
        units = cur.fetchone()
        cur.execute("SELECT count(*) AS n FROM accounts WHERE run_id = %s", (RUN_ID,))
        account_count = int(cur.fetchone()["n"])
        cur.execute("SELECT count(*) AS n FROM evaluation_windows")
        window_count = int(cur.fetchone()["n"])
        assert int(units["units"]) == account_count * window_count, (
            "evaluation_units does not cover every account-window for this run"
        )
        assert int(units["positives"]) == 0, (
            "D8 empty-run check requires a background run without positive labels"
        )

        cur.execute("SELECT count(*) AS n FROM cases WHERE run_id = %s", (RUN_ID,))
        case_count = int(cur.fetchone()["n"])
        assert case_count == 0, "D8 empty-run check requires no cases"

        cur.execute(
            "SELECT alerts, investigations FROM v_workload "
            "WHERE run_id = %s AND engine = 'R' AND window_start = %s",
            (RUN_ID, WINDOW_START),
        )
        workload_rows = cur.fetchall()
        assert len(workload_rows) == 1, "Expected one v_workload row for the probe"
        workload = workload_rows[0]
        assert int(workload["alerts"]) == 1, "Expected exactly one probe alert"
        assert int(workload["investigations"]) == 1, (
            "Expected exactly one linked probe investigation"
        )

        cur.execute(
            """
            SELECT count(*) AS tp
            FROM alerts a
            JOIN evaluation_units eu
              ON eu.run_id = a.run_id
             AND eu.account_id = a.account_id
             AND eu.window_start = a.window_start
            WHERE a.alert_id = %s AND eu.label = 1
            """,
            (ALERT_ID,),
        )
        tp = int(cur.fetchone()["tp"])
        assert tp == 0, "Empty ground truth produced an unexpected true positive"

        K = 100
        cur.execute(
            "SELECT count(*) AS n FROM metrics "
            "WHERE run_id = %s AND engine = 'R' AND window_start = %s AND k = %s",
            (RUN_ID, WINDOW_START, K),
        )
        assert int(cur.fetchone()["n"]) == 0, (
            "Metrics already exist for this run/engine/window/K; "
            "use a clean run before the D8 dry-run"
        )

print(
    f"WORKLOAD OK: alerts={workload['alerts']}, "
    f"investigations={workload['investigations']}, "
    f"evaluation_units={units['units']}, positives={units['positives']}"
)

# COMMAND ----------

# MAGIC %md
# MAGIC ## 2. Zero-metric calculation and transactional write dry-run
# MAGIC
# MAGIC With no positive labels and no cases, TP and all reported metrics are zero.
# MAGIC The insert is visible through `v_metrics_engine` inside the transaction,
# MAGIC then rolled back. PostgreSQL may consume the sequence value; no row remains.

# COMMAND ----------

alert_count = int(workload["alerts"])
positive_count = int(units["positives"])
precision_denominator = min(K, alert_count)
precision = tp / precision_denominator if precision_denominator else 0.0
recall = tp / max(1, positive_count)
f1 = 2 * precision * recall / (precision + recall) if precision + recall else 0.0
case_recall = 0.0
case_coverage = 0.0

conn = connect("thesis_eval", DB_PASSWORD)
try:
    with conn.cursor() as cur:
        cur.execute(
            """
            INSERT INTO metrics (
              run_id, engine, window_start, k, budget_hours,
              precision, recall, f1, case_recall, case_coverage
            )
            VALUES (%s, 'R', CAST(%s AS date), %s, NULL, %s, %s, %s, %s, %s)
            RETURNING metric_id
            """,
            (
                RUN_ID,
                WINDOW_START,
                K,
                precision,
                recall,
                f1,
                case_recall,
                case_coverage,
            ),
        )
        metric_id = int(cur.fetchone()["metric_id"])

        cur.execute(
            """
            SELECT precision, recall, f1, case_recall, case_coverage
            FROM v_metrics_engine
            WHERE run_id = %s AND engine = 'R' AND window_start = %s AND k = %s
            """,
            (RUN_ID, WINDOW_START, K),
        )
        metric_rows = cur.fetchall()
        assert len(metric_rows) == 1, "Inserted metric is not visible through the view"
        measured = metric_rows[0]
        for key, expected in [
            ("precision", precision),
            ("recall", recall),
            ("f1", f1),
            ("case_recall", case_recall),
            ("case_coverage", case_coverage),
        ]:
            assert abs(float(measured[key]) - expected) < 1e-9, (
                f"Metric mismatch for {key}: {measured[key]} != {expected}"
            )

    print(
        f"METRICS DRY-RUN OK: metric_id={metric_id}, "
        f"P={precision:.4f}, R={recall:.4f}, F1={f1:.4f}; rolling back"
    )
finally:
    conn.rollback()
    conn.close()

# COMMAND ----------

# MAGIC %md
# MAGIC ## 3. Verify that rollback left the store unchanged

# COMMAND ----------

with connect("thesis_eval", DB_PASSWORD) as conn:
    with conn.cursor() as cur:
        cur.execute(
            "SELECT count(*) AS n FROM metrics "
            "WHERE run_id = %s AND engine = 'R' AND window_start = %s AND k = %s",
            (RUN_ID, WINDOW_START, K),
        )
        remaining = int(cur.fetchone()["n"])

assert remaining == 0, "Metrics dry-run row persisted after rollback"
print(
    f"D8 EVALUATOR CHAIN OK: run_id={RUN_ID}, alert_id={ALERT_ID}, "
    "metrics rollback verified"
)
