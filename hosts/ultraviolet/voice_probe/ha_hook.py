"""In-process adapter for HA 2026.12.0. Importing does not install it."""

from dataclasses import replace
from functools import wraps
import sys

from aioesphomeapi.model import (
    MediaPlayerFormatPurpose, MediaPlayerInfo, MediaPlayerEntityState, MediaPlayerState,
    SwitchInfo, SwitchState,
    VoiceAssistantFeature as Feature,
)
from homeassistant.components import voice_support
from homeassistant.components.assist_pipeline.default_pipeline import _DefaultPipelineProcessor
from homeassistant.components.assist_satellite import DATA_COMPONENT
from homeassistant.components.esphome.assist_satellite import EsphomeAssistSatellite
from homeassistant.components.esphome.ffmpeg_proxy import FFmpegProxyView, DATA_FFMPEG_PROXY
from homeassistant.config_entries import ConfigEntryState
from homeassistant.const import __version__
from homeassistant.helpers import device_registry as dr, entity_registry as er
from homeassistant.helpers.start import async_at_started

from .contract import EXPECTED, Installed, Compatibility


def require(condition):
    if not condition:
        raise RuntimeError("voice probe safety check failed")


def observe(sat, owner, playing=False):
    """Run on HA's loop, including immediately before sending media."""
    hass, entry, cli = sat.hass, sat.config_entry, sat.cli
    data = entry.runtime_data
    info = data.device_info
    require(entry.state is ConfigEntryState.LOADED
            and str(hass.config.internal_url) == f"http://{EXPECTED.ha_address}:8123")
    peers = hass.config_entries.async_entries("esphome")
    candidates = [e for e in peers if e.data.get("host") == EXPECTED.address
                  or (hasattr(e, "runtime_data")
                      and e.runtime_data.client.connected_address == EXPECTED.address)]
    require(len(candidates) == 1 and candidates[0] is entry
            and data is sat._entry_data and data.available and not data.stale_state
            and cli is data.client and cli.is_connected and entry.data.get("noise_psk")
            and cli.connected_address == EXPECTED.address and entry.data["port"] == 6053)
    mac = dr.format_mac(info.mac_address)
    devices = dr.async_entries_for_config_entry(dr.async_get(hass), entry.entry_id)
    device, = devices
    require(device.id == data.main_device_entry_id and entry.unique_id == mac
            and (dr.CONNECTION_NETWORK_MAC, mac) in device.connections
            and [e.entry_id for e in peers if e.unique_id == mac] == [entry.entry_id])
    entities = er.async_entries_for_device(er.async_get(hass), device.id, include_disabled_entities=True)
    entity, = (e for e in entities if e.domain == "assist_satellite")
    require(entity.config_entry_id == entry.entry_id and entity.entity_id == sat.entity_id
            and hass.data[DATA_COMPONENT].get_entity(entity.entity_id) is sat
            and hass.states.is_state(sat.entity_id, "idle")
            and sat.timer_list_entity_id and hass.states.is_state(sat.timer_list_entity_id, "0")
            and not data.assist_pipeline_state and sat._is_running
            and (sat._pipeline_task is None or sat._pipeline_task.done())
            and sat._tts_streaming_task is None and sat._audio_queue.empty()
            and DATA_FFMPEG_PROXY in hass.data)
    mute, = (k for k, v in data.info[SwitchInfo].items() if v.name == "Mute")
    state = data.state[SwitchState][mute]
    player, = data.info[MediaPlayerInfo]
    require(any(f.purpose == MediaPlayerFormatPurpose.ANNOUNCEMENT
                and (f.format, f.sample_rate, f.num_channels, f.sample_bytes) == ("flac", 48000, 1, 2)
                for f in data.info[MediaPlayerInfo][player].supported_formats))
    media = data.state[MediaPlayerEntityState][player]
    allowed = {MediaPlayerState.IDLE}
    if playing:
        allowed.add(MediaPlayerState.ANNOUNCING)
    require(not state.missing_state and not state.state and not media.muted
            and media.volume > 0 and media.state in allowed and player[0] == 0)
    version = data.api_version
    installed = Installed(replace(EXPECTED, firmware_project=info.project_name,
                                  firmware_version=info.project_version),
                          entry.entry_id, device.id, mac, __version__, info.esphome_version,
                          f"{version.major}.{version.minor}")
    needed = Feature.API_AUDIO | Feature.WAKE_WORD_AUDIO | Feature.VOICE_ASSISTANT | Feature.ANNOUNCE
    client = hass.data.get(voice_support.DATA_CLIENT)
    compatible = Compatibility(
        True, installed.target == EXPECTED and installed.esphome_version == "2026.11.2",
        __version__ == "2026.12.0",
        installed.api_version == "1.19" and (info.voice_assistant_feature_flags & needed) == needed,
        bool(client and str(client.url) == "http://127.0.0.1:10900"
             and voice_support.async_verifies_wake_word(hass, "Hey Google")
             and "hey_google" in sat._satellite_config.active_wake_words
             and "hey_google_verified" in _DefaultPipelineProcessor._async_execute.__code__.co_names
             and "hey_google_verified" in voice_support.WakeWordAccepted.__annotations__),
        bool(owner and sat._unsubscribe_voice_assistant is owner and sat._wake_word_audio_subscribed),
    )
    require(all(vars(compatible).values()))
    return installed, compatible, player[1]


