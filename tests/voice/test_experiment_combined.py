"""One installed HA owner, broker and daemon on private temporary Unix sockets."""
import asyncio
from dataclasses import replace
import json
import os
from pathlib import Path
import re
import sys
from tempfile import TemporaryDirectory
from types import SimpleNamespace as NS
from unittest.mock import AsyncMock, Mock, patch


# Run in the pinned voice environment. Only the SFU and provider are synthetic.
async def serve(root):
    from livekit.agents import APIStatusError
    from voice import house_room, profiles
    from voice.house_ports import Onset, Segment
    from voice.house_speech import HouseSpeech
    from voice_experiment import broker, contract as c
    from voice_experiment.room import Loopback

    def report(kind, value=None):
        print(json.dumps([kind, value]), flush=True)

    class Endpoint:
        def __init__(self):
            self.handlers = {}
            self.remote_participants = {}

        def on(self, name, handler):
            self.handlers[name] = handler

        async def connect(self, url, token):
            assert url == "ws://127.0.0.1:7880"
            self.name = identity.room
            if self is adapter:
                assert token == original.token
                who, sid, attrs = identity.participant, "adapter", admission.projection()
            else:
                assert token == "synthetic"
                who, sid, attrs = "service-" + str(identity.interaction_id), "service", {"role": "house-v1"}
            self.local_participant = NS(identity=who, sid=sid, attributes=attrs, metadata="",
                                        publish_data=self.publish, publish_data_track=self.announce)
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
            other.handlers["data_received"](NS(participant=self.local_participant, topic=topic, data=data))

        async def disconnect(self):
            report("disconnect", self.local_participant.sid)

    class RefusedStream:
        def synthesize(self, text, *, conn_options):
            report("synthesis", [text, conn_options.max_retry])
            return self

        def __aiter__(self):
            return self

        async def __anext__(self):
            report("429")
            raise APIStatusError("too_many_concurrent_requests", status_code=429)

        async def aclose(self):
            report("stream closed")

    class Speech(HouseSpeech):
        @classmethod
        async def open(cls, key, api_key, failed):
            nonlocal speech
            assert key == identity.interaction_id and api_key == (root / "elevenlabs-key").read_text()
            speech = cls(key, failed)
            speech._http = NS(close=AsyncMock(side_effect=lambda: report("speech closed")))
            speech._tts = None
            assert profiles.load_style() in speech.instructions
            assert speech.profile.speech == profiles.phone().speech
            assert speech.profile.speech.voice_id == "sEvGe9OwdHzYMnAxOHZM"
            speech._vad = NS(_input_ch=asyncio.Queue(), push_frame=lambda frame: None)
            speech._scribe = NS(_input_ch=asyncio.Queue(),
                                push_frame=lambda frame: report("mic", bytes(frame.data).hex()))
            return speech

        async def synthesize(self, response, text, *, continuing):
            assert continuing
            if self._tts is not None:
                async for segment in super().synthesize(response, text, continuing=continuing):
                    yield segment
                return
            report("reply", text)
            yield Segment(text, (c.Speaker(self.id, 0, 0, 16000, bytes(640), response.response_id),))

    def room(generation, grant, token):
        nonlocal original, identity, admission, adapter, service
        original, identity = grant, grant.identity
        admission = c.Admission(identity, identity.room, identity.participant, c.Approval.HOUSEHOLD)
        adapter, service = Endpoint(), Endpoint()
        return Loopback(generation, grant, token, iter([adapter, service]).__next__)

    original = identity = admission = adapter = service = speech = None
    broker.DAEMON = root / "daemon.sock"
    args = dict(clock=lambda: 1, unix_clock=lambda: 1, ha_uid=os.getuid(), daemon_uid=os.getuid())
    for bad in ("multiple", "missing"):
        try:
            broker.configured(root if bad == "multiple" else root / "absent",
                              root / ("two.json" if bad == "multiple" else "devices.json"), **args)
        except (ValueError, FileNotFoundError):
            report("blocked", bad)
        else:
            raise AssertionError(bad)
    runners = broker.configured(root, root / "devices.json", **args)
    runner, = runners.values()
    runner.factory = room
    runner.token = lambda identity: "synthetic"
    stdin = asyncio.StreamReader()
    loop = asyncio.get_running_loop()
    await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(stdin), sys.stdin)
    with patch.object(house_room, "HouseSpeech", Speech), patch.object(loop, "call_at"):
        async with await broker.listen(runners, root / "broker.sock"):
            report("listening")
            while line := await stdin.readline():
                kind, value = json.loads(line)
                if kind == "final":
                    speech._events.put_nowait(c.Final(speech.id, *value))
                elif kind == "onset":
                    speech._events.put_nowait(Onset(speech.id))
                elif kind == "refuse":
                    assert runner.busy
                    speech._tts = RefusedStream()
                elif kind == "ownership":
                    report("busy", runner.busy)
                elif kind == "lost":
                    service.handlers["disconnected"]()
                else:
                    raise AssertionError(kind)


if __name__ == "__main__":
    asyncio.run(serve(Path(sys.argv[1])))
    sys.exit(0)


