"""Exercise the installed Mentat endpoint with Home Assistant without interpreting speech."""
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock, patch

from custom_components.mentat import entertainment, home_tools
from homeassistant.core import callback
from homeassistant.components.homeassistant import exposed_entities

from test_adapter_routing import RoutingTests
from voice_adapter.ports import Local


class PhoneAssist(RoutingTests):
    async def test_registered_phone_uses_structured_tools(self):
        # Reuse the satellite's in-memory HA registry and real default agent.
        await self.setup_lights()
        hass = self.hass
        calls = []

        @callback
        def record(call):
            calls.append((call.context.user_id, call.service, dict(call.data)))

        hass.services.async_register("light", "turn_on", record)
        user = SimpleNamespace(id="fixture-user", permissions=SimpleNamespace(check_entity=lambda *args: True))
        devices = home_tools.HomeDevicesView()
        for invalid in [
            {"question": "Turn on the reading lamp"},
            {"action": "on", "entities": ["cover.garage_door"]},
            {"action": "on", "entities": ["light.reading_lamp", "light.unknown"]},
        ]:
            self.assertFalse((await devices.run(hass, user, invalid))["ok"])
        self.assertEqual(calls, [])
        request = {"action": "on", "entities": ["light.reading_lamp"]}
        self.assertTrue((await devices.run(hass, user, request))["ok"])
        self.assertEqual(calls, [(user.id, "turn_on", {"entity_id": ["light.reading_lamp"]})])
        exposed_entities.async_expose_entity(hass, "conversation", "light.reading_lamp", False)
        self.assertFalse((await devices.run(hass, user, request))["ok"])
        self.assertEqual(len(calls), 1)
        from homeassistant.components.assist_satellite.const import DATA_COMPONENT as SATELLITES
        from homeassistant.components.esphome.assist_satellite import EsphomeAssistSatellite
        from homeassistant.components.esphome.timer_list import EsphomeTimerList
        from homeassistant.components.timer_list.const import DATA_COMPONENT as LISTS

        config, = hass.config_entries.async_entries("esphome")
        mac = "00:00:00:00:00:01"
        config.runtime_data = SimpleNamespace(available=True, client=Mock(),
                                              device_info=SimpleNamespace(mac_address=mac))
        self.entities.async_update_entity(self.binding.satellite, config_entry_id=config.entry_id)
        target = self.entities.async_get_or_create("timer_list", "esphome", f"{mac}-timer_list",
                                                   config_entry=config, device_id=self.binding.device)
        satellite = EsphomeAssistSatellite(config)
        satellite.hass, satellite.entity_id = hass, self.binding.satellite
        timers = EsphomeTimerList(config.runtime_data, mac)
        timers.hass, timers.entity_id = hass, target.entity_id
        timers.async_write_ha_state = Mock()
        await timers.async_added_to_hass()
        hass.data[SATELLITES] = SimpleNamespace(get_entity={satellite.entity_id: satellite}.get)
        hass.data[LISTS] = SimpleNamespace(get_entity={target.entity_id: timers}.get)
        hass.states.async_set(target.entity_id, "0")
        room = home_tools.RoomTimerView()
        hass.states.async_set(self.binding.satellite, "idle")
        for action in [dict(operation="start", seconds=600), dict(operation="list"),
                       dict(operation="update", seconds=540), dict(operation="cancel")]:
            response = await room.run(hass, user, dict(satellite=self.binding.satellite, **action))
            self.assertTrue(response["ok"], response)
        events = config.runtime_data.client.send_voice_assistant_timer_event.call_args_list
        self.assertEqual([call.args[0].name for call in events],
                         ["VOICE_ASSISTANT_TIMER_" + event for event in ("STARTED", "UPDATED", "CANCELLED")])

    async def test_playlist_speaker_and_phone(self):
        await self.setup_agent()
        hass = self.hass
        room = "media_player.living_room_ma"
        group = "media_player.whole_house"
        receiver = "media_player.denon_avr_x1700h"
        for player in [room, group, receiver]:
            self.entities.async_get_or_create("media_player", "music_assistant", player,
                                              suggested_object_id=player.split(".")[1])
            exposed_entities.async_expose_entity(hass, "conversation", player, True)
            hass.states.async_set(player, "idle")
        hass.states.async_set(receiver, "on", {"source": "WiiM"})
        calls = []

        @callback
        def record(call):
            calls.append((call.data["entity_id"], call.data["media_id"]))
            hass.states.async_set(call.data["entity_id"], "playing", {"media_content_id": "track:1"})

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
            for index, (target, owner, expected) in enumerate([
                ("living room", "josh", room), ("whole house", None, group),
                ("whole house", "justin", None)
            ], 1):
                listing.reset_mock()
                result = await self.submit("Play the Air Disco playlist", router=self.new_router())
                self.assertIs(result.status, Local.UNHANDLED)
                self.assertEqual(self.io.effects["dispatch"], index)
                listing.assert_not_called()
                self.assertEqual(calls, [])
                data = {"action": "playlist", "name": "Air Disco", "target": target}
                if owner:
                    data["owner"] = owner
                response = await entertainment._handle(hass, user, data)
                self.assertEqual(response["ok"], bool(expected), response)
                self.assertEqual(calls, [(expected, item.uri)] if expected else [])
                calls.clear()
