"""Disabled composition root. Importing this module registers nothing."""

from .ports import (
    Binding, Clock, Disabled, HouseRooms, Limits, Room, Services, Sink, Verifier, Worker,
)
from .admission import Admission, Lifecycle
from .routing import Routing
from .transport import Transport
from .session import Session


def create_adapter(*, enabled: bool = False, binding: Binding | None = None,
                   clock: Clock | None = None, verifier: Verifier | None = None,
                   services: Services | None = None, rooms: HouseRooms | None = None,
                   room: Room | None = None, worker: Worker | None = None,
                   sink: Sink | None = None, limits: Limits = Limits()) -> Session | None:
    if enabled is False:
        return None
    if enabled is not True or any(port is None for port in (
        binding, clock, verifier, services, rooms, room, worker, sink, limits
    )):
        raise Disabled

    admission = Admission(binding, verifier, clock, limits)
    routing = Routing(binding, services, clock, limits)

    async def microphone(generation, processed):
        await session.microphone(generation, processed)

    transport = Transport(binding, sink, services, clock, limits, microphone)
    session = Session(binding, admission, transport, routing, services, rooms,
                      room, worker, clock, limits)
    session.lifecycle = Lifecycle(admission, session.handback)
    return session
