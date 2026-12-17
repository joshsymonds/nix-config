{
  writeShellApplication,
  python3,
  libnotify,
}: let
  python = python3.withPackages (p: [p.fastbencode p.requests]);
in
  writeShellApplication {
    name = "torrent-handoff";
    runtimeInputs = [libnotify];
    text = ''
      exec ${python}/bin/python3 -I ${./handoff.py} "$@"
    '';
  }
