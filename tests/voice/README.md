# Living room voice checks

The device detects a candidate. Voice Support checks Kaldi's verdict first.
Only an accepted Hey Google with a competitor margin above 0.01 needs
Parakeet as well. Its score must be at most 0.70 on the 1,500 ms before
detection plus 100 ms after it. The CTC score uses the original detection
time even if Kaldi retries. The command still starts at Kaldi's boundary.

Home Assistant requires an explicit `hey_google_verified: true` from the
patched container before calling STT for Hey Google. With an old container
or a missing verdict it stays silent. The firmware waits for STT start
before showing the listening animation. It also clears the wake phrase
after acceptance so a follow-up stays a follow-up.

## Multi-satellite coverage

The R7 run includes these offline checks for Phase 1.

- Two simulated Voice PEs share an HA registry. Each gets its own switch,
  area, conversation and subscription. Disconnecting one leaves the other ready.
- Two broker clients can wait and start at the same generation. A duplicate
  owner, stale generation, missing selector or change of device is rejected.
- The installed daemon connector dispatches two household turns concurrently.
  Ending one cancels only its own turn. The personal handler and issuer
  also process simulated phone and desktop requests in memory with a
  dummy signer. The desktop gets a fresh session without the phone's
  driving context. Ending that session leaves the phone active.
- Preflight matches reversed private bindings to two public entries and
  rejects an incorrect area, firmware, selector, wake word or handback.
  Two speakers plus the phone require three slots. The provider fixtures
  distinguish plan entitlement from free capacity.
- Each room starts at sequence one. A failed handback and a missed mute
  stay with the affected speaker through expiry while the other can resume.
- The installed Voice Support arbiter receives synthetic audio and controlled
  decoder verdicts. The clearer detection arrives second, wins, and the other
  speaker can answer a later wake. The arbiter groups same-word detections
  within one second. Two people waking separate rooms inside that window
  may therefore get only one response.

These are separate tests. The combined playback and recovery exercise still
uses one speaker. Real speech accuracy, simultaneous provider use and one
physical action per shared wake need a separate room trial.

## Room-aware media commands

Run `bash tests/voice/duplex-adapter-check R6` for local routing. It uses
the pinned Home Assistant sentence matcher, registry and script engine.
Service calls end at synthetic handlers. R7 includes these cases.

| Request | Origin | Expected result |
| --- | --- | --- |
| Turn off the TV | Living Room | Call the TV script once |
| Turn off the TV | Kitchen or unknown | Ask for the room locally, without an action or Mentat dispatch |
| Turn off the living room TV | Kitchen, after clarification | Call the TV script once, even if the final transcript repeats |
| Turn down the music | Living Room | Keep existing group-first selection |
| Turn down the living room music | Kitchen | Target only a playing living-room player |
| Turn off the kitchen TV | Any | No match in the living-room automation |

Repeat the whole command with the room name after clarification. The
automation does not hold a pending action for a bare room name. The
rainforest playlist defaults to Whole House. Requests for Olive’s jungle
sounds or rainforest mix in, on, from or through the living room target
only the living-room Music Assistant player, regardless of origin.

## Single-light follow-ups

The adapter can resolve “turn it off” or “actually, set it to 30 percent”
after one successful local light command. This works in English within
the existing interaction and follow-up window. The next request consumes
the reference, even when it changes the subject. An explicit name goes
through the normal sentence and intent handlers.

R6 checks for one service call with the original context. It also checks
that multiple lights, a conflicting alias, a moved or replaced lamp,
lost exposure and an unavailable lamp cause a clarification. A timeout
after the service call closes the interaction without a retry.

## Offline memory baseline

Run `bash tests/voice/memory-check` to replay synthetic proposals through
the packaged Mentat policy and a disposable Git-backed memory store.
The test uses no live conversations, model calls or household data. It
checks the format and authority of memory operations independently of
how well a model can extract facts.

R7 runs the strict checks. Run `bash tests/voice/memory-check --strict`
to check the packaged store on its own. A correction or forget reserves
the affected identity across both tiers for explicit edits. Forgetting
one exact fact clears its summary. The write-up checks current restrictions
at proposal time and again inside the store lock. Names, aliases and
literal copies are checked. A paraphrase under an unrelated identity
can escape these checks. Git history and the protection log retain data.

