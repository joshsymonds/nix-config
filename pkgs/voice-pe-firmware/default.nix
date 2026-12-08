# Custom firmware for the Home Assistant Voice PE satellites (./voice-pe.yaml), and
# `voice-pe-firmware`, which builds it with nixpkgs' ESPHome and installs it over Wi-Fi.
#
# The build tree is pinned here: Nabu Casa's release config and sounds at a tag, the voice_kit
# component from that same tag (upstream tracks its dev branch), and the wake word models by hash.
# ESPHome still downloads its toolchain, its framework, and the stock wake word models (pinned
# release URLs in the base config), so the compile runs outside the Nix sandbox, in
# ~/.cache/voice-pe-firmware. Run it from vermissian or gnomon, not ultraviolet (the first build
# downloads and compiles the whole ESP-IDF toolchain). ESPHome's downloaded ESP-IDF tools (cmake,
# the Xtensa compilers, openocd) are generic Linux binaries, so the build runs in an FHS
# environment that supplies their loader and libraries; no host needs nix-ld for it.
#
#   nix run .#voice-pe-firmware -- install        # every Voice PE in lib/network.nix
#   nix run .#voice-pe-firmware -- install <ip>   # one unit
#
# To update: bump `release` (and its hash), check ./voice-pe.yaml still merges onto the new
# home-assistant-voice.yaml, bump the project version there, and run `voice-pe-firmware install`.
{
  buildFHSEnv,
  esphome,
  fetchFromGitHub,
  fetchurl,
  rsync,
  runCommand,
  writeShellApplication,
}: let
  network = import ../../lib/network.nix;

  # 26.11.0 builds its voice components from an unreleased ESPHome commit (wake word audio, first
  # in ESPHome 2026.12) that nixpkgs' ESPHome can't compile. Nothing here could use that feature
  # yet anyway: it needs HA 2026.12 and is disabled whenever a custom wake word is active.
  release = "26.9.0";
  firmwareSrc = fetchFromGitHub {
    owner = "esphome";
    repo = "home-assistant-voice-pe";
    rev = release;
    hash = "sha256-KokV7zk8t2OAXgqTYt1ePV8KBJNpjgfhuH2eijJ97v8=";
  };

  # "Hey Google" (Tater Wake Words, MIT). HA can serve custom wake words, but the Voice PE only
  # enables models compiled into its firmware, so it ships here.
  wakeWordsRev = "9fdc1bf1fb42acb29f133e626a799932f0bafb03";
  heyGoogleConfig = fetchurl {
    url = "https://raw.githubusercontent.com/TaterTotterson/Tater-Wake-Words/${wakeWordsRev}/microWakeWordsV6/hey_google.esphome.json";
    hash = "sha256-MxYzaDgoSbTMsVWTGKpliJoGxys93JVGjD24yDduduE=";
  };
  heyGoogleModel = fetchurl {
    url = "https://raw.githubusercontent.com/TaterTotterson/Tater-Wake-Words/${wakeWordsRev}/microWakeWordsV6/hey_google.tflite";
    hash = "sha256-4JXh34YwdTVQbaUP6OtV32jiPQsT8vCVrfLJpx8JVt8=";
  };

  configTree = runCommand "voice-pe-config-${release}" {} ''
    mkdir -p $out/wake_words
    cp ${firmwareSrc}/home-assistant-voice.yaml $out/
    chmod u+w $out/home-assistant-voice.yaml
    substituteInPlace $out/home-assistant-voice.yaml --replace-fail \
      '  - source:
          type: git
          url: https://github.com/esphome/home-assistant-voice-pe
          ref: dev
        components:
          - voice_kit
        refresh: 0s' \
      '  - source:
          type: local
          path: ${firmwareSrc}/esphome/components
        components:
          - voice_kit'
    cp -r ${firmwareSrc}/sounds $out/sounds
    cp ${heyGoogleConfig} $out/wake_words/hey_google.json
    cp ${heyGoogleModel} $out/wake_words/hey_google.tflite
    cp ${./voice-pe.yaml} $out/voice-pe.yaml
  '';

  voiceIps = map (unit: unit.ip) (builtins.attrValues network.infra.voice);

  firmwareScript = writeShellApplication {
    name = "voice-pe-firmware-inner";
    text = ''
      usage() {
        echo "usage: voice-pe-firmware build" >&2
        echo "       voice-pe-firmware install [ip ...]   (default: every Voice PE in lib/network.nix)" >&2
        exit 2
      }
      [ $# -ge 1 ] || usage

      work="''${XDG_CACHE_HOME:-$HOME/.cache}/voice-pe-firmware"
      mkdir -p "$work"
      # Refresh the config from the store, keeping ESPHome's build cache (.esphome) between runs.
      # No owner/group: inside the FHS sandbox the store's group maps to an id rsync can't set.
      rsync -rltp --delete --chmod=u+w --exclude .esphome ${configTree}/ "$work/"
      cd "$work"

      case "$1" in
        build)
          esphome compile voice-pe.yaml
          ;;
        install)
          shift
          if [ $# -eq 0 ]; then
            set -- ${toString voiceIps}
          fi
          esphome compile voice-pe.yaml
          for ip in "$@"; do
            echo "== installing on $ip"
            esphome upload --device "$ip" voice-pe.yaml
          done
          ;;
        *)
          usage
          ;;
      esac
    '';
  };
in
  buildFHSEnv {
    name = "voice-pe-firmware";
    targetPkgs = pkgs:
      with pkgs; [
        esphome
        rsync
        # What ESP-IDF's prebuilt tools link against.
        stdenv.cc.cc.lib
        zlib
        zstd
        libusb1
        systemdLibs
        ncurses
        libxml2
        bzip2
        xz
        openssl
        curl
        python3
      ];
    runScript = "${firmwareScript}/bin/voice-pe-firmware-inner";
  }
