"""One private snapshot per speaker. Serialize read/modify/replace across HA and expiry."""
from contextlib import contextmanager
from dataclasses import asdict, replace
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import time

from .report_contract import (Deployment, MAX_ATTEMPTS, MAX_BYTES, RETENTION,
                              Attempt, Measurement, Report, Timing, dump_report, load_report,
                              _parse, _unique, HAZARDS, hazard, recoverable)

REPORT = Path("/var/lib/living-room-voice/report.json")
CURRENT = Path("/run/living-room-voice-deployment.json")
SYSTEM = Path("/run/current-system")
REVISIONS = Path("/etc/living-room-voice-revisions")


PRIMARY = "living-room"


def report_path(speaker):
    # Keep the original history, including its handback failure latch.
    if type(speaker) is not str or not re.fullmatch("[a-z0-9]+(?:-[a-z0-9]+)*", speaker):
        raise ValueError("invalid speaker name")
    return REPORT if speaker == PRIMARY else REPORT.with_name(f"report-{speaker}.json")


CONDITIONS = {"background", "trial", "pair", "position", "tv_level"}
REVIEW = (*HAZARDS, "spoken", "concise", "voice_match", "opening_intact",
          "correct_once", "intelligible", "false_cut", "verified_owner", "restored")


def unsafe(row):
    return hazard(row) or row.restored is False


def permitted(report, deployment, rehearsed):
    return not report.safety_failure or (rehearsed and deployment.verified
                                         and report.rearm_device == deployment.device_digest)


def read_private(path, owner):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as file:
        info = os.fstat(file.fileno())
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != owner
                or info.st_mode & 0o077 or info.st_nlink != 1 or info.st_size > MAX_BYTES):
            raise PermissionError("private file required")
        data = file.read(MAX_BYTES + 1)
        if len(data) > MAX_BYTES:
            raise ValueError("oversize snapshot")
        return data


