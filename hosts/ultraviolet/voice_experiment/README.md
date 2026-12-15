# Living Room Interruptible Voice

## Attended release on Ultraviolet only

The normal nix-config lock pins Mentat
`e17b51b9664b77a4fb2278b32b4ab09fcc5b57ed` independently of Claude Code
CLI 2.1.321. Keep both pins through staging and rollback. Do not use a
local Mentat checkout or override inputs. Run
`bash tests/voice/duplex-check R7` on the reviewed revision first.
This synthetic result proves neither live readiness nor hearing quality.

Reserve live verification and activation for authorized release steps.
Before **every** switch, coordinate exclusive access and freshly compare
the candidate with both the running generation and the latest reviewed
origin/main as described in [deployment.md](deployment.md). Stop on drift.
Preserve all existing rollback roots and private backups.

1. From a clean, committed checkout on Ultraviolet, confirm `hostname -s`
   is `ultraviolet`, check the reviewed commit and lock, and run
   `sudo nixos-rebuild switch --flake .#ultraviolet` with
   `services.living-room-voice.enable` at its default false. Schedule an
   idle window so a service restart cannot interrupt a phone call.
   Follow [the backup and restore procedure](deployment.md) to pin that
   running generation and save the encrypted HA backup and both selectors.
   Provision the single Voice PE binding and temporary root-only admin token
   as described there. Preserve physical mute. If muted, wait for the
   operator to choose an unmuted attended window.
