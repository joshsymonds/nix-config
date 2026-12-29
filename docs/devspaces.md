# Dev Contexts

Long-lived shells run in tmux sessions managed by Vada. You start or attach a session with the `p` launcher, move around with the tmux bindings, and get Claude Code hook notices through `vadad`.

## Components
1. **Vada** (installed by `programs.orrery` from Vada's Home Manager module)
   - `vada open` attaches or starts a project session
   - `vada tree` shows the Vada tree of panes
   - `vada help` prints the cheatsheet
   - `vada hook` is the Claude Code hook command
2. **`vadad`** (controller on ultraviolet)
   - `vada node` runs on vermissian, gnomon and ultraviolet
   - The controller routes `waiting` and `done` notices from `vada hook` to the desk stream and Web Push
   - On gnomon, the `orrery-desk` unit shows desktop popups. Web Push reaches the phone through the relay named by `--push-host`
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

The pinned Home Manager module still uses the `orrery` alias internally so `p` also works with older remote hosts.

## Help

`vada help` prints the cheatsheet. ultraviolet serves it on the tailnet only, at https://ultraviolet.tail82223.ts.net:10003/.
