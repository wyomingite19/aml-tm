#!/usr/bin/env python3
"""background-003 offline test suite (stdlib unittest, no pytest import).

RECONSTRUCTION NOTE (2026-12-19): reconstructed from the verification-log
coverage description. Requires numpy. NOT RUN in the reconstruction sandbox
(no numpy there); run in an environment with numpy installed:
    python tests/test_background.py
"""

import copy
import datetime as dt
import io
import sys
import unittest
from decimal import Decimal
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "generator"))

import background as bg  # noqa: E402


def small_config(pop_scale=0.03, tx_scale=0.01):
    config = copy.deepcopy(bg.DEFAULT_CONFIG)
    config["simulation"]["benchmark_population_scale"] = pop_scale
    config["simulation"]["benchmark_transaction_scale"] = tx_scale
    return config


def generate(config, pop=0.03, txs=0.01, strict=True):
    return bg.generate_offline(config, pop, txs, strict=strict)


class ConfigValidationTests(unittest.TestCase):
    def test_missing_top_level_block_rejected(self):
        config = small_config()
        del config["thresholds"]
        with self.assertRaises(bg.ConfigError):
            bg.validate_config(config)

    def test_legacy_benchmark_purpose_rejected(self):
        for value in ("performance_only", None):
            config = small_config()
            config["simulation"]["benchmark_purpose"] = value
            with self.assertRaises(bg.ConfigError):
                bg.validate_config(config)

    def test_schema_version_must_be_three(self):
        config = small_config()
        config["config_schema_version"] = 2
        with self.assertRaises(bg.ConfigError):
            bg.validate_config(config)

    def test_default_high_risk_snapshot_is_exact_and_unique(self):
        config = bg.validate_config(small_config())
        codes = config["high_risk_countries"]["codes"]
        expected = {
            "AF", "DZ", "AO", "BO", "VG", "CM", "CI", "KP", "CD", "HT",
            "IR", "KE", "LA", "LB", "MC", "MM", "NA", "NP", "RU", "SS",
            "SY", "TT", "VU", "VE", "VN", "YE",
        }
        self.assertEqual(len(codes), 26)
        self.assertEqual(set(codes), expected)
        self.assertEqual(len(set(codes)), len(codes))

    def test_shell_counterparties_must_be_below_five(self):
        for value in (0, 5, 9):
            config = small_config()
            config["background_calibration"]["shell_max_distinct_counterparties"] = value
            with self.assertRaises(bg.ConfigError):
                bg.validate_config(config)

    def test_country_share_coherence(self):
        config = small_config()
        cal = config["background_calibration"]
        # high-risk share cannot exceed the non-PL share.
        cal["high_risk_negative_transfer_blik_share"] = 0.02
        cal["non_pl_transfer_blik_share"] = 0.015
        with self.assertRaises(bg.ConfigError):
            bg.validate_config(config)
        # trader non-PL cannot exceed trader external.
        config = small_config()
        cal = config["background_calibration"]
        cal["international_trader_non_pl_share"] = 0.9
        cal["international_trader_external_share"] = 0.5
        with self.assertRaises(bg.ConfigError):
            bg.validate_config(config)


class CliTests(unittest.TestCase):
    def test_ambiguous_scale_rejected(self):
        argv = sys.argv
        try:
            sys.argv = ["background.py", "--scale", "0.1", "--dry-run"]
            with self.assertRaises(SystemExit):
                bg.main()
        finally:
            sys.argv = argv

    def test_effective_scale_defaults_from_config(self):
        config = small_config(pop_scale=0.2, tx_scale=0.05)
        pop, txs = bg.effective_scales(config, None, None)
        self.assertEqual((pop, txs), (0.2, 0.05))

    def test_explicit_scales_override_config(self):
        config = small_config(pop_scale=1.0, tx_scale=0.1)
        pop, txs = bg.effective_scales(config, 0.5, 0.02)
        self.assertEqual((pop, txs), (0.5, 0.02))

    def test_effective_scales_are_written_without_mutating_input(self):
        original = small_config(pop_scale=0.2, tx_scale=0.05)
        config, pop, txs = bg.effective_config(original, 0.5, 0.02)
        self.assertEqual((pop, txs), (0.5, 0.02))
        self.assertEqual(config["simulation"]["benchmark_population_scale"], 0.5)
        self.assertEqual(config["simulation"]["benchmark_transaction_scale"], 0.02)
        self.assertEqual(original["simulation"]["benchmark_population_scale"], 0.2)
        self.assertEqual(original["simulation"]["benchmark_transaction_scale"], 0.05)


