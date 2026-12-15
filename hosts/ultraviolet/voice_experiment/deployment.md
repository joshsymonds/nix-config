# Ultraviolet release and handback

Install the reviewed, clean **disabled** generation first on Ultraviolet.
Keep the independent Mentat pin and the ordinary phone and English Assist
voice settings. Do not activate the experiment against interface stubs.
The five outputs must be from the same release, including the real HA
owner, broker entry point and result reader. Run the installed deployment
and combined checks before any attended test. A synthetic pass says nothing
about the speaker, account capacity or acoustic results.

On Ultraviolet only, from a root shell, keep the current disabled system
alive across garbage collection. Check that the profile points at the
running generation first. Never overwrite an existing backup.

```bash
set -eu
good=/nix/var/nix/gcroots/living-room-known-good
system=/nix/var/nix/profiles/system
test "$(readlink -f "$system")" = "$(readlink -f /run/current-system)"
test -r "$system/etc/living-room-voice/release.json"
ln -sT "$(readlink -f "$system")" "$good"
```

Privately retain the generation number, release commit, both selected
pipeline IDs and names, local intent flags, provider options and voice
overrides, and an encrypted HA backup. Never put registry exports, tokens
or a device binding in the repository. Use the existing authenticated HA
admin session and registry to identify the single ESPHome entry at
172.31.0.83, its device ID, area ID and assist_satellite entity. Install
/etc/living-room-voice/devices.json as a root-controlled JSON list of one
object with exactly the string keys device, area and satellite. Give the
daemon and broker read access (root:voice-channel 0440 when staged).
Use the existing operator HA token in /etc/living-room-voice/token,
root-only 0400. Neither service needs that token. Remove the token after
inspection. Do not copy the HA store or phone environment into the broker.

Run `voice-deployment status` and `voice-deployment preflight` locally as
root. Status reads the running system and authenticated HA APIs. Preflight
also fetches only ElevenLabs voice metadata using the existing phone speech
credential. No wake, playback or synthesis. Check the displayed commits
against the reviewed release. Compare the actual firewall rules with the
disabled snapshot and confirm only tailscale0 admits media. Check signaling
on 127.0.0.1:7880 and the tailnet HTTPS front on 7443 without Funnel.
Confirm both device selectors resolve to English, local handling first,
and effective Mike Mills sEvGe9OwdHzYMnAxOHZM, including any per-pipeline
override. A generation switch does not restore mutable HA settings.
Restore an unexpected override from the private backup before proceeding.
Never change the global preferred pipeline. An unknown is not evidence of
capacity. If concurrent sessions are unobservable, confirm the account
limit separately before a phone overlap trial.

Only after a clean baseline, stage services.living-room-voice.enable in a
separate Ultraviolet generation for an attended window. The UI must still
start off. Confirm live HA 2026.12.0 ownership, API 1.19, verified Hey Google,
unmuted idle, no audio capture, rehearsed handback, both sockets and
owner-only report storage. Re-run both commands. Stop on an unknown required
check, stale revision or dependency failure. Do not work around an unavailable
control. Check speech and phone overlap only in person after authorization.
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
good=/nix/var/nix/gcroots/living-room-known-good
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
