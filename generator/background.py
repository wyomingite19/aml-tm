#!/usr/bin/env python3
"""background-003: calibrated background generator for AML-TM (v3 contract).

Background-only population and transactions with dual scales, temporal
validity, legal lookalike cohorts and explicit country shares, matching the
003_overlay_ready.sql v3 run contract:

- dual scale: population_scale and transaction_scale are separate and both
  are recorded in runs.config_snapshot and runs.details_json; a single
  --scale is rejected;
- temporal validity: no transaction before accounts.opened_at; dormant
  accounts generate no activity (src, dst or cash endpoint) but stay in the
  denominator; 5% of dormant accounts get one legitimate reactivation,
  disjoint from the future T3 pool;
- six cohorts: standard, own_accounts, cash_business, payment_aggregator,
  international_trader, legal_spv; cohort tags live only in profile_json
  (restricted metadata), never in labels or detector-visible views;
- clean legal_spv boundaries: transfers only, at most one transaction per
  account per day, at most shell_max_distinct_counterparties (< 5) distinct
  counterparties, no external incoming leg, no external outgoing leg to a
  negative high-risk country and no external outgoing amount divisible by
  1000 PLN;
- explicit country calibration: 1.5% non-PL and 0.1% negative high-risk
  among transfer/BLIK, checked against cohort weights; timestamp draws avoid
  the Europe/Warsaw DST fallback hour (2026-10-25 02:00-02:59 local);
- config validation is strict: every generation-critical key of the v3
  snapshot is required; simulation.benchmark_purpose is rejected;
- the effective snapshot, its SHA-256 config_hash, code_commit and dual
  scales are frozen in runs; the run's is_benchmark follows
  details_json.run_purpose, never the scale values;
- background_hash format aml-tm-background-v3: SHA-256 over canonical C|A|T
  lines using ordinal account positions, so dry-run and DB runs hash alike
  (database ids are excluded; run_db hashes ordinal endpoints before mapping
  them to database ids for insertion).

Determinism: one numpy PCG64 generator seeded from simulation.seed_bg, fixed
generation order. Same code + same effective config + same dual scales =>
identical dataset and identical hashes.

RECONSTRUCTION NOTE (2026-12-19): this file is a fresh reconstruction from
the project verification log and the 003 v3 contract, not the original
background-003 implementation. Its hashes and output differ from the
recorded background-003 evidence (hash 9620f5e...). All recorded counts and
hashes must be regenerated before any freeze.
"""

from __future__ import annotations

import argparse
import copy
import datetime as dt
import hashlib
import json
import os
import sys
import time
from dataclasses import dataclass, field
from decimal import Decimal
from zoneinfo import ZoneInfo

import numpy as np

GENERATOR_VERSION = "background-003"
HASH_FORMAT = "aml-tm-background-v3"
PURPOSES = ("calibration", "performance_benchmark")
CODE_COMMIT = None  # filled from AML_CODE_COMMIT env or --code-commit; required for run_db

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

KIND_BY_CHANNEL = {
    "mobile": (("transfer", 0.60), ("blik", 0.40)),
    "www": (("transfer", 0.90), ("blik", 0.10)),
    "atm": (("cash_deposit", 0.50), ("cash_withdrawal", 0.50)),
    "branch": (("cash_deposit", 0.30), ("cash_withdrawal", 0.30), ("transfer", 0.40)),
}

SEGMENT_TX_WEIGHT = {"standard": 1.0, "own_accounts": 1.0, "cash_business": 4.0,
                      "payment_aggregator": 8.0, "international_trader": 3.0,
                      "legal_spv": 2.0}
LEGAL_COHORTS = ("standard", "own_accounts", "cash_business", "payment_aggregator",
                 "international_trader", "legal_spv")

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

# Non-PL countries that are NOT negative high-risk, with relative weights.
NON_PL_COUNTRIES = (("DE", 0.35), ("US", 0.20), ("NL", 0.15), ("GB", 0.15),
                    ("CH", 0.05), ("FR", 0.05), ("IT", 0.03), ("ES", 0.02))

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

# DST fallback hour in Europe/Warsaw inside the frozen window (2026-10-25).
DST_FALLBACK_DATE = dt.date(2026, 10, 25)
DST_FALLBACK_HOUR = 2

