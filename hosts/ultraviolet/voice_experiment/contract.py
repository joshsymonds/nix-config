"""Closed local protocol. No SDK, device owner or credential lookup here."""

from base64 import b64decode, b64encode
from dataclasses import dataclass, fields, is_dataclass
from enum import Enum, StrEnum
import json
from pathlib import Path
from typing import Protocol, get_args, get_origin
from types import UnionType
from uuid import UUID

from voice.house_contract import Admission, Approval, Cancel, Interaction, Mic, Progress, Response, Speaker, Teardown
from voice.house_ports import Observation
from voice.house_responses import Final, Local
from voice.house_rooms import ApprovedStart, Membership

VERSION = 1
HOUSE = "house-v1"
MAX_FRAME = 65536
QUEUE_FRAMES = 50
RUNTIME = Path("/run/living-room-voice")
BROKER = RUNTIME / "broker.sock"
DAEMON = RUNTIME / "daemon.sock"
REPORT = Path("/var/lib/living-room-voice/report.json")
CREDENTIALS = ("house-key", "house-secret", "elevenlabs-key")
WINDOW_SECONDS = 120
INTERACTIONS = 1


class Activity(StrEnum):
    OFF = "off"
    READY = "ready"
    LISTENING = "listening"
    REPLYING = "replying"
    UNAVAILABLE = "unavailable"


@dataclass(frozen=True)
class Hello:
    house: str = HOUSE

    def __post_init__(self):
        if self.house != HOUSE:
            raise ValueError("incompatible release")


@dataclass(frozen=True, kw_only=True)
class DeviceHello(Hello):
    """Select a configured standby slot, without granting permission to start."""
    satellite: str
    device: str
    area: str

    def __post_init__(self):
        super().__post_init__()
        if any(type(v) is not str or not v or v.strip() != v or not v.isprintable()
               for v in (self.satellite, self.device, self.area)):
            raise ValueError("invalid satellite binding")


@dataclass(frozen=True)
class Health:
    ready: bool = False
    recovery_verified: bool = False


@dataclass(frozen=True)
class Start:
    approved: ApprovedStart
    satellite: str
    device: str
    area: str

    def __post_init__(self):
        if any(not v.strip() for v in (self.satellite, self.device, self.area)):
            raise ValueError("missing binding")


@dataclass(frozen=True)
class Joined:
    identity: Interaction
    observed: Observation

    def __post_init__(self):
        trusted = Admission(self.identity, self.identity.room, self.identity.participant,
                            Approval.HOUSEHOLD)
        Membership(trusted, self.observed.sender_sid).check(
            self.observed.room, self.observed.peers, self.observed.sender_sid)


@dataclass(frozen=True)
class Decision:
    interaction_id: UUID
    utterance: int
    status: Local
    reply: str = ""


@dataclass(frozen=True)
class Allocated(Response):
    utterance: int


@dataclass(frozen=True)
class Ack(Response):
    """HA installed this allocation and can receive output or cancellation."""


@dataclass(frozen=True)
class SpeechCancel(Cancel):
    """Broker speech detection time, relative to this relay's epoch."""

    detection_us: int


@dataclass(frozen=True)
class Complete(Response):
    """Production ended. Does not imply playback."""


Message = (Hello | DeviceHello | Health | Start | Joined | Mic | Final | Decision | Allocated |
           Ack | Speaker | Cancel | SpeechCancel | Progress | Complete | Teardown)
KINDS = {cls.__name__: cls for cls in get_args(Message)}


def _value(obj):
    if is_dataclass(obj):
        return {f.name: getattr(obj, f.name) for f in fields(obj) if f.init}
    if isinstance(obj, UUID):
        return str(obj)
    if isinstance(obj, Enum):
        return obj.value
    if isinstance(obj, bytes):
        return b64encode(obj).decode("ascii")
    raise ValueError("unsupported type")


def _read(cls, value):
    if get_origin(cls) is UnionType:
        concrete, nullable = get_args(cls)
        if nullable is type(None):
            return None if value is None else _read(concrete, value)
    if is_dataclass(cls) and type(value) is dict:
        schema = {f.name: f.type for f in fields(cls) if f.init}
        if schema.keys() == value.keys():
            return cls(**{k: _read(t, value[k]) for k, t in schema.items()})
    elif cls == dict[str, str] and type(value) is dict:
        return {k: _read(str, v) for k, v in value.items()}
    elif get_origin(cls) is tuple and type(value) is list and len(value) == 1:
        return (_read(get_args(cls)[0], value[0]),)
    elif cls is bool and type(value) is bool:
        return value
    elif cls is int and type(value) is int and 0 <= value < 2**53:
        return value
    elif type(value) is str and len(value) <= 8192:
        if cls is str:
            return value
        if cls is UUID and UUID(value).int:
            return UUID(value)
        if cls is bytes:
            return b64decode(value, validate=True)
        if isinstance(cls, type) and issubclass(cls, Enum):
            return cls(value)
    raise ValueError("invalid private field")


def frame_size(prefix: bytes) -> int:
    size = int.from_bytes(prefix, "big")
    if len(prefix) != 4 or not 0 < size <= MAX_FRAME:
        raise ValueError("invalid frame size")
    return size


