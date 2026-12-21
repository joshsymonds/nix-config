"""One-use leases on HA's existing ESPHome subscription."""
import asyncio
import socket
import stat
import struct
from uuid import uuid4

from aioesphomeapi.api_pb2 import EventResponse
from aioesphomeapi.model import EventInfo, MediaPlayerEntityState, MediaPlayerState
from homeassistant.components import assist_pipeline, voice_support
from homeassistant.core import Context
from homeassistant.helpers import area_registry, device_registry

from voice_adapter import create_adapter
from voice_adapter.admission import Admission, Lifecycle, LocalVerifier, SPEAKERS, route_key
from voice_adapter.ports import Binding, Disabled, Limits, Owner, Turn
from voice_adapter.routing import HomeAssistantServices
from voice_adapter.transport import DeviceSink
from voice_experiment import bridge, diagnostics
from voice_experiment.contract import (
    Activity, BROKER, DeviceHello, Health, WINDOW_SECONDS, decode, frame_size, negotiate,
)

LIMITS = Limits()


def require(ok):
    if not ok:
        raise Disabled


class Channel:
    """Private broker socket. Authentication precedes the first protocol byte."""

    def __init__(self, clock):
        self.clock = clock
        self.writer = None

    async def open(self):
        info = await asyncio.to_thread(BROKER.lstat)
        require(stat.S_ISSOCK(info.st_mode) and not info.st_mode & 0o007)
        peer = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            peer.setblocking(False)
            await asyncio.get_running_loop().sock_connect(peer, str(BROKER))
            credentials = peer.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12)
            _, uid, _ = struct.unpack("3i", credentials)
            require(uid == info.st_uid)
            self.reader, self.writer = await asyncio.open_unix_connection(sock=peer)
        except (Exception, asyncio.CancelledError):
            peer.close()
            raise

    def connected(self):
        return (not self.writer.is_closing() and not self.reader.at_eof()
                and self.reader.exception() is None)

    async def send(self, frame, deadline):
        require(self.clock() < deadline)
        async with asyncio.timeout(deadline - self.clock()):
            self.writer.write(frame.encode())
            await self.writer.drain()

    async def receive(self, generation, deadline):
        async with asyncio.timeout(deadline - self.clock()):
            prefix = await self.reader.readexactly(4)
            body = await self.reader.readexactly(frame_size(prefix))
            require(self.clock() < deadline)
            return decode(prefix + body, generation)

    async def close(self, deadline):
        if self.writer:
            self.writer.close()
            async with asyncio.timeout(max(0, deadline - self.clock())):
                await self.writer.wait_closed()


def selectors(sat):
    hass = sat.hass
    selected = []
    for index in (0, 1):
        entity = sat.get_pipeline_entity(index)
        require(entity)
        state = hass.states.get(entity)
        require(state)
        if state.state == assist_pipeline.OPTION_PREFERRED:
            pipeline = assist_pipeline.async_get_pipeline(hass)
        else:
            pipeline, = (p for p in assist_pipeline.async_get_pipelines(hass)
                         if p.name == state.state)
        require(pipeline.language.split("-")[0] == "en" and pipeline.stt_engine
                and pipeline.tts_engine and pipeline.conversation_engine
                and pipeline.prefer_local_intents is False)
        selected.append((entity, pipeline.id))
    require(selected[0][0] != selected[1][0])
    return selected


class Playback(DeviceSink):
    async def write(self, frame, deadline):
        self.session.services.lifecycle.show(Activity.REPLYING)
        await super().write(frame, deadline)

    async def flush(self, cancel, deadline):
        progress = await super().flush(cancel, deadline)
        run = self.session.services.lifecycle
        if run.live:
            run.show(Activity.LISTENING)
        return progress

    def _lost(self):
        run = self.session and self.session.services.lifecycle
        if run:
            run.stop()
        super()._lost()


