"""Exercise the house tools with an isolated event bus and recorded services."""

import asyncio
from datetime import timedelta
from pathlib import Path
from tempfile import TemporaryDirectory

from homeassistant import loader
from homeassistant.components.script.config import SCRIPT_ENTITY_SCHEMA
from homeassistant.core import Context, HomeAssistant, callback
from homeassistant.helpers import trigger
from homeassistant.helpers.script import Script, async_validate_actions_config
import yaml


async def check(hass):
    loader.async_setup(hass)
    await trigger.async_setup(hass)
    scripts = {}
    for file in ["house", "garage"]:
        path = Path(f"home-assistant/scripts/{file}.yaml")
        for name, config in yaml.safe_load(path.read_text()).items():
            actions = SCRIPT_ENTITY_SCHEMA(config)["sequence"]
            scripts[name] = await async_validate_actions_config(hass, actions)

    calls = []

    @callback
    def record(call):
        calls.append((call.service, dict(call.data)))

    for service in (
        "cover.open_cover", "cover.close_cover", "notify.shrike", "script.turn_on",
        "music_assistant.play_announcement", "input_boolean.turn_on", "timer.start",
    ):
        hass.services.async_register(*service.split("."), record)

    async def run(name, **inputs):
        script = Script(hass, scripts[name], name, "script")
        result = await script.async_run(inputs, Context())
        return result.service_response if result else None

    set_state = hass.states.async_set
    door = "cover.garage_door"
    set_state(door, "closed")
    set_state("binary_sensor.garage_door_operational_problem", "off")
    set_state("person.josh_symonds", "home", {"user_id": "owner"})
    await run("request_garage_door", direction="close")
    assert not calls
    await run("request_garage_door", direction="open")
    assert len(calls) == 1 and calls[0][1]["entity_id"] == ["script.garage_phone_approval"]

    async def approval(direction, user, outcome):
        calls.clear()
        set_state(door, "closed" if direction == "open" else "open")
        event = "mobile_app_notification_action"
        task = asyncio.create_task(run("garage_phone_approval", direction=direction))
        async with asyncio.timeout(2):
            while not hass.bus.async_listeners().get(event) and not task.done():
                await asyncio.sleep(0.005)
        if task.done():
            await task
        assert len(calls) == 1 and calls[0][0] == "shrike", calls
        button = calls[0][1]["data"]["actions"][0]
        assert button["authenticationRequired"] is True
        if outcome == "moved":
            set_state(door, "opening")
        if outcome != "timeout":
            action = button["action"]
            if outcome == "cancel":
                action = "CANCEL_" + action
            hass.bus.async_fire(event, {"action": action}, context=Context(user_id=user))
        await asyncio.wait_for(task, timeout=2)
        expected = [direction + "_cover"] if outcome == "approve" and user == "owner" else []
        assert [key for key, _ in calls[1:]] == expected, calls

    for direction in ["open", "close"]:
        await approval(direction, "other", "approve")
        await approval(direction, None, "approve")
        await approval(direction, "owner", "cancel")
        await approval(direction, "owner", "moved")
        await approval(direction, "owner", "approve")
    wait = next(a for a in scripts["garage_phone_approval"] if "wait_for_trigger" in a)
    wait["timeout"] = timedelta(milliseconds=100)
    await approval("open", "owner", "timeout")

    set_state("binary_sensor.office_deck_window", "on")
    doors = await run("house_openings")
    assert not doors["all_monitored_closed"] and "office deck window" in doors["open"]
    assert "front door (unknown)" in doors["unconfirmed"]
    set_state("binary_sensor.leak_crawl_space", "on")
    set_state("sensor.crawl_space_battery_level", "15")
    water = await run("water_sensor_status")
    assert water["water_detected"] == ["crawl space"] and len(water["unavailable"]) == 7
    assert water["low_battery"] == ["crawl space"]
    calls.clear()
    await run("silence_water_alerts", operation="Acknowledge", location="Crawl Space")
    assert calls == [("turn_on", {"entity_id": ["input_boolean.leak_ack_crawl_space"]})]
    set_state("input_boolean.leak_alert_tts_enabled", "on")
    set_state("input_boolean.leak_alert_acknowledged", "off")
    set_state("timer.leak_alert_snooze", "idle")
    await run("announce_water_leak", message="Test")
    assert calls[-1][0] == "play_announcement"
    assert calls[-1][1]["entity_id"] == ["media_player.whole_house"]
    set_state("timer.leak_alert_snooze", "active")
    calls.clear()
    await run("announce_water_leak", message="Test")
    assert not calls


async def main():
    with TemporaryDirectory() as directory:
        await check(HomeAssistant(directory))
    print("House checks passed")


asyncio.run(main())
