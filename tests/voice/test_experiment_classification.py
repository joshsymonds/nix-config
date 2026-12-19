"""Synthetic HA reservations in a private temporary deployment."""
from dataclasses import asdict, replace
import json
import os
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

from voice_experiment import acoustics, check, diagnostics as d, report_contract as r


class Classification(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.now = 100
        self.enterContext(patch.multiple(
            d, READY=root / "ready", CURRENT=root / "current", SYSTEM=root, REVISIONS=root / "revisions",
            REPORT=root / "private/report.json", time=SimpleNamespace(time=lambda: self.now)))
        self.binding = SimpleNamespace(satellite="test-satellite", device="private-device", area="room")
        self.deployment = d.deployment(
            "a"*40, "b"*40, config=dict(enabled=True), device=vars(self.binding),
            endpoints=dict(house=True), style=dict(short=True), firmware="2026.11.2",
            project="26.11.0-2", ha="2026.12.0", api="1.19", voice="sEvGe9OwdHzYMnAxOHZM")
        d.REVISIONS.write_text("a"*40 + "\n" + "b"*40)
        d.READY.write_text(json.dumps([str(root.resolve()), {d.PRIMARY: asdict(self.deployment)}]))

    def snapshot(self):
        return d.snapshot(d.REPORT, os.geteuid())

    def scores(self, expected, counts):
        data = d.REPORT.read_bytes()
        for name, count in zip(("R8", "experimental-R10"), counts, strict=True):
            status, lines = check.read(name, self.now, d.REPORT, os.geteuid(),
                                       lambda now: self.deployment)
            self.assertEqual(status, expected, lines)
            for background, line in zip(("quiet", "tv"), lines[:2], strict=True):
                self.assertTrue(line.startswith(
                    f"{background} corrections={count} controls={count} "), line)
            self.assertEqual(d.REPORT.read_bytes(), data)

    def test_recovery_and_expiry_are_per_speaker(self):
        kitchen = SimpleNamespace(satellite="other-satellite", device="other-device", area="k")
        other = d.deployment(
            "a"*40, "b"*40, config=dict(enabled=True), device=vars(kitchen),
            endpoints=dict(house=True), style=dict(short=True), firmware="2026.11.2",
            project="26.11.0-2", ha="2026.12.0", api="1.19", voice="sEvGe9OwdHzYMnAxOHZM")
        observed = {d.PRIMARY: self.deployment, "kitchen": other}
        d.publish(observed, observed)
        private = d.read_private
        with (patch.object(d, "read_private", side_effect=lambda path, owner: private(path, os.geteuid())),
              patch("grp.getgrnam", return_value=SimpleNamespace(gr_gid=os.getgid())),
              patch.object(d.os, "chown")):
            self.assertEqual(d.running(self.now, "kitchen"), other)
            d.authorize()
        with self.assertRaises(PermissionError):
            d.check_ready(SimpleNamespace(**{**vars(kitchen), "area": "room"}))
        primary, first = d.begin_trial(self.binding)
        secondary, second = d.begin_trial(kitchen)
        self.assertEqual((first, second), (1, 1))
        self.assertEqual(primary.path, d.REPORT)
        self.assertEqual(secondary.path.name, "report-kitchen.json")
        primary.feedback(first, "late-stop")
        before = d.REPORT.read_bytes()
        secondary.review(second, verified_owner=True, restored=False)
        with self.assertRaises(PermissionError):
            d.check_ready(kitchen)
        self.assertEqual(d.check_ready(kitchen, persistent=True), other)
        secondary.review(second, missed_mute=True)
        with self.assertRaises(PermissionError):
            d.begin_trial(kitchen, rehearsed=True)
        self.assertEqual(d.REPORT.read_bytes(), before)
        self.assertEqual(d.check_ready(self.binding), self.deployment)
        self.now += r.RETENTION + 1
        d.expire_reports()
        for store, failed in ((primary, False), (secondary, True)):
            report = d.snapshot(store.path, os.geteuid())
            self.assertEqual(report.attempts, ())
            self.assertEqual(report.high_water, 1)
            self.assertIs(report.safety_failure, failed)
        with self.assertRaises(PermissionError):
            d.check_ready(kitchen, persistent=True)
        self.assertEqual(d.begin_trial(self.binding)[1], 2)
        with self.assertRaises(PermissionError):
            d.publish(observed, {d.PRIMARY: self.deployment})
        self.assertFalse(d.CURRENT.exists())
        with self.assertRaises(ValueError):
            d.report_path("../kitchen")

    def test_ha_trial_classification_reaches_both_scorers(self):
        expected = []
        for pair in range(1, 21):
            quiet = pair <= 10
            for trial in ("correction", "control"):
                correction = trial == "correction"
                store, seq = d.begin_trial(self.binding)
                self.now += 1
                store.feedback(seq, "late-stop")
                measured = acoustics.observe(
                    r.Timing(1), clock="phone", group=1, hz=16000, start=(0, 0),
                    onset=(8000, 8000) if correction else None, stop=(16000, 16000), error_us=1)
                store.timing(seq, 1, mic_hz=16000, speaker_hz=24000, channels=1, sample_bits=16,
                             buffered_samples=240, echo_rejected=True, overlap=correction,
                             onset=measured.onset, audible_start=measured.audible_start,
                             audible_stop=None if seq in (1, 8) else measured.audible_stop)
                store.review(seq, verified_owner=True, restored=True, outcome="pass",
                             false_cut=False, opening_intact=True, correct_once=True,
                             intelligible=True, **dict.fromkeys(d.HAZARDS, False))
                row = self.snapshot().attempts[-1]
                conditions = dict(background="quiet" if quiet else "tv", trial=trial,
                                  position="seat", tv_level=0 if quiet else 30, pair=pair)
                expected.append(replace(row, **conditions))
                store.review(seq, **conditions)
        self.assertEqual(self.snapshot(), r.Report(1, tuple(expected), 40, False, False))
        self.scores("pending", (10, 3))
        # The fourth quiet control still lacks a stop outside R10's first three.
        store.timing(1, 1, audible_stop=measured.audible_stop)
        self.assertEqual(check.assess("experimental-R10", self.snapshot(), self.now), "pass")
        store.timing(8, 1, audible_stop=measured.audible_stop)
        store.feedback(2, "false-cut")
        self.scores("fail", (10, 3))

    def test_ha_trial_classification_is_atomic_and_once(self):
        store, seq = d.begin_trial(self.binding)
        valid = dict(background="quiet", trial="correction", pair=1, position="near", tv_level=0)
        store.feedback(seq, "missed-opening")
        store.review(seq, outcome="fail", opening_intact=False, crashed=False)
        self.scores("pending", (0, 0))

        def reject(number, observations):
            data = d.REPORT.read_bytes()
            with self.assertRaises(ValueError):
                store.review(number, **observations)
            self.assertEqual(d.REPORT.read_bytes(), data)

        for field in valid:
            reject(seq, {k: v for k, v in valid.items() if k != field})
        for changes in (dict(background="unknown"), dict(background="tv"), dict(tv_level=1),
                        dict(background="tv", tv_level=-1), dict(tv_level=False), dict(pair=0),
                        dict(pair=True), dict(pair=1.0), dict(position="private-device"),
                        dict(trial="mute"), dict(outcome="pass"), dict(opening_intact=True),
                        dict(responses=()), dict(onset=True)):
            reject(seq, valid | changes)
        reject(seq + 1, valid)
        for origin, endpoint in (("simulated", "house"), ("real", "phone"), ("real", "second-room")):
            reject(store.begin(self.deployment, origin, endpoint, "unknown", "unclassified"), valid)
        reject(store.begin(replace(self.deployment, verified=False), "real", "house",
                           "unknown", "unclassified"), valid)
        reject(store.begin(self.deployment, "real", "house", "unknown", "unclassified", pair=1), valid)
        ordinary = store.begin(self.deployment, "real", "house", "unknown", "unclassified")
        store.review(seq, crashed=True)
        before = self.snapshot()
        store.review(seq, **valid)
        self.assertEqual(self.snapshot(), replace(before, safety_failure=True, attempts=(
            replace(before.attempts[0], **valid), *before.attempts[1:])))
        reject(seq, valid)
        reject(seq, valid | dict(position="far"))
        reject(seq, dict(crashed=False))
        store.review(seq, restored=False)
        self.assertIs(self.snapshot().attempts[0].restored, False)
        self.assertEqual(d.REPORT.stat().st_mode & 0o777, 0o600)
        self.assertNotIn(b"private-device", d.REPORT.read_bytes())
        self.now += r.RETENTION
        reject(ordinary, valid)
