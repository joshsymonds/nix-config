"""Gnomon: local Hey Google detection and a verified Mentat voice session."""
import asyncio
import base64
from datetime import datetime
from collections import deque
from contextlib import asynccontextmanager, suppress
from dataclasses import dataclass
import json
import math
import os
from pathlib import Path
import re
import sys
import uuid

import aiohttp
from livekit import rtc
import numpy as np
from pymicro_wakeword import MicroWakeWord, MicroWakeWordFeatures

HOST = "ultraviolet.tail82223.ts.net"
SERVER = f"https://{HOST}:8485"
SIGNAL = f"wss://{HOST}:7443"
FRAME = 320  # 10 ms, signed little-endian 16 kHz mono
C920 = r"alsa_input\.usb-046d_HD_Pro_Webcam_C920_[\w-]+\.analog-stereo"
KATANA = r"alsa_output\.usb-Creative_Technology_Ltd_SB_Katana_V2X_[\w-]+\.analog-stereo"
HS80 = r"usb-Corsair_Corsair_HS80_RGB_USB_Gaming_Headset-\d+\."
HEADPHONES = r"alsa_output\." + HS80 + "analog-stereo"
HEADSET_MIC = r"alsa_input\." + HS80 + "(mono-fallback|analog-stereo)"
POLICY = json.dumps({"node.dont-fallback": True, "node.dont-reconnect": True,
                     "node.dont-move": True, "media.name": "Mentat"})


@dataclass(frozen=True)
class Route:
    source: int
    sink: int
    headset: bool


def audio_devices(nodes):
    devices = {}
    for node in nodes:
        if node.get("type") != "PipeWire:Interface:Node":
            continue
        info = node.get("info") or {}
        props = info.get("props", {})
        name = props.get("node.name", "")
        for pattern in (HEADPHONES, HEADSET_MIC, KATANA, C920):
            if not re.fullmatch(pattern, name):
                continue
            kind = "Audio/Source" if name.startswith("alsa_input.") else "Audio/Sink"
            serial = props.get("object.serial")
            devices[pattern] = None
            if (props.get("media.class") != kind or type(serial) is not int or
                    info.get("state") not in ("running", "idle", "suspended")):
                continue
            for audio in info.get("params", {}).get("Props", []):
                if audio.get("mute") is False and not audio.get("softMute") and any(
                    v > 0 for v in audio.get("channelVolumes", [])
                ):
                    devices[pattern] = serial
    return devices


def alarm_sink(nodes):
    devices = audio_devices(nodes)
    return devices.get(HEADPHONES) or devices.get(KATANA)


def route(nodes):
    devices = audio_devices(nodes)
    # Do not switch to a room microphone behind a muted headset.
    headset = HEADPHONES in devices or HEADSET_MIC in devices
    src, dst = (HEADSET_MIC, HEADPHONES) if headset else (C920, KATANA)
    if devices.get(src) and devices.get(dst):
        return Route(devices[src], devices[dst], headset)
    return None


@asynccontextmanager
async def child(*argv, **kwargs):
    proc = await asyncio.create_subprocess_exec(*argv, **kwargs)
    try:
        yield proc
    finally:
        if proc.returncode is None:
            with suppress(ProcessLookupError):
                proc.terminate()
            try:
                await asyncio.wait_for(proc.wait(), 1)
            except TimeoutError:
                with suppress(ProcessLookupError):
                    proc.kill()
                await proc.wait()


async def snapshot(select=route):
    async with child("pw-dump", "-N", stdout=asyncio.subprocess.PIPE) as proc:
        output, _ = await asyncio.wait_for(proc.communicate(), 2)
        if proc.returncode:
            raise RuntimeError("PipeWire snapshot failed")
        return select(json.loads(output))


def music_streams(nodes, sink):
    """Only active music linked to this output. Never adjust the sink itself."""
    outputs = {n["id"] for n in nodes if n.get("type") == "PipeWire:Interface:Node"
               and (n.get("info") or {}).get("props", {}).get("object.serial") == sink}
    sources = {n["info"].get("output-node-id") for n in nodes
               if n.get("type") == "PipeWire:Interface:Link"
               and (n.get("info") or {}).get("input-node-id") in outputs}
    streams = {}
    for node in nodes:
        info = node.get("info") or {}
        props = info.get("props", {})
        serial = props.get("object.serial")
        if (node.get("id") not in sources or type(serial) is not int
                or info.get("state") != "running" or props.get("media.role") != "Music"
                or props.get("media.class") != "Stream/Output/Audio"):
            continue
        for audio in info.get("params", {}).get("Props", []):
            levels = audio.get("channelVolumes", [])
            if (levels and audio.get("mute") is False and not audio.get("softMute")
                    and all(type(v) in (float, int) and 0 <= v <= 1 for v in levels)
                    and max(levels) > .001):
                streams[node["id"], serial] = tuple(levels)
    return streams


