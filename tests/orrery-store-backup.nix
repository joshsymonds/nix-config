# Provision and restore a disposable PostgreSQL cluster and check blob sync.
{pkgs}: let
  module = import ../home-manager/orrery/backup.nix {
    inherit pkgs;
    hostname = "vermissian";
  };
  service = module.systemd.user.services.orrery-pg-backup.Service;
  postgresStart = module.systemd.user.services.orrery-postgres.Service.ExecStart;
  backupService = module.systemd.user.services.orrery-backup.Service;
in
  pkgs.runCommand "orrery-store-backup-check" {
    nativeBuildInputs = with pkgs; [coreutils gnugrep postgresql_18 zstd];
  } ''
    set -euo pipefail

    CASE=setup
    fail() {
      echo "orrery-store-backup check [$CASE]: $1" >&2
      exit 1
    }

    printf '%s\n' "${backupService.ExecStart}" > exec-start-backup.txt
    test "${module.systemd.user.timers.orrery-pg-backup.Timer.OnCalendar}" = hourly || fail "WAL sync interval"
    CASE=blob-sync-no-sqlite
    # The blob sync copies files only; it must not take a sqlite .backup of the store.
    if grep -Eq 'sqlite|\.backup' "$(cat exec-start-backup.txt)"; then
      fail "orrery-backup still takes a sqlite .backup copy"
    fi

    CASE=blob-sync-timer
    # The timer repeats every 10 minutes and has a start trigger; the nightly
    # calendar schedule is gone.
    [ "${toString (module.systemd.user.timers.orrery-backup.Timer.OnUnitActiveSec or "missing")}" = 10min ] \
      || fail "orrery-backup timer does not repeat every 10 minutes"
    [ "${toString (module.systemd.user.timers.orrery-backup.Timer.OnBootSec or "missing")}" != missing ] \
      || fail "orrery-backup timer has no start trigger, so it never fires"
    [ "${toString (module.systemd.user.timers.orrery-backup.Timer.OnCalendar or "missing")}" = missing ] \
      || fail "orrery-backup timer still has a calendar schedule"

    CASE=blob-sync-copy
    # Scratch source and NAS-side destination. The destination already holds a
    # file named like a source blob with other bytes, and a file the source lacks.
    blobs=$PWD/blobs
    src=$blobs/src
    dst=$blobs/dst
    mkdir -p "$src" "$dst" "$blobs/home"
    printf 'blob one\n' > "$src/1111.json"
    printf '\000\001\377blob two' > "$src/2222.bin"
    printf 'blob four\n' > "$src/4444.txt"
    printf 'half written\n' > "$src/.blob-3333"
    printf 'NAS copy, must survive\n' > "$dst/1111.json"
    printf 'only on the NAS\n' > "$dst/9999.json"
    HOME="$blobs/home" ORRERY_BACKUP_SRC="$src" ORRERY_BACKUP_DIR="$dst" "$(cat exec-start-backup.txt)" >copy.log 2>&1 \
      || { cat copy.log >&2; fail "orrery-backup exited non-zero with blobs in the source"; }
    cmp -s "$src/2222.bin" "$dst/2222.bin" || fail "blob 2222.bin did not reach the destination with identical bytes"
    cmp -s "$src/4444.txt" "$dst/4444.txt" || fail "blob 4444.txt did not reach the destination with identical bytes"
    [ "$(cat "$dst/1111.json")" = 'NAS copy, must survive' ] \
      || fail "a destination file of the same name was overwritten"
    [ "$(cat "$dst/9999.json")" = 'only on the NAS' ] || fail "a destination file absent from the source was deleted"
    [ ! -e "$dst/.blob-3333" ] || fail "a .blob-* temp file from the source was copied"
    [ "$(ls -A "$dst")" = "$(printf '%s\n' 1111.json 2222.bin 4444.txt 9999.json)" ] \
      || fail "destination holds [$(ls -A "$dst" | paste -sd, -)]"

    CASE=blob-sync-missing-source
    # orreryd has written no blobs yet, so the source directory may not exist.
    HOME="$blobs/home" ORRERY_BACKUP_SRC="$blobs/absent" ORRERY_BACKUP_DIR="$blobs/absent-dst" \
      "$(cat exec-start-backup.txt)" >missing.log 2>&1 \
      || { cat missing.log >&2; fail "orrery-backup exited non-zero when the blob directory is missing"; }
    [ -z "$(ls -A "$blobs/absent-dst" 2>/dev/null)" ] || fail "orrery-backup copied files with no source directory"

    CASE=pg-restore
    export HOME="$PWD/home" XDG_RUNTIME_DIR="$PWD/run"
    export PGHOST="$XDG_RUNTIME_DIR/orrery-postgres" PGUSER=orrery_owner
    export ORRERY_PG_BACKUP_DIR="$PWD/nas"
    mkdir -p "$HOME/.local/state/orrery/pg-archive" "$PGHOST"
    initdb -U orrery_owner --no-locale -E UTF8 -D source
    echo "listen_addresses='''" >> source/postgresql.conf
    echo "unix_socket_directories='$PGHOST'" >> source/postgresql.conf
    # Use the actual service's archiver. A short checkpoint keeps the
    # disposable cluster's spread base backup fast.
    archiver=$(sed -E 's|.*archive_command=([^ ]+) .*|\1|' <<'EOF'
    ${postgresStart}
    EOF
    )
    test -x "$archiver"
    cat >> source/postgresql.conf <<EOF
    archive_mode=on
    archive_command='$archiver %p %f'
    checkpoint_timeout='30s'
    checkpoint_completion_target=0.1
    EOF
    # Carry the PostgreSQL service's preload setting into this cluster and its backup.
    sed -nE 's/.* -c shared_preload_libraries=([^ ]+).*/shared_preload_libraries=\1/p' <<'EOF' >> source/postgresql.conf
    ${postgresStart}
    EOF
    pg_ctl -D source -l source.log -w start
    trap 'pg_ctl -D source -m immediate stop || true' EXIT
    CASE=statement-statistics
    check_stats() {
      ${module.systemd.user.services.orrery-postgres.Service.ExecStartPost}
      psql -X -d orrery -v ON_ERROR_STOP=1 -c 'SELECT count(*) FROM events' >/dev/null
      test "$(psql -XAtq -d postgres -v ON_ERROR_STOP=1 -c "
        SELECT EXISTS (SELECT FROM pg_stat_statements
          WHERE dbid = (SELECT oid FROM pg_database WHERE datname = 'orrery')
            AND query = 'SELECT count(*) FROM events' AND calls > 0)")" = t || fail "missing controller query"
      test "$(psql -XAtq -d orrery -c "SELECT to_regclass('public.pg_stat_statements') IS NULL")" = t ||
        fail "statistics installed in controller schema"
    }
    createdb orrery
    psql -X -d orrery -v ON_ERROR_STOP=1 -c 'CREATE TABLE events (id bigint); INSERT INTO events VALUES (42); CREATE TABLE heads (high bigint); INSERT INTO heads VALUES (42)'
    check_stats
    CASE=pg-restore
    id=$(psql -XAtq -d orrery -c 'SELECT system_identifier FROM pg_control_system()')
    "${service.ExecStart}"
    CASE=wal-replay
    psql -X -d orrery -v ON_ERROR_STOP=1 <<'SQL'
    BEGIN;
    INSERT INTO events VALUES (43);
    UPDATE heads SET high = 43;
    COMMIT;
    SELECT pg_create_restore_point('after_event');
    UPDATE heads SET high = 44;
    SQL
    segment=$(psql -XAtq -d orrery -c "SELECT pg_walfile_name(pg_switch_wal())")
    for attempt in {1..60}; do
      if test -f "$HOME/.local/state/orrery/pg-archive/$segment.zst"; then break; fi
      sleep 1
    done
    "${service.ExecStart}"
    test -f "$ORRERY_PG_BACKUP_DIR/$id/wal/$segment.zst" || { cat source.log; fail "missing WAL"; }
    pg_ctl -D source -w -m fast stop
    trap - EXIT
    base=$(find "$ORRERY_PG_BACKUP_DIR/$id/base" -mindepth 1 -maxdepth 1 -type d)
    pg_verifybackup "$base"
    cp -a "$base" restored
    touch restored/recovery.signal
    cat >> restored/postgresql.conf <<EOF
    archive_mode=off
    restore_command='zstd -dc "$ORRERY_PG_BACKUP_DIR/$id/wal/%f.zst" > "%p"'
    recovery_target_name='after_event'
    recovery_target_action=promote
    hot_standby=off
    EOF
    pg_ctl -D restored -l restored.log -w start || { cat restored.log; fail "recovery failed"; }
    trap 'pg_ctl -D restored -m immediate stop || true' EXIT
    for attempt in {1..60}; do
      if pg_isready -q -d orrery; then break; fi
      sleep 1
    done
    pg_isready -q -d orrery || { cat restored.log; fail "restore never became ready"; }
    result=$(psql -XAtq -d orrery -c "SELECT string_agg(id::text, ',' ORDER BY id), (SELECT high FROM heads) FROM events")
    test "$result" = '42,43|43' || fail "wrong restored events or cursor $result"
    check_stats
    pg_ctl -D restored -w -m fast stop
    trap - EXIT
    touch $out
  ''
