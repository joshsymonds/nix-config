"""One account snapshot before a nonempty export. No audio requests."""
from contextlib import closing
from datetime import UTC, datetime
import http.client
import json
import os
from pathlib import Path
import sqlite3
import sys
import time

FIELDS = ("character_count", "character_limit", "next_character_count_reset_unix",
          "max_character_limit_extension", "max_credit_limit_extension")


def fetch():
    key = (Path(os.environ["CREDENTIALS_DIRECTORY"]) / "elevenlabs-key").read_text().strip()
    with closing(http.client.HTTPSConnection("api.elevenlabs.io", timeout=5)) as conn:
        conn.request("GET", "/v1/user/subscription", headers={"xi-api-key": key})
        response = conn.getresponse()
        if response.status != 200:
            raise ValueError
        body = response.read(1048577)
        if len(body) > 1048576:
            raise ValueError
        return json.loads(body)


def snapshot(db):
    with closing(db.execute("SELECT 1 FROM events WHERE archived IS NULL LIMIT 1")) as rows:
        if not rows.fetchone():
            return
    try:
        data = fetch()
        metrics = {name: data[name] for name in FIELDS
                   if type(data.get(name)) is int and 0 <= data[name] < 2**53}
        if not {"character_count", "character_limit"} <= metrics.keys():
            raise ValueError
        outcome = "ok"
    except Exception:
        metrics, outcome = {}, "unavailable"
    payload = json.dumps(dict(session="account-elevenlabs", event="account.quota",
                              at=datetime.now(UTC).isoformat(timespec="milliseconds").replace("+00:00", "Z"),
                              outcome=outcome, metrics=metrics), separators=(",", ":"))
    with db:
        db.execute("INSERT INTO events(received,payload) VALUES(?,?)", (int(time.time()), payload))


if __name__ == "__main__":
    try:
        with closing(sqlite3.connect("file:/var/lib/mentat-history/history.db?mode=rw", uri=True)) as db:
            snapshot(db)
    except Exception:
        sys.exit("Voice quota snapshot unavailable")
