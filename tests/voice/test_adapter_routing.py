"""Offline HA local routing and continued listening."""

import asyncio
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
from uuid import UUID

import yaml
from homeassistant import config_entries, loader
from homeassistant.components import conversation
from homeassistant.components.conversation import trigger
from homeassistant.components.conversation.agent_manager import get_agent_manager
from homeassistant.components.conversation.default_agent import DefaultAgent
from homeassistant.components.homeassistant import exposed_entities
from homeassistant.components.intent import timers
from homeassistant.components.script.config import SCRIPT_ENTITY_SCHEMA
from homeassistant.core import Context, HomeAssistant, callback
from homeassistant.helpers import (
    area_registry as ar, device_registry as dr, entity_registry as er,
    floor_registry as fr, intent, translation,
)
from homeassistant.helpers.script import Script

from adapter_harness import API, DEVICE, Offline
from voice_adapter.ports import Binding, Final, Limits, Local, Owner, Turn
from voice_adapter.routing import HomeAssistantServices, Routing


class VirtualTimers(timers.TimerManager):
    async def _wait_for_timer(self, timer_id, seconds, updated_at):
        await asyncio.Event().wait()


class DevicePeer(Offline):
    """The device owns the LED and ducking while the reply is playing."""

    def begin_reply(self):
        self.media = Owner.RESPONSE
        self.effects["duck"] += 1
        self.led = True

    async def handback(self, binding, deadline):
        self.led = False
        await super().handback(binding, deadline)


class RoutingTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        directory = TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.io = DevicePeer()
        self.clock = self.io.clock
        self.turn = Turn("en", "offline", Context())
        hass = self.hass = HomeAssistant(directory.name)
        loader.async_setup(hass)
        translation.async_setup(hass)
        hass.config_entries = config_entries.ConfigEntries(hass, {})
        await hass.config_entries.async_initialize()
        entry = config_entries.ConfigEntry(
            domain="esphome", data={}, title="test", version=1, minor_version=1,
            options={}, source="user", unique_id=None, discovery_keys={}, subentries_data=[],
        )
        hass.config_entries._entries[entry.entry_id] = entry
        dr.async_setup(hass)
        for registry in (fr, ar, dr, er):
            await registry.async_load(hass, load_empty=True)
        area = ar.async_get(hass).async_create("Living Room")
        device = dr.async_get(hass).async_get_or_create(
            config_entry_id=entry.entry_id, identifiers={("esphome", "offline")},
            name="Satellite", suggested_area=area.name,
        )
        self.entities = er.async_get(hass)
        satellite = self.entities.async_get_or_create(
            "assist_satellite", "esphome", "offline", device_id=device.id,
        )
        self.binding = Binding(hass, satellite.entity_id, device.id, area.id, entry.entry_id,
                               DEVICE.mac_address, None, lambda: None, API, DEVICE, 1)
        self.services = HomeAssistantServices(self.io, self.clock)
        self.router = self.new_router()

    def new_router(self, idle=90):
        return Routing(self.binding, self.services, self.clock, Limits(idle=idle))

    async def setup_agent(self):
        exposed = exposed_entities.ExposedEntities(self.hass)
        self.hass.data[exposed_entities.DATA_EXPOSED_ENTITIES] = exposed
        await exposed._async_load_data()
        agent = DefaultAgent(self.hass)
        await get_agent_manager(self.hass).async_setup_default_agent(agent)
        await agent.async_added_to_hass()
        self.addAsyncCleanup(agent.async_will_remove_from_hass)
        fake_time = patch.object(timers, "time", monotonic_ns=lambda: int(self.clock() * 1e9))
        fake_time.start()
        self.addCleanup(fake_time.stop)
        manager = VirtualTimers(self.hass)
        self.hass.data[timers.TIMER_DATA] = manager
        intent.async_register(self.hass, timers.StartTimerIntentHandler())
        return manager

    async def submit(self, text, number=0, router=None, deadline=100):
        final = Final(UUID(int=1), number, text)
        result = await (router or self.router).decide(1, final, self.turn, deadline)
        if result.status is not Local.UNCERTAIN:
            await self.io.decide(final, result, deadline)
        return result

    async def test_timer_and_room_music_use_real_local_handoff(self):
        manager = await self.setup_agent()
        started = []
        manager.register_handler(self.binding.device, lambda event, info: started.append((event, info)))
        answer = await self.submit("set a timer for five minutes")
        self.assertIs(answer.status, Local.HANDLED)
        self.assertTrue(answer.reply)
        ((event, timer),) = started
        self.assertIs(event, timers.TimerEventType.STARTED)
        self.assertEqual((timer.device_id, timer.area_id, timer.seconds, timer.language),
                         (self.binding.device, self.binding.area, 300, self.turn.language))
        self.assertIs(timer.context, self.turn.context)
        manager.timer_tasks[timer.id].cancel()

        def load(directory):
            return yaml.safe_load(Path(f"home-assistant/{directory}/living-room-media.yaml").read_text())

        automation = next(a for a in load("automations") if a["id"] == "living_room_voice_media")
        scripts = load("scripts")
        actions = SCRIPT_ENTITY_SCHEMA({"sequence": automation["actions"]})["sequence"]
        observed = []
        calls = []

        async def action(variables):
            observed.append(variables["trigger"])
            return await Script(self.hass, actions, "voice", "automation").async_run(
                variables, self.turn.context
            )

        for config in automation["triggers"]:
            self.addCleanup(await trigger.async_attach_trigger(
                self.hass, config, action, {"trigger_data": {"id": config["id"]}},
            ))

        async def run_script(call):
            sequence = SCRIPT_ENTITY_SCHEMA(scripts[call.service])["sequence"]
            await Script(self.hass, sequence, call.service, "script").async_run(
                dict(call.data), call.context
            )

        @callback
        def record(call):
            calls.append((call.service, call.data["entity_id"]))

        self.hass.services.async_register("script", "living_room_volume", run_script)
        self.hass.services.async_register("media_player", "volume_down", record)
        room = "media_player.living_room_ma"
        self.hass.states.async_set(room, "playing")
        result = await self.submit("Turn down the music", 1)
        self.assertIs(result.status, Local.HANDLED)
        self.assertTrue(result.reply)
        self.assertEqual(calls, [("volume_down", [room])])
        (matched,) = observed
        request = matched["user_input"]
        self.assertEqual((matched["satellite_id"], matched["device_id"], request["language"],
                          request["conversation_id"], request["context"]),
                         (self.binding.satellite, self.binding.device, self.turn.language,
                          self.turn.conversation_id, self.turn.context.as_dict()))
        self.assertEqual(self.io.effects["dispatch"], 0)
        print(f"timer={len(started)} room_music={len(calls)} dispatch={self.io.effects['dispatch']}")

    async def test_explicit_miss_delegates_once(self):
        await self.setup_agent()
        with patch.object(conversation, "async_converse") as fallback:
            stale = Final(UUID(int=1), 0, "invent a fable")
            self.assertIs((await self.router.decide(0, stale, self.turn, 100)).status,
                          Local.UNCERTAIN)
            self.assertIs((await self.submit("invent a fable")).status, Local.UNHANDLED)
            self.assertIs((await self.submit("invent a fable")).status, Local.UNCERTAIN)
            fallback.assert_not_called()
        self.assertEqual(self.io.effects["decisions"], 1)
        self.assertEqual(self.io.effects["dispatch"], 1)
        print(f"explicit miss dispatch={self.io.effects['dispatch']}")

    async def test_timeout_after_effect_never_replays(self):
        manager = await self.setup_agent()
        effects = []

        def late(event, timer):
            effects.append(event)
            self.clock.advance(10)

        manager.register_handler(self.binding.device, late)
        for n in (0, 0, 1):
            result = await self.submit("set a timer for five minutes", n, deadline=10 + n)
            self.assertIs(result.status, Local.UNCERTAIN)
        self.assertEqual(effects, [timers.TimerEventType.STARTED])
        self.assertEqual(len(manager.timers), 1)
        for task in manager.timer_tasks.values():
            task.cancel()
        self.assertIsNone(self.router.followup(1, "answer", 100))
        self.assertEqual(self.io.effects["dispatch"], 0)
        print(f"late effects={len(effects)} dispatch={self.io.effects['dispatch']}")

    async def test_correction_and_single_followup_deadline(self):
        await self.setup_agent()
        for idle, limit, expected in ((90, 99, 45), (15, 99, 15), (90, 8, 8)):
            router = self.new_router(idle)
            now = self.clock()
            await self.submit("thanks", router=router)
            self.io.media = Owner.RESPONSE
            corrected = await self.submit("actually tell me more", 1, router)
            self.io.media = Owner.IDLE
            self.assertIs(corrected.status, Local.UNHANDLED)
            self.assertIsNone(router.followup(0, "stale", 200))
            expiry = router.followup(1, "answer", now + limit)
            self.assertEqual(expiry, now + expected)
            self.clock.advance(1)
            self.assertIsNone(router.followup(1, "noise", 200))
            self.assertIs((await self.submit("stale", 1, router)).status, Local.UNCERTAIN)
            self.assertIs((await self.submit("invent a fable", 2, router)).status, Local.UNHANDLED)
            self.assertIsNone(router.followup(1, "answer", 200))
            print(f"deadline={expiry} window={expiry-now}")
        router = self.new_router(15)
        await self.submit("first", router=router)
        self.assertEqual(router.followup(1, "answer", 99), self.clock() + 15)
        self.clock.advance(15)
        self.assertIs((await self.submit("late", 1, router)).status, Local.UNCERTAIN)
        self.assertIsNone(router.followup(1, "noise", 200))

    async def test_dismissal_and_area_media_close_capture(self):
        await self.setup_agent()

        async def window(text="more", reply="answer"):
            router = self.new_router()
            self.assertIs((await self.submit(text, router=router)).status, Local.UNHANDLED)
            return router.followup(1, reply, 100)

        self.assertIsNone(await window("That's all!"))
        self.assertIsNone(await window(" NO, thanks. "))
        self.assertIsNone(await window(reply=" "))
        own = self.entities.async_get_or_create(
            "media_player", "esphome", "own", device_id=self.binding.device,
        )
        self.hass.states.async_set(own.entity_id, "playing")
        player = self.entities.async_get_or_create("media_player", "test", "room")
        self.hass.states.async_set(player.entity_id, "playing")
        self.assertEqual(await window("thanks for the story"), 45)
        self.entities.async_update_entity(player.entity_id, area_id=self.binding.area)
        for state, kind, expected in (("playing", "speaker", None), ("buffering", "speaker", None),
                                      ("paused", "speaker", 45), ("on", "tv", None),
                                      ("standby", "tv", 45)):
            self.hass.states.async_set(player.entity_id, state, {"device_class": kind})
            self.assertEqual(await window(), expected)

    async def test_button_alarm_and_owned_restore(self):
        await self.setup_agent()
        for owner in (Owner.ALARM, Owner.ANNOUNCEMENT, Owner.OTHER, Owner.RESPONSE):
            self.io.media = Owner.IDLE
            self.io.effects.clear()
            self.services = HomeAssistantServices(self.io, self.clock)
            router = self.new_router()
            self.assertIs((await self.submit("tell me a story", router=router)).status,
                          Local.UNHANDLED)
            self.io.begin_reply()
            self.assertTrue(self.io.led)
            self.assertIs(self.services.owner(self.binding), Owner.RESPONSE)
            self.io.media = owner
            if owner is not Owner.RESPONSE:
                self.assertIsNone(router.followup(1, "answer", 90))
            # A physical stop and the subsequent session teardown share handback.
            await router.stop(0, 2)
            self.assertTrue(self.io.led)
            await router.stop(1, 2)
            self.assertFalse(self.io.led)
            self.assertIs(self.io.media, owner)
            await self.services.handback(self.binding, 2)
            await self.services.restore(self.binding, 2)
            self.assertEqual(self.io.effects["handback"], 1)
            self.assertEqual(self.io.effects["restore"], int(owner is Owner.RESPONSE))
            self.io.media = Owner.IDLE
            self.assertIs((await self.submit("command", 1, router)).status, Local.UNCERTAIN)
            self.assertEqual(self.io.effects["dispatch"], 1)
            print(f"media-owner={owner} duck={self.io.effects['duck']} "
                  f"restore={self.io.effects['restore']} handback={self.io.effects['handback']}")
