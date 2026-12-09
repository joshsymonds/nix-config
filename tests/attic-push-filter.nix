# The post-build hook's push filter drops devenv's per-shell derivations and
# passes every other store path through unchanged and in order.
{pkgs}: let
  filter = import ../modules/services/attic-push-filter.nix {inherit pkgs;};
in
  pkgs.runCommand "attic-push-filter-check" {} ''
    set -euo pipefail
    s=/nix/store/0123456789abcdfghijklmnpqrsvwxyz
    got=$(${filter} \
      $s-devenv-shell-env $s-hello-2.12 $s-devenv-shell $s-tasks.json \
      $s-devenv-files-cleanup $s-devenv-2.4.0 $s-devenv-shell-env-extra $s-nixos-system-x)
    want=$(printf '%s\n' $s-hello-2.12 $s-devenv-2.4.0 $s-devenv-shell-env-extra $s-nixos-system-x)
    if [ "$got" != "$want" ]; then
      echo "attic-push-filter: got [$got], want [$want]" >&2
      exit 1
    fi
    [ -z "$(${filter} $s-devenv-shell $s-tasks.json)" ] || { echo "attic-push-filter: kept a devenv path" >&2; exit 1; }
    [ -z "$(${filter})" ] || { echo "attic-push-filter: printed output for no paths" >&2; exit 1; }
    touch $out
  ''
