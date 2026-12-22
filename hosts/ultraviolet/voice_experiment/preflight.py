"""Read-only host observations. Emit only known labels, revisions and verdicts."""
import hashlib
import http.client
import json
from itertools import count
import os
from pathlib import Path
import re
import subprocess
import sys

VOICE = "sEvGe9OwdHzYMnAxOHZM"
ETC = Path("/etc/living-room-voice")
GOOD = Path("/nix/var/nix/gcroots/living-room-known-good-a60151e")
HA = Path("/var/lib/hass")
CURRENT = Path("/run/living-room-voice-deployment.json")
ACTIVE = Path("/run/current-system/etc/living-room-voice/release.json")
RUNTIME = Path("/run/living-room-voice")


def one(items):
    item, = items
    return item


def read(path):
    return json.loads(path.read_bytes())


# Public inventory is packaged from the same file as the HA adapter. Private
# HA identifiers are independently matched through the live registry.
SPEAKERS = {name: row for name, row in read(Path(__file__).with_name("speakers.json")).items()
            if "interruptibleArea" in row}


def inventory(allowed):
    if (not SPEAKERS or type(allowed) is not list or len(allowed) != len(SPEAKERS)
            or any(not re.fullmatch("[a-z0-9]+(?:-[a-z0-9]+)*", name) for name in SPEAKERS)
            or any(type(value) is not str or not value or value.strip() != value
                   for row in SPEAKERS.values() for value in (row.get("ip"), row["interruptibleArea"]))
            or any(len({row[field] for row in SPEAKERS.values()}) != len(SPEAKERS)
                   for field in ("ip", "interruptibleArea"))):
        raise ValueError("invalid speaker inventory")
    for row in allowed:
        if (type(row) is not dict or set(row) != {"device", "satellite", "area"}
                or any(type(v) is not str or not v or v.strip() != v or not v.isprintable()
                       for v in row.values())):
            raise ValueError("invalid device binding")
    targets = {row["satellite"]: row for row in allowed}
    if len(targets) != len(allowed) or len({r["device"] for r in allowed}) != len(allowed):
        raise ValueError("ambiguous device binding")
    return targets


