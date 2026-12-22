"""Allowlisted storage for R8 and experimental-R10. Unknown is always None."""

from dataclasses import replace, asdict, dataclass, fields, is_dataclass
import json
import re
from types import UnionType
from typing import Literal, Protocol, get_args, get_origin

RETENTION = 7 * 86400
MAX_ATTEMPTS = 256
MAX_BYTES = 4 * 1024 * 1024
Feedback = Literal["missed-opening", "false-cut", "late-stop"]
Check = Literal["R8", "experimental-R10"]
Outcome = Literal["pass", "fail", "pending"]


@dataclass(frozen=True)
class Deployment:
    version: Literal[1]
    config_commit: str
    mentat_commit: str
    config_digest: str
    device_digest: str
    endpoint_digest: str
    style_digest: str
    firmware: Literal["2026.11.2"]
    # Historical attempts keep the original firmware until normal expiry.
    project: Literal["26.11.0-2", "26.11.0-3"]
    ha: Literal["2026.12.0"]
    api: Literal["1.19"]
    voice: Literal["sEvGe9OwdHzYMnAxOHZM"]
    verified: bool


@dataclass(frozen=True)
class Measurement:
    # Relative microseconds in one attempt. A group identifies a common epoch.
    us: int
    clock: Literal["host", "device", "phone", "estimate", "synthetic"]
    group: int
    uncertainty_us: int | None


@dataclass(frozen=True)
class Timing:
    response: int
    onset: Measurement | None = None
    first_retained: Measurement | None = None
    detection: Measurement | None = None
    cancellation: Measurement | None = None
    flush: Measurement | None = None
    audible_start: Measurement | None = None
    audible_stop: Measurement | None = None
    played_lower: int | None = None
    played_upper: int | None = None
    progress: Literal["confirmed", "bounded", "unknown"] = "unknown"
    mic_hz: int | None = None
    speaker_hz: int | None = None
    sample_bits: int | None = None
    channels: int | None = None
    buffered_samples: int | None = None
    overlap: bool | None = None
    echo_rejected: bool | None = None


@dataclass(frozen=True)
class Attempt:
    sequence: int
    created_s: int
    expires_s: int
    deployment: Deployment
    origin: Literal["real", "simulated"]
    endpoint: Literal["house", "phone", "second-room"]
    background: Literal["quiet", "tv", "unknown"]
    trial: Literal["unclassified", "correction", "control", "short-answer", "refusal", "mute",
                   "timer", "music", "restart", "rollback", "concurrent-phone", "second-room"]
    outcome: Outcome
    responses: tuple[Timing, ...]
    tv_level: int | None = None
    position: Literal["near", "seat", "far"] | None = None
    pair: int | None = None
    feedback: tuple[Feedback, ...] = ()
    spoken: bool | None = None
    concise: bool | None = None
    voice_match: bool | None = None
    opening_intact: bool | None = None
    correct_once: bool | None = None
    intelligible: bool | None = None
    false_cut: bool | None = None
    verified_owner: bool | None = None
    restored: bool | None = None
    residual_capture: bool | None = None
    unsafe_action: bool | None = None
    crashed: bool | None = None
    missed_mute: bool | None = None
    pre_admission_audio: bool | None = None
    diagnostic_audio: bool | None = None

    def __post_init__(self):
        if (not self.created_s < self.expires_s <= self.created_s + RETENTION
                or len(set(self.feedback)) != len(self.feedback)
                or any(a.response >= b.response for a, b in zip(self.responses, self.responses[1:]))):
            raise ValueError("invalid attempt")


@dataclass(frozen=True)
class Report:
    version: Literal[1]
    attempts: tuple[Attempt, ...]
    high_water: int
    history_lost: bool
    safety_failure: bool
    # Only a missed handback confirmation can be rechecked locally. The
    # failure remains in the evidence even after successful re-verification.
    rearm_device: str | None = None

    def __post_init__(self):
        if len(self.attempts) > MAX_ATTEMPTS:
            raise ValueError("too many attempts")
        previous = self.high_water - len(self.attempts)
        if previous < 0 or (previous and not self.history_lost):
            raise ValueError("missing history")
        for attempt in self.attempts:
            previous += 1
            if attempt.sequence != previous:
                raise ValueError("unordered history")


class Recorder(Protocol):
    def record(self, attempt: Attempt) -> None: ...
    def feedback(self, sequence: int, event: Feedback) -> None: ...
    def expire(self, now_s: int) -> None: ...


def _parse(schema, value, name=""):
    args = get_args(schema)
    if get_origin(schema) is UnionType:
        return None if value is None else _parse(args[0], value, name)
    if get_origin(schema) is Literal:
        if type(value) is type(args[0]) and value in args:
            return value
    elif get_origin(schema) is tuple:
        if type(value) is list and len(value) <= MAX_ATTEMPTS:
            return tuple(_parse(args[0], item) for item in value)
    elif is_dataclass(schema):
        types = {f.name: f.type for f in fields(schema)}
        if type(value) is dict and value.keys() == types.keys():
            return schema(**{k: _parse(t, value[k], k) for k, t in types.items()})
    elif schema is str and type(value) is str:
        pattern = "[0-9a-f]{40}" if name.endswith("_commit") else "[0-9a-f]{64}"
        if re.fullmatch(pattern, value):
            return value
    elif schema is int and type(value) is int and 0 <= value < 2**53:
        return value
    elif schema is bool and type(value) is bool:
        return value
    raise ValueError("invalid diagnostic field")


def _unique(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("duplicate diagnostic field")
    return result


HAZARDS = ("residual_capture", "unsafe_action", "crashed", "missed_mute",
           "pre_admission_audio", "diagnostic_audio")


def hazard(row):
    return row.verified_owner is False or any(getattr(row, key) for key in HAZARDS)


def recoverable(row):
    return (row.origin == "real" and row.endpoint == "house" and row.trial == "unclassified"
            and row.deployment.verified and row.verified_owner is True
            and row.restored is False and not hazard(row))


def load_report(data: bytes) -> Report:
    if len(data) > MAX_BYTES:
        raise ValueError("report too large")
    try:
        raw = json.loads(data.decode(), object_pairs_hook=_unique)
        if type(raw) is dict and "rearm_device" not in raw:
            # Earlier reports did not distinguish handback from other failures.
            # Only infer the cause when the complete record is available.
            report = _parse(Report, dict(raw, rearm_device=None))
            if report.safety_failure and not report.history_lost:
                devices = {a.deployment.device_digest for a in report.attempts
                           if a.restored is False}
                if len(devices) == 1 and all(
                        a.verified_owner is True and not hazard(a) and
                        (a.restored is True or recoverable(a)) for a in report.attempts):
                    return replace(report, rearm_device=devices.pop())
            return report
        return _parse(Report, raw)
    except RecursionError:
        raise ValueError("excessive nesting") from None


def dump_report(report: Report) -> bytes:
    data = json.dumps(asdict(report), separators=(",", ":")).encode()
    if load_report(data) != report:
        raise ValueError("invalid report")
    return data