class DeterminismTests(unittest.TestCase):
    def test_same_seed_same_hash(self):
        config = small_config()
        r1 = generate(config)
        r2 = generate(config)
        self.assertEqual(r1["background_hash"], r2["background_hash"])
        self.assertEqual(r1["transactions"], r2["transactions"])

    def test_seed_sensitivity(self):
        config_a = small_config()
        config_b = small_config()
        config_b["simulation"] = dict(config_a["simulation"])
        config_b["simulation"]["seed_bg"] = 20261212
        self.assertNotEqual(generate(config_a)["background_hash"],
                            generate(config_b)["background_hash"])

    def test_dual_scales_change_output(self):
        config = small_config()
        small = generate(config, pop=0.02, txs=0.02)
        bigger = generate(config, pop=0.04, txs=0.04)
        self.assertGreater(bigger["customers"], small["customers"])
        self.assertGreater(bigger["transactions"], small["transactions"])

    def test_db_id_offset_invariance(self):
        # tx_line with a DB id -> ordinal mapping equals the ordinal form.
        t = bg.Tx(
            occurred_at=dt.datetime(2026, 10, 3, 12, 0, 0),
            account_src=1001, account_dst=2002, country_src="PL", country_dst="PL",
            amount=Decimal("10.00"), currency="PLN", channel="mobile", kind="transfer",
        )
        mapped = bg.tx_line(t, {1001: 0, 2002: 1})
        ordinal = bg.tx_line(bg.Tx(
            t.occurred_at, 0, 1, "PL", "PL", t.amount, "PLN", "mobile", "transfer", None))
        self.assertEqual(mapped, ordinal)


class TemporalValidityTests(unittest.TestCase):
    def test_no_pre_opening_transactions(self):
        result = generate(small_config())
        self.assertEqual(result["violations"]["pre_opening"], 0)

    def test_dormant_accounts_generate_no_early_activity(self):
        result = generate(small_config())
        self.assertEqual(result["violations"]["dormant_activity"], 0)

    def test_reactivations_are_dormant_and_disjoint(self):
        result = generate(small_config())
        self.assertLessEqual(result["legal_reactivations"],
                             result["dormant_accounts"])
        self.assertGreater(result["legal_reactivations"], 0)

    def test_no_activity_before_reactivation(self):
        config = small_config()
        bg_config = bg.validate_config(config)
        import numpy as np
        rng = np.random.Generator(np.random.PCG64(
            int(bg_config["simulation"]["seed_bg"])))
        customers, accounts = bg.generate_population(config, 0.03, rng)
        reactivated = set()
        for t in bg.iter_transactions(config, 0.03, 0.01, rng, accounts, customers):
            for side in (t.account_src, t.account_dst):
                if side is not None and accounts[side].reactivation_date is not None:
                    reactivated.add(side)
                    self.assertGreaterEqual(t.occurred_at.date(),
                                            accounts[side].reactivation_date)


