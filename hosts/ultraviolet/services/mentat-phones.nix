# Opt in only after updating the Mentat pin and provisioning all three units.
{
  config,
  inputs,
  lib,
  ...
}: let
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
        assertion = builtins.pathExists "${inputs.mentat}/src/phone-hub.ts";
        message = "Update the Mentat pin to a release with enrolled phones first.";
      }
    ];

    systemd.services.mentatd = {
      environment = {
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