# ---------------------------------------------------------------------------
# Effective v3 configuration. Production reads all four blocks from the
# config table; --dry-run uses this documented default snapshot. The default
# high-risk list mirrors the reviewed config snapshot; production config wins.
# ---------------------------------------------------------------------------
DEFAULT_CONFIG = {
    "config_schema_version": 3,
    "simulation": {
        "window_start": "2026-10-03",
        "window_end": "2026-12-31",
        "window_end_inclusive": True,
        "seed_bg": 20261211,
        "timezone": "Europe/Warsaw",
        "evaluation_windows": 13,
        "evaluation_window_days": 7,
        "benchmark_population_scale": 1.0,
        "benchmark_transaction_scale": 0.1,
        "phases": {"calibration_days": 30, "validation_days": 15,
                   "test_days": 45, "evasion_start_day": 46},
    },
    "thresholds": {
        "reference_eur_amount": 15000,
        "eur_pln_rate": 4.4595,
        "rate_date": "2026-12-15",
        "rate_source": "Tabela NBP nr 243/A/NBP/2026",
        "rounding_rule": "ceil_to_1000_pln",
        "reference_threshold_pln": 67000,
    },
    # EU list in force on 2026-12-19. C(2026) 8860, adopted on 2026-12-07,
    # is excluded while it remains under scrutiny and not in force.
    "high_risk_countries": {
        "legal_basis": (
            "Commission Delegated Regulation (EU) 2016/1675, "
            "consolidated version 2026-01-29"
        ),
        "valid_as_of": "2026-12-19",
        "snapshot_date": "2026-12-19",
        "source": (
            "European Commission high-risk third countries table; "
            "(EU) 2026/46 and (EU) 2026/83"
        ),
        "codes": [
            "AF", "DZ", "AO", "BO", "VG", "CM", "CI", "KP", "CD", "HT",
            "IR", "KE", "LA", "LB", "MC", "MM", "NA", "NP", "RU", "SS",
            "SY", "TT", "VU", "VE", "VN", "YE",
        ],
    },
    "background_calibration": {
        "dormant_reactivation_rate": 0.05,
        "non_pl_transfer_blik_share": 0.015,
        "high_risk_negative_transfer_blik_share": 0.001,
        "standard_non_pl_transfer_blik_share": 0.005,
        "international_trader_external_share": 0.50,
        "international_trader_non_pl_share": 0.19,
        "cash_business_sme_share": 0.08,
        "payment_aggregator_sme_share": 0.03,
        "international_trader_sme_share": 0.10,
        "own_account_customer_share": 0.20,
        "own_account_transfer_probability": 0.10,
        "travel_location_probability": 0.02,
        "payment_aggregator_fanin_probability": 0.10,
        "payment_aggregator_max_incoming_per_day": 30,
        "shell_max_transactions_per_day": 1,
        "shell_max_distinct_counterparties": 4,
        "branch_location_id_start": 1,
        "branch_location_count": 40,
        "atm_location_id_start": 1001,
        "atm_location_count": 100,
        "home_branch_min": 1,
        "home_branch_max": 3,
        "home_atm_min": 1,
        "home_atm_max": 2,
        "excluded_local_hours": [2],
        "country_target_expected_abs_tolerance": 0.001,
        "high_risk_target_expected_abs_tolerance": 0.00025,
    },
}

REQUIRED_SIMULATION_KEYS = {
    "window_start", "window_end", "window_end_inclusive", "seed_bg", "timezone",
    "evaluation_windows", "evaluation_window_days", "phases",
    "benchmark_population_scale", "benchmark_transaction_scale",
}
REQUIRED_PHASE_KEYS = {"calibration_days", "validation_days", "test_days",
                       "evasion_start_day"}
REQUIRED_THRESHOLD_KEYS = {"reference_eur_amount", "eur_pln_rate", "rate_date",
                           "rate_source", "rounding_rule", "reference_threshold_pln"}
REQUIRED_COUNTRY_KEYS = {"legal_basis", "valid_as_of", "snapshot_date", "source", "codes"}
REQUIRED_CALIBRATION_KEYS = {
    "dormant_reactivation_rate", "non_pl_transfer_blik_share",
    "high_risk_negative_transfer_blik_share",
    "standard_non_pl_transfer_blik_share",
    "international_trader_external_share", "international_trader_non_pl_share",
    "cash_business_sme_share", "payment_aggregator_sme_share",
    "international_trader_sme_share", "own_account_customer_share",
    "own_account_transfer_probability", "travel_location_probability",
    "payment_aggregator_fanin_probability", "payment_aggregator_max_incoming_per_day",
    "shell_max_transactions_per_day", "shell_max_distinct_counterparties",
    "branch_location_id_start", "branch_location_count",
    "atm_location_id_start", "atm_location_count",
    "home_branch_min", "home_branch_max", "home_atm_min", "home_atm_max",
    "excluded_local_hours",
    "country_target_expected_abs_tolerance",
    "high_risk_target_expected_abs_tolerance",
}
REQUIRED_TOP_KEYS = {"simulation", "thresholds", "high_risk_countries",
                     "background_calibration"}


class ConfigError(ValueError):
    pass


