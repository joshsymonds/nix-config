# Custom packages, that can be defined similarly to ones from nixpkgs
# You can build them using 'nix build .#example' or (legacy) 'nix-build -A example'
{
  pkgs ? (import ../nixpkgs.nix) {},
  # Flake inputs, threaded through by flake.nix's `packages` output. Optional
  # (defaults to {}) so the legacy `nix-build -A example` path above still
  # evaluates without a flake context — it just won't get redlib-veraticus,
  # which needs inputs.{crane,redlib-fork,rust-overlay}.
  inputs ? {},
  ...
}: let
  simplePackages = import ./simple.nix {inherit pkgs;};

  # redlib-veraticus needs flake inputs that aren't there when this file is
  # evaluated without `inputs` (see above) — gate on their presence instead
  # of requiring them.
  redlibPackages =
    pkgs.lib.optionalAttrs
    (inputs ? crane && inputs ? redlib-fork && inputs ? rust-overlay)
    {
      redlib-veraticus = pkgs.callPackage ./redlib-veraticus {
        inherit (inputs) crane;
        redlibSrc = inputs.redlib-fork.sourceInfo.outPath;
        redlibRev = inputs.redlib-fork.sourceInfo.rev;
        rustOverlay = inputs.rust-overlay;
      };
    };

  darwinOnly =
    if pkgs.stdenv.hostPlatform.isDarwin
    then {
      aerospace = pkgs.callPackage ./aerospace {};
    }
    else {};

  # Linux-only: Claude Desktop is built from Anthropic's .deb (buildFHSEnv +
  # dpkg), neither of which evaluates on darwin. Gated so `nix flake check`
  # on ninuan (aarch64-darwin) doesn't force it.
  linuxOnly =
    if pkgs.stdenv.hostPlatform.isLinux
    then let
      claude-desktop-unwrapped = pkgs.callPackage ./claude-desktop {};
    in {
      inherit claude-desktop-unwrapped;
      claude-desktop = pkgs.callPackage ./claude-desktop/fhs.nix {inherit claude-desktop-unwrapped;};
      gemini-web = pkgs.callPackage ./gemini-web {};
      # Voice PE firmware build + over-the-air install (run from vermissian or gnomon).
      voice-pe-firmware = pkgs.callPackage ./voice-pe-firmware {
        # 26.11.0 needs ESPHome 2026.11.2 from the side-channel nixpkgs (the main nixpkgs has
        # 2026.10.1). Without the input (legacy nix-build path) use the main nixpkgs' ESPHome.
        esphome =
          if inputs ? nixpkgs-home-assistant
          then inputs.nixpkgs-home-assistant.legacyPackages.${pkgs.stdenv.hostPlatform.system}.esphome
          else pkgs.esphome;
      };
      # Voice Support image with Hey Google, built and loaded into ultraviolet (run from vermissian or gnomon).
      voice-support-image = pkgs.callPackage ./voice-support-image {};
    } // pkgs.lib.optionalAttrs (inputs ? mentat && inputs ? self) {
      inherit (pkgs.callPackage ./voice-experiment {
        inherit (inputs) mentat;
      }) voice-experiment-ha voice-broker voice-daemon-connector voice-experiment-check;
      voice-adapter = pkgs.callPackage ./voice-adapter {
        inherit (inputs) mentat;
        ha = inputs.self.nixosConfigurations.ultraviolet.config.services.home-assistant.package;
      };
    }
    else {};
in
  simplePackages
  // darwinOnly
  // linuxOnly
  // redlibPackages
