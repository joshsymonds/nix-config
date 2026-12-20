"""One final Hey Google decision per local connection in the Voice Support image."""

import asyncio
from contextlib import contextmanager, suppress
import logging
import os
from pathlib import Path
import socket
import sys

SOCKET = Path("/socket/verify.sock")
MODEL = Path("/models/parakeet-tdt_ctc-110m-en-int8")
PHRASE = "Hey Google"
MAX_CLIENTS = 4
MAX_PCM = 99_200
TAIL = 3_200
BYTES_PER_MS = 32
READ_TIMEOUT = 1.0
VERIFY_TIMEOUT = 5.0


async def read_frame(client):
    loop = asyncio.get_running_loop()
    frame = bytearray()
    size = None
    while size is None or len(frame) < 4 + size:
        # Allow one extra byte to detect oversized or pipelined input without
        # requiring a half-close from a client waiting for the answer.
        chunk = await loop.sock_recv(client, 4 + MAX_PCM + 1 - len(frame))
        if not chunk:
            raise ValueError
        frame.extend(chunk)
        if size is None and len(frame) >= 4:
            size = int.from_bytes(frame[:4], "big")
            detection_ms = (size - TAIL) // BYTES_PER_MS
            if not 3202 <= size <= MAX_PCM or size % 2 or detection_ms <= 0:
                raise ValueError
    if len(frame) != 4 + size:
        raise ValueError
    return bytes(frame[4:]), detection_ms


async def judge(verifier, pcm, detection_ms):
    try:
        from voice.verify import Verdict, VerifyRequest

        request = VerifyRequest(PHRASE, wake_word_audio_ms=detection_ms)
        verdict = await verifier.verify(request, pcm, final=True)
        # Some upstream failures deliberately return accepted=True.
        return (
            isinstance(verdict, Verdict)
            and verdict.accepted is True
            and verdict.hey_google_verified is True
            and verdict.reason is None
            and verdict.detail.get("error") is None
            and verdict.detail.get("rejected_by") is None
            and type(verdict.wake_word_audio_ms) is int
            and 0 < verdict.wake_word_audio_ms <= len(pcm) // BYTES_PER_MS
        )
    except Exception:
        # Decoder exceptions and verdict details can contain private data.
        return False


def reply(client, accepted):
    # No EOF handshake. Reject trailing bytes already queued at decision time.
    # Drain at most one additional frame so closing with unread data is less
    # likely to reset the connection and discard the rejection.
    with suppress(OSError):
        try:
            if client.recv(4 + MAX_PCM):
                accepted = False
        except BlockingIOError:
            pass
        client.sendall(b"1" if accepted else b"0")


async def handle(client, verifier):
    # Kaldi shields its resident decoder from cancellation. On timeout close
    # the socket immediately, but retain this slot until the work really ends.
    async with asyncio.TaskGroup() as work:
        with client:
            try:
                async with asyncio.timeout(READ_TIMEOUT):
                    pcm, detection_ms = await read_frame(client)
            except (OSError, ValueError):
                reply(client, False)
                return
            task = work.create_task(judge(verifier, pcm, detection_ms))
            done, _ = await asyncio.wait({task}, timeout=VERIFY_TIMEOUT)
            reply(client, bool(done) and not task.cancelled() and task.result())


@contextmanager
def listen(path):
    if path.is_socket():
        path.unlink()
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
        listener.setblocking(False)
        listener.bind(str(path))
        try:
            os.chown(path, -1, path.parent.stat().st_gid)
            path.chmod(0o660)
            listener.listen(MAX_CLIENTS)
            yield listener
        finally:
            path.unlink(missing_ok=True)


async def serve(listener, verifier):
    loop = asyncio.get_running_loop()
    active = set()
    async with asyncio.TaskGroup() as clients:
        while True:
            client, _ = await loop.sock_accept(listener)
            client.setblocking(False)
            if len(active) >= MAX_CLIENTS:
                with client:
                    reply(client, False)
                await asyncio.sleep(0)  # Let active clients run even under a full backlog.
                continue
            task = clients.create_task(handle(client, verifier))
            active.add(task)
            task.add_done_callback(active.discard)


async def main():
    from voice.ctc_wake import CtcWake
    from voice.wake_kaldi import KaldiVerifier

    verifier = KaldiVerifier(Path("wake.yaml").resolve())
    try:
        await verifier.start()
        if not verifier.knows(PHRASE):
            raise RuntimeError("Hey Google unavailable")
        ctc = CtcWake.load(MODEL, ["hey_google"])
        if ctc is None:
            raise RuntimeError("Parakeet unavailable")
        verifier.attach_ctc(ctc)
        with listen(SOCKET) as listener:
            await serve(listener, verifier)
    finally:
        await verifier.stop()


if __name__ == "__main__":
    # -I excludes the image's /usr/src/voice working directory.
    sys.path.insert(0, str(Path.cwd()))
    logging.disable(logging.CRITICAL)
    try:
        asyncio.run(main())
    except Exception:
        sys.exit("Phone verification unavailable")
