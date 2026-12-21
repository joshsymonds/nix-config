#!/usr/bin/env bash
set -eu
cd "$(dirname "$0")/../.."
test "$(hostname)" = gnomon
exec nix build --max-jobs 2 --cores 2 --option builders "" --out-link "$HOME/.local/state/mentat-desktop/python" --impure --expr '
let
  tree = builtins.getFlake ("git+file://" + toString ./.);
in import ./pkgs/mentat-desktop {pkgs = tree.inputs.nixpkgs.legacyPackages.x86_64-linux;}
'
