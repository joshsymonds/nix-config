# vermissian's VPN exit (services.vpn-exit): one ProtonVPN WireGuard tunnel
# in a gluetun container. Host programs reach it through the loopback
# proxies: HTTP for ssh-vpn (home-manager/vpn-exit), SOCKS5 for bathhouse's
# crawl (~/Personal/bathhouse, default socks5://127.0.0.1:1080). Nothing
# here takes inbound peers, so no port forwarding: the whole server pool.
#
# The WireGuard key is this host's own Proton certificate ("vermissian",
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
    protonvpn = {
      updaterEmailFile = config.age.secrets."protonvpn-updater-email".path;
      updaterPasswordFile = config.age.secrets."protonvpn-updater-password".path;
    };
    httpProxy.enable = true;
    socksProxy.enable = true;
  };

  age.secrets = {
    "protonvpn-privatekey" = {
      file = ../../secrets/hosts/vermissian/protonvpn-privatekey.age;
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
