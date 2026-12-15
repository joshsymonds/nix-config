"""One local decision per final."""

from .ports import Binding, Clock, Decision, Disabled, Final, Limits, Services, Turn


class Routing:
    def __init__(self, binding: Binding, services: Services, clock: Clock, limits: Limits):
        raise Disabled

    async def decide(self, generation: int, final: Final, turn: Turn,
                     deadline: float) -> Decision:
        raise Disabled

    def followup(self, generation: int, reply: str, deadline: float) -> float | None:
        raise Disabled
