"""Synthetic WAL databases and local directories only, with a fake NFS check."""

from contextlib import closing, redirect_stderr, redirect_stdout
import gzip
import io
import os
from pathlib import Path
import shutil
import sqlite3
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import mock_open, patch

HOST = Path(__file__).resolve().parents[2] / "hosts/ultraviolet"
with patch.object(sys, "path", [str(HOST), *sys.path]):
    from mentat_history import export


class MountVerification(unittest.TestCase):
    def test_exact_path_id_and_type_even_with_automount(self):
        mounts = (
            b"10 1 1:2 / /mnt/a\\040b rw shared:1 - autofs systemd-1 rw\n"
            b"11 10 1:3 / /mnt/a\\040b rw - nfs4 nas:/backup rw\n"
            b"12 1 1:4 / /mnt/local rw - ext4 /dev/local rw\n"
            b"13 1 1:5 / /mnt/other rw - nfs nas:/other rw\n"
        )
        with patch("builtins.open", mock_open(read_data=mounts)):
            export.verify_nfs(Path("/mnt/a b"), 11)
            export.verify_nfs(Path("/mnt/other"), 13)
            for path, mount_id in (("/mnt/a b", 10), ("/mnt/local", 12),
                                   ("/mnt/a b", 13), ("/mnt/other/sub", 13)):
                with self.subTest(path=path, mount_id=mount_id), self.assertRaises(OSError):
                    export.verify_nfs(Path(path), mount_id)


