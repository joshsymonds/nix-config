# Living Room Interruptible Voice

## Persistent installation on Ultraviolet

Ultraviolet keeps Mentat ready for verified wakes on one living room speaker.
The device binding survives reboot. Home Assistant waits for a successful
preflight on the running system and rehearses local handback before
arming. No room, speech provider session or timing record starts in standby.

## Deployment checks

The normal nix-config lock pins Mentat
`a60151e3759946364b13821e9511abe2ba771c05` independently of Claude Code
CLI 2.1.354. Both direct and gateway sessions must use `claude-opus-5-6`.
Keep these pins through staging and rollback. Do not use a
local Mentat checkout or override inputs. Run
`bash tests/voice/duplex-check R7` on the reviewed revision first.
This synthetic result proves neither live readiness nor hearing quality.

Reserve live verification and activation for authorized release steps.
Before **every** switch, coordinate exclusive access and freshly compare
the candidate with both the running generation and the latest reviewed
origin/main as described in [deployment.md](deployment.md). Stop on drift.
Preserve all existing rollback roots and private backups.

1. Use a clean, committed checkout on Ultraviolet. Schedule an idle window
   so a service restart cannot interrupt a phone call. Follow the
   [backup and restore procedure](deployment.md) to keep a disabled
   generation, an encrypted HA backup and both selectors. Verify every
   persisted Voice PE binding. Preserve physical mute.
