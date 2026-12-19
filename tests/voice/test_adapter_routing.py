"""Offline HA local routing and continued listening."""

import asyncio
from dataclasses import replace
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
from homeassistant.components.intent import OnOffIntentHandler, timers
from homeassistant.components.light import intent as light_intent
from homeassistant.components.script.config import SCRIPT_ENTITY_SCHEMA
from homeassistant.core import Context, HomeAssistant, callback
from homeassistant.helpers import (
    area_registry as ar, chat_session, device_registry as dr, entity_registry as er,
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

    async def install_room_sentences(self):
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

        @callback
        def tv(call):
            calls.append((call.service, call.data["source"]))

        self.hass.services.async_register("script", "living_room_tv", tv)
        self.hass.services.async_register("script", "living_room_volume", run_script)
        self.hass.services.async_register("media_player", "volume_down", record)
        return observed, calls

    async def setup_lights(self):
        await self.setup_agent()
        await light_intent.async_setup_intents(self.hass)
        calls = []

        @callback
        def record(call):
            calls.append((call.domain, call.service, dict(call.data)))
            self.assertIs(call.context, self.turn.context)

        for operation, service in ((intent.INTENT_TURN_ON, "turn_on"), (intent.INTENT_TURN_OFF, "turn_off")):
            intent.async_register(self.hass, OnOffIntentHandler(operation, "homeassistant", service))
            for domain in ("homeassistant", "light"):
                self.hass.services.async_register(domain, service, record)
        for name in ("Reading Lamp", "Desk Lamp"):
            lamp = self.entities.async_get_or_create(
                "light", "test", name, original_name=name, suggested_object_id=name)
            self.entities.async_update_entity(lamp.entity_id, area_id=self.binding.area)
            exposed_entities.async_expose_entity(self.hass, "conversation", lamp.entity_id, True)
            self.hass.states.async_set(lamp.entity_id, "on", {"friendly_name": name})
        return calls

    async def test_light_followup_uses_one_successful_target(self):
        calls = await self.setup_lights()
        first = await self.submit("turn on the reading lamp")
        self.assertIs(first.status, Local.HANDLED)
        self.assertEqual(calls, [("homeassistant", "turn_on", {"entity_id": "light.reading_lamp"})])
        self.assertIsNotNone(self.router.followup(1, first.reply, 100))
        answer = await self.submit("Actually, set it to 30 percent.", 1)
        self.assertIs(answer.status, Local.HANDLED)
        self.assertEqual(calls[1:], [("light", "turn_on", {"entity_id": "light.reading_lamp", "brightness_pct": 30})])
        self.assertIs((await self.submit("set it to 30 percent", 1)).status, Local.UNCERTAIN)
        self.assertIsNone(self.router.followup(1, answer.reply, 100))
        self.assertEqual(len(calls), 2)
        self.assertEqual(self.io.effects["dispatch"], 0)

    def replace_lamp(self, lamp):
        self.entities.async_remove(lamp)
        self.hass.states.async_remove(lamp)
        other = self.entities.async_get_or_create(
            "light", "test", "replacement", original_name="Reading Lamp",
            suggested_object_id="Reading Lamp")
        self.assertEqual(other.entity_id, lamp)
        self.entities.async_update_entity(lamp, area_id=self.binding.area)
        exposed_entities.async_expose_entity(self.hass, "conversation", lamp, True)
        self.hass.states.async_set(lamp, "on", {"friendly_name": "Reading Lamp"})

    async def test_light_replaced_during_first_service_call(self):
        calls = await self.setup_lights()

        @callback
        def swap(call):
            calls.append(call.data["entity_id"])
            self.replace_lamp(call.data["entity_id"])

        self.hass.services.async_register("homeassistant", "turn_on", swap)
        first = await self.submit("turn on the reading lamp")
        self.assertIs(first.status, Local.HANDLED)
        self.assertIsNotNone(self.router.followup(1, first.reply, 100))
        answer = await self.submit("turn it off", 1)
        self.assertIs(answer.status, Local.HANDLED)
        self.assertIn("Which light", answer.reply)
        self.assertEqual(calls, ["light.reading_lamp"])
        self.assertEqual(self.io.effects["dispatch"], 0)

    async def test_light_followup_rechecks_exposure_and_identity(self):
        calls = await self.setup_lights()
        lamp = "light.reading_lamp"
        kitchen = ar.async_get(self.hass).async_create("Kitchen")
        for change in ("moved", "unavailable", "unexposed", "alias", "replaced"):
            with self.subTest(change=change):
                self.router = self.new_router()
                self.entities.async_update_entity("light.desk_lamp", aliases=set())
                self.entities.async_update_entity(lamp, area_id=self.binding.area)
                exposed_entities.async_expose_entity(self.hass, "conversation", lamp, True)
                self.hass.states.async_set(lamp, "on", {"friendly_name": "Reading Lamp"})
                calls.clear()
                first = await self.submit("turn on the reading lamp")
                self.assertIsNotNone(self.router.followup(1, first.reply, 100))
                self.assertEqual(len(calls), 1)
                if change == "moved":
                    self.entities.async_update_entity(lamp, area_id=kitchen.id)
                elif change == "unavailable":
                    self.hass.states.async_set(lamp, "unavailable")
                elif change == "unexposed":
                    exposed_entities.async_expose_entity(self.hass, "conversation", lamp, False)
                elif change == "alias":
                    self.entities.async_update_entity("light.desk_lamp", aliases={lamp})
                else:
                    self.replace_lamp(lamp)
                answer = await self.submit("turn it off", 1)
                self.assertIs(answer.status, Local.HANDLED)
                self.assertIn("Which light", answer.reply)
                self.assertEqual(len(calls), 1)
        self.assertEqual(self.io.effects["dispatch"], 0)

    async def test_light_followup_explicit_target_and_expiry(self):
        calls = await self.setup_lights()
        for text, target in (("turn it off", "light.reading_lamp"),
                             ("turn off the desk lamp", "light.desk_lamp"),
                             ("dim it to 120%", None)):
            self.router = self.new_router()
            first = await self.submit("turn on the reading lamp")
            self.assertIsNotNone(self.router.followup(1, first.reply, 100))
            calls.clear()
            result = await self.submit(text, 1)
            self.assertIs(result.status, Local.HANDLED)
            expected = [("homeassistant", "turn_off", {"entity_id": target})] if target else []
            self.assertEqual(calls, expected)
        self.router = self.new_router()
        first = await self.submit("turn on the reading lamp")
        self.clock.advance(self.router.followup(1, first.reply, 100))
        calls.clear()
        self.assertIs((await self.submit("turn it off", 1)).status, Local.UNCERTAIN)
        self.assertEqual(calls, [])
        self.assertEqual(self.io.effects["dispatch"], 0)

    async def test_light_followup_drops_target_after_intervening_request(self):
        calls = await self.setup_lights()
        await self.submit("turn on the reading lamp")
        self.assertEqual(len(calls), 1)
        calls.clear()
        story = await self.submit("tell me a fairy tale", 1)
        self.assertIs(story.status, Local.UNHANDLED)
        self.assertIsNotNone(self.router.followup(1, "Once upon a time", 100))
        await self.submit("turn it off", 2)
        self.assertEqual(calls, [])

    async def test_light_followup_timeout_after_effect_does_not_replay(self):
        calls = await self.setup_lights()
        first = await self.submit("turn on the reading lamp")
        self.assertIsNotNone(self.router.followup(1, first.reply, 100))
        calls.clear()

        @callback
        def late(call):
            calls.append(call.data["entity_id"])
            self.clock.advance(10)

        self.hass.services.async_register("homeassistant", "turn_off", late)
        for number in (1, 1, 2):
            result = await self.submit("turn it off", number, deadline=5)
            self.assertIs(result.status, Local.UNCERTAIN)
        self.assertEqual(calls, ["light.reading_lamp"])
        self.assertEqual(self.io.effects["dispatch"], 0)

    async def test_light_followup_never_guesses_a_group(self):
        calls = await self.setup_lights()
        first = await self.submit("turn on the living room lights")
        self.assertIs(first.status, Local.HANDLED)
        self.assertEqual({data["entity_id"] for _, _, data in calls}, {"light.reading_lamp", "light.desk_lamp"})
        self.assertIsNotNone(self.router.followup(1, first.reply, 100))
        calls.clear()
        answer = await self.submit("turn it off", 1)
        self.assertIs(answer.status, Local.HANDLED)
        self.assertIn("Which light", answer.reply)
        self.assertEqual(calls, [])
        self.assertEqual(self.io.effects["dispatch"], 0)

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

        observed, calls = await self.install_room_sentences()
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

    async def test_media_clarification_uses_origin_and_explicit_target(self):
        await self.setup_agent()
        observed, calls = await self.install_room_sentences()
        kitchen = ar.async_get(self.hass).async_create("Kitchen")
        dr.async_get(self.hass).async_update_device(self.binding.device, area_id=kitchen.id)
        self.binding = replace(self.binding, area=kitchen.id)
        self.router = self.new_router()
        self.hass.states.async_set("media_player.living_room_ma", "playing")

        answer = await self.submit("turn off the TV")
        self.assertIs(answer.status, Local.HANDLED)
        self.assertEqual(calls, [])
        self.assertIn("living room", answer.reply.lower())
        self.assertIsNotNone(self.router.followup(1, answer.reply, 100))
        answer = await self.submit("turn off the Living Room TV", 1)
        self.assertIs(answer.status, Local.HANDLED)
        self.assertEqual(calls, [("living_room_tv", "Off")])
        self.assertIs((await self.submit("turn off the living room TV", 1)).status, Local.UNCERTAIN)
        self.assertEqual(len(observed), 2)
        for phrase in ("turn down the music", "switch to Apple TV", "turn the TV volume up"):
            with self.subTest(phrase=phrase):
                result = await self.submit(phrase, router=self.new_router())
                self.assertIs(result.status, Local.HANDLED)
                self.assertIn("living room", result.reply.lower())
                self.assertEqual(calls, [("living_room_tv", "Off")])
        self.hass.states.async_set("media_player.whole_house", "playing")
        result = await self.submit("turn down the living  room music", router=self.new_router())
        self.assertIs(result.status, Local.HANDLED)
        self.assertEqual(calls, [("living_room_tv", "Off"), ("volume_down", ["media_player.living_room_ma"])])
        self.assertEqual(self.io.effects["dispatch"], 0)

    async def test_media_requires_room_when_origin_is_unknown(self):
        await self.setup_agent()
        _, calls = await self.install_room_sentences()

        answer = await self.submit("turn off the TV")
        self.assertIs(answer.status, Local.HANDLED)
        self.assertEqual(calls, [("living_room_tv", "Off")])
        calls.clear()
        for satellite in (None, "assist_satellite.missing"):
            request = conversation.ConversationInput(
                text="turn off the TV", context=self.turn.context, conversation_id=None,
                device_id=None, satellite_id=satellite, language="en",
                agent_id=conversation.HOME_ASSISTANT_AGENT)
            with (chat_session.async_get_chat_session(self.hass, None, context=request.context) as session,
                  conversation.async_get_chat_log(self.hass, session, request) as log):
                reply = await conversation.async_handle_sentence_triggers(self.hass, request, log)
            self.assertIn("living room", reply.lower())
            self.assertEqual(calls, [])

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
