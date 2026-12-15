"""R9 replay in fresh interpreters, before adapter_harness imports the package."""

import asyncio
from contextlib import ExitStack
import json
import os
from pathlib import Path
import subprocess
import sys
import unittest
from unittest.mock import AsyncMock, patch
import wave

ROOT = Path(__file__).resolve().parent
HOST = ROOT.parents[1] / "hosts/ultraviolet"


class Isolation(unittest.TestCase):
    def replay(self, scenario):
        # Preserve the pinned HA wrapper's search path, without its module cache.
        result = subprocess.run(
            [sys.executable, "-B", "-P", __file__, scenario],
            input=json.dumps(sys.path), text=True, stdout=subprocess.PIPE, check=True)
        self.assertTrue(result.stdout.rstrip().endswith(f"{scenario} complete"), result.stdout)
        print(result.stdout, end="")

    def test_probe_entrypoint_monitors_positive_control(self):
        self.replay("control")

    def test_normal_assist_never_calls_probe(self):
        self.replay("normal")

    def test_experimental_adapter_never_calls_probe(self):
        self.replay("experimental")

    def test_abort_and_handback_keep_probe_dormant(self):
        self.replay("abort")

    def test_operator_stop_and_recovery_documented(self):
        readme = (ROOT / "README.md").read_text()
        recovery = (HOST / "voice_probe/ha-recovery.md").read_text()
        for source, start, end, required in (
            (readme, "### Release and stop authority", "On **vermissian**", (
                "Press Enter in the foreground HA terminal to stop",
                "physically mute and hold on any doubt")),
            (readme, "**Emergency recovery.**", "Keep both endpoints held.", (
                "Physically mute immediately", "Confirm playback and capture ended",
                "Verify it exited before starting the original service",
                "sudo systemctl start home-assistant",
                "hold mute until a fresh attended local verification succeeds")),
            (recovery, "Normally call cleanup", "Confirm normal ownership", (
                "say only a fresh Hey Google",
                "same HA subscription must receive and locally verify a new window",
                "any uncertain result, keep physical mute on",
                "Verify it has exited before restarting the original service",
                "Keep mute on until a new attended check succeeds",
                "sudo systemctl start home-assistant")),
        ):
            section = " ".join(source.split(start, 1)[1].split(end, 1)[0].split())
            for phrase in required:
                self.assertIn(phrase, section)
            print(start, section)
        print("Documentation only. Live recovery remains unchecked.")


class Blocked(Exception):
    """Raised synchronously, even for an unawaited call."""


def monitors(stack, hits, effects):
    from voice_probe import __main__ as cli, ha, ha_hook, ha_runtime, rehearsal
    from homeassistant.components.assist_pipeline.default_pipeline import _DefaultPipelineProcessor
    from homeassistant.components.voice_support.client import VoiceSupportClient
    from homeassistant.helpers import intent

    def trap(owner, name, log):
        label = f"{owner.__name__}.{name}"

        def blocked(*args, **kwargs):
            log.append(label)
            raise Blocked(label)

        stack.enter_context(patch.object(owner, name, blocked))
        return label

    targets = []
    for owner, names in (
        (cli, ("live", "run")),  # run was bound by from ... import before patching
        (ha_hook, ("install", "attended", "observe")),
        (ha, ("observe",)),
        (rehearsal, ("run",)),
        (ha_runtime, ("verify", "serve", "isolated")),
        (ha.Route, ("__init__", "now", "watch", "ready", "preflight", "arm",
                    "wait_wake", "start", "audio", "event", "decide", "end", "play",
                    "matches", "serve", "progress", "stop", "release", "disable",
                    "abort", "cleanup")),
        (ha.Session, ("__init__", "call", "inspect", "check", "admit", "microphone",
                      "play_local", "progress", "stop", "counters", "cleanup")),
    ):
        for name in names:
            targets.append((owner, name, trap(owner, name, hits)))

    for owner, names in (
        (_DefaultPipelineProcessor, ("speech_to_text", "recognize_intent", "text_to_speech")),
        (intent, ("async_handle",)),
        (ha_hook.voice_support, ("async_start_run",)),
        (VoiceSupportClient, ("async_start_run",)),
        (wave, ("open",)),
        (Path, ("write_bytes",)),
    ):
        for name in names:
            trap(owner, name, effects)

    def audit(event, args):
        if (event in {"socket.connect", "socket.sendto", "socket.getaddrinfo",
                      "subprocess.Popen", "os.system"} or
                event == "open" and args[2] & (os.O_WRONLY | os.O_RDWR | os.O_CREAT)):
            effects.append(event)
            raise Blocked(event)

    sys.addaudithook(audit)
    return targets


