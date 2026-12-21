"""Named experiment suites under the installed HA interpreter."""
import importlib
import os
from pathlib import Path
import subprocess
import unittest

EXPERIMENT = Path(os.environ["EXPERIMENT"])
BROKER = Path(os.environ["BROKER"])
CHECKER = Path(os.environ["CHECKER"])
CONNECTOR = Path(os.environ["CONNECTOR"])

CASES = {
    "contract": (
        "test_released_pair_and_isolated_imports",
        "test_two_satellite_standby_and_isolation",
        "test_private_envelopes_and_unknown_progress",
        "test_report_schema_rejects_private_fields",
        "test_disabled_design_and_strict_selection",
    ),
    "ha": (
        "test_popup_switch_and_feedback",
        "test_two_speakers_share_ha_and_teardown_independently",
        "test_single_owner_off_and_other_room",
        "test_rehearsal_before_verified_audio",
        "test_button_mute_alarm_and_mentat_dispatch",
        "test_expiry_loss_restart_and_next_verified_wake",
        "test_announcement_reported_as_playing",
        "test_immediate_opt_out_during_playback",
    ),
    "bridge": (
        "test_original_grant_and_observed_sender",
        "test_verified_suffix_reframing",
        "test_cold_recognizer_resumes_without_losing_audio",
        "test_final_decision_and_response_identity",
        "test_onset_during_pending_write_keeps_correction",
        "test_paced_credits_are_separate_from_playback_confirmation",
        "test_unknown_progress_and_no_replay",
        "test_teardown_keeps_phone_independent",
    ),
    "deployment": (
        "test_both_selectors_require_local_intents_disabled",
        "test_garage_requires_explicitly_hidden_cover_and_worker",
        "test_private_channel_independent_binding",
        "test_public_wire_and_phone_isolation",
        "test_permanent_control_and_generation_check",
        "test_runtime_credentials_and_closed_defaults",
        "test_preflight_rejects_mismatch_and_second_device",
        "test_two_room_preflight_binds_each_registry_entry",
        "test_phone_and_multiple_speakers_require_full_headroom",
        "test_provider_subscription_without_headers",
        "test_provider_header_headroom",
        "test_provider_rejects_unusable_subscription",
        "test_provider_metadata_privacy",
        "test_disabled_startup_and_generation_restore",
    ),
    "reports": (
        "test_ha_trial_classification_reaches_both_scorers",
        "test_recovery_and_expiry_are_per_speaker",
        "test_ha_trial_classification_is_atomic_and_once",
        "test_private_retention_and_feedback",
        "test_verified_handback_recovery_preserves_failed_evidence",
        "test_acoustic_clock_and_uncertainty",
        "test_r8_nearest_rank_misses_and_controls",
        "test_r10_first_matching_overlap_and_handback",
        "test_spoken_pairs_and_safety_failures",
        "test_read_only_rejects_stale_synthetic_and_missing",
    ),
    "combined": (
        "test_packaged_one_person_interruption",
        "test_packaged_pending_playback_and_phone",
        "test_provider_rate_refusal_restores_assist_and_preserves_phone",
        "test_running_default_allowlist_and_secrets",
        "test_persistent_ready_and_rearm",
        "test_loss_expiry_restart_and_verified_restore",
        "test_feedback_and_read_only_handoff",
    ),
}


def isolated(package, source):
    subprocess.run([package / "env/bin/python", "-B", "-P", "-c", source],
                   env={"PYTHONPATH": str(package), "PYTHONNOUSERSITE": "1"}, check=True)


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
    if (not required or not result.wasSuccessful() or result.skipped
            or len(result.passed) != result.testsRun or sorted(result.passed) != sorted(required)):
        raise RuntimeError(f"Incomplete experiment suite {result.errors} {result.failures}")
    for name in result.passed:
        print(name, "... ok")
    print(f"{result.testsRun} passed, 0 skipped", flush=True)


def run(mode):
    try:
        for name in CASES if mode == "combined" else (mode,):
            print("Installed experiment", name, flush=True)
            module = importlib.import_module("test_experiment_" + name)
            check(unittest.defaultTestLoader.loadTestsFromModule(module), CASES[name])
        if mode == "combined":
            # The real Mentat custom component is on the installed HA path.
            for name in ("test_registered_phone_uses_structured_tools", "test_playlist_speaker_and_phone"):
                check(unittest.defaultTestLoader.loadTestsFromName("test_phone_assist.PhoneAssist." + name), (name,))
        if mode == "contract":
            names = ("test_adapter_interfaces.Interfaces.test_packaged_contract_and_pins",
                     "test_adapter_r5.AssembledR5.test_assembled_verified_start_and_first_sample")
            check(unittest.defaultTestLoader.loadTestsFromNames(names),
                  tuple(n.split(".")[-1] for n in names))
    except SystemExit:
        raise RuntimeError("unexpected suite exit") from None
