{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.orreryGateway;
  fleet = config.services.orreryFleet;
  # The gateway reads route seats' *_env_file variables, so it needs patchbay's
  # key-file variables and awscli2 for the sigv4 Bedrock seat. The variables are
  # filtered out of patchbay's own unit so the paths stay patchbay's, never copied.
  patchbayKeyFileEnv =
    lib.filter
    (entry: lib.hasSuffix "_FILE" (lib.head (lib.splitString "=" entry)))
    config.systemd.user.services.patchbay.Service.Environment;
in {
  options.services.orreryGateway.port = lib.mkOption {
    type = lib.types.port;
    default = 4110;
    description = "Loopback port `orrery gateway` listens on.";
  };

  options.services.orreryGateway.tailnetPort = lib.mkOption {
    type = lib.types.port;
    default = 4111;
    description = "Port the controller's `tailscale serve` fronts the gateway on, at the controller's tailnet name. Agents send their Claude traffic there.";
  };

  options.services.orreryGateway.serveClaude = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = "When true, this host runs `orrery gateway`, and Claude Code's base URLs on this host (the settings env ANTHROPIC_BASE_URL and the ~/Work/attain /ctx/attain stamp) and orreryd's gateway address point at it instead of patchbay. Only the controller sets it: the controller injects credentials and keeps the usage ledger for the fleet.";
  };

  options.services.orreryGateway.viaController = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = "When true, Claude Code's base URLs on this host point at the controller's gateway over the tailnet, so its credentials are injected and its usage is recorded there.";
  };

  options.services.orreryGateway.awsCredentialsFile = lib.mkOption {
    type = lib.types.nullOr lib.types.str;
    default = null;
    description = "Shared credentials file the gateway's sigv4 seats read their AWS profile from, passed as AWS_SHARED_CREDENTIALS_FILE. Null leaves the aws CLI's default.";
  };

  # The base URL Claude Code on this host sends its traffic to: the local
  # gateway on the controller, the controller's tailnet front on an agent, and
  # null where neither applies, which leaves patchbay or the vendor endpoint.
  options.services.orreryGateway.baseUrl = lib.mkOption {
    type = lib.types.nullOr lib.types.str;
    readOnly = true;
    default =
      if cfg.serveClaude
      then "http://127.0.0.1:${toString cfg.port}"
      else if cfg.viaController
      then "https://${fleet.controller}.${fleet.domain}:${toString cfg.tailnetPort}"
      else null;
    description = "Base URL of the orrery gateway Claude Code on this host uses, or null for none.";
  };

  config.assertions = [
    {
      assertion = !(cfg.serveClaude && cfg.viaController);
      message = "services.orreryGateway: serveClaude and viaController exclude each other: a host either runs the gateway or uses the controller's.";
    }
  ];

  config.systemd.user.services.orrery-gateway = lib.mkIf cfg.serveClaude {
    Unit = {
      Description = "orrery gateway";
      After = ["network-online.target"];
      Wants = ["network-online.target"];
    };
    Service = {
      ExecStart = "${config.programs.orrery.package}/bin/orrery gateway --listen 127.0.0.1:${toString cfg.port}";
      Restart = "on-failure";
      RestartSec = 5;
      Environment =
        [
          "PATH=${lib.makeBinPath [pkgs.awscli2]}"
        ]
        ++ patchbayKeyFileEnv
        # A home-manager agenix path is the literal "''${XDG_RUNTIME_DIR}/...",
        # which systemd's Environment= never expands; %t is its specifier for
        # the same directory.
        ++ lib.optional (cfg.awsCredentialsFile != null)
        "AWS_SHARED_CREDENTIALS_FILE=${lib.replaceStrings ["\${XDG_RUNTIME_DIR}"] ["%t"] cfg.awsCredentialsFile}";
    };
    Install.WantedBy = ["default.target"];
  };
}
