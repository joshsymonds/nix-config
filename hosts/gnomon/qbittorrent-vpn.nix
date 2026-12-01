# gnomon composition of services.qbittorrent-vpn. qBittorrent joins the
# host's VPN exit (vpn-exit.nix), so its traffic and DNS leave through
# ProtonVPN behind gluetun's killswitch, and the exit's forwarded port
# becomes its listen port. The WebUI password lives in qBittorrent's own
# config under /var/lib/qbittorrent; the agenix copy must match it.
{config, ...}: {
  imports = [
    ../../modules/services/qbittorrent-vpn.nix
  ];

  services.qbittorrent-vpn = {
    enable = true;

    timezone = "America/Los_Angeles";
    webUIPasswordFile = config.age.secrets."qbittorrent-webui-password".path;

    # Downloads land in the user's home so files are immediately usable
    # without juggling /var/lib ownership. @home is persistent on
    # gnomon's btrfs-impermanence layout, so this survives @root rollback
    # natively (no /persist bind-mount needed).
    downloadsDir = "/home/joshsymonds/Downloads/torrents";
  };

  age.secrets."qbittorrent-webui-password" = {
    file = ../../secrets/hosts/gnomon/qbittorrent-webui-password.age;
    owner = "root";
    mode = "0600";
  };
}