def observe_ha(call, entries, allowed, enabled, observations=None):
    targets = inventory(allowed)
    areas = {a["area_id"]: a["name"] for a in call("config/area_registry/list")}
    devices = call("config/device_registry/list")
    registry = call("config/entity_registry/list")
    states = {s["entity_id"]: s for s in call("get_states")}
    live = {e["entry_id"] for e in call("config_entries/get") if e["state"] == "loaded"}
    entries = {e["entry_id"]: e for e in entries if not e.get("disabled_by")}

    def entry(domain, **fields):
        return one(e for e in entries.values() if e["domain"] == domain and
                   all(e["data"].get(k) == v for k, v in fields.items()))

    listing = call("assist_pipeline/pipeline/list")
    version = call("get_config")["version"]

    def observe_speaker(speaker, observations):
        esp = entry("esphome", host=speaker["ip"])
        device = one(d for d in devices if esp["entry_id"] in d["config_entries"])
        entities = [e for e in registry if e.get("device_id") == device["id"]]
        sat = one(e for e in entities if e["entity_id"].startswith("assist_satellite."))
        name = sat["entity_id"]
        support = entry("voice_support")
        wake = call("assist_satellite/get_configuration", entity_id=name)
        checks = {
            "allowlist": (areas.get(device["area_id"]) == speaker["interruptibleArea"]
                          and targets.get(name) == dict(device=device["id"], area=device["area_id"], satellite=name)
                          and bool(device["area_id"]) and sat.get("area_id") in (None, device["area_id"])
                          and esp["entry_id"] == sat["config_entry_id"] in live
                          and esp["data"]["port"] == 6053 and bool(esp["data"]["noise_psk"])),
            "firmware": device["sw_version"] == "26.11.0-3 (ESPHome 2026.11.2)",
            "ha": version == "2026.12.0",
            "verifier": (support["entry_id"] in live and support["data"]["host"] == "127.0.0.1"
                         and support["data"]["port"] == 10900 and "hey_google" in wake["active_wake_words"]),
            "idle": states[name]["state"] == "idle",
        }
        controls = [s for s in states.values() if s["entity_id"].startswith("switch.")
                    and s["attributes"].get("friendly_name") == speaker["interruptibleArea"] + " Interruptible Voice"]
        attrs = controls[0]["attributes"] if len(controls) == 1 else {}
        standby = (len(controls) == 1 and controls[0]["state"] == "on"
                   and attrs.get("standby_verified") is True and attrs.get("capturing") is False)
        checks["control"] = (len(controls) == 1 and (controls[0]["state"] == "off" or standby)
                             if enabled else not controls)
        checks["no_capture"] = not controls and checks["idle"]
        if enabled:
            checks["no_capture"] = attrs["capturing"] is False if "capturing" in attrs else None
        checks["handback"] = (standby or attrs.get("recovery_verified")) if enabled else checks["idle"]

        if enabled and observations is not None:
            api = attrs.get("api_version")
            checks["api"] = api == "1.19" if api else None
            project, firmware = re.fullmatch(r"([^ ]+) \(ESPHome ([^)]+)\)", device["sw_version"]).groups()
            observations.update(api=api, firmware=firmware, project=project, ha=version,
                                device=dict(device=device["id"], area=device["area_id"], satellite=name))

        def engine(pipeline, key, domain):
            entity = one(e for e in registry if e["entity_id"] == pipeline[key])
            service = entries[entity["config_entry_id"]]
            if service["entry_id"] not in live or service["domain"] != domain:
                raise ValueError("unavailable engine")
            return service

        for index, suffix in enumerate(("-pipeline", "-pipeline_2")):
            selector = one(e for e in entities if e["unique_id"].endswith(suffix)
                           and e["entity_id"].startswith("select."))
            selected = states[selector["entity_id"]]["state"]
            key, value = ("id", listing["preferred_pipeline"]) if selected == "preferred" else ("name", selected)
            pipeline = one(p for p in listing["pipelines"] if p[key] == value)
            agent = engine(pipeline, "conversation_engine", "mentat")
            tts = engine(pipeline, "tts_engine", "elevenlabs")
            engine(pipeline, "stt_engine", "elevenlabs")
            voice = pipeline.get("tts_voice") or tts["options"]["voice"]
            if observations is not None:
                observations["voice"] = voice
            checks[f"english_{index+1}"] = (
                selector["config_entry_id"] == esp["entry_id"]
                and all(pipeline[k].split("-")[0] == "en" for k in ("language", "tts_language", "stt_language"))
                and pipeline.get("prefer_local_intents") is False and voice == VOICE
                and agent["data"]["base_url"].rstrip("/") == "http://127.0.0.1:8484")
        return checks

    hidden = {e["entity_id"] for e in registry
              if e.get("options", {}).get("conversation", {}).get("should_expose") is False}
    checks = {"garage_hidden": {"cover.garage_door", "script.garage_phone_approval"} <= hidden}
    if observations is not None:
        observations.clear()
    for index, (key, speaker) in enumerate(SPEAKERS.items(), 1):
        values = {} if observations is not None else None
        result = observe_speaker(speaker, values)
        prefix = f"speaker_{index}_" if len(SPEAKERS) > 1 else ""
        checks.update({prefix + name: ok for name, ok in result.items()})
        if enabled and observations is not None:
            observations[key] = values
    return checks


def authenticated(token, allowed, enabled, observations=None):
    from websockets.sync.client import connect
    with connect("ws://127.0.0.1:8123/api/websocket", proxy=None, max_size=32 << 20) as ws:
        def receive():
            return json.loads(ws.recv(timeout=8))

        if receive()["type"] != "auth_required":
            raise ValueError("unexpected endpoint")
        ws.send(json.dumps(dict(type="auth", access_token=token)))
        if receive()["type"] != "auth_ok":
            raise ValueError("authentication failed")
        ids = count(1)

        def call(kind, **params):
            number = next(ids)
            ws.send(json.dumps(dict(type=kind, id=number, **params)))
            result = receive()
            if result["id"] != number or result["success"] is not True:
                raise ValueError("unavailable observation")
            return result["result"]

        entries = read(HA / ".storage/core.config_entries")["data"]["entries"]
        return observe_ha(call, entries, allowed, enabled, observations)


def run(*args):
    return subprocess.check_output(args, stderr=subprocess.DEVNULL, timeout=10, text=True).strip()


def proc_dir(unit):
    pid = int(run("systemctl", "show", "-p", "MainPID", "--value", unit))
    return Path("/proc") / str(pid)


def process(unit):
    proc = proc_dir(unit)
    env = dict(x.split(b"=", 1) for x in (proc / "environ").read_bytes().split(b"\0") if x)
    return (proc / "cmdline").read_bytes(), env


def metadata_object(pairs):
    data = dict(pairs)
    if len(data) != len(pairs):
        raise ValueError("ambiguous metadata")
    return data


def invalid_constant(_):
    raise ValueError("invalid metadata number")


