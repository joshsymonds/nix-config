# The household media applications must have no references to this library.
{
  config,
  lib,
  pkgs,
  ...
}: let
  network = import ../../../lib/network.nix;
  domain = "criterion.home.husbuddies.gay";
  library = "/mnt/video/porn";
  incomplete = "/mnt/video/torrents/.criterion-incomplete";
  exit = config.services.vpn-exit.containerName;
  exitUnit = "podman-${exit}.service";
  # Positive membership only. Echelon SNATs other machines, and future
  # fleet workers and shared nodes must not inherit access on joining.
  peers = [
    "100.76.160.41"
    "fd7a:115c:a1e0:ab12:4843:cd96:624c:a029" # iOS
    "100.105.83.30"
    "fd7a:115c:a1e0::7b35:531f" # shrike
    "100.111.51.118"
    "fd7a:115c:a1e0::c733:3376" # ninuan
    "100.94.194.116"
    "fd7a:115c:a1e0::d933:c274" # vermissian
    "100.108.237.97"
    "fd7a:115c:a1e0::7e35:ed61" # gnomon
  ];
  setup = "criterion-setup.service";
  state = "/var/lib/criterion";
  viaSetup = {
    after = [setup];
    requires = [setup];
  };
  prowlarr = "criterion-indexers";
  qb = "criterion-downloads";
  automation = "${pkgs.python3}/bin/python3 ${./criterion.py}";
