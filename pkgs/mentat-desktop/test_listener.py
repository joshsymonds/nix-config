"""No hardware, account or network access."""
import asyncio
import json
import unittest
from unittest.mock import AsyncMock, Mock, call, patch
import listener as m


def node(name, serial, muted=False, level=0.5):
    return {"type": "PipeWire:Interface:Node", "id": serial + 3, "info": {
        "props": {"node.name": name, "object.serial": serial,
                  "media.class": "Audio/Source" if name.startswith("alsa_input.") else "Audio/Sink"},
        "state": "suspended", "params": {"Props": [{"mute": muted, "channelVolumes": [level]}]}}}


cam = "alsa_input.usb-046d_HD_Pro_Webcam_C920_abc-02.analog-stereo"
katana = "alsa_output.usb-Creative_Technology_Ltd_SB_Katana_V2X_xyz-03.analog-stereo"
hs = "usb-Corsair_Corsair_HS80_RGB_USB_Gaming_Headset-00."
mic = "alsa_input." + hs + "mono-fallback"
phones = "alsa_output." + hs + "analog-stereo"


class TestAudio(unittest.IsolatedAsyncioTestCase):
    def test_alarm_uses_working_sink_independently_of_wake_pair(self):
        desk = [node(cam, 1, muted=True), node(katana, 5)]
        headset = [node(mic, 6, muted=True), node(phones, 7)]
        for nodes, sink in [(desk, 5), (headset, 7), (desk + headset, 7),
                            ([node(katana, 5)], 5), ([node(phones, 7)], 7),
                            (desk + [node(phones, 7, muted=True)], 5)]:
            self.assertIsNone(m.route(nodes))
            self.assertEqual(m.alarm_sink(nodes), sink)

    def test_alarm_rejects_unusable_or_unrelated_sinks(self):
        soft = node(katana, 5)
        soft["info"]["params"]["Props"][0]["softMute"] = True
        failed = node(phones, 7)
        failed["info"]["state"] = "error"
        for output in [soft, failed, node(phones, 7, muted=True), node(katana, 5, level=0),
                       node("alsa_output.pci-x.hdmi-stereo", 2), node(katana + ".monitor", 9)]:
            self.assertIsNone(m.alarm_sink([output, node(mic, 6)]))

    async def test_ring_chimes_four_times_with_muted_microphone(self):
        timers = Mock()
        timers.expire.side_effect = [["Tea"], asyncio.CancelledError]
        graph = [node(cam, 1, muted=True), node(katana, 5)]
        with (patch.object(m, "child") as child,
              patch.object(asyncio, "create_subprocess_exec") as notify,
              patch.object(asyncio, "sleep"), patch.object(m, "chime") as chime):
            proc = child.return_value.__aenter__.return_value
            proc.communicate.return_value = (json.dumps(graph), None)
            proc.returncode = 0
            with self.assertRaises(asyncio.CancelledError):
                await m.ring(timers)
            notify.assert_awaited_once()
            self.assertEqual(chime.await_args_list, [call(5)] * 4)

    def test_only_real_working_pairs(self):
        base = [node(cam, 1), node("alsa_output.pci-x.hdmi-stereo", 2),
                node("spotify-sink", 3), node("victory-silent", 4)]
        self.assertIsNone(m.route(base))
        self.assertIsNone(m.route(base + [node(katana, 5, muted=True)]))
        self.assertIsNone(m.route(base + [node(katana, 5, level=0)]))
        self.assertIsNone(m.route([node(katana, 5), node(cam, 1, muted=True)]))
        self.assertIsNone(m.route([node(katana, 5)]))
        self.assertIsNone(m.route([node(mic, 6)]))
        self.assertEqual(m.route(base + [node(katana, 5)]), m.Route(1, 5, False))
        both = base + [node(katana, 5), node(phones, 7)]
        self.assertEqual(m.route(both + [node(mic, 6)]), m.Route(6, 7, True))
        self.assertIsNone(m.route(both + [node(mic, 6, muted=True)]))
        self.assertEqual(m.route([node(mic, 6), node(phones, 7)]), m.Route(6, 7, True))
        self.assertIsNone(m.route(base + [node(katana + ".monitor", 5)]))

    def test_monitor_ignores_snapshot_client_but_not_device_removal(self):
        known = set()
        self.assertTrue(m.nodes_changed([node(cam, 1), node(katana, 5)], known))
        self.assertFalse(m.nodes_changed([{"id": 93, "info": None}], known))
        self.assertTrue(m.nodes_changed([{"id": 8, "info": None}], known))
        self.assertNotIn(8, known)

    async def test_unplug_or_switch_stops_old_capture_first(self):
        events = []
        async def listen(pair):
            events.append(("open", pair.source))
            try:
                await asyncio.Future()
            finally:
                events.append(("closed", pair.source))
        async def routes():
            for pair in [None, m.Route(1,5,False), m.Route(1,5,False),
                         m.Route(6,7,True), None, None]:
                yield pair
                await asyncio.sleep(0)
        await m.supervise(routes(), listen)
        self.assertEqual(events, [("open",1), ("closed",1), ("open",6), ("closed",6)])

    async def test_duck_music_only_on_the_winning_output(self):
        stream = node("music", 7)
        stream["info"]["state"] = "running"
        stream["info"]["props"].update({"media.class": "Stream/Output/Audio", "media.role": "Music"})
        link = {"type": "PipeWire:Interface:Link",
                "info": {"input-node-id": 8, "output-node-id": 10}}
        graph = [node(katana, 5), stream, link]
        self.assertFalse(m.music_streams(graph, 9))
        async def snapshot(select):
            return select(graph)
        levels = stream["info"]["params"]["Props"][0]
        async def update(key, values):
            self.assertEqual(key, 10)
            levels["channelVolumes"] = list(values)
        with (patch.object(m, "snapshot", snapshot),
              patch.object(m, "set_levels", side_effect=update) as write):
            async with m.duck_music(5):
                self.assertAlmostEqual(levels["channelVolumes"][0], .32)
            self.assertEqual(levels["channelVolumes"], [.5])
            async with m.duck_music(5):
                levels["channelVolumes"] = [.72]
            self.assertEqual(levels["channelVolumes"], [.72])
            async with m.duck_music(5):
                stream["info"]["props"]["object.serial"] = 9
            self.assertEqual(write.await_count, 4)
            stream["info"]["props"]["media.role"] = "Communication"
            self.assertFalse(m.music_streams(graph, 5))

    async def test_verification_and_one_use_grant(self):
        pair = m.Route(1, 5, False)
        pcm = bytes(99200)
        with patch.object(m, 'post', new_callable=AsyncMock) as post:
            post.return_value = {"won": False}
            self.assertIsNone(await m.grant(pair, pcm, 73))
            self.assertEqual(post.await_count, 1)
            post.reset_mock()
            async def answer(path, body, wake=None):
                if path == '/v1/wake/verify':
                    self.assertEqual(body["quality"], 73)
                    self.assertEqual(len(m.base64.b64decode(body["pcm16le"])), 99200)
                    return dict(id=body["id"], won=True)
                self.assertEqual(path, '/v1/voice/token')
                self.assertEqual(wake, post.await_args_list[0].args[1]["id"])
                return {"url": m.SIGNAL, "token":"fixture"}
            post.side_effect = answer
            self.assertEqual(await m.grant(pair, pcm, 73), "fixture")
            self.assertEqual(post.await_count, 2)

    def test_silence_and_pure_noise_are_not_a_wake(self):
        detector = m.Detector()
        self.addCleanup(detector.close)
        for i in range(300):
            self.assertFalse(detector.hit(bytes(320)))
        self.assertEqual(m.quality(bytes(96000)), 0)
