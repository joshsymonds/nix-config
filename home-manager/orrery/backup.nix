# Every 10 minutes, copy orreryd's evidence blobs to the NAS. Blob names are
# content hashes, so a name already on the NAS holds the same bytes and is left
# alone; nothing on the NAS is deleted. orreryd's in-progress `.blob-*` temp
# files are skipped.
{pkgs, ...}: let
  orreryBackup = pkgs.writeShellApplication {
    name = "orrery-backup";
    runtimeInputs = with pkgs; [coreutils rsync util-linux];
    text = ''
      source="''${ORRERY_BACKUP_SRC:-$HOME/.local/state/orrery/evidence/blobs}"
      # The pinned orrery may not have written a blob yet, so the directory can be
      # absent; then there is nothing to copy.
      if [ ! -d "$source" ]; then
        echo "orrery-backup: no evidence blobs at $source; nothing to copy"
        exit 0
      fi
      if [ -n "''${ORRERY_BACKUP_DIR:-}" ]; then
        dest="$ORRERY_BACKUP_DIR"
      else
        # Trigger the automount, then require NFS before touching /mnt/claude.
        ls /mnt/claude >/dev/null 2>&1 || true
        if ! findmnt -n -t nfs,nfs4 /mnt/claude >/dev/null 2>&1; then
          echo "orrery-backup: /mnt/claude is not mounted (NAS down?)" >&2
          exit 1
        fi
        dest="/mnt/claude/$(uname -n)/orrery-evidence-blobs"
      fi

      mkdir -p "$dest"
      rsync --archive --no-owner --no-group --ignore-existing --exclude='.blob-*' "$source/" "$dest/"
    '';
  };
  pg = pkgs.postgresql_18;
  ready = pkgs.writeShellScript "orrery-pg-ready" ''
    until ${pg}/bin/pg_isready -q -h "$XDG_RUNTIME_DIR/orrery-postgres" -U orrery_owner -d orrery; do
      ${pkgs.coreutils}/bin/sleep 1
    done
    # Keep monitoring views outside the sealed controller schema. The local
    # owner can inspect statement totals for all databases from postgres.
    ${pg}/bin/psql -X -v ON_ERROR_STOP=1 -h "$XDG_RUNTIME_DIR/orrery-postgres" -U orrery_owner -d postgres \
      -c "CREATE EXTENSION IF NOT EXISTS pg_stat_statements"
  '';
  archive = pkgs.writeShellApplication {
    name = "orrery-pg-archive";
    runtimeInputs = with pkgs; [coreutils diffutils zstd];
    text = builtins.readFile ./pg-archive.sh;
  };
  backup = pkgs.writeShellApplication {
    name = "orrery-pg-backup";
    runtimeInputs = with pkgs; [pg coreutils findutils gnugrep rsync util-linux];
    text = builtins.readFile ./pg-backup.sh;
  };
in {
  home.packages = [orreryBackup];

  systemd.user.services.orrery-backup = {
    Unit = {
      Description = "Copy orrery evidence blobs to the NAS";
      After = ["network-online.target"];
    };
    Service = {
      Type = "oneshot";
      ExecStart = "${orreryBackup}/bin/orrery-backup";
    };
  };

  # The cutover creates the cluster explicitly. Never initialize a replacement
  # automatically in response to a missing mount or a bad data directory.
  systemd.user.services.orrery-postgres = {
    Unit.Description = "Local PostgreSQL for the Orrery controller";
    Service = {
      Type = "simple";
      RuntimeDirectory = "orrery-postgres";
      RuntimeDirectoryMode = "0700";
      ExecStart = "${pg}/bin/postgres -D %h/.local/state/orrery/pgdata -k %t/orrery-postgres -h '' -c shared_preload_libraries=pg_stat_statements -c archive_mode=on -c archive_timeout=1h -c \"archive_command=${archive}/bin/orrery-pg-archive %%p %%f\"";
      ExecStartPost = "${ready}";
      KillSignal = "SIGINT";
      KillMode = "mixed";
      TimeoutStopSec = 300;
      Restart = "on-failure";
    };
    Install.WantedBy = ["default.target"];
  };
  systemd.user.services.orreryd.Unit = {
    Wants = ["orrery-postgres.service"];
    After = ["orrery-postgres.service"];
  };
  systemd.user.services.orrery-serve.Unit.After = ["orrery-postgres.service"];
  systemd.user.services.orrery-pg-backup = {
    Unit = {
      Description = "Archive Orrery WAL and verified base backups to the NAS";
      After = ["orrery-postgres.service" "network-online.target"];
    };
    Service = {
      Type = "oneshot";
      ExecStart = "${backup}/bin/orrery-pg-backup";
    };
  };
  systemd.user.timers.orrery-pg-backup = {
    Unit.Description = "Copy PostgreSQL WAL to the NAS hourly";
    Timer = {
      OnCalendar = "hourly";
      Persistent = true;
    };
    Install.WantedBy = ["timers.target"];
  };

  systemd.user.timers.orrery-backup = {
    Unit.Description = "Copy orrery evidence blobs to the NAS every 10 minutes";
    Timer = {
      # No Persistent: systemd only honors it on OnCalendar= timers.
      OnBootSec = "2min";
      OnUnitActiveSec = "10min";
      Unit = "orrery-backup.service";
    };
    Install.WantedBy = ["timers.target"];
  };
}
