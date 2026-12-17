umask 077
export PGHOST="${XDG_RUNTIME_DIR:?}/orrery-postgres"
export PGDATABASE=orrery
export PGUSER=orrery_owner
source=$HOME/.local/state/orrery/pg-archive
if [[ -n "${ORRERY_PG_BACKUP_DIR:-}" ]]; then
  dest=$ORRERY_PG_BACKUP_DIR
else
  ls /mnt/claude >/dev/null 2>&1 || true
  findmnt -n -t nfs,nfs4 /mnt/claude >/dev/null
  dest="/mnt/claude/$(uname -n)/orrery-postgres"
fi
# Never intermingle segments from different clusters.
id=$(psql -XAtq -v ON_ERROR_STOP=1 -c 'SELECT system_identifier FROM pg_control_system()')
[[ $id =~ ^[0-9]+$ ]]
dest="$dest/$id"
mkdir -p "$dest/wal" "$dest/base" "$source"
# A base remains usable until its successor is at least fourteen days old.
# Each completed backup is published atomically after checksum verification.
now=$(date +%s)
mapfile -t bases < <(find "$dest/base" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | grep -E '^[0-9]+$' | sort -nr)
if (( now - ${bases[0]:-0} >= 604800 )); then
  tmp=$(mktemp -d "$dest/base/.incomplete.XXXXXXXX")
  trap 'rm -rf -- "$tmp"' EXIT
  pg_basebackup -D "$tmp" -X stream --checkpoint=spread
  pg_verifybackup "$tmp"
  mv -T "$tmp" "$dest/base/$now"
  trap - EXIT
fi
rsync -a --no-owner --no-group --remove-source-files --include='*.zst' --exclude='*' "$source/" "$dest/wal/"
# Prune only after a successful sync. Keep the entire WAL range beginning
# before the oldest retained base and never delete timeline history.
oldest=
for base in "${bases[@]}"; do
  if [[ -n $oldest ]]; then
    rm -rf -- "$dest/base/$base"
  elif (( now - base > 1209600 )); then
    oldest=$base
  fi
done
if [[ -n $oldest ]]; then
  find "$dest/wal" -type f -name '*.zst' ! -name '*.history.zst' ! -newermt "@$((oldest - 86400))" -delete
fi
