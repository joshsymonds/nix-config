"""Check model-directed media scripts without connecting to any devices."""

import asyncio
from pathlib import Path
from tempfile import TemporaryDirectory

from homeassistant import loader
from homeassistant.components.script.config import SCRIPT_ENTITY_SCHEMA
from homeassistant.core import Context, HomeAssistant, callback
from homeassistant.helpers import trigger
from homeassistant.helpers.script import Script, async_validate_actions_config
import yaml


def load(directory):
    return yaml.safe_load(Path(f"home-assistant/{directory}/living-room-media.yaml").read_text())


async def check(hass):
    triggers = [trigger for automation in load("automations") for trigger in automation["triggers"]]
    assert not any(t.get("trigger") == "conversation" for t in triggers)
    assert any(t.get("trigger") == "webostv.turn_on" for t in triggers)

    calls = []

    @callback
    def record(call):
        calls.append((call.service, dict(call.data)))

    hass.services.async_register("music_assistant", "play_media", record)
    for service in ("volume_up", "volume_down", "volume_set"):
        hass.services.async_register("media_player", service, record)

    scripts = {k: SCRIPT_ENTITY_SCHEMA(v) for k, v in load("scripts").items()}

    async def run(name, **variables):
        calls.clear()
        script = Script(hass, scripts[name]["sequence"], name, "script")
        await script.async_run(variables, Context())
        return calls

    group = "media_player.whole_house"
    room = "media_player.living_room_ma"
    denon = "media_player.denon_avr_x1700h"
    assert await run("olive_rainforest") == [("play_media", {
        "entity_id": [group], "media_id": "builtin://playlist/Olive's Rainforest Music",
        "media_type": "playlist", "enqueue": "replace",
    })]
    assert not await run("living_room_volume", audio="music", direction="up")
    hass.states.async_set(room, "playing", {"volume_level": 0.33})
    assert await run("living_room_volume", audio="music", direction="down") == [
        ("volume_set", {"entity_id": [room], "volume_level": 0.23})
    ]
    hass.states.async_set(group, "playing", {"volume_level": 0.6})
    assert await run("living_room_volume", audio="music", direction="up") == [
        ("volume_set", {"entity_id": [group], "volume_level": 0.7})
    ]
    assert await run("living_room_volume", audio="music", direction="up", room_only=True) == [
        ("volume_set", {"entity_id": [room], "volume_level": 0.43})
    ]
    for level, direction, target in [(0.97, "up", 1), (0.04, "down", 0)]:
        hass.states.async_set(room, "playing", {"volume_level": level})
        assert await run("living_room_volume", audio="music", direction=direction, room_only=True) == [
            ("volume_set", {"entity_id": [room], "volume_level": target})
        ]
    hass.states.async_set(room, "playing")
    assert not await run("living_room_volume", audio="music", direction="up", room_only=True)
    hass.states.async_set(room, "paused")
    hass.states.async_set("media_player.gnomon", "playing")
    hass.states.async_set("media_player.living_room", "playing")  # hidden duplicate
    assert not await run("living_room_volume", audio="music", direction="down", room_only=True)
    hass.states.async_set(denon, "on", {"source": "Apple TV", "volume_level": 0.60})
    assert await run("living_room_volume", audio="TV", direction="down") == [
        ("volume_set", {"entity_id": [denon], "volume_level": 0.58})
    ]
    hass.states.async_set(denon, "on", {"source": "WiiM", "volume_level": 0.60})
    assert not await run("living_room_volume", audio="TV", direction="up")

    # CEC changes the reported source without a service call. An explicit
    # selection through HA should end the watch even for that same source.
    loader.async_setup(hass)
    await trigger.async_setup(hass)
    hold = scripts["living_room_hold_tv_input"]
    hold["sequence"] = await async_validate_actions_config(hass, hold["sequence"])
    hass.services.async_register("media_player", "select_source", record)
    hass.services.async_register("script", "turn_off", record)
    hass.services.async_register("script", "turn_on", record)
    hass.states.async_set(
        "media_player.lg_webos_tv_oled65g2pua", "on", {"app_id": "com.webos.app.hdmi2"}
    )
    hass.states.async_set(denon, "on", {"source": "Apple TV"})
    await run("living_room_tv", source="Steam Machine")
    assert calls[1] == ("select_source", {"entity_id": [denon], "source": "Steam Machine"})
    assert calls[2][1]["variables"] == {"receiver_input": "Steam Machine"}
    listeners = hass.bus.async_listeners().get("call_service", 0)

    async def wait_for_watch(expected_calls):
        async with asyncio.timeout(2):
            while (
                len(calls) != expected_calls
                or hass.bus.async_listeners().get("call_service", 0) <= listeners
            ):
                await asyncio.sleep(0.01)

    task = asyncio.create_task(run("living_room_hold_tv_input", receiver_input="Apple TV"))
    await wait_for_watch(0)
    hass.states.async_set(denon, "on", {"source": "Steam Machine"})
    await wait_for_watch(1)
    assert calls == [("select_source", {"entity_id": [denon], "source": "Apple TV"})]
    await hass.services.async_call(
        "media_player", "select_source",
        {"entity_id": denon, "source": "Steam Machine"}, blocking=True,
    )
    await asyncio.wait_for(task, timeout=2)
    assert len(calls) == 2 and calls[-1][1]["source"] == "Steam Machine"


async def main():
    with TemporaryDirectory() as directory:
        await check(HomeAssistant(directory))
    print("Media tool and script checks passed")


asyncio.run(main())
