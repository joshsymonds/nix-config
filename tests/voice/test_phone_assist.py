"""Exercise the installed Mentat endpoint with HA's actual English intents."""
from types import SimpleNamespace
from uuid import uuid4

from custom_components.mentat import phone_intent
from homeassistant.core import callback
from homeassistant.components.homeassistant import exposed_entities

from test_adapter_routing import RoutingTests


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
