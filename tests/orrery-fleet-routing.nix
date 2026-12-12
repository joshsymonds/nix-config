# Exercise the files Claude reads on each machine, including remotely launched steps.
{
  pkgs,
  home,
}: let
  controller = home "ultraviolet";
  fleet = controller.services.orreryFleet;
  gateway = controller.services.orreryGateway;
  settings = machine: (home machine).home.file.".claude/settings.base.json".source;
  remote = "https://${fleet.controller}.${fleet.domain}:${toString gateway.tailnetPort}";
in
  pkgs.runCommand "orrery-fleet-routing" {nativeBuildInputs = [pkgs.jq];} ''
    set -eu
    jq -e '.env.ANTHROPIC_BASE_URL == "http://127.0.0.1:${toString gateway.port}"' ${settings fleet.controller}
    ${pkgs.lib.concatMapStringsSep "\n" (machine: ''
        echo "Checking ${machine} against ${remote}"
        jq -e --arg expected '${remote}' '
          .env.ANTHROPIC_BASE_URL == $expected and
          .env.ANTHROPIC_AUTH_TOKEN == "orrery-gateway" and
          .model == "chatgpt/astra" and
          .modelSettings[.model].effortLevel == "high"
        ' ${settings machine}
      '')
      fleet.agents}
    touch $out
  ''
