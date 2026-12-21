{
  runCommand,
  mentat,
  nodejs_24,
  python3,
}: let
  src = ../../hosts/ultraviolet/voice_experiment;
  released = mentat.packages.x86_64-linux;
  package = name: files: extra:
    runCommand name {} ''
      mkdir -p "$out/voice_experiment"
      cd "$out/voice_experiment"
      cp ${src}/{__init__,contract,report_contract,${files}}.py .
      echo ${mentat.rev} > "$out/mentat-rev"
      ${extra}
    '';
in {
  voice-experiment-ha = package "voice-experiment-ha" "bridge,diagnostics,acoustics" ''
    cp -r ${src}/custom_components "$out/"
  '';
  voice-broker = package "voice-broker" "broker,room,worker" ''
    ln -s ${released.voice-env} "$out/env"
    ln -s ${mentat}/voice "$out/voice"
  '';
  voice-experiment-check = package "voice-experiment-check" "diagnostics,check,acoustics" ''
    ln -s ${python3} "$out/env"
    cp ${src}/{credentials,preflight}.py .
    cp ${../../lib/voice-satellites.json} speakers.json
    mkdir "$out/voice"
    touch "$out/voice/__init__.py"
    cp ${mentat}/voice/house_{contract,rooms,responses,channel,ports}.py "$out/voice/"
  '';
  voice-daemon-connector = runCommand "voice-daemon-connector" {meta.mainProgram = "voice-daemon-connector";} ''
    mkdir -p "$out"/{mentat,bin}
    cd "$out/mentat"
    cp -r ${released.mentatd}/lib/mentat/src .
    chmod -R u+w src
    ln -s ${released.mentatd}/lib/mentat/{voice,node_modules,package.json} .
    patch --fuzz=0 -p1 < ${./mentat-house-channel.patch}
    patch --fuzz=0 -p1 < ${./mentat-phone-playlists.patch}
    patch --fuzz=0 -p1 < ${./mentat-wake-only.patch}
    ln -s ${python3}/bin/python3 "$out/python"
    ln -s ${released.mentatd}/bin/mentat-reminder "$out/bin/"
    printf '#!%s\nexec %s/node %s/mentat/src/main.ts "$@"\n' "$SHELL" "$out" "$out" > "$out/bin/voice-daemon-connector"
    chmod +x "$out/bin/voice-daemon-connector"
    ln -s ${nodejs_24}/bin/node "$out/node"
    cp ${src}/daemon.ts "$out/"
    echo ${mentat.rev} > "$out/mentat-rev"
  '';
}
