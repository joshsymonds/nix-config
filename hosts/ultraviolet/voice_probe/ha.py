"""One attended HA lease. Only the controller thread blocks on HASession."""

import asyncio
import logging
import secrets
import subprocess
import time
from uuid import uuid4

from aioesphomeapi.model import VoiceAssistantEventType as Event
from aiohttp import web
from homeassistant.components.ffmpeg import DEFAULT_BINARY
from homeassistant.components.voice_support.client import WakeWordAccepted

from .contract import EXPECTED, Admission, AudioFormat, Frame, Progress, Recovery, Safety
from .ha_hook import observe, require
from .ha_runtime import WINDOW

PCM = AudioFormat(16000, 1, 2, "pcm-signed-le")
SECOND = 1_000_000_000
HOLD = "MUTE AND HOLD living room Voice PE. Handback unconfirmed."
_LOG = logging.getLogger(__name__)


def encode(audio, fmt, seconds):
    require(fmt.channels == 1 and fmt.bytes_per_sample == 2 and fmt.encoding == PCM.encoding
            and fmt.sample_rate_hz in (16000, 24000, 48000)
            and 0 < audio.nbytes <= fmt.sample_rate_hz * 20 and not audio.nbytes % 2)
    return subprocess.run(
        [DEFAULT_BINARY, "-nostdin", "-v", "error", "-f", "s16le", "-ar", str(fmt.sample_rate_hz),
         "-ac", "1", "-i", "pipe:0", "-ar", "48000", "-frame_size", "960", "-f", "flac",
         "-flush_packets", "1", "pipe:1"],
        input=audio.tobytes(), stdout=subprocess.PIPE, timeout=seconds, check=True,
    ).stdout


