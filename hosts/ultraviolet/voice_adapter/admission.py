"""The HA owner supplies a fresh binding on each connection."""

from collections.abc import Awaitable, Callable

from .ports import Binding, Clock, Command, Disabled, Limits, PhysicalApproval, Verifier


class Admission:
    def __init__(self, binding: Binding, verifier: Verifier, clock: Clock, limits: Limits):
        raise Disabled

    async def start(self, generation: int, phrase: str | None, pre_roll: bytes,
                    physical: PhysicalApproval | None, deadline: float) -> Command:
        raise Disabled

    def data(self, generation: int, processed: bytes) -> None:
        raise Disabled

    def current(self, generation: int) -> bool:
        return False

    def invalidate(self, generation: int) -> None:
        raise Disabled


class Lifecycle:
    """Callbacks installed only by an explicitly authorized HA owner."""

    def __init__(self, admission: Admission, handback: Callable[[int, float], Awaitable[None]]):
        raise Disabled

    async def stop(self, generation: int, deadline: float) -> None:
        raise Disabled

    async def mute(self, generation: int, deadline: float) -> None:
        raise Disabled

    async def disconnect(self, generation: int, deadline: float) -> None:
        raise Disabled

    async def rebind(self, generation: int, binding: Binding, deadline: float) -> None:
        raise Disabled
