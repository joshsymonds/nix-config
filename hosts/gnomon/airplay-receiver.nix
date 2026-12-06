# AirPlay 2 receiver, system half. With it, gnomon's speakers join Music Assistant's synced
# whole-house groups. AirPlay 2 is the protocol MA shares between gnomon and the WiiMs.
#
# shairport-sync itself runs as a home-manager user service (home-manager/hosts/gnomon.nix) so
# it plays into the desktop PipeWire session. AirPlay audio is just another stream on the
# default sink, mixed with whatever else is playing. This file provides what a user service
# can't:
#   - nqptp, the AirPlay 2 timing daemon. It needs exclusive use of UDP 319/320, so it runs as
#     a system service (the upstream unit ships in the package: DynamicUser plus
#     CAP_NET_BIND_SERVICE).
#   - avahi, which shairport-sync uses to advertise the receiver over mDNS.
#   - firewall openings from the home LAN only, using shairport-sync's own AirPlay 2 port list
#     (TROUBLESHOOTING.md): 319-320/udp, 3689/tcp, 5000/tcp, 7000/tcp, 6000-6009/udp, and the
#     ephemeral range on both TCP and UDP.
{pkgs, ...}: let
  network = import ../../lib/network.nix;
  lan = network.subnets.home.cidr;

  rules = [
    "-p udp --dport 319:320"
    "-p tcp --dport 3689"
    "-p tcp --dport 5000"
    "-p tcp --dport 7000"
    "-p udp --dport 6000:6009"
    "-p tcp --dport 32768:60999"
    "-p udp --dport 32768:60999"
  ];
in {
  systemd.packages = [pkgs.nqptp];
  systemd.services.nqptp.wantedBy = ["multi-user.target"];

  services.avahi = {
    enable = true;
    openFirewall = true; # mDNS, 5353/udp
    publish = {
      enable = true;
      userServices = true; # shairport-sync registers its service through avahi's D-Bus API
    };
  };

  networking.firewall = {
    extraCommands = builtins.concatStringsSep "\n" (map (r: "iptables -A nixos-fw ${r} -s ${lan} -j nixos-fw-accept") rules);
    extraStopCommands = builtins.concatStringsSep "\n" (map (r: "iptables -D nixos-fw ${r} -s ${lan} -j nixos-fw-accept 2>/dev/null || true") rules);
  };
}
