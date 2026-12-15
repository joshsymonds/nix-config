"""Two broker-owned SDK endpoints. Only the adapter enters Membership."""
import asyncio
from datetime import timedelta

from livekit import api, rtc
from voice.house_rooms import Participant

from .contract import Envelope, Hello, Joined, Observation, decode


def participant(p):
    return Participant(p.identity, p.sid, dict(p.attributes), p.metadata)


def service_token(key, secret, identity):
    return (api.AccessToken(key, secret)
            .with_identity("service-" + str(identity.interaction_id))
            .with_attributes({"role": "house-v1"})
            .with_ttl(timedelta(seconds=60))
            .with_grants(api.VideoGrants(room_join=True, room=identity.room,
                                         can_publish=False, can_publish_data=True,
                                         can_subscribe=True, can_update_own_metadata=False))
            .to_jwt())


class Loopback:
    def __init__(self, generation, grant, token, factory=rtc.Room):
        self.generation, self.grant, self.token = generation, grant, token
        self.adapter, self.service = factory(), factory()
        self.failed = asyncio.Event()
        self.connected = asyncio.Event()
        self.pending = {}
        self.ready = False

    def invalidate(self, *args):
        self.failed.set()
        self.connected.set()

    def _joined(self, peer):
        if self.ready or self.connected.is_set() or peer.identity != self.grant.identity.participant:
            self.invalidate()
        self.connected.set()

    def observe(self, sender=None):
        a, s = self.adapter, self.service
        i = self.grant.identity
        if (self.failed.is_set() or a.name != i.room or s.name != i.room
                or participant(a.local_participant) != self.peer
                or participant(s.local_participant) != self.endpoint
                or [participant(p) for p in a.remote_participants.values()] != [self.endpoint]
                or [participant(p) for p in s.remote_participants.values()] != [self.peer]):
            self.invalidate()
            raise PermissionError("changed room")
        observed = Observation(s.name, (participant(next(iter(s.remote_participants.values()))),),
                               self.peer.sid if sender is None else sender)
        return Joined(i, observed).observed

    async def open(self):
        a, s = self.adapter, self.service
        for side in (s, a):
            for event in ("reconnecting", "disconnected", "participant_disconnected",
                          "participant_attributes_changed", "participant_metadata_changed"):
                side.on(event, self.invalidate)
            side.on("participant_connected", self._joined if side is s else self.invalidate)
            side.on("data_received", lambda packet, side=side: self._packet(side, packet))
        url = "ws://127.0.0.1:7880"
        await s.connect(url, self.token)
        if s.remote_participants:
            raise PermissionError("occupied room")
        await a.connect(url, self.grant.token)
        # LiveKit batches participant updates for data-only peers. Register
        # a temporary empty data track to announce the adapter immediately.
        # No frames or credentials travel on it. Admission still requires
        # both observed identities and the two directed Hello packets.
        announcement = await a.local_participant.publish_data_track(name="house-v1")
        try:
            await self.connected.wait()
        finally:
            await announcement.unpublish()
        self.ready = True
        self.peer = participant(a.local_participant)
        self.endpoint = Participant("service-" + str(self.grant.identity.interaction_id),
                                    s.local_participant.sid, {"role": "house-v1"})
        if not self.endpoint.sid or self.endpoint.sid == self.peer.sid:
            raise PermissionError("invalid service")
        self.observe()
        _, observed = await self.transfer(Hello(), upstream=True)
        await self.transfer(Hello(), upstream=False)
        return observed

    def _packet(self, side, packet):
        try:
            expected, future = self.pending[side]
            upstream = side is self.service
            remote = self.peer if upstream else self.endpoint
            if (packet.topic != "house-v1" or participant(packet.participant) != remote
                    or packet.data != expected or future.done()):
                raise PermissionError("unexpected packet")
            observed = self.observe(packet.participant.sid if upstream else None)
            future.set_result((decode(packet.data, self.generation).message, observed))
        except Exception:
            self.invalidate()

    async def transfer(self, message, *, upstream):
        self.observe()
        source, target = ((self.adapter, self.service) if upstream else
                          (self.service, self.adapter))
        if target in self.pending:
            raise BufferError("concurrent packet")
        data = Envelope(self.generation, message).encode()
        future = asyncio.get_running_loop().create_future()
        self.pending[target] = data, future
        try:
            await source.local_participant.publish_data(
                data, reliable=True, topic="house-v1",
                destination_identities=[target.local_participant.identity])
            received = await future
            self.observe()
            return received
        finally:
            del self.pending[target]

    async def close(self):
        self.invalidate()
        results = await asyncio.gather(self.adapter.disconnect(), self.service.disconnect(),
                                       return_exceptions=True)
        for result in results:
            if isinstance(result, BaseException):
                raise result
