"""Household tools for Mentat

Keep the existing Assist registry selections. The model can read
`sensor.garage_door_status` and call the two public scripts by name with
HA service responses enabled. Keep `cover.garage_door` and
`script.garage_phone_approval` out of Assist and the model's tool set.

- `script.house_openings` takes no arguments. Report `open`, `unconfirmed`,
  `garage_operational_problem`, `low_battery` and `unknown_battery` before
  drawing conclusions. The twelve contacts and the garage report position
  only. `lock_status` is always `not_checked`. A contact at 0 through 20%
  counts as low. Battery readings come from a single percentage battery
  sensor on the same HA device, or the contact's `battery_level` attribute
  when no such sensor is present. Missing, ambiguous and invalid readings
  prevent an all-clear. The garage has a separate operational fault sensor.
- `script.request_garage_door` takes exactly `{"direction":"open"}` or
  `{"direction":"close"}`. A response of `not_requested` means no new
  request was started. For `approval_requested`, tell the room that phone
  approval is required. The response cannot confirm delivery or movement.
  Never replay a request on a timeout or ambiguous result.

The fixed approval destination is `notify.mobile_app_pixel_11_pro_xl`.
`notify.shrike` is an entity. Speech never selects an approver. The
Companion App action requests authentication and carries a per-request
button ID. HA checks the remote event's user against the current and
original `person.josh_symonds` user ID. This relies on that account's
phone registration and Companion App authentication. HA receives no
independent biometric proof.

Only one approval or position check runs at a time. Cancel on the phone
or let the 60-second window expire. A door or fault change invalidates the
pending request even if the state returns to its initial value. The worker
issues at most one command and checks the observed final position for up to
45 seconds after the service returns. It replaces the approval prompt on
the same phone with the outcome. If delivery fails, the phone is offline
or HA restarts, check the actual position before making a new request.

## Isolated check

Run from the checkout root with the installed HA wrapper. The test uses
a temporary registry, simulated events and service doubles. Two logged
service errors exercise uncertain outcomes in both directions.

```sh
wrapper=/nix/store/dbs033s2apxgw55xdbfzwq48y29816gm-homeassistant-2026.12.0/bin/.hass-wrapped
{ head -3 "$wrapper"; cat tests/voice/house_tools.py; } | "$(head -1 "$wrapper" | cut -c3-)" -B -
```
"""

import asyncio
import logging
from pathlib import Path
from tempfile import TemporaryDirectory
from time import time

from homeassistant import config_entries, loader
from homeassistant.components.script.config import SCRIPT_ENTITY_SCHEMA
from homeassistant.core import Context, EventOrigin, HomeAssistant, callback
from homeassistant.exceptions import HomeAssistantError
from homeassistant.helpers import (
    area_registry as ar, device_registry as dr, entity_registry as er,
    floor_registry as fr, translation, trigger,
)
from homeassistant.helpers.script import Script, async_validate_actions_config
import yaml

CONTACTS = """
front_door kitchen_door gallery_door office_door back_deck_door back_deck_side_door
front_deck_sliding_door shed_door front_deck_left_window front_deck_right_window
office_deck_window main_bedroom_side_window
""".split()
DOOR = "cover.garage_door"
FAULT = "binary_sensor.garage_door_operational_problem"
OWNER = "person.josh_symonds"
WORKER = "script.garage_phone_approval"
PUSH = "mobile_app_pixel_11_pro_xl"
EVENT = "mobile_app_notification_action"


async def setup(hass):
    loader.async_setup(hass)
    translation.async_setup(hass)
    await trigger.async_setup(hass)
    hass.config_entries = config_entries.ConfigEntries(hass, {})
    await hass.config_entries.async_initialize()
    dr.async_setup(hass)
    for registry in (fr, ar, dr, er):
        await registry.async_load(hass, load_empty=True)
    entry = config_entries.ConfigEntry(
        domain="test", data={}, title="test", version=1, minor_version=1,
        options={}, source="user", unique_id=None, discovery_keys={}, subentries_data=[],
    )
    hass.config_entries._entries[entry.entry_id] = entry
    for name in CONTACTS:
        device = dr.async_get(hass).async_get_or_create(
            config_entry_id=entry.entry_id, identifiers={("test", name)}, name=name,
        )
        for domain, key in (("binary_sensor", name), ("sensor", f"power_{name}")):
            entity = er.async_get(hass).async_get_or_create(
                domain, "test", key, device_id=device.id, suggested_object_id=key,
            )
            assert entity.entity_id == f"{domain}.{key}"
        hass.states.async_set("binary_sensor." + name, "off")
        battery(hass, name, "85")
    hass.states.async_set(DOOR, "closed")
    hass.states.async_set(FAULT, "off")
    hass.states.async_set(OWNER, "home", {"user_id": "owner"})
    hass.states.async_set(WORKER, "off")


