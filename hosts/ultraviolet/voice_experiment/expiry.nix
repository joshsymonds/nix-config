{inputs, ...}: let
  checker = inputs.self.packages.x86_64-linux.voice-experiment-check;
in {
  systemd.tmpfiles.rules = ["d /var/lib/living-room-voice 0700 hass hass -"];
  environment.etc."living-room-voice-revisions".text = ''
    ${inputs.self.rev or "unverified"}
    ${inputs.mentat.rev}
  '';
  systemd.services.living-room-voice-expiry = {
    description = "Expire private living room timing observations";
    unitConfig.ConditionPathExists = "/var/lib/living-room-voice";
    environment.PYTHONPATH = "${checker}";
    serviceConfig = {
      Type = "oneshot";
      User = "hass";
      ExecStart = "${checker}/env/bin/python -B -m voice_experiment.diagnostics expire";
      PrivateNetwork = true;
      NoNewPrivileges = true;
    };
  };
  systemd.timers.living-room-voice-expiry = {
    wantedBy = ["timers.target"];
    timerConfig = {
      OnBootSec = "1min";
      OnUnitActiveSec = "1min";
      AccuracySec = "1s";
    };
  };
}
