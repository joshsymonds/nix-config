import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import Mock, patch
from uuid import UUID

from experiment_harness import BROKER, CHECKER, CONNECTOR, EXPERIMENT
from test_experiment_capacity import Capacity as Capacity
from voice import house_contract as house
from voice_experiment.contract import daemon_bootstrap


def installed(name):
    spec = importlib.util.spec_from_file_location(name, CHECKER / "voice_experiment" / (name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


credentials = installed("credentials")
preflight = installed("preflight")
ADAPTER = Path(os.environ["ADAPTER"])
PHONE = b"phoneTestKey_987654: phoneSecretSentinel_0123456789abcdefgh\n"
SPEECH = "speechSentinel0123456789"
ENV = ("LIVEKIT_API_KEY=phoneTestKey_987654\n"
       "LIVEKIT_API_SECRET=phoneSecretSentinel_0123456789abcdefgh\n"
       "OPENAI_API_KEY=unrelatedSentinel\nELEVENLABS_API_KEY=" + SPEECH)


def units():
    expression = """host: let
      c = host.config;
      off = (host.extendModules { modules = [({lib, ...}: {
        services.living-room-voice.enable = lib.mkForce false;
      })]; }).config;
    in {
      disabled = !off.services.living-room-voice.enable && !(off.systemd.services ? voice-broker)
        && !(off.systemd.services ? living-room-voice-preflight)
        && off.services.livekit.keyFile == off.age.secrets.livekit-keys.path
        && !(off.services.home-assistant.config ? living_room_voice);
      installed = c.services.living-room-voice.enable && c.services.home-assistant.config ? living_room_voice;
      keyConsumers = builtins.map (name:
        builtins.elem (toString c.systemd.units."voice-keys.service".unit)
          (map toString c.systemd.services.${name}.restartTriggers)
      ) ["livekit" "voice-broker"];
      persisted = c.btrfs-impermanence.persistFiles;
      daemon = toString c.services.mentat.package;
      release = c.environment.etc."living-room-voice/release.json".text;
      units = builtins.mapAttrs (name: u: {path = toString u.unit; text = u.text;})
        (builtins.intersectAttrs {"voice-broker.service"=null;"voice-keys.service"=null;
          "living-room-voice-preflight.service"=null;
          "mentatd.service"=null;"livekit.service"=null;"home-assistant.service"=null;
          "mentat-voice.service"=null;} c.systemd.units);
    }"""
    return json.loads(subprocess.check_output(
        ["nix", "eval", "--json", ".#nixosConfigurations.ultraviolet", "--apply", expression]))


class Deployment(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.config = units()
        cls.units = {k: u["text"] for k, u in cls.config["units"].items()}
        for u in cls.config["units"].values():
            print("Evaluated", u["path"])

    def test_private_channel_independent_binding(self):
        i = house.Interaction(UUID(int=1), "sat", "device", "area")
        approved = house.Admission(i, i.room, i.participant, house.Approval.HOUSEHOLD)
        with tempfile.TemporaryDirectory() as tmp:
            subprocess.run([CONNECTOR / "node", Path(__file__).with_name("test_experiment_daemon.ts").resolve()],
                           input=daemon_bootstrap(1, approved), cwd=tmp, check=True)
        self.assertEqual(Path(self.config["daemon"]), CONNECTOR)
        main = (CONNECTOR / "mentat/src/main.ts").read_text()
        self.assertIn("start(backend, tracker)", main)
        self.assertIn("stopHouse();", main)

    def test_public_wire_and_phone_isolation(self):
        original = (BROKER / "voice").resolve().parent
        for source in ("server", "voicetoken", "wire", "claudecode", "policy", "house-session"):
            path = f"src/{source}.ts"
            self.assertEqual((CONNECTOR / "mentat" / path).read_bytes(), (original / path).read_bytes())
        self.assertIn("MENTAT_CLAUDE_BIN=", self.units["mentatd.service"])
        self.assertIn("private:/run/agenix/mentat-voice-private", self.units["mentat-voice.service"])
        sentinels = (SPEECH.encode(), b"phoneSecretSentinel", b"unrelatedSentinel", b"private-test-only")
        matches = []
        for root in (ADAPTER, BROKER, CHECKER, CONNECTOR, EXPERIMENT, original / "test/fixtures",
                     Path("tests/voice/fixtures")):
            for path in root.rglob("*"):
                if path.is_file() and not path.is_symlink():
                    data = path.read_bytes()
                    if any(value in data for value in sentinels):
                        matches.append(path)
        for unit, content in self.units.items():
            if any(value in content.encode() for value in sentinels):
                matches.append(unit)
        self.assertEqual(matches, [])
        print("Built packages, unit definitions and public fixtures: 0 private sentinel matches")

    def test_permanent_control_and_generation_check(self):
        self.assertTrue(self.config["installed"])
        self.assertIn("/etc/living-room-voice/devices.json", self.config["persisted"])
        self.assertNotIn("/etc/living-room-voice/token", self.config["persisted"])
        unit = self.units["living-room-voice-preflight.service"]
        self.assertIn("voice-broker.service", unit)
        self.assertIn("LoadCredential=ha-token:/home/joshsymonds/.config/home-assistant/token", unit)
        for name in ("voice-broker", "mentatd", "home-assistant", "mentat-voice"):
            self.assertNotIn("ha-token:", self.units[name + ".service"])
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "token").write_text("manual")
            with patch.object(preflight, "ETC", root), patch.dict(os.environ, {}, clear=True):
                self.assertEqual(preflight.ha_token(), "manual")
                os.environ["CREDENTIALS_DIRECTORY"] = str(root)
                with self.assertRaises(FileNotFoundError):
                    preflight.ha_token()
                (root / "ha-token").write_text("private\n")
                self.assertEqual(preflight.ha_token(), "private")

    def test_runtime_credentials_and_closed_defaults(self):
        self.assertTrue(self.config["disabled"])
        self.assertEqual(self.config["keyConsumers"], [True, True])
        self.assertIn("ReadWritePaths=-/var/lib/living-room-voice", self.units["home-assistant.service"])
        self.assertEqual(json.loads(self.config["release"])["packages"],
                         list(map(str, (ADAPTER, EXPERIMENT, BROKER, CONNECTOR, CHECKER))))
        self.assertFalse(json.loads(self.config["release"])["openFirewall"])
        broker = self.units["voice-broker.service"]
        self.assertNotIn("EnvironmentFile=", broker)
        families = {s.split("=", 1)[1] for s in broker.splitlines()
                    if s.startswith("RestrictAddressFamilies=")}
        self.assertEqual(families, {"AF_UNIX", "AF_INET", "AF_INET6", "AF_NETLINK"})
        self.assertIn("CapabilityBoundingSet=", broker.splitlines())
        self.assertEqual([s.split(":", 1)[0] for s in broker.splitlines() if s.startswith("LoadCredential=")],
                         ["LoadCredential=" + n for n in ("house-key", "house-secret", "elevenlabs-key")])
        self.assertIn("livekit-secrets:/run/living-room-keys/keys", self.units["livekit.service"])
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            phone, voice = root / "phone", root / "voice"
            phone.write_bytes(PHONE)
            voice.write_text(ENV)
            previous = None
            for _ in range(2):
                self.assertTrue(credentials.prepare(root, phone, voice))
                signing = (root / "house-secret").read_bytes()
                self.assertNotEqual(signing, previous)
                previous = signing
                self.assertEqual((root / "elevenlabs-key").read_text(), SPEECH)
                self.assertEqual((root / "keys").read_bytes(),
                                 PHONE + (root / "house-key").read_bytes() + b": " + signing + b"\n")
                for name in ("house-key", "house-secret", "elevenlabs-key", "keys"):
                    self.assertEqual((root / name).stat().st_mode & 0o777, 0o400)
            voice.write_text(ENV.replace(SPEECH, "REPLACE_ME_123456789"))
            self.assertFalse(credentials.prepare(root, phone, voice))
            self.assertFalse((root / "house-secret").exists())
            self.assertEqual((root / "keys").read_bytes(), PHONE)

    def test_preflight_rejects_mismatch_and_second_device(self):
        sat = "assist_satellite.synthetic"
        target = dict(device="d", satellite=sat, area="area")
        entries = [dict(entry_id=k, domain=k, data=data) for k, data in {
            "esphome": dict(host="172.31.0.83", port=6053, noise_psk="synthetic"),
            "voice_support": dict(host="127.0.0.1", port=10900),
            "mentat": dict(base_url="http://127.0.0.1:8484"),
            "elevenlabs": {},
        }.items()]
        entries[-1]["options"] = {"voice": preflight.VOICE}
        pipeline = dict(name="English", id="p", tts_engine="tts.cloud", stt_engine="stt.cloud",
                        conversation_engine="conversation.agent", language="en",
                        tts_language="en-US", stt_language="en", prefer_local_intents=True)
        other = dict(pipeline, id="q", name="English 2")
        device = dict(id="d", config_entries=["esphome"], area_id="area",
                      sw_version="26.11.0-2 (ESPHome 2026.11.2)")
        states = {sat: "idle", "select.a": "preferred", "select.b": "English 2"}
        api = {
            "config/device_registry/list": [device],
            "config/entity_registry/list": [
                dict(entity_id=name, unique_id="id-" + key, device_id="d", config_entry_id="esphome")
                for name, key in zip(states, ["sat", "pipeline", "pipeline_2"], strict=True)
            ] + [dict(entity_id=name, config_entry_id=domain) for name, domain in
                 [("tts.cloud", "elevenlabs"), ("stt.cloud", "elevenlabs"), ("conversation.agent", "mentat")]],
            "get_states": [dict(entity_id=k, state=v, attributes={}) for k, v in states.items()],
            "config_entries/get": [dict(e, state="loaded") for e in entries],
            "get_config": dict(version="2026.12.0"),
            "assist_satellite/get_configuration": dict(active_wake_words=["hey_google"]),
            "assist_pipeline/pipeline/list": dict(preferred_pipeline="p", pipelines=[pipeline, other]),
        }

        def check():
            return preflight.observe_ha(lambda kind, **kw: api[kind], entries, [target], False)

        self.assertTrue(all(check().values()))
        control = dict(entity_id="switch.trial", state="off", attributes={
            "friendly_name": "Living Room Interruptible Voice", "recovery_verified": True})
        api["get_states"].append(control)

        def staged():
            return preflight.observe_ha(lambda kind, **kw: api[kind], entries, [target], True)

        self.assertIsNone(staged()["no_capture"])
        control["attributes"]["capturing"] = True
        self.assertFalse(staged()["no_capture"])
        control["attributes"]["capturing"] = False
        self.assertTrue(all(staged().values()))
        observations = {}
        def observe():
            return preflight.observe_ha(lambda kind, **kw: api[kind], entries, [target], True, observations)

        self.assertIsNone(observe()["api"])
        control["attributes"]["api_version"] = "1.19"
        self.assertTrue(all(observe().values()))
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            current = root / "current"
            active = root / "active"
            release = json.loads(self.config["release"])
            (root / "devices.json").write_text(json.dumps([target]))
            (root / "release.json").write_text(json.dumps(release))
            active.write_text(json.dumps(release))
            current.write_text("previous")
            diagnostics = Mock()
            diagnostics.deployment.side_effect = lambda *args, **kwargs: (args, kwargs)

            def compare(expected, observed):
                if expected != observed:
                    raise PermissionError
                current.write_text("verified")

            diagnostics.publish.side_effect = compare

            def inspect(release, probe, values):
                values.update(observations)
                return {"provider": True if probe else None}

            with (patch.multiple(preflight, CURRENT=current, ACTIVE=active, ETC=root,
                                 publisher=lambda: diagnostics, status=inspect),
                  patch.object(preflight.sys, "argv", ["voice-deployment", "status"])):
                self.assertEqual(preflight.main(), 0)
                self.assertEqual(current.read_text(), "previous")
                diagnostics.publish.assert_not_called()
                preflight.sys.argv[1] = "preflight"
                self.assertEqual(preflight.main(), 0)
                self.assertEqual(current.read_text(), "verified")
                observations["device"]["area"] = "other"
                self.assertEqual(preflight.main(), 1)
                self.assertFalse(current.exists())
                current.write_text("stale")
                with patch.object(preflight, "publisher", return_value=object()):
                    self.assertEqual(preflight.main(), 1)
                self.assertFalse(current.exists())
        api["get_states"].pop()
        other["tts_voice"] = "wrong"
        self.assertFalse(check()["english_2"])
        pipeline["prefer_local_intents"] = False
        self.assertFalse(check()["english_1"])
        api["config/device_registry/list"].append(dict(device, id="foreign"))
        with self.assertRaises(ValueError):
            check()

    def test_disabled_startup_and_generation_restore(self):
        self.assertIn("BindsTo=mentatd.service livekit.service home-assistant.service podman-voice-support.service",
                      self.units["voice-broker.service"])
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            good = root / "generation-1"
            manifest = good / "etc/living-room-voice/release.json"
            manifest.parent.mkdir(parents=True)
            script = good / "bin/switch-to-configuration"
            script.parent.mkdir()
            script.write_text('#!/bin/sh\nset -eu\ntest "$1" = switch\necho disabled > state\n')
            script.chmod(0o700)
            manifest.write_text(json.dumps(dict(enable=False, phone=str(BROKER / "voice/agent.py"))))
            backup = root / "backup"
            system = root / "system"
            system.symlink_to(good)
            (root / "running").symlink_to(good)
            doc = Path("hosts/ultraviolet/voice_experiment/deployment.md").read_text()
            save, restore = [block.split("```")[0] for block in doc.split("```bash\n")[1:]]

            def rehearse(block):
                # Run the published steps only against the synthetic profile.
                block = block.replace("/nix/var/nix/gcroots/living-room-known-good", str(backup))
                block = block.replace("/nix/var/nix/profiles/system", str(system))
                block = block.replace("/run/current-system", str(root / "running"))
                self.assertNotIn("/nix/var", block)
                commands = """
systemctl() { test "$*" = "stop voice-broker.service"; echo stopped > state; }
nix-env() {
    test "$(cat state)" = stopped
    test "$1" = --profile && test "$2" = "$system" && test "$3" = --set
    ln -sTf "$4" "$system"
}
voice-deployment() { test "$1" = status; test "$(cat state)" = disabled; }
"""
                subprocess.run(["bash", "-c", commands + block], cwd=root, check=True)

            rehearse(save)
            self.assertTrue(preflight.restorable(backup))
            system.unlink()
            system.symlink_to(root / "generation-2")
            (root / "state").write_text("failed")
            phone = root / "phone"
            phone.write_bytes(PHONE)
            self.assertFalse(credentials.prepare(root, phone, root / "missing"))
            self.assertEqual((root / "keys").read_bytes(), PHONE)
            rehearse(restore)
            self.assertEqual(system.resolve(), good)
            self.assertEqual((root / "state").read_text().strip(), "disabled")
            manifest.write_text(json.dumps(dict(enable=True)))
            self.assertFalse(preflight.restorable(backup))
