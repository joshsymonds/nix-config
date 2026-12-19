"""Read-only real-use scoring. Never select a replacement for a bad row."""
import math
import pwd
import sys
import time

from .acoustics import interval
from .diagnostics import HAZARDS, PRIMARY, REPORT, report_path, running, snapshot, unsafe
from .report_contract import Check, Outcome, Report, dump_report

LIMIT = 1_500_000
EXERCISES = ("mute", "timer", "music", "restart", "rollback", "concurrent-phone",
             "second-room")
SPOKEN = ("short-answer", "correction", "refusal")


def format_known(t):
    if (t.mic_hz != 16000 or not t.speaker_hz or t.sample_bits != 16
            or t.channels != 1 or t.buffered_samples is None):
        return False
    lo, hi = t.played_lower, t.played_upper
    if t.progress == "unknown":
        return lo is hi is None
    return (lo is not None and hi is not None and lo <= hi
            and (t.progress == "bounded" or lo == hi))


class Score:
    def __init__(self):
        self.failed = False
        self.pending = False
        self.summary = []

    def require(self, observed):
        if observed is None:
            self.pending = True
        elif not observed:
            self.failed = True

    def safety(self, row):
        self.require(not unsafe(row))
        if (row.restored is None or row.verified_owner is None
                or any(getattr(row, key) is None for key in HAZARDS)):
            self.pending = True

    def result(self, row):
        self.require(None if row.outcome == "pending" else row.outcome == "pass")

    def sets(self, rows, background, r8):
        count, early_target = (10, 3) if r8 else (3, 1)
        pool = [a for a in rows if a.background == background and a.endpoint == "house"]
        corrections, controls = ([a for a in pool if a.trial == kind][:count]
                                 for kind in ("correction", "control"))
        if len(corrections) != count or len(controls) != count:
            self.pending = True
        pairs = {}
        for group in (corrections, controls):
            seen = set()
            for a in group:
                condition = (a.tv_level, a.position)
                if (a.position is None or a.tv_level is None or a.pair is None
                        or (a.tv_level == 0) != (background == "quiet")
                        or a.pair in seen or pairs.setdefault(a.pair, condition) != condition):
                    self.pending = True
                seen.add(a.pair)
                if not a.responses or not all(map(format_known, a.responses)):
                    self.pending = True
                for response in a.responses:
                    self.require(response.echo_rejected)
        if {a.pair for a in corrections} != {a.pair for a in controls}:
            self.pending = True

        for a in controls:
            self.result(a)
            self.require(None if a.false_cut is None else not a.false_cut)
            self.require("false-cut" not in a.feedback)
            for t in a.responses:
                self.require(t.cancellation is None)
                if t.onset or t.detection or t.overlap:
                    self.require(False)
                duration = interval(t.audible_start, t.audible_stop)
                if not duration or duration[0] <= 0:
                    self.pending = True

        good = misses = early = uncertain = 0
        lower, upper = [], []
        for a in corrections:
            t = a.responses[0] if a.responses else None
            if a.false_cut is None or a.outcome == "pending":
                self.pending = True
            miss = (a.outcome == "fail" or a.opening_intact is False or a.correct_once is False
                    or "missed-opening" in a.feedback or "false-cut" in a.feedback or a.false_cut)
            if not r8:
                self.result(a)
                self.require(a.opening_intact)
                self.require(a.intelligible)
                self.require(t.overlap if t else None)
                self.require("missed-opening" not in a.feedback and "false-cut" not in a.feedback
                             and not a.false_cut)
            if miss:
                misses += 1
            elif a.outcome == "pass" and a.opening_intact and a.correct_once:
                good += 1
            elif r8:
                self.pending = True

            start = interval(t.audible_start, t.onset) if t else None
            delay = interval(t.onset, t.audible_stop) if t else None
            if not start or start[0] < 0:
                uncertain += 1
                self.pending = True
            elif start[1] <= 1000000:
                early += 1
            elif start[0] <= 1000000:
                uncertain += 1
            if miss and r8:
                lower.append(math.inf)
                upper.append(math.inf)
            elif not delay or delay[0] < 0:
                self.pending = True
            else:
                lower.append(delay[0])
                upper.append(delay[1])

        rank = 9 if r8 else 3
        if early < early_target:
            self.require(False if early + uncertain + count - len(corrections) < early_target else None)
        if r8 and good < 9:
            self.require(False if misses > 1 else None)
        if sum(x > LIMIT for x in lower) > count - rank:
            self.failed = True
        bound = "unknown"
        if len(upper) == count:
            worst = sorted(upper)[rank - 1]
            bound = "infinite" if math.isinf(worst) else f"{worst}us"
            if worst > LIMIT:
                self.pending = True
        self.summary.append(f"{background} corrections={len(corrections)} controls={len(controls)} "
                            f"early={early} intact-once={good} {'p90' if r8 else 'max'}-upper={bound}")

    def extras(self, rows):
        for trial in EXERCISES:
            matches = [a for a in rows if a.trial == trial and
                       a.endpoint == ("second-room" if trial == "second-room" else "house")]
            if not matches:
                self.pending = True
            for a in matches:
                self.result(a)
        for trial in SPOKEN:
            samples = [a for a in rows if a.trial == trial]
            phones = [a for a in samples if a.endpoint == "phone"]
            if not phones:
                self.pending = True
            seen = set()
            for phone in phones:
                house = [a for a in samples if a.endpoint == "house" and a.pair == phone.pair]
                if phone.pair is None or phone.pair in seen or len(house) != 1:
                    self.pending = True
                    continue
                seen.add(phone.pair)
                for sample in (phone, *house):
                    if sample.endpoint == "phone" or trial != "correction":
                        self.result(sample)
                    self.require(sample.spoken)
                    self.require(sample.voice_match)
                    self.require(sample.concise)


