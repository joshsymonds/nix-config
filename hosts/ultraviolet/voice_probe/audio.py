"""Single-use, synchronous local probe. See acoustics.md for calibration."""

import math
import struct
import sys
from dataclasses import dataclass
from uuid import UUID

from .contract import Acoustics, AudioFormat, Buffering, Clock, Detection, Frame, Progress

PCM = AudioFormat(16000, 1, 2, "pcm-signed-le")
SAMPLE_NS = 62500
WINDOW = 320
MAX_FRAME_BYTES = 3200
CAPACITY_BYTES = 8 * 32000
MAX_FRAMES = 2048


def _wipe(data):
    data[:] = bytes(len(data))


def _reply(path):
    with open(path, "rb") as stream:
        header = stream.read(44)
        if len(header) != 44:
            raise ValueError("short WAV")
        riff, size, wave, fmt, length, codec, channels, rate, speed, width, bits, tag, n = (
            struct.unpack("<4sI4s4sIHHIIHH4sI", header))
        if ((riff, size, wave, fmt, length, codec, channels, rate, speed, width, bits, tag)
                != (b"RIFF", 36+n, b"WAVE", b"fmt ", 16, 1, 1, 16000, 32000, 2, 16, b"data")
                or not 0 < n <= CAPACITY_BYTES or n % 2 or sys.byteorder != "little"):
            raise ValueError("expected canonical mono PCM16 WAV")
        data = bytearray(n)
        try:
            if stream.readinto(data) != n or stream.read(1):
                raise ValueError("wrong PCM length")
            return data
        except BaseException:
            _wipe(data)
            raise


@dataclass(frozen=True)
class Marks:
    """Independent acoustic annotations on the capture clock, all in ns."""

    clock: Clock
    playback_ns: int | None
    onset_ns: int | None
    cutoff_ns: int | None
    uncertainty_ns: int | None
    resumed: bool | None


def _voice(block, reference, position, floor):
    # Least-squares single-path echo projection around the calibrated lag.
    energy = math.sumprod(block, block)
    best = gain = 0
    echo = None
    for start in range(position - 32, position + 33):
        if start < 0 or start + WINDOW > len(reference):
            continue
        part = reference[start:start + WINDOW]
        power = math.sumprod(part, part)
        dot = math.sumprod(block, part)
        if power and dot * dot / power > best:
            best, gain, echo = dot * dot / power, dot / power, part
    if energy - best < WINDOW * max(400, 3 * floor) ** 2:
        return False, best
    crossings = 0
    previous = False
    for i, value in enumerate(block):
        positive = value > (gain * echo[i] if echo is not None else 0)
        crossings += i > 0 and previous != positive
        previous = positive
    return 2 <= crossings <= 100, best