from adapter_harness import FIX, REQUEST, PACKAGE
from experiment_harness import BROKER, CONNECTOR, CHECKER, EXPERIMENT
import test_adapter_r5 as wire
import test_experiment_deployment as deployment
import test_experiment_ha as ha
from custom_components import living_room_voice as component
from custom_components.living_room_voice import lifecycle, switch, sensor
from voice_experiment import diagnostics as d, contract as c
from voice_adapter.transport import DeviceProxy


DAEMON = """
import assert from 'node:assert/strict';
import { createServer } from 'node:net';
import { chmodSync, readFileSync } from 'node:fs';
import { Admissions, consume } from './daemon.ts';
import { houseDispatch, housePrestart } from './mentat/src/house-session.ts';
import { SessionTracker, createHandler } from './mentat/src/server.ts';

const root = process.argv[1];
const [device] = JSON.parse(readFileSync(root + '/devices.json'));
const admissions = new Admissions([device]);
const tracker = new SessionTracker(() => 1);
const report = (...args) => console.log(JSON.stringify(args));
const phone = {room:'android-phone', token:'test', url:'wss://phone.invalid', expires_at:'synthetic'};
let phoneSession;
const backend = {
  async prestartVoiceSession(id) { phoneSession = id; return true; },
  async [housePrestart](admission) {
    assert.equal(admission.device, device.device);
    this.warmed = admission.sessionId;
  },
  async *[houseDispatch]({admission, text}, signal) {
    assert.equal(this.warmed, admission.sessionId);
    assert.equal(admission.approval, 'household');
    assert.equal(admission.surface, 'home-assistant');
    assert.equal(admission.device, device.device);
    report('dispatch', text);
    signal.addEventListener('abort', () => report('cancel'));
    yield {kind:'textDelta', text:'Reply.'};
    if (text.includes('long story') && !text.includes('correction request')) {
      await new Promise(resolve => signal.addEventListener('abort', resolve));
    } else {
      yield {kind:'done',result:{text:'Reply.',isError:false,sessionId:admission.sessionId,
             costUsd:0,usage:{inputTokens:1,outputTokens:1,cacheReadInputTokens:0,cacheCreationInputTokens:0}}};
    }
  },
  async closeSession(id) {
    assert.ok(id.startsWith('voice-house-v1-'));
    assert.notEqual(id, phoneSession);
    report('closed', phoneSession);
  }
};
const handler = createHandler(backend, tracker, {error:assert.fail}, {issue:() => phone});
process.stdin.on('data', data => {
  if (data.toString().trim() === 'check') {
    assert.deepEqual(tracker.sessions.get(phoneSession), {lastActive:1, activeTurns:1});
    report('tracked', phoneSession);
    return;
  }
  handler({
    method:'POST', url:'/v1/voice/token', headers:{}, async *[Symbol.asyncIterator]() { yield Buffer.from('{}'); }
  }, {
    writeHead(status) {assert.equal(status, 200);},
    end(bytes) {
      assert.deepEqual(JSON.parse(bytes), phone);
      tracker.beginTurn(phoneSession);
      report('phone',phoneSession);
    },
    destroy:assert.fail
  });
});
const server = createServer(socket => consume(socket, admissions, backend, tracker));
server.listen(root + '/daemon.sock', () => {
  chmodSync(root + '/daemon.sock', 0o660);
  report('ready');
});
process.stdin.on('end', () => server.close());
"""


