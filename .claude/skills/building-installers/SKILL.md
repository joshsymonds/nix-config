---
name: building-installers
description: Installs NixOS onto a disk for a host in this fleet — the kit-partition installer ISO, or the per-host self-install and clone scripts. Use when creating installer USBs, reinstalling a host, moving a host to a new disk, or troubleshooting an install.
---

# Installing a host onto a disk

Every installed NixOS host here uses one disk layout:
`modules/disko/btrfs-impermanence.nix` (GPT: 1G ESP + LUKS2 at 4096-byte
sectors → btrfs, @root rolled back to @root-blank each boot, state under
/persist) with lanzaboote and TPM2 (PCR 7) unlock. The legacy label-based
ext4 `autoInstaller` is gone; ultraviolet was its last user.

## Pick the path

| Situation | Path | Example |
|---|---|---|
| Host is running and the new disk can sit beside the old one | Self-install from the running system: disko onto a serial-locked by-id path, identity copied, nixos-install, rsync of state | `scripts/flash-vermissian.sh`, `scripts/flash-ultraviolet.sh` |
| Same host, new disk, keep the filesystem exactly | Block clone of the decrypted btrfs into a fresh LUKS2 container, from a live USB | `scripts/clone-gnomon.sh` |
| Build a disk for another machine in an enclosure | Flash from a host that has the closure | `scripts/flash-stygianlibrary.sh` |
| Bare machine, no running system | Installer ISO + kit (`nix build .#installerIso`; kit from `scripts/prepare-host-kit.sh`) | `modules/installer-iso/`, `hosts/gnomon/disko.nix` sentinel |

Read the chosen script's header before running it; each documents its
preconditions and its stages.

## Invariants (every path)

- **Identity is carried, never regenerated.** Copy the SSH host keys and
  `/etc/age/<host>.agekey` into `/persist`. `secrets/keys.nix` references the
  agekey's public key; a new agekey means re-keying every secret for the host.
  During nixos-install the agekey must also be visible at
  `<root>/etc/age/` (bind-mount the persist dir, or copy it): agenix decrypts
  in the install-time chroot activation.
- **@root-blank** is taken right after disko, before anything is installed:
  `btrfs subvolume snapshot -r <top>/@root <top>/@root-blank`. Without it the
  first boot fails in the initrd rollback.
- **sbctl keys** go in `/persist/var/lib/sbctl` (lanzaboote's `pkiBundle`)
  before nixos-install, or every later rebuild fails to sign.
- **Partlabels.** The module's partitions are `disk-main-ESP` /
  `disk-main-root`, and both disko and the booted system address them by
  partlabel. Two disks built from this module must never be attached at once
  with those labels; give the new disk temporary labels or have the old disk
  use different ones.
- **Serial-lock the disko device** (`/dev/disk/by-id/...`) whenever the old
  disk is attached during the install, and resolve destructive targets by
  by-id path, never `nvmeN`: numbering changes once two NVMe drives are in.
- **disko reads the LUKS passphrase from `/tmp/secret.key`** (the module's
  `luks.passwordFile`); it does not prompt.
- **Don't mount the target at `/mnt`** on hosts with NFS mounts under `/mnt`
  (ultraviolet, vermissian). Set `disko.rootMountPoint` in the host config:
  `disko --flake` builds its scripts from it and ignores `--root-mountpoint`,
  and its destroy step starts with `umount -R` on that root.
- **TPM2 enrollment comes last**, after Secure Boot is on with the final keys:
  `systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=7 <luks-partition>`.
- **Build a host's closure on that host** (`modules/nix/own-builds.nix`).
