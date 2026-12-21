"""Match household playlist requests against Music Assistant's visible library."""

from __future__ import annotations

import asyncio
import re
import unicodedata

from homeassistant.auth.permissions.const import POLICY_CONTROL
from homeassistant.components import conversation
from homeassistant.components.homeassistant import exposed_entities

# Keep Olive's aliases in sync with the local Assist automation. That
# automation already owns these requests on satellites.
_RAINFOREST = r"(?:rain ?forest|jungle) (?:music|sounds|playlist|mix)"
_OLIVE = re.compile(
    rf"(?:the )?(?:oliv(?:e|ia)'?s {_RAINFOREST}|{_RAINFOREST} for oliv(?:e|ia))"
)
_PREFIX = re.compile(r"(?:(?:can|could|will|would) you )?(?:please )?play ")
_TARGET = re.compile(r" (?:in|on|from|through) (?:the )?(living room(?: speakers?)?|whole house(?:hold)?)$")
_OWNER = re.compile(r"^(my|josh'?s|justin'?s) ")
_UNSAFE = re.compile(r'[;"!?]|\b(?:and then|then|if|unless|except|instead|never|not|don.t)\b')
_ROOM = "media_player.living_room_ma"
_GROUP = "media_player.whole_house"


def _normalize(title):
    # Keep the entire title. Never choose a substring or a top search hit.
    return "".join(c for c in unicodedata.normalize("NFKD", title.casefold()) if c.isalnum())


def _parse(question):
    words = " ".join(question.casefold().replace("’", "'").split()).rstrip("!?.")
    if not (prefix := _PREFIX.match(words)):
        return None
    words = words[prefix.end():].removesuffix(" please")
    room = False
    words = words.removesuffix(" from spotify").removesuffix(" on spotify")
    if target := _TARGET.search(words):
        room = target[1].startswith("living room")
        words = words[:target.start()]
    if _OLIVE.fullmatch(words):
        return ("olive", "", room)
    if not re.search(r"\bplaylist\b", words):
        return None
    if _UNSAFE.search(words) or len(words) > 180:
        return ("", "", room)
    words = words.removesuffix(" from spotify").removesuffix(" on spotify")
    owner = ""
    if match := _OWNER.match(words):
        owner = match[1].removesuffix("s").rstrip("'")
        words = words[match.end():]
    words = words.removeprefix("the ").removeprefix("spotify ")
    # Unrecognized destinations must never turn into default group playback.
    if re.search(r"\bplaylist (?:in|on|from|through|to|and)\b", words):
        return ("", "", room)
    if words.startswith("playlist "):
        title = words[9:].removeprefix("called ")
    elif words.endswith(" playlist"):
        title = words[:-9]
    else:
        title = ""
    return (owner, _normalize(title), room)


async def _lookup(hass, owner, title):
    entries = hass.config_entries.async_loaded_entries("music_assistant")
    if len(entries) != 1:
        return None, "Music Assistant isn't ready."
    mass = entries[0].runtime_data.mass
    sources = [p for p in mass.providers if p.domain == "spotify" and p.available]
    if owner:
        # Provider labels are Spotify [Display Name] or a custom account name.
        sources = [p for p in sources if re.match(
            rf"^(?:spotify \[)?{owner}\b", p.name.casefold()
        )]
        if len(sources) != 1:
            return None, f"I can't identify a single Spotify account for {owner.title()}."
    if not sources:
        return None, "Spotify isn't connected."
    ids = {p.instance_id for p in sources}
    matches = set()
    # Bound both the data read and the time spent in the local voice turn.
    async with asyncio.timeout(1.5):
        for offset in range(0, 2000, 200):
            items = await mass.music.get_library_playlists(limit=200, offset=offset)
            for item in items:
                if not any(m.provider_domain == "spotify" and m.available
                           and m.provider_instance in ids and m.in_library is not False
                           for m in item.provider_mappings):
                    continue
                if _normalize(item.name) == title and re.fullmatch(r"library://playlist/\d+", item.uri):
                    matches.add(item.uri)
            if len(items) < 200:
                break
        else:
            return None, "I couldn't check the whole playlist library."
    if not matches:
        return None, "I couldn't find that playlist in the requested Spotify library."
    if len(matches) > 1:
        return None, ("More than one playlist has that name." if owner else
                      "Whose playlist? Repeat the request with Josh's or Justin's name.")
    return matches.pop(), None


async def resolve(hass, question, user, *, satellite=False):
    """Return a validated (player, URI) or speech, without starting playback."""
    parsed = _parse(question)
    if parsed is None:
        return None
    owner, title, room = parsed
    if owner == "olive" and satellite:
        # The existing automation owns these sentences. Do not play twice.
        return None
    if owner == "my":
        return "Whose playlist? Repeat the request with Josh's or Justin's name."
    if owner != "olive" and not title:
        return "Say the playlist name and either living room or Whole House."
    player = _ROOM if room else _GROUP
    if not exposed_entities.async_should_expose(hass, conversation.DOMAIN, player) or (
        user is not None and not user.permissions.check_entity(player, POLICY_CONTROL)
    ):
        return "I can't control that player."
    state = hass.states.get(player)
    if state is None or state.state in ("unknown", "unavailable"):
        return "That player is unavailable."
    if owner == "olive":
        return player, "builtin://playlist/Olive's Rainforest Music"
    uri, error = await _lookup(hass, owner, title)
    return error or (player, uri)


async def handle(hass, question, context, user, *, satellite=False):
    try:
        result = await resolve(hass, question, user, satellite=satellite)
        if not isinstance(result, tuple):
            return result
        player, uri = result
        await hass.services.async_call(
            "music_assistant", "play_media",
            {"entity_id": player, "media_id": uri, "media_type": "playlist", "enqueue": "replace"},
            blocking=True, context=context,
        )
        where = "in the living room" if player == _ROOM else "on Whole House"
        return f"Playing the playlist {where}."
    except Exception:
        # A service might already have run. Never delegate or retry this turn.
        return "I couldn't confirm playlist playback."


def register(hass):
    from homeassistant.components.conversation.agent_manager import get_agent_manager

    async def on_playlist(request, _match):
        user = None
        if request.context.user_id:
            user = await hass.auth.async_get_user(request.context.user_id)
            if user is None:
                return "I can't control that player."
        return await handle(hass, request.text, request.context, user, satellite=True)

    prefix = "[(can|could|will|would) you] [please] play "
    return get_agent_manager(hass).register_trigger(
        [prefix + "{title} playlist [{destination}]", prefix + "[{owner}] playlist {title}"],
        on_playlist,
    )
