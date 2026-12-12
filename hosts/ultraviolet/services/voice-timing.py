"""Where a Home Assistant voice turn's time went.

For the newest N runs of the assist pipeline that the living-room satellite
uses, print each run's stage offsets, then the mentatd 'turn timing' line for
the turn that ran inside the run's intent stage. With --tts, also time how
long HA's TTS takes to produce its first audio byte for a fixed sentence.

The HA long-lived token is read from
${XDG_CONFIG_HOME:-~/.config}/home-assistant/token, the file hass-cli reads.
"""

import argparse
import datetime as dt
import json
import math
import os
import secrets
import subprocess
import sys
import time
import urllib.error
import urllib.request

from websockets.exceptions import WebSocketException
from websockets.sync.client import connect

HA_HTTP = "http://127.0.0.1:8123"
HA_WS = "ws://127.0.0.1:8123/api/websocket"
TIMEOUT_S = 30
# Journal reads widen the run window by this much on each side, so a turn
# logged just outside the intent stage still lands in the read.
JOURNAL_MARGIN_S = 60
STAGES = (
    "stt-vad-start",
    "stt-vad-end",
    "stt-end",
    "intent-start",
    "intent-end",
    "tts-start",
)
TTS_SENTENCE = "This is a voice timing check."


class VoiceTimingError(Exception):
    """A failure reported to the user as one line, with exit status 1."""


def read_token():
    config_home = os.environ.get("XDG_CONFIG_HOME") or os.path.join(
        os.path.expanduser("~"), ".config"
    )
    path = os.path.join(config_home, "home-assistant", "token")
    try:
        with open(path, encoding="utf-8") as handle:
            token = handle.read().strip()
    except OSError as err:
        raise VoiceTimingError(
            f"cannot read the HA token at {path}: {err}"
        ) from err
    if not token:
        raise VoiceTimingError(f"the HA token file {path} is empty")
    return token


def parse_time(text):
    try:
        moment = dt.datetime.fromisoformat(text)
    except (TypeError, ValueError) as err:
        raise VoiceTimingError(f"unparseable timestamp {text!r}") from err
    if moment.tzinfo is None:
        moment = moment.replace(tzinfo=dt.UTC)
    return moment


def ms_between(earlier, later):
    return round((later - earlier).total_seconds() * 1000)


def ms(value):
    return "-" if value is None else f"{value} ms"


def positive_int(text):
    value = int(text)
    if value < 1:
        raise argparse.ArgumentTypeError(f"must be at least 1, got {value}")
    return value


class HomeAssistant:
    """An authenticated websocket session to Home Assistant."""

    def __init__(self, token):
        self._token = token
        self._ws = None
        self._last_id = 0

    def __enter__(self):
        try:
            self._ws = connect(HA_WS, open_timeout=TIMEOUT_S)
        except (OSError, WebSocketException) as err:
            raise VoiceTimingError(
                f"cannot connect to {HA_WS}: {err}"
            ) from err
        if self._recv().get("type") != "auth_required":
            raise VoiceTimingError(f"{HA_WS} did not ask for auth")
        self._send({"type": "auth", "access_token": self._token})
        reply = self._recv()
        if reply.get("type") != "auth_ok":
            detail = reply.get("message", reply.get("type"))
            raise VoiceTimingError(f"HA refused the token: {detail}")
        return self

    def __exit__(self, *_exc_info):
        self._ws.close()

    def _send(self, message):
        try:
            self._ws.send(json.dumps(message))
        except (OSError, WebSocketException) as err:
            raise VoiceTimingError(f"HA websocket send failed: {err}") from err

    def _recv(self):
        try:
            raw = self._ws.recv(timeout=TIMEOUT_S)
        except (OSError, WebSocketException) as err:
            raise VoiceTimingError(
                f"HA websocket receive failed: {err}"
            ) from err
        try:
            message = json.loads(raw)
        except ValueError as err:
            raise VoiceTimingError(
                f"HA websocket sent non-JSON: {raw!r}"
            ) from err
        if not isinstance(message, dict):
            raise VoiceTimingError(f"HA websocket sent non-object: {raw!r}")
        return message

    def call(self, command, **fields):
        """Run one websocket command and return its result."""
        self._last_id += 1
        msg_id = self._last_id
        self._send({"id": msg_id, "type": command, **fields})
        reply = self._recv()
        if reply.get("id") != msg_id:
            raise VoiceTimingError(f"{command}: unexpected reply {reply!r}")
        if not reply.get("success"):
            error = reply.get("error") or {}
            raise VoiceTimingError(
                f"{command} failed: {error.get('code')}: "
                f"{error.get('message')}"
            )
        return reply.get("result")


