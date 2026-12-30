# Read the controller's built home, not the Nix declarations: this checks the
# deployed registry, agent store links, interactive default and Codex listener.
{
  pkgs,
  home,
}: let
  homeFiles = home.home-files;
  mcpEntry = pkgs.writeText "claude-vada-mcp.sh" home.home.activation.claudeVadaMcp.data;
  checker = pkgs.writeText "vada-role-agents.py" ''
    import json
    import re
    import sys
    import tomllib
    from pathlib import Path

    import yaml

    home = Path(sys.argv[1])

    def die(message):
        sys.exit(f"vada-role-agents: {message}")

    config = home / ".config/vada"
    if (config / "roles.toml").exists():
        die("the retired roles.toml is still installed")
    with (config / "role-definitions.toml").open("rb") as f:
        roles = tomllib.load(f)
    astra = roles.get("astra-high", {})
    if (astra.get("harness"), astra.get("model"), astra.get("effort")) != ("codex", "gpt-6.3-astra", "high"):
        die("astra-high must use native Astra high")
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
    if settings["autoCompactWindow"] != 400000:
        die("Claude Code should compact at 400k by default")
    if not settings["enabledPlugins"]["steward-agents@steward-agents"]:
        die("Claude Code needs the Steward agent rows")
    for selector, limit in [("chatgpt/sol", 340000), ("runpod/qwen3.8", 100000), ("qwen38", 100000)]:
        if settings["modelSettings"][selector]["autoCompactWindow"] != limit:
            die(f"wrong compact window for {selector}")
    for family in ("opus", "sonnet"):
        model_id = f"claude-{family}-5-6"
        if model_id not in [opt["model"] for opt in settings["modelPicker"]["options"]]:
            die(f"missing {model_id} from Claude Code picker")
        seat = routes["contexts"]["tiltyard"]["models"][family + "56"]
        if routes["seats"][seat]["model"] != model_id:
            die(f"tiltyard must route {family}56 to {model_id}")
    for version in ("5-5", "5-6"):
        if routes["contexts"]["personal"]["subagents"]["models"]["claude-opus-" + version] != "anthropic-opus-1h":
            die(f"Opus {version} subagents must get the one-hour cache")
    chatgpt = {
        selector: routes["seats"][seat]
        for selector, seat in routes["contexts"]["personal"]["models"].items()
        if selector.startswith("chatgpt/")
    }
    routing = tomllib.loads((config / "routing.toml").read_text())
    if routing.get("conversation") != {"harness": "codex", "model": "gpt-6.3-astra", "effort": "high"}:
        die("unqualified conversation starts must use native Astra high")
    if routing.keys() != {"models", "conversation"} or routing["models"] != {key: value["model"] for key, value in chatgpt.items()}:
        die("controller launch routing differs from the ChatGPT registry")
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

    profiles = {
        "astra-low", "astra-medium", "astra-high", "haiku-medium", "haiku-high",
        "sonnet-low", "sonnet-high", "opus-high", "opus-xhigh", "fable-high",
    }
    if roles.keys() != profiles:
        die(f"missing roles {profiles - roles.keys()}, unexpected roles {roles.keys() - profiles}")
    for profile in sorted(profiles):
        agent = home / ".claude/agents" / f"{profile}.md"
        resolved = agent.resolve(strict=True)
        if not resolved.is_file() or not re.fullmatch(r"[a-z0-9]{32}-role-agent-" + re.escape(agent.name), resolved.name):
            die(f"{agent} does not resolve to the profile store file: {resolved}")
        _, front, body = agent.read_text().split("---\n", 2)
        fields = yaml.safe_load(front)
        role = roles[profile]
        if role.keys() != {"harness", "model", "effort", "prompt", "tools"}:
            die(f"{profile} has the wrong fields: {sorted(role)}")
        native = fields["model"].startswith("chatgpt/")
        harness = "codex" if native else "claude"
        target = chatgpt[fields["model"]]["model"] if native else fields["model"]
        if (role["harness"], role["model"], role["effort"]) != (harness, target, fields["effort"]):
            die(f"{profile} has the wrong harness, model or effort")
        leaf = roles["haiku-medium"]
        tools = {"deny": ["Agent", "Task"]} if native else leaf["tools"]
        if role["prompt"] != leaf["prompt"] or role["tools"] != tools:
            die(f"{profile} does not use the Vada leaf brief and tools")
        if profile != "opus-high" and (role["prompt"] != body.strip() or
                leaf["tools"] != {"deny": fields["disallowedTools"].split(", ")}):
            die(f"{profile} does not match its leaf agent")
        print(f"{profile} -> {resolved}")
  '';
in
  pkgs.runCommand "vada-role-agents-check" {
    nativeBuildInputs = [pkgs.bash pkgs.jq (pkgs.python3.withPackages (ps: [ps.pyyaml]))];
  } ''
    set -eu
    # Exercise the user-scope MCP activation with scratch preferences only.
    export HOME="$PWD/home"
    mkdir "$HOME"
    prefs="$HOME/.claude.json"
    bash ${mcpEntry}
    test "$(stat -c %a "$prefs")" = 600
    jq -e --arg cmd "${home.programs.vada.package}/bin/vada" '
      . == {mcpServers: {vada: {type:"stdio", command:$cmd, args:["mcp"]}}}
    ' "$prefs"
    # Update an old package path without rewriting unrelated preferences.
    jq -n '{
      numStartups: 7,
      mcpServers: {
        other: {type:"http"},
        vada: {type:"stdio", command:"/nix/store/previous/bin/vada", args:["mcp"]}
      }
    }' > "$prefs"
    chmod 640 "$prefs"
    bash ${mcpEntry}
    test "$(stat -c %a "$prefs")" = 640
    jq -e --arg cmd "${home.programs.vada.package}/bin/vada" '
      . == {numStartups:7, mcpServers: {other: {type:"http"}, vada: {type:"stdio", command:$cmd, args:["mcp"]}}}
    ' "$prefs"
    inode=$(stat -c %i "$prefs")
    bash ${mcpEntry}
    test "$inode" = "$(stat -c %i "$prefs")"

    ${home.programs.vada.package}/bin/vada roles --file ${homeFiles}/.config/vada/role-definitions.toml > /dev/null
    python3 -I ${checker} ${homeFiles} > $out
  ''
