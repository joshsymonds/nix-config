"""Release coordinator, foreground HA controller and read-only summary."""
import json
import os
from pathlib import Path
import re
import resource
import select
import socket
import stat
import subprocess
import sys
import time
from uuid import UUID, uuid4

from . import contract as c, report as r
from .rehearsal import VERSION, require, run

ROOT = Path("/run/voice-probe")


def parse(line, revision):
    sha, digest, run_id, *cases = line.split()
    require(sha == revision and re.fullmatch("[0-9a-f]{40}", sha)
            and re.fullmatch("[0-9a-f]{64}", digest) and len(cases) == 12)
    identity = r.Identity(c.EXPECTED, digest, "2026.12.0", "2026.11.2", "1.19", VERSION)
    return r.Expected(UUID(run_id), sha, identity, tuple(map(UUID, cases)))


def prepare(revision):
    with r._directory(create=True) as directory:
        try:
            os.unlink("current", dir_fd=directory)
        except FileNotFoundError:
            pass
        os.fsync(directory)
        require(sys.stdin.isatty() and input("Full released revision: ") == revision)
        digest = input("Independent inventory device digest: ")
        line = " ".join([revision, digest, *(str(uuid4()) for _ in range(13))])
        expected = parse(line, revision)
        fd = os.open("current", os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600, dir_fd=directory)
        with os.fdopen(fd, "w") as target:
            print(line, file=target)
            target.flush()
            os.fsync(fd)
        os.fsync(directory)
        print(expected.run_id)


def check(revision):
    with r._directory() as directory:
        fd = os.open("current", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_NOATIME,
                     dir_fd=directory)
        with os.fdopen(fd) as source:
            r._private(fd, stat.S_IFREG | 0o600)
            line = source.read(1025)
            require(len(line) <= 1024)
    print(json.dumps(r.read_summary(parse(line, revision))))


class Console:
    def __init__(self, session, answers):
        self.session, self.answers = session, answers
        self.cancel = False

    def aborted(self):
        return self.cancel or self.session.route.disabled

    def note(self, message):
        print(message, flush=True)

    def hold(self):
        self.note("MUTE AND HOLD. Confirm recovery before any further use.")

    def ask(self, prompt):
        require(not self.aborted())
        self.note(prompt)
        answer = bytearray()
        deadline = time.monotonic() + 300
        while not self.aborted() and len(answer) < 256 and time.monotonic() < deadline:
            if select.select([self.answers], [], [], 0.25)[0]:
                char = os.read(self.answers, 1)
                if char == b"\n":
                    if answer != b"abort":
                        return answer.decode()
                    break
                if not char:
                    break
                answer.extend(char)
        self.cancel = True
        raise RuntimeError("operator stopped")

    def listen(self, pcm, first, end):
        device = os.environ["HEADPHONES"]
        require(re.fullmatch(r"plughw:[0-9]+,[0-9]+", device))
        for segment in (pcm[first*2:end*2], pcm):
            require(not self.aborted())
            subprocess.run([os.environ["APLAY"], "-q", "-D", device, "-t", "raw",
                            "-f", "S16_LE", "-r", "16000", "-c", "1"],
                           input=segment, check=True, timeout=12)
        return self.ask("Blind listener identified overlapping opening and first words [yes]") == "yes"


def live():
    """Called from the pinned foreground hass wrapper in the released archive."""
    from .ha_hook import attended

    require(socket.gethostname().split(".")[0] == c.EXPECTED.ha_host)
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    revision = (ROOT / "revision").read_text().strip()
    expected = parse((ROOT / "current").read_text(), revision)
    reply = ROOT / "reply.wav"
    require(reply.is_file() and not reply.is_symlink())
    require(Path(os.environ["APLAY"]).is_file()
            and re.fullmatch(r"plughw:[0-9]+,[0-9]+", os.environ["HEADPHONES"]))
    # Claim before loading HA. No retry can reuse a previous publication.
    claim = Path.home() / ".voice-pe-rehearsal" / str(expected.run_id)
    with r._directory(create=True):
        claim.mkdir(mode=0o700)
        require(not claim.with_suffix(".json").exists())
    passed = False

    def controller(session):
        nonlocal passed
        try:
            fd = os.open(ROOT / "answers", os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW)
            with os.fdopen(fd, "rb", buffering=0) as answers:
                require(stat.S_ISFIFO(os.fstat(fd).st_mode))
                console = Console(session, answers)
                run(session, console, expected, revision, reply, time, r.write_attended, attended=True)
                passed = True
                console.note("Matrix scored. Mute for shutdown and verify service restoration.")
        except BaseException:
            print("Failed. MUTE AND HOLD. Follow emergency recovery.", flush=True)
            raise

    result = attended(controller)
    return result if passed else 1


if __name__ == "__main__":
    try:
        mode, = sys.argv[1:]
        revision = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
        {"prepare": prepare, "check": check}[mode](revision)
    except Exception:
        sys.exit("No valid current attended proof. Hold both endpoints.")
