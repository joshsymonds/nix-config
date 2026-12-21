"""Create a fresh private registry. Existing directories are never reused."""

import argparse
import json
import secrets
from pathlib import Path


def provision(directory: Path) -> None:
    directory.mkdir(mode=0o700)
    registry = [
        dict(id=owner + "-phone", kind="phone", owner=owner, token=secrets.token_hex(32))
        for owner in ("josh", "justin")
    ]
    satellite = secrets.token_hex(32)
    registry.append(dict(id="ha", kind="satellite", owner="household", token=satellite))
    for name, content in (
        ("devices.json", json.dumps(registry, indent=2)),
        ("satellite.key", satellite),
        ("worker.key", secrets.token_hex(32)),
    ):
        path = directory / name
        path.touch(mode=0o600, exist_ok=False)
        path.write_text(content + "\n", encoding="ascii")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, help="new directory in a trusted parent")
    provision(parser.parse_args().directory)
