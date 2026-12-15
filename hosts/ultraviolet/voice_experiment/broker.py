"""Broker-only boundary. The grant and its registry stay in this process."""
from typing import Protocol

from voice.house_live import open_household_worker
from voice.house_rooms import Grant, HouseRooms
from voice.house_ports import Observation
from .contract import Health, Start


class Issuer(Protocol):
    rooms: HouseRooms

    def issue(self, generation: int, start: Start) -> Grant: ...
    async def join(self, generation: int, original: Grant, observed: Observation,
                   deadline: float) -> None: ...


def health() -> Health:
    return Health()


def start(issuer: Issuer, *, worker_factory=open_household_worker) -> None:
    raise PermissionError("broker disabled")