class Controller:
    def __init__(self, hass, clock=None, channel=Channel, connect=None, *, address, persistent=False):
        self.address = address
        self.key = route_key(address)
        self.area_name = SPEAKERS[address]
        self.hass, self.clock = hass, clock or hass.loop.time
        self.channel, self.connect = channel, connect
        self.activity = Activity.OFF
        self.listeners = set()
        self.run = self.last = self.recovered = self.trial = None
        self.persistent = self.automatic = persistent
        self.retry = None
        self.inspecting = False
        route = hass.data.get(self.key)
        self.generation = (route.generation or 0) if route else 0

    def schedule(self, delay=1):
        if self.automatic and self.retry is None and not self.run:
            def resume():
                self.retry = None
                if self.automatic:
                    self.hass.async_create_task(self.resume())

            self.retry = self.hass.loop.call_later(delay, resume)

    async def resume(self):
        # Wait for the root preflight and the exact device before taking
        # ownership. A failed rehearsal never starts or replays a request.
        if not self.automatic or self.run:
            return
        try:
            await self.inspect()
            if not self.recovered or self.run:
                return
            self.show(self.activity)
            if self.connect is None:
                try:
                    probe = Interaction(self, self.generation)
                    binding = probe.resolve(self.generation)
                    await asyncio.to_thread(diagnostics.check_ready, binding, persistent=True)
                except Exception:
                    return
            if self.automatic:
                await self._arm()
        finally:
            self.schedule(5)

    @property
    def enabled(self):
        return self.run is not None and self.run.live

    def show(self, activity):
        self.activity = activity
        for listener in tuple(self.listeners):
            listener()

    async def inspect(self):
        # A silent local arm/detach is safe before the broker comes up.
        if self.run or self.inspecting:
            return
        if self.recovered and self.hass.data.get(self.key) is self.recovered:
            try:
                if self.recovered._owned() and not self.recovered.failed:
                    return
            except (AttributeError, KeyError):
                self.recovered = None
        self.inspecting = True
        self.recovered = None
        self.generation += 2
        probe = Interaction(self, self.generation)
        try:
            async with asyncio.timeout(LIMITS.startup):
                probe.select()
                deadline = self.clock() + LIMITS.startup
                await probe.rehearse(self.generation - 1, deadline, local=True)
                self.recovered = probe.route
        except Exception:
            self.recovered = None
        finally:
            if probe.timer:
                probe.timer.cancel()
            self.inspecting = False

    async def on(self):
        self.automatic = self.persistent
        await self._arm()

    async def _arm(self):
        if self.run or self.inspecting:
            return
        if self.persistent:
            # The broker can outlive a reload of this component.
            self.generation = max(self.generation, int(self.clock() * 1_000_000))
        self.generation += 2  # First generation is spent on silent rehearsal.
        self.recovered = None
        run = self.run = Interaction(self, self.generation)
        self.show(Activity.UNAVAILABLE)
        deadline = min(run.end, self.clock() + LIMITS.startup)
        run.startup = asyncio.create_task(run.arm(run.generation, deadline))
        try:
            async with asyncio.timeout(LIMITS.startup):
                await run.startup
        except Exception:
            await run.stop()
        except asyncio.CancelledError:
            await asyncio.shield(run.stop())
            if asyncio.current_task().cancelling():
                raise

    async def off(self):
        self.automatic = False
        if self.retry:
            self.retry.cancel()
            self.retry = None
        if self.run:
            await asyncio.shield(self.run.stop())

    async def feedback(self, event):
        if self.last is not None and event not in self.last:
            if self.trial:
                store, sequence = self.trial
                await asyncio.to_thread(store.feedback, sequence, event)
            elif recorder := self.hass.data.get("living_room_voice.recorder"):
                recorder.feedback(self.last_generation, event)
            self.last.add(event)


