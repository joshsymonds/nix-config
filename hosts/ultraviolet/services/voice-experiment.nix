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
  options.services.living-room-voice.enable = lib.mkEnableOption "the attended living room voice experiment";
  config = lib.mkMerge [
    {
      environment.systemPackages = [status reader];
      environment.etc."living-room-voice/release.json".text = builtins.toJSON {
        inherit (cfg) enable;
        config = inputs.self.rev or "unknown";
        mentat = inputs.mentat.rev;
        phone = config.services.mentat.voice.agentScript;
        daemon = toString config.services.mentat.package;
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
        customComponents = [(voice-experiment-ha // {domain = "living_room_voice"; isHomeAssistantComponent = true;})];
        config.living_room_voice = {};
        extraPackages = ps: [
          (ps.toPythonModule (pkgs.runCommand "living-room-ha-path" {} ''
            site=$out/${ps.python.sitePackages}
            mkdir -p "$site"
            ln -s ${voice-experiment-ha}/voice_experiment "$site/"
            ln -s ${voice-adapter}/${ps.python.sitePackages}/{voice,voice_adapter} "$site/"
          ''))
        ];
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
        restartTriggers = rotate;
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
          ExecStart = "${checker}/env/bin/python -IB ${checker}/voice_experiment/credentials.py";
        };
      };
      systemd.services.voice-broker = {
        wantedBy = ["multi-user.target"];
        bindsTo = dependencies;
        after = dependencies;
        partOf = dependencies;
        restartTriggers = rotate;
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
          RestrictAddressFamilies = ["AF_UNIX" "AF_INET" "AF_INET6"];
          CapabilityBoundingSet = "";
          StandardOutput = "null";
          StandardError = "null";
          LimitCORE = 0;
        };
      };
    })
  ];
}
