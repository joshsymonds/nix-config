"""Local boundaries. Deadlines are absolute monotonic seconds."""

from collections.abc import Callable, Sequence
from dataclasses import dataclass, field
from enum import StrEnum
from typing import Protocol
from uuid import UUID

from aioesphomeapi import APIClient
from aioesphomeapi.model import APIVersion, DeviceInfo
from homeassistant.components.voice_support.client import WakeWordAccepted
from homeassistant.core import Context, HomeAssistant

from voice.house_contract import Cancel, Mic, Progress, Response, Speaker, Teardown
from voice.house_responses import Final, Local
from voice.house_rooms import ApprovedStart, Grant, HouseRooms, Participant

Clock = Callable[[], float]


class Disabled(PermissionError):
    """No authorization to handle this interaction."""


@dataclass(frozen=True)
class Binding:
    hass: HomeAssistant
    satellite: str
    device: str
    area: str
    entry_id: str
    mac: str
    client: APIClient
    owner: Callable[[], None]
    api: APIVersion
    info: DeviceInfo
    generation: int


@dataclass(frozen=True)
class PhysicalApproval:
    """One-use receipt from the trusted button handler."""
    generation: int
    event_id: UUID
    expires: float


@dataclass(frozen=True)
class Command:
    generation: int
    start: ApprovedStart
    first_sample: int
    suffix: bytes = field(repr=False)


@dataclass(frozen=True)
class Limits:
    pre_roll_bytes: int = 160000
    mic_frames: int = 50
    speaker_frames: int = 50
    frame_bytes: int = 4096
    startup: float = 5
    idle: float = 15
    media: float = 2
    cleanup: float = 2


class Owner(StrEnum):
    IDLE = "idle"
    RESPONSE = "response"
    ALARM = "alarm"
    ANNOUNCEMENT = "announcement"
    OTHER = "other"


@dataclass(frozen=True)
class Turn:
    language: str
    conversation_id: str
    context: Context


@dataclass(frozen=True)
class Decision:
    status: Local
    reply: str = field(default="", repr=False)


class Verifier(Protocol):
    async def verify(self, binding: Binding, processed: bytes,
                     deadline: float) -> WakeWordAccepted | None: ...


class Services(Protocol):
    async def local(self, binding: Binding, turn: Turn, final: Final,
                    deadline: float) -> Decision: ...
    def area_busy(self, binding: Binding) -> bool: ...
    def owner(self, binding: Binding) -> Owner: ...
    async def restore(self, binding: Binding, deadline: float) -> None: ...
    async def handback(self, binding: Binding, deadline: float) -> None: ...


class Sink(Protocol):
    async def write(self, frame: Speaker, deadline: float) -> None: ...
    async def flush(self, cancel: Cancel, deadline: float) -> Progress: ...


class Callbacks(Protocol):
    async def final(self, generation: int, final: Final, turn: Turn) -> None: ...
    async def speaker(self, generation: int, frame: Speaker) -> None: ...
    async def cancel(self, generation: int, event: Cancel) -> Progress: ...
    async def teardown(self, generation: int, event: Teardown) -> None: ...


class Worker(Protocol):
    async def join(self, rooms: HouseRooms, grant: Grant, callbacks: Callbacks,
                   generation: int, deadline: float) -> None: ...
    async def mic(self, frame: Mic, deadline: float) -> None: ...
    async def decide(self, final: Final, decision: Decision,
                     deadline: float) -> Response | None: ...
    async def send(self, event: Cancel | Progress | Teardown, deadline: float) -> None: ...


class Room(Protocol):
    async def connect(self, grant: Grant, callbacks: Callbacks,
                      generation: int, deadline: float) -> None: ...
    def participants(self) -> Sequence[Participant]: ...
    def sender_sid(self) -> str: ...
    async def close(self, deadline: float) -> None: ...
