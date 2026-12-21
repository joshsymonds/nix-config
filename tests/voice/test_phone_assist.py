"""Exercise the installed Mentat endpoint with HA's actual English intents."""
from types import SimpleNamespace
from uuid import uuid4
from unittest.mock import AsyncMock, patch

from custom_components.mentat import phone_intent, playlists
from homeassistant.core import callback
from homeassistant.components.homeassistant import exposed_entities

from test_adapter_routing import RoutingTests
from voice_adapter.ports import Local


class PhoneAssist(RoutingTests):
    async def test_registered_phone_uses_exposed_english_assist(self):
        # Reuse the satellite's in-memory HA registry and real default agent.
        await self.setup_lights()
        hass = self.hass
        calls = []

        @callback
        def record(call):
            calls.append((call.context.user_id, call.service, dict(call.data)))

        for domain in ("homeassistant", "light"):
            hass.services.async_register(domain, "turn_on", record)
        user = SimpleNamespace(id="fixture-user")
        call_id = uuid4().hex

        async def ask(text):
            return await phone_intent._handle(hass, user, text, call_id)

        response = await ask("Turn on the reading lamp")
        self.assertEqual(response["status"], "handled", response)
        self.assertTrue(response["speech"])
        self.assertEqual(calls, [(user.id, "turn_on", {"entity_id": "light.reading_lamp"})])
        calls.clear()
        response = await ask("Turn on the living room lights")
        self.assertEqual(response["status"], "handled", response)
        self.assertCountEqual([call[2]["entity_id"] for call in calls], ["light.reading_lamp", "light.desk_lamp"])
        calls.clear()
        exposed_entities.async_expose_entity(hass, "conversation", "light.reading_lamp", False)
        for text in ("turn on the reading lamp", "start a timer for five minutes",
                     "turn on the lights", "turn on the kitchen lights", "tell me a story"):
            self.assertEqual(await ask(text), {"status": "unhandled"}, text)
        self.assertEqual(calls, [])

    async def test_playlist_speaker_and_phone(self):
        await self.setup_agent()
        hass = self.hass
        self.addCleanup(playlists.register(hass))
        room = "media_player.living_room_ma"
        group = "media_player.whole_house"
        for player in [room, group]:
            self.entities.async_get_or_create("media_player", "music_assistant", player,
                                              suggested_object_id=player.split(".")[1])
            exposed_entities.async_expose_entity(hass, "conversation", player, True)
            hass.states.async_set(player, "idle")
        calls = []

        @callback
        def record(call):
            calls.append((call.data["entity_id"], call.data["media_id"]))

        hass.services.async_register("music_assistant", "play_media", record)
        source = SimpleNamespace(domain="spotify", available=True, name="Spotify [Josh Example]",
                                 instance_id="fixture")
        mapping = SimpleNamespace(provider_domain="spotify", provider_instance="fixture",
                                  available=True, in_library=True)
        item = SimpleNamespace(name="Air Disco", uri="library://playlist/3",
                               provider_mappings=[mapping])
        listing = AsyncMock(return_value=[item])
        mass = SimpleNamespace(providers=[source], music=SimpleNamespace(get_library_playlists=listing))
        entry = SimpleNamespace(runtime_data=SimpleNamespace(mass=mass))
        user = SimpleNamespace(id="fixture", permissions=SimpleNamespace(check_entity=lambda *args: True))
        original = hass.config_entries.async_loaded_entries
        def entries(domain=None):
            return [entry] if domain == "music_assistant" else original(domain)

        with patch.object(type(hass.config_entries), "async_loaded_entries", side_effect=entries):
            for index, (text, expected) in enumerate([
                ("Play Josh's Air Disco playlist through the living room.", room),
                ("Play the Air Disco playlist on Whole House", group),
                ("Play Josh’s Spotify playlist Air Disco in the living room", room),
                ("Play Air Disco playlist", group),
                ("Play my Air Disco playlist through the living room", None),
                ("Play Justin's Air Disco playlist on Whole House", None),
                ("Play the Air Disco playlist in the kitchen", None),
            ], 1):
                expected_calls = [(expected, item.uri)] if expected else []
                listing.reset_mock()
                result = await self.submit(text, router=self.new_router())
                self.assertIs(result.status, Local.UNHANDLED)
                self.assertEqual(self.io.effects["dispatch"], index)
                listing.assert_not_called()
                self.assertEqual(calls, [], text)
                response = await phone_intent._handle(hass, user, text, uuid4().hex)
                self.assertEqual(response["status"], "handled", text)
                self.assertEqual(calls, expected_calls, text)
                calls.clear()