def battery(hass, name, level):
    hass.states.async_set(f"sensor.power_{name}", level,
                          {"device_class": "battery", "unit_of_measurement": "%"})


async def openings(hass, run):
    report = await run("house_openings")
    assert report["all_monitored_closed"], report
    assert sorted(report["closed"]) == sorted(
        name.replace("_", " ") for name in [*CONTACTS, "garage_door"]
    )
    assert report["lock_status"] == "not_checked"
    for level in ("0", "20", "unknown", "unavailable", "NaN", "-1", "101"):
        battery(hass, "shed_door", level)
        report = await run("house_openings")
        low = level in ("0", "20")
        assert not report["all_monitored_closed"], report
        assert report["low_battery"] == (["shed door"] if low else [])
        assert report["unknown_battery"] == ([] if low else ["shed door"])
        assert report["battery_percent"]["shed door"] == (int(level) if low else None)
    battery(hass, "shed_door", "21")
    hass.states.async_set(FAULT, "on")
    assert not (await run("house_openings"))["all_monitored_closed"]
    hass.states.async_set(FAULT, "off")
    hass.states.async_set(DOOR, "opening")
    hass.states.async_set("binary_sensor.office_deck_window", "on")
    hass.states.async_set("binary_sensor.front_door", "unavailable")
    hass.states.async_remove("binary_sensor.kitchen_door")
    report = await run("house_openings")
    assert not report["all_monitored_closed"]
    assert report["open"] == ["office deck window"]
    assert set(report["unconfirmed"]) == {
        "front door (unavailable)", "kitchen door (unknown)", "garage door (opening)"
    }
    hass.states.async_set(DOOR, "open")
    assert "garage door" in (await run("house_openings"))["open"]


async def garage(hass, run, calls):
    state = hass.states.async_set
    state(DOOR, "closed")
    for entity, invalid, valid in [
        (FAULT, "on", "off"), (FAULT, "unknown", "off"), (DOOR, "opening", "closed"),
        (DOOR, "unavailable", "closed"), (WORKER, "on", "off"),
    ]:
        state(entity, invalid)
        assert (await run("request_garage_door", direction="open"))["status"] == "not_requested"
        state(entity, valid)
    for inputs in ({}, {"direction": "close"}, {"direction": "toggle"}, {"direction": "OPEN"}):
        assert (await run("request_garage_door", **inputs))["status"] == "not_requested"
    state(OWNER, "home")
    assert (await run("request_garage_door", direction="open"))["status"] == "not_requested"
    assert not calls, calls

    previous = "unused"
    for direction, initial, final in [("open", "closed", "open"), ("close", "open", "closed")]:
        for case in (
            "timeout", "wrong_action", "anonymous", "other", "local", "reassigned",
            "cancel", "moved", "fault", "before_worker", "stalled", "service_error",
            "fault_after", "verified",
        ):
            calls.clear()
            state(OWNER, "home", {"user_id": "owner"})
            state(DOOR, initial)
            state(FAULT, "off")
            result = await run("request_garage_door", direction=direction)
            assert result["status"] == "approval_requested", result
            assert len(calls) == 1 and calls[0][0] == "turn_on", calls
            data = calls.pop()[1]
            assert data["entity_id"] == [WORKER] and data["variables"]["direction"] == direction
            assert 58 < data["variables"]["expires"] - time() <= 60
            if case in ("timeout", "wrong_action"):
                data["variables"]["expires"] = time() + 0.15
            if case == "before_worker":
                state(FAULT, "on")
                state(FAULT, "off")
                await run("garage_phone_approval", **data["variables"])
                assert not calls
                continue
            @callback
            def cover(call):
                calls.append((call.service, dict(call.data)))
                if case == "service_error":
                    raise HomeAssistantError("Simulated uncertain movement")

            hass.services.async_register("cover", direction + "_cover", cover)
            task = asyncio.create_task(run("garage_phone_approval", **data["variables"]))
            async with asyncio.timeout(2):
                while not hass.bus.async_listeners().get(EVENT) and not task.done():
                    await asyncio.sleep(0.001)
            if task.done():
                await task
            assert len(calls) == 1 and calls[0][0] == PUSH, calls
            payload = calls[0][1]["data"]
            approve, cancel = payload["actions"]
            assert approve["authenticationRequired"] is True and payload["timeout"] == 60
            assert approve["action"] != previous
            if case == "reassigned":
                state(OWNER, "home", {"user_id": "someone_else"})
            if case == "moved":
                state(DOOR, final)
                state(DOOR, initial)
            if case == "fault":
                state(FAULT, "on")
                state(FAULT, "off")
            user = {"anonymous": None, "other": "other"}.get(case, "owner")
            origin = EventOrigin.local if case == "local" else EventOrigin.remote

            def tap(action):
                hass.bus.async_fire(EVENT, {"action": action}, origin, context=Context(user_id=user))

            if case == "wrong_action":
                tap(previous)
            elif case != "timeout":
                tap(cancel["action"] if case == "cancel" else approve["action"])
            previous = approve["action"]
            move = case in ("verified", "fault_after", "stalled", "service_error")
            if move:
                async with asyncio.timeout(2):
                    while len(calls) < 2 and not task.done():
                        await asyncio.sleep(0.001)
                assert calls[1] == (direction + "_cover", {"entity_id": [DOOR]}), (case, calls)
                tap(previous)
                if case == "verified":
                    state(DOOR, final)
                if case == "fault_after":
                    state(FAULT, "on")
                    state(DOOR, final)
            try:
                await asyncio.wait_for(task, 2)
            except TimeoutError as exc:
                raise AssertionError((case, calls)) from exc
            tap(previous)
            await asyncio.sleep(0)
            assert len(calls) == (3 if move else 2) and calls[-1][0] == PUSH, (case, calls)
            outcome = calls[-1][1]
            assert outcome["data"]["tag"] == payload["tag"] and "actions" not in outcome["data"]
            if case == "verified":
                assert f"confirmed {final}" in outcome["message"], outcome
            elif move:
                assert "could not verify" in outcome["message"], outcome
            else:
                assert "No command sent" in outcome["message"], outcome
        print(f"Garage {direction} approval, cancellation, expiry, replay and verification passed")