in {
  # No inbound port on the host or VPN for any backend. Only Caddy
  # accepts remote requests. Match the actual peer before dispatching any path.
  services.caddy.virtualHosts."${domain}" = {
    logFormat = null;
    extraConfig = ''
      import cloudflare
      @allowed {
        remote_ip ${network.subnets.home.cidr} ${lib.concatStringsSep " " peers}
        not remote_ip ${network.subnets.home.gateway} ${network.hosts.ultraviolet.ip}
      }
      handle @allowed {
        header {
          X-Robots-Tag "noindex, nofollow, noarchive"
          Referrer-Policy "no-referrer"
          Cache-Control "private, no-store"
        }
        route {
          request_header -Authorization
          request_header -X-Forwarded-For
          request_header -X-Real-IP
          redir /indexers /indexers/ 308
          redir /downloads /downloads/ 308
          handle /indexers/* {
            reverse_proxy 127.0.0.1:19696
          }
          handle_path /downloads/* {
            reverse_proxy 127.0.0.1:18091 {
              # Authenticate only this upstream. Other VPN namespace clients
              # cannot get a session just by connecting to its loopback port.
              header_up Authorization "Basic {env.CRITERION_QB_AUTH}"
              header_down Set-Cookie "(?i)path=/" "Path=/downloads/"
            }
          }
          handle {
            reverse_proxy 127.0.0.1:19999 {
              header_up -X-Forwarded-For
            }
          }
        }
      }
      handle {
        respond 404
      }
    '';
  };

  systemd.services.caddy =
    viaSetup
    // {
      serviceConfig.EnvironmentFile = ["${state}/qb-auth.env"];
    };

  # Persist locally generated credentials outside the store. No dependency
  # on the NAS or on the VPN for startup of the household web server.
  users.groups.${prowlarr} = {};
  users.users.${prowlarr} = {
    isSystemUser = true;
    group = prowlarr;
  };
  systemd.services.criterion-setup = {
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      UMask = "0077";
      StateDirectory = "criterion";
      StateDirectoryMode = "0700";
      ExecStart = "${automation} setup ${domain}";
    };
  };

  # The web applications trust their loopback proxy. Restrict direct local
  # access too, including from unrelated host-network services.
  networking.firewall = let
    rule = "-p tcp -d 127.0.0.1 -m multiport --dports 19696,19999,18091";
  in {
    extraCommands = ''
      iptables -N criterion-local 2>/dev/null || iptables -F criterion-local
      iptables -A criterion-local -m owner --uid-owner 0 -j ACCEPT
      iptables -A criterion-local -m owner --uid-owner caddy -j ACCEPT
      iptables -A criterion-local -m owner --uid-owner ${prowlarr} -p tcp --dport 18091 -j ACCEPT
      iptables -A criterion-local -j REJECT
      iptables -C OUTPUT ${rule} -j criterion-local 2>/dev/null || iptables -I OUTPUT ${rule} -j criterion-local
    '';
    extraStopCommands = ''
      iptables -D OUTPUT ${rule} -j criterion-local 2>/dev/null || true
      iptables -F criterion-local 2>/dev/null || true
      iptables -X criterion-local 2>/dev/null || true
    '';
  };

  services.stash = {
    enable = true;
    mutableSettings = false;
    # The pinned nixpkgs build fails in gqlgen with Go 1.27. Use the
    # upstream Linux x86_64 release and its published SHA-256.
    package = pkgs.stdenvNoCC.mkDerivation {
      pname = "criterion-stash";
      version = "0.32.1";
      src = pkgs.fetchurl {
        url = "https://github.com/stashapp/stash/releases/download/v0.32.1/stash-linux";
        sha256 = "56d5ed536c31e1cebf64c0f1350d80f50bd82a9393b0a63d7d28dcf8630f0842";
      };
      dontUnpack = true;
      nativeBuildInputs = [pkgs.autoPatchelfHook];
      installPhase = ''install -Dm755 "$src" "$out/bin/stash"'';
      meta.mainProgram = "stash";
    };
    # The module pairs username and passwordFile. An empty password file
    # leaves Stash without a login behind Caddy's network allowlist.
    username = "criterion";
    passwordFile = "/dev/null";
    jwtSecretKeyFile = "/var/lib/stash/criterion-jwt";
    sessionStoreKeyFile = "/var/lib/stash/criterion-session";
    settings = {
      host = "127.0.0.1";
      port = 19999;
      stash = [
        {
          path = library;
          excludeimage = true;
        }
      ];
    };
  };
  systemd.services.stash =
    viaSetup
    // {
      unitConfig.RequiresMountsFor = [library];
      serviceConfig = {
        StateDirectoryMode = "0700";
        UMask = "0077";
      };
    };

  systemd.services.${prowlarr} =
    viaSetup
    // {
      wantedBy = ["multi-user.target"];
      serviceConfig = {
        User = prowlarr;
        Group = prowlarr;
        StateDirectory = prowlarr;
        StateDirectoryMode = "0700";
        WorkingDirectory = "/var/lib/${prowlarr}";
        UMask = "0077";
        ExecStart = "${pkgs.prowlarr}/bin/Prowlarr -nobrowser -data=/var/lib/${prowlarr}";
        Restart = "on-failure";
        PrivateTmp = true;
        ProtectHome = true;
        ProtectSystem = "strict";
        NoNewPrivileges = true;
      };
    };

  virtualisation.oci-containers.containers.${qb} = {
    image = config.services.qbittorrent-vpn.image;
    dependsOn = [exit];
    extraOptions = ["--network=container:${exit}"];
    environment = {
      PUID = "1000";
      PGID = "1000";
      TZ = config.time.timeZone;
      WEBUI_PORT = "18091";
    };
    volumes = [
      "/var/lib/${qb}:/config"
      "${library}:/library"
      "${incomplete}:/incomplete"
    ];
  };
  systemd.services."podman-${qb}" =
    viaSetup
    // {
      unitConfig.RequiresMountsFor = ["/mnt/video"];
      partOf = [exitUnit];
      preStart = lib.mkBefore ''
        ${pkgs.util-linux}/bin/mountpoint -q /mnt/video
        mkdir -p -m 0750 ${library} ${incomplete}
      '';
    };

  # Pass a loopback listener into the running Gluetun network namespace.
  # No new Gluetun port mapping, restart, or second Proton port forward.
  systemd.sockets.criterion-webui = {
    wantedBy = ["sockets.target"];
    socketConfig.ListenStream = "127.0.0.1:18091";
  };
  systemd.services.criterion-webui = {
    requires = [exitUnit];
    after = [exitUnit];
    partOf = [exitUnit];
    serviceConfig.ExecStart = pkgs.writeShellScript "criterion-webui" ''
      set -eu
      net=$(${pkgs.podman}/bin/podman inspect --format '{{.NetworkSettings.SandboxKey}}' ${exit})
      test -n "$net"
      exec ${pkgs.util-linux}/bin/nsenter --net="$net" --no-fork --setuid=65534 --setgid=65534 \
        ${pkgs.systemd}/lib/systemd/systemd-socket-proxyd --exit-idle-time=60s 127.0.0.1:18091
    '';
  };

  systemd.services.criterion-connect = {
    after = ["${prowlarr}.service" "podman-${qb}.service"];
    requires = ["${prowlarr}.service" "podman-${qb}.service"];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${automation} connect";
      Restart = "on-failure";
      RestartSec = "30s";
    };
  };
  systemd.timers.criterion-connect = {
    wantedBy = ["timers.target"];
    timerConfig.OnActiveSec = "45s";
  };
  systemd.services.criterion-scan = {
    after = ["stash.service"];
    requires = ["stash.service"];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${automation} scan";
      Restart = "on-failure";
      RestartSec = "30s";
    };
  };
  systemd.timers.criterion-scan = {
    wantedBy = ["timers.target"];
    timerConfig = {
      # A switch can start this timer long after boot, during DB migration.
      OnActiveSec = "1min";
      OnUnitActiveSec = "10min";
    };
  };
}
