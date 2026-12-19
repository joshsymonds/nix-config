from homeassistant.components.switch import SwitchEntity

from voice_experiment.contract import Activity

from . import Control, DOMAIN


class OptIn(Control, SwitchEntity):
    _attr_should_poll = True

    async def async_update(self):
        await self.controller.inspect()

    @property
    def extra_state_attributes(self):
        route = self.controller.hass.data.get(self.controller.key)
        api = route.sat.cli.api_version if route else None
        return {
            "api_version": f"{api.major}.{api.minor}" if api else None,
            "capturing": bool(route and route.claimed),
            "standby_verified": bool(self.controller.persistent and self.controller.enabled
                                     and self.controller.activity == Activity.READY and route
                                     and route.active and not route.claimed and not route.failed
                                     and route._owned() and route is self.controller.run.route),
            "recovery_verified": bool(route and route is self.controller.recovered
                                      and not route.active and not route.failed and route._owned()),
        }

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
    async_add_entities([OptIn(controller) for controller in hass.data[DOMAIN].values()])
