# Gnomon's normal boot. Keep hardware policy here and keep the lab
# instrumentation and experimental NVIDIA driver out of this closure.
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}: let
  hosted = inputs.halmasuit.lib.mkHostedNiri {
    inherit pkgs;
    niri = config.programs.niri.package;
  };
  homes = builtins.attrValues config.home-manager.users;
  configs = map (home: home.programs.niri.finalConfig or null) homes;
  files = map (pkgs.writeText "config.kdl") (builtins.filter (c: c != null) configs);
  systemConfig = config.environment.etc."niri/config.kdl".source or null;
  dms = inputs.halmasuit.packages.x86_64-linux.dms-hosted;
in {
  imports = [
    inputs.halmasuit.nixosModules.continuity
    ../../modules/desktop/halmasuit.nix
  ];
  desktop.dms-niri.greeter.enable = false;
  desktop.halmasuit = {
    enable = true;
    greeter.rememberLastUser = false;
  };

  # Allow the native driver to take over directly. A DP retrain can
  # still blank the panels before the first Halmasuit frame.
  hardware.nvidia.moduleParams.nvidia-drm.fbdev = lib.mkForce 0;
  boot.kernelParams = [
    "quiet"
    "initcall_blacklist=simpledrm_platform_driver_init,efifb_driver_init"
  ];
  fileSystems."/home".neededForBoot = true;

  # Keep the live PAM session and input connection with the initrd renderer.
  # New service starts pick up the configured binaries after a switch.
  systemd.services.halmasuit-session.restartIfChanged = false;
  systemd.services."halmasuit-input@".restartIfChanged = false;
  systemd.services.halmasuit-seat-ready.restartIfChanged = false;

  services.halmasuit = {
    niriSession.package = lib.mkForce hosted;
    multipleDesktops = true;
    # Keep one login on seat0 for logind device access.
    fastUserSwitching = false;
    wallpaper = lib.mkForce {
      type = "hexrain";
      source = inputs.halmasuit.lib.mkHexrain {
        nativeTurns = true;
      };
    };
  };
  systemd.user.services.dms = {
    overrideStrategy = "asDropin";
    serviceConfig.ExecStart = lib.mkForce ["" "${dms}/bin/dms run --session"];
  };

  environment.systemPackages = [pkgs.sway];
  environment.etc."sway/config".text = ''
    exec halmasuit-wallpaper
    bindsym Mod4+F11 exec halmasuit-desktop next
    bindsym Mod4+Return exec kitty
    bindsym Mod4+Shift+q kill
    bindsym Mod4+Shift+e exit
  '';

  # Reject a generation whose hosted Niri cannot read the desktop bindings.
  system.checks = map (file:
    pkgs.runCommand "validate-hosted-niri" {} ''
      ${hosted}/bin/niri validate -c ${file}
      touch "$out"
    '')
  (files ++ lib.optional (systemConfig != null) systemConfig);
}
