# Whole-house audio: Music Assistant, plus the firewall openings the speakers and phones need to
# reach ultraviolet.
#
# Home Assistant talks to the WiiMs through its core `wiim` integration and to Music Assistant
# through its `music_assistant` integration (both enabled in ../home-assistant.nix). Music
# Assistant drives the WiiMs natively (LinkPlay multiroom sync) and links each WiiM's AirPlay and
# Cast endpoints to that same player. Gnomon joins over AirPlay 2
# (hosts/gnomon/airplay-receiver.nix), the protocol it shares with the WiiMs, so MA can sync it
# with them in one group.
#
# Inbound traffic from the speakers, opened only to their reserved addresses:
#   - UPnP event callbacks. The `wiim` library (used by both HA and MA) starts one
#     notify server per device on an ephemeral port, so speakers have to be able to
#     reach any ephemeral port.
#   - Audio pulls from MA's stream server, plus AirPlay's UDP timing and control channels, which
#     use ephemeral ports too.
# Inbound from phones and computers anywhere on the LAN: the Spotify app connecting to MA's
# Spotify Connect devices (spotify_connect provider).
{
  lib,
  pkgs,
  ...
}: let
  network = import ../../../lib/network.nix;

  # Everything MA streams to: the WiiMs, plus gnomon's AirPlay 2 receiver.
  speakerIps =
    lib.mapAttrsToList (_: speaker: speaker.ip) network.infra.wiim
    ++ [network.hosts.gnomon.ip];

  # MA's default stream port (8097) is taken by Caddy's playroom listener on loopback, and MA binds
  # its stream server on 0.0.0.0, so the two collide.
  streamPort = 8098;
  webPort = 8095;

  # go-librespot, MA's Spotify Connect engine, accepts the Spotify app's connection on a
  # zeroconf port. MA leaves that port random, which would mean opening the whole ephemeral range
  # to the LAN. The patch draws each daemon's port from this range instead (same mechanism MA
  # uses for the daemons' loopback API ports), so only the range is opened. A plain patch fails
  # the build if an MA update moves this code, rather than silently going back to random ports.
  spotifyConnectPorts = "38910:38999";
  musicAssistant = pkgs.music-assistant.overrideAttrs (old: {
    patches = (old.patches or []) ++ [./music-assistant-spotify-connect-port.patch];
  });
in {
  services.music-assistant = {
    enable = true;
    package = musicAssistant;
    providers = [
      "wiim" # native WiiM/LinkPlay control and multiroom sync
      "airplay" # AirPlay 2: gnomon, and the WiiMs' AirPlay side for groups that include it
      "chromecast" # Cast endpoints (the WiiMs'; any Cast speaker added later)
      "spotify" # library + playback; needs MASS_APP_VAR_SPOTIFY_CLIENT_ID before it can log in
      "spotify_connect" # MA players and groups as Spotify Connect devices (go-librespot engine)
    ];
    # Ports are opened below, restricted by source, instead of to everyone.
    openFirewall = false;
  };

  # The stream server's port and bind address live in MA's settings.json
  # (core/streams/values/bind_port, bind_ip), not on the command line. Merge them in before every
  # start so they can't drift.
  #
  # The bind address is pinned to the LAN IP rather than MA's 0.0.0.0 default. With a wildcard
  # bind, MA has no "player-facing" address to give helpers, so go-librespot advertises its
  # Spotify Connect device on every interface. ultraviolet's mDNS record then resolved to the
  # podman bridge (10.88.0.1), and phones hung on "connecting". Pinned, the advertisement stays
  # on the LAN interface.
  systemd.services.music-assistant.serviceConfig.ExecStartPre = [
    (pkgs.writeShellScript "music-assistant-streams-config" ''
      set -euo pipefail
      settings=/var/lib/music-assistant/settings.json
      [ -s "$settings" ] || echo '{}' > "$settings"
      ${lib.getExe pkgs.jq} \
        '.core.streams.domain = "streams"
         | .core.streams.values.bind_port = ${toString streamPort}
         | .core.streams.values.bind_ip = "${network.hosts.ultraviolet.ip}"' \
        "$settings" > "$settings.tmp"
      mv "$settings.tmp" "$settings"
    '')
  ];

  networking.firewall.extraCommands =
    lib.concatMapStrings (ip: ''
      iptables -A nixos-fw -s ${ip} -p tcp --dport ${toString streamPort} -j nixos-fw-accept
      iptables -A nixos-fw -s ${ip} -p tcp --dport 32768:65535 -j nixos-fw-accept
      iptables -A nixos-fw -s ${ip} -p udp --dport 32768:65535 -j nixos-fw-accept
    '')
    speakerIps
    + ''
      iptables -A nixos-fw -s ${network.subnets.home.cidr} -p tcp --dport ${spotifyConnectPorts} -j nixos-fw-accept
    '';

  # Web UI and API. Home Assistant connects to MA on localhost directly.
  services.caddy.virtualHosts."music.home.husbuddies.gay".extraConfig = ''
    reverse_proxy localhost:${toString webPort}
    import cloudflare
  '';
}
