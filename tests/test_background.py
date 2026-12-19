"""Determinism and calibration tests for generator/background.py (D5).

Pure generation tests: no database, no psycopg. They exercise the same
code path the DB run uses (PCG64(seed_bg), fixed generation order).
"""

import datetime as dt
import hashlib
import io
import sys
import time
from contextlib import redirect_stdout
from decimal import Decimal
from pathlib import Path
from zoneinfo import ZoneInfo

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "generator"))

import background as bg  # noqa: E402

SIM = {
    "window_start": "2026-10-03",
    "window_end": "2026-12-31",
    "seed_bg": 20261211,
    "timezone": "Europe/Warsaw",
}

WINDOW_START = dt.date.fromisoformat(SIM["window_start"])
WINDOW_END = dt.date.fromisoformat(SIM["window_end"])


def _generate(scale):
    rng = np.random.Generator(np.random.PCG64(SIM["seed_bg"]))
    customers, accounts = bg.generate_population(SIM, scale, rng)
    account_ids = list(range(len(accounts)))
    segments = [customers[a.customer_index].type for a in accounts]
    txs = list(bg.iter_transactions(SIM, scale, rng, account_ids, segments))
    return customers, accounts, txs


def test_determinism_same_hash_and_counts():
    a = bg.generate_offline(SIM, 0.002)
    b = bg.generate_offline(SIM, 0.002)
    assert a == b
    assert a["background_hash"] != ""


def test_determinism_seed_changes_dataset():
    other = dict(SIM, seed_bg=999)
    a = bg.generate_offline(SIM, 0.002)
    b = bg.generate_offline(other, 0.002)
    assert a["background_hash"] != b["background_hash"]


def test_population_counts_scale():
    customers, accounts, txs = _generate(0.01)
    persons = [c for c in customers if c.type == "person"]
    smes = [c for c in customers if c.type == "company"]
    shells = [c for c in customers if c.type == "shell"]
    assert len(persons) == round(bg.PERSONS * 0.01)
    assert len(smes) == round(bg.SMES * 0.01)
    assert 50 * 0.01 <= len(shells) <= bg.SHELLS_MAX * 0.01 + 1
    assert all(a.customer_index < len(customers) for a in accounts)
    assert len(txs) > 0


def test_transactions_within_window():
    _, _, txs = _generate(0.01)
    lo = dt.datetime(
        WINDOW_START.year, WINDOW_START.month, WINDOW_START.day, tzinfo=ZoneInfo("Europe/Warsaw")
    )
    hi = dt.datetime(
        WINDOW_END.year, WINDOW_END.month, WINDOW_END.day, 23, 59, 59,
        tzinfo=ZoneInfo("Europe/Warsaw"),
    )
    assert txs
    assert all(lo <= t.occurred_at <= hi for t in txs)


def test_channel_mix_close_to_calibration():
    _, _, txs = _generate(0.03)
    n = len(txs)
    shares = {c: sum(1 for t in txs if t.channel == c) / n for c in bg.CHANNELS}
    for channel, target in zip(bg.CHANNELS, bg.CHANNEL_MIX):
        assert abs(shares[channel] - float(target)) < 0.05, (channel, shares[channel])


def test_kind_channel_direction_constraints():
    """Every row must satisfy the 002 transactions_direction_valid CHECK."""
    _, _, txs = _generate(0.01)
    for t in txs:
        assert t.amount > 0
        assert t.account_src is not None or t.account_dst is not None
        assert not (t.account_src is not None and t.account_src == t.account_dst)
        if t.kind == "cash_deposit":
            assert t.account_src is None and t.account_dst is not None
            assert t.channel in ("atm", "branch")
        elif t.kind == "cash_withdrawal":
            assert t.account_src is not None and t.account_dst is None
            assert t.channel in ("atm", "branch")
        elif t.kind == "blik":
            assert t.channel in ("mobile", "www")
            assert _endpoint_valid(t)
        elif t.kind == "transfer":
            assert t.channel in ("mobile", "www", "branch")
            assert _endpoint_valid(t)
        else:
            raise AssertionError(f"unexpected kind: {t.kind}")


def _endpoint_valid(t) -> bool:
    if t.account_src is not None and t.account_dst is not None:
        return True
    if t.account_src is not None and t.account_dst is None:
        return t.country_dst is not None
    if t.account_src is None and t.account_dst is not None:
        return t.country_src is not None
    return False


def test_daily_volume_in_calibrated_range():
    _, _, txs = _generate(0.01)
    scale = 0.01
    per_day = {}
    for t in txs:
        per_day.setdefault(t.occurred_at.date(), 0)
        per_day[t.occurred_at.date()] += 1
    lo = bg.TX_PER_DAY_MIN * scale * 0.5
    hi = bg.TX_PER_DAY_MAX * scale * 1.5
    assert len(per_day) == (WINDOW_END - WINDOW_START).days + 1
    assert all(lo <= v <= hi for v in per_day.values())


def test_amounts_are_positive_decimals():
    _, _, txs = _generate(0.002)
    assert txs
    for t in txs:
        assert isinstance(t.amount, Decimal)
        assert t.amount >= Decimal("0.01")


def test_profile_json_required_keys():
    customers, _, _ = _generate(0.002)
    for c in customers:
        assert set(c.profile_json) == {
            "median_monthly_turnover", "amount_distribution", "channel_mix",
            "counterparties", "employer", "recurring_charges",
        }
        assert abs(sum(c.profile_json["channel_mix"].values()) - 1.0) < 0.001
    persons = [c for c in customers if c.type == "person"]
    assert all(c.profile_json["employer"] for c in persons)


def test_dormant_flag_is_sparse():
    _, accounts, _ = _generate(0.01)
    dormant = sum(1 for a in accounts if a.dormant)
    assert 0.01 < dormant / len(accounts) < 0.10


def test_db_id_mapping_preserves_offline_hash():
    """DB-assigned account ids must not change the canonical background hash."""
    scale = 0.002
    expected = bg.generate_offline(SIM, scale)
    rng = np.random.Generator(np.random.PCG64(SIM["seed_bg"]))
    customers, accounts = bg.generate_population(SIM, scale, rng)
    db_account_ids = [10_000 + i * 17 for i in range(len(accounts))]
    account_ordinals = {
        account_id: ordinal for ordinal, account_id in enumerate(db_account_ids)
    }
    segments = [customers[a.customer_index].type for a in accounts]

    hasher = hashlib.sha256()
    for i, customer in enumerate(customers):
        hasher.update(bg.customer_line(i, customer).encode())
    for i, account in enumerate(accounts):
        hasher.update(bg.account_line(i, account, account.customer_index).encode())
    for tx in bg.iter_transactions(SIM, scale, rng, db_account_ids, segments):
        # Insert values still use DB ids; only the hash uses ordinal positions.
        assert tx.account_src is None or tx.account_src in account_ordinals
        assert tx.account_dst is None or tx.account_dst in account_ordinals
        hasher.update(bg.tx_line(tx, account_ordinals).encode())

    assert hasher.hexdigest() == expected["background_hash"]


def test_flush_transaction_batch_prints_progress():
    class FakeCursor:
        def executemany(self, sql, batch):
            self.batch = batch

    cursor = FakeCursor()
    output = io.StringIO()
    batch = [tuple(range(10))]
    with redirect_stdout(output):
        bg._flush_transaction_batch(cursor, 7, batch, 5000, time.monotonic())

    assert cursor.batch == batch
    assert "run_id=7: flushed 5000 transactions" in output.getvalue()
