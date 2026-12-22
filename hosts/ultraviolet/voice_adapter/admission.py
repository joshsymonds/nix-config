"""One explicitly armed interaction on HA's negotiated ESPHome subscription."""

import asyncio
from collections.abc import Awaitable, Callable
import json
import logging
from pathlib import Path
from uuid import uuid4
from weakref import WeakValueDictionary, ref

from aioesphomeapi import build_device_unique_id
from aioesphomeapi.model import (
    APIVersion, SwitchInfo, SwitchState, VoiceAssistantEventType as Event,
    VoiceAssistantFeature as Feature,
)
from homeassistant.components import voice_support
from homeassistant.components.esphome.assist_satellite import EsphomeAssistSatellite
from homeassistant.components.assist_pipeline.default_pipeline import _DefaultPipelineProcessor
from homeassistant.components.assist_satellite import DATA_COMPONENT
from homeassistant.components.voice_support.client import AudioRunRequest, WakeWordAccepted
from homeassistant.config_entries import ConfigEntryState
from homeassistant.const import __version__
from homeassistant.core import callback
from homeassistant.helpers import device_registry as dr, entity_registry as er
from homeassistant.helpers.event import async_track_state_change_event

from voice.house_rooms import ApprovedStart
from .ports import Binding, Clock, Command, Disabled, Limits, Owner, PhysicalApproval, Verifier

# Explicit opt-in only. The broker and root preflight independently pin
# satellite entity, device ID and area ID before a speaker can be armed.
SPEAKERS = {
    row["ip"]: row["interruptibleArea"]
    for row in json.loads(Path(__file__).with_name("speakers.json").read_bytes()).values()
    if "interruptibleArea" in row
}
_FEATURES = Feature.API_AUDIO | Feature.WAKE_WORD_AUDIO | Feature.VOICE_ASSISTANT | Feature.ANNOUNCE
# 1500 ms detection window plus 300 ms for the local confirmation pass.
_DETECTION = 48000
_WINDOW = 57600
# Identity, not equality. Independent runs can legitimately agree on a timestamp.
_seen = WeakValueDictionary()
_LOG = logging.getLogger(__name__)


def _require(condition):
    if not condition:
        raise Disabled


def route_key(address):
    return f"voice_adapter.route.{address}"


def _check(b, idle):
    """Read live HA state on its event loop. Never resolve a replacement client."""
    hass = b.hass
    sat = hass.data[DATA_COMPONENT].get_entity(b.satellite)
    entry = sat.config_entry
    data = entry.runtime_data
    info = data.device_info
    address = b.client.connected_address
    route = hass.data.get(route_key(address))
    _require(address in SPEAKERS and route is not None and route.sat is sat
             and route.owner is b.owner and route._owned())
    peers = hass.config_entries.async_entries("esphome")
    matches = [e for e in peers if e.data.get("host") == address or e.unique_id == b.mac
               or (hasattr(e, "runtime_data") and e.runtime_data.client.connected_address == address)]
    _require(len(matches) == 1 and matches[0] is entry and entry.entry_id == b.entry_id
             and entry.state is ConfigEntryState.LOADED and data is sat._entry_data
             and data.available and not data.stale_state and sat._is_running
             and sat.hass is hass and sat.entity_id == b.satellite
             and sat.cli is data.client is b.client and b.client.is_connected
             and b.client.connected_address == entry.data["host"] == address
             and entry.data["port"] == 6053 and b.client.noise_psk
             and b.client.noise_psk == entry.data["noise_psk"]
             and callable(b.owner) and sat._unsubscribe_voice_assistant is b.owner
             and sat._wake_word_audio_subscribed and sat._device_can_send_wake_word_audio
             and b.api == data.api_version == b.client.api_version == APIVersion(1, 19)
             and b.info == info and info.esphome_version == "2026.11.2"
             and info.project_name == "joshsymonds.voice-pe" and info.project_version == "26.11.0-3"
             and info.voice_assistant_feature_flags & _FEATURES == _FEATURES)
    device, = dr.async_entries_for_config_entry(dr.async_get(hass), b.entry_id)
    registry = er.async_get(hass)
    entity, = (e for e in er.async_entries_for_device(registry, device.id, include_disabled_entities=True)
               if e.domain == "assist_satellite")
    _require(device.id == data.main_device_entry_id == b.device and b.area
             and device.area_id == b.area and entity.area_id in (None, b.area)
             and entity.entity_id == b.satellite and entity.config_entry_id == b.entry_id
             and not entity.disabled and entity.device_id == b.device
             and dr.format_mac(info.mac_address) == entry.unique_id == b.mac
             and (dr.CONNECTION_NETWORK_MAC, b.mac) in device.connections)
    key, = (k for k, switch in data.info[SwitchInfo].items() if switch.name == "Mute")
    mute = data.state[SwitchState][key]
    _require(key[0] == 0 and not mute.missing_state and mute.state is False)
    support = hass.data[voice_support.DATA_CLIENT]
    _require(__version__ == "2026.12.0" and str(support.url) == "http://127.0.0.1:10900"
             and voice_support.async_verifies_wake_word(hass, "Hey Google")
             and "hey_google" in sat._satellite_config.active_wake_words
             and "hey_google_verified" in _DefaultPipelineProcessor._async_execute.__code__.co_names
             and "hey_google_verified" in WakeWordAccepted.__annotations__)
    if idle:
        _require(hass.states.is_state(b.satellite, "idle") and not data.assist_pipeline_state
                 and (sat._pipeline_task is None or sat._pipeline_task.done())
                 and sat._tts_streaming_task is None and sat._audio_queue.empty())
    return sat, support, data.info[SwitchInfo][key]


