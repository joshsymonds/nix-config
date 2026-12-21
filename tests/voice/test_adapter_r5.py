"""Installed adapter, HA satellite and household worker on an in-memory wire."""

import asyncio
from dataclasses import replace
from functools import partial
from importlib.metadata import version
import inspect
import json
import os
from pathlib import Path
import struct
from types import SimpleNamespace as NS
import unittest
from unittest.mock import AsyncMock, Mock, patch

from aioesphomeapi import APIClient, build_device_unique_id
from aioesphomeapi.api_pb2 import (
    MediaPlayerStateResponse, VoiceAssistantAudio, VoiceAssistantRequest,
)
from aioesphomeapi.model import (
    MediaPlayerEntityState, MediaPlayerFormatPurpose, MediaPlayerInfo,
    MediaPlayerState, MediaPlayerSupportedFormat, SwitchInfo, SwitchState,
    VoiceAssistantEventType as Event,
)
from aiohttp import WSMsgType, web
from aiohttp.test_utils import make_mocked_request
from homeassistant.components.assist_pipeline.default_pipeline import PipelineStage, _DefaultPipelineProcessor
from homeassistant.components.esphome import assist_satellite
from homeassistant.components.esphome.ffmpeg_proxy import FFmpegProxyData
from homeassistant.components.http import KEY_HASS
from homeassistant.components.voice_support import client as support_client
import voice_adapter
from voice_adapter import admission as ha
from voice_adapter.ports import Cancel, Disabled, Final, HouseRooms, Limits, Local, Owner, Speaker
from voice_adapter.routing import HomeAssistantServices
from voice_adapter.transport import DeviceProxy, DeviceSink

from adapter_harness import API, DEVICE, FIX, PACKAGE, REQUEST, SITE
import test_adapter_routing
from test_adapter_transport import PCM, Peer


WINDOW = struct.pack("<28800h", *range(28800))


