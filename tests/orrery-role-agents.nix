# Read the controller's built home, not the Nix declarations: this checks the
# deployed registry, agent store links, interactive default and Codex listener.
{
  pkgs,
  home,
}: let
  homeFiles = home.home-files;
  checker = pkgs.writeText "orrery-role-agents.py" ''
    import json
    import re
    import sys
    import tomllib
    from pathlib import Path

    import yaml

    home = Path(sys.argv[1])

    def die(message):
        sys.exit(f"orrery-role-agents: {message}")

    config = home / ".config/orrery"
    if (config / "roles.toml").exists():
        die("the retired roles.toml is still installed")
    with (config / "role-definitions.toml").open("rb") as f:
        roles = tomllib.load(f)
    if roles.get("director") != {"harness": "codex", "model": "gpt-6.3-astra", "effort": "high"}:
        die("director must use native Astra high")
    settings = json.loads((home / ".claude/settings.base.json").read_text())
    model = settings["model"]
    if model != "chatgpt/astra" or settings["modelSettings"][model]["effortLevel"] != "high":
        die("the interactive default must be chatgpt/astra at high effort")

    proxy_file = home / ".config/cliproxyapi/config.yaml"
    unit = (home / ".config/systemd/user/cli-proxy-api.service").read_text()
    if not any(line.startswith("ExecStart=") and f"--config {proxy_file.resolve()}" in line for line in unit.splitlines()):
        die("the proxy service must restart on a new config store path")
    proxy = yaml.safe_load(proxy_file.read_text())
    if proxy["host"] != "127.0.0.1" or proxy["remote-management"]["secret-key"] != "":
        die("Codex proxy must stay on loopback with management disabled")
    if proxy["requests"]["passthrough-headers"] is not True:
        die("Codex quota headers are not forwarded to the gateway")

    catalog_path = Path(proxy["models"]["catalog"])
    if catalog_path != Path("${pkgs.cliproxyapi.modelCatalog}"):
        die("general catalog refresh must use the snapshot embedded in CLIProxyAPI")
    catalog = json.loads(catalog_path.read_text())
    routes = json.loads((home / ".config/patchbay/routes.json").read_text())
    chatgpt = {
        selector: routes["seats"][seat]
        for selector, seat in routes["contexts"]["personal"]["models"].items()
        if selector.startswith("chatgpt/")
    }
    routing = tomllib.loads((config / "routing.toml").read_text())
    if routing != {"writer": "haiku-medium", "models": {key: value["model"] for key, value in chatgpt.items()}}:
        die("controller launch routing differs from the writer and ChatGPT registry")
    if chatgpt[model]["model"] != "gpt-6.3-astra":
        die("the interactive default must reach gpt-6.3-astra")
    listener = f"http://{proxy['host']}:{proxy['port']}"
    for selector, seat in chatgpt.items():
        if seat["upstream"] != listener:
            die(f"{selector} must use the local Codex listener")
    for plan in ("codex-plus", "codex-team", "codex-pro"):
        missing = {seat["model"] for seat in chatgpt.values()} - {entry["id"] for entry in catalog[plan]}
        if missing:
            die(f"{plan} catalog lacks routed models: {sorted(missing)}")

    assignments = {
        "astra-high": ["planner", "exceptional", "fleet_warden"],
        "astra-medium": ["orchestrator", "integrator", "triage"],
        "astra-low": [],
        "opus-high": ["release", "judge", "verifier", "recovery"],
        "fable-high": ["steelman", "steelman_closure"],
        "haiku-high": ["scout", "evidence"],
        "sonnet-high": ["warden", "verify"],
        "haiku-medium": ["test_runner", "implementer"],
    }
    profiles = set(assignments) | {"sonnet-low", "opus-xhigh"}
    expected = profiles | {"director"} | {name for names in assignments.values() for name in names}
    if roles.keys() != expected:
        die(f"missing roles {expected - roles.keys()}, unexpected roles {roles.keys() - expected}")
    writers = {"haiku-medium"}
    if {name for name, role in roles.items() if "writer_guide" in role} != writers:
        die("wrong writer profiles, or a role alias offered as another writer")
    for name in writers:
        guide = roles[name]["writer_guide"]
        if not isinstance(guide, str) or not guide.strip():
            die(f"{name} has no writer guidance")
    for profile in sorted(profiles):
        agent = home / ".claude/agents" / f"{profile}.md"
        resolved = agent.resolve(strict=True)
        if not resolved.is_file() or not re.fullmatch(r"[a-z0-9]{32}-role-agent-" + re.escape(agent.name), resolved.name):
            die(f"{agent} does not resolve to the profile store file: {resolved}")
        _, front, body = agent.read_text().split("---\n", 2)
        fields = yaml.safe_load(front)
        role = roles[profile].copy()
        role.pop("writer_guide", None)
        native = fields["model"].startswith("chatgpt/")
        harness = "codex" if native else "claude"
        target = chatgpt[fields["model"]]["model"] if native else fields["model"]
        if (role["harness"], role["model"], role["effort"]) != (harness, target, fields["effort"]):
            die(f"{profile} has the wrong harness, model or effort")
        leaf = roles["haiku-medium"]
        tools = {"deny": ["Agent", "Task"]} if native else leaf["tools"]
        if role["prompt"] != leaf["prompt"] or role["tools"] != tools:
            die(f"{profile} does not use the Orrery leaf brief and tools")
        if profile != "opus-high" and (role["prompt"] != body.strip() or
                leaf["tools"] != {"deny": fields["disallowedTools"].split(", ")}):
            die(f"{profile} does not match its leaf agent")
        print(f"{profile} -> {resolved}")
        for name in assignments.get(profile, []):
            if roles[name] != role:
                die(f"{name} must run {profile}")
            print(f"{name} = {profile}")
  '';
in
  pkgs.runCommand "orrery-role-agents-check" {
    nativeBuildInputs = [(pkgs.python3.withPackages (ps: [ps.pyyaml]))];
  } ''
    set -eu
    ${home.programs.orrery.package}/bin/orrery roles --file ${homeFiles}/.config/orrery/role-definitions.toml > /dev/null
    python3 -I ${checker} ${homeFiles} > $out
  ''
