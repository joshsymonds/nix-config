from typing import get_args

from homeassistant.components.button import ButtonEntity
from voice_experiment.report_contract import Feedback

from . import Control, DOMAIN


class Outcome(Control, ButtonEntity):
    def __init__(self, controller, event):
        super().__init__(controller, event.replace("-", " ").title())
        self.event = event

    async def async_press(self):
        await self.controller.feedback(self.event)


async def async_setup_platform(hass, config, async_add_entities, discovery_info=None):
    async_add_entities([Outcome(controller, event) for controller in hass.data[DOMAIN].values()
                        for event in get_args(Feedback)])
