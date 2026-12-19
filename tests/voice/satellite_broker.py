"""Two standby satellites sharing the packaged broker socket. No real devices."""
import asyncio
from dataclasses import replace
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from voice_experiment import broker, contract as c


class Satellites(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.clock = asyncio.get_running_loop().time
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.path = root / "broker.sock"
        daemon = root / "daemon.sock"
        self.enterContext(patch.object(broker, "DAEMON", daemon))
        await self.enterAsyncContext(await asyncio.start_unix_server(None, daemon))
        for name, value in zip(c.CREDENTIALS, ("house_" + "a"*32, "b"*64, "synthetic-speech-value")):
            (root / name).write_text(value)
        self.first = dict(satellite="sat.one", device="one", area="living_room")
        self.second = dict(satellite="sat.two", device="two", area="kitchen")

        def configured(devices):
            path = root / "devices.json"
            path.write_text(json.dumps(devices))
            return broker.configured(root, path, clock=self.clock, unix_clock=lambda: 1,
                                     ha_uid=os.getuid(), daemon_uid=os.getuid())

        for bad in ([], [self.first, dict(self.second, device="one")],
                    [self.first, dict(self.second, satellite="sat.one")],
                    [dict(self.first, area=" ")], [dict(self.first, surface="phone")]):
            with self.assertRaises(ValueError):
                configured(bad)
        self.runners = configured([self.first, self.second])
        self.a, self.b = c.DeviceHello(**self.first), c.DeviceHello(**self.second)
        self.started = asyncio.Queue()

        async def run(channel, generation, deadline, grant):
            # Keep both real grants alive together without opening LiveKit.
            self.started.put_nowait(grant.identity)
            await channel.reader.readexactly(1)

        for runner in self.runners.values():
            runner.run = run
        await self.enterAsyncContext(await broker.listen(self.runners, self.path))

    async def connect(self, hello, generation=1, *, reject=False):
        reader, writer = await asyncio.open_unix_connection(self.path)
        self.addCleanup(writer.close)
        channel = c.UnixChannel(reader, writer, os.getuid(), self.clock)
        deadline = self.clock() + 2
        if reject:
            await channel.send(c.Envelope(generation, hello), deadline)
            self.assertEqual(await reader.read(1), b"")
            return
        await c.negotiate(channel, generation, deadline, hello=hello)
        self.assertEqual((await channel.receive(generation, deadline)).message, c.Health(True, True))
        return channel

    async def test_isolation(self):
        async with asyncio.timeout(10):
            await self.connect(c.Hello(), reject=True)
            await self.connect(replace(self.a, area=self.b.area), reject=True)
            one, two = await asyncio.gather(self.connect(self.a), self.connect(self.b))
            await self.connect(self.a, 2, reject=True)
            self.assertTrue(self.started.empty())
            for channel, device in ((one, self.first), (two, self.second)):
                await channel.send(c.Envelope(1, c.Start(c.ApprovedStart.WAKE, **device)), None)
            first, second = await self.started.get(), await self.started.get()
            self.assertNotEqual(first.room, second.room)
            self.assertEqual({(i.satellite, i.device, i.area) for i in (first, second)},
                             {self.runners[h].binding for h in (self.a, self.b)})
            one.writer.write_eof()
            self.assertEqual(await one.reader.read(1), b"")
            self.assertFalse(self.runners[self.a].busy)
            self.assertTrue(self.runners[self.b].busy)
            await self.connect(self.a, 1, reject=True)
            # A new connection for A cannot claim B, even with a fresh generation.
            retry = await self.connect(self.a, 2)
            await retry.send(c.Envelope(2, c.Start(c.ApprovedStart.WAKE, **self.second)), None)
            self.assertEqual(await retry.reader.read(1), b"")
            self.assertTrue(self.started.empty())
            self.assertTrue(self.runners[self.b].busy)
            two.writer.write_eof()
            self.assertEqual(await two.reader.read(1), b"")
            self.assertFalse(self.runners[self.b].busy)


unittest.main()
