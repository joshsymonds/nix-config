"""Synthetic household interactions. No device, network or wall-clock input."""

import asyncio
from types import SimpleNamespace
import unittest
from uuid import UUID

from homeassistant.core import Context
from voice.house_contract import Admission, Approval, Route, Routing
from voice.house_rooms import ApprovedStart, Participant
from voice_adapter import create_adapter
from voice_adapter.ports import (
    Binding, Cancel, Command, Decision, Disabled, Final, Limits, Local, Mic,
    Progress, Speaker, Teardown, Turn,
)
from voice_adapter.session import LiveKitRoom, Session

from adapter_harness import API, DEVICE, Offline


class Ports(Offline):
    def __init__(self):
        super().__init__()
        self.binding = Binding(object(), "sat", "device", "area", "entry", "mac",
                               object(), lambda: None, API, DEVICE, 7)
        self.valid = True
        self.frames = []
        self.events = []
        self.results = []
        self.command = Command(7, ApprovedStart.WAKE, 3, bytes(6))
        self.turn = Turn("en", "conversation", Context())
        self.window = None
        self.session = Session(self.binding, self, self, self, self, self.rooms,
                               self, self, self.clock, Limits(frame_bytes=4))

    def current(self, generation):
        return self.valid and generation == 7

    def invalidate(self, generation):
        self.valid = False

    async def connect(self, grant, callbacks, generation, deadline):
        self.original = grant
        await super().connect(grant, callbacks, generation, deadline)

    async def join(self, rooms, grant, callbacks, generation, deadline):
        self.before_join = len(self.frames)
        self.registry = rooms
        self.grant = grant
        await super().join(rooms, grant, callbacks, generation, deadline)

    async def mic(self, frame, deadline):
        self.frames.append(frame)
        await super().mic(frame, deadline)

    async def decide(self, *args):
        if len(args) == 4:
            generation, final, turn, deadline = args
            return await self.local(self.binding, turn, final, deadline)
        self.results.append(args[:2])
        return await super().decide(*args)

    def followup(self, generation, reply, deadline):
        return self.window

    async def speaker(self, generation, frame, deadline):
        await self.sink.write(frame, deadline)

    async def cancel(self, generation, event, deadline):
        return await self.sink.flush(event, deadline)

    async def send(self, event, deadline):
        self.events.append(event)
        await super().send(event, deadline)

    async def close(self, *args):
        if len(args) == 2:
            self.effects["transport_close"] += 1
        else:
            await super().close(*args)

    async def start(self):
        await self.session.start(self.command, 5)
        self.key = self.grant.identity.interaction_id
        return self

    async def final(self, n=0, status=Local.UNHANDLED):
        self.decision = Decision(status, "again?")
        await self.callbacks.final(7, Final(self.key, n, "synthetic"), self.turn)


class Connection:
    def __init__(self, ports):
        self.handlers = {}
        self.remote_participants = {}
        self.ports = ports

    def on(self, name, handler):
        self.handlers[name] = handler

    def off(self, name, handler):
        self.handlers.pop(name)

    async def connect(self, url, token):
        self.url, self.token = url, token
        identity = self.ports.session.identity
        self.name = identity.room
        trusted = Admission(identity, self.name, identity.participant, Approval.HOUSEHOLD)
        peer = Participant(identity.participant, self.ports.sid, trusted.projection())
        self.ports.peers = [peer]
        self.local_participant = SimpleNamespace(**vars(peer))

    async def disconnect(self):
        self.ports.effects["disconnect"] += 1


