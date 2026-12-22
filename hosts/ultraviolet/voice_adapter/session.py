"""One approved interaction per coordinator, on the HA event loop."""

import asyncio
from contextlib import asynccontextmanager
from math import isfinite

from voice.house_contract import Admission as TrustedAdmission, Approval
from voice.house_rooms import Membership, Participant

from .admission import Admission
from .ports import (
    Binding, Callbacks, Cancel, Clock, Command, Decision, Disabled, Final,
    HouseRooms, Limits, Local, Mic, Progress, Response, Room, Services,
    Speaker, Teardown, Turn, Worker,
)
from .routing import HomeAssistantServices, Routing
from .transport import Transport, _RetiredWrite


class LiveKitRoom:
    """Injected SDK Room. The simulated receiver observes the adapter's
    published stream locally. No remote participant is authorized here.
    """

    def __init__(self, connection):
        self.connection = connection
        self._listeners = {}
        self._valid = False

    async def connect(self, grant, callbacks, generation, deadline):
        connection = self.connection
        self._name = grant.identity.room
        self._valid = True
        self._expected = None

        def lost(*args):
            if self._valid:
                self._valid = False
                callbacks.disconnect(generation)

        def changed(*args):
            if self._expected is not None and self.participants() != self._expected:
                lost()

        for event in ("disconnected", "reconnecting", "participant_connected",
                      "participant_disconnected", "participant_attributes_changed",
                      "participant_metadata_changed"):
            handler = changed if event.endswith("_changed") else lost
            connection.on(event, handler)
            self._listeners[event] = handler
        await connection.connect("ws://127.0.0.1:7880", grant.token)
        if not self._valid:
            raise Disabled
        self._expected = self.participants()

    def participants(self):
        c = self.connection
        if not self._valid or c.name != self._name or c.remote_participants:
            return []
        p = c.local_participant
        return [Participant(p.identity, p.sid, dict(p.attributes), p.metadata)]

    def sender_sid(self):
        return self.connection.local_participant.sid

    async def close(self, deadline):
        self._valid = False
        try:
            for event, handler in self._listeners.items():
                self.connection.off(event, handler)
        finally:
            self._listeners.clear()
            await self.connection.disconnect()


class RemoteIssuer:
    """Trusted local IPC returns a public admission projection only."""

    async def issue_remote(self, start, binding, deadline):
        raise Disabled


