{
  config,
  lib,
  pkgs,
  ...
}: let
  # The one push host for vadad and `vada serve` on this machine: the
  # controller's tailnet name, where its ntfy relay runs.
  pushHost = "${config.services.vadaFleet.controller}.${config.services.vadaFleet.domain}";
in {
  # serve drives the headless sessions, so the host that runs it runs them.
  services.vadad.sessions = true;
  services.vadad.pushHost = pushHost;
  services.vadad.metricsListen = "127.0.0.1:9464";

  # Loopback listeners only. Any exposure is configured elsewhere, never here.
  systemd.user.services.vada-serve = {
    Unit.Description = "Vada HTTP server";
    Service = {
      ExecStart = "${config.programs.vada.package}/bin/vada serve --listen 127.0.0.1:8492 --allow-login josh@joshsymonds.com --push-host ${pushHost} --metrics-listen 127.0.0.1:9465 --fleet-secret ${config.services.vadaFleet.secretFile}";
      Restart = "always";
      Environment = [
        "TMUX_TMPDIR=%t"
        "PATH=${lib.makeBinPath [pkgs.tmux pkgs.claudeCodeCli]}"
      ];
    };
    Install.WantedBy = ["default.target"];
  };
}
