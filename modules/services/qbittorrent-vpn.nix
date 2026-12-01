{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.qbittorrent-vpn;
  exit = config.services.vpn-exit;
  hookDir = "/qbittorrent-port-hook";

  # Runs inside the gluetun container (busybox sh + GNU wget), which shares
  # qBittorrent's netns, so 127.0.0.1:webUIPort is qBittorrent itself. It
  # logs in rather than leaning on qBittorrent's localhost auth bypass:
  # anything else in the netns (the exit's LAN-published HTTP proxy) would
  # reach the WebUI as 127.0.0.1 too. The qBittorrent bug the DOWN call
  # works around (from gluetun's wiki recipe): the listen port isn't
  # re-applied after a reconnect unless it changed in between.
  # Usage: set-port.sh <port> <interface>
  hookScript = pkgs.writeText "qbittorrent-set-port.sh" ''
    set -eu
    port=$1
    iface=$2
    api=http://127.0.0.1:${toString cfg.webUIPort}/api/v2
    # Every byte as %XX: valid form encoding whatever the password holds.
    enc() { printf '%s' "$1" | od -An -tx1 -v | tr -d ' \n' | sed 's/../%&/g'; }
    jar=$(mktemp)
    trap 'rm -f "$jar"' EXIT
    # qBittorrent starts after gluetun, so the first port can arrive before
    # the WebUI listens: retry refused connections for up to ~5 minutes.
    # A good login sets the SID cookie: 5.x answers 204 with no body (older
    # releases said "Ok."), a bad one 401, which fails wget outright.
    if ! wget -q -O /dev/null --tries=60 --waitretry=5 --retry-connrefused \
      --save-cookies "$jar" --keep-session-cookies \
      --post-data "username=$(enc '${cfg.webUIUsername}')&password=$(enc "$(cat ${hookDir}/password)")" \
      "$api/auth/login" || ! grep -q SID "$jar"; then
      echo "qbittorrent-set-port: login to $api refused" >&2
      exit 1
    fi
    prefs="{\"listen_port\":$port,\"current_network_interface\":\"$iface\",\"random_port\":false,\"upnp\":false}"
    wget -q -O- --load-cookies "$jar" --post-data "json=$(enc "$prefs")" "$api/app/setPreferences"
    echo "qbittorrent-set-port: listen_port=$port interface=$iface"
  '';
in {
  imports = [./vpn-exit.nix];

  options.services.qbittorrent-vpn = {
    enable = lib.mkEnableOption ''
      qBittorrent routed through the host's VPN exit (services.vpn-exit).

      qBittorrent joins the exit's network namespace
      (--network=container:<vpn-exit.containerName>), so all of its traffic,
      and crucially its DNS resolution, leaves through the tunnel, and the
      exit's FIREWALL=on killswitch drops every packet if the tunnel ever goes
      down. The host's own networking stays untouched.

      The WebUI is reached at http://localhost:<webUIPort>. The container is
      the only qBittorrent instance you want on the host — a second native
      qBittorrent running as the user would speak to the open internet
      directly and silently defeat the whole arrangement.
    '';

    image = lib.mkOption {
      type = lib.types.str;
      default = "lscr.io/linuxserver/qbittorrent:5.3.0";
      description = "qBittorrent OCI image. linuxserver's image runs qbittorrent-nox and reads PUID/PGID.";
    };

    puid = lib.mkOption {
      type = lib.types.int;
      default = 1000;
      description = "UID the qBittorrent process runs as inside the container. Must match the owner of downloadsDir on the host.";
    };

    pgid = lib.mkOption {
      type = lib.types.int;
      default = 100;
      description = "GID for the qBittorrent process. 100 = `users` on NixOS by default.";
    };

    timezone = lib.mkOption {
      type = lib.types.str;
      default = "Etc/UTC";
      example = "America/Los_Angeles";
      description = "TZ env var inside the container. Affects qBittorrent's scheduler + log timestamps.";
    };

    webUIPort = lib.mkOption {
      type = lib.types.port;
      default = 8080;
      description = ''
        TCP port of qBittorrent's WebUI, both inside the netns and on the
        host. Published on the exit's container (it owns the netns), not on
        the qbittorrent container. It must be free in the netns too, so pick
        another port when something else in the exit (SABnzbd on 8080, the
        exit's HTTP proxy) already holds it.
      '';
    };

    webUIUsername = lib.mkOption {
      type = lib.types.str;
      default = "admin";
      description = "WebUI username the port-forwarding hook logs in as.";
    };

    webUIPasswordFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/run/agenix/qbittorrent-webui-password";
      description = ''
        File holding the WebUI password (the one set in qBittorrent itself;
        this does not set it). Required when the exit forwards a port
        (vpn-exit.portForwarding.enable): gluetun's port-forwarding hook logs
        in with it to point qBittorrent's listen port at the forwarded port
        and bind it to the tunnel interface. Mounted read-only into the
        gluetun container.
      '';
    };

    webUIAddress = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "127.0.0.1";
      description = "Host address the WebUI port is published on. null publishes on all interfaces.";
    };

    configDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/qbittorrent";
      description = "Host path mounted at /config inside the qBittorrent container.";
    };

    downloadsDir = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/home/joshsymonds/Downloads/torrents";
      description = ''
        Host path mounted at /downloads inside the qBittorrent container.
        Created by tmpfiles with `puid:pgid` ownership so the container
        can write to it. Put this on a persistent filesystem — on an
        impermanence host, /home is the natural choice. null skips it,
        for hosts that mount their download locations via extraVolumes.
      '';
    };

    extraVolumes = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [];
      example = ["/mnt/video/torrents:/mnt/video/torrents"];
      description = ''
        Extra podman volume specs for the qBittorrent container. Mount
        download locations at the same path the *arr apps see, so their
        imports need no remote path mapping.
      '';
    };
  };

  config = let
    forwarding = exit.portForwarding.enable && cfg.webUIPasswordFile != null;
    webUIPublish =
      lib.optionalString (cfg.webUIAddress != null) "${cfg.webUIAddress}:"
      + "${toString cfg.webUIPort}:${toString cfg.webUIPort}";
  in
    lib.mkIf cfg.enable {
      assertions = [
        {
          assertion = exit.enable;
          message = "services.qbittorrent-vpn joins the host's VPN exit: enable services.vpn-exit.";
        }
        {
          assertion = !(exit.httpProxy.enable && exit.httpProxy.port == cfg.webUIPort);
          message = "services.qbittorrent-vpn.webUIPort collides with services.vpn-exit.httpProxy.port in the shared netns.";
        }
        {
          assertion = exit.portForwarding.enable -> cfg.webUIPasswordFile != null;
          message = "services.qbittorrent-vpn: the exit forwards a port, so set webUIPasswordFile for the hook that hands it to qBittorrent.";
        }
      ];

      # The exit's forwarded port is qBittorrent's listen port: gluetun runs
      # the hook each time a port is forwarded, and on teardown sets it back
      # to 0 on lo (see hookScript).
      services.vpn-exit.portForwarding = lib.mkIf forwarding {
        upCommand = "/bin/sh ${hookDir}/set-port.sh {{PORT}} {{VPN_INTERFACE}}";
        downCommand = "/bin/sh ${hookDir}/set-port.sh 0 lo";
      };

      virtualisation.oci-containers.containers = {
        # The WebUI port is published on the exit's container, which owns the
        # netns; qbittorrent listens on the same port inside it (WEBUI_PORT).
        # The port hook runs in the exit too, so it's mounted there.
        ${exit.containerName} = {
          ports = [webUIPublish];
          volumes = lib.optionals forwarding [
            "${hookScript}:${hookDir}/set-port.sh:ro"
            "${cfg.webUIPasswordFile}:${hookDir}/password:ro"
          ];
        };

        # dependsOn ensures the exit is running first; --network=container:...
        # mounts its netns into this one. qbittorrent never sees the host
        # network — if gluetun crashes, qbittorrent immediately loses
        # connectivity (no silent fallback to clear-net).
        qbittorrent = {
          image = cfg.image;

          environment = {
            PUID = toString cfg.puid;
            PGID = toString cfg.pgid;
            TZ = cfg.timezone;
            WEBUI_PORT = toString cfg.webUIPort;
          };

          volumes =
            ["${cfg.configDir}:/config"]
            ++ lib.optional (cfg.downloadsDir != null) "${cfg.downloadsDir}:/downloads"
            ++ cfg.extraVolumes;

          dependsOn = [exit.containerName];
          extraOptions = [
            "--network=container:${exit.containerName}"
            # qBittorrent is the one container with state worth
            # protecting: on SIGTERM qbittorrent-nox flushes .fastresume
            # / session into /config (sub-second normally). Give it a
            # real—but short—10s grace so that flush completes; a
            # zero-grace kill would only cost a force-recheck of any
            # in-flight torrent (downloaded data in /downloads is already
            # safe), but the flush is cheap insurance.
            "--stop-timeout=10"
          ];

          autoStart = true;
        };
      };

      systemd.tmpfiles.rules =
        ["d ${cfg.configDir} 0755 ${toString cfg.puid} ${toString cfg.pgid} -"]
        ++ lib.optional (cfg.downloadsDir != null) "d ${cfg.downloadsDir} 0755 ${toString cfg.puid} ${toString cfg.pgid} -";

      # Backstop for --stop-timeout above. `podman stop` honours the
      # container's own stop-timeout, but if podman itself wedges (the
      # failure mode behind the shutdown hang), systemd must not idle the
      # default 120s waiting on it and feed the post-journald stall. Just
      # above the stop-timeout so the graceful path always wins when podman is
      # healthy. mkForce because virtualisation.oci-containers already pins
      # these units to TimeoutStopSec=120.
      systemd.services."podman-qbittorrent".serviceConfig.TimeoutStopSec = lib.mkForce 20;
    };
}
