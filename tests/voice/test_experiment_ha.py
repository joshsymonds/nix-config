"""Installed HA hooks and real adapter, private broker replaced at the port."""
import asyncio
from dataclasses import replace
from functools import partial
from pathlib import Path
from types import SimpleNamespace as NS
from unittest.mock import AsyncMock, Mock, patch

import yaml
from aioesphomeapi import APIClient, build_device_unique_id
from aioesphomeapi.api_pb2 import EventResponse, MediaPlayerStateResponse, VoiceAssistantRequest
from aioesphomeapi.model import EventInfo, MediaPlayerEntityState, MediaPlayerState, SwitchInfo
from homeassistant import config_entries
from homeassistant.components.assist_pipeline.runtime import KEY_ASSIST_PIPELINE
from homeassistant.components.esphome import assist_satellite, ffmpeg_proxy
from homeassistant.util import slugify

from adapter_harness import FIX, REQUEST, Offline
from test_adapter_transport import Peer
from test_adapter_r5 import Assembly, WINDOW, ha
import test_adapter_r6
from custom_components import living_room_voice as component
from custom_components.living_room_voice import button, lifecycle, sensor, switch
from voice_adapter.ports import Local, Owner
from voice_adapter.transport import DeviceProxy
from voice_experiment.bridge import SessionPorts
from voice_experiment.contract import Activity, DeviceHello, Envelope, Health, WINDOW_SECONDS


class Broker:
    def __init__(self, clock):
        self.sent = []
        self.closed = False

    async def open(self):
        self.messages = iter((None, Health(True, True)))

    def connected(self):
        return not self.closed

    async def send(self, frame, deadline):
        self.sent.append(frame)

    async def receive(self, generation, deadline):
        return Envelope(generation, next(self.messages) or self.sent[-1].message)

    async def close(self, deadline):
        self.closed = True


