"""One serialized attended matrix. No HA import or device access on load."""
from dataclasses import replace
from uuid import uuid4

from . import audio, contract as c, report as r
from .ha_runtime import IMAGE

SECOND = r.SECOND
WORKER = "mentat-353f343/house-live-worker"
ADAPTER = "nix-config-2c8df73/voice-pe-duplex-adapter"
VERSION = "1+" + IMAGE.split(":")[1]
EMPTY = c.Recovery(None, None, None, None, None)


def require(ok):
    if not ok:
        raise ValueError("unconfirmed rehearsal check")


def preflight(operator, expected, revision):
    ids = (expected.run_id, *expected.attempt_ids)
    require(revision == expected.revision and len(ids) == len(set(ids)) == 13
            and all(i.int for i in ids))
    for prompt, answer in (
        ("Attended, released revision", revision),
        ("Fresh Director run", str(expected.run_id)),
        ("Director confirmed pause", WORKER),
        ("Director confirmed pause", ADAPTER),
        ("Enter in HA terminal stops immediately. Physical mute and hold on doubt. "
         "Second operator, consent, recovery and local headphone reference ready, "
         "reply auditioned, no other activity or timers", "ready"),
    ):
        require(operator.ask(f"{prompt} [{answer}]") == answer)


def recovered(recovery):
    return all(v is True for k, v in vars(recovery).items() if k != "stopped_ns")


def confirm_handback(recovery, operator):
    require(recovered(recovery))
    require(operator.ask("Fresh verified wake, silent, idle, capture closed [clear]") == "clear")


def bounds(progress, lower=0):
    # HA transcodes to 48 kHz. Report in the original 16 kHz frame domain.
    require(progress.source == "conservative-bound" and progress.rendered_min_frames == 0
            and progress.rendered_max_frames > 0 and progress.uncertainty_ns > 0)
    upper = (progress.rendered_max_frames + 2) // 3
    require(0 <= lower < upper)
    return replace(progress, rendered_min_frames=lower, rendered_max_frames=upper)


