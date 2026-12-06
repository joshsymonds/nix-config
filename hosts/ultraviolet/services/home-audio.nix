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
  # Soloist accepts the Spotify app's connection on a kernel-assigned ephemeral port and has no
  # setting to pin it, so the ephemeral range is open to the LAN. Other listeners there (NFS's
  # rpc.statd/lockd) are LAN-facing services anyway.
  soloistPorts = "32768:60999";
  #
  # The postPatch is for Spotify Soloist, below: MA opens libpulse through ctypes by soname,
  # which a Nix Python can't resolve, so point it at nixpkgs' libpulse.
  # See getifaddrs-filter.c: keeps Soloist from advertising the podman bridge's address.
  getifaddrsFilter = pkgs.runCommandCC "getifaddrs-filter" {} ''
    mkdir -p $out/lib
    $CC -shared -fPIC -O2 -Wall -Werror -o $out/lib/getifaddrs-filter.so ${./getifaddrs-filter.c} -ldl
  '';

  musicAssistant = pkgs.music-assistant.overrideAttrs (old: {
    patches =
      (old.patches or [])
      ++ [
        ./music-assistant-spotify-connect-port.patch
        # MA strips LD_PRELOAD from every child process. This adds an opt-in,
        # MA_SUBPROCESS_LD_PRELOAD, that becomes the children's LD_PRELOAD, so the getifaddrs
        # filter reaches Soloist without being preloaded into MA itself.
        ./music-assistant-subprocess-preload.patch
      ];
    postPatch =
      (old.postPatch or "")
      + ''
        substituteInPlace music_assistant/helpers/pulse_capture.py \
          --replace-fail 'ctypes.CDLL("libpulse.so.0")' \
            'ctypes.CDLL("${pkgs.libpulseaudio}/lib/libpulse.so.0")'
      '';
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

  # Spotify Soloist: Spotify's official headless client and MA's "official" engine for both
  # Spotify Connect and the Spotify music provider. The community engines (go-librespot,
  # librespot) no longer play anything: Spotify refuses them the per-track audio key
  # (go-librespot#317). MA downloads Soloist from Spotify's CDN and replaces it itself before
  # each build's 90-day expiry. nixpkgs' pinned `soloist` would instead stop working whenever the
  # flake's nixpkgs ran 90 days past its build. So the downloaded binary is made runnable here:
  #   - nix-ld (also enabled host-wide in ../default.nix; declared here too so this module
  #     stands alone, and the library lists merge) provides the /lib64 loader it asks for and
  #     its libraries: libatomic
  #     (stdenv.cc.cc.lib) at link time, and libpulse, which it opens at runtime to play into
  #     MA's capture sink. libpipewire is deliberately absent, so Soloist can only use the
  #     PulseAudio path MA expects.
  #   - MA runs its own private PulseAudio daemon for the capture, so the service needs
  #     `pulseaudio` on PATH and unix sockets, which the upstream unit restricts.
  programs.nix-ld = {
    enable = true;
    libraries = [
      pkgs.stdenv.cc.cc.lib
      pkgs.libpulseaudio
    ];
  };
  systemd.services.music-assistant.path = [pkgs.pulseaudio];
  # Soloist advertises its Spotify Connect device with addresses from every interface it sees,
  # and has no setting to choose one. Hide everything but loopback and the LAN NIC (en*) from
  # MA's child processes (Soloist, and harmlessly ffmpeg/pulseaudio/airplay-cli). MA itself
  # isn't preloaded: MA_SUBPROCESS_LD_PRELOAD comes from the patch above.
  systemd.services.music-assistant.environment = {
    MA_SUBPROCESS_LD_PRELOAD = "${getifaddrsFilter}/lib/getifaddrs-filter.so";
    GETIFADDRS_ALLOW = "lo,en*";
  };
  systemd.services.music-assistant.serviceConfig.RestrictAddressFamilies = ["AF_UNIX"];
  # PulseAudio drops privileges at startup with setresuid() and capset(). The upstream unit's
  # "~@privileged" syscall filter turns either into SIGSYS ("pulseaudio exited during startup
  # (code -31)"). Re-allowing exactly those (found by running pulseaudio under this unit's
  # sandbox until it stopped being killed) is harmless here: the capability bounding set is
  # empty, so the service can't actually change identity or gain capabilities.
  systemd.services.music-assistant.serviceConfig.SystemCallFilter = [
    "@setuid"
    "capset"
  ];
  # systemd mounts a DynamicUser service's StateDirectory noexec, so the Soloist that MA downloads
  # into <state>/soloist fails with EACCES (surfacing as "could not be used"). Exec is re-allowed
  # for that one subdirectory only. ExecPaths needs the directory to exist when the namespace is
  # built, so systemd creates it, as a nested state directory, before then.
  systemd.services.music-assistant.serviceConfig.StateDirectory = lib.mkForce [
    "music-assistant"
    "music-assistant/soloist"
  ];
  systemd.services.music-assistant.serviceConfig.ExecPaths = ["/var/lib/music-assistant/soloist"];

  networking.firewall.extraCommands =
    lib.concatMapStrings (ip: ''
      iptables -A nixos-fw -s ${ip} -p tcp --dport ${toString streamPort} -j nixos-fw-accept
      iptables -A nixos-fw -s ${ip} -p tcp --dport 32768:65535 -j nixos-fw-accept
      iptables -A nixos-fw -s ${ip} -p udp --dport 32768:65535 -j nixos-fw-accept
    '')
    speakerIps
    + ''
      iptables -A nixos-fw -s ${network.subnets.home.cidr} -p tcp --dport ${spotifyConnectPorts} -j nixos-fw-accept
      iptables -A nixos-fw -s ${network.subnets.home.cidr} -p tcp --dport ${soloistPorts} -j nixos-fw-accept
    '';

  # Web UI and API. Home Assistant connects to MA on localhost directly.
  services.caddy.virtualHosts."music.home.husbuddies.gay".extraConfig = ''
    reverse_proxy localhost:${toString webPort}
    import cloudflare
  '';
}
