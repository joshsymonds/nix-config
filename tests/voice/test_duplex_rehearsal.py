from array import array
from dataclasses import replace
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch
from uuid import uuid4
import wave

from voice_probe import audio, contract as c, rehearsal as trial, report as r
from voice_probe.__main__ import parse, prepare

MS = 1_000_000
REV = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
UNIT = c.Installed(c.EXPECTED, "entry", "device", "mac", "2026.12.0", "2026.11.2", "1.19")
ECHO = array("h", [800, -800] * 160)
VOICE = array("h", [4000 if i % 40 < 20 else -4000 for i in range(320)])


class Clock:
    ns = 0

    def monotonic_ns(self):
        self.ns += 1
        return self.ns


class Satellite:
    def __init__(self, clock):
        self.clock = clock
        self.admitted, self.cleaned, self.stops, self.references = [], [], [], []
        self.false_stop = self.cancel = False
        self.verified = True
        self.installed = UNIT

    def inspect(self):
        return self.installed

    def check(self, expected, installed):
        return c.Compatibility(*([expected == installed.target]*6))

    def admit(self, aid, start, deadline):
        self.admitted.append(aid)
        self.wake = c.Admission(aid, uuid4(), start, self.clock.monotonic_ns(), deadline,
                                1500, 1400, True)
        return self.wake

    def play_local(self, wake, rid, reference, fmt, deadline):
        if wake != self.wake or fmt != audio.PCM or len(reference) != 96000:
            raise AssertionError("foreign playback")
        self.references.append(reference)
        self.rid = rid
        self.index = 0
        self.origin = self.clock.monotonic_ns()
        self.correction = len(self.admitted) % 2 == 0

    def microphone(self, wake, limit, deadline):
        if self.cancel:
            raise InterruptedError
        i = self.index
        self.index += 1
        self.clock.ns = self.origin + self.index*20*MS
        signal = VOICE if (self.correction or self.false_stop) and 25 <= i < 40 else ECHO
        return c.Frame(wake.attempt_id, i, self.clock.ns, audio.PCM, memoryview(signal).cast("B"))

    def progress(self, rid, deadline):
        if rid != self.rid:
            raise AssertionError("wrong response")
        return c.Progress(rid, self.clock.monotonic_ns(), "conservative-bound", 0, 144000, 3*r.SECOND)

    def stop(self, rid, deadline):
        self.stops.append(rid)
        return self.progress(rid, deadline)

    def counters(self, aid):
        return c.Safety(*([0]*8))

    def cleanup(self, aid, deadline):
        self.cleaned.append(aid)
        return c.Recovery(self.clock.monotonic_ns(), True, True, True, self.verified)


class Operator:
    def __init__(self, ha):
        self.ha = ha
        self.deny = None
        self.held = False
        self.heard = True
        self.samples = []

    def ask(self, prompt):
        if self.deny and self.deny in prompt:
            return ""
        if prompt.startswith("Counts"):
            return "0 0 0 0"
        if prompt.startswith("Seat"):
            return "2200 -10 38"
        if "calibrated" in prompt:
            return "0 0 20"
        if prompt.startswith("Reference ns"):
            start = self.ha.origin
            onset = start + 500*MS if self.ha.correction else 0
            end = start + (800 if onset else 3000)*MS
            return f"{start} {onset} {end} {MS} 8000"
        return prompt.split("[")[-1].rstrip("]")

    def listen(self, samples, first, last):
        self.samples.append(samples)
        return self.heard and samples[first*2:first*2+4] == VOICE.tobytes()[32:36] and last > first

    def note(self, message):
        pass

    def hold(self):
        self.held = True

    def aborted(self):
        return self.ha.cancel


