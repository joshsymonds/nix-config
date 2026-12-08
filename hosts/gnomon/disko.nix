# gnomon disk layout — single 4TB NVMe (SanDisk Optimus GX PRO 8100, M2A_CPU,
# PCIe 5.0 x4), LUKS-encrypted btrfs with impermanence. Moved here from the
# original 2TB Crucial P310 on 2026-12-07 by scripts/clone-gnomon.sh: a block
# clone of the btrfs, so the filesystem still dates from the original install
# but sits in a LUKS2 container with 4096-byte sectors on a 4K-LBA namespace.
#
# The `device` path is a sentinel that bootstrap.sh substitutes at install time
# by reading the kit's manifest.env (which the prep step records based on what
# `lsblk` reveals on the target). Until then, this file evaluates as a plain
# string — flake check is happy, disko is not run at eval time.
{...}: {
  imports = [
    ../../modules/disko/btrfs-impermanence.nix
  ];

  btrfs-impermanence = {
    enable = true;
    device = "/dev/disk/by-id/REPLACE-AT-INSTALL";
    luks.enable = true;
    swapSizeGiB = 32;

    # /etc/ssh is NOT a directory-bind — that whole-dir bind hides
    # NixOS-generated sshd_config + authorized_keys.d/<user>. We persist
    # only the host keys via persistFiles below; everything else in
    # /etc/ssh stays NixOS-managed (regenerated each boot from declarative
    # config). /var/lib/sbctl persisted so lanzaboote's signing keys
    # survive @root-blank rollback (without this, every nh os switch
    # fails with "Failed to read public key from /var/lib/sbctl/keys/db/db.pem").
    persistDirectories = [
      "/etc/age"
      "/var/lib/nixos"
      "/var/lib/systemd"
      "/var/lib/bluetooth"
      "/var/lib/upower"
      "/var/lib/colord"
      "/var/lib/sbctl"
      "/var/lib/tailscale"
      # Preserve WARP enrollment and device state across root rollback.
      "/var/lib/cloudflare-warp"
      # nix-flatpak installs system Flatpaks here. Without persistence,
      # @root-blank rollback wipes the OSTree repo + state file every boot
      # and the activation re-downloads runtimes (~500 MB+) every time.
      # Per-user state (~/.var/app/...) lives on @home and survives natively.
      "/var/lib/flatpak"
      # services.vpn-exit + services.qbittorrent-vpn — listed
      # unconditionally because empty dirs in /persist cost nothing while
      # the services are disabled. When enabled, gluetun caches server
      # lists here and qbittorrent stores
      # torrent state + resume data + the WebUI password under /config.
      # Downloads themselves land in ~/Downloads/torrents (on @home,
      # persistent natively).
      "/var/lib/gluetun"
      "/var/lib/qbittorrent"
      # Root podman's image store (graphroot). Without it @root rollback
      # empties the store, so every boot re-pulls the gluetun +
      # qbittorrent images before the tunnel can come up — a boot with no
      # network or a Docker Hub rate limit leaves qbittorrent down.
      # Rootless podman (ComfyUI) keeps its store under ~/.local/share on
      # @home and needs nothing here.
      "/var/lib/containers"
      # Docker (kind/ctlptl for marvin-blackbox): images, volumes and build
      # cache the blackbox warm-cache design depends on. The persist backing
      # was created with `chattr +C` so overlay2 layers are nodatacow, as on
      # vermissian (hosts/vermissian/disko.nix).
      "/var/lib/docker"
      # services.inference-stack — llama-swap GGUF store + Open-WebUI state.
      # GGUFs land under /var/lib/llama-models (fetch-llama-models.service
      # downloads them on activation; ~15-25 GB each). Open-WebUI persists
      # chat history, RAG embeddings, and uploaded files (personas live
      # here too — never in git) under /var/lib/open-webui. Both are
      # system-owned so plain listOf-str entries work.
      "/var/lib/llama-models"
      "/var/lib/open-webui"
      # NOTE: /var/lib/comfyui is intentionally NOT here — it needs
      # user-owned persist backing for rootless podman, so it's declared
      # in hosts/gnomon/default.nix via impermanence's native
      # per-directory ownership instead of this listOf-str path.
    ];

    persistFiles = [
      "/etc/machine-id"
      "/etc/adjtime"
      "/etc/ssh/ssh_host_ed25519_key"
      "/etc/ssh/ssh_host_ed25519_key.pub"
    ];
  };
}
