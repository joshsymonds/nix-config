let
  user = "joshsymonds";
  network = import ../../lib/network.nix;
  self = network.hosts.vermissian;
  subnet = network.subnets.${self.subnet};
in
  {
    inputs,
    lib,
    config,
    pkgs,
    ...
  }: {
    # You can import other NixOS modules here. atticd-cache comes via common.nix.
    imports = [
      ../../modules/services/cleanup-services.nix
      ../../modules/services/private-store.nix
      ../../modules/services/cloudflare-tunnel.nix
      ./disko.nix
      ../../modules/services/vada-shipping.nix
      ./hardware-configuration.nix
      ./vpn-exit.nix
      inputs.lanzaboote.nixosModules.lanzaboote

      # Headless-server hardening (BT module blacklist on top of fleet-wide)
      ../../modules/linux-base/server-hardening.nix
      ../../modules/linux-base/shutdown-hardening.nix
    ];

    services.privateStore.enable = true;

    fileSystems."/mnt/backup" = {
      device = "${network.infra.nas.ip}:${network.infra.nas.shares.backup}";
      fsType = "nfs";
      options = [
        "nofail"
        "noauto"
        "x-systemd.automount"
        "x-systemd.mount-timeout=10s"
        "x-systemd.idle-timeout=600"
      ];
    };

    services.cleanup-services = {
      enable = true;
      # Was 10G on the 884G disk (Sep 2026). On the 4TB drive, 50G per
      # project keeps months of warm objects and still bounds the total
      # (~250G across the usual five projects).
      homeBuildCacheMaxGB = 50;
    };

    # Performance tuning
    performance.profile = "dev";
    performance.cpuVendor = "amd";
    # BFQ so gate scopes running at IOWeight=10 yield the disk to interactive work
    performance.ioScheduler = "bfq";

    # Hardware setup
    hardware = {
      cpu = {
        amd.updateMicrocode = true;
      };
      graphics = {
        enable = true;
        extraPackages = with pkgs; [
          libva-vdpau-driver
        ];
      };
      enableAllFirmware = true;
    };

    # Host-specific nix settings (common.nix provides defaults)
    #
    # No GPU here, but this host consumes cudaSupport closures anyway:
    # ~/Personal/backlot's devenv builds torch/onnxruntime/opencv with
    # cudaSupport=true, and gnomon's system closure gets verified here
    # after flake bumps. Without the CUDA cache the first backlot entry
    # compiled that stack for 12 hours (Sep 15 2026) even though every
    # path was already in cache.nixos-cuda.org.
    nix.cudaCache.enable = true;

    networking = {
      useDHCP = false;
      useNetworkd = true;
      hostName = "vermissian";
      firewall = {
        enable = true;
        checkReversePath = "loose";
        trustedInterfaces = ["tailscale0"];
        allowedUDPPorts = [
          51820
          config.services.tailscale.port
        ];
        allowedTCPPorts = [
          22
          80
          443
          7080
        ];
        # netconsole from gnomon only; the rule is removed when the firewall stops.
        extraCommands = ''
          iptables -A nixos-fw -p udp -s ${network.hosts.gnomon.ip} --dport 6666 -j nixos-fw-accept
        '';
        extraStopCommands = ''
          iptables -D nixos-fw -p udp -s ${network.hosts.gnomon.ip} --dport 6666 -j nixos-fw-accept 2>/dev/null || true
        '';
      };
    };

    # Wired LAN comes up in 1-3s when the link is live; cap the wait so a
    # missing cable or dead switch doesn't hold network-online.target for
    # the full 120s default.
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

    # ── Boot: lanzaboote-signed UKI on the LUKS + btrfs-impermanence disk ──
    # Same stack as gnomon. linux-base turns systemd-boot on, so it needs
    # mkForce off here. Signing keys live in /var/lib/sbctl, which
    # ./disko.nix persists; they are staged there by
    # scripts/flash-vermissian.sh before nixos-install runs.
    #
    # LUKS unlock is TPM2 (PCR 7, Secure Boot policy) with the passphrase as
    # fallback — enrolled post-install with systemd-cryptenroll, nothing
    # declarative. Deliberately no FIDO2: this is a headless box that has to
    # come back from `update` reboots unattended, and it sits in Josh's line
    # of sight, so a touch-to-unlock token buys nothing over TPM2 + SB.
    boot.loader.systemd-boot.enable = lib.mkForce false;
    boot.loader.efi.canTouchEfiVariables = true;
    # 1s, not 0: still a window to catch the menu for a rollback on this
    # headless box, without spending 5s of every boot waiting on it.
    boot.loader.timeout = 1;
    boot.lanzaboote = {
      enable = true;
      pkiBundle = "/var/lib/sbctl";
      # Kernel + initrd here is ~40 MiB per generation (no GPU blobs), so 8
      # fits the module's 1 GiB ESP with room; gnomon's 4 was an NVIDIA
      # initramfs problem this host doesn't have.
      configurationLimit = 8;
    };
    # The systemd initrd tries the enrolled systemd-tpm2 token on its own;
    # tpm2-device=auto makes that explicit so a future systemd change can't
    # quietly drop it (same reasoning as gnomon's fido2-device=auto). If the
    # unseal fails (PCR 7 moved: SB keys changed or SB turned off) it falls
    # through to the passphrase prompt.
    boot.initrd.luks.devices.cryptroot.crypttabExtraOpts = ["tpm2-device=auto"];

    boot = {
      # aarch64 user-mode emulation (qemu binfmt), same as gnomon: lets this
      # host eval-check and build shrike's nix-on-droid closure. Agents do
      # repo work here, so shrike verification has to work here too.
      binfmt.emulatedSystems = ["aarch64-linux"];
      kernelModules = [
        "kvm-amd"
        "amdgpu"
      ];
      supportedFilesystems = [
        "ntfs"
        "nfs"
        "nfs4"
      ];
      kernelParams = [
        # amd_pstate=active is provided by performance module
      ];
    };

    users.users.joshsymonds.extraGroups = ["podman" "docker"];

    # user-1000.slice holds every user job. Keep it off CPUs 0/1 and their SMT
    # siblings 16/17, which stay with system services, and let system IO win
    # under contention.
    systemd.slices."user-1000" = {
      overrideStrategy = "asDropin";
      sliceConfig = {
        AllowedCPUs = "2-15,18-31";
        IOWeight = 75;
      };
    };

    # System services
    systemd.services = {
      "agenix-import-ssh-${user}" = let
        homeDir = "/home/${user}";
        sshKey = "${homeDir}/.ssh/github";
        sshPubKey = "${sshKey}.pub";
        ageDir = "${homeDir}/.config/agenix";
        privateOut = "${ageDir}/keys.txt";
        publicOut = "${ageDir}/keys.pub";
        defaultSshKey = "${homeDir}/.ssh/id_ed25519";
        defaultSshPub = "${defaultSshKey}.pub";
      in {
        description = "Convert ${user}'s SSH key to an Age identity";
        wantedBy = ["multi-user.target"];
        unitConfig = {
          ConditionPathExists = [
            sshKey
            sshPubKey
          ];
          StartLimitIntervalSec = 0;
        };
        serviceConfig = {
          Type = "oneshot";
          User = user;
          UMask = "0077";
          ExecStart = pkgs.writeShellScript "agenix-import-ssh-${user}" ''
            set -euo pipefail

            key="${sshKey}"
            pub="${sshPubKey}"
            age_dir="${ageDir}"
            private_out="${privateOut}"
            public_out="${publicOut}"

            mkdir -p "$age_dir"

            tmp_private="$(${pkgs.coreutils}/bin/mktemp "$age_dir/keys.txt.XXXXXX")"
            ${pkgs.ssh-to-age}/bin/ssh-to-age --private-key < "$key" > "$tmp_private"
            mv "$tmp_private" "$private_out"
            chmod 600 "$private_out"

            ${pkgs.ssh-to-age}/bin/ssh-to-age < "$pub" > "$public_out"
            chmod 600 "$public_out"

            if [ ! -e "${defaultSshKey}" ]; then
              ln -sf "$key" "${defaultSshKey}"
              ln -sf "$pub" "${defaultSshPub}"
            fi

            echo "Age identity written to $private_out"
            echo "Age public key:"
            cat "$public_out"
          '';
        };
      };

      remote-mounts = {
        description = "Check if remote mounts are available";
        after = [
          "network.target"
          "remote-fs.target"
        ];
        wantedBy = ["multi-user.target"];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${pkgs.bash}/bin/bash -c '${pkgs.coreutils}/bin/test -d /mnt/video'";
        };
      };
    };

    virtualisation = {
      # Podman for containers
      podman = {
        enable = true;
        dockerCompat = false; # Disable compat since we have real Docker
        defaultNetwork.settings.dns_enabled = true;
        # Enable cgroup v2 for better container resource management
        enableNvidia = false; # Set to true if you have NVIDIA GPU
        extraPackages = [
          pkgs.podman-compose
          pkgs.podman-tui
        ];
      };

      # Docker for development tools
      docker = {
        enable = true;
        enableOnBoot = true;
        # Use a separate storage driver to avoid conflicts
        storageDriver = "overlay2";
      };

      oci-containers = {
      };
    };

    age.secrets."cloudflared-token" = {
      file = ../../secrets/hosts/vermissian/cloudflared-token.age;
      owner = "cloudflared";
      group = "cloudflared";
      mode = "0400";
    };

    services = {
      tailscale = {
        enable = true;
        package = pkgs.tailscale;
        useRoutingFeatures = "server";
        openFirewall = true;
      };

      cloudflareTunnel = {
        enable = true;
        tokenFile = config.age.secrets."cloudflared-token".path;
      };

      savecraftDataRefresh.enable = true;
      savecraftDataRefresh.useWrangler = true;
      savecraftDataRefresh.repoPath = "/home/joshsymonds/Personal/savecraft";
      # Monthly (first Monday), not weekly: Magic data is set-paced and write-
      # heavy refreshes were pushing D1 rows-written past the free tier. Stale
      # data is fine at current usage. See the private savecraft repo's
      # nix/magic-data-refresh.nix.
      savecraftDataRefresh.onCalendar = "Mon *-*-1..7 04:00:00";
    };

    # Host-specific SSH settings
    services.openssh.settings = {
      X11Forwarding = true;
      StreamLocalBindUnlink = true;
    };

    # Environment
    environment = {
      systemPackages = with pkgs; [
        polkit
        pciutils
        hwdata
        cachix
        tailscale
        # Secure Boot key management for lanzaboote (sbctl status / verify).
        sbctl
        unar
        podman-tui
        chromium

        gcc
        gnumake
        grpcurl
        nodejs
        python3
        uv
        protobuf
        protoc-gen-go
        protoc-gen-go-grpc
        pkg-config
        openssl
        openssl.dev
        # Match the agy ACP build used for Vada's trial. Drop this override
        # when the main nixpkgs pin includes 1.5.21 or newer.
        (
          if lib.versionAtLeast antigravity-cli.version "1.5.21"
          then antigravity-cli
          else
            antigravity-cli.overrideAttrs {
              version = "1.5.21";
              src = fetchurl {
                url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/1.5.21-5949881047711744/linux-x64/cli_linux_x64.tar.gz";
                hash = "sha512-+z9OTFXK9pj6htV8GOzyANDc/mdxh0AeF1VJD/WvUi+GTygbZqckeohRvo8MnX/2p+GUJ0exbfXlCFbfB4p4RA==";
              };
            }
        )
        # The main pin's Muse Code 1.4.14 doesn't expose ACP.
        (
          if lib.versionAtLeast muse-code.version "1.4.25"
          then muse-code
          else
            muse-code.overrideAttrs {
              version = "1.4.25";
              src = fetchurl {
                name = "muse-code-1.4.25-x86_64-linux";
                url = "https://lookaside.facebook.com/lookaside/muse/download/?channel=muse&version=1.4.25-R9361.1&file=muse-x86-linux";
                hash = "sha256-wbco+5cyUDxeGGnjrS8sm9tbJjj7TPOY1uLEaqbY+Uo=";
              };
            }
        )
        (google-cloud-sdk.withExtraComponents [google-cloud-sdk.components.gke-gcloud-auth-plugin])
      ];

      variables = {
        PKG_CONFIG_PATH = "${pkgs.openssl.dev}/lib/pkgconfig";
        OPENSSL_DIR = "${pkgs.openssl.out}";
        OPENSSL_LIB_DIR = "${pkgs.openssl.out}/lib";
        OPENSSL_INCLUDE_DIR = "${pkgs.openssl.dev}/include";
      };
    };

    # https://nixos.wiki/wiki/FAQ/When_do_I_update_stateVersion
    system.stateVersion = "25.05";
  }
