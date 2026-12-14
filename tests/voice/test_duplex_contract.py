import inspect
import json
import subprocess
import sys
import unittest
from dataclasses import replace
from uuid import UUID

from voice_probe import contract as c


class DuplexContract(unittest.TestCase):
    def test_interfaces_import_without_io(self):
        # A fresh interpreter prevents cached imports from hiding side effects.
        subprocess.run([sys.executable, "-B", "-S", "-c", """
import sys

def guard(event, args):
    if event == "open":
        path, mode, flags = args
        if isinstance(path, str) and path.endswith((".py", ".pyc")) and mode == "r":
            return
        raise AssertionError(event)
    if event.startswith(("socket.", "subprocess.", "os.system")):
        raise AssertionError(event)

sys.addaudithook(guard)
from voice_probe.contract import HASession, LocalDetector, ReportSource, Clock
"""], check=True)

        class FakeClock:
            def monotonic_ns(self) -> int:
                return 17

        clock: c.Clock = FakeClock()
        self.assertEqual(clock.monotonic_ns(), 17)
        self.assertEqual(c.EXPECTED.address, "172.31.0.83")
        self.assertEqual(c.EXPECTED.firmware_project, "joshsymonds.voice-pe")

    def test_unimplemented_operations_fail_closed(self):
        interfaces = {
            c.Clock: "monotonic_ns",
            c.Operator: "abort_requested observe_recovery",
            c.HASession: "inspect check admit microphone play_local progress stop counters cleanup",
            c.LocalDetector: "observe",
            c.AcousticAssessment: "assess",
            c.ReportSource: "read",
        }
        for interface, methods in interfaces.items():
            stub = type("Stub", (interface,), {})()
            for name in methods.split():
                with self.subTest(operation=name):
                    method = getattr(stub, name)
                    args = [None] * len(inspect.signature(method).parameters)
                    with self.assertRaises(NotImplementedError):
                        method(*args)

        for request, accepted, verified in ((0, 1, True), (1, -1, True),
                                             (1, 1, False), (1, 1, 1)):
            with self.assertRaises(ValueError):
                c.Admission(UUID(int=1), UUID(int=2), 2, 3, 4, request, accepted, verified)
        for observed in (1, 2, 4, 5):
            with self.assertRaises(ValueError):
                c.Admission(UUID(int=1), UUID(int=2), 2, observed, 4, 1, 1, True)

    def test_redacted_measurement_shape(self):
        run, attempt, wake, response = (UUID(int=i) for i in range(4))
        fmt = c.AudioFormat(16000, 1, 2, "pcm-signed-le")
        observation = c.Attempt(
            attempt_id=attempt, kind="correction", background="quiet",
            distance_mm=900, azimuth_degrees=15, started_ns=0, ended_ns=900000000,
            admission=c.Admission(attempt, wake, 0, 100000000, 150000000, 80, 75, True),
            response_id=response, playback_started_ns=200000000,
            microphone_overlap_frames=12, correction_started_ns=300000000,
            buffering=c.Buffering(fmt, fmt, 640, 1280, 2560, 0, 20000000),
            progress=(c.Progress(response, 400000000, "conservative-bound",
                                 3000, 3200, 12500000),),
            detection=c.Detection(320000000, 390000000, 0, 0),
            stop_requested_ns=400000000,
            acoustics=c.Acoustics("operator", None, True, 210000000,
                                  450000000, 10000000, False),
            operator_abort_ns=None, safety=c.Safety(0, 0, 0, 0, 0, 0, 0, 0),
            recovery=c.Recovery(460000000, True, True, True, True),
        )
        control = replace(observation, attempt_id=UUID(int=4), kind="silence",
                          admission=None, response_id=None, playback_started_ns=None,
                          microphone_overlap_frames=None, correction_started_ns=None,
                          progress=(), stop_requested_ns=None, acoustics=None,
                          detection=c.Detection(None, None, 0, 0))
        report = c.Report(1, run, "a" * 40, "offline", "monotonic", "ns",
                          "living-room", c.Compatibility(None, None, None, None, None, None),
                          (observation, control))
        encoded = report.to_json()

        class MemorySource:
            def read(self) -> c.Report:
                return c.Report.from_json(encoded)

        source: c.ReportSource = MemorySource()
        self.assertEqual(source.read(), report)
        for key in ("audio", "credential", "transcript"):
            payload = json.loads(encoded)
            payload["attempts"][0]["buffering"][key] = "private"
            with self.assertRaises(ValueError):
                c.Report.from_json(json.dumps(payload))
        for invalid in (memoryview(b"pcm"), "secret", "spoken words"):
            with self.assertRaises(ValueError):
                replace(report, attempts=(replace(observation, background=invalid),)).to_json()
        with self.assertRaises(ValueError):
            replace(report, schema_version=2).to_json()


if __name__ == "__main__":
    unittest.main()
