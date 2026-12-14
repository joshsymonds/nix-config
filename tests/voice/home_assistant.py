"""Run with the patched Home Assistant Python environment, without starting HA."""

import asyncio
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

from homeassistant.components.assist_pipeline.default_pipeline import (
    PipelineEventType,
    PipelineStage,
    _DefaultPipelineProcessor,
)
from homeassistant.components.voice_support.client import AudioRun


async def check(phrase, duration, event, allowed):
    host = Mock(start_stage=PipelineStage.STT, end_stage=PipelineStage.STT)
    host.audio_settings.needs_processor = False
    processor = _DefaultPipelineProcessor(host)
    processor.speech_to_text = AsyncMock(return_value="test")
    request = SimpleNamespace(
        wake_word_phrase=phrase, wake_word_audio_ms=duration, stt_stream=(),
        stt_metadata=object(), intent_input=None,
    )
    run = None
    if event is not None:
        hass = Mock()
        hass.async_create_background_task.side_effect = lambda coro, *a, **kw: coro.close()
        run = AudioRun(hass, Mock(), (), verifies_wake_word=True)
        run.async_close = AsyncMock()
        if event == "timeout":
            run._wake_word_known.wait = AsyncMock(side_effect=TimeoutError)
        else:
            run._async_handle(event)
    processor._async_start_audio_run = AsyncMock(return_value=run)
    await processor.async_execute(request)
    if allowed:
        processor.speech_to_text.assert_awaited_once()
    else:
        processor.speech_to_text.assert_not_awaited()
        host.accept_wake_word.assert_not_called()
        assert host.process_event.call_args.args[0].type == PipelineEventType.WAKE_WORD_REJECTED


async def main():
    def accepted(**extra):
        return {
            "type": "wake-word-end",
            "wake_word_output": {"wake_word_audio_ms": 1100, **extra},
        }

    verified = accepted(hey_google_verified=True)
    await check("Hey Google", 1500, verified, True)
    for event in (
        None, "timeout", accepted(), accepted(hey_google_verified="false"),
        {"type": "wake-word-rejected", "wake_word_output": {"reason": "google_ctc"}},
    ):
        await check("Hey Google", 1500, event, False)
    await check("hey_google", None, None, False)
    await check("hey-google", 0, verified, False)
    await check(None, None, None, True)  # button or follow-up
    await check("Okay Nabu", 1500, accepted(), True)


if __name__ == "__main__":
    asyncio.run(main())
