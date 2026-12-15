"""Root-only preparation. Never source the phone environment in a shell."""
import os
from pathlib import Path
import re
import secrets
import tempfile

ROOT = Path("/run/living-room-keys")
PHONE = Path("/run/agenix/livekit-keys")
VOICE = Path("/run/agenix/mentat-voice-env")


def field(data, name):
    values = [line.split("=", 1)[1].strip() for line in data.splitlines()
              if line.strip().startswith(name + "=")]
    value, = values
    if value[:1] in ("'", '"') and value[-1] == value[0]:
        value = value[1:-1]
    if (not re.fullmatch(r"[a-zA-Z0-9_+./=-]{8,512}", value)
            or re.search("replace|placeholder|change.?me|example|dummy|your.?key", value, re.I)
            or (name != "LIVEKIT_API_KEY" and len(value) < 16)
            or len(set(value)) < 6):
        raise ValueError("unavailable credential")
    return value


def install(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as f:
        f.write(data)
        os.fchmod(f.fileno(), 0o400)
    os.replace(f.name, path)


def prepare(root, phone, voice):
    # Install a byte-for-byte fallback before any experimental dependency.
    original = phone.read_bytes()
    install(root / "keys", original)
    names = ("house-key", "house-secret", "elevenlabs-key")
    for name in names:
        (root / name).unlink(missing_ok=True)
    try:
        env = voice.read_text()
        speech = field(env, "ELEVENLABS_API_KEY")
        key = field(env, "LIVEKIT_API_KEY")
        secret = field(env, "LIVEKIT_API_SECRET")
        if not re.fullmatch(rb"[\w-]+:[ \t]+[\w+./=-]+\s*", original):
            return False
        if original.decode().split() != [key + ":", secret]:
            return False
        house = "house_" + secrets.token_hex(16)
        signing = secrets.token_hex(32)
        if house == key or signing == secret or speech in (key, secret):
            return False
        for name, value in zip(names, (house, signing, speech), strict=True):
            install(root / name, value.encode())
        install(root / "keys", original.rstrip() + f"\n{house}: {signing}\n".encode())
        return True
    except (ValueError, OSError):
        for name in names:
            (root / name).unlink(missing_ok=True)
        return False


if __name__ == "__main__":
    if not prepare(ROOT, PHONE, VOICE):
        print("Household credentials unavailable. Retaining phone map.")
