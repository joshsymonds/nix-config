"""Exercise both installed interpreters over a Unix socket pair."""
import asyncio
import json
import os
import socket
import sys
from types import SimpleNamespace as NS
import unittest
from unittest.mock import AsyncMock, Mock, patch
from uuid import UUID


def clock():
    return 10


async def broker_side():
    from voice import house_room
    from voice.house_ports import Onset, Segment
    from voice.house_speech import HouseSpeech
    from voice_experiment import broker, contract as c
    from voice_experiment.room import Loopback

    def report(tag, value=None):
        print(json.dumps([tag, value]), flush=True)

    class SDK:
        def __init__(self):
            self.handlers = {}
            self.remote_participants = {}

        def on(self, event, callback):
            self.handlers[event] = callback

        async def connect(self, url, token):
            assert url == "ws://127.0.0.1:7880"
            self.name = identity.room
            if self is service:
                assert token == "service-token"
                who, sid, attrs = "service-" + str(identity.interaction_id), "service", {"role": "house-v1"}
            else:
                assert token == original.token
                who, sid, attrs = identity.participant, "adapter", admission.projection()
            self.local_participant = NS(identity=who, sid=sid, attributes=attrs,
                                        metadata="", publish_data=self.publish, publish_data_track=self.announce)
            if self is adapter:
                for src, dst in ((adapter, service), (service, adapter)):
                    dst.remote_participants[src.local_participant.identity] = src.local_participant

        async def announce(self, *, name):
            assert self is adapter and name == "house-v1"
            self.announcing = True
            service.handlers["participant_connected"](self.local_participant)
            return NS(unpublish=self.unpublish)

        async def unpublish(self):
            self.announcing = False

        async def publish(self, data, *, topic, reliable, destination_identities):
            assert adapter.announcing is False
            other = service if self is adapter else adapter
            assert reliable and destination_identities == [other.local_participant.identity]
            sender = self.local_participant
            if self is service and type(c.decode(data, 1).message) is c.Speaker:
                report("speaker_packet")
            if forged:
                sender = NS(**{**vars(sender), "sid": "forged"})
            other.handlers["data_received"](NS(data=data, topic=topic, participant=sender))

        async def disconnect(self):
            report("disconnect", self.local_participant.sid)

    class Speech(HouseSpeech):
        @classmethod
        async def open(cls, key, api_key, failed):
            nonlocal speech
            assert api_key == "provider" and key == identity.interaction_id
            speech = cls(key, failed)
            speech._vad = NS(_input_ch=asyncio.Queue(), push_frame=lambda frame: None)
            speech._scribe = NS(_input_ch=asyncio.Queue(),
                                push_frame=lambda frame: report("mic", bytes(frame.data).hex()))
            return speech

        async def synthesize(self, response, text, *, continuing):
            assert continuing
            report("synthesis", text)
            if text == "Story.":
                for start, end, piece in ((0, 2, "Opening."), (2, 122, " Unheard ending.")):
                    yield Segment(piece, tuple(c.Speaker(self.id, n, n*320, 16000, bytes(640),
                                                        response.response_id) for n in range(start, end)))
                return
            yield Segment(text, tuple(c.Speaker(self.id, n, n*320, 16000, bytes(640),
                                                response.response_id) for n in range(2)))

        async def cancel(self, event):
            report("synthesis_stop", str(event.response_id))
            await super().cancel(event)

        async def close(self):
            self._closed = True
            report("speech_closed")

    class Writer:
        def write(self, data):
            nonlocal dispatch
            message = json.loads(data)
            if message["kind"] == "dispatch":
                dispatch = message
                report("dispatch", message)
            else:
                report(message["kind"], message.get("responseId"))

        async def drain(self):
            return

        def close(self):
            report("daemon_closed")

        async def wait_closed(self):
            return

    def factory(generation, grant, token):
        nonlocal original, identity, admission
        original = grant
        identity = grant.identity
        admission = c.Admission(identity, identity.room, identity.participant, c.Approval.HOUSEHOLD)
        return Loopback(generation, grant, token, iter([adapter, service]).__next__)

    async def open_worker(rooms, grant, observed, **kwargs):
        assert grant is original and rooms is runner.rooms
        worker = await broker.open_household_worker(rooms, grant, observed, **kwargs)
        try:
            rooms.admit(identity.room, grant.token, observed.peers)
        except ValueError:
            report("consumed", observed.sender_sid)
        else:
            raise AssertionError("reused grant")
        return worker

    async def connector(trusted, generation, uid):
        assert trusted == admission and generation == 1 and uid == 123
        return backend, Writer()

    async def commands():
        nonlocal forged
        while line := await stdin.readline():
            op, value = json.loads(line)
            if op == "final":
                speech._events.put_nowait(c.Final(speech.id, *value))
            elif op == "onset":
                speech._events.put_nowait(Onset(speech.id))
            elif op == "cold":
                # The SDK does not consume queued frames until the socket opens.
                queue = speech._scribe._input_ch
                for _ in range(100):
                    queue.put_nowait(None)
                size = queue.qsize

                def first_check():
                    queue.qsize = size
                    loop.call_soon(queue.get_nowait)
                    return size()

                queue.qsize = first_check
                report("cold")
            elif op == "forge":
                forged = True
                report("forged")
            elif op == "extra":
                service.handlers["participant_connected"](NS(identity="other"))
            elif op == "backend":
                event = dict(kind="event", interactionId=dispatch["interactionId"],
                             responseId=dispatch["responseId"], event=value)
                backend.feed_data(json.dumps(event).encode()+b"\n")
            else:
                raise AssertionError(op)

    original = identity = admission = speech = dispatch = None
    forged = False
    adapter, service = SDK(), SDK()
    backend, stdin = asyncio.StreamReader(), asyncio.StreamReader()
    loop = asyncio.get_running_loop()
    await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(stdin), sys.stdin)
    reader, writer = await asyncio.open_unix_connection(sock=socket.socket(fileno=int(sys.argv[1])))
    runner = broker.Broker(key="issuer", secret=b"s"*32, api_key="provider", clock=clock,
                           unix_clock=clock, binding=("sat", "device", "area"),
                           eligible=lambda a: a == admission, daemon_uid=123, ha_uid=os.getuid(),
                           timing=lambda t: report("detection", t.response) if t.detection else report("timing"), factory=factory,
                           new_id=iter(UUID(int=i) for i in range(1, 10)).__next__,
                           worker_factory=open_worker, connector=connector)
    runner.token = lambda i: "service-token"
    with patch.object(house_room, "HouseSpeech", Speech):
        async with asyncio.TaskGroup() as group:
            task = group.create_task(commands())
            try:
                await runner.accept(reader, writer, 1, 100)
            finally:
                task.cancel()
    report("closed")


