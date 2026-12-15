"""Disabled composition root. Importing this module registers nothing."""

from .ports import (
    Binding, Clock, Disabled, HouseRooms, Limits, Room, Services, Sink, Verifier, Worker,
)
from .session import Session


def create_adapter(*, enabled: bool = False, binding: Binding | None = None,
                   clock: Clock | None = None, verifier: Verifier | None = None,
                   services: Services | None = None, rooms: HouseRooms | None = None,
                   room: Room | None = None, worker: Worker | None = None,
                   sink: Sink | None = None, limits: Limits = Limits()) -> Session | None:
    if enabled is False:
        return None
    raise Disabled
