{
  config,
  inputs,
  lib,
  ...
}: let
  cfg = config.btrfs-impermanence;

  # discard=async: continuous background TRIM as extents free, paired with
  # the LUKS allowDiscards passthrough below. This is what makes the weekly
  # `services.fstrim` batch redundant — and on a DRAM-less SSD that batch is
  # a multi-minute 100%-util stall (worse on resume, where Persistent=
  # replays it) — so fstrim is disabled in the config block. Set explicitly
  # rather than trusting a kernel default: CachyOS enables discard=async,
  # mainline may not, and TRIM is too important to leave to luck.
  persistentMountOptions = ["compress=zstd:3" "noatime" "discard=async"];

  # btrfs subvolumes: @root is ephemeral (rolled back to @root-blank each boot).
  # @home/@nix/@persist/@log/@swap are persistent.
  rootSubvolumes =
    {
      "@root" = {
        mountpoint = "/";
        mountOptions = persistentMountOptions;
      };
      "@home" = {
        mountpoint = "/home";
        mountOptions = persistentMountOptions;
      };
      "@nix" = {
        mountpoint = "/nix";
        mountOptions = persistentMountOptions;
      };
      "@persist" = {
        mountpoint = "/persist";
        mountOptions = persistentMountOptions;
      };
      "@log" = {
        mountpoint = "/var/log";
        mountOptions = persistentMountOptions;
      };
    }
    // lib.optionalAttrs (cfg.swapSizeGiB > 0) {
      "@swap" = {
        mountpoint = "/.swapvol";
        swap.swapfile.size = "${toString cfg.swapSizeGiB}G";
      };
    };

  # sectorsize/nodesize are mkfs.btrfs's defaults on x86_64 today; pinned
  # so the on-disk geometry can't drift with a btrfs-progs default change.
  # sectorsize must be >= the logical block size underneath, which is 4096
  # once LUKS runs with luks.sectorSize = 4096.
  btrfsContent = {
    type = "btrfs";
    extraArgs = ["-L" "nixos" "-f" "--sectorsize" "4096" "--nodesize" "16384"];
    subvolumes = rootSubvolumes;
  };
