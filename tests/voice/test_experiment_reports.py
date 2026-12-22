"""Synthetic fixtures only. Nothing in this suite opens the live report."""
from dataclasses import replace
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
from uuid import UUID

from experiment_harness import CHECKER
import voice_experiment

voice_experiment.__path__.append(str(CHECKER / "voice_experiment"))
from voice_experiment import acoustics, check, contract as c, diagnostics as d, report_contract as r

from test_experiment_classification import Classification as Classification

print("Synthetic fixtures only — private outcome diagnostics", flush=True)
DEPLOY = r.Deployment(1, "a"*40, "b"*40, *["c"*64]*4, "2026.11.2", "26.11.0-3",
                      "2026.12.0", "1.19", "sEvGe9OwdHzYMnAxOHZM", True)
R10 = "experimental-R10"


def timing():
    return acoustics.observe(r.Timing(1, mic_hz=16000, speaker_hz=24000, channels=1,
                                      sample_bits=16, buffered_samples=240, overlap=True,
                                      echo_rejected=True),
                             clock="phone", group=1, hz=10000, start=(0, 0),
                             onset=(5000, 5000), stop=(19998, 19998), error_us=100)


def fixture():
    rows = []
    def add(trial, pair=None, background="quiet", endpoint="house"):
        index = len(rows) + 1
        t = timing()
        if trial == "control":
            t = replace(t, onset=None, overlap=False)
        rows.append(r.Attempt(index, index, index + 1000, DEPLOY,
                              "simulated" if endpoint == "second-room" else "real",
                              endpoint, background, trial, "pass", (t,),
                              tv_level=0 if background == "quiet" else 30, position="seat",
                              pair=pair, spoken=True, concise=True, voice_match=True,
                              verified_owner=True, restored=True, false_cut=False,
                              intelligible=True, opening_intact=True, correct_once=True,
                              **dict.fromkeys(d.HAZARDS, False)))
    for i in range(20):
        for trial in ("correction", "control"):
            add(trial, i + 1, "quiet" if i < 10 else "tv")
    for trial in ("mute", "timer", "music", "restart", "rollback", "concurrent-phone"):
        add(trial)
    add("second-room", endpoint="second-room")
    add("correction", 1, endpoint="phone")
    for trial in ("short-answer", "refusal"):
        add(trial, 21)
        add(trial, 21, endpoint="phone")
    return r.Report(1, tuple(rows), len(rows), False, False)


def edit(report, index, **changes):
    rows = list(report.attempts)
    rows[index] = replace(rows[index], **changes)
    return replace(report, attempts=tuple(rows))