async def set_levels(key, levels):
    async with child("pw-cli", "set-param", str(key), "Props",
                     "{ channelVolumes: " + json.dumps(levels) + " }",
                     stdout=asyncio.subprocess.DEVNULL) as proc:
        if await asyncio.wait_for(proc.wait(), .5):
            raise RuntimeError("Music stream disappeared")


@asynccontextmanager
async def duck_music(sink):
    def select(nodes):
        return music_streams(nodes, sink)
    saved = {}
    try:
        with suppress(OSError, RuntimeError, ValueError, TimeoutError):
            for key, before in (await snapshot(select)).items():
                # PipeWire channelVolumes are linear amplitudes, about -4 dB.
                lowered = tuple(v * .64 for v in before)
                saved[key] = (before, lowered)
                await set_levels(key[0], lowered)
        yield
    finally:
        for key, (before, lowered) in saved.items():
            with suppress(OSError, RuntimeError, ValueError, TimeoutError):
                current = (await snapshot(select)).get(key)
                if current and len(current) == len(lowered) and all(
                        math.isclose(a, b, abs_tol=.00001) for a, b in zip(current, lowered)):
                    await set_levels(key[0], before)


def nodes_changed(delta, known):
    # A disconnect only carries id and info=null. Ignore client removals,
    # particularly the pw-dump process used for our own fresh snapshot.
    changed = False
    for obj in delta:
        key = obj.get("id")
        if obj.get("type") == "PipeWire:Interface:Node":
            known.add(key)
        if key in known:
            changed = True
            if "info" in obj and obj["info"] is None:
                known.discard(key)
    return changed


async def routes():
    # -m emits one JSON array at a time. Changes are partial, so refresh
    # the graph on node changes and removals. Ignore client-only changes.
    async with child("pw-dump", "-m", "-N", stdout=asyncio.subprocess.PIPE,
                     limit=1024*1024) as monitor:
        chunk = bytearray()
        first = True
        known = set()
        async for line in monitor.stdout:
            chunk.extend(line)
            if len(chunk) > 16*1024*1024:
                raise ValueError("oversized graph")
            if not line.startswith(b"]"):
                continue
            delta = json.loads(chunk)
            chunk.clear()
            changed = nodes_changed(delta, known)
            if first:
                yield route(delta)
                first = False
            elif changed:
                yield await snapshot()
        raise RuntimeError("audio monitor stopped")


async def supervise(changes, listen):
    current = task = None
    async with asyncio.TaskGroup() as group:
        try:
            async for selected in changes:
                if selected == current and (task is None or not task.done()):
                    continue
                if task:
                    task.cancel()
                    with suppress(asyncio.CancelledError):
                        await task
                    task = None
                current = selected
                if selected:
                    task = group.create_task(listen(selected))
                else:
                    print("Disarmed: no usable microphone and playback pair", flush=True)
        finally:
            if task:
                task.cancel()


class Detector:
    def __init__(self):
        self.model = MicroWakeWord.from_config(Path(__file__).with_name("hey_google.json"))
        self.features = MicroWakeWordFeatures()

    def hit(self, pcm):
        return any(self.model.process_streaming(x) for x in self.features.process_streaming(pcm))

    def close(self):
        self.model.close()


