"""Open a private .torrent with a preconfigured remote qBittorrent Web UI."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import urlsplit

from fastbencode import bdecode, bencode
import requests


class Rejected(Exception):
    pass


def validate(data, host):
    meta = bdecode(data)
    info = meta[b"info"]
    if bencode(meta) != data or info.get(b"private") != 1:
        raise Rejected("Expected a private torrent.")
    trackers = [meta[b"announce"]]
    for tier in meta.get(b"announce-list", []):
        trackers.extend(tier)
    for tracker in trackers:
        url = urlsplit(tracker.decode("ascii"))
        if url.scheme not in ("https", "http") or url.hostname != host or url.username:
            raise Rejected("This tracker is not configured for handoff.")
    if any(meta.get(k) for k in (b"url-list", b"httpseeds", b"nodes")):
        raise Rejected("Additional download sources are not supported.")
    return hashlib.sha1(bencode(info)).hexdigest()


def submit(path, config):
    limit = 16 * 1024 * 1024
    if not path.is_file() or path.is_symlink():
        raise Rejected("Select a local torrent file.")
    with path.open("rb") as f:
        data = f.read(limit + 1)
    if not data or len(data) > limit:
        raise Rejected("Torrent file is empty or too large.")
    digest = validate(data, config["tracker"])
    base = config["webui"].rstrip("/") + "/"
    url = urlsplit(base)
    if url.scheme != "https" or not url.hostname or url.username or url.query or url.fragment:
        raise Rejected("Check the HTTPS destination.")

    # Never forward tracker data to a redirect or an environment proxy.
    with requests.Session() as session:
        session.trust_env = False
        session.headers.update({"Origin": "https://" + url.netloc, "Referer": base})

        def api(method, endpoint, **kwargs):
            response = session.request(
                method, base + "api/v2/torrents/" + endpoint,
                timeout=(5, 30), allow_redirects=False, **kwargs
            )
            if response.status_code != 200:
                raise Rejected("The download server rejected the request.")
            return response.json()

        existing = api("GET", "info", params={"hashes": digest})
        if not isinstance(existing, list):
            raise Rejected("Unexpected response from the download server.")
        if existing:
            return "Already in the download queue."
        result = api("POST", "add", files={
            "torrents": ("upload.torrent", data, "application/x-bittorrent")
        }, data={"category": config["category"], "autoTMM": "false"})
        if result.get("success_count") != 1:
            raise Rejected("The download server did not confirm the transfer.")
        return "Added to the download queue."


def main():
    try:
        if len(sys.argv) != 2:
            raise Rejected("Open one torrent file at a time.")
        root = Path(os.getenv("XDG_CONFIG_HOME") or Path.home() / ".config")
        config = json.loads((root / "torrent-handoff/config.json").read_text())
        message = submit(Path(sys.argv[1]), config)
        status = 0
    except Rejected as exc:
        message, status = str(exc), 1
    except requests.RequestException:
        message, status = "Check the connection and download queue.", 1
    except Exception:
        # File names and tracker URLs may contain private information.
        message, status = "Check the torrent file and handoff configuration.", 1

    print(message)
    subprocess.run(["notify-send", "Torrent handoff", message], check=False)
    return status


if __name__ == "__main__":
    sys.exit(main())