class Interaction:
    def __init__(self, controller, generation):
        self.controller, self.generation = controller, generation
        self.hass, self.clock = controller.hass, controller.clock
        self.end = float('inf') if controller.persistent else self.clock() + WINDOW_SECONDS
        self.channel = controller.channel(self.clock)
        self.timer = None if controller.persistent else self.hass.loop.call_later(WINDOW_SECONDS, self.stop)
        self.monitor = None
        self.route = self.session = self.cleanup = self.remove_button = None
        self.timings = {}
        self.trial = None
        self.activity = Activity.OFF
        self.turn = Turn("en", uuid4().hex, Context())

    @property
    def live(self):
        return (self.controller.run is self and not self.cleanup and self.clock() < self.end)

    def show(self, activity):
        require(self.live)
        self.activity = activity
        self.controller.show(activity)

    def resolve(self, generation):
        route = self.hass.data[self.controller.key]
        sat = route.sat
        entry = sat.config_entry
        data = entry.runtime_data
        device, = device_registry.async_entries_for_config_entry(
            device_registry.async_get(self.hass), entry.entry_id)
        area = area_registry.async_get(self.hass).async_get_area(device.area_id)
        require(area and area.name == self.controller.area_name and route._owned())
        return Binding(self.hass, sat.entity_id, device.id, device.area_id, entry.entry_id,
                       entry.unique_id, data.client, route.owner, data.api_version,
                       data.device_info, generation)

    async def verify(self, binding, deadline):
        check = Admission(binding, LocalVerifier(), self.clock, LIMITS)
        require(check.current(binding.generation) and self.clock() < deadline)
        config = await binding.client.get_voice_assistant_configuration(
            timeout=min(1, deadline - self.clock()))
        active = tuple(config.active_wake_words)
        words = {w.id: w.wake_word for w in config.available_wake_words}
        require(check.current(binding.generation) and self.clock() < deadline
                and active == self.words and words.get("hey_google") == "Hey Google"
                and all(w in words and voice_support.async_verifies_wake_word(self.hass, words[w])
                        for w in active)
                and selectors(self.route.sat) == self.pipelines)

    async def rehearse(self, generation, deadline, *, local=False):
        binding = self.resolve(generation)
        await self.verify(binding, deadline)
        if not local:
            await self.channel.open()
            hello = DeviceHello(satellite=binding.satellite, device=binding.device, area=binding.area)
            await negotiate(self.channel, generation + 1, deadline, hello=hello)
            health = (await self.channel.receive(generation + 1, deadline)).message
            require(health == Health(True, True) and self.live)
            self.channel.negotiated = True

        async def reject(*args):
            raise Disabled

        async def release(g, end):
            require(g == generation and not self.route.active and self.route._owned())

        probe = Lifecycle(Admission(binding, LocalVerifier(), self.clock, LIMITS), release)
        self.route.arm(probe, reject, reject)
        await probe.stop(generation, deadline)
        await self.verify(binding, deadline)
        if not local:
            return health

    def record_timing(self, timing):
        row = self.timings.setdefault(timing.response, {})
        row.update({k: v for k, v in vars(timing).items() if k != "response" and v is not None})

    def save(self, restored):
        store, sequence = self.trial
        for response, fields in self.timings.items():
            store.timing(sequence, response, **fields)
        store.review(sequence, verified_owner=True, restored=restored)

    def select(self):
        self.route = self.hass.data[self.controller.key]
        sat = self.route.sat
        self.words = tuple(sat._satellite_config.active_wake_words)
        self.pipelines = selectors(sat)

    async def arm(self, generation, deadline):
        require(generation == self.generation and self.live)
        self.select()
        sat = self.route.sat
        self.binding = binding = self.resolve(generation)
        if self.controller.persistent and self.controller.connect is None:
            await asyncio.to_thread(diagnostics.check_ready, binding, persistent=True)
            require(self.live)
        await self.rehearse(generation - 1, deadline)
        require(self.live and self.resolve(generation) == binding)
        if self.controller.connect is None:
            if not self.controller.persistent:
                self.trial = await asyncio.to_thread(diagnostics.begin_trial, binding)
            require(self.live)
            ports = bridge.connect(self.channel, generation, self.clock, self,
                                   turn=lambda interaction, utterance: self.turn,
                                   timing=self.record_timing)
            rooms = ports.room
        else:
            ports = self.controller.connect(self.channel, generation, self.clock, self)
            rooms = ports.room.rooms
        require(ports.generation == generation)
        self.sink = Playback(binding, self.clock, LIMITS)
        session = self.session = create_adapter(
            enabled=True, binding=binding, clock=self.clock, limits=LIMITS,
            verifier=LocalVerifier(), services=HomeAssistantServices(self, self.clock),
            rooms=rooms, room=ports.room, worker=ports.worker, sink=self.sink)
        current = session.admission.current

        def valid(g):
            try:
                return (self.live and self.channel.connected() and current(g) and self.route._owned()
                        and self.resolve(g) == binding and selectors(sat) == self.pipelines
                        and tuple(sat._satellite_config.active_wake_words) == self.words)
            except Exception:
                return False

        session.admission.current = valid
        # A broker failure must not poison Subscription.failed and block the
        # next ordinary Assist start. Detach and revoke synchronously, then
        # account for session teardown separately in release().
        session.lifecycle.handback = self.handback
        self.sink.attach(session.transport)
        # No mic or playback watchdog until an approved start.
        self.sink.watchdog.cancel()
        self.route.arm(session.lifecycle, self.start, self.feed)
        self.remove_button = self.route.connection.add_message_callback(self.button, (EventResponse,))
        if not self.controller.persistent:
            self.begin_feedback()
        self.check_health()
        self.show(Activity.READY)

    def begin_feedback(self):
        self.controller.trial = self.trial
        self.controller.last_generation = self.generation
        self.controller.last = set()

    def check_health(self):
        # Detect a dead broker and registry changes even while waiting for wake.
        if not self.session.admission.current(self.generation):
            self.stop()
            return
        self.monitor = self.hass.loop.call_later(.5, self.check_health)

    async def start(self, command, deadline):
        if self.controller.persistent:
            # Recheck generation at actual use. Idle standby creates no report.
            if self.controller.connect is None:
                self.trial = await asyncio.to_thread(
                    diagnostics.begin_trial, self.binding, rehearsed=True)
                require(self.live)
            self.begin_feedback()
        self.show(Activity.LISTENING)
        self.sink._watch()
        await self.session.start(command, min(deadline, self.end))

    async def feed(self, generation, chunk, deadline):
        self.sink._watch()
        await self.session.transport.data(generation, chunk, min(deadline, self.end))

    def button(self, event):
        if not self.live or not self.route.active:
            return
        info = self.route.sat._entry_data.info.get(EventInfo, {}).get((0, event.key))
        if event.device_id or not info or info.name != "Button press":
            return
        try:
            self.route.button(self.owner(self.binding), intentional=event.event_type == "double_press")
        except Disabled:
            self.stop()

    def owner(self, binding):
        if binding is not self.binding or (not self.cleanup and not self.live):
            return Owner.OTHER
        state = self.sink.data.state[MediaPlayerEntityState][self.sink.player].state
        if self.sink.owns_playback(state):
            return Owner.RESPONSE
        if state not in (MediaPlayerState.IDLE, MediaPlayerState.ANNOUNCING):
            return Owner.OTHER
        return Owner.IDLE if state == MediaPlayerState.IDLE else Owner.ANNOUNCEMENT

    async def restore(self, binding, deadline):
        # Firmware restores ducking and LEDs on RUN_END. Never send a
        # player-wide stop, even if an announcement has taken over.
        if binding is self.binding and self.sink.response:
            self.sink.revoke(self.sink.response)

    async def handback(self, binding, deadline):
        if binding is self.binding or binding == self.generation:
            self.stop()

    def stop(self):
        if self.cleanup:
            return self.cleanup
        if self.timer:
            self.timer.cancel()
        self.cleanup = asyncio.create_task(self.release())
        if self.monitor:
            self.monitor.cancel()
        if not self.startup.done() and self.startup is not asyncio.current_task():
            self.startup.cancel()
        if self.remove_button:
            self.remove_button()
        if self.session:
            if self.route.active and self.route.admission is self.session.admission:
                self.route._finish(self.session.lifecycle.stop)
            if self.sink.response:
                self.sink.revoke(self.sink.response)
            self.session.disconnect(self.generation)
        self.controller.show(Activity.UNAVAILABLE)
        return self.cleanup

    async def release(self):
        end = self.clock() + LIMITS.cleanup
        status = Activity.UNAVAILABLE
        try:
            async with asyncio.timeout(LIMITS.cleanup):
                try:
                    if not self.startup.done():
                        await asyncio.wait([self.startup])
                    if self.session:
                        await self.session.handback(self.generation, end)
                        if self.route.cleanup:
                            await asyncio.shield(self.route.cleanup)
                finally:
                    await self.channel.close(end)
                if self.session and not self.route.failed and not self.route.active:
                    require(self.resolve(self.generation) == self.binding and self.route._owned())
                    await self.verify(self.binding, end)
                    status = Activity.OFF
                    self.controller.recovered = self.route
        except Exception:
            status = Activity.UNAVAILABLE
        finally:
            if self.trial:
                try:
                    await asyncio.to_thread(self.save, status == Activity.OFF)
                except Exception:
                    status = Activity.UNAVAILABLE
            if self.controller.run is self:
                self.controller.run = None
                self.controller.show(status)
                self.controller.schedule(0.25 if status == Activity.OFF else 5)
