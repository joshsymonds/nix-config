# Living Room Interruptible Voice

This is a disabled interface release. Nothing registers a listener, reads a
credential, opens a device or starts a service on import. The stubs reject
activation, report unhealthy and leave both assessments pending.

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