def install(controller, *, terminal=None):
    """Install before HA registers the proxy and subscribes, once per process."""
    from .ha import Route, Session
    from .ha_runtime import verify

    cls = EsphomeAssistSatellite
    subscribe = cls._async_subscribe_voice_assistant
    get = FFmpegProxyView.get
    route = None

    @wraps(get)
    async def proxy(view, request, device_id, filename):
        if route and route.matches(device_id, filename):
            return await route.serve(request)
        return await get(view, request, device_id, filename)

    @wraps(subscribe)
    def bind(sat):
        nonlocal route
        # HA initially subscribes without pre-roll, then negotiates it
        # after _update_satellite_config. Wrap only the latter binding.
        if route is not None and route.sat is sat:
            route.disable()
        if (route is not None or sat.cli.connected_address != EXPECTED.address
                or not sat._device_can_send_wake_word_audio or not sat._wake_word_audio_wanted):
            return subscribe(sat)
        route = Route(sat, verify)
        # aioesphomeapi captures bound callbacks. Supply them only during
        # HA's own subscription, preserving the instance's methods afterwards.
        names = ("handle_pipeline_start", "handle_audio", "handle_pipeline_stop")
        require(all(n not in vars(sat) for n in names))
        try:
            sat.handle_pipeline_start = route.start
            sat.handle_audio = route.audio
            sat.handle_pipeline_stop = route.end
            subscribe(sat)
            route.owner = sat._unsubscribe_voice_assistant
        finally:
            for name in names:
                delattr(sat, name)

        async def ready(hass):
            if cls._async_subscribe_voice_assistant is not bind:
                return
            session = Session(route, hass.loop)
            if terminal is not None:
                def operator_stop():
                    hass.loop.remove_reader(terminal)
                    route.disable()

                hass.loop.add_reader(terminal, operator_stop)
                print("Press Enter to stop the probe immediately", flush=True)
            try:
                await hass.async_add_executor_job(controller, session)
            finally:
                if terminal is not None:
                    hass.loop.remove_reader(terminal)
                route.disable()

        async_at_started(sat.hass, ready)

    cls._async_subscribe_voice_assistant = bind
    FFmpegProxyView.get = proxy

    def remove():
        try:
            if route:
                route.disable()
        finally:
            cls._async_subscribe_voice_assistant = subscribe
            FFmpegProxyView.get = get

    return remove

def attended(controller):
    """Foreground replacement for the last call in the pinned hass wrapper."""
    from homeassistant.__main__ import main

    require(sys.stdin.isatty() and input("Type living-room to load the probe: ") == "living-room")
    remove = install(controller, terminal=sys.stdin.fileno())
    try:
        return main()
    finally:
        remove()
