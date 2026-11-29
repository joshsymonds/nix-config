# A host's system is built on that host, never on another: building a host's closure fresh elsewhere
# loads the wrong machine (gnomon's CUDA stack on ultraviolet ran it out of disk on 2026-11-29). Caches
# are fine: a closure another host already built is substituted as usual.
#
# Each host's nix daemon advertises the system feature builds-<host> for itself and for each host named
# in fleet.builds.others, the hosts it builds on purpose (ultraviolet builds bluedesert, a 4 GB box). The
# daemon reads system-features from its own configuration and ignores a client's --option, so the
# feature is this host's to grant.
{
  config,
  lib,
  ...
}: let
  cfg = config.fleet.builds;
in {
  options.fleet.builds.others = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [];
    description = "Other hosts whose systems this host builds on purpose, as their hostName.";
  };

  # Merged with NixOS's own defaults (nixos-test, benchmark, big-parallel, kvm).
  config.nix.settings.system-features =
    map (host: "builds-${host}") ([config.networking.hostName] ++ cfg.others);
}
