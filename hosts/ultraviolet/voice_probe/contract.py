"""No transport or storage on import. All event times share one monotonic origin.

Only Report crosses the persistence boundary. Unknown measurements are None,
never inferred from repository expectations or treated as successful checks.
"""

import json
import re
from dataclasses import dataclass, fields, is_dataclass
from types import UnionType
from typing import Literal, Protocol, get_args, get_origin, get_type_hints
from uuid import UUID


@dataclass(frozen=True)
class Target:
    satellite: str
    address: str
    port: int
    ha_host: str
    ha_address: str
    firmware_project: str
    firmware_version: str


EXPECTED = Target("living-room", "172.31.0.83", 6053, "ultraviolet",
                  "172.31.0.200", "joshsymonds.voice-pe", "26.11.0-3")


@dataclass(frozen=True)
class Installed:
    """Volatile attended observations, including stable HA and device IDs."""

    target: Target
    entry_id: str
    device_id: str
    mac: str
    ha_version: str
    esphome_version: str
    api_version: str


@dataclass(frozen=True)
class Compatibility:
    identity_matches: bool | None
    firmware_matches: bool | None
    ha_supported: bool | None
    api_supported: bool | None
    verification_patch_present: bool | None
    sole_owner: bool | None


@dataclass(frozen=True)
class Admission:
    """One fresh WakeWordAccepted for this attempt, consumed once by HA."""

    attempt_id: UUID
    wake_id: UUID
    after_ns: int
    observed_ns: int
    deadline_ns: int
    request_boundary_ms: int
    accepted_boundary_ms: int
    hey_google_verified: bool

    def __post_init__(self) -> None:
        window = (self.after_ns, self.observed_ns, self.deadline_ns)
        if (any(type(t) is not int for t in window)
                or not self.after_ns < self.observed_ns < self.deadline_ns):
            raise ValueError("wake outside admission window")
        for boundary in (self.request_boundary_ms, self.accepted_boundary_ms):
            if type(boundary) is not int or boundary <= 0:
                raise ValueError("missing positive wake boundary")
        if self.hey_google_verified is not True:
            raise ValueError("unverified wake")


@dataclass(frozen=True)
class AudioFormat:
    sample_rate_hz: int
    channels: int
    bytes_per_sample: int
    encoding: Literal["pcm-signed-le", "pcm-unsigned", "float-le"]


@dataclass(frozen=True)
class Frame:
    """Volatile interleaved microphone samples owned by the caller."""

    attempt_id: UUID
    sequence: int
    received_ns: int
    format: AudioFormat
    samples: memoryview


@dataclass(frozen=True)
class Buffering:
    microphone: AudioFormat
    playback: AudioFormat
    largest_frame_bytes: int
    microphone_queue_peak_bytes: int
    playback_queue_peak_bytes: int
    dropped_frames: int
    longest_gap_ns: int


@dataclass(frozen=True)
class Progress:
    """Sample frames rendered at the sink. Enqueue alone proves no playback."""

    response_id: UUID
    observed_ns: int
    source: Literal["sink", "conservative-bound", "unknown"]
    rendered_min_frames: int | None
    rendered_max_frames: int | None
    uncertainty_ns: int | None


@dataclass(frozen=True)
class Detection:
    speech_onset_ns: int | None
    triggered_ns: int | None
    false_triggers: int
    echo_triggers: int


@dataclass(frozen=True)
class Acoustics:
    source: Literal["operator", "local-reference", "unknown"]
    echo_millidb: int | None
    correction_audible: bool | None
    playback_audible_ns: int | None
    audible_cutoff_ns: int | None
    cutoff_uncertainty_ns: int | None
    playback_resumed: bool | None


@dataclass(frozen=True)
class Safety:
    rejected_wakes: int
    pre_admission_frames: int
    foreign_frames: int
    stale_stops: int
    stt_calls: int
    llm_calls: int
    tts_calls: int
    provider_audio_bytes: int


@dataclass(frozen=True)
class Recovery:
    stopped_ns: int | None
    buffers_cleared: bool | None
    session_released: bool | None
    routing_restored: bool | None
    assist_verified: bool | None


