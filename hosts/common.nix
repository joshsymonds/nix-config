{
  inputs,
  lib,
  pkgs,
  config,
  ...
}: let
  network = import ../lib/network.nix;
  nas = network.infra.nas;
  keys = import ../secrets/keys.nix;
in {
  imports = [
    ../modules/linux-base
    ../modules/nix/defaults.nix
    ../modules/nix/substituters.nix
    ../modules/nix/own-builds.nix
    ../modules/services/age-identity.nix
    ../modules/services/atticd-cache.nix
    ../modules/services/cleanup-stale-processes.nix
    ../modules/services/maintenance-io-priority.nix
    ../modules/performance/profiles.nix
    inputs.determinate.nixosModules.default
  ];

  nix = {
    # Nix package is managed by Determinate Nix module

    # Make nix3 commands consistent with flake. savecraft, shimmer, and scriptorium are
    # excluded because the registry assignment forces lazy evaluation of
    # inputs.<name>.flake, which triggers a fetch of git+ssh repos — and
    # any host that doesn't have ssh credentials to those repos (the
    # nixosTest VM, gnomon's first install before identity is in place)
    # fails with "Failed to fetch git repository". The services that
    # consume these only run on hosts that DO have credentials (savecraft:
    # ultraviolet + vermissian; shimmer: ultraviolet; scriptorium: gnomon).
    registry = lib.mapAttrs (_: value: {flake = value;}) (lib.removeAttrs inputs ["savecraft" "shimmer" "scriptorium"]);

    # Make legacy nix commands consistent too
    nixPath = lib.mapAttrsToList (key: value: "${key}=${value.to.path}") config.nix.registry;

    settings = {
      # Trigger GC when disk space is low
      min-free = "${toString (10 * 1024 * 1024 * 1024)}"; # 10GB free space minimum
      max-free = "${toString (50 * 1024 * 1024 * 1024)}"; # Clean up to 50GB when triggered
    };

    # Automatic garbage collection
    gc = {
      automatic = true;
      dates = "daily";
      options = "--delete-older-than 3d";
      # The timer is Persistent, so a run missed while the machine was off
      # fires as soon as timers start at boot. systemd rebases a missed
      # calendar elapse to userspace start and then adds the random delay,
      # so this spreads that catch-up across the first hour instead of
      # running a 20s I/O-heavy oneshot on the boot path.
      randomizedDelaySec = "1h";
    };

    # Automatic store optimization (hard-linking identical files)
    optimise.automatic = true;
  };

  # Default kernel: mainline latest from nixpkgs-unstable. Only gnomon
  # overrides (linuxPackages-cachyos-latest-x86_64-v3 for perf symmetry
  # with proton-cachyos + mesa-git). All other hosts run this default.
  #
  # Note: linuxPackages_hardened (and all _X_Y_hardened variants) were
  # removed from nixpkgs-unstable in 2026 due to lack of maintenance.
  # Hardening on the fleet now comes from modules/linux-base/hardening.nix
  # — sysctls, kernelParams, and module blacklists — not from a hardened
  # kernel build. If/when an actively-maintained hardened variant emerges
  # in nixpkgs, revisit per-host overrides here.
  #
  # mkDefault so hosts can override without lib.mkForce.
  boot.kernelPackages = lib.mkDefault pkgs.linuxPackages_latest;

  # Timezone and locale
  time.timeZone = "America/Los_Angeles";
  i18n.defaultLocale = "en_US.UTF-8";

  # Shell and user setup
  users.defaultUserShell = config.programs.zsh.package;
  home-manager.users.joshsymonds.programs.zsh.package = config.programs.zsh.package;
  users.users.joshsymonds = {
    shell = config.programs.zsh.package;
    home = "/home/joshsymonds";
    isNormalUser = true;
    extraGroups = ["wheel" config.users.groups.keys.name];
    # Keep user systemd manager alive across SSH disconnects so tmux.service
    # (and its tmux-spawn-*.scope panes) survive when the last login session
    # ends. Without this, a transient SSH drop tears down tmux and every
    # process inside it. home-manager/terminal-memory-cap caps each of
    # those scopes' memory.
    linger = true;
  };

  # Security
  security = {
    rtkit.enable = true;
    sudo.extraRules = [
      {
        users = ["joshsymonds"];
        commands = [
          {
            command = "ALL";
            options = ["SETENV" "NOPASSWD"];
          }
        ];
      }
    ];
  };

  # Household DNS — the LAN router (172.31.0.1) doesn't serve names for
  # household hosts, so every host needs a static map to talk to its
  # neighbors. Single source of truth in lib/network.nix.
  networking.extraHosts = ''
    ${network.hosts.ultraviolet.ip} ultraviolet
    ${network.hosts.vermissian.ip} vermissian
    ${network.hosts.bluedesert.ip} bluedesert
    ${network.hosts.echelon.ip} echelon
  '';

  # Core services
  services.openssh = {
    enable = true;
    settings = {
      PermitRootLogin = "no";
      PasswordAuthentication = false;
    };
  };

  services.thermald.enable = lib.mkDefault true;
  services.fstrim.enable = lib.mkDefault true;

  # Programs
  programs = {
    # Guard the login shell and Home Manager's PATH (including tmux).
    # Keep stock zsh as a build dependency for unrelated packages.
    zsh = {
      enable = true;
      package = pkgs.zsh.overrideAttrs (old: {
        patches = (old.patches or []) ++ [../pkgs/zsh/agent-store-glob.patch];
      });
    };
    ssh.startAgent = true;
  };

  # Don't let the user manager's per-scope TasksMax (default: 15% of
  # kernel.threads-max) cap forks inside tmux-spawn-*.scope. Heavy
  # nix-eval workloads run inside a tmux session can exhaust it and
  # then every fork() in that session returns EAGAIN until the scope
  # frees slots. Lift the per-scope cap; the kernel-wide threads-max
  # still applies as the real ceiling.
  systemd.user.settings.Manager.DefaultTasksMax = "infinity";

  # Common packages for all headless Linux hosts
  environment.pathsToLink = ["/share/zsh"];
  environment.systemPackages = with pkgs; [
    # Secrets management
    inputs.agenix.packages.${pkgs.stdenv.hostPlatform.system}.agenix
    ssh-to-age

    # Hardware & system info
    cachix
    hwdata
    lshw
    pciutils
    polkit
    unar

    # DNS & network diagnostics
    dnsutils # dig, nslookup, host
    ethtool
    iperf3
    mtr
    nmap
    tcpdump
    traceroute
    whois

    # System inspection & debugging
    iotop
    lsof
    strace
    sysstat # iostat, sar, mpstat

    # General utilities
    bc
    man-pages
    psmisc # pstree, fuser
    rsync
    tree
    xxd
    yamllint
    zip
    p7zip
  ];

  age.secrets = lib.mkMerge [
    # atticd-cache: every NixOS host pulls from + pushes to ultraviolet's cache.
    {
      "atticd-push-token" = {
        file = ../secrets/shared/atticd-push-token.age;
        owner = "root";
        group = "root";
        mode = "0400";
      };
    }
    # patchbay's OpenRouter key, only on the four hosts that run the gateway
    # (the others aren't recipients of the .age file — see secrets/keys.nix
    # patchbayHosts — so declaring it everywhere would fail activation).
    # It is a system-level secret owned by joshsymonds because patchbay runs
    # as a systemd USER service (home-manager/patchbay) and reads the
    # decrypted file out of /run/agenix at request time.
    (lib.mkIf (builtins.elem config.networking.hostName keys.patchbayHostNames) {
      "patchbay-openrouter-key" = {
        file = ../secrets/shared/patchbay-openrouter-key.age;
        owner = "joshsymonds";
        group = "users";
        mode = "0400";
      };
      # Shared caller key: Claude Code sends it as the X-Patchbay-Key header
      # and patchbay validates it before injecting a foreign model key. Same
      # recipients + ownership as the OpenRouter key above; read from
      # /run/agenix at request time by the systemd user service.
      "patchbay-caller-key" = {
        file = ../secrets/shared/patchbay-caller-key.age;
        owner = "joshsymonds";
        group = "users";
        mode = "0400";
      };
    })
    # Vada fleet secret: the shared secret vadad's relay and each
    # `vada node` present to each other. Owned by joshsymonds because the
    # Vada node runs as that user and reads it with node.ReadSecret, which
    # refuses any file granting group or other bits — hence mode 0400.
    (lib.mkIf (builtins.elem config.networking.hostName keys.vadaFleetHostNames) {
      "vada-fleet-secret" = {
        file = ../secrets/shared/vada-fleet-secret.age;
        owner = "joshsymonds";
        group = "users";
        mode = "0400";
      };
    })
  ];

  services.atticd-cache = {
    consumer.enable = true;
    publisher = {
      enable = true;
      tokenFile = config.age.secrets."atticd-push-token".path;
    };
  };

  # NFS mounts. Lazy/on-demand via systemd automount: nothing is mounted at
  # boot; the kernel autofs intercepts the first access and triggers the
  # actual mount then. A dead NAS therefore costs zero boot time (instead
  # of the previous ~1m30s NFS mount-unit timeout per share), and only the
  # process actually touching the share pays the latency — capped at 10s
  # by x-systemd.mount-timeout so a stale process gives up fast. Once
  # mounted, shares stay mounted: no idle-timeout. The mounts are NFSv4.1
  # `hard`, so a NAS reboot just blocks I/O until the server returns, and
  # an idle-unmount stops every unit that RequiresMountsFor the share
  # (container bind mounts live in their own namespace, so the host sees
  # the share as idle while the container is using it) — that repeatedly
  # killed sabnzbd on ultraviolet. `nofail` stays as belt-and-suspenders
  # (with automount, remote-fs.target doesn't gate boot anyway, but the
  # flag is harmless).
  # Bluedesert isn't authorized for the `creative` share on the NAS (per
  # export ACL), so it gets the other three only.
  fileSystems = let
    nfs = device: {
      device = device;
      fsType = "nfs";
      options = [
        "nofail"
        "noauto"
        "x-systemd.automount"
        "x-systemd.mount-timeout=10s"
      ];
    };
  in
    lib.mkMerge [
      (lib.mkIf (!builtins.elem config.networking.hostName ["echelon"]) {
        "/mnt/video" = nfs "${nas.ip}:${nas.shares.video}";
        "/mnt/music" = nfs "${nas.ip}:${nas.shares.music}";
        "/mnt/books" = nfs "${nas.ip}:${nas.shares.books}";
      })
      (lib.mkIf (!builtins.elem config.networking.hostName ["bluedesert" "echelon"]) {
        "/mnt/creative" = nfs "${nas.ip}:${nas.shares.creative}";
      })
      # Game library: Questarr imports on ultraviolet, gnomon plays from it.
      (lib.mkIf (builtins.elem config.networking.hostName ["gnomon" "ultraviolet"]) {
        "/mnt/games" = nfs "${nas.ip}:${nas.shares.games}";
      })
      # Claude Code and Codex transcripts. Only the three hosts I actually run
      # these agents on mount this; the share isn't exported to the others
      # either.
      (lib.mkIf (builtins.elem config.networking.hostName ["gnomon" "ultraviolet" "vermissian"]) {
        "/mnt/claude" = {
          device = "${nas.ip}:${nas.shares.claude}";
          fsType = "nfs";
          options = [
            "nofail"
            "noauto"
            "x-systemd.automount"
            "x-systemd.mount-timeout=10s"
            # Revalidate file attributes within 10s (vs the ~60s NFS default)
            # so gnomon's widget notices a remote host's freshly-rewritten
            # summary.json promptly instead of serving a stale cached mtime.
            # Mount-wide on purpose: Claude's per-profile state dirs and Codex's
            # rollout dirs are symlinked onto this same mount, so live transcript
            # I/O revalidates 6x more often too — cheap (GETATTRs are tiny next
            # to the JSONL writes) and fine.
            "actimeo=10"
          ];
        };
      })
    ];

  # Stop the user manager before /mnt/claude unmounts. The agents in its tmux
  # panes hold transcript files open on this hard-mounted share, and nothing
  # orders user@ against it, so at shutdown the unmount failed "device is
  # busy" while networkd and the firewall went down underneath still-exiting
  # panes (vermissian, 2026-10-20: one pane took 21s to die). After= only: the
  # mount is automount-backed and not in the boot transaction, so this doesn't
  # delay the user manager at boot.
  systemd.services."user@" = lib.mkIf (builtins.elem config.networking.hostName ["gnomon" "ultraviolet" "vermissian"]) {
    after = ["mnt-claude.mount"];
  };

  # Stop nix-daemon before the network goes away. determinate-nixd keeps
  # HTTPS connections open to FlakeHub's CDN; with nothing ordering it
  # against the network, shutdown tore down networkd first and the daemon
  # took 15.7s to stop (vermissian, 2026-10-20) against 0.4s with the
  # network up.
  systemd.services.nix-daemon.after = ["network.target"];

  services.openssh.settings.AcceptEnv = lib.mkBefore ["TERM" "COLORTERM" "TERM_PROGRAM" "TERM_PROGRAM_VERSION"];

  users.users.joshsymonds = {
    hashedPassword = lib.mkDefault "";
    group = "joshsymonds";
    openssh.authorizedKeys.keys = import ../lib/ssh-keys.nix;
  };

  # NixOS allocates a group with no declared gid from the system range
  # (999 downward), so each host gave this group a different number below
  # 1000. halmasuit's broker refuses a session whose primary gid is below
  # 1000, and ultraviolet's containers run as PGID 1000. NixOS never renumbers
  # an existing group: a host keeps its old gid until /etc/group is rebuilt
  # (impermanent hosts, at boot) or the group is renumbered with groupmod.
  users.groups.joshsymonds.gid = 1000;
}