For a future Gnomon comparison, start with synthetic proposals only.
Keep the observed revision with each proposal and discard it if the
source changed. Recheck forgotten facts on Ultraviolet before any
write. A shared speaker identifies a room and cannot establish who
made a statement. Keep personal facts out of household write-ups.

## R7 packaged one-person acceptance

Run `bash tests/voice/duplex-check R7` from the repository root. It builds
Ultraviolet's composed HA unit and component set, the pinned adapter,
broker, daemon and voice environment, and the deployment and results tools.
It evaluates the actual host with the control installed and compares
it to a forced-off rollback configuration. The synthetic run uses
temporary Unix sockets, recorded ESPHome messages, an injected clock and
external service doubles. Ignore all simulated prompts. Do not follow
the separate firmware or legacy room trial steps below for R7.

The command runs the named experiment suites, installed interfaces, R5
including the isolated verifier, R6, adapter R9 isolation and offline R9
replay. It shares immutable outputs and the identical HA verification
regression. Missing cases, skips and empty suites fail acceptance.
Negative preflight cases deliberately show unknowns and mismatches.

For actual release follow the [Ultraviolet runbook](../../hosts/ultraviolet/voice_experiment/README.md).
The read-only `voice-deployment verify` on the running host, the separate
root publication step and later R8 and experimental-R10 results each
require their own evidence. R7 never performs a release.

## Offline checks

Run from the repository root on ultraviolet. Load the new image from
Vermissian with `nix run .#voice-support-image -- load ultraviolet` first.
The following runs an isolated copy with no network, no HA connection and
read-only access to the local model and debug clips. Omit both mounts to
run just the synthetic checks. The verifier tests inject timeout and error
responses deliberately.

```sh
image=$(nix eval --raw .#voice-support-image.imageRef)
sudo podman run --rm --pull=never --network=none -i \
  --entrypoint /usr/src/.venv/bin/python3 \
  -v /var/lib/voice-support/models:/models:ro \
  -v /var/lib/voice-support/wake_debug/recordings:/clips:ro \
  "$image" -B - < tests/voice/verifier.py
```

Test the patched Assist pipeline with a mock STT provider, then check media
sentences and routing with simulated players. Use the Python
interpreter and import path from the Nix wrapper.

```sh
ha=$(nix build --no-link --print-out-paths .#nixosConfigurations.ultraviolet.config.services.home-assistant.package)
wrapper="$ha/bin/.hass-wrapped"
{ head -3 "$wrapper"; cat tests/voice/home_assistant.py; } | "$(head -1 "$wrapper" | cut -c3-)" -
{ head -3 "$wrapper"; cat tests/voice/media.py; } | "$(head -1 "$wrapper" | cut -c3-)" -
```

## Room trial

Switch ultraviolet with the matching image loaded, then install the firmware
from Vermissian with `nix run .#voice-pe-firmware -- install 172.31.0.83`
when the unit is online. Verify the button, a spoken command, and a follow-up
in a quiet room. Try normal commands from the couch with TV sound. Check
that a rejected detection produces no listening animation or reply. Count
missed requests separately from unwanted STT calls and replies. A recording
of the actual wake phrase played by the TV can pass both checks.

If false accepts recur, unplug or mute the satellite and review the local
verdict and CTC score. Rolling back the HA patch removes the requirement
for a verified result. For a rollback, keep the satellite muted until HA,
the image and the firmware are on compatible versions.

## Provisioning the offline adapter

On a connected x86_64-linux machine with access to the full deployment
flake, use the same checkout and lock as the runner. Prepare the three
source trees and the installed package before disconnecting.

```bash
set -euo pipefail
for name in nixpkgs nixpkgs-home-assistant mentat; do
    ref=$(jq -er --arg name "$name" '
        .nodes[.nodes[.root].inputs[$name]].locked
        | "github:\(.owner)/\(.repo)/\(.rev)?narHash=\(.narHash | @uri)"' flake.lock)
    nix flake prefetch "$ref"
done
nix build --no-update-lock-file --no-link .#voice-adapter
```

Keep these store paths live through the run. For a separate runner use
`nix copy --to ...` with the three printed source paths and the adapter
output (get its path with `nix path-info .#voice-adapter`). Include build
dependencies if the adapter will be rebuilt there. Repeat after pin changes.

Run `bash tests/voice/duplex-adapter-check interfaces` or any other adapter
selector with Bash, jq and Nix installed. The `locked-adapter` wrapper
looks up each immutable source by its recursive SHA-256 from flake.lock
and checks the registered store hash. It passes those paths to
`locked-adapter.nix`, which reads the Mentat revision from the lock and
selects just the package from ultraviolet's HA module. No private flake
resolution, substitutes or remote builders are needed. Reprovision a
missing path from the matching lock.

