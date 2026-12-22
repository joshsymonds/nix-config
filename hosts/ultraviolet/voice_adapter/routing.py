"""One dispatch decision per final, scoped to a single admitted interaction."""

import asyncio
import logging
from dataclasses import dataclass

from homeassistant.helpers import device_registry as dr, entity_registry as er

from .followup import WINDOW_SECONDS, is_dismissal, media_player_active
from .ports import Binding, Clock, Decision, Final, Limits, Local, Owner, Services, Turn


_MUSIC = "media_player.living_room_ma"
_LOG = logging.getLogger(__name__)


@dataclass(frozen=True)
class _Satellite:
    device_id: str
    area_id: str


def _available(owner: Owner) -> bool:
    return owner is Owner.IDLE or owner is Owner.RESPONSE


class HomeAssistantServices:
    """Guard Mentat dispatch and handback for one admitted interaction."""

    def __init__(self, lifecycle: Services, clock: Clock):
        self.lifecycle = lifecycle
        self.clock = clock
        self._restored = False
        self._released = False
        self._duck = None

    def owner(self, binding: Binding) -> Owner:
        return self.lifecycle.owner(binding)

    async def restore(self, binding: Binding, deadline: float) -> None:
        if self._restored:
            return
        self._restored = True
        if self.owner(binding) is Owner.RESPONSE:
            await self.lifecycle.restore(binding, deadline)

    async def handback(self, binding: Binding, deadline: float) -> None:
        """Button stop and teardown converge here, even if restoration fails."""
        if self._released:
            return
        self._released = True
        try:
            await self.finish_listening(binding)
            await self.restore(binding, deadline)
        finally:
            await self.lifecycle.handback(binding, deadline)

    def _current(self, binding: Binding) -> bool:
        entry = er.async_get(binding.hass).async_get(binding.satellite)
        return (not self._released and entry is not None
                and entry.device_id == binding.device
                and er.async_get_effective_area_id(binding.hass, entry) == binding.area
                and _available(self.owner(binding)))

    def music(self, binding, *, restoring=False):
        hass = binding.hass
        entry = er.async_get(hass).async_get(_MUSIC)
        player = hass.states.get(_MUSIC)
        states = ("playing", "paused", "idle") if restoring else ("playing",)
        if (entry and not entry.disabled and entry.platform == "music_assistant"
                and er.async_get_effective_area_id(hass, entry) == binding.area
                and player and player.state in states):
            return player
        return None

    async def _set_volume(self, hass, level):
        try:
            async with asyncio.timeout(.65):
                await hass.services.async_call("media_player", "volume_set", {
                    "entity_id": _MUSIC, "volume_level": level,
                }, blocking=True)
        except Exception:
            _LOG.warning("Temporary music adjustment unavailable")

    def listening(self, binding):
        # Never change the whole-house group, TV, receiver, or a muted player.
        player = self.music(binding)
        if (not player or self._duck or not self._current(binding)
                or player.attributes.get("is_volume_muted") is not False):
            return
        level = player.attributes.get("volume_level")
        if type(level) not in (int, float) or not .06 <= level <= 1:
            return
        lowered = round(level * .8, 2)
        task = binding.hass.async_create_task(self._set_volume(binding.hass, lowered))
        self._duck = level, lowered, task

    async def finish_listening(self, binding):
        # Finish restoration before dispatching a volume command so the model
        # adjusts the user's normal level. A manual change always wins.
        if self._duck is None:
            return
        original, lowered, task = self._duck
        await asyncio.shield(task)
        if self._duck is None:
            return
        self._duck = None
        player = self.music(binding, restoring=True)
        if (player and player.attributes.get("volume_level") == lowered
                and player.attributes.get("is_volume_muted") is False):
            await self._set_volume(binding.hass, original)

    def area_busy(self, binding: Binding) -> bool:
        hass = binding.hass
        music = self.music(binding)
        entries = er.async_get(hass).entities.values()
        return not self._current(binding) or media_player_active(
            _Satellite(binding.device, binding.area),
            (e for e in entries if not music or e.entity_id != _MUSIC),
            dr.async_get(hass), hass.states.get,
        )

    async def local(self, binding: Binding, turn: Turn, final: Final,
                    deadline: float) -> Decision:
        # The worker holds the original Final. Only authorize dispatch here,
        # including for corrections and contextual follow-ups.
        await self.finish_listening(binding)
        if not self._current(binding) or self.clock() >= deadline:
            return Decision(Local.UNCERTAIN)
        return Decision(Local.UNHANDLED)


class Routing:
    def __init__(self, binding: Binding, services: Services, clock: Clock, limits: Limits):
        self.binding = binding
        self.services = services
        self.clock = clock
        self.window = min(limits.idle, WINDOW_SECONDS)
        self._active: Final | None = None
        self._conversation: str | None = None
        self._expiry: float | None = None
        self._pending = False
        self._closed = False

    async def stop(self, generation: int, deadline: float) -> None:
        """Fence button cancellation before handing back to the lifecycle owner."""
        if generation == self.binding.generation:
            self._closed = True
            await self.services.handback(self.binding, deadline)

    async def decide(self, generation: int, final: Final, turn: Turn,
                     deadline: float) -> Decision:
        uncertain = Decision(Local.UNCERTAIN)
        if self._closed or generation != self.binding.generation:
            return uncertain
        if self._active and (
            final.interaction_id != self._active.interaction_id
            or final.utterance <= self._active.utterance
            or turn.conversation_id != self._conversation
        ):
            return uncertain
        now = self.clock()
        if (self._pending or not now < deadline
                or (self._expiry is not None and now >= self._expiry)):
            self._closed = True
            return uncertain

        # Before speech completion a newer final replaces the current turn.
        # Only a newer final may consume the window. Noise cannot renew it.
        self._active = final
        self._conversation = turn.conversation_id
        self._pending = True
        try:
            owner = self.services.owner(self.binding)
            if (not _available(owner)
                    or (self._expiry is not None and self.services.area_busy(self.binding))):
                self._closed = True
                return uncertain
            self._expiry = None
            async with asyncio.timeout(deadline - now) as timeout:
                result = await self.services.local(self.binding, turn, final, deadline)
            if (self._closed or timeout.expired() or self.clock() >= deadline
                    or asyncio.current_task().cancelling()
                    or type(result) is not Decision or type(result.reply) is not str
                    or not (result.status is Local.HANDLED or
                            (result.status is Local.UNHANDLED and not result.reply))
                    or not _available(self.services.owner(self.binding))):
                self._closed = True
                return uncertain
            return result
        except asyncio.CancelledError:
            self._closed = True
            raise
        except Exception:
            self._closed = True
            return uncertain
        finally:
            self._pending = False

    def followup(self, generation: int, reply: str, deadline: float) -> float | None:
        if (self._closed or self._pending or not self._active
                or generation != self.binding.generation):
            return None
        if self._expiry is not None:
            return None
        self._closed = True
        now = self.clock()
        expiry = min(deadline, now + self.window)
        if (not now < expiry or not reply.strip()
                or is_dismissal(self._active.text)):
            return None
        try:
            if (not _available(self.services.owner(self.binding))
                    or self.services.area_busy(self.binding)):
                return None
            if isinstance(self.services, HomeAssistantServices) and self.services.music(self.binding):
                expiry = min(expiry, now + 8)
                self.services.listening(self.binding)
        except Exception:
            # A registry or transport failure cannot authorize more audio.
            return None
        self._expiry = expiry
        self._closed = False
        return expiry
