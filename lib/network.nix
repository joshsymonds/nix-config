# Centralized network topology
#
# All host IPs, interfaces, gateways, and nameservers in one place.
# Hosts reference this file instead of hardcoding network values.
#
# Usage in a host:
#   let network = import ../../lib/network.nix; in { ... }
#   networking.defaultGateway = network.subnets.home.gateway;
#   networking.interfaces.${network.hosts.vermissian.interface}.ipv4.addresses = [ ... ];
{
  # Subnets
  subnets = {
    home = {
      prefix = "172.31.0";
      cidr = "172.31.0.0/24";
      prefixLength = 24;
      gateway = "172.31.0.1";
      nameservers = ["172.31.0.1"];
    };
    remote = {
      prefix = "192.168.1";
      cidr = "192.168.1.0/24";
      prefixLength = 24;
      gateway = "192.168.1.1";
      nameservers = ["8.8.8.8" "1.1.1.1"];
    };
  };

  # Infrastructure devices (not managed by nix, but referenced)
  infra = {
    nas = {
      ip = "172.31.0.100";
      shares = {
        video = "/volume1/video";
        music = "/volume1/music";
        books = "/volume1/books";
        backup = "/volume1/backup";
        creative = "/volume1/creative";
        atticd = "/volume1/atticd";
        # Questarr game library. Exported only to ultraviolet and gnomon.
        games = "/volume1/games";
        # Claude Code transcripts (per-host buckets under /mnt/claude/${HOST}/{personal,work}/).
        # Exported only to gnomon, ultraviolet, vermissian (see /etc/exports on blackbox).
        claude = "/volume1/claude";
      };
    };
    sonos-move = {
      ip = "172.31.0.32";
    };
    # Wired; DHCP-reserved in UniFi. HA's denonavr/heos entries discover it by SSDP/zeroconf.
    denon-avr = {
      ip = "172.31.0.111";
    };
    # WiiM streamers, wired and DHCP-reserved in UniFi (by Ethernet MAC). Every entry here is
    # allowed back into ultraviolet for UPnP event callbacks and Music Assistant streams
    # (hosts/ultraviolet/services/home-audio.nix).
    wiim = {
      living-room = {
        ip = "172.31.0.214"; # WiiM Pro Plus, optical into the Denon
      };
    };
    # Home Assistant Voice PE satellites, on Wi-Fi and DHCP-reserved in UniFi. HA's esphome
    # integration reaches them on 6053 (encrypted API).
    # A reservation alone does not opt a device into interruptible voice.
    voice = builtins.fromJSON (builtins.readFile ./voice-satellites.json);
  };

  # Managed hosts
  hosts = {
    ultraviolet = {
      ip = "172.31.0.200";
      interface = "enp0s31f6";
      subnet = "home";
    };
    bluedesert = {
      ip = "172.31.0.201";
      interface = "enp2s0";
      subnet = "home";
    };
    vermissian = {
      ip = "172.31.0.202";
      interface = "enp0s31f6";
      subnet = "home";
    };
    gnomon = {
      # Stable .80 (mirror in blackbox NFS export allowlists for
      # video/music/books/creative). No hardcoded interface — gnomon
      # uses systemd-networkd with `matchConfig.Name = "en*"` (same as
      # ultraviolet/vermissian), so the actual NIC name doesn't matter.
      ip = "172.31.0.80";
      subnet = "home";
    };
    echelon = {
      ip = "192.168.1.200";
      interface = "enp2s0";
      subnet = "remote";
    };
  };
}