in {
  imports = [
    inputs.disko.nixosModules.disko
    inputs.impermanence.nixosModules.impermanence
  ];

  options.btrfs-impermanence = {
    enable = lib.mkEnableOption "btrfs subvolume layout + impermanence rollback";

    rollback.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Wipe @root back to @root-blank in initrd on every boot. Disable on
        disposable rigs where persisting @root is preferable to wiping it
        (e.g. a VFIO test host whose /var/lib/libvirt VM definitions should
        survive reboots). Disabling keeps the subvolume layout and /persist
        bind-mounts; it only drops the initrd rollback service.
      '';
    };

    device = lib.mkOption {
      type = lib.types.str;
      example = "/dev/disk/by-id/nvme-...";
      description = "Block device path. Use a /dev/disk/by-id/... path for stability.";
    };

    luks = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "LUKS-encrypt the btrfs partition.";
      };
      name = lib.mkOption {
        type = lib.types.str;
        default = "cryptroot";
        description = "Mapper name for the LUKS device.";
      };
      passwordFile = lib.mkOption {
        type = lib.types.str;
        default = "/tmp/secret.key";
        description = "Path to file containing LUKS password (only read during disko install).";
      };
      sectorSize = lib.mkOption {
        type = lib.types.enum [512 4096];
        default = 4096;
        description = ''
          LUKS2 encryption sector size, passed to luksFormat as --sector-size.
          cryptsetup only picks 4096 on its own when the drive reports 4096-byte
          physical sectors; 512e NVMe drives (Crucial P310 and most consumer
          drives) report 512 and got 512-byte crypto sectors, i.e. 8x the
          dm-crypt operations per 4K btrfs block. 4096 works on any drive
          whose logical block size is 512 or 4096. Only read at format time;
          changing it does nothing to an existing install.
        '';
      };
    };

    swapSizeGiB = lib.mkOption {
      type = lib.types.int;
      default = 32;
      description = "Swap subvolume size in GiB. Set to 0 to disable swap.";
    };

    persistDirectories = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "/etc/ssh"
        "/etc/age"
        "/var/lib/nixos"
        "/var/lib/systemd"
      ];
      description = "Directories bind-mounted from /persist into the ephemeral root every boot.";
    };

    persistFiles = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "/etc/machine-id"
        "/etc/adjtime"
      ];
      description = "Files bind-mounted from /persist into the ephemeral root every boot.";
    };
  };

  config = lib.mkIf cfg.enable {
    disko.devices.disk.main = {
      type = "disk";
      device = cfg.device;
      content = {
        type = "gpt";
        partitions = {
          ESP = {
            size = "1G";
            type = "EF00";
            content = {
              type = "filesystem";
              format = "vfat";
              mountpoint = "/boot";
              mountOptions = ["umask=0077"];
            };
          };
          root = {
            size = "100%";
            content =
              if cfg.luks.enable
              then {
                type = "luks";
                name = cfg.luks.name;
                passwordFile = cfg.luks.passwordFile;
                extraFormatArgs = ["--type" "luks2" "--sector-size" (toString cfg.luks.sectorSize)];
                settings.allowDiscards = true;
                content = btrfsContent;
              }
              else btrfsContent;
          };
        };
      };
    };

    # Rollback @root to @root-blank in initrd, before sysroot.mount.
    # Requires a one-time @root-blank snapshot taken manually at install:
    # `btrfs subvolume snapshot -r /mnt/@root /mnt/@root-blank`.
    boot.initrd.systemd.services.rollback-root = lib.mkIf cfg.rollback.enable {
      description = "Roll @root back to @root-blank";
      wantedBy = ["initrd.target"];
      after = lib.optional cfg.luks.enable "systemd-cryptsetup@${cfg.luks.name}.service";
      before = ["sysroot.mount"];
      unitConfig.DefaultDependencies = "no";
      serviceConfig.Type = "oneshot";
      script = let
        device =
          if cfg.luks.enable
          then "/dev/mapper/${cfg.luks.name}"
          else "/dev/disk/by-label/nixos";
      in ''
        mkdir -p /mnt
        # -t btrfs is load-bearing on the non-LUKS path. With luks.enable
        # the service is ordered after systemd-cryptsetup@, which has already
        # forced the btrfs module to load (and the mapper node to exist) by
        # the time we mount. Without LUKS there is no such barrier, so an
        # untyped `mount` runs before the btrfs module is loaded and fails
        # with "no valid filesystem type specified". Naming the type makes
        # mount request_module("btrfs") itself, removing the race.
        mount -t btrfs -o subvol=/ ${device} /mnt
        btrfs subvolume list -o /mnt/@root | cut -f9 -d' ' | while read sv; do
          btrfs subvolume delete "/mnt/$sv"
        done
        btrfs subvolume delete /mnt/@root
        btrfs subvolume snapshot /mnt/@root-blank /mnt/@root
        umount /mnt
      '';
    };

    # Bind-mounts from /persist into the ephemeral root.
    environment.persistence."/persist" = {
      hideMounts = true;
      directories = cfg.persistDirectories;
      files = cfg.persistFiles;
    };

    # /persist needs to exist as a mountpoint root before bind-mounts run.
    fileSystems."/persist".neededForBoot = true;

    # These btrfs mounts use discard=async (persistentMountOptions), so TRIM
    # happens continuously and the weekly fstrim batch is pure redundancy —
    # and on a DRAM-less SSD that batch pins the drive at 100% util for
    # minutes. Disabling it here (rather than in common.nix) scopes the
    # change to exactly the btrfs-impermanence hosts; ext4 hosts have no
    # continuous discard and keep common.nix's default fstrim as their only
    # TRIM path. mkDefault in common.nix means a plain `false` wins here.
    services.fstrim.enable = false;

    # Persist bind-mounts that the new initrd-init flow can rely on. NixOS
    # unstable runs `activate` inside `chroot /sysroot` BEFORE stage-2,
    # so any activation snippet that reads from a /persist-backed path
    # (agenix decrypt of /etc/age/<host>.agekey, lanzaboote signing keys
    # in /var/lib/sbctl, …) sees an empty target unless the bind-mount
    # was already wired in initrd. Impermanence's own initrd path only
    # covers persistDirectories whose path is in NixOS's static
    # `pathsNeededForBoot` list (/, /etc, /var, /var/lib, /var/lib/nixos,
    # /usr, …) — the rest get mounted only at stage-2, too late for
    # initrd-chroot activation. We add the missing ones here.
    #
    # Why this matters: the original incident was an agenix snippet for
    # atticd-push-token failing because /etc/age wasn't bound in initrd,
    # which made `set -e` propagate, which made `activate` exit early,
    # which made switch-root fail with no init in /sysroot. Mounting
    # everything up front prevents the same shape of failure for any
    # future activation step that reads /persist-backed config.
    boot.initrd.systemd.mounts = let
      # Mirror lib/utils.nix's `pathsNeededForBoot` so we don't duplicate
      # impermanence's own initrd mounts. (We can't read it cleanly from
      # _module.args.utils without making this module non-portable.)
      stdNeededForBoot = [
        "/"
        "/usr"
        "/usr/local"
        "/nix"
        "/nix/store"
        "/var"
        "/var/log"
        "/var/lib"
        "/var/lib/nixos"
        "/etc"
      ];
      extras = lib.filter (d: !(builtins.elem d stdNeededForBoot)) cfg.persistDirectories;
    in
      map (dir: {
        wantedBy = ["initrd.target"];
        before = ["initrd-nixos-activation.service"];
        where = "/sysroot${dir}";
        what = "/sysroot/persist${dir}";
        unitConfig.DefaultDependencies = "no";
        type = "none";
        options = "bind";
      })
      extras;
  };
}