def metadata(key, path, required):
    # HTTPSConnection does not follow redirects. Keep both reads bounded.
    conn = http.client.HTTPSConnection("api.elevenlabs.io", timeout=5)
    try:
        conn.request("GET", path, headers={"xi-api-key": key})
        reply = conn.getresponse()
        if reply.status != 200:
            raise ValueError("metadata unavailable")
        limit = 1 << 20
        body = reply.read(limit + 1)
        if len(body) > limit:
            raise ValueError("oversized metadata")
        data = json.loads(body, object_pairs_hook=metadata_object, parse_constant=invalid_constant)
        if not isinstance(data, dict):
            raise ValueError("invalid metadata")
        current = reply.getheader("current-concurrent-requests")
        maximum = reply.getheader("maximum-concurrent-requests")
        if current is None and maximum is None:
            return data, None
        valid = all(re.fullmatch("[0-9]+", value or "") for value in (current, maximum))
        return data, valid and int(maximum) - int(current) >= required
    finally:
        conn.close()


def entitled(account, required):
    # Pinned phone and household profiles share standard API TTS
    # (eleven_v4_turbo) and realtime STT (scribe_v3_live). See deployment.md.
    limits = {"creator": (5, 15)}
    tier = account.get("tier")
    if account.get("status") != "active" or not isinstance(tier, str) or tier not in limits:
        return False
    # Do not let the tier override a narrower account restriction. Unknown
    # concurrency fields require review before we can interpret their scope.
    for field, value in account.items():
        if "concurren" in field.lower():
            if field not in ("concurrency_limit", "max_concurrent_requests",
                             "tts_concurrency_limit", "realtime_stt_concurrency_limit"):
                return False
            if type(value) is not int or value < required:
                return False
    return min(limits[tier]) >= required


def provider(key):
    # Even an idle speaker may wake during a phone call.
    required = len(SPEAKERS) + 1
    if len(key) < 16 or re.search(rb"replace|placeholder|dummy|change.?me|example|your.?key", key, re.I):
        return {"provider": False, "concurrency": None}
    checks = {"provider": None, "concurrency": None}
    try:
        voice, spare = metadata(key, "/v1/voices/" + VOICE, required)
        checks["provider"] = voice.get("voice_id") == VOICE
        if not checks["provider"]:
            return checks
        if spare is None:
            # Plan limits establish entitlement only. Instantaneous usage
            # remains unknown when the provider omits both headers.
            checks["entitlement"] = None
            account, spare = metadata(key, "/v1/user/subscription", required)
            checks["entitlement"] = entitled(account, required)
        checks["concurrency"] = spare
    except (OSError, http.client.HTTPException, ValueError, RecursionError):
        # Leave the failed observation unknown without exposing response data.
        return checks
    return checks


def network(settings, firewall):
    if (not firewall["enable"] or 7881 not in firewall["tailnet"]["allowedTCPPorts"]
            or {"from": 50000, "to": 51000} not in firewall["tailnet"]["allowedUDPPortRanges"]):
        return False
    for protocol, start, end in (("TCP", 7880, 7881), ("UDP", 50000, 51000)):
        if (any(start <= port <= end for port in firewall[f"allowed{protocol}Ports"])
                or any(r["from"] <= end and r["to"] >= start
                       for r in firewall[f"allowed{protocol}PortRanges"])):
            return False
    cmd, _ = process("livekit")
    arg = one(x for x in cmd.split(b"\0") if x.startswith(b"--config="))
    actual = read(Path(arg.split(b"=", 1)[1].decode()))
    if any(actual[k] != settings[k] for k in ("bind_addresses", "port", "rtc")):
        return False
    rtc = settings["rtc"]
    listeners = run("ss", "-Hln", "-t", "sport = :7880").splitlines()
    serve = json.loads(run("tailscale", "serve", "status", "--json"))
    front = "ultraviolet.tail82223.ts.net:7443"
    return (len(listeners) == 1 and listeners[0].split()[3] == "127.0.0.1:7880"
            and settings["bind_addresses"] == ["127.0.0.1"] and settings["port"] == 7880
            and rtc["interfaces"]["includes"] == ["tailscale0"] and not rtc["use_external_ip"]
            and rtc["node_ip"] == "100.66.32.65" and not rtc["enable_loopback_candidate"]
            and (rtc["tcp_port"], rtc["port_range_start"], rtc["port_range_end"]) == (7881, 50000, 51000)
            and not (serve.get("AllowFunnel") or {}).get(front)
            and serve["Web"][front]["Handlers"]["/"]["Proxy"] == "http://127.0.0.1:7880")


