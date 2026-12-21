# Opt in only after updating the Mentat pin and provisioning all three units.
{
  config,
  inputs,
  lib,
  pkgs,
  ...
}: let
  verifyDir = "/run/mentat-verifier";
  voiceSupport = pkgs.callPackage ../../../pkgs/voice-support-image {};
  dir = "/var/lib/mentat-phones";
  worker = "mentat-worker:${dir}/worker.key";
in {
  options.services.mentat-phones.enable = lib.mkEnableOption "enrolled Mentat phones and shared Hey Google arbitration";

  config = lib.mkIf config.services.mentat-phones.enable {
    assertions = [
      {
        assertion = config.services.mentat.enable && config.services.mentat.voice.enable && config.services.home-assistant.enable;
        message = "Mentat phone arbitration requires mentatd, the voice worker and Home Assistant.";
      }
      {
        assertion = builtins.pathExists "${inputs.mentat}/src/verify-phone.ts";
        message = "Update the Mentat pin to a release with enrolled phones first.";
      }
    ];

    # Use the exact satellite decoder and thresholds, without the satellite
    # arbiter or debug recorder. Only verified phones enter Mentat's election.
    systemd.tmpfiles.rules = ["d ${verifyDir} 0750 root mentat -"];
    virtualisation.oci-containers.containers.mentat-wake = {
      image = voiceSupport.imageRef;
      pull = "never";
      entrypoint = "/usr/src/.venv/bin/python3";
      cmd = ["-IB" "/verify_phone.py"];
      volumes = [
        "${verifyDir}:/socket"
        "/var/lib/voice-support/models:/models:ro"
        "${../mentat_history/verify_phone.py}:/verify_phone.py:ro"
      ];
      environment = {
        OPENBLAS_NUM_THREADS = "1";
        OMP_NUM_THREADS = "1";
      };
      extraOptions = [
        "--network=none"
        "--stop-signal=SIGINT" # asyncio.run cancels the listener and releases the decoder.
        "--security-opt=no-new-privileges"
        "--memory=2g"
        "--cpus=2"
        "--ulimit=core=0:0"
      ];
    };
    systemd.services.mentatd = {
      wants = ["podman-mentat-wake.service"];
      after = ["podman-mentat-wake.service"];
      environment = {
        MENTAT_VERIFY_SOCKET = "${verifyDir}/verify.sock";
        MENTAT_DEVICES_FILE = "%d/mentat-devices";
        MENTAT_WORKER_KEY_FILE = "%d/mentat-worker";
      };
      serviceConfig.LoadCredential = ["mentat-devices:${dir}/devices.json" worker];
    };
    systemd.services.mentat-voice = {
      environment.MENTAT_WORKER_KEY_FILE = "%d/mentat-worker";
      serviceConfig.LoadCredential = [worker];
    };
    systemd.services.home-assistant = {
      environment.MENTAT_WAKE_KEY_FILE = "%d/mentat-wake";
      serviceConfig.LoadCredential = ["mentat-wake:${dir}/satellite.key"];
    };
  };
}
