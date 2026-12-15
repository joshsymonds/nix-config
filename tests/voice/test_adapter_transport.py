"""Synthetic only. No HA network, physical renderer or wall-clock waits."""

import asyncio
from dataclasses import replace
import struct
import subprocess
from types import SimpleNamespace as NS
import unittest
from unittest.mock import AsyncMock, Mock, patch
from uuid import UUID

from aioesphomeapi import APIClient
from aioesphomeapi.api_pb2 import (
    MediaPlayerCommandRequest, MediaPlayerStateResponse, SwitchStateResponse, VoiceAssistantAudio, VoiceAssistantResponse,
)
from aioesphomeapi.model import (
    MediaPlayerEntityState, MediaPlayerFormatPurpose, MediaPlayerInfo, MediaPlayerState,
    MediaPlayerSupportedFormat, SwitchInfo, SwitchState,
)
from aiohttp import web
from aiohttp.test_utils import make_mocked_request
from homeassistant.components.assist_satellite import DATA_COMPONENT
from homeassistant.components.esphome.ffmpeg_proxy import FFmpegProxyData
from homeassistant.components.ffmpeg import DEFAULT_BINARY
from homeassistant.components.http import KEY_HASS

from adapter_harness import API, AUDIO, DEVICE, Offline, REQUEST
from voice_adapter.ports import Binding, Cancel, Disabled, Limits, Owner, Progress, Speaker
from voice_adapter.transport import DeviceProxy, DeviceSink, Transport


GEN = 7
FIRST = Cancel(UUID(int=1), UUID(int=2))
NEXT = Cancel(UUID(int=1), UUID(int=3))
PCM = struct.pack("<320h", *(200 * (i % 31 - 15) for i in range(320)))
LIMITS = Limits(mic_frames=2, speaker_frames=2)


def frame(key=FIRST, index=0):
    return Speaker(key.interaction_id, index, index*320, 16000, PCM, key.response_id)


class Peer:
    is_connected = True
    connected_address = "192.0.2.1"

    def __init__(self):
        self.handlers = []
        self.sent = []
        self.commands = asyncio.Queue()

    def add_message_callback(self, callback, types):
        item = callback, types
        self.handlers.append(item)
        return lambda: self.handlers.remove(item)

    def send_message(self, message):
        self.sent.append(message)
        if isinstance(message, MediaPlayerCommandRequest):
            self.commands.put_nowait(message)

    def replay(self, message):
        for callback, types in tuple(self.handlers):
            if isinstance(message, types):
                callback(type(message).FromString(message.SerializeToString()))


class SyntheticClient(APIClient):
    """Use pinned message builders and handlers with an in-memory wire."""
    @property
    def _connection(self):
        return self.peer

    def _get_connection(self):
        return self.peer

    @property
    def connected_address(self):
        return self.peer.connected_address

    @property
    def is_connected(self):
        return self.peer.is_connected


