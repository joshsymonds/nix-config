{
  lib,
  stdenv,
  fetchurl,
  patchelf,
  perl,
  darwin,
}: let
  version = "2.1.354";
  gcsBase = "https://storage.googleapis.com/claude-code-dist-86c565f3-f756-42ad-8dfa-d59b1c096819/claude-code-releases/${version}";

  sources = {
    "aarch64-darwin" = fetchurl {
      url = "${gcsBase}/darwin-arm64/claude";
      hash = "sha256-JJIwxSP8IChPCeX5RFEXacxGYqDleZs32+VFvY2Idhg=";
    };
    "x86_64-darwin" = fetchurl {
      url = "${gcsBase}/darwin-x64/claude";
      hash = "sha256-ZxkgsnYeO7lcLCOS11AOFFLUlmIQK3bJ4RJdvQCt9Hk=";
    };
    "x86_64-linux" = fetchurl {
      url = "${gcsBase}/linux-x64/claude";
      hash = "sha256-kN5PMn45t1DZWS9cUlSzmPQ7XbxvqpHcaItwBpZu1+U=";
    };
    "aarch64-linux" = fetchurl {
      url = "${gcsBase}/linux-arm64/claude";
      hash = "sha256-VRk8OexR3RxGKbaXF3YfHOT/L6HxGfjZ2Z5aI8J1Ru8=";
    };
  };
in
  stdenv.mkDerivation {
    pname = "claude-code-cli";
    inherit version;

    src = sources.${stdenv.hostPlatform.system} or (throw "Unsupported platform: ${stdenv.hostPlatform.system}");

    nativeBuildInputs = [perl] ++ lib.optionals stdenv.hostPlatform.isLinux [patchelf];

    dontUnpack = true;
    dontConfigure = true;
    dontBuild = true;
    dontStrip = true;
    dontPatchELF = true;

    installPhase =
      ''
        runHook preInstall
        mkdir -p "$out/bin"
        cp "$src" "$out/bin/claude"
        chmod +wx "$out/bin/claude"
      ''
      + lib.optionalString stdenv.hostPlatform.isLinux ''
        patchelf --set-interpreter "$(cat ${stdenv.cc}/nix-support/dynamic-linker)" "$out/bin/claude"
      ''
      + ''
        # 2.1.354 ships a Bun AOT image. There are no JS module bodies
        # to edit or per-module bytecode caches to drop. The feature keys
        # are still in the string table, packed without word boundaries.
        # Hide past sessions in the agent view and leave the server-supplied
        # heron_brook prompt section unset. Keep the *_applied event intact.
        # Home Manager sets gateway compaction and installs the Steward
        # agent-row mod. Dangerous removal prompts use upstream behavior.
        cp "$out/bin/claude" "$TMPDIR/claude.stock"
        if ! perl -0777 -pe '
          my $size = length;
          my $past = s/tengu_fleet_past_sessions/tengu_fleet_past_sessionz/g;
          my $heron = s/tengu_heron_brook(?!_applied)/tengu_heron_brooz/g;
          die "Claude Code feature key layout changed\n"
            unless $past == 1 && $heron == 1 && length == $size;
        ' "$TMPDIR/claude.stock" > "$out/bin/claude"; then
          echo "warning: Claude Code feature keys changed; restoring stock binary" >&2
          cp "$TMPDIR/claude.stock" "$out/bin/claude"
        fi
      ''
      + lib.optionalString stdenv.hostPlatform.isDarwin ''

        # Any byte edit invalidates the embedded code signature, and macOS
        # SIGKILLs a Mach-O with an invalid signature at exec. Re-sign ad hoc
        # here, before the sanity gate, so the gate exercises the binary that
        # actually ships.
        source ${darwin.signingUtils}
        sign "$out/bin/claude"
      ''
      + ''

        # Runnable sanity gate: the patched binary must still start. On failure,
        # restore the unpatched binary (do not fail the build).
        export HOME="$TMPDIR"
        if ! timeout 120 "$out/bin/claude" --version >/dev/null 2>&1; then
          echo "warning: patched claude --version failed sanity; restoring stock binary" >&2
          cp "$TMPDIR/claude.stock" "$out/bin/claude"
        fi
        rm -f "$TMPDIR/claude.stock"

        runHook postInstall
      '';

    meta = {
      description = "Anthropic Claude Code CLI - native binary";
      homepage = "https://github.com/anthropics/claude-code";
      license = lib.licenses.unfree;
      maintainers = [];
      platforms = ["aarch64-darwin" "x86_64-darwin" "x86_64-linux" "aarch64-linux"];
      mainProgram = "claude";
    };
  }
