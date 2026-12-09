# Prints the store paths a post-build hook should push to atticd, one per line.
# devenv builds a fresh shell environment each time a shell is entered, so
# these four names were 87% of uploads (6,710 a day from vermissian) and
# 37 of 15,922 were ever fetched. Each upload wrote new chunk files to the NAS.
{pkgs}:
pkgs.writeShellScript "attic-push-filter" ''
  for p in "$@"; do
    case "$p" in
      *-devenv-shell-env | *-devenv-shell | *-tasks.json | *-devenv-files-cleanup) ;;
      *) printf '%s\n' "$p" ;;
    esac
  done
''