if __name__ == "__main__":
    asyncio.run(broker_side())
else:
    from experiment_harness import BROKER
    from voice_adapter import Session, Routing, Transport, admission, ports
    from voice_experiment import bridge, contract as c


class Interaction(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        a, b = socket.socketpair()
        self.process = await asyncio.create_subprocess_exec(
            BROKER / "env/bin/python", "-B", "-P", __file__, str(b.fileno()),
            pass_fds=(b.fileno(),), stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
            env={"PYTHONPATH": str(BROKER), "PYTHONNOUSERSITE": "1"})
        b.close()
        self.addAsyncCleanup(self.cleanup)
        reader, writer = await asyncio.open_unix_connection(sock=a)
        channel = c.UnixChannel(reader, writer, os.getuid(), clock)
        send = channel.send
        self.followup = asyncio.Event()

        async def observe(frame, deadline):
            await send(frame, deadline)
            if type(frame.message) is c.Complete:
                self.followup.set()

        channel.send = observe
        self.events = []
        self.context = ports.Turn("en", "conversation", object())
        self.turn = Mock(return_value=self.context)
        self.timing = Mock()
        pair = bridge.connect(channel, 1, clock, object(), turn=self.turn, timing=self.timing)
        self.port = pair.worker
        config = NS(active_wake_words=["hey_google"],
                    available_wake_words=[NS(id="hey_google", wake_word="Hey Google")])
        client = NS(_connection=object(), get_voice_assistant_configuration=AsyncMock(return_value=config))
        self.binding = NS(generation=1, satellite="sat", device="device", area="area",
                          client=client, hass=NS(data={}))
        self.enterContext(patch.object(admission, "_check", return_value=(None, None, None)))
        self.services = NS(owner=lambda b: ports.Owner.IDLE, area_busy=lambda b: False,
                           local=AsyncMock(return_value=ports.Decision(c.Local.UNHANDLED)),
                           handback=AsyncMock(), restore=AsyncMock())
        self.entered, self.release, self.flushed = asyncio.Event(), asyncio.Event(), asyncio.Event()
        self.frames, self.count = [], None

        async def write(frame, deadline):
            self.frames.append(frame)
            self.entered.set()
            await self.release.wait()

        async def flush(cancel, deadline):
            self.flushed.set()
            return c.Progress(cancel.interaction_id, cancel.response_id, self.count)

        self.sink = NS(write=write, flush=AsyncMock(side_effect=flush))
        limits = ports.Limits()
        self.verifier = NS(verify=AsyncMock())
        self.admission = admission.Admission(self.binding, self.verifier, clock, limits)
        routing = Routing(self.binding, self.services, clock, limits)
        transport = Transport(self.binding, self.sink, self.services, clock, limits, None)
        self.session = Session(self.binding, self.admission, transport, routing, self.services,
                               pair.room, pair.room, pair.worker, clock, limits)
        self.enterContext(patch.object(asyncio.get_running_loop(), "call_at"))

    async def cleanup(self):
        if hasattr(self, "session") and not self.port.closed:
            await self.session.handback(1, 12)
        self.process.stdin.close()
        data = await self.process.stdout.read()
        self.assertEqual(await self.process.wait(), 0, data)

    async def begin(self, suffix=bytes(160)):
        boundary = 57600 - len(suffix)
        self.verifier.verify.return_value = admission.WakeWordAccepted(boundary//32, True)
        command = await self.admission.start(1, "Hey Google", b"x"*boundary+suffix, None, 15)
        self.assertEqual(command.first_sample, boundary//2)
        await self.session.start(command, 15)
        with self.assertRaises(ports.Disabled):
            self.admission.consume(command)
        self.key = self.session.identity.interaction_id

    def command(self, op, value=None):
        self.process.stdin.write(json.dumps([op, value]).encode()+b"\n")

    async def expect(self, tag):
        while True:
            for idx, (kind, value) in enumerate(self.events):
                if kind == tag:
                    self.events.pop(idx)
                    return value
            line = await self.process.stdout.readline()
            self.assertTrue(line, (tag, self.events))
            self.events.append(json.loads(line))

    async def dispatch(self):
        self.command("final", [0, "test"])
        return await self.expect("dispatch")

    async def speak(self):
        await self.dispatch()
        self.command("backend", dict(kind="text_delta", text="Reply."))
        await self.expect("synthesis")
        await self.entered.wait()

    async def test_original_grant_and_observed_sender(self):
        await self.begin()
        self.assertEqual(await self.expect("consumed"), self.port.sender_sid())
        self.assertEqual(len(self.port.participants()), 1)
        self.assertFalse(hasattr(self.port.joined, "token"))
        await self.expect("mic")
        self.command("forge")
        await self.expect("forged")
        await self.session.microphone(1, bytes(160))
        await self.expect("closed")
        self.assertFalse(any(kind == "mic" for kind, value in self.events))

    async def test_verified_suffix_reframing(self):
        data = bytes(range(256))*21
        await self.begin(data[:4160])
        for lo, hi in ((4160, 4162), (4162, 4300), (4300, 4940), (4940, len(data))):
            await self.session.microphone(1, data[lo:hi])
        forwarded = b""
        for _ in range(self.port.sequence):
            frame = bytes.fromhex(await self.expect("mic"))
            self.assertTrue(160 <= len(frame) <= 640)
            forwarded += frame
        self.assertEqual(data, forwarded)
        print(f"input samples={len(data)//2} forwarded samples={len(forwarded)//2}")

    async def test_cold_recognizer_resumes_without_losing_audio(self):
        await self.begin()
        await self.expect("mic")
        self.command("cold")
        await self.expect("cold")
        packet = bytes(range(160))
        await self.session.microphone(1, packet)
        self.assertEqual(await self.expect("mic"), packet.hex())

    async def test_final_decision_and_response_identity(self):
        await self.begin()
        result = await self.dispatch()
        self.assertEqual(str(self.session.active.response_id), result["responseId"])
        self.services.local.assert_awaited_once()
        self.assertIs(self.services.local.await_args.args[1], self.context)
        self.turn.assert_called_once_with(self.key, 0)
        self.command("onset")
        self.assertEqual(await self.expect("cancel"), result["responseId"])
        self.assertEqual(await self.expect("synthesis_stop"), result["responseId"])
        self.services.local.return_value = ports.Decision(c.Local.HANDLED, "Done.")
        self.release.set()
        self.command("final", [1, "local"])
        self.assertEqual(await self.expect("synthesis"), "Done.")
        await self.followup.wait()
        self.assertEqual(len(self.frames), 2)
        self.assertIsNone(self.session.active)
        self.assertEqual(self.session._window, 25)
        self.services.local.return_value = ports.Decision(c.Local.UNCERTAIN)
        self.command("final", [2, "uncertain"])
        await self.expect("closed")
        self.assertFalse(any(kind == "dispatch" for kind, value in self.events))

    async def test_onset_during_pending_write_keeps_correction(self):
        await self.begin()
        await self.speak()
        self.command("onset")
        self.assertEqual(await self.expect("detection"), 1)
        await self.flushed.wait()
        await self.session.microphone(1, b"ab"*80)
        await self.expect("mic")
        self.assertEqual(await self.expect("mic"), (b"ab"*80).hex())
        self.command("final", [1, "correction"])
        second = await self.expect("dispatch")
        self.assertIn("correction", second["request"]["text"])
        self.assertEqual(len(self.frames), 1)
        self.assertFalse(self.session.transport.closed)
        self.assertNotEqual(str(self.frames[0].response_id), second["responseId"])
        self.count = 640
        self.release.set()
        self.command("backend", dict(kind="text_delta", text="Corrected."))
        self.command("backend", dict(kind="done", done=dict(
            text="Corrected.", session_id="test", is_error=False, cost_usd=0, input_tokens=1,
            output_tokens=1, cache_read_input_tokens=0, cache_creation_input_tokens=0)))
        await self.followup.wait()
        timing = self.timing.call_args.args[0]
        self.assertEqual((timing.progress, timing.played_lower, timing.played_upper),
                         ("confirmed", 640, 640))
        self.command("final", [2, "follow up"])
        self.assertIn("follow up", (await self.expect("dispatch"))["request"]["text"])
        self.followup.clear()
        self.command("backend", dict(kind="text_delta", text="Again."))
        self.command("backend", dict(kind="done", done=dict(
            text="Again.", session_id="test", is_error=False, cost_usd=0, input_tokens=1,
            output_tokens=1, cache_read_input_tokens=0, cache_creation_input_tokens=0)))
        await asyncio.wait_for(self.followup.wait(), 2)
        self.command("final", [3, "another turn"])
        third = await asyncio.wait_for(self.expect("dispatch"), 2)
        self.assertIn("another turn", third["request"]["text"])

    async def test_paced_credits_are_separate_from_playback_confirmation(self):
        await self.begin()
        await self.dispatch()
        self.release.set()
        self.command("backend", dict(kind="text_delta", text="Story."))
        # With eight credits, at least 110 writes must have completed.
        for _ in range(118):
            await self.expect("speaker_packet")
        self.command("onset")
        await self.flushed.wait()
        self.command("final", [1, "go on"])
        text = (await self.expect("dispatch"))["request"]["text"]
        previous = json.loads(text.split("\n")[-1])["previous"]
        self.assertEqual(previous["progress"], "uncertain")
        self.assertEqual(previous["audible_prefix_estimate"], "")
        self.assertEqual(previous["unconfirmed_earlier_audio"], "Opening.")
        self.assertNotIn("Unheard ending", text)

    async def test_unknown_progress_and_no_replay(self):
        await self.begin()
        await self.dispatch()
        self.command("backend", dict(kind="tool_start", tool="switch"))
        self.command("backend", dict(kind="tool_result", tool="switch", content="ok", is_error=False))
        self.command("backend", dict(kind="tool_start", tool="second"))
        self.command("backend", dict(kind="text_delta", text="Reply."))
        await self.entered.wait()
        self.command("onset")
        await self.flushed.wait()
        self.command("final", [1, "stop"])
        next_request = (await self.expect("dispatch"))["request"]["text"]
        previous = json.loads(next_request.split("\n")[-1])["previous"]
        self.assertEqual([a["status"] for a in previous["actions"]], ["completed", "uncertain"])
        self.assertEqual(previous["progress"], "uncertain")
        self.assertEqual(previous["audible_prefix_estimate"], "")
        timing = self.timing.call_args.args[0]
        self.assertEqual((timing.response, timing.progress, timing.played_lower, timing.played_upper),
                         (1, "bounded", 0, 320))
        self.assertEqual(timing.flush.us, 0)
        self.assertIsNone(timing.audible_stop)
        self.assertEqual(self.services.local.await_count, 2)
        self.assertFalse(any(kind == "dispatch" for kind, value in self.events))

    async def test_teardown_keeps_phone_independent(self):
        await self.begin()
        await self.speak()
        self.command("extra")
        await self.expect("closed")
        self.assertIn(["speaker_packet", None], self.events)
        self.assertCountEqual([v for k, v in self.events if k == "disconnect"], ["adapter", "service"])
        self.assertIn(["speech_closed", None], self.events)
        self.assertIn(["daemon_closed", None], self.events)
        await self.flushed.wait()
        await self.session.handback(1, 12)
        self.services.handback.assert_awaited_once_with(self.binding, 12)
        self.assertTrue(self.session.transport.closed)
