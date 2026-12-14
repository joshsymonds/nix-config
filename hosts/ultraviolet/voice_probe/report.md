# Private rehearsal report v1

Actual measurements remain unchecked until release step 2. A passing offline
matrix exercises only the scorer.

## Release handoff

1. Before starting the attended run, the release coordinator generates one
   fresh random run UUID and twelve fresh ordered case UUIDs. Keep an
   `Expected(run_id, revision, identity, attempt_ids)` in coordinator memory
   for this invocation. Pin the full released probe Git SHA and use
   `identify` on the independently checked installation inventory and
   verifier build version. Check the target against `contract.EXPECTED`.
   Pass the run and case IDs to the attended runner. Never derive expectations
   from the submitted JSON or select a file by modification time.
2. The attended runner measures its own revision and installation, including
   HA, ESPHome, API and verifier versions. Use the same `identify` function
   on those actual values. It hashes the ordered HA entry ID, device ID and
   MAC together using SHA-256. Only the digest, fixed target and version
   identifiers cross the boundary. If identification is unavailable or the
   target cannot be safely represented, leave actual null and fail the run.
3. Call `write_attended(evidence)` once from the attended runner's finalization
   path, **before** scoring, including on abort, failure or partial completion.
   Keep every started case in order, including failures with unknown readings.
   Never retry a case under the same run. The Linux writer publishes a
   flushed 0600 file by exclusive hard link in the owner's 0700 directory
   `~/.voice-pe-rehearsal/<run_id>.json` outside Git. Existing reports cannot
   be replaced through the writer. A crash before publication leaves no
   acceptable result. Treat any writer error as release failure.
4. Run the release reader as the same owner on the measurement host, with
   bytecode writing disabled. Call `read_summary(expected)` with the retained
   expectations. The private file is the handoff, so no endpoint needs
   credentials, room audio or a connection to HA. Forward only the returned
   JSON-serializable summary to the evidence judge and both endpoints.
   Missing files, validation errors and I/O errors fail release. Discard the
   expected IDs on exit, even on failure. A new release invocation always
   requires a new rehearsal.

The trust boundary is the attended runner and the private account. Provenance
is an assertion by that runner. A read-only consumer cannot detect an owner
fabricating measurements or the coordinator deliberately reusing expectations.
Repeated reads with the same expectations are allowed for the same release.
`score(evidence, expected)` also accepts offline fixtures. Never use it directly
to approve a release. Both production entry points require attended provenance.

## Closed JSON records

The exact required keys and types are the dataclasses in `report.py` and
`contract.py`. Tuples become arrays and UUIDs become strings. Use null only
for optional fields. Unknown keys, duplicate keys and files over 1 MiB fail.
There are no transcript, sample, token, URL, free-form notes or exception
fields. Supply only actual version identifiers in version fields.

- `Evidence.report` holds schema 1, run ID, revision, provenance, target,
  compatibility checks and ordered attempts. All times are integer ns on
  one verified monotonic timeline. Each attempt has distinct admission,
  response and case IDs. Start a new window after the preceding cleanup.
- `actual` is the measured Identity. `status` distinguishes complete, partial,
  unavailable and failed runs. Record unintended actions, crashes, missed
  mutes and residual capture frames across the whole run. Record sole HA
  ownership throughout and a separate fresh verified `restored_wake` after
  final cleanup. Per-case safety counters must all be zero and recovery
  must confirm buffer clearing, release, restored routing and verified Assist.
- `observations` pairs each attempt with its operator result and clock,
  early stop and acoustic checks. Use quiet or speech with independently
  confirmed ordinary TV dialogue at the listener's normal TV volume
  (1–100 percent). Keep volume fixed for TV cases and record the same
  seating distance in mm and signed azimuth in degrees throughout.
  Each setting has three genuine participant corrections with intelligible
  first words in overlapping microphone frames and three participant-silent
  playback-only controls reaching natural end without a trigger or stop.
- Record measured microphone and playback formats, frame and queue byte
  peaks, drops, longest gap, overlap frame count, and ordered rendered
  progress for that response through stop or natural completion. Conservative
  bounds need a real interval and positive uncertainty. Enqueue counts and
  unknown sources cannot prove rendering. Confirm response-specific stop,
  no restart, residual echo in millidecibels and false and echo trigger counts.
- Use the independently checked speech onset matching the detector's onset,
  followed by trigger and stop request. At least one onset per setting falls
  strictly inside the first second of audible playback. Even the earliest
  plausible cutoff must follow onset and cannot precede the stop request.
  The latest plausible audible cutoff (estimate plus uncertainty) must be
  within 1,500,000,000 ns of onset. Never substitute a stop acknowledgment
  for audible cutoff.

The summary includes run, revision and installation identity, counts by
setting, seating and TV level, per-case onset offsets and cutoff delays,
transport and acoustic measurements, stop semantics and verified handback.
Keep failed private observations local for diagnosis.
