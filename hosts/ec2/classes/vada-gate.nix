# On Vada's gate host, scripts/gate-remote.sh runs `just check`, `just android-test` or `nix flake check`
# as the vada user, from a checkout under ~/gate, inside the repo's devenv shell.
{pkgs, ...}: {
  users.users.vada = {
    isNormalUser = true;
    uid = 1002;
    linger = true;
    openssh.authorizedKeys.keys = import ../../../lib/ssh-keys.nix;
  };

  # Mounted beside Vada's Go caches (~/.cache/vada), never over them: the Go build cache renames and locks files,
  # which a Mountpoint mount does not serve.
  ec2Fleet.s3Cache = {
    # Existing S3 object keys. Change only when the shared cache is migrated.
    prefix = "orrery/";
    path = "/home/vada/.cache/fleet";
    user = "vada";
  };

  # devenv adds its own binary cache to the builds it asks for, which the daemon honours only for a trusted user.
  nix.settings.trusted-users = ["vada"];

  # Busy while a gate runs: gate-remote.sh runs each command under a shell named vada-gate-run. The guard runs as
  # root, so the shell it spawns is not matched by pgrep -u vada.
  ec2Fleet.busyCommand = "${pkgs.procps}/bin/pgrep -u vada -f vada-gate-run >/dev/null";

  # nix with flakes comes from the base (modules/nix/defaults.nix). Vada's own tools come from its devenv shell;
  # the box supplies what runs before that shell exists.
  environment.systemPackages = with pkgs; [devenv git just procps rsync tmux];
}
