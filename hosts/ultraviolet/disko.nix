# ultraviolet disk layout — the 2TB Crucial P310 NVMe that came out of gnomon,
# LUKS2-encrypted btrfs with impermanence (same module as gnomon and
# vermissian). Installed from the running system on the old Transcend SATA
# drive by scripts/flash-ultraviolet.sh.
#
# The `device` path is serial-locked (the vermissian/stygianlibrary pattern):
# the install runs with the old drive still in the box, so the config itself
# must be incapable of naming the wrong disk. disko fails with "device not
# found" rather than touching anything else.
{
  config,
  lib,
  ...
}: {
  imports = [
    ../../modules/disko/btrfs-impermanence.nix
  ];

  # Where disko's install scripts mount the target. Not /mnt: nine NFS shares
  # are mounted under /mnt on this host, and disko's destroy step starts with
  # `umount -R <root>`. `disko --flake` takes this from the config and ignores
  # its --root-mountpoint flag. Install-time only; the booted system's mounts
  # come from fileSystems.
  disko.rootMountPoint = "/newroot";

  btrfs-impermanence = {
    enable = true;
    device = "/dev/disk/by-id/nvme-CT2000P310SSD8_25405384C3D7";
    luks.enable = true;
    # disko reads the install-time passphrase from here. /run is tmpfs; the
    # module default (/tmp/secret.key) would land on the old drive's
    # unencrypted ext4 here, since /tmp is not tmpfs on this host.
    luks.passwordFile = "/run/ultraviolet-luks-install.key";
    # The ext4 install had a 9G swap partition in front of zram; 64G of RAM
    # and a 2TB disk make 16G the comfortable floor.
    swapSizeGiB = 16;

    persistDirectories = [
      "/etc/age"
      # All of /var/lib, not a per-service list. This host gains services
      # often (40+ under ./services), and a missed entry here would lose that
      # service's state silently at the next reboot. Impermanence still wipes
      # the rest of / (/etc, /var/cache, /var/tmp, /srv, ...) every boot.
      # Covers /var/lib/nixos (uid/gid maps), /var/lib/systemd, /var/lib/sbctl
      # (lanzaboote signing keys), /var/lib/private (DynamicUser state),
      # /var/lib/containers (root podman), /var/lib/postgresql, /var/lib/hass.
      "/var/lib"
      # Bind-mounted into the jellyseerr and bazarr containers as their
      # /config (./services/jellyseerr.nix, ./services/bazarr.nix); real app
      # state that happens to live under /etc.
      "/etc/jellyseerr"
      "/etc/bazarr"
      # root's ~/.ssh, ~/.config and shell history.
      "/root"
    ];

    persistFiles =
      [
        "/etc/machine-id"
        "/etc/adjtime"
        # Private Voice PE binding only. Readiness and session state must not survive boot.
        "/etc/living-room-voice/devices.json"
      ]
      # Every host key sshd serves (rsa, ed25519, mldsa44-ed25519 today), so
      # none of them rotates on reboot. gnomon/vermissian persist only the
      # ed25519 pair and regenerate the others every boot.
      ++ lib.concatMap (k: [k.path "${k.path}.pub"]) config.services.openssh.hostKeys;
  };
}
