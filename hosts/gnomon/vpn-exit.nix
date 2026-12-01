# gnomon's VPN exit (services.vpn-exit): one ProtonVPN WireGuard tunnel in a
# gluetun container. qBittorrent joins its netns (qbittorrent-vpn.nix) and
# gets the exit's forwarded port (NAT-PMP) as its listen port; the loopback
# HTTP proxy is for host programs (home-manager/vpn-exit: firefox-vpn,
# ssh-vpn).
#
# The WireGuard key is this host's own Proton certificate ("gnomon",
# NAT-PMP on, NetShield off; account.proton.me → VPN → WireGuard), good on
# every Proton server. Proton certificates expire after a year: extend or
# regenerate it there and re-encrypt protonvpn-privatekey.age.
{
  config,
  pkgs,
  ...
}: {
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
    # Loopback only: for this machine's programs, not the LAN.
    httpProxy.enable = true;
  };

  age.secrets = {
    "protonvpn-privatekey" = {
      file = ../../secrets/hosts/gnomon/protonvpn-privatekey.age;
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
