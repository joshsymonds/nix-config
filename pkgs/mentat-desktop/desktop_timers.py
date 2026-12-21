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
        self.active = json.loads(path.read_text()) if path.is_file() else {}

    def save(self, new):
        tmp = self.path.with_suffix(".tmp")
        tmp.write_text(json.dumps(new))
        tmp.chmod(0o600)
        tmp.replace(self.path)
        self.active = new

    def expire(self):
        now = self.clock()
        due = {k for k, (_, end) in self.active.items() if end <= now}
        if not due:
            return []
        labels = [self.active[k][0] for k in due]
        self.save({k: value for k, value in self.active.items() if k not in due})
        return labels

    def apply(self, data):
        op, key, label = data.get("operation"), data.get("timerId"), data.get("label")
        seconds, delta = data.get("seconds"), data.get("deltaSeconds")
        if label is not None and (not isinstance(label, str) or not label.strip()
                                  or not label.isprintable() or len(label) > 64):
            raise ValueError("invalid label")
        if seconds is not None and (type(seconds) is not int or not 0 < seconds <= 86400):
            raise ValueError("invalid duration")
        if delta is not None and (type(delta) is not int or not 0 < abs(delta) <= 86400):
            raise ValueError("invalid adjustment")
        now = self.clock()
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
        if op != "list":
            self.save(active)
        return [{"id": k, "label": name, "remainingSeconds": math.ceil(end - now)}
                for k, (name, end) in active.items() if end > now]
