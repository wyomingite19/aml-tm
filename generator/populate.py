#!/usr/bin/env python3
"""Compatibility smoke test for the run-scoped AML-TM schema.

This is not the calibrated background generator. It uses the loader role only,
requires no other active run, and inserts one explicitly active smoke run.
Laundering cases and labels remain intentionally unimplemented.
"""

import argparse
import datetime as dt
import os
import random
from decimal import Decimal
from zoneinfo import ZoneInfo

import psycopg
from psycopg.types.json import Jsonb


def required_env(name: str) -> str:
    value = os.environ.get(name)
    if not value:
        raise SystemExit(f"Missing environment variable: {name}")
    return value


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--customers", type=int, default=10)
    parser.add_argument("--transactions", type=int, default=50)
    return parser.parse_args()


def main() -> None:
    args = parse_args()
    if args.customers < 1 or args.transactions < 0:
        raise SystemExit("--customers must be positive and --transactions non-negative")

    host = required_env("AML_DB_HOST")
    dbname = os.environ.get("AML_DB_NAME", "aml")
    user = os.environ.get("AML_DB_USER", "thesis_loader")
    password = required_env("AML_DB_PASSWORD")

    with psycopg.connect(
        host=host,
        dbname=dbname,
        user=user,
        password=password,
        sslmode="require",
    ) as conn:
        with conn.cursor() as cur:
            cur.execute("SELECT value FROM config WHERE key = 'simulation'")
            row = cur.fetchone()
            if row is None:
                raise RuntimeError("config row 'simulation' not found")

            sim = row[0]
            seed = int(sim["seed_bg"])
            window_start = dt.date.fromisoformat(sim["window_start"])
            window_end = dt.date.fromisoformat(sim["window_end"])
            timezone = ZoneInfo(sim.get("timezone", "Europe/Warsaw"))
            rng = random.Random(seed)

            cur.execute("SELECT run_id FROM runs WHERE is_active = true FOR UPDATE")
            active = cur.fetchone()
            if active is not None:
                raise RuntimeError(
                    f"run_id={active[0]} is already active; archive and deactivate it first"
                )

            cur.execute(
                """
                INSERT INTO runs (
                    run_type, seed, seed_bg, scenario, is_benchmark, is_active,
                    config_snapshot, generator_version, details_json
                )
                VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s)
                RETURNING run_id
                """,
                (
                    "generator_smoke",
                    seed,
                    seed,
                    "smoke",
                    False,
                    True,
                    Jsonb(sim),
                    "smoke-compat-002",
                    Jsonb({
                        "customers": args.customers,
                        "transactions": args.transactions,
                    }),
                ),
            )
            run_id = cur.fetchone()[0]

            account_ids: list[int] = []
            for i in range(args.customers):
                opened_at = window_start + dt.timedelta(days=rng.randint(0, 30))
                cur.execute(
                    """
                    INSERT INTO customers (
                        run_id, type, segment, opened_at, country, profile_json
                    )
                    VALUES (%s, %s, %s, %s, %s, %s)
                    RETURNING customer_id
                    """,
                    (
                        run_id,
                        rng.choice(["person", "company"]),
                        rng.choice(["retail", "sme", "corporate"]),
                        opened_at,
                        "PL",
                        Jsonb({"name": f"Customer {i + 1}", "background": True}),
                    ),
                )
                customer_id = cur.fetchone()[0]

                for _ in range(rng.randint(1, 2)):
                    cur.execute(
                        """
                        INSERT INTO accounts (
                            run_id, customer_id, currency, opened_at, dormant
                        )
                        VALUES (%s, %s, %s, %s, %s)
                        RETURNING account_id
                        """,
                        (run_id, customer_id, "PLN", opened_at, False),
                    )
                    account_ids.append(cur.fetchone()[0])

            if len(account_ids) < 2:
                raise RuntimeError("Need at least two accounts for transfers")

            window_days = (window_end - window_start).days
            for _ in range(args.transactions):
                occurred_at = dt.datetime.combine(
                    window_start + dt.timedelta(days=rng.randint(0, window_days)),
                    dt.time(rng.randint(0, 23), rng.randint(0, 59)),
                    tzinfo=timezone,
                )
                kind = rng.choice(
                    ["transfer", "blik", "cash_deposit", "cash_withdrawal"]
                )
                country_src = None
                country_dst = None

                if kind == "cash_deposit":
                    account_src = None
                    account_dst = rng.choice(account_ids)
                    channel = rng.choice(["atm", "branch"])
                elif kind == "cash_withdrawal":
                    account_src = rng.choice(account_ids)
                    account_dst = None
                    channel = rng.choice(["atm", "branch"])
                else:
                    account_src, account_dst = rng.sample(account_ids, 2)
                    country_src = "PL"
                    country_dst = "PL"
                    channel = rng.choice(
                        ["mobile", "www"]
                        if kind == "blik"
                        else ["mobile", "www", "branch"]
                    )

                amount = Decimal(str(round(rng.uniform(10, 5000), 2)))
                cur.execute(
                    """
                    INSERT INTO transactions (
                        run_id, occurred_at, account_src, account_dst,
                        country_src, country_dst, amount, currency, channel, kind
                    )
                    VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
                    """,
                    (
                        run_id,
                        occurred_at,
                        account_src,
                        account_dst,
                        country_src,
                        country_dst,
                        amount,
                        "PLN",
                        channel,
                        kind,
                    ),
                )

            cur.execute(
                """
                UPDATE runs
                SET status = 'succeeded', finished_at = now(), details_json = %s
                WHERE run_id = %s
                """,
                (
                    Jsonb({
                        "customers": args.customers,
                        "accounts": len(account_ids),
                        "transactions": args.transactions,
                    }),
                    run_id,
                ),
            )

    print(
        f"Inserted {args.customers} customers, {len(account_ids)} accounts, "
        f"{args.transactions} transactions; run_id={run_id}"
    )


if __name__ == "__main__":
    main()
