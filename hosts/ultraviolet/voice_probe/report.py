"""Private attended rehearsal evidence. See report.md for the trust boundary."""

import hashlib
import json
import os
import re
import stat
import tempfile
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path
from typing import Literal
from uuid import UUID

from . import contract as c

SECOND = 1_000_000_000
LIMIT = 1_500_000_000
MAX_BYTES = 1 << 20


@dataclass(frozen=True)
class Identity:
    target: c.Target
    device_digest: str
    ha_version: str
    esphome_version: str
    api_version: str
    verifier_version: str


def identify(installed: c.Installed, verifier_version: str) -> Identity:
    ids = (installed.entry_id, installed.device_id, installed.mac)
    _require(all(type(s) is str and s.strip() for s in ids))
    digest = hashlib.sha256(json.dumps(ids).encode()).hexdigest()
    return Identity(installed.target, digest, installed.ha_version,
                    installed.esphome_version, installed.api_version, verifier_version)


@dataclass(frozen=True)
class Expected:
    run_id: UUID
    revision: str
    identity: Identity
    attempt_ids: tuple[UUID, ...]


@dataclass(frozen=True)
class Observation:
    attempt_id: UUID
    result: Literal["success", "failed", "aborted", "unavailable"]
    background: Literal["quiet", "ordinary-tv-dialogue", "other"]
    normal_tv_percent: int | None
    genuine_correction: bool
    first_words_intelligible: bool
    speech_in_overlap: bool
    participant_silent: bool
    stop: Literal["response-stopped", "natural-end", "unknown"]
    early_stop_safe: bool
    single_clock_verified: bool


@dataclass(frozen=True)
class Evidence:
    report: c.Report
    actual: Identity | None
    observations: tuple[Observation, ...]
    status: Literal["complete", "failed", "partial", "unavailable"]
    unintended_actions: int
    crashes: int
    missed_mutes: int
    residual_capture_frames: int
    sole_ha_owner: bool
    restored_wake: c.Admission | None


def _require(condition):
    if not condition:
        raise ValueError("invalid or insufficient rehearsal evidence")


def _validate_identity(identity):
    _require(identity.target == c.EXPECTED and
             re.fullmatch("[0-9a-f]{64}", identity.device_digest))
    for version in (identity.ha_version, identity.esphome_version,
                    identity.api_version, identity.verifier_version):
        _require(re.fullmatch(r"[0-9][0-9A-Za-z._+-]{0,63}", version))


def _transport(a, audible, cutoff):
    b = a.buffering
    _require(b and b.largest_frame_bytes > 0 and b.microphone_queue_peak_bytes > 0
             and b.playback_queue_peak_bytes > 0 and b.dropped_frames == 0
             and 0 <= b.longest_gap_ns <= a.ended_ns - a.started_ns)
    for fmt, peak in ((b.microphone, b.microphone_queue_peak_bytes),
                      (b.playback, b.playback_queue_peak_bytes)):
        _require(fmt.sample_rate_hz > 0 and fmt.channels > 0 and
                 fmt.bytes_per_sample in ((4, 8) if fmt.encoding == "float-le"
                                          else (1, 2, 3, 4)))
        _require(peak % (fmt.channels * fmt.bytes_per_sample) == 0)
    _require(b.largest_frame_bytes % (b.microphone.channels *
                                      b.microphone.bytes_per_sample) == 0)
    _require(a.progress and a.microphone_overlap_frames is not None and
             0 < a.microphone_overlap_frames * SECOND <=
             (cutoff - audible) * b.microphone.sample_rate_hz)
    last, minimum, maximum = a.playback_started_ns, 0, 0
    for p in a.progress:
        lo, hi, error = p.rendered_min_frames, p.rendered_max_frames, p.uncertainty_ns
        _require(p.response_id == a.response_id and last < p.observed_ns <= a.ended_ns
                 and p.source != "unknown" and None not in (lo, hi, error)
                 and minimum <= lo <= hi and maximum <= hi and error >= 0
                 and hi * SECOND <= (p.observed_ns - a.playback_started_ns + error)
                 * b.playback.sample_rate_hz)
        if p.source == "conservative-bound":
            _require(lo < hi and error > 0)
        if lo != hi:
            _require(error > 0)
        last, minimum, maximum = p.observed_ns, lo, hi
    _require(minimum > 0 and last >= (a.stop_requested_ns or cutoff)
             and last <= a.recovery.stopped_ns)


