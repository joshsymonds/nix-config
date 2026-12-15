# Voice Support: the standalone image of OHF-Voice's app-voice-support, with a "Hey Google" wake
# word added (./hey-google.yaml), and `voice-support-image`, which builds it with podman and loads
# it into ultraviolet's podman. Run it from vermissian or gnomon.
#
#   nix run .#voice-support-image -- build          # podman build, tagged with the image reference
#   nix run .#voice-support-image -- tag            # print the image reference alone
#   nix run .#voice-support-image -- load [host]    # build, then load into <host> (default ultraviolet)
#
# Release step 2 is `nix run .#voice-support-image -- load`. The tag must be loaded on ultraviolet
# before ultraviolet's update, because its container never pulls.
#
# The image reference depends only on the pinned revision and the Hey Google config and patch, so a nixpkgs
# bump does not change it. ultraviolet's module reads it as `.passthru.imageRef` without building
# anything.
{
  coreutils,
  fetchFromGitHub,
  openssh,
  podman,
  runCommand,
  writeShellApplication,
  yq-go,
}: let
  # Release 0.3.1, checked with git ls-remote on 2026-12-08.
  rev = "e8529c5cd41e8a9cc09f6f9ea9dde606a1c56f1c";
  upstream = fetchFromGitHub {
    owner = "OHF-Voice";
    repo = "app-voice-support";
    inherit rev;
    hash = "sha256-XCKJAPEdCNcjXWKO+ZkKNQqM0MgUnvdPLCqiAoDD2KU=";
  };

  heyGoogle = ./hey-google.yaml;

  googlePatch = ./hey-google.patch;
  digest = builtins.hashString "sha256" (builtins.readFile heyGoogle + builtins.readFile googlePatch);

  # The build context: upstream's voice_support/, with hey_google merged under wake_words in its
  # wake.yaml. The patch adds the local CTC check and explicit confirmation to HA.
  context = runCommand "voice-support-context-${builtins.substring 0 7 rev}" {nativeBuildInputs = [yq-go];} ''
    cp -r ${upstream}/voice_support $out
    chmod -R u+w $out
    patch -d "$out" -p1 --fuzz=0 < ${googlePatch}

    present=$(yq '.wake_words | has("hey_google")' $out/wake.yaml)
    if [ "$present" != false ]; then
      echo "voice-support: upstream wake.yaml already defines wake_words.hey_google" >&2
      exit 1
    fi

    yq -i '.wake_words.hey_google = load("${heyGoogle}")' $out/wake.yaml

    for id in okay_nabu hey_jarvis hey_mycroft hey_google; do
      if ! yq -e ".wake_words | has(\"$id\")" $out/wake.yaml > /dev/null; then
        echo "voice-support: wake.yaml has no wake_words.$id after the merge" >&2
        exit 1
      fi
    done
  '';

  imageRef = "localhost/voice-support:${builtins.substring 0 7 rev}-${builtins.substring 0 12 digest}";
in
  writeShellApplication {
    name = "voice-support-image";
    runtimeInputs = [
      coreutils
      openssh
      podman
    ];
    text = ''
      usage() {
        echo "usage: voice-support-image build" >&2
        echo "       voice-support-image tag" >&2
        echo "       voice-support-image load [host]   (default: ultraviolet)" >&2
        exit 2
      }
      [ $# -ge 1 ] || usage

      build() {
        podman build --target standalone -t "${imageRef}" "${context}"
      }

      case "$1" in
        build)
          [ $# -eq 1 ] || usage
          build
          ;;
        tag)
          [ $# -eq 1 ] || usage
          echo "${imageRef}"
          ;;
        load)
          [ $# -le 2 ] || usage
          host="''${2:-ultraviolet}"
          build
          # Non-interactive ssh has a PATH that made sudo -n refuse before, so the absolute paths are
          # used. Root's podman store is the one oci-containers reads.
          if ssh "$host" /run/wrappers/bin/sudo -n /run/current-system/sw/bin/podman image exists "${imageRef}"; then
            echo "voice-support-image: $host already has ${imageRef}" >&2
            exit 0
          fi
          podman save "${imageRef}" | ssh "$host" /run/wrappers/bin/sudo -n /run/current-system/sw/bin/podman load
          ;;
        *)
          usage
          ;;
      esac
    '';
    passthru = {
      inherit imageRef context;
    };
  }
