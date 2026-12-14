"""Local Unix pipe to a disposable, offline Voice Support process."""

import asyncio
import json
import os
from pathlib import Path
import shutil
import socket
import stat
import struct
import tempfile

IMAGE = "localhost/voice-support:e8529c5-46be8771d29c"
SOCKET = Path("/run/voice-probe/verify")
WINDOW = 32 * 1800  # 1500 ms full pre-roll plus a bounded tail


def isolated(mounts):
    table = {}
    for line in mounts.splitlines():
        fields = line.split()
        table[fields[1]] = (fields[2], fields[3].split(","))
    return ("ro" in table["/"][1] and "ro" in table["/models"][1]
            and all(table[p][0] == "tmpfs" for p in
                    ("/tmp", "/run/voice-probe"))
            and "/data" not in table)


async def verify(pcm=None):
    """A probe with no audio must also pass before the route can arm."""
    from homeassistant.components.voice_support.client import WakeWordAccepted

    for path in (SOCKET.parent, SOCKET):
        meta = path.lstat()
        if (meta.st_uid or meta.st_mode & 0o002 or stat.S_ISLNK(meta.st_mode)
                or (path == SOCKET.parent and meta.st_mode & 0o020)
                or (path == SOCKET and not stat.S_ISSOCK(meta.st_mode))):
            raise PermissionError("untrusted verifier path")
    reader, writer = await asyncio.open_unix_connection(SOCKET, limit=256)
    try:
        peer = writer.get_extra_info("socket")
        _, uid, _ = struct.unpack("3i", peer.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
        if uid or await reader.readline() != (IMAGE + "\n").encode():
            raise PermissionError("isolated verifier not ready")
        if pcm is None:
            return True
        if len(pcm) != WINDOW:
            raise ValueError("incomplete pre-roll")
        writer.write(pcm)
        await writer.drain()
        result = json.loads(await reader.readline())
        return WakeWordAccepted(result["boundary"], result["verified"] is True)
    finally:
        writer.close()
        await writer.wait_closed()


async def serve():
    """Run only inside the pinned container. No app server or wake_debug."""
    if (os.environ["PROBE_IMAGE"] != IMAGE or not isolated(Path("/proc/mounts").read_text())
            or tempfile.gettempdir() != "/tmp" or Path("/data").exists()
            or {p.name for p in Path("/sys/class/net").iterdir()} != {"lo"}):
        raise PermissionError("unconfirmed verifier isolation")

    from voice.ctc_wake import CtcWake
    from voice.verify import VerifyRequest, Verdict
    from voice.wake_kaldi import KaldiVerifier

    # Preserve the image's compiled graphs. prepare_model rewrites online
    # configuration, and Kaldi creates short-lived WAVs under TMPDIR.
    train = Path(tempfile.mkdtemp()) / "wake-train"
    shutil.copytree("var/wake-train", train)
    verifier = KaldiVerifier(Path("wake.yaml").resolve(), train_dir=train)
    await verifier.start()
    try:
        model, = Path("/models").iterdir()
        verifier.attach_ctc(CtcWake.load(model, ["hey_google"]))
        if (not verifier.knows("Hey Google") or not hasattr(verifier, "_confirm_google")
                or not callable(getattr(verifier.ctc, "google_score", None))):
            raise RuntimeError("missing Hey Google verifier")

        async def handle(reader, writer):
            try:
                async with asyncio.timeout(2):
                    writer.write((IMAGE + "\n").encode())
                    pcm = await reader.readexactly(WINDOW)
                    verdict = await verifier.verify(
                        VerifyRequest("Hey Google", wake_word_audio_ms=1500), pcm, final=True)
                    if isinstance(verdict, Verdict):
                        result = dict(boundary=verdict.wake_word_audio_ms,
                                      verified=verdict.accepted and verdict.hey_google_verified)
                        writer.write((json.dumps(result) + "\n").encode())
                        await writer.drain()
            except (asyncio.IncompleteReadError, ConnectionError, TimeoutError):
                # A readiness check or controller teardown closes the one-shot pipe.
                return
            finally:
                writer.close()

        async with await asyncio.start_unix_server(handle, SOCKET) as server:
            os.chown(SOCKET, 0, int(os.environ["HA_GID"]))
            SOCKET.chmod(0o660)
            await server.serve_forever()
    finally:
        await verifier.stop()


if __name__ == "__main__":
    asyncio.run(serve())