class Assembly(unittest.IsolatedAsyncioTestCase):
    # Share the real HA registries, intent agent and virtual timer fixture.
    new_router = test_adapter_routing.RoutingTests.new_router
    setup_agent = test_adapter_routing.RoutingTests.setup_agent

    async def asyncSetUp(self):
        self.enterContext(patch.dict(os.environ))
        os.environ.pop("MENTAT_WAKE_KEY_FILE", None)
        await test_adapter_routing.RoutingTests.asyncSetUp(self)
        self.manager = await self.setup_agent()
        self.addCleanup(self.cancel_timers)
        self.scheduled = self.enterContext(patch.object(self.hass.loop, "call_at"))
        b = self.binding
        self.effects = self.io.effects
        self.frames = []
        mic = self.io.mic

        async def receive(frame, deadline):
            await mic(frame, deadline)
            self.frames.append(frame)

        self.io.mic = receive
        self.io.decide = AsyncMock(wraps=self.io.decide)
        self.io.send = AsyncMock(wraps=self.io.send)
        self.hass.config.internal_url = "http://192.0.2.2:8123"
        self.peer = Peer()
        self.peer.connected_address = "172.31.0.83"
        self.cli = Mock(connected_address=self.peer.connected_address, is_connected=True,
                        api_version=API, noise_psk="synthetic", _connection=self.peer)
        self.cli._get_connection.return_value = self.peer
        self.cli._create_background_task.side_effect = asyncio.create_task
        for method in ("subscribe_voice_assistant", "media_player_command"):
            getattr(self.cli, method).side_effect = partial(getattr(APIClient, method), self.cli)
        self.cli.get_voice_assistant_configuration = AsyncMock(return_value=NS(
            active_wake_words=["hey_google"],
            available_wake_words=[NS(id="hey_google", wake_word="Hey Google")]))
        fmt = MediaPlayerSupportedFormat("flac", 48000, 1, MediaPlayerFormatPurpose.ANNOUNCEMENT, 2)
        mute = SwitchInfo(name="Mute")
        self.data = NS(
            client=self.cli, api_version=API, device_info=DEVICE, available=True,
            stale_state=set(), main_device_entry_id=b.device, assist_pipeline_state=False,
            disconnect_callbacks=set(), media_player_formats={4: [fmt]},
            info={SwitchInfo: {(0, 1): mute},
                  MediaPlayerInfo: {(0, 4): MediaPlayerInfo(supported_formats=[fmt])}},
            state={SwitchState: {(0, 1): SwitchState()},
                   MediaPlayerEntityState: {(0, 4): MediaPlayerEntityState(
                       state=MediaPlayerState.IDLE, volume=.5)}})
        self.entry = Mock(state=ha.ConfigEntryState.LOADED, entry_id=b.entry_id,
                          runtime_data=self.data, unique_id=b.mac,
                          data=dict(host=self.peer.connected_address, port=6053, noise_psk="synthetic"))
        self.enterContext(patch.object(type(self.hass.config_entries), "async_entries",
                                       return_value=[self.entry]))
        ha.dr.async_get(self.hass).async_update_device(
            b.device, new_connections={("mac", b.mac)})
        self.entities.async_update_entity(b.satellite, config_entry_id=b.entry_id)
        self.mute = self.entities.async_get_or_create(
            "switch", "esphome", build_device_unique_id(b.mac, mute), device_id=b.device)
        self.hass.states.async_set(self.mute.entity_id, "off")
        self.hass.states.async_set(b.satellite, "idle")
        self.support = Mock(url="http://127.0.0.1:10900")
        self.support.async_start_run = AsyncMock(side_effect=self.support_run)
        self.hass.data[ha.voice_support.DATA_CLIENT] = self.support
        self.enterContext(patch.object(ha.voice_support, "async_is_enabled", return_value=True))
        self.routes = []
        self.binding = replace(b, client=self.cli)
        await self.subscribe()

    def cancel_timers(self):
        for task in self.manager.timer_tasks.values():
            task.cancel()

    async def subscribe(self, enabled=True):
        entities = []
        await assist_satellite.async_setup_entry(self.hass, self.entry, entities.extend)
        self.sat, = entities
        self.sat.hass, self.sat.entity_id = self.hass, self.binding.satellite
        self.sat._device_can_send_wake_word_audio = True
        self.sat._satellite_config.active_wake_words = ["hey_google"]
        self.hass.data[ha.DATA_COMPONENT] = Mock(get_entity=Mock(return_value=self.sat))
        ha.install(self.sat, self.routes.append, enabled=enabled)
        self.sat._async_subscribe_voice_assistant()
        self.binding = replace(self.binding, owner=self.sat._unsubscribe_voice_assistant)

    async def support_run(self, request, source):
        socket = AsyncMock(closed=False)

        async def answers():
            event = await self.answer
            if event is not None:
                yield NS(type=WSMsgType.TEXT, json=lambda: event)

        socket.__aiter__.side_effect = answers
        self.socket = socket
        return support_client.AudioRun(self.hass, socket, source, True, request)

    def arm(self, idle=15):
        self.route = self.routes[-1]
        self.binding = replace(self.binding, generation=self.binding.generation + 1)
        self.g = self.binding.generation
        limits = Limits(idle=idle)
        self.io.media = Owner.IDLE
        self.io.led = False
        self.answer = asyncio.Future()
        self.sink = DeviceSink(self.binding, self.clock, limits)
        self.session = voice_adapter.create_adapter(
            enabled=True, binding=self.binding, clock=self.clock, limits=limits,
            verifier=ha.LocalVerifier(), services=HomeAssistantServices(self.io, self.clock),
            rooms=self.io.rooms, room=self.io, worker=self.io, sink=self.sink)
        self.sink.attach(self.session.transport)
        self.route.arm(self.session.lifecycle, self.session.start, self.session.transport.data)

    async def replay(self, message):
        self.peer.replay(message)
        await asyncio.sleep(0)

    async def audio(self, data):
        for i in range(0, len(data), 3200):
            self.peer.replay(VoiceAssistantAudio(data=data[i:i+3200], data2=b"raw"))
        await asyncio.sleep(0)
        await asyncio.sleep(0)

    async def wake(self, idle=15):
        self.arm(idle)
        self.answer.set_result(FIX["verdict"])
        await self.replay(REQUEST)
        await self.audio(WINDOW)
        self.assertIs(self.io.callbacks, self.session)
        self.key = self.session.identity.interaction_id

    async def final(self, text="invent a fable", n=0):
        await self.io.callbacks.final(self.g, Final(self.key, n, text), self.turn)

    async def play(self):
        response = self.session.active
        self.cancel = Cancel(self.key, response.response_id)
        self.frame = Speaker(self.key, 0, 0, 16000, PCM, response.response_id)
        write = asyncio.create_task(self.io.callbacks.speaker(self.g, self.frame), eager_start=True)
        if write.done():
            await write
        command = self.peer.commands.get_nowait()
        self.assertTrue(command.announcement and command.key == 4)
        token = command.media_url.rsplit("/", 1)[1]
        socket = Mock()
        socket.get_extra_info.return_value = (self.peer.connected_address, 1234)
        app = web.Application()
        app[KEY_HASS] = self.hass
        request = make_mocked_request("GET", "/" + token, transport=socket, app=app)
        view = DeviceProxy(None, FFmpegProxyData())
        self.reader = asyncio.create_task(view.get(request, self.binding.device, token))
        await write
        self.assertTrue(request._payload_writer.write.called)
        self.io.begin_reply()

    def acknowledge(self):
        self.peer.replay(MediaPlayerStateResponse(key=4, state=MediaPlayerState.IDLE, volume=.5))

    async def closed(self):
        self.assertFalse(self.route.active)
        await self.route.cleanup
        self.assertFalse(self.route.failed)
        self.assertTrue(self.session.transport.closed)
        self.assertFalse(self.data.disconnect_callbacks or self.io.peers or self.sink.session)

    async def stop(self):
        await self.replay(VoiceAssistantRequest(start=False))
        await self.closed()

    async def ordinary(self):
        # Keep HA's real handle_pipeline_start up to the Assist pipeline boundary.
        self.entry.async_create_background_task.side_effect = (
            lambda hass, coro, name: asyncio.create_task(coro))
        with patch.object(self.sat, "async_accept_pipeline_from_satellite",
                          new_callable=AsyncMock) as pipeline, patch.object(
                              self.sat, "handle_pipeline_finished"):
            await self.replay(REQUEST)
            await self.sat._pipeline_task
            await asyncio.sleep(0)
            pipeline.assert_awaited_once()
            args = pipeline.await_args.kwargs
            self.assertEqual((args["start_stage"].value, args["wake_word_phrase"],
                              args["wake_word_audio_ms"]), ("stt", "Hey Google", 1500))
            for event in (None, FIX["verdict"]):
                self.answer = asyncio.Future()
                self.answer.set_result(event)
                host = Mock(hass=self.hass, satellite_id=self.binding.satellite,
                            start_stage=args["start_stage"], end_stage=PipelineStage.STT)
                host.audio_settings.needs_processor = False
                host.audio_settings.is_vad_enabled = False
                processor = _DefaultPipelineProcessor(host)
                processor.speech_to_text = AsyncMock(return_value="test")
                await processor.async_execute(NS(
                    wake_word_phrase=args["wake_word_phrase"],
                    wake_word_audio_ms=args["wake_word_audio_ms"],
                    stt_stream=args["audio_stream"], stt_metadata=object(), intent_input=None))
                self.assertEqual(processor.speech_to_text.await_count, int(event is not None))


