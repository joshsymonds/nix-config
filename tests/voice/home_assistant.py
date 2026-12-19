"""Exercise the packaged HA verifier and wake gate with synthetic events only."""

import asyncio
from functools import partial
import os
from pathlib import Path
from struct import pack
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from unittest.mock import AsyncMock, MagicMock, Mock, patch
from uuid import UUID

import aiohttp

from homeassistant.components import voice_support
from homeassistant.components.assist_pipeline.const import DATA_LAST_WAKE_UP
from homeassistant.components.assist_pipeline.default_pipeline import (
    PipelineEventType,
    PipelineStage,
    _DefaultPipelineProcessor,
)
from homeassistant.components.assist_pipeline.error import DuplicateWakeUpDetectedError
from homeassistant.components.assist_pipeline.run import PipelineRun
from homeassistant.components.voice_support import client

ENV = "MENTAT_WAKE_KEY_FILE"
SATELLITE = "assist_satellite.synthetic"
KEY = "ab" * 32


def accepted(**extra):
    return {
        "type": "wake-word-end",
        "wake_word_output": {"wake_word_audio_ms": 1100, **extra},
    }


VERIFIED = accepted(hey_google_verified=True)


async def check(session, phrase="Hey Google", duration=1500, event=VERIFIED, *,
                allowed=False, satellite=SATELLITE, cooldown=None, duplicate=False,
                chunks=None):
    """Use the real pipeline, cooldown and VoiceSupportClient, with no sockets."""
    session.reset_mock()
    if cooldown is None:
        cooldown = {}
    hass = Mock(data={DATA_LAST_WAKE_UP: cooldown})
    hass.async_add_executor_job = AsyncMock(side_effect=lambda fn, *args: fn(*args))

    def discard_task(coro, *args, **kwargs):
        # Drive the feeder and inject events synchronously below.
        coro.close()
        return Mock()

    async def source():
        for chunk in chunks:
            yield chunk

    hass.async_create_background_task.side_effect = discard_task
    host = Mock(hass=hass, satellite_id=satellite, start_stage=PipelineStage.STT,
                end_stage=PipelineStage.STT)
    host.accept_wake_word.side_effect = partial(PipelineRun.accept_wake_word, host)
    host.audio_settings.needs_processor = host.audio_settings.is_vad_enabled = False
    processor = _DefaultPipelineProcessor(host)
    processor.speech_to_text = AsyncMock(return_value="test")
    request = SimpleNamespace(
        wake_word_phrase=phrase, wake_word_audio_ms=duration,
        stt_stream=source() if chunks is not None else (),
        stt_metadata=object(), intent_input=None,
    )
    socket = AsyncMock()
    socket.closed = False
    session.ws_connect = AsyncMock(return_value=socket)
    if event is not None:
        support = client.VoiceSupportClient(hass, "127.0.0.1", 10900)
        support.info = client.AppInfo("fake", "1", 1, {"hey_google": None, "okay_nabu": None})
        hass.data[voice_support.DATA_CLIENT] = support
        start = support.async_start_run

        async def inject(metadata, audio):
            run = await start(metadata, audio)
            if run is not None:
                if chunks is not None:
                    run._finished.set()
                    await run._async_feed()
                    assert run._error is None
                    assert [call.args[0] for call in socket.send_bytes.await_args_list] == chunks
                if event == "timeout":
                    run._wake_word_known.wait = AsyncMock(side_effect=TimeoutError)
                else:
                    run._async_handle(event)
            return run

        support.async_start_run = inject
    try:
        await processor.async_execute(request)
    except DuplicateWakeUpDetectedError:
        assert duplicate
    else:
        assert not duplicate
    finally:
        if session.ws_connect.called:
            socket.close.assert_awaited_once()
    if allowed:
        processor.speech_to_text.assert_awaited_once()
        if phrase:
            host.accept_wake_word.assert_called_once_with(phrase)
            assert host.process_event.call_args.args[0].type == PipelineEventType.WAKE_WORD_END
    else:
        processor.speech_to_text.assert_not_awaited()
        if duplicate:
            host.process_event.assert_not_called()
        else:
            host.accept_wake_word.assert_not_called()
            host.process_event.assert_called_once()
            assert host.process_event.call_args.args[0].type == PipelineEventType.WAKE_WORD_REJECTED
    assert hass.async_add_executor_job.await_count <= 1
    return hass.async_add_executor_job


