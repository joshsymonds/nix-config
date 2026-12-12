{
  config,
  lib,
  pkgs,
  ...
}: let
  inherit (import ../claude-code/role-agents.nix {inherit lib pkgs;}) profileRoles;

  # Selection guidance belongs to the named profiles only, never the pipeline
  # roles that use them. AA = Artificial Analysis Intelligence Index v5.0.2,
  # 2026-12-11; these are general benchmarks, not Orrery completion rates.
  writerGuides = {
    haiku-medium = "Cheap for mechanical edits with a clear local pattern (AA 25).";
    astra-low = "Fast for a well-specified change needing some reasoning (AA 43).";
    astra-medium = "Preferred for substantial changes spanning interfaces, behavior and tests (AA 57).";
    astra-high = "For difficult reasoning, ambiguous failures or tightly coupled invariants.";
    opus-high = "For a fresh approach when Claude's strengths justify scarce allowance (AA 52).";
  };
in {
  imports = [
    ../headless-x86_64-linux.nix
    ../claude-code/transcripts.nix
    ../claude-code/transcript-sync.nix
    ../orrery
    ../orrery/serve.nix
    ../orrery/backup.nix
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

  # The Director inherits the interactive session's model and effort.
  programs.orrery.roles =
    lib.mapAttrs (name: role: role // {writer_guide = writerGuides.${name} or null;}) profileRoles
    // {
      director.harness = "claude";
      planner = profileRoles.astra-high;
      exceptional = profileRoles.astra-high;
      fleet_warden = profileRoles.astra-high;
      steelman_closure = profileRoles.astra-high;
      orchestrator = profileRoles.astra-medium;
      integrator = profileRoles.astra-medium;
      triage = profileRoles.astra-low;
      release = profileRoles.opus-high;
      steelman = profileRoles.fable-high;
      scout = profileRoles.haiku-high;
      evidence = profileRoles.haiku-high;
      warden = profileRoles.sonnet-high;
      judge = profileRoles.sonnet-high;
      verify = profileRoles.sonnet-high;
      verifier = profileRoles.sonnet-high;
      test_runner = profileRoles.haiku-medium;
      implementer = profileRoles.haiku-medium;
    };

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
