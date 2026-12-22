"""Offline Mentat routing and continued listening."""

import asyncio
from dataclasses import replace
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
from uuid import UUID

from homeassistant import config_entries, loader
from homeassistant.components import conversation
from homeassistant.components.conversation.agent_manager import get_agent_manager
from homeassistant.components.conversation.default_agent import DefaultAgent
from homeassistant.components.homeassistant import exposed_entities
from homeassistant.components.intent import OnOffIntentHandler, timers
from homeassistant.components.light import intent as light_intent
from homeassistant.core import Context, HomeAssistant, callback
from homeassistant.helpers import (
    area_registry as ar, device_registry as dr, entity_registry as er,
    floor_registry as fr, intent, translation,
)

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
            state=config_entries.ConfigEntryState.LOADED,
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

    async def test_every_final_bypasses_ha_matching(self):
        texts = ("set a timer for five minutes", "turn off the TV", "turn down the music",
                 "Turn on the reading lamp!", "play my playlist", "invent a fable",
                 "  Actually,  make it brighter.  ", "No thanks.")
        with (patch.object(conversation, "async_handle_sentence_triggers", return_value="matched") as triggers,
              patch.object(conversation, "async_handle_intents") as intents,
              patch.object(conversation, "async_converse") as converse):
            for text in texts:
                with self.subTest(text=text):
                    result = await self.submit(text, router=self.new_router())
                    self.assertIs(result.status, Local.UNHANDLED)
                    self.assertEqual(result.reply, "")
            triggers.assert_not_called()
            intents.assert_not_called()
            converse.assert_not_called()
        self.assertEqual(self.io.effects["dispatch"], len(texts))

    async def test_contextual_followups_delegate_once_without_light_actions(self):
        calls = await self.setup_lights()
        for text in ("turn it off", "Actually, set it to 30 percent.",
                     "turn off the desk lamp", "what about the kitchen?"):
            with self.subTest(text=text):
                router = self.new_router()
                first = await self.submit("turn on the reading lamp", router=router)
                self.assertIs(first.status, Local.UNHANDLED)
                self.assertEqual(router.followup(1, "Done", 100), 45)
                self.assertIs((await self.submit(text, 1, router)).status, Local.UNHANDLED)
                self.assertIs((await self.submit(text, 1, router)).status, Local.UNCERTAIN)
                self.assertEqual(router.followup(1, "Done", 100), 45)
        self.assertEqual(calls, [])
        self.assertEqual(self.io.effects["dispatch"], 8)

    async def test_stale_binding_or_conversation_cannot_dispatch(self):
        first = Final(UUID(int=1), 0, "turn off the TV")
        self.assertIs((await self.router.decide(0, first, self.turn, 100)).status,
                      Local.UNCERTAIN)
        self.assertIs((await self.submit(first.text)).status, Local.UNHANDLED)
        self.assertEqual(self.router.followup(1, "Done", 100), 45)
        for key, conversation_id in ((2, "offline"), (1, "other")):
            other = replace(self.turn, conversation_id=conversation_id)
            final = Final(UUID(int=key), 1, "turn it on")
            self.assertIs((await self.router.decide(1, final, other, 100)).status,
                          Local.UNCERTAIN)
        self.entities.async_remove(self.binding.satellite)
        self.assertIs((await self.submit("turn it on", 1)).status, Local.UNCERTAIN)
        self.assertIs((await self.submit("command", router=self.new_router())).status,
                      Local.UNCERTAIN)
        self.assertEqual(self.io.effects["dispatch"], 1)

    async def test_correction_and_renewed_followup_deadline(self):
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
            self.assertEqual(router.followup(1, "answer", 200), self.clock()+min(45, idle))
            print(f"deadline={expiry} window={expiry-now}")
        router = self.new_router(15)
        await self.submit("first", router=router)
        self.assertEqual(router.followup(1, "answer", 99), self.clock() + 15)
        self.clock.advance(15)
        self.assertIs((await self.submit("late", 1, router)).status, Local.UNCERTAIN)
        self.assertIsNone(router.followup(1, "noise", 200))

    async def test_dismissal_and_area_media_close_capture(self):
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

    async def test_music_followups_duck_only_during_listening(self):
        player = self.entities.async_get_or_create(
            "media_player", "music_assistant", "ma", suggested_object_id="living_room_ma")
        self.entities.async_update_entity(player.entity_id, area_id=self.binding.area)
        def music(level):
            self.hass.states.async_set(player.entity_id, "playing",
                                       {"volume_level": level, "is_volume_muted": False})
        calls = []

        @callback
        def volume(call):
            self.assertEqual(call.data["entity_id"], player.entity_id)
            calls.append(call.data["volume_level"])
            music(calls[-1])

        self.hass.services.async_register("media_player", "volume_set", volume)
        await self.submit("start the playlist")
        music(.40)
        self.assertEqual(self.router.followup(1, "Playing.", 60), 8)
        await self.hass.async_block_till_done()
        self.assertEqual(calls, [.32])
        self.assertIs((await self.submit("louder", 1)).status, Local.UNHANDLED)
        self.assertEqual(calls, [.32, .40])
        music(.50)
        self.clock.advance(2)
        self.assertEqual(self.router.followup(1, "Louder.", 60), 10)
        await self.hass.async_block_till_done()
        self.assertEqual(calls[-1], .40)
        self.hass.states.async_set(player.entity_id, "paused",
                                   {"volume_level": .40, "is_volume_muted": False})
        await self.services.finish_listening(self.binding)
        self.assertEqual(calls[-1], .50)
        music(.50)
        self.services.listening(self.binding)
        await self.hass.async_block_till_done()
        music(.55)  # independent volume change during the follow-up
        await self.services.handback(self.binding, 20)
        self.assertEqual(calls, [.32, .40, .40, .50, .40])

    async def test_button_alarm_and_owned_restore(self):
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
