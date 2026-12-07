#!/usr/bin/env nix-shell
#!nix-shell -i python3 -p "python3.withPackages (ps: with ps; [ jinja2 packaging ])" -p alejandra
"""
Regenerate providers.nix from the provider manifests of the packaged Music Assistant source.

Adapted from nixpkgs' pkgs/by-name/mu/music-assistant/update-providers.py for this flake:
packages resolve against this flake's nixpkgs with its default overlay (aliases off), and the
manifests are read from the package's own `src`, so they always match what gets built.
Run from anywhere inside the repository: ./pkgs/music-assistant/update-providers.py
"""

import json
import re
import subprocess
import sys
import tempfile
from dataclasses import dataclass, field
from pathlib import Path
from typing import Final

from jinja2 import Environment
from packaging.requirements import Requirement

TEMPLATE = """# Do not edit manually, run ./update-providers.py

{
  version = "{{ version }}";
  builtins = [
{%- for builtin in builtins | sort %}
    "{{ builtin }}"
{%- endfor %}
  ];
  providers = {
{%- for provider in providers | sort(attribute='domain') %}
    {{ provider.domain }} = {% if provider.available %}ps: with ps;{% else %}ps:{% endif %} [
{%- for requirement in provider.available | sort %}
    {{ requirement }}
{%- endfor %}
    ]
{%- for requirement in provider.extra_list_deps | sort %}
    ++ {{ requirement }}
{%- endfor %}
;{% if provider.missing %} # missing {{ ", ".join(provider.missing) }}{% endif %}
{%- endfor %}
  };
}

"""

ROOT: Final = (
    subprocess.check_output(["git", "rev-parse", "--show-toplevel"]).decode().strip()
)
OUTPATH: Final = Path(__file__).resolve().parent / "providers.nix"

# This flake's nixpkgs with its overlay, so `music-assistant` is pkgs/music-assistant.
# Aliases are off so an alias can't shadow (or double-match) a real attribute.
PKGS_EXPR: Final = f"""
{{ ... }}:
let
  flake = builtins.getFlake "{ROOT}";
in
import flake.inputs.nixpkgs {{
  system = builtins.currentSystem;
  overlays = [ flake.overlays.default ];
  config = {{
    allowAliases = false;
    allowUnfree = true;
  }};
}}
"""

PACKAGE_SET = "music-assistant.pythonPackages"
PACKAGE_MAP = {
    "git+https://github.com/MarvinSchenkel/pytube.git": "pytube",
}


EXTRA_DEPS = {
    # Those providers cannot guard pydantic behind TYPE_CHECKING
    "msx_bridge": ["pydantic"],
    "nicovideo": ["pydantic"],
    "ytmusic": [
        # https://github.com/music-assistant/server/blob/2.5.8/music_assistant/providers/ytmusic/__init__.py#L120
        "bgutil-ytdlp-pot-provider",
        "yt-dlp",
    ],
}


EXTRA_LIST_DEPS = {
    "sendspin": ["aiosendspin.optional-dependencies.server"],
}


def run(cmd: list[str]) -> str:
    print(f"$ {' '.join(cmd)}", file=sys.stderr)
    return subprocess.check_output(cmd).decode().strip()


def nix_eval(pkgs_file: str, attr: str) -> object:
    return json.loads(
        run(["nix", "eval", "--impure", "--json", "--file", pkgs_file, attr])
    )


def build_src(pkgs_file: str) -> Path:
    out = run(
        [
            "nix",
            "build",
            "--impure",
            "--no-link",
            "--print-out-paths",
            "--file",
            pkgs_file,
            "music-assistant.src",
        ]
    )
    return Path(out)


def get_manifests(src: Path) -> list[dict]:
    manifests = []
    for fn in sorted(src.glob("music_assistant/providers/*/manifest.json")):
        if "_demo_" in str(fn):
            continue
        manifests.append(json.loads(fn.read_text()))
    return manifests


def packageset_attributes(pkgs_file: str) -> dict[str, dict]:
    output = run(["nix-env", "-f", pkgs_file, "-qa", "-A", PACKAGE_SET, "--json"])
    return json.loads(output)


class TooManyMatches(Exception):
    pass


class NoMatch(Exception):
    pass


def resolve_package_attribute(packages: dict[str, dict], package: str) -> str:
    pattern = re.compile(rf"^music-assistant\.pythonPackages\.{package}$", re.IGNORECASE)
    matches = [attr.split(".")[-1] for attr in packages if pattern.match(attr)]

    if len(matches) > 1:
        raise TooManyMatches(f"Too many matching attributes for {package}: {' '.join(matches)}")
    if not matches:
        raise NoMatch(f"No matching attribute for {package}")

    return matches.pop()


@dataclass
class Provider:
    domain: str
    available: list[str] = field(default_factory=list)
    missing: list[str] = field(default_factory=list)
    extra_list_deps: list[str] = field(default_factory=list)


def resolve_providers(
    manifests: list[dict], packages: dict[str, dict]
) -> tuple[list[Provider], set[str]]:
    errors = []
    providers = []
    for manifest in manifests:
        provider = Provider(manifest["domain"])
        for requirement_str in manifest.get("requirements", []):
            # allow substituting requirement specifications that packaging cannot parse
            requirement_str = PACKAGE_MAP.get(requirement_str, requirement_str)
            requirement = Requirement(requirement_str)
            try:
                attr = resolve_package_attribute(packages, requirement.name)
            except TooManyMatches as ex:
                print(ex, file=sys.stderr)
                provider.missing.append(requirement.name)
                continue
            except NoMatch:
                provider.missing.append(requirement.name)
                continue
            provider.available.append(attr)

            version = packages[f"{PACKAGE_SET}.{attr}"]["version"]
            if not requirement.specifier.contains(version, prereleases=True):
                errors.append(
                    f"{provider.domain}: {requirement} not satisfied by version {version}"
                )
        provider.available += EXTRA_DEPS.get(provider.domain, [])
        provider.extra_list_deps += EXTRA_LIST_DEPS.get(provider.domain, [])
        providers.append(provider)
    if errors:
        print("\n - ", end="", file=sys.stderr)
        print("\n - ".join(errors), file=sys.stderr)

    builtins = {manifest["domain"] for manifest in manifests if manifest.get("builtin", False)}

    return providers, builtins


def render(version: str, providers: list[Provider], builtins: set[str]) -> None:
    template = Environment().from_string(TEMPLATE)
    template.stream(version=version, providers=providers, builtins=builtins).dump(str(OUTPATH))


def main() -> None:
    with tempfile.NamedTemporaryFile("w", suffix=".nix") as pkgs_file:
        pkgs_file.write(PKGS_EXPR)
        pkgs_file.flush()
        version = nix_eval(pkgs_file.name, "music-assistant.version")
        manifests = get_manifests(build_src(pkgs_file.name))
        packages = packageset_attributes(pkgs_file.name)
    providers, builtins = resolve_providers(manifests, packages)
    render(str(version), providers, builtins)
    run(["alejandra", "--quiet", str(OUTPATH)])


if __name__ == "__main__":
    main()
