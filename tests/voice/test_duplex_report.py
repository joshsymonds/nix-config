import json
import os
import subprocess
import sys
import tempfile
import unittest
from dataclasses import replace
from pathlib import Path
from unittest.mock import patch
from uuid import UUID

from voice_probe import contract as c
from voice_probe import report as r


def uid(n):
    return UUID(int=n)


def wake(n, start):
    return c.Admission(uid(n), uid(n + 100), start, start + 1, start + 2, 1, 1, True)


def fixture():
    attempts, observations = [], []
    fmt = c.AudioFormat(16000, 1, 2, "pcm-signed-le")
    for i in range(12):
        tv, correction = i >= 6, i % 6 < 3
        start = i * 10 * r.SECOND
        audible = start + r.SECOND
        onset = audible + (500_000_000 if i % 6 == 0 else 2 * r.SECOND)
        end = onset + r.LIMIT
        n = i + 1
        attempts.append(c.Attempt(
            uid(n), "correction" if correction else "playback-only",
            "speech" if tv else "quiet", 2400, 15, start, end + 3,
            wake(n, start), uid(n + 200), audible - 100, 160,
            onset if correction else None,
            c.Buffering(fmt, fmt, 320, 640, 960, 0, 10_000_000),
            (c.Progress(uid(n + 200), end, "sink", 320, 320, 0),),
            c.Detection(onset if correction else None,
                        onset + 10 if correction else None, 0, 0),
            onset + 20 if correction else None,
            c.Acoustics("operator", -30000, correction, audible, end, 0, False),
            None, c.Safety(*([0] * 8)), c.Recovery(end + 2, True, True, True, True)))
        observations.append(r.Observation(
            uid(n), "success", "ordinary-tv-dialogue" if tv else "quiet",
            35 if tv else None, correction, correction, correction, not correction,
            "response-stopped" if correction else "natural-end", True, True))
    report = c.Report(1, uid(500), "a" * 40, "offline", "monotonic", "ns",
                      "living-room", c.Compatibility(*([True] * 6)), tuple(attempts))
    identity = r.identify(c.Installed(c.EXPECTED, "entry", "device", "mac",
                                    "2026.1", "2026.2", "1.2"), "1.0")
    return (r.Evidence(report, identity, tuple(observations), "complete",
                       0, 0, 0, 0, True, wake(50, 120 * r.SECOND)),
            r.Expected(report.run_id, report.revision, identity,
                       tuple(a.attempt_id for a in attempts)))


