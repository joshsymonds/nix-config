# Local overlap and cutoff trial

Hardware overlap, echo suppression, hearing the correction and stop latency
are **unchecked** until an attended run. Synthetic fixtures use `offline`
provenance. Even an offline observation with `usable=True` only exercises
the measurement logic. It cannot pass a device check.

## Set up before the admitted attempt

* Obtain consent, exclude bystanders and use headphones for review. Use a
  short, local, prerecorded spoken sentence with continuous speech through
  the planned interruption and an unmistakable ending well after it.
  Supply a regular file with a canonical 44-byte WAV header, mono signed
  little-endian PCM16 at 16 kHz, at most eight seconds. Listen first to
  exclude silence, clipping or unexpected content. Keep the file outside
  the checkout. No synthesis, provider, audio logs or saved trial clips.
* Use a local two-channel reference interface, one close mic by the speaker
  and another by the correcting talker. Capture both into bounded RAM on
  one sample clock. Timestamp the first ADC sample against the same
  monotonic clock used by the session, correcting for input buffering.
  Check offset and drift with a common transient on both channels before
  and after calibration. Map sample index i to origin_ns plus
  round(i × 1,000,000,000 / rate_hz). Do the same for the satellite stream
  using a calibrated capture timestamp or common transient in the admitted
  pre-roll. Bound transport jitter, drift, propagation, sample rounding,
  buffering and annotation error. Receipt time alone cannot locate a
  sample. Without a bounded mapping leave marks unset.
* Run background-only and playback-only controls at each placement and
  level. Measure background RMS in raw PCM counts. Align the known reply
  with its leak into the satellite mic by matching the waveform. Estimate
  the sample index at which reply frame zero reaches the mic for the
  scheduled playback. Check repeatability within ±32 samples. Repeat
  with speech alone and ordinary room noise, including TV. Record unwanted
  stops as false triggers and those attributable to the reply as echo
  triggers in the attempt's Detection. Do not infer zero errors from a
  missing stream.

## Run one bounded correction

Use a fresh admitted attempt and response UUID and one serialized owner.
Keep the existing session's abort and deadline handling active throughout.
For example, inside that owner, with calibrated inputs and bounded adapters:

```python
with Probe(path, admission.attempt_id, response_id, clock, session.stop,
           deadline_ns, first_sample_ns=mic_origin_ns,
           echo_offset_frames=offset, background_rms=floor, attended=True) as p:
    session.play_local(admission, response_id, p.reference, PCM, deadline_ns)
    while capturing():
        frame = session.microphone(admission, MAX_FRAME_BYTES, deadline_ns)
        try:
            p.observe(frame, p.reference)
        finally:
            release_and_clear(frame)
    p.marks = mark_reference(clock)
    p.listen = review_in_headphones
    acoustic = p.assess(response_id, p.stop_requested_ns, tuple(sink_observations))
```

Start mic capture before playback. Collect sink observations throughout,
including the stop return `p.ack` if present, in clock order. Use actual
rendered sample frames or conservative min/max bounds with uncertainty in
ns. Use unknown for enqueue-only information. Continue recording through
the tail and check for resumed playback through the expected ending.
On abort, timeout or error exit the context immediately. In the owner's
finally block stop any remaining scoped playback, release the session,
clear adapter and reference-recorder buffers and verify recovery. Probe
abort only closes local processing and wipes its owned PCM. Never retain
borrowed views or copy them into traces, reports or files.

The local mic buffer holds 256000 bytes including all pre-roll, up to
2048 packets of at most 3200 bytes each. Playback holds the whole validated
reference (same byte cap). Buffering peaks are local, excluding transport
queues. Inspect `receipts_ns`, longest interarrival gap, sequence losses,
`timing_gap` and `overflow`. Reject stream changes, losses, timing
discontinuities or overflows. The detector projects out one scaled copy
of the reference within ±2 ms of calibration. Two consecutive 20 ms
windows of residual energy above the noise threshold with speech-like
zero crossings request one stop. Reverberation, moving sources and
background speech can fool it. Projected RMS in millidecibels relative
to full scale through detection estimates echo, including chance matches.
Compare against controls. It cannot establish suppression on its own.

## Score before clearing

1. Inspect the volatile reference channels locally against the known
   reply. Mark first audible playback, first correction phoneme and last
   audible reply energy including tail. Verify by listening and matching
   the reply waveform around the interruption. Exclude natural pauses,
   natural endings, bleed from the talker and ambiguous masking. Check
   for resumption. Never substitute a stop acknowledgment, detector time
   or queue event. Return `Marks(clock, playback_ns, onset_ns, cutoff_ns,
   uncertainty_ns, resumed)` using a worst-case error per mark covering
   both capture mappings. Use None for unknowns.
2. The listening callback receives the actual unfiltered satellite PCM
   and a guaranteed overlap interval in sample frames, end exclusive.
   Play that interval locally first, then replay from pre-roll through
   the correction. Have a listener unaware of the phrase identify the
   opening sounds and words and compare privately with the talker.
   Return True only if the overlapping start and first words survived,
   False for a masked or missing start, None if uncertain. Hearing the
   talker on the reference mic or only after cutoff cannot earn True.
3. Use `p.usable` for measurement validity. Missing or ambiguous timing,
   progress or overlap invalidates the trial. A negative listening score,
   resumption or excessive latency remains a measured failure. Compare
   `latency_upper_ns` (cutoff minus independent onset plus twice the
   uncertainty) with the trial budget. Record the independent onset in
   Attempt.correction_started_ns separately from detector estimates.
   Transfer only contract fields to Report with matching provenance.
   Leave overlap unknown for invalid trials. Discard reference samples
   and private listening answers even if scoring raises.
