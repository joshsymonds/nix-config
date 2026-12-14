# Voice Support: OHF-Voice's app-voice-support with a "Hey Google" wake word, run as a container
# on loopback. Home Assistant's voice_support integration points at 127.0.0.1:10900 and waits up to
# 2 s. The HA patch requires explicit confirmation for Hey Google before cloud STT.
#
# The image is built and loaded by voice-support-image from vermissian, and must be loaded before
# this config is switched to. The container never pulls: `nix run .#voice-support-image -- load`
# ships the image into root's podman, and the reference below is the one its `tag` subcommand prints.
#
# /var/lib/voice-support is mounted at /data. The app uses /data when it exists, so debug recordings
# land in wake_debug/recordings and the CTC model is cached under /data. settings.json turns debug
# mode on at every boot and activation; the app keeps the newest 500 recordings and rotates the rest.
{pkgs, ...}: let
  voiceSupportImage = pkgs.callPackage ../../../pkgs/voice-support-image {};
in {
  virtualisation.oci-containers.containers.voice-support = {
    image = voiceSupportImage.imageRef;
    pull = "never";
    # Loopback only: the container is reached by Home Assistant on this host and never by the LAN.
    ports = ["127.0.0.1:10900:10900"];
    volumes = ["/var/lib/voice-support:/data"];
    # No mDNS advert from a loopback-only container: it would name an address nothing can reach.
    cmd = ["--no-mdns"];
    extraOptions = [
      "--security-opt=no-new-privileges"
      "--memory=2g"
    ];
  };

  systemd.tmpfiles.rules = [
    "d /var/lib/voice-support 0750 root root"
    "d /var/lib/voice-support/wake_debug 0750 root root"
    "f+ /var/lib/voice-support/wake_debug/settings.json 0644 root root - {\"enabled\":true}"
  ];
}