class Combined(ha.LivingRoom):

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.enterContext(patch.dict(deployment.preflight.SPEAKERS, {
            d.PRIMARY: dict(ip=self.cli.connected_address, interruptibleArea="Living Room")
        }, clear=True))
        self.root = root = Path(self.enterContext(TemporaryDirectory()))
        self.target = dict(satellite=self.binding.satellite, device=self.binding.device, area=self.binding.area)
        (root / "devices.json").write_text(json.dumps([self.target]))
        (root / "two.json").write_text(json.dumps([self.target] * 2))
        (root / "phone").write_bytes(deployment.PHONE)
        (root / "env").write_text(deployment.ENV)
        self.assertTrue(deployment.credentials.prepare(root, root / "phone", root / "env"))
        self.enterContext(patch.object(lifecycle, "BROKER", root / "broker.sock"))
        self.composition = json.loads(Path(os.environ["COMPOSITION"]).read_text())
        self.release = json.loads(self.composition["staged"])
        del self.hass.data[component.DOMAIN]
        entities = []

        async def load(hass, name, domain, info, config):
            self.assertEqual(domain, component.DOMAIN)
            platform = {"switch": switch, "sensor": sensor, "button": ha.button}[name]
            await platform.async_setup_platform(hass, config, entities.extend)

        with patch.object(component, "async_load_platform", load):
            self.assertTrue(self.composition["enabled"])
            await component.async_setup(self.hass, {component.DOMAIN: {}})
            await asyncio.sleep(0)
        self.control = self.hass.data[component.DOMAIN][self.cli.connected_address]
        self.control.clock = self.clock
        self.opt, self.active, *self.buttons = entities
        self.release["config"] = "a"*40  # Synthetic generation, including on dirty worktrees.
        self.enterContext(patch.multiple(d, READY=root / "ready", CURRENT=root / "current",
                                        SYSTEM=root, REVISIONS=root / "revisions", REPORT=root / "report"))
        self.enterContext(patch.object(d, "time", NS(time=lambda: 100)))
        d.REVISIONS.write_text("a"*40 + "\n" + self.release["mentat"] + "\n")
        self.observed = deployment.preflight.projection(
            d, self.release, BROKER / "voice/spoken-style.txt", device=self.target,
            firmware="2026.11.2", project="26.11.0-3", ha="2026.12.0", api="1.19",
            voice=deployment.preflight.VOICE)
        d.publish({d.PRIMARY: self.observed}, {d.PRIMARY: self.observed})
        self.enterContext(patch.object(d, "read_private", side_effect=self.private))
        with patch("grp.getgrnam", return_value=NS(gr_gid=os.getgid())), patch.object(d.os, "chown") as group:
            d.authorize()
            group.assert_called_once_with(d.READY, -1, os.getgid())
        self.log = []
        self.addAsyncCleanup(self.control.off)

    read = staticmethod(d.read_private)

    def private(self, path, owner):
        return self.read(path, os.geteuid() if path == d.CURRENT else owner)

    async def child(self, *args, **kw):
        proc = await asyncio.create_subprocess_exec(*args, stdin=asyncio.subprocess.PIPE,
                                                   stdout=asyncio.subprocess.PIPE, **kw)

        async def close():
            proc.stdin.close()
            data = await proc.stdout.read()
            self.assertEqual(await proc.wait(), 0, data)
            self.log.extend(json.loads(line) for line in data.splitlines())

        self.addAsyncCleanup(close)
        return proc

    async def expect(self, proc, kind):
        while True:
            line = await proc.stdout.readline()
            self.assertTrue(line, kind)
            event = json.loads(line)
            self.log.append(event)
            if event[0] == kind:
                return event[-1]

    async def start(self):
        self.node = await self.child(CONNECTOR / "node", "--input-type=module", "-e", DAEMON,
                                     self.root, cwd=CONNECTOR, env={})
        await self.expect(self.node, "ready")
        self.worker = await self.child(BROKER / "env/bin/python", "-BP", Path(__file__).resolve(),
                                       self.root, env={"PYTHONPATH": str(BROKER), "PYTHONNOUSERSITE": "1"})
        self.assertEqual(await self.expect(self.worker, "blocked"), "multiple")
        self.assertEqual(await self.expect(self.worker, "blocked"), "missing")
        await self.expect(self.worker, "listening")
        self.addAsyncCleanup(self.control.off)

    def send(self, kind, value=None):
        self.worker.stdin.write(json.dumps([kind, value]).encode() + b"\n")

    async def arm_live(self):
        await self.opt.async_turn_on()
        self.assertEqual(self.active.native_value, "ready")
        self.run_live = self.control.run
        self.assertIsNone(self.run_live.session.identity)
        self.assertFalse(self.opt.extra_state_attributes["capturing"])
        return self.run_live

    async def listening(self):
        await self.start()
        with patch.object(self.route, "arm", wraps=self.route.arm) as arm:
            run = await self.arm_live()
        rehearsal, actual = arm.call_args_list
        self.assertTrue(rehearsal.args[0].closed)
        self.assertIs(actual.args[0], run.session.lifecycle)
        await self.replay(REQUEST)
        await self.audio(wire.WINDOW)
        self.assertIsNone(run.session.identity)
        self.answer.set_result(FIX["verdict"])
        suffix = wire.WINDOW[1100*32:]
        received = b""
        while len(received) < len(suffix):
            received += bytes.fromhex(await self.expect(self.worker, "mic"))
        self.assertEqual(received, suffix)
        self.assertEqual(self.active.native_value, "listening")
        return run

    async def question(self, text):
        await self.listening()
        self.send("final", [0, text])
        self.assertIn(text, await self.expect(self.node, "dispatch"))
        self.assertEqual(await self.expect(self.worker, "reply"), "Reply.")
        command = await self.peer.commands.get()
        self.assertEqual(self.active.native_value, "replying")
        return command

    def playback(self, command):
        token = command.media_url.rsplit("/", 1)[1]
        socket = Mock()
        socket.get_extra_info.return_value = (self.cli.connected_address, 1234)
        app = wire.web.Application()
        app[wire.KEY_HASS] = self.hass
        request = wire.make_mocked_request("GET", "/" + token, transport=socket, app=app)
        return request, DeviceProxy(None, wire.FFmpegProxyData()).get(request, self.binding.device, token)

    async def render(self, command):
        request, playback = self.playback(command)
        await playback
        request._payload_writer.write.assert_called_once()
        self.acknowledge()
        while self.run_live.session.active or not self.run_live.session._window:
            self.assertTrue(self.control.enabled)
            await asyncio.sleep(0)

    async def finish(self, dispatches, cancels, phone=None):
        await self.opt.async_turn_off()
        self.assertEqual(self.active.native_value, "off")
        self.assertEqual(await self.expect(self.node, "closed"), phone)
        await self.expect(self.worker, "speech closed")
        kinds = [e[0] for e in self.log]
        self.assertEqual((kinds.count("dispatch"), kinds.count("cancel")), (dispatches, cancels))
        self.assertFalse(self.route.active or self.data.disconnect_callbacks)
        print("verified suffix samples", (len(wire.WINDOW)-1100*32)//2,
              "dispatches", kinds.count("dispatch"), "cancellations", kinds.count("cancel"))

    async def test_packaged_one_person_interruption(self):
        started = Mock()
        self.addCleanup(self.manager.register_handler(self.binding.device, started))
        command = await self.question("set a timer for five minutes")
        started.assert_not_called()
        self.assertFalse(self.manager.timers)
        # The ESPHome API maps ANNOUNCING to PLAYING even before the GET.
        await self.replay(wire.MediaPlayerStateResponse(
            key=4, state=wire.MediaPlayerState.PLAYING, volume=.5))
        self.assertTrue(self.control.enabled)
        await self.render(command)
        await self.finish(1, 0)
        await self.ordinary()

    async def test_packaged_pending_playback_and_phone(self):
        pending = await self.question("invent a long story")
        request, playback = self.playback(pending)
        writing = asyncio.Event()

        async def stalled_write(data):
            self.assertTrue(data.startswith(b"fLaC"))
            writing.set()
            await asyncio.Event().wait()

        request._payload_writer.write.side_effect = stalled_write
        reader = asyncio.create_task(playback)
        await writing.wait()
        self.node.stdin.write(b"phone\n")
        phone = await self.expect(self.node, "phone")
        self.assertEqual(phone, "voice-android-phone")
        self.assertTrue(self.run_live.sink.response)
        # A simultaneous second owner cannot complete even the initial handshake.
        rival = lifecycle.Channel(self.clock)
        await rival.open()
        with self.assertRaises((asyncio.IncompleteReadError, ConnectionError)):
            await c.negotiate(rival, self.run_live.generation + 1, self.clock() + 1,
                              hello=c.DeviceHello(**self.target))
        await rival.close(self.clock() + 1)
        self.send("onset")
        await self.expect(self.node, "cancel")
        with self.assertRaises(asyncio.CancelledError):
            await reader
        request.transport.abort.assert_called_once()
        self.acknowledge()
        await self.audio(b"ab"*160)
        self.assertEqual(await self.expect(self.worker, "mic"), (b"ab"*160).hex())
        self.send("final", [1, "correction request"])
        request = await self.expect(self.node, "dispatch")
        self.assertIn("correction request", request)
        previous = json.loads(request.split("\n")[-1])["previous"]
        self.assertEqual((previous["progress"], previous["audible_prefix_estimate"]), ("uncertain", ""))
        corrected = await self.peer.commands.get()
        self.assertNotEqual(corrected.media_url, pending.media_url)
        await self.render(corrected)
        await self.finish(2, 1, phone)
        row, = d.snapshot(d.REPORT, os.getuid()).attempts
        first, second = row.responses
        self.assertIsNotNone(first.cancellation)
        self.assertEqual((first.detection.clock, first.detection.group), ("host", 2))
        self.assertEqual(first.cancellation.group, 1)
        self.assertIsNone(second.detection)
        self.assertIsNone(first.audible_stop)
        self.assertEqual((first.progress, first.played_lower, first.played_upper), ("bounded", 0, 320))
        self.assertEqual(second.response, 2)


    async def test_provider_rate_refusal_restores_assist_and_preserves_phone(self):
        def check_events():
            # Child cleanup drains both pipes, including any late retries.
            kinds = [event[0] for event in self.log]
            for kind in ("phone", "dispatch", "synthesis", "429", "stream closed", "speech closed", "closed"):
                self.assertEqual(kinds.count(kind), 1, kind)
            self.assertNotIn("reply", kinds)

        self.addCleanup(check_events)
        run = await self.listening()
        self.node.stdin.write(b"phone\n")
        phone = await self.expect(self.node, "phone")
        self.assertEqual(phone, "voice-android-phone")
        self.send("refuse")
        self.send("final", [0, "invent a fable"])
        self.assertIn("invent a fable", await self.expect(self.node, "dispatch"))
        self.assertEqual(await self.expect(self.worker, "synthesis"), ["Reply.", 0])
        await self.expect(self.worker, "429")
        for _ in range(10000):
            if run.cleanup and run.cleanup.done():
                break
            await asyncio.sleep(0)
        else:
            self.fail("refusal did not automatically release the household session")
        await run.cleanup
        self.assertTrue(run.channel.writer.is_closing() and run.session.transport.closed)
        self.assertFalse(self.route.active or self.data.disconnect_callbacks or self.opt.is_on)
        self.assertFalse(self.opt.extra_state_attributes["capturing"])
        self.assertTrue(self.peer.commands.empty())
        self.assertFalse(run.sink.response)
        self.assertEqual(self.active.native_value, "off")
        self.send("ownership")
        self.assertFalse(await self.expect(self.worker, "busy"))
        self.assertEqual(await self.expect(self.node, "closed"), phone)
        self.node.stdin.write(b"check\n")
        self.assertEqual(await self.expect(self.node, "tracked"), phone)
        await self.ordinary()

    async def test_persistent_ready_and_rearm(self):
        self.assertTrue(self.composition["persistent"])
        await self.start()
        self.control.persistent = self.control.automatic = True
        # A missing generation publication cannot arm the speaker.
        publication = d.READY.read_bytes()
        d.READY.unlink()
        await self.control.resume()
        self.assertFalse(self.control.run or self.route.active)
        d.READY.write_bytes(publication)
        self.control.retry.cancel()
        self.control.retry = None
        await self.control.resume()
        run = self.control.run
        self.assertEqual(self.active.native_value, "ready")
        self.assertIsNone(run.timer)
        self.clock.advance(3600)
        run.check_health()
        self.assertTrue(self.opt.extra_state_attributes["standby_verified"])
        self.assertFalse(d.REPORT.exists() or self.route.claimed or run.session.identity)
        self.preflight()
        await self.replay(REQUEST)
        await self.audio(wire.WINDOW)
        self.assertFalse(d.REPORT.exists())
        self.answer.set_result(FIX["verdict"])
        await self.expect(self.worker, "mic")
        self.assertFalse(self.opt.extra_state_attributes["standby_verified"])
        await self.replay(wire.VoiceAssistantRequest(start=False))
        await self.route.cleanup
        await run.cleanup
        self.assertTrue(self.control.retry)
        self.control.retry.cancel()
        self.control.retry = None
        await self.control.resume()
        self.assertEqual(self.active.native_value, "ready")
        self.assertGreater(self.control.run.generation, run.generation)
        self.assertIsNone(self.control.run.session.identity)
        self.assertFalse(self.route.claimed)
        self.assertEqual(len(d.snapshot(d.REPORT, os.getuid()).attempts), 1)
        await self.opt.async_turn_off()
        await self.control.resume()
        self.assertFalse(self.control.run or self.route.active or self.control.retry)

    async def test_loss_expiry_restart_and_verified_restore(self):
        await self.start()
        self.pipeline.language = "fr"
        await self.opt.async_turn_on()
        self.assertEqual(self.active.native_value, "unavailable")
        self.pipeline.language = "en"
        for fault in ("expiry", "mute", "restart", "opt-out", "loss"):
            run = await self.arm_live()
            if fault == "expiry":
                self.clock.advance(120)
                run.check_health()
            elif fault == "mute":
                self.hass.states.async_set(self.mute.entity_id, "on")
                await asyncio.sleep(0)
                await self.route.cleanup
                self.assertTrue(self.hass.states.is_state(self.mute.entity_id, "on"))
                self.hass.states.async_set(self.mute.entity_id, "off")  # operator double
            elif fault == "restart":
                await component.async_setup(self.hass, {component.DOMAIN: {}})
            elif fault == "opt-out":
                await self.opt.async_turn_off()
            else:
                self.answer.set_result(FIX["verdict"])
                await self.replay(REQUEST)
                await self.audio(wire.WINDOW)
                await self.expect(self.worker, "mic")
                self.send("lost")
                await self.expect(self.worker, "speech closed")
                while not run.cleanup:
                    await asyncio.sleep(0)
            await run.cleanup
            self.assertTrue(run.channel.writer.is_closing() and run.session.transport.closed)
            self.assertFalse(self.route.active or self.data.disconnect_callbacks or self.opt.is_on)
            self.assertFalse(self.opt.extra_state_attributes["capturing"])
            if fault != "loss":
                self.assertIsNone(run.session.identity)
            print(fault, "released", self.active.native_value)
        await self.ordinary()
        self.cli.switch_command.assert_not_called()

    async def test_feedback_and_read_only_handoff(self):
        from test_experiment_reports import check
        self.assertEqual(d.running(100), self.observed)
        await self.question("invent a long story")
        await self.opt.async_turn_off()
        await self.expect(self.node, "cancel")
        await self.expect(self.node, "closed")
        await self.buttons[0].async_press()
        await self.buttons[0].async_press()
        row, = d.snapshot(d.REPORT, os.getuid()).attempts
        conditions = dict(background="quiet", trial="correction", pair=1,
                          position="seat", tv_level=0)
        d.collector(opted_in=True).review(row.sequence, **conditions)
        original = row
        row, = d.snapshot(d.REPORT, os.getuid()).attempts
        self.assertEqual(row, replace(original, **conditions))
        self.assertEqual(row.feedback, ("missed-opening",))
        self.assertTrue(row.restored and row.verified_owner)
        self.assertEqual(row.deployment, self.observed)
        self.assertEqual(d.REPORT.stat().st_mode & 0o777, 0o600)
        data = d.REPORT.read_bytes()
        for private in (b"long story", b"Reply.", self.binding.device.encode(), deployment.SPEECH.encode()):
            self.assertNotIn(private, data)
        d.CURRENT.unlink()
        for name in ("R8", "experimental-R10"):
            outcome, reasons = check.read(name, 100, d.REPORT, os.getuid(), d.running)
            self.assertEqual((outcome, reasons), ("pending", ["private report or preflight unavailable"]))
            self.assertEqual(data, d.REPORT.read_bytes())
            self.assertFalse(d.CURRENT.exists())
            print(name, "private snapshot unchanged, missing evidence", outcome)

    def preflight(self):
        p = deployment.preflight
        entries = [dict(entry_id=name, domain=name, data=fields) for name, fields in {
            "esphome": self.entry.data, "voice_support": dict(host="127.0.0.1", port=10900),
            "mentat": dict(base_url="http://127.0.0.1:8484"), "elevenlabs": {},
        }.items()]
        entries[-1]["options"] = dict(voice=p.VOICE)
        pipeline = dict(vars(self.pipeline), tts_language="en-US", stt_language="en")
        controls = [self.sat.entity_id, self.sat.get_pipeline_entity(0), self.sat.get_pipeline_entity(1)]
        registry = [dict(entity_id=k, unique_id=self.entities.async_get(k).unique_id,
                         config_entry_id="esphome", device_id=self.binding.device) for k in controls]
        registry.extend(dict(entity_id=k, config_entry_id=v) for k, v in
                        (("stt", "elevenlabs"), ("tts", "elevenlabs"), ("conversation", "mentat")))
        registry.extend(dict(entity_id=k, options={"conversation": {"should_expose": False}})
                        for k in ("cover.garage_door", "script.garage_phone_approval"))
        states = [dict(entity_id=k, state=self.hass.states.get(k).state, attributes={}) for k in controls]
        states.append(dict(entity_id="switch.living_room_interruptible_voice", state=self.opt.state,
                           attributes=dict(self.opt.extra_state_attributes, friendly_name=self.opt.name)))
        device = dict(id=self.binding.device, area_id=self.binding.area, config_entries=["esphome"],
                      sw_version="26.11.0-3 (ESPHome 2026.11.2)")
        api = {
            "config/area_registry/list": [dict(area_id=self.binding.area, name="Living Room")],
            "config/device_registry/list": [device], "config/entity_registry/list": registry,
            "get_states": states, "config_entries/get": [dict(e, state="loaded") for e in entries],
            "get_config": dict(version="2026.12.0"),
            "assist_satellite/get_configuration": dict(active_wake_words=self.sat._satellite_config.active_wake_words),
            "assist_pipeline/pipeline/list": dict(preferred_pipeline="english", pipelines=[pipeline]),
        }
        observations = {}
        check = p.observe_ha(lambda kind, **kw: api[kind], entries, [self.target], True, observations)
        self.ha_checks = check
        self.assertTrue(all(check.values()), check)
        self.assertEqual(observations[d.PRIMARY]["voice"], "sEvGe9OwdHzYMnAxOHZM")
        self.assertEqual(observations[d.PRIMARY]["device"], self.target)
        print("Synthetic packaged preflight", check, "English Assist selectors",
              [self.hass.states.get(k).state for k in controls[1:]], "Mentat first, Mike Mills", observations[d.PRIMARY]["voice"])
        return observations

    async def test_running_default_allowlist_and_secrets(self):
        config = self.composition
        baseline = json.loads(config["baseline"])
        self.assertFalse(baseline["enable"])
        self.assertTrue(config["enabled"] and self.release["enable"])
        for field in ("settings", "firewall", "openFirewall", "phone", "mentat", "claude", "packages"):
            self.assertEqual(baseline[field], self.release[field])
        settings = self.release["settings"]
        self.assertEqual((settings["bind_addresses"], settings["port"]), (["127.0.0.1"], 7880))
        self.assertEqual(settings["rtc"]["interfaces"]["includes"], ["tailscale0"])
        self.assertFalse(self.release["openFirewall"])
        self.assertFalse(self.opt.is_on)
        with self.assertRaises(PermissionError):
            d.begin_trial(NS(**dict(self.target, area="other")))
        await self.opt.async_update()
        self.assertEqual(self.active.native_value, "off")
        observations = self.preflight()
        self.assertFalse(self.route.active or self.route.claimed or d.REPORT.exists())
        self.support.async_start_run.assert_not_awaited()
        self.assertTrue(config["binary"].endswith("-claude-code-cli-2.1.354"))
        units = deployment.Deployment.units if hasattr(deployment.Deployment, "units") else {
            k: u["text"] for k, u in deployment.units()["units"].items()}
        for output in config["services"]:
            service, = Path(output).glob("*.service")
            self.assertEqual(service.read_text(), units[service.name])
        daemon = Path(re.search(r"^ExecStart=(\S+)", units["mentatd.service"], re.M).group(1))
        self.assertIn("exec " + str(CONNECTOR / "bin/voice-daemon-connector"), daemon.read_text())
        self.assertIn("MENTAT_MODEL=claude-opus-5-6", units["mentatd.service"])
        self.assertIn("MENTAT_VOICE_MODEL=claude-opus-5-6", units["mentatd.service"])
        self.assertIn("MENTAT_LISTEN=127.0.0.1:8484", units["mentatd.service"])
        self.assertIn("MENTAT_CLAUDE_BIN=" + config["binary"] + "/bin/claude", units["mentatd.service"])
        self.assertIn(str((BROKER / "env").resolve()) + "/bin/python", units["mentat-voice.service"])
        self.assertIn(str(BROKER) + "/env/bin/python -BP -m voice_experiment.broker", units["voice-broker.service"])
        self.assertNotIn("EnvironmentFile=", units["home-assistant.service"])
        self.assertNotIn("MENTAT_VOICE_TTS_VOICE=", units["mentat-voice.service"])
        unit = (Path(config["unit"]) / "home-assistant.service").read_text()
        self.assertEqual(unit, units["home-assistant.service"])
        self.assertIn(config["python"], unit)
        self.assertIn(str((PACKAGE / "ha").resolve()) + "/bin/hass", unit)
        script = Path(re.search(r"^ExecStartPre=(\S+)", unit, re.M).group(1))
        pre = script.read_text()
        yaml = Path(re.search(r"(/nix/store/\S+-configuration.yaml)", pre).group(1))
        self.assertIn("living_room_voice", yaml.read_text())
        for component_path in config["components"]:
            self.assertIn(component_path, pre)
        from custom_components import mentat
        self.assertTrue(Path(mentat.__file__).resolve().is_relative_to(
            next(p for p in config["components"] if "-mentat-" in p)))
        self.assertEqual(Path(component.__file__).resolve().parents[2], EXPERIMENT)
        for name in ("voice-results", "voice-deployment"):
            path, = [Path(p) / "bin" / name for p in config["commands"] if p.endswith("-" + name)]
            self.assertIn(str(CHECKER), path.read_text())
        phone = Path(baseline["phone"]).parent
        style = (phone / "spoken-style.txt").read_bytes()
        self.assertTrue(style.strip())
        for other in (BROKER / "voice", CONNECTOR / "mentat/voice"):
            self.assertEqual((other / "spoken-style.txt").read_bytes(), style)
        print("Shared spoken style, household-only authority, independent phone, LiveKit unchanged", settings)
        self.scan(units, script, yaml, phone, daemon)
        await self.start()
        self.verify_running(baseline, observations)
        print("Default off, switch.living_room_interruptible_voice, allowlist=1, no capture, recovery verified")
        # A valid peer with a foreign binding gets no Joined and no provider.
        other = lifecycle.Channel(self.clock)
        await other.open()
        await c.negotiate(other, 1, 5, hello=c.DeviceHello(**self.target))
        self.assertEqual((await other.receive(1, 5)).message, c.Health(True, True))
        await other.send(c.Envelope(1, c.Start(c.ApprovedStart.WAKE, **dict(self.target, device="other"))), 5)
        with self.assertRaises(asyncio.IncompleteReadError):
            await other.receive(1, 5)
        await other.close(5)
        self.sat._async_unsubscribe_voice_assistant()
        self.cli.connected_address = "172.31.0.84"
        await self.subscribe()
        await self.opt.async_turn_on()
        self.assertFalse(self.opt.is_on)
        self.assertEqual(self.active.native_value, "unavailable")
        await self.ordinary()

    def verify_running(self, baseline, observed):
        """Feed external host observations to the packaged, read-only CLI."""
        import test_experiment_capacity as metadata
        p = deployment.preflight
        root = self.root
        active = root / "release.json"
        active.write_text(json.dumps(self.release))
        (root / "token").write_text("synthetic")
        (root / "settings").write_text(json.dumps(self.release["settings"]))
        good = root / "backup"
        manifest = good / "etc/living-room-voice/release.json"
        manifest.parent.mkdir(parents=True)
        manifest.write_text(json.dumps(baseline))
        (good / "bin").mkdir()
        (good / "bin/switch-to-configuration").touch()
        credentials = root / "root/run/credentials"
        credentials.mkdir(parents=True)
        (credentials / "voice-broker.service").symlink_to(root)
        live = credentials / "livekit.service"
        live.mkdir()
        (live / "livekit-secrets").symlink_to(root / "keys")
        paths = {"/run/living-room-keys": root, "/run/agenix/livekit-keys": root / "phone"}
        processes = {
            "mentatd": (str(CONNECTOR / "mentat/src/main.ts").encode(),
                        {b"MENTAT_CLAUDE_BIN": self.release["claude"].encode(),
                         b"MENTAT_MODEL": b"claude-opus-5-6", b"MENTAT_VOICE_MODEL": b"claude-opus-5-6"}),
            "home-assistant": (b"hass", {b"PYTHONPATH": self.composition["python"].encode()}),
            "livekit": (b"--config=" + bytes(root / "settings"), {}),
            "voice-broker": (b"broker", {b"PYTHONPATH": bytes(BROKER)}),
            "mentat-voice": (self.release["phone"].encode(),
                             {b"ELEVENLABS_API_KEY": deployment.SPEECH.encode()}),
        }
        front = {"Handlers": {"/": {"Proxy": "http://127.0.0.1:7880"}}}
        commands = {"ss": "LISTEN 0 128 127.0.0.1:7880", "systemctl": "active",
                    "tailscale": json.dumps({"Web": {"ultraviolet.tail82223.ts.net:7443": front}})}

        def registry(token, devices, enabled, values):
            self.assertEqual((token, devices, enabled), ("synthetic", [self.target], True))
            values.update(observed)
            return self.ha_checks

        def reply():
            if provider.return_value.request.call_args.args[1] == metadata.ACCOUNT:
                return metadata.response(metadata.CREATOR, account_status)
            return metadata.voice(current=current, maximum=capacity)

        current = "1"
        before = d.CURRENT.read_bytes(), d.READY.read_bytes()
        with (patch.multiple(p, ETC=root, ACTIVE=active, GOOD=good, CURRENT=d.CURRENT,
                             HA=Path(component.__file__).parents[2], RUNTIME=root,
                             Path=lambda path: paths.get(str(path), Path(path)),
                             authenticated=registry, proc_dir=lambda unit: root,
                             process=processes.__getitem__, publisher=lambda: d,
                             run=lambda name, *args: commands[name], report_permissions=lambda: True),
              patch.object(p.http.client, "HTTPSConnection") as provider,
              patch.object(sys, "argv", ["voice-deployment", "verify"])):
            provider.return_value.getresponse.side_effect = reply
            for key in (b"MENTAT_MODEL", b"MENTAT_VOICE_MODEL"):
                with patch.dict(processes["mentatd"][1], {key: b"claude-opus-5-5"}):
                    self.assertFalse(p.status(self.release, False, {})["models"])
            for capacity, code in (("3", 0), (None, 1), ("2", 1)):
                print("Synthetic read-only preflight, provider maximum", capacity, "in use 1")
                self.assertEqual(p.command(), code)
                self.assertEqual((d.CURRENT.read_bytes(), d.READY.read_bytes()), before)
            self.assertEqual(provider.return_value.request.call_count, 3)
            provider.return_value.request.assert_called_with(
                "GET", "/v1/voices/" + p.VOICE, headers={"xi-api-key": deployment.SPEECH.encode()})
            sys.argv[1] = "preflight"
            capacity = "3"
            with patch("grp.getgrnam", return_value=NS(gr_gid=os.getgid())), patch.object(d.os, "chown"):
                self.assertEqual(p.command(), 0)
            self.assertTrue(d.READY.exists())
            self.assertEqual(d.running(100), self.observed)
            capacity = "1"
            self.assertEqual(p.command(), 1)
            self.assertFalse(d.READY.exists())
            with self.assertRaises(FileNotFoundError):
                d.running(100)

            current = capacity = None
            sys.argv[1] = "verify"
            for account_status, code in ((200, 0), (503, 1), (429, 1)):
                self.assertEqual(p.command(), code)
                self.assertFalse(d.READY.exists())
                self.assertFalse(d.CURRENT.exists())

            sys.argv[1] = "preflight"
            account_status = 200
            with patch("grp.getgrnam", return_value=NS(gr_gid=os.getgid())), patch.object(d.os, "chown"):
                self.assertEqual(p.command(), 0)
            self.assertTrue(d.READY.exists())
            self.assertEqual(d.running(100), self.observed)
            account_status = 429
            self.assertEqual(p.command(), 1)
            self.assertFalse(d.READY.exists())
            self.assertFalse(d.CURRENT.exists())
            with self.assertRaises(FileNotFoundError):
                d.running(100)

    def scan(self, units, script, yaml, phone, daemon):
        secrets = [(self.root / name).read_bytes() for name in c.CREDENTIALS]
        secrets += [deployment.PHONE.split()[1], b"unrelatedSentinel", b"private-test-only"]
        assignment = re.compile(rb'(?:ELEVENLABS_API_KEY|LIVEKIT_API_SECRET|HA_MCP_TOKEN|OPENAI_API_KEY)\s*=\s*["\x27]?[\w/+.-]{16,}')
        def leak(data):
            return any(s in data for s in secrets) or bool(assignment.search(data))
        self.assertTrue(all(leak(v) for v in secrets))
        self.assertTrue(leak(b"ELEVENLABS_API_KEY=" + b"a"*32))
        self.assertFalse(leak(b"LoadCredential=elevenlabs-key:/run/living-room-keys/elevenlabs-key"))
        files = {script, yaml, daemon, Path(os.environ["COMPOSITION"])}
        for root in (PACKAGE, BROKER, CONNECTOR, CHECKER, phone, Path("tests/voice/fixtures"),
                     (BROKER / "voice").resolve().parent / "test/fixtures",
                     *map(Path, self.composition["components"] + self.composition["commands"])):
            files.update(path for path in root.rglob("*") if path.is_file())
        matches = [path for path in files if leak(path.read_bytes())]
        matches.extend(name for name, text in units.items() if leak(text.encode()))
        self.assertEqual(matches, [])
        print("Nix outputs and public fixtures", len(files), "files", len(units), "units",
              len(matches), "secret matches, positive and negative controls passed")


def load_tests(loader, tests, pattern):
    # The inherited HA cases run in the focused suite with their own port doubles.
    import unittest
    return unittest.TestSuite(Combined(name) for name in vars(Combined) if name.startswith("test_"))
