# gnomon-only: the desktop end of the coding-agent notifications. `vada desk`
# follows the local and controller streams and shows each event as a libnotify
# popup with the notification tick. It runs ssh, notify-send, pw-play and tmux
# from PATH, so PATH carries exactly those tools plus the Vada package itself.
{
  config,
  lib,
  pkgs,
  ...
}: let
  vada = config.programs.vada.package;
  sounds = pkgs.claude-notify-sounds;
in {
  systemd.user.services.vada-desk = {
    Unit = {
      Description = "Vada desktop notifications and chime for coding agents";
      After = ["graphical-session.target"];
      PartOf = ["graphical-session.target"];
    };
    Service = {
      ExecStart = "${vada}/bin/vada desk --sound ${sounds}/tick.wav --host ${config.services.vadaFleet.controller}";
      Restart = "always";
      RestartSec = 5;
      Environment = [
        "TMUX_TMPDIR=%t"
        "PATH=${lib.makeBinPath [pkgs.libnotify pkgs.pipewire pkgs.openssh pkgs.tmux vada]}"
      ];
    };
    Install.WantedBy = ["graphical-session.target"];
  };
}