@dataclass(frozen=True, repr=False)
class Envelope:
    generation: int
    message: Message

    def _wire(self):
        body = json.dumps([VERSION, self.generation, type(self.message).__name__, self.message],
                          default=_value, separators=(",", ":"), ensure_ascii=False).encode()
        return len(body).to_bytes(4, "big") + body

    def encode(self) -> bytes:
        wire = self._wire()
        if decode(wire, self.generation) != self:
            raise ValueError("invalid message")
        return wire


def decode(wire: bytes, generation: int) -> Envelope:
    if frame_size(wire[:4]) != len(wire) - 4:
        raise ValueError("incomplete or excess data")
    try:
        raw = json.loads(wire[4:].decode())
    except RecursionError:
        raise ValueError("excessive nesting") from None
    if type(raw) is not list or len(raw) != 4:
        raise ValueError("invalid envelope")
    version, current, kind, payload = raw
    if (version != VERSION or not _read(int, current) or current != generation
            or type(kind) is not str or kind not in KINDS):
        raise ValueError("foreign envelope")
    event = _read(KINDS[kind], payload)
    if isinstance(event, Mic) and (event.rate_hz != 16000 or not 160 <= len(event.pcm_s16le) <= 640):
        raise ValueError("expected 5–20 ms microphone frame")
    if isinstance(event, Speaker) and len(event.pcm_s16le) > 4096:
        raise ValueError("oversize speaker frame")
    result = Envelope(current, event)
    if result._wire() != wire:
        raise ValueError("noncanonical envelope")
    return result


class Channel(Protocol):
    async def send(self, frame: Envelope, deadline: float) -> None: ...
    async def receive(self, generation: int, deadline: float) -> Envelope: ...
    async def close(self, deadline: float) -> None: ...


class Lifecycle(Protocol):
    activity: Activity

    async def rehearse(self, generation: int, deadline: float) -> Health: ...
    async def arm(self, generation: int, deadline: float) -> None: ...
    async def handback(self, generation: int, deadline: float) -> None: ...


async def negotiate(channel: Channel, generation: int, deadline: float, *,
                    hello: Hello = Hello()) -> None:
    """Both peers send first. The caller closes the channel on any failure."""
    frame = Envelope(generation, hello)
    await channel.send(frame, deadline)
    if await channel.receive(generation, deadline) != frame:
        raise PermissionError("missing peer hello")


def daemon_bootstrap(generation: int, admission: Admission) -> bytes:
    """Private prelude only. The released HouseChannel owns subsequent bytes."""
    if not _read(int, generation) or type(admission) is not Admission:
        raise ValueError("missing trusted binding")
    body = json.dumps({"version": VERSION, "generation": generation,
                       "admission": admission.projection()},
                      separators=(",", ":"), ensure_ascii=False).encode()
    if len(body) > 4096:
        raise ValueError("oversize bootstrap")
    return len(body).to_bytes(4, "big") + body


def check_peer(writer, uid):
    import socket
    import struct

    sock = writer.get_extra_info("socket")
    if sock.family != socket.AF_UNIX or type(uid) is not int or struct.unpack(
            "3i", sock.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))[1] != uid:
        writer.close()
        raise PermissionError("unexpected local peer")


class UnixChannel:
    """One reader, atomically submitted frames. Closing aborts pending I/O."""

    def __init__(self, reader, writer, uid, clock):
        check_peer(writer, uid)
        self.reader, self.writer, self.clock = reader, writer, clock

    def _limit(self, deadline):
        import asyncio

        if deadline is None:
            return asyncio.timeout(None)

        remaining = deadline - self.clock()
        if remaining <= 0:
            raise TimeoutError
        return asyncio.timeout(remaining)

    async def send(self, frame, deadline):
        async with self._limit(deadline):
            self.writer.write(frame.encode())
            await self.writer.drain()

    async def receive(self, generation, deadline):
        async with self._limit(deadline):
            prefix = await self.reader.readexactly(4)
            body = await self.reader.readexactly(frame_size(prefix))
            return decode(prefix + body, generation)

    async def close(self, deadline):
        self.writer.close()
        async with self._limit(deadline):
            await self.writer.wait_closed()


class Timings:
    """Emit sparse per-response updates. Each group uses its own relative epoch."""

    def __init__(self, clock, emit, group):
        self.clock, self.emit, self.group = clock, emit, group
        self.epoch = clock()

    def __call__(self, number, field, bounds=None, count=None):
        from .report_contract import Measurement, Timing

        elapsed = int((self.clock()-self.epoch)*1_000_000)
        if self.emit is None:
            return elapsed
        stamp = Measurement(elapsed, "host", self.group, None)
        lower, upper = bounds or (None, None)
        progress = "confirmed" if count is not None else "bounded" if bounds else "unknown"
        self.emit(Timing(number, **{field: stamp}, played_lower=lower, played_upper=upper,
                         progress=progress, mic_hz=16000, speaker_hz=16000,
                         sample_bits=16, channels=1))
        return elapsed

    def broker_detection(self, number, elapsed):
        from .report_contract import Measurement, Timing

        if self.emit is not None:
            self.emit(Timing(number, detection=Measurement(elapsed, "host", 2, None)))