class Audio(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.env = Offline()
        self.mic = []
        self.binding = Binding(None, "assist_satellite.test", "device", "area", "entry",
                               DEVICE.mac_address, None, None, API, DEVICE, GEN)

    async def receive(self, generation, data):
        self.mic.append((generation, data))

    def transport(self, sink=None, receive=None):
        return Transport(self.binding, sink or self.env.sink, self.env, self.env.clock,
                         LIMITS, receive or self.receive)

    def device(self):
        self.peer = Peer()
        client = SyntheticClient(self.peer.connected_address, 6053)
        client.peer = self.peer
        fmt = MediaPlayerSupportedFormat("flac", 48000, 1, MediaPlayerFormatPurpose.ANNOUNCEMENT, 2)
        data = NS(main_device_entry_id="device", client=client, available=True, stale_state=set(),
                  disconnect_callbacks=set(),
                  info={MediaPlayerInfo: {(0, 4): MediaPlayerInfo(supported_formats=[fmt])},
                        SwitchInfo: {(0, 5): SwitchInfo(name="Mute")}},
                  state={SwitchState: {(0, 5): SwitchState()},
                         MediaPlayerEntityState: {(0, 4): MediaPlayerEntityState(
                             state=MediaPlayerState.IDLE, volume=.5)}})
        sat = NS(_entry_data=data, config_entry=NS(entry_id="entry", runtime_data=data))
        hass = NS(data={DATA_COMPONENT: NS(get_entity=lambda entity: sat)},
                  config=NS(internal_url="http://192.0.2.2:8123"))

        async def start(conversation, flags, settings, phrase, wake):
            self.started = (flags, phrase, wake.audio_bytes)
            return 0

        async def stop(abort):
            await session.close(GEN, 2)

        async def audio(data, data2):
            await sink.audio(data, data2)

        owner = client.subscribe_voice_assistant(handle_start=start, handle_stop=stop,
                                                handle_audio=audio, wake_word_audio=True)
        sat._unsubscribe_voice_assistant = owner
        self.binding = replace(self.binding, hass=hass, client=client, owner=owner)
        sink = DeviceSink(self.binding, self.env.clock, LIMITS)
        session = self.transport(sink)
        sink.attach(session)
        return session, sink

    async def open_stream(self, session, sink):
        write = asyncio.create_task(session.speaker(GEN, frame(), 2), eager_start=True)
        if write.done():
            await write
        command = self.peer.commands.get_nowait()
        self.assertTrue(command.has_announcement and command.announcement and not command.has_command)
        self.assertEqual(command.key, 4)
        base = "http://192.0.2.2:8123/api/esphome/ffmpeg_proxy/device/"
        self.assertTrue(command.media_url.startswith(base))
        token = command.media_url.removeprefix(base)
        socket = Mock()
        socket.get_extra_info.return_value = (self.peer.connected_address, 1234)
        app = web.Application()
        app[KEY_HASS] = self.binding.hass
        request = make_mocked_request("GET", "/"+token, transport=socket,
                                      app=app)
        view = DeviceProxy(None, FFmpegProxyData())
        self.assertEqual((await view.get(request, "other", token)).status, 404)
        reader = asyncio.create_task(view.get(request, "device", token))
        await write
        with self.assertRaises(web.HTTPNotFound):
            await sink.serve(request, "device", token)
        return request, reader

    async def test_sample_clock_absorbs_write_cost_and_rebases_after_starvation(self):
        session, sink = self.device()
        clock = self.env.clock

        async def delayed_wakeup(seconds):
            clock.advance(seconds + .001)

        async def write(data):
            clock.advance(.003)

        request, reader = await self.open_stream(session, sink)
        request._payload_writer.write.side_effect = write
        with patch("voice_adapter.transport.asyncio.sleep", delayed_wakeup):
            for index in range(1, 51):
                await session.speaker(GEN, frame(index=index), clock()+2)
            elapsed = clock()
            # A delayed producer must not dump its backlog into the speaker.
            clock.advance(.5)
            await session.speaker(GEN, frame(index=51), clock()+2)
            resumed = clock()
            await session.speaker(GEN, frame(index=52), clock()+2)
            spacing = clock()-resumed
        sink.queue.put_nowait(None)
        await reader
        sink.detach()
        self.assertAlmostEqual(elapsed, 1.004, delta=.001)
        self.assertAlmostEqual(spacing, .020, delta=.002)

    async def test_pinned_device_duplex_and_echo(self):
        session, sink = self.device()
        duplicate = DeviceSink(self.binding, self.env.clock, LIMITS)
        with self.assertRaises(Disabled):
            duplicate.attach(self.transport(duplicate))
        self.peer.replay(REQUEST)
        request, reader = await self.open_stream(session, sink)
        self.assertEqual(self.started, (1, "Hey Google", 48000))
        self.assertIn(VoiceAssistantResponse(port=0), self.peer.sent)
        self.peer.replay(AUDIO)
        self.env.clock.advance(.02)
        await session.speaker(GEN, frame(index=1), 2)
        raw = b"".join(c.args[0] for c in request._payload_writer.write.call_args_list)
        decode = await asyncio.to_thread(
            subprocess.run, [DEFAULT_BINARY, "-v", "error", "-xerror", "-i", "pipe:0",
                             "-f", "s16le", "pipe:1"], input=raw, stdout=subprocess.PIPE, check=True)
        decoded = decode.stdout
        self.assertEqual(decoded, b"".join(PCM[i:i+2]*3 for i in range(0, 640, 2))*2)
        echo = struct.unpack("<960h", decoded[:1920])[::3]
        speech = [101+i if i < 96 else 0 for i in range(320)]
        for near in ([0]*320, speech):
            mixed = struct.pack("<320h", *(x//2+y for x, y in zip(echo, near)))
            self.peer.replay(VoiceAssistantAudio(data=mixed, data2=PCM))
        self.assertEqual(self.mic, [(GEN, AUDIO.data), (GEN, bytes(640)),
                                   (GEN, struct.pack("<320h", *speech))])
        self.assertFalse(reader.done())
        self.assertEqual(len(self.peer.sent), 3)
        stopping = asyncio.create_task(session.cancel(GEN, FIRST, 2), eager_start=True)
        await asyncio.wait([reader])
        self.assertFalse(stopping.done())
        self.peer.replay(MediaPlayerStateResponse(key=4, state=MediaPlayerState.IDLE, volume=.5))
        result = await stopping
        self.assertTrue(reader.cancelled())
        request.transport.abort.assert_called_once()
        self.assertIsNone(result.played_samples)
        self.assertEqual(session.bounds, (0, 640))
        self.peer.replay(VoiceAssistantAudio(end=True))
        self.assertTrue(session.closed)
        print("synthetic overlap 96/320 samples incl first, echo-only residual 0, "
              "640 byte frames mono 16kHz -> FLAC 48kHz, progress unknown [0,640] samples")

    async def test_response_flush_before_and_during_playback(self):
        session, sink = self.device()
        write = asyncio.create_task(session.speaker(GEN, frame(), 2), eager_start=True)
        if write.done():
            await write
        token = (self.peer.commands.get_nowait()).media_url.split("/")[-1]
        self.assertTrue(sink.matches("device", token))
        await session.cancel(GEN, FIRST, 2)
        with self.assertRaises(Disabled):
            await write
        self.assertFalse(sink.matches("device", token))
        self.assertEqual(session.bounds, (0, 0))
        await session.close(GEN, 2)

        session, sink = self.device()
        request, reader = await self.open_stream(session, sink)
        blocked = asyncio.Event()

        async def backpressure(chunk):
            blocked.set()
            await asyncio.Future()

        request._payload_writer.write = AsyncMock(side_effect=backpressure)
        self.env.clock.advance(.02)
        write = asyncio.create_task(session.speaker(GEN, frame(index=1), 2))
        await blocked.wait()
        self.peer.replay(AUDIO)
        self.assertEqual(self.mic, [(GEN, AUDIO.data)])
        stop = asyncio.create_task(session.cancel(GEN, FIRST, 2), eager_start=True)
        self.peer.replay(MediaPlayerStateResponse(key=4, state=MediaPlayerState.IDLE, volume=.5))
        await stop
        with self.assertRaises(Disabled):
            await write
        self.assertTrue(reader.cancelled())
        self.assertEqual(session.bounds, (0, 640))
        await session.close(GEN, 2)

        session = self.transport()
        await session.cancel(GEN, FIRST, 2)
        with self.assertRaises(Disabled):
            await session.speaker(GEN, frame(), 2)
        await session.speaker(GEN, frame(NEXT), 2)
        self.env.sink.release()
        await session.speaker(GEN, frame(NEXT, 1), 2)
        third = Cancel(FIRST.interaction_id, UUID(int=4))
        await session.speaker(GEN, frame(third), 2)
        progress = await session.cancel(GEN, NEXT, 2)
        self.assertEqual(progress.played_samples, 320)
        with self.assertRaises(Disabled):
            await session.speaker(GEN, frame(NEXT, 2), 2)
        self.env.sink.release()
        self.env.sink.release()
        self.assertEqual(self.env.effects["rendered"], 2)
        self.assertEqual(self.env.effects["flushes"], 1)
        self.assertEqual((await session.cancel(GEN, third, 2)).played_samples, 320)
        self.assertEqual(session.bounds, (320, 320))
        self.env.clock.advance(LIMITS.idle)
        self.assertIsNone(session.bounds)
        print("synthetic stop before fetch [0,0], confirmed contiguous progress [320,320] samples")

    async def test_lost_stop_ack_and_unknown_progress(self):
        requested = []

        async def missing(event, deadline):
            requested.append(deadline)
            self.env.clock.advance(deadline)
            return Progress(event.interaction_id, event.response_id, 320)

        session = self.transport()
        self.env.sink.flush = missing
        await session.speaker(GEN, frame(), 2)
        result = await session.cancel(GEN, FIRST, 100)
        self.assertIsNone(result.played_samples)
        self.assertEqual(requested, [LIMITS.cleanup])
        self.assertEqual(session.bounds, (0, 320))
        self.assertTrue(session.closed)
        self.env.sink.release()
        self.assertFalse(self.env.effects["rendered"])
        with self.assertRaises(Disabled):
            await session.data(GEN, PCM, 100)
        print("synthetic missing stop ack deadline 2s, progress unknown [0,320] samples, "
              "audible cutoff and live acoustics unchecked")

    async def test_mute_disconnect_overflow_and_stale_reconnect(self):
        for mute in (True, False):
            session, sink = self.device()
            write = asyncio.create_task(session.speaker(GEN, frame(), 2), eager_start=True)
            if write.done():
                await write
            self.peer.commands.get_nowait()
            if mute:
                self.peer.replay(SwitchStateResponse(key=5, state=True))
            else:
                sink.connection.is_connected = False
                for lost in tuple(sink.data.disconnect_callbacks):
                    lost()
            await sink.failure
            self.assertTrue(session.closed)
            self.assertIsNone(sink.token)
            self.assertFalse(sink.data.disconnect_callbacks)
            self.assertIsInstance((await asyncio.gather(write, return_exceptions=True))[0],
                                  (Disabled, asyncio.CancelledError))
        session, sink = self.device()
        self.peer.send_message = Mock(side_effect=ConnectionError)
        with self.assertRaises(ConnectionError):
            await session.speaker(GEN, frame(), 2)
        self.assertTrue(session.closed and sink.token is None and not sink.data.disconnect_callbacks)

        session, sink = self.device()
        self.binding.client.peer = Peer()
        await sink.audio(PCM)
        self.assertTrue(session.closed and not self.mic)
        session = self.transport()
        with self.assertRaises(Disabled):
            await session.speaker(GEN, frame(index=1), 2)
        self.assertTrue(session.closed)
        entered = asyncio.Event()

        async def blocked(generation, pcm):
            entered.set()
            await asyncio.Future()

        async def slow(generation, pcm):
            self.env.clock.advance(LIMITS.media)

        session = self.transport(receive=slow)
        with self.assertRaises(TimeoutError):
            await session.data(GEN, PCM, 100)
        self.assertTrue(session.closed)
        self.env = Offline()
        session = self.transport(receive=blocked)
        with self.assertRaises(Disabled):
            await session.data(GEN-1, PCM, 2)
        await session.close(GEN-1, 2)
        self.assertFalse(session.closed)
        jobs = [asyncio.create_task(session.data(GEN, PCM, 2)) for _ in range(2)]
        await entered.wait()
        self.assertEqual(len(session.inputs), LIMITS.mic_frames)
        with self.assertRaises(Disabled):
            await session.data(GEN, PCM, 2)
        await asyncio.gather(*jobs, return_exceptions=True)
        self.assertTrue(session.closed and not session.inputs)
        session, sink = self.device()
        jobs = [asyncio.create_task(session.speaker(GEN, frame(index=i), 2), eager_start=True)
                for i in range(2)]
        self.peer.commands.get_nowait()
        with self.assertRaises(Disabled):
            await session.speaker(GEN, frame(index=2), 2)
        await asyncio.gather(*jobs, return_exceptions=True)
        self.assertTrue(session.closed and not session.outputs and sink.token is None)
        print("synthetic buffer bounds 2 mic + 2 speaker frames including pending, "
              "4096 bytes/frame, media deadline 2s")

    async def test_alarm_and_announcement_keep_media_ownership(self):
        for owner in (Owner.ALARM, Owner.ANNOUNCEMENT, Owner.OTHER):
            self.env = Offline()
            session, sink = self.device()
            request, reader = await self.open_stream(session, sink)
            self.env.media = owner
            self.peer.replay(MediaPlayerStateResponse(
                key=4, state=MediaPlayerState.ANNOUNCING, volume=.5))
            await sink.failure
            self.assertTrue(reader.cancelled() and session.closed)
            request.transport.abort.assert_called_once()
            self.assertEqual(len(self.peer.sent), 2)  # subscription and one scoped URL
            self.assertFalse(self.env.effects["restore"])
            self.env.media = Owner.IDLE
            session = self.transport()
            await session.speaker(GEN, frame(), 2)
            self.env.media = owner
            with self.assertRaises(Disabled):
                await session.data(GEN, PCM, 2)
            self.env.sink.release()
            self.assertTrue(session.closed)
            self.assertEqual(self.env.effects["flushes"], 1)
            self.assertFalse(self.env.effects["restore"] or self.env.effects["rendered"])
            self.assertIs(self.env.media, owner)
            with self.assertRaises(Disabled):
                await self.transport().speaker(GEN, frame(), 2)
        self.env.media = Owner.IDLE
        session = self.transport()
        await session.speaker(GEN, frame(), 2)
        self.env.media = Owner.RESPONSE
        await session.cancel(GEN, FIRST, 2)
        await session.close(GEN, 2)
        self.assertEqual(self.env.effects["restore"], 1)