Run `bash tests/voice/duplex-offline-check` on the fully provisioned machine
with the regular flake inputs cached and Linux user/network namespaces
enabled. It compares both derivations against the regular flake, then
runs the installed interfaces and rejection checks in a public-only tree
without network access. The deployment flake and full ultraviolet host
evaluation remain authoritative and still require their private inputs.

## Duplex adapter isolation and optional engineering rehearsal

The experimental adapter release requires both offline R9 stages to pass
with zero skips. Run them in order from the checkout root.

```bash
bash tests/voice/duplex-check R9 && bash tests/voice/duplex-adapter-check R9
```

The attended feasibility procedure below is optional engineering work
requiring separate authorization. The adapter release neither requires
nor authorizes a physical trial, service change, deployment or R10 capture.
Offline checks leave live recovery unverified. All preflight, pause,
recovery and evidence requirements below still apply to an attended window.

**Do not follow Room trial above for this check.** No flash, activation,
deployment, second ESPHome client, permanent pipeline change or endpoint.
Only the existing living-room Voice PE (172.31.0.83) and foreground HA on
ultraviolet (172.31.0.200) participate. No corrected answer is generated.
Hardware overlap and audible stop are unknown until measured.

### Release and stop authority

The Director must pause and confirm **both** `mentat-353f343/house-live-worker`
and `nix-config-2c8df73/voice-pe-duplex-adapter` before the attended step.
Refuse the window without both confirmations. Neither checker manages pauses.
Brief everyone first. **Press Enter in the foreground HA terminal to stop,
physically mute and hold on any doubt.** Assign a second person to the
switch throughout. Obtain consent, exclude bystanders, check other alarms,
calls, players, timers and Assist are idle. Never cancel an alarm or timer,
override mute, change a volume or send a global stop. Reserve a maintenance
window for stopping and restarting HA. Keep mute on during startup/shutdown.

On **vermissian**, as the account running the release check, use a clean
checkout of the exact published main revision. For *every* attempt, even
after failure, run this first. It invalidates the previous selection and
creates independent release expectations, including twelve ordered random
case IDs. Never reuse a selection, even on the same SHA. Supply the full
released SHA and independently inventoried digest from
[report.identify](../../hosts/ultraviolet/voice_probe/report.py) (SHA-256 of
Python `json.dumps([entry_id, device_id, formatted_mac]).encode()` in HA
registry order, lowercase colon MAC). Keep raw IDs private. Confirm HA
2026.12.0, ESPHome 2026.11.2, API 1.19, joshsymonds.voice-pe 26.11.0-2
and the verifier image below against inventory. See the
[private report contract](../../hosts/ultraviolet/voice_probe/report.md).
Here the coordinator retains Expected in a private file across machines.

```sh
set -eu
test -z "$(git status --porcelain)"
PYTHONPATH=hosts/ultraviolet python3 -B -m voice_probe prepare
ssh ultraviolet 'umask 077; mkdir "$HOME/duplex-window"'
scp ~/.voice-pe-rehearsal/current ultraviolet:duplex-window/current
```

### Ultraviolet setup and foreground command

Follow **Prepare the isolated verifier** in
[HA setup and emergency recovery](../../hosts/ultraviolet/voice_probe/ha-recovery.md)
exactly, including the root socket, tmpfs, read-only model cache and
networkless pinned image. Keep its terminal open. Do **not** use that
guide's example trial.py wrapper. Use the commands below instead. Confirm
the installed service configuration, known compatible restart path and
a working second terminal with sudo before stopping HA.

Follow [acoustic calibration](../../hosts/ultraviolet/voice_probe/acoustics.md)
including common transients, bounded transport delay and drift, echo alignment
and background RMS. Use a local volatile two-channel reference instrument
with calibrated monotonic timestamps on ultraviolet. Put one mic by the unit
and the other by the talker. Keep only the current trial in RAM. Clear after
each assessment and on every exit. If calibration, local headphones or the
independent timeline are unavailable, hold. Select a dedicated wired ALSA
headphone output already accessible to hass and test it privately. Set
`HEADPHONES` to its numeric plughw device, e.g. `plughw:2,0`. Set `APLAY`
to the absolute installed alsa-utils aplay path. Set `REPLY` to an auditioned
local regular WAV outside Git, 3–6 seconds of continuous speech with a
distinct ending, canonical 44-byte header, mono signed little-endian PCM16
at 16 kHz. Do not include a wake phrase. Use this same file for all cases.

