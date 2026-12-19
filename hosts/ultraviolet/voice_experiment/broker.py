"""Independent standby and interaction state for each approved satellite."""
import asyncio
from uuid import uuid4

from voice.house_live import open_household_worker
from voice.house_rooms import HouseRooms

from .contract import (DAEMON, DeviceHello, Envelope, Health, Joined, Speaker, Start, Timings, UnixChannel,
                       check_peer, daemon_bootstrap, negotiate)
from .room import Loopback, service_token
from .worker import Relay


def health() -> Health:
    return Health()


async def daemon(admission, generation, uid):
    reader, writer = await asyncio.open_unix_connection(DAEMON)
    try:
        check_peer(writer, uid)
        writer.write(daemon_bootstrap(generation, admission))
        await writer.drain()
        return reader, writer
    except BaseException:
        writer.close()
        await writer.wait_closed()
        raise


class Broker:
    def __init__(self, *, key, secret, api_key, unix_clock, clock, binding, eligible,
                 daemon_uid, ha_uid, timing, factory=Loopback, new_id=uuid4,
                 worker_factory=open_household_worker, sleep=asyncio.sleep, connector=daemon):
        self.rooms = HouseRooms(key, secret, unix_clock)
        self.token = lambda identity: service_token(key, secret.decode(), identity)
        self.clock, self.binding, self.api_key = clock, binding, api_key
        self.eligible, self.timing = eligible, timing
        self.ha_uid, self.daemon_uid = ha_uid, daemon_uid
        self.factory, self.new_id, self.worker_factory = factory, new_id, worker_factory
        self.sleep, self.connector = sleep, connector
        self.hello = DeviceHello(satellite=binding[0], device=binding[1], area=binding[2])
        self.last = 0
        self.busy = False

    async def accept(self, reader, writer, generation, deadline):
        channel = UnixChannel(reader, writer, self.ha_uid, self.clock)
        try:
            await self.serve(channel, generation, deadline)
        finally:
            await channel.close(self.clock() + 2)

    async def serve(self, channel, generation, deadline, *, hello=None):
        if self.busy or type(generation) is not int or generation <= self.last:
            raise PermissionError("stale generation")
        # Reserve the slot before acknowledging readiness. A peer cannot
        # switch devices between standby and the verified Start.
        if deadline is None:
            if not hello or hello.generation != generation or hello.message != self.hello:
                raise PermissionError("missing device handshake")
        elif hello is not None:
            raise PermissionError("unexpected device handshake")
        self.busy = True
        self.last = generation
        try:
            async with asyncio.timeout(None if deadline is None else deadline - self.clock()):
                if hello is None:
                    await negotiate(channel, generation, deadline)
                else:
                    expires = self.clock() + 5
                    await channel.send(hello, expires)
                    await channel.send(Envelope(generation, Health(True, True)), expires)
                start = (await channel.receive(generation, deadline)).message
                if (type(start) is not Start or (deadline is not None and self.clock() >= deadline) or
                        (start.satellite, start.device, start.area) != self.binding):
                    raise PermissionError("unapproved start")
                grant = self.rooms.issue(start.approved, *self.binding)
                try:
                    await self.run(channel, generation, deadline, grant)
                finally:
                    # Consume an unjoined grant even on SDK setup failure.
                    try:
                        self.rooms.admit(grant.identity.room, grant.token, ())
                    except ValueError:
                        pass
        finally:
            self.busy = False

    async def run(self, channel, generation, deadline, grant):
        room = self.factory(generation, grant, self.token(grant.identity))
        worker = None

        async def connect(admission):
            room.observe()
            return await self.connector(admission, generation, self.daemon_uid)

        async def incoming():
            while True:
                limit = self.clock() + 15 if deadline is None else deadline
                message = (await channel.receive(generation, limit)).message
                async with asyncio.timeout(2):
                    await relay.receive(message)
                    if relay.stopped.is_set():
                        return

        async def outgoing():
            while True:
                message = await relay.outgoing.get()
                async with asyncio.timeout(2):
                    room.observe()
                    if type(message) is Speaker:
                        if not relay.matches(message):
                            continue
                        message, _ = await room.transfer(message, upstream=False)
                    await channel.send(Envelope(generation, message), deadline)

        try:
            async with asyncio.TaskGroup() as group:
                relay = Relay(room, self.new_id, group, Timings(self.clock, self.timing, 2))
                loss = group.create_task(room.failed.wait())
                async with asyncio.timeout(5):
                    observed = await room.open()
                    worker = await self.worker_factory(
                        self.rooms, grant, observed, api_key=self.api_key, send=relay.send,
                        connect=connect, eligible=self.eligible, clock=self.clock,
                        new_id=relay.allocate, sleep=self.sleep)
                    relay.attach(worker)
                    room.observe()
                    await channel.send(Envelope(generation, Joined(grant.identity, observed)), deadline)
                tasks = [group.create_task(incoming()), group.create_task(outgoing()),
                         group.create_task(relay.stopped.wait()), loss]
                await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
                for task in tasks:
                    task.cancel()
                if relay.output:
                    relay.interrupt()
        finally:
            async with asyncio.TaskGroup() as cleanup:
                cleanup.create_task(room.close())
                if worker:
                    cleanup.create_task(worker.close())


