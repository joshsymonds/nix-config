"""Exercise the packaged verifier without a network or Home Assistant."""

import asyncio
import json
from pathlib import Path
from unittest.mock import AsyncMock, Mock, patch
import wave

from voice.ctc_wake import CtcWake
from voice.protocol import RunStart, ms_to_bytes
from voice.server import _Run
from voice.verify import MoreAudio, Verdict, VerifyRequest
from voice.wake_kaldi import KaldiVerifier


async def run(verifier, pcm, detection=1500):
    socket = Mock(closed=False, send_json=AsyncMock())
    handler = _Run(verifier, socket)
    handler.begin(RunStart(wake_word_phrase="Hey Google", wake_word_audio_ms=detection))
    # Send pre-roll first, then command audio in 20 ms chunks. This
    # exercises MoreAudio when Kaldi finishes before the 100 ms tail.
    end = ms_to_bytes(detection)
    handler.audio.feed(pcm[:end])
    async with asyncio.timeout(2):
        task = asyncio.create_task(handler.analyse())
        for offset in range(end, len(pcm), ms_to_bytes(20)):
            await asyncio.sleep(0.02)
            if task.done():
                break
            handler.audio.feed(pcm[offset:offset + ms_to_bytes(20)])
        handler.audio.close()
        await task
    socket.send_json.assert_awaited_once()
    return socket.send_json.await_args.args[0]


async def check(verifier):
    pcm = bytes(ms_to_bytes(1700))
    request = VerifyRequest("Hey Google", wake_word_audio_ms=1500)

    async def confirm(margin, length=1700, final=False):
        verdict = Verdict(True, wake_word_audio_ms=1100, detail={"confusable_margin": margin})
        return await verifier._confirm_google(request, verdict, pcm[:ms_to_bytes(length)], final)

    assert (await confirm(0.01)).hey_google_verified
    assert not (await confirm(None)).accepted
    assert not (await confirm(0.04)).accepted  # CTC still loading
    with patch.object(verifier, "ctc", Mock(google_score=AsyncMock(return_value=0.70))):
        assert await confirm(0.04, 1500) == MoreAudio(100)
        assert not (await confirm(0.04, 1599, True)).accepted
        assert (await confirm(0.04)).hey_google_verified
        verifier.ctc.google_score.assert_awaited_once_with(pcm[:ms_to_bytes(1600)])
        for score in (0.71, None, float("nan")):
            verifier.ctc.google_score.return_value = score
            assert not (await confirm(0.04)).accepted

    with (
        patch.object(verifier, "verify", AsyncMock()) as verify,
        patch("voice.server._LOGGER") as log,
    ):
        for failure in (TimeoutError, RuntimeError):
            verify.side_effect = failure
            assert (await run(verifier, pcm))["type"] == "wake-word-rejected"
        log.warning.assert_called()
        log.exception.assert_called()


async def replay(verifier, directory):
    """Print only clip IDs and decisions. Recordings stay on the host."""
    verifier.attach_ctc(CtcWake.load(next(Path("/models").iterdir()), ["hey_google"]))
    for path in sorted(directory.glob("*.json")):
        record = json.loads(path.read_text())
        if record["wake_word_id"] != "hey_google":
            continue
        with wave.open(str(path.with_suffix(".wav"))) as stream:
            pcm = stream.readframes(stream.getnframes())
        event = await run(verifier, pcm, record["detection_ms"])
        output = event["wake_word_output"]
        if event["type"] == "wake-word-end":
            assert output["hey_google_verified"] is True
            assert record["outcome"] == "accepted", path.stem
        else:
            assert event["type"] == "wake-word-rejected"
        print(path.stem, record["outcome"], event["type"], output.get("reason"))


async def main():
    verifier = KaldiVerifier(Path("wake.yaml").resolve())
    await verifier.start()
    try:
        assert verifier.knows("Hey Google")
        await check(verifier)
        if Path("/clips").is_dir():
            await replay(verifier, Path("/clips"))
    finally:
        await verifier.stop()


if __name__ == "__main__":
    asyncio.run(main())
