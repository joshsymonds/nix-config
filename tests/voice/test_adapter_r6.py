"""Exercise local Assist decisions from admitted household callbacks."""

import asyncio
from pathlib import Path

import yaml
from aioesphomeapi.model import VoiceAssistantEventType as Event
from homeassistant.components.conversation import trigger
from homeassistant.components.intent import timers
from homeassistant.components.script.config import SCRIPT_ENTITY_SCHEMA
from homeassistant.core import callback
from homeassistant.helpers.script import Script
from voice_adapter.ports import Cancel, Disabled, Local, Owner, Progress, Speaker

from test_adapter_r5 import Assembly, PCM


TIMER = "set a timer for five minutes"


class AssembledR6(Assembly):
    async def install_media(self):
        def load(directory):
            return yaml.safe_load(Path(f"home-assistant/{directory}/living-room-media.yaml").read_text())

        automation = next(a for a in load("automations") if a["id"] == "living_room_voice_media")
        scripts = load("scripts")
        self.triggers = []
        self.calls = []

        async def action(variables):
            self.triggers.append(variables["trigger"])
            sequence = SCRIPT_ENTITY_SCHEMA({"sequence": automation["actions"]})["sequence"]
            return await Script(self.hass, sequence, "voice", "automation").async_run(
                variables, self.turn.context)

        for config in automation["triggers"]:
            self.addCleanup(await trigger.async_attach_trigger(
                self.hass, config, action, {"trigger_data": {"id": config["id"]}}))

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

    async def test_assembled_timer_music_and_explicit_miss(self):
        started = []
        b = self.binding
        self.manager.register_handler(b.device, lambda event, timer: started.append((event, timer)))
        room = "media_player.living_room_ma"
        await self.wake()
        await self.final(TIMER)
        ((event, timer),) = started
        self.assertIs(event, timers.TimerEventType.STARTED)
        self.assertEqual((timer.device_id, timer.area_id, timer.seconds, timer.language),
                         (b.device, b.area, 300, self.turn.language))
        self.assertIs(timer.context, self.turn.context)
        await self.install_media()
        self.hass.states.async_set(room, "playing")
        self.hass.states.async_set("media_player.kitchen_ma", "playing")
        await self.final("turn down the music", 1)
        await self.released()
        self.assertEqual(self.calls, [("volume_down", [room])])
        matched, = self.triggers
        request = matched["user_input"]
        self.assertEqual((matched["satellite_id"], matched["device_id"], request["language"],
                          request["conversation_id"], request["context"]),
                         (b.satellite, b.device, self.turn.language,
                          self.turn.conversation_id, self.turn.context.as_dict()))
        self.assertEqual(self.effects["dispatch"], 0)
        self.hass.states.async_remove(room)
        self.hass.states.async_remove("media_player.kitchen_ma")
        await self.wake()
        await self.final()
        self.assertEqual([call.args[1].status for call in self.io.decide.await_args_list],
                         [Local.HANDLED, Local.HANDLED, Local.UNHANDLED])
        self.assertEqual(self.effects["dispatch"], 1)
        await self.play()
        self.acknowledge()
        await self.stop()
        print("synthetic timer=1 room_music=1 unrelated=0 local dispatch=0 explicit miss dispatch=1")

    async def test_assembled_rainforest_destination(self):
        await self.install_media()
        for phrase, player in [
            ("Play Olive's Rainforest Mix from the living room.", "living_room_ma"),
            ("Play Olive’s jungle sounds through the living room", "living_room_ma"),
            ("Play Olive's rainforest music", "whole_house"),
        ]:
            self.calls.clear()
            await self.wake()
            await self.final(phrase)
            self.assertEqual(self.calls, [("play_media", ["media_player." + player])], phrase)
            self.assertEqual(self.effects["dispatch"], 0)
            await self.stop()

    async def test_assembled_uncertain_effect_returns_to_assist(self):
        started = []

        def delayed(event, timer):
            started.append(event)
            self.clock.advance(self.session.limits.media)

        self.manager.register_handler(self.binding.device, delayed)
        await self.wake()
        with self.assertRaises(TimeoutError):
            await self.final(TIMER)
        await self.released()
        with self.assertRaises(Disabled):
            await self.final(TIMER)
        await self.ordinary()
        self.assertEqual(started, [timers.TimerEventType.STARTED])
        self.assertEqual(len(self.manager.timers), 1)
        self.assertEqual([self.effects[k] for k in ("issue", "dispatch", "handback")], [1, 0, 1])
        print("synthetic uncertain effects=1 replay=0 dispatch=0 ordinary verified Assist resumed")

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
        started = []
        self.manager.register_handler(self.binding.device, lambda event, timer: started.append(event))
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
        self.assertEqual((self.effects["Cancel"], self.effects["dispatch"]), (3, 3))
        self.assertIsNone(self.session.active)
        self.assertEqual(self.session._window, 45)
        self.clock.advance(44)
        await self.audio(PCM)
        self.assertEqual(self.session._expires, 45)
        await self.final(TIMER, 4)
        await self.released()
        self.assertEqual(len(self.manager.timers), 2)
        self.assertEqual(started, [timers.TimerEventType.STARTED]*2)
        with self.assertRaises(Disabled):
            await self.session.speaker(self.g, self.frame)

        player = self.entities.async_get_or_create("media_player", "test", "other")
        self.hass.states.async_set(player.entity_id, "playing")
        for idle, window in ((90, 45), (8, 8)):
            await self.wake(idle)
            await self.final(TIMER)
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
        await self.released()
        self.hass.states.async_set(player.entity_id, "paused")

        async def dismiss(variables):
            sequence = SCRIPT_ENTITY_SCHEMA({"sequence": [{"set_conversation_response": "OK"}]})
            return await Script(self.hass, sequence["sequence"], "dismiss", "automation").async_run(
                variables, self.turn.context)

        self.addCleanup(await trigger.async_attach_trigger(
            self.hass, {"command": ["no thanks"]}, dismiss, {"trigger_data": {}}))
        await self.wake()
        await self.final("no thanks")
        self.assertIs(self.io.decide.await_args.args[1].status, Local.HANDLED)
        self.assertTrue(self.io.decide.await_args.args[1].reply)
        await self.released()
        print("synthetic corrections=3 listening window=45s shorter=8s followups=1 "
              "noise extension=0 media and dismissal closed")

    async def test_assembled_alarm_button_and_restore(self):
        def timer_event(event, timer):
            if event is timers.TimerEventType.FINISHED:
                self.io.media = Owner.ALARM

        self.manager.register_handler(self.binding.device, timer_event)
        await self.wake()
        await self.final(TIMER)
        timer_id, = self.manager.timers
        await self.stop()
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
