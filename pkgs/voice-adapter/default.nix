{
  runCommand,
  mentat,
  ha,
}: let
  python = ha.python3Packages.python;
  deps = python.withPackages (ps:
    builtins.concatMap (name: ha.getPackages name ps) [
      "esphome"
      "bluetooth"
      "usb"
      "ffmpeg"
      "zeroconf"
    ]);
in
  runCommand "voice-adapter" {} ''
    site=$out/${python.sitePackages}
    mkdir -p "$site"/{voice,voice_adapter}
    cp ${../../hosts/ultraviolet/voice_adapter}/*.py "$site/voice_adapter/"
    cp ${../../lib/voice-satellites.json} "$site/voice_adapter/speakers.json"
    touch "$site/voice/__init__.py"
    cp ${mentat}/voice/house_{contract,rooms,responses,channel,ports}.py "$site/voice/"
    cp ${mentat}/ha/custom_components/mentat/followup.py "$site/voice_adapter/followup.py"
    echo ${mentat.rev} > "$out/mentat-rev"
    ln -s ${mentat}/voice "$out/released"
    ln -s ${ha} "$out/ha"
    ln -s ${deps} "$out/deps"
  ''
