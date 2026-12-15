from homeassistant.components.switch import SwitchEntity

from . import Control, DOMAIN


class OptIn(Control, SwitchEntity):
    @property
    def is_on(self):
        return self.controller.enabled

    async def async_turn_on(self, **kwargs):
        await self.controller.on()

    async def async_turn_off(self, **kwargs):
        await self.controller.off()

    async def async_will_remove_from_hass(self):
        await self.controller.off()


async def async_setup_platform(hass, config, async_add_entities, discovery_info=None):
    async_add_entities([OptIn(hass.data[DOMAIN])])