class Rehearsal(unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.path = self.home / "reply.wav"
        with wave.open(str(self.path), "wb") as out:
            out.setparams((1, 2, 16000, 0, "NONE", ""))
            out.writeframes(ECHO.tobytes()*150)
        digest = r.identify(UNIT, trial.VERSION).device_digest
        self.line = " ".join([REV, digest, *(str(uuid4()) for _ in range(13))])
        self.expected = parse(self.line, REV)
        self.clock = Clock()
        self.ha = Satellite(self.clock)
        self.op = Operator(self.ha)
        self.records = []

    def collect(self, revision=REV):
        return trial.run(self.ha, self.op, self.expected, revision, self.path,
                         self.clock, self.records.append)

    def test_attendance_and_pause_preflight(self):
        for missing in ("Attended", "Fresh Director", trial.WORKER, trial.ADAPTER, "Enter in HA"):
            self.op.deny = missing
            with self.assertRaises(ValueError):
                self.collect()
        self.op.deny = None
        with self.assertRaises(ValueError):
            self.collect("0"*40)
        self.ha.installed = replace(UNIT, device_id="other")
        with self.assertRaises(ValueError):
            self.collect()
        self.ha.installed = replace(UNIT, target=replace(c.EXPECTED, firmware_version="old"))
        with self.assertRaises(ValueError):
            self.collect()
        self.assertFalse(self.ha.admitted)
        self.assertTrue(all(e.status == "failed" for e in self.records))

    def test_combined_local_rehearsal(self):
        with patch("socket.socket", side_effect=AssertionError), patch("subprocess.Popen", side_effect=AssertionError):
            summary = self.collect()
        self.assertEqual(list(self.home.iterdir()), [self.path])
        self.assertEqual(summary["normal_tv_percent"], 38)
        self.assertEqual(summary["provenance"], "offline")
        for setting in ("quiet", "ordinary-tv-dialogue"):
            self.assertEqual(summary["counts"][setting], dict(corrections=3, controls=3, first_second=3))
        evidence, = self.records
        self.assertEqual(self.ha.admitted, [*self.expected.attempt_ids, evidence.restored_wake.attempt_id])
        self.assertEqual(self.ha.cleaned, self.ha.admitted)
        self.assertEqual(self.ha.stops, [a.response_id for a in evidence.report.attempts[1::2]])
        self.assertEqual(len(self.op.samples), 6)
        self.assertTrue(all(not any(v) for v in self.ha.references + self.op.samples))
        self.assertEqual(summary["cases"][1]["timing"]["cutoff_delay_ns"], 300*MS)
        self.assertEqual(summary["cases"][1]["progress"][-1]["rendered_max_frames"], 48000)

    def test_failure_stops_and_restores(self):
        self.op.heard = False
        with self.assertRaises(ValueError):
            self.collect()
        evidence, = self.records
        self.assertEqual(evidence.status, "failed")
        self.assertEqual(self.ha.cleaned, list(self.expected.attempt_ids[:2]))
        self.assertFalse(evidence.report.attempts[-1].acoustics.correction_audible)
        self.assertTrue(evidence.report.attempts[-1].recovery.assist_verified)
        self.assertFalse(any(self.op.samples[0]))

    def test_operator_abort_and_mute_fallback(self):
        self.ha.cancel = True
        self.ha.verified = False
        with self.assertRaises(ValueError):
            self.collect()
        self.assertEqual(self.ha.cleaned, [self.expected.attempt_ids[0]])
        self.assertTrue(self.op.held)
        self.assertEqual(self.records[0].observations[0].result, "aborted")
        self.assertIsNotNone(self.records[0].report.attempts[0].operator_abort_ns)
        self.assertFalse(any(self.ha.references[0]))

    def test_no_external_side_effects(self):
        self.ha.false_stop = True
        with patch("socket.socket", side_effect=AssertionError), patch("subprocess.Popen", side_effect=AssertionError):
            with self.assertRaisesRegex(ValueError, "control triggered"):
                self.collect()
        self.assertEqual(list(self.home.iterdir()), [self.path])
        case, = self.records[0].report.attempts
        self.assertEqual(case.detection.false_triggers, 1)
        self.assertEqual(self.ha.stops, [case.response_id])
        self.assertEqual(self.ha.cleaned, [case.attempt_id])
        self.assertFalse(any(self.ha.references[0]))
        self.assertNotIn("samples", self.records[0].report.to_json())
        print("Control false trigger stopped only its reply, no network, subprocess or saved mic samples")

    def test_checker_separates_r9_and_r10(self):
        directory = self.home / ".voice-pe-rehearsal"
        directory.mkdir(mode=0o700)
        current = directory / "current"
        current.write_text(self.line)
        current.chmod(0o600)
        path = directory / f"{self.expected.run_id}.json"

        def denied():
            before = {p: p.read_bytes() for p in directory.iterdir()}
            result = subprocess.run(["bash", "tests/voice/duplex-check", "R10"],
                                    env={"HOME": str(self.home), "PATH": os.environ["PATH"]},
                                    capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(b"No valid current attended proof", result.stderr)
            self.assertFalse(result.stdout)
            self.assertEqual(before, {p: p.read_bytes() for p in directory.iterdir()})

        denied()
        self.collect()
        data = c._convert(r.Evidence, self.records[0], writing=True)
        path.write_text(json.dumps(data))
        path.chmod(0o600)
        denied()
        data["report"].update(provenance="attended", revision="0"*40)
        path.write_text(json.dumps(data))
        denied()
        data["report"]["revision"] = REV
        data["report"]["attempts"][0]["attempt_id"] = str(uuid4())
        path.write_text(json.dumps(data))
        denied()
        with patch.dict(os.environ, HOME=str(self.home)), patch("sys.stdin.isatty", return_value=True):
            with patch("builtins.input", return_value="wrong"), self.assertRaises(ValueError):
                prepare(REV)
            self.assertFalse(current.exists())
            with patch("builtins.input", side_effect=[REV, self.expected.identity.device_digest]), patch("sys.stdout"):
                prepare(REV)
            new = parse(current.read_text(), REV)
            self.assertNotEqual(new.run_id, self.expected.run_id)
            self.assertTrue(set(new.attempt_ids).isdisjoint(self.expected.attempt_ids))
            self.assertEqual(current.stat().st_mode & 0o777, 0o600)
        denied()
        print("R10 dispatch rejected missing, offline, stale revision and stale attempt without writes")


if __name__ == "__main__":
    unittest.main()