class Probe:
    """LocalDetector and AcousticAssessment for one admitted reply.

    stop is HASession.stop. listen borrows (PCM, overlap_start, overlap_end)
    with indices in sample frames and returns True, False or None.
    """

    def __init__(self, path, attempt_id: UUID, response_id: UUID, clock: Clock,
                 stop, deadline_ns, *, first_sample_ns, echo_offset_frames,
                 background_rms, attended=False):
        if (type(background_rms) is not int or not 0 <= background_rms <= 32768
                or type(echo_offset_frames) is not int or type(first_sample_ns) is not int
                or not first_sample_ns < deadline_ns):
            raise ValueError("invalid calibration")
        self.attempt_id, self.response_id = attempt_id, response_id
        self.clock, self.stop, self.deadline_ns = clock, stop, deadline_ns
        self.first_ns, self.offset, self.floor = first_sample_ns, echo_offset_frames, background_rms
        self.provenance = "attended" if attended is True else "offline"
        self.detection = Detection(None, None, 0, 0)
        self.stop_requested_ns = None
        self.ack = None
        self.progress = ()
        self.marks = self.listen = None
        self.usable = self.closed = self.overflow = False
        self.overlap_frames = self.latency_upper_ns = None
        self.receipts_ns = []
        self.used = self.largest = self.dropped = self.gap = self.cursor = self.run = 0
        self.sequence = None
        self.projected_energy = 0
        self.timing_gap = False
        self.mic = bytearray(CAPACITY_BYTES)
        self._data = _reply(path)

    @property
    def reference(self):
        return memoryview(self._data).toreadonly()

    @property
    def echo_millidb(self):
        if self.projected_energy:
            return round(10000 * math.log10(self.projected_energy / (self.cursor * 32768**2)))
        return None

    @property
    def buffering(self):
        if not self.receipts_ns:
            return None
        return Buffering(PCM, PCM, self.largest, self.used, len(self._data),
                         self.dropped, self.gap)

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.abort()

    def abort(self):
        if not self.closed:
            self.closed = True
            _wipe(self.mic)
            _wipe(self._data)
            self.listen = None

    def observe(self, frame: Frame, playback_reference: memoryview) -> Detection:
        try:
            if (self.closed or frame.attempt_id != self.attempt_id or frame.format != PCM
                    or playback_reference != self.reference):
                raise ValueError("invalid stream")
            raw = frame.samples.cast("B")
            n = len(raw)
            now = self.clock.monotonic_ns()
            if not self.first_ns <= frame.received_ns <= now < self.deadline_ns:
                raise ValueError("outside capture window")
            if self.sequence is not None:
                delta = frame.received_ns - self.receipts_ns[-1]
                if delta < 0 or frame.sequence <= self.sequence:
                    raise ValueError("out of order")
                self.gap = max(self.gap, delta)
                self.dropped += frame.sequence - self.sequence - 1
            if (n > MAX_FRAME_BYTES or self.used + n > CAPACITY_BYTES
                    or len(self.receipts_ns) >= MAX_FRAMES):
                self.overflow = True
                self.dropped += 1
                raise BufferError("capture capacity exceeded")
            if not n or n % 2:
                raise ValueError("partial PCM sample")
            self.sequence = frame.sequence
            self.receipts_ns.append(frame.received_ns)
            self.largest = max(n, self.largest)
            self.mic[self.used:self.used+n] = raw
            self.used += n
            expected = self.first_ns + self.used // 2 * SAMPLE_NS
            if not expected <= frame.received_ns <= expected + 100_000_000:
                self.timing_gap = True
            samples = memoryview(self.mic).cast("h")
            ref = playback_reference.cast("h")
            while self.cursor + WINDOW <= self.used // 2 and self.stop_requested_ns is None:
                start = self.cursor
                self.cursor += WINDOW
                voiced, energy = _voice(samples[start:self.cursor], ref,
                                        start - self.offset, self.floor)
                self.projected_energy += energy
                self.run = self.run + 1 if voiced else 0
                if self.run == 2:
                    trigger = self.clock.monotonic_ns()
                    self.detection = Detection(self.first_ns + (start-WINDOW)*SAMPLE_NS,
                                               trigger, 0, 0)
                    if not now <= trigger < self.deadline_ns:
                        raise TimeoutError("late detection")
                    self.stop_requested_ns = trigger
                    self.ack = self.stop(self.response_id, self.deadline_ns)
                    if (self.ack.response_id != self.response_id
                            or not trigger <= self.ack.observed_ns <= self.deadline_ns):
                        raise ValueError("foreign acknowledgment")
            return self.detection
        except BaseException:
            self.abort()
            raise

    def assess(self, response_id: UUID, stop_requested_ns: int | None,
               progress: tuple[Progress, ...]) -> Acoustics:
        try:
            if (self.closed or response_id != self.response_id
                    or stop_requested_ns != self.stop_requested_ns or len(progress) > MAX_FRAMES):
                raise ValueError("invalid assessment")
            self.progress = progress
            now = self.clock.monotonic_ns()
            previous = self.first_ns
            lower = 0
            known = bool(progress)
            for p in progress:
                if p.response_id != response_id or not previous <= p.observed_ns <= now:
                    raise ValueError("invalid progress identity or clock")
                previous = p.observed_ns
                lo, hi, err = p.rendered_min_frames, p.rendered_max_frames, p.uncertainty_ns
                if (p.source not in ("sink", "conservative-bound")
                        or any(type(v) is not int for v in (lo, hi, err))
                        or not lower <= lo <= hi <= len(self._data)//2 or err < 0):
                    known = False
                else:
                    lower = lo
            m = self.marks
            unknown = Acoustics("unknown", self.echo_millidb, None, None, None, None, None)
            if m is None or m.clock is not self.clock:
                return unknown
            play, onset, cut, u = m.playback_ns, m.onset_ns, m.cutoff_ns, m.uncertainty_ns
            if (any(type(v) is not int for v in (play, onset, cut, u))
                    or u < 0 or not self.first_ns <= play < cut <= now - u):
                return unknown
            heard = None
            end = self.first_ns + self.used//2 * SAMPLE_NS
            if (not self.overflow and not self.dropped and not self.timing_gap
                    and self.gap <= 100_000_000 and cut + u <= end
                    and self.first_ns <= play + u < onset - u
                    and onset + u < cut - u <= end <= now):
                start = (onset + u - self.first_ns + SAMPLE_NS-1)//SAMPLE_NS
                finish = (cut - u - self.first_ns)//SAMPLE_NS
                if finish > start:
                    self.overlap_frames = finish - start
                    if self.listen is not None:
                        heard = self.listen(memoryview(self.mic)[:self.used].toreadonly(),
                                            start, finish)
                        if heard is not None and type(heard) is not bool:
                            raise ValueError("invalid listening score")
                    if (known and lower > 0 and stop_requested_ns is not None
                            and onset + u <= stop_requested_ns <= cut - u
                            and self.ack.observed_ns <= now
                            and heard is not None and type(m.resumed) is bool):
                        self.latency_upper_ns = cut - onset + 2*u
                        self.usable = True
            return Acoustics("local-reference", self.echo_millidb, heard, play, cut, u, m.resumed)
        finally:
            self.abort()