def http_post_json(path, token, body):
    request = urllib.request.Request(
        HA_HTTP + path,
        data=json.dumps(body).encode("utf-8"),
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(request, timeout=TIMEOUT_S) as response:
            return json.loads(response.read())
    except urllib.error.HTTPError as err:
        detail = err.read().decode("utf-8", errors="replace")
        raise VoiceTimingError(
            f"HA POST {path} returned {err.code}: {detail}"
        ) from err
    except (OSError, ValueError) as err:
        raise VoiceTimingError(f"HA POST {path} failed: {err}") from err


def is_living_room_assistant(state):
    """Whether a state is a living-room assistant select (see the caller)."""
    entity_id = state["entity_id"]
    attributes = state.get("attributes") or {}
    friendly_name = attributes.get("friendly_name") or ""
    if not entity_id.startswith("select."):
        return False
    if not entity_id.endswith(("_assistant", "_pipeline")):
        return False
    return "living" in entity_id.lower() or "living" in friendly_name.lower()


def living_room_assistant(states):
    """The one select entity holding the living-room satellite's pipeline.

    A state matches when its entity_id starts with "select.", ends with
    "_assistant" or "_pipeline", and "living" appears case-insensitively in
    its entity_id or in attributes.friendly_name. A state without attributes
    or without a friendly_name is matched on its entity_id alone.
    """
    matches = [state for state in states if is_living_room_assistant(state)]
    if len(matches) != 1:
        found = ", ".join(state["entity_id"] for state in matches) or "none"
        raise VoiceTimingError(
            f"expected one living-room assistant select, found {found}; "
            "pass --pipeline <id>"
        )
    return matches[0]


def choose_pipeline(ha, override):
    listing = ha.call("assist_pipeline/pipeline/list")
    pipelines = listing["pipelines"]
    if override is not None:
        key, value = "id", override
    else:
        chosen = living_room_assistant(ha.call("get_states"))["state"]
        if chosen == "preferred":
            key, value = "id", listing["preferred_pipeline"]
        else:
            key, value = "name", chosen
    matches = [pipeline for pipeline in pipelines if pipeline[key] == value]
    if len(matches) != 1:
        raise VoiceTimingError(
            f"no single pipeline with {key} {value!r}; pass --pipeline <id>"
        )
    return matches[0]


def newest_runs(ha, pipeline_id, count):
    listing = ha.call(
        "assist_pipeline/pipeline_debug/list", pipeline_id=pipeline_id
    )
    runs = sorted(
        listing["pipeline_runs"],
        key=lambda run: parse_time(run["timestamp"]),
        reverse=True,
    )
    return runs[:count]


def summarize_run(run, events):
    """A run's stage offsets in ms, its base, and its intent window."""
    times = {}
    for event in events:
        times.setdefault(event["type"], parse_time(event["timestamp"]))
    if "wake_word-end" in times:
        base_label, base = "wake_word-end", times["wake_word-end"]
    else:
        base_label, base = "first event", min(times.values(), default=None)
    offsets = {}
    if base is not None:
        offsets = {
            stage: ms_between(base, times[stage])
            for stage in STAGES
            if stage in times
        }
    window = None
    if "intent-start" in times and "intent-end" in times:
        window = (times["intent-start"], times["intent-end"])
    return {
        "run": run,
        "base_label": base_label,
        "offsets": offsets,
        "window": window,
    }


def print_run(summary):
    run = summary["run"]
    print(f"run {run['pipeline_run_id']} at {run['timestamp']}")
    if not summary["offsets"]:
        print("  no stage events recorded")
        return
    print(f"  offsets from {summary['base_label']}:")
    for stage, offset in summary["offsets"].items():
        print(f"    {stage:<14} +{offset} ms")


def turn_timing_lines(start, end):
    """The mentatd 'turn timing' entries journaled between start and end."""
    since = int(start.timestamp()) - JOURNAL_MARGIN_S
    until = math.ceil(end.timestamp()) + JOURNAL_MARGIN_S
    command = [
        "journalctl",
        "-u",
        "mentatd",
        "-o",
        "cat",
        "--no-pager",
        f"--since=@{since}",
        f"--until=@{until}",
    ]
    try:
        result = subprocess.run(
            command, capture_output=True, text=True, check=False
        )
    except OSError as err:
        raise VoiceTimingError(f"cannot run journalctl: {err}") from err
    if result.returncode != 0:
        raise VoiceTimingError(
            f"journalctl exited {result.returncode}: {result.stderr.strip()}"
        )
    turns = []
    for line in result.stdout.splitlines():
        # mentatd logs one JSON object per line; anything else is journalctl
        # output (such as "-- No entries --"), not a turn.
        if not line.startswith("{"):
            continue
        try:
            entry = json.loads(line)
        except ValueError as err:
            raise VoiceTimingError(
                f"malformed mentatd journal line: {line!r}"
            ) from err
        if entry.get("msg") == "turn timing":
            turns.append(entry)
    return turns


def turn_for_window(window, turns):
    """The turn whose interval overlaps the run's intent window, if any."""
    window_start, window_end = window
    matches = []
    for entry in turns:
        end = parse_time(entry["time"])
        span = entry.get("done_ms") or entry.get("duration_ms") or 0
        start = end - dt.timedelta(milliseconds=span)
        if start <= window_end and end >= window_start:
            overlap = min(end, window_end) - max(start, window_start)
            matches.append((overlap, entry))
    if not matches:
        return None
    return max(matches, key=lambda match: match[0])[1]


def print_turn(entry):
    print(
        f"  origin {entry.get('origin', '-')}, "
        f"outcome {entry.get('outcome', '-')}, "
        f"surface {entry.get('surface') or '-'}"
    )
    print(f"    session ready: {ms(entry.get('session_ready_ms'))}")
    print(f"    first SDK message: {ms(entry.get('first_sdk_message_ms'))}")
    request_starts = entry.get("model_request_ms") or []
    starts = ", ".join(ms(value) for value in request_starts) or "-"
    print(f"    model requests: {entry.get('model_requests', 0)} at {starts}")
    tools = entry.get("tools") or []
    if not tools:
        print("    tools: none")
    for tool in tools:
        print(
            f"    tool {tool['name']}: start {ms(tool.get('start_ms'))}, "
            f"duration {ms(tool.get('duration_ms'))}"
        )
    print(f"    first text: {ms(entry.get('first_text_delta_ms'))}")
    print(f"    done: {ms(entry.get('done_ms'))}")
    print(
        f"    SDK duration {ms(entry.get('duration_ms'))}, "
        f"API duration {ms(entry.get('duration_api_ms'))}, "
        f"turns {entry.get('num_turns', '-')}"
    )


def report_turns(summaries, turns):
    for summary in summaries:
        print(f"run {summary['run']['pipeline_run_id']}")
        if summary["window"] is None:
            print(
                "  no turn timing line was found: the run has no "
                "intent-start..intent-end window"
            )
            continue
        entry = turn_for_window(summary["window"], turns)
        if entry is None:
            print("  no turn timing line was found")
        else:
            print_turn(entry)


def http_first_audio_byte(url):
    try:
        with urllib.request.urlopen(url, timeout=TIMEOUT_S) as response:
            chunk = response.read(1)
    except OSError as err:
        raise VoiceTimingError(f"TTS audio fetch {url} failed: {err}") from err
    if not chunk:
        raise VoiceTimingError(f"TTS audio fetch {url} returned no bytes")


def tts_first_audio_byte(token, pipeline):
    """Return (ms to get the TTS URL, ms from there to first audio byte)."""
    engine = pipeline.get("tts_engine")
    if not engine:
        raise VoiceTimingError(
            f"pipeline {pipeline['name']!r} has no TTS engine"
        )
    # HA's memory cache keys on the message text, so a repeated sentence is
    # served from memory and never synthesized. A per-run suffix forces a
    # fresh synthesis; "cache": False keeps these one-off sentences off disk.
    message = f"{TTS_SENTENCE} Run {secrets.randbelow(10**6):06d}."
    body = {"engine_id": engine, "message": message, "cache": False}
    if pipeline.get("tts_language"):
        body["language"] = pipeline["tts_language"]
    if pipeline.get("tts_voice"):
        body["options"] = {"voice": pipeline["tts_voice"]}
    started = time.monotonic()
    reply = http_post_json("/api/tts_get_url", token, body)
    if "path" not in reply:
        raise VoiceTimingError(f"tts_get_url reply has no path: {reply}")
    requested = time.monotonic()
    http_first_audio_byte(HA_HTTP + reply["path"])
    finished = time.monotonic()
    return (requested - started) * 1000, (finished - requested) * 1000


def run(args):
    token = read_token()
    with HomeAssistant(token) as ha:
        pipeline = choose_pipeline(ha, args.pipeline)
        print(f"pipeline {pipeline['name']} ({pipeline['id']})")
        summaries = []
        for listed in newest_runs(ha, pipeline["id"], args.runs):
            events = ha.call(
                "assist_pipeline/pipeline_debug/get",
                pipeline_id=pipeline["id"],
                pipeline_run_id=listed["pipeline_run_id"],
            )["events"]
            summaries.append(summarize_run(listed, events))
    if not summaries:
        print("no runs recorded for this pipeline")
    for summary in summaries:
        print_run(summary)
    windows = [s["window"] for s in summaries if s["window"] is not None]
    turns = []
    if windows:
        turns = turn_timing_lines(
            min(window[0] for window in windows),
            max(window[1] for window in windows),
        )
    print("turn timing (mentatd journal):")
    report_turns(summaries, turns)
    if args.tts:
        request_ms, audio_ms = tts_first_audio_byte(token, pipeline)
        print(
            f"tts first audio byte: {round(request_ms + audio_ms)} ms "
            f"(tts_get_url {round(request_ms)} ms, "
            f"audio fetch {round(audio_ms)} ms), "
            f"engine {pipeline['tts_engine']}"
        )


def parse_args(argv):
    parser = argparse.ArgumentParser(
        prog="voice-timing",
        description=(
            "Show where the newest voice turns' time went: the pipeline's "
            "stage offsets from Home Assistant, joined with mentatd's turn "
            "timing."
        ),
    )
    parser.add_argument(
        "runs",
        nargs="?",
        type=positive_int,
        default=5,
        metavar="N",
        help="newest pipeline runs to show (default 5)",
    )
    parser.add_argument(
        "--pipeline",
        metavar="ID",
        help="pipeline id to use instead of the living-room satellite's",
    )
    parser.add_argument(
        "--tts",
        action="store_true",
        help="also time HA's TTS to its first audio byte",
    )
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    try:
        run(args)
    except VoiceTimingError as err:
        print(f"voice-timing: {err}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
