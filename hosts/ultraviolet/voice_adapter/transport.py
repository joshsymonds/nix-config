"""One admitted interaction on HA's loop. Importing installs no callbacks."""

import asyncio
from collections import deque
from collections.abc import Awaitable, Callable
from contextlib import asynccontextmanager
import logging
import secrets
import struct

from aioesphomeapi.api_pb2 import MediaPlayerStateResponse, SwitchStateResponse
from aioesphomeapi.model import (
    MediaPlayerEntityState, MediaPlayerFormatPurpose, MediaPlayerInfo, MediaPlayerState,
    SwitchInfo, SwitchState,
)
from aiohttp import web
from homeassistant.components.assist_satellite import DATA_COMPONENT
from homeassistant.components.esphome.ffmpeg_proxy import FFmpegProxyView
from homeassistant.components.http import KEY_HASS
from homeassistant.util.hass_dict import HassKey

from .ports import Binding, Cancel, Clock, Disabled, Limits, Owner, Progress, Services, Sink, Speaker

_LOG = logging.getLogger(__name__)


class _RetiredWrite(Disabled):
    """Only a response-specific interrupt may reject a write without closing."""


def _require(ok):
    if not ok:
        raise Disabled


def _remaining(clock, deadline):
    left = deadline - clock()
    if not left > 0:
        raise TimeoutError
    return left


def _samples(pcm):
    return struct.unpack(f"<{len(pcm)//2}h", pcm)


