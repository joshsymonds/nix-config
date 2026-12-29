# Claude Code Remote Sessions with Vada

Claude Code runs on vermissian, the work and dev server, inside tmux sessions.
[Vada](https://github.com/joshsymonds/vada) opens and tracks those sessions.
Its launcher is `p`. From gnomon, ninuan, or shrike, `p` opens the sessions on
vermissian over ssh. On vermissian, `p` runs the launcher locally.

## Opening a session

From gnomon, ninuan, or shrike, `p` connects to vermissian over SSH and
passes the arguments through unchanged, just like `vada open --remote`.

| Command | Effect |
| --- | --- |
| `p` | Attach the most recently active session, then open the tree |
| `p .` | The session for the current directory, else the picker. Exits 2 on a remote client: `.` is local only, so run it on vermissian |
| `p WORD` | The session named `WORD`, else the known directory named `WORD` (several: choose one), else the picker |
| `p new NAME` | Create project directory `NAME` and a session for it (`--root DIR` sets the parent) |
| `p WORDS...` | Open the picker with `WORDS` as the intent |

On vermissian, `p` works like `vada open` locally, so every form above works there,
including `p .`.

## tmux

Vada's Home Manager module loads the tmux plugin.

- prefix `Space` opens the Vada tree in a popup.
- prefix `s` opens a shell popup for the current pane's directory.
- The plugin appends its status segment to `status-right`.

tmux titles are `#S:#W` (session name, then window name), so the terminal and
Kitty tab titles name the session and window that produced the output.

## Kitty

`kitty_mod+p` opens a tab that runs Vada's `p` launcher. The binding lives in
`home-manager/kitty/default.nix`.

## Prompt

Starship's context chip shows the Coder workspace name inside a Coder
workspace, and the hostname everywhere else.

## Help

`vada help` prints the cheatsheet. ultraviolet serves the cheatsheet on the
tailnet only, at https://ultraviolet.tail82223.ts.net:10003/.

## Notifications

On ultraviolet, `vadad` routes notices when a pane enters `waiting` or `done`.
See [Vada's notice routing rules](https://github.com/joshsymonds/vada/blob/v0.107.0/docs/reference.md#notice-routing)
for when a notice reaches the desk or phone.

Each fleet host runs `vada node` and exposes the fleet's desk stream through
`vada notices`. On gnomon, the `orrery-desk` user unit
(`home-manager/orrery/desk.nix`) runs `vada desk` to read the local stream and
the controller's stream over SSH. A `waiting` notice appears as a critical
popup. Web Push uses ultraviolet's ntfy relay at
`https://ultraviolet.tail82223.ts.net:8491`, configured with `--push-host`.
