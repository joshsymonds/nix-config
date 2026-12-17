"""Bootstrap private local state and connect only the Criterion instances."""
import base64
import hashlib
import json
import os
from pathlib import Path
import pwd
import secrets
import subprocess
import sys
import tempfile
import urllib.request
import xml.etree.ElementTree as ET

STATE = Path("/var/lib/criterion")
PASSWORD = STATE / "password"
INDEXERS = Path("/var/lib/criterion-indexers")
QB = Path("/var/lib/criterion-downloads/qBittorrent")
STASH = Path("/var/lib/stash")


def seed(path, owner, contents):
    """Only initialize missing files. Never replace existing application state."""
    if path.exists():
        return
    user = pwd.getpwnam(owner)
    with tempfile.NamedTemporaryFile(mode="w", dir=path.parent, delete=False) as f:
        f.write(contents + "\n")
        os.fchown(f.fileno(), user.pw_uid, user.pw_gid)
    os.replace(f.name, path)


def setup(domain, mkpasswd):
    os.umask(0o077)
    seed(PASSWORD, "root", secrets.token_urlsafe(24))
    password = PASSWORD.read_bytes().strip()
    if not (STATE / "caddy.env").exists():
        hashed = subprocess.check_output(
            [mkpasswd, "-m", "bcrypt", "-R", "10", "-s"], input=password + b"\n"
        ).decode().strip()
        seed(STATE / "caddy.env", "root", "CRITERION_HASH=" + hashed)

    for directory, owner in [(STASH, "stash"), (INDEXERS, "criterion-indexers"),
                             (QB.parent, "joshsymonds"), (QB, "joshsymonds")]:
        directory.mkdir(exist_ok=True)
        user = pwd.getpwnam(owner)
        fd = os.open(directory, os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            os.fchown(fd, user.pw_uid, user.pw_gid)
            os.fchmod(fd, 0o700)
        finally:
            os.close(fd)

    for name in ("jwt", "session"):
        seed(STASH / ("criterion-" + name), "stash", secrets.token_hex(32))

    # External authentication is provided by Caddy. Never inherit the
    # household instance's config, DB, application sync or API key.
    seed(INDEXERS / "config.xml", "criterion-indexers", f"""<Config>
  <BindAddress>127.0.0.1</BindAddress>
  <Port>19696</Port>
  <UrlBase>/indexers</UrlBase>
  <ApiKey>{secrets.token_hex(16)}</ApiKey>
  <AuthenticationMethod>External</AuthenticationMethod>
  <LaunchBrowser>False</LaunchBrowser>
  <AllowedHosts>{domain}</AllowedHosts>
  <InstanceName>Criterion</InstanceName>
  <AnalyticsEnabled>False</AnalyticsEnabled>
</Config>""")

    salt = secrets.token_bytes(16)
    digest = hashlib.pbkdf2_hmac("sha512", password, salt, 100000)
    key = ":".join(base64.b64encode(v).decode() for v in (salt, digest))
    seed(QB / "qBittorrent.conf", "joshsymonds", rf"""[LegalNotice]
Accepted=true

[Meta]
MigrationVersion=12

[BitTorrent]
Session\Interface=tun0
Session\InterfaceName=tun0
Session\Port=16891
Session\DefaultSavePath=/library
Session\TempPath=/incomplete
Session\TempPathEnabled=true
Session\DisableAutoTMMByDefault=true
Session\DHTEnabled=false
Session\PeXEnabled=false
Session\LSDEnabled=false

[Network]
PortForwardingEnabled=false

[WebUI]
Address=127.0.0.1
Port=18091
ServerDomains={domain};127.0.0.1;localhost
Username=criterion
Password_PBKDF2="@ByteArray({key})"
LocalHostAuth=true""")


def request(url, data=None, headers=None):
    payload = None if data is None else json.dumps(data).encode()
    req = urllib.request.Request(url, payload, headers or {})
    req.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(req, timeout=15) as response:
        return json.load(response)


def connect():
    key = ET.parse(INDEXERS / "config.xml").findtext("ApiKey")
    url = "http://127.0.0.1:19696/indexers/api/v1/downloadclient"
    headers = {"X-Api-Key": key}
    if request(url, headers=headers):
        return
    templates = request(url + "/schema", headers=headers)
    client = next(c for c in templates if c["implementation"].lower() == "qbittorrent")
    client.update(enable=True, name="Criterion")
    settings = dict(host="127.0.0.1", port=18091, username="criterion",
                    password=PASSWORD.read_text().strip(), category="criterion")
    for field in client["fields"]:
        if field["name"] in settings:
            field["value"] = settings[field["name"]]
    request(url, client, headers)


def scan():
    result = request("http://127.0.0.1:19999/graphql", {
        "query": "mutation { metadataScan(input: {}) }"
    })
    if not result.get("data", {}).get("metadataScan"):
        raise RuntimeError("Stash rejected the library scan")


if __name__ == "__main__":
    {"setup": setup, "connect": connect, "scan": scan}[sys.argv[1]](*sys.argv[2:])
