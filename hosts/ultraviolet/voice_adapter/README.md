# Ultraviolet voice adapter

Build with `nix build .#voice-adapter` on Linux. The output contains
`voice_adapter` and the three released Mentat modules in the same Python
site directory. Always import the latter as `voice.house_contract`,
`voice.house_rooms` and `voice.house_responses`. The output links the
patched Ultraviolet HA package and its ESPHome, Bluetooth, USB, FFmpeg
and Zeroconf Python dependencies. The harness uses that HA wrapper's
interpreter and site setup.

`voice_adapter.create_adapter()` returns None. Supplying dependencies
alone changes nothing. Enabled construction and the implementation
stubs raise Disabled. Activation, credentials, service configuration,
real room connectivity and hardware trials are deferred. Import and
construction subscribe to nothing. Ordinary Assist retains ownership.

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
  numbered Final. Decision carries Local and optional speech. Only
  UNHANDLED permits delegation. Follow-up returns an absolute expiry
  or None.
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
voice_probe. Missing suites fail until their implementations land.

The shared adapter_harness reads the synthetic duplex_ha fixture. Offline
provides service and worker doubles, a local issuer, explicit clock
advancement, delayed sink release and effect counters. Suites use unittest
and must pass every listed case with zero skips. Report only synthetic
counts, identifiers for checks and package versions or paths.