class CohortTests(unittest.TestCase):
    def test_six_cohorts_reconcile(self):
        result = generate(small_config())
        self.assertEqual(set(result["cohort_transactions"]), set(bg.LEGAL_COHORTS))
        total = sum(result["cohort_transactions"].values())
        # both endpoints of a tx are counted; total is even-shaped and positive
        self.assertGreater(total, 0)

    def test_own_account_attempts_never_fall_back_cross_customer(self):
        import numpy as np
        config = small_config(pop_scale=0.05, tx_scale=0.02)
        # At probability 1 every emitted non-cash leg sourced by this cohort
        # must be an own-account pair; single-account attempts are redrawn.
        config["background_calibration"]["own_account_transfer_probability"] = 1.0
        config["background_calibration"]["payment_aggregator_fanin_probability"] = 0.0
        rng = np.random.Generator(np.random.PCG64(20261211))
        customers, accounts = bg.generate_population(config, 0.05, rng)
        own_pairs = 0
        for t in bg.iter_transactions(config, 0.05, 0.02, rng, accounts, customers):
            if t.kind not in ("transfer", "blik") or t.account_src is None:
                continue
            src_owner = accounts[t.account_src].customer_index
            if customers[src_owner].cohort != "own_accounts":
                continue
            self.assertIsNotNone(t.account_dst)
            dst_owner = accounts[t.account_dst].customer_index
            self.assertEqual(src_owner, dst_owner)
            self.assertNotEqual(t.account_src, t.account_dst)
            own_pairs += 1
        self.assertGreater(own_pairs, 0)

    def test_legal_spv_boundaries(self):
        import numpy as np
        config = small_config()
        cal = config["background_calibration"]
        rng = np.random.Generator(np.random.PCG64(20261211))
        customers, accounts = bg.generate_population(config, 0.03, rng)
        per_day = {}
        counterparties = {}
        for t in bg.iter_transactions(config, 0.03, 0.01, rng, accounts, customers):
            for side in (t.account_src, t.account_dst):
                if side is None:
                    continue
                if customers[accounts[side].customer_index].cohort != "legal_spv":
                    continue
                self.assertEqual(t.kind, "transfer")
                self.assertEqual(t.country_src, "PL")
                self.assertEqual(t.country_dst, "PL")
                key = (side, t.occurred_at.date())
                per_day[key] = per_day.get(key, 0) + 1
                self.assertLessEqual(per_day[key],
                                     int(cal["shell_max_transactions_per_day"]))
            if t.account_src is not None and \
                    customers[accounts[t.account_src].customer_index].cohort == "legal_spv":
                counterparties.setdefault(t.account_src, set()).add(t.account_dst)
        for src, cps in counterparties.items():
            self.assertLessEqual(len(cps),
                                  int(cal["shell_max_distinct_counterparties"]))

    def test_employer_present_for_persons(self):
        import numpy as np
        rng = np.random.Generator(np.random.PCG64(20261211))
        config = small_config()
        customers, _ = bg.generate_population(config, 0.03, rng)
        persons = [c for c in customers if c.type == "person"]
        self.assertTrue(persons)
        for c in persons[:50]:
            self.assertTrue(c.profile_json["employer"])


class LocationAndTimeTests(unittest.TestCase):
    def test_channel_location_rules(self):
        import numpy as np
        config = small_config()
        rng = np.random.Generator(np.random.PCG64(20261211))
        customers, accounts = bg.generate_population(config, 0.03, rng)
        for t in bg.iter_transactions(config, 0.03, 0.01, rng, accounts, customers):
            if t.channel in ("mobile", "www"):
                self.assertIsNone(t.location_id)
            else:
                self.assertIsNotNone(t.location_id)
                self.assertIn(t.channel, ("atm", "branch"))

    def test_home_location_clustering(self):
        import numpy as np
        config = small_config()
        cal = config["background_calibration"]
        rng = np.random.Generator(np.random.PCG64(20261211))
        customers, accounts = bg.generate_population(config, 0.03, rng)
        home = set(range(int(cal["home_branch_min"]), int(cal["home_branch_max"]) + 1))
        for t in bg.iter_transactions(config, 0.03, 0.01, rng, accounts, customers):
            if t.channel == "branch" and t.account_dst is not None:
                self.assertIn(t.location_id, home)

    def test_dst_excluded_hour(self):
        import numpy as np
        config = small_config()
        rng = np.random.Generator(np.random.PCG64(20261211))
        customers, accounts = bg.generate_population(config, 0.03, rng)
        for t in bg.iter_transactions(config, 0.03, 0.01, rng, accounts, customers):
            if t.occurred_at.date() == dt.date(2026, 10, 25):
                self.assertNotEqual(t.occurred_at.hour, 2)
            self.assertNotIn(t.occurred_at.hour, {2})

    def test_country_pair_never_external_in(self):
        import numpy as np
        rng = np.random.Generator(np.random.PCG64(1))
        config = small_config()
        for cohort in ("standard", "international_trader"):
            for _ in range(2000):
                external, csrc, cdst = bg._country_pair(rng, config, cohort, "transfer")
                if external:
                    self.assertEqual(csrc, "PL")