def _write(path, data):
    temporary = path.with_suffix(".new")
    temporary.unlink(missing_ok=True)
    try:
        with os.fdopen(os.open(temporary, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "wb") as out:
            out.write(data)
            out.flush()
            os.fsync(out.fileno())
        os.replace(temporary, path)
    finally:
        temporary.unlink(missing_ok=True)


def deployment(config_commit, mentat_commit, *, config, device, endpoints, style,
               firmware, project, ha, api, voice):
    """Digest independent effective, non-secret projections at the preflight boundary."""
    def digest(values):
        if not isinstance(values, dict) or not values or None in values.values():
            raise ValueError("missing deployment observation")
        data = json.dumps(values, sort_keys=True, separators=(",", ":"), allow_nan=False)
        return hashlib.sha256(data.encode()).hexdigest()

    value = Deployment(1, config_commit, mentat_commit, digest(config), digest(device),
                       digest(endpoints), digest(style), firmware, project, ha, api, voice, True)
    return _current_deployment(asdict(value))


def _current_deployment(fields):
    deployment = _parse(Deployment, fields)
    if deployment.project != "26.11.0-3":
        raise ValueError("obsolete voice firmware")
    return deployment


def revisions(deployment):
    installed = REVISIONS.read_text().splitlines()
    if installed != [deployment.config_commit, deployment.mentat_commit]:
        raise PermissionError("running revisions changed")


def deployments(values):
    if type(values) is not dict or not values:
        raise ValueError("missing speaker observations")
    result = {}
    seen = set()
    for name, fields in values.items():
        report_path(name)
        observed = _current_deployment(fields)
        revisions(observed)
        if not observed.verified or observed.device_digest in seen:
            raise PermissionError("ambiguous deployment")
        seen.add(observed.device_digest)
        result[name] = observed
    return result


def publish(expected: dict[str, Deployment], observed: dict[str, Deployment]):
    """Replace the entire generation at once. Never mix new and old rooms."""
    CURRENT.unlink(missing_ok=True)
    if expected != observed:
        raise PermissionError("deployment mismatch")
    values = {name: asdict(row) for name, row in observed.items()}
    deployments(values)
    _write(CURRENT, json.dumps([int(time.time()), str(SYSTEM.resolve(strict=True)), values]).encode())


def running_all(now):
    stamp, system, values = json.loads(read_private(CURRENT, 0), object_pairs_hook=_unique)
    if (type(stamp) is not int or not 0 <= now - stamp <= 300
            or system != str(SYSTEM.resolve(strict=True))):
        raise ValueError("refresh preflight")
    return deployments(values)


def running(now, speaker=PRIMARY):
    return running_all(now)[speaker]


@contextmanager
def directory(path, owner, write=False):
    fd = os.open(path.parent, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        info = os.fstat(fd)
        if info.st_uid != owner or info.st_mode & 0o077:
            raise PermissionError("private directory required")
        fcntl.flock(fd, fcntl.LOCK_EX if write else fcntl.LOCK_SH)
        yield fd
    finally:
        os.close(fd)


def snapshot(path, owner):
    with directory(path, owner):
        return load_report(read_private(path, owner))


def trim(report, now):
    # Remove the whole prefix through the last gap, even for shorter TTLs.
    cut = max((i + 1 for i, a in enumerate(report.attempts) if a.expires_s <= now),
              default=0)
    return replace(report, attempts=report.attempts[cut:],
                   history_lost=report.history_lost or bool(cut))


class Store:
    def __init__(self, path, clock):
        self.path = path
        self.clock = clock

    def _change(self, update, now=None):
        owner = os.geteuid()
        self.path.parent.mkdir(mode=0o700, exist_ok=True)
        with directory(self.path, owner, True) as fd:
            self.path.with_suffix(".new").unlink(missing_ok=True)
            try:
                old = load_report(read_private(self.path, owner))
            except FileNotFoundError:
                old = Report(1, (), 0, False, False)
            now = self.clock() if now is None else now
            report = update(trim(old, now), now)
            if old != report:
                # Evict oldest first if many long interactions hit the byte cap.
                while len(json.dumps(asdict(report), separators=(",", ":"))) > MAX_BYTES:
                    report = replace(report, attempts=report.attempts[1:], history_lost=True)
                _write(self.path, dump_report(report))
                os.fsync(fd)
            return report

    def expire(self, now_s):
        self._change(lambda report, now: report, now_s)

    def cleanup(self):
        self.expire(2**53)

    @staticmethod
    def _append(report, row, now, *, rehearsed=False):
        if not permitted(report, row.deployment, rehearsed):
            raise PermissionError("unsafe trial stopped")
        if (row.sequence != report.high_water + 1 or not row.created_s <= now < row.expires_s
                or report.attempts and row.created_s < report.attempts[-1].created_s):
            raise ValueError("stale attempt")
        rows = report.attempts + (row,)
        return Report(1, rows[-MAX_ATTEMPTS:], row.sequence,
                      report.history_lost or len(rows) > MAX_ATTEMPTS,
                      report.safety_failure or unsafe(row), report.rearm_device)

    def record(self, attempt):
        self._change(lambda report, now: self._append(report, attempt, now))

    def begin(self, deployment, origin, endpoint, background, trial, **conditions):
        if conditions.keys() - {"tv_level", "position", "pair"}:
            raise ValueError("unknown trial condition")

        def start(report, now):
            row = Attempt(report.high_water + 1, now, now + RETENTION, deployment,
                          origin, endpoint, background, trial, "pending", (), **conditions)
            return self._append(report, row, now)
        return self._change(start).high_water

    def after_rehearsal(self, deployment):
        """Only for normal service after a fresh, verified local handback."""
        def start(report, now):
            row = Attempt(report.high_water + 1, now, now + RETENTION, deployment,
                          "real", "house", "unknown", "unclassified", "pending", ())
            return self._append(report, row, now, rehearsed=True)
        return self._change(start).high_water

    def _edit(self, sequence, change):
        def edit(report, now):
            rows = list(report.attempts)
            index = sequence - report.high_water + len(rows) - 1
            if type(sequence) is not int or not 0 <= index < len(rows):
                raise ValueError("unknown attempt")
            rows[index] = change(rows[index])
            row = rows[index]
            device = report.rearm_device
            if unsafe(row):
                eligible = recoverable(row) and permitted(report, row.deployment, True)
                device = row.deployment.device_digest if eligible else None
            return replace(report, attempts=tuple(rows), rearm_device=device,
                           safety_failure=report.safety_failure or unsafe(row))
        self._change(edit)

    def feedback(self, sequence, event):
        if event not in ("missed-opening", "false-cut", "late-stop"):
            raise ValueError("unknown feedback")
        self._edit(sequence, lambda row: replace(row, feedback=row.feedback + (event,)))

    def review(self, sequence, **observations):
        def apply(row):
            conditions = observations.keys() & CONDITIONS
            if conditions:
                if (conditions != CONDITIONS or not row.deployment.verified
                        or row.origin != "real" or row.endpoint != "house"
                        or row.background != "unknown" or row.trial != "unclassified"
                        or any(v is not None for v in (row.pair, row.position, row.tv_level))):
                    raise ValueError("incomplete or ineligible classification")
                pair, level = observations["pair"], observations["tv_level"]
                background = observations["background"]
                if (background not in ("quiet", "tv")
                        or observations["trial"] not in ("correction", "control")
                        or observations["position"] not in ("near", "seat", "far")
                        or type(pair) is not int or pair <= 0
                        or type(level) is not int or level < 0
                        or (level == 0) != (background == "quiet")):
                    raise ValueError("invalid trial conditions")
            for field, value in observations.items():
                if field in conditions:
                    continue
                if field == "outcome" and (row.outcome == "pending" or value == "fail"):
                    continue
                if (field not in REVIEW or type(value) is not bool
                        or getattr(row, field) is not None and
                        not (field in HAZARDS and value or field in ("restored", "verified_owner") and not value)):
                    raise ValueError("invalid or repeated review")
            return replace(row, **observations)
        self._edit(sequence, apply)

    def timing(self, sequence, response, **values):
        def apply(row):
            rows = row.responses
            index = next((i for i, t in enumerate(rows) if t.response == response), len(rows))
            current = rows[index] if index < len(rows) else Timing(response)
            for name in values:
                if (name not in Timing.__annotations__ or name == "response"
                        or getattr(current, name) != getattr(Timing(response), name)):
                    raise ValueError("duplicate measurement")
            prefix = rows[:index]
            return replace(row, responses=prefix + (replace(current, **values),) + rows[index + 1:])
        self._edit(sequence, apply)


class Events:
    """One opt-in. Call in order on a private serial executor outside HA's loop."""

    def __init__(self, store, sequence, interaction, monotonic_us):
        self.store = store
        self.sequence = sequence
        self.interaction = interaction
        self.clock = monotonic_us
        self.epoch = monotonic_us()
        self.ids = {}
        self.rates = {}
        self.mic = None

    @classmethod
    def start(cls, *, opted_in, deployment, interaction, background, trial, **conditions):
        """Reserve the row before the first frame, including aborted interactions."""
        store = collector(opted_in=opted_in)
        sequence = store.begin(deployment, "real", "house", background, trial, **conditions)
        return cls(store, sequence, interaction, lambda: time.monotonic_ns() // 1000)

    def feedback(self, event):
        self.store.feedback(self.sequence, event)

    def acoustic(self, response, **brackets):
        from .acoustics import observe
        number = self.ids[response]
        t = observe(Timing(number), **brackets)
        self.store.timing(self.sequence, number, onset=t.onset,
                          audible_start=t.audible_start, audible_stop=t.audible_stop)

    def event(self, message):
        from .contract import Allocated, Cancel, Mic, Progress, Speaker

        if message.interaction_id != self.interaction:
            raise ValueError("foreign interaction")
        if isinstance(message, Mic):
            if self.mic is None:
                self.mic = message.rate_hz
            elif self.mic != message.rate_hz:
                raise ValueError("microphone format changed")
            return
        if not isinstance(message, (Allocated, Speaker, Cancel, Progress)):
            raise ValueError("unexpected diagnostic event")
        key = message.response_id
        if isinstance(message, Allocated):
            if key in self.ids:
                raise ValueError("duplicate allocation")
            self.ids[key] = len(self.ids) + 1
            self.store.timing(self.sequence, self.ids[key], mic_hz=self.mic)
            return
        if key not in self.ids:
            raise ValueError("unknown response")
        number = self.ids[key]
        if isinstance(message, Speaker):
            if key in self.rates:
                if self.rates[key] != message.rate_hz:
                    raise ValueError("speaker format changed")
                return
            self.rates[key] = message.rate_hz
            self.store.timing(self.sequence, number, speaker_hz=message.rate_hz,
                              sample_bits=16, channels=1)
        elif isinstance(message, Cancel):
            self.store.timing(self.sequence, number, cancellation=self.stamp())
        elif isinstance(message, Progress):
            played = message.played_samples
            self.store.timing(self.sequence, number, flush=self.stamp(),
                              played_lower=played, played_upper=played,
                              progress="confirmed" if played is not None else "unknown")

    def finish(self, *, stop, **observations):
        """Persist safety state even if release fails. Fence before further work."""
        try:
            self.store.review(self.sequence, **observations)
        except Exception:
            stop()
            raise
        if (observations.get("restored") is not True or observations.get("verified_owner") is not True
                or any(observations.get(key) is not False for key in HAZARDS)):
            stop()

    def stamp(self):
        return Measurement(self.clock() - self.epoch, "host", 1, None)


def collector(*, opted_in=False, speaker=PRIMARY):
    if opted_in is not True:
        raise PermissionError("collection disabled")
    return Store(report_path(speaker), lambda: int(time.time()))


# Only the non-secret projection goes to HA. The reader always requires
# its own fresh root observation, even after HA has recorded a trial.
READY = Path("/run/living-room-voice-ready.json")


def authorize():
    import grp
    observed = running_all(int(time.time()))
    values = {name: asdict(row) for name, row in observed.items()}
    _write(READY, json.dumps([str(SYSTEM.resolve(strict=True)), values]).encode())
    os.chown(READY, -1, grp.getgrnam("voice-ha").gr_gid)
    READY.chmod(0o640)


def ready_record(binding, *, persistent):
    system, values = json.loads(READY.read_bytes(), object_pairs_hook=_unique)
    device = dict(satellite=binding.satellite, device=binding.device, area=binding.area)
    digest = hashlib.sha256(json.dumps(device, sort_keys=True, separators=(",", ":")).encode())
    records = deployments(values)
    matches = [name for name, row in records.items() if row.device_digest == digest.hexdigest()]
    if system != str(SYSTEM.resolve(strict=True)) or len(matches) != 1:
        raise PermissionError("unverified generation")
    speaker, = matches
    observed = records[speaker]
    try:
        report = snapshot(report_path(speaker), os.geteuid())
    except FileNotFoundError:
        pass
    else:
        if not permitted(report, observed, persistent):
            raise PermissionError("unsafe trial stopped")
    return speaker, observed


def check_ready(binding, *, persistent=False):
    return ready_record(binding, persistent=persistent)[1]


def begin_trial(binding, *, rehearsed=False):
    speaker, observed = ready_record(binding, persistent=rehearsed)
    store = collector(opted_in=True, speaker=speaker)
    if rehearsed:
        return store, store.after_rehearsal(observed)
    return store, store.begin(observed, "real", "house", "unknown", "unclassified")


def expire_reports(*, cleanup=False):
    # Include retired speakers. No inventory or fresh preflight is required
    # to remove expired observations, even after rollback.
    failed = False
    for path in (REPORT, *REPORT.parent.glob("report-*.json")):
        if not path.exists() and not path.is_symlink():
            continue
        try:
            store = Store(path, lambda: int(time.time()))
            if cleanup:
                store.cleanup()
            else:
                store.expire(store.clock() + 62)
        except (OSError, ValueError, TypeError):
            failed = True
    if failed:
        raise ValueError("one or more reports could not be expired")


if __name__ == "__main__":
    import sys
    if sys.argv[1:] not in (["expire"], ["cleanup"]):
        raise SystemExit(2)
    expire_reports(cleanup=sys.argv[1] == "cleanup")
