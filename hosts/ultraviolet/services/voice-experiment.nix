{
  config,
  inputs,
  lib,
  pkgs,
  ...
}: let
  cfg = config.services.living-room-voice;
  inherit (inputs.self.packages.x86_64-linux) voice-adapter voice-broker voice-experiment-ha voice-daemon-connector voice-experiment-check;
  checker = voice-experiment-check;
  keyDir = "/run/living-room-keys";
  rotate = map (name: config.age.secrets.${name}.file) ["mentat-voice-env" "livekit-keys"];
  # The oneshot generates a new signing key on each run. Both consumers
  # load a private snapshot at start, so follow the entire generator unit.
  keyUnit = config.systemd.units."voice-keys.service".unit;
  dependencies = ["mentatd.service" "livekit.service" "home-assistant.service" "podman-voice-support.service"];
  reader = pkgs.writeShellScriptBin "voice-results" ''
    export PYTHONNOUSERSITE=1
    export PYTHONPATH=${checker}
    exec ${checker}/env/bin/python -BP -m voice_experiment.check "$@"
  '';
  status = pkgs.writeShellApplication {
    name = "voice-deployment";
    runtimeInputs = [pkgs.systemd pkgs.iproute2 pkgs.tailscale];
    text = ''
      exec ${pkgs.python3.withPackages (ps: [ps.websockets])}/bin/python -IB ${checker}/voice_experiment/preflight.py "$@"
    '';
  };
in {
  options.services.living-room-voice.enable = lib.mkEnableOption "interruptible voice on configured Voice PE speakers";
  config = lib.mkMerge [
    {
      environment.systemPackages = [status reader];
      environment.etc."living-room-voice/release.json".text = builtins.toJSON {
        inherit (cfg) enable;
        config = inputs.self.rev or "unknown";
        mentat = inputs.mentat.rev;
        phone = config.services.mentat.voice.agentScript;
        daemon = toString config.services.mentat.package;
        claude = lib.getExe' config.services.mentat.claudePackage "claude";
        packages = map toString [voice-adapter voice-experiment-ha voice-broker voice-daemon-connector checker];
        inherit (config.services.livekit) settings openFirewall;
        firewall = {
          inherit (config.networking.firewall) enable allowedTCPPorts allowedUDPPorts allowedTCPPortRanges allowedUDPPortRanges;
          tailnet = config.networking.firewall.interfaces.tailscale0;
        };
      };
    }
    (lib.mkIf cfg.enable {
      services.mentat.package = voice-daemon-connector;
      services.home-assistant = {
        customComponents = [
          (voice-experiment-ha
            // {
              domain = "living_room_voice";
              isHomeAssistantComponent = true;
            })
        ];
        config.living_room_voice.persistent = true;
      };
      users.groups.voice-channel = {};
      users.groups.voice-ha = {};
      users.users.voice-broker = {
        isSystemUser = true;
        group = "voice-ha";
        extraGroups = ["voice-channel"];
      };
      users.users.hass.extraGroups = ["voice-ha"];
      systemd.tmpfiles.rules = [
        "z /etc/living-room-voice/devices.json 0440 root voice-channel -"
        "d /run/living-room-voice 1731 root voice-channel -"
        "d /var/lib/living-room-voice 0700 hass hass -"
      ];
      systemd.services.home-assistant.serviceConfig.ReadWritePaths = ["-/var/lib/living-room-voice"];
      systemd.services.mentatd.serviceConfig = {
        SupplementaryGroups = ["voice-channel"];
        ReadWritePaths = ["-/run/living-room-voice"];
      };

      services.livekit.keyFile = lib.mkForce "${keyDir}/keys";
      systemd.services.livekit = {
        wants = ["voice-keys.service"];
        after = ["voice-keys.service"];
        restartTriggers = [keyUnit];
      };
      systemd.services.voice-keys = {
        partOf = ["livekit.service"];
        restartTriggers = rotate;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          RuntimeDirectory = "living-room-keys";
          RuntimeDirectoryMode = "0700";
          UMask = "0077";
          PrivateNetwork = true;
          ProtectHome = true;
          ProtectSystem = "strict";
          NoNewPrivileges = true;
          ExecStart = "${pkgs.python3}/bin/python -IB ${../voice_experiment/credentials.py}";
        };
      };
      # HA checks the exact running generation before it arms the living room route.
      # Repeat the silent verification on boot and switch. Never restore a session.
      systemd.services.living-room-voice-preflight = {
        description = "Verify all configured voice controls for this generation";
        wantedBy = ["multi-user.target"];
        wants = ["network-online.target"];
        after = ["voice-broker.service" "mentat-voice.service" "network-online.target"] ++ dependencies;
        restartTriggers = [config.environment.etc."living-room-voice/release.json".source] ++ rotate;
        serviceConfig = {
          Type = "oneshot";
          LoadCredential = "ha-token:/home/joshsymonds/.config/home-assistant/token";
          TimeoutStartSec = "4min";
          UMask = "0077";
          NoNewPrivileges = true;
          ProtectHome = true;
          LimitCORE = 0;
        };
        # Wait for HA to reconnect to the device and verify handback locally.
        # Only then request provider metadata, once. Never wake the speaker.
        script = ''
          for attempt in $(seq 1 36); do
            if ${status}/bin/voice-deployment status >/dev/null; then
              exec ${status}/bin/voice-deployment preflight
            fi
            sleep 5
          done
          ${status}/bin/voice-deployment status
          exec ${status}/bin/voice-deployment preflight
        '';
      };
      systemd.services.voice-broker = {
        wantedBy = ["multi-user.target"];
        bindsTo = dependencies;
        after = dependencies;
        partOf = dependencies;
        restartTriggers = [keyUnit];
        unitConfig.ConditionPathExists = [
          "/etc/living-room-voice/devices.json"
          "${keyDir}/house-secret"
        ];
        environment.PYTHONPATH = toString voice-broker;
        postStop = "rm -f /run/living-room-voice/broker.sock";
        # Type=simple mentatd may still be importing the SDK.
        preStart = ''
          for package in ${voice-broker} ${voice-experiment-ha} ${voice-adapter} ${voice-daemon-connector} ${checker}; do
            test "$(cat "$package/mentat-rev")" = "${inputs.mentat.rev}"
          done
          for i in $(seq 1 100); do
            if test -S /run/living-room-voice/daemon.sock; then
              exit 0
            fi
            sleep 0.1
          done
          exit 1
        '';
        serviceConfig = {
          User = "voice-broker";
          Group = "voice-ha";
          UMask = "0117";
          TimeoutStartSec = 20;
          ExecStart = "${voice-broker}/env/bin/python -BP -m voice_experiment.broker";
          LoadCredential = map (key: "${key}:${keyDir}/${key}") ["house-key" "house-secret" "elevenlabs-key"];
          NoNewPrivileges = true;
          ProtectSystem = "strict";
          ProtectHome = true;
          PrivateTmp = true;
          PrivateDevices = true;
          ReadWritePaths = ["/run/living-room-voice"];
          # WebRTC needs interface discovery for subsequent room joins.
          # Without netlink the first call succeeds and the next stalls in ICE.
          RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6" "AF_NETLINK"];
          CapabilityBoundingSet = "";
          StandardOutput = "null";
          StandardError = "null";
          LimitCORE = 0;
        };
      };
    })
  ];
}
