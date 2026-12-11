# voice-timing: where a Home Assistant voice turn's time went. Reads the
# pipeline the living-room satellite uses from HA's pipeline debug API, joins
# each run with mentatd's 'turn timing' journal line, and with --tts times
# HA's TTS to its first audio byte. The program is voice-timing.py; the
# writer lints it with flake8 at build time.
{pkgs, ...}: let
  voiceTiming = pkgs.writers.writePython3Bin "voice-timing" {
    libraries = [pkgs.python3Packages.websockets];
  } (builtins.readFile ./voice-timing.py);
in {
  environment.systemPackages = [voiceTiming];
}
