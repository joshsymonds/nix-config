"""HA-only factory boundary."""
from dataclasses import dataclass
from typing import Protocol

from voice_adapter.ports import Clock, Disabled, Room, Worker
from .contract import Ack, Channel, Lifecycle


class ScopedWorker(Worker, Protocol):
    async def acknowledge(self, event: Ack, deadline: float) -> None: ...


@dataclass(frozen=True)
class SessionPorts:
    generation: int
    room: Room
    worker: ScopedWorker


def connect(channel: Channel, generation: int, clock: Clock,
            lifecycle: Lifecycle) -> SessionPorts:
    raise Disabled("experiment disabled")
