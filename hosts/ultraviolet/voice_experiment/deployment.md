# Ultraviolet release and handback

Live checks and activation belong only to authorized release steps.
Coordinate an exclusive Ultraviolet deployment window through the switch.
Immediately before each switch (including rollback), fetch origin/main,
confirm its latest tip is reviewed and compare the target revision and
closure with that tip and the actual running generation. Recheck the
system profile, /run/current-system and release revision against the
recorded generation. Stop if another deployment intervened, review is
pending, or a change would silently undo other updates. Reconcile and
repeat review and checks before switching.

Ultraviolet installs the control by default with the HA switch off.
Before first installation retain a clean **disabled** rollback generation.
For a new rollback build, set `services.living-room-voice.enable = false;`
in the host configuration and verify it before restoring the enabled configuration.
Keep the independent Mentat pin and the ordinary phone and English Assist
voice settings. Do not activate the experiment against interface stubs.
The five outputs must be from the same release, including the real HA
owner, broker entry point and result reader. Run the installed deployment
and combined checks before any attended test. A synthetic pass says nothing
about the speaker, account capacity or acoustic results.

On Ultraviolet only, from a root shell, keep the current disabled system
alive across garbage collection. Check that the profile points at the
running generation first. Never overwrite an existing backup.
If the root exists, skip creation and verify its recorded disabled
generation, pins and restore executable. Stop if incompatible. Preserve
the existing encrypted backup and record fresh snapshots separately.

```bash
set -eu
good=/nix/var/nix/gcroots/living-room-known-good-model-led
system=/nix/var/nix/profiles/system
test "$(readlink -f "$system")" = "$(readlink -f /run/current-system)"
test -r "$system/etc/living-room-voice/release.json"
ln -sT "$(readlink -f "$system")" "$good"
```

Privately retain the generation number, release commit, both selected
pipeline IDs and names, local intent flags, provider options and voice
overrides, and an encrypted HA backup. Never put registry exports, tokens
or a device binding in the repository. Use the existing authenticated HA
admin session and registry to identify each opted-in ESPHome entry,
its device ID, area ID and assist_satellite entity. The current inventory
contains only the living room at 172.31.0.83. Install
`/persist/etc/living-room-voice/devices.json` as a root-controlled JSON list
with one object per speaker and exactly the string keys device, area and
satellite. Each satellite and device must be unique. List order is irrelevant.
Impermanence mounts this file at `/etc/living-room-voice/devices.json`.
Preserve the existing binding during migration. The host sets root:voice-channel
0440 at activation. Never put a token in the persisted directory.

For a new room, reserve its address in `lib/voice-satellites.json`.
Use a stable lowercase key with digits or hyphens between words. Leave
out `interruptibleArea` until enrollment. For enrollment set it to the
exact HA area name and add the matching private binding in the same
maintenance window. Each opted-in speaker needs a distinct address and
area name. Check both English selectors for each entry. A missing or
unexpected binding blocks publication for the whole generation. Inspect
`speaker_1_`, `speaker_2_` and subsequent checks in public inventory order.

The root oneshot `living-room-voice-preflight.service` uses systemd
LoadCredential to read the existing hass-cli token. It runs at boot and
configuration switch. It waits for local readiness and publishes only
after all required checks pass. Inspect the unit journal for the current
commit and `publication ok`. To refresh verification after a repair or for
a fresh result reading, run `sudo systemctl start living-room-voice-preflight`
with all switches off and satellites idle. For manual verification use
`sudo systemd-run --pipe --wait --collect -p LoadCredential=ha-token:/home/joshsymonds/.config/home-assistant/token /run/current-system/sw/bin/voice-deployment verify`.
Older disabled generations read a temporary root-only 0400 token at
`/etc/living-room-voice/token`. Remove that file immediately after use.
Never pass the token to the broker, daemon or HA component.

On the disabled baseline run `voice-deployment status` and then
`voice-deployment verify` locally as root. Status reads running services
and authenticated HA APIs without provider traffic. Verify is read-only.
Verify and preflight use the same phone speech credential for bounded
HTTPS GETs to api.elevenlabs.io without redirects. Never log keys, account
responses or billing details. No wake, playback or synthesis. Check the displayed commits
against the reviewed release. Compare the actual firewall rules with the
disabled snapshot and confirm only tailscale0 admits media. Check signaling
on 127.0.0.1:7880 and the tailnet HTTPS front on 7443 without Funnel.
Confirm both device selectors use English Mentat pipelines with
`prefer_local_intents: false` and effective Mike Mills sEvGe9OwdHzYMnAxOHZM,
including any per-pipeline override. The patched Assist processor also
bypasses sentence triggers for the registered Mentat platform.
A generation switch does not restore mutable HA settings.
Restore an unexpected override from the private backup before proceeding.
Never change the global preferred pipeline.

