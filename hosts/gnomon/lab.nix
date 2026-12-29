# Lab instrumentation for gnomon's halmasuit lab images. flake.nix's
# labSystems.gnomon hook appends this module to each experiment image; the
# default gnomon system never imports it.
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}: let
  network = import ../../lib/network.nix;
  labPatch = inputs.halmasuit.lib.labPatches.nvidiaCrcVblankWait;
  driver = config.hardware.gpu-nvidia.package;
in {
  # Preserve the conventional greeter and framebuffer on the baseline image.
  desktop.dms-niri.greeter.enable = true;
  boot.kernelParams = ["fbcon=nodefer"];

  halmasuit.lab = {
    crcSampler.enable = true;
    probe = {
      enable = true;
      username = "joshsymonds";
    };
    u2fOffServices = ["greetd" "login"];
    netconsole = {
      enable = true;
      targetIp = network.hosts.vermissian.ip;
      sourceIp = network.hosts.gnomon.ip;
      interface = "enp7s0";
      port = 6666;
    };
  };

  # The NIC driver must load in stage 1 so netconsole can send from the
  # initramfs. r8169 refuses to probe without its PHY driver, which it names
  # only as a softdep, and the initrd module closure does not follow softdeps.
  boot.initrd.availableKernelModules = ["r8169" "realtek"];

  # The patch makes the CRC sampler's per-head scanout reads reflect a fully
  # scanned-out frame. Only the `open` derivation is overridden; the driver
  # package keeps its store path, so userspace and CUDA do not rebuild.
  hardware.nvidia.package = lib.mkForce (driver
    // {
      open = driver.open.overrideAttrs (o: {
        patches = (o.patches or []) ++ [labPatch];
      });
    });

  # The greeter's state directory is recreated every boot, so it never
  # remembers a user. With remembering on, gnomon's single user gets a
  # click-only user picker that disables the text field; with it off the
  # greeter opens on the username field, which the probe types into.
  programs.dms-greeter.configFiles = lib.mkForce [
    "${pkgs.writeTextDir "settings.json" (builtins.toJSON {
      greeterEnableU2f = true;
      greeterRememberLastUser = false;
    })}/settings.json"
  ];
}
