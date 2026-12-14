"""Offline replay through the pinned HA entry point and ESPHome callbacks."""

import asyncio
from contextlib import nullcontext
from dataclasses import replace
from functools import partial
import json
from pathlib import Path
import sys
import struct
from types import SimpleNamespace as NS
import unittest
import wave
from unittest.mock import AsyncMock, Mock, patch
from uuid import uuid4

from aioesphomeapi import APIClient
from aioesphomeapi.api_pb2 import VoiceAssistantRequest, VoiceAssistantAudio
from aioesphomeapi.model import (
    APIVersion, DeviceInfo, SwitchInfo, SwitchState, MediaPlayerInfo,
    MediaPlayerEntityState, MediaPlayerSupportedFormat, VoiceAssistantEventType as Event,
)
from homeassistant.components.assist_pipeline.default_pipeline import _DefaultPipelineProcessor
from homeassistant.components.esphome import assist_satellite
from homeassistant.components.voice_support.client import VoiceSupportClient, WakeWordAccepted
from homeassistant.helpers import intent

sys.path.insert(0, "hosts/ultraviolet")
from voice_probe import ha, ha_hook as hook, ha_runtime as runtime

FIX = json.loads(Path("tests/voice/fixtures/duplex_ha.json").read_text())
CASES = (
    "test_pinned_ha_owner_and_verified_start", "test_only_living_room_route",
    "test_no_provider_dispatch_or_recording", "test_local_playback_and_mic_overlap",
    "test_stop_preserves_mute_and_alarms", "test_abort_and_recovery",
    "test_late_probe_audio_does_not_block_readmission",
)