def _reference(frame):
    samples = _samples(frame.pcm_s16le)
    return tuple(samples[i * frame.rate_hz // 16000]
                 for i in range(len(samples) * 16000 // frame.rate_hz))


def _subtract(pcm, history, now):
    """Conservative frame-aligned residual echo filter after device processing.

    Require a majority of matching nonquiet samples at a consistent gain.
    Subtract the reference even at the start of a double-talk frame.
    """
    mic = _samples(pcm)
    if len(mic) < 32:
        return pcm
    for expires, ref in reversed(history):
        if expires <= now or len(ref) != len(mic):
            continue
        ratios = [x/y for x, y in zip(mic, ref) if abs(y) >= 64]
        if len(ratios) < len(mic)//2:
            continue
        ratios.sort()
        gain = ratios[len(ratios)//2]
        if 0.03 <= gain <= 1.5 and sum(abs(r-gain) < .02 for r in ratios)*2 > len(ratios):
            return struct.pack(f"<{len(mic)}h", *(
                max(-32768, min(32767, x-round(gain*y))) for x, y in zip(mic, ref)))
    return pcm


class Transport:
    """The session validates response authority. Each new response starts at zero."""

    def __init__(self, binding: Binding, sink: Sink, services: Services, clock: Clock,
                 limits: Limits, microphone: Callable[[int, bytes], Awaitable[None]]):
        self.binding, self.sink, self.services = binding, sink, services
        self.clock, self.limits, self.microphone = clock, limits, microphone
        self.closed = False
        self.active = self.interaction = self.bounds = None
        self.retired = {}
        self.history = deque(maxlen=min(12, limits.speaker_frames))
        self.inputs, self.outputs = {}, {}
        self.read_lock, self.write_lock = asyncio.Lock(), asyncio.Lock()
        self.stopping = False
        self.owned = False
        self.sequence = self.samples = 0

    @property
    def bounds(self):
        """Latest stop interval in source samples, available for one idle window."""
        if self.clock() >= self._expires:
            self._bounds = None
        return self._bounds

    @bounds.setter
    def bounds(self, interval):
        self._expires = self.clock() + self.limits.idle
        self._bounds = interval

    def _check(self, generation):
        _require(not self.closed and generation == self.binding.generation)

    def _ready(self):
        _require(not self.closed and self.services.owner(self.binding) in (
            (Owner.IDLE, Owner.RESPONSE) if self.owned else (Owner.IDLE,)))
        if isinstance(self.sink, DeviceSink):
            _require(self.sink.session is self)
            self.sink.check()

    @asynccontextmanager
    async def _slot(self, pending, limit, lock, deadline, key=None):
        task = asyncio.current_task()
        try:
            _require(len(pending) < limit and task not in pending)
            pending[task] = key
            async with asyncio.timeout(_remaining(self.clock, deadline)):
                async with lock:
                    self._ready()
                    _remaining(self.clock, deadline)
                    yield
                    self._ready()
                    _remaining(self.clock, deadline)
        except (Exception, asyncio.CancelledError) as error:
            if (isinstance(error, asyncio.CancelledError) and key is not None
                    and error.args and error.args[0] is key and task.cancelling() == 1
                    and not self.closed and key in self.retired):
                task.uncancel()
                raise _RetiredWrite from None
            await self.close(self.binding.generation, self.clock()+self.limits.cleanup)
            raise
        finally:
            pending.pop(task, None)

    async def data(self, generation: int, processed: bytes, deadline: float) -> None:
        self._check(generation)
        deadline = min(deadline, self.clock()+self.limits.media)
        async with self._slot(self.inputs, self.limits.mic_frames, self.read_lock, deadline):
            _require(type(processed) is bytes and 0 < len(processed) <= self.limits.frame_bytes
                     and not len(processed) % 2)
            await self.microphone(generation, _subtract(processed, self.history, self.clock()))

    def _identity(self, event):
        if self.interaction is None:
            self.interaction = event.interaction_id
        _require(event.interaction_id == self.interaction)
        return Cancel(event.interaction_id, event.response_id)

    async def speaker(self, generation: int, frame: Speaker, deadline: float) -> None:
        self._check(generation)
        key = self._identity(frame)
        _require(key not in self.retired and not self.stopping)
        deadline = min(deadline, self.clock()+self.limits.media)
        async with self._slot(self.outputs, self.limits.speaker_frames,
                              self.write_lock, deadline, key):
            _require(key not in self.retired and not self.stopping)
            if self.active != key:
                if self.active:
                    await self.cancel(generation, self.active, deadline)
                    _remaining(self.clock, deadline)
                    self._ready()
                    _require(key not in self.retired)
                self.bounds = None
                self.active = key
                self.rate = frame.rate_hz
                self.samples = self.sequence = 0
            _require(len(frame.pcm_s16le) <= self.limits.frame_bytes
                     and self.rate in (16000, 24000, 48000)
                     and (frame.sequence, frame.sample_offset, frame.rate_hz)
                     == (self.sequence, self.samples, self.rate))
            self.owned = True
            self.sequence += 1
            self.samples += len(frame.pcm_s16le)//2
            await self.sink.write(frame, deadline)
            _require(self.active == key)
            self.history.append((self.clock()+.25, _reference(frame)))

    @staticmethod
    def _interrupt(pending, key=None):
        for task, target in tuple(pending.items()):
            if task is not asyncio.current_task() and (key is None or key == target):
                task.cancel(target if key is not None else None)

    async def _stop(self, event, deadline):
        self.stopping = True
        self.active = None
        self._interrupt(self.outputs, event)
        self.history.clear()
        unknown = Progress(event.interaction_id, event.response_id, None)
        self.retired[event] = unknown
        upper = self.samples
        self.bounds = (0, upper)
        try:
            if isinstance(self.sink, DeviceSink):
                upper = self.sink.revoke(event)
                self.bounds = (0, upper)
            async with asyncio.timeout(max(0, deadline-self.clock())):
                result = await self.sink.flush(event, deadline)
                _remaining(self.clock, deadline)
                _require(type(result) is Progress and self._identity(result) == event)
                count = result.played_samples
                _require(count is None or count <= upper)
                if self.owned and self.services.owner(self.binding) is Owner.RESPONSE:
                    if isinstance(self.sink, DeviceSink):
                        _require(self.sink.session is self)
                        self.sink.check()
                    await self.services.restore(self.binding, deadline)
                    _remaining(self.clock, deadline)
                if count is not None:
                    self.bounds = (count, count)
                if not self.closed:
                    self.retired[event] = result
                return result
        except Exception as error:
            _LOG.warning("Response shutdown unconfirmed (%s)", type(error).__name__)
            self._disable()
            return unknown
        except asyncio.CancelledError:
            self._disable()
            raise
        finally:
            self.owned = self.stopping = False

    async def finish(self, event, deadline):
        if self.active == event and isinstance(self.sink, DeviceSink):
            await self.sink.finish(event, deadline)

    async def cancel(self, generation: int, event: Cancel, deadline: float) -> Progress:
        self._check(generation)
        key = self._identity(event)
        if key in self.retired:
            return self.retired[key]
        if len(self.retired) >= 64:
            await self.close(generation, deadline)
            raise Disabled
        if key != self.active:
            self._interrupt(self.outputs, key)
            result = Progress(key.interaction_id, key.response_id, 0)
            self.retired[key] = result
            if self.active is None and not self.stopping:
                self.bounds = (0, 0)
            return result
        return await self._stop(key, min(deadline, self.clock()+self.limits.cleanup))

    def _disable(self):
        self.closed = True
        self._interrupt(self.inputs)
        self._interrupt(self.outputs)
        self.history.clear()
        self.retired.clear()
        if isinstance(self.sink, DeviceSink):
            self.sink.detach()

    async def close(self, generation: int, deadline: float) -> None:
        if self.closed or generation != self.binding.generation:
            return
        self.closed = True
        self._interrupt(self.inputs)
        self._interrupt(self.outputs)
        try:
            if self.active:
                await self._stop(self.active, min(deadline, self.clock()+self.limits.cleanup))
        finally:
            self._disable()


# Streaming FLAC, mono signed 16-bit, variable blocks. Verbatim subframes
# avoid an encoder's lookahead and allow revocation at each input boundary.
def _crc_table(width, polynomial):
    table = []
    for byte in range(256):
        value = byte << (width-8)
        for _ in range(8):
            value <<= 1
            if value & (1 << width):
                value ^= polynomial
        table.append(value)
    return table


_CRC8 = _crc_table(8, 0x107)
_CRC16 = _crc_table(16, 0x18005)


def _crc(data, width, table):
    value = 0
    shift = width - 8
    mask = (1 << width) - 1
    for byte in data:
        value = ((value << 8) & mask) ^ table[(value >> shift) ^ byte]
    return value.to_bytes(width//8, "big")


def _flac(frame):
    repeat = 48000 // frame.rate_hz
    count = len(frame.pcm_s16le)//2 * repeat
    offset = frame.sample_offset * repeat
    _require(16 <= count <= 65535 and offset < 1 << 31)
    # FLAC's sample number uses extended UTF-8 integer coding.
    tail = b""
    while offset >= (128 if not tail else 64 >> len(tail)):
        tail = bytes([128 | (offset & 63)]) + tail
        offset >>= 6
    number = bytes([(256-(128 >> len(tail)) if tail else 0) | offset]) + tail
    header = b"\xff\xf9\x7a\x08" + number + (count-1).to_bytes(2, "big")
    block = header + _crc(header, 8, _CRC8) + b"\x02"
    block += b"".join(sample.to_bytes(2, "big", signed=True)*repeat
                      for sample in _samples(frame.pcm_s16le))
    prefix = b""
    if frame.sequence == 0:
        info = (48000 << 44) | (15 << 36)
        prefix = (b"fLaC\x80\x00\x00\x22\x00\x10\xff\xff" + bytes(6)
                  + info.to_bytes(8, "big") + bytes(16))
    return prefix + block + _crc(block, 16, _CRC16)


_STREAMS = HassKey("voice_adapter.device_streams")


class DeviceProxy(FFmpegProxyView):
    """Opt-in view for the HA owner to register at proxy setup."""

    async def get(self, request, device_id, filename):
        sink = request.app[KEY_HASS].data.get(_STREAMS, {}).get(device_id)
        if sink and sink.matches(device_id, filename):
            return await sink.serve(request, device_id, filename)
        return await super().get(request, device_id, filename)


class DeviceSink:
    """Explicitly attach to an admitted HA owner, never subscribe a second client.

    The authorized proxy handler dispatches matching requests to serve().
    The existing voice subscription forwards post-admission audio to audio().
    """

    def __init__(self, binding: Binding, clock: Clock, limits: Limits):
        self.binding, self.clock, self.limits = binding, clock, limits
        self.session = self.response = self.token = self.socket = None
        self.reader = self.remove = self.watchdog = None
        self.sent = 0
        self.revoked = None
        self.failed = False
        self.idle = asyncio.Event()

    def attach(self, session: Transport):
        b = self.binding
        _require(self.remove is None and session.binding is b and session.sink is self
                 and not session.closed)
        self.sat = b.hass.data[DATA_COMPONENT].get_entity(b.satellite)
        self.data = self.sat._entry_data
        self.connection = b.client._connection
        self.player, = self.data.info[MediaPlayerInfo]
        self.mute, = (k for k, v in self.data.info[SwitchInfo].items() if v.name == "Mute")
        _require(self.player[0] == 0 and any(
            f.purpose == MediaPlayerFormatPurpose.ANNOUNCEMENT
            and (f.format, f.sample_rate, f.num_channels, f.sample_bytes) == ("flac", 48000, 1, 2)
            for f in self.data.info[MediaPlayerInfo][self.player].supported_formats))
        self.check()
        streams = b.hass.data.setdefault(_STREAMS, {})
        _require(b.device not in streams and session.services.owner(b) is Owner.IDLE)
        self.remove = self.connection.add_message_callback(
            self._state, (MediaPlayerStateResponse, SwitchStateResponse))
        self.data.disconnect_callbacks.add(self._lost)
        streams[b.device] = self
        self.session = session
        self._watch()

    def owns_playback(self, state):
        # ESPHome 2026.11.2 api_connection.cpp reports ANNOUNCING as PLAYING.
        # Neither state grants ownership. Only our scoped response can do so,
        # including while its GET is pending or its socket is being revoked.
        return bool(self.session and self.session.owned
                    and state in (MediaPlayerState.IDLE, MediaPlayerState.ANNOUNCING,
                                  MediaPlayerState.PLAYING)
                    and ((self.response and self.response == self.session.active)
                         or self.revoked))

    def check(self):
        b, data = self.binding, self.data
        mute = data.state[SwitchState][self.mute]
        player = data.state[MediaPlayerEntityState][self.player]
        _require(not self.failed and b.hass.data[DATA_COMPONENT].get_entity(b.satellite) is self.sat
                 and b.owner and self.sat._unsubscribe_voice_assistant is b.owner
                 and (self.session is None or b.hass.data[_STREAMS].get(b.device) is self)
                 and self.sat.config_entry.entry_id == b.entry_id
                 and self.sat.config_entry.runtime_data is data
                 and data.main_device_entry_id == b.device and data.available
                 and not data.stale_state and data.client is b.client and b.client.is_connected
                 and b.client._connection is self.connection
                 and not mute.missing_state and not mute.state and not player.muted
                 and player.volume > 0 and (player.state == MediaPlayerState.IDLE or
                     self.owns_playback(player.state)))

    def _watch(self):
        if self.watchdog:
            self.watchdog.cancel()
        self.watchdog = asyncio.get_running_loop().call_later(self.limits.idle, self._lost)

    def _state(self, message):
        if not self.session:
            return
        if self.binding.client._connection is not self.connection:
            self._lost()
            return
        if isinstance(message, SwitchStateResponse):
            if (message.device_id, message.key) == self.mute and (message.state or message.missing_state):
                self._lost()
        elif (message.device_id, message.key) == self.player:
            state = MediaPlayerEntityState.from_pb(message)
            if state.state == MediaPlayerState.IDLE:
                if self.sent:
                    self.idle.set()
            else:
                self.idle.clear()
            if (state.muted or state.volume <= 0
                    or (state.state != MediaPlayerState.IDLE and not self.owns_playback(state.state))
                    or self.session.services.owner(self.binding) not in (Owner.IDLE, Owner.RESPONSE)):
                self._lost()

    def _lost(self):
        self.failed = True
        self.idle.set()
        if self.session and not self.session.closed:
            session = self.session
            self.failure = asyncio.create_task(session.close(
                self.binding.generation, self.clock()+self.limits.cleanup), eager_start=True)

    def detach(self):
        if self.session:
            self.watchdog.cancel()
            self.data.disconnect_callbacks.discard(self._lost)
            streams = self.binding.hass.data[_STREAMS]
            if streams.get(self.binding.device) is self:
                del streams[self.binding.device]
            self.remove()
            self.session = None

    async def audio(self, data, data2=None):
        """aioesphomeapi callback. data2 is never forwarded."""
        if self.session and not self.session.closed:
            self._watch()
            try:
                await self.session.data(self.binding.generation, data, self.clock()+self.limits.media)
            except Exception as error:
                _LOG.warning("Microphone stopped (%s)", type(error).__name__)
                self._lost()

    async def write(self, frame, deadline):
        b = self.binding
        key = Cancel(frame.interaction_id, frame.response_id)
        _require(self.session and self.session.active == key and not self.revoked)
        self.session._ready()
        if not self.response:
            self.idle.clear()
            self.response = key
            self.sent = 0
            self.queue = asyncio.Queue(1)
            self.token = secrets.token_hex(32) + ".flac"
            path = FFmpegProxyView.url.format(device_id=b.device, filename=self.token)
            url = str(b.hass.config.internal_url).rstrip("/") + path
            b.client.media_player_command(self.player[1], media_url=url, announcement=True)
        _require(self.response == key)
        done = asyncio.get_running_loop().create_future()
        self.queue.put_nowait((frame, deadline, done))
        await done

    def matches(self, device_id, filename):
        return self.token is not None and filename == self.token and device_id == self.binding.device

    async def serve(self, request, device_id, filename):
        if not self.matches(device_id, filename):
            raise web.HTTPNotFound
        socket = request.transport
        peer = socket and socket.get_extra_info("peername")
        if not peer or peer[0] != self.binding.client.connected_address or request.method != "GET":
            raise web.HTTPForbidden
        self.token = None
        self.socket = socket
        self.reader = asyncio.current_task()
        key = self.response
        response = web.StreamResponse(headers={"Content-Type": "audio/flac"})
        response.force_close()
        try:
            self.session._ready()
            await response.prepare(request)
            ahead = self.clock()
            while self.response == key:
                item = await self.queue.get()
                if item is None:
                    await response.write_eof()
                    self.reader = self.socket = None
                    return response
                frame, deadline, done = item
                async with asyncio.timeout(_remaining(self.clock, deadline)):
                    # Encode during the previous frame. Count sample time,
                    # so write overhead and late wakeups do not accumulate.
                    data = _flac(frame)
                    duration = len(frame.pcm_s16le)/(2*frame.rate_hz)
                    delay = ahead - self.clock()
                    if delay > 0:
                        await asyncio.sleep(delay)
                    now = self.clock()
                    if now - ahead >= duration:
                        # A producer stall must not trigger a catch-up burst.
                        ahead = now
                    self.session._ready()
                    _require(self.response == key and not done.done())
                    _remaining(self.clock, deadline)
                    self.sent += len(frame.pcm_s16le)//2
                    await response.write(data)
                    ahead += duration
                    if self.response == key and not done.done():
                        done.set_result(None)
        finally:
            if self.response == key and self.reader is not None:
                self.reader = None
                self._lost()
        return response

    async def finish(self, key, deadline):
        _require(self.response == key)
        self.queue.put_nowait(None)
        async with asyncio.timeout(_remaining(self.clock, deadline)):
            await self.idle.wait()
        _require(not self.failed)

    def revoke(self, key):
        if key != self.response:
            return 0
        self.revoked = key
        self.response = self.token = self.queue = None
        if self.socket:
            self.socket.abort()
            self.socket = None
        if self.reader and self.reader is not asyncio.current_task():
            self.reader.cancel()
        return self.sent

    async def flush(self, cancel, deadline):
        if self.response == cancel:
            self.revoke(cancel)
        _require(self.revoked == cancel)
        reader, self.reader = self.reader, None
        if reader and reader is not asyncio.current_task():
            await asyncio.wait([reader])
        # An idle state acknowledges release only. Neither it nor TCP abort
        # proves how many samples already in the device buffer were heard.
        if self.sent and self.session.services.owner(self.binding) in (Owner.IDLE, Owner.RESPONSE):
            await self.idle.wait()
        _require(not self.failed)
        self.revoked = None
        return Progress(cancel.interaction_id, cancel.response_id, None)