From the matching clean released checkout in a dedicated bash shell on
ultraviolet, prepare the controller and answer pipe.

```bash
set -euo pipefail
: "${HEADPHONES:?}" "${APLAY:?}" "${REPLY:?}"
test -z "$(git status --porcelain)"
d=/run/voice-probe
test "$(hostname -s)" = ultraviolet
sudo test -S "$d/verify"
test -f "$REPLY"
sudo -u hass test -x "$APLAY"
read -r sha digest run cases < ~/duplex-window/current
test "$sha" = "$(git rev-parse HEAD)"
git archive "$sha" hosts/ultraviolet/voice_probe |
  sudo tar -x -C "$d" --strip-components=2
printf '%s\n' "$sha" | sudo tee "$d/revision" >/dev/null
sudo install -g hass -m 0640 ~/duplex-window/current "$d/current"
sudo install -g hass -m 0640 "$REPLY" "$d/reply.wav"
sudo mkfifo -m 0640 "$d/answers"
sudo chgrp hass "$d/answers"
ha=$(nix build --no-link --print-out-paths .#nixosConfigurations.ultraviolet.config.services.home-assistant.package)
wrapper=$ha/bin/.hass-wrapped
systemctl show home-assistant -p ExecStart --value | grep -F "$ha/bin/hass"
p=$(nix eval --raw .#nixosConfigurations.ultraviolet.config.systemd.services.home-assistant.environment.PYTHONPATH)
service_path=$(nix eval --raw .#nixosConfigurations.ultraviolet.config.systemd.services.home-assistant.environment.PATH)
{ head -3 "$wrapper"; echo 'from voice_probe.__main__ import live'; echo 'sys.exit(live())'; } |
  sudo tee "$d/foreground.py" >/dev/null
```

In a second attended terminal on ultraviolet start
`sudo sh -c 'test -t 0 && exec cat > /run/voice-probe/answers'`.
It waits for the controller. Type answers there only as prompted (five minutes per answer). Never
pipe a script. In the first shell run the following foreground command.
Check service stop succeeded. On terminal loss use emergency recovery below.

```bash
sudo systemctl stop home-assistant
trap 'sudo systemctl start home-assistant' EXIT
sudo -u hass env HOME=/var/lib/hass PATH="$service_path" PYTHONPATH="$d:$p" \
  HEADPHONES="$HEADPHONES" APLAY="$APLAY" \
  "$(head -1 "$wrapper" | cut -c3-)" -B "$d/foreground.py" --config /var/lib/hass
exit
```

Type `living-room` once in HA. Wait for Enter-to-stop. Confirm revision,
run ID, both Director pauses individually by full Change name and readiness
in the answers terminal. Use space-separated integers for numeric prompts.
Type `abort` at any prompt to fail. During capture always use HA Enter.
If the hook fails to bind or a prompt is missing, abort and keep mute on.

### Procedure and scoring

1. Record normal couch distance in mm, signed azimuth in degrees and ordinary
   TV volume percent (1–100). Keep placement and reply level fixed. Alternate
   playback-only then correction three times in quiet, then three times with
   the same ordinary TV dialogue segment at that normal volume. Replay the
   same segment from the same point for each TV case. No music substitution.
   The participant remains silent after the wake on controls. On corrections
   speak **“Actually, I meant next weekend”** over the reply, starting about
   0.5 s after hearing it on the first pair in each setting and around 1.2 s
   on later pairs. No second wake for correction.
2. Enter calibrated first-packet delivery lag in ns (last sample to receipt),
   reply echo offset from first satellite sample in frames and background
   RMS in PCM counts. Arm the reference, check idle, unmute with consent and
   type `arm`. Wait for **Probe armed** before saying only Hey Google.
   HA checks sole ownership, firmware, active wake and isolated verifier
   before arming. No accepted wake means no trial. Watch for overlap and
   silence through the original ending plus half a second. The detector
   revokes only this response. A control must play to natural end.
3. At **Handback check**, wait for idle, say only a fresh Hey Google within
   30 s. Require local verification, silence, idle and closed capture before
   entering `clear`. Mute between trials. Enter measured incident counts
   in prompt order. Any failed check ends the matrix. Never retry a case.
