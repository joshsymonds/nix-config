"""Short-lived light references for the local Assist path."""

from dataclasses import dataclass
import re
from uuid import UUID

from homeassistant.components import conversation
from homeassistant.components.light.intent import INTENT_SET
from homeassistant.core import HomeAssistant
from homeassistant.helpers import entity_registry as er, intent

from .ports import Final, Turn


def light_snapshot(hass: HomeAssistant) -> dict[str, tuple[er.RegistryEntry, str | None]]:
    """Freeze candidate identities before a service can replace or move one."""
    registry = er.async_get(hass)
    return {
        name: (entry, er.async_get_effective_area_id(hass, entry))
        for name in hass.states.async_entity_ids("light")
        if (entry := registry.async_get(name)) is not None
    }


@dataclass(frozen=True)
class LightReference:
    """One successful local turn. An ambiguous light selection has no entity."""

    interaction: UUID
    conversation: str
    entry: er.RegistryEntry | None
    area: str | None

    @classmethod
    def remember(cls, snapshot: dict[str, tuple[er.RegistryEntry, str | None]], turn: Turn, final: Final,
                 response: intent.IntentResponse) -> "LightReference | None":
        if (not response.intent or response.intent.intent_type not in
                (intent.INTENT_TURN_ON, intent.INTENT_TURN_OFF, INTENT_SET)):
            return None
        targets = response.success_results + response.failed_results
        lights = [t.id for t in targets if t.type == intent.IntentResponseTargetType.ENTITY
                  and t.id and t.id.startswith("light.")]
        if not lights:
            return None
        entry = area = None
        if (len(targets) == 1 and not response.failed_results
                and response.response_type == intent.IntentResponseType.ACTION_DONE):
            entry, area = snapshot.get(lights[0], (None, None))
        return cls(final.interaction_id, turn.conversation_id, entry, area)

    async def followup(self, hass: HomeAssistant, request: conversation.ConversationInput,
                       final: Final) -> str | None:
        if (self.interaction != final.interaction_id or self.conversation != request.conversation_id
                or request.language.split("-")[0] != "en"):
            return None
        # Only resolve a complete singular reference. Explicit names, other
        # commands and compound requests keep the usual Assist routing.
        text = " ".join(request.text.lower().split()).rstrip(".!?")
        match = re.fullmatch(
            r"(?:actually,? )?(?:(?:turn|switch) it (on|off)|(?:set|dim) it to ([0-9]+) ?(?:%|percent))",
            text,
        )
        if not match:
            return None
        entry = self.entry
        clarify = "Which light do you mean? Please say its name."
        if (not entry or er.async_get(hass).async_get(entry.entity_id) is not entry
                or er.async_get_effective_area_id(hass, entry) != self.area
                or (state := hass.states.get(entry.entity_id)) is None or state.state not in ("on", "off")):
            return clarify
        # An alias can collide with an entity ID. Require exactly the same
        # exposed light under the same constraints as the handler.
        targets = intent.async_match_targets(hass, intent.MatchTargetsConstraints(
            name=entry.entity_id, domains={"light"}, assistant=conversation.DOMAIN, single_target=True))
        if not targets.is_match or [s.entity_id for s in targets.states] != [entry.entity_id]:
            return clarify
        slots = {"name": {"value": entry.entity_id}, "domain": {"value": ["light"]}}
        operation, level = match.groups()
        if level is not None:
            if len(level) > 3 or int(level) > 100:
                return "Please choose a brightness between zero and one hundred percent."
            slots["brightness"] = {"value": int(level)}
            kind = INTENT_SET
        else:
            kind = intent.INTENT_TURN_ON if operation == "on" else intent.INTENT_TURN_OFF
        response = await intent.async_handle(
            hass, conversation.DOMAIN, kind, slots, request.text, request.context,
            request.language, assistant=conversation.DOMAIN, device_id=request.device_id,
            satellite_id=request.satellite_id, conversation_agent_id=request.agent_id)
        if (response.failed_results or response.response_type != intent.IntentResponseType.ACTION_DONE
                or [target.id for target in response.success_results] != [entry.entity_id]):
            return "I couldn't confirm that change."
        return "Done."
