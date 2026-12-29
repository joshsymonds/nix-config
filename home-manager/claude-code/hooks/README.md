# Coding-agent hooks

Hook scripts deployed verbatim to `~/.claude/hooks/`
by `../default.nix` (`mkClaudeFiles`), wired up in `../settings.json`:

- `aws-profile-mirror.sh` — `PostToolUse`/`Bash` hook.

## Vada notifications

Pi integrates separately at the root TUI `agent_settled` event; there is no
Codex integration.

On ultraviolet, `vadad` routes pane transitions to `waiting` or `done` under
[Vada's notice routing rules](https://github.com/joshsymonds/vada/blob/v0.107.0/docs/reference.md#notice-routing).
On gnomon, the `orrery-desk` user unit (`home-manager/orrery/desk.nix`) runs
`vada desk` to read the local stream and the controller's stream over SSH.
It shows desktop popups with a tick. A `waiting` notice is a critical popup.
Web Push reaches the phone through the controller's ntfy relay on port 8491.
The controller's `--push-host` names that relay.
