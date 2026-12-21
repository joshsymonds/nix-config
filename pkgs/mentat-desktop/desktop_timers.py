"""A private, local alarm queue. The timer channel never carries phone commands."""
import json
import math
from pathlib import Path
import time
import uuid


class Timers:
    def __init__(self, path: Path, clock=time.time):
        self.path = path
        self.clock = clock
        state = json.loads(path.read_text()) if path.is_file() else {}
        # Older queues stored just the map of timer IDs to labels and deadlines.
        self.active = state.get("active", state)
        self.receipts = state.get("receipts", {})

    def save(self, active, now, command_id=None, receipt=None):
        # A command can be redelivered until its deadline, even after the alarm fires.
        receipts = {key: entry for key, entry in self.receipts.items()
                    if entry["expires_at"] is None or entry["expires_at"] > now}
        if command_id is not None:
            receipts[command_id] = receipt
        tmp = self.path.with_suffix(".tmp")
        tmp.write_text(json.dumps({"active": active, "receipts": receipts}))
        tmp.chmod(0o600)
        tmp.replace(self.path)
        self.active = active
        self.receipts = receipts

    def expire(self):
        now = self.clock()
        due = {k for k, (_, end) in self.active.items() if end <= now}
        if not due:
            return []
        labels = [self.active[k][0] for k in due]
        self.save({k: value for k, value in self.active.items() if k not in due}, now)
        return labels

    def apply(self, data, *, expires_at=None):
        now = self.clock()
        if expires_at is not None and expires_at <= now:
            raise ValueError("expired")
        command_id = data.get("id")
        if "id" in data and (not isinstance(command_id, str) or not command_id.strip()):
            raise ValueError("invalid command id")
        if command_id in self.receipts:
            return self.receipts[command_id]["reply"]

        op, key, label = data.get("operation"), data.get("timerId"), data.get("label")
        seconds, delta = data.get("seconds"), data.get("deltaSeconds")
        if label is not None and (not isinstance(label, str) or not label.strip()
                                  or not label.isprintable() or len(label) > 64):
            raise ValueError("invalid label")
        if seconds is not None and (type(seconds) is not int or not 0 < seconds <= 86400):
            raise ValueError("invalid duration")
        if delta is not None and (type(delta) is not int or not 0 < abs(delta) <= 86400):
            raise ValueError("invalid adjustment")
        active = dict(self.active)
        if op == "start":
            if len(active) >= 12 or key or not seconds or delta:
                raise ValueError("cannot start timer")
            active[uuid.uuid4().hex] = (label or "", now + seconds)
        elif op in ("cancel", "update"):
            matches = [k for k, (name, end) in active.items() if end > now
                       and (key is None or k == key) and (not label or label.casefold() == name.casefold())]
            if len(matches) != 1:
                raise ValueError("timer not uniquely identified")
            selected = matches[0]
            name, end = active.pop(selected)
            if op == "update":
                if bool(seconds) == bool(delta):
                    raise ValueError("missing or ambiguous adjustment")
                end = now + seconds if seconds else end + delta
                if not 0 < end - now <= 86400:
                    raise ValueError("invalid total duration")
                active[selected] = (name, end)
            elif seconds or delta:
                raise ValueError("unexpected duration")
        elif op != "list" or any((seconds, delta, key, label)):
            raise ValueError("invalid request")
        reply = [{"id": k, "label": name, "remainingSeconds": math.ceil(end - now)}
                 for k, (name, end) in active.items() if end > now]
        if op != "list":
            self.save(active, now, command_id, {"expires_at": expires_at, "reply": reply})
        return reply
