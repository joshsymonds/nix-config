"""Check the local sentences and media scripts without connecting to any devices."""

import asyncio
from pathlib import Path
from tempfile import TemporaryDirectory

from hassil import Intents, recognize
from homeassistant import loader
from homeassistant.components.script.config import SCRIPT_ENTITY_SCHEMA
from homeassistant.core import Context, HomeAssistant, callback
from homeassistant.helpers import trigger
from homeassistant.helpers.script import Script, async_validate_actions_config
import yaml


def load(directory):
    return yaml.safe_load(Path(f"home-assistant/{directory}/living-room-media.yaml").read_text())


async def check(hass):
    automation = next(a for a in load("automations") if a["id"] == "living_room_voice_media")
    intents = Intents.from_dict({
        "language": "en",
        "intents": {
            t["id"]: {"data": [{"sentences": t["command"]}]} for t in automation["triggers"]
        },
    })
    for phrase, expected in [
        ("Play Olive's rainforest music", "rainforest"),
        ("Play Olive’s rain forest music on Whole House", "rainforest"),
        ("Play Olive's Rainforest Mix from the living room.", "rainforest_room"),
        ("Play Olive’s jungle sounds through the living room", "rainforest_room"),
        ("Could you play jungle sounds for Olive on the living room speakers?", "rainforest_room"),
        ("Play rain forest sounds for Olivia on Whole House", "rainforest"),
        ("Start the TV on the Steam Machine input", "Steam Machine"),
        ("Turn on the TV and then switch inputs to Steam Machine", "Steam Machine"),
        ("Start the TV and switch to the Apple TV", "Apple TV"),
        ("Switch inputs to the Apple TV", "Apple TV"),
        ("Turn the TV off", "Off"),
        ("Turn the TV volume up", "TV_up"),
        ("Lower the volume on the TV", "TV_down"),
        ("Raise the music volume", "music_up"),
        ("Turn down the music", "music_down"),
        ("Switch the living room TV to Apple TV", "Apple TV"),
        ("Turn down the living room music", "music_down"),
    ]:
        result = recognize(phrase, intents)
        assert result and result.intent.name == expected, phrase
    assert recognize("Play Olive's jungle sounds in the den", intents) is None
    assert recognize("Don't play Olive's jungle sounds in the living room", intents) is None
    assert recognize("Switch to Steam Deck", intents) is None
    assert recognize("Turn off the kitchen TV", intents) is None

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
    hass.states.async_set(room, "playing")
    assert await run("living_room_volume", audio="music", direction="down") == [
        ("volume_down", {"entity_id": [room]})
    ]
    hass.states.async_set(group, "playing")
    assert await run("living_room_volume", audio="music", direction="up") == [
        ("volume_up", {"entity_id": [group]})
    ]
    assert await run("living_room_volume", audio="music", direction="up", room_only=True) == [
        ("volume_up", {"entity_id": [room]})
    ]
    hass.states.async_set(room, "paused")
    hass.states.async_set("media_player.gnomon", "playing")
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
    print("Media sentence and script checks passed")


asyncio.run(main())
