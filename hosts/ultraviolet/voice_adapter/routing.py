"""One local decision per final, scoped to a single admitted interaction."""

import asyncio
from dataclasses import dataclass

from homeassistant.components import conversation
from homeassistant.helpers import chat_session, device_registry as dr, entity_registry as er

from .followup import WINDOW_SECONDS, is_dismissal, media_player_active
from .light_reference import LightReference, light_snapshot
from .ports import Binding, Clock, Decision, Final, Limits, Local, Owner, Services, Turn


@dataclass(frozen=True)
class _Satellite:
    device_id: str
    area_id: str


def _available(owner: Owner) -> bool:
    return owner is Owner.IDLE or owner is Owner.RESPONSE


class HomeAssistantServices:
    """Local HA processing with one transport/lifecycle owner per interaction."""

    def __init__(self, lifecycle: Services, clock: Clock):
        self.lifecycle = lifecycle
        self.clock = clock
        self._restored = False
        self._released = False
        self._light: LightReference | None = None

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
        self._light = None
        try:
            await self.restore(binding, deadline)
        finally:
            await self.lifecycle.handback(binding, deadline)

    def _current(self, binding: Binding) -> bool:
        entry = er.async_get(binding.hass).async_get(binding.satellite)
        return (not self._released and entry is not None
                and entry.device_id == binding.device
                and er.async_get_effective_area_id(binding.hass, entry) == binding.area
                and _available(self.owner(binding)))

    def area_busy(self, binding: Binding) -> bool:
        hass = binding.hass
        return not self._current(binding) or media_player_active(
            _Satellite(binding.device, binding.area),
            er.async_get(hass).entities.values(), dr.async_get(hass), hass.states.get,
        )

    async def local(self, binding: Binding, turn: Turn, final: Final,
                    deadline: float) -> Decision:
        hass = binding.hass
        if not self._current(binding) or self.clock() >= deadline:
            return Decision(Local.UNCERTAIN)
        agent = conversation.HOME_ASSISTANT_AGENT
        request = conversation.ConversationInput(
            text=final.text, context=turn.context, conversation_id=turn.conversation_id,
            device_id=binding.device, satellite_id=binding.satellite,
            language=turn.language, agent_id=agent,
        )
        with (
            chat_session.async_get_chat_session(
                hass, turn.conversation_id, context=turn.context
            ) as session,
            conversation.async_get_chat_log(hass, session, request) as log,
        ):
            light, self._light = self._light, None
            speech = await conversation.async_handle_sentence_triggers(hass, request, log)
            if speech is not None:
                agent = "sentence_trigger"
            elif light:
                if not self._current(binding) or self.clock() >= deadline:
                    return Decision(Local.UNCERTAIN)
                speech = await light.followup(hass, request, final)
            if speech is None:
                if not self._current(binding) or self.clock() >= deadline:
                    return Decision(Local.UNCERTAIN)
                snapshot = light_snapshot(hass)
                response = await conversation.async_handle_intents(hass, request, log)
                if response is None:
                    if not self._current(binding):
                        return Decision(Local.UNCERTAIN)
                    return Decision(Local.UNHANDLED)
                self._light = LightReference.remember(snapshot, turn, final, response)
                speech = response.speech.get("plain", {}).get("speech", "")
            if not self._current(binding):
                return Decision(Local.UNCERTAIN)
            log.async_add_assistant_content_without_tools(
                conversation.AssistantContent(agent_id=agent, content=speech)
            )
            return Decision(Local.HANDLED, speech)


class Routing:
    def __init__(self, binding: Binding, services: Services, clock: Clock, limits: Limits):
        self.binding = binding
        self.services = services
        self.clock = clock
        self.window = min(limits.idle, WINDOW_SECONDS)
        self._active: Final | None = None
        self._conversation: str | None = None
        self._expiry: float | None = None
        self._continued = False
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
        if self._expiry is not None:
            deadline = min(deadline, self._expiry)
        if self._pending or not now < deadline:
            self._closed = True
            return uncertain

        # Before speech completion a newer final replaces the current turn.
        # Once the window opens it instead consumes the only follow-up.
        self._active = final
        self._conversation = turn.conversation_id
        self._pending = True
        try:
            owner = self.services.owner(self.binding)
            if (not _available(owner)
                    or (self._continued and owner is not Owner.RESPONSE)
                    or (self._expiry is not None and self.services.area_busy(self.binding))):
                self._closed = True
                return uncertain
            self._continued = self._expiry is not None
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
        if self._expiry is not None and not self._continued:
            return None
        self._closed = True
        now = self.clock()
        expiry = min(deadline, now + self.window)
        if (self._continued or not now < expiry or not reply.strip()
                or is_dismissal(self._active.text)):
            return None
        try:
            if (not _available(self.services.owner(self.binding))
                    or self.services.area_busy(self.binding)):
                return None
        except Exception:
            # A registry or transport failure cannot authorize more audio.
            return None
        self._expiry = expiry
        self._closed = False
        return expiry
