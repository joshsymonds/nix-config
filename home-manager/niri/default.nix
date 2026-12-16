{
  lib,
  pkgs,
  osConfig,
  ...
}: let
  # niri's WM modifier is host-scoped. On hosts running the keyd Mac-style
  # remap (gnomon) the Option key emits Super and every WM/launcher/DMS/
  # lock/screenshot bind lives on Super, leaving the Alt and Ctrl keysyms
  # entirely free for bare-Proton games. Elsewhere (e.g. stygianlibrary,
  # which has no keyd remap) the binds stay on Alt as before. See
  # modules/services/keyd.nix.
  mod =
    if (osConfig.services.keyd-mac-style.enable or false)
    then "Super"
    else "Alt";

  # Region pick → satty annotate → wl-copy + timestamped save. Shared by the
  # Shift+Print and Super+Shift+5 binds. slurp's -d shows the selection's
  # pixel dimensions while dragging (the "screen ruler" side-effect). The
  # whole chain runs in one `sh -c` so grim's PNG streams through stdin
  # into satty without ever touching disk; satty writes the final file
  # itself via its strftime --output-filename template, and --early-exit
  # closes it as soon as you copy or save.
  sattyPipeline = [
    "sh"
    "-c"
    ''mkdir -p "$HOME/Pictures/Screenshots" && grim -g "$(slurp -d)" - | satty --filename - --output-filename "$HOME/Pictures/Screenshots/satty-%Y%m%d-%H%M%S.png" --copy-command wl-copy --early-exit''
  ];

  # AI-driveable snapshot tool. Captures pixels + niri's structural metadata
  # into a fresh /tmp/niri-snap/<ts>/ dir, prints a JSON manifest to stdout,
  # and updates /tmp/niri-snap/latest. Designed so an agent can run one
  # command and read one stdout line to find every artifact.
  #
  # Mode selection:
  #   default     focused output. Uses `screenshot-screen --path`, which is
  #               the only screenshot variant that takes an output path, so
  #               we can write straight to our temp dir.
  #   --window    focused window (or by id). `screenshot-window` has no
  #               --path option, so we set `--write-to-disk false` and pull
  #               the PNG out of the wl-clipboard via wl-paste.
  #
  # Caveat: niri's screenshot actions always populate the wl-clipboard with
  # the captured image. This tool inherits that — running it overwrites
  # whatever the user had on the clipboard. The same is true of every other
  # screenshot path on this system (Print binds, satty pipeline), so the
  # cost is consistent rather than surprising.
  # Launcher hotkeys: focus the app's window if one exists, otherwise launch
  # it. With multiple matches, cycles to the next window after the
  # currently-focused one (or the first match if focus is elsewhere).
  #
  # The app is named by its desktop-file id, and both the window match and
  # the launch come from that .desktop file: the app_id is its
  # StartupWMClass (the file id when absent), the launch is its Exec via
  # `gio launch`. Binds therefore never restate an app_id — Electron apps
  # rename their window class across versions (claude-desktop →
  # com.anthropic.Claude, obsidian → md.obsidian.Obsidian, 1Password →
  # com.onepassword.OnePassword), and a stale hand-written id silently turns
  # every press into a second launch. The package that renames the window
  # ships the matching .desktop in the same derivation. Lookup follows the
  # XDG precedence (XDG_DATA_HOME first), so a user-level override like
  # us.zoom.Zoom.desktop wins over the package's entry. app_id matching is
  # case-insensitive exact: Slack declares "Slack" but reports "slack".
  #
  # --tray-comm covers apps that keep running as a tray icon after their
  # last window closes and ignore a relaunch (ChatGPT: the second instance
  # hands off to the background one, which never reopens its window). With
  # no matching window, the tray item owned by a process with that comm is
  # Activate()d — what clicking the icon does — before falling back to spawn.
  focus-or-spawn = pkgs.writeShellApplication {
    name = "focus-or-spawn";
    runtimeInputs = with pkgs; [jq systemd libnotify];
    text = ''
      set -euo pipefail

      usage() {
        cat <<'EOF'
      Usage: focus-or-spawn --desktop <id> [--title-regex <re>] [--tray-comm <comm>] [-- <command> [args...]]

        --desktop <id>      Desktop-file id (e.g. md.obsidian.Obsidian). Windows
                            match its StartupWMClass (or the id itself),
                            case-insensitively; launching runs its Exec.
        --title-regex <re>  Optional regex (case-insensitive) further narrowing
                            matches by title.
        --tray-comm <comm>  With no matching window, activate the tray icon
                            owned by a process with this comm, if one exists.
        <command>           Argv to spawn through niri instead of the desktop
                            file's Exec (e.g. a fallback focus-or-spawn tier).

      With one match, focuses it. With multiple matches, focuses the next one
      after the currently-focused window (cycle), or the first match if focus
      is elsewhere. With zero matches, activates the --tray-comm tray icon if
      there is one, else launches via niri.
      EOF
      }

      # First <id>.desktop in XDG precedence order. niri's environment
      # carries XDG_DATA_DIRS but not XDG_DATA_HOME, so default it per spec.
      find_desktop_file() {
        local dir dirs
        IFS=: read -ra dirs <<<"''${XDG_DATA_HOME:-$HOME/.local/share}:''${XDG_DATA_DIRS:-/usr/local/share:/usr/share}"
        for dir in "''${dirs[@]}"; do
          if [[ -n "$dir" && -f "$dir/applications/$1.desktop" ]]; then
            printf '%s\n' "$dir/applications/$1.desktop"
            return 0
          fi
        done
        return 1
      }

      # Activate the StatusNotifierItem whose D-Bus owner has /proc comm
      # $1. Watcher entries are "<bus-name><object-path>", or a bare bus
      # name meaning the default /StatusNotifierItem path.
      activate_tray() {
        local items item service obj pid
        items="$(busctl --user --json=short get-property org.kde.StatusNotifierWatcher \
          /StatusNotifierWatcher org.kde.StatusNotifierWatcher RegisteredStatusNotifierItems \
          2>/dev/null | jq -r '.data[]')" || return 1
        while IFS= read -r item; do
          [[ -n "$item" ]] || continue
          service="''${item%%/*}"
          if [[ "$item" == */* ]]; then obj="/''${item#*/}"; else obj=/StatusNotifierItem; fi
          pid="$(busctl --user --json=short call org.freedesktop.DBus /org/freedesktop/DBus \
            org.freedesktop.DBus GetConnectionUnixProcessID s "$service" 2>/dev/null \
            | jq -r '.data[0]')" || continue
          [[ "$(cat "/proc/$pid/comm" 2>/dev/null)" == "$1" ]] || continue
          busctl --user call "$service" "$obj" org.kde.StatusNotifierItem Activate ii 0 0 && return 0
        done <<<"$items"
        return 1
      }

      desktop_id=""
      title_re=""
      tray_comm=""
      while (( $# )); do
        case "$1" in
          -h|--help) usage; exit 0 ;;
          --desktop)
            [[ $# -ge 2 ]] || { printf 'focus-or-spawn: --desktop needs a value\n' >&2; exit 2; }
            desktop_id="$2"; shift 2 ;;
          --title-regex)
            [[ $# -ge 2 ]] || { printf 'focus-or-spawn: --title-regex needs a value\n' >&2; exit 2; }
            title_re="$2"; shift 2 ;;
          --tray-comm)
            [[ $# -ge 2 ]] || { printf 'focus-or-spawn: --tray-comm needs a value\n' >&2; exit 2; }
            tray_comm="$2"; shift 2 ;;
          --) shift; break ;;
          *) printf 'focus-or-spawn: unknown flag: %s\n' "$1" >&2; usage >&2; exit 2 ;;
        esac
      done

      if [[ -z "$desktop_id" ]]; then
        printf 'focus-or-spawn: --desktop required\n' >&2
        exit 2
      fi
      if ! desktop_file="$(find_desktop_file "$desktop_id")"; then
        printf 'focus-or-spawn: no %s.desktop in XDG_DATA_HOME or XDG_DATA_DIRS\n' "$desktop_id" >&2
        notify-send -a focus-or-spawn "Launcher bind broken" "No $desktop_id.desktop found" 2>/dev/null || true
        exit 1
      fi
      app_id="$(awk -F= '
        /^\[/ { in_entry = ($0 == "[Desktop Entry]"); next }
        in_entry && $1 == "StartupWMClass" { print substr($0, index($0, "=") + 1); exit }
      ' "$desktop_file")"
      app_id="''${app_id:-$desktop_id}"

      windows="$(niri msg --json windows)"

      matches="$(jq --arg app "$app_id" --arg title "$title_re" '
        [.[]
         | select((.app_id // "") | ascii_downcase == ($app | ascii_downcase))
         | select(($title == "") or ((.title // "") | test($title; "i")))]
        | sort_by(.id)
      ' <<<"$windows")"

      count="$(jq 'length' <<<"$matches")"

      if (( count == 0 )); then
        if [[ -n "$tray_comm" ]] && activate_tray "$tray_comm"; then
          exit 0
        fi
        if (( $# )); then
          exec niri msg action spawn -- "$@"
        fi
        exec niri msg action spawn -- ${pkgs.glib.bin}/bin/gio launch "$desktop_file"
      fi

      # Cycle order is by window id (stable, monotonic at creation time).
      # Predictable across presses; not always visually adjacent, but that
      # only matters for >2 matches of the same app, which is the rare case.
      target="$(jq -r '
        (map(select(.is_focused)) | first | .id // null) as $focused
        | (map(.id)) as $ids
        | if $focused == null then $ids[0]
          else
            ($ids | index($focused)) as $i
            | $ids[(($i + 1) % ($ids | length))]
          end
      ' <<<"$matches")"

      exec niri msg action focus-window --id "$target"
    '';
  };

  niri-snap = pkgs.writeShellApplication {
    name = "niri-snap";
    runtimeInputs = with pkgs; [jq wl-clipboard];
    text = ''
      set -euo pipefail

      usage() {
        cat <<'EOF'
      Usage: niri-snap [--window [<id>]]

        (no args)         Capture the focused output (screen.png).
        --window          Capture the focused window (window.png).
        --window <id>     Capture a specific window by niri window id.
        -h, --help        Show this help.

      Outputs land in /tmp/niri-snap/<timestamp>/ alongside structural JSON
      (windows, workspaces, focused-window, focused-output). The symlink
      /tmp/niri-snap/latest is updated to point at the newest dir, and a
      one-line JSON manifest is printed to stdout for programmatic use.

      Note: niri's screenshot actions copy the image to the wl-clipboard,
      so your clipboard will hold the captured PNG after each run.
      EOF
      }

      mode="screen"
      window_id=""

      while (( $# )); do
        case "$1" in
          -h|--help) usage; exit 0 ;;
          --window)
            mode="window"
            shift
            if (( $# )) && [[ "$1" != -* ]]; then
              window_id="$1"
              shift
            fi
            ;;
          *) printf 'niri-snap: unknown flag: %s\n' "$1" >&2; usage >&2; exit 2 ;;
        esac
      done

      ts="$(date -u +%Y%m%dT%H%M%SZ)"
      root="/tmp/niri-snap"
      dir="$root/$ts"
      mkdir -p "$dir"

      # Structural metadata, always collected regardless of mode.
      niri msg --json windows         > "$dir/windows.json"
      niri msg --json workspaces      > "$dir/workspaces.json"
      niri msg --json focused-window  > "$dir/focused-window.json"
      niri msg --json focused-output  > "$dir/focused-output.json"

      # niri's screenshot IPC returns immediately and the compositor writes
      # the file (or populates the clipboard) on its next frame, so we have
      # to wait for the artifact before printing the manifest — otherwise an
      # agent that reads the path right after `niri-snap` exits will race.
      wait_for_file() {
        local path="$1"
        for _ in $(seq 1 50); do
          [[ -s "$path" ]] && return 0
          sleep 0.05
        done
        printf 'niri-snap: timed out waiting for %s\n' "$path" >&2
        return 1
      }

      case "$mode" in
        screen)
          niri msg action screenshot-screen --path "$dir/screen.png" >/dev/null
          wait_for_file "$dir/screen.png"
          image="$dir/screen.png"
          ;;
        window)
          args=(--write-to-disk false)
          if [[ -n "$window_id" ]]; then
            args+=(--id "$window_id")
          fi
          # Clear the clipboard before issuing the screenshot. Otherwise a
          # previous niri-snap (or any earlier screenshot) leaves image/png
          # in the clipboard, and the wait loop below short-circuits on that
          # stale offer — handing back the *previous* capture's pixels at the
          # wrong dimensions. niri's screenshot-window action overwrites the
          # clipboard regardless, so clearing first costs nothing extra.
          wl-copy --clear
          niri msg action screenshot-window "''${args[@]}" >/dev/null
          for _ in $(seq 1 50); do
            if wl-paste --list-types 2>/dev/null | grep -qx 'image/png'; then
              break
            fi
            sleep 0.05
          done
          wl-paste -t image/png > "$dir/window.png"
          wait_for_file "$dir/window.png"
          image="$dir/window.png"
          ;;
      esac

      ln -sfn "$dir" "$root/latest"

      jq -n \
        --arg ts "$ts" \
        --arg dir "$dir" \
        --arg mode "$mode" \
        --arg image "$image" \
        '{
          ts: $ts,
          dir: $dir,
          mode: $mode,
          latest: "/tmp/niri-snap/latest",
          artifacts: {
            screenshot:     $image,
            windows:        ($dir + "/windows.json"),
            workspaces:     ($dir + "/workspaces.json"),
            focused_window: ($dir + "/focused-window.json"),
            focused_output: ($dir + "/focused-output.json")
          }
        }'
    '';
  };
in {
  # niri-snap is niri-only, so it ships from this module. The package is
  # built above via writeShellApplication; here we just expose it on PATH.
  home.packages = [niri-snap focus-or-spawn];

  # niri-flake's HM module is auto-loaded by its NixOS module when
  # home-manager is detected — no explicit import needed (and an
  # explicit import here would duplicate `programs.niri.finalConfig`).
  # The DMS niri HM module is imported once at the desktop layer.

  # No `workspaces` declaration. Niri auto-creates an empty workspace
  # per monitor at startup and a trailing empty workspace as you fill
  # them. The whole "named role workspaces" model (term/web/zoom/...)
  # was a holdover from laptop muscle memory: when only one window
  # fits at a time, workspace == app. On a 5120-wide multi-monitor
  # setup, that flips — every "role" is a column on the default
  # workspace, navigable by Alt+H/L. Workspaces are reserved for
  # genuine mode shifts, which we now handle via fullscreen-window
  # (Alt+F) instead of dedicated workspaces.

  # Niri's `recent-windows` (alt-tab) overlay opens via the upper-left
  # hot-corner by default; also, that hot-corner triggers the overview
  # grid when the mouse approaches it. Disable both — we have no
  # `toggle-overview` keybind either, so the grid is fully unreachable.
  programs.niri.settings.gestures.hot-corners.enable = false;

  # Key repeat — niri's stock 600ms delay / 25Hz rate is sluggish for
  # backspace/arrow-key-heavy use. Tuning toward what macOS exposes via
  # `defaults write -g InitialKeyRepeat 12 KeyRepeat 1` (the common
  # Mac power-user fast-fast preset).
  programs.niri.settings.input.keyboard.repeat-delay = 200;
  programs.niri.settings.input.keyboard.repeat-rate = 50;

  # focus-follows-mouse lives in extras.kdl as a fork-only block (the
  # `edge-deadzone` property comes from josh/ffm-edge-deadzone and isn't
  # in niri-flake's typed schema yet — same pattern as
  # `cross-monitor-column-insert` and `clip-fullscreen-backdrop-to-window`).

  # Warp the mouse to the focused window on keyboard focus changes. Without
  # this, cross-monitor keyboard switches land the cursor at the new
  # monitor's center (per `move_cursor_to_output` in niri's focus_window),
  # which on monitors with vertical taskbars sits over a non-focused tile —
  # the next mouse motion would then bounce focus to that tile via FFM.
  # Empty block uses default mode: only warp when cursor isn't already
  # inside the focused window (intra-output: per-axis nudge; cross-output:
  # always center on the new window).
  programs.niri.settings.input.warp-mouse-to-focus = {
    enable = true;
  };

  # X11 fallback via xwayland-satellite (package added system-side in
  # modules/desktop/niri.nix). Niri itself is pure Wayland; satellite
  # provides an on-demand Xwayland server claiming DISPLAY=:0 so X11-only
  # apps (Zoom, older JetBrains splash screens, some Steam titles) can
  # connect when launched from a niri-spawned scope.
  #
  # programs.niri.settings.environment lands the var in niri's own env
  # *and* gets propagated to the systemd user manager (niri runs
  # `systemctl --user import-environment` on startup), so app.slice
  # scopes — which is how niri/DMS launch every app — inherit DISPLAY.
  #
  # NIXOS_OZONE_WL=1 flips Electron apps (Slack, Signal, Spotify, 1Password
  # GUI, VS Code) onto native Wayland Ozone — without this they default to
  # XWayland and ignore xdg-decoration, so prefer-no-csd doesn't reach them.
  # QT_QPA_PLATFORM tries native Wayland for Qt apps (Zoom) with X11 as the
  # fallback if the app refuses Wayland.
  programs.niri.settings.environment = {
    DISPLAY = ":0";
    NIXOS_OZONE_WL = "1";
    QT_QPA_PLATFORM = "wayland;xcb";
  };

  # NVIDIA + niri + PipeWire screencast: SHM-fallback ships in our niri
  # fork via josh/zoom-screencast-fix, which carries niri PR #1791
  # (wrvsrx). That PR teaches niri's pw_utils to emit two SPA EnumFormat
  # pods per fourcc — one with the modifier prop (DMA-BUF), one without
  # (SHM) — matching the canonical pattern from Mutter MR !1939, KWin
  # MR !1210, and the PipeWire dma-buf negotiation spec. Consumers like
  # Zoom / Slack / Chromium that don't speak DMA-BUF can now fixate on
  # the SHM offer; niri allocates a memfd, renders into it via the same
  # path used by wlr-screencopy, and queues it back. No debug flags
  # needed at the niri side. See INTEGRATION.md in the niri fork repo.

  # Wrap every bind with `allow-inhibiting = false` so the wayland
  # keyboard-shortcuts-inhibit protocol can't steal our WM keys.
  # Default niri honors inhibit (intended for remote-desktop clients
  # and software KVMs), but Steam/SDL/Proton games request it too —
  # which silently disables Alt+Shift+H/L (move column to monitor),
  # Alt+F (exit fullscreen), Alt+Q (close), etc. while the game is
  # focused. We're not running an RDP client; niri's binds always win.
  # All WM/launcher/DMS/lock/screenshot binds live on `${mod}` (Super on
  # gnomon, Alt elsewhere — see the `mod` binding at the top of the file),
  # so niri holds NO binds on the Alt or Ctrl keysyms on gnomon. That is
  # what lets bare-Proton games — which cannot use the Wayland
  # keyboard-shortcuts-inhibit protocol — get clean Ctrl+Alt: the game's
  # modifiers simply aren't bound by the compositor. The old
  # inhibitable-binds / Super+Escape toggle machinery was deleted with the
  # move off Alt — games never press Super here, so there is nothing to
  # yield. DMS feature binds that were already on Super stay on Super.
  programs.niri.settings.binds = {
    # ── Window lifecycle ──────────────────────────────────────────
    "${mod}+Q" = {
      hotkey-overlay.title = "Close Window";
      action.close-window = [];
    };

    # ── Focus motion ──────────────────────────────────────────────
    # H/L walk columns and hop to the next monitor when the current
    # monitor is exhausted. J/K walk stacked windows in the focused
    # column and fall through to the previous/next workspace when the
    # stack is exhausted. Niri keeps exactly one empty trailing
    # workspace per monitor and auto-creates/collapses as needed.
    "${mod}+H".action.focus-column-or-monitor-left = [];
    "${mod}+L".action.focus-column-or-monitor-right = [];
    "${mod}+J".action.focus-window-or-workspace-down = [];
    "${mod}+K".action.focus-window-or-workspace-up = [];

    # ── Reorder (Shift = reorder, mirrors focus motion) ───────────
    # Shift+H/L: shove the focused column left/right. When already at
    # the edge, falls through to the next monitor — same edge-crossing
    # shape as the Alt+H/L focus binds.
    # Shift+J/K: reorder the focused window within its stacked column,
    # falling through to the previous/next workspace when the stack is
    # exhausted — mirrors the focus binds.
    "${mod}+Shift+H".action.move-column-left-or-to-monitor-left = [];
    "${mod}+Shift+L".action.move-column-right-or-to-monitor-right = [];
    "${mod}+Shift+J".action.move-window-down-or-to-workspace-down = [];
    "${mod}+Shift+K".action.move-window-up-or-to-workspace-up = [];

    # ── Resize ────────────────────────────────────────────────────
    # R cycles the column through preset widths (1/3, 1/2, 2/3).
    # Shift+R cycles the focused window through preset heights —
    # useful for stacked columns where you want one window to take
    # more vertical space than its siblings.
    "${mod}+R" = {
      hotkey-overlay.title = "Cycle Column Width";
      action.switch-preset-column-width = [];
    };
    "${mod}+Shift+R" = {
      hotkey-overlay.title = "Cycle Window Height";
      action.switch-preset-window-height = [];
    };

    # ── Focus modes (replaces modal workspaces) ───────────────────
    # F: fullscreen the focused window (covers the whole monitor;
    # other columns hidden). This is what was previously a Zoom
    # workspace — Alt+F on the Zoom window IS call mode. Alt+F again
    # exits fullscreen.
    # Shift+F: maximize column to fill the monitor (other columns
    # scrolled off but still on the workspace, no fullscreen).
    "${mod}+F" = {
      hotkey-overlay.title = "Fullscreen Window";
      action.fullscreen-window = [];
    };
    "${mod}+Shift+F" = {
      hotkey-overlay.title = "Maximize Column";
      action.maximize-column = [];
    };

    # ── Stack manipulation ────────────────────────────────────────
    # Shift+I: pull the right neighbor INTO this column, stacking it.
    # Shift+O: expel the focused window OUT of this column, into a new
    #    column to the right.
    # Shift+T: toggle the focused column between split (all stacked windows
    #    visible at fractional height) and tabbed (only one visible,
    #    J/K to swap) display.
    # The bare Alt+I/O/T slots are now launcher binds (see below) — these
    # WM ops moved to Alt+Shift to free those letters for app focus-or-spawn.
    "${mod}+Shift+I" = {
      hotkey-overlay.title = "Consume Window into Column";
      action.consume-window-into-column = [];
    };
    "${mod}+Shift+O" = {
      hotkey-overlay.title = "Expel Window from Column";
      action.expel-window-from-column = [];
    };
    "${mod}+Shift+T" = {
      hotkey-overlay.title = "Toggle Tabbed Column";
      action.toggle-column-tabbed-display = [];
    };

    # ── App launchers (focus-or-spawn) ────────────────────────────
    # Each bind names the app by desktop-file id; focus-or-spawn reads
    # the window class and launch command from that .desktop file, so
    # nothing here restates an app_id that can drift (see the
    # focus-or-spawn comment at the top of this file).
    "${mod}+M" = {
      hotkey-overlay.title = "Focus or Launch Spotify";
      action.spawn = ["focus-or-spawn" "--desktop" "spotify"];
    };
    # ChatGPT keeps running as a tray icon after its window closes and
    # ignores a relaunch, so reopen it through the tray instead.
    "${mod}+G" = {
      hotkey-overlay.title = "Focus or Launch ChatGPT";
      action.spawn = ["focus-or-spawn" "--desktop" "chatgpt" "--tray-comm" "ChatGPT"];
    };
    # B = Bard, Gemini's old name (G is ChatGPT).
    "${mod}+B" = {
      hotkey-overlay.title = "Focus or Launch Gemini";
      action.spawn = ["focus-or-spawn" "--desktop" "gemini-web"];
    };
    "${mod}+O" = {
      hotkey-overlay.title = "Focus or Launch Claude";
      action.spawn = ["focus-or-spawn" "--desktop" "com.anthropic.Claude"];
    };
    "${mod}+W" = {
      hotkey-overlay.title = "Focus or Launch Firefox";
      action.spawn = ["focus-or-spawn" "--desktop" "firefox"];
    };
    "${mod}+T" = {
      hotkey-overlay.title = "Focus or Launch Kitty";
      action.spawn = ["focus-or-spawn" "--desktop" "kitty"];
    };
    "${mod}+S" = {
      hotkey-overlay.title = "Focus or Launch Slack";
      action.spawn = ["focus-or-spawn" "--desktop" "slack"];
    };
    "${mod}+C" = {
      hotkey-overlay.title = "Focus or Launch Signal";
      action.spawn = ["focus-or-spawn" "--desktop" "signal"];
    };
    "${mod}+D" = {
      hotkey-overlay.title = "Focus or Launch Vesktop";
      action.spawn = ["focus-or-spawn" "--desktop" "vesktop"];
    };
    # ── Mirror (~/Personal/mirror) ────────────────────────────────
    # Show or hide one of the mirror's surfaces in the running
    # mirror-shell (`just shell` deploys it to ~/.local/share/mirror-shell).
    # A toggle holds until the mirror's own state for that surface changes;
    # Mod+A hides every surface at once, and keeps them hidden until pressed
    # again.
    "${mod}+A" = {
      hotkey-overlay.title = "Mirror: Show or Hide Everything";
      action.spawn = ["sh" "-c" "cd ~/.local/share/mirror-shell && exec python3 -m mirror.shell toggle all"];
    };
    "${mod}+Alt+S" = {
      hotkey-overlay.title = "Mirror: Toggle Stream";
      action.spawn = ["sh" "-c" "cd ~/.local/share/mirror-shell && exec python3 -m mirror.shell toggle stream"];
    };
    "${mod}+Alt+H" = {
      hotkey-overlay.title = "Mirror: Toggle Shelf";
      action.spawn = ["sh" "-c" "cd ~/.local/share/mirror-shell && exec python3 -m mirror.shell toggle shelf"];
    };
    "${mod}+Alt+G" = {
      hotkey-overlay.title = "Mirror: Toggle Glass";
      action.spawn = ["sh" "-c" "cd ~/.local/share/mirror-shell && exec python3 -m mirror.shell toggle glass"];
    };
    "${mod}+Alt+D" = {
      hotkey-overlay.title = "Mirror: Toggle Doorbell";
      action.spawn = ["sh" "-c" "cd ~/.local/share/mirror-shell && exec python3 -m mirror.shell toggle doorbell"];
    };
    "${mod}+Alt+C" = {
      hotkey-overlay.title = "Mirror: Toggle Code";
      action.spawn = ["sh" "-c" "cd ~/.local/share/mirror-shell && exec python3 -m mirror.shell toggle code"];
    };
    "${mod}+Alt+B" = {
      hotkey-overlay.title = "Mirror: Toggle Design Board";
      action.spawn = ["sh" "-c" "cd ~/.local/share/mirror-shell && exec python3 -m mirror.shell toggle design"];
    };
    "${mod}+Alt+M" = {
      hotkey-overlay.title = "Mirror: Toggle Director";
      action.spawn = ["sh" "-c" "cd ~/.local/share/mirror-shell && exec python3 -m mirror.shell toggle director"];
    };
    "${mod}+I" = {
      hotkey-overlay.title = "Focus or Launch Morgen";
      action.spawn = ["focus-or-spawn" "--desktop" "morgen"];
    };
    "${mod}+N" = {
      hotkey-overlay.title = "Focus or Launch Obsidian";
      action.spawn = ["focus-or-spawn" "--desktop" "md.obsidian.Obsidian"];
    };
    # E = filEs/Explorer (Alt+F is Fullscreen). cosmic-files takes no
    # path arg — its Exec is `cosmic-files %U`, so bare launch opens the
    # last/home dir.
    "${mod}+E" = {
      hotkey-overlay.title = "Focus or Launch Files";
      action.spawn = ["focus-or-spawn" "--desktop" "com.system76.CosmicFiles"];
    };
    # Alt+1 → 1Password. The leading "1" of the app name is the mnemonic;
    # nothing else here binds a digit, and niri's default workspace
    # switching lives on Mod+1..9, so this doesn't shadow anything.
    "${mod}+1" = {
      hotkey-overlay.title = "Focus or Launch 1Password";
      action.spawn = ["focus-or-spawn" "--desktop" "com.onepassword.OnePassword"];
    };
    # Zoom is special-cased because its app_id "Zoom" covers many
    # top-levels (hub "Zoom Workplace …", chat, settings, annotate
    # toolbar, screen-share controls). Tier the lookup:
    #   1. In-call video window (title exactly "Meeting") — preferred
    #      target during a call.
    #   2. Hub ("Zoom Workplace …") — has the Join/Start/Schedule UI,
    #      so focusing it is what we want when no meeting is live.
    #   3. Nothing open → launch the desktop entry. This MUST be
    #      us.zoom.Zoom.desktop from XDG_DATA_HOME (home-manager/hosts/
    #      gnomon.nix xdg.dataFile), which focus-or-spawn's XDG lookup
    #      prefers over the flatpak export, so the
    #      zoom-bypass-zoomlauncher wrapper and any OBS/exec shimming in
    #      that .desktop apply. Direct `flatpak run` would bypass the
    #      wrapper and SIGILL on NVIDIA.
    "${mod}+Z" = {
      hotkey-overlay.title = "Focus or Launch Zoom";
      action.spawn = [
        "focus-or-spawn"
        "--desktop"
        "us.zoom.Zoom"
        "--title-regex"
        "^Meeting$"
        "--"
        "focus-or-spawn"
        "--desktop"
        "us.zoom.Zoom"
        "--title-regex"
        "^Zoom Workplace"
      ];
    };

    # ── DMS shell features ────────────────────────────────────────
    # These live on Super directly. On gnomon Super is the Option key
    # (the keyd remap), so spotlight is Option+Space and settings is
    # Option+Comma; the WM/launcher binds above also ride Super there.
    "Super+Space" = {
      hotkey-overlay.title = "Toggle Application Launcher";
      action.spawn = ["dms" "ipc" "call" "spotlight" "toggle"];
    };
    "Super+Comma" = {
      hotkey-overlay.title = "Toggle Settings";
      action.spawn = ["dms" "ipc" "call" "settings" "toggle"];
    };
    # Cmd+Tab / Cmd+Shift+Tab open the window switcher: keyd rewrites the
    # Cmd key's Ctrl+Tab to Super+Tab ([control] tab = M-tab), which the
    # pinned recent-windows binds (extras.kdl, Mod+ only) pick up. Cmd+grave
    # and Cmd+Shift+grave stay on the Option key (Mod+grave, current-app
    # cycle). No bind needed here — recent-windows owns Mod+Tab/Mod+grave.

    # DMS toggles that have no Mac convention — they live alongside the
    # WM binds on ${mod}.
    "${mod}+P" = {
      hotkey-overlay.title = "Toggle Notepad";
      action.spawn = ["dms" "ipc" "call" "notepad" "toggle"];
    };
    "${mod}+X" = {
      hotkey-overlay.title = "Toggle Power Menu";
      action.spawn = ["dms" "ipc" "call" "powermenu" "toggle"];
    };
    "${mod}+V" = {
      hotkey-overlay.title = "Toggle Clipboard Manager";
      action.spawn = ["dms" "ipc" "call" "clipboard" "toggle"];
    };
    # Lock and night mode on ${mod}+Shift (Q/N). They must not touch the
    # Alt or Ctrl keysyms (those belong to games on gnomon), and the bare
    # ${mod}+Q/${mod}+N slots are taken (close-window / Obsidian
    # launcher), so they sit on the Shift variants.
    "${mod}+Shift+Q" = {
      hotkey-overlay.title = "Lock Screen";
      action.spawn = ["dms" "ipc" "call" "lock" "lock"];
    };
    "${mod}+Shift+N" = {
      allow-when-locked = true;
      hotkey-overlay.title = "Toggle Night Mode";
      action.spawn = ["dms" "ipc" "call" "night" "toggle"];
    };

    "${mod}+Shift+Slash" = {
      hotkey-overlay.title = "Show Hotkeys";
      action.show-hotkey-overlay = [];
    };

    # ── Screenshots ───────────────────────────────────────────────
    # Two parallel bindsets, both writing to ~/Pictures/Screenshots and
    # copying to the clipboard:
    #
    #   Print key (PrtSc): Print = interactive picker, ${mod}+Print =
    #     focused window, Shift+Print = region → satty annotate. (The Q6
    #     HE's PrtSc currently emits something other than KEY_SYSRQ, so
    #     these are dormant fallbacks.) Whole-monitor lives on the
    #     Mac-style set below; the old Ctrl+Print variant was dropped to
    #     keep niri off the Ctrl keysym.
    #
    #   Super+Shift+3/4/5 (Mac-style, the Cmd/Super key — Option on
    #     gnomon): 3 = whole monitor, 4 = interactive picker, 5 = satty.
    #
    # Annotation pipeline lives in `sattyPipeline` (top of file).
    "Print" = {
      hotkey-overlay.title = "Screenshot";
      action.screenshot = [];
    };
    "${mod}+Print" = {
      hotkey-overlay.title = "Screenshot Window";
      action.screenshot-window = [];
    };
    "Shift+Print" = {
      hotkey-overlay.title = "Region Screenshot → Annotate";
      action.spawn = sattyPipeline;
    };

    "Super+Shift+3" = {
      hotkey-overlay.title = "Screenshot Monitor";
      action.screenshot-screen = [];
    };
    "Super+Shift+4" = {
      hotkey-overlay.title = "Screenshot";
      action.screenshot = [];
    };
    "Super+Shift+5" = {
      hotkey-overlay.title = "Region Screenshot → Annotate";
      action.spawn = sattyPipeline;
    };

    # Audio + brightness keys: pass through to DMS for the OSD.
    # allow-when-locked so they keep working on the lock screen.
    "XF86AudioRaiseVolume" = {
      allow-when-locked = true;
      action.spawn = ["dms" "ipc" "call" "audio" "increment" "3"];
    };
    "XF86AudioLowerVolume" = {
      allow-when-locked = true;
      action.spawn = ["dms" "ipc" "call" "audio" "decrement" "3"];
    };
    "XF86AudioMute" = {
      allow-when-locked = true;
      action.spawn = ["dms" "ipc" "call" "audio" "mute"];
    };
    "XF86AudioMicMute" = {
      allow-when-locked = true;
      action.spawn = ["dms" "ipc" "call" "audio" "micmute"];
    };

    # Media transport: route through DMS's mpris IPC so the on-screen
    # OSD shows track/state, exactly like the audio binds above. DMS
    # talks MPRIS to whatever player is active (mpv, Spotify, browser).
    # XF86AudioPlay and XF86AudioPause both toggle: some keyboards emit
    # one, some the other, some alternate — playPause is correct for all.
    "XF86AudioPlay" = {
      allow-when-locked = true;
      action.spawn = ["dms" "ipc" "call" "mpris" "playPause"];
    };
    "XF86AudioPause" = {
      allow-when-locked = true;
      action.spawn = ["dms" "ipc" "call" "mpris" "playPause"];
    };
    "XF86AudioNext" = {
      allow-when-locked = true;
      action.spawn = ["dms" "ipc" "call" "mpris" "next"];
    };
    "XF86AudioPrev" = {
      allow-when-locked = true;
      action.spawn = ["dms" "ipc" "call" "mpris" "previous"];
    };
    "XF86AudioStop" = {
      allow-when-locked = true;
      action.spawn = ["dms" "ipc" "call" "mpris" "stop"];
    };
    "XF86MonBrightnessUp" = {
      allow-when-locked = true;
      action.spawn = ["dms" "ipc" "call" "brightness" "increment" "5" ""];
    };
    "XF86MonBrightnessDown" = {
      allow-when-locked = true;
      action.spawn = ["dms" "ipc" "call" "brightness" "decrement" "5" ""];
    };
  };

  # Niri config that DMS used to write into ~/.config/niri/dms/*.kdl,
  # ported into nix-typed niri-flake settings.
  programs.niri.settings = {
    # Tell xdg-decoration-aware clients we prefer SSD. niri itself draws
    # only a border + focus-ring (no titlebar), so apps that honor this
    # — Electron when on Ozone, GTK, Qt — drop their custom titlebars
    # and the visual stack flattens to just niri's outer ring.
    prefer-no-csd = true;

    # Workspace-switch animation: keep niri's default vertical-slide
    # spring. The spatial cue ("this thing is moving") matters more
    # now that workspaces are rare events — when one DOES happen, the
    # animation should read as travel rather than a flash.

    # From dms/layout.kdl
    layout = {
      gaps = 4;
      background-color = "transparent";

      # Two columns visible per monitor at 50% width. Niri's
      # scrollable-tiling model is built around proportional widths
      # exactly so multiple windows can be visible at once. Alt+R
      # cycles the focused column through 1/3, 1/2, 2/3 if you want
      # to redistribute briefly. Alt+Shift+F maximizes the column;
      # Alt+F fullscreens the window.
      default-column-width.proportion = 0.5;

      # Preset widths cycled by Alt+R. Standard niri progression:
      # one-third, half, two-thirds. Tap repeatedly to walk through.
      preset-column-widths = [
        {proportion = 1.0 / 3.0;}
        {proportion = 1.0 / 2.0;}
        {proportion = 2.0 / 3.0;}
      ];

      # Preset window heights cycled by Alt+Shift+R inside a stacked
      # column. Same shape as widths.
      preset-window-heights = [
        {proportion = 1.0 / 3.0;}
        {proportion = 1.0 / 2.0;}
        {proportion = 2.0 / 3.0;}
      ];

      border = {
        width = 2;
        active.color = "#d0bcff";
        inactive.color = "#948f99";
        urgent.color = "#f2b8b5";
      };

      focus-ring = {
        width = 2;
        active.color = "#d0bcff";
        inactive.color = "#948f99";
        urgent.color = "#f2b8b5";
      };

      # From dms/colors.kdl
      shadow.color = "#00000070";

      # Tab indicator for tabbed columns. Default niri style is a 4px
      # sliver on the column edge that's basically invisible. Bump
      # width and put it across the top so a tabbed column looks like
      # browser tabs — N segments visible, active one highlighted.
      # place-within-column: the indicator renders inside the column's
      # area (eating 12px from the top of the visible window) instead
      # of in the outer workspace gap, which is only 4px wide and
      # would clip the 12px indicator.
      # length.total-proportion = 1.0: tabs span the full column edge.
      tab-indicator = {
        width = 6;
        position = "top";
        place-within-column = true;
        gaps-between-tabs = 2;
        length.total-proportion = 1.0;
        active.color = "#d0bcff";
        inactive.color = "#948f99";
        urgent.color = "#f2b8b5";
      };

      insert-hint.display.color = "#d0bcff80";
    };

    # Universal window-rule (no match clause = applies to every window):
    # 12px corner radius, clipped to geometry, no border-with-background
    # for CSD windows. Per-app routing rules belong in the host module.
    window-rules = [
      {
        geometry-corner-radius = {
          top-left = 12.0;
          top-right = 12.0;
          bottom-left = 12.0;
          bottom-right = 12.0;
        };
        clip-to-geometry = true;
        draw-border-with-background = false;
      }
      # Steam/Proton games: app-id is "steam_app_<numeric>". They often
      # open as floating Xwayland surfaces, which makes niri's
      # fullscreen-window action a no-op (it only fullscreens tiled
      # windows properly) and leaves the universal corner-radius +
      # focus-ring visible. Force them tiled and fullscreen on open;
      # Alt+F still toggles back to windowed if needed.
      {
        matches = [{app-id = "^steam_app_";}];
        open-floating = false;
        open-fullscreen = true;
      }
      # FINAL FANTASY RESONANCE (3259780) is launched over ssh by
      # ffr-unstraightened's `ffrd shot` to screenshot dialogue while
      # the desk is in use. Open it as an unfocused full-width column
      # beside the focused one, off-screen, so a run never takes the
      # screen or the cursor (block-focus-cursor-warp is in extras.kdl).
      # Alt+F still fullscreens it when playing here.
      {
        matches = [{app-id = "^steam_app_3259780$";}];
        open-fullscreen = false;
        open-focused = false;
        default-column-width.proportion = 1.0;
      }
      # Zoom annotation toolbar: a 112×112 floating xdg_toplevel Zoom
      # spawns alongside the Meeting window when annotation is available
      # (so participant pens can draw on a screen share, even when WE
      # aren't sharing). By default Zoom opens it at center-screen,
      # right where the cursor naturally crosses the Meeting tile —
      # focus-follows-mouse lands on it and Zoom's set_cursor sprite
      # gets sticky, producing the "cursor captured by an invisible
      # button" symptom until a hard focus change (alt-tab) refreshes
      # the cursor.
      #
      # The toolbar's value is real (you want to see participant pen
      # marks), so we keep it open + functional. We just banish it to
      # the bottom-right corner of the workspace where the cursor
      # doesn't camp in normal use. Caveat: default-floating-position
      # only applies at open time. If Zoom programmatically moves the
      # toolbar later (not observed empirically, but possible), niri
      # honors that move and the rule won't re-apply.
      {
        matches = [
          {
            app-id = "^Zoom$";
            title = "^annotate_toolbar$";
          }
        ];
        open-floating = true;
        default-floating-position = {
          x = 20;
          y = 20;
          relative-to = "bottom-right";
        };
        # `block-pointer-constraints true` for this rule is declared
        # separately in `extras.kdl` (raw KDL) because niri-flake's
        # typed schema doesn't know about this property yet — it's
        # added by our josh/block-pointer-constraints patch. niri
        # merges rules across the typed + raw config files, so the
        # raw rule layers cleanly on top of this one.
      }
      # Zoom share-controls toolbar: appears when you're sharing your
      # screen (mute, stop-share, annotate buttons). Pin to top-center
      # so it lives in the same spot every meeting. `relative-to="top"`
      # auto-centers horizontally; x=0 y=0 = flush against the top
      # edge, perfectly centered. niri doesn't persist positions across
      # window-lifetime, so without this rule Zoom respawns it at its
      # own hard-coded default each meeting.
      {
        matches = [
          {
            app-id = "^Zoom$";
            title = "^as_toolbar$";
          }
        ];
        open-floating = true;
        default-floating-position = {
          x = 0;
          y = 0;
          relative-to = "top";
        };
      }
      # Zoom gallery / picture-in-picture tile: spawned during a
      # meeting to show the participant gallery as a small floating
      # window (separate from the main Meeting tile). Pin to the
      # upper-right with a 30px gutter from both edges.
      {
        matches = [
          {
            app-id = "^Zoom$";
            title = "^zoom_linux_float_video_window$";
          }
        ];
        open-floating = true;
        default-floating-position = {
          x = 30;
          y = 30;
          relative-to = "top-right";
        };
      }
    ];

    # From dms/wpblur.kdl — DMS's wallpaper-blur layer surface should
    # render in the niri overview backdrop, not as a regular layer.
    layer-rules = [
      {
        matches = [{namespace = "dms:blurwallpaper";}];
        place-within-backdrop = true;
      }
      # Hide DMS notification popups from screencast captures (Zoom
      # window/screen share, OBS, xdg-desktop-portal-gnome). Notifications
      # still appear locally and still beep; they're just blacked out in
      # the captured stream. Mirrors the existing `block-out-from`
      # window rule, applied to layer-shell namespaces.
      {
        matches = [
          {namespace = "^dms:notification-popup$";}
          {namespace = "^dms:dnd-duration-menu$";}
        ];
        block-out-from = "screencast";
      }
    ];
  };

  # niri-flake doesn't (yet) type a few niri config blocks like
  # `recent-windows` (alt-tab styling). To stay fully declarative we
  # redirect niri-flake's typed config to `niri/hm.kdl` and write our
  # own `niri/config.kdl` that pulls in hm.kdl plus a sibling fragment
  # holding the un-typed bits. Both files end up as HM-managed read-
  # only symlinks into the nix store — same lifecycle as the rest.
  xdg.configFile = {
    niri-config.target = lib.mkForce "niri/hm.kdl";

    "niri/config.kdl".text = ''
      include "hm.kdl"
      include "extras.kdl"
    '';

    # Niri config blocks not yet exposed by niri-flake's typed schema.
    # Niri merges duplicate top-level blocks across `include`d files
    # (each include parses as its own ConfigPart, values accumulate into
    # the shared Config), so a separate `layout {...}` here augments the
    # one niri-flake renders into hm.kdl rather than colliding with it.
    "niri/extras.kdl".text = ''
      // focus-follows-mouse from josh/ffm-edge-deadzone. `edge-deadzone`
      // requires the cursor to be at least N logical pixels from any edge
      // of the candidate window before FFM activates — gates focus on
      // cursor position rather than view-shift, which is what we actually
      // want for the "no accidental focus on edge-brush" semantic that
      // max-scroll-amount was the wrong tool for. The whole block lives
      // here (not in typed settings) because niri-flake's schema doesn't
      // know `edge-deadzone` yet.
      input {
          focus-follows-mouse edge-deadzone=100
      }

      // recent-windows: alt-tab overlay styling. From dms/alttab.kdl
      // (corner-radius) plus the recent-windows section of dms/colors.kdl.
      recent-windows {
          highlight {
              corner-radius 12
              active-color "#4f378b"
              urgent-color "#f2b8b5"
          }
          // Pin the switcher to the Super keysym only. niri's defaults ALSO
          // bind Alt+Tab/Alt+grave — but the corner key emits Alt and is
          // reserved for games, so Alt+Tab must never pop the switcher.
          // Declaring binds{} replaces ALL defaults, so we re-list only the
          // Mod (= Super) variants. The Cmd key reaches niri as Super+Tab via
          // the keyd [control] tab = M-tab rule, so Cmd+Tab drives this; the
          // Option key (Super) works natively too. grave = current-app cycle.
          binds {
              Mod+Tab         { next-window; }
              Mod+Shift+Tab   { previous-window; }
              Mod+grave       { next-window     filter="app-id"; }
              Mod+Shift+grave { previous-window filter="app-id"; }
          }
      }

      // Background blur (since niri 26.04). Tuning rule from upstream:
      // bump `offset` first (no GPU cost) until artifacts appear, only
      // then bump `passes` (each pass is a real shader pass).
      blur {
          passes 3
          offset 3
          noise 0.02
          saturation 1.5
      }

      // xray=true blurs only the wallpaper (cheap, default). xray=false
      // blurs whatever is actually beneath the surface — NSVisualEffectView
      // semantics where windows behind show through. Per-frame cost is one
      // BlitFramebuffer + a 6-draw dual-Kawase pyramid: sub-millisecond on
      // modern GPUs. Known niri quirk: non-xray blur disappears briefly
      // during window open/close animations and tile drags (offscreen-FB
      // refactor pending upstream); xray avoids this.

      // kitty terminal — only meaningful with kitty's background_opacity < 1.0.
      // clip-fullscreen-backdrop-to-window opts out of niri's spec-compliant
      // black backdrop behind a non-opaque fullscreen surface so a translucent
      // fullscreen kitty composes against the wallpaper instead of black.
      // This is a downstream-only config option (see josh/fullscreen-backdrop-clip).
      window-rule {
          match app-id="kitty"
          clip-fullscreen-backdrop-to-window true
          background-effect {
              blur true
              xray false
          }
      }

      // Zoom annotate_toolbar cursor-capture suppression — companion to the
      // corner-placement window-rule in the typed config above. Zoom spawns
      // a 112x112 floating xdg_toplevel "annotate_toolbar" alongside the
      // Meeting window and captures the cursor through two independent
      // mechanisms:
      //   1. zwp_pointer_constraints_v1 (Locked variant) on cursor entry,
      //      pinning the cursor until focus moves away. block-pointer-
      //      constraints true short-circuits the activation inside niri
      //      (the protocol still binds and the request still arrives —
      //      niri just never calls .activate()). Downstream-only config
      //      from josh/block-pointer-constraints.
      //   2. xdg_activation_v1.activate() at ~30Hz, which routes through
      //      Niri::move_cursor_to_focused_tile and snaps the cursor to
      //      the toolbar's (56, 56) center every time the user tries to
      //      move the mouse during screen-share-with-annotation. block-
      //      focus-cursor-warp true short-circuits the warp at that
      //      single chokepoint (covers both maybe_warp_cursor_to_focus
      //      and maybe_warp_cursor_to_focus_centered). Downstream-only
      //      config from josh/block-focus-cursor-warp. See INTEGRATION.md.
      window-rule {
          match app-id="^Zoom$" title="^annotate_toolbar$"
          block-pointer-constraints true
          block-focus-cursor-warp true
      }

      // FINAL FANTASY RESONANCE opened over ssh for screenshots: never
      // warp the cursor to it (paired with the open-focused=false rule
      // in the typed config).
      window-rule {
          match app-id="^steam_app_3259780$"
          block-focus-cursor-warp true
      }

      // Zoom helper windows — `as_toolbar` (share-controls bar),
      // `zoom_linux_float_video_window` (gallery / picture-in-picture
      // thumbnail), `annotate_toolbar` (already matched above for
      // pointer-lock), and any future Zoom secondary windows. Promotes
      // them to render ABOVE fullscreen windows so they stay visible
      // AND clickable when the user fullscreens another app (which is
      // the common pattern: share screen, fullscreen the shared app,
      // need to reach the toolbar). The rule is a no-op for tiled
      // windows, so the main Zoom Workplace window is unaffected.
      // Downstream-only config from the josh/render-above-fullscreen
      // patch (see INTEGRATION.md).
      window-rule {
          match app-id="^Zoom$"
          render-above-fullscreen true
      }

      // Zoom "Leave meeting panel" — Zoom's leave-confirmation dialog
      // opens as a floating xdg_toplevel that doesn't call set_parent,
      // so without this rule niri places it at working-area center
      // where it straddles tile boundaries. PositionFrame::Window from
      // the josh/relative-to-window-config patch anchors it inside the
      // Meeting tile's render rectangle: relative-to="top" centers it
      // horizontally inside the target, y=80 leaves a small gap from
      // the top edge. If no Meeting window is currently mapped (the
      // resolver returns no candidate), niri falls back to working-area
      // positioning and logs at debug! — matches the existing default.
      // Downstream-only config from the josh/relative-to-window-config
      // patch (see INTEGRATION.md).
      window-rule {
          match app-id="^Zoom$" title="^Leave meeting panel$"
          open-floating true
          default-floating-position x=0 y=80 relative-to="top" {
              in-window-of app-id="^Zoom$" title="^Meeting$"
          }
      }

      // Vesktop — Discord client. Pairs with home-manager/vesktop's
      // activation script that flips Vencord's `transparent: true`. With
      // that flag set, Vesktop's BrowserWindow opens with Electron
      // `transparent: true` and a fully-transparent backgroundColor, so
      // anywhere the Discord UI doesn't paint (gaps between message
      // groups, the rounded-corner clip from our universal corner-radius
      // rule) we want a frosted blur of what's behind, not the bare
      // wallpaper. xray=false matches kitty above for the same reason —
      // stacked windows still show through softly instead of flat-cropping
      // to the wallpaper.
      window-rule {
          match app-id="vesktop"
          background-effect {
              blur true
              xray false
          }
      }

      // No Spotify blur rule on purpose: vanilla Spotify's Electron
      // BrowserWindow is opaque (no transparent:true at construction)
      // and Spicetify can't change that — it's a renderer-side mod, not
      // a native Electron one. Adding background-effect blur here would
      // be a no-op against the opaque surface. Revisit only if/when we
      // patch Spotify's app.asar to enable BrowserWindow transparency.

      // DMS chrome blur is entirely driven by DMS's protocol path
      // (BackgroundEffect.blurRegion via ext-background-effect-v1) when
      // settings.blurEnabled = true (see home-manager/dms/default.nix).
      // Niri applies blur to the surface-shaped regions DMS sends; we
      // don't add per-surface layer-rules because:
      //   - Niri can't reshape protocol-set blur regions (only enable/disable).
      //   - Layer-rule blur targets a layer's whole rendered geometry,
      //     which is rectangular and ignores transparency — wrong shape
      //     on rounded modals.
      //   - DMS's design intent IS small surface-shaped frosted glass
      //     on each chrome panel. Fighting it with broad rules introduces
      //     double-blur and z-order artifacts (verified via niri-snap
      //     during 2026-05-08 debugging — see commit 9e30d7c).

      // The mirror's surfaces (~/Personal/mirror, mirror-shell): floating
      // windows (app-id "mirror", titled mirror-<surface>) that ride over
      // whatever Josh is doing, fullscreen included. Each page fills its
      // window with translucent glass; niri blurs what shows through,
      // rounds it (the universal corner rule), draws a mauve hairline, and
      // keeps it out of screencasts and out of the overview and the window
      // switcher (josh/hide-in-window-pickers). They open where their rules below
      // say without taking focus; Josh moves them by their headers and
      // resizes them by their edges, and mirror-sticky carries them to
      // the active workspace on each window's own output.
      window-rule {
          match app-id="^mirror$"
          open-floating true
          open-focused false
          render-above-fullscreen true
          hide-in-overview true
          hide-in-recent-windows true
          block-out-from "screencast"
          background-effect {
              blur true
              xray false
              // Muted, not the global 1.5: what shows through stays a
              // soft backdrop the text reads against.
              saturation 0.5
          }
          shadow {
              on
          }
          focus-ring {
              off
          }
          border {
              on
              width 1
              active-color "#cba6f7"
              inactive-color "#cba6f799"
          }
      }
      window-rule {
          match app-id="^mirror$" title="^mirror-stream$"
          default-floating-position x=4 y=4 relative-to="top-right"
      }
      window-rule {
          match app-id="^mirror$" title="^mirror-shelf$"
          default-floating-position x=0 y=4 relative-to="top"
      }
      window-rule {
          match app-id="^mirror$" title="^mirror-glass$"
          default-floating-position x=4 y=0 relative-to="left"
      }
      window-rule {
          match app-id="^mirror$" title="^mirror-code$"
          default-floating-position x=892 y=0 relative-to="left"
      }
      window-rule {
          match app-id="^mirror$" title="^mirror-design$"
          default-floating-position x=892 y=0 relative-to="left"
      }
      // The director pane opens just inside the stream, which is docked
      // to the right edge (420 wide at x=4), so neither covers the other.
      window-rule {
          match app-id="^mirror$" title="^mirror-director$"
          default-floating-position x=432 y=0 relative-to="right"
      }
      window-rule {
          match app-id="^mirror$" title="^mirror-doorbell$"
          default-floating-position x=0 y=4 relative-to="bottom"
      }

      // From the josh/cross-monitor-column-insert patch in our niri fork.
      // Lands cross-monitor moves on the destination edge we arrived from
      // instead of after the destination's active column.
      //
      // From the josh/focus-flash patch in our niri fork. Pulses the focus
      // ring (and a screen-edge frame on fullscreen windows) through
      // `flash-color` on focus arrival. Solves the original problem of
      // fullscreen windows having no focus-change feedback at all.
      //
      // `flash-color` matches DMS's `shaderTertiaryColor` (chrome shader's
      // "highlight peak" hue — see home-manager/dms/default.nix:193). Same
      // semantic role across the desktop: synthwave neon green is the
      // "this is the active highlight" accent. Lerps cleanly off the
      // purple `active.color` and stays out of the urgent-pink lane.
      // 220 ms / 1 pulse: long enough to register on a 144 Hz display,
      // short enough that rapid focus cycling doesn't feel busy.
      layout {
          cross-monitor-column-insert "adjacent"
          focus-flash {
              flash-color "#39FF99"
              pulse-duration-ms 220
              pulses 1
          }
      }
    '';
  };
}
