import asyncio
from dataclasses import replace
import json
from pathlib import Path
import subprocess
import sys
import unittest
from uuid import UUID
from unittest.mock import AsyncMock

from adapter_harness import PACKAGE
from experiment_harness import BROKER, CHECKER, CONNECTOR, EXPERIMENT, check, isolated
from voice import house_contract, house_ports, house_rooms
from voice_adapter import ports
from voice_experiment import bridge, contract as c, report_contract as r
from custom_components import living_room_voice as component


class Contract(unittest.TestCase):
    def test_released_pair_and_isolated_imports(self):
        pin = json.loads(Path("flake.lock").read_text())["nodes"]["mentat"]["locked"]
        self.assertEqual(pin["narHash"], "sha256-CSij/Joy1wK7JVWp8g2TzUGTyyKpena9YNnR6Fz5008=")
        for package in (EXPERIMENT, BROKER, CONNECTOR, CHECKER):
            self.assertEqual((package / "mentat-rev").read_text().strip(), pin["rev"])
        for module in (bridge, c, r, component):
            self.assertTrue(Path(module.__file__).resolve().is_relative_to(EXPERIMENT))
        self.assertNotIn("livekit", sys.modules)
        self.assertIs(c.Observation, house_ports.Observation)
        self.assertIs(c.Start.__annotations__["approved"], house_rooms.ApprovedStart)
        self.assertIs(c.Mic, house_contract.Mic)
        self.assertTrue((BROKER / "voice").samefile(PACKAGE / "released"))
        for module in ("house_ports", "house_channel"):
            self.assertEqual(Path(sys.modules["voice." + module].__file__).read_bytes(),
                             (BROKER / "voice" / (module + ".py")).read_bytes())
        isolated(BROKER, """
import sys
from livekit import rtc
from voice import house_live, house_contract
from voice_experiment import broker, contract
assert broker.open_household_worker is house_live.open_household_worker
assert contract.Speaker is house_contract.Speaker
assert not broker.health().ready
assert 'homeassistant' not in sys.modules
try:
    broker.start(None)
except PermissionError:
    pass
else:
    raise AssertionError('broker enabled')
""")
        isolated(CHECKER, """
import sys
from voice_experiment import diagnostics, check, report_contract
assert not {'livekit', 'homeassistant'} & sys.modules.keys()
for mode in ('R8', 'experimental-R10'):
    assert check.assess(mode, report_contract.Report(1, (), 0, False, False), 0) == 'pending'
try:
    diagnostics.collector()
except PermissionError:
    pass
else:
    raise AssertionError('collection enabled')
""")
        identity = house_contract.Interaction(UUID(int=1), "sat", "device", "room")
        trusted = house_contract.Admission(identity, identity.room, identity.participant,
                                           house_contract.Approval.HOUSEHOLD)
        subprocess.run([CONNECTOR / "node", "--input-type=module", "-e", """
import { start, bootstrap } from './daemon.ts';
import assert from 'node:assert/strict';
assert.throws(start, /disabled/);
assert.throws(() => bootstrap(Buffer.alloc(4), {}), /bootstrap/);
import { readFileSync } from 'node:fs';
const frame = readFileSync(0);
const binding = JSON.parse(process.argv[1]);
assert.ok(bootstrap(frame, binding));
assert.throws(() => bootstrap(frame, {...binding, generation: 2}), /bootstrap/);
""", json.dumps(dict(version=1, generation=1, admission=trusted.projection()))],
                       cwd=CONNECTOR, input=c.daemon_bootstrap(1, trusted), check=True)

    def test_two_satellite_standby_and_isolation(self):
        isolated(BROKER, Path(__file__).with_name("satellite_broker.py").read_text())

    def test_private_envelopes_and_unknown_progress(self):
        i, response = UUID(int=1), UUID(int=2)
        identity = house_contract.Interaction(i, "sat", "device", "area")
        trusted = house_contract.Admission(identity, identity.room, identity.participant,
                                           house_contract.Approval.HOUSEHOLD)
        peer = house_rooms.Participant(identity.participant, "sid", trusted.projection())
        observed = c.Observation(identity.room, (peer,), peer.sid)
        channel = AsyncMock(spec=c.Channel)
        channel.receive.return_value = c.Envelope(1, c.Hello())
        asyncio.run(c.negotiate(channel, 1, 5))
        channel.send.assert_awaited_once_with(c.Envelope(1, c.Hello()), 5)
        channel.receive.return_value = c.Envelope(1, c.Health(True, True))
        with self.assertRaises(PermissionError):
            asyncio.run(c.negotiate(channel, 1, 5))
        with self.assertRaises(ValueError):
            c.Joined(identity, replace(observed, sender_sid="foreign"))
        messages = (c.Hello(), c.Health(), c.Start(c.ApprovedStart.WAKE, "sat", "device", "area"),
                    c.Joined(identity, observed), c.Mic(i, 0, 0, 16000, bytes(160)),
                    c.Final(i, 0, "synthetic"), c.Decision(i, 0, c.Local.UNHANDLED),
                    c.Allocated(i, response, 0), c.Ack(i, response),
                    c.Speaker(i, 0, 0, 16000, bytes(640), response),
                    c.Cancel(i, response), c.SpeechCancel(i, response, 123), c.Complete(i, response), c.Teardown(i),
                    c.Progress(i, response, None))
        for message in messages:
            frame = c.Envelope(1, message)
            wire = frame.encode()
            self.assertEqual(c.decode(wire, 1), frame)
        self.assertIsNone(c.decode(wire, 1).message.played_samples)
        for bad in (wire[:-1], wire + b"x", wire.replace(b"[1,", b"[2,"),
                    (c.MAX_FRAME + 1).to_bytes(4, "big") + bytes(c.MAX_FRAME + 1)):
            with self.assertRaises(ValueError):
                c.decode(bad, 1)
        with self.assertRaises(ValueError):
            c.decode(wire, 2)
        with self.assertRaises(ValueError):
            c.Hello("house-v2")
        for size in (158, 642):
            with self.assertRaises(ValueError):
                c.Envelope(1, c.Mic(i, 0, 0, 16000, bytes(size))).encode()

    def test_report_schema_rejects_private_fields(self):
        deployment = r.Deployment(1, "a"*40, "b"*40, *["c"*64]*4, "2026.11.2",
                                  "26.11.0-2", "2026.12.0", "1.19", "sEvGe9OwdHzYMnAxOHZM", False)
        timing = r.Timing(1, onset=r.Measurement(100, "synthetic", 1, None))
        trial = r.Attempt(1, 10, 20, deployment, "simulated", "house", "quiet",
                          "control", "pending", (timing,), feedback=("late-stop",))
        report = r.Report(1, (trial,), 1, False, False)
        data = r.dump_report(report)
        self.assertEqual(r.load_report(data), report)
        for key, value in (("transcript", "private"), ("audio", "pcm"), ("token", "secret"),
                           ("feedback", ["free text"]), ("sequence", True)):
            raw = json.loads(data)
            raw["attempts"][0][key] = value
            with self.assertRaises(ValueError):
                r.load_report(json.dumps(raw).encode())
        for bad in (data.replace(b"synthetic", b"unknown-clock"),
                    data.replace(b"c"*64, b"device-name"), data.replace(b'"version":1', b'"version":2')):
            with self.assertRaises(ValueError):
                r.load_report(bad)
        with self.assertRaises(ValueError):
            replace(trial, expires_s=11 + r.RETENTION)
        with self.assertRaises(ValueError):
            replace(report, attempts=(trial,) * 257)

    def test_disabled_design_and_strict_selection(self):
        self.assertEqual((c.WINDOW_SECONDS, c.INTERACTIONS), (120, 1))
        self.assertEqual(set(c.Activity), {"ready", "listening", "replying", "off", "unavailable"})
        self.assertIs(component.INITIAL, c.Activity.OFF)
        self.assertFalse(asyncio.run(component.async_setup(None, {})))
        with self.assertRaises(ports.Disabled):
            bridge.connect(None, 1, None, None)

        class Example(unittest.TestCase):
            def test_present(self):
                self.assertEqual(c.VERSION, 1)

        class Synthetic:
            def __init__(self, outcome):
                self.outcome = outcome

            def run(self, result):
                test = Example("test_present")
                result.startTest(test)
                result.addSuccess(test)
                self.outcome(result, test)
                result.stopTest(test)

        required = ("test_present",)
        with self.assertRaises(RuntimeError):
            check(unittest.TestSuite(), ())
        with self.assertRaises(RuntimeError):
            check(unittest.TestSuite([Example("test_present")]), ("missing",))
        for outcome in (lambda result, test: result.addSkip(test, "synthetic"),
                        lambda result, test: result.failures.append((test, "synthetic"))):
            with self.assertRaises(RuntimeError):
                check(Synthetic(outcome), required)
