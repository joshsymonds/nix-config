# The mirror's native shell (~/Personal/mirror): its surfaces as floating
# windows over niri (the mirror window-rules in ../niri). It runs from the files
# `just shell` on vermissian copies to ~/.local/share/mirror-shell, inside
# the nix shell they carry (mirror/shell/shell.nix: GTK 4, gtk4-layer-shell,
# WebKitGTK 6, glib-networking), so the shell changes with the mirror and
# needs no rebuild here. It starts with the niri session and shows nothing
# until a mirror answers at MIRROR_SHELL_URL; `just shell [url]` writes that
# url to ~/.config/mirror-shell/env and restarts this unit. shell.nix's
# <nixpkgs> is the system's, from the NIX_PATH the user manager carries,
# and nix-shell is the system's own nix, the one the daemon runs.
{
  inputs,
  osConfig,
  pkgs,
  ...
}: {
  systemd.user.services.mirror-shell = {
    Unit = {
      Description = "mirror-shell: the mirror's surfaces on niri";
      PartOf = ["graphical-session.target"];
      After = ["graphical-session.target"];
      ConditionPathExists = "%h/.local/share/mirror-shell/mirror/shell/shell.nix";
    };
    Service = {
      WorkingDirectory = "%h/.local/share/mirror-shell";
      Environment = ["MIRROR_SHELL_URL=https://vermissian.tail82223.ts.net:8765"];
      EnvironmentFile = "-%h/.config/mirror-shell/env";
      ExecStart = "${osConfig.nix.package}/bin/nix-shell mirror/shell/shell.nix --run \"exec python3 -m mirror.shell run --url \${MIRROR_SHELL_URL}\"";
      Restart = "on-failure";
      RestartSec = 2;
    };
    Install.WantedBy = ["graphical-session.target"];
  };

  # niri-float-sticky for the mirror's windows: carries them to whichever
  # workspace has focus, on whichever output, so they ride along with
  # Josh. Scoped to app-id "mirror"; Zoom runs its own instance for its
  # popups (hosts/gnomon.nix).
  systemd.user.services.mirror-sticky = {
    Unit = {
      Description = "niri-float-sticky for the mirror's windows";
      PartOf = ["graphical-session.target"];
      After = ["graphical-session.target"];
    };
    Service = {
      ExecStart = "${inputs.niri-float-sticky.packages.${pkgs.stdenv.hostPlatform.system}.default}/bin/niri-float-sticky -app-id ^mirror$$ -allow-moving-to-foreign-monitors";
      Restart = "on-failure";
      RestartSec = 2;
    };
    Install.WantedBy = ["graphical-session.target"];
  };
}
