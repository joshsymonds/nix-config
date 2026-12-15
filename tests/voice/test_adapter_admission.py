import asyncio
from dataclasses import replace
from functools import partial
from types import SimpleNamespace as NS
import unittest
from unittest.mock import AsyncMock, Mock, patch

from aioesphomeapi import APIClient
from aioesphomeapi.api_pb2 import VoiceAssistantAudio, VoiceAssistantRequest
from aioesphomeapi.model import SwitchInfo, SwitchState, VoiceAssistantEventType as Event
from homeassistant.components.esphome import assist_satellite
from homeassistant.components.voice_support.client import WakeWordAccepted, WakeWordRejected
from voice.house_rooms import ApprovedStart
from voice_adapter import admission as ha
from voice_adapter.ports import Binding, Disabled, Limits, Mic, Owner

from adapter_harness import API, DEVICE, REQUEST, Offline


class AdmissionTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.offline = Offline()
        self.clock = self.offline.clock
        self.effects = self.offline.effects
        self.enterContext(patch.object(asyncio.get_running_loop(), "call_at"))
        self.track = self.enterContext(patch.object(ha, "async_track_state_change_event"))
        self.enterContext(patch.object(ha.voice_support, "async_verifies_wake_word", return_value=True))
        self.device = NS(id="device", area_id="living", connections={("mac", DEVICE.mac_address)})
        self.entity = NS(domain="assist_satellite", entity_id="assist_satellite.unit",
                         area_id=None, config_entry_id="entry", device_id="device", disabled=False)
        self.enterContext(patch.object(ha.dr, "async_get"))
        self.enterContext(patch.object(ha.dr, "async_entries_for_config_entry", return_value=[self.device]))
        registry = self.enterContext(patch.object(ha.er, "async_get")).return_value
        registry.async_get_entity_id.return_value = "switch.mute"
        self.enterContext(patch.object(ha.er, "async_entries_for_device", return_value=[self.entity]))
        self.support = NS(url="http://127.0.0.1:10900")
        self.hass = Mock(data={ha.voice_support.DATA_CLIENT: self.support})
        self.hass.states.is_state.side_effect = lambda key, value: (
            (key, value) in {("switch.mute", "off"), (self.entity.entity_id, "idle")})
        self.cli = Mock(connected_address="172.31.0.83", is_connected=True, api_version=API,
                        noise_psk="synthetic")
        self.config = NS(active_wake_words=["hey_google"],
                         available_wake_words=[NS(id="hey_google", wake_word="Hey Google")])
        self.cli.get_voice_assistant_configuration = AsyncMock(return_value=self.config)
        self.cli.subscribe_voice_assistant.side_effect = partial(APIClient.subscribe_voice_assistant, self.cli)
        self.cli._create_background_task.side_effect = asyncio.create_task
        conn = self.cli._get_connection.return_value = self.cli._connection
        self.handlers = {}

        def register(fn, kinds):
            self.handlers[kinds[0]] = fn
            return Mock()

        conn.add_message_callback.side_effect = register
        self.data = NS(client=self.cli, api_version=API, device_info=DEVICE, available=True,
                       stale_state=set(), main_device_entry_id="device", assist_pipeline_state=False,
                       disconnect_callbacks=set(), info={SwitchInfo: {(0, 1): SwitchInfo(name="Mute")}},
                       state={SwitchState: {(0, 1): SwitchState()}})
        self.entry = Mock(state=ha.ConfigEntryState.LOADED, entry_id="entry", runtime_data=self.data,
                          unique_id=DEVICE.mac_address,
                          data=dict(host="172.31.0.83", port=6053, noise_psk="synthetic"))
        self.hass.config_entries.async_entries.return_value = [self.entry]
        self.sat = await self.satellite()
        self.hass.data[ha.DATA_COMPONENT] = Mock(get_entity=Mock(return_value=self.sat))
        self.routes = []
        ha.install(self.sat, self.routes.append, enabled=True)
        self.sat._async_subscribe_voice_assistant()
        self.route, = self.routes
        self.binding = Binding(self.hass, self.entity.entity_id, "device", "living", "entry",
                               DEVICE.mac_address, self.cli, self.sat._unsubscribe_voice_assistant,
                               API, DEVICE, 1)
        self.commands = []
        self.frames = []
        self.limits = Limits()

    async def satellite(self):
        entities = []
        await assist_satellite.async_setup_entry(self.hass, self.entry, entities.extend)
        sat, = entities
        sat.hass, sat.entity_id = self.hass, self.entity.entity_id
        sat._device_can_send_wake_word_audio = True
        sat._satellite_config.active_wake_words = ["hey_google"]
        return sat

    def arm(self, verifier=None):
        self.a = ha.Admission(self.binding, verifier or self.offline, self.clock, self.limits)
        self.life = ha.Lifecycle(self.a, self.offline.handback)
        self.route.arm(self.life, self.accept, self.feed)
        self.binding = replace(self.binding, generation=self.binding.generation + 1)

    async def accept(self, command, deadline):
        self.commands.append(command)
        grant = self.offline.rooms.issue(command.start, self.binding.satellite, "device", "living")
        await self.offline.connect(grant, None, command.generation, deadline)
        await self.offline.join(self.offline.rooms, grant, None, command.generation, deadline)
        self.interaction = grant.identity.interaction_id
        if command.suffix:
            await self.feed(command.generation, command.suffix, deadline)

    async def feed(self, generation, chunk, deadline):
        await self.offline.mic(Mic(self.interaction, len(self.frames), self.effects["mic_samples"],
                                   16000, chunk), deadline)
        self.frames.append(chunk)

    async def request(self, msg=REQUEST):
        self.handlers[VoiceAssistantRequest](msg)
        await asyncio.sleep(0)

    async def audio(self, data):
        for i in range(0, len(data), 3200):
            self.handlers[VoiceAssistantAudio](VoiceAssistantAudio(data=data[i:i+3200], data2=b"raw"))
        await asyncio.sleep(0)
        await asyncio.sleep(0)

    async def closed(self):
        await self.route.cleanup
        self.assertFalse(self.route.failed)
        self.assertFalse(self.route.active)
        self.assertFalse(self.data.disconnect_callbacks or self.a._buffer or self.route.prefix)
        self.assertIsNone(self.route.queue)

    async def test_pinned_single_owner_and_off_route(self):
        with self.assertRaises(Disabled):
            ha.install(self.sat, self.routes.append, enabled=True)
        with self.assertRaises(Disabled):
            self.sat._async_subscribe_voice_assistant()
        self.cli.subscribe_voice_assistant.assert_called_once()
        callbacks = self.cli.subscribe_voice_assistant.call_args.kwargs
        self.assertTrue(callbacks["wake_word_audio"])
        self.assertEqual(callbacks["handle_announcement_finished"], self.sat.handle_announcement_finished)
        for target, attr, bad in [
            (self.device, "area_id", "other"), (self.entity, "device_id", "other"),
            (self.entry, "unique_id", "other"), (self.data, "available", False),
            (self.data, "device_info", replace(DEVICE, project_version="foreign")),
            (self.cli, "api_version", ha.APIVersion(1, 18)), (self.cli, "noise_psk", None),
            (self.support, "url", "http://remote"), (self.data, "client", Mock()),
            (self.sat, "_unsubscribe_voice_assistant", Mock()),
            (self.hass.config_entries.async_entries, "return_value", [self.entry, self.entry]),
        ]:
            with self.subTest(attr=attr), patch.object(target, attr, bad), self.assertRaises(Disabled):
                self.arm()
        with patch.object(type(self.sat), "handle_pipeline_start", new_callable=AsyncMock) as ordinary:
            ordinary.return_value = 0
            await self.request()
            ordinary.assert_awaited_once()
            for enabled, host in [(False, "172.31.0.83"), (True, "172.31.0.84")]:
                self.cli.connected_address = host
                other = await self.satellite()
                ha.install(other, self.routes.append, enabled=enabled)
                other._async_subscribe_voice_assistant()
                self.assertEqual(self.routes, [self.route])
                self.assertIs(self.cli.subscribe_voice_assistant.call_args.kwargs["handle_start"], ordinary)
        self.assertFalse(self.effects)

    async def test_verdict_matrix_zero_room_and_provider_audio(self):
        good = WakeWordAccepted(1100, True)
        cases = [None, WakeWordRejected("no"), WakeWordAccepted(1100),
                 NS(wake_word_audio_ms=1100, hey_google_verified=True),
                 WakeWordAccepted(1100, 1), *(WakeWordAccepted(ms, True)
                 for ms in (False, True, 0, -1, 1801, "1", 1.5)), good, good]
        for index, verdict in enumerate(cases):
            async def verify(binding, processed, deadline):
                if index == len(cases) - 2:
                    self.clock.advance(self.limits.startup)
                return verdict

            self.arm(NS(verify=verify))
            await self.request()
            await self.audio(bytes(57600))
            await self.closed()
        self.config.active_wake_words = []
        self.arm()
        await self.request()
        await self.audio(bytes(57600))
        await self.closed()
        self.arm()
        await self.request(VoiceAssistantRequest(start=True, wake_word_phrase="foreign"))
        await self.closed()
        self.assertEqual(self.effects["handback"], len(cases) + 2)
        counts = {key: self.effects[key] for key in ("issue", "connect", "join", "mic_samples")}
        self.assertFalse(any(counts.values()))
        self.assertTrue(self.sat._audio_queue.empty())
        print("rejections", self.effects["handback"], "room and provider counters", counts)

    async def test_boundary_suffix_exactly_once(self):
        pcm = bytes(range(256)) * 230
        gate = asyncio.Future()
        async def verdict():
            return await gate

        run = NS(async_wake_word=verdict, async_close=AsyncMock(), wake_word_timed_out=False)
        with patch.object(ha.voice_support, "async_start_run", return_value=run) as local:
            self.arm(ha.LocalVerifier())
            await self.request()
            await self.audio(pcm[:57600])
            await self.audio(pcm[57600:])
            self.assertFalse(self.effects)
            gate.set_result(WakeWordAccepted(1101, True))
            await asyncio.sleep(0)
            await self.audio(bytes(64))
            _, request, source = local.await_args.args
            self.assertEqual((request.wake_word_phrase, request.wake_word_audio_ms), ("Hey Google", 1500))
            self.assertTrue([part async for part in source] == [pcm[:57600]])
            run.async_close.assert_awaited_once()
        command, = self.commands
        self.assertEqual(command.first_sample, 17616)
        self.assertTrue(command.suffix == pcm[35232:])
        self.assertTrue(b"".join(self.frames) == pcm[35232:] + bytes(64))
        self.assertEqual(self.effects["issue"], 1)
        self.cli.send_voice_assistant_event.assert_any_call(Event.VOICE_ASSISTANT_STT_START, {})
        await self.request(VoiceAssistantRequest(start=False))
        await self.closed()
        self.cli.send_voice_assistant_timer_event.assert_not_called()
        print("first retained sample", command.first_sample, "provider samples", self.effects["mic_samples"])

    async def test_physical_start_excludes_alarm_and_followup(self):
        blank = VoiceAssistantRequest(start=True)
        for owner in (Owner.ALARM, Owner.RESPONSE, Owner.ANNOUNCEMENT):
            self.arm()
            self.route.button(owner, intentional=True)
            await self.closed()
        self.arm()
        await self.request(blank)
        await self.closed()
        self.arm()
        self.route.button(Owner.IDLE, intentional=True)
        await self.request(VoiceAssistantRequest(start=True, conversation_id="continued"))
        await self.closed()
        self.arm()
        self.route.button(Owner.IDLE, intentional=True)
        receipt = self.route.physical
        await self.request(blank)
        await self.audio(bytes(64))
        await self.request(VoiceAssistantRequest(start=False))
        await self.closed()
        self.arm()
        with self.assertRaises(Disabled):
            await self.a.start(self.route.generation, None, b"", receipt, 5)
        await self.life.stop(self.route.generation, 2)
        command, = self.commands
        self.assertEqual((command.start, command.first_sample), (ApprovedStart.PHYSICAL, 0))
        self.assertEqual(self.effects["verification"], 0)
        self.assertEqual(self.effects["mic_samples"], 32)
        print("physical first retained sample", command.first_sample, "samples", self.effects["mic_samples"])

    async def test_mute_disconnect_and_rebind_fence_verification(self):
        self.limits = Limits(pre_roll_bytes=57602)
        for cause in ("mute", "disconnect", "rebind", "overflow", "area"):
            pending = asyncio.Future()

            async def verify(binding, processed, deadline):
                try:
                    await pending
                except asyncio.CancelledError:
                    self.effects["cancelled"] += 1
                return WakeWordAccepted(1100, True)

            self.arm(NS(verify=verify))
            await self.request()
            await self.audio(bytes(57600))
            task = self.route.task
            self.assertFalse(task.done())
            if cause == "mute":
                self.track.call_args.args[2](NS(data={"new_state": NS(state="on")}))
            elif cause == "disconnect":
                next(iter(self.data.disconnect_callbacks))()
            elif cause == "rebind":
                await self.life.rebind(self.route.generation, self.binding, 50)
                self.assertTrue(self.life.admission.current(self.binding.generation))
            elif cause == "overflow":
                await self.audio(bytes(4))
            else:
                self.device.area_id = "other"
                pending.set_result(None)
            await task
            if cause != "rebind":
                await self.closed()
            await self.audio(bytes(4))
            self.assertTrue(self.sat._audio_queue.empty())
        self.device.area_id = "living"
        self.arm()
        await self.request()
        stale = self.route
        self.sat._async_unsubscribe_voice_assistant()
        await self.closed()
        self.sat._async_subscribe_voice_assistant()
        self.route = self.routes[-1]
        self.assertIsNot(stale, self.route)
        self.binding = replace(self.binding, owner=self.sat._unsubscribe_voice_assistant)
        self.arm()
        await stale.audio(bytes(32))
        await stale.stop(True)
        self.assertTrue(self.route.active)
        await self.request()
        self.hass.loop.call_later.call_args.args[1]()
        await self.closed()
        self.assertEqual(self.effects["cancelled"], 4)
        self.assertEqual(self.effects["handback"], 7)
        self.assertFalse(self.commands or self.frames)
        self.assertEqual(self.offline.effects["issue"], 0)
        print("bounded cleanup", self.limits.cleanup, "seconds, handbacks", self.effects["handback"],
              "cancelled verifications", self.effects["cancelled"])
