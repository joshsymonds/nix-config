"""Exercise Mentat dispatch from admitted household callbacks."""

import asyncio
from pathlib import Path
from unittest.mock import Mock

import yaml
from aioesphomeapi.model import VoiceAssistantEventType as Event
from homeassistant.components.conversation import trigger
from homeassistant.components.intent import timers
from homeassistant.components.script.config import SCRIPT_ENTITY_SCHEMA
from homeassistant.core import callback
from homeassistant.helpers.script import Script
from voice_adapter.ports import Cancel, Disabled, Local, Owner, Progress, Speaker
from voice_adapter.session import RemoteIssuer

from adapter_harness import CountingRooms, Offline
from test_adapter_r5 import Assembly, PCM


TIMER = "set a timer for five minutes"


class BrokerRooms(CountingRooms, RemoteIssuer):
    """Use the production completion protocol with an in-memory room issuer."""

    async def issue_remote(self, start, binding, deadline):
        return self.issue(start, binding.satellite, binding.device, binding.area)


class AssembledR6(Assembly):
    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.io.rooms = BrokerRooms(self.effects, self.clock)

    async def finish_reply(self):
        await self.play()
        self.acknowledge()
        await self.session.complete_remote(self.g, self.session.active)
        self.io.media = Owner.IDLE

    async def install_media(self):
        def load(directory):
            return yaml.safe_load(Path(f"home-assistant/{directory}/living-room-media.yaml").read_text())

        self.assertFalse(any(t.get("trigger") == "conversation"
                             for a in load("automations") for t in a["triggers"]))
        scripts = load("scripts")
        self.triggers = []
        self.calls = []

        # A competing sentence listener must never get the final transcript.
        async def action(variables):
            self.triggers.append(variables["trigger"])

        self.addCleanup(await trigger.async_attach_trigger(
            self.hass, {"trigger": "conversation", "command": ["turn down the music"]},
            action, {"trigger_data": {"id": "sentinel"}}))

        async def run_script(call):
            sequence = SCRIPT_ENTITY_SCHEMA(scripts[call.service])["sequence"]
            await Script(self.hass, sequence, call.service, "script").async_run(
                dict(call.data), call.context)

        @callback
        def record(call):
            self.calls.append((call.service, call.data["entity_id"]))

        self.hass.services.async_register("script", "olive_rainforest", run_script)
        self.hass.services.async_register("music_assistant", "play_media", record)
        self.hass.services.async_register("script", "living_room_volume", run_script)
        self.hass.services.async_register("media_player", "volume_down", record)

    async def released(self):
        # Session handback precedes the device's end-of-run notification.
        self.assertTrue(await self.session._cleanup)
        self.assertFalse(self.io.peers)
        self.assertTrue(self.session.transport.closed)
        await self.stop()

    async def test_assembled_ordinary_finals_reach_mentat_unchanged(self):
        started = Mock()
        self.addCleanup(self.manager.register_handler(self.binding.device, started))
        await self.install_media()
        self.hass.states.async_set("media_player.living_room_ma", "playing")
        texts = (TIMER, "turn down the music", "Play Olive's Rainforest Mix from the living room.",
                 "Play Olive’s jungle sounds through the living room", "Play Olive's rainforest music",
                 "Turn off the TV.", "turn on the lights", "  Invent  a fable!  ")
        for n, text in enumerate(texts, 1):
            with self.subTest(text=text):
                await self.wake()
                await self.final(text)
                final, decision, _ = self.io.decide.await_args.args
                self.assertEqual((final.interaction_id, final.utterance, final.text),
                                 (self.key, 0, text))
                self.assertEqual((decision.status, decision.reply), (Local.UNHANDLED, ""))
                self.assertEqual(self.effects["dispatch"], n)
                started.assert_not_called()
                self.assertFalse(self.manager.timers or self.calls or self.triggers)
                await self.stop()

    async def test_assembled_contextual_light_followup(self):
        await self.wake()
        texts = ["turn on the reading lamp", "Actually, set it to 30 percent."]
        await self.final(texts[0])
        await self.finish_reply()
        self.assertEqual(self.session._window, 15)
        await self.final(texts[1], 1)
        await self.finish_reply()
        self.assertEqual(self.session._window, 15)
        self.clock.advance(15)
        self.session.expire()
        await self.released()
        self.assertEqual([(f.interaction_id, f.utterance, f.text, d.status, d.reply)
                          for (f, d, _), _ in self.io.decide.await_args_list],
                         [(self.key, n, text, Local.UNHANDLED, "") for n, text in enumerate(texts)])
        self.assertEqual([self.effects[k] for k in ("issue", "dispatch", "handback")], [1, 2, 1])

    async def test_assembled_uncertain_effect_returns_to_assist(self):
        # A worker could have acted before the dispatch acknowledgment timed out.
        async def delayed(final, decision, deadline):
            response = await Offline.decide(self.io, final, decision, deadline)
            self.clock.advance(self.session.limits.media)
            return response

        self.io.decide.side_effect = delayed
        await self.wake()
        with self.assertRaises(TimeoutError):
            await self.final(TIMER)
        await self.released()
        with self.assertRaises(Disabled):
            await self.final(TIMER)
        await self.ordinary()
        self.io.decide.assert_awaited_once()
        self.assertFalse(self.manager.timers)
        self.assertEqual([self.effects[k] for k in ("issue", "dispatch", "handback")], [1, 1, 1])

    async def pending_write(self):
        await self.wake()
        await self.final()
        self.assertIs(self.io.decide.await_args.args[1].status, Local.UNHANDLED)
        old = Cancel(self.key, self.session.active.response_id)
        frame = Speaker(self.key, 0, 0, 16000, PCM, old.response_id)
        write = asyncio.create_task(self.io.callbacks.speaker(self.g, frame), eager_start=True)
        command = self.peer.commands.get_nowait()
        token = command.media_url.rsplit("/", 1)[1]
        self.assertTrue(self.sink.matches(self.binding.device, token))
        queued = self.sink.queue.get_nowait()
        self.sink.queue.put_nowait(queued)
        self.assertIs(queued[0], frame)
        self.assertFalse(write.done() or queued[2].done())
        return write, queued[2], old, token

    async def test_assembled_correction_during_pending_write(self):
        write, done, old, token = await self.pending_write()
        await self.final("invent another fable", 1)
        with self.assertRaises(Disabled):
            await write
        self.assertTrue(done.cancelled())
        self.assertFalse(self.sink.matches(self.binding.device, token))
        self.assertIsNone(self.sink.response)
        self.assertEqual(self.session.transport.bounds, (0, 0))
        self.assertEqual([call.args[0] for call in self.io.send.await_args_list],
                         [old, Progress(self.key, old.response_id, None)])
        self.assertEqual([(call.args[0].utterance, call.args[1].status)
                          for call in self.io.decide.await_args_list],
                         [(0, Local.UNHANDLED), (1, Local.UNHANDLED)])
        before = self.effects["mic_samples"]
        await self.audio(PCM)
        self.assertEqual(self.effects["mic_samples"], before + 320)
        await self.play()
        self.assertNotEqual(self.cancel, old)
        self.assertIsNone(self.session._cleanup)
        self.assertEqual([self.effects[k] for k in ("dispatch", "issue", "Teardown", "handback")],
                         [2, 1, 0, 0])
        self.acknowledge()
        await self.stop()
        print("synthetic pending correction dispatches=2 rooms=1 premature teardowns=0 handbacks=0")

    async def test_assembled_pending_write_failure_closes(self):
        write, done, _, token = await self.pending_write()
        done.set_exception(Disabled())
        with self.assertRaises(Disabled):
            await write
        self.assertTrue(self.session._cleanup.done())
        self.assertFalse(self.sink.matches(self.binding.device, token))
        before = self.effects["mic_samples"]
        await self.audio(PCM)
        self.assertEqual(self.effects["mic_samples"], before)
        await self.released()
        self.assertEqual([self.effects[k] for k in ("dispatch", "Cancel", "Teardown", "handback")],
                         [1, 0, 1, 1])
        print("synthetic pending write failure dispatches=1 teardowns=1 handbacks=1 capture=0")

    async def test_assembled_correction_and_window_limits(self):
        await self.wake(90)
        await self.final()
        for n in range(1, 4):
            await self.play()
            old = self.cancel
            self.acknowledge()
            await self.final("invent another fable" if n < 3 else TIMER, n)
            self.assertTrue(self.reader.cancelled())
            self.assertEqual(self.io.send.await_args_list[-2].args[0], old)
            progress = self.io.send.await_args.args[0]
            self.assertEqual(progress.response_id, old.response_id)
            self.assertIsNone(progress.played_samples)
            self.assertEqual(self.session.transport.bounds, (0, 320))
            self.io.media = Owner.IDLE
        self.assertEqual((self.effects["Cancel"], self.effects["dispatch"]), (3, 4))
        await self.finish_reply()
        self.assertIsNone(self.session.active)
        self.assertEqual(self.session._window, 45)
        self.clock.advance(44)
        await self.audio(PCM)
        self.assertEqual(self.session._expires, 45)
        await self.final(TIMER, 4)
        await self.finish_reply()
        self.assertEqual(self.session._window, 89)
        self.clock.advance(45)
        self.session.expire()
        await self.released()
        self.assertFalse(self.manager.timers)
        self.assertEqual(self.effects["dispatch"], 5)
        with self.assertRaises(Disabled):
            await self.session.speaker(self.g, self.frame)

        player = self.entities.async_get_or_create("media_player", "test", "other")
        self.hass.states.async_set(player.entity_id, "playing")
        for idle, window in ((90, 45), (8, 8)):
            await self.wake(idle)
            await self.final(TIMER)
            await self.finish_reply()
            self.assertEqual(self.session._window, self.clock() + window)
            self.clock.advance(window - 1)
            before = self.effects["mic_samples"]
            await self.audio(PCM)
            self.assertEqual(self.effects["mic_samples"], before + 320)
            self.clock.advance(1)
            self.session.expire()
            await self.released()
        self.entities.async_update_entity(player.entity_id, area_id=self.binding.area)
        await self.wake()
        await self.final(TIMER)
        await self.finish_reply()
        await self.released()
        self.hass.states.async_set(player.entity_id, "paused")

        await self.wake()
        await self.final("no thanks")
        self.assertIs(self.io.decide.await_args.args[1].status, Local.UNHANDLED)
        await self.finish_reply()
        await self.released()
        print("synthetic corrections=3 listening window=45s shorter=8s followups=renewed "
              "noise extension=0 media and dismissal closed")

    async def test_assembled_alarm_button_and_restore(self):
        def timer_event(event, timer):
            if event is timers.TimerEventType.FINISHED:
                self.io.media = Owner.ALARM

        self.manager.register_handler(self.binding.device, timer_event)
        # An independently armed timer retains priority over Mentat playback.
        timer_id = self.manager.start_timer(self.binding.device, None, 5, None, "en")
        self.clock.advance(299)
        for owner in (Owner.RESPONSE, Owner.ANNOUNCEMENT, Owner.ALARM, Owner.OTHER):
            self.effects.clear()
            self.cli.send_voice_assistant_event.reset_mock()
            await self.wake()
            await self.final()
            await self.play()
            self.assertTrue(self.io.led)
            self.assertEqual(self.effects["duck"], 1)
            if owner is Owner.ALARM:
                self.clock.advance(1)
                self.manager._timer_finished(timer_id)
            else:
                self.io.media = owner
            if owner is Owner.RESPONSE:
                self.acknowledge()
            self.route.button(owner, intentional=True)
            await self.closed()
            self.assertFalse(self.io.led)
            self.assertTrue(self.reader.cancelled())
            self.assertIs(self.io.media, owner)
            self.assertEqual(self.effects["restore"], int(owner is Owner.RESPONSE))
            self.assertEqual([self.effects[k] for k in ("handback", "issue", "Teardown")], [1]*3)
            self.assertEqual([c.args[0] for c in self.cli.send_voice_assistant_event.call_args_list],
                             [Event.VOICE_ASSISTANT_WAKE_WORD_END, Event.VOICE_ASSISTANT_STT_START,
                              Event.VOICE_ASSISTANT_RUN_END])
            self.assertTrue(self.peer.commands.empty())
            print("synthetic media-owner", owner, "duck=1 LED end=1 restore",
                  self.effects["restore"], "button handback=1")