class Sessions(unittest.IsolatedAsyncioTestCase):
    async def test_verified_grant_precedes_first_mic(self):
        p = await Ports().start()
        self.assertIs(p.rooms, p.registry)
        self.assertIs(p.original, p.grant)
        i = p.grant.identity
        self.assertEqual((i.satellite, i.device, i.area), ("sat", "device", "area"))
        self.assertEqual(p.before_join, 0)
        self.assertEqual(p.frames, [Mic(p.key, 0, 0, 16000, bytes(4)),
                                    Mic(p.key, 1, 2, 16000, bytes(2))])
        with self.assertRaises(ValueError):
            p.rooms.admit(i.room, p.grant.token, p.peers)
        await p.session.handback(7, 2)

        for failure in ("expired", "invalidated", "unapproved"):
            p = Ports()
            if failure == "expired":
                async def late(*args):
                    p.clock.advance(61)
                    await Ports.join(p, *args)
                p.join = late
            elif failure == "invalidated":
                p.valid = False
            else:
                p.command = Command(7, "wake", 0, bytes(2))
            with self.assertRaises((ValueError, Disabled)):
                await p.start()
            self.assertFalse(p.frames)
            if failure != "expired":
                self.assertEqual(p.effects["connect"], 0)

    async def test_foreign_member_and_stale_response_close(self):
        for fault in ("attributes", "sender", "generation", "response", "gap", "foreign"):
            p = await Ports().start()
            await p.final()
            if fault == "attributes":
                p.peers[0].attributes["area"] = "other"
            if fault == "sender":
                p.sid = "other"
            frame = Speaker(UUID(int=4) if fault == "foreign" else p.key,
                            int(fault == "gap"), 0, 16000, bytes(2),
                            UUID(int=2 if fault == "response" else 1))
            with self.assertRaises((Disabled, ValueError)):
                await p.callbacks.speaker(6 if fault == "generation" else 7, frame)
            self.assertEqual(p.effects["writes"], 0)
            self.assertEqual(p.effects["close"], 1)

    async def test_correction_cancels_one_response_and_keeps_input(self):
        p = await Ports().start()
        await p.final()
        old = Speaker(p.key, 0, 0, 16000, bytes(4), UUID(int=1))
        await p.callbacks.speaker(7, old)
        flushing, resume = asyncio.Event(), asyncio.Event()

        async def delayed(*args):
            flushing.set()
            await resume.wait()
            return await Ports.cancel(p, *args)

        p.cancel = delayed
        correction = asyncio.create_task(p.final(1))
        entered = asyncio.create_task(flushing.wait())
        await asyncio.wait((entered, correction), return_when=asyncio.FIRST_COMPLETED)
        self.assertTrue(flushing.is_set())
        await p.session.microphone(7, b"ab")
        self.assertEqual(p.frames[-1], Mic(p.key, 2, 3, 16000, b"ab"))
        resume.set()
        await correction
        self.assertEqual(p.events, [Cancel(p.key, UUID(int=1)),
                                    Progress(p.key, UUID(int=1), None)])
        p.sink.release()
        self.assertEqual(p.effects["rendered"], 0)
        new = Speaker(p.key, 0, 0, 16000, bytes(2), UUID(int=2))
        await p.callbacks.speaker(7, new)
        p.sink.release()
        self.assertEqual(p.effects["rendered"], 1)
        self.assertEqual(p.effects["flushes"], 1)
        self.assertEqual([f.utterance for f, _ in p.results], [0, 1])
        self.assertEqual(p.effects["issue"], 1)
        with self.assertRaises(Disabled):
            await p.callbacks.speaker(7, old)

    async def test_uncertain_decision_and_teardown_are_once_only(self):
        for status in (Local.UNCERTAIN, Routing(UUID(int=1), Route.DELEGATE)):
            p = await Ports().start()
            await p.final(status=status)
            self.assertIs(p.results[0][1].status, Local.UNCERTAIN)
            with self.assertRaises(Disabled):
                await p.final()
            await p.callbacks.teardown(7, Teardown(p.key))
            await p.session.handback(7, 1)
            for effect in ("local", "decisions", "Teardown", "close",
                           "transport_close", "handback"):
                self.assertEqual(p.effects[effect], 1)
            self.assertEqual(p.effects["dispatch"], 0)
            self.assertFalse(p.valid)

        p = await Ports().start()
        p.window = 4
        await p.final(status=Local.HANDLED)
        await p.final(1)
        self.assertEqual((p.effects["issue"], p.effects["dispatch"]), (1, 1))
        await p.session.handback(7, 2)

    async def test_lost_flush_reports_unknown_and_releases(self):
        p = await Ports().start()
        await p.final()

        async def lost(generation, cancel, deadline):
            p.clock.advance(2)
            raise TimeoutError

        p.cancel = lost
        with self.assertRaises(ExceptionGroup):
            await p.callbacks.cancel(7, Cancel(p.key, UUID(int=1)))
        self.assertEqual(p.events, [Progress(p.key, UUID(int=1), None), Teardown(p.key)])
        self.assertEqual(p.effects["transport_close"], 1)

    async def test_pending_decision_superseded_and_duplicate_rejected(self):
        p = await Ports().start()
        entered, resume = asyncio.Event(), asyncio.Event()

        async def local(binding, turn, final, deadline):
            if final.utterance == 0:
                entered.set()
                await resume.wait()
            return Decision(Local.UNHANDLED)

        p.local = local
        pending = asyncio.create_task(p.final())
        await entered.wait()
        asyncio.get_running_loop().call_soon(resume.set)
        await p.final(1)
        await pending
        self.assertEqual([f.utterance for f, _ in p.results], [1])
        with self.assertRaises(Disabled):
            await p.final(1)
        self.assertEqual(p.effects["dispatch"], 1)

    async def test_independent_session_and_default_off(self):
        p = Ports()
        args = dict(binding=p.binding, clock=p.clock, verifier=p, services=p,
                    rooms=p.rooms, room=p, worker=p, sink=p.sink)
        self.assertIsNone(create_adapter(**args))
        for key in args:
            with self.assertRaises(Disabled):
                create_adapter(enabled=True, **(args | {key: None}))
        self.assertFalse(p.effects)
        connection = Connection(p)
        p.session.room = LiveKitRoom(connection)
        await p.start()
        self.assertEqual(connection.url, "ws://127.0.0.1:7880")
        self.assertTrue(connection.token == p.grant.token)
        other = await Ports().start()
        self.assertNotEqual(p.key, other.key)
        connection.handlers["participant_connected"](object())
        with self.assertRaises(Disabled):
            await p.session.microphone(7, bytes(2))
        self.assertFalse(connection.handlers)
        self.assertEqual(p.effects["disconnect"], 1)
        await other.session.microphone(7, bytes(2))
        self.assertEqual(other.effects["mic_samples"], 4)
        other.clock.advance(15)
        other.session.expire()
        with self.assertRaises(Disabled):
            await other.session.microphone(7, bytes(2))
        await other.session.handback(7, 17)
        self.assertEqual(other.effects["handback"], 1)
