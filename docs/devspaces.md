# Dev Contexts

Long-lived shells run in tmux sessions managed by Vada. You start or attach a session with the `p` launcher, move around with the tmux bindings, and get Claude Code hook notices through `vadad`.

## Components
1. **Vada** (installed by `programs.vada` from Vada's Home Manager module)
   - `vada open` attaches or starts a project session
   - `vada tree` shows the Vada tree of panes
   - `vada help` prints the cheatsheet
   - `vada hook` is the Claude Code hook command
2. **`vadad`** (controller on ultraviolet)
   - `vada node` runs on vermissian, gnomon and ultraviolet
   - The controller routes `waiting` and `done` notices from `vada hook` to the desk stream and Web Push
   - On gnomon, the `vada-desk` unit shows desktop popups. Web Push reaches the phone through the relay named by `--push-host`
3. **`p` launcher**
   - On vermissian it works like `vada open`
   - On gnomon, ninuan and shrike it connects to vermissian over SSH
4. **tmux plugin** (`vada tmux-conf`)
   - Binds prefix `Space` to the Vada tree and prefix `s` to a shell for the current pane's directory
   - Appends Vada's status segment to the status line
   - Window titles are `#S:#W` (session:window)
5. **Kitty binding**
   - `kitty_mod+p` opens a tab running `p`
6. **Starship context chip**
   - Shows the Coder workspace name on Coder
   - Shows the hostname everywhere else

## Launching sessions

On vermissian, `p` takes these forms:

```
p                 attach the most recently active session, then open the tree
p .               the session for the current directory, else the picker
p WORD            a session named WORD, else the known directory named WORD (several: choose one), else the picker
p new NAME        create project directory NAME and a session for it
p WORDS...        open the picker with WORDS as the intent
```

On gnomon, ninuan and shrike, `p` works like `vada open --remote` on vermissian over ssh.

## Moving an existing fleet to Vada

Plan one coordinated cutover. The `vada` input must first point to a release
that provides `programs.vada`, `vada-node` and `observability/vada-rules.yml`.
Keep the previous generation and a verified backup until the fleet passes
its checks. Home Manager installs the new names but does not move stored data.

1. Follow the matching release's `docs/delivery/vada-fleet.md` protocol 9
   transition. Let switching sessions finish naturally. Drain remaining
   holders and old gate jobs before stopping writers and
   backup timers. Keep older clients on their matching generation until
   their remote host supports `vada open --remote`. Do not run both sets of
   units against the same data or ports.
2. Use the release's `scripts/migration/host/` procedure to preserve
   each host's mutable configuration and state under the new
   `~/.config/vada` and `~/.local/state/vada` paths. Let Home Manager recreate
   its links. Update external class definitions to use `vada-fleet-class`,
   `vada-gate` and the `vada` SSH user. The shared S3 cache starts cold under
   the `vada/` prefix. Leave existing objects untouched.
3. On ultraviolet, follow the matching release's one-time PostgreSQL
   import from v0.107.0 before the first seal. The schema digest matters. Preserve the source cluster, WAL
   archive and evidence. Verify the migrated `pgdata`, database `vada`,
   roles `vada_owner`, `vada_writer`, `vada_reader`, peer mappings and private
   `<store path>.postgres` file against `$XDG_RUNTIME_DIR/vada-postgres`.
   Keep historical NAS backups under their original cluster IDs. Check the
   new `vada-postgres` and `vada-evidence-blobs` destinations under
   `/mnt/claude/<hostname>/` before resuming timers.
4. Preserve tmux pane metadata under `@vada_*`, including `@vada_id`, and
   session directories under `@vada_dir` before reconnecting active panes.
   Reload the matching plugin. Restart clients with the new `VADA_*`
   settings and check that Claude lists one managed `vada` MCP server.
5. Verify the controller, nodes, gateway, notifications and both Prometheus
   jobs (`vadad` and `vada-serve`). Check a fresh backup and restore before
   retiring the old generation. Hand back the original fleet and data
   together only before the first seal while writes remain fenced. After a
   seal or possible write, preserve all evidence and recover forward.

## Help

`vada help` prints the cheatsheet. ultraviolet serves it on the tailnet only, at https://ultraviolet.tail82223.ts.net:10003/.
