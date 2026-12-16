"""Flow control and allocation hooks around the pinned TurnController."""
import asyncio
from collections import deque
from dataclasses import replace

from voice.house_ports import Onset

from .contract import (Ack, Allocated, Cancel, Complete, Decision, Final, Local,
                       Mic, Progress, QUEUE_FRAMES, Response, SpeechCancel, Teardown)


class Output:
    def __init__(self, response, local):
        self.response, self.local = response, local
        self.ack = asyncio.Event()
        self.credit = asyncio.Semaphore(8)
        self.pending_ends = deque()
        self.task = self.terminal = None
        self.complete = False


class Relay:
    def __init__(self, room, new_id, group, timing):
        self.room, self.new_id, self.group, self.timing = room, new_id, group, timing
        self.outgoing = asyncio.Queue(QUEUE_FRAMES)
        self.pending = self.output = None
        self.used = set()
        self.unacked = set()
        self.followed = False
        self.stopped = asyncio.Event()

    def attach(self, worker):
        self.worker = worker
        self.controller = worker.controller
        self.original = self.controller.ports
        # The release starts its read tasks on the next event-loop turn.
        self.controller.ports = replace(self.original, daemon=self, sink=self, speech=self)

    def send(self, event):
        if type(event) is Teardown:
            self.stopped.set()
            return
        if self.room.failed.is_set() or self.stopped.is_set():
            return
        self.room.observe()
        if type(event) is Final:
            self.pending = event
        if isinstance(event, Cancel):
            if not self.matches(event):
                return
            self.output = None
        self.outgoing.put_nowait(event)

    def matches(self, event):
        return self.output and self.output.response.response_id == event.response_id

    def allocate(self, local=False):
        self.room.observe()
        key = self.new_id()
        if self.output or key in self.used or len(self.used) >= 64:
            raise PermissionError("overlapping or reused allocation")
        self.used.add(key)
        self.unacked.add(key)
        final = self.deciding
        self.output = Output(Response(final.interaction_id, key), local)
        self.send(Allocated(final.interaction_id, key, final.utterance))
        return key

    async def stream(self, dispatch):
        output = self.output
        if not output or output.response != dispatch.response:
            raise PermissionError("foreign dispatch")
        reply = self.controller.active
        self.group.create_task(self.finish(output, reply.tasks[1]))
        await output.ack.wait()
        self.room.observe()
        if self.output is output:
            async for event in self.original.daemon.stream(dispatch):
                yield event

    async def finish(self, output, task):
        await asyncio.wait([task])
        if task.cancelled() or task.exception() or self.output is not output:
            return
        output.complete = True
        self.send(Complete(output.response.interaction_id, output.response.response_id))

    async def enqueue(self, frame):
        output = self.output
        if self.matches(frame):
            await output.credit.acquire()
            if self.output is output:
                if not output.local:
                    output.pending_ends.append(frame.sample_offset + len(frame.pcm_s16le) // 2)
                await self.original.sink.enqueue(frame)

    async def local_reply(self, output, text):
        await output.ack.wait()
        async for segment in self.original.synthesis.synthesize(output.response, text):
            for frame in segment.frames:
                await self.enqueue(frame)

    def interrupt(self, *, speech=False):
        output = self.output
        if not output:
            return
        elapsed = self.timing(len(self.used), "detection") if speech else None
        event = Cancel(output.response.interaction_id, output.response.response_id)
        if output.local:
            output.task.cancel()
            self.group.create_task(self.original.synthesis.cancel(event))
            self.group.create_task(self.original.sink.discard(event))
        else:
            self.controller.interrupt(event)
        if elapsed is not None:
            event = SpeechCancel(event.interaction_id, event.response_id, elapsed)
        self.send(event)

    async def events(self):
        async for event in self.original.speech.events():
            if isinstance(event, (Onset, Final)):
                self.interrupt(speech=True)
            yield event

    async def receive(self, event):
        observed = self.room.observe()
        if event.interaction_id != self.controller.key:
            raise PermissionError("foreign interaction")
        if type(event) is Decision:
            final = self.pending
            if not final or final.utterance != event.utterance:
                raise PermissionError("unexpected decision")
            self.pending = None
            self.deciding = final
            await self.worker.decision(observed, final, event.status)
            if self.controller.pending is not final:
                self.send(Decision(event.interaction_id, event.utterance, Local.UNCERTAIN))
            elif event.status is Local.HANDLED and event.reply.strip():
                self.allocate(local=True)
                output = self.output
                output.task = self.group.create_task(self.local_reply(output, event.reply))
                self.group.create_task(self.finish(output, output.task))
            elif event.status is Local.UNCERTAIN:
                self.stopped.set()
        elif type(event) is Mic:
            # A verified startup backlog can arrive before Scribe opens its
            # websocket. The pinned HouseSpeech.push rejects 100 queued frames
            # and LiveKit exposes no drain. Apply backpressure inside incoming's
            # two-second deadline, before rechecking membership in transfer.
            speech = self.original.speech
            while any(stream._input_ch.qsize() >= 100 for stream in (speech._scribe, speech._vad)):
                await asyncio.sleep(0.01)
            frame, observed = await self.room.transfer(event, upstream=True)
            await self.worker.receive(observed, frame)
        elif type(event) is Ack and event.response_id in self.unacked:
            # An onset can retire this allocation while Ack is in flight.
            self.unacked.remove(event.response_id)
            if self.matches(event):
                self.output.ack.set()
        elif type(event) is Cancel and self.matches(event):
            self.interrupt()
        elif type(event) is Progress:
            if self.matches(event):
                self.output.credit.release()
                if not self.output.local:
                    # The bridge returns one credit per successful paced write
                    # in order. The final flush can also report unknown progress
                    # after all credits have returned. Neither proves audibility.
                    if event.played_samples is None and self.output.pending_ends:
                        self.controller.written(self.output.response, self.output.pending_ends.popleft())
                    # Hold the terminal count until HA has checked follow-up
                    # eligibility. Mic remains continuous across that check.
                    if event.played_samples is not None and self.output.complete:
                        self.output.terminal = event
                    else:
                        await self.worker.receive(observed, event)
            elif event.response_id not in self.used:
                raise PermissionError("foreign progress")
        elif type(event) is Complete and self.matches(event) and self.output.complete:
            if self.followed:
                raise PermissionError("second follow-up")
            self.followed = True
            if self.output.terminal:
                await self.worker.receive(observed, self.output.terminal)
            if not self.controller._awaiting_followup and self.worker._eligible(
                    self.worker.room.admission) is not True:
                raise PermissionError("ineligible follow-up")
            if self.output.local:
                self.original.speech.playback_ended()
            else:
                if not self.controller._awaiting_followup:
                    # HA finished delivery and authorized a follow-up. Preserve
                    # this child without manufacturing a played sample count.
                    self.controller.finish_delivery(self.output.response)
                await self.worker.allow_followup(observed)
            self.output = None
        elif type(event) is Teardown:
            self.stopped.set()
        else:
            raise PermissionError("unexpected adapter event")

    async def push(self, frame):
        await self.original.speech.push(frame)

    def progress(self):
        return self.original.sink.progress()

    async def discard(self, event):
        await self.original.sink.discard(event)

    async def cancel(self, event):
        await self.original.daemon.cancel(event)

    async def teardown(self, event):
        await self.original.daemon.teardown(event)

    async def close(self):
        # Controller closes all three wrapped ports concurrently.
        if not hasattr(self, "_closing"):
            self._closing = asyncio.gather(self.original.sink.close(), self.original.speech.close(),
                                           self.original.daemon.close(), return_exceptions=True)
        for result in await self._closing:
            if isinstance(result, BaseException):
                raise result