async def ordinary(case, sat, install_options=None):
    from voice_adapter.admission import install

    with (patch.object(type(sat), "handle_pipeline_start", new_callable=AsyncMock) as start,
          patch.object(type(sat), "handle_audio", new_callable=AsyncMock) as audio):
        start.return_value = 0
        if install_options is not None:
            original = sat._async_subscribe_voice_assistant
            install(sat, case.routes.append, **install_options)
            case.assertEqual(sat._async_subscribe_voice_assistant, original)
            sat._async_subscribe_voice_assistant()
            case.assertEqual(case.routes, [case.route])
        await case.request()
        await case.audio(b"ab")
        start.assert_awaited_once()
        audio.assert_awaited_once_with(b"ab", b"raw")


async def exercise(scenario):
    import voice_adapter
    from adapter_harness import SITE
    from test_adapter_admission import AdmissionTests

    case = AdmissionTests()
    case.assertTrue(Path(voice_adapter.__file__).is_relative_to(SITE))
    try:
        await case.asyncSetUp()
        p = case.offline
        if scenario == "normal":
            case.assertIsNone(voice_adapter.create_adapter())
            await ordinary(case, await case.satellite(), {})
            case.cli.connected_address = "172.31.0.84"
            await ordinary(case, await case.satellite(), {"enabled": True})
            case.assertFalse(p.effects)
            case.cli.send_voice_assistant_event.assert_not_called()
            print("Default-off and other satellite retained HA start and audio callbacks")
        else:
            session = voice_adapter.create_adapter(
                enabled=True, binding=case.binding, clock=p.clock, verifier=p,
                services=p, rooms=p.rooms, room=p, worker=p, sink=p.sink)
            case.route.arm(session.lifecycle, session.start, session.transport.data)
            if scenario == "rejected":
                p.verdict = None
            if scenario == "failed":
                p.join = AsyncMock(side_effect=ConnectionError)
            await case.request()
            await case.audio(b"ab" * 28800)
            case.assertEqual(p.effects["verification"], 1)
            if scenario in ("experimental", "abort"):
                case.assertEqual(p.effects["join"], 1)
                case.assertEqual(p.effects["mic_samples"], 11200)
                await case.audio(b"cd" * 320)
                case.assertEqual(p.effects["mic_samples"], 11520)
                if scenario == "abort":
                    disconnect, = case.data.disconnect_callbacks
                    disconnect()
                else:
                    await case.route.stop(False)
            else:
                case.assertEqual(p.effects["mic_samples"], 0)
                if scenario == "failed":
                    p.join.assert_awaited_once()
                    # Session releases the failed join before Subscription detaches.
                    if case.route.task is not None:
                        await case.route.task
                else:
                    case.assertEqual(p.effects["issue"], 0)
            await case.route.cleanup
            case.assertFalse(case.route.failed or case.route.active)
            case.assertFalse(case.data.disconnect_callbacks or case.route.prefix)
            case.assertTrue(session.lifecycle.closed)
            case.assertTrue(session.transport.closed)
            case.assertEqual(p.effects["close"], int(scenario != "rejected"))
            case.assertEqual(p.effects["handback"], 1)
            case.assertFalse(p.peers)
            await ordinary(case, case.sat)
            print(scenario, dict(p.effects), "restored HA start and audio")
        case.assertEqual(p.effects["dispatch"], 0)
        case.hass.services.async_call.assert_not_called()
        case.cli.switch_command.assert_not_called()
        case.cli.media_player_command.assert_not_called()
        case.assertEqual(case.config.active_wake_words, ["hey_google"])
    finally:
        case.doCleanups()


def main(scenario):
    sys.path[:] = json.load(sys.stdin)
    sys.path.append(str(HOST))
    hits, effects = [], []
    with ExitStack() as stack:
        targets = monitors(stack, hits, effects)
        check = unittest.TestCase()
        check.assertNotIn("voice_adapter", sys.modules)
        if scenario == "control":
            for owner, name, label in targets:
                with check.assertRaises(Blocked):
                    getattr(owner, name)()
                check.assertEqual(hits[-1], label)
            check.assertEqual(len(hits), len(targets))
            print("Positive monitor hits", len(hits), *hits)
        else:
            routes = {"normal": ("normal",), "experimental": ("rejected", "experimental"),
                      "abort": ("abort", "failed")}
            for route in routes[scenario]:
                asyncio.run(exercise(route))
                check.assertEqual(hits, [])
                print(route, "probe calls 0")
        check.assertEqual(effects, [])
        print("Zero persistent mic writes, external provider requests or command dispatch")
    print(scenario, "complete")


if __name__ == "__main__":
    main(sys.argv[1])
