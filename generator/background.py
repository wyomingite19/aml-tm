#!/usr/bin/env python3
"""Calibrated background population generator for AML-TM (milestone D5).

Generates the legitimate background only: customers, accounts and
transactions. Laundering typologies (T1-T4), cases and tx_labels are
intentionally out of scope here.

Deterministic: every random draw comes from one numpy PCG64 generator
seeded from config.simulation.seed_bg, in a fixed generation order.
The same code, config and --scale always produce the same dataset and
the same background_hash. Database-assigned ids are deliberately not
part of the hash; ordinal positions are used instead.

Run as thesis_loader from an allowlisted network (such as the aml-dev
Databricks cluster). Refuses to run when transactions already contain
rows or when another run is active.
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import sys
import time
from dataclasses import dataclass
from decimal import Decimal
from zoneinfo import ZoneInfo

import numpy as np

GENERATOR_VERSION = "background-002"

# ---------------------------------------------------------------------------
# Full-scale calibration targets (scale = 1.0), per infra/design/run-scope.md.
# ---------------------------------------------------------------------------
PERSONS = 17_000
SMES = 1_700
SHELLS_MIN = 50
SHELLS_MAX = 100
TX_PER_DAY_MIN = 17_000
TX_PER_DAY_MAX = 22_000

CHANNELS = ("mobile", "www", "atm", "branch")
CHANNEL_MIX = np.array([0.60, 0.20, 0.10, 0.10])

# kind distribution conditional on channel (must respect the 002 CHECK
# constraints: cash only atm/branch, blik only mobile/www).
KIND_BY_CHANNEL = {
    "mobile": (("transfer", 0.60), ("blik", 0.40)),
    "www": (("transfer", 0.90), ("blik", 0.10)),
    "atm": (("cash_deposit", 0.50), ("cash_withdrawal", 0.50)),
    "branch": (("cash_deposit", 0.30), ("cash_withdrawal", 0.30), ("transfer", 0.40)),
}

# background transaction propensity per customer type
SEGMENT_TX_WEIGHT = {"person": 1.0, "company": 6.0, "shell": 15.0}

# lognormal amount parameters: (median PLN, sigma), keyed by customer type
AMOUNT_PARAMS = {
    ("person", "transfer"): (700.0, 1.2),
    ("company", "transfer"): (4000.0, 1.1),
    ("shell", "transfer"): (15000.0, 1.0),
    ("person", "blik"): (80.0, 0.9),
    ("company", "blik"): (300.0, 0.8),
    ("shell", "blik"): (1000.0, 0.8),
    ("cash", "cash_deposit"): (500.0, 1.0),
    ("cash", "cash_withdrawal"): (400.0, 1.0),
}

EXTERNAL_OUT = 0.08  # share of transfers/blik leaving to an external account
EXTERNAL_IN = 0.04    # share arriving from an external account
EXTERNAL_COUNTRIES = (
    ("PL", 0.88), ("DE", 0.04), ("US", 0.03), ("NL", 0.02), ("GB", 0.02), ("CH", 0.01),
)

HOUR_WEIGHTS = np.array(
    [0.4, 0.2, 0.1, 0.1, 0.2, 0.5, 1.2, 2.5, 4.0, 5.0, 5.0, 5.0,
     5.0, 5.0, 5.0, 5.0, 5.0, 4.5, 4.0, 3.5, 3.0, 2.5, 1.5, 0.8]
)
HOUR_WEIGHTS = HOUR_WEIGHTS / HOUR_WEIGHTS.sum()

EMPLOYERS = (
    "Baltic Logistics Sp. z o.o.", "Vistula Retail S.A.", "Tatra Foods Sp. z o.o.",
    "Mazuria Tourism Group", "Sanotech Medical Sp. z o.o.", "Northport Shipyard",
    "Amber Software Sp. z o.o.", "Silesia Metals S.A.", "Lublin Agro Cooperative",
    "Helios Energy Trading", "Pomerania Telecom", "Wawel Construction Sp. z o.o.",
    "Nida Furniture Works", "Delta Insurance Group", "Odra Chemicals Sp. z o.o.",
    "Tatra IT Services",
)
RECURRING_CATALOG = (
    ("Streaming subscription", 29.0, 49.0),
    ("Mobile subscription", 30.0, 80.0),
    ("Gym membership", 89.0, 149.0),
    ("Insurance premium", 120.0, 350.0),
    ("Utility payment", 100.0, 400.0),
)

# Mirrors config 'simulation' after migration 001/002; used by --dry-run only.
DEFAULT_SIM = {
    "window_start": "2026-10-03",
    "window_end": "2026-12-31",
    "seed_bg": 20261211,
    "timezone": "Europe/Warsaw",
    "benchmark_transaction_scale": 0.1,
}


@dataclass
class Customer:
    type: str            # 'person' | 'company' | 'shell'
    segment: str         # 'retail' | 'sme' | 'shell'
    opened_at: dt.date
    country: str
    profile_json: dict


@dataclass
class Account:
    customer_index: int  # position in the customers list
    currency: str
    opened_at: dt.date
    dormant: bool


@dataclass
class Tx:
    occurred_at: dt.datetime
    account_src: int | None
    account_dst: int | None
    country_src: str | None
    country_dst: str | None
    amount: Decimal
    currency: str
    channel: str
    kind: str


# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

def _draw(rng: np.random.Generator, table: tuple) -> object:
    values = [t[0] for t in table]
    weights = np.array([t[1] for t in table], dtype=float)
    return values[int(rng.choice(len(values), p=weights / weights.sum()))]


def _amount(rng: np.random.Generator, key: tuple) -> Decimal:
    median, sigma = AMOUNT_PARAMS[key]
    x = float(rng.lognormal(np.log(median), sigma))
    return Decimal(str(max(0.01, round(x, 2))))


def _channel_mix(rng: np.random.Generator) -> dict:
    weights = {c: w * (0.5 + float(rng.random())) for c, w in zip(CHANNELS, CHANNEL_MIX)}
    total = sum(weights.values())
    return {c: round(w / total, 4) for c, w in weights.items()}


# ---------------------------------------------------------------------------
# population generation
# ---------------------------------------------------------------------------

def generate_population(
    sim: dict, scale: float, rng: np.random.Generator
) -> tuple[list[Customer], list[Account]]:
    window_start = dt.date.fromisoformat(sim["window_start"])
    n_person = max(1, round(PERSONS * scale))
    n_sme = max(1, round(SMES * scale))
    n_shell = max(1, round(int(rng.integers(SHELLS_MIN, SHELLS_MAX + 1)) * scale))

    customers: list[Customer] = []
    for _ in range(n_person):
        customers.append(_person(rng, window_start))
    for _ in range(n_sme):
        customers.append(_company(rng, window_start))
    for _ in range(n_shell):
        customers.append(_shell(rng, window_start))

    accounts: list[Account] = []
    for idx, c in enumerate(customers):
        if c.type == "person":
            count = 1 if rng.random() < 0.75 else 2
        elif c.type == "company":
            count = int(rng.integers(1, 4))
        else:  # shell
            count = 1
        for _ in range(count):
            accounts.append(
                Account(
                    customer_index=idx,
                    currency="PLN",
                    opened_at=c.opened_at,
                    dormant=(
                        rng.random()
                        < {"person": 0.04, "company": 0.08, "shell": 0.0}[c.type]
                    ),
                )
            )
    return customers, accounts


def _person(rng: np.random.Generator, window_start: dt.date) -> Customer:
    if rng.random() < 0.05:
        opened = window_start + dt.timedelta(days=int(rng.integers(0, 45)))
    else:
        opened = window_start - dt.timedelta(days=int(rng.integers(30, 3650)))
    turnover = float(rng.lognormal(np.log(3500.0), 0.5))
    amount_median, amount_sigma = AMOUNT_PARAMS[("person", "transfer")]
    n_recurring = int(rng.integers(1, 4))
    picked = list(rng.choice(len(RECURRING_CATALOG), size=n_recurring, replace=False))
    recurring = [
        {
            "name": RECURRING_CATALOG[i][0],
            "day_of_month": int(rng.integers(1, 29)),
            "amount": round(float(RECURRING_CATALOG[i][1] + rng.random() * (RECURRING_CATALOG[i][2] - RECURRING_CATALOG[i][1])), 2),
        }
        for i in picked
    ]
    return Customer(
        type="person",
        segment="retail",
        opened_at=opened,
        country="PL",
        profile_json={
            "median_monthly_turnover": round(turnover, 2),
            "amount_distribution": {"median": amount_median, "sigma": amount_sigma},
            "channel_mix": _channel_mix(rng),
            "counterparties": int(rng.integers(5, 31)),
            "employer": str(_draw(rng, tuple((e, 1.0) for e in EMPLOYERS))),
            "recurring_charges": recurring,
        },
    )


def _company(rng: np.random.Generator, window_start: dt.date) -> Customer:
    if rng.random() < 0.05:
        opened = window_start + dt.timedelta(days=int(rng.integers(0, 45)))
    else:
        opened = window_start - dt.timedelta(days=int(rng.integers(365, 3650)))
    turnover = float(rng.lognormal(np.log(25000.0), 0.6))
    amount_median, amount_sigma = AMOUNT_PARAMS[("company", "transfer")]
    return Customer(
        type="company",
        segment="sme",
        opened_at=opened,
        country="PL",
        profile_json={
            "median_monthly_turnover": round(turnover, 2),
            "amount_distribution": {"median": amount_median, "sigma": amount_sigma},
            "channel_mix": _channel_mix(rng),
            "counterparties": int(rng.integers(20, 151)),
            "employer": None,
            "recurring_charges": [],
        },
    )


def _shell(rng: np.random.Generator, window_start: dt.date) -> Customer:
    opened = window_start - dt.timedelta(days=int(rng.integers(0, 61)))
    turnover = float(rng.lognormal(np.log(80000.0), 0.5))
    amount_median, amount_sigma = AMOUNT_PARAMS[("shell", "transfer")]
    return Customer(
        type="shell",
        segment="shell",
        opened_at=opened,
        country="PL",
        profile_json={
            "median_monthly_turnover": round(turnover, 2),
            "amount_distribution": {"median": amount_median, "sigma": amount_sigma},
            "channel_mix": _channel_mix(rng),
            "counterparties": int(rng.integers(3, 11)),
            "employer": None,
            "recurring_charges": [],
        },
    )


# ---------------------------------------------------------------------------
# transaction generation
# ---------------------------------------------------------------------------

def iter_transactions(
    sim: dict,
    scale: float,
    rng: np.random.Generator,
    account_ids: list[int],
    account_segments: list[str],
):
    """Yield background transactions lazily, in deterministic order."""
    window_start = dt.date.fromisoformat(sim["window_start"])
    window_end = dt.date.fromisoformat(sim["window_end"])
    days = (window_end - window_start).days + 1
    tz = ZoneInfo(sim.get("timezone", "Europe/Warsaw"))

    ids = np.array(account_ids, dtype=np.int64)
    weights = np.array(
        [SEGMENT_TX_WEIGHT[s] for s in account_segments], dtype=float
    )
    p = weights / weights.sum()

    for day in range(days):
        date = window_start + dt.timedelta(days=day)
        n = max(0, round(int(rng.integers(TX_PER_DAY_MIN, TX_PER_DAY_MAX + 1)) * scale))
        for _ in range(n):
            yield _transaction(rng, date, tz, ids, p, account_segments)


def _transaction(
    rng: np.random.Generator,
    date: dt.date,
    tz: ZoneInfo,
    ids: np.ndarray,
    p: np.ndarray,
    segments: list[str],
) -> Tx:
    channel = CHANNELS[int(rng.choice(len(CHANNELS), p=CHANNEL_MIX))]
    kind = str(_draw(rng, KIND_BY_CHANNEL[channel]))
    hour = int(rng.choice(24, p=HOUR_WEIGHTS))
    occurred = dt.datetime(
        date.year, date.month, date.day, hour,
        int(rng.integers(60)), int(rng.integers(60)), tzinfo=tz,
    )

    if kind in ("cash_deposit", "cash_withdrawal"):
        amount = _amount(rng, ("cash", kind))
        acct = int(rng.choice(len(ids), p=p))
        if kind == "cash_deposit":
            return Tx(occurred, None, int(ids[acct]), None, None, amount, "PLN", channel, kind)
        return Tx(occurred, int(ids[acct]), None, None, None, amount, "PLN", channel, kind)

    u = float(rng.random())
    if u < EXTERNAL_OUT:
        src = int(rng.choice(len(ids), p=p))
        country = str(_draw(rng, EXTERNAL_COUNTRIES))
        return Tx(
            occurred, int(ids[src]), None, "PL", country,
            _amount(rng, (segments[src], kind)), "PLN", channel, kind,
        )
    if u < EXTERNAL_OUT + EXTERNAL_IN:
        dst = int(rng.choice(len(ids), p=p))
        country = str(_draw(rng, EXTERNAL_COUNTRIES))
        return Tx(
            occurred, None, int(ids[dst]), country, "PL",
            _amount(rng, (segments[dst], kind)), "PLN", channel, kind,
        )

    src = int(rng.choice(len(ids), p=p))
    dst = src
    for _ in range(20):
        dst = int(rng.choice(len(ids), p=p))
        if dst != src:
            break
    if dst == src and len(ids) > 1:
        dst = (src + 1) % len(ids)
    return Tx(
        occurred, int(ids[src]), int(ids[dst]), "PL", "PL",
        _amount(rng, (segments[src], kind)), "PLN", channel, kind,
    )


# ---------------------------------------------------------------------------
# canonical hashing (database ids excluded; ordinal positions only)
# ---------------------------------------------------------------------------

def customer_line(ordinal: int, c: Customer) -> str:
    profile = json.dumps(c.profile_json, sort_keys=True, separators=(",", ":"))
    return f"C|{ordinal}|{c.type}|{c.segment}|{c.opened_at.isoformat()}|{c.country}|{profile}"


def account_line(ordinal: int, a: Account, customer_ordinal: int) -> str:
    return f"A|{ordinal}|{customer_ordinal}|{a.opened_at.isoformat()}|{int(a.dormant)}"


def tx_line(t: Tx, account_ordinals: dict[int, int] | None = None) -> str:
    """Serialize a transaction using ordinal account positions for hashing.

    Offline generation already uses ordinal ids. Database runs pass a mapping
    from database-assigned ids to those same ordinal positions; insert values
    remain unchanged and still use the database ids.
    """
    account_src = t.account_src
    account_dst = t.account_dst
    if account_ordinals is not None:
        account_src = (
            None if account_src is None else account_ordinals[account_src]
        )
        account_dst = (
            None if account_dst is None else account_ordinals[account_dst]
        )
    return (
        f"T|{t.occurred_at.isoformat()}|{account_src}|{account_dst}|"
        f"{t.country_src}|{t.country_dst}|{t.amount}|{t.currency}|{t.channel}|{t.kind}"
    )


def generate_offline(sim: dict, scale: float) -> dict:
    """Full deterministic generation without any database; for --dry-run and tests."""
    rng = np.random.Generator(np.random.PCG64(int(sim["seed_bg"])))
    customers, accounts = generate_population(sim, scale, rng)
    hasher = hashlib.sha256()
    for i, c in enumerate(customers):
        hasher.update(customer_line(i, c).encode())
    for i, a in enumerate(accounts):
        hasher.update(account_line(i, a, a.customer_index).encode())
    account_ids = list(range(len(accounts)))
    segments = [customers[a.customer_index].type for a in accounts]
    n_tx = 0
    channel_counts = {c: 0 for c in CHANNELS}
    for t in iter_transactions(sim, scale, rng, account_ids, segments):
        hasher.update(tx_line(t).encode())
        n_tx += 1
        channel_counts[t.channel] += 1
    return {
        "customers": len(customers),
        "accounts": len(accounts),
        "transactions": n_tx,
        "channel_counts": channel_counts,
        "background_hash": hasher.hexdigest(),
    }


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------

def required_env(name: str) -> str:
    value = os.environ.get(name)
    if not value:
        raise SystemExit(f"Missing environment variable: {name}")
    return value


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--scale", type=float, default=None,
        help="population/transaction scale; default: config benchmark_transaction_scale",
    )
    parser.add_argument("--dry-run", action="store_true", help="generate without a database")
    return parser.parse_args()


def run_db(scale: float | None) -> dict:
    import psycopg  # deferred: keeps tests and --dry-run dependency-light
    from psycopg.types.json import Jsonb

    host = required_env("AML_DB_HOST")
    dbname = os.environ.get("AML_DB_NAME", "aml")
    user = os.environ.get("AML_DB_USER", "thesis_loader")
    password = required_env("AML_DB_PASSWORD")
    sslmode = os.environ.get("AML_DB_SSLMODE", "require")

    started = time.monotonic()
    with psycopg.connect(
        host=host, dbname=dbname, user=user, password=password, sslmode=sslmode
    ) as conn:
        with conn.cursor() as cur:
            cur.execute("SELECT value FROM config WHERE key = 'simulation'")
            row = cur.fetchone()
            if row is None:
                raise RuntimeError("config row 'simulation' not found")
            sim = row[0]
            effective_scale = (
                scale if scale is not None
                else float(sim.get("benchmark_transaction_scale", 1.0))
            )

            cur.execute("SELECT count(*) FROM transactions")
            if cur.fetchone()[0] > 0:
                raise SystemExit(
                    "transactions already contain rows; archive and clear the previous "
                    "run explicitly before generating a new one"
                )
            cur.execute("SELECT run_id FROM runs WHERE is_active = true FOR UPDATE")
            active = cur.fetchone()
            if active is not None:
                raise SystemExit(
                    f"run_id={active[0]} is already active; archive and deactivate it first"
                )

            seed = int(sim["seed_bg"])
            cur.execute(
                """
                INSERT INTO runs (
                    run_type, seed, seed_bg, scenario, scale, is_benchmark,
                    is_active, config_snapshot, generator_version, details_json
                )
                VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
                RETURNING run_id
                """,
                (
                    "background", seed, seed, "background", effective_scale,
                    effective_scale < 1.0, True, Jsonb(sim),
                    GENERATOR_VERSION, Jsonb({"status": "generating"}),
                ),
            )
            run_id = cur.fetchone()[0]

            rng = np.random.Generator(np.random.PCG64(seed))
            customers, accounts = generate_population(sim, effective_scale, rng)

            cur.execute(
                "SELECT ARRAY(SELECT nextval('customers_customer_id_seq') "
                "FROM generate_series(1, %s))",
                (len(customers),),
            )
            customer_ids = list(cur.fetchone()[0])
            cur.execute(
                "SELECT ARRAY(SELECT nextval('accounts_account_id_seq') "
                "FROM generate_series(1, %s))",
                (len(accounts),),
            )
            account_ids = list(cur.fetchone()[0])
            account_ordinals = {
                account_id: ordinal for ordinal, account_id in enumerate(account_ids)
            }

            hasher = hashlib.sha256()
            cur.executemany(
                """
                INSERT INTO customers (
                    customer_id, run_id, type, segment, opened_at, country, profile_json
                )
                VALUES (%s, %s, %s, %s, %s, %s, %s)
                """,
                [
                    (
                        cid, run_id, c.type, c.segment, c.opened_at, c.country,
                        Jsonb(c.profile_json),
                    )
                    for cid, c in zip(customer_ids, customers)
                ],
            )
            for i, c in enumerate(customers):
                hasher.update(customer_line(i, c).encode())
            cur.executemany(
                """
                INSERT INTO accounts (
                    account_id, run_id, customer_id, currency, opened_at, dormant
                )
                VALUES (%s, %s, %s, %s, %s, %s)
                """,
                [
                    (
                        aid, run_id, customer_ids[a.customer_index], a.currency,
                        a.opened_at, a.dormant,
                    )
                    for aid, a in zip(account_ids, accounts)
                ],
            )
            for i, a in enumerate(accounts):
                hasher.update(account_line(i, a, a.customer_index).encode())

            segments = [customers[a.customer_index].type for a in accounts]
            n_tx = 0
            batch: list[tuple] = []
            flush_at = 5000
            for t in iter_transactions(sim, effective_scale, rng, account_ids, segments):
                hasher.update(tx_line(t, account_ordinals).encode())
                batch.append(
                    (
                        run_id, t.occurred_at, t.account_src, t.account_dst,
                        t.country_src, t.country_dst, t.amount, t.currency,
                        t.channel, t.kind,
                    )
                )
                n_tx += 1
                if len(batch) >= flush_at:
                    _flush_transaction_batch(cur, run_id, batch, n_tx, started)
                    batch = []
            if batch:
                _flush_transaction_batch(cur, run_id, batch, n_tx, started)

            duration = round(time.monotonic() - started, 1)
            background_hash = hasher.hexdigest()
            cur.execute(
                """
                UPDATE runs
                SET status = 'succeeded', finished_at = now(),
                    background_hash = %s, details_json = %s
                WHERE run_id = %s
                """,
                (
                    background_hash,
                    Jsonb({
                        "customers": len(customers),
                        "accounts": len(accounts),
                        "transactions": n_tx,
                        "scale": effective_scale,
                        "duration_s": duration,
                        "generator_version": GENERATOR_VERSION,
                    }),
                    run_id,
                ),
            )
            result = {
                "run_id": run_id,
                "customers": len(customers),
                "accounts": len(accounts),
                "transactions": n_tx,
                "scale": effective_scale,
                "background_hash": background_hash,
                "duration_s": duration,
            }
    return result


def _insert_transactions(cur, batch: list[tuple]) -> None:
    cur.executemany(
        """
        INSERT INTO transactions (
            run_id, occurred_at, account_src, account_dst,
            country_src, country_dst, amount, currency, channel, kind
        )
        VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
        """,
        batch,
    )


def _flush_transaction_batch(
    cur, run_id: int, batch: list[tuple], total: int, started: float
) -> None:
    _insert_transactions(cur, batch)
    elapsed = time.monotonic() - started
    print(
        f"run_id={run_id}: flushed {total} transactions ({elapsed:.1f}s elapsed)",
        flush=True,
    )


def main() -> None:
    args = parse_args()
    if args.dry_run:
        sim = dict(DEFAULT_SIM)
        scale = args.scale if args.scale is not None else float(sim["benchmark_transaction_scale"])
        result = generate_offline(sim, scale)
        print(json.dumps(result, indent=2))
        return

    if not args.dry_run:
        result = run_db(args.scale)
        print(
            f"run_id={result['run_id']}: {result['customers']} customers, "
            f"{result['accounts']} accounts, {result['transactions']} transactions "
            f"(scale={result['scale']}, {result['duration_s']}s, "
            f"hash={result['background_hash'][:12]}...)"
        )


if __name__ == "__main__":
    main()