def quality(pcm):
    """Same 10 ms voice/noise percentiles and clipping penalty as Android."""
    frames = np.frombuffer(pcm, dtype="<i2").reshape(-1, 160).astype(float)
    levels = 10 * np.log10(np.maximum(frames.var(axis=1), 1) / 32768**2)
    recent = np.sort(levels[-80:])
    voice = recent[len(recent)*4//5]
    noise = np.sort(levels)[len(levels)//5]
    level = np.clip((voice + 60) / 48, 0, 1)
    contrast = np.clip((voice - noise) / 30, 0, 1)
    clipped = np.mean(np.abs(frames[-80:]) >= 32000)
    return round(float(100 * level * (0.25 + 0.75 * contrast) / (1 + 20 * clipped)))


def device_headers():
    key = (Path(os.environ["CREDENTIALS_DIRECTORY"]) / "device").read_text().strip()
    if not re.fullmatch("[a-f0-9]{64}", key):
        raise ValueError("device credential")
    return {"Authorization": "Bearer " + key}


async def post(path, body, wake=None):
    headers = device_headers()
    if wake:
        headers["X-Mentat-Wake"] = wake
    async with aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=4)) as client:
        async with client.post(SERVER + path, headers=headers, json=body,
                               allow_redirects=False) as response:
            if response.status != 200:
                raise ConnectionError("Mentat unavailable")
            return await response.json()


async def grant(pair, pcm, score):
    claim = str(uuid.uuid4())
    result = await post("/v1/wake/verify", {
        "id": claim, "quality": score, "confidence": 1, "active": False,
        "headset": pair.headset, "pcm16le": base64.b64encode(pcm).decode("ascii"),
    })
    if result.get("won") is not True or result.get("id") != claim:
        return None
    result = await post("/v1/voice/token", {"context": {"time_zone": "America/Los_Angeles"}}, claim)
    if result.get("url") != SIGNAL or not result.get("token"):
        return None
    return result["token"]


def audio_command(record, serial, rate=16000):
    return ("pw-record" if record else "pw-play", "--raw", "--rate", str(rate),
            "--channels", "1", "--format", "s16", "--latency", "20ms",
            "--target", str(serial), "--properties", POLICY, "-")


async def chime(sink):
    t = np.arange(2240) / 16000
    wave = (1800 * np.sin(2 * math.pi * 740 * t) * np.sin(math.pi * t / t[-1])**2)
    async with child(*audio_command(False, sink), stdin=asyncio.subprocess.PIPE) as p:
        await asyncio.wait_for(p.communicate(wave.astype("<i2").tobytes()), 1)
        if p.returncode:
            raise RuntimeError("no listening cue")


async def play(track, pair, apm):
    stream = rtc.AudioStream(track, sample_rate=48000, num_channels=1,
                             frame_size_ms=10, capacity=30)
    try:
        async with child(*audio_command(False, pair.sink, 48000),
                         stdin=asyncio.subprocess.PIPE) as p:
            async for event in stream:
                frame = event.frame
                if not pair.headset and frame.samples_per_channel == 480:
                    apm.process_reverse_stream(frame)
                p.stdin.write(bytes(frame.data))
                await p.stdin.drain()
    finally:
        await stream.aclose()


async def conversation(pair, mic, token, tail):
    room = rtc.Room()
    source = rtc.AudioSource(16000, 1, queue_size_ms=100)
    apm = rtc.AudioProcessingModule(echo_cancellation=not pair.headset, noise_suppression=True)
    if not pair.headset:
        apm.set_stream_delay_ms(60)
    ended = asyncio.Event()
    connected = False
    tasks = set()

    def start(coro):
        task = asyncio.create_task(coro)
        tasks.add(task)
        def completed(done):
            if not done.cancelled() and done.exception():
                ended.set()
        task.add_done_callback(completed)
        return task

    @room.on("track_subscribed")
    def subscribed(track, publication, participant):
        if track.kind == rtc.TrackKind.KIND_AUDIO:
            start(play(track, pair, apm))

    @room.on("disconnected")
    def disconnected(*_):
        ended.set()

    buffer = bytearray(tail)
    async def capture():
        while True:
            raw = await asyncio.wait_for(mic.readexactly(FRAME), 2)
            frame = rtc.AudioFrame(bytearray(raw), 16000, 1, 160)
            apm.process_stream(frame)
            if connected:
                await source.capture_frame(frame)
            elif len(buffer) < 320000:
                buffer.extend(frame.data.cast("B"))

    try:
        async with asyncio.timeout(10):
            start(capture())
            await room.connect(SIGNAL, token)
            track = rtc.LocalAudioTrack.create_audio_track("microphone", source)
            options = rtc.TrackPublishOptions(source=rtc.TrackSource.SOURCE_MICROPHONE,
                                              preconnect_buffer=True)
            pub = await room.local_participant.publish_track(track, options)
            await pub.wait_for_subscription()
            if ended.is_set():
                return
            connected = True
            await room.local_participant.send_bytes(
                bytes(buffer), topic="lk.agent.pre-connect-audio-buffer", compress=False,
                attributes={"trackId": pub.sid, "sampleRate": "16000", "channels": "1"})
            buffer.clear()
        await asyncio.wait_for(ended.wait(), 180)
    finally:
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        with suppress(Exception):
            await asyncio.wait_for(room.disconnect(), 3)
        await source.aclose()