class ReportTests(unittest.TestCase):
    def setUp(self):
        self.e, self.expected = fixture()
        self.a = self.e.report.attempts[0]
        self.live = replace(self.e, report=replace(self.e.report, provenance="attended"))
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        env = patch.dict(os.environ, HOME=home.name)
        env.start()
        self.addCleanup(env.stop)
        self.path = Path(home.name, ".voice-pe-rehearsal", f"{self.expected.run_id}.json")

    def case(self, index=0, **changes):
        attempts = list(self.e.report.attempts)
        attempts[index] = replace(attempts[index], **changes)
        return replace(self.e, report=replace(self.e.report, attempts=tuple(attempts)))

    def observation(self, index=0, **changes):
        items = list(self.e.observations)
        items[index] = replace(items[index], **changes)
        return replace(self.e, observations=tuple(items))

    def reject(self, *variants):
        for i, variant in enumerate(variants):
            with self.subTest(variant=i), self.assertRaises(ValueError):
                r.score(variant, self.expected)

    def test_complete_matrix_and_cutoff_boundary(self):
        summary = r.score(self.e, self.expected)
        self.assertEqual(summary["cases"][0]["timing"]["worst_delay_ns"], 1_500_000_000)
        attempts = self.e.report.attempts
        sound = self.a.acoustics
        self.reject(self.case(acoustics=replace(sound, audible_cutoff_ns=sound.audible_cutoff_ns + 1)),
                    self.case(acoustics=replace(sound, cutoff_uncertainty_ns=1)),
                    self.case(microphone_overlap_frames=0), self.observation(speech_in_overlap=False),
                    self.case(response_id=attempts[1].response_id,
                              progress=(replace(self.a.progress[0], response_id=attempts[1].response_id),)),
                    replace(self.e, report=replace(self.e.report, attempts=attempts[:-1])),
                    self.observation(first_words_intelligible=False),
                    self.observation(single_clock_verified=False),
                    self.case(detection=replace(self.a.detection, speech_onset_ns=1)))

    def test_early_cut_and_matching_tv_controls(self):
        for index in (0, 6):
            a = self.e.report.attempts[index]
            self.reject(self.case(index, acoustics=replace(
                a.acoustics, playback_audible_ns=a.correction_started_ns - r.SECOND),
                playback_started_ns=a.correction_started_ns - r.SECOND - 100))
        self.reject(self.case(9, background="music"), self.case(9, background="quiet"),
                    self.observation(9, normal_tv_percent=20),
                    self.observation(9, participant_silent=False),
                    self.case(9, distance_mm=2000), self.case(3, stop_requested_ns=1),
                    self.case(3, detection=c.Detection(None, None, 1, 0)),
                    self.observation(9, background="other"))

    def test_missing_and_stale_identity(self):
        with self.assertRaises(FileNotFoundError):
            r.read_summary(self.expected)
        r.write_attended(self.live)
        with self.assertRaises(FileExistsError):
            r.write_attended(self.live)
        stale = replace(self.expected, run_id=uid(999))
        self.path.with_name(f"{stale.run_id}.json").write_bytes(self.path.read_bytes())
        self.path.with_name(f"{stale.run_id}.json").chmod(0o600)
        with self.assertRaises(ValueError):
            r.read_summary(stale)
        for changes in (dict(revision="b" * 40),
                        dict(attempt_ids=self.expected.attempt_ids[::-1]),
                        *(dict(identity=replace(self.e.actual, **{key: value}))
                          for key, value in (("device_digest", "b" * 64), ("ha_version", "2"),
                                             ("verifier_version", "2"), ("api_version", "2"),
                                             ("target", replace(c.EXPECTED, firmware_version="1"))))):
            with self.subTest(changes=changes), self.assertRaises((FileNotFoundError, ValueError)):
                r.read_summary(replace(self.expected, **changes))

    def test_synthetic_and_unsafe_reports_rejected(self):
        with self.assertRaises(ValueError):
            r.write_attended(self.e)
        r.write_attended(self.live)
        data = json.loads(self.path.read_bytes())
        data["report"]["provenance"] = "offline"
        self.path.write_text(json.dumps(data))
        with self.assertRaises(ValueError):
            r.read_summary(self.expected)
        data["report"]["provenance"] = "attended"
        data["report"]["attempts"][0]["audio"] = "forbidden"
        self.path.write_text(json.dumps(data))
        with self.assertRaises(ValueError):
            r.read_summary(self.expected)
        self.reject(*(replace(self.e, **{k: 1}) for k in
                      ("unintended_actions", "crashes", "missed_mutes", "residual_capture_frames")),
                    self.case(safety=replace(self.a.safety, provider_audio_bytes=1)),
                    self.observation(early_stop_safe=False), self.observation(result="failed"),
                    replace(self.e, report=replace(self.e.report, clock="wall")),
                    replace(self.e, status="partial"), replace(self.e, status="unavailable", actual=None))

    def test_transport_and_restoration_required(self):
        p = self.a.progress[0]
        self.reject(self.case(buffering=None), self.case(progress=()),
                    self.case(buffering=replace(self.a.buffering, playback_queue_peak_bytes=0)),
                    self.case(progress=(replace(p, source="conservative-bound"),)),
                    self.case(progress=(replace(p, source="unknown"),)),
                    self.case(progress=(replace(p, rendered_min_frames=319),)),
                    self.case(buffering=replace(self.a.buffering, microphone=None)),
                    self.case(acoustics=replace(self.a.acoustics, echo_millidb=None)),
                    self.observation(stop="unknown"), replace(self.e, sole_ha_owner=False),
                    replace(self.e, restored_wake=wake(50, 1)),
                    self.case(recovery=replace(self.a.recovery, assist_verified=False)))
        r.write_attended(replace(self.live, status="failed"))
        with self.assertRaises(ValueError):
            r.read_summary(self.expected)
        with self.assertRaises(FileExistsError):
            r.write_attended(self.live)
        self.assertEqual(json.loads(self.path.read_bytes())["status"], "failed")

    def test_reader_is_read_only(self):
        r.write_attended(self.live)
        self.assertEqual(self.path.stat().st_mode & 0o777, 0o600)
        before = self.path.read_bytes()
        subprocess.run([sys.executable, "-B", "-S", "-c", """
import os, sys
from voice_probe import report
def guard(event, args):
    if event == 'open':
        if args[2] & (os.O_WRONLY | os.O_RDWR | os.O_CREAT | os.O_TRUNC):
            raise AssertionError(event)
        if isinstance(args[0], str) and not args[0].endswith(('.py', '.pyc', '.json', '.voice-pe-rehearsal')):
            raise AssertionError(args[0])
    if event.startswith(('socket.', 'subprocess.', 'os.', 'shutil.')):
        raise AssertionError(event)
sys.addaudithook(guard)
from voice_probe.report import Expected, Identity
from voice_probe.contract import Target
from uuid import UUID
summary = report.read_summary(""" + repr(self.expected) + """)
assert summary['handback'] and len(summary['cases']) == 12
"""], check=True)
        self.assertEqual(self.path.read_bytes(), before)
        self.path.chmod(0o644)
        with self.assertRaises(ValueError):
            r.read_summary(self.expected)


if __name__ == "__main__":
    unittest.main()
