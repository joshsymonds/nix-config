# Private real-use results on Ultraviolet

Use the switch for an ordinary conversation. Ask for a long answer and
interrupt with “Actually, I meant next weekend.” Turn the switch off to
stop. A missed opening, false cut or late stop can be flagged immediately.
Quantitative proof can wait. Never start playback, wake the device or send
provider traffic for a measurement.

## Read R8

On Ultraviolet, as an authorized reader with access to the root preflight
and HA report, from a trusted checkout run

    bash tests/voice/duplex-check R8

Take the first ten house corrections and ten speech-free controls in
each of quiet and ordinary TV dialogue, in recorded order. Match each
control by pair ordinal, position and TV level. Require three starts within
the first second per set and nine intact, once-correct replies. A miss is
infinite. Sort all ten latencies per set and check the ninth against
1,500,000 microseconds. An uncertainty interval straddling the threshold
cannot prove a pass. Require no control cuts, safe handback and successful
mute, Mentat timer and music requests, restart, rollback, concurrent phone and simulated
second-room checks. Compare actual spoken phone and house short answers,
corrections and refusals for effective voice and concise delivery without
unsolicited filler. Use a correction already in the set for its spoken pair.

## Read experimental-R10

    bash tests/voice/duplex-check experimental-R10

Use the first three house corrections and three matching speech-free
controls in each background from the same history. Keep the first rows
even if incomplete or failed. Require one first-second start per set,
intelligible openings during actual microphone overlap and measured audible
cutoff within 1.5 seconds on all six. Require zero control cuts and check
echo, sole verified HA ownership, restoration and safety across the report.
This assessment does not require the R8 spoken review or ten-row sets.

Both selectors are local read-only commands. They print counts, timing
bounds and separate subjective and estimated counts. Exit 0 means pass,
1 means observed failure and 2 means pending or unusable evidence.
R9 remains offline and R10 remains the separate attended rehearsal.

## Producer interface

The deployment preflight, HA integration and broker are separate producers.
The reader never invokes them. In the root preflight call
`diagnostics.deployment` twice with the expected release and independently
observed active values. Supply the actual config and Mentat commits,
firmware, project, HA, API and effective voice ID. Use canonical non-secret
dictionaries for effective config (include adapter and worker settings),
unique device and area binding, both endpoint implementations and shared
style. Compare the running device, installed packages, services and selectors
before calling `publish(expected, observed)`. Invalidate CURRENT on preflight
loss. The root-only observation lasts five minutes, is tied to the current
system and must match both Nix-installed revisions. Refresh outside the
checker. Pass the verified deployment to HA separately. Never derive these
observations from report rows. Dirty or unverified builds cannot pass.

HA already reserves one row per opt-in with `begin_trial`. Ordinary use
needs no classification. For a controlled trial, work privately on
Ultraviolet as the authorized HA owner (`hass`). Use the installed
`env/bin/python -B -P` and package PYTHONPATH shown in
`systemctl cat living-room-voice-expiry.service` from a trusted directory.
In one private producer session take the first snapshot immediately before
the opt-in and the second after handback. Confirm exactly one new sequence
and match its creation time to the interaction you observed.

```python
import os
from voice_experiment import diagnostics as d

try:
    before = d.snapshot(d.REPORT, os.geteuid()).high_water
except FileNotFoundError:
    before = 0
# Observe one controlled opt-in through handback.
after = d.snapshot(d.REPORT, os.geteuid())
sequence = before + 1
if after.high_water != sequence or not after.attempts or after.attempts[-1].sequence != sequence:
    raise ValueError("ambiguous attempt")
print(sequence, after.attempts[-1].created_s)
# Only after confirming the time and these actual conditions:
store = d.collector(opted_in=True)
store.review(sequence, background="tv", trial="correction",
             pair=11, position="seat", tv_level=30)
```

Classify every controlled attempt once in original order, including misses
and aborted attempts. Leave ambiguous attempts or unknown conditions
unclassified. Use a fresh positive pair ordinal per correction across both
backgrounds. Reuse it for the matching speech-free `control` at the same
position (`near`, `seat` or `far`) and level and for any phone comparison.
Use `quiet` with zero or `tv` with the observed positive ordinary dialogue
volume. Never reserve a second row or use the read-only checkers to edit.
Feedback flags are subjective and supply neither measurements nor outcomes.