class AssembledR5(Assembly):
    async def test_assembled_verified_start_and_first_sample(self):
        self.arm()
        for component in (self.session, self.session.admission, self.session.routing,
                          self.session.transport, HouseRooms, Final, Speaker):
            cls = component if isinstance(component, type) else type(component)
            self.assertTrue(Path(inspect.getfile(cls)).resolve().is_relative_to(SITE))
        self.assertEqual((version("homeassistant"), version("aioesphomeapi"),
                          API.major, API.minor, DEVICE.esphome_version, DEVICE.project_version),
                         ("2026.12.0", "46.33.0", 1, 19, "2026.11.2", "26.11.0-2"))
        project = Path("pkgs/voice-pe-firmware/voice-pe.yaml").read_text()
        self.assertIn(f'    name: {DEVICE.project_name}\n    version: "{DEVICE.project_version}"', project)
        rev = json.loads(Path("flake.lock").read_text())["nodes"]["mentat"]["locked"]["rev"]
        self.assertEqual(rev, "d3d0007975ae1f7757445685366f4e548dd67d7c")
        self.assertEqual((PACKAGE / "mentat-rev").read_text().strip(), rev)
        print("installed", PACKAGE, "HA", version("homeassistant"), "aioesphomeapi",
              version("aioesphomeapi"), f"device API {API.major}.{API.minor}",
              "ESPHome", DEVICE.esphome_version, "Voice PE", DEVICE.project_version, "Mentat", rev)
        await self.replay(REQUEST)
        await self.audio(WINDOW)
        await self.audio(PCM)
        self.assertFalse(self.effects or self.frames)
        self.assertIsInstance(self.session.rooms, HouseRooms)
        self.assertTrue(self.socket.send_bytes.await_args.args[0] == WINDOW)
        self.answer.set_result(FIX["verdict"])
        await asyncio.sleep(0)
        await asyncio.sleep(0)
        await self.audio(bytes(64))
        first = struct.unpack_from("<h", self.frames[0].pcm_s16le)[0]
        self.assertEqual(first, 17600)
        self.assertTrue(b"".join(f.pcm_s16le for f in self.frames) == WINDOW[35200:] + PCM + bytes(64))
        offset = 0
        for i, f in enumerate(self.frames):
            self.assertEqual((f.sequence, f.sample_offset), (i, offset))
            offset += len(f.pcm_s16le)//2
        self.assertEqual(self.effects["mic_samples"], offset)
        self.key = self.session.identity.interaction_id
        self.io.decide.assert_not_awaited()
        text = "Set a timer for five minutes."
        await self.final(text)
        self.io.decide.assert_awaited_once()
        final, decision, _ = self.io.decide.await_args.args
        self.assertEqual(final, Final(self.key, 0, text))
        self.assertIs(decision.status, Local.UNHANDLED)
        self.assertEqual(self.effects["dispatch"], 1)
        self.assertIsNone(self.turn.context.user_id)
        await self.stop()
        self.arm()
        self.route.button(Owner.IDLE, intentional=True)
        await self.replay(VoiceAssistantRequest(start=True))
        await self.audio(PCM)
        self.assertTrue(self.frames[-1].pcm_s16le == PCM and self.frames[-1].sample_offset == 0)
        self.support.async_start_run.assert_awaited_once()
        self.assertEqual([self.effects[k] for k in ("issue", "join", "connect")], [2]*3)
        await self.stop()
        print("synthetic first sample", first, "once-only samples", offset, "button offset 0 rooms 2")

    async def delayed_join(self):
        self.arm()
        entered, release = asyncio.Event(), asyncio.Event()
        accept = self.route.accept

        async def delayed(command, deadline):
            entered.set()
            await release.wait()
            await accept(command, deadline)

        self.route.accept = delayed
        self.answer.set_result(FIX["verdict"])
        await self.replay(REQUEST)
        await self.audio(WINDOW)
        self.assertTrue(entered.is_set())
        return release

    async def test_assembled_small_packets_during_join(self):
        release = await self.delayed_join()
        # LiveKit batches subscriber updates for three seconds. Simulate
        # 3.216 seconds of 16 ms packets plus the first live callback.
        packets = [bytes([i])*512 for i in range(201)]
        for packet in packets:
            await self.route.audio(packet, b"raw")
        self.assertTrue(self.route.claimed)
        self.assertFalse(self.frames)
        release.set()
        await asyncio.sleep(0)
        await self.audio(PCM)
        expected = WINDOW[35200:] + b"".join(packets) + PCM
        self.assertTrue(b"".join(f.pcm_s16le for f in self.frames) == expected)
        await self.stop()

    async def test_assembled_join_discard(self):
        for reason in ("disconnect", "overflow"):
            release = await self.delayed_join()
            await self.route.audio(bytes(512))
            if reason == "disconnect":
                self.route.disconnect()
            else:
                for _ in range(51):
                    await self.route.audio(bytes(4096))
            release.set()
            await self.closed()
            self.assertFalse(self.frames or self.effects["join"])

    async def test_assembled_mentat_loss_is_silent(self):
        os.environ["MENTAT_WAKE_KEY_FILE"] = "/synthetic"
        self.enterContext(patch.object(type(self.hass), "async_add_executor_job",
                                       new=AsyncMock(return_value="a" * 64)))
        session = self.enterContext(patch.object(support_client, "async_get_clientsession")).return_value
        response = session.post.return_value.__aenter__.return_value
        response.status = 200
        decision = asyncio.Future()

        async def arbitrate():
            return await decision

        response.json = AsyncMock(side_effect=arbitrate)
        self.arm()
        await self.replay(REQUEST)
        await self.audio(WINDOW)
        session.post.assert_not_called()
        task = self.route.task
        self.answer.set_result(FIX["verdict"])
        await self.audio(PCM)
        session.post.assert_called_once()
        claim = session.post.call_args.kwargs["json"]
        self.assertEqual(claim["satellite"], self.binding.satellite)
        response.json.assert_awaited_once()
        self.cli.send_voice_assistant_event.assert_not_called()
        self.assertFalse(self.effects or self.frames)

        decision.set_result({"id": claim["id"], "won": False})
        await asyncio.sleep(0)
        self.assertTrue(task.done())
        await task
        await self.closed()
        self.cli.send_voice_assistant_event.assert_called_once_with(Event.VOICE_ASSISTANT_RUN_END, {})
        self.assertFalse(self.frames or self.io.led)
        for effect in ("issue", "join", "connect", "mic_samples", "dispatch"):
            self.assertEqual(self.effects[effect], 0)

    async def test_assembled_rejections_leave_room_closed(self):
        for cause, event in (
            ("rejected", {"type": "wake-word-rejected", "wake_word_output": {}}),
            ("absent", None),
            ("legacy", {"type": "wake-word-end", "wake_word_output": {"wake_word_audio_ms": 1}}),
            ("forged", {"type": "wake-word-end", "wake_word_output": {
                "wake_word_audio_ms": 1, "hey_google_verified": "true"}}),
            ("boundary", {"type": "wake-word-end", "wake_word_output": {
                "wake_word_audio_ms": 1801, "hey_google_verified": True}}),
            ("late", FIX["verdict"]), ("stale", FIX["verdict"]),
        ):
            self.arm()
            await self.replay(REQUEST)
            await self.audio(WINDOW)
            task = self.route.task
            self.assertFalse(task.done())
            if cause == "late":
                self.clock.advance(self.session.limits.startup)
            if cause == "stale":
                self.hass.data[ha.voice_support.DATA_CLIENT] = Mock(url=self.support.url)
            self.answer.set_result(event)
            await asyncio.sleep(0)
            await asyncio.sleep(0)
            self.assertTrue(task.done())
            await task
            await self.closed()
            self.hass.data[ha.voice_support.DATA_CLIENT] = self.support
        self.arm()
        self.route.button(Owner.ALARM, intentional=True)
        await self.closed()
        self.arm()
        await self.replay(VoiceAssistantRequest(start=True))
        await self.closed()
        counts = {k: self.effects[k] for k in ("issue", "connect", "join", "mic_samples", "dispatch")}
        self.assertFalse(any(counts.values()))
        self.assertEqual(self.effects["handback"], 9)
        print("synthetic rejected room grants and provider counts", counts)

    async def test_assembled_duplex_stop_and_recovery(self):
        await self.wake()
        await self.final()
        early = Cancel(self.key, self.session.active.response_id)
        progress = await self.io.callbacks.cancel(self.g, early)
        self.assertEqual(progress.played_samples, 0)
        self.assertTrue(self.peer.commands.empty())
        await self.final(n=1)
        frame = Speaker(self.key, 0, 0, 16000, PCM, self.session.active.response_id)
        pending = asyncio.create_task(self.session.speaker(self.g, frame), eager_start=True)
        self.assertTrue(self.peer.commands.get_nowait().announcement)
        self.assertFalse(pending.done())
        await self.stop()
        with self.assertRaises((Disabled, asyncio.CancelledError)):
            await pending
        self.assertIsNone(self.sink.token)
        self.assertEqual(self.session.transport.bounds, (0, 0))
        for cause in ("mute", "disconnect", "lost"):
            await self.wake()
            await self.final()
            await self.play()
            await self.audio(PCM)
            self.assertTrue(self.frames[-1].pcm_s16le == bytes(640))
            near = struct.pack("<320h", *([100]*80 + [0]*240))
            mixed = struct.pack("<320h", *(x//2+y for x, y in zip(
                struct.unpack("<320h", PCM), struct.unpack("<320h", near))))
            await self.audio(mixed)
            self.assertTrue(self.frames[-1].pcm_s16le == near)
            self.assertFalse(self.reader.done())
            before = self.effects["mic_samples"]
            if cause == "mute":
                self.acknowledge()
                self.hass.states.async_set(self.mute.entity_id, "on")
            elif cause == "disconnect":
                for callback in tuple(self.data.disconnect_callbacks):
                    callback()
            else:
                # Drive the outstanding device idle wait to its cleanup deadline.
                stopping = asyncio.create_task(self.session.cancel(self.g, self.cancel))
                await asyncio.wait([self.reader])
                timer = self.scheduled.call_args.args[1]
                self.assertEqual(timer.__name__, "_on_timeout")
                self.clock.advance(self.session.limits.cleanup)
                timer()
                with self.assertRaises(TimeoutError):
                    await stopping
                self.assertIsNone(self.io.send.await_args_list[-2].args[0].played_samples)
                await self.stop()
            await self.closed()
            self.assertTrue(self.reader.cancelled())
            await self.audio(PCM)
            self.assertEqual(self.effects["mic_samples"], before)
            self.hass.states.async_set(self.mute.entity_id, "off")
            if cause == "disconnect":
                stale = self.route
                self.sat._async_unsubscribe_voice_assistant()
                self.sat._async_subscribe_voice_assistant()
                self.binding = replace(self.binding, owner=self.sat._unsubscribe_voice_assistant)
                self.assertIsNot(stale, self.routes[-1])
        await self.wake()
        await stale.stop(True)
        await self.audio(PCM)
        self.assertTrue(self.frames[-1].pcm_s16le == PCM)
        await self.stop()
        self.assertEqual([self.effects[k] for k in ("close", "Teardown", "handback")], [5]*3)
        print("synthetic cleanup deadline", self.session.limits.cleanup,
              "seconds, releases", self.effects["close"], "echo residual 0, overlap 80/320 samples")

    async def test_assembled_off_and_other_satellite(self):
        self.assertIsNone(voice_adapter.create_adapter(binding=self.binding))
        for enabled, address in ((False, "172.31.0.83"), (True, "172.31.0.84")):
            self.sat._async_unsubscribe_voice_assistant()
            self.assertFalse(self.peer.handlers)
            self.cli.connected_address = address
            await self.subscribe(enabled)
            self.assertEqual(len(self.routes), 1)
            self.assertEqual(sum(VoiceAssistantRequest in kinds for _, kinds in self.peer.handlers), 1)
            await self.ordinary()
        self.assertFalse(self.effects)