class LocalVerifier:
    async def verify(self, binding, processed, deadline):
        _require(len(processed) == _WINDOW)

        async def audio():
            yield processed

        request = AudioRunRequest(satellite_id=binding.satellite, wake_word_phrase="Hey Google",
                                  wake_word_audio_ms=_DETECTION // 32)
        run = await voice_support.async_start_run(binding.hass, request, audio())
        _require(run is not None)
        try:
            result = await run.async_wake_word()
            _require(not run.wake_word_timed_out)
            return result
        finally:
            await run.async_close()


class Admission:
    def __init__(self, binding: Binding, verifier: Verifier, clock: Clock, limits: Limits):
        self.binding, self.verifier, self.clock, self.limits = binding, verifier, clock, limits
        self._buffer = bytearray()
        self._reserved = self._command = None
        self._used = self._invalid = self._approved = False
        self._receipt = None
        self._support = binding.hass.data.get(voice_support.DATA_CLIENT)
        self._connection = binding.client._connection

    def current(self, generation: int) -> bool:
        if self._invalid or generation != self.binding.generation:
            return False
        try:
            _, support, _ = _check(self.binding, not self._approved)
            _require(support is self._support and self._connection is not None
                     and self.binding.client._connection is self._connection)
            return True
        except (AttributeError, LookupError, TypeError, ValueError, Disabled):
            self.invalidate(generation)
            return False

    def invalidate(self, generation: int) -> None:
        if generation == self.binding.generation:
            self._invalid = True
            self._buffer.clear()
            self._receipt = None

    def consume(self, command: Command) -> None:
        """Only the exact verified result can authorize remote issuance."""
        approved, self._command = self._command, None
        _require(approved is not None and approved[0]() is command
                 and self.clock() < approved[1] and self.current(command.generation))

    def button(self, generation: int, owner: Owner, *, intentional: bool) -> PhysicalApproval:
        """Trusted physical handler only. No ESPHome phrase implies this event."""
        self._receipt = None
        _require(intentional is True and owner is Owner.IDLE and not self._used
                 and self.current(generation))
        self._receipt = PhysicalApproval(generation, uuid4(), self.clock() + self.limits.startup)
        return self._receipt

    def data(self, generation: int, processed: bytes) -> None:
        _require(self.current(generation) and (self._used or self._reserved is not None) and not self._approved)
        if (type(processed) is not bytes or not processed or len(processed) % 2
                or len(processed) > self.limits.frame_bytes
                or (self._reserved or 0) + len(self._buffer) + len(processed) > self.limits.pre_roll_bytes):
            self.invalidate(generation)
            raise Disabled
        self._buffer.extend(processed)

    async def start(self, generation: int, phrase: str | None, pre_roll: bytes,
                    physical: PhysicalApproval | None, deadline: float) -> Command:
        _require(self.current(generation) and not self._used)
        deadline = min(deadline, self.clock() + self.limits.startup)
        self._used = True
        receipt, self._receipt = self._receipt, None
        try:
            _require(type(pre_roll) is bytes and len(pre_roll) <= self.limits.pre_roll_bytes
                     and not len(pre_roll) % 2 and self.clock() < deadline)
            if physical is not None:
                _require(physical is receipt and phrase in (None, "") and not pre_roll)
                deadline = min(deadline, receipt.expires)
                kind, offset = ApprovedStart.PHYSICAL, 0
            else:
                _require(phrase == "Hey Google" and len(pre_roll) == _WINDOW)
                kind = ApprovedStart.WAKE
                self._buffer[:0] = pre_roll
                self._reserved = None
            _require(self.clock() < deadline)
            async with asyncio.timeout(deadline - self.clock()):
                if kind is ApprovedStart.WAKE:
                    result = await self.verifier.verify(self.binding, pre_roll, deadline)
                    _require(type(result) is WakeWordAccepted and result.hey_google_verified is True
                             and id(result) not in _seen)
                    _seen[id(result)] = result
                    ms = result.wake_word_audio_ms
                    _require(type(ms) is int and 0 < ms * 32 <= len(pre_roll))
                    offset = ms * 16
                _require(self.current(generation) and self.clock() < deadline)
                # A non-owner can have an unsubscribe handle but gets an empty config.
                config = await self.binding.client.get_voice_assistant_configuration(
                    timeout=min(1, deadline - self.clock()))
                _require("hey_google" in config.active_wake_words and any(
                    w.id == "hey_google" and w.wake_word == "Hey Google"
                    for w in config.available_wake_words))
                _require(self.current(generation) and self.clock() < deadline)
                self._approved = True
                command = Command(generation, kind, offset, bytes(self._buffer[offset * 2:]))
                self._command = ref(command), deadline
                return command
        except Exception as exc:
            raise Disabled from exc
        finally:
            self._buffer.clear()
            if not self._approved:
                self.invalidate(generation)


class Lifecycle:
    """Callbacks installed only by an explicitly authorized HA owner."""

    def __init__(self, admission: Admission, handback: Callable[[int, float], Awaitable[None]]):
        self.admission, self.handback = admission, handback
        self.closed = False
        self.closing = False
        self.detach = None

    async def stop(self, generation: int, deadline: float) -> None:
        a = self.admission
        if self.closed or generation != a.binding.generation:
            return
        self.closed = True
        a.invalidate(generation)
        if self.detach:
            self.detach()
            self.detach = None
        remaining = min(a.limits.cleanup, max(0, deadline - a.clock()))
        self.closing = True
        try:
            async with asyncio.timeout(remaining):
                await self.handback(generation, a.clock() + remaining)
        finally:
            self.closing = False

    mute = disconnect = stop

    async def rebind(self, generation: int, binding: Binding, deadline: float) -> None:
        a = self.admission
        _require(not self.closing and generation == a.binding.generation and binding.generation > generation)
        await self.stop(generation, deadline)
        self.admission = Admission(binding, a.verifier, a.clock, a.limits)
        self.closed = False


def install(sat: EsphomeAssistSatellite, ready: Callable[["Subscription"], None], *, enabled=False):
    """Opt one entity into binding at HA's next subscription, including renegotiation."""
    address = sat.cli.connected_address
    if enabled is not True or address not in SPEAKERS:
        return
    _require("_async_subscribe_voice_assistant" not in vars(sat))
    subscribe = sat._async_subscribe_voice_assistant

    @callback
    def bind():
        _require(sat._unsubscribe_voice_assistant is None)
        if (sat.cli.connected_address != address or not sat._device_can_send_wake_word_audio
                or not sat._wake_word_audio_wanted):
            return subscribe()
        key = route_key(address)
        _require(key not in sat.hass.data)
        route = Subscription(sat, address)
        _subscribe(sat, route, subscribe)
        sat.hass.data[key] = route
        ready(route)

    sat._async_subscribe_voice_assistant = bind


def _subscribe(sat, route, subscribe):
    # Only HA subscribes. aioesphomeapi retains the bound methods it saw here.
    names = ("handle_pipeline_start", "handle_audio", "handle_pipeline_stop")
    _require(not any(name in vars(sat) for name in names))
    try:
        sat.handle_pipeline_start = route.start
        sat.handle_audio = route.audio
        sat.handle_pipeline_stop = route.stop
        subscribe()
        unsubscribe = sat._unsubscribe_voice_assistant

        def release():
            try:
                if route.active:
                    route._finish(route.lifecycle.disconnect)
            finally:
                if sat.hass.data.get(route.key) is route:
                    del sat.hass.data[route.key]
                unsubscribe()

        route.owner = sat._unsubscribe_voice_assistant = release
    finally:
        for name in names:
            delattr(sat, name)


class Subscription:
    """HA keeps the unsubscribe handle. Each arm consumes one generation."""

    def __init__(self, sat, address):
        self.sat = sat
        self.address, self.key = address, route_key(address)
        self.connection = sat.cli._connection
        self.cleanup = None
        self.failed = False
        self.active = self.claimed = False
        self.forward = True
        self.generation = None
        self.task = self.timer = self.physical = None
        self.prefix = bytearray()

    def arm(self, lifecycle, start, data):
        """Connect Session.start and Transport.data for the next request."""
        a = lifecycle.admission
        b = a.binding
        _require(not self.active and not self.failed and not lifecycle.closed and b.owner is self.owner
                 and self._owned() and (not self.cleanup or self.cleanup.done())
                 and a.limits.mic_frames > 0
                 and (self.generation is None or b.generation > self.generation)
                 and a.current(b.generation))
        sat, _, mute = _check(b, True)
        _require(sat is self.sat)
        mute_id = er.async_get(b.hass).async_get_entity_id(
            "switch", "esphome", build_device_unique_id(b.info.mac_address, mute))
        _require(mute_id and b.hass.states.is_state(mute_id, "off"))
        self.lifecycle, self.admission, self.generation = lifecycle, a, b.generation
        self.accept, self.feed = start, data
        self.queue = asyncio.Queue(a.limits.mic_frames)

        @callback
        def mute(event):
            state = event.data["new_state"]
            if self.admission is a and (state is None or state.state != "off"):
                self._finish(lifecycle.mute)

        def disconnect():
            if self.admission is a:
                self._finish(lifecycle.disconnect)

        self.remove_mute = async_track_state_change_event(b.hass, [mute_id], mute)
        self.disconnect = disconnect
        sat._entry_data.disconnect_callbacks.add(disconnect)
        lifecycle.detach = self._detach
        self.active = True
        self.forward = False

    def button(self, owner, *, intentional):
        _require(self.active)
        if self.claimed or owner is not Owner.IDLE or intentional is not True:
            self._finish(self.lifecycle.stop)
            return
        self.physical = self.admission.button(self.generation, owner, intentional=intentional)

    def _owned(self):
        return (self.sat._unsubscribe_voice_assistant is self.owner
                and self.sat.cli._connection is self.connection
                and self.sat.cli.connected_address == self.address
                and self.sat.hass.data.get(self.key) is self)

    def _finish(self, close):
        if not self.active:
            return
        a = self.admission
        g, deadline = self.generation, a.clock() + a.limits.cleanup

        async def cleanup():
            try:
                await close(g, deadline)
            except Exception:
                _LOG.error("Adapter handback failed")
                self.failed = True

        self.cleanup = asyncio.create_task(cleanup())
        self.lifecycle.detach = None
        self._detach()

    def _detach(self):
        self.active = False
        a, g = self.admission, self.generation
        a.invalidate(g)
        self.remove_mute()
        self.sat._entry_data.disconnect_callbacks.discard(self.disconnect)
        if self.timer:
            self.timer.cancel()
        if self.task and self.task is not asyncio.current_task():
            self.task.cancel()
        self.prefix.clear()
        self.queue = self.physical = self.task = self.timer = None
        claimed, self.claimed = self.claimed, False
        if claimed and self._owned() and a.binding.client.is_connected:
            try:
                a.binding.client.send_voice_assistant_event(Event.VOICE_ASSISTANT_RUN_END, {})
            except Exception:
                _LOG.error("Unable to end adapter run on satellite")
                self.failed = True

    async def start(self, conversation_id, flags, audio_settings, wake_word_phrase,
                    wake_word_audio=None):
        if not self._owned():
            return None
        if self.failed or (self.cleanup and not self.cleanup.done()):
            return None
        if not self.active:
            self.forward = True
            return await self.sat.handle_pipeline_start(
                conversation_id, flags, audio_settings, wake_word_phrase, wake_word_audio)
        a = self.admission
        physical = self.physical
        if (self.claimed or conversation_id or flags not in (0, 1)
                or not a.current(self.generation)
                or (physical is None and (
                    wake_word_phrase != "Hey Google" or not wake_word_audio
                    or wake_word_audio.wake_word_id != "hey_google"
                    or wake_word_audio.audio_bytes != _DETECTION))
                or (physical is not None and (wake_word_phrase or wake_word_audio
                                              or a.clock() >= physical.expires))):
            self._finish(self.lifecycle.stop)
            return None
        self.claimed = True
        self.deadline = a.clock() + a.limits.startup

        def expire():
            if self.admission is a and self.claimed:
                self._finish(self.lifecycle.stop)

        self.timer = self.sat.hass.loop.call_later(a.limits.startup, expire)
        if physical:
            a._reserved = 0
            self.task = asyncio.create_task(self._run(a, None, b"", physical))
        return 0

    async def audio(self, data, data2=None):
        if not self._owned():
            return
        if self.forward:
            return await self.sat.handle_audio(data, data2)
        if not self.claimed:
            return
        a = self.admission
        try:
            _require(a.current(self.generation) and type(data) is bytes
                     and 0 < len(data) <= a.limits.frame_bytes and not len(data) % 2)
            if not self.task:
                _require(len(self.prefix) + len(data) <= a.limits.pre_roll_bytes)
                self.prefix.extend(data)
                if len(self.prefix) < _WINDOW:
                    return
                data = bytes(self.prefix[_WINDOW:])
                window = bytes(self.prefix[:_WINDOW])
                self.prefix.clear()
                a._reserved = _WINDOW
                self.task = asyncio.create_task(self._run(a, "Hey Google", window, None))
            if data:
                if not a._approved:
                    a.data(self.generation, data)
                elif self.timer is not None:
                    # While the room joins, budget by bytes. LiveKit may batch
                    # participant updates for 3 s, far longer than 50 small
                    # ESPHome packets. The verification window is already clear.
                    capacity = min(a.limits.pre_roll_bytes,
                                   a.limits.mic_frames * a.limits.frame_bytes)
                    _require(len(self.prefix) + len(data) <= capacity)
                    self.prefix.extend(data)
                else:
                    self.queue.put_nowait(data)
        except (Disabled, asyncio.QueueFull):
            self._finish(self.lifecycle.stop)

    async def _run(self, a, phrase, window, receipt):
        g = a.binding.generation
        try:
            command = await a.start(g, phrase, window, receipt, self.deadline)
            _require(a.current(g))
            if phrase:
                a.binding.client.send_voice_assistant_event(Event.VOICE_ASSISTANT_WAKE_WORD_END, {})
            a.binding.client.send_voice_assistant_event(Event.VOICE_ASSISTANT_STT_START, {})
            await self.accept(command, self.deadline)
            _require(a.current(g) and a.clock() < self.deadline)
            self.timer.cancel()
            self.timer = None
            # Queue the entire backlog before yielding to live audio callbacks.
            size = a.limits.frame_bytes
            for offset in range(0, len(self.prefix), size):
                self.queue.put_nowait(bytes(self.prefix[offset:offset + size]))
            self.prefix.clear()
            while True:
                chunk = await self.queue.get()
                _require(a.current(g))
                await self.feed(g, chunk, a.clock() + a.limits.media)
                _require(a.current(g))
        except Disabled:
            return
        except Exception:
            _LOG.error("Adapter interaction failed")
        finally:
            if self.admission is a:
                self._finish(self.lifecycle.stop)

    async def stop(self, abort):
        if not self._owned():
            return
        if self.forward:
            return await self.sat.handle_pipeline_stop(abort)
        self._finish(self.lifecycle.stop)
