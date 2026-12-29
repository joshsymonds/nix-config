# Every 10 minutes, copy vadad's evidence blobs to the NAS. Blob names are
# content hashes, so a name already on the NAS holds the same bytes and is left
# alone; nothing on the NAS is deleted. vadad's in-progress `.blob-*` temp
# files are skipped.
{pkgs, ...}: let
  vadaBackup = pkgs.writeShellApplication {
    name = "vada-backup";
    runtimeInputs = with pkgs; [coreutils rsync util-linux];
    text = ''
      source="''${VADA_BACKUP_SRC:-$HOME/.local/state/vada/evidence/blobs}"
      # Vada may not have written a blob yet, so the directory can be
      # absent; then there is nothing to copy.
      if [ ! -d "$source" ]; then
        echo "vada-backup: no evidence blobs at $source; nothing to copy"
        exit 0
      fi
      if [ -n "''${VADA_BACKUP_DIR:-}" ]; then
        dest="$VADA_BACKUP_DIR"
      else
        # Trigger the automount, then require NFS before touching /mnt/claude.
        ls /mnt/claude >/dev/null 2>&1 || true
        if ! findmnt -n -t nfs,nfs4 /mnt/claude >/dev/null 2>&1; then
          echo "vada-backup: /mnt/claude is not mounted (NAS down?)" >&2
          exit 1
        fi
        dest="/mnt/claude/$(uname -n)/vada-evidence-blobs"
      fi

      mkdir -p "$dest"
      rsync --archive --no-owner --no-group --ignore-existing --exclude='.blob-*' "$source/" "$dest/"
    '';
  };
  pg = pkgs.postgresql_18;
  ready = pkgs.writeShellScript "vada-pg-ready" ''
    until ${pg}/bin/pg_isready -q -h "$XDG_RUNTIME_DIR/vada-postgres" -U vada_owner -d vada; do
      ${pkgs.coreutils}/bin/sleep 1
    done
    # Keep monitoring views outside the sealed controller schema. The local
    # owner can inspect statement totals for all databases from postgres.
    ${pg}/bin/psql -X -v ON_ERROR_STOP=1 -h "$XDG_RUNTIME_DIR/vada-postgres" -U vada_owner -d postgres \
      -c "CREATE EXTENSION IF NOT EXISTS pg_stat_statements"
  '';
  archive = pkgs.writeShellApplication {
    name = "vada-pg-archive";
    runtimeInputs = with pkgs; [coreutils diffutils zstd];
    text = builtins.readFile ./pg-archive.sh;
  };
  backup = pkgs.writeShellApplication {
    name = "vada-pg-backup";
    runtimeInputs = with pkgs; [pg coreutils findutils gnugrep rsync util-linux];
    text = builtins.readFile ./pg-backup.sh;
  };
in {
  home.packages = [vadaBackup];

  systemd.user.services.vada-backup = {
    Unit = {
      Description = "Copy Vada evidence blobs to the NAS";
      After = ["network-online.target"];
    };
    Service = {
      Type = "oneshot";
      ExecStart = "${vadaBackup}/bin/vada-backup";
    };
  };

  # The cutover creates the cluster explicitly. Never initialize a replacement
  # automatically in response to a missing mount or a bad data directory.
  systemd.user.services.vada-postgres = {
    Unit.Description = "Local PostgreSQL for the Vada controller";
    Service = {
      Type = "simple";
      RuntimeDirectory = "vada-postgres";
      RuntimeDirectoryMode = "0700";
      ExecStart = "${pg}/bin/postgres -D %h/.local/state/vada/pgdata -k %t/vada-postgres -h '' -c shared_preload_libraries=pg_stat_statements -c archive_mode=on -c archive_timeout=1h -c \"archive_command=${archive}/bin/vada-pg-archive %%p %%f\"";
      ExecStartPost = "${ready}";
      KillSignal = "SIGINT";
      KillMode = "mixed";
      TimeoutStopSec = 300;
      Restart = "on-failure";
    };
    Install.WantedBy = ["default.target"];
  };
  systemd.user.services.vadad.Unit = {
    Wants = ["vada-postgres.service"];
    After = ["vada-postgres.service"];
  };
  systemd.user.services.vada-serve.Unit.After = ["vada-postgres.service"];
  systemd.user.services.vada-pg-backup = {
    Unit = {
      Description = "Archive Vada WAL and verified base backups to the NAS";
      After = ["vada-postgres.service" "network-online.target"];
    };
    Service = {
      Type = "oneshot";
      ExecStart = "${backup}/bin/vada-pg-backup";
    };
  };
  systemd.user.timers.vada-pg-backup = {
    Unit.Description = "Copy PostgreSQL WAL to the NAS hourly";
    Timer = {
      OnCalendar = "hourly";
      Persistent = true;
    };
    Install.WantedBy = ["timers.target"];
  };

  systemd.user.timers.vada-backup = {
    Unit.Description = "Copy Vada evidence blobs to the NAS every 10 minutes";
    Timer = {
      # No Persistent: systemd only honors it on OnCalendar= timers.
      OnBootSec = "2min";
      OnUnitActiveSec = "10min";
      Unit = "vada-backup.service";
    };
    Install.WantedBy = ["timers.target"];
  };
}