async def exercise(session, key_file):
    os.environ.pop(ENV, None)
    read = await check(session, allowed=True)
    read.assert_not_awaited()
    session.post.assert_not_called()

    os.environ[ENV] = str(key_file)
    key_file.write_text(KEY + "\n")
    for event in (
        None, "timeout", accepted(), accepted(hey_google_verified="false"),
        accepted(hey_google_verified=True, wake_word_audio_ms=0),
        {"type": "wake-word-rejected", "wake_word_output": {"reason": "google_ctc"}},
        {"type": "wake-word-rejected", "wake_word_output": {"reason": "answered_elsewhere"}},
    ):
        read = await check(session, event=event)
        read.assert_not_awaited()
        session.post.assert_not_called()
    for phrase, ms, event, allowed in (
        ("hey_google", None, None, False),
        ("hey-google", 0, VERIFIED, False),
        (None, None, None, True),  # button or follow-up
        ("Okay Nabu", 1500, accepted(), True),
    ):
        read = await check(session, phrase, ms, event, allowed=allowed)
        read.assert_not_awaited()
        session.post.assert_not_called()

    response = session.post.return_value.__aenter__.return_value
    response.status = 200
    ids = set()

    def assert_claim(key, satellite=SATELLITE, *, quality=None):
        session.post.assert_called_once()
        body = session.post.call_args.kwargs["json"]
        uid = UUID(body["id"])
        assert uid.version == 4 and str(uid) == body["id"] and uid not in ids
        ids.add(uid)
        expected = dict(id=str(uid), confidence=1.0, active=False, headset=False)
        expected["satellite"] = satellite
        if quality is not None:
            assert type(body["quality"]) is int
            expected["quality"] = quality
        session.post.assert_called_once_with(
            "http://127.0.0.1:8484/v1/wake/claim", headers={"Authorization": f"Bearer {key}"},
            json=expected, allow_redirects=False,
        )
        assert body["active"] is False and body["headset"] is False

    def reply(won=True):
        return {"id": session.post.call_args.kwargs["json"]["id"], "won": won}

    def frames(amplitude, count):
        return pack("<h", amplitude) * (320 * count)

    response.json = AsyncMock(side_effect=reply)
    reference = frames(100, 25) + frames(4000, 50)
    clipped = frames(-32768, 25)
    alternating = pack("<hh", 0, -4000) * 160
    # 32 clipped samples per loud frame give a 20-point penalty.
    mixed = pack("<hh", 32760, -32760) * 16 + pack("<h", 32759) * 288
    noisy = frames(3000, 3) + frames(3500, 9) + frames(4000, 1) + frames(6000, 2)
    for duration, chunks, quality in (
        (1500, [reference], 89),
        (1500, [frames(100, 25), alternating * 50], 81),
        (1500, [frames(0, 75)], 0),
        (1500, [frames(32767, 75)], 0),
        (1500, [frames(0, 25) + frames(32759, 50)], 100),
        (1500, [frames(100, 25) + frames(-32768, 50)], 70),
        (1500, [frames(100, 25) + mixed * 50], 80),
        (300, [noisy], 30),
        (299, [reference], None),
        (1500, [reference[:-1]], None),  # No waiting for missing pre-roll.
        (1500, [reference[:1], b"", reference[1:639], reference[639:16001],
                reference[16001:-1], reference[-1:] + clipped], 89),
        # Keep only the last 75 whole frames. The verified 1100 ms boundary,
        # trailing 19 ms and post-detection command must not shift the window.
        (2019, [clipped[:-1], clipped[-1:] + reference + clipped], 89),
    ):
        await check(session, duration=duration, chunks=chunks, allowed=True)
        assert_claim(KEY, quality=quality)

    with patch.object(client._WakeQuality, "feed", side_effect=ValueError) as feed:
        await check(session, chunks=[reference, clipped], allowed=True)
        feed.assert_called_once()
        assert_claim(KEY)

    cooldown = {}
    response.json = AsyncMock(side_effect=lambda: reply(False))
    await check(session, cooldown=cooldown)
    assert not cooldown
    assert_claim(KEY)
    response.json = AsyncMock(side_effect=reply)
    read = await check(session, cooldown=cooldown, allowed=True)
    read.assert_awaited_once()
    assert cooldown.keys() == {"Hey Google"}
    assert_claim(KEY)
    # A second win must still pass HA's own duplicate check.
    await check(session, cooldown=cooldown, duplicate=True)
    assert_claim(KEY)
    for phrase, token, suffix, satellite in (
        ("hey_google", "1" * 64, "", "assist_satellite.other"),
        ("HEY-GOOGLE", "2" * 64, "\r\n", SATELLITE),
    ):
        key_file.write_bytes((token + suffix).encode())
        await check(session, phrase, satellite=satellite, allowed=True)
        assert_claim(token, satellite)

    os.environ[ENV] = ""
    await check(session)
    session.post.assert_not_called()
    os.environ[ENV] = str(key_file)
    key_file.unlink()
    await check(session)
    session.post.assert_not_called()
    for raw in ("", KEY.upper(), "g" * 64, KEY[:-1], KEY + "a", KEY + " ", KEY + "\n\n"):
        key_file.write_text(raw)
        await check(session)
        session.post.assert_not_called()
    key_file.write_text(KEY)
    for invalid in (None, "switch.invalid", "assist_satellite." + "a" * 256):
        await check(session, satellite=invalid)
        session.post.assert_not_called()

    for status in (201, 307, 401, 500):
        response.status = status
        await check(session)
        assert_claim(KEY)
    response.status = 200
    for invalid in (
        ValueError("invalid JSON"), TimeoutError(), aiohttp.ClientError(),
        lambda: reply(1), lambda: reply("true"), lambda: {"won": True},
        lambda: {"id": "another", "won": True}, lambda: [reply()],
    ):
        response.json = AsyncMock(side_effect=invalid)
        await check(session)
        assert_claim(KEY)
        response.json.assert_awaited_once()

    # Force a real timeout at the next suspension, without sleeping.
    response.json = AsyncMock(side_effect=asyncio.Event().wait)
    async with asyncio.timeout(2):
        with patch.object(client, "MENTAT_CLAIM_SECONDS", 0):
            await check(session)
            assert_claim(KEY)
            response.json.assert_awaited_once()
    response.json = AsyncMock(side_effect=asyncio.CancelledError)
    try:
        await check(session)
    except asyncio.CancelledError:
        pass
    else:
        raise AssertionError("satellite cancellation was swallowed")


async def main():
    with (
        TemporaryDirectory() as tmp,
        patch.dict(os.environ),
        patch("homeassistant.components.assist_pipeline.run.time",
              SimpleNamespace(monotonic=lambda: 100.0)),
        patch.object(voice_support, "async_is_enabled", return_value=True),
        patch.object(client, "async_get_clientsession", return_value=MagicMock()) as get,
    ):
        await exercise(get.return_value, Path(tmp) / "synthetic")


if __name__ == "__main__":
    asyncio.run(main())