class LivingRoom(Assembly):
    async def attach(self, entry, entity_id):
        entities = []
        await assist_satellite.async_setup_entry(self.hass, entry, entities.extend)
        sat, = entities
        sat.hass, sat.entity_id = self.hass, entity_id
        sat._satellite_config.active_wake_words = ["hey_google"]
        entry.runtime_data.async_register_assist_satellite_set_wake_words_callback = Mock()
        with patch.object(assist_satellite.EsphomeAssistEntity, "async_added_to_hass", AsyncMock()), \
                patch.object(ha.voice_support, "async_on_wake_words_changed"), \
                patch.object(sat, "_update_satellite_config", AsyncMock()), \
                patch.object(sat, "_update_tts_format"):
            await sat.async_added_to_hass()
        return sat

    async def subscribe(self):
        self.sat = await self.attach(self.entry, self.binding.satellite)
        self.hass.data[ha.DATA_COMPONENT] = Mock(get_entity=Mock(return_value=self.sat))

    async def asyncSetUp(self):
        await super().asyncSetUp()
        # Extra production rooms must not add controls to this single-room fixture.
        self.enterContext(patch.dict(ha.SPEAKERS, {self.cli.connected_address: "Living Room"}, clear=True))
        self.route = self.hass.data[ha.route_key(self.cli.connected_address)]
        self.data.info[EventInfo] = {(0, 42): EventInfo(name="Button press")}
        for suffix in ("pipeline", "pipeline_2"):
            selector = self.entities.async_get_or_create(
                "select", "esphome", f"{self.binding.mac}-{suffix}", device_id=self.binding.device)
            self.hass.states.async_set(selector.entity_id, "English")
        self.pipeline = NS(name="English", language="en", id="english", stt_engine="stt",
                           tts_engine="tts", conversation_engine="conversation")
        self.hass.data[KEY_ASSIST_PIPELINE] = NS(pipeline_store=NS(data={"english": self.pipeline}))
        self.enterContext(patch.object(assist_satellite.stt, "async_get_speech_to_text_engine", return_value=None))
        self.connect = Mock(side_effect=lambda c, g, clock, run: SessionPorts(g, self.io, self.io))
        self.control = lifecycle.Controller(self.hass, self.clock, Broker, self.connect,
                                            address=self.cli.connected_address)
        self.hass.data[component.DOMAIN] = {self.control.address: self.control}
        self.addAsyncCleanup(self.control.off)
        self.answer = asyncio.Future()

    async def enable(self):
        await self.control.on()
        self.assertEqual(self.control.activity, Activity.READY)
        run = self.control.run
        self.session, self.g, self.sink = run.session, run.generation, run.sink
        self.turn = run.turn
        return run

    async def approved(self):
        run = await self.enable()
        self.answer.set_result(FIX["verdict"])
        await self.replay(REQUEST)
        await self.audio(WINDOW)
        self.key = self.session.identity.interaction_id
        return run

    async def test_two_speakers_share_ha_and_teardown_independently(self):
        # Two encrypted API clients and two real HA registry entries in one hass.
        address, mac = "192.0.2.45", "02:00:00:00:00:02"
        self.enterContext(patch.dict(ha.SPEAKERS, {address: "Kitchen"}))
        entry = config_entries.ConfigEntry(
            domain="esphome", data=dict(host=address, port=6053, noise_psk="synthetic"),
            title="Kitchen", version=1, minor_version=1, options={}, source="user",
            unique_id=mac, discovery_keys={}, subentries_data=[])
        self.hass.config_entries._entries[entry.entry_id] = entry
        area = lifecycle.area_registry.async_get(self.hass).async_create("Kitchen")
        device = ha.dr.async_get(self.hass).async_get_or_create(
            config_entry_id=entry.entry_id, identifiers={("esphome", "kitchen")},
            connections={("mac", mac)}, name="Kitchen", suggested_area=area.name)
        sat_id = self.entities.async_get_or_create(
            "assist_satellite", "esphome", "kitchen", device_id=device.id,
            config_entry=entry).entity_id
        self.hass.states.async_set(sat_id, "idle")
        mute = self.entities.async_get_or_create(
            "switch", "esphome", build_device_unique_id(mac, SwitchInfo(name="Mute")),
            device_id=device.id)
        self.hass.states.async_set(mute.entity_id, "off")
        for suffix in ("pipeline", "pipeline_2"):
            selector = self.entities.async_get_or_create(
                "select", "esphome", f"{mac}-{suffix}", device_id=device.id)
            self.hass.states.async_set(selector.entity_id, "English")
        peer = Peer()
        peer.connected_address = address
        cli = Mock(connected_address=address, is_connected=True, _connection=peer,
                   api_version=self.cli.api_version, noise_psk="synthetic")
        cli._get_connection.return_value = peer
        cli._create_background_task.side_effect = asyncio.create_task
        cli.subscribe_voice_assistant.side_effect = partial(APIClient.subscribe_voice_assistant, cli)
        cli.get_voice_assistant_configuration = AsyncMock(
            return_value=self.cli.get_voice_assistant_configuration.return_value)
        data = NS(**vars(self.data))
        data.client, data.main_device_entry_id, data.disconnect_callbacks = cli, device.id, set()
        data.device_info = replace(self.data.device_info, mac_address=mac)
        data.state = {key: dict(states) for key, states in self.data.state.items()}
        second = Mock(state=ha.ConfigEntryState.LOADED, entry_id=entry.entry_id,
                      runtime_data=data, unique_id=mac, data=entry.data)
        self.hass.config_entries.async_entries.return_value = [self.entry, second]
        sat = await self.attach(second, sat_id)
        self.hass.data[ha.DATA_COMPONENT].get_entity.side_effect = {
            self.sat.entity_id: self.sat, sat_id: sat}.get
        del self.hass.data[component.DOMAIN]
        with patch.object(component, "async_load_platform", AsyncMock()):
            await component.async_setup(self.hass, {component.DOMAIN: {}})
            await asyncio.sleep(0)
        controls = self.hass.data[component.DOMAIN]
        first, other = controls[self.control.address], controls[address]
        for controller in controls.values():
            self.addAsyncCleanup(controller.off)
            controller.channel = Broker
            io = Offline()
            controller.connect = lambda c, g, clock, run, io=io: SessionPorts(g, io, io)
        entities = []
        await switch.async_setup_platform(self.hass, {}, entities.extend)
        self.assertEqual({entity.name for entity in entities},
                         {"Kitchen Interruptible Voice", "Living Room Interruptible Voice"})
        await asyncio.gather(first.on(), other.on())
        self.assertEqual((first.activity, other.activity), (Activity.READY, Activity.READY))
        self.assertEqual(first.run.binding.device, self.binding.device)
        self.assertEqual((other.run.binding.device, other.run.binding.area), (device.id, area.id))
        self.assertNotEqual(first.run.turn.conversation_id, other.run.turn.conversation_id)
        self.assertNotEqual(first.run.channel.sent, other.run.channel.sent)
        await other.off()
        sat._async_unsubscribe_voice_assistant()
        self.assertNotIn(other.key, self.hass.data)
        self.assertTrue(first.run.route._owned() and first.run.route.active)
        self.assertTrue(first.run.session.admission.current(first.generation))
        self.assertFalse(data.disconnect_callbacks)

    async def test_popup_switch_and_feedback(self):
        entities = []
        for platform in (switch, sensor, button):
            await platform.async_setup_platform(self.hass, {}, entities.extend)
        opt, active, *outcomes = entities
        ids = ["switch." + slugify(opt.name), "sensor." + slugify(active.name)]
        self.assertEqual(ids, ["switch.living_room_interruptible_voice",
                               "sensor.living_room_interruptible_voice_active"])
        cards = yaml.safe_load(Path("home-assistant/dashboards/popup-content/living-room.yaml").read_text())["cards"]
        controls = cards[0]["entities"]
        self.assertEqual([controls[0], controls[1]["entity"]], ids)
        self.assertEqual(controls[2]["tap_action"]["perform_action"], "switch.turn_off")
        self.assertFalse(opt.is_on)
        await opt.async_turn_on()
        self.assertTrue(opt.is_on)
        self.assertEqual(active.native_value, "ready")
        recorder = self.hass.data["living_room_voice.recorder"] = Mock()
        for entity, card in zip(outcomes, cards[2]["cards"], strict=True):
            self.assertEqual(card["entity"], "button." + slugify(entity.name))
            await entity.async_press()
        self.assertEqual([c.args[1] for c in recorder.feedback.call_args_list],
                         ["missed-opening", "false-cut", "late-stop"])
        await opt.async_turn_off()
        self.assertEqual(active.native_value, "off")
        print(*ids, WINDOW_SECONDS, "seconds")

    async def test_single_owner_off_and_other_room(self):
        with patch.object(ffmpeg_proxy.ffmpeg, "get_ffmpeg_manager"):
            self.hass.http = Mock()
            ffmpeg_proxy.async_setup(self.hass)
            self.assertIsInstance(self.hass.http.register_view.call_args.args[0], DeviceProxy)
        await self.ordinary()
        self.sat._async_unsubscribe_voice_assistant()
        self.cli.connected_address = "172.31.0.84"
        await self.subscribe()
        await self.control.on()
        self.assertNotIn(self.control.key, self.hass.data)
        self.assertEqual(self.control.activity, Activity.UNAVAILABLE)
        self.assertEqual(sum(VoiceAssistantRequest in types for _, types in self.peer.handlers), 1)
        await self.ordinary()
        self.connect.assert_not_called()

    async def test_rehearsal_before_verified_audio(self):
        self.pipeline.language = "fr"
        await self.control.on()
        self.connect.assert_not_called()
        self.pipeline.language = "en"
        with patch.object(self.route, "arm", wraps=self.route.arm) as arm:
            run = await self.enable()
        probe, live = arm.call_args_list
        self.assertTrue(probe.args[0].closed)
        self.assertIs(live.args[0], self.session.lifecycle)
        hello = DeviceHello(satellite=self.binding.satellite, device=self.binding.device,
                            area=self.binding.area)
        self.assertEqual(run.channel.sent, [Envelope(self.g, hello)])
        self.assertEqual(self.cli.get_voice_assistant_configuration.await_count, 2)
        self.assertEqual(self.route.generation, self.g)
        await self.replay(REQUEST)
        await self.audio(WINDOW)
        self.assertFalse(self.frames or self.session.identity)
        self.answer.set_result(FIX["verdict"])
        await asyncio.sleep(0)
        await asyncio.sleep(0)
        self.assertEqual(self.control.activity, Activity.LISTENING)
        self.assertEqual(b"".join(f.pcm_s16le for f in self.frames), WINDOW[1100 * 32:])

    async def test_button_mute_alarm_and_local_media(self):
        event = EventResponse(key=42, event_type="double_press")
        run = await self.enable()
        player = self.data.state[MediaPlayerEntityState]
        idle = player[0, 4]
        player[0, 4] = MediaPlayerEntityState(state=MediaPlayerState.ANNOUNCING)
        self.assertIs(run.owner(run.binding), Owner.ANNOUNCEMENT)
        await self.replay(event)
        await self.control.off()
        self.assertFalse(self.frames)
        self.assertTrue(self.peer.commands.empty())
        player[0, 4] = idle
        await self.enable()
        await self.replay(event)
        await self.replay(VoiceAssistantRequest(start=True))
        await self.audio(bytes(640))
        self.key = self.session.identity.interaction_id
        timers = []
        self.manager.register_handler(self.binding.device, lambda event, timer: timers.append(timer))
        await self.final("set a timer for five minutes")
        decision = self.io.decide.await_args.args[1]
        self.assertIs(decision.status, Local.HANDLED)
        self.assertTrue(decision.reply and self.session._window)
        self.assertIs(timers[0].context, self.turn.context)
        await test_adapter_r6.AssembledR6.install_media(self)
        room = "media_player.living_room_ma"
        self.hass.states.async_set(room, "playing")
        self.hass.states.async_set("media_player.kitchen_ma", "playing")
        await self.final("turn down the music", 1)
        run = self.control.run
        if run:
            await run.cleanup
        self.assertEqual((self.calls, self.control.activity),
                         ([("volume_down", [room])], Activity.OFF))
        self.assertFalse(self.effects["dispatch"])
        await self.enable()
        self.hass.states.async_set(self.mute.entity_id, "on")
        await asyncio.sleep(0)
        self.assertFalse(self.route.active)
        await self.control.off()
        self.assertTrue(self.session.transport.closed)

    async def test_expiry_loss_restart_and_next_verified_wake(self):
        run = await self.enable()
        self.clock.advance(119)
        await self.control.on()
        self.assertEqual(run.end, 120)
        self.clock.advance(1)
        self.assertFalse(run.session.admission.current(run.generation))
        run.check_health()
        await run.cleanup
        self.assertFalse(self.frames)
        self.assertTrue(run.channel.closed)
        run = await self.enable()
        run.channel.closed = True
        run.check_health()
        await run.cleanup
        self.assertFalse(self.route.active)
        entered = asyncio.Event()

        async def stalled_open():
            entered.set()
            await asyncio.Event().wait()

        with patch.object(Broker, "open", AsyncMock(side_effect=stalled_open)):
            pending = asyncio.create_task(self.control.on())
            await entered.wait()
            run = self.control.run
            await self.control.off()
            await pending
            self.assertTrue(run.channel.closed and run.startup.cancelled())
        run = await self.enable()
        self.route.disconnect()
        await self.route.cleanup
        await run.cleanup
        self.assertFalse(self.control.enabled)
        run = await self.approved()
        with patch.object(self.io, "close", AsyncMock(side_effect=ConnectionError)):
            await self.replay(VoiceAssistantRequest(start=False))
            await self.route.cleanup
            await run.cleanup
        self.assertFalse(self.route.failed)
        self.assertEqual(self.control.activity, Activity.UNAVAILABLE)
        await self.ordinary()
        self.answer = asyncio.Future()
        await self.approved()
        await component.async_setup(self.hass, {component.DOMAIN: {}})
        self.assertEqual(self.control.activity, Activity.OFF)
        self.assertFalse(self.route.active)
        await self.ordinary()

    async def test_announcement_reported_as_playing(self):
        run = await self.approved()
        player = self.data.state[MediaPlayerEntityState]
        idle = player[0, 4]
        playing = MediaPlayerStateResponse(key=4, state=MediaPlayerState.PLAYING, volume=.5)
        await self.final()
        # ESPHome maps ANNOUNCING to PLAYING on the API wire. It can
        # arrive before the GET for the one-use URL or during streaming.
        await self.play()
        try:
            player[0, 4] = MediaPlayerEntityState.from_pb(playing)
            await self.replay(playing)
            self.assertIs(run.owner(run.binding), Owner.RESPONSE)
            await self.audio(bytes(512))
            self.assertFalse(self.reader.done() or self.session.transport.closed)
        finally:
            player[0, 4] = idle
            self.acknowledge()
            await self.control.off()
        self.assertFalse(self.route.active)
        await self.enable()
        player[0, 4] = MediaPlayerEntityState.from_pb(playing)
        self.assertIs(self.control.run.owner(self.control.run.binding), Owner.OTHER)
        await self.replay(playing)
        self.assertFalse(self.control.enabled)
        player[0, 4] = idle

    async def test_immediate_opt_out_during_playback(self):
        run = await self.approved()
        await self.final()
        await self.play()
        self.assertEqual(self.control.activity, Activity.REPLYING)
        off = asyncio.create_task(self.control.off(), eager_start=True)
        self.assertFalse(self.route.active or self.control.enabled or self.sink.response)
        self.assertIsNone(self.sink.socket)
        self.acknowledge()
        await off
        self.assertTrue(run.channel.closed and self.session.transport.closed)
        self.assertEqual(self.control.activity, Activity.OFF)
        self.assertFalse(self.data.disconnect_callbacks)
