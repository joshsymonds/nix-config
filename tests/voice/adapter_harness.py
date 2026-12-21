"""Synthetic replay and strict suite selection under the packaged HA interpreter."""

from collections import Counter
from importlib import import_module
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import unittest
from uuid import UUID

from aioesphomeapi.api_pb2 import VoiceAssistantRequest, VoiceAssistantAudio
from aioesphomeapi.model import APIVersion, DeviceInfo
from homeassistant.components.voice_support.client import WakeWordAccepted
from voice.house_contract import Admission, Approval, Progress, Response
from voice.house_responses import Local
from voice.house_rooms import HouseRooms, Participant
from voice_adapter.ports import Decision, Owner

ROOT = Path(__file__).resolve().parent
PACKAGE = Path(os.environ["ADAPTER"])
SITE = PACKAGE / "lib/python3.14/site-packages"
FIX = json.loads((ROOT / "fixtures/duplex_ha.json").read_text())
DEVICE = DeviceInfo(**FIX["device"])
API = APIVersion(1, 19)
REQUEST = VoiceAssistantRequest.FromString(bytes.fromhex(FIX["request_hex"]))
AUDIO = VoiceAssistantAudio.FromString(bytes.fromhex(FIX["audio_hex"]))


class Clock:
    now = 0.0

    def __call__(self):
        return self.now

    def advance(self, seconds):
        if seconds < 0:
            raise ValueError("clock reversal")
        self.now += seconds


class DelayedSink:
    """Tests explicitly release pending writes, including after a cancellation."""

    def __init__(self, effects, clock):
        self.effects = effects
        self.clock = clock
        self.pending = []
        self.cancelled = set()
        self.played = {}

    async def write(self, frame, deadline):
        self.effects["writes"] += 1
        self.pending.append((frame, deadline))

    def release(self):
        frame, deadline = self.pending.pop(0)
        key = (frame.interaction_id, frame.response_id)
        if key not in self.cancelled and self.clock() < deadline:
            self.effects["rendered"] += 1
            self.played[key] = frame.sample_offset + len(frame.pcm_s16le) // 2

    async def flush(self, cancel, deadline):
        self.effects["flushes"] += 1
        key = (cancel.interaction_id, cancel.response_id)
        self.cancelled.add(key)
        return Progress(*key, self.played.get(key))


class CountingRooms(HouseRooms):
    def __init__(self, effects, clock):
        super().__init__("offline", bytes(32), lambda: int(clock()))
        self.effects = effects

    def issue(self, start, satellite, device, area):
        self.effects["issue"] += 1
        return super().issue(start, satellite, device, area)


class Offline:
    """Inject as verifier, services, local room and simulated worker."""

    def __init__(self):
        self.clock = Clock()
        self.effects = Counter()
        self.sink = DelayedSink(self.effects, self.clock)
        self.rooms = CountingRooms(self.effects, self.clock)
        self.verdict = WakeWordAccepted(**FIX["verdict"]["wake_word_output"])
        self.decision = Decision(Local.UNCERTAIN)
        self.media = Owner.IDLE
        self.peers = []
        self.sid = "synthetic"

    async def verify(self, binding, processed, deadline):
        self.effects["verification"] += 1
        return self.verdict

    async def local(self, binding, turn, final, deadline):
        self.effects["local"] += 1
        return self.decision

    def area_busy(self, binding):
        return self.media != Owner.IDLE

    def owner(self, binding):
        return self.media

    async def restore(self, binding, deadline):
        self.effects["restore"] += 1

    async def handback(self, binding, deadline):
        self.effects["handback"] += 1

    async def connect(self, grant, callbacks, generation, deadline):
        self.effects["connect"] += 1
        identity = grant.identity
        trusted = Admission(identity, identity.room, identity.participant, Approval.HOUSEHOLD)
        self.peers = [Participant(identity.participant, self.sid, trusted.projection())]

    def participants(self):
        return self.peers

    def sender_sid(self):
        return self.sid

    async def close(self, deadline):
        self.effects["close"] += 1
        self.peers.clear()

    async def join(self, rooms, grant, callbacks, generation, deadline):
        self.effects["join"] += 1
        self.membership = rooms.admit(grant.identity.room, grant.token, self.peers)
        self.room = grant.identity.room
        self.callbacks = callbacks
        self.generation = generation

    async def mic(self, frame, deadline):
        self.membership.check(self.room, self.peers, self.sid)
        self.effects["mic_samples"] += len(frame.pcm_s16le) // 2

    async def decide(self, final, decision, deadline):
        self.effects["decisions"] += 1
        if decision.status is Local.UNHANDLED:
            self.effects["dispatch"] += 1
            return Response(final.interaction_id, UUID(int=self.effects["dispatch"]))
        return None

    async def send(self, event, deadline):
        self.effects[type(event).__name__] += 1