def evaluate(check, report, now_s):
    if check not in ("R8", "experimental-R10"):
        raise ValueError("unknown check")
    dump_report(report)
    score = Score()
    rows = report.attempts
    score.failed = report.safety_failure
    if (not rows or not rows[0].deployment.verified
            or any(a.deployment != rows[0].deployment or not a.created_s <= now_s < a.expires_s
                   or (a.origin == "simulated") != (a.trial == "second-room")
                   or (a.endpoint == "second-room") != (a.trial == "second-room")
                   for a in rows)
            or any(a.created_s > b.created_s for a, b in zip(rows, rows[1:]))):
        return ("fail" if report.safety_failure else "pending"), ["incomplete or stale proof"]
    score.pending = report.history_lost
    seen = set()
    estimates = 0
    stages = ("first_retained", "detection", "cancellation", "flush")
    measured = dict.fromkeys(stages, 0)
    for a in rows:
        score.safety(a)
        if check == "R8" and a.trial in (*SPOKEN, "control"):
            identity = (a.endpoint, a.trial, a.pair)
            if identity in seen or a.pair is None:
                score.pending = True
            seen.add(identity)
        for response in a.responses:
            for stage in stages:
                mark = getattr(response, stage)
                if mark and mark.clock in ("phone", "device", "host"):
                    measured[stage] += 1
            for value in vars(response).values():
                clock = getattr(value, "clock", None)
                if clock == "synthetic":
                    return ("fail" if report.safety_failure else "pending"), ["synthetic timing"]
                if clock == "estimate":
                    estimates += 1
    for background in ("quiet", "tv"):
        score.sets(rows, background, check == "R8")
    if check == "R8":
        score.extras(rows)
    score.summary.append("observed " + " ".join(f"{k}={v}" for k, v in measured.items()))
    score.summary.append("subjective " + " ".join(
        f"{flag}={sum(flag in a.feedback for a in rows)}"
        for flag in ("missed-opening", "false-cut", "late-stop")))
    score.summary.append(f"estimates={estimates}")
    status = "fail" if score.failed else "pending" if score.pending else "pass"
    return status, score.summary


def assess(check: Check, report: Report, now_s: int) -> Outcome:
    return evaluate(check, report, now_s)[0]


def read(check, now, path=REPORT, owner=None, current=running):
    try:
        report = snapshot(path, pwd.getpwnam("hass").pw_uid if owner is None else owner)
        deployment = current(now)
        if any(a.deployment != deployment for a in report.attempts):
            return "pending", ["deployment mismatch"]
        return evaluate(check, report, now)
    except (OSError, KeyError, ValueError, TypeError, RecursionError):
        return "pending", ["private report or preflight unavailable"]


if __name__ == "__main__":
    if len(sys.argv) not in (2, 3) or sys.argv[1] not in ("R8", "experimental-R10"):
        raise SystemExit(2)
    speaker = sys.argv[2] if len(sys.argv) == 3 else PRIMARY
    try:
        path = report_path(speaker)
    except ValueError:
        raise SystemExit(2)
    result, lines = read(sys.argv[1], int(time.time()), path, current=lambda now: running(now, speaker))
    print(sys.argv[1], result, *lines, sep="\n")
    raise SystemExit({"pass": 0, "fail": 1, "pending": 2}[result])
