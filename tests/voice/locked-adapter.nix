{
  nixpkgs,
  nixpkgs-home-assistant,
  mentat,
}: let
  lock = builtins.fromJSON (builtins.readFile ../../flake.lock);
  mentatPin = lock.nodes.${lock.nodes.${lock.root}.inputs.mentat}.locked;
  pkgs = import (builtins.storePath nixpkgs) {
    system = builtins.currentSystem;
    config.allowUnfree = true;
  };
  host = import ../../hosts/ultraviolet/home-assistant.nix {
    inherit pkgs;
    inherit (pkgs) lib;
    inputs.nixpkgs-home-assistant = builtins.storePath nixpkgs-home-assistant;
  };
  ha = host.services.home-assistant.package;
in {
  inherit ha;
  adapter = pkgs.callPackage ../../pkgs/voice-adapter {
    inherit ha;
    mentat = {
      outPath = builtins.storePath mentat;
      inherit (mentatPin) rev;
    };
  };
}