def _case(a, o, previous):
    wake, d, sound, recovery = a.admission, a.detection, a.acoustics, a.recovery
    _require(o.attempt_id == a.attempt_id and o.result == "success" and
             o.early_stop_safe and o.single_clock_verified and
             a.kind in ("correction", "playback-only") and
             a.distance_mm is not None and a.distance_mm > 0 and
             a.azimuth_degrees is not None and -180 <= a.azimuth_degrees <= 180)
    if a.background == "speech":
        _require(o.background == "ordinary-tv-dialogue" and
                 o.normal_tv_percent is not None and 0 < o.normal_tv_percent <= 100)
    else:
        _require(a.background == o.background == "quiet" and o.normal_tv_percent is None)
    _require(wake and wake.attempt_id == a.attempt_id and a.response_id and
             a.operator_abort_ns is None and a.safety and not any(vars(a.safety).values())
             and d and d.false_triggers == d.echo_triggers == 0 and
             sound and sound.source != "unknown" and sound.echo_millidb is not None
             and sound.playback_resumed is False and recovery.buffers_cleared and
             recovery.session_released and recovery.routing_restored and recovery.assist_verified)
    audible, end, error = (sound.playback_audible_ns, sound.audible_cutoff_ns,
                           sound.cutoff_uncertainty_ns)
    _require(None not in (audible, end, error, recovery.stopped_ns, a.playback_started_ns)
             and error >= 0 and previous < a.started_ns <= wake.after_ns < wake.observed_ns
             <= a.playback_started_ns <= audible < end - error
             and end + error <= recovery.stopped_ns <= a.ended_ns)
    _transport(a, audible, end - error)
    onset = a.correction_started_ns
    if a.kind == "playback-only":
        _require(o.participant_silent and not o.genuine_correction and
                 not o.first_words_intelligible and not o.speech_in_overlap and
                 sound.correction_audible is False
                 and o.stop == "natural-end" and
                 onset is d.speech_onset_ns is d.triggered_ns is a.stop_requested_ns is None)
        return None
    _require(o.genuine_correction and o.first_words_intelligible and o.speech_in_overlap and
             not o.participant_silent and sound.correction_audible and
             o.stop == "response-stopped" and onset == d.speech_onset_ns and
             None not in (onset, d.triggered_ns, a.stop_requested_ns) and
             audible < onset <= d.triggered_ns <= a.stop_requested_ns <= end - error
             and onset < end - error and end + error - onset <= LIMIT)
    return dict(onset_offset_ns=onset - audible, cutoff_delay_ns=end - onset,
                worst_delay_ns=end + error - onset)