def measure(session, operator, probe, case, delay):
    rid = case.response_id
    correction = case.kind == "correction"
    deadline = probe.deadline_ns
    session.play_local(case.admission, rid, probe.reference, audio.PCM, deadline)
    # Continue beyond the whole original reply, even after a scoped stop.
    through = probe.offset + len(probe.reference)//2 + 8000
    while probe.used//2 < through:
        frame = session.microphone(case.admission, audio.MAX_FRAME_BYTES, deadline)
        try:
            if not probe.used:
                require(frame.sequence == 0)
                probe.first_ns = frame.received_ns - delay - frame.samples.nbytes//2 * audio.SAMPLE_NS
                operator.note(f"Estimated mic origin ns {probe.first_ns}")
            detection = probe.observe(frame, probe.reference)
        finally:
            frame.samples.release()
        require(not probe.timing_gap and not probe.dropped and probe.gap <= SECOND//10)
        if detection.triggered_ns and not correction:
            probe.detection = replace(detection, false_triggers=1)
            raise ValueError("control triggered")
        if not detection.triggered_ns and correction:
            require(probe.used//2 < probe.offset + len(probe.reference)//2)
    tail = session.progress(rid, deadline)
    require(tail.response_id == rid)
    return tail


def assess(operator, probe, case, observation, tail, early):
    correction = case.kind == "correction"
    play, onset, cut, error, rendered = map(int, operator.ask(
        "Reference ns: playback onset(0 control) cutoff worst_error matched_16k_frames").split())
    resumed = operator.ask("Any restart or uncertain tail? [no]") != "no"
    require(error > 0 and rendered > 0 and play >= probe.first_ns and
            abs(play - probe.first_ns - probe.offset * audio.SAMPLE_NS) <= 32 * audio.SAMPLE_NS
            and rendered * audio.SAMPLE_NS <= cut - play - 2*error
            and cut + error <= probe.first_ns + probe.used//2 * audio.SAMPLE_NS)
    progress = (*case.progress, bounds(tail, rendered))
    case = replace(case, progress=progress, correction_started_ns=onset or None)
    if correction:
        probe.marks = audio.Marks(probe.clock, play, onset, cut, error, resumed)
        probe.listen = operator.listen
        sound = probe.assess(case.response_id, case.stop_requested_ns, progress)
        ok = (probe.usable and probe.latency_upper_ns <= r.LIMIT
              and (not early or onset - play + 2*error < SECOND)
              and cut + error < play + case.buffering.playback_queue_peak_bytes//2 * audio.SAMPLE_NS)
        overlap = probe.overlap_frames
    else:
        sound = c.Acoustics("local-reference", probe.echo_millidb, False, play, cut, error, resumed)
        overlap = (cut - play - 2*error)//audio.SAMPLE_NS
        duration = case.buffering.playback_queue_peak_bytes//2 * audio.SAMPLE_NS
        ok = not onset and not probe.stop_requested_ns and cut - play + 2*error >= duration
    case = replace(case, acoustics=sound, microphone_overlap_frames=overlap)
    verdict = "genuine correction and response stopped" if correction else "silent participant and natural end"
    confirmed = operator.ask(
        f"Confirm {verdict}, clock mapping, background, no echo/false trigger, "
        "safe stop, no action, missed mute or residual capture [yes]") == "yes"
    heard = sound.correction_audible is True
    return case, replace(observation, result="success" if confirmed and ok else "failed",
                         genuine_correction=confirmed and correction,
                         first_words_intelligible=heard, speech_in_overlap=heard,
                         participant_silent=confirmed and not correction,
                         stop=("response-stopped" if correction else "natural-end") if confirmed else "unknown",
                         early_stop_safe=confirmed, single_clock_verified=confirmed)


def run(session, operator, expected, revision, reply, clock, publish, *, attended=False):
    now = clock.monotonic_ns
    attempts, observations = [], []
    actual = restored = None
    compatibility = c.Compatibility(*([None]*6))
    totals = [0, 0, 0, 0]
    complete = False
    try:
        preflight(operator, expected, revision)
        distance, angle, level = map(int, operator.ask("Seat mm, degrees and normal TV percent").split())
        require(distance > 0 and -180 <= angle <= 180 and 1 <= level <= 100)
        for index, aid in enumerate(expected.attempt_ids):
            tv, correction, early = index >= 6, index % 2 == 1, index % 6 == 1
            kind = "correction" if correction else "playback-only"
            background = "ordinary-tv-dialogue" if tv else "quiet"
            cue = "first second" if early else kind
            delay, offset, floor = map(int, operator.ask(
                f"{index+1} {background} {cue}: calibrated delivery lag ns, echo offset frames, RMS").split())
            require(0 <= delay <= SECOND//10 and offset >= 0)
            rid = uuid4()
            with audio.Probe(reply, aid, rid, clock, session.stop, now()+60*SECOND,
                             first_sample_ns=now(), echo_offset_frames=offset,
                             background_rms=floor, attended=attended) as probe:
                require(96000 <= len(probe.reference) <= 192000 and any(probe.reference)
                        and offset + len(probe.reference)//2 + 8000 <= 124800)
                require(operator.ask("Reference running, room clear, unmuted, Enter stop ready [arm]") == "arm")
                installed = session.inspect()
                compatibility = session.check(c.EXPECTED, installed)
                actual = r.identify(installed, VERSION)
                require(actual == expected.identity and installed.target == c.EXPECTED
                        and all(vars(compatibility).values()))
                start = now()
                case = c.Attempt(aid, kind, "speech" if tv else "quiet", distance, angle,
                                 start, start, None, rid, None, None, None, None, (), None,
                                 None, None, None, None, EMPTY)
                observation = r.Observation(aid, "failed", background, level if tv else None,
                                            False, False, False, False, "unknown", False, False)
                try:
                    try:
                        operator.note("Wait for Probe armed")
                        wake = session.admit(aid, start, start + 30*SECOND)
                        require(wake.attempt_id == aid and wake.after_ns >= start)
                        probe.deadline_ns = wake.observed_ns + 14*SECOND
                        case = replace(case, admission=wake, playback_started_ns=now())
                        tail = measure(session, operator, probe, case, delay)
                    finally:
                        # Cleanup revokes this response and clears only probe buffers.
                        try:
                            recovery = session.cleanup(aid, now() + 30 * SECOND)
                            case = replace(case, recovery=recovery)
                            confirm_handback(recovery, operator)
                            require(recovery.stopped_ns is not None
                                    and case.playback_started_ns <= recovery.stopped_ns <= now())
                            # Route.stopped_ns is URL revocation. Recovery ends only
                            # after confirmed idle and fresh local verification.
                            case = replace(case, recovery=replace(recovery, stopped_ns=now()),
                                           safety=session.counters(aid))
                        finally:
                            case = replace(case, buffering=probe.buffering, detection=probe.detection,
                                           stop_requested_ns=probe.stop_requested_ns)
                            if probe.ack:
                                case = replace(case, progress=(bounds(probe.ack),))
                    incidents = list(map(int, operator.ask(
                        "Counts: unintended actions, crashes, missed mutes, residual capture frames").split()))
                    require(len(incidents) == 4 and min(incidents) >= 0)
                    totals = [a+b for a, b in zip(totals, incidents)]
                    require(not any(totals) and not any(vars(case.safety).values()))
                    case, observation = assess(operator, probe, case, observation, tail, early)
                    case = replace(case, ended_ns=now())
                    r._case(case, observation, attempts[-1].ended_ns if attempts else -1)
                except BaseException:
                    aborted = operator.aborted()
                    case = replace(case, operator_abort_ns=now() if aborted else None)
                    observation = replace(observation, result="aborted" if aborted else "failed")
                    raise
                finally:
                    attempts.append(replace(case, ended_ns=now()))
                    observations.append(observation)
        # Distinct post-matrix wake, with no playback or intent.
        require(operator.ask("Clear for final local wake and handback [arm]") == "arm")
        final = uuid4()
        try:
            operator.note("Final verification. Wait for Probe armed")
            restored = session.admit(final, now(), now()+30*SECOND)
            require(restored.attempt_id == final)
        finally:
            confirm_handback(session.cleanup(final, now()+30*SECOND), operator)
        require(not any(vars(session.counters(final)).values()) and not operator.aborted())
        complete = True
    finally:
        if not complete:
            operator.hold()
        report = c.Report(1, expected.run_id, revision, "attended" if attended else "offline",
                          "monotonic", "ns", "living-room", compatibility, tuple(attempts))
        evidence = r.Evidence(report, actual, tuple(observations), "complete" if complete else "failed",
                              *totals, complete, restored)
        publish(evidence)
    return r.score(evidence, expected)
