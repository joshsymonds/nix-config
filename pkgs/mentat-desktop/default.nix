# Standalone desktop client. Build from the lock on the audio host.
{pkgs}: let
  py = pkgs.python3Packages;
  wheel = {pname, version, hash, platform, dependencies, python ? "py3", abi ? "none"}:
    py.buildPythonPackage {
      inherit pname version dependencies;
      format = "wheel";
      nativeBuildInputs = [pkgs.autoPatchelfHook];
      buildInputs = [pkgs.stdenv.cc.cc.lib];
      src = py.fetchPypi {
        inherit version hash platform python abi;
        pname = builtins.replaceStrings ["-"] ["_"] pname;
        dist = python;
        format = "wheel";
      };
    };
  features = wheel {
    pname = "pymicro-features";
    version = "2.0.2";
    platform = "manylinux_2_27_x86_64.manylinux_2_28_x86_64";
    python = "cp39";
    abi = "abi3";
    hash = "sha256-ZadqfHhR7g3WCD3aVrg1q53G7d6vEbNEYXlXWN6EbQ8=";
    dependencies = [];
  };
  detector = wheel {
    pname = "pymicro-wakeword";
    version = "2.5.0";
    platform = "manylinux_2_35_x86_64";
    hash = "sha256-OGn1NkArElTjvjVJ06Ri7NbtIc4sPnfsjrUBw8cAQXw=";
    dependencies = [features py.numpy];
  };
  livekit = wheel {
    pname = "livekit";
    version = "1.2.1";
    platform = "manylinux_2_28_x86_64";
    hash = "sha256-yaAmnMI6iJ4g9xZAWln7rjdaAkjqPS0EPaEDz7C3FxE=";
    dependencies = [py.aiofiles py.numpy py.protobuf py.types-protobuf];
  };
in pkgs.symlinkJoin {
  name = "mentat-desktop-runtime";
  paths = [(pkgs.python3.withPackages (_: [livekit detector py.aiohttp])) pkgs.libnotify];
}
