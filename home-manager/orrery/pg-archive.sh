# PostgreSQL calls this once per completed WAL segment or history file.
umask 077
dest=$HOME/.local/state/orrery/pg-archive
mkdir -p "$dest"
if [[ -e "$dest/$2.zst" ]]; then
  zstd -dc "$dest/$2.zst" | cmp - "$1"
  exit
fi
zstd -q -1 -c "$1" > "$dest/.$2.partial"
sync "$dest/.$2.partial"
mv "$dest/.$2.partial" "$dest/$2.zst"
sync "$dest"
