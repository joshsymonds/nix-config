# A host's system is built on that host, never on another: building a host's closure fresh elsewhere
# loads the wrong machine (gnomon's CUDA stack on ultraviolet ran it out of disk on 2026-11-29). Caches
# are fine: a closure another host already built is substituted as usual.
#
# Each host's nix daemon advertises the system feature builds-<host> for itself and for each host named
# in fleet.builds.others, the hosts it builds on purpose (ultraviolet builds bluedesert, a 4 GB box). The
# daemon reads system-features from its own configuration and ignores a client's --option, so the
# feature is this host's to grant. Each system's closure holds a marker only such a daemon builds.
#
# A host's daemon grants its feature only once a system that advertises it is deployed. A host still on a
# system from before e24fa979 (fleet: each host's nix daemon advertises builds-<host>) switches to that
# commit first, then updates as usual: `nixos-rebuild switch --flake github:joshsymonds/nix-config/e24fa979#<host>`.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.fleet.builds;
  host = config.networking.hostName;
  # Built only by a daemon that grants builds-<host>. It is never substituted, so a cache that holds it
  # (attic keeps whatever the host built) does not let another host past it: a host that builds this
  # system fresh has to build the marker, and its daemon refuses, which ends the whole build at once.
  marker = pkgs.runCommand "builds-only-on-${host}" {
    requiredSystemFeatures = ["builds-${host}"];
    allowSubstitutes = false;
    preferLocalBuild = true;
  } "touch $out";
in {
  options.fleet.builds.others = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [];
    description = "Other hosts whose systems this host builds on purpose, as their hostName.";
  };

  config = {
    # Merged with NixOS's own defaults (nixos-test, benchmark, big-parallel, kvm).
    nix.settings.system-features = map (name: "builds-${name}") ([host] ++ cfg.others);
    system.extraDependencies = [marker];
  };
}
