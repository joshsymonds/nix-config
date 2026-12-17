# Torrent handoff

Open a single private torrent file with a remote qBittorrent 5.3 Web UI
that already permits this computer to use its API over HTTPS. The local
machine only uploads the torrent metadata. It leaves the original file
in place.

Create `~/.config/torrent-handoff/config.json` with the exact announce
hostname, Web UI base URL and an existing category.

```json
{
  "tracker": "tracker.example.org",
  "webui": "https://media.example.org/downloads/",
  "category": "private"
}
```

Build with `pkgs.callPackage ./pkgs/torrent-handoff {}` and use the
resulting `bin/torrent-handoff` as an Open With application for
`application/x-bittorrent`. The handler never watches a directory.
