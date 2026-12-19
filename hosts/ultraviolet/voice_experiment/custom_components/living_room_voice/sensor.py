from homeassistant.components.sensor import SensorEntity

from . import Control, DOMAIN


class Active(Control, SensorEntity):
    @property
    def native_value(self):
        return self.controller.activity.value


async def async_setup_platform(hass, config, async_add_entities, discovery_info=None):
    async_add_entities([Active(controller, "Active") for controller in hass.data[DOMAIN].values()])
