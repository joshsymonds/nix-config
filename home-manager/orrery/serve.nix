{
  config,
  lib,
  pkgs,
  ...
}: let
  # The one push host for orreryd and orrery serve on this machine: the
  # controller's tailnet name, where its ntfy relay runs.
  pushHost = "${config.services.orreryFleet.controller}.${config.services.orreryFleet.domain}";
in {
  # serve drives the headless sessions, so the host that runs it runs them.
  services.orreryd.sessions = true;
  services.orreryd.pushHost = pushHost;
  services.orreryd.metricsListen = "127.0.0.1:9464";

  # Loopback listeners only. Any exposure is configured elsewhere, never here.
  systemd.user.services.orrery-serve = {
    Unit.Description = "orrery serve";
    Service = {
      ExecStart = "${config.programs.orrery.package}/bin/orrery serve --listen 127.0.0.1:8492 --allow-login josh@joshsymonds.com --push-host ${pushHost} --host-status-cmd ${config.services.orreryFleet.hostStatusCmd} --metrics-listen 127.0.0.1:9465 --fleet-secret ${config.services.orreryFleet.secretFile}";
      Restart = "always";
      Environment = [
        "TMUX_TMPDIR=%t"
        "PATH=${lib.makeBinPath [pkgs.tmux pkgs.claudeCodeCli]}"
      ];
    };
    Install.WantedBy = ["default.target"];
  };
}
