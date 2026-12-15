"""Per-connection bounded duplex audio."""

from collections.abc import Awaitable, Callable

from .ports import Binding, Cancel, Clock, Disabled, Limits, Progress, Services, Sink, Speaker


class Transport:
    def __init__(self, binding: Binding, sink: Sink, services: Services, clock: Clock,
                 limits: Limits, microphone: Callable[[int, bytes], Awaitable[None]]):
        raise Disabled

    async def data(self, generation: int, processed: bytes, deadline: float) -> None:
        raise Disabled

    async def speaker(self, generation: int, frame: Speaker, deadline: float) -> None:
        raise Disabled

    async def cancel(self, generation: int, event: Cancel, deadline: float) -> Progress:
        raise Disabled

    async def close(self, generation: int, deadline: float) -> None:
        raise Disabled
