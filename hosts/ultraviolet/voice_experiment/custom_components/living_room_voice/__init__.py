"""One independent HA controller for each explicitly configured speaker."""
import asyncio

from homeassistant.const import EVENT_HOMEASSISTANT_STOP
from homeassistant.helpers.discovery import async_load_platform
from homeassistant.helpers.entity import Entity
from voice_adapter.admission import SPEAKERS
from voice_experiment.contract import Activity

from .lifecycle import Controller

DOMAIN = "living_room_voice"
INITIAL = Activity.OFF


async def async_setup(hass, config):
    if DOMAIN not in config:
        return False
    if previous := hass.data.get(DOMAIN):
        await asyncio.gather(*(controller.off() for controller in previous.values()))
        return True
    persistent = (config[DOMAIN] or {}).get("persistent") is True
    controllers = hass.data[DOMAIN] = {
        address: Controller(hass, address=address, persistent=persistent)
        for address in SPEAKERS
    }
    for controller in controllers.values():
        controller.schedule()

    async def shutdown(event):
        await asyncio.gather(*(controller.off() for controller in controllers.values()))

    hass.bus.async_listen_once(EVENT_HOMEASSISTANT_STOP, shutdown)
    for platform in ("switch", "sensor", "button"):
        hass.async_create_task(async_load_platform(hass, platform, DOMAIN, {}, config))
    return True


class Control(Entity):
    _attr_should_poll = False

    def __init__(self, controller, suffix=""):
        self.controller = controller
        self._attr_name = f"{controller.area_name} Interruptible Voice {suffix}".strip()

    async def async_added_to_hass(self):
        listeners = self.controller.listeners
        listeners.add(self.async_write_ha_state)
        self.async_on_remove(lambda: listeners.discard(self.async_write_ha_state))