def validate_config(config: dict) -> dict:
    """Strict validation of the effective v3 snapshot. Returns it unchanged."""
    if config.get("config_schema_version") != 3:
        raise ConfigError("config_schema_version must equal 3")
    for key in REQUIRED_TOP_KEYS:
        if key not in config or not isinstance(config.get(key), dict):
            raise ConfigError(f"missing top-level v3 snapshot block: {key}")
    sim = config["simulation"]
    missing = REQUIRED_SIMULATION_KEYS - set(sim)
    if missing:
        raise ConfigError(f"incomplete simulation block, missing: {sorted(missing)}")
    if "benchmark_purpose" in sim:
        raise ConfigError("legacy simulation.benchmark_purpose is rejected in v3")
    if sim["window_end_inclusive"] is not True:
        raise ConfigError("v3 requires window_end_inclusive=true")
    phases = sim["phases"]
    if not isinstance(phases, dict) or REQUIRED_PHASE_KEYS - set(phases):
        raise ConfigError("incomplete simulation phases")
    cal = config["background_calibration"]
    missing = REQUIRED_CALIBRATION_KEYS - set(cal)
    if missing:
        raise ConfigError(f"incomplete background_calibration, missing: {sorted(missing)}")
    if not isinstance(cal["excluded_local_hours"], list):
        raise ConfigError("excluded_local_hours must be an array")
    thr = config["thresholds"]
    if REQUIRED_THRESHOLD_KEYS - set(thr):
        raise ConfigError("incomplete thresholds block")
    if float(thr["reference_threshold_pln"]) <= 0:
        raise ConfigError("reference_threshold_pln must be positive")
    countries = config["high_risk_countries"]
    if REQUIRED_COUNTRY_KEYS - set(countries):
        raise ConfigError("incomplete high_risk_countries block")
    if not isinstance(countries["codes"], list) or not countries["codes"]:
        raise ConfigError("high_risk_countries.codes must be a non-empty array")
    if len(set(countries["codes"])) != len(countries["codes"]):
        raise ConfigError("high_risk_countries.codes contains duplicates")

    pop = float(sim["benchmark_population_scale"])
    txs = float(sim["benchmark_transaction_scale"])
    if not 0 < pop <= 1 or not 0 < txs <= 1:
        raise ConfigError("dual scales must be in (0, 1]")

    days = (dt.date.fromisoformat(sim["window_end"])
            - dt.date.fromisoformat(sim["window_start"])).days + 1
    if days != (phases["calibration_days"] + phases["validation_days"]
                + phases["test_days"]):
        raise ConfigError("phase days must sum to the simulation window")
    if phases["evasion_start_day"] != phases["calibration_days"] + phases["validation_days"] + 1:
        raise ConfigError("evasion_start_day must follow calibration and validation")
    if days != sim["evaluation_window_days"] * (sim["evaluation_windows"] - 1) + 1:
        if sim["evaluation_windows"] != -(-days // sim["evaluation_window_days"]):
            raise ConfigError("evaluation windows do not cover the simulation window")

    if not 1 <= int(cal["shell_max_distinct_counterparties"]) < 5:
        raise ConfigError("shell_max_distinct_counterparties must be in [1, 4]")
    for key in ("cash_business_sme_share", "payment_aggregator_sme_share",
                "international_trader_sme_share", "own_account_customer_share",
                "international_trader_external_share"):
        if not 0 <= float(cal[key]) <= 1:
            raise ConfigError(f"{key} must be in [0, 1]")
    # Global country-target coherence (analytic; draws are checked after runs).
    global_non_pl = float(cal["non_pl_transfer_blik_share"])
    high_risk = float(cal["high_risk_negative_transfer_blik_share"])
    if not 0 <= high_risk <= global_non_pl <= 1:
        raise ConfigError("invalid global country shares")
    trader_external = float(cal["international_trader_external_share"])
    trader_non_pl = float(cal["international_trader_non_pl_share"])
    if not 0 <= trader_non_pl <= trader_external <= 1:
        raise ConfigError("invalid international_trader country shares")
    if high_risk > trader_non_pl:
        raise ConfigError("high-risk target exceeds the trader non-PL ceiling")
    return config


def config_hash(config: dict) -> str:
    return hashlib.sha256(
        json.dumps(config, sort_keys=True, separators=(",", ":")).encode()
    ).hexdigest()


# ---------------------------------------------------------------------------
# Data model
# ---------------------------------------------------------------------------

@dataclass
class Customer:
    type: str            # 'person' | 'company' | 'shell'
    segment: str         # 'retail' | 'sme' | 'shell'
    cohort: str          # one of LEGAL_COHORTS
    opened_at: dt.date
    country: str
    profile_json: dict


@dataclass
class Account:
    customer_index: int
    currency: str
    opened_at: dt.date
    dormant: bool
    reactivation_date: dt.date | None = None  # generation metadata only
    home_branch: tuple[int, int] | None = None  # (min, max) home location ids
    home_atm: tuple[int, int] | None = None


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
    location_id: int | None = None


# ---------------------------------------------------------------------------
# Helpers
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


def _excluded_hours(config: dict) -> set[int]:
    return set(int(h) for h in config["background_calibration"]["excluded_local_hours"])


def _is_dst_fallback(date: dt.date, hour: int) -> bool:
    return date == DST_FALLBACK_DATE and hour == DST_FALLBACK_HOUR


def _locations_for(kind: str, channel: str, config: dict, home: tuple[int, int] | None,
                   rng: np.random.Generator) -> int | None:
    """atm/branch transactions carry a location_id; mobile/www never do."""
    if channel not in ("atm", "branch"):
        return None
    cal = config["background_calibration"]
    if home is not None:
        lo, hi = home
        return int(rng.integers(lo, hi + 1))
    if channel == "branch":
        start = int(cal["branch_location_id_start"])
        return start + int(rng.integers(0, int(cal["branch_location_count"])))
    start = int(cal["atm_location_id_start"])
    return start + int(rng.integers(0, int(cal["atm_location_count"])))


# ---------------------------------------------------------------------------
# Population generation (cohorts)
# ---------------------------------------------------------------------------

def generate_population(config: dict, population_scale: float,
                        rng: np.random.Generator):
    cal = config["background_calibration"]
    window_start = dt.date.fromisoformat(config["simulation"]["window_start"])
    n_person = max(1, round(PERSONS * population_scale))
    n_sme = max(1, round(SMES * population_scale))
    n_shell = max(1, round(int(rng.integers(SHELLS_MIN, SHELLS_MAX + 1)) * population_scale))

    # SME cohort split; standard gets the remainder.
    n_cash = max(0, round(n_sme * float(cal["cash_business_sme_share"])))
    n_aggregator = max(0, round(n_sme * float(cal["payment_aggregator_sme_share"])))
    n_trader = max(0, round(n_sme * float(cal["international_trader_sme_share"])))
    n_standard_sme = max(0, n_sme - n_cash - n_aggregator - n_trader)
    n_own = max(0, round(n_person * float(cal["own_account_customer_share"])))
    n_standard_person = n_person - n_own

    customers: list[Customer] = []
    for _ in range(n_standard_person):
        customers.append(_person(rng, window_start, cohort="standard"))
    for _ in range(n_own):
        customers.append(_person(rng, window_start, cohort="own_accounts"))
    for _ in range(n_standard_sme):
        customers.append(_company(rng, window_start, cohort="standard"))
    for _ in range(n_cash):
        customers.append(_company(rng, window_start, cohort="cash_business"))
    for _ in range(n_aggregator):
        customers.append(_company(rng, window_start, cohort="payment_aggregator"))
    for _ in range(n_trader):
        customers.append(_company(rng, window_start, cohort="international_trader"))
    for _ in range(n_shell):
        customers.append(_shell(rng, window_start, cohort="legal_spv"))

    accounts: list[Account] = []
    cal_branch = (int(cal["home_branch_min"]), int(cal["home_branch_max"]))
    cal_atm = (int(cal["home_atm_min"]), int(cal["home_atm_max"]))
    for idx, c in enumerate(customers):
        if c.type == "person":
            count = 1 if rng.random() < 0.75 else 2
        elif c.type == "company":
            count = int(rng.integers(1, 4))
        else:  # legal_spv
            count = 1
        for _ in range(count):
            dormant = rng.random() < {"person": 0.04, "company": 0.08, "shell": 0.0}[c.type]
            accounts.append(Account(
                customer_index=idx, currency="PLN", opened_at=c.opened_at,
                dormant=dormant, home_branch=cal_branch, home_atm=cal_atm,
            ))
    return customers, accounts


def _person(rng: np.random.Generator, window_start: dt.date, cohort: str) -> Customer:
    if rng.random() < 0.05:
        opened = window_start + dt.timedelta(days=int(rng.integers(0, 45)))
    else:
        opened = window_start - dt.timedelta(days=int(rng.integers(30, 3650)))
    turnover = float(rng.lognormal(np.log(3500.0), 0.5))
    amount_median, amount_sigma = AMOUNT_PARAMS[("person", "transfer")]
    n_recurring = int(rng.integers(1, 4))
    picked = list(rng.choice(len(RECURRING_CATALOG), size=n_recurring, replace=False)) \
        if len(RECURRING_CATALOG) else []
    recurring = [
        {"name": RECURRING_CATALOG[i][0],
         "day_of_month": int(rng.integers(1, 29)),
         "amount": round(float(RECURRING_CATALOG[i][1] + rng.random() *
                               (RECURRING_CATALOG[i][2] - RECURRING_CATALOG[i][1])), 2)}
        for i in picked
    ]
    return Customer(
        type="person", segment="retail", cohort=cohort, opened_at=opened, country="PL",
        profile_json={
            "median_monthly_turnover": round(turnover, 2),
            "amount_distribution": {"median": amount_median, "sigma": amount_sigma},
            "channel_mix": _channel_mix(rng),
            "counterparties": int(rng.integers(5, 31)),
            "employer": str(_draw(rng, tuple((e, 1.0) for e in EMPLOYERS))),
            "recurring_charges": recurring,
            "legal_cohort": cohort,
        },
    )


def _company(rng: np.random.Generator, window_start: dt.date, cohort: str) -> Customer:
    if rng.random() < 0.05:
        opened = window_start + dt.timedelta(days=int(rng.integers(0, 45)))
    else:
        opened = window_start - dt.timedelta(days=int(rng.integers(365, 3650)))
    turnover = float(rng.lognormal(np.log(25000.0), 0.6))
    amount_median, amount_sigma = AMOUNT_PARAMS[("company", "transfer")]
    return Customer(
        type="company", segment="sme", cohort=cohort, opened_at=opened, country="PL",
        profile_json={
            "median_monthly_turnover": round(turnover, 2),
            "amount_distribution": {"median": amount_median, "sigma": amount_sigma},
            "channel_mix": _channel_mix(rng),
            "counterparties": int(rng.integers(20, 151)),
            "employer": None,
            "recurring_charges": [],
            "legal_cohort": cohort,
        },
    )


def _shell(rng: np.random.Generator, window_start: dt.date, cohort: str) -> Customer:
    opened = window_start - dt.timedelta(days=int(rng.integers(0, 61)))
    turnover = float(rng.lognormal(np.log(80000.0), 0.5))
    amount_median, amount_sigma = AMOUNT_PARAMS[("shell", "transfer")]
    return Customer(
        type="shell", segment="shell", cohort=cohort, opened_at=opened, country="PL",
        profile_json={
            "median_monthly_turnover": round(turnover, 2),
            "amount_distribution": {"median": amount_median, "sigma": amount_sigma},
            "channel_mix": _channel_mix(rng),
            "counterparties": int(rng.integers(3, 11)),
            "employer": None,
            "recurring_charges": [],
            "legal_cohort": cohort,
        },
    )


RECURRING_CATALOG = (
    ("Streaming subscription", 29.0, 49.0),
    ("Mobile subscription", 30.0, 80.0),
    ("Gym membership", 89.0, 149.0),
    ("Insurance premium", 120.0, 350.0),
    ("Utility payment", 100.0, 400.0),
)


# ---------------------------------------------------------------------------
# Transaction generation
# ---------------------------------------------------------------------------

@dataclass
class DayState:
    """Per-day generation state for eligibility and cohort rules."""
    date: dt.date
    eligible: list[int]           # account ordinals eligible on this day
    dormant: set[int]
    shell_accounts: list[int]
    shell_used_today: set[int]
    shell_counterparties: dict[int, set[int]]


def iter_transactions(config: dict, population_scale: float, transaction_scale: float,
                      rng: np.random.Generator, accounts: list[Account],
                      customers: list[Customer]):
    """Yield background transactions lazily, in deterministic order."""
    sim = config["simulation"]
    cal = config["background_calibration"]
    window_start = dt.date.fromisoformat(sim["window_start"])
    window_end = dt.date.fromisoformat(sim["window_end"])
    days = (window_end - window_start).days + 1
    tz = ZoneInfo(sim["timezone"])
    excluded = _excluded_hours(config) | {DST_FALLBACK_HOUR}

    cohorts = [customers[a.customer_index].cohort for a in accounts]
    shell_ordinals = [i for i, a in enumerate(accounts) if cohorts[i] == "legal_spv"]
    shell_cp: dict[int, set[int]] = {i: set() for i in shell_ordinals}

    # Legitimate reactivations: 5% of dormant accounts, deterministic subset.
    dormant = [i for i, a in enumerate(accounts) if a.dormant]
    n_react = round(len(dormant) * float(cal["dormant_reactivation_rate"]))
    reactivated = set(int(x) for x in rng.choice(
        np.array(dormant, dtype=np.int64), size=n_react, replace=False)) if dormant else set()
    for i in reactivated:
        accounts[i].reactivation_date = window_start + dt.timedelta(
            days=int(rng.integers(0, days)))

    target_total = 0
    produced_total = 0
    attempts_total = 0
    for day in range(days):
        date = window_start + dt.timedelta(days=day)
        # Eligibility: opened_at <= date; dormant accounts inactive unless
        # legitimately reactivated on/before date (then active from that day).
        eligible_all = []
        for i, a in enumerate(accounts):
            if a.opened_at > date:
                continue
            if a.dormant:
                if i in reactivated and accounts[i].reactivation_date <= date:
                    eligible_all.append(i)
                continue
            eligible_all.append(i)
        if not eligible_all:
            continue
        # SPV accounts stay out of the general pool; only _spv_transaction
        # may select them, and their counterparty sets persist across days.
        eligible = [i for i in eligible_all if cohorts[i] != "legal_spv"]
        target = max(0, round(int(rng.integers(TX_PER_DAY_MIN, TX_PER_DAY_MAX + 1))
                              * transaction_scale))
        target_total += target
        state = DayState(date=date, eligible=eligible,
                         dormant={i for i, a in enumerate(accounts) if a.dormant
                                  and not (i in reactivated
                                           and a.reactivation_date <= date)},
                         shell_accounts=[i for i in shell_ordinals if i in eligible_all],
                         shell_used_today=set(), shell_counterparties=shell_cp)
        # Draw until the daily target is met: a failed attempt is redrawn
        # (bounded) and every draw counts in volume_metrics.attempts.
        for _ in range(target):
            tx = None
            for _try in range(8):
                attempts_total += 1
                tx = _attempt_transaction(config, rng, state, accounts, customers,
                                          cohorts, excluded, tz, date)
                if tx is not None:
                    break
            if tx is not None:
                produced_total += 1
                yield tx
    iter_transactions.last_volume = {
        "target": target_total, "produced": produced_total, "attempts": attempts_total,
    }


def _pick_eligible(rng: np.random.Generator, state: DayState) -> int | None:
    if not state.eligible:
        return None
    return state.eligible[int(rng.integers(0, len(state.eligible)))]


def _country_pair(rng: np.random.Generator, config: dict, cohort: str, kind: str):
    """Returns (is_external_out, country_src, country_dst) for transfer/blik."""
    cal = config["background_calibration"]
    high_risk = set(config["high_risk_countries"]["codes"])
    external_p = (float(cal["international_trader_external_share"])
                  if cohort == "international_trader" else 0.08)
    non_pl_p = (float(cal["international_trader_non_pl_share"])
                if cohort == "international_trader"
                else float(cal["standard_non_pl_transfer_blik_share"]))
    u = float(rng.random())
    if u >= external_p:
        return False, "PL", "PL"
    # external out
    if float(rng.random()) < non_pl_p / external_p if external_p > 0 else True:
        # choose non-PL; high-risk negative share within non-PL
        if float(rng.random()) < (float(cal["high_risk_negative_transfer_blik_share"])
                                  / max(non_pl_p, 1e-9)):
            country = str(rng.choice(sorted(high_risk)))
        else:
            country = str(_draw(rng, NON_PL_COUNTRIES))
        return True, "PL", country
    return True, "PL", "PL"


def _attempt_transaction(config, rng, state: DayState, accounts, customers,
                         cohorts, excluded_hours, tz, date: dt.date) -> Tx | None:
    cal = config["background_calibration"]
    # SPV accounts: at most one transaction per account per day.
    spv_free = [i for i in state.shell_accounts if i not in state.shell_used_today]
    if spv_free and float(rng.random()) < 0.02:
        src = spv_free[int(rng.integers(0, len(spv_free)))]
        tx = _spv_transaction(rng, config, state, src, accounts, customers,
                              cohorts, tz, date)
        if tx is not None:
            state.shell_used_today.add(src)
        return tx
    channel = CHANNELS[int(rng.choice(len(CHANNELS), p=CHANNEL_MIX))]
    kind = str(_draw(rng, KIND_BY_CHANNEL[channel]))
    hour = int(rng.choice(24, p=HOUR_WEIGHTS))
    while hour in excluded_hours or _is_dst_fallback(date, hour):
        hour = (hour + 1) % 24
    occurred = dt.datetime(date.year, date.month, date.day, hour,
                           int(rng.integers(60)), int(rng.integers(60)), tzinfo=tz)
    acct = _pick_eligible(rng, state)
    if acct is None:
        return None
    cohort = cohorts[acct]
    a = accounts[acct]
    home = a.home_branch if channel == "branch" else a.home_atm
    location = _locations_for(kind, channel, config, home, rng)
    if kind in ("cash_deposit", "cash_withdrawal"):
        # Cash-intensive businesses prefer deposits.
        if cohort == "cash_business" and float(rng.random()) > 0.7:
            kind = "cash_deposit"
        amount = _amount(rng, ("cash", kind))
        if kind == "cash_deposit":
            return Tx(occurred, None, acct, None, None, amount, "PLN", channel, kind, location)
        return Tx(occurred, acct, None, None, None, amount, "PLN", channel, kind, location)

    # Payment aggregators: fan-in of incoming transfers.
    if cohort == "payment_aggregator" and float(rng.random()) < float(
            cal["payment_aggregator_fanin_probability"]):
        dst = acct
        src = _pick_eligible(rng, state)
        tries = 0
        while src == dst and tries < 8:
            src = _pick_eligible(rng, state)
            tries += 1
        if src is None or src == dst:
            return None
        return Tx(occurred, src, dst, "PL", "PL",
                  _amount(rng, ("company", kind)), "PLN", channel, kind, location)

    if cohort == "own_accounts" and float(rng.random()) < float(
            cal["own_account_transfer_probability"]):
        # An own-account attempt never falls back to a cross-customer leg.
        # The sibling must be eligible on the same day and distinct from src.
        siblings = [i for i in state.eligible
                    if accounts[i].customer_index == accounts[acct].customer_index
                    and i != acct]
        if not siblings:
            return None
        dst = siblings[int(rng.integers(0, len(siblings)))]
        return Tx(occurred, acct, dst, "PL", "PL",
                  _amount(rng, ("person", kind)), "PLN", channel, kind, location)

    external, csrc, cdst = _country_pair(rng, config, cohort, kind)
    if external:
        # No external incoming leg for anyone; external out only.
        amount = _amount(rng, ("company" if cohort != "standard" else "person", kind))
        return Tx(occurred, acct, None, csrc, cdst, amount, "PLN", channel, kind, location)
    dst = _pick_eligible(rng, state)
    if dst is None or dst == acct:
        return None
    key = ("person" if customers[accounts[acct].customer_index].type == "person"
           else "company", kind)
    return Tx(occurred, acct, dst, "PL", "PL", _amount(rng, key), "PLN", channel, kind, location)


def _spv_transaction(rng, config, state, src, accounts, customers, cohorts,
                     tz, date: dt.date) -> Tx:
    """Clean legal_spv transfer: bounded volume, counterparties and legs."""
    cal = config["background_calibration"]
    max_cp = int(cal["shell_max_distinct_counterparties"])
    candidates = [i for i in state.eligible if i != src
                  and cohorts[i] != "legal_spv"]
    if not candidates:
        return None
    existing = state.shell_counterparties.get(src, set())
    if len(existing) >= max_cp:
        candidates = [i for i in candidates if i in existing]
    if not candidates:
        return None
    dst = candidates[int(rng.integers(0, len(candidates)))]
    state.shell_counterparties.setdefault(src, set()).add(dst)
    hour = int(rng.choice(24, p=HOUR_WEIGHTS))
    while hour in _excluded_hours(config) or _is_dst_fallback(date, hour):
        hour = (hour + 1) % 24
    occurred = dt.datetime(date.year, date.month, date.day, hour,
                           int(rng.integers(60)), int(rng.integers(60)), tzinfo=tz)
    amount = _amount(rng, ("shell", "transfer"))
    # Avoid complete 1000-PLN-divisible external-looking outflow signatures:
    # internal domestic transfer only, per the clean-SPV contract.
    return Tx(occurred, src, dst, "PL", "PL", amount, "PLN", "www", "transfer", None)


# ---------------------------------------------------------------------------
# Canonical hashing (database ids excluded; ordinal positions only)
# ---------------------------------------------------------------------------

def customer_line(ordinal: int, c: Customer) -> str:
    profile = json.dumps(c.profile_json, sort_keys=True, separators=(",", ":"))
    return f"C|{ordinal}|{c.type}|{c.segment}|{c.cohort}|{c.opened_at.isoformat()}|{c.country}|{profile}"


def account_line(ordinal: int, a: Account, customer_ordinal: int) -> str:
    react = a.reactivation_date.isoformat() if a.reactivation_date else ""
    return f"A|{ordinal}|{customer_ordinal}|{a.opened_at.isoformat()}|{int(a.dormant)}|{react}"


def tx_line(t: Tx, account_ordinals: dict[int, int] | None = None) -> str:
    account_src, account_dst = t.account_src, t.account_dst
    if account_ordinals is not None:
        account_src = None if account_src is None else account_ordinals[account_src]
        account_dst = None if account_dst is None else account_ordinals[account_dst]
    return (
        f"{HASH_FORMAT}|T|{t.occurred_at.isoformat()}|{account_src}|{account_dst}|"
        f"{t.country_src}|{t.country_dst}|{t.amount}|{t.currency}|{t.channel}|{t.kind}|{t.location_id}"
    )


def db_account_endpoint(account_ids: list[int], ordinal: int | None) -> int | None:
    """Map a generation ordinal to its DB id; external endpoints stay NULL."""
    return None if ordinal is None else account_ids[ordinal]


def generate_offline(config: dict, population_scale: float,
                     transaction_scale: float, strict: bool = True) -> dict:
    """Full deterministic generation without any database."""
    config, population_scale, transaction_scale = effective_config(
        config, population_scale, transaction_scale)
    rng = np.random.Generator(np.random.PCG64(int(config["simulation"]["seed_bg"])))
    customers, accounts = generate_population(config, population_scale, rng)
    hasher = hashlib.sha256()
    for i, c in enumerate(customers):
        hasher.update(customer_line(i, c).encode())
    for i, a in enumerate(accounts):
        hasher.update(account_line(i, a, a.customer_index).encode())
    n_tx = 0
    channel_counts = {c: 0 for c in CHANNELS}
    cohort_tx = {c: 0 for c in LEGAL_COHORTS}
    non_pl = 0
    high_risk = 0
    transfer_blik = 0
    violations = {"pre_opening": 0, "dormant_activity": 0, "excluded_hour": 0}
    high_risk_codes = set(config["high_risk_countries"]["codes"])
    account_open = {i: a.opened_at for i, a in enumerate(accounts)}
    dormant_set = {i for i, a in enumerate(accounts) if a.dormant}
    for t in iter_transactions(config, population_scale, transaction_scale,
                               rng, accounts, customers):
        hasher.update(tx_line(t).encode())
        n_tx += 1
        channel_counts[t.channel] += 1
        for side in (t.account_src, t.account_dst):
            if side is not None:
                cohort = customers[accounts[side].customer_index].cohort
                cohort_tx[cohort] += 1
                if t.occurred_at.date() < account_open[side]:
                    violations["pre_opening"] += 1
                if side in dormant_set and (
                        not accounts[side].reactivation_date
                        or t.occurred_at.date() < accounts[side].reactivation_date):
                    violations["dormant_activity"] += 1
        if t.kind in ("transfer", "blik"):
            transfer_blik += 1
            foreign = (t.country_src not in (None, "PL")) or (t.country_dst not in (None, "PL"))
            if foreign:
                non_pl += 1
                if (t.country_src in high_risk_codes) or (t.country_dst in high_risk_codes):
                    high_risk += 1
        hour = t.occurred_at.hour
        if hour in set(int(h) for h in
                       config["background_calibration"]["excluded_local_hours"]):
            violations["excluded_hour"] += 1
    volume = getattr(iter_transactions, "last_volume", {})
    shortfall = volume.get("target", 0) - volume.get("produced", 0)
    if strict and shortfall > 0:
        raise RuntimeError(f"transaction shortfall: {shortfall} of {volume.get('target')}")
    dormant_accounts = sum(1 for a in accounts if a.dormant)
    reactivations = sum(1 for a in accounts if a.reactivation_date is not None)
    return {
        "customers": len(customers),
        "accounts": len(accounts),
        "transactions": n_tx,
        "dormant_accounts": dormant_accounts,
        "legal_reactivations": reactivations,
        "channel_counts": channel_counts,
        "cohort_transactions": cohort_tx,
        "transfer_blik": transfer_blik,
        "non_pl_share": non_pl / transfer_blik if transfer_blik else 0.0,
        "high_risk_share": high_risk / transfer_blik if transfer_blik else 0.0,
        "volume_metrics": volume,
        "violations": violations,
        "background_hash": hasher.hexdigest(),
        "config_hash": config_hash(config),
        "population_scale": population_scale,
        "transaction_scale": transaction_scale,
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
    parser.add_argument("--population-scale", type=float, default=None,
                        help="population scale in (0,1]; default: config benchmark_population_scale")
    parser.add_argument("--transaction-scale", type=float, default=None,
                        help="transaction scale in (0,1]; default: config benchmark_transaction_scale")
    parser.add_argument("--scale", type=float, default=None,
                        help=argparse.SUPPRESS)  # rejected: ambiguous
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--allow-shortfall", action="store_true")
    parser.add_argument("--code-commit", default=None,
                        help="40-hex git commit this generator build corresponds to")
    return parser.parse_args()


def effective_scales(config: dict, population_scale, transaction_scale):
    sim = config["simulation"]
    pop = population_scale if population_scale is not None \
        else float(sim["benchmark_population_scale"])
    tx = transaction_scale if transaction_scale is not None \
        else float(sim["benchmark_transaction_scale"])
    return pop, tx


def effective_config(config: dict, population_scale=None, transaction_scale=None):
    """Return a validated deep copy whose snapshot stores the effective scales."""
    config = validate_config(copy.deepcopy(config))
    pop, txs = effective_scales(config, population_scale, transaction_scale)
    config["simulation"]["benchmark_population_scale"] = pop
    config["simulation"]["benchmark_transaction_scale"] = txs
    return validate_config(config), pop, txs


def run_db(population_scale, transaction_scale, strict=True, code_commit=None) -> dict:
    import psycopg
    from psycopg.types.json import Jsonb

    host = required_env("AML_DB_HOST")
    dbname = os.environ.get("AML_DB_NAME", "aml")
    user = os.environ.get("AML_DB_USER", "thesis_loader")
    password = required_env("AML_DB_PASSWORD")
    sslmode = os.environ.get("AML_DB_SSLMODE", "require")
    commit = code_commit or os.environ.get("AML_CODE_COMMIT")
    if not commit or len(commit) != 40 or any(c not in "0123456789abcdef" for c in commit):
        raise SystemExit("a full lowercase 40-hex code_commit is required (AML_CODE_COMMIT or --code-commit)")

    started = time.monotonic()
    with psycopg.connect(host=host, dbname=dbname, user=user,
                         password=password, sslmode=sslmode) as conn:
        with conn.cursor() as cur:
            cur.execute("SELECT value FROM config WHERE key = 'simulation'")
            row = cur.fetchone()
            if row is None:
                raise RuntimeError("config row 'simulation' not found")
            sim = row[0]
            # v3 blocks live beside 'simulation' in config.
            config = dict(DEFAULT_CONFIG)
            config["simulation"] = sim
            for key in ("thresholds", "high_risk_countries", "background_calibration"):
                cur.execute("SELECT value FROM config WHERE key = %s", (key,))
                block = cur.fetchone()
                if block is None:
                    raise SystemExit(f"config block '{key}' not found; required by background-003")
                config[key] = block[0]
            config, pop, txs = effective_config(
                config, population_scale, transaction_scale)

            cur.execute("SELECT count(*) FROM transactions")
            if cur.fetchone()[0] > 0:
                raise SystemExit("transactions already contain rows; archive and clear "
                                 "the previous run explicitly first")
            cur.execute("SELECT run_id FROM runs WHERE is_active = true FOR UPDATE")
            active = cur.fetchone()
            if active is not None:
                raise SystemExit(f"run_id={active[0]} is already active; deactivate it first")

            purpose = os.environ.get("AML_RUN_PURPOSE", "calibration")
            if purpose not in ("calibration", "performance_benchmark"):
                raise SystemExit("AML_RUN_PURPOSE must be calibration or performance_benchmark")
            seed = int(config["simulation"]["seed_bg"])
            chash = config_hash(config)
            details = {
                "config_schema_version": 3,
                "run_purpose": purpose,
                "population_scale": pop,
                "transaction_scale": txs,
                "generator_version": GENERATOR_VERSION,
                "config_hash": chash,
            }
            cur.execute(
                """
                INSERT INTO runs (
                    run_type, seed, seed_bg, scenario, scale, is_benchmark,
                    is_active, status, config_snapshot, config_hash,
                    code_commit, generator_version, details_json,
                    is_legacy_no_snapshot
                ) VALUES (%s, %s, %s, %s, NULL, %s, %s, %s, %s, %s, %s, %s, %s, false)
                RETURNING run_id
                """,
                ("background", seed, seed, "background",
                 purpose == "performance_benchmark", True, "running",
                 Jsonb(config), chash, commit, GENERATOR_VERSION, Jsonb(details)),
            )
            run_id = cur.fetchone()[0]

            rng = np.random.Generator(np.random.PCG64(seed))
            customers, accounts = generate_population(config, pop, rng)
            cur.execute("SELECT ARRAY(SELECT nextval('customers_customer_id_seq') "
                        "FROM generate_series(1, %s))", (len(customers),))
            customer_ids = list(cur.fetchone()[0])
            cur.execute("SELECT ARRAY(SELECT nextval('accounts_account_id_seq') "
                        "FROM generate_series(1, %s))", (len(accounts),))
            account_ids = list(cur.fetchone()[0])

            hasher = hashlib.sha256()
            cur.executemany(
                """INSERT INTO customers (
                       run_id, customer_id, type, segment, opened_at, country, profile_json
                   ) VALUES (%s, %s, %s, %s, %s, %s, %s)""",
                [(run_id, cid, c.type, c.segment, c.opened_at, c.country,
                  Jsonb(c.profile_json))
                 for cid, c in zip(customer_ids, customers)],
            )
            for i, c in enumerate(customers):
                hasher.update(customer_line(i, c).encode())
            cur.executemany(
                """INSERT INTO accounts (
                       run_id, account_id, customer_id, currency, opened_at, dormant
                   ) VALUES (%s, %s, %s, %s, %s, %s)""",
                [(run_id, aid, customer_ids[a.customer_index], a.currency,
                  a.opened_at, a.dormant)
                 for aid, a in zip(account_ids, accounts)],
            )
            for i, a in enumerate(accounts):
                hasher.update(account_line(i, a, a.customer_index).encode())

            n_tx = 0
            batch: list[tuple] = []
            flush_at = 5000
            for t in iter_transactions(config, pop, txs, rng, accounts, customers):
                # Offline and DB runs hash the same ordinal endpoints. Only the
                # insert maps those ordinals to the IDs allocated this run.
                hasher.update(tx_line(t).encode())
                account_src = db_account_endpoint(account_ids, t.account_src)
                account_dst = db_account_endpoint(account_ids, t.account_dst)
                batch.append((run_id, t.occurred_at, account_src, account_dst,
                              t.country_src, t.country_dst, t.amount, t.currency,
                              t.channel, t.kind, t.location_id))
                n_tx += 1
                if len(batch) >= flush_at:
                    _flush(cur, run_id, batch, n_tx, started)
                    batch = []
            if batch:
                _flush(cur, run_id, batch, n_tx, started)

            volume = getattr(iter_transactions, "last_volume", {})
            shortfall = volume.get("target", 0) - n_tx
            if strict and shortfall > 0:
                raise RuntimeError(f"transaction shortfall: {shortfall}")
            duration = round(time.monotonic() - started, 1)
            background_hash = hasher.hexdigest()
            details.update({
                "customers": len(customers),
                "accounts": len(accounts),
                "transactions": n_tx,
                "duration_s": duration,
                "volume_metrics": volume,
                "dormant_accounts": sum(1 for a in accounts if a.dormant),
                "legal_reactivations": sum(1 for a in accounts if a.reactivation_date),
                "background_hash": background_hash,
            })
            cur.execute(
                """UPDATE runs SET status = 'succeeded', finished_at = now(),
                       background_hash = %s, details_json = %s WHERE run_id = %s""",
                (background_hash, Jsonb(details), run_id),
            )
            result = dict(details)
            result["run_id"] = run_id
            result["scale"] = None
    return result


def _flush(cur, run_id, batch, total, started):
    cur.executemany(
        """INSERT INTO transactions (
               run_id, occurred_at, account_src, account_dst, country_src,
               country_dst, amount, currency, channel, kind, location_id
           ) VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)""",
        batch,
    )
    print(f"run_id={run_id}: flushed {total} transactions "
          f"({time.monotonic() - started:.1f}s elapsed)", flush=True)


def main() -> None:
    args = parse_args()
    if args.scale is not None:
        raise SystemExit("--scale is ambiguous; use --population-scale and --transaction-scale")
    if args.dry_run:
        config, pop, txs = effective_config(
            DEFAULT_CONFIG, args.population_scale, args.transaction_scale)
        result = generate_offline(config, pop, txs, strict=not args.allow_shortfall)
        result["generator_version"] = GENERATOR_VERSION
        print(json.dumps(result, indent=2))
        return
    result = run_db(args.population_scale, args.transaction_scale,
                    strict=not args.allow_shortfall, code_commit=args.code_commit)
    print(f"run_id={result['run_id']}: {result['customers']} customers, "
          f"{result['accounts']} accounts, {result['transactions']} transactions "
          f"(population={result['population_scale']}, "
          f"transaction={result['transaction_scale']}, hash={result['background_hash'][:12]}...)")


if __name__ == "__main__":
    main()
