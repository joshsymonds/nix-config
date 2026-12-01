# ultraviolet's VPN exit (services.vpn-exit): one ProtonVPN WireGuard tunnel
# in a gluetun container. SABnzbd (sabnzbd-vpn.nix) and qBittorrent
# (qbittorrent.nix) join its netns. The exit forwards a port (NAT-PMP), and
# qbittorrent-vpn's hook hands it to qBittorrent as its listen port. The
# HTTP proxy is published on the LAN for other devices and testing.
#
# The WireGuard key is this host's own Proton certificate ("ultraviolet",
# NAT-PMP on, NetShield off; account.proton.me → VPN → WireGuard), good on
# every Proton server. Proton certificates expire after a year: extend or
# regenerate it there and re-encrypt protonvpn-privatekey.age.
{
  config,
  pkgs,
  ...
}: let
  network = import ../../lib/network.nix;
in {
  imports = [
    ../../modules/services/vpn-exit.nix
  ];

  services.vpn-exit = {
    enable = true;
    serviceProvider = "protonvpn";
    serverCities = "Los Angeles";
    privateKeyFile = config.age.secrets."protonvpn-privatekey".path;
    # Every Proton WireGuard key gets this interface address: not a secret.
    addressesFile = "${pkgs.writeText "protonvpn-addresses" "10.2.0.2/32"}";
    # Only P2P servers then; the hook comes from qbittorrent-vpn.
    portForwarding.enable = true;
    protonvpn = {
      updaterEmailFile = config.age.secrets."protonvpn-updater-email".path;
      updaterPasswordFile = config.age.secrets."protonvpn-updater-password".path;
    };
    httpProxy = {
      enable = true;
      address = null;
    };
    # LAN proxy clients: without this the killswitch drops replies to them.
    firewallOutboundSubnets = [network.subnets.home.cidr];
  };

  age.secrets = {
    "protonvpn-privatekey" = {
      file = ../../secrets/hosts/ultraviolet/protonvpn-privatekey.age;
      owner = "root";
      mode = "0600";
    };
    "protonvpn-updater-email" = {
      file = ../../secrets/shared/protonvpn-updater-email.age;
      owner = "root";
      mode = "0600";
    };
    "protonvpn-updater-password" = {
      file = ../../secrets/shared/protonvpn-updater-password.age;
      owner = "root";
      mode = "0600";
    };
  };
}
