# Whole-house audio: Music Assistant, plus the firewall openings the speakers need to reach
# ultraviolet.
#
# Home Assistant talks to the WiiMs through its core `wiim` integration and to Music Assistant
# through its `music_assistant` integration (both enabled in ../home-assistant.nix). Music
# Assistant drives the WiiMs natively (LinkPlay multiroom sync) and links each WiiM's AirPlay and
# Cast endpoints to that same player; Cast/AirPlay-only speakers become Universal Players.
#
# Two kinds of inbound traffic come from the speakers:
#   - UPnP event callbacks. The `wiim` library (used by both HA and MA) starts one
#     notify server per device on an ephemeral port, so speakers have to be able to
#     reach any ephemeral port.
#   - Audio pulls from Music Assistant's stream server, plus AirPlay's UDP timing and control
#     channels, which use ephemeral ports too.
# These are opened only to the speakers' reserved addresses, not to the whole LAN.
{
  lib,
  pkgs,
  ...
}: let
  network = import ../../../lib/network.nix;

  # Everything MA streams to: the WiiMs, plus gnomon's AirPlay 2 receiver
  # (hosts/gnomon/airplay-receiver.nix).
  speakerIps =
    lib.mapAttrsToList (_: speaker: speaker.ip) network.infra.wiim
    ++ [network.hosts.gnomon.ip];

  # MA's default stream port (8097) is taken by Caddy's playroom listener on loopback, and MA binds
  # its stream server on 0.0.0.0, so the two collide.
  streamPort = 8098;
  webPort = 8095;
in {
  services.music-assistant = {
    enable = true;
    providers = [
      "wiim" # native WiiM/LinkPlay control and multiroom sync
      "chromecast" # JBL Boombox 3 Wi-Fi, and the Cast endpoints of the WiiMs
      "airplay" # AirPlay 2 endpoints (JBL, WiiMs) for mixed-protocol groups
      "spotify" # library + playback; needs MASS_APP_VAR_SPOTIFY_CLIENT_ID before it can log in
    ];
    # Ports are opened below, restricted to the speakers, instead of to everyone.
    openFirewall = false;
  };

  # The stream port lives in MA's settings.json (core/streams/values/bind_port), not on the
  # command line. Merge it in before every start so it can't drift back to 8097.
  systemd.services.music-assistant.serviceConfig.ExecStartPre = [
    (pkgs.writeShellScript "music-assistant-stream-port" ''
      set -euo pipefail
      settings=/var/lib/music-assistant/settings.json
      [ -s "$settings" ] || echo '{}' > "$settings"
      ${lib.getExe pkgs.jq} \
        '.core.streams.domain = "streams" | .core.streams.values.bind_port = ${toString streamPort}' \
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
    speakerIps;

  # Web UI and API. Home Assistant connects to MA on localhost directly.
  services.caddy.virtualHosts."music.home.husbuddies.gay".extraConfig = ''
    reverse_proxy localhost:${toString webPort}
    import cloudflare
  '';
}
