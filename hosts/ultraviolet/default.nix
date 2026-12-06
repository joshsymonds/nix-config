let
  network = import ../../lib/network.nix;
  self = network.hosts.ultraviolet;
  subnet = network.subnets.${self.subnet};
in
  {
    inputs,
    config,
    pkgs,
    ...
  }: {
    # You can import other NixOS modules here
    imports = [
      # Household atticd binary cache
      ../../modules/services/atticd-cache.nix

      # Periodic Podman + Nix store cleanup
      ../../modules/services/cleanup-services.nix

      # The host's one ProtonVPN exit (gluetun); SABnzbd and qBittorrent join it
      ./vpn-exit.nix
      # SABnzbd behind the VPN exit (migrated from bluedesert)
      ./sabnzbd-vpn.nix
      ./qbittorrent.nix

      # Home Assistant for home automation
      ./home-assistant.nix

      # Wyoming Whisper STT service for Home Assistant voice

      # Cloudflare Tunnel for secure external access
      ./cloudflare-tunnel.nix

      # Service-specific configuration
      ./services/caddy-base.nix
      ./services/jellyfin.nix
      ./services/radarr-sonarr.nix
      ./services/arr-extras.nix
      ./services/jellyseerr.nix
      ./services/bazarr.nix
      ./services/questarr.nix
      ./services/arr-healthcheck.nix
      ./services/service-reliability.nix
      ./services/media-backups.nix
      ./services/recyclarr.nix
      ./services/invidious.nix
      ./services/redlib.nix
      ./services/shimmer.nix
      ./services/mentat.nix
      ./services/voice-stt.nix
      ./services/livekit.nix
      ./services/inbox-zero.nix
      ./services/inbox-zero-alerts.nix
      ./services/download-proxies.nix
      ./services/flaresolverr.nix
      ./services/obsidian.nix
      ./services/nextdns-linkip.nix
      ./services/sound-stage.nix
      ./services/home-audio.nix
      ./services/playroom.nix
      ./services/savecraft-egress.nix
      ./services/valheim.nix
      ./services/orrery-serve.nix
      ./services/orrery-gateway.nix
      ./services/orrery-alerts.nix
      ./services/orrery-cheatsheet.nix
      ./services/orrery-ntfy.nix

      # Import your generated (nixos-generate-config) hardware configuration
      ./hardware-configuration.nix

      # Headless-server hardening (BT module blacklist on top of fleet-wide)
      ../../modules/linux-base/server-hardening.nix
      ../../modules/linux-base/shutdown-hardening.nix
    ];

    # 1s, not 0: still a window to catch the menu for a rollback on this
    # headless box, without spending 5s of every boot waiting on it.
    boot.loader.timeout = 1;

    # The 256GB M.2 SATA disk cannot hold the build deps of every live
    # system on top of the closures themselves: with keep-outputs on they
    # pinned ~34GB that no GC could reach, and the disk filled during a
    # kernel build (2026-11-29). A post-GC build here fetches its
    # toolchain from the caches again instead.
    nix.settings.keep-outputs = false;

    # Performance tuning
    performance.profile = "server";
    performance.cpuVendor = "intel";

    # Cap journald on the root SSD (had grown past 4G unbounded)
    services.journald.settings.Journal.SystemMaxUse = "1G";

    # Additional NFS mount for Home Assistant backups
    fileSystems."/mnt/backups" = {
      device = "${network.infra.nas.ip}:${network.infra.nas.shares.backup}";
      fsType = "nfs";
      options = ["x-systemd.automount" "noauto" "x-systemd.idle-timeout=60"];
    };

    # NFS-backed storage for atticd binary cache (always mounted; atticd reads
    # and writes continuously, so no idle-unmount).
    fileSystems."/mnt/atticd" = {
      device = "${network.infra.nas.ip}:${network.infra.nas.shares.atticd}";
      fsType = "nfs";
      options = ["nfsvers=3" "noatime" "async" "_netdev" "bg"];
    };

    # Hardware setup
    hardware = {
      cpu = {
        intel.updateMicrocode = true;
      };
      graphics = {
        enable = true;
        extraPackages = with pkgs; [
          intel-media-driver
          intel-vaapi-driver
          libva-vdpau-driver
          intel-compute-runtime # OpenCL filter support (hardware tonemapping and subtitle burn-in)
          vpl-gpu-rt # Modern Intel Media SDK replacement with QSV support
        ];
      };
      enableAllFirmware = true;
    };

    # Host-specific nix settings (common.nix provides defaults)

    # bluedesert (4 GB) cannot build its own system; ultraviolet builds it (modules/nix/own-builds.nix).
    fleet.builds.others = ["bluedesert"];

    networking = {
      useDHCP = false;
      useNetworkd = true;
      hostName = "ultraviolet";
      firewall = {
        enable = true;
        checkReversePath = "loose";
        trustedInterfaces = [
          "tailscale0"
          "podman0"
        ];
        allowedUDPPorts = [
          51820
          config.services.tailscale.port
          5353 # mDNS/Bonjour for HomeKit discovery
        ];
        allowedTCPPorts = [
          22
          80
          443
          1400 # Sonos event callbacks (primary)
          10200 # Wyoming Piper TTS server
          8123 # Home Assistant (LAN access for TTS fetch by Sonos)
        ];
      };
    };

    # Wired LAN comes up in 1-3s when the link is live; cap the wait so a
    # missing cable or dead switch doesn't hold network-online.target for
    # the full 120s default. Bounds the cold-boot stall for everything
    # downstream (cloudflare-tunnel, gluetun, atticd push, etc.).
    systemd.network.wait-online = {
      anyInterface = true;
      timeout = 10;
    };
    systemd.network.networks."10-lan" = {
      matchConfig.Name = "en*";
      address = ["${self.ip}/${toString subnet.prefixLength}"];
      gateway = [subnet.gateway];
      dns = subnet.nameservers;
    };

    boot = {
      kernelModules = [
        "coretemp"
        "kvm-intel"
        "i915"
      ];
      supportedFilesystems = [
        "ntfs"
        "nfs"
        "nfs4"
      ];
      kernelParams = [
        # intel_pstate=active is now provided by performance module
        "i915.enable_fbc=1"
        "i915.enable_psr=2"
      ];
    };

    users.users.joshsymonds.extraGroups = ["podman"];

    # Host-specific SSH settings
    services.openssh.settings = {
      X11Forwarding = true;
      StreamLocalBindUnlink = true;
    };

    # Services
    services = {
      # Wyoming Piper TTS server for Home Assistant
      wyoming.piper.servers = {
        "amy" = {
          enable = true;
          voice = "en_US-amy-medium";
          uri = "tcp://0.0.0.0:10200";
        };
        # Star Trek Federation computer voice (github:sparky-vision/fedcomp),
        # the voice-v1 interim until the Majel bake-off picks a winner. Voice
        # files live at /var/lib/wyoming/piper/en_US-fedcomp-medium.onnx[.json]
        # (installed by hand from the repo's Dropbox archive, dataset field
        # fixed to match the voice name; artifact policy keeps voice models
        # out of repos). lengthScale 1.1 per the author's pacing guidance.
        "fedcomp" = {
          enable = true;
          voice = "en_US-fedcomp-medium";
          lengthScale = 1.1;
          uri = "tcp://0.0.0.0:10201";
        };
      };

      tailscale = {
        enable = true;
        package = pkgs.tailscale;
        useRoutingFeatures = "server";
        openFirewall = true; # Open firewall for Tailscale
      };

      # Enable NFS client for better NAS performance
      nfs.server.enable = true;
      rpcbind.enable = true;
    };

    programs.nix-ld.enable = true;
    programs.nix-ld.libraries = with pkgs; [
      gcc-unwrapped.lib
    ];

    services.cleanup-services.enable = true;

    systemd.services.remote-mounts = {
      description = "Check if remote mounts are available";
      after = [
        "network.target"
        "remote-fs.target"
      ];
      before = ["podman-bazarr.service"];
      wantedBy = [
        "multi-user.target"
        "podman-bazarr.service"
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${pkgs.bash}/bin/bash -c '${pkgs.coreutils}/bin/test -d /mnt/video'";
      };
    };

    age.secrets = {
      "cloudflare-api-token" = {
        file = ../../secrets/hosts/ultraviolet/cloudflare-api-token.age;
        owner = "caddy";
        group = "caddy";
        mode = "0400";
      };

      "cloudflared-token" = {
        file = ../../secrets/hosts/ultraviolet/cloudflared-token.age;
        owner = "cloudflared";
        group = "cloudflared";
        mode = "0400";
      };

      "redlib-collections" = {
        file = ../../secrets/hosts/ultraviolet/redlib-collections.age;
        owner = "root";
        group = "root";
        mode = "0400";
      };

      "x11vnc-password" = {
        file = ../../secrets/hosts/ultraviolet/x11vnc-password.age;
        owner = "joshsymonds";
        group = "users";
        mode = "0400";
      };

      "pob-server-api-key" = {
        file = ../../secrets/hosts/ultraviolet/pob-server-api-key.age;
        owner = "pob-server";
        group = "pob-server";
        mode = "0400";
      };

      "atticd-env" = {
        file = ../../secrets/hosts/ultraviolet/atticd-env.age;
        # atticd uses systemd DynamicUser=true, so atticd:atticd doesn't
        # exist at activation time. Root reads EnvironmentFile as PID 1
        # before dropping into the dynamic user.
        owner = "root";
        group = "root";
        mode = "0400";
      };
    };

    # Server-side bits only. consumer + publisher + push-token agenix come
    # from hosts/common.nix.
    services.atticd-cache = {
      enable = true;
      environmentFile = config.age.secrets."atticd-env".path;
      apiEndpoint = "http://ultraviolet:8081/";
      storagePath = "/mnt/atticd/storage";
      nfsStorage.enable = true;
      # Default allowlist is the hostname forms only. shrike's pre-switch
      # bootstrap can't resolve names (proot /etc/hosts is read-only until
      # the first switch manages /etc), so its seed uses the tailscale IP
      # form — admit it. Tailscale node IPs are stable.
      allowedHosts = [
        "ultraviolet"
        "ultraviolet:8081"
        "100.66.32.65"
        "100.66.32.65:8081"
      ];
      # Storage is now on the 13 TB NAS — be generous so cached builds aren't
      # rotated out before the next time we substitute against them.
      gcRetentionPeriod = "1 year";
      postgresql.enable = true;
    };

    services.savecraftPobServer = {
      enable = true;
      package = inputs.savecraft.packages.x86_64-linux.pob-server;
      apiKeyFile = config.age.secrets."pob-server-api-key".path;
      # PoB2 (Path of Exile 2) LuaJIT pool alongside PoE1. Each process
      # peaks ~145MB; poolSize 8 + pool2Size 4 defaults ≈ 1.7GB worst
      # case against 62GB — no contention.
      poe2Enable = true;
    };

    # Podman for media containers
    virtualisation.podman = {
      enable = true;
      dockerCompat = false;
      defaultNetwork.settings.dns_enabled = true;
      # Enable cgroup v2 for better container resource management
      enableNvidia = false; # Set to true if you have NVIDIA GPU
      extraPackages = [
        pkgs.podman-compose
        pkgs.podman-tui
      ];
    };

    virtualisation.oci-containers = {
      backend = "podman";
      containers = {};
    };

    # Environment
    environment = {
      systemPackages = with pkgs; [
        tailscale
        podman-tui
        jellyfin-ffmpeg
        chromium
        signal-cli
      ];
    };

    # https://nixos.wiki/wiki/FAQ/When_do_I_update_stateVersion
    system.stateVersion = "25.05";
  }