2. **Read-only release check.** As root on that host run
   `/run/current-system/sw/bin/voice-deployment verify`. This uses the
   packaged preflight against running units, credentials, authenticated HA
   and ElevenLabs voice and, if needed, subscription metadata. It writes no observation and sends no
   audio. Check the printed revisions, disabled state, backup, actual
   tailnet-only media and loopback signaling. Confirm both English Assist
   selectors prefer local intents, use Mentat and ElevenLabs, and resolve
   to Mike Mills `sEvGe9OwdHzYMnAxOHZM`. Confirm the phone uses the same
   spoken style and voice. Require two spare requests when concurrency
   headers are present. Partial, invalid, contradictory or insufficient
   counts stop release. Only when both are absent may a fresh authenticated
   [active Creator subscription](https://elevenlabs.io/docs/api-reference/user/subscription/get)
   establish [entitlement for both interactions](https://elevenlabs.io/docs/overview/models#concurrency-and-priority).
   Both profiles use `eleven_v4_turbo` (five standard API requests)
   and `scribe_v3_live` (fifteen realtime STT streams). Require two of
   each. Ignore Flash allowances. Stop on narrower insufficient limits,
   ambiguous evidence or HTTP 429 from either GET.
   With both counts absent, `entitlement ok` with `concurrency unknown` means usage
   is unknown. It guarantees no free slots. Stop on any other unknown,
   mismatch or nonzero verify exit. Keep account data private.
3. Stage only `services.living-room-voice.enable = true;` in a reviewed,
   committed Ultraviolet module change. Confirm this is the only diff
   from the R7 revision and repeat the local rebuild. Keep the UI off. Wait for HA's silent ownership rehearsal,
   repeat `voice-deployment verify` and compare the actual settings with
   the backup. Require exactly the living room binding, HA 2026.12.0,
   ESPHome 2026.11.2, project 26.11.0-2, API 1.19, verified Hey Google,
   both private sockets, idle, no capture and verified handback. Confirm
   the switch and indicator below are off. Do not flash firmware, run the
   legacy probe, wake a speaker or change global Assist routing.
4. **Publish readiness separately.** Only after verification run
   `voice-deployment preflight` locally as root. Require publication and
   zero exit. This repeats the checks, refreshes the five-minute private
   reader observation and gives HA a generation-bound deployment digest.
   Remove the temporary token. Repeat verification and publication after
   reboot, generation change or credential rotation. Offer the switch
   only on success. On failure keep it off and restore the baseline.

## One person, one interaction

In HA's Living Room popup turn on **Living Room Interruptible Voice**
(`switch.living_room_interruptible_voice`). Watch **Voice activity**
`sensor.living_room_interruptible_voice_active` for **ready**, then ask
“Hey Google, tell me a story about a lighthouse.” During **replying** try
“Actually, make it about a train.” **Listening** means the interaction is
active. The maximum is two minutes from opt-in including the wait for wake.
Use **Off now** immediately to opt out. Expiry, cancellation, loss or restart
ends the lease. Confirm capture and playback stop, the indicator returns
to **off** and ordinary locally verified Assist owns the next fresh wake.
An **unavailable** indicator blocks use. Do not retry uncertain actions.
Keep all other rooms and the phone independent. Admit one household
generation only. Rate refusal must end it automatically without retry or
replay. Stop the trial and verify handback. Require genuine opted-in phone
overlap with uninterrupted independent use before claiming measured success.

On any doubt physically mute immediately and leave mute in place.
Stop the service with `sudo systemctl stop voice-broker.service` on
Ultraviolet. Do not stop the shared SFU or phone to end a trial.
For generation rollback use the exact protected profile restore in
[deployment.md](deployment.md), revert the staging option for future
builds, restore any drifted HA settings privately and repeat the disabled
checks with the original shared voice pin. Let the operator verify the
next ordinary local wake when safe. Never unmute for them.

## Later real-use evidence

The three feedback buttons record missed opening, false cut or late stop.
Unclassified conversations carry no inferred room conditions or acoustic
score. Follow [report.md](report.md) for controlled observations. With a
fresh root preflight use `voice-results R8` and
`voice-results experimental-R10` separately. Both readers leave the
report unchanged. Missing evidence is pending (exit 2). A readiness pass
does not establish a real-use result.

## Installed boundaries

* HA adds the existing voice-adapter site-packages and voice-experiment-ha
  root to its import path. The latter supplies voice_experiment.bridge and
  custom_components/living_room_voice. The adapter carries the released
  house_contract, house_rooms, house_responses, house_ports and house_channel.
  Keep the LiveKit SDK and all signing keys out of this interpreter.
* voice-broker uses its env/bin/python (Mentat voice-env) with only this
  output on PYTHONPATH. Its voice directory links the same release. Broker
  assembly injects open_household_worker, an issuer with its HouseRooms,
  observed room, speech, transport, monotonic clock, Unix grant clock,
  sleep and ID factory. Test doubles must preserve these boundaries.
* voice-daemon-connector supplies node, daemon.ts and mentat linked to
  released mentatd/lib/mentat. Only the existing daemon owns the backend
  and tracker. No public handler changes.
* voice-experiment-check uses its env/bin/python and output root for
  voice_experiment.check and diagnostics. It needs neither HA nor LiveKit.
  All four roots carry mentat-rev. Never combine their Python paths.

Run `bash tests/voice/experiment-check contract` for installed checks.
The ha, bridge, deployment, reports and combined selectors require the
corresponding test_experiment_<mode> module and exact cases in
experiment_harness.CASES. Missing modules or cases are errors.

## Ownership and admission

The switch starts off without restoration. Unavailable means the owner,
binding, version, verifier, secrets, broker health or rollback rehearsal
cannot be confirmed. Rehearse handback before ready. One opt-in allows one
interaction including eligible follow-up. Its absolute monotonic deadline
is 120 seconds from opt-in, including the wait for wake. Never extend it.
Use the earlier of this deadline and each adapter deadline. Ready, listening
and replying are distinct. Only a fresh approved wake or physical receipt
can transition ready to listening. The switch grants no microphone access.
Off, loss, expiry, reload or failure fences the generation immediately,
cancels owned playback and work, closes both channels and restores verified
Assist. Show unavailable until recovery succeeds. Never replay uncertain work.

Use private Unix streams under /run/living-room-voice. Restrict broker.sock
to the HA owner and broker, daemon.sock to broker and daemon. Verify peer
credentials before reading. Load house-key, house-secret and elevenlabs-key
as broker runtime credential files only. Share the household signing pair
with the SFU via its restricted key map. No phone context or signing key.
Missing, placeholder or rotated credentials invalidate readiness.

On broker.sock read exactly four big-endian length bytes, check frame_size
before allocating, then read exactly that many bytes (at most 65536).
Envelope uses compact UTF-8 JSON [1,generation,kind,payload], declaration
order, canonical UUIDs and base64 PCM. Both peers negotiate Hello(house-v1)
before Health or Start. Close on bad input, stale generation, overflow,
deadline or EOF. Limit each audio queue to 50 frames. One SessionPorts
pair per generation implements the existing Room and Worker callbacks.

HA hands off Start with its verified binding before forwarding any suffix.
Use an asynchronous issuer seam at Session's issue point for the remote
path, retaining the synchronous registry for existing local callers.
Only the broker issues and retains the original Grant. Pass that object
and its issuing registry once to open_household_worker. Never serialize
the token or reconstruct a grant. Joined projects the issued identity
and the actual Observation. Independently verify the service endpoint,
room, sole adapter peer, attributes and actual sender SID on every delivery.
Keep HA Turn and context locally keyed by interaction and utterance.

Send contiguous 16 kHz mono signed little-endian Mic frames of 80–320
samples from the first approved sample. Return Final once. Decision carries
Local and an optional local reply. Only UNHANDLED delegates. Match Allocated
to the pending utterance, install its Response in HA and return Ack before
output. Accept Cancel even before the first Speaker. Process cancellation
independently of blocked writes, retire late frames and keep correction
input. Progress counts confirmed played samples or null for unknown.
Complete ends production only. Teardown ends the interaction and all grants.

## Separate daemon prelude

After admission, open one fresh daemon.sock stream. Bind the expected
admission independently of any dispatch. daemon_bootstrap sends a four-byte
big-endian length (1–4096) followed by compact UTF-8 JSON with version 1,
generation and the ordered Admission.projection(). Validate once against
the trusted binding with daemon.ts bootstrap. Consume only those bytes.
Then pass the stream to serveHouseChannel and PrivateDaemon unchanged
with the released LF-delimited NDJSON codec. Close on mismatch, timeout,
teardown or EOF. Never reuse a binding or infer authority from dispatch.

## Private records

Use report_contract.dump_report and load_report for version 1 at
/var/lib/living-room-voice/report.json, owner-only with restricted reader
access. Cap at 4 MiB and 256 attempts. Expire within seven days even when
idle. Preserve sequence high water, lost history and safety failures across
cleanup and restarts. Deployment digests are SHA-256 over checked effective
configuration, device binding, endpoints and style. Never expose private
identities in summaries. Compare against independent running observations.

Keep per-response relative microseconds, provenance, clock group and
uncertainty. Compare acoustic endpoints only on a common measured clock
with known error. Null means unknown, including unobserved playback.
Estimates, simulation and structured missed-opening, false-cut and late-stop
feedback cannot establish acoustic evidence. Keep feedback out of HA
history and logs. Pair controls and spoken phone/house reviews by local
ordinal. R8 and experimental-R10 are distinct read-only assessments of
the same ordered records. Neither may start services or collect audio.