def restorable(root):
    manifest = read(root / "etc/living-room-voice/release.json")
    return (manifest["enable"] is False and (root / "bin/switch-to-configuration").is_file()
            and VOICE in (Path(manifest["phone"]).parent / "profiles.py").read_text())


def report_permissions():
    root = Path("/var/lib/living-room-voice")
    if root.owner() != "hass" or root.stat().st_mode & 0o777 != 0o700:
        return False
    for report in (root / "report.json", *root.glob("report-*.json")):
        if report.is_symlink() or (report.exists() and (
                not report.is_file() or report.owner() != "hass"
                or report.stat().st_mode & 0o077 or report.stat().st_nlink != 1)):
            return False
    return True


def ha_token():
    credentials = os.environ.get("CREDENTIALS_DIRECTORY")
    path = Path(credentials) / "ha-token" if credentials else ETC / "token"
    return path.read_text().strip()


def status(release, probe, observations):
    enabled = release["enable"]
    adapter, ha, broker, connector, checker = map(Path, release["packages"])
    checks = {}

    def check(label, operation):
        try:
            value = operation()
            if isinstance(value, dict):
                checks.update(value)
            else:
                checks[label] = value
        except Exception:
            # An unavailable API (including protocol-specific errors) must
            # neither hide independent observations nor print its payload.
            checks[label] = None

    check("revisions", lambda: (bool(re.fullmatch("[0-9a-f]{40}", release["config"]))
          and all((p / "mentat-rev").read_text().strip() == release["mentat"]
                  for p in (adapter, ha, broker, connector, checker))
          and Path(__file__).resolve().is_relative_to(checker)))
    def backup():
        original = read(GOOD / "etc/living-room-voice/release.json")
        return restorable(GOOD) and all(original[key] == release[key]
                                        for key in ("phone", "mentat", "claude"))

    check("backup", backup)
    check("binary", lambda: process("mentatd")[1][b"MENTAT_CLAUDE_BIN"] == release["claude"].encode()
          and release["claude"].endswith("-claude-code-cli-2.1.354/bin/claude"))
    def models():
        env = process("mentatd")[1]
        return env.get(b"MENTAT_MODEL") == env.get(b"MENTAT_VOICE_MODEL") == b"claude-opus-5-6"

    check("models", models)
    check("daemon", lambda: (release["daemon"] + "/lib/mentat/src/main.ts").encode()
          in process("mentatd")[0] if not enabled else
          release["daemon"] == str(connector) and
          (str(connector) + "/mentat/src/main.ts").encode() in process("mentatd")[0])
    check("active_generation", lambda: release == read(ACTIVE))
    check("verifier_service", lambda: run("systemctl", "is-active", "podman-voice-support") == "active")
    check("network", lambda: not release["openFirewall"] and network(release["settings"], release["firewall"]))
    check("ha_registry", lambda: authenticated(ha_token(),
                                               read(ETC / "devices.json"), enabled, observations))

    def speech():
        cmd, env = process("mentat-voice")
        phone = Path(release["phone"]).parent
        styles = [(p / "spoken-style.txt").read_bytes()
                  for p in (phone, broker / "voice", connector / "mentat/voice")]
        return {"phone": release["phone"].encode() in cmd and
                env.get(b"MENTAT_VOICE_TTS_VOICE", VOICE.encode()) == VOICE.encode(),
                "style": VOICE in (phone / "profiles.py").read_text() and bool(styles[0].strip()) and len(set(styles)) == 1 and
                (phone / "profiles.py").read_bytes() == (broker / "voice/profiles.py").read_bytes()}

    check("speech", speech)
    if probe:
        checks["concurrency"] = None
        check("provider", lambda: provider(process("mentat-voice")[1][b"ELEVENLABS_API_KEY"]))
    else:
        checks.update(provider=None, concurrency=None)
    if enabled:
        def credentials():
            root = Path("/run/living-room-keys")
            broker_keys = proc_dir("voice-broker") / "root/run/credentials/voice-broker.service"
            for name in ("house-key", "house-secret", "elevenlabs-key"):
                if (broker_keys / name).read_bytes() != (root / name).read_bytes():
                    return False
            live = (proc_dir("livekit") / "root/run/credentials/livekit.service/livekit-secrets").read_bytes()
            return (live == (root / "keys").read_bytes()
                    and live == Path("/run/agenix/livekit-keys").read_bytes().rstrip() + b"\n"
                    + (root / "house-key").read_bytes() + b": " + (root / "house-secret").read_bytes() + b"\n"
                    and (root / "elevenlabs-key").read_bytes() == process("mentat-voice")[1][b"ELEVENLABS_API_KEY"])

        check("credentials", credentials)
        check("report_permissions", report_permissions)
        def imports():
            paths = process("home-assistant")[1][b"PYTHONPATH"].decode().split(":")
            site = one(Path(p) for p in paths if "-living-room-ha-path/" in p)
            return ((site / "voice_experiment").resolve(strict=True) == ha / "voice_experiment"
                    and (site / "voice_adapter").resolve(strict=True)
                    == adapter / "lib/python3.14/site-packages/voice_adapter")

        check("ha_imports", imports)
        check("broker", lambda: process("voice-broker")[1][b"PYTHONPATH"] == str(broker).encode()
              and all((RUNTIME / f"{name}.sock").is_socket() and
                      (RUNTIME / f"{name}.sock").stat().st_mode & 0o777 == 0o660
                      for name in ("broker", "daemon")))
        check("component", lambda: (HA / "custom_components/living_room_voice").resolve(strict=True)
              == ha / "custom_components/living_room_voice")
    else:
        check("disabled", lambda: not (RUNTIME / "broker.sock").exists()
              and not (RUNTIME / "daemon.sock").exists()
              and run("systemctl", "show", "-p", "ActiveState", "--value", "voice-broker") == "inactive")
    return checks