def start(issuer, *, worker_factory=open_household_worker):
    if not issuer:
        raise PermissionError("broker disabled")
    return Broker(**issuer, worker_factory=worker_factory)


def configured(directory, devices, *, clock, unix_clock, daemon_uid, ha_uid):
    import json
    import re
    from .contract import CREDENTIALS

    targets = json.loads(devices.read_bytes())
    if type(targets) is not list or not targets:
        raise ValueError("missing allowlist")
    bindings = []
    satellites, ids = set(), set()
    for target in targets:
        if type(target) is not dict or set(target) != {"satellite", "device", "area"}:
            raise ValueError("invalid allowlist")
        endpoint = DeviceHello(**target)
        if endpoint.satellite in satellites or endpoint.device in ids:
            raise ValueError("ambiguous allowlist")
        satellites.add(endpoint.satellite)
        ids.add(endpoint.device)
        bindings.append((endpoint.satellite, endpoint.device, endpoint.area))
    key, secret, speech = [(directory / name).read_text() for name in CREDENTIALS]
    if (not re.fullmatch("house_[a-f0-9]{32}", key)
            or not re.fullmatch("[a-f0-9]{64}", secret)
            or len(speech.strip()) < 16 or len(set(speech)) < 6
            or re.search("replace|placeholder|change.?me|example|dummy|your.?key", speech, re.I)):
        raise PermissionError("invalid runtime credentials")

    def make_runner(binding):
        def eligible(admission):
            identity = admission.expected
            return (identity.satellite, identity.device, identity.area) == binding

        return start(dict(key=key, secret=secret.encode(), api_key=speech, binding=binding,
                          clock=clock, unix_clock=unix_clock, daemon_uid=daemon_uid, ha_uid=ha_uid,
                          eligible=eligible, timing=None))

    return {runner.hello: runner for runner in map(make_runner, bindings)}


async def listen(runners, path):
    import json
    from .contract import decode, frame_size

    # The expected peer is identical for every device. Authenticate it
    # before reading even the device selector.
    ha_uid, = {runner.ha_uid for runner in runners.values()}
    clock = next(iter(runners.values())).clock

    async def client(reader, writer):
        try:
            channel = UnixChannel(reader, writer, ha_uid, clock)
            async with asyncio.timeout(5):
                prefix = await reader.readexactly(4)
                body = await reader.readexactly(frame_size(prefix))
                generation = json.loads(body)[1]
                hello = decode(prefix + body, generation)
                runner = runners.get(hello.message)
                if (runner is None or not DAEMON.is_socket()
                        or DAEMON.stat().st_uid != runner.daemon_uid):
                    raise PermissionError("unavailable")
            await runner.serve(channel, generation, None, hello=hello)
        except Exception:
            # Reject only this stream. Never log a private wire payload.
            return
        finally:
            writer.close()

    server = await asyncio.start_unix_server(client, path, start_serving=False)
    path.chmod(0o660)
    await server.start_serving()
    return server


async def main():
    import os
    from pathlib import Path
    import pwd
    import time
    from .contract import BROKER

    runners = configured(Path(os.environ["CREDENTIALS_DIRECTORY"]),
                        Path("/etc/living-room-voice/devices.json"),
                        clock=asyncio.get_running_loop().time, unix_clock=lambda: int(time.time()),
                        daemon_uid=pwd.getpwnam("mentat").pw_uid, ha_uid=pwd.getpwnam("hass").pw_uid)
    async with await listen(runners, BROKER) as server:
        await server.serve_forever()


if __name__ == "__main__":
    asyncio.run(main())
