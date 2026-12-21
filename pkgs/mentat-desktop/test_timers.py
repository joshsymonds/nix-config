import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from desktop_timers import Timers


class TimerTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.path = Path(temp.name) / "timers"
        self.now = 1000
        self.timers = Timers(self.path, lambda: self.now)

    def call(self, operation, **fields):
        return self.timers.apply(dict(operation=operation, **fields))

    def test_duplicate_start_replays_reply_even_after_expiry(self):
        command = dict(id="start-1", seconds=10, label="Tea")
        reply = self.call("start", **command)
        self.now += 2
        self.assertEqual(self.call("start", **command), reply)
        self.timers = Timers(self.path, lambda: self.now)
        self.assertEqual(self.call("start", **command), reply)
        self.assertEqual(self.call("list")[0]["remainingSeconds"], 8)
        self.now += 8
        self.assertEqual(self.timers.expire(), ["Tea"])
        self.timers = Timers(self.path, lambda: self.now)
        self.assertEqual(self.call("start", **command), reply)
        self.assertEqual(self.call("list"), [])

    def test_legacy_timer_adjustments_apply_once_across_restarts(self):
        self.path.write_text(json.dumps({"old": ["Tea", self.now + 20]}))
        self.timers = Timers(self.path, lambda: self.now)
        for command, remaining in [(dict(id="more", deltaSeconds=10), 30),
                                   (dict(id="reset", seconds=60), 60)]:
            reply = self.call("update", timerId="old", **command)
            self.assertEqual(reply[0]["remainingSeconds"], remaining)
            self.now += 3
            self.timers = Timers(self.path, lambda: self.now)
            self.assertEqual(self.call("update", timerId="old", **command), reply)
            self.assertEqual(self.call("list")[0]["remainingSeconds"], remaining - 3)
        self.assertEqual(self.path.stat().st_mode & 0o777, 0o600)

    def test_duplicate_cancel_does_not_target_replacement(self):
        self.call("start", seconds=30, label="Tea", id="first")
        self.assertEqual(self.call("cancel", label="Tea", id="stop"), [])
        replacement = self.call("start", seconds=30, label="Tea", id="second")
        self.timers = Timers(self.path, lambda: self.now)
        self.assertEqual(self.call("cancel", label="Tea", id="stop"), [])
        self.assertEqual(self.call("list"), replacement)

    def test_failed_save_does_not_record_success(self):
        self.call("start", seconds=10)
        with patch.object(Path, "replace", side_effect=OSError), self.assertRaises(OSError):
            self.call("update", id="more", deltaSeconds=5)
        self.assertEqual(self.call("list")[0]["remainingSeconds"], 10)
        self.assertEqual(self.call("update", id="more", deltaSeconds=5)[0]["remainingSeconds"], 15)
        self.timers = Timers(self.path, lambda: self.now)
        self.assertEqual(self.call("list")[0]["remainingSeconds"], 15)

    def test_receipts_outlive_short_timers_until_command_deadline(self):
        command = dict(operation="start", id="short", seconds=1)
        deadline = self.now + 10
        reply = self.timers.apply(command, expires_at=deadline)
        self.now += 2
        self.assertEqual(self.timers.expire(), [""])
        self.timers = Timers(self.path, lambda: self.now)
        self.assertEqual(self.timers.apply(command, expires_at=deadline), reply)
        self.now = deadline
        with self.assertRaises(ValueError):
            self.timers.apply(command, expires_at=deadline)
        self.call("start", seconds=3)
        self.assertNotIn("short", json.loads(self.path.read_text())["receipts"])

    def test_restore_update_cancel_expiry(self):
        self.call("start", seconds=50, label="Tea")
        self.now += 10
        self.timers = Timers(self.path, lambda: self.now)
        self.assertEqual(self.call("list")[0]["remainingSeconds"], 40)
        self.assertEqual(self.call("update", deltaSeconds=20)[0]["remainingSeconds"], 60)
        self.call("start", seconds=10, label="bread")
        with self.assertRaises(ValueError):
            self.call("cancel")
        self.call("cancel", label="tea")
        self.now += 10
        self.assertEqual(self.timers.expire(), ["bread"])
        self.assertEqual(self.timers.expire(), [])
        self.assertEqual(self.call("list"), [])

    def test_bounds_and_invalid_updates(self):
        for value in [True, -2, 0, 86401]:
            with self.assertRaises(ValueError):
                self.call("start", seconds=value)
        self.call("start", seconds=5)
        for fields in [dict(seconds=1, deltaSeconds=2), dict(deltaSeconds=-6), dict(timerId="other", seconds=9)]:
            with self.assertRaises(ValueError):
                self.call("update", **fields)
        self.assertEqual(self.call("list")[0]["remainingSeconds"], 5)