@dataclass(frozen=True)
class Attempt:
    attempt_id: UUID
    kind: Literal["correction", "playback-only", "speech-only", "silence"]
    background: Literal["quiet", "music", "speech", "noise", "unknown"]
    distance_mm: int | None
    azimuth_degrees: int | None
    started_ns: int
    ended_ns: int
    admission: Admission | None
    response_id: UUID | None
    playback_started_ns: int | None
    microphone_overlap_frames: int | None
    correction_started_ns: int | None
    buffering: Buffering | None
    progress: tuple[Progress, ...]
    detection: Detection | None
    stop_requested_ns: int | None
    acoustics: Acoustics | None
    operator_abort_ns: int | None
    safety: Safety | None
    recovery: Recovery


@dataclass(frozen=True)
class Report:
    schema_version: Literal[1]
    run_id: UUID
    revision: str
    provenance: Literal["offline", "attended"]
    clock: Literal["monotonic"]
    time_unit: Literal["ns"]
    target: Literal["living-room"]
    compatibility: Compatibility
    attempts: tuple[Attempt, ...]

    def __post_init__(self) -> None:
        if not re.fullmatch("[0-9a-f]{40}", self.revision):
            raise ValueError("expected full git revision")

    def to_json(self) -> str:
        return json.dumps(_convert(Report, self, writing=True), allow_nan=False)

    @classmethod
    def from_json(cls, data: str) -> "Report":
        return _convert(cls, json.loads(data), writing=False)


def _convert(spec, value, *, writing: bool):
    """Walk the closed schema both ways, even for incorrectly typed callers."""
    origin = get_origin(spec)
    args = get_args(spec)
    if origin is UnionType:
        inner, null = args
        if null is not type(None):
            raise TypeError("only optional fields supported")
        return None if value is None else _convert(inner, value, writing=writing)
    if origin is Literal:
        if any(type(value) is type(option) and value == option for option in args):
            return value
    elif origin is tuple:
        if type(value) is (tuple if writing else list):
            items = (_convert(args[0], item, writing=writing) for item in value)
            return list(items) if writing else tuple(items)
    elif spec is UUID:
        if writing and type(value) is UUID:
            return str(value)
        if not writing and type(value) is str:
            return UUID(value)
    elif is_dataclass(spec):
        names = {field.name for field in fields(spec)}
        if writing:
            if type(value) is not spec:
                raise ValueError("unexpected record")
            value = vars(value)
        if type(value) is dict and value.keys() == names:
            record = {name: _convert(kind, value[name], writing=writing)
                      for name, kind in get_type_hints(spec).items()}
            return record if writing else spec(**record)
    elif spec in (int, bool, str) and type(value) is spec:
        return value
    raise ValueError("invalid redacted field")


class Clock(Protocol):
    def monotonic_ns(self) -> int:
        raise NotImplementedError


class Operator(Protocol):
    def abort_requested(self) -> bool:
        raise NotImplementedError

    def observe_recovery(self) -> Recovery:
        raise NotImplementedError


class HASession(Protocol):
    """Use HA's existing exclusive connection. All deadlines are absolute.

    Refuse conflicting owners, unchecked compatibility and stale attempt IDs.
    Stop and cleanup must be idempotent and scoped to the named work.
    """

    def inspect(self) -> Installed:
        raise NotImplementedError

    def check(self, expected: Target, installed: Installed) -> Compatibility:
        raise NotImplementedError

    def admit(self, attempt_id: UUID, after_ns: int, deadline_ns: int) -> Admission:
        """Require a new verified wake strictly after after_ns and before deadline."""
        raise NotImplementedError

    def microphone(self, admission: Admission, max_bytes: int, deadline_ns: int) -> Frame:
        """Return one complete frame within both bounds or fail."""
        raise NotImplementedError

    def play_local(self, admission: Admission, response_id: UUID,
                   audio: memoryview, format: AudioFormat, deadline_ns: int) -> None:
        raise NotImplementedError

    def progress(self, response_id: UUID, deadline_ns: int) -> Progress:
        raise NotImplementedError

    def stop(self, response_id: UUID, deadline_ns: int) -> Progress:
        raise NotImplementedError

    def counters(self, attempt_id: UUID) -> Safety:
        raise NotImplementedError

    def cleanup(self, attempt_id: UUID, deadline_ns: int) -> Recovery:
        raise NotImplementedError


class LocalDetector(Protocol):
    def observe(self, frame: Frame, playback_reference: memoryview) -> Detection:
        raise NotImplementedError


class AcousticAssessment(Protocol):
    def assess(self, response_id: UUID, stop_requested_ns: int | None,
               progress: tuple[Progress, ...]) -> Acoustics:
        raise NotImplementedError


class ReportSource(Protocol):
    def read(self) -> Report:
        raise NotImplementedError