class Session(Callbacks):
    def __init__(self, binding: Binding, admission: Admission, transport: Transport,
                 routing: Routing, services: Services, rooms: HouseRooms | RemoteIssuer, room: Room,
                 worker: Worker, clock: Clock, limits: Limits):
        if (not isinstance(rooms, (HouseRooms, RemoteIssuer)) or not callable(clock)
                or any(not isfinite(t) or t <= 0 for t in (
                    limits.startup, limits.media, limits.idle, limits.cleanup))
                or limits.frame_bytes < 2 or limits.frame_bytes % 2):
            raise Disabled
        self.binding = binding
        self.admission = admission
        self.transport = transport
        self.routing = routing
        self.services = services
        self.rooms = rooms
        self.room = room
        self.worker = worker
        self.clock = clock
        self.limits = limits
        self.generation = binding.generation
        self.identity = self._member = self.active = None
        self._started = self._joined = self._ready = False
        self._cleanup = self._timer = self._window = None
        self._used = set()
        self._last = -1
        self._mic = asyncio.Lock()
        self._output = asyncio.Lock()
        self._control = asyncio.Lock()
        self._sequence = self._samples = 0
        self._pending = set()
        self._unknown = None

    def _current(self, generation):
        if (type(generation) is not int or generation != self.generation
                or self._cleanup or not self.admission.current(generation)):
            raise Disabled

    def _check(self, generation, deadline=None):
        if deadline is not None and self.clock() >= deadline:
            raise TimeoutError
        self._current(generation)
        if not self._ready or self.clock() >= self._expires:
            raise Disabled
        self._member.check(self.identity.room, self.room.participants(),
                           self.room.sender_sid())

    def _arm(self):
        if self._timer:
            self._timer.cancel()
        self._expires = self._window or (self.clock() + self.limits.idle)
        self._timer = asyncio.get_running_loop().call_later(
            max(0, self._expires - self.clock()), self.expire)

    def expire(self):
        if self._ready:
            remaining = self._expires - self.clock()
            if remaining <= 0:
                self.disconnect(self.generation)
            else:
                self._timer = asyncio.get_running_loop().call_later(remaining, self.expire)

    @asynccontextmanager
    async def _operation(self, generation, deadline=None):
        task = asyncio.current_task()
        self._pending.add(task)
        try:
            if len(self._pending) > self.limits.mic_frames + self.limits.speaker_frames + 2:
                raise Disabled
            if deadline is None:
                self._check(generation, deadline)
                deadline = self.clock() + self.limits.media
            else:
                self._current(generation)
            remaining = deadline - self.clock()
            if not isfinite(remaining) or remaining <= 0:
                raise TimeoutError
            async with asyncio.timeout(remaining):
                yield deadline
                if self.clock() >= deadline:
                    raise TimeoutError
                self._check(generation, deadline)
        except (Exception, asyncio.CancelledError):
            await self._stop()
            raise
        finally:
            self._pending.discard(task)

    async def start(self, command: Command, deadline: float) -> None:
        deadline = min(deadline, self.clock() + self.limits.startup)
        async with self._operation(command.generation, deadline):
            if (self._started or type(command) is not Command
                    or type(command.first_sample) is not int or command.first_sample < 0
                    or type(command.suffix) is not bytes or len(command.suffix) % 2
                    or len(command.suffix) > self.limits.pre_roll_bytes):
                raise Disabled
            self._started = True
            b = self.binding
            remote = isinstance(self.rooms, RemoteIssuer)
            if remote:
                self.admission.consume(command)
                grant = await self.rooms.issue_remote(command.start, b, deadline)
            else:
                grant = self.rooms.issue(command.start, b.satellite, b.device, b.area)
            self.identity = identity = grant.identity
            if remote and isinstance(self.services, HomeAssistantServices):
                self.services.listening(b)
            try:
                await self.room.connect(grant, self, self.generation, deadline)
                self._current(command.generation)
                trusted = TrustedAdmission(identity, identity.room, identity.participant,
                                           Approval.HOUSEHOLD)
                self._member = Membership(trusted, self.room.sender_sid())
                self._member.check(identity.room, self.room.participants(), self.room.sender_sid())
                if self.clock() >= deadline:
                    raise TimeoutError
                self._joined = True
                await self.worker.join(self.rooms, grant, self, self.generation, deadline)
            except (Exception, asyncio.CancelledError):
                if remote:
                    raise Disabled from None
                # A failed connection may leave a valid grant in the registry.
                # Empty membership consumes it without allowing admission.
                try:
                    self.rooms.admit(identity.room, grant.token, ())
                except ValueError:
                    raise Disabled from None
                raise Disabled
            self._current(command.generation)
            async with self._mic:
                self._ready = True
                self._arm()
                size = self.limits.frame_bytes
                offset = 0
                while offset < len(command.suffix):
                    remaining = len(command.suffix) - offset
                    take = min(remaining, size)
                    if remote and size >= 320 and size < remaining < size + 160:
                        take = remaining - 160
                    await self._forward(command.suffix[offset:offset + take], deadline)
                    offset += take

    async def _forward(self, data, deadline):
        self._check(self.generation)
        if self.clock() >= deadline or len(data) > self.limits.frame_bytes:
            raise Disabled
        frame = Mic(self.identity.interaction_id, self._sequence, self._samples, 16000, data)
        self._sequence += 1
        self._samples += len(data) // 2
        await self.worker.mic(frame, deadline)

    async def microphone(self, generation: int, processed: bytes) -> None:
        async with self._operation(generation) as deadline:
            async with self._mic:
                await self._forward(processed, deadline)

    def _event(self, event, kind):
        if (type(event) is not kind or event.version != "house-v1"
                or event.interaction_id != self.identity.interaction_id):
            raise Disabled

    async def final(self, generation: int, final: Final, turn: Turn) -> None:
        async with self._operation(generation) as deadline:
            self._event(final, Final)
            if final.utterance <= self._last or type(turn) is not Turn:
                raise Disabled
            self._last = final.utterance
            self._window = None
            self._arm()
            async with self._control:
                self._check(generation, deadline)
                if self.active:
                    await self._flush(Cancel(final.interaction_id, self.active.response_id),
                                      deadline, notify=True)
                self._check(generation, deadline)
                if self._last != final.utterance:
                    return
                try:
                    decision = await self.routing.decide(generation, final, turn, deadline)
                except Exception:
                    decision = None
                self._check(generation, deadline)
                if self._last != final.utterance:
                    return
                if (type(decision) is not Decision or type(decision.status) is not Local
                        or type(decision.reply) is not str):
                    decision = Decision(Local.UNCERTAIN)
                response = await self.worker.decide(final, decision, deadline)
                self._check(generation, deadline)
                if (decision.status is Local.UNHANDLED or
                        (isinstance(self.rooms, RemoteIssuer) and decision.status is Local.HANDLED
                         and decision.reply.strip())):
                    self._event(response, Response)
                    if response in self._used or len(self._used) >= 128:
                        raise Disabled
                    self._used.add(response)
                    self._reply = decision.reply if decision.status is Local.HANDLED else ""
                    self.active = response
                    self._out_seq = self._out_samples = 0
                    self._rate = None
                    return
                if response is not None:
                    raise Disabled
                if decision.status is Local.HANDLED and self._last != final.utterance:
                    return
                if decision.status is Local.HANDLED:
                    end = self.clock() + min(45, self.limits.idle)
                    window = self.routing.followup(generation, decision.reply, end)
                    if window is not None and self.clock() < window <= end:
                        self._window = window
                        self._arm()
                        return
        await self._stop()

    def _response(self, event, kind):
        self._event(event, kind)
        if self.active is None or event.response_id != self.active.response_id:
            raise Disabled

    async def speaker(self, generation: int, frame: Speaker) -> None:
        async with self._operation(generation) as deadline:
            async with self._output:
                self._check(generation, deadline)
                self._response(frame, Speaker)
                if (frame.sequence != self._out_seq or frame.sample_offset != self._out_samples
                        or self._rate not in (None, frame.rate_hz)
                        or len(frame.pcm_s16le) > self.limits.frame_bytes):
                    raise Disabled
                self._rate = frame.rate_hz
                self._out_seq += 1
                self._out_samples += len(frame.pcm_s16le) // 2
                self._arm()
                try:
                    await self.transport.speaker(generation, frame, deadline)
                except _RetiredWrite:
                    # Finish the operation checks before rejecting just this callback.
                    pass
                else:
                    return
        raise Disabled

    async def _flush(self, event, deadline, notify):
        self._response(event, Cancel)
        self.active = None
        self._unknown = Progress(event.interaction_id, event.response_id, None)
        # A slow worker must not delay local playback invalidation.
        async with asyncio.TaskGroup() as group:
            flush = group.create_task(self.transport.cancel(self.generation, event, deadline))
            if notify:
                group.create_task(self.worker.send(event, deadline))
        self._check(self.generation, deadline)
        progress = flush.result()
        if progress is None:
            progress = self._unknown
        self._event(progress, Progress)
        if (progress.response_id != event.response_id or
                progress.played_samples is not None and progress.played_samples > self._out_samples):
            raise Disabled
        self._unknown = None
        await self.worker.send(progress, deadline)
        if isinstance(self.transport, Transport) and self.transport.closed:
            raise Disabled
        return progress

    async def cancel(self, generation: int, event: Cancel) -> Progress:
        async with self._operation(generation) as deadline:
            async with self._control:
                self._check(generation, deadline)
                return await self._flush(event, deadline, notify=False)

    async def complete_remote(self, generation, event):
        """Finish the owned stream before opening a fresh follow-up window."""
        if not isinstance(self.rooms, RemoteIssuer):
            raise Disabled
        async with self._operation(generation) as deadline:
            self._response(event, type(event))
            cancel = Cancel(event.interaction_id, event.response_id)
            if self._out_samples:
                await self.transport.finish(cancel, deadline)
            async with self._control:
                if not self.active or self.active.response_id != event.response_id:
                    return
                await self._flush(cancel, deadline, notify=False)
                end = self.clock() + min(45, self.limits.idle)
                if self._out_samples:
                    # Routing needs only the presence of a nonempty reply.
                    window = self.routing.followup(generation, self._reply or "spoken", end)
                    if window is not None and self.clock() < window <= end:
                        self._window = window
                        self._arm()
                        await self.worker.send(event, deadline)
                        return
        await self._stop()

    async def teardown(self, generation: int, event: Teardown) -> None:
        try:
            if generation != self.generation or not self.identity:
                raise Disabled
            self._event(event, Teardown)
        finally:
            await self._stop()

    async def handback(self, generation: int, deadline: float) -> None:
        if generation == self.generation:
            await self._stop(deadline)

    def disconnect(self, generation, deadline=None):
        if generation != self.generation or self._cleanup:
            return
        self._ready = False
        if self._timer:
            self._timer.cancel()
        if self._member:
            self._member.close()
        self._used.clear()
        self.active = None
        for task in self._pending:
            if task is not asyncio.current_task():
                task.cancel()
        end = self.clock() + self.limits.cleanup
        if deadline is not None:
            end = min(end, deadline)
        self._cleanup = asyncio.create_task(self._release(end))

    async def _stop(self, deadline=None):
        self.disconnect(self.generation, deadline)
        if not await asyncio.shield(self._cleanup):
            raise Disabled

    async def _finish_worker(self, end):
        try:
            if self._unknown:
                await self.worker.send(self._unknown, end)
        finally:
            await self.worker.send(Teardown(self.identity.interaction_id), end)

    async def _release_remote(self, end):
        try:
            await self._finish_worker(end)
        finally:
            await self.room.close(end)

    async def _release(self, end):
        # Keep only a boolean outcome in the task, never exception tracebacks
        # containing the grant or media. Attempt every release independently.
        g = self.generation
        success = True
        try:
            self.admission.invalidate(g)
        except Exception:
            success = False
        operations = [self.transport.close(g, end)]
        if self._joined and isinstance(self.rooms, RemoteIssuer):
            operations.append(self._release_remote(end))
        else:
            if self.identity or isinstance(self.rooms, RemoteIssuer):
                operations.append(self.room.close(end))
            if self._joined:
                operations.append(self._finish_worker(end))
        operations.append(self.services.handback(self.binding, end))
        try:
            async with asyncio.timeout(max(0, end - self.clock())):
                results = await asyncio.gather(*operations, return_exceptions=True)
            return (success and self.clock() <= end
                    and not any(isinstance(r, BaseException) for r in results))
        except TimeoutError:
            return False