4. Independently align both reference channels with the printed monotonic
   mic origin. Verify calibrated lag and reply offset within ±32 frames.
   Enter absolute ns for first audible reply, independent correction onset
   (zero on controls), last audible reply including tail, worst per-mark
   uncertainty in ns, then a conservative positive lower bound on contiguous
   matched reply frames at 16 kHz. Use the beginning of the 20 ms mic window
   containing the independently heard onset and include quantization in
   uncertainty. Never copy detector or acknowledgment times. Match the
   waveform to establish rendered frames, discount uncertainty and leave
   room below the full reference length. HA's upper bound covers the whole
   transmitted 48 kHz FLAC converted back to reference frames. Recovery
   time marks confirmed closure, separate from stop request and audible end.
   Check for resumption. Reject ambiguous timing, natural pauses, masking,
   echo triggers, late stops or mismatched onset. Require worst-case audible
   stop within 1.5 s. The listener, unaware of the phrase, hears the actual
   overlapping satellite samples first and then the whole clip in headphones.
   Compare opening sounds and first words privately. Only confirm if heard
   during overlap. Discard listening answers and wipe reference RAM.
5. After twelve passes unmute for the final `arm`, wait for **Probe armed**
   and repeat the separate verification and handback wakes. No intent runs.
   Mute for shutdown. After the controller finishes press Ctrl-C in HA,
   let the dedicated shell exit, check `systemctl is-active home-assistant`
   and confirm ordinary ownership and original mute state. End the answer
   terminal and stop the verifier with Ctrl-C. Remove only this session's
   tmpfs files including reply, FIFO and extracted package, then the empty
   directory. Never retain microphone samples.

**Emergency recovery.** Enter disables the lease even during a blocked
controller. Physically mute immediately on failure, timeout, disconnect,
unwanted action, timer activity, restart or uncertainty. Confirm playback
and capture ended. If HA hangs, verify the foreground PID and terminate
only that process. Verify it exited before starting the original service
with `sudo systemctl start home-assistant` if necessary. Follow the linked
recovery guide. Failed handback or lost verification means hold mute until
a fresh attended local verification succeeds. Never infer recovery from a
service status, LED or transport acknowledgment. Keep both endpoints held.

### Private transfer and canonical checks

Keep even unsuccessful redacted reports privately on ultraviolet under
`/var/lib/hass/.voice-pe-rehearsal/<run UUID>.json`. Transfer only after
confirmed recovery and service restoration. On ultraviolet stage this run
in the private window directory, then from vermissian receive it by exclusive
creation as the release checker account. Never replace `current` from a
report or copy a previous pass. A crash or missing file fails closed.

```sh
# ultraviolet
set -eu
read -r sha digest run cases < ~/duplex-window/current
sudo install -m 0600 -o "$(id -un)" "/var/lib/hass/.voice-pe-rehearsal/$run.json" ~/duplex-window/
# vermissian, from the released checkout
set -euC
umask 077
read -r sha digest run cases < ~/.voice-pe-rehearsal/current
ssh ultraviolet "cat duplex-window/$run.json" > ~/.voice-pe-rehearsal/"$run.json"
bash tests/voice/duplex-check R10
```

Remove the private staging copies on ultraviolet before a new window.
`bash tests/voice/duplex-check R9` runs offline pinned HA and synthetic
regressions only. R10 only reads the current private selection and report
against checkout HEAD. Neither runs the collector or contacts a device.
The Director checks the **existing affirmative R10 evidence run for this
revision and attempt**, records its proof run ID for **each** endpoint,
then lifts only the Director's own pauses. Preserve owner pauses. Verifying
or shipped phase alone, missing or stale proof, unavailable unit, failure
or any uncertain result keeps both held.

### Spotify playlists

Say “Play Josh's Air Disco playlist through the living room” or “Play
Justin's workout playlist on Whole House”. On an enrolled phone, “my”
uses the device owner. On a shared speaker, repeat the full request with a
name when prompted. A request without an owner needs one unique title.
The default destination is Whole House. A named living room always uses
the Music Assistant player there.

The phone and the Assist trigger use the same lookup in the installed
Mentat component. It checks visible Spotify library mappings and matches
the entire normalized title. Each connected Spotify source needs its
default “Spotify [First Last]” name or a label starting with the person's
first name. Keep those names distinct. A playlist must have synced first.
The R7 phone and satellite fixtures replace the playback service with a
recorder and use a simulated library.
