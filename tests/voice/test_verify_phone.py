"""Offline phone verifier contract. Only synthetic bytes and local Unix sockets."""

import asyncio
from contextlib import redirect_stderr, redirect_stdout
from dataclasses import dataclass, field, replace
import io
import os
from pathlib import Path
import socket
import stat
import struct
import sys
import tempfile
from types import ModuleType, SimpleNamespace
import unittest
from unittest.mock import AsyncMock, Mock, patch

HOST = Path(__file__).resolve().parents[2] / "hosts/ultraviolet"
with patch.object(sys, "path", [str(HOST), *sys.path]):
    from mentat_history import verify_phone as phone


@dataclass(frozen=True)
class VerifyRequest:
    wake_word_phrase: str
    satellite_id: str | None = None
    wake_word_audio_ms: int = 0


@dataclass(frozen=True)
class Verdict:
    accepted: bool
    reason: str | None = None
    wake_word_audio_ms: int | None = None
    detail: dict = field(default_factory=dict)
    hey_google_verified: bool = False


YES = Verdict(True, wake_word_audio_ms=1100, hey_google_verified=True,
              detail={"error": None, "rejected_by": None})
PCM = b"\x01\x80" * 24000 + b"\xab\x7f" * 1600


def frame(pcm):
    return struct.pack(">I", len(pcm)) + pcm


class PhoneVerifierTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.path = Path(self.enterContext(tempfile.TemporaryDirectory())) / "verify.sock"
        self.verifier = Mock(start=AsyncMock(), stop=AsyncMock(), verify=AsyncMock(return_value=YES))
        self.verifier.knows.return_value = True
        self.kaldi = Mock(return_value=self.verifier)
        self.ctc = Mock()
        self.enterContext(patch.dict(sys.modules, {
            "voice": ModuleType("voice"),
            "voice.verify": SimpleNamespace(Verdict=Verdict, VerifyRequest=VerifyRequest),
            "voice.ctc_wake": SimpleNamespace(CtcWake=self.ctc),
            "voice.wake_kaldi": SimpleNamespace(KaldiVerifier=self.kaldi),
        }))

    async def test_start_both_models_once_before_listening_and_stop(self):
        self.assertEqual(phone.SOCKET, Path("/socket/verify.sock"))

        async def serve(listener, verifier):
            self.assertIs(verifier, self.verifier)
            self.kaldi.assert_called_once_with(Path.cwd() / "wake.yaml")
            verifier.start.assert_awaited_once_with()
            verifier.knows.assert_called_once_with("Hey Google")
            self.ctc.load.assert_called_once_with(
                Path("/models/parakeet-tdt_ctc-110m-en-int8"), ["hey_google"]
            )
            verifier.attach_ctc.assert_called_once_with(self.ctc.load.return_value)
            verifier.stop.assert_not_awaited()
            self.assertEqual(listener.getsockname(), str(self.path))
            raise asyncio.CancelledError

        with patch.object(phone, "SOCKET", self.path), patch.object(phone, "serve", serve):
            with self.assertRaises(asyncio.CancelledError):
                await phone.main()
        self.verifier.stop.assert_awaited_once_with()
        self.assertFalse(self.path.exists())

    async def test_unavailable_models_never_listen_even_for_direct_kaldi_accepts(self):
        with patch.object(phone, "listen") as listen:
            self.verifier.start.side_effect = RuntimeError
            with self.assertRaises(RuntimeError):
                await phone.main()
            self.verifier.start.side_effect = None
            self.verifier.knows.return_value = False
            with self.assertRaises(RuntimeError):
                await phone.main()
            self.ctc.load.assert_not_called()
            self.verifier.knows.return_value = True
            self.ctc.load.side_effect = [RuntimeError(), None]
            for _ in range(2):
                with self.assertRaises(RuntimeError):
                    await phone.main()
            listen.assert_not_called()
            self.verifier.attach_ctc.assert_not_called()
            self.assertEqual(self.verifier.stop.await_count, 4)

    def test_socket_group_before_mode_and_stale_socket_recovery(self):
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as stale:
            stale.bind(str(self.path))
        original = os.chown

        def change_group(path, uid, gid):
            original(path, uid, gid)
            # Make setting the final mode after chown observable even under umask 0117.
            path.chmod(0o600)

        with patch.object(os, "chown", side_effect=change_group) as chown, phone.listen(self.path):
            info = self.path.stat()
            chown.assert_called_once_with(self.path, -1, self.path.parent.stat().st_gid)
            self.assertEqual(info.st_gid, self.path.parent.stat().st_gid)
            self.assertTrue(stat.S_ISSOCK(info.st_mode))
            self.assertEqual(stat.S_IMODE(info.st_mode), 0o660)
        self.assertFalse(self.path.exists())

    def test_group_failure_does_not_publish_socket(self):
        with patch.object(os, "chown", side_effect=PermissionError):
            with self.assertRaises(PermissionError), phone.listen(self.path):
                self.fail("served without the socket group")
        self.assertFalse(self.path.exists())

    def start_server(self):
        listener = self.enterContext(phone.listen(self.path))
        server = asyncio.create_task(phone.serve(listener, self.verifier))

        async def stop():
            server.cancel()
            with self.assertRaises(asyncio.CancelledError):
                await server

        self.addAsyncCleanup(stop)

    async def exchange(self, data, *, eof=False):
        async with asyncio.timeout(3):
            reader, writer = await asyncio.open_unix_connection(self.path)
            try:
                writer.write(data)
                if eof:
                    writer.write_eof()
                # Reading through EOF also checks that exactly one byte was sent.
                return await reader.read()
            finally:
                writer.close()
                await writer.wait_closed()

    async def test_exact_pcm_including_tail_and_fractional_ms_no_eof(self):
        self.start_server()
        for size, detection in [(3232, 1), (3262, 1), (51200, 1500), (51230, 1500), (99200, 3000)]:
            with self.subTest(size=size):
                pcm = b"\x01\x80" * ((size - 3200) // 2) + PCM[-3200:]
                self.verifier.verify.return_value = replace(YES, wake_word_audio_ms=detection)
                self.assertEqual(await self.exchange(frame(pcm)), b"1")
                self.verifier.verify.assert_awaited_once_with(
                    VerifyRequest("Hey Google", wake_word_audio_ms=detection), pcm, final=True
                )
                self.verifier.verify.reset_mock()

    async def test_fragmented_header_and_partial_sample_reads(self):
        parts = [b"\0", b"\0\xc8", b"\0" + PCM[:1], PCM[1:48001], PCM[48001:]]
        with patch.object(asyncio.get_running_loop(), "sock_recv", side_effect=parts):
            self.assertEqual(await phone.read_frame(object()), (PCM, 1500))

    async def test_bad_length_rejected_from_header_alone(self):
        self.start_server()
        for size in (0, 3200, 3202, 3230, 3233, 99199, 99202, 0xFFFFFFFF):
            with self.subTest(size=size):
                self.assertEqual(await self.exchange(struct.pack(">I", size)), b"0")
        self.assertEqual(await self.exchange(struct.pack("<I", len(PCM))), b"0")
        self.verifier.verify.assert_not_awaited()

    async def test_truncated_and_overlong_frames_do_not_decode(self):
        self.start_server()
        valid = frame(PCM)
        for data in (b"", valid[:3], valid[:4], valid[:-1], valid + b"x", valid + frame(bytes(3232))):
            with self.subTest(length=len(data)):
                self.assertEqual(await self.exchange(data, eof=True), b"0")
        self.verifier.verify.assert_not_awaited()
        self.assertEqual(await self.exchange(valid, eof=True), b"1")

    async def test_only_explicit_confirmation_with_valid_boundary_and_no_error(self):
        self.start_server()
        invalid = [
            None, SimpleNamespace(ms=100), SimpleNamespace(**vars(YES)),
            Verdict(True, reason="error"), Verdict(True, wake_word_audio_ms=1100),
            replace(YES, accepted=False), replace(YES, accepted=1),
            replace(YES, hey_google_verified=1), replace(YES, hey_google_verified="true"),
            replace(YES, reason="timeout"), replace(YES, reason="unknown_wake_word"),
            replace(YES, detail={"error": "failed"}), replace(YES, detail={"rejected_by": "error"}),
            replace(YES, detail=None),
        ]
        invalid.extend(replace(YES, wake_word_audio_ms=ms)
                       for ms in (None, False, True, 0, -1, 1.0, "1", 1601))
        for verdict in invalid:
            with self.subTest(verdict=verdict):
                self.verifier.verify.return_value = verdict
                self.assertEqual(await self.exchange(frame(PCM)), b"0")
        self.verifier.verify.return_value = replace(YES, wake_word_audio_ms=1600)
        self.assertEqual(await self.exchange(frame(PCM)), b"1")

    async def test_decoder_errors_are_private_and_do_not_poison_next_call(self):
        self.start_server()
        self.verifier.verify.side_effect = [TimeoutError("private"), RuntimeError("private"), YES]
        output = io.StringIO()
        with redirect_stderr(output), redirect_stdout(output), self.assertNoLogs(level="WARNING"):
            for expected in (b"0", b"0", b"1"):
                self.assertEqual(await self.exchange(frame(PCM)), expected)
        self.assertEqual(output.getvalue(), "")

    async def test_stalled_header_and_body_timeout_without_eof(self):
        with patch.object(phone, "READ_TIMEOUT", 0):
            for data in (b"\0", frame(PCM)[:-2]):
                # Queue the partial frame before starting the zero-deadline read.
                client, server = socket.socketpair()
                with client, server:
                    client.setblocking(False)
                    server.setblocking(False)
                    client.sendall(data)
                    async with asyncio.timeout(3):
                        await phone.handle(server, self.verifier)
                    self.assertEqual(client.recv(2), b"0")
                    self.assertEqual(client.recv(2), b"")
        self.verifier.verify.assert_not_awaited()

    async def test_timeout_replies_immediately_but_keeps_decoder_slot_until_finished(self):
        release = asyncio.Event()
        finished = asyncio.Event()

        async def stalled(*args, **kwargs):
            await release.wait()
            finished.set()
            return YES

        self.verifier.verify.side_effect = stalled
        with (
            patch.object(phone, "MAX_CLIENTS", 1),
            patch.object(phone, "VERIFY_TIMEOUT", 0),
            patch.object(phone, "READ_TIMEOUT", 60),  # A second reader would stall exchange.
        ):
            self.start_server()
            self.assertEqual(await self.exchange(frame(PCM)), b"0")
            self.assertFalse(finished.is_set())
            self.assertEqual(await self.exchange(b""), b"0")
            self.verifier.verify.assert_awaited_once()
            release.set()
            async with asyncio.timeout(3):
                await finished.wait()

    async def test_extra_bytes_during_decode_veto_an_accept(self):
        decoding = asyncio.Event()
        release = asyncio.Event()

        async def delayed(*args, **kwargs):
            decoding.set()
            await release.wait()
            return YES

        self.verifier.verify.side_effect = delayed
        self.start_server()
        async with asyncio.timeout(3):
            reader, writer = await asyncio.open_unix_connection(self.path)
            try:
                writer.write(frame(PCM))
                await decoding.wait()
                writer.write(frame(PCM))
                await writer.drain()
                release.set()
                self.assertEqual(await reader.read(), b"0")
                self.verifier.verify.assert_awaited_once()
            finally:
                writer.close()
                await writer.wait_closed()


if __name__ == "__main__":
    unittest.main()