CASES = {
    "interfaces": (
        "test_packaged_contract_and_pins",
        "test_disabled_factory_has_no_side_effects",
        "test_response_identity_and_unknown_progress",
        "test_runner_rejects_empty_skipped_and_missing_cases",
    ),
    "admission": (
        "test_pinned_single_owner_and_off_route",
        "test_verdict_matrix_zero_room_and_provider_audio",
        "test_boundary_suffix_exactly_once",
        "test_physical_start_excludes_alarm_and_followup",
        "test_mute_disconnect_and_rebind_fence_verification",
    ),
    "transport": (
        "test_pinned_device_duplex_and_echo",
        "test_response_flush_before_and_during_playback",
        "test_lost_stop_ack_and_unknown_progress",
        "test_mute_disconnect_overflow_and_stale_reconnect",
        "test_alarm_and_announcement_keep_media_ownership",
    ),
    "routing": (
        "test_timer_and_room_music_use_real_local_handoff",
        "test_media_clarification_uses_origin_and_explicit_target",
        "test_media_requires_room_when_origin_is_unknown",
        "test_light_followup_uses_one_successful_target",
        "test_light_followup_rechecks_exposure_and_identity",
        "test_light_replaced_during_first_service_call",
        "test_light_followup_explicit_target_and_expiry",
        "test_light_followup_drops_target_after_intervening_request",
        "test_light_followup_timeout_after_effect_does_not_replay",
        "test_light_followup_never_guesses_a_group",
        "test_explicit_miss_delegates_once",
        "test_timeout_after_effect_never_replays",
        "test_correction_and_single_followup_deadline",
        "test_dismissal_and_area_media_close_capture",
        "test_button_alarm_and_owned_restore",
    ),
    "session": (
        "test_verified_grant_precedes_first_mic",
        "test_foreign_member_and_stale_response_close",
        "test_correction_cancels_one_response_and_keeps_input",
        "test_uncertain_decision_and_teardown_are_once_only",
        "test_independent_session_and_default_off",
    ),
    "r5": (
        "test_assembled_verified_start_and_first_sample",
        "test_assembled_small_packets_during_join",
        "test_assembled_join_discard",
        "test_assembled_rejections_leave_room_closed",
        "test_assembled_duplex_stop_and_recovery",
        "test_assembled_off_and_other_satellite",
    ),
    "r6": (
        "test_assembled_timer_music_and_explicit_miss",
        "test_assembled_rainforest_destination",
        "test_assembled_uncertain_effect_returns_to_assist",
        "test_assembled_correction_during_pending_write",
        "test_assembled_pending_write_failure_closes",
        "test_assembled_correction_and_window_limits",
        "test_assembled_alarm_button_and_restore",
    ),
    "isolation": (
        "test_probe_entrypoint_monitors_positive_control",
        "test_normal_assist_never_calls_probe",
        "test_experimental_adapter_never_calls_probe",
        "test_abort_and_handback_keep_probe_dormant",
        "test_operator_stop_and_recovery_documented",
    ),
}

MODES = {
    "interfaces": ("interfaces",),
    "admission": ("admission",),
    "transport": ("transport",),
    "routing": ("routing",),
    "session": ("session",),
    "R5": ("admission", "transport", "session", "r5", "home_assistant", "verifier"),
    "R6": ("routing", "r6", "media"),
    "R9": ("isolation",),
}


class Results(unittest.TestResult):
    def __init__(self):
        super().__init__()
        self.passed = []

    def addSuccess(self, test):
        super().addSuccess(test)
        self.passed.append(test.id().split(".")[-1])


def check(suite, required):
    result = Results()
    suite.run(result)
    if (not required or not result.testsRun or not result.wasSuccessful()
            or result.skipped or result.testsRun != len(result.passed)
            or not set(required).issubset(result.passed)):
        raise RuntimeError("Incomplete adapter suite")
    for name in result.passed:
        print(name, "... ok")
    print(f"{result.testsRun} passed, 0 skipped", flush=True)


def run(mode):
    try:
        run_suites(mode)
    except SystemExit:
        raise RuntimeError("Unexpected exit before completion") from None


def run_suites(mode):
    suites = MODES[mode]
    if not suites:
        raise RuntimeError("No suites selected")
    for name in suites:
        if name == "verifier":
            subprocess.run([ROOT / "duplex-verifier-check"], check=True)
        elif name in ("home_assistant", "media"):
            path = ROOT / f"{name}.py"
            if not path.stat().st_size:
                raise RuntimeError("Empty regression")
            runpy.run_path(str(path), run_name="__main__")
            print(path.name, "passed")
        else:
            module = import_module(f"test_adapter_{name}")
            check(unittest.TestLoader().loadTestsFromModule(module), CASES[name])
        if mode != "R9" and any(n.split(".")[0] == "voice_probe" for n in sys.modules):
            raise RuntimeError("Unexpected probe import")