class Probe(unittest.IsolatedAsyncioTestCase):
    def spy(self, obj, name, **kwargs):
        return self.enterContext(patch.object(obj, name, **kwargs))

    async def asyncSetUp(self):
        self.spies = [self.spy(_DefaultPipelineProcessor, name) for name in
                      ("speech_to_text", "recognize_intent", "text_to_speech")]
        self.spies += [self.spy(intent, "async_handle"), self.spy(hook.voice_support, "async_start_run")]
        self.spies += [self.spy(VoiceSupportClient, "async_start_run"), self.spy(wave, "open"),
                       self.spy(Path, "write_bytes")]
        self.verify = self.spy(runtime, "verify", wraps=runtime.verify)
        sock = self.spy(runtime, "SOCKET")
        sock.parent.lstat.return_value = NS(st_uid=0, st_mode=0o40750)
        sock.lstat.return_value = NS(st_uid=0, st_mode=0o140660)
        self.peer = Mock()
        self.peer.getsockopt.return_value = struct.pack("3i", 10, 0, 0)
        self.pipe = Mock(drain=AsyncMock(), wait_closed=AsyncMock())
        self.pipe.get_extra_info.return_value = self.peer

        async def connect(*args, **kwargs):
            decision = dict(boundary=self.verdict.wake_word_audio_ms,
                            verified=self.verdict.hey_google_verified)
            return NS(readline=AsyncMock(side_effect=[
                (runtime.IMAGE + "\n").encode(), json.dumps(decision).encode()])), self.pipe

        self.spy(asyncio, "open_unix_connection", side_effect=connect)
        verdict = FIX["verdict"]["wake_word_output"]
        self.verdict = WakeWordAccepted(**verdict)
        self.started = self.spy(hook, "async_at_started")
        self.spy(hook.voice_support, "async_verifies_wake_word", return_value=True)
        self.spy(hook.dr, "async_get")
        self.spy(hook.er, "async_get", return_value=Mock(async_get_entity_id=Mock(return_value="timer_list.unit")))
        self.spy(hook.dr, "async_entries_for_config_entry", return_value=[
            NS(id="device", connections={("mac", FIX["device"]["mac_address"])})])
        self.spy(hook.er, "async_entries_for_device", return_value=[
            NS(domain="assist_satellite", config_entry_id="entry", entity_id="assist_satellite.unit")])
        self.hass = Mock(data={hook.DATA_FFMPEG_PROXY: object(),
                               hook.voice_support.DATA_CLIENT: NS(url="http://127.0.0.1:10900")})
        self.hass.config.internal_url = "http://172.31.0.200:8123"
        self.hass.states.is_state.side_effect = lambda entity, value: self.states.get(entity) == value
        self.states = {"assist_satellite.unit": "idle", "timer_list.unit": "0"}
        self.cli = Mock(connected_address="172.31.0.83", is_connected=True)
        self.owner = NS(active_wake_words=["hey_google"],
                        available_wake_words=[NS(id="hey_google", wake_word="Hey Google")])
        self.cli.get_voice_assistant_configuration = AsyncMock(return_value=self.owner)
        self.cli.subscribe_voice_assistant.side_effect = partial(APIClient.subscribe_voice_assistant, self.cli)
        self.conn = self.cli._get_connection.return_value = self.cli._connection
        self.handlers = {}
        self.conn.add_message_callback.side_effect = lambda fn, types: self.handlers.update({types[0]: fn})
        self.cli._create_background_task.side_effect = asyncio.create_task
        supported = MediaPlayerSupportedFormat("flac", 48000, 1, 1, 2)
        self.data = NS(client=self.cli, available=True, stale_state=set(), api_version=APIVersion(1, 19),
                       device_info=DeviceInfo(**FIX["device"]), main_device_entry_id="device",
                       assist_pipeline_state=False, disconnect_callbacks=set(),
                       info={SwitchInfo: {(0, 1): SwitchInfo(name="Mute")},
                             MediaPlayerInfo: {(0, 2): MediaPlayerInfo(supported_formats=[supported])}},
                       state={SwitchState: {(0, 1): SwitchState()},
                              MediaPlayerEntityState: {(0, 2): MediaPlayerEntityState(state=1, volume=.5)}})
        self.entry = Mock(state=hook.ConfigEntryState.LOADED, entry_id="entry", unique_id=FIX["device"]["mac_address"], runtime_data=self.data,
                          data={"host": "172.31.0.83", "port": 6053, "noise_psk": "redacted"})
        self.hass.config_entries.async_entries.return_value = [self.entry]
        self.controller = Mock()
        self.remove = hook.install(self.controller)
        self.addCleanup(self.remove)
        self.sat = await self.setup_sat(self.entry)
        self.hass.data[hook.DATA_COMPONENT] = Mock(get_entity=Mock(return_value=self.sat))
        self.sat._async_subscribe_voice_assistant()
        self.r = self.cli.subscribe_voice_assistant.call_args.kwargs["handle_start"].__self__
        self.r.clock = Mock(monotonic_ns=Mock(return_value=100))
        # Complete the controller bridge inline for non-blocking calls.
        # Waiting calls below are driven by individual protocol messages.
        def submit(coro, loop):
            self.assertIs(loop, self.hass.loop)
            with self.assertRaises(StopIteration) as completed:
                coro.send(None)
            return Mock(result=Mock(return_value=completed.exception.value))

        self.spy(asyncio, "run_coroutine_threadsafe", side_effect=submit)
        self.session = ha.Session(self.r, self.hass.loop)
        self.session.inspect()
        self.id = uuid4()

    async def setup_sat(self, entry):
        entities = []
        await assist_satellite.async_setup_entry(self.hass, entry, entities.extend)
        sat, = entities
        sat.entity_id = "assist_satellite.unit"
        sat.hass = self.hass
        sat._satellite_config.active_wake_words = ["hey_google"]
        sat._device_can_send_wake_word_audio = True
        self.spies.append(self.spy(sat, "async_accept_pipeline_from_satellite"))
        return sat

    async def asyncTearDown(self):
        self.cli.subscribe_voice_assistant.assert_called_once()
        for spy in self.spies:
            spy.assert_not_called()
        self.cli.send_voice_assistant_timer_event.assert_not_called()
        self.cli.switch_command.assert_not_called()

    async def arm(self):
        return await self.r.arm(self.id, 1, 1000000000)

    async def request(self, **override):
        msg = VoiceAssistantRequest.FromString(bytes.fromhex(FIX["request_hex"]))
        for key, value in override.items():
            setattr(msg, key, value)
        self.handlers[VoiceAssistantRequest](msg)
        await asyncio.sleep(0)

    async def audio(self, data):
        self.handlers[VoiceAssistantAudio](VoiceAssistantAudio(data=data, data2=b"other"))
        await asyncio.sleep(0)

    async def wake(self):
        await self.request()
        for _ in range(FIX["audio"]["frames"]):
            await self.audio(bytes(FIX["audio"]["bytes"]))
        await asyncio.sleep(0)

    async def accept(self):
        pending = await self.arm()
        await self.wake()
        self.assertTrue(pending.done())
        return pending.result()

    async def test_pinned_ha_owner_and_verified_start(self):
        self.assertEqual(self.r.installed.ha_version, "2026.12.0")
        compatibility = self.session.check(ha.EXPECTED, self.r.installed)
        self.assertTrue(compatibility.sole_owner and compatibility.verification_patch_present)
        orig = self.r.owner
        self.r.owner = None
        with self.assertRaises(RuntimeError):
            await self.arm()
        self.r.owner = orig
        with patch.object(self.owner, "active_wake_words", []), self.assertRaises(RuntimeError):
            await self.arm()
        accepted = await self.accept()
        self.assertEqual((accepted.attempt_id, accepted.request_boundary_ms,
                          accepted.accepted_boundary_ms), (self.id, 1500, 1100))
        self.assertEqual(self.cli.send_voice_assistant_event.call_args_list[-1].args[0],
                         Event.VOICE_ASSISTANT_STT_START)
        self.assertTrue(self.r.frames.empty())
        self.verify.assert_awaited_with(bytes(57600))
        with self.assertLogs(level="ERROR") as logs:
            await self.request(conversation_id="continuation")
            await asyncio.sleep(0)
        self.assertTrue(any(ha.HOLD in line for line in logs.output))
        self.assertFalse(self.r.active)
        self.assertEqual(self.r.rejected, 1)

    async def test_only_living_room_route(self):
        self.hass.config_entries.async_entries.return_value.append(self.entry)
        with self.assertRaises(RuntimeError):
            await self.arm()
        self.hass.config_entries.async_entries.return_value.pop()
        for changes in (dict(available=False), dict(api_version=APIVersion(1, 18)),
                        dict(device_info=replace(self.data.device_info, project_version="old")),
                        dict(main_device_entry_id="foreign")):
            with patch.multiple(self.data, **changes), self.assertRaises(RuntimeError):
                await self.arm()
        with patch.dict(self.states, {"timer_list.unit": "1"}), self.assertRaises(RuntimeError):
            await self.arm()
        media = self.data.state[MediaPlayerEntityState]
        with patch.dict(media, {(0, 2): MediaPlayerEntityState(state=2, volume=.5)}), self.assertRaises(RuntimeError):
            await self.arm()
        await self.arm()
        other = await self.setup_sat(NS(runtime_data=NS(client=Mock(connected_address="172.31.0.84"), api_version=APIVersion(1, 19),
                                                       device_info=self.data.device_info)))
        other._async_subscribe_voice_assistant()
        callbacks = other.cli.subscribe_voice_assistant.call_args.kwargs
        self.assertEqual(callbacks["handle_start"], other.handle_pipeline_start)
        await callbacks["handle_audio"](b"outside")
        self.assertEqual(other._audio_queue.get_nowait(), b"outside")
        self.assertTrue(self.r.frames.empty())
        with self.assertLogs(level="ERROR") as logs:
            await self.request(wake_word_phrase="")
            await asyncio.sleep(0)
        self.assertTrue(any(ha.HOLD in line for line in logs.output))
        self.assertFalse(self.r.active)
        self.verify.assert_awaited_once_with()

    async def exercise_worker(self, mounts):
        # Run the disposable interpreter's entry point up to its model
        # boundary. No real server, file ownership changes, or timeout.
        decoder = Mock(start=AsyncMock(), stop=AsyncMock(), verify=AsyncMock())
        decoder.verify.return_value = NS(accepted=True, hey_google_verified=True,
                                         wake_word_audio_ms=1100)
        kaldi = Mock(return_value=decoder)
        modules = {"voice.ctc_wake": NS(CtcWake=Mock()),
                   "voice.verify": NS(VerifyRequest=lambda phrase, **kw: NS(wake_word_phrase=phrase, **kw), Verdict=NS),
                   "voice.wake_kaldi": NS(KaldiVerifier=kaldi)}
        server = AsyncMock()
        reader = NS(readexactly=AsyncMock(return_value=bytes(runtime.WINDOW)))
        writer = Mock(drain=AsyncMock())

        async def listen(handler, path):
            self.assertIs(path, runtime.SOCKET)
            await handler(reader, writer)
            return server

        def dirs(path):
            return iter([Path("lo" if str(path) == "/sys/class/net" else "local-model")])

        with (patch.dict(sys.modules, modules),
              patch.dict(runtime.os.environ, PROBE_IMAGE=runtime.IMAGE, HA_GID="1"),
              patch.object(Path, "read_text", return_value=mounts) as table,
              patch.object(Path, "exists", return_value=False),
              patch.object(Path, "iterdir", dirs),
              patch.object(runtime.tempfile, "gettempdir", return_value="/tmp"),
              patch.object(runtime.tempfile, "mkdtemp", return_value="/tmp/cache"),
              patch.object(runtime.shutil, "copytree") as copy,
              patch.object(runtime.os, "chown"),
              patch.object(asyncio, "timeout", return_value=nullcontext()),
              patch.object(asyncio, "start_unix_server", side_effect=listen)):
            table.return_value = mounts.replace("/tmp tmpfs", "/tmp ext4")
            with self.assertRaises(PermissionError):
                await runtime.serve()
            kaldi.assert_not_called()
            table.return_value = mounts
            await runtime.serve()
        copy.assert_called_once_with("var/wake-train", Path("/tmp/cache/wake-train"))
        self.assertEqual(kaldi.call_args.kwargs["train_dir"], Path("/tmp/cache/wake-train"))
        decoder.verify.assert_awaited_once_with(
            NS(wake_word_phrase="Hey Google", wake_word_audio_ms=1500), bytes(57600), final=True)
        self.assertEqual(json.loads(writer.write.call_args.args[0]),
                         {"boundary": 1100, "verified": True})
        decoder.stop.assert_awaited_once()

    async def test_no_provider_dispatch_or_recording(self):
        mounts = "/dev/a / ext4 ro\n/dev/b /models ext4 ro\n" + "".join(
            f"tmpfs {p} tmpfs rw\n" for p in ["/tmp", "/run/voice-probe"])
        await self.exercise_worker(mounts)
        self.assertFalse(runtime.isolated(mounts + "/dev/b /data ext4 rw\n"))
        with (patch.object(self.peer, "getsockopt", return_value=struct.pack("3i", 10, 1000, 1000)),
              self.assertRaises(PermissionError)):
            await self.arm()
        self.pipe.write.assert_not_called()
        self.verdict = WakeWordAccepted(1100)
        pending = await self.arm()
        with self.assertLogs(ha._LOG, "CRITICAL"):
            await self.wake()
        self.assertTrue(pending.cancelled())
        self.assertEqual(self.r.rejected, 1)
        self.pipe.write.assert_called_once_with(bytes(57600))
        self.assertFalse(self.r.prefix)
        self.assertEqual(self.cli.send_voice_assistant_event.call_args_list[0].args[0],
                         Event.VOICE_ASSISTANT_WAKE_WORD_REJECTED)
        self.cli.media_player_command.assert_not_called()

    async def test_local_playback_and_mic_overlap(self):
        admission = await self.accept()
        response = uuid4()
        flac = await asyncio.to_thread(ha.encode, memoryview(bytes(16000)), ha.PCM, None)
        self.r.play(admission, response, flac, .5)
        args = self.cli.media_player_command.call_args
        self.assertTrue(args.kwargs["announcement"])
        self.assertEqual(args.args, (2,))
        filename = args.kwargs["media_url"].split("/")[-1]
        self.assertTrue(self.r.matches("device", filename))
        self.assertEqual(self.r.progress(response).rendered_max_frames, 0)
        request = Mock(method="GET")
        request.transport.get_extra_info.return_value = ("172.31.0.84", 1234)
        view = hook.FFmpegProxyView(Mock(), Mock())
        with self.assertRaises(ha.web.HTTPForbidden):
            await view.get(request, "device", filename)
        request.transport.get_extra_info.return_value = ("172.31.0.83", 1234)
        sink = Mock(prepare=AsyncMock(), write=AsyncMock())

        yield_loop = asyncio.sleep

        async def interrupt(delay):
            self.assertEqual(delay, .02)
            self.assertFalse(self.r.matches("device", filename))
            wire = VoiceAssistantAudio.FromString(bytes.fromhex(FIX["audio_hex"]))
            self.handlers[VoiceAssistantAudio](wire)
            await yield_loop(0)
            self.r.stop(response)

        with (patch.object(ha.web, "StreamResponse", return_value=sink),
              patch.object(asyncio, "sleep", interrupt)):
            await view.get(request, "device", filename)
        sink.write.assert_awaited_once()
        self.assertTrue(sink.write.await_args.args[0].startswith(b"fLaC"))
        request.transport.abort.assert_called_once()
        frame = self.session.microphone(admission, 2, 1000)
        self.assertEqual((frame.attempt_id, frame.samples.tobytes()), (self.id, b"ab"))
        self.assertEqual(self.session.progress(response, 1000).uncertainty_ns, 500000000)
        with self.assertLogs(ha._LOG, "CRITICAL"):
            self.hass.loop.call_later.call_args.args[1]()
        self.assertFalse(self.r.active)
        self.assertFalse(self.r.recovery.assist_verified)

    async def test_stop_preserves_mute_and_alarms(self):
        admission = await self.accept()
        response = uuid4()
        with patch.object(ha, "encode", return_value=b"fLaCfixture") as encode:
            audio = memoryview(bytes(16000))
            self.session.play_local(admission, response, audio, ha.PCM, 1000)
            encode.assert_called_once_with(audio, ha.PCM, 900 / ha.SECOND)
        self.data.state[SwitchState][0, 1] = SwitchState(state=True)
        self.states["timer_list.unit"] = "1"
        transport = self.r.transport = Mock()
        with self.assertRaises(ValueError):
            self.r.stop(uuid4())
        transport.abort.assert_not_called()
        self.session.stop(response, 1000)
        self.session.stop(response, 1000)
        self.assertEqual(self.session.counters(self.id).stale_stops, 1)
        transport.abort.assert_called_once()
        self.assertIsNone(self.r.token)
        self.cli.media_player_command.assert_called_once()
        self.assertTrue(self.data.state[SwitchState][0, 1].state)
        with self.assertLogs(ha._LOG, "ERROR") as logs:
            self.data.available = False
            for disconnect in self.data.disconnect_callbacks.copy():
                disconnect()
        self.assertIn(ha.HOLD, logs.output[-1])
        self.assertFalse(self.r.recovery.session_released)
        self.assertFalse(self.r.active)

    async def test_abort_and_recovery(self):
        first = await self.accept()
        await self.audio(b"aa")
        with self.assertLogs(ha._LOG, "WARNING") as prompt:
            cleanup = asyncio.create_task(self.r.cleanup(self.id, 900000000))
            await asyncio.sleep(0)
        self.assertIn("Handback", prompt.output[0])
        self.assertTrue(self.r.frames.empty())
        self.assertFalse(cleanup.done())
        self.r.clock.monotonic_ns.return_value = 101
        await self.wake()
        recovery = await cleanup
        self.assertTrue(recovery.assist_verified and recovery.routing_restored)
        self.assertNotEqual(first.wake_id, self.r.admission.wake_id)
        self.assertFalse(self.r.active)
        await self.audio(b"ab")
        self.assertTrue(self.sat._audio_queue.empty())
        self.assertEqual(self.session.cleanup(self.id, 900000000), recovery)
        with self.assertRaises(RuntimeError):
            await self.arm()
        old = self.id
        self.id = uuid4()
        pending = await self.arm()
        with self.assertRaises(RuntimeError):
            await self.r.cleanup(old, 900000000)
        self.assertTrue(self.r.active)
        self.hass.async_add_executor_job = AsyncMock(side_effect=RuntimeError("controller lost"))
        ready = self.started.call_args.args[1]
        with self.assertLogs(ha._LOG, "CRITICAL"), self.assertRaisesRegex(RuntimeError, "controller lost"):
            await ready(self.hass)
        self.assertIs(self.hass.async_add_executor_job.call_args.args[0], self.controller)
        self.assertTrue(pending.cancelled())
        self.assertFalse(self.data.disconnect_callbacks)
        start = self.spy(self.sat, "handle_pipeline_start", return_value=0)
        await self.request()
        start.assert_awaited_once()
        await self.audio(b"ab")
        self.assertEqual(self.sat._audio_queue.get_nowait(), b"ab")

    async def test_late_probe_audio_does_not_block_readmission(self):
        async def late_callbacks():
            await self.audio(b"late")
            await self.request(start=False)
            self.assertTrue(self.sat._audio_queue.empty())
            self.assertFalse(self.r.prefix)
            self.assertTrue(self.r.frames.empty())

        await self.accept()
        cleanup = asyncio.create_task(self.r.cleanup(self.id, 900000000))
        await asyncio.sleep(0)
        self.r.clock.monotonic_ns.return_value = 101
        await self.wake()
        self.assertTrue((await cleanup).assist_verified)
        await late_callbacks()

        installed = self.session.inspect()
        self.session.check(ha.EXPECTED, installed)
        self.id = uuid4()
        self.r.clock.monotonic_ns.return_value = 102
        self.verify.reset_mock()
        accepted = await self.accept()
        self.assertEqual(accepted.attempt_id, self.id)
        self.verify.assert_awaited_with(bytes(57600))
        self.assertTrue(self.r.frames.empty())
        await self.audio(b"new!")
        frame = self.session.microphone(accepted, 8192, 900000000)
        self.assertEqual((frame.sequence, bytes(frame.samples)), (0, b"new!"))

        with self.assertLogs(ha._LOG, "CRITICAL"):
            await self.request(start=False)
        self.assertFalse(self.r.recovery.assist_verified)
        await late_callbacks()

        start = self.spy(self.sat, "handle_pipeline_start", return_value=0)
        await self.request()
        self.assertEqual(start.await_args.args[4].audio_bytes, 48000)
        await self.audio(b"ordinary")
        await self.request(start=False)
        with self.assertRaises(RuntimeError):
            self.session.inspect()
        self.assertEqual(self.sat._audio_queue.get_nowait(), b"ordinary")
        self.assertIsNone(self.sat._audio_queue.get_nowait())


if __name__ == "__main__":
    suite = unittest.TestSuite(Probe(name) for name in CASES)
    result = unittest.TextTestRunner(stream=sys.stdout, verbosity=2).run(suite)
    if not result.wasSuccessful() or result.skipped or result.testsRun != len(CASES):
        sys.exit(1)
    print("All seven HA checks passed with zero skips")
