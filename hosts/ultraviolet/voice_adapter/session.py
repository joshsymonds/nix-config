"""Single interaction coordinator."""

from .admission import Admission
from .ports import (
    Binding, Callbacks, Cancel, Clock, Command, Disabled, Final, HouseRooms,
    Limits, Progress, Room, Services, Speaker, Teardown, Turn, Worker,
)
from .routing import Routing
from .transport import Transport


class Session(Callbacks):
    def __init__(self, binding: Binding, admission: Admission, transport: Transport,
                 routing: Routing, services: Services, rooms: HouseRooms, room: Room,
                 worker: Worker, clock: Clock, limits: Limits):
        raise Disabled

    async def start(self, command: Command, deadline: float) -> None:
        raise Disabled

    async def microphone(self, generation: int, processed: bytes) -> None:
        raise Disabled

    async def final(self, generation: int, final: Final, turn: Turn) -> None:
        raise Disabled

    async def speaker(self, generation: int, frame: Speaker) -> None:
        raise Disabled

    async def cancel(self, generation: int, event: Cancel) -> Progress:
        raise Disabled

    async def teardown(self, generation: int, event: Teardown) -> None:
        raise Disabled

    async def handback(self, generation: int, deadline: float) -> None:
        raise Disabled