class Reports(unittest.TestCase):
    def setUp(self):
        self.report = fixture()
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "report.json"
        self.store = d.Store(self.path, lambda: 100)

    def test_private_retention_and_feedback(self):
        s = self.store
        seq = s.begin(DEPLOY, "real", "house", "quiet", "correction")
        i, key = UUID(int=1), UUID(int=2)
        events = d.Events(s, seq, i, iter([100, 300, 400]).__next__)
        for message in (c.Mic(i, 0, 0, 16000, b"secret"*40), c.Allocated(i, key, 0),
                        c.Speaker(i, 0, 0, 16000, bytes(640), key),
                        c.Cancel(i, key), c.Progress(i, key, None), c.Allocated(i, UUID(int=3), 1)):
            events.event(message)
        events.acoustic(key, clock="phone", group=1, hz=16000, start=(0, 1),
                        onset=(5000, 5100), stop=(9000, 9100), error_us=30)
        events.feedback("missed-opening")
        s.feedback(seq, "late-stop")
        s.review(seq, restored=True)
        with self.assertRaises(ValueError):
            s.feedback(seq, "private text")
        self.assertEqual(self.path.stat().st_mode & 0o777, 0o600)
        self.assertNotIn(b"secret", self.path.read_bytes())
        row, = r.load_report(self.path.read_bytes()).attempts
        # An upgrade must preserve historical facts and the safety latch.
        previous = self.path.read_bytes().replace(b"26.11.0-3", b"26.11.0-2")
        self.path.write_bytes(previous)
        s.expire(101)
        old = r.load_report(self.path.read_bytes())
        self.assertEqual(old.attempts[0].deployment.project, "26.11.0-2")
        self.path.write_bytes(r.dump_report(replace(old, safety_failure=True)))
        s.expire(row.expires_s)
        expired = r.load_report(self.path.read_bytes())
        self.assertTrue(expired.safety_failure)
        self.assertEqual(expired.attempts, ())
        with self.assertRaises(ValueError):
            r.load_report(previous.replace(b"26.11.0-2", b"26.11.0-1"))
        first, second = row.responses
        self.assertEqual((first.mic_hz, first.speaker_hz, first.cancellation.us, first.flush.us,
                          first.played_lower, second.response), (16000, 16000, 200, 300, None, 2))
        self.assertEqual(row.feedback, ("missed-opening", "late-stop"))
        self.assertTrue(row.restored)
        self.assertEqual(first.onset.clock, "phone")
        rows = tuple(replace(row, sequence=i) for i in range(1, 257))
        self.path.write_bytes(r.dump_report(r.Report(1, rows, 256, False, False)))
        s.record(replace(row, sequence=257))
        capped = r.load_report(self.path.read_bytes())
        self.assertEqual((len(capped.attempts), capped.attempts[0].sequence), (256, 2))
        self.assertTrue(capped.history_lost)
        stopped = []
        d.Events(s, 257, i, lambda: 0).finish(stop=lambda: stopped.append(True), crashed=True)
        self.assertEqual(stopped, [True])
        s.expire(100 + r.RETENTION)
        restarted = d.Store(self.path, lambda: 200)
        restarted.cleanup()
        self.assertEqual(r.load_report(self.path.read_bytes()), r.Report(1, (), 257, True, True))
        with self.assertRaises(PermissionError):
            restarted.record(replace(row, sequence=258))

    def test_verified_handback_recovery_preserves_failed_evidence(self):
        s = self.store
        seq = s.begin(DEPLOY, "real", "house", "unknown", "unclassified")
        s.review(seq, verified_owner=True, restored=False)
        self.assertEqual(r.load_report(self.path.read_bytes()).rearm_device, DEPLOY.device_digest)
        legacy = json.loads(self.path.read_bytes())
        del legacy["rearm_device"]
        self.path.write_bytes(json.dumps(legacy).encode())
        with self.assertRaises(PermissionError):
            s.begin(DEPLOY, "real", "house", "unknown", "unclassified")
        with self.assertRaises(PermissionError):
            s.after_rehearsal(replace(DEPLOY, device_digest="b"*64))
        for field in d.HAZARDS:
            row = legacy["attempts"][0]
            row[field] = True
            self.assertIsNone(r.load_report(json.dumps(legacy).encode()).rearm_device)
            row[field] = None
        self.assertIsNone(r.load_report(json.dumps(dict(legacy, history_lost=True)).encode()).rearm_device)
        following = s.after_rehearsal(DEPLOY)
        s.review(following, verified_owner=True, restored=True)
        report = r.load_report(self.path.read_bytes())
        self.assertTrue(report.safety_failure)
        self.assertIs(report.attempts[0].restored, False)
        self.assertEqual(check.assess(R10, report, 100), "fail")
        s.review(following, missed_mute=True)
        with self.assertRaises(PermissionError):
            s.after_rehearsal(DEPLOY)

    def test_acoustic_clock_and_uncertainty(self):
        t = timing()
        self.assertEqual(acoustics.interval(t.onset, t.audible_stop), (1499600, 1500000))
        for changes in (dict(group=2), dict(clock="estimate"), dict(uncertainty_us=None),
                        dict(uncertainty_us=101)):
            changed = replace(t, audible_stop=replace(t.audible_stop, **changes))
            self.assertEqual(check.assess(R10, edit(self.report, 0, responses=(changed,)), 100), "pending")

    def test_r8_nearest_rank_misses_and_controls(self):
        one = edit(self.report, 6, opening_intact=False)
        self.assertEqual(check.assess("R8", one, 100), "pass")
        self.assertEqual(check.assess("R8", edit(one, 12, correct_once=False), 100), "fail")
        t = timing()
        late_start = replace(t, onset=replace(t.onset, us=1100000))
        early = self.report
        for index in range(0, 16, 2):
            early = edit(early, index, responses=(late_start,))
        self.assertEqual(check.assess("R8", early, 100), "fail")
        self.assertEqual(check.assess(R10, early, 100), "fail")
        t = timing()
        slow = replace(t, audible_stop=replace(t.audible_stop, us=2100000))
        two = edit(one, 8, responses=(slow,))
        self.assertEqual(check.assess("R8", two, 100), "fail")
        self.assertEqual(check.assess("R8", edit(one, 39, feedback=("false-cut",)), 100), "fail")
        self.assertEqual(check.assess("R8", edit(one, 39, tv_level=17), 100), "pending")

    def test_r10_first_matching_overlap_and_handback(self):
        later = edit(self.report, 6, intelligible=False)
        self.assertEqual(check.assess(R10, later, 100), "pass")
        for bad in (edit(later, 4, intelligible=False), edit(later, 21, false_cut=True),
                    edit(later, 20, responses=(replace(timing(), overlap=False),)),
                    edit(later, 0, restored=False)):
            self.assertEqual(check.assess(R10, bad, 100), "fail")
        self.assertEqual(check.assess(R10, edit(later, 0, verified_owner=None), 100), "pending")

    def test_spoken_pairs_and_safety_failures(self):
        for change in (dict(spoken=False), dict(voice_match=False), dict(concise=False)):
            self.assertEqual(check.assess("R8", edit(self.report, -1, **change), 100), "fail")
        self.assertEqual(check.assess("R8", edit(self.report, -1, pair=99), 100), "pending")
        for field in d.HAZARDS:
            for mode in ("R8", R10):
                self.assertEqual(check.assess(mode, edit(self.report, 0, **{field: True}), 100), "fail")

    def test_read_only_rejects_stale_synthetic_and_missing(self):
        def read(now=100, deployment=DEPLOY):
            return check.read(R10, now, self.path, os.geteuid(), lambda _: deployment)
        self.assertEqual(read()[0], "pending")
        self.assertFalse(self.path.exists())
        self.store.record(self.report.attempts[0])
        data = r.dump_report(self.report)
        self.path.write_bytes(data)
        self.assertEqual(read()[0], "pass")
        self.path.chmod(0o644)
        self.assertEqual(read()[0], "pending")
        self.path.chmod(0o600)
        self.assertNotIn(DEPLOY.device_digest, str(read()))
        self.assertEqual(read(1100)[0], "pending")
        self.assertEqual(read(deployment=replace(DEPLOY, ha="other"))[0], "pending")
        self.assertEqual(self.path.read_bytes(), data)
        for row in (edit(self.report, 0, origin="simulated"), edit(self.report, 2, pair=1),
                    replace(self.report, history_lost=True)):
            self.path.write_bytes(r.dump_report(row))
            self.assertEqual(read()[0], "pending")
        revisions = self.path.with_name("installed")
        revisions.write_text(DEPLOY.config_commit + "\n" + DEPLOY.mentat_commit)
        current = self.path.with_name("preflight")
        original = d.read_private
        def private(path, owner):
            if path == current:
                self.assertEqual(owner, 0)
                owner = os.geteuid()
            return original(path, owner)
        with (patch.multiple(d, SYSTEM=self.path.parent, CURRENT=current,
                             REVISIONS=revisions, read_private=private),
              patch.object(d.time, "time", return_value=100)):
            old = {d.PRIMARY: replace(DEPLOY, project="26.11.0-2")}
            with self.assertRaises(ValueError):
                d.publish(old, old)
            d.publish({d.PRIMARY: DEPLOY}, {d.PRIMARY: replace(DEPLOY)})
            self.assertEqual(d.running(100), DEPLOY)
            with self.assertRaises(ValueError):
                d.running(401)
            revisions.write_text("changed")
            with self.assertRaises(PermissionError):
                d.running(100)
            with self.assertRaises(PermissionError):
                d.publish({d.PRIMARY: DEPLOY}, {d.PRIMARY: replace(DEPLOY, config_digest="d"*64)})
            self.assertFalse(current.exists())
        self.path.write_bytes(b'{"version":1,' + data[1:])
        self.assertEqual(read()[0], "pending")