async def garage_push(hass, calls):
    automations = yaml.safe_load(Path("home-assistant/automations/keychain.yaml").read_text())
    push = next(item for item in automations if item["id"] == "garage_door_push_notify")
    triggers = await trigger.async_validate_trigger_config(hass, push["trigger"])
    actions = SCRIPT_ENTITY_SCHEMA({"sequence": push["action"]})["sequence"]
    script = Script(hass, actions, push["id"], "automation")
    calls.clear()
    hass.states.async_set(DOOR, "closed")
    remove = await trigger.async_initialize_triggers(
        hass, triggers, script.async_run, "automation", push["id"], logging.log,
    )
    assert remove
    try:
        for value in ("open", "closed", "opening", "open", "closing", "closed"):
            hass.states.async_set(DOOR, value)
            await hass.async_block_till_done()
        assert [service for service, _ in calls] == [PUSH] * 4, calls
        assert all(data["data"]["tag"] == "garage-door-state" for _, data in calls)
    finally:
        remove()
    print("Garage state push passed for direct changes and intermediate motion")


async def main():
    with TemporaryDirectory() as directory:
        hass = HomeAssistant(directory)
        await setup(hass)
        scripts = {}
        for file in ("house", "garage"):
            path = Path(f"home-assistant/scripts/{file}.yaml")
            for name, config in yaml.safe_load(path.read_text()).items():
                if name == "garage_phone_approval":
                    assert config["mode"] == "single"
                    for action in config["sequence"]:
                        for step in action.get("then", []):
                            if "wait_template" in step:
                                assert step["timeout"] == "00:00:45"
                                step["timeout"] = {"milliseconds": 150}
                validated = SCRIPT_ENTITY_SCHEMA(config)
                actions = await async_validate_actions_config(hass, validated["sequence"])
                scripts[name] = Script(hass, actions, name, "script", script_mode=validated["mode"])

        calls = []

        @callback
        def record(call):
            calls.append((call.service, dict(call.data)))

        for service in ("notify." + PUSH, "script.turn_on"):
            hass.services.async_register(*service.split("."), record)

        async def run(name, **inputs):
            result = await scripts[name].async_run(inputs, Context())
            return result.service_response if result else None

        await openings(hass, run)
        assert not calls
        print("Monitored openings and batteries passed")
        await garage(hass, run, calls)
        await garage_push(hass, calls)


asyncio.run(main())