class HistoryExport(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.db_path = root / "history.db"
        self.db = self.enterContext(closing(sqlite3.connect(
            self.db_path, autocommit=True, timeout=0,
        )))
        self.db.execute("PRAGMA journal_mode=WAL").fetchall()
        self.db.execute(
            """CREATE TABLE events (
                id INTEGER PRIMARY KEY AUTOINCREMENT, received INTEGER NOT NULL,
                payload TEXT NOT NULL, archived INTEGER)"""
        )
        self.recipient = root / "recipient"
        self.recipient.write_text("synthetic-public-recipient\n")
        self.mount = root / "backups"
        self.mount.mkdir()
        self.voice = self.mount / "mentat/voice"
        self.day = self.voice / "1970-01-01"
        self.verify = self.enterContext(patch.object(export, "verify_nfs"))

    def fake_age(self, args, *, input, stdout, stderr, check, timeout):
        self.assertEqual(args, ["age", "-R", str(self.recipient)])
        self.assertEqual(stdout, subprocess.PIPE)
        self.assertEqual(stderr, subprocess.DEVNULL)
        self.assertTrue(check)
        # Different ciphertext for every invocation, reversible for assertions.
        sealed = b"sealed" + os.urandom(16) + input[::-1]
        return subprocess.CompletedProcess(args, 0, stdout=sealed)

    def double(self):
        return self.enterContext(patch.object(subprocess, "run", side_effect=self.fake_age))

    def plaintext(self, path):
        data = path.read_bytes()
        self.assertTrue(data.startswith(b"sealed"))
        return gzip.decompress(data[22:][::-1])

    def add(self, payload='{"sample":1}', received=1, archived=None):
        self.db.execute("INSERT INTO events(received,payload,archived) VALUES(?,?,?)",
                        (received, payload, archived))

    def marks(self):
        return [row[0] for row in self.db.execute("SELECT archived FROM events ORDER BY id")]

    def archives(self):
        return sorted(self.mount.rglob("*.jsonl.gz.age"))

    def run_export(self):
        export.export(self.db_path, self.mount, self.recipient)

    def cli(self):
        return export.main(["--db", str(self.db_path), "--mount", str(self.mount),
                            "--recipient", str(self.recipient)])

    def test_empty_and_already_archived_do_not_touch_mount_or_age(self):
        self.mount.rmdir()
        self.recipient.unlink()
        age = self.double()
        with patch.object(export, "archive_directory") as directory:
            self.assertEqual(self.cli(), 0)
            self.add(archived=29)
            self.assertEqual(self.cli(), 0)
            directory.assert_not_called()
        age.assert_not_called()
        self.assertEqual(self.marks(), [29])

    def test_jsonl_by_utc_date_preserves_payload_and_archived_holes(self):
        self.double()
        self.add('{"text":"été"}', received=86398)
        self.add(archived=0)
        self.add('{"value":1.00}', received=86399)
        self.add(received=86400)
        with patch.object(export.time, "time", return_value=123456.7):
            self.assertEqual(self.cli(), 0)
        first, second = self.archives()
        self.assertEqual(first.parent, self.day)
        self.assertEqual(first.name, f"{1:020d}-{3:020d}.jsonl.gz.age")
        self.assertEqual(second.parent, self.voice / "1970-01-02")
        self.assertEqual(self.plaintext(first), '{"text":"été"}\n{"value":1.00}\n'.encode())
        self.assertEqual(self.plaintext(second), b'{"sample":1}\n')
        self.assertEqual(self.marks(), [123456, 0, 123456, 123456])
        self.assertEqual([p for p in self.day.iterdir()], [first])
        self.assertEqual(first.stat().st_mode & 0o077, 0)

    def test_byte_and_run_bounds_including_oversized_singleton(self):
        self.double()
        for payload in ('{}', '{}', '{"long":true}', '{}'):
            self.add(payload)
        with patch.object(export, "BATCH_BYTES", 6), patch.object(export, "MAX_BATCHES", 2):
            self.run_export()
            self.assertEqual([bool(x) for x in self.marks()], [True, True, True, False])
            self.run_export()
        self.assertEqual([self.plaintext(path) for path in self.archives()],
                         [b'{}\n{}\n', b'{"long":true}\n', b'{}\n'])
        self.assertTrue(all(self.marks()))

    def test_row_cap_and_exclusive_exporter(self):
        self.double()
        self.add()
        self.add()
        self.add()

        def try_second_exporter(*args):
            with self.assertRaises(BlockingIOError):
                self.run_export()

        self.verify.side_effect = try_second_exporter
        with patch.object(export, "BATCH_ROWS", 2), patch.object(export, "MAX_BATCHES", 1):
            self.run_export()
        self.verify.assert_called_once()
        self.assertEqual([bool(x) for x in self.marks()], [True, True, False])

    def test_missing_or_unverified_mount_never_written(self):
        age = self.double()
        self.mount.rmdir()
        self.add()
        with self.assertRaises(FileNotFoundError):
            self.run_export()
        self.assertFalse(self.mount.exists())
        self.mount.mkdir()
        self.verify.side_effect = OSError
        with self.assertRaises(OSError):
            self.run_export()
        self.assertEqual(list(self.mount.iterdir()), [])
        age.assert_not_called()
        self.assertEqual(self.marks(), [None])

    def test_mount_and_subdirectory_symlinks_and_nested_mount(self):
        self.double()
        self.add()
        target = self.mount.parent / "target"
        target.mkdir()
        self.mount.rmdir()
        self.mount.symlink_to(target)
        with self.assertRaises(OSError):
            self.run_export()
        self.mount.unlink()
        self.mount.mkdir()
        for path in (self.mount / "mentat", self.voice, self.day):
            path.symlink_to(target)
            with self.assertRaises(OSError):
                self.run_export()
            path.unlink()
            path.mkdir()
        with patch.object(export, "mount_id", side_effect=[11, 12]):
            with self.assertRaises(OSError):
                self.run_export()
        self.assertFalse(list(target.iterdir()))
        self.assertEqual(self.marks(), [None])

    def test_preexisting_file_and_symlink_cannot_acknowledge_or_overwrite(self):
        self.double()
        self.add()
        self.day.mkdir(parents=True)
        path = self.day / f"{1:020d}-{1:020d}.jsonl.gz.age"
        path.write_bytes(b"unrelated")
        with self.assertRaises(FileExistsError):
            self.run_export()
        with self.assertRaises(ValueError):
            self.run_export()
        self.assertEqual(path.read_bytes(), b"unrelated")
        path.unlink()
        path.symlink_to(self.recipient)
        with self.assertRaises(OSError):
            self.run_export()
        self.assertTrue(path.is_symlink())
        self.assertEqual(self.recipient.read_text(), "synthetic-public-recipient\n")
        self.assertEqual(self.marks(), [None])

    def test_exclusive_staging_refuses_symlink(self):
        self.double()
        self.add()
        self.day.mkdir(parents=True)
        staging = self.day / ".synthetic.tmp"
        staging.symlink_to(self.recipient)
        with patch.object(export, "staging_name", return_value=staging.name):
            with self.assertRaises(FileExistsError):
                self.run_export()
        self.assertTrue(staging.is_symlink())
        self.assertEqual(self.recipient.read_text(), "synthetic-public-recipient\n")
        self.assertEqual(self.marks(), [None])

    def test_age_failure_is_private(self):
        age = self.double()
        self.add('{"private":"sample"}')
        age.side_effect = subprocess.CalledProcessError(1, "private", stderr=b"private")
        out = io.StringIO()
        with redirect_stderr(out), redirect_stdout(out):
            self.assertEqual(self.cli(), 1)
        self.assertEqual(out.getvalue(), "Mentat history export failed\n")
        self.assertFalse(list(self.day.iterdir()))
        self.assertEqual(self.marks(), [None])

    def test_other_writers_and_checkpoints_can_run_before_publication(self):
        self.double()
        self.add()
        self.add(received=86400)
        self.add(received=86401)
        link = os.link

        def before_link(src, dst, **kwargs):
            self.assertEqual(self.marks(), [None] * 3)
            self.assertTrue((self.day / src).read_bytes().startswith(b"sealed"))
            self.assertFalse((self.day / dst).exists())
            self.add(received=86402)
            checkpoint = self.db.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()
            self.assertEqual(checkpoint, (0, 0, 0))
            link(src, dst, **kwargs)

        with patch.object(os, "link", before_link), patch.object(export, "MAX_BATCHES", 1):
            self.run_export()
        self.assertEqual([bool(x) for x in self.marks()], [True, False, False, False])

    def test_file_sync_error_keeps_batch_pending_and_cleans_staging(self):
        self.double()
        self.add()
        sync = os.fsync

        def fail_file(fd):
            if stat.S_ISREG(os.fstat(fd).st_mode):
                raise OSError("synthetic fsync failure")
            sync(fd)

        with patch.object(os, "fsync", fail_file), self.assertRaises(OSError):
            self.run_export()
        self.assertEqual(self.marks(), [None])
        self.assertFalse(list(self.day.iterdir()))
        self.add()
        self.run_export()
        self.assertEqual(len(self.archives()), 2)
        self.assertTrue(all(self.marks()))

    def interrupt_after_link(self):
        sync = os.fsync

        def fail_directory(fd):
            if self.day.exists() and os.path.samestat(self.day.stat(), os.fstat(fd)):
                self.assertEqual(len(self.archives()), 1)
                raise OSError("synthetic directory fsync failure")
            sync(fd)

        with patch.object(os, "fsync", fail_directory), self.assertRaises(OSError):
            self.run_export()
        self.assertEqual(self.marks(), [None])
        return self.archives()[0]

    def test_restart_verifies_existing_ciphertext_even_after_append(self):
        age = self.double()
        self.add()
        path = self.interrupt_after_link()
        original = path.read_bytes()
        self.add('{"later":2}')
        self.run_export()
        self.assertEqual(age.call_count, 2)
        self.assertEqual(path.read_bytes(), original)
        self.assertEqual([self.plaintext(p) for p in self.archives()],
                         [b'{"sample":1}\n', b'{"later":2}\n'])
        self.assertTrue(all(self.marks()))

    def test_same_length_corruption_is_not_success(self):
        age = self.double()
        self.add()
        path = self.interrupt_after_link()
        corrupt = b"!" + path.read_bytes()[1:]
        path.write_bytes(corrupt)
        with self.assertRaises(ValueError):
            self.run_export()
        self.assertEqual(path.read_bytes(), corrupt)
        self.assertEqual(self.marks(), [None])
        self.assertEqual(age.call_count, 1)

    def test_mark_and_pending_clear_are_one_transaction(self):
        age = self.double()
        self.run_export()
        self.add()
        self.db.execute(
            """CREATE TRIGGER fail_mark AFTER DELETE ON mentat_export_pending BEGIN
               SELECT RAISE(ABORT, 'test'); END"""
        )
        with self.assertRaises(sqlite3.IntegrityError):
            self.run_export()
        self.assertEqual(self.marks(), [None])
        self.db.execute("DROP TRIGGER fail_mark")
        self.run_export()
        self.assertEqual(age.call_count, 1)
        self.assertTrue(all(self.marks()))
        self.assertEqual(self.db.execute("SELECT * FROM mentat_export_pending").fetchall(), [])

    @unittest.skipUnless(shutil.which("age") and shutil.which("age-keygen"),
                         "optional real age round trip")
    def test_disposable_age_key(self):
        identity = self.mount.parent / "synthetic-key"
        subprocess.run(["age-keygen", "-o", identity], check=True, stderr=subprocess.DEVNULL)
        self.recipient.write_bytes(subprocess.check_output(["age-keygen", "-y", identity]))
        self.add()
        self.assertEqual(self.cli(), 0)
        archive, = self.archives()
        compressed = subprocess.check_output(["age", "-d", "-i", identity, archive])
        self.assertEqual(gzip.decompress(compressed), b'{"sample":1}\n')


if __name__ == "__main__":
    unittest.main()
