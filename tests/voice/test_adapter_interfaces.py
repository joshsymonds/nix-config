import asyncio
from importlib.metadata import version
import json
from pathlib import Path
import unittest
from uuid import UUID
from unittest.mock import patch

import aioesphomeapi
import homeassistant
from homeassistant.components.voice_support.client import WakeWordAccepted
from voice import house_contract, house_responses, house_rooms
import voice_adapter
from voice_adapter import admission, ports, routing, session, transport

from adapter_harness import (
    API, AUDIO, DEVICE, PACKAGE, REQUEST, SITE, Offline, check, run,
)


class Interfaces(unittest.TestCase):
    def test_packaged_contract_and_pins(self):
        for module in (voice_adapter, ports, admission, transport, routing, session,
                       house_contract, house_rooms, house_responses):
            path = Path(module.__file__).resolve()
            self.assertTrue(path.is_relative_to(SITE))
            if module.__package__ == "voice":
                self.assertEqual(path.read_bytes(), (PACKAGE / "released" / path.name).read_bytes())
        rev = json.loads(Path("flake.lock").read_text())["nodes"]["mentat"]["locked"]["rev"]
        self.assertEqual(rev, "8fba028805b21d2674da2a0606d60b0c5d0a3650")
        self.assertEqual((PACKAGE / "mentat-rev").read_text().strip(), rev)
        self.assertTrue(Path(homeassistant.__file__).resolve().is_relative_to((PACKAGE / "ha").resolve()))
        relative = "lib/python3.14/site-packages/aioesphomeapi/__init__.py"
        self.assertTrue(Path(aioesphomeapi.__file__).samefile(PACKAGE / "deps" / relative))
        self.assertEqual(version("homeassistant"), "2026.12.0")
        self.assertEqual(version("aioesphomeapi"), "46.33.0")
        self.assertIn("hey_google_verified", WakeWordAccepted.__annotations__)
        self.assertEqual((API.major, API.minor), (1, 19))
        self.assertEqual(DEVICE.esphome_version, "2026.11.2")
        self.assertEqual(DEVICE.project_version, "26.11.0-2")
        self.assertTrue(REQUEST.start and AUDIO.data)
        self.assertIs(ports.HouseRooms, house_rooms.HouseRooms)
        self.assertIs(ports.Final, house_responses.Final)
        self.assertIs(ports.Local, house_responses.Local)
        self.assertIs(house_rooms.Admission, house_responses.Admission)

    def test_disabled_factory_has_no_side_effects(self):
        fake = Offline()
        self.assertIsNone(voice_adapter.create_adapter())
        self.assertIsNone(voice_adapter.create_adapter(
            clock=fake.clock, verifier=fake, services=fake, rooms=fake.rooms,
            room=fake, worker=fake, sink=fake.sink,
        ))
        with self.assertRaises(ports.Disabled):
            voice_adapter.create_adapter(enabled=True)
        self.assertFalse(fake.effects)
        self.assertFalse(fake.peers)

    def test_response_identity_and_unknown_progress(self):
        for name in ("Response", "Speaker", "Cancel", "Progress", "Teardown", "Mic"):
            self.assertIs(getattr(ports, name), getattr(house_contract, name))
            self.assertIs(getattr(ports, name), getattr(house_responses, name))
        interaction, response = UUID(int=1), UUID(int=2)
        sink = Offline().sink
        frame = ports.Speaker(interaction, 0, 0, 16000, bytes(640), response)
        asyncio.run(sink.write(frame, 1))
        progress = asyncio.run(sink.flush(ports.Cancel(interaction, response), 1))
        self.assertEqual(progress, house_contract.Progress(interaction, response, None))
        sink.release()
        self.assertEqual(sink.effects["rendered"], 0)

    def test_runner_rejects_empty_skipped_and_missing_cases(self):
        class Example(unittest.TestCase):
            def test_present(self):
                self.assertTrue(REQUEST.start)

        class SkippedResult:
            def run(self, result):
                test = Example("test_present")
                result.startTest(test)
                result.addSuccess(test)
                result.stopTest(test)
                result.addSkip(test, "synthetic result")

        required = ("test_present",)
        with self.assertRaises(RuntimeError):
            check(unittest.TestSuite(), required)
        with self.assertRaises(RuntimeError):
            check(SkippedResult(), required)
        with self.assertRaises(RuntimeError):
            check(unittest.TestSuite([Example("test_present")]), ("test_missing",))
        with self.assertRaises(KeyError):
            run("unknown")
        with patch("adapter_harness.import_module", side_effect=SystemExit(0)):
            with self.assertRaises(RuntimeError):
                run("admission")
        with patch("adapter_harness.import_module", side_effect=ModuleNotFoundError):
            with self.assertRaises(ModuleNotFoundError):
                run("transport")