def score(evidence: Evidence, expected: Expected) -> dict:
    """Pure validation, including offline fixtures. Never a production entry point."""
    data = c._convert(Evidence, evidence, writing=True)
    c._convert(Expected, expected, writing=True)
    r = evidence.report
    _validate_identity(expected.identity)
    _require(r.run_id == expected.run_id and r.revision == expected.revision and
             evidence.actual == expected.identity and evidence.status == "complete"
             and all(vars(r.compatibility).values()) and evidence.sole_ha_owner
             and evidence.unintended_actions == evidence.crashes == evidence.missed_mutes
             == evidence.residual_capture_frames == 0 and
             len(r.attempts) == len(evidence.observations) == 12 and
             tuple(a.attempt_id for a in r.attempts) == expected.attempt_ids)
    counts = {bg: dict(corrections=0, controls=0, first_second=0)
              for bg in ("quiet", "ordinary-tv-dialogue")}
    seen = {r.run_id}
    previous = -1
    cases = []
    for a, o, fields in zip(r.attempts, evidence.observations, data["report"]["attempts"]):
        timing = _case(a, o, previous)
        seen.update((a.attempt_id, a.admission.wake_id, a.response_id))
        previous = a.ended_ns
        tally = counts[o.background]
        if timing:
            tally["corrections"] += 1
            tally["first_second"] += timing["onset_offset_ns"] < SECOND
        else:
            tally["controls"] += 1
        cases.append(dict(background=o.background, timing=timing, stop=o.stop,
                          **{k: fields[k] for k in ("attempt_id", "kind", "buffering",
                             "microphone_overlap_frames", "progress", "acoustics",
                             "detection", "stop_requested_ns", "recovery")}))
    for tally in counts.values():
        _require(tally["corrections"] == tally["controls"] == 3 and tally["first_second"])
    seat = {(a.distance_mm, a.azimuth_degrees) for a in r.attempts}
    levels = {o.normal_tv_percent for o in evidence.observations if o.normal_tv_percent}
    restored = evidence.restored_wake
    _require(len(seat) == len(levels) == 1 and restored and restored.after_ns >= previous)
    seen.update((restored.attempt_id, restored.wake_id))
    _require(len(seen) == 1 + 3 * len(cases) + 2 and all(i.int for i in seen))
    return dict(run_id=str(r.run_id), revision=r.revision, provenance=r.provenance,
                identity=data["actual"], counts=counts, cases=cases,
                false_stops=0, provider_audio_bytes=0, unintended_actions=0,
                restored_wake_id=str(restored.wake_id),
                seat_mm_degrees=seat.pop(), normal_tv_percent=levels.pop(),
                handback="sole HA owner, fresh wake verified", status=evidence.status)


@contextmanager
def _directory(create=False):
    root = Path.home() / ".voice-pe-rehearsal"
    _require(not any((p / ".git").exists() for p in (root, *root.resolve().parents)))
    if create:
        root.mkdir(mode=0o700, exist_ok=True)
    fd = os.open(root, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        _private(fd, stat.S_IFDIR | 0o700)
        yield fd
    finally:
        os.close(fd)


def _private(fd, mode):
    info = os.fstat(fd)
    _require(info.st_uid == os.getuid() and info.st_mode == mode)


def write_attended(evidence: Evidence) -> None:
    """Publish once, before scoring, including unsuccessful observations."""
    data = c._convert(Evidence, evidence, writing=True)
    _require(evidence.report.provenance == "attended")
    if evidence.actual:
        _validate_identity(evidence.actual)
    payload = json.dumps(data, allow_nan=False).encode()
    _require(len(payload) <= MAX_BYTES)
    with _directory(create=True) as directory:
        fd, temp = tempfile.mkstemp(dir=f"/proc/self/fd/{directory}")
        try:
            with os.fdopen(fd, "wb") as output:
                output.write(payload)
                output.flush()
                os.fsync(fd)
            os.link(temp, f"{evidence.report.run_id}.json", dst_dir_fd=directory)
            os.fsync(directory)
        finally:
            os.unlink(temp)


def _unique(pairs):
    obj = dict(pairs)
    _require(len(obj) == len(pairs))
    return obj


def read_summary(expected: Expected) -> dict:
    """Read one current release artifact. No discovery, writes or live checks."""
    c._convert(Expected, expected, writing=True)
    with _directory() as directory:
        fd = os.open(f"{expected.run_id}.json", os.O_RDONLY | os.O_NONBLOCK |
                     os.O_NOFOLLOW | os.O_NOATIME, dir_fd=directory)
        with os.fdopen(fd, "rb") as source:
            _private(fd, stat.S_IFREG | 0o600)
            payload = source.read(MAX_BYTES + 1)
    _require(len(payload) <= MAX_BYTES)
    data = json.loads(payload.decode(), object_pairs_hook=_unique)
    evidence = c._convert(Evidence, data, writing=False)
    _require(evidence.report.provenance == "attended")
    return score(evidence, expected)