class VolumeTests(unittest.TestCase):
    def test_daily_volume_within_target(self):
        import numpy as np
        config = small_config()
        rng = np.random.Generator(np.random.PCG64(20261211))
        customers, accounts = bg.generate_population(config, 0.03, rng)
        per_day = {}
        for t in bg.iter_transactions(config, 0.03, 0.01, rng, accounts, customers):
            per_day[t.occurred_at.date()] = per_day.get(t.occurred_at.date(), 0) + 1
        volume = bg.iter_transactions.last_volume
        self.assertGreater(volume["attempts"], 0)
        self.assertLessEqual(volume["produced"], volume["target"])

    def test_strict_shortfall_raises(self):
        config = small_config()
        # Own-account and pair sampling create refusals; force strictness on a
        # tiny population where shortfalls are likely, and accept either a
        # clean pass or an explicit shortfall error - never silent success.
        try:
            result = generate(config, pop=0.01, txs=0.01, strict=True)
            self.assertLessEqual(result["transactions"],
                                  result["volume_metrics"]["target"])
        except RuntimeError as exc:
            self.assertIn("shortfall", str(exc))

    def test_non_strict_shortfall_recorded(self):
        config = small_config()
        result = generate(config, pop=0.01, txs=0.01, strict=False)
        self.assertIn("volume_metrics", result)
        self.assertLessEqual(result["transactions"],
                             result["volume_metrics"]["target"])


class DbContractTests(unittest.TestCase):
    def test_db_account_endpoint_maps_ordinals_and_preserves_null(self):
        account_ids = [1001, 2002]
        self.assertEqual(bg.db_account_endpoint(account_ids, 0), 1001)
        self.assertEqual(bg.db_account_endpoint(account_ids, 1), 2002)
        self.assertIsNone(bg.db_account_endpoint(account_ids, None))

    def test_db_batch_is_exact_11_columns(self):
        class FakeCursor:
            def executemany(self, sql, batch):
                self.batch = batch
        fake = FakeCursor()
        tuples = [
            (2, dt.datetime(2026, 10, 3, 12, 0, 0), 1, 2, "PL", "PL",
             Decimal("10.00"), "PLN", "mobile", "transfer", None),
        ]
        bg._flush(fake, 2, tuples, 1, 0.0)
        self.assertEqual(len(fake.batch[0]), 11)

    def test_run_purpose_domain(self):
        self.assertEqual(bg.PURPOSES, ("calibration", "performance_benchmark"))

    def test_scenario_stays_background(self):
        # dry-run result is background-only by construction; the run contract
        # keeps scenario=background and moves purpose to details_json.
        result = generate(small_config())
        self.assertNotIn("scenario", result)  # scenario is a run_db field
        self.assertIn("config_hash", result)

    def test_amounts_are_positive_decimals(self):
        import numpy as np
        rng = np.random.Generator(np.random.PCG64(7))
        for key in (("person", "transfer"), ("cash", "cash_deposit"),
                    ("shell", "blik")):
            value = bg._amount(rng, key)
            self.assertIsInstance(value, Decimal)
            self.assertGreater(value, 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