def projection(diagnostics, release, style_path, **identity):
    adapter, ha, worker, connector, _ = release["packages"]
    return diagnostics.deployment(
        release["config"], release["mentat"],
        config=dict(adapter=adapter, worker=worker, component=ha, enabled=release["enable"],
                    signal=release["settings"]),
        endpoints=dict(phone=release["phone"], household=connector),
        style=dict(sha256=hashlib.sha256(style_path.read_bytes()).hexdigest()), **identity)


def publisher():
    # -I excludes the working directory and user packages. Import only the
    # checker installed beside this script, never an HA custom component.
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    from voice_experiment import diagnostics
    return diagnostics


def publish(release, observations):
    diagnostics = publisher()
    targets = inventory(read(ETC / "devices.json"))
    if observations.keys() != SPEAKERS.keys():
        raise ValueError("incomplete observations")
    active = read(ACTIVE)
    expected, observed = {}, {}
    for key, values in observations.items():
        target = targets.pop(values["device"]["satellite"])
        expected[key] = projection(
            diagnostics, release, Path(release["phone"]).parent / "spoken-style.txt",
            device=target, firmware="2026.11.2", project="26.11.0-3",
            ha="2026.12.0", api="1.19", voice=VOICE)
        observed[key] = projection(
            diagnostics, active, Path(active["packages"][2]) / "voice/spoken-style.txt", **values)
    diagnostics.publish(expected, observed)


def main():
    if sys.argv[1:] not in (["status"], ["verify"], ["preflight"]):
        raise SystemExit("usage: voice-deployment status|verify|preflight")
    probe = sys.argv[1] == "preflight"
    if probe:
        CURRENT.unlink(missing_ok=True)
    release = read(ETC / "release.json")
    for key in ("mentat", "config"):
        value = release[key]
        print(key, value if re.fullmatch("[a-f0-9]{40}", value) else "unknown")
    print("experiment", "installed" if release["enable"] else "disabled")
    print("speech slots required", len(SPEAKERS) + 1)
    observations = {}
    verify = sys.argv[1] == "verify"
    checks = status(release, probe or verify, observations)
    if verify:
        print("Read-only deployment verification")
    for key, ok in checks.items():
        print(key, "ok" if ok is True else "mismatch" if ok is False else "unknown")
    optional = set()
    if not (probe or verify):
        optional = {"provider", "concurrency"}
    elif checks.get("entitlement") is True and checks["concurrency"] is None:
        optional = {"concurrency"}
    failed = any(ok is not True and not (ok is None and k in optional)
                 for k, ok in checks.items())
    if probe and release["enable"] and not failed:
        try:
            publish(release, observations)
        except Exception:
            CURRENT.unlink(missing_ok=True)
            print("publication unknown")
            return 1
        print("publication ok")
    return int(failed)


def command():
    if sys.argv[1:] != ["preflight"]:
        return main()
    diagnostics = publisher()
    diagnostics.READY.unlink(missing_ok=True)
    result = main()
    if not result and read(ACTIVE)["enable"]:
        diagnostics.authorize()
    return result


if __name__ == "__main__":
    try:
        sys.exit(command())
    except Exception:
        sys.exit("Deployment observations unavailable")