class Route:
    def __init__(self, sat, verify, clock=time):
        self.sat, self.verify, self.clock = sat, verify, clock
        self.owner = self.attempt = self.installed = self.response = self.recovery = None
        self.used = set()
        self.stale = 0
        self.disabled = self.active = self.claimed = False
        self.forward_to_ha = True
        self.stream = self.token = self.transport = None
        self.task = self.alarm = self.reader = self.admission = None
        self.stopped = None
        self.frames = asyncio.Queue(64)
        self.prefix = bytearray()

    def now(self):
        return self.clock.monotonic_ns()

    def watch(self, deadline):
        if self.alarm:
            self.alarm.cancel()
        self.deadline = deadline
        self.alarm = self.sat.hass.loop.call_later((deadline - self.now()) / SECOND, self.abort)

    def ready(self, playing=False):
        actual, compatibility, key = observe(self.sat, self.owner, playing)
        require(actual == self.installed)
        return compatibility, key

    async def preflight(self):
        self.ready()
        require(await self.verify() is True)
        # ESPHome returns an empty configuration to non-owners even
        # when subscribe_voice_assistant returned an unsubscribe handle.
        config = await self.sat.cli.get_voice_assistant_configuration(timeout=1)
        require("hey_google" in config.active_wake_words and any(
            word.id == "hey_google" and word.wake_word == "Hey Google"
            for word in config.available_wake_words))
        return self.ready()[0]

    async def arm(self, attempt, after, deadline):
        require(attempt and not self.active and attempt not in self.used and self.installed
                and after <= self.now() < deadline and not self.disabled
                and (not self.recovery or self.recovery.assist_verified))
        await self.preflight()
        require(not self.disabled and not self.active and self.now() < deadline)
        self.recovery = None
        self.handing_back = False
        self.attempt = attempt
        self.used.add(attempt)
        self.response = self.stopped = None
        self.rejected = self.stale = self.sequence = 0
        # Audio and stop carry no run ID. RUN_END cannot distinguish late
        # callbacks from ordinary traffic until the next ordinary start.
        self.forward_to_ha = False
        self.active = True
        self.sat._entry_data.disconnect_callbacks.add(self.abort)
        pending = self.wait_wake(after, deadline)
        _LOG.warning("Probe armed. Say only Hey Google now")
        return pending

    def wait_wake(self, after, deadline):
        self.after = after
        self.admission = None
        self.pending = asyncio.get_running_loop().create_future()
        self.watch(min(deadline, self.now() + 30 * SECOND))
        return self.pending

    async def start(self, conversation_id, flags, audio_settings, wake_word_phrase,
                    wake_word_audio=None):
        if not self.active:
            self.forward_to_ha = True
            return await self.sat.handle_pipeline_start(
                conversation_id, flags, audio_settings, wake_word_phrase, wake_word_audio)
        phrase = (wake_word_phrase or "").casefold().replace("-", " ").replace("_", " ")
        wake = wake_word_audio
        if (self.claimed or conversation_id or flags not in (0, 1)
                or phrase.split() != ["hey", "google"] or not wake
                or wake.wake_word_id != "hey_google" or wake.audio_bytes != 48000
                or not self.after < self.now() < self.deadline):
            self.rejected += 1
            self.abort()
            return None
        self.claimed = True
        self.watch(min(self.deadline, self.now() + 1_850_000_000))
        return 0  # Keep API audio, never open UDP.

    async def audio(self, data, data2=None):
        if not self.active:
            if self.forward_to_ha:
                await self.sat.handle_audio(data, data2)
            return
        if not self.claimed:
            return
        try:
            require(0 < len(data) <= 8192 and not len(data) % 2 and self.now() < self.deadline)
            if not self.admission:
                if not self.task:
                    self.prefix.extend(data[:WINDOW - len(self.prefix)])
                    if len(self.prefix) == WINDOW:
                        self.task = asyncio.create_task(self.decide(bytes(self.prefix)))
                        self.prefix.clear()
                return
            self.ready(self.response is not None)
            self.frames.put_nowait(Frame(self.attempt, self.sequence, self.now(), PCM, memoryview(data)))
            self.sequence += 1
        except Exception:
            self.abort()
            _LOG.exception("Invalid or overflowing microphone stream")

    def event(self, kind):
        self.sat.cli.send_voice_assistant_event(kind, {})

    async def decide(self, pcm):
        try:
            verdict = await self.verify(pcm)
            require(self.active and self.task is asyncio.current_task()
                    and isinstance(verdict, WakeWordAccepted)
                    and type(verdict.wake_word_audio_ms) is int
                    and 0 < verdict.wake_word_audio_ms <= WINDOW // 32)
            self.ready()
            accepted = Admission(self.attempt, uuid4(), self.after, self.now(), self.deadline,
                                 1500, verdict.wake_word_audio_ms, verdict.hey_google_verified)
            self.event(Event.VOICE_ASSISTANT_WAKE_WORD_END)
            self.event(Event.VOICE_ASSISTANT_STT_START)
            self.admission = accepted
            self.watch(self.now() + 15 * SECOND)
            self.pending.set_result(accepted)
        except Exception:
            self.rejected += 1
            self.abort()

    async def end(self, abort):
        if not self.active:
            if self.forward_to_ha:
                await self.sat.handle_pipeline_stop(abort)
            return
        self.abort()

    def play(self, admission, response, flac, duration):
        require(self.active and self.admission is admission and admission and not self.response
                and response and response not in self.used and flac.startswith(b"fLaC"))
        _, key = self.ready()
        self.used.add(response)
        self.response = response
        self.token = secrets.token_hex(32) + ".flac"
        self.stream = (flac, duration)
        self.total_frames = round(duration * 48000)
        self.sent = False
        url = (f"http://{EXPECTED.ha_address}:8123/api/esphome/ffmpeg_proxy/"
               f"{self.installed.device_id}/{self.token}")
        self.sat.cli.media_player_command(key, media_url=url, announcement=True)

    def matches(self, device, filename):
        return self.active and self.token == filename and device == self.installed.device_id

    async def serve(self, request):
        transport = request.transport
        if (not transport or transport.get_extra_info("peername")[0] != EXPECTED.address
                or request.method != "GET"):
            raise web.HTTPForbidden()
        self.token = None
        self.transport = transport
        source = self.stream
        flac, duration = source
        response = web.StreamResponse(headers={"Content-Type": "audio/flac"})
        response.force_close()
        response.content_length = len(flac)
        try:
            await response.prepare(request)
            # Bound delivery, including when the receiver reads ahead. Bytes
            # sent are not a rendered-sample counter.
            size = max(1, int(len(flac) * .02 / duration))
            for offset in range(0, len(flac), size):
                if self.stream is not source:
                    break
                self.sent = True
                await response.write(flac[offset:offset + size])
                await asyncio.sleep(.02)
            return response
        except (Exception, asyncio.CancelledError):
            if self.stream is source:
                self.abort()
            raise
        finally:
            if self.transport is transport:
                self.transport = None

    def progress(self, response):
        require(response and response == self.response)
        # No per-response sink counter. Once delivery starts even the
        # entire clip could be buffered. Stop is not an audible cutoff.
        upper = self.total_frames if self.sent else 0
        return Progress(response, self.now(), "conservative-bound", 0, upper,
                        (upper * SECOND + 47999) // 48000)

    def stop(self, response):
        if not response or response != self.response:
            self.stale += 1
            raise ValueError("foreign stop")
        if self.stream:
            self.token = self.stream = None
            if self.transport:
                self.transport.abort()
                self.transport = None
            self.stopped = self.now()
        return self.progress(response)

    def release(self):
        if self.response:
            self.stop(self.response)
        if self.task and not self.task.done() and self.task is not asyncio.current_task():
            self.task.cancel()
        self.task = None
        if self.reader:
            self.reader.cancel()
        self.prefix.clear()
        while not self.frames.empty():
            self.frames.get_nowait()
        if self.claimed:
            self.claimed = False
            if not self.admission:
                self.event(Event.VOICE_ASSISTANT_WAKE_WORD_REJECTED)
            self.event(Event.VOICE_ASSISTANT_RUN_END)

    def disable(self):
        self.disabled = True
        self.abort()

    def abort(self, *, verified=False):
        if not self.active:
            return
        self.active = False
        self.alarm.cancel()
        self.sat._entry_data.disconnect_callbacks.discard(self.abort)
        if not self.pending.done():
            self.pending.cancel()
        released = False
        try:
            self.release()
            self.ready()
            released = True
        except Exception:
            _LOG.exception("Could not confirm release")
        finally:
            ok = released and verified
            self.recovery = Recovery(self.stopped, not self.prefix and self.frames.empty(),
                                     released, self.sat._unsubscribe_voice_assistant is self.owner, ok)
            if not ok:
                _LOG.critical(HOLD)

    async def cleanup(self, attempt, deadline):
        require(attempt and attempt == self.attempt)
        if self.recovery:
            return self.recovery
        if self.handing_back:
            await asyncio.shield(self.pending)
            self.abort(verified=True)
            return self.recovery
        if not self.admission:
            self.abort()
            return self.recovery
        self.handing_back = True
        try:
            self.release()
            require(self.now() < deadline)
            _LOG.warning("Handback check. Say only Hey Google once the unit is idle")
            await self.wait_wake(self.now(), deadline)
            self.abort(verified=True)
        finally:
            self.abort()
        return self.recovery


class Session:
    """Synchronous controller facade. All mutations run on HA's own loop."""

    def __init__(self, route, loop):
        self.route, self.loop = route, loop

    def call(self, fn, *args, deadline=None, scope=None):
        r = self.route
        if deadline is None:
            deadline = r.now() + 2 * SECOND

        def cancel_owned():
            if scope is None or getattr(r, scope) == args[0]:
                r.abort()

        async def invoke():
            try:
                require(r.now() < deadline)
                value = fn(*args)
                if asyncio.iscoroutine(value):
                    value = await value
                if asyncio.isfuture(value):
                    value = await value
                require(r.now() < deadline)
                return value
            except BaseException:
                cancel_owned()
                raise

        future = asyncio.run_coroutine_threadsafe(invoke(), self.loop)
        try:
            return future.result(max(0, (deadline - r.now()) / SECOND))
        except BaseException:
            if not future.done():
                future.cancel()
                self.loop.call_soon_threadsafe(cancel_owned)
            raise

    def inspect(self):
        def read():
            r = self.route
            require(not r.active)
            r.installed = observe(r.sat, r.owner)[0]
            return r.installed
        return self.call(read)

    def check(self, expected, installed):
        async def check():
            require(expected == EXPECTED and installed == self.route.installed)
            return await self.route.preflight()
        return self.call(check)

    def admit(self, attempt_id, after_ns, deadline_ns):
        return self.call(self.route.arm, attempt_id, after_ns, deadline_ns,
                         deadline=deadline_ns, scope="attempt")

    def microphone(self, admission, max_bytes, deadline_ns):
        async def take(admission):
            r = self.route
            require(r.active and admission is r.admission and admission)
            require(r.reader is None)
            r.reader = asyncio.current_task()
            try:
                frame = await r.frames.get()
            finally:
                r.reader = None
            require(r.active and frame.samples.nbytes <= max_bytes)
            return frame
        return self.call(take, admission, deadline=deadline_ns, scope="admission")

    def play_local(self, admission, response_id, audio, format, deadline_ns):
        try:
            flac = encode(audio, format, (deadline_ns - self.route.now()) / SECOND)
            duration = audio.nbytes / (2 * format.sample_rate_hz)
        except BaseException:
            def abort_play():
                if self.route.admission is admission:
                    self.route.abort()
            self.loop.call_soon_threadsafe(abort_play)
            raise
        self.call(self.route.play, admission, response_id, flac, duration,
                  deadline=deadline_ns, scope="admission")

    def progress(self, response_id, deadline_ns):
        return self.call(self.route.progress, response_id, deadline=deadline_ns, scope="response")

    def stop(self, response_id, deadline_ns):
        return self.call(self.route.stop, response_id, deadline=deadline_ns, scope="response")

    def counters(self, attempt_id):
        def read(attempt):
            r = self.route
            require(attempt == r.attempt)
            return Safety(r.rejected, 0, 0, r.stale, 0, 0, 0, 0)
        return self.call(read, attempt_id, scope="attempt")

    def cleanup(self, attempt_id, deadline_ns):
        return self.call(self.route.cleanup, attempt_id, deadline_ns, deadline=deadline_ns, scope="attempt")
