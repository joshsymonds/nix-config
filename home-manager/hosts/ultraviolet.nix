{
  config,
  lib,
  pkgs,
  ...
}: let
  # The agent each orreryd epic role runs under: haiku-medium implements,
  # sonnet-high-ro verifies and judges, opus plans and releases.
  orreryRoleAgents = {
    planner = "opus-high-ro";
    implementer = "haiku-medium";
    verifier = "sonnet-high-ro";
    judge = "sonnet-high-ro";
    release = "opus-high";
    integrator = "opus-high";
    orchestrator = "opus-high-ro";
    attempt = "opus-high";
    test_runner = "sonnet-low";
    scout = "haiku-high-ro";
    steelman = "fable-high-ro";
    # The failure-ledger keeper (orrery-0668c87/lean-ledger) files findings and
    # folds repeats; a judge-sized model, not the planner's.
    keeper = "sonnet-high-ro";
  };

  # Orrery's role file (contract orrery-0668c87/orrery-roles): every profile agent
  # by its own name, each epic role above as its agent's role, and `director`
  # with nothing set, which leaves a Director conversation's argv as it is.
  inherit (import ../claude-code/role-agents.nix {inherit lib pkgs;}) profileRoles;
  orreryRoleDefinitions =
    profileRoles
    // lib.mapAttrs (_: agent: profileRoles.${agent}) orreryRoleAgents
    // {director.harness = "claude";};
in {
  imports = [
    ../headless-x86_64-linux.nix
    ../claude-code/transcripts.nix
    ../claude-code/transcript-sync.nix
    ../orrery
    ../orrery/serve.nix
    ../orrery/backup.nix
    ../orrery/gateway.nix
    ../patchbay
    ../patchbay/singularity.nix
  ];

  # The controller runs the orrery gateway for the fleet: Claude Code here, the
  # agents over the tailnet (tailscale serve on port 4111), and orreryd's limit
  # probes all send their traffic through it, so it injects every credential and
  # records every request in the controller's ledger.
  services.orreryGateway.serveClaude = true;

  # The controller is a host too: its own `orrery node`, in the controller form,
  # runs its work beside orreryd.
  services.orreryNode.enable = true;

  # The attain-bedrock seats sign with the attain AWS profile, kept here as an
  # agenix secret holding that one profile.
  age.secrets."orrery-gateway-aws".file = ../../secrets/user/orrery-gateway-aws.age;
  services.orreryGateway.awsCredentialsFile = config.age.secrets."orrery-gateway-aws".path;

  # Per-host Anthropic API gateway. Mounts /mnt/claude, so it also ships its
  # request ledger to the NAS bucket.
  services.patchbay = {
    enable = true;
    ledgerShipper.enable = true;
    # Holds Codex OAuth creds in ~/.cli-proxy-api, so it runs the CLIProxyAPI
    # upstream and publishes the chatgpt/* routes (mentat's voice turns ride
    # chatgpt/sol-fast).
    codexUpstream.enable = true;
  };

  home.packages = with pkgs; [
    mediainfo
    ffmpeg
    tcpdump
    lsof
    inetutils
  ];

  # Both role files are written here, not through programs.orrery.roles, while
  # orrery-roles releases (its D1): the orreryd before it reads roles.toml, the
  # one after reads role-definitions.toml, and the release retypes that option.
  # Once orrery-roles' after-release check passes, the definitions move onto the
  # retyped option and roles.toml goes.
  xdg.configFile."orrery/roles.toml".source =
    (pkgs.formats.toml {}).generate "orrery-roles.toml" orreryRoleAgents;
  xdg.configFile."orrery/role-definitions.toml".source =
    (pkgs.formats.toml {}).generate "orrery-role-definitions.toml" orreryRoleDefinitions;

  programs.git.settings.user.signingkey = "0x374165B74CF6A70C";

  programs.zsh.shellAliases.update-bluedesert = "cd ~/nix-config && sudo env NIX_SSHOPTS='-i /home/joshsymonds/.ssh/github' nixos-rebuild switch --flake '.#bluedesert' --target-host joshsymonds@172.31.0.201 --sudo --option warn-dirty false";

  programs.claudeCode.hostContext = ''
    # Host: ultraviolet (Linux NixOS, x86_64)

    You are on `ultraviolet`. This is a **Linux NixOS** host — not macOS, not
    another machine in the fleet.

    ## Hardware
    - Intel i3-12300HL — 8 cores (P+E hybrid) / 12 threads
    - 64 GB RAM
    - Intel UHD integrated graphics
    - 2 TB NVMe (Crucial P310): LUKS2 + btrfs, impermanent root (state under /persist), headless

    ## Role
    Headless home server — the household's "always on" box. If this is down,
    people notice.

    Runs:
    - **Media stack**: Jellyfin, Jellyseerr, Radarr, Sonarr, Bazarr, Recyclarr,
      SABnzbd (via gluetun VPN), FlareSolverr
    - **Home Assistant** + Wyoming faster-whisper (voice STT for HA)
    - **Self-hosted apps**: Shimmer (private project), Inbox Zero, Obsidian sync,
      Invidious, Redlib
    - **Infra**: Caddy reverse proxy, Postgres + Redis, atticd nix binary cache
      (household-wide), cloudflared tunnels, savecraft data refresh + PoB server
    - Tailscale exit-node-capable
  '';
}
