-- AML-TM initial schema.
-- Run as postgres in Cloud SQL instance aml-db, database aml, via the Query editor.
-- All identifiers are English. Application users are created manually outside this migration.

BEGIN;

CREATE TABLE IF NOT EXISTS config (
  key TEXT PRIMARY KEY,
  value JSONB NOT NULL,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

INSERT INTO config (key, value)
VALUES ('simulation', jsonb_build_object(
  'window_start', '2026-10-03',
  'window_end', '2026-12-31',
  'seed_bg', 20261211,
  'evaluation_windows', 13,
  'phases', jsonb_build_object(
    'calibration_days', 30,
    'validation_days', 15,
    'test_days', 45,
    'evasion_start_day', 46
  )
))
ON CONFLICT (key) DO NOTHING;

CREATE TABLE IF NOT EXISTS customers (
  customer_id BIGSERIAL PRIMARY KEY,
  type TEXT NOT NULL CHECK (type IN ('person', 'company', 'shell')),
  segment TEXT NOT NULL,
  opened_at DATE NOT NULL,
  country TEXT NOT NULL DEFAULT 'PL',
  profile_json JSONB NOT NULL
);

CREATE TABLE IF NOT EXISTS accounts (
  account_id BIGSERIAL PRIMARY KEY,
  customer_id BIGINT NOT NULL REFERENCES customers (customer_id),
  currency TEXT NOT NULL DEFAULT 'PLN',
  opened_at DATE NOT NULL,
  dormant BOOLEAN NOT NULL DEFAULT FALSE
);

CREATE INDEX IF NOT EXISTS idx_accounts_customer_id ON accounts (customer_id);

CREATE TABLE IF NOT EXISTS transactions (
  tx_id BIGSERIAL PRIMARY KEY,
  occurred_at TIMESTAMPTZ NOT NULL,
  account_src BIGINT NOT NULL REFERENCES accounts (account_id),
  account_dst BIGINT REFERENCES accounts (account_id),
  country_dst TEXT,
  amount NUMERIC(18, 2) NOT NULL CHECK (amount >= 0),
  currency TEXT NOT NULL DEFAULT 'PLN',
  channel TEXT NOT NULL CHECK (channel IN ('mobile', 'www', 'atm', 'branch')),
  kind TEXT NOT NULL DEFAULT 'transfer' CHECK (kind IN ('transfer', 'blik', 'cash_deposit', 'cash_withdrawal'))
);

CREATE INDEX IF NOT EXISTS idx_transactions_occurred_at ON transactions (occurred_at);
CREATE INDEX IF NOT EXISTS idx_transactions_account_src_occurred_at ON transactions (account_src, occurred_at);
CREATE INDEX IF NOT EXISTS idx_transactions_account_dst_occurred_at ON transactions (account_dst, occurred_at);

CREATE TABLE IF NOT EXISTS cases (
  case_id BIGSERIAL PRIMARY KEY,
  typology TEXT NOT NULL CHECK (typology IN ('T1', 'T2', 'T3', 'T4')),
  seed BIGINT NOT NULL,
  params_json JSONB NOT NULL,
  start_day INTEGER NOT NULL CHECK (start_day BETWEEN 1 AND 90),
  end_day INTEGER NOT NULL CHECK (end_day BETWEEN start_day AND 90)
);

CREATE TABLE IF NOT EXISTS tx_labels (
  tx_id BIGINT PRIMARY KEY REFERENCES transactions (tx_id),
  is_laundering BOOLEAN NOT NULL,
  typology TEXT CHECK (typology IN ('T1', 'T2', 'T3', 'T4')),
  case_id BIGINT REFERENCES cases (case_id)
);

CREATE INDEX IF NOT EXISTS idx_tx_labels_case_id ON tx_labels (case_id);

CREATE TABLE IF NOT EXISTS investigations (
  investigation_id BIGSERIAL PRIMARY KEY,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  rationale TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS alerts (
  alert_id BIGSERIAL PRIMARY KEY,
  engine TEXT NOT NULL CHECK (engine IN ('R', 'A', 'G', 'H1', 'H2a', 'H2b')),
  account_id BIGINT NOT NULL REFERENCES accounts (account_id),
  window_start DATE NOT NULL,
  score DOUBLE PRECISION NOT NULL CHECK (score >= 0),
  reason TEXT NOT NULL,
  investigation_id BIGINT REFERENCES investigations (investigation_id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_alerts_engine_window_start ON alerts (engine, window_start);
CREATE INDEX IF NOT EXISTS idx_alerts_account_window_start ON alerts (account_id, window_start);

CREATE TABLE IF NOT EXISTS runs (
  run_id BIGSERIAL PRIMARY KEY,
  run_type TEXT NOT NULL,
  seed BIGINT,
  prevalence NUMERIC(6, 4),
  started_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  finished_at TIMESTAMPTZ,
  status TEXT NOT NULL DEFAULT 'running' CHECK (status IN ('running', 'succeeded', 'failed')),
  details_json JSONB
);

CREATE TABLE IF NOT EXISTS metrics (
  metric_id BIGSERIAL PRIMARY KEY,
  run_id BIGINT NOT NULL REFERENCES runs (run_id),
  engine TEXT NOT NULL,
  window_start DATE NOT NULL,
  k INTEGER,
  budget_hours NUMERIC(6, 2),
  precision NUMERIC(6, 4),
  recall NUMERIC(6, 4),
  f1 NUMERIC(6, 4),
  case_recall NUMERIC(6, 4),
  case_coverage NUMERIC(6, 4),
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_metrics_run_engine_window_start ON metrics (run_id, engine, window_start);

CREATE OR REPLACE VIEW evaluation_units AS
WITH sim AS (
  SELECT (value ->> 'window_start')::date AS window_start
  FROM config
  WHERE key = 'simulation'
)
SELECT
  a.account_id,
  s.window_start + (w.window_nr * 7) AS window_start,
  EXISTS (
    SELECT 1
    FROM tx_labels l
    JOIN transactions t ON t.tx_id = l.tx_id
    WHERE l.is_laundering
      AND (t.account_src = a.account_id OR t.account_dst = a.account_id)
      AND t.occurred_at >= s.window_start + (w.window_nr * 7)
      AND t.occurred_at < s.window_start + ((w.window_nr + 1) * 7)
  )::INTEGER AS label
FROM accounts a
CROSS JOIN sim s
CROSS JOIN generate_series(0, 12) AS w (window_nr);

CREATE OR REPLACE VIEW v_metrics_engine AS
SELECT run_id, engine, window_start, k, budget_hours, precision, recall, f1, case_recall, case_coverage
FROM metrics;

CREATE OR REPLACE VIEW v_workload AS
SELECT engine, window_start, count(*) AS alerts, count(DISTINCT investigation_id) AS investigations
FROM alerts
GROUP BY engine, window_start;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'detector') THEN
    CREATE ROLE detector NOLOGIN;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'loader') THEN
    CREATE ROLE loader NOLOGIN;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'evaluator') THEN
    CREATE ROLE evaluator NOLOGIN;
  END IF;
END $$;

REVOKE ALL ON SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM PUBLIC;

GRANT USAGE ON SCHEMA public TO loader, detector, evaluator;
GRANT SELECT ON config TO detector, loader, evaluator;
GRANT SELECT ON customers, accounts, transactions, runs TO detector;
GRANT INSERT, SELECT ON alerts, investigations TO detector;
GRANT USAGE, SELECT ON SEQUENCE alerts_alert_id_seq, investigations_investigation_id_seq TO detector;
REVOKE ALL ON tx_labels, cases, metrics, evaluation_units, v_metrics_engine, v_workload FROM detector;

GRANT SELECT, INSERT ON customers, accounts, transactions, cases, tx_labels TO loader;
GRANT SELECT, INSERT, UPDATE ON runs TO loader;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO loader;
REVOKE ALL ON alerts, investigations, metrics, evaluation_units, v_metrics_engine, v_workload FROM loader;

GRANT SELECT ON ALL TABLES IN SCHEMA public TO evaluator;
GRANT INSERT, UPDATE, DELETE ON cases, tx_labels, runs, metrics TO evaluator;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO evaluator;

GRANT SELECT ON v_metrics_engine, v_workload TO evaluator;

COMMIT;