For event instrumentation on the existing sequence, construct
`Events(store, sequence, interaction_id, monotonic_us)` at admission.
On a serial private executor supply `event` with admitted Mic, Allocated,
Speaker, Cancel and the Progress returned by sink flush. Pass only live
events, discard immediately and never log payloads. Only response ordinals,
format and relative times persist. Progress is confirmed played samples or
unknown. A flush receipt cannot establish audible stop. For measured bounds
use progress bounded and both limits. Record measured buffered samples,
actual overlap and echo rejection with `store.timing(sequence, response,
**values)`. Include first_retained and detection at their sources using
relative Measurement values. Keep distinct clock groups for unrelated epochs.
Use estimate for inferred timings and None for unavailable observations.

Call `events.feedback` with missed-opening, false-cut or late-stop. Use
`store.review(sequence, **observations)` for incremental boolean reviews
and final outcome. Only mark a control pass after observing no human
interruption. Mark unsafe_action for self-trigger, duplicate action, stale
resumption or cross-session effect. At handback call `events.finish` with
the emergency fence callback as stop and explicit verified_owner, restored,
residual_capture, unsafe_action, crashed, missed_mute, pre_admission_audio
and diagnostic_audio observations. Fence immediately on any hazard or
collection error. Keep provider audio counts for diagnostics and before
admission at zero. Never infer success from silence. Use the same Store.begin
and review for separate phone and exercise observations. Mark only the
second-room simulation simulated. Record spoken, voice_match and concise
after hearing both endpoints. No text field is accepted.

The HA owner keeps `/var/lib/living-room-voice/report.json` for the
living room. Additional speakers use `report-<inventory-key>.json`
in the same private 0700 directory. Each snapshot is 0600, limited to
4 MiB and 256 attempts. Keep each public inventory key stable to retain
its history. Use `voice-results R8 <inventory-key>` or
`voice-results experimental-R10 <inventory-key>` after fresh preflight.
Omitting the key selects the living room. Each result checks only that
speaker's deployment and report. Cleanup covers retired speakers too.
The Ultraviolet timer trims even while idle, slightly early to cover its
minute interval. Readers reject expired evidence independently. For explicit
cleanup run the installed checker Python with its output root on PYTHONPATH
as hass using `-B -m voice_experiment.diagnostics cleanup`. Keep the file.
Sequence high water, lost-history and safety state survive cleanup and
restart. A gap invalidates a positive conclusion. Safety failures block
new trials. For persistent service only, a missing handback confirmation
on an otherwise verified real household request permits the same device
to resume after a fresh local handback rehearsal and generation check.
The report keeps the original failure and both acceptance checks still
fail. A recorded hazard, failed owner check or unknown failure cause
blocks this recovery. Earlier reports must have complete history to
identify the cause.

## Optional acoustic observation

Open observe.html locally on a phone with microphone permission in a
secure local browser context. Keep the phone fixed, the page visible and
the network off. Start only for an attended opt-in. Stop immediately after
the interruption or control. The page discards each input buffer and draws
only peak heights in 20 ms bins. It stops after 30 seconds. No recording,
provider, storage or remote resource is used. Clear after reading.

Bracket the first audible speaker sample, human correction onset and last
audible speaker sample on that one display. For a control select speech-free
before starting and omit onset. Tap outer edges conservatively, including
uncertain bins and touch resolution. Use `events.acoustic(response_id,
clock="phone", group=1, hz=rate, start=(a,b), onset=(c,d), stop=(e,f),
error_us=bound)` with displayed sample indices, None for control onset,
and an independently bounded per-edge allowance for processing, propagation
and clock drift. Use a new group for each capture. The same conversion works
for device sample brackets on a single measured acoustic reference.
Discard on dropouts, unbounded error, unavailable hardware or ambiguous
sources, especially over TV. A mixed peak display alone cannot distinguish
voices or prove microphone overlap. Do not substitute a cancellation time,
playback estimate or subjective flag for sound.
