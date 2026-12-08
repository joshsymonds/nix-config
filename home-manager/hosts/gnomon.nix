{
  config,
  inputs,
  lib,
  pkgs,
  ...
}: {
  imports = [
    ../desktop-x86_64-linux.nix
    ../vpn-exit
    ../git-conditional
    ../vesktop
    ../spicetify
    ../calendar
    ../claude-code/transcripts.nix
    ../claude-code/transcript-sync.nix
    ../claude-code/aggregator.nix
    ../ec2-fleet
    ../orrery
    ../orrery/desk.nix
    ../savecraftd
    ../patchbay
    ../parlor
    ../mirror-shell
  ];

  # Private niri config: binds and window rules for features of the private
  # niri build, kept out of this public repo. Appended to the config.kdl that
  # home-manager/niri writes; `optional` keeps niri loading if the secret
  # hasn't been decrypted. This file isn't checked by niri-flake's validator.
  age.secrets."niri-private" = {
    file = ../../secrets/user/niri-private.age;
    path = "${config.home.homeDirectory}/.config/niri/private.kdl";
  };
  #
  # VRR for every fullscreen window, on either monitor (both outputs are
  # "on-demand", above). Written as raw KDL because niri-flake types
  # window-rule variable-refresh-rate as a bool. Native Unity games under
  # xwayland-satellite work on either monitor without per-game rules: the
  # patched satellite (overlays/default.nix) keeps a client-fullscreen
  # window at the display it chose in X space wherever niri shows it.
  xdg.configFile."niri/config.kdl".text = lib.mkAfter ''
    include optional=true "private.kdl"

    window-rule {
        variable-refresh-rate "fullscreen-only"
    }
  '';

  # Do not install the standalone qBittorrent app here: it bypasses the VPN.
  # Use the system's VPN-isolated instance at http://localhost:8080 instead.

  # Per-host Anthropic API gateway. The personal Claude Code profile points
  # ANTHROPIC_BASE_URL here; gnomon mounts /mnt/claude, so it also ships its
  # request ledger to the NAS bucket.
  services.patchbay = {
    enable = true;
    ledgerShipper.enable = true;
    # Holds Codex OAuth creds in ~/.cli-proxy-api, so it runs the CLIProxyAPI
    # upstream and publishes the chatgpt/* routes.
    codexUpstream.enable = true;
  };

  # Watch this gaming box's game saves (Satisfactory et al.) and push parsed
  # state to Savecraft. Links to the production account; the daemon logs a
  # pairing URL on first run.
  services.savecraftd = {
    enable = true;
    server = "production";
  };

  # Parlor serve daemon (CPU torch) on port 4110, the parlor-score CLI and joshify,
  # with module defaults.
  services.parlor.enable = true;
  programs.parlor-score.enable = true;
  programs.joshify.enable = true;
  programs.orrery.remoteHost = "vermissian";

  # An agent of the fleet's controller: runs `orrery node` in place of orreryd.
  services.orreryNode.enable = true;

  home.packages = with pkgs; [
    # Gaming auxiliaries (Steam itself is system-level via programs.steam)
    mangohud # in-game FPS/perf overlay
    protontricks # Proton/Wine troubleshooting for specific games
    # If you ever want a non-Steam launcher: heroic or bottles are the
    # modern alternatives to lutris (which we previously had here but
    # removed because lutris's fhsenv pulls in openldap, whose flaky
    # syncreplication test broke gnomon's first install).

    # Communication / media
    slack
    teams-for-linux # Microsoft dropped its Linux Teams client; this Electron wrapper is the standard replacement
    # Zoom is installed via nix-flatpak (us.zoom.Zoom) at the system level —
    # see hosts/gnomon/default.nix. The nixpkgs zoom-us build couldn't keep
    # up with portal/screencast quirks on niri. The flatpak's ZoomLauncher
    # binary aborts in libQt6Core during init on our NVIDIA-on-niri stack
    # (confirmed 2026-05-11 — SIGABRT at libQt6Core+0xbced0 in 6 consecutive
    # launches); the xdg.dataFile entry below shadows the desktop entry to
    # bypass ZoomLauncher entirely and exec /app/extra/zoom/zoom directly,
    # which lets Qt auto-pick libqwayland-generic and works cleanly.

    # spotify is provided by ../spicetify (a wrapped Spotify with the
    # comfy theme + transparency snippet baked in at build time). Don't
    # add pkgs.spotify here — the wrapper IS the spotify package.
    signal-desktop
    # vesktop is provided by ../vesktop along with its transparent-window
    # settings activation. See that module for why we don't symlink the
    # JSON files declaratively.

    # Todoist desktop client — Electron wrapper around the web app. The
    # native Linux app from Doist (Flatpak/Snap-only) and todoist-electron
    # are functionally equivalent; nixpkgs only carries the Electron one.
    todoist-electron

    # Morgen — unified calendar across Google Workspace + Microsoft 365
    # business accounts. Native Linux binary (Electron, but real), talks
    # Microsoft Graph + Entra ID directly so no DavMail bridge needed.
    # 14-day full-feature trial; paid after.
    morgen

    # Firefox is the daily driver; chromium is here for WebHID-only sites
    # (gaming-mouse configurators, etc.) since Firefox doesn't implement it.
    chromium

    # Claude Desktop (the chat app — separate from Claude Code).
    # Anthropic's official native-Linux build; packaging (deb extract, fhs
    # wrap, scroll-anchoring fix) lives in pkgs/claude-desktop/ and is wired
    # in overlays/default.nix. This is just the per-host opt-in. Bump via
    # pkgs/claude-desktop/default.nix (version + hashes).
    claude-desktop

    # ChatGPT Desktop: OpenAI's official native Linux preview with ChatGPT,
    # Work, and Codex bundled together. Packaging (deb extract + FHS wrap)
    # lives in pkgs/chatgpt-desktop/ and is wired in overlays/default.nix.
    chatgpt-desktop

    # Gemini: Google ships no Linux desktop app, so pkgs/gemini-web/ runs
    # the web app in a dedicated Chromium --app window (own profile, own
    # desktop entry and window class).
    gemini-web

    # Obsidian — Markdown notes / vaults. The headless flavor on
    # ultraviolet (hosts/ultraviolet/services/obsidian.nix) is a
    # separate, Xvfb-driven daemon for Sync; this is the native
    # GUI you actually click on.
    obsidian

    # Video player. mpv only — lightweight, plays anything, and the one
    # thing that handles HDR + 10-bit cleanly on Wayland-NVIDIA without
    # ginger workarounds. VLC was kept as an "ad-hoc fallback" but both
    # decode through libavcodec, so VLC almost never plays what mpv can't;
    # the real fix for a stubborn file is an mpv flag, not a second player.
    # `nix shell nixpkgs#vlc` covers the rare disc/IPTV case on demand.
    (mpv.override {
      scripts = with pkgs.mpvScripts; [
        uosc # modern OSC: bottom-bar timeline, sidebar menus
        thumbfast # hover-preview thumbnails for the timeline
      ];
    })

    # Image viewer. qimgv (Qt) — true gallery: thumbnail panel + folder
    # navigation + smooth zoom. Without this, image/* falls through to
    # chromium (no explicit default → browser wins by sort order), which
    # is what cosmic-files was handing pictures to. video/* stays on mpv;
    # the xdg.mimeApps block below only claims image types for qimgv.
    qimgv

    # GUI file manager. cosmic-files (System76, iced/libcosmic) — Wayland-
    # native, no GNOME/KDE deps, distinctive Pop-style look. Picked over
    # Nautilus (drags in the GNOME platform; FileChooser portal is already
    # pinned to gtk in modules/desktop/niri.nix so we don't need it) and
    # Thunar (lighter but visually dated GTK3). Lives in nixpkgs proper —
    # the upstream lilyinstarlight/nixos-cosmic flake is stale (last touch
    # July 2025, still ships pre-stable alpha.6) so we don't use it.
    cosmic-files

    # Dropbox desktop sync client. The open-source CLI/desktop helper pulls
    # in the proprietary daemon wrapper, which installs and self-updates the
    # actual client under ~/.dropbox-dist after the first authenticated run.
    dropbox-cli

    (pkgs.catppuccin-papirus-folders.override {
      flavor = "mocha";
      accent = "mauve";
    })

    # Trash reaper. cosmic-files has no "delete permanently" / disable-trash
    # config (only Shift+Delete), so plain Delete silently accumulates in
    # ~/.local/share/Trash forever — there is no DE here to age it out. The
    # freedesktop trash spec mandates no daemon and no retention; that's a
    # per-DE bolt-on we don't get on bare niri. gtrash (Go, single static
    # binary, actively maintained — picked over the dormant Python autotrash
    # and the slow Python trash-cli) does spec-correct age/size pruning. Run
    # from the systemd user timer at the bottom of this file. No `rm` alias:
    # cosmic-files stays the only thing that trashes; the terminal still
    # deletes for real.
    gtrash
  ];

  # Same signing key vermissian uses — single user identity across machines
  programs.git.settings.user.signingkey = "0x7DD8F05131AEEC3A";

  # Gnomon-only Claude skill: research-first methodology for Steam-on-Linux
  # debugging. Born from the PRAGMATA debacle (commit 6251c4c) where ~10
  # hours of fork patches turned out to be unnecessary; the actual fix was
  # a game CLI flag findable in 15 minutes of community research. The
  # skill enforces the 6-source checklist before any shim patching. Lives
  # in host-skills/ rather than skills/ because the trigger surface (Steam
  # games on Linux) only exists on gnomon — no point loading it on the
  # mac, headless servers, or vermissian.
  programs.claudeCode.extraSkills.debugging-linux-games =
    ../claude-code/host-skills/debugging-linux-games;

  programs.claudeCode.hostContext = ''
    # Host: gnomon (Linux NixOS, x86_64)

    You are on `gnomon`. This is a **Linux NixOS** host — not macOS, not
    another machine in the fleet.

    ## Hardware
    - AMD Ryzen 7 9800X3D — 8 cores (SMT off → 8 threads), Zen 5 + 96 MB V-Cache
    - 64 GB RAM
    - NVIDIA RTX 5070 Ti, 16 GB VRAM, CUDA 12.0 (Blackwell sm_120)
    - 4 TB NVMe (SanDisk Optimus GX PRO 8100, PCIe 5.0 x4): LUKS2 + btrfs, impermanent root (state under /persist)
    - niri + DankMaterialShell desktop, Wayland, lanzaboote-signed boot

    ## Role
    Linux gaming + GPU workstation. Steam/Proton (native Wayland), 1Password GUI,
    Bluetooth controllers/headphones. The RTX 5070 Ti makes this the local
    CUDA / inference box. The 9800X3D is tuned for game latency, not parallel
    throughput.
  '';

  # Caps Lock → Escape is handled by keyd at the evdev layer (see
  # modules/services/keyd.nix, capslock = esc in [main]), NOT xkb. An
  # xkb-level caps:escape only rewrites the keysym, which raw-input games
  # (Steam/Proton) bypass — so it never reached them. keyd rewrites the
  # actual key event upstream of niri and the games.

  # keyd app.conf — per-app overrides read by keyd-application-mapper
  # (set up by modules/services/keyd.nix). The global model there: corner
  # Ctrl = real Control, Option = Super, Cmd = layer(cmd) where [cmd:C]
  # emulates Control, so Cmd+<key> = Ctrl+<key> automatically. These sections
  # are masks applied on focus change; only the per-app deltas live here.
  #
  # Section headers are `[<class>]`, fnmatched against the focused window's
  # app_id (split on `|`), so `[kitty]` matches the kitty window class.
  xdg.configFile."keyd/app.conf".text = ''
    [kitty]
    # Point the Cmd key at [cmdterm:C-S] (Ctrl+Shift-emulating) so every
    # Cmd+<key> becomes Ctrl+Shift+<key> = kitty's native command chords
    # (copy/paste/new-tab/goto-tab/...; see home-manager/kitty). The WM/global
    # keys (Cmd+Tab/Q/Space/Left/Right) are overridden to niri inside the
    # cmdterm layer itself, so they match the rest of the desktop. The corner
    # key stays real Control (global default) → SIGINT/EOF. Option stays Super.
    leftmeta = layer(cmdterm)
    rightmeta = layer(cmdterm)

    [firefox]
    # Cmd+Left/Right = history back/forward (override the [cmd:C] Home/End).
    # (Cmd+Shift+[/] tab cycling is global — see [cmd+shift] in keyd.nix.)
    cmd.left = A-left
    cmd.right = A-right

    [steam-app-*]
    # In games the Cmd key emulating Control (the global [cmd:C] model) is
    # useless — it just looks like a SECOND Ctrl, indistinguishable from the
    # corner key, so the game can't bind it on its own. Here the Cmd key
    # becomes a real, distinct Alt instead: it sits under the left thumb by the
    # spacebar (hand on WASD), so it's the natural game modifier. e.g. bind
    # Satisfactory's hotbar-cycle to Alt + Wheel Down. The desktop is untouched
    # — [cmd:C] still gives every Mac shortcut for free; only Steam/Proton
    # titles get this mask. niri shortcuts still work mid-game via the Option
    # key (= Super); only the Cmd-key variants change here, which is the point.
    #
    # Two non-obvious correctness points (both verified against keyd source):
    #   - Header is `steam-app-*`, NOT `steam_app_*`. keyd-application-mapper
    #     normalizes the focused window's class (normalize_class:
    #     re.sub('[^A-Za-z0-9]+','-')), so the live app_id `steam_app_526870`
    #     arrives as `steam-app-526870`. An underscore pattern never matches.
    #   - `layer(alt)`, NOT `leftmeta = leftalt`. The `leftalt` KEY is itself
    #     remapped to layer(meta) (Super) in keyd.nix, so emitting the bare
    #     leftalt keycode would re-resolve to Super / fall back to raw. The
    #     built-in `alt` layer cleanly emulates MOD_ALT, held for the duration
    #     of the Cmd press (set_mods) so a mouse-wheel chord picks up Alt.
    leftmeta = layer(alt)
    rightmeta = layer(alt)

    [valheim-x86-64]
    # Native Linux titles don't get the steam_app_<id> class Proton windows
    # carry — Valheim's X11 window is `valheim.x86_64` (normalized as above),
    # so [steam-app-*] never matches it. Same Cmd = real Alt mask, needed for
    # its BepInEx mods' Alt chords (Runic Storage, Gizmo's Z axis). Option is
    # still Super here, so Option+Q is niri's close-window, not Alt+Q.
    leftmeta = layer(alt)
    rightmeta = layer(alt)
  '';

  # Restart keyd-application-mapper when app.conf changes. The mapper
  # reads the file at startup only and doesn't watch for changes, so
  # without this the new override sits on disk but the running mapper
  # keeps the old in-memory rules. Same hm-symlink-vs-watcher dance as
  # the dms.service activation in home-manager/dms/default.nix.
  home.activation.keydReloadAppConfig = lib.hm.dag.entryAfter ["writeBoundary"] ''
    # systemd isn't on the activation script's PATH (HM scopes it to its own
    # reloadSystemd block) — a bare `systemctl` call exits 127 and the
    # surrounding `2>/dev/null` hides it, leaving the hook a silent no-op.
    # See home-manager/dms/default.nix for the same gotcha.
    export XDG_RUNTIME_DIR="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    SYSTEMCTL=${pkgs.systemd}/bin/systemctl
    fileChanged() {
      local rel="$1"
      [[ -v oldGenPath ]] \
        && [ -e "$oldGenPath/home-files/$rel" ] \
        && [ -e "$newGenPath/home-files/$rel" ] \
        && ! cmp -s "$oldGenPath/home-files/$rel" "$newGenPath/home-files/$rel"
    }
    if $SYSTEMCTL --user is-active --quiet keyd-application-mapper.service 2>/dev/null; then
      if fileChanged ".config/keyd/app.conf"; then
        $SYSTEMCTL --user restart keyd-application-mapper.service >/dev/null 2>&1 || true
      fi
    fi
  '';

  # Spotify private sink. Spotify on Linux is wired so its in-app
  # volume slider also moves the system's default sink — and the
  # natural counter (pipewire-pulse's `block-sink-volume` quirk) was
  # tested on PipeWire 1.6.3 here and didn't block the path this
  # spicetify-Comfy build uses. Static `context.modules` declarations
  # would work but require restarting pipewire.service to load, which
  # hard-crashed Zoom (and would break any other live audio session).
  #
  # Instead: run pw-loopback as a userspace systemd service. It
  # creates a virtual sink "spotify-sink" with `media.class=Audio/Sink`
  # and bridges it to whatever the current default sink is — same
  # graph topology as the module-loopback approach but loaded into
  # its own process, so starting/stopping it doesn't touch any
  # other client's connection.
  #
  # Routing Spotify to spotify-sink is done one-time via
  # `wpctl set-target <spotify-stream-id> <spotify-sink-id>`;
  # wireplumber's stream-restore persists that target in
  # ~/.local/state/wireplumber so it survives reboots and Spotify
  # restarts. No declarative routing rule because every declarative
  # alternative requires either a pipewire-pulse restart (disrupts
  # all other pulse clients) or a wireplumber restart at a bad time.
  #
  # The loopback's playback side has no node.target → follows whatever
  # sink is default, so switching from Katana to HDMI to DualSense
  # Just Works without touching this config.
  systemd.user.services.pw-loopback-spotify = let
    runLoopback = pkgs.writeShellScript "pw-loopback-spotify" ''
      exec ${pkgs.pipewire}/bin/pw-loopback \
        --channel-map='[FL,FR]' \
        --capture-props='node.name=spotify-sink node.description="Spotify" media.class=Audio/Sink' \
        --playback-props='node.name=spotify-sink-loopback node.description="Spotify → Default"'
    '';
  in {
    Unit = {
      Description = "Spotify private sink (loopback to default output)";
      After = ["wireplumber.service"];
      Requires = ["wireplumber.service"];
    };
    Service = {
      ExecStart = "${runLoopback}";
      Restart = "on-failure";
      RestartSec = 3;
    };
    Install.WantedBy = ["default.target"];
  };

  # AirPlay 2 receiver "Gnomon", which Music Assistant groups with the WiiMs for synced
  # whole-house audio. The system half (nqptp timing, avahi, LAN firewall) is in
  # hosts/gnomon/airplay-receiver.nix. It plays into the desktop session as one more PipeWire
  # stream ("AirPlay") on the default sink. It mixes with anything else playing, and its
  # volume can be set per-app like any other stream.
  systemd.user.services.shairport-sync = let
    shairport = pkgs.shairport-sync.override {enableAirplay2 = true;};
    conf = pkgs.writeText "shairport-sync.conf" ''
      general = {
        name = "Gnomon";
        output_backend = "pipewire";
      };
      pipewire = {
        application_name = "AirPlay";
        node_name = "shairport-sync";
      };
    '';
  in {
    Unit = {
      Description = "Shairport Sync AirPlay 2 receiver";
      After = ["wireplumber.service"];
      Wants = ["wireplumber.service"];
    };
    Service = {
      # shairport-sync looks for nqptp once, at startup, and falls back to classic AirPlay 1
      # for the rest of its run if it isn't there yet. This user session lingers and can start
      # before the system's nqptp.service (as happened on the first switch), so wait for nqptp's
      # shared-memory interface first. Bounded: if nqptp never appears, start anyway in
      # AirPlay 1 rather than not at all.
      ExecStartPre = "-${pkgs.coreutils}/bin/timeout 60 ${pkgs.bash}/bin/sh -c 'until [ -e /dev/shm/nqptp ]; do sleep 1; done'";
      ExecStart = "${shairport}/bin/shairport-sync -c ${conf}";
      Restart = "on-failure";
      RestartSec = 5;
    };
    Install.WantedBy = ["default.target"];
  };

  # Steam Remote Play (steam -pipewire, hosts/gnomon/default.nix) captures
  # through the ScreenCast portal, which only offers a fixed monitor or
  # window, picked once and persisted as Steam's DesktopCaptureRestoreToken.
  # Steam requests monitors only; the xdg-desktop-portal-gnome overlay patch
  # adds windows to every monitor picker. Pick "niri Dynamic Cast Target" (Window
  # tab) instead and this follower
  # keeps that target on the game: the most recently focused steam_app_*
  # window, else Big Picture, else the gaming monitor. Dynamic casts start
  # out empty and fall back to empty when their window closes, so the
  # target is re-applied whenever a dynamic cast reports Nothing.
  #
  # Re-pick the source: quit Steam, delete the token's PermissionStore
  # entry (busctl --user call org.freedesktop.impl.portal.PermissionStore
  # /org/freedesktop/impl/portal/PermissionStore
  # org.freedesktop.impl.portal.PermissionStore Delete ss screencast
  # <token>), start Steam, and choose again.
  systemd.user.services.steam-cast-follow = let
    follower = pkgs.writers.writePython3 "steam-cast-follow" {} ''
      import json
      import subprocess
      import sys

      NIRI, FALLBACK_OUTPUT = sys.argv[1:3]

      windows = {}
      games = []
      dynamic_casts = {}
      applied = None


      def is_game(window):
          return (window.get("app_id") or "").startswith("steam_app_")


      def is_big_picture(window):
          return (window.get("app_id") == "steam"
                  and "Big Picture" in (window.get("title") or ""))


      def desired():
          if games:
              return ("window", games[-1])
          for wid, window in windows.items():
              if is_big_picture(window):
                  return ("window", wid)
          return ("output", FALLBACK_OUTPUT)


      def apply(force=False):
          global applied
          if not dynamic_casts:
              applied = None
              return
          target = desired()
          if target == applied and not force:
              return
          kind, value = target
          if kind == "window":
              args = ["set-dynamic-cast-window", "--id", str(value)]
          else:
              args = ["set-dynamic-cast-monitor", value]
          subprocess.run([NIRI, "msg", "action", *args], check=False)
          print(f"dynamic cast -> {kind} {value}", flush=True)
          applied = target


      def track_window(window):
          wid = window["id"]
          windows[wid] = window
          if is_game(window):
              if wid not in games:
                  games.append(wid)
              elif window.get("is_focused") and games[-1] != wid:
                  games.remove(wid)
                  games.append(wid)


      def forget_window(wid):
          windows.pop(wid, None)
          if wid in games:
              games.remove(wid)


      def track_cast(cast):
          if cast.get("is_dynamic_target"):
              dynamic_casts[cast["stream_id"]] = cast


      def any_empty():
          return any("Nothing" in c["target"] for c in dynamic_casts.values())


      stream = subprocess.Popen(
          [NIRI, "msg", "--json", "event-stream"],
          stdout=subprocess.PIPE,
          text=True,
      )
      for line in stream.stdout:
          event = json.loads(line)
          if "WindowsChanged" in event:
              windows.clear()
              games.clear()
              for window in event["WindowsChanged"]["windows"]:
                  track_window(window)
          elif "WindowOpenedOrChanged" in event:
              track_window(event["WindowOpenedOrChanged"]["window"])
          elif "WindowClosed" in event:
              forget_window(event["WindowClosed"]["id"])
          elif "WindowFocusChanged" in event:
              wid = event["WindowFocusChanged"]["id"]
              if wid in games and games[-1] != wid:
                  games.remove(wid)
                  games.append(wid)
          elif "CastsChanged" in event:
              dynamic_casts.clear()
              for cast in event["CastsChanged"]["casts"]:
                  track_cast(cast)
          elif "CastStartedOrChanged" in event:
              track_cast(event["CastStartedOrChanged"]["cast"])
          elif "CastStopped" in event:
              dynamic_casts.pop(event["CastStopped"]["stream_id"], None)
          else:
              continue
          apply(force=any_empty())

      sys.exit(stream.wait() or 1)
    '';
  in {
    Unit = {
      Description = "Point niri's dynamic screencast at the running Steam game";
      PartOf = ["graphical-session.target"];
      After = ["graphical-session.target"];
    };
    Service = {
      ExecStart = "${follower} ${lib.getExe pkgs.niri-unstable} 'Dell Inc. DELL U2724D CDL25Z3'";
      Restart = "always";
      RestartSec = 3;
    };
    Install.WantedBy = ["graphical-session.target"];
  };

  # Hide the SB Katana V2X's "capture" source from PipeWire. The Katana
  # V2X is a USB soundbar — its capture endpoint is a loopback of the
  # internal mix, not a real microphone. WirePlumber was picking it as
  # the default source, so Zoom (and any "use default" app) was treating
  # the soundbar's own playback as the mic input. Symptoms: voice was
  # ghostly-quiet, and the echo canceller (correctly seeing speaker
  # output on the mic) suppressed it entirely whenever anyone else
  # spoke. With this source hidden, the C920 webcam mic becomes the
  # only real default-source candidate (DualSense controller mic is
  # rarely connected and lower priority).
  #
  # node.name regex matches any Katana V2X analog source regardless of
  # the serial-number suffix in the alsa-USB id, so this rule survives
  # a replacement unit without manual fixup. Only the source side is
  # affected — the matching playback sink (Katana speakers) is
  # untouched and stays the default output.
  #
  # No activation-restart of wireplumber here: bouncing the audio
  # stack mid-session breaks active streams (Zoom, browser, etc.).
  # Takes effect on next login / reboot, or run
  # `systemctl --user restart wireplumber.service` manually when not
  # on a call.
  xdg.configFile."wireplumber/wireplumber.conf.d/50-disable-katana-source.conf".text = ''
    monitor.alsa.rules = [
      {
        matches = [
          {
            node.name = "~^alsa_input\\.usb-Creative_Technology_Ltd_SB_Katana_V2X_.*"
          }
        ]
        actions = {
          update-props = {
            node.disabled = true
          }
        }
      }
    ]
  '';

  # Monitor positions. Two identical Dell U2724D side-by-side, distinguished
  # only by serial in the EDID name. Niri needs explicit positions when
  # there's no other signal, otherwise it picks an arbitrary side-by-side
  # ordering at detection time.
  #
  # scale = 1.0: native pixel mapping, sharpest possible at this ~108 PPI.
  # Avoids the wp-fractional-scale path and XWayland bilinear downscale
  # that fractional scales (1.1, 1.25, …) impose. Tradeoff: smaller UI.
  # Output positions are in *logical* (post-scale) coordinates, so at 1.0
  # the right monitor sits at x=2560 to stay edge-to-edge.
  #
  # variable-refresh-rate "on-demand": the U2724D advertises Adaptive-Sync
  # up to 120Hz and the RTX 5070 Ti drives it cleanly, but with VRR
  # always-on the refresh floats once an output goes idle (nothing
  # submitting frames), and this panel visibly strobes as the rate
  # oscillates — seen on the left monitor 2026-09-10 immediately after
  # closing the only active app on it. On-demand engages VRR only while
  # a window matched by a variable-refresh-rate window-rule is on the
  # output; the catch-all "fullscreen-only" rule in config.kdl (below)
  # gives every fullscreen window VRR on either monitor, and the idle
  # desktop stays at fixed 120Hz.
  programs.niri.settings.outputs."Dell Inc. DELL U2724D CDL25Z3" = {
    scale = 1.0;
    variable-refresh-rate = "on-demand";
    position = {
      x = 0;
      y = 0;
    };
  };
  programs.niri.settings.outputs."Dell Inc. DELL U2724D CBC35Z3" = {
    scale = 1.0;
    variable-refresh-rate = "on-demand";
    position = {
      x = 2560;
      y = 0;
    };
  };

  # Proton/game env defaults (PROTON_USE_WAYLAND, NVAPI, vkd3d/dxvk iGPU
  # filter) live in the proton-cachyos user_settings.py baked by the gaming
  # overlay (overlays/default.nix), NOT here. They were previously set as niri
  # session env vars on the theory that niri import-environment'd them to
  # Steam — it doesn't, and Steam isn't spawned from niri's env anyway, so
  # they never reached Proton games (the game ran on XWayland, not winewayland).
  # Per-game override still works via Steam launch options, e.g.
  # `PROTON_USE_WAYLAND=0 %command%`.

  programs.niri.settings.window-rules = [
    # Zoom on XWayland (via xwayland-satellite). xdg-decoration doesn't
    # apply there, so prefer-no-csd doesn't reach Zoom — it keeps drawing
    # its own titlebar. Drop niri's border and focus-ring so we're not
    # stacking a niri frame around Zoom's frame around Zoom's contents.
    # Capital-Z is what xwayland-satellite reports as app-id, confirmed via
    # `niri msg windows` 2026-05-11 — the lowercase form never matched.
    {
      matches = [{app-id = "^Zoom$";}];
      border.enable = false;
      focus-ring.enable = false;
    }
    # Zoom popups (annotate_toolbar, leave/end-meeting confirmation
    # dialogs, share-screen pickers, etc.) all register as separate
    # XWayland top-levels but Zoom designs them as transient floating
    # overlays. Under niri's tiling layout each one becomes a full-tile
    # window — annotate_toolbar in particular renders fully transparent
    # pre-annotation, showing up as a "ghost column" the cursor reveals
    # on hover. Float everything under app-id Zoom *except* the two
    # legitimate top-levels (the Workplace home and the Meeting view),
    # which we want tiled normally.
    {
      matches = [{app-id = "^Zoom$";}];
      excludes = [
        {title = "^Zoom Workplace";}
        {title = "^Meeting$";}
      ];
      open-floating = true;
    }
    # Pin Steam/Proton games to the leftmost monitor (the gaming monitor,
    # CDL25Z3 at x=0). Native-Wayland Proton games capture the FPS camera
    # with a oneshot zwp_locked_pointer; moving such a window across outputs
    # (meta+shift+h/l) transiently drops pointer focus, which destroys the
    # oneshot lock — niri's follow-the-window cursor warp doesn't re-arm it,
    # so the cursor escapes and clicks stop registering. Opening games on the
    # monitor we actually play on sidesteps the cross-output move entirely.
    # Every Steam title reports app-id steam_app_<id> (Satisfactory = 526870).
    {
      matches = [{app-id = "^steam_app_";}];
      open-on-output = "Dell Inc. DELL U2724D CDL25Z3";
    }
  ];

  # Shadow the flatpak's us.zoom.Zoom.desktop entry. The flatpak's wrapper
  # at /app/bin/zoom execs /app/extra/zoom/ZoomLauncher, a stripped binary
  # that probes the session and sets QT_QPA_PLATFORM / LD_LIBRARY_PATH
  # before invoking the real ./zoom. On our NVIDIA-on-niri stack that
  # probe path SIGABRTs in libQt6Core+0xbced0 during init (6/6 launches
  # 2026-05-11, all the same offset). Running /app/extra/zoom/zoom
  # directly bypasses ZoomLauncher; Qt then auto-picks libqwayland-generic
  # and the client comes up cleanly. ~/.local/share/applications takes
  # precedence over /var/lib/flatpak/exports/share/applications in XDG
  # lookup order, so this entry wins for both menu launches and zoommtg://
  # URL handlers without needing to disable the flatpak's exports.
  #
  # Wrapper script (not inline Exec=) because the freedesktop Exec= field
  # parser is finicky about embedded shell quoting — defining the command
  # once in writeShellScript sidesteps escaping entirely. The wrapper
  # uses flatpak's --file-forwarding @@u "$@" @@ syntax so zoommtg://
  # URIs from xdg-open still get sandboxed-translated correctly.
  xdg.dataFile."applications/us.zoom.Zoom.desktop".text = let
    # niri-float-sticky daemon: pins floating Zoom popups (annotate toolbar,
    # share toolbar, participant mini-tile, leave/end dialogs — anything
    # niri's window-rules float above) to the user's focused workspace
    # across monitor switches. Niri has no native sticky-across-workspaces;
    # this is the gap-filler. `-app-id '^Zoom$'` scopes the daemon to only
    # touch Zoom's own popups, never other apps. `-allow-moving-to-foreign-
    # monitors` is what makes the "follow me when I switch monitors" part
    # actually work (without it, sticky windows stay on their birth monitor).
    stickyDaemon = "${inputs.niri-float-sticky.packages.${pkgs.stdenv.hostPlatform.system}.default}/bin/niri-float-sticky";
    zoomLauncher = pkgs.writeShellScript "zoom-bypass-zoomlauncher" ''
      # Spawn the sticky daemon in the background, then run Zoom in the
      # foreground. When Zoom (`flatpak run`) exits, the EXIT trap kills
      # the daemon — tracking *Zoom's lifecycle* not Zoom's window count,
      # which sidesteps the "Zoom helper subprocess exits but main is
      # alive" races. Daemon stderr is dropped; pass --debug here when
      # iterating.
      ${stickyDaemon} -app-id '^Zoom$' -allow-moving-to-foreign-monitors 2>/dev/null &
      STICKY_PID=$!
      trap 'kill $STICKY_PID 2>/dev/null || true' EXIT
      # Force Qt onto native Wayland (default Zoom flatpak honors $XDG_SESSION_TYPE
      # via QT_QPA_PLATFORM only if the env var actually reaches inside the sandbox,
      # and flatpak's bwrap swallows host env unless explicitly forwarded with --env=).
      # GDK_BACKEND covers Zoom's embedded Chromium-shell (ZoomWebviewHost). Cursor
      # behavior is materially better on Wayland: the XWayland path through
      # xwayland-satellite has a cursor-warp pathway we haven't isolated that
      # captures the cursor near floating Zoom helpers (annotate_toolbar etc.);
      # native Wayland sidesteps it. Screen-share still works via the Wayland
      # screencast portal (xdp + josh/zoom-screencast-fix's SHM fallback).
      #
      # FLATPAK_GL_DRIVERS=default pins Zoom to Mesa (llvmpipe, CPU) even when
      # the org.freedesktop.Platform.GL.nvidia-* extension is installed. On
      # NVIDIA (Zoom 7.2.1, driver 615.78.08, tested 2026-10-27) Zoom's camera
      # video draws black under native Wayland — with egl-wayland and
      # egl-wayland2 alike, and with the in-app hardware-acceleration toggles off —
      # while the rest of its UI renders fine; under XWayland it works but at
      # slideshow framerates. Mesa is smooth and costs ~20% of one core with
      # the camera preview up. flatpak reads this from the host env of
      # `flatpak run`, so it must not go through --env=.
      FLATPAK_GL_DRIVERS=default flatpak run \
        --env=QT_QPA_PLATFORM=wayland \
        --env=GDK_BACKEND=wayland \
        --branch=stable \
        --arch=x86_64 \
        --command=sh \
        --file-forwarding \
        us.zoom.Zoom \
        -c 'cd /app/extra/zoom && exec ./zoom "$@"' \
        zoom @@u "$@" @@
    '';
  in ''
    [Desktop Entry]
    Name=Zoom
    Comment=Zoom Video Conference
    GenericName=Zoom Client for Linux
    Exec=${zoomLauncher} %U
    Icon=us.zoom.Zoom
    Terminal=false
    Type=Application
    StartupNotify=true
    Categories=Network;InstantMessaging;VideoConference;Telephony;
    MimeType=x-scheme-handler/zoommtg;x-scheme-handler/zoomus;x-scheme-handler/tel;x-scheme-handler/callto;x-scheme-handler/zoomphonecall;application/x-zoom
    X-KDE-Protocols=zoommtg;zoomus;tel;callto;zoomphonecall;
    StartupWMClass=zoom
    X-Flatpak-Tags=proprietary;
    X-Flatpak=us.zoom.Zoom
  '';

  # MIME defaults, poked imperatively into ~/.config/mimeapps.list. That
  # file is a live, app-written surface — Firefox, claude-cli, vesktop,
  # perimeter81 etc. register their own handlers there via "set as
  # default" flows. Home-manager's declarative xdg.mimeApps would replace
  # the whole file with a read-only store symlink, regressing every
  # handler not re-declared and freezing out app self-registration. So we
  # only poke the specific keys we own and leave the file writable.
  #
  # Zoom: the shadowed us.zoom.Zoom.desktop handles zoommtg:// and
  # zoomus://. Both the flatpak's exported entry and our shadowing one
  # declare these MimeTypes, so xdg-open can't pick without an explicit
  # default — `xdg-mime query default` returns empty and Firefox's "Open
  # Zoom?" prompt does nothing. Slack works without this because only one
  # slack.desktop declares its scheme. Desktop-file lookup resolves
  # "us.zoom.Zoom.desktop" to ~/.local/share/applications/ first (XDG
  # precedence), so it points at the zoomLauncher wrapper above, not the
  # Flatpak's broken ZoomLauncher.
  #
  # Images: qimgv for the raster set it actually decodes well — mirrors
  # qimgv.desktop's declared MimeType list (minus video/webm, mpv keeps
  # video) plus tiff. Without this, image/* falls through to chromium.
  # SVG is left alone so it stays with the browser.
  #
  # Video: mpv. Unlike Firefox (which self-asserts as default browser on
  # launch and so is self-healing), mpv has no "set as default" flow and
  # never self-registers — without this pin, a fresh install or a wiped
  # mimeapps.list drops video/* through to chromium, the same latent bug
  # images had. Firefox's scheme/html defaults are deliberately NOT pinned
  # here: the app owns them and codifying would just be drift-prone dupe.
  #
  # Office: with no explicit default, cosmic-files hands a type to any app
  # whose .desktop claims it — upstream chatgpt.desktop claimed
  # xlsx/xls/docx/pptx/csv/tsv and took spreadsheets from LibreOffice
  # (pkgs/chatgpt-desktop now strips that). Pin them to LibreOffice.
  home.activation.mimeDefaults = lib.hm.dag.entryAfter ["writeBoundary"] ''
    run ${pkgs.xdg-utils}/bin/xdg-mime default us.zoom.Zoom.desktop x-scheme-handler/zoommtg
    run ${pkgs.xdg-utils}/bin/xdg-mime default us.zoom.Zoom.desktop x-scheme-handler/zoomus
    run ${pkgs.xdg-utils}/bin/xdg-mime default qimgv.desktop \
      image/jpeg image/png image/gif image/bmp image/webp image/tiff
    run ${pkgs.xdg-utils}/bin/xdg-mime default mpv.desktop \
      video/mp4 video/x-matroska video/webm video/quicktime video/x-msvideo
    run ${pkgs.xdg-utils}/bin/xdg-mime default calc.desktop \
      application/vnd.openxmlformats-officedocument.spreadsheetml.sheet \
      application/vnd.ms-excel application/vnd.ms-excel.sheet.macroEnabled.12 \
      text/csv text/tab-separated-values
    run ${pkgs.xdg-utils}/bin/xdg-mime default writer.desktop \
      application/vnd.openxmlformats-officedocument.wordprocessingml.document
    run ${pkgs.xdg-utils}/bin/xdg-mime default impress.desktop \
      application/vnd.openxmlformats-officedocument.presentationml.presentation
  '';

  systemd.user.services.dms.Service.Environment = "QS_ICON_THEME=Papirus-Dark";

  xdg.dataFile."icons/hicolor/scalable/status/zero-trust-connected.svg".source =
    ../assets/cloudflare-warp/zero-trust-connected.svg;
  xdg.dataFile."icons/hicolor/scalable/status/zero-trust-disconnected.svg".source =
    ../assets/cloudflare-warp/zero-trust-disconnected.svg;
  xdg.dataFile."icons/hicolor/scalable/status/zero-trust-error.svg".source =
    ../assets/cloudflare-warp/zero-trust-error.svg;

  # Cloudflare's packaged tray client. Keep the package unit's graphical
  # session lifecycle and its /usr runtime mapping intact for niri/DMS.
  systemd.user.services.warp-taskbar = {
    Unit = {
      Description = "Cloudflare Zero Trust Client Taskbar";
      Requires = ["dbus.socket"];
      After = ["dbus.socket"];
      PartOf = ["graphical-session.target"];
    };
    Service = {
      Type = "simple";
      ExecStart = "${pkgs.cloudflare-warp}/bin/warp-taskbar";
      Restart = "always";
      BindReadOnlyPaths = ["${pkgs.cloudflare-warp}:/usr:"];
    };
    Install.WantedBy = ["graphical-session.target"];
  };

  # Trash retention: prune anything trashed >7 days ago, once a day. 7 (vs
  # the GNOME/KDE-conventional 30) because nothing here cares about the
  # trash — a tighter bound keeps silent disk use low and the recovery
  # window short by intent. `prune --day` reads each entry's .trashinfo
  # DeletionDate, so it's correct regardless of which tool trashed it.
  # `-f` is belt-and-suspenders: gtrash already skips the confirm prompt
  # when stdin isn't a TTY (i.e. under systemd), but stating it is clearer
  # than relying on that. Oneshot so `systemctl --user status` surfaces
  # the last run's exit code.
  systemd.user.services.gtrash-prune = {
    Unit.Description = "Prune freedesktop trash entries older than 7 days";
    Service = {
      Type = "oneshot";
      ExecStart = "${pkgs.gtrash}/bin/gtrash prune --day 7 -f";
    };
  };

  # OnCalendar+Persistent (not a monotonic OnUnitActiveSec timer): gnomon
  # sleeps/powers off, so a missed daily run must catch up on next boot
  # rather than silently never firing — same reasoning as the morgen-fetch
  # timer in home-manager/calendar.
  systemd.user.timers.gtrash-prune = {
    Unit.Description = "Daily freedesktop trash prune";
    Timer = {
      OnCalendar = "daily";
      Unit = "gtrash-prune.service";
      Persistent = true;
      # gtrash scans every mount for trash dirs, which trips each NFS
      # automount in turn. A missed run catches up at boot; the random
      # delay (applied after systemd rebases the missed elapse to boot
      # time) keeps that off the boot path.
      RandomizedDelaySec = "1h";
    };
    Install.WantedBy = ["timers.target"];
  };

  # Rootless podman's store (~/.local/share/containers) is outside the
  # system cleanup-services prune, which runs as root. Untagged rebuilds of
  # an 18G CUDA base piled up to ~130G real (479 images, Oct 2026) with one
  # container in use. Daily prune of everything no container references:
  # images being iterated on are rebuilt on next use. Volumes are kept,
  # since they hold data rather than rebuildable layers. The system podman
  # binary keeps this on the same version and containers.conf as the CLI.
  systemd.user.services.podman-prune = {
    Unit.Description = "Prune unused rootless podman images, containers and build cache";
    Service = {
      Type = "oneshot";
      ExecStart = "/run/current-system/sw/bin/podman system prune --all --build --force";
    };
  };

  # Same OnCalendar+Persistent reasoning as gtrash-prune above.
  systemd.user.timers.podman-prune = {
    Unit.Description = "Daily rootless podman prune";
    Timer = {
      OnCalendar = "daily";
      Unit = "podman-prune.service";
      Persistent = true;
      RandomizedDelaySec = "1h";
    };
    Install.WantedBy = ["timers.target"];
  };
}
