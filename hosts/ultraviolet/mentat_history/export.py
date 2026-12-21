"""Export append-only Mentat events as age-encrypted gzip JSONL on Linux.

The local DB directory is dedicated to history. Its advisory flock serializes
exporters independently of SQLite. A single pending record pins the tail batch
across appends and authenticates a prior publication against local state.
The administrator supplies the NFS mount and a private, stable archive tree
supporting hard links and fsync. No decryption identity is needed here.

Batches trade bounded RAM for no plaintext spool and one age process per
archive. A partial index on events(id) WHERE archived IS NULL keeps the idle
probe cheap as history grows. The timer should bound elapsed time separately
from the batch cap, since NFS operations can block.
"""

import argparse
from contextlib import closing, contextmanager, ExitStack
from dataclasses import dataclass
from datetime import UTC, datetime
import fcntl
import gzip
import hashlib
import os
from pathlib import Path
import sqlite3
import stat
import subprocess
import sys
import time


BATCH_BYTES = 16 * 1024 * 1024
BATCH_ROWS = 32_768
MAX_BATCHES = 8
DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW


def mount_id(fd):
    with open(f"/proc/self/fdinfo/{fd}", "rb") as info:
        for line in info:
            if line.startswith(b"mnt_id:"):
                return int(line.split()[1])
    raise OSError("missing mount ID")


def verify_nfs(path, expected_id):
    # Match the opened directory, even when autofs and NFS share a path.
    escaped = os.fsencode(path)
    for char in (b"\\", b" ", b"\t", b"\n"):
        escaped = escaped.replace(char, b"\\%03o" % char[0])
    with open("/proc/self/mountinfo", "rb") as mounts:
        for line in mounts:
            left, right = line.split(b" - ", 1)
            fields = left.split()
            if (int(fields[0]) == expected_id and fields[4] == escaped
                    and right.split()[0] in (b"nfs", b"nfs4")):
                return
    raise OSError("expected an NFS mount")


@contextmanager
def archive_directory(mount, day):
    if mount.anchor != "/" or ".." in mount.parts:
        raise ValueError("absolute mount path required")
    with ExitStack() as stack:
        fd = os.open("/", DIRECTORY)
        stack.callback(os.close, fd)
        for part in mount.parts[1:]:
            fd = os.open(part, DIRECTORY, dir_fd=fd)
            stack.callback(os.close, fd)
        root_id = mount_id(fd)
        verify_nfs(mount, root_id)
        for part in ("mentat", "voice", day):
            try:
                os.mkdir(part, 0o700, dir_fd=fd)
            except FileExistsError:
                pass
            child = os.open(part, DIRECTORY, dir_fd=fd)
            stack.callback(os.close, child)
            if mount_id(child) != root_id:
                raise OSError("unexpected nested mount")
            # Also repeat the parent sync after an interrupted mkdir.
            os.fsync(fd)
            fd = child
        yield fd, root_id


@dataclass
class Batch:
    first: int
    last: int
    day: str
    count: int
    body: bytearray

    @property
    def name(self):
        return f"{self.first:020d}-{self.last:020d}.jsonl.gz.age"


def read_batch(db, after, end=None):
    """Close the WAL reader even when the next event would overflow the batch."""
    body = bytearray()
    count = 0
    query = """SELECT id, received, CAST(payload AS BLOB) FROM events
               WHERE archived IS NULL"""
    args = []
    if after is not None:
        query += " AND id > ?"
        args.append(after)
    with closing(db.execute(query + " ORDER BY id LIMIT ?", [*args, BATCH_ROWS])) as rows:
        for event_id, received, payload in rows:
            if not count:
                first = event_id
                day = datetime.fromtimestamp(received, UTC).date().isoformat()
                day_number = received // 86400
            elif (received // 86400 != day_number
                  or len(body) + len(payload) + 1 > BATCH_BYTES):
                break
            body.extend(payload)
            body.append(10)
            count += 1
            last = event_id
            if last == end or len(body) >= BATCH_BYTES:
                break
    if end is not None and (not count or last != end):
        raise ValueError("batch changed")
    if not count:
        return None
    return Batch(first, last, day, count, body)


def encrypt(body, recipient):
    result = subprocess.run(
        ["age", "-R", os.fspath(recipient)],
        input=gzip.compress(body, compresslevel=3, mtime=0),
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=True, timeout=120,
    )
    if not result.stdout:
        raise ValueError("empty archive")
    return result.stdout


def staging_name(digest):
    return f".{digest.hex()}.tmp"


