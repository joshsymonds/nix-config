import tempfile
import unittest
from pathlib import Path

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