Require a matching [voice lookup](https://elevenlabs.io/docs/api-reference/voices/get)
and check `current-concurrent-requests` and `maximum-concurrent-requests`.
Both must be nonnegative decimal counts. The displayed `speech slots required`
is one per opted-in speaker plus one for the phone. Require two spare
requests today and three when a second speaker joins.
Partial, malformed, contradictory or insufficient counts stop release
without fallback. Only if both are absent, require a fresh authenticated
[GET /v1/user/subscription](https://elevenlabs.io/docs/api-reference/user/subscription/get)
returning HTTP 200, tier `creator` and status `active`. The provider's
[concurrency table](https://elevenlabs.io/docs/overview/models#concurrency-and-priority)
gives a conservative Creator budget of five standard API requests for
`eleven_v4_turbo` synthesis and fifteen realtime STT streams for
`scribe_v3_live`. Require the displayed number of slots for both TTS
and STT without applying the higher Flash allowance. Stop on any
contrary or ambiguous account limit or HTTP 429 from either endpoint. Reject other tiers, inactive,
malformed or unavailable evidence. Any reported counts must still pass.
With no counts, `entitlement ok` allows `concurrency unknown` only.
Current usage remains unknown and free slots are never guaranteed.
Require zero exit and all other checks to pass before staging.

After a clean baseline, switch to the reviewed Ultraviolet configuration.
Wait for local verification before standby. Confirm live HA 2026.12.0 ownership, API 1.19, verified Hey Google,
unmuted idle, no audio capture, rehearsed handback, both sockets and
owner-only report storage. Require a successful automatic preflight
with verified handback and publication before trying the control. On failure keep the UI off and
restore the protected disabled generation. Stop on an unknown required
check, stale revision or dependency failure. Do not work around an unavailable
control. Check speech and phone overlap only in person after authorization.
Admit only one interaction per speaker at a time. Expect ready between wakes.
On rate or concurrency refusal require automatic household teardown,
no retry or replay, released capture and ordinary verified Assist handback.
Stop the trial, leave the phone alone and keep the control off. Claim
measured success only after genuine opted-in simultaneous phone use
confirms the independent session survives. Synthetic checks cannot prove it.
No extra service may subscribe to the device.

LiveKit startup creates a fresh household pair and keeps the original phone
map on missing or invalid speech credentials. Rotate through the existing
agenix secrets during a maintenance window with the control off. Restart
LiveKit and the broker together, then verify again. Never start voice-keys
alone. Do not print the key map or inspect credentials in logs.

For immediate stop, turn the HA switch off and verify ordinary local
Assist handback. On failure mute physically. From the Ultraviolet root
shell restore the recorded generation (the broker stops first). The
following assumes a staged generation and the checked backup above.

```bash
set -eu
good=/nix/var/nix/gcroots/living-room-known-good-model-led
system=/nix/var/nix/profiles/system
systemctl stop voice-broker.service
test -x "$good/bin/switch-to-configuration"
nix-env --profile "$system" --set "$(readlink -f "$good")"
"$system/bin/switch-to-configuration" switch
voice-deployment status
```

Verify the original phone key file, no private listeners or active broker,
both selectors and the independent voice pin again. Check the next fresh
verified request locally with the operator present. Keep the backup until
verified. If HA settings drifted, restore just the recorded settings via
the authenticated UI and repeat the checks. Leave the experiment off.

Only enabled root preflight publishes a five-minute private deployment
observation. Every preflight first removes the previous observation, even
on disabled startup or failed checks. Status never refreshes or removes it.
During integrated R7 verify the composed checker and HA packages contain
the real diagnostics implementation. Check the authenticated switch reports
api_version from the live ESPHome connection, capturing and recovery_verified.
Missing attributes or an unavailable publisher block publication. Verify
the real diagnostics.running reader accepts the published generation and
rejects it after a failed preflight. Keep the switch off until these pass.
