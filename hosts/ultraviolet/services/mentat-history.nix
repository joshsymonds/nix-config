{
  config,
  lib,
  pkgs,
  ...
}: let
  user = "mentat-history";
  script = "${pkgs.python3}/bin/python3 -IB";
  state = "/var/lib/mentat-history";
  reader = pkgs.writeShellScriptBin user ''
    exec ${script} ${../mentat_history/history.py} "$@"
  '';
  publicKey = builtins.head (import ../../../secrets/keys.nix).ultraviolet;
  recipient = pkgs.writeText "mentat-archive-recipient" (publicKey + "\n");
  house = config.services.living-room-voice.enable;
  sender = {
    after = ["mentat-history.service"];
    wants = ["mentat-history.service"];
    environment.MENTAT_HISTORY_SOCKET = "/run/mentat-history/events.sock";
    serviceConfig.SupplementaryGroups = [user];
  };
  base = {
    User = user;
    Group = user;
    UMask = "0077";
    PrivateTmp = true;
    ProtectHome = true;
    ProtectSystem = "strict";
    NoNewPrivileges = true;
    ReadWritePaths = [state];
    MemoryMax = "256M";
    LimitCORE = 0;
  };
in {
  config = lib.mkIf config.services.mentat-phones.enable {
    users.groups.mentat-history = {};
    users.users.mentat-history = {
      isSystemUser = true;
      group = user;
    };
    environment.systemPackages = [reader];
    systemd.services = {
      mentatd = sender;
      mentat-voice = sender;
      voice-broker = lib.mkIf house sender;
      mentat-history = {
        description = "Collect Mentat voice events locally";
        wantedBy = ["multi-user.target"];
        serviceConfig =
          base
          // {
            RuntimeDirectory = user;
            RuntimeDirectoryMode = "0750";
            StateDirectory = user;
            StateDirectoryMode = "0700";
            RestrictAddressFamilies = ["AF_UNIX"];
            ExecStart = "${script} ${../mentat_history/history.py} --serve";
            Restart = "on-failure";
            RestartSec = "2s";
          };
      };
      mentat-history-quota = lib.mkIf house {
        description = "Snapshot ElevenLabs account usage for pending voice history";
        after = ["mentat-history.service" "voice-keys.service"];
        serviceConfig =
          base
          // {
            Type = "oneshot";
            TimeoutStartSec = "15s";
            LoadCredential = ["elevenlabs-key:/run/living-room-keys/elevenlabs-key"];
            ExecStart = "${script} ${../mentat_history/quota.py}";
          };
      };
      mentat-history-export = {
        description = "Offload encrypted voice history to the backup NAS";
        after = ["mentat-history.service"] ++ lib.optional house "mentat-history-quota.service";
        wants = ["mentat-history.service"] ++ lib.optional house "mentat-history-quota.service";
        path = [pkgs.age];
        serviceConfig =
          base
          // {
            Type = "oneshot";
            # A path exception for the NAS could trigger its automount even on
            # idle runs. Let the exporter open it only after selecting a batch.
            ProtectSystem = "full";
            TimeoutStartSec = "10min";
            Nice = 15;
            ExecStart = "${script} ${../mentat_history/export.py} --db ${state}/history.db --mount /mnt/backups --recipient ${recipient}";
          };
      };
    };
    systemd.timers.mentat-history-export = {
      wantedBy = ["timers.target"];
      timerConfig = {
        OnCalendar = "*-*-* 00,06,12,18:15:00";
        Persistent = true;
      };
    };
  };
}
