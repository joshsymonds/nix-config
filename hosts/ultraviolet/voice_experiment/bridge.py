"""HA-side ports. No SDK, grant, signing key or provider credentials."""
import asyncio
from dataclasses import dataclass
from typing import Protocol

from voice_adapter.ports import Clock, Disabled, Room, Worker
from voice_adapter.session import RemoteIssuer

from .contract import (Ack, Allocated, Cancel, Channel, Complete, Decision, Envelope,
                       Final, Joined, Lifecycle, Local, Mic, Progress, QUEUE_FRAMES,
                       Response, Speaker, SpeechCancel, Start, Timings, negotiate)


class ScopedWorker(Worker, Protocol):
    async def acknowledge(self, event: Ack, deadline: float) -> None: ...


@dataclass(frozen=True)
class SessionPorts:
    generation: int
    room: Room
    worker: ScopedWorker


def connect(channel: Channel, generation: int, clock: Clock,
            lifecycle: Lifecycle, *, turn=None, timing=None) -> SessionPorts:
    if not channel or not callable(clock) or not lifecycle or not callable(turn):
        raise Disabled
    port = Bridge(channel, generation, clock, turn, timing)
    return SessionPorts(generation, port, port)


class Bridge(RemoteIssuer):
    def __init__(self, channel, generation, clock, turn, timing):
        self.channel, self.generation, self.clock = channel, generation, clock
        self.turn, self.timing = turn, Timings(clock, timing, 1)
        self.started = self.closed = self.lost = False
        self.joined = self.waiting = None
        self.tasks = []
        self.control = asyncio.Queue(QUEUE_FRAMES)
        self.audio = asyncio.Queue(QUEUE_FRAMES)
        self.retired = set()
        self.tail = b""
        self.sequence = self.samples = self.inputs = self.ordinal = 0

    async def issue_remote(self, start, binding, deadline):
        try:
            if self.started or binding.generation != self.generation:
                raise Disabled
            self.started = True
            if not getattr(self.channel, "negotiated", False):
                await negotiate(self.channel, self.generation, deadline)
            fields = binding.satellite, binding.device, binding.area
            await self.send(Start(start, *fields), deadline)
            joined = (await self.channel.receive(self.generation, deadline)).message
            if type(joined) is not Joined:
                raise Disabled
            i = joined.identity
            if (i.satellite, i.device, i.area) != fields:
                raise Disabled
            self.joined = joined
            return joined
        except BaseException:
            await self.close(deadline)
            raise

    async def connect(self, grant, callbacks, generation, deadline):
        if grant is not self.joined or generation != self.generation or self.closed:
            raise Disabled
        self.session = callbacks

    def participants(self):
        return () if self.closed else self.joined.observed.peers

    def sender_sid(self):
        return self.joined.observed.sender_sid

    async def join(self, rooms, grant, callbacks, generation, deadline):
        if (rooms is not self or grant is not self.joined or callbacks is not self.session
                or generation != self.generation or self.tasks):
            raise Disabled
        for run in (self.read, self.route, self.play):
            task = asyncio.create_task(run())
            task.add_done_callback(self.finished)
            self.tasks.append(task)

    def finished(self, task):
        if not task.cancelled():
            task.exception()  # Never log a private callback traceback.
        if not self.closed:
            self.lost = True
            self.session.disconnect(self.generation)

    async def mic(self, frame, deadline):
        if (frame.interaction_id != self.joined.identity.interaction_id or frame.rate_hz != 16000
                or (frame.sequence, frame.sample_offset) != (self.inputs, self.samples + len(self.tail)//2)):
            raise Disabled
        self.inputs += 1
        self.tail += frame.pcm_s16le
        while len(self.tail) >= 160:
            size = len(self.tail) if len(self.tail) <= 640 else min(640, len(self.tail)-160)
            data, self.tail = self.tail[:size], self.tail[size:]
            await self.send(Mic(frame.interaction_id, self.sequence, self.samples, 16000, data),
                            deadline)
            self.samples += size//2
            self.sequence += 1

    async def send(self, event, deadline):
        if isinstance(event, Cancel):
            self.retired.add(event.response_id)
        if isinstance(event, Progress):
            self.timing(self.ordinal, "flush", self.session.transport.bounds, event.played_samples)
        if self.lost:
            return
        await self.channel.send(Envelope(self.generation, event), deadline)

    async def decide(self, final, decision, deadline):
        message = Decision(final.interaction_id, final.utterance, decision.status, decision.reply)
        expects = (decision.status is Local.UNHANDLED or
                   decision.status is Local.HANDLED and decision.reply.strip())
        if expects:
            self.waiting = asyncio.get_running_loop().create_future()
        await self.send(message, deadline)
        if expects:
            try:
                allocation = await self.waiting
                if type(allocation) is not Allocated or allocation.utterance != final.utterance:
                    raise Disabled
                return Response(final.interaction_id, allocation.response_id)
            finally:
                self.waiting = None

    async def acknowledge(self, event, deadline):
        if self.session.active != Response(event.interaction_id, event.response_id):
            raise Disabled
        await self.send(event, deadline)

    async def read(self):
        while True:
            event = (await self.channel.receive(self.generation, self.clock()+120)).message
            if event.interaction_id != self.joined.identity.interaction_id:
                raise Disabled
            if type(event) in (Allocated, Decision):
                self.waiting.set_result(event)
            elif type(event) in (Cancel, SpeechCancel, Final):
                if isinstance(event, Cancel):
                    if event.response_id not in self.retired:
                        if type(event) is SpeechCancel:
                            self.timing.broker_detection(self.ordinal, event.detection_us)
                        self.timing(self.ordinal, "cancellation")
                        self.retired.add(event.response_id)
                    event = Cancel(event.interaction_id, event.response_id)
                self.control.put_nowait(event)
            elif type(event) in (Speaker, Complete):
                self.audio.put_nowait(event)
            else:
                raise Disabled

    async def route(self):
        while True:
            event = await self.control.get()
            session = self.session
            if type(event) is Cancel:
                if session.active == Response(event.interaction_id, event.response_id):
                    await session.cancel(self.generation, event)
                continue
            await session.final(self.generation, event, self.turn(event.interaction_id, event.utterance))
            if session.active:
                self.ordinal += 1
                await self.acknowledge(Ack(event.interaction_id, session.active.response_id),
                                       self.clock()+session.limits.media)

    async def play(self):
        while True:
            event = await self.audio.get()
            if event.response_id in self.retired:
                continue
            try:
                if type(event) is Complete:
                    await self.session.complete_remote(self.generation, event)
                else:
                    await self.session.speaker(self.generation, event)
                    # Credit a write without claiming it was played.
                    await self.channel.send(Envelope(self.generation, Progress(
                        event.interaction_id, event.response_id, None)), self.clock()+2)
            except Disabled:
                if event.response_id not in self.retired:
                    raise

    async def close(self, deadline):
        if self.closed:
            return
        self.closed = True
        self.tail = b""
        for task in self.tasks:
            task.cancel()
        try:
            await self.channel.close(deadline)
        finally:
            await asyncio.gather(*self.tasks, return_exceptions=True)
