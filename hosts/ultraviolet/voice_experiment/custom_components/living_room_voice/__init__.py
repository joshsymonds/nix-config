"""No state restoration or subscriptions while disabled."""
from voice_experiment.contract import Activity

SWITCH = "Living Room Interruptible Voice"
INITIAL = Activity.OFF


async def async_setup(hass, config):
    return False