2. **Read-only release check.** As root on that host run
   `voice-deployment verify` with the temporary credential described in
   the runbook. This uses the
   packaged preflight against running units, credentials, authenticated HA
   and ElevenLabs voice and, if needed, subscription metadata. It writes no observation and sends no
   audio. Check the printed revisions, switch state, backup, actual
   tailnet-only media and loopback signaling. Confirm both English Assist
   selectors disable local intents, use Mentat and ElevenLabs, and resolve
   to Mike Mills `sEvGe9OwdHzYMnAxOHZM`. Confirm the phone uses the same
   spoken style and voice. Budget one request per enabled speaker plus
   one for the phone. Require that many spare requests when concurrency
   headers are present. Partial, invalid, contradictory or insufficient
   counts stop release. Only when both are absent may a fresh authenticated
   [active Creator subscription](https://elevenlabs.io/docs/api-reference/user/subscription/get)
   establish [plan entitlement](https://elevenlabs.io/docs/overview/models#concurrency-and-priority).
   Both profiles use `eleven_v4_turbo` (five standard API requests)
   and `scribe_v3_live` (fifteen realtime STT streams). Apply the same
   budget to each. Ignore Flash allowances. Stop on narrower insufficient limits,
   ambiguous evidence or HTTP 429 from either GET.
   With both counts absent, `entitlement ok` with `concurrency unknown` means usage
   is unknown. It guarantees no free slots. Stop on any other unknown,
   mismatch or nonzero verify exit. Keep account data private.
3. Switch to the tested Ultraviolet configuration. Keep the UI off.
   Check the automatic preflight and compare the actual settings with
   the backup. Require exact inventory agreement, HA 2026.12.0,
   ESPHome 2026.11.2, project 26.11.0-3, API 1.19, verified Hey Google,
   both private sockets, idle, no capture and verified handback. Confirm
   the switch and indicator below are off. Do not flash firmware, run the
   legacy probe, wake a speaker or change global Assist routing.
4. Check `journalctl -u living-room-voice-preflight.service -b` for the
   current revision and `publication ok`. The service waits for local
   readiness before querying provider metadata. It publishes a five-minute
   reader observation and a separate generation-bound digest for HA.
   If verification fails, keep the switch off and follow the runbook.

## One person, one interaction

In HA's Living Room popup check **Voice activity** for **ready**. Ask
“Hey Google, tell me a story about a king.” During **replying**, speak
normally over the story, for example “Tell me more about the king.”
No wake word or special opening is needed. Sustained independent speech
and a growing transcript can stop playback before you finish speaking.
Only the final transcript reaches Home Assistant. Short or overlapping
phrases can still be missed, especially if they repeat the speaker.
The speaker supplies no exact played sample count. When interrupted, the
worker discards the model's unplayed history and rebuilds context from
recent requests, action records and whole segments. Audio sent at least
two seconds before the last acknowledged write can help orient the model,
but remains explicitly unconfirmed. This margin is an estimate.
After the conversation ends, the speaker returns to **ready** for a fresh wake. **Off now** pauses the
route until you enable it again or HA restarts. Use the physical mute
switch to keep the microphone muted through a restart.
An **unavailable** indicator blocks use. Do not retry uncertain actions.
Keep all other rooms and the phone independent. Admit one interaction
per speaker at a time. Rate refusal must end it automatically without retry or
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

## Speaker inventory

Only the living room is enrolled. The HA adapter and deployment checker
both read the packaged [speaker inventory](../../../lib/voice-satellites.json).
Each opted-in row names a reserved IP and an exact HA area in
`interruptibleArea`. An IP-only reservation keeps ordinary Assist.
Each configured address has its own controller, controls, generation
counter and handback. Unknown addresses retain ordinary Assist.

The broker and daemon independently load the private device list. Each
row binds one unique satellite entity to one unique device and its area.
An address alone never grants access. Standby occupies only that speaker's
slot. A second room may use the same generation number. Every interaction
gets a fresh Mentat session with household permissions. Neither device
identity nor room membership establishes who is speaking. Phone sessions
retain their existing credentials and public handler.

Preflight publishes one generation only after all speakers pass. HA
matches the device, satellite and area to a verified entry before
opening that speaker's report. Each speaker retains its own recovery
history. Keep inventory keys stable across upgrades.

R7 exercises two synthetic speakers. A second physical installation
still needs an in-room check that a shared wake produces one action and
that separate conversations can overlap a live phone call. Voice Support
first arbitrates overlapping room detections. Verified Hey Google wakes
then compete with enrolled phones in a 600 ms window. Both measure
20 ms frames from the same length of pre-roll (up to 1.5 seconds).
The score favors voice above background, rewards level and penalizes
clipping. Highest score wins, with device activity breaking ties.
Only the score is added to the existing claim. After one winner, the
daemon suppresses other claims for two seconds. Upgrade the daemon
and HA together before updating the Android listener.

## Personal desktop calls

Gnomon is a candidate for a personal client. The offline test covers
session creation and isolation only. No desktop client is installed by
this configuration.

- Start a call only on an explicit user action. Use the desktop's default
  PipeWire microphone and output, show capture state, and release both
  on hangup. Gnomon's WirePlumber configuration hides the Katana loopback
  source so the webcam microphone can serve as the default.
- Use the same tailnet `POST /v1/voice/token` route as the phone.
  Request a fresh room for each call. The pinned Mentat issuer generates
  `android-` room names and the personal worker checks that prefix. Keep
  the returned room unchanged. Never add a desktop to the HA device list.
- Send only the local time zone as optional call context. Keep the grant
  in memory. No signing key or speech provider credential belongs on the
  desktop.
- Before enabling simultaneous phone and desktop use, increase the
  preflight budget by one personal call. The current deployment covers
  one personal call plus the enrolled speakers.

## Ownership and admission

Ultraviolet enables persistent standby after verification. Each wake starts
a new interaction with its own identity and eligible follow-up. The local
broker socket can wait for approval indefinitely. Startup, media, silence
and cleanup deadlines still apply. The optional manual configuration
retains the original 120-second one-shot test. Ready, listening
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
order, canonical UUIDs and base64 PCM. HA sends DeviceHello with house-v1,
satellite, device and area. The broker reserves the exact binding before
echoing DeviceHello and sending Health. Start must match the same binding.
Close on bad input, stale generation, overflow,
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
samples from the first approved sample. Return Final once. For every
eligible utterance the adapter returns UNHANDLED with empty speech.
The worker dispatches the original transcript to Mentat. An uncertain
decision ends the interaction without retry. Match Allocated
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

Use report_contract.dump_report and load_report for version 1 in
/var/lib/living-room-voice. Keep `report.json` for the living room and
`report-<speaker>.json` for additional speakers, each with owner-only
access. Cap each at 4 MiB and 256 attempts. Expire within seven days even when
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
