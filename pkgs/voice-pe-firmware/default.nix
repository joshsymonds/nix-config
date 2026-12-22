# Custom firmware for the Home Assistant Voice PE satellites (./voice-pe.yaml), and
# `voice-pe-firmware`, which builds it with the ESPHome from nixpkgs-home-assistant and installs it over Wi-Fi.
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

  # 26.11.0 sends wake word audio when HA asks for it. Its external_components list pulls the
  # wake-word-audio components from an esphome git commit that no release contains yet, and the
  # ESPHome that compiles it is the `esphome` argument (2026.11.2 from nixpkgs-home-assistant).
  release = "26.11.0";
  firmwareSrc = fetchFromGitHub {
    owner = "esphome";
    repo = "home-assistant-voice-pe";
    rev = release;
    hash = "sha256-uSkZvkxdrRMqsGW3dWy3o16CIfY9qwc1gIlb0PrGkU0=";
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
    patch -d "$out" -p1 --fuzz=0 < ${./quiet-wake.patch}
    patch -d "$out" -p1 --fuzz=0 < ${./verified-cue.patch}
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
    # hey_google (manifest cutoff 0.99) is lowered only while wake word audio verifies, as the stock
    # models are. Patched here because ESPHome concatenates script lists when packages merge, so a
    # same-id override in voice-pe.yaml would duplicate the script instead of replacing it.
    substituteInPlace $out/home-assistant-voice.yaml --replace-fail \
      '          const StringRef sensitivity = id(wake_word_sensitivity).current_option();
              if (id(va).is_wake_word_audio_active() && !id(timer_ringing).state) {
                uint8_t cutoff = 102;                         // 0.40
                if (sensitivity == "Slightly sensitive") {
                  cutoff = 128;                               // 0.50
                } else if (sensitivity == "Very sensitive") {
                  cutoff = 77;                                // 0.30
                }
                id(okay_nabu).set_probability_cutoff(cutoff);
                id(hey_jarvis).set_probability_cutoff(cutoff);
                id(hey_mycroft).set_probability_cutoff(cutoff);' \
      '          const StringRef sensitivity = id(wake_word_sensitivity).current_option();
              // hey_google: manifest cutoff 0.99 in every case except wake word audio verification below
              id(hey_google).set_probability_cutoff(253);   // 0.99
              if (id(va).is_wake_word_audio_active() && !id(timer_ringing).state) {
                uint8_t cutoff = 102;                         // 0.40
                if (sensitivity == "Slightly sensitive") {
                  cutoff = 128;                               // 0.50
                } else if (sensitivity == "Very sensitive") {
                  cutoff = 77;                                // 0.30
                }
                id(okay_nabu).set_probability_cutoff(cutoff);
                id(hey_jarvis).set_probability_cutoff(cutoff);
                id(hey_mycroft).set_probability_cutoff(cutoff);
                if (sensitivity == "Slightly sensitive") {
                  id(hey_google).set_probability_cutoff(242);  // 0.95
                } else if (sensitivity == "Moderately sensitive") {
                  id(hey_google).set_probability_cutoff(230);  // 0.90
                } else if (sensitivity == "Very sensitive") {
                  id(hey_google).set_probability_cutoff(217);  // 0.85
                }'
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
      # Nix store timestamps are fixed. Equal-length edits (such as a version bump)
      # would otherwise leave stale YAML or model files in the build directory.
      rsync -rltp --checksum --delete --chmod=u+w --exclude .esphome ${configTree}/ "$work/"
      cd "$work"
      # The host's global git config can rewrite clone URLs (insteadOf), which breaks ESPHome's https
      # clones of external components inside this sandbox. Build without it.
      export GIT_CONFIG_GLOBAL=/dev/null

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
    # esphome is the argument (pkgs.esphome unless pkgs/default.nix passes the side-channel one), not
    # looked up in the FHS package set.
    targetPkgs = pkgs:
      [esphome]
      ++ (with pkgs; [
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
      ]);
    runScript = "${firmwareScript}/bin/voice-pe-firmware-inner";
  }
