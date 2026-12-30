{
  pkgs,
  vermissian,
}: let
  zsh = vermissian.programs.zsh.package;
in
  assert vermissian.users.users.joshsymonds.shell.outPath == zsh.outPath;
  assert vermissian.home-manager.users.joshsymonds.programs.zsh.package.outPath == zsh.outPath;
    pkgs.runCommand "zsh-store-glob-check" {
      nativeBuildInputs = [zsh];
    } ''
      # The sandbox has a small store. Bound the shell even on a builder
      # without sandboxing in case a future zsh upgrade breaks the guard.
      ulimit -v 131072
      unset VADA_SESSION CODEX_THREAD_ID CLAUDECODE
      ln -s /nix/store alias-store

      blocked() {
        if env "$1" zsh -fo pipefail -c "$2" >stdout 2>stderr; then
          echo "unexpected success: $2" >&2
          exit 1
        fi
        grep -F 'agent glob over /nix/store blocked' stderr
        grep -F 'devenv/direnv' stderr
        test ! -s stdout
      }

      blocked CODEX_THREAD_ID=test 'ls /nix/store/*/bin/{rsvg-convert,magick,inkscape} | head'
      blocked VADA_SESSION=test 'root=/nix/store; print -r -- "$root"/*-inkscape*/bin/*(N)'
      blocked CLAUDECODE=1 'cd /nix/store && print -r -- **/bin/magick'
      blocked CODEX_THREAD_ID=test 'print -r -- alias-store/[a-z]*'
      blocked VADA_SESSION=test 'setopt nullglob; print -r -- /nix/store/*'

      # Literal examples, ordinary project globs and a known package's bin
      # directory must all remain usable in an agent shell.
      touch local-file
      VADA_SESSION=test zsh -fec '
        [[ $(print -r -- "/nix/store/*/bin/*") == "/nix/store/*/bin/*" ]]
        [[ $(print -r -- local-*) == local-file ]]
        print -rl -- ${zsh}/bin/z* | grep -Fx ${zsh}/bin/zsh
      '
      # A narrow top-level match still works in an unmarked shell.
      zsh -fc 'print -rl -- ${zsh}*' | grep -Fx ${zsh}
      touch "$out"
    ''
