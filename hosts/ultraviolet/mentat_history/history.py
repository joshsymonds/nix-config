"""Private voice diagnostics. Only the batch exporter accesses the NAS."""
import argparse
import asyncio
import base64
import binascii
from collections import Counter
from contextlib import closing
from datetime import datetime
import json
import math
import os
from pathlib import Path
import re
import signal
import sqlite3
import sys
import time
import wave

DB = Path("/var/lib/mentat-history/history.db")
SOCKET = Path("/run/mentat-history/events.sock")
MAX_LINE = 262144
UUID = r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}"
FIELDS = {
    "session": rf"(?:voice-android|voice-house-v1|wake)-{UUID}|ha-[\w.:-]{{1,128}}|account-elevenlabs",
    "event": r"[a-z][a-z0-9_]*(?:\.[a-z][a-z0-9_]*)+",
    "at": r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z",
    "turn": rf"{UUID}|[0-9a-f]{{32}}",
    "claim": UUID,
    "model": r"[\w./:@+-]{1,128}",
    "tool": r"[\w.:-]{1,128}",
    "language": r"[\w-]{1,32}",
    "outcome": r"[\w.-]{1,64}",
    "device": r"[\w.:-]{1,255}",
}


def clip_audio(data):
    """The only audio history field is a bounded pre-trigger PCM snapshot."""
    if set(data) != {"session", "claim", "event", "device", "at", "outcome", "metrics", "pcm16le"}:
        return None
    encoded = data["pcm16le"]
    if (data["event"] != "wake.clip" or data["session"] != "wake-" + data["claim"]
            or data["outcome"] not in ("won", "lost")
            or not isinstance(encoded, str) or len(encoded) > 128000):
        return None
    try:
        pcm = base64.b64decode(encoded, validate=True)
    except (ValueError, binascii.Error):
        return None
    if not 2 <= len(pcm) <= 96000 or len(pcm) % 2:
        return None
    expected = dict(sample_rate_hz=16000, samples=len(pcm) // 2, duration_ms=len(pcm) / 32)
    return pcm if data["metrics"] == expected else None


def valid(data):
    if not isinstance(data, dict) or not {"session", "event", "at"} <= data.keys():
        return False
    for key, value in data.items():
        if key in FIELDS:
            if (not isinstance(value, str) or len(value) > 255
                    or not re.fullmatch(FIELDS[key], value, re.ASCII)):
                return False
        elif key == "pcm16le":
            if data["event"] != "wake.clip":
                return False
        elif key == "text":
            if not isinstance(value, str):
                return False
        elif key in ("index", "ms"):
            if type(value) not in (int, float) or not 0 <= value <= 2**53:
                return False
        elif key == "metrics":
            if not isinstance(value, dict) or len(value) > 64:
                return False
            if any(not re.fullmatch("[a-z][a-z0-9_]{0,63}", name)
                   or not isinstance(number, (int, float)) or not math.isfinite(number)
                   for name, number in value.items()):
                return False
        else:
            return False
    datetime.fromisoformat(data["at"])
    return data["event"] != "wake.clip" or clip_audio(data) is not None


def initialize(path):
    db = sqlite3.connect(path, timeout=2)
    db.execute("PRAGMA journal_mode=WAL")
    page = db.execute("PRAGMA page_size").fetchone()[0]
    db.execute(f"PRAGMA max_page_count={1024**3 // page}")
    db.executescript("""
        CREATE TABLE IF NOT EXISTS events(
            id INTEGER PRIMARY KEY AUTOINCREMENT, received INTEGER NOT NULL,
            payload TEXT NOT NULL, archived INTEGER);
        CREATE INDEX IF NOT EXISTS pending ON events(id) WHERE archived IS NULL;
        CREATE INDEX IF NOT EXISTS expiry ON events(archived) WHERE archived IS NOT NULL;
    """)
    return db


def prune(db, now):
    with db:
        db.execute("DELETE FROM events WHERE archived < ?", (now - 7 * 86400,))


class Collector:
    def __init__(self):
        self.queue = asyncio.Queue(maxsize=256)
        self.dropped = 0
        self.connections = set()

    async def accept(self, reader, writer):
        if len(self.connections) >= 32:
            self.dropped += 1
            writer.close()
            return
        self.connections.add(writer)
        try:
            async with asyncio.timeout(3):
                while line := await reader.readline():
                    if len(line) > MAX_LINE or not line.endswith(b"\n"):
                        raise ValueError
                    data = json.loads(line.decode())
                    if not valid(data):
                        raise ValueError
                    payload = json.dumps(data, ensure_ascii=False, separators=(",", ":"), allow_nan=False)
                    if len(payload.encode()) >= MAX_LINE:
                        raise ValueError
                    self.queue.put_nowait((int(time.time()), payload))
        except (ValueError, OverflowError, RecursionError, OSError, asyncio.QueueFull):
            self.dropped += 1
        finally:
            writer.close()
            self.connections.discard(writer)

    async def run(self, db, path, stop):
        server = await asyncio.start_unix_server(self.accept, path=path, limit=MAX_LINE, backlog=64)
        path.chmod(0o660)
        maintenance = warn = 0
        async with server:
            while True:
                if stop.is_set():
                    server.close()
                    for writer in self.connections:
                        writer.close()
                    await server.wait_closed()
                now = time.monotonic()
                if now >= maintenance:
                    prune(db, int(time.time()))
                    maintenance = now + 3600
                if self.dropped and (stop.is_set() or now >= warn):
                    print(f"Voice history discarded {self.dropped} record(s) or connections",
                          file=sys.stderr, flush=True)
                    warn = now + 60
                    self.dropped = 0
                if stop.is_set() and self.queue.empty():
                    return
                try:
                    first = await asyncio.wait_for(self.queue.get(), timeout=1)
                except TimeoutError:
                    continue
                await asyncio.sleep(0.1)
                batch = [first] + [self.queue.get_nowait() for _ in range(self.queue.qsize())]
                try:
                    with db:
                        db.executemany("INSERT INTO events(received,payload) VALUES(?,?)", batch)
                except sqlite3.Error:
                    self.dropped += len(batch)


async def serve():
    stop = asyncio.Event()
    for sig in (signal.SIGTERM, signal.SIGINT):
        asyncio.get_running_loop().add_signal_handler(sig, stop.set)
    with closing(initialize(DB)) as db:
        await Collector().run(db, SOCKET, stop)


def stats(events):
    counts, totals, models = Counter(), Counter(), Counter()
    quota, limits, wakes, timings = {}, {}, Counter(), {}
    for row in events:
        event = row["event"]
        counts[event] += 1
        metrics = row.get("metrics", {})
        if event == "model.quota":
            window = next((k.removeprefix("rate_limit_type_") for k, v in metrics.items()
                           if k.startswith("rate_limit_type_") and v), "unspecified")
            limits[window] = {"at": row["at"], "outcome": row.get("outcome"), **metrics}
        if event == "wake.result":
            wakes[row.get("device", "unknown") + "." + row.get("outcome", "unknown")] += 1
        if event == "model.invocation":
            models[row.get("model", "unknown")] += 1
        if event == "turn.result":
            for key in ("session_ready_ms", "first_text_delta_ms", "done_ms"):
                if key in metrics:
                    count, total = timings.get(key, (0, 0))
                    timings[key] = count + 1, total + metrics[key]
            for name in ("cost_usd", "input_tokens", "output_tokens",
                         "cache_read_input_tokens", "cache_creation_input_tokens"):
                if name in metrics:
                    totals[name] += metrics[name]
        if event == "account.quota":
            quota = {"at": row["at"], "outcome": row.get("outcome"), **metrics}
        if event in ("stt.usage", "session.close", "tts.usage", "tts.input"):
            for name in ("stt_audio_seconds", "tts_characters", "tts_synthesized_seconds"):
                if name in metrics:
                    totals[name] += metrics[name]
        if event in ("tts.done", "tts.error", "tts.interrupted") and row["session"].startswith("voice-house-"):
            totals["tts_synthesized_seconds"] += metrics.get("tts_synthesized_seconds", 0)
    means = {name: round(total / count, 2) for name, (count, total) in timings.items()}
    return dict(events=counts, totals=totals, models=models, elevenlabs=quota,
                model_limits=limits, wakes=wakes, averages=means)


def write_clip(rows, claim, output):
    for record in rows:
        if record.get("event") != "wake.clip" or record.get("claim") != claim:
            continue
        if not valid(record) or (pcm := clip_audio(record)) is None:
            raise SystemExit("Invalid wake clip")
        with wave.open(output, "wb") as wav:
            wav.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
            wav.writeframes(pcm)
        return
    raise SystemExit("No clip found for that claim")


def display(payload):
    record = json.loads(payload)
    if record.pop("pcm16le", None) is not None:
        return json.dumps(record, separators=(",", ":"))
    return payload


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--serve", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--minutes", type=int, default=60)
    parser.add_argument("--session", default="", help="session ID prefix")
    parser.add_argument("--clip", metavar="CLAIM", help="write one wake WAV to stdout by exact claim UUID")
    parser.add_argument("--from-stdin", action="store_true", help="read decrypted JSONL from stdin with --clip")
    parser.add_argument("--stats", action="store_true", help="show aggregate counts without text")
    args = parser.parse_args()
    if args.from_stdin and not args.clip:
        parser.error("--from-stdin requires --clip")
    if args.clip is not None:
        if not re.fullmatch(UUID, args.clip) or args.serve or args.stats or args.session:
            parser.error("--clip needs a single claim UUID")
        if sys.stdout.isatty():
            parser.error("redirect the WAV to a private file or pipe")
        if args.from_stdin:
            write_clip((json.loads(line) for line in sys.stdin.buffer), args.clip, sys.stdout.buffer)
            return
    if args.serve:
        os.umask(0o077)
        asyncio.run(serve())
        return
    with closing(sqlite3.connect(f"file:{DB}?mode=ro", uri=True)) as db:
        if args.clip:
            clips = db.execute("""SELECT payload FROM events
                WHERE json_extract(payload,'$.event')='wake.clip'
                AND json_extract(payload,'$.claim')=? ORDER BY id DESC LIMIT 1""", (args.clip,))
            write_clip((json.loads(row[0]) for row in clips), args.clip, sys.stdout.buffer)
            return
        rows = db.execute("""SELECT payload FROM events WHERE received>=?
            AND instr(json_extract(payload,'$.session'),?)=1 ORDER BY id""",
                          (int(time.time()) - args.minutes * 60, args.session))
        if args.stats:
            print(json.dumps(stats(json.loads(payload) for payload, in rows), indent=2))
        else:
            for payload, in rows:
                print(display(payload))


if __name__ == "__main__":
    main()
