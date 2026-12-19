import json
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest


class EnrollmentTest(unittest.TestCase):
    def test_provisioning(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp) / "phones"
            script = Path(__file__).resolve().parents[1] / "enroll-mentat-phones.py"
            command = [sys.executable, script, directory]
            result = subprocess.run(command, capture_output=True, check=True)
            self.assertEqual((result.stdout, result.stderr), (b"", b""))
            self.assertEqual(stat.S_IMODE(directory.stat().st_mode), 0o700)
            files = {f.name: f.read_text() for f in directory.iterdir()}
            for f in directory.iterdir():
                self.assertEqual(stat.S_IMODE(f.stat().st_mode), 0o600)
            registry = json.loads(files["devices.json"])
            self.assertEqual([(r["kind"], r["owner"]) for r in registry],
                             [("phone", "josh"), ("phone", "justin"), ("satellite", "household")])
            self.assertEqual(files["satellite.key"], registry[-1]["token"] + "\n")
            keys = {r["token"] for r in registry} | {files["worker.key"].strip()}
            self.assertEqual(len(keys), 4)
            for key in keys:
                self.assertRegex(key, r"^[0-9a-f]{64}$")
            self.assertNotEqual(subprocess.run(command, capture_output=True).returncode, 0)
            self.assertEqual({f.name: f.read_text() for f in directory.iterdir()}, files)


if __name__ == "__main__":
    unittest.main()
