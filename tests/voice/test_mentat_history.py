"""Synthetic collector and subscription tests. No microphone, NAS or provider."""
import asyncio
import base64
import io
import wave
from contextlib import closing
import json
from pathlib import Path
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

HOST = Path(__file__).resolve().parents[2] / "hosts/ultraviolet"
with patch.object(sys, "path", [str(HOST), *sys.path]):
    from mentat_history import history, quota

BASE = dict(session="voice-android-abcdef01-2345-4678-89ab-cdef01234567",
            at="2026-12-19T22:28:01.234Z", event="stt.commit")


class HistoryTest(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.path = root / "socket"
        self.database = root / "history.db"
        self.db = self.enterContext(closing(history.initialize(self.database)))

    def insert(self):
        with self.db:
            self.db.execute("INSERT INTO events(received, payload) VALUES(1, ?)", (json.dumps(BASE),))

    def test_quota_only_when_pending_and_numeric(self):
        with patch.object(quota, "fetch", return_value={
            "character_count": 54, "character_limit": 2500, "next_character_count_reset_unix": 123456,
            "tier": "secret", "max_credit_limit_extension": True,
        }) as fetch:
            quota.snapshot(self.db)
            fetch.assert_not_called()
            self.insert()
            quota.snapshot(self.db)
            fetch.assert_called_once()
        with patch.object(quota, "fetch", side_effect=ValueError("secret")):
            quota.snapshot(self.db)
        rows = [json.loads(row[0]) for row in self.db.execute("SELECT payload FROM events ORDER BY id")]
        self.assertTrue(all(history.valid(row) for row in rows))
        self.assertEqual(rows[1]["metrics"], dict(character_count=54, character_limit=2500,
                                                 next_character_count_reset_unix=123456))
        self.assertEqual(rows[2]["outcome"], "unavailable")
        self.assertNotIn("secret", str(rows))

    def test_prune_only_old_archived(self):
        now = int(time.time())
        for _ in range(3):
            self.insert()
        with self.db:
            self.db.execute("UPDATE events SET archived=1 WHERE id=1")
            self.db.execute("UPDATE events SET archived=? WHERE id=2", (now,))
        history.prune(self.db, now)
        self.assertEqual(self.db.execute("SELECT id FROM events ORDER BY id").fetchall(), [(2,), (3,)])

    async def test_stream_joins_split_unicode_rejects_bad_records_and_flushes_on_shutdown(self):
        collector = history.Collector()
        stop = asyncio.Event()
        row = dict(BASE, text="  Qué\n🌙", turn="a"*32, model="scribe_v3_live")
        line = json.dumps(row, ensure_ascii=False).encode() + b"\n"
        async with asyncio.timeout(5), asyncio.TaskGroup() as group:
            group.create_task(collector.run(self.db, self.path, stop))
            while not self.path.exists():
                await asyncio.sleep(0.01)
            self.assertEqual(self.path.stat().st_mode & 0o777, 0o660)
            for parts in ([line[:line.index(b"\xf0")+1], line[line.index(b"\xf0")+1:] + line],
                          [line[:-1]], [b"x" * (history.MAX_LINE + 1) + b"\n"],
                          [json.dumps(dict(BASE, headers="never")).encode() + b"\n"]):
                reader, writer = await asyncio.open_unix_connection(self.path)
                for part in parts:
                    writer.write(part)
                    await writer.drain()
                writer.write_eof()
                self.assertEqual(await reader.read(), b"")
                writer.close()
                await writer.wait_closed()
            stop.set()
        with closing(history.initialize(self.database)) as db:
            rows = db.execute("SELECT payload FROM events WHERE archived IS NULL ORDER BY id")
            self.assertEqual([json.loads(r[0]) for r in rows], [row, row])

    def test_no_tool_body_or_header_fields(self):
        for bad in [dict(audio="secret"), dict(metrics={"raw": {}}), dict(metrics={"nan": float("nan")}),
                    dict(event="tool args"), dict(turn="bad"), dict(session="chat-123")]:
            self.assertFalse(history.valid({**BASE, **bad}))

    def test_summary_keeps_distinct_quota_windows_and_missing_times(self):
        rows = [dict(BASE, event="model.quota", metrics={"rate_limit_type_" + window: True,
                                                        "utilization": number})
                for window, number in [("five_hour", 0.1), ("seven_day", 0.3), ("five_hour", 0.4)]]
        rows.extend([dict(BASE, event="turn.result", metrics=metrics)
                     for metrics in [{}, {"first_text_delta_ms": 12}, {"first_text_delta_ms": 8}]])
        summary = history.stats(rows)
        self.assertEqual(summary["model_limits"]["five_hour"]["utilization"], 0.4)
        self.assertEqual(summary["model_limits"]["seven_day"]["utilization"], 0.3)
        self.assertEqual(summary["averages"], {"first_text_delta_ms": 10})

    def test_summary_sums_only_final_usage(self):
        metrics = {"cost_usd": 0.4, "input_tokens": 20, "cache_read_input_tokens": 150}
        rows = [dict(BASE, event=kind, metrics=metrics, text="secret", model="opus")
                for kind in ("model.invocation", "model.usage", "turn.result")]
        rows += [dict(BASE, event="tts.usage", metrics={"tts_characters": 30}),
                 dict(BASE, event="stt.usage", metrics={"stt_audio_seconds": 12.4})]
        summary = history.stats(rows)
        self.assertEqual(summary["totals"], {**metrics, "tts_characters": 30, "stt_audio_seconds": 12.4})
        self.assertEqual(summary["models"], {"opus": 1})
        self.assertNotIn("secret", str(summary))

    def test_clip_round_trip_and_safe_display(self):
        claim = "d59654af-0268-4b64-90bb-fe42598ef40d"
        for pcm in (bytes(range(256)) * 375, b"\xff\x80"):
            clip = dict(BASE, event="wake.clip", device="assist_satellite.den",
                        session="wake-" + claim, claim=claim, outcome="lost",
                        pcm16le=base64.b64encode(pcm).decode(),
                        metrics=dict(samples=len(pcm)//2, duration_ms=len(pcm)/32, sample_rate_hz=16000))
            self.assertTrue(history.valid(clip))
            payload = json.dumps(clip)
            self.assertLess(len(payload.encode()), history.MAX_LINE)
            self.assertNotIn("pcm16le", history.display(payload))
            self.assertEqual(json.loads(history.display(payload))["claim"], claim)
            self.assertNotIn("pcm16le", json.dumps(history.stats([clip])))
            output = io.BytesIO()
            history.write_clip([BASE, clip], claim, output)
            output.seek(0)
            with wave.open(output, "rb") as reader:
                self.assertEqual((reader.getnchannels(), reader.getsampwidth(), reader.getframerate()), (1, 2, 16000))
                self.assertEqual(reader.readframes(48001), pcm)
            with self.assertRaisesRegex(SystemExit, "No clip"):
                history.write_clip([clip], "0" * 36, io.BytesIO())

    def test_clip_rejects_wrong_events_lengths_and_metadata(self):
        claim = "d59654af-0268-4b64-90bb-fe42598ef40d"
        clip = dict(BASE, event="wake.clip", device="one", claim=claim, session="wake-" + claim,
                    outcome="won", metrics=dict(samples=1, sample_rate_hz=16000, duration_ms=0.0625))
        self.assertFalse(history.valid(clip))
        clip["pcm16le"] = "AAA="
        self.assertTrue(history.valid(clip))
        for override in (dict(event="stt.commit"), dict(session=BASE["session"]), dict(outcome="manual"),
                         dict(text="hello"), dict(metrics={}), dict(pcm16le="ABCD"),
                         dict(pcm16le="!!!="), dict(pcm16le="A"*128004), dict(pcm16le="")):
            self.assertFalse(history.valid({**clip, **override}))