def publish(directory, root_id, name, ciphertext, digest):
    temporary = staging_name(digest)
    flags = os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW
    fd = os.open(temporary, flags, 0o600, dir_fd=directory)
    try:
        with os.fdopen(fd, "wb") as output:
            if mount_id(fd) != root_id:
                raise OSError("unexpected mount")
            output.write(ciphertext)
            output.flush()
            os.fsync(fd)
            written = os.fstat(fd)
            if written.st_size != len(ciphertext):
                raise OSError("short archive write")
        # A hard link publishes the complete file atomically and refuses EEXIST.
        os.link(temporary, name, src_dir_fd=directory, dst_dir_fd=directory,
                follow_symlinks=False)
        final = os.stat(name, dir_fd=directory, follow_symlinks=False)
        if not os.path.samestat(written, final):
            raise OSError("archive changed")
    finally:
        os.unlink(temporary, dir_fd=directory)


def recover(directory, root_id, name, size, digest):
    # A crash can leave the staging name with or without a published link.
    try:
        os.unlink(staging_name(digest), dir_fd=directory)
    except FileNotFoundError:
        pass
    try:
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
                     dir_fd=directory)
    except FileNotFoundError:
        return False
    with os.fdopen(fd, "rb") as archive:
        info = os.fstat(fd)
        if (mount_id(fd) != root_id or not stat.S_ISREG(info.st_mode)
                or info.st_size != size):
            raise ValueError("archive conflict")
        os.set_blocking(fd, True)
        if hashlib.file_digest(archive, "sha256").digest() != digest:
            raise ValueError("archive conflict")
        os.fsync(fd)
    return True


def export_batch(db, mount, recipient, batch, pending):
    source = hashlib.sha256(batch.body).digest()
    if pending and (batch.first, batch.last, batch.day, source) != (
        pending["first_id"], pending["last_id"], pending["day"], pending["source"]
    ):
        raise ValueError("pending batch changed")
    with archive_directory(mount, batch.day) as (directory, root_id):
        if not pending or not recover(directory, root_id, batch.name,
                                      pending["size"], pending["digest"]):
            ciphertext = encrypt(batch.body, recipient)
            digest = hashlib.sha256(ciphertext).digest()
            # Commit the exact ciphertext identity before any attempt to link.
            # age is randomized, so retrying encryption cannot reproduce it.
            db.execute(
                "INSERT OR REPLACE INTO mentat_export_pending VALUES (1,?,?,?,?,?,?)",
                (batch.first, batch.last, batch.day, source, len(ciphertext), digest),
            )
            publish(directory, root_id, batch.name, ciphertext, digest)
        os.fsync(directory)

    db.execute("BEGIN IMMEDIATE")
    try:
        updated = db.execute(
            """UPDATE events SET archived = ?
               WHERE id BETWEEN ? AND ? AND archived IS NULL""",
            (int(time.time()), batch.first, batch.last),
        )
        if updated.rowcount != batch.count:
            raise ValueError("event set changed")
        db.execute("DELETE FROM mentat_export_pending")
        db.execute("COMMIT")
    except BaseException:
        db.execute("ROLLBACK")
        raise


def export(db_path, mount, recipient):
    with ExitStack() as stack:
        lock = os.open(db_path.parent, DIRECTORY)
        stack.callback(os.close, lock)
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        if not stat.S_ISREG(db_path.lstat().st_mode):
            raise ValueError("expected a local database")
        db = sqlite3.connect(db_path.absolute().as_uri() + "?mode=rw",
                             uri=True, autocommit=True)
        stack.callback(db.close)
        db.row_factory = sqlite3.Row
        db.execute("PRAGMA synchronous = FULL")
        # Allow an oversized event as a singleton, with a hard SQLite row bound.
        db.setlimit(sqlite3.SQLITE_LIMIT_LENGTH, 64 * 1024 * 1024)
        db.execute(
            """CREATE TABLE IF NOT EXISTS mentat_export_pending (
                slot INTEGER PRIMARY KEY CHECK(slot = 1),
                first_id INTEGER, last_id INTEGER, day TEXT, source BLOB,
                size INTEGER, digest BLOB)"""
        )
        with closing(db.execute("SELECT * FROM mentat_export_pending")) as rows:
            pending = rows.fetchone()
        after = None
        for _ in range(MAX_BATCHES):
            batch = read_batch(db, after, pending["last_id"] if pending else None)
            if batch is None:
                break
            export_batch(db, mount, recipient, batch, pending)
            pending = None
            after = batch.last


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--db", type=Path, required=True)
    parser.add_argument("--mount", type=Path, required=True)
    parser.add_argument("--recipient", type=Path, required=True)
    args = parser.parse_args(argv)
    try:
        export(args.db, args.mount, args.recipient)
    except Exception:
        print("Mentat history export failed", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
