# Ultraviolet voice adapter

Build with `nix build .#voice-adapter` on Linux. The output contains
`voice_adapter` and the three released Mentat modules in the same Python
site directory. Always import the latter as `voice.house_contract`,
`voice.house_rooms` and `voice.house_responses`. The output links the
patched Ultraviolet HA package and its ESPHome, Bluetooth, USB, FFmpeg
and Zeroconf Python dependencies. The harness uses that HA wrapper's
interpreter and site setup.

`voice_adapter.create_adapter()` returns None. Supplying dependencies
alone changes nothing. Explicit enabled construction requires every port
and returns a single-use Session. Import and construction subscribe to
nothing. Ultraviolet activates the adapter after preflight for the living room only.

## Living room first try and rollback

In Home Assistant open **Overview → Overview → Living Room → ⋯ → Living
Room Lights → Living Room Interruptible Voice**.
Wait for **ready**, say “Hey Google, tell me a story,” then interrupt
with “Make it shorter.” Tap **Off now** to pause the route until you turn
it back on or HA restarts.

The speaker returns to ready between conversations. No audio goes to the
broker while waiting. A fresh
verified wake releases only the command suffix. For an intentional physical
start, double-press the idle center button while ready, then single-press
within five seconds. The encrypted button event supplies a one-use receipt.
A phrase-less request alone has no authority. A single press during a run
stops it on the device. Mute, alarm dismissal and other media retain priority.
Listening and replying show the active phase. Unavailable means readiness
or recovery could not be verified. Leave the switch off and check the
ordinary owner before retrying. Neither the switch nor rollback edits
pipelines, firmware or device settings.

Use **Missed opening**, **False cut** or **Late stop** in the same popup
to mark the most recent opt-in. The controller keeps only that set of
outcomes in memory and forwards them to the private recorder when present.
Recorder exclusions cover the controls and activity. No transcript, media
or diagnostic attributes go into the popup.

The pinned ESPHome hook wraps only the selected entity's negotiated
subscription. It registers DeviceProxy in place of the original view,
which still serves every unmatched URL. The private broker must return
Hello and healthy, recovery-verified Health before silent arm and detach.
The bridge receives the generation lifecycle with its HA-local turn.
Its room supplies the session issuer via `room.rooms`; signing remains
broker-side. Mentat supplies speech over the same owned output. A missing
bridge or broker leaves the experiment unavailable.
Run `bash tests/voice/experiment-check ha` for simulated owner and handback
checks. These do not establish physical playback or acoustic timing.

## Integration assumptions

The offline target is the living room Voice PE 26.11.0-3 running ESPHome
2026.11.2 with API 1.19, aioesphomeapi 46.33.0 and patched HA 2026.12.0.
The package records the flake.lock Mentat revision in mentat-rev.
Use HA's encrypted client and existing subscription. With explicit opt-in,
admission.install wraps that entity before HA subscribes. For each fresh
generation, supply LocalVerifier, HomeAssistantServices, DeviceSink, a
monotonic clock, a local HouseRooms issuer, room and worker to
voice_adapter.create_adapter(enabled=True, ...). Attach the sink to
session.transport and arm the subscription with session.lifecycle,
session.start and session.transport.data. DeviceProxy requires HA's
internal media URL and the existing ESPHome FFmpeg proxy route.
Voice Support is local on loopback port 10900. LiveKitRoom expects an
injected SDK connection to loopback port 7880. The device needs no
room credentials or access to LiveKit.

Keep processed audio local until a fresh verified Hey Google result
provides a valid boundary or a trusted intentional idle button starts
capture. Alarm dismissal cannot authorize capture. Missing verification,
stale ownership, mute and disconnect fail closed. Device playback uses
response-specific revocation and a bounded echo reference. Unknown
progress cannot establish an audible cutoff.

Every admitted final goes unchanged to Mentat, including timers, music,
lights and contextual follow-ups. Only the model chooses a typed tool or
an answer. The shared speaker establishes room context only. It cannot
identify the person speaking. The adapter never runs HA sentence triggers,
native intents or light pronoun resolution. Uncertain effects end the
session without replay. A correction interrupts the current response.
Each completed spoken reply opens a fresh window up to the idle limit
(15 seconds by default, at most 45). The living room Music Assistant player
can keep playing with an eight-second window. During listening its volume
is temporarily reduced by one fifth and restored before dispatch or on
teardown if still at the reduced setting. Dismissals and other active media
in the room block continued listening. Handback must release the armed subscription before
the next ordinary verified Assist request.

The tests simulate the endpoint, service boundaries, room and worker.
They model LED and ducking effects from device events and media ownership.
They do not install the probe, provision credentials, expose listeners or
measure physical acoustics, latency or playback. Deployment and hardware
verification remain separate.

## Port conventions

Signatures live in ports.py and the four implementation modules.

* Admission receives a trusted Binding for the existing HA client,
  subscription owner and connection generation. Check that generation
  before committing asynchronous work. A one-use PhysicalApproval comes
  from a trusted button event. Lifecycle fences stop, mute, disconnect
  and rebind callbacks. Wake verification consumes local processed
  pre-roll. Command.first_sample is the verified offset in mono 16 kHz
  samples and suffix contains the remaining signed little-endian PCM.
* Transport delivers processed microphone data through its callback.
  Limits bounds pre-roll bytes, individual frame bytes and both queue
  lengths. Sink writes and flushes are response-specific. Progress with
  played_samples=None means unknown. Services reports media ownership
  separately so alarms and announcements can retain control.
* Routing receives the HA context, conversation and language with a
  numbered Final. A current, eligible turn returns Local.UNHANDLED with
  empty speech so the worker dispatches its original Final exactly once.
  Local.UNCERTAIN closes the interaction. Follow-up returns an absolute
  expiry or None.
* Session coordinates a local Room and Worker through generation-tagged
  Callbacks. Pass the original Grant and issuer registry to join.
  HouseRooms takes Unix seconds separately from the monotonic Clock used
  for all adapter deadlines. Teardown ends an interaction. Handback
  returns control to ordinary Assist for a fresh start.

## Offline checks

Run `bash tests/voice/duplex-adapter-check MODE` from the repository root.
Use interfaces, admission, transport, routing or session for a single suite.
R5 runs admission, transport, session, assembled R5, home_assistant.py and
duplex-verifier-check. R6 runs routing, assembled R6 and media.py. R9 runs
only isolation, separately from duplex-check. Only isolation may load
voice_probe.

Run the assembled checks independently from the repository root.

```sh
bash tests/voice/duplex-adapter-check R5
bash tests/voice/duplex-adapter-check R6
```

Both selectors build and import the installed package. Offline replay
assumes the pinned build inputs and verifier image are available locally.

The shared adapter_harness reads the synthetic duplex_ha fixture. Offline
provides service and worker doubles, a local issuer, explicit clock
advancement, delayed sink release and effect counters. Suites use unittest
and must pass every listed case with zero skips. Report only synthetic
counts, identifiers for checks and package versions or paths.