async def listen(pair):
    while True:
        detector = Detector()
        history = deque(maxlen=300)
        try:
            async with child(*audio_command(True, pair.source), stdout=asyncio.subprocess.PIPE,
                             limit=160000) as record:
                mic = record.stdout
                print("Listening: " + ("Corsair HS80" if pair.headset else "C920 and Katana"), flush=True)
                while True:
                    frame = await asyncio.wait_for(mic.readexactly(FRAME), 2)
                    history.append(frame)
                    if detector.hit(frame):
                        break
                before = b"".join(history)
                tail = await asyncio.wait_for(mic.readexactly(10*FRAME), 1)
                if await snapshot() != pair:
                    return
                token = await grant(pair, before + tail, quality(before))
                if token and await snapshot() == pair:
                    print("Verified wake won", flush=True)
                    async with duck_music(pair.sink):
                        if await snapshot() != pair:
                            return
                        await chime(pair.sink)
                        await conversation(pair, mic, token, tail)
        except (OSError, TimeoutError, aiohttp.ClientError, asyncio.IncompleteReadError) as exc:
            print("Audio or service unavailable:", type(exc).__name__, flush=True)
        finally:
            detector.close()
        await asyncio.sleep(1)
        if await snapshot() != pair:
            return


async def timer_stream(timers):
    timeout = aiohttp.ClientTimeout(total=None, sock_connect=6, sock_read=65)
    while True:
        try:
            async with aiohttp.ClientSession(headers=device_headers(), timeout=timeout) as client:
                async with client.get(SERVER + "/v1/desktop/timers", allow_redirects=False,
                                      headers={"X-Mentat-Phone": "desktop-timers"}) as stream:
                    if stream.status != 200:
                        raise ConnectionError()
                    async for raw in stream.content:
                        cmd = json.loads(raw)
                        if cmd.get("kind") == "ping":
                            continue
                        if cmd.get("kind") != "manage_timer":
                            raise ValueError("invalid channel")
                        result = {"id": cmd["id"], "status": "error", "detail": "invalid timer"}
                        try:
                            deadline = datetime.fromisoformat(cmd["expires_at"])
                            if deadline.tzinfo is None:
                                raise ValueError("missing time zone")
                            timers_left = timers.apply(cmd, expires_at=deadline.timestamp())
                            result.update(status="ok", detail=json.dumps(timers_left))
                        except (OSError, ValueError):
                            pass
                        async with client.post(SERVER + "/v1/desktop/timer-results", json=result,
                                               allow_redirects=False, timeout=5) as reply:
                            if reply.status != 204:
                                raise ConnectionError()
        except (OSError, TimeoutError, aiohttp.ClientError, ValueError, KeyError, TypeError):
            pass
        await asyncio.sleep(5)


async def ring(timers):
    # Sound locally even if the server goes away. Never open a microphone.
    while True:
        await asyncio.sleep(0.25)
        for label in timers.expire():
            with suppress(OSError, TimeoutError):
                proc = await asyncio.create_subprocess_exec(
                    str(Path.home() / ".local/state/mentat-desktop/python/bin/notify-send"), "-u", "critical", "--", "Timer finished", label or "Mentat")
                await asyncio.wait_for(proc.wait(), 3)
            for _ in range(4):
                with suppress(OSError, TimeoutError, RuntimeError):
                    sink = await snapshot(alarm_sink)
                    if sink:
                        await chime(sink)
                await asyncio.sleep(0.35)


async def main():
    if "--check" in sys.argv:
        print(await snapshot())
        return
    # The systemd service runs isolated (-I), so load only the installed sibling.
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from desktop_timers import Timers
    timers = Timers(Path.home() / ".local/state/mentat-desktop/timers.json")
    async with asyncio.TaskGroup() as tasks:
        tasks.create_task(timer_stream(timers))
        tasks.create_task(ring(timers))
        tasks.create_task(supervise(routes(), listen))


if __name__ == "__main__":
    asyncio.run(main())
