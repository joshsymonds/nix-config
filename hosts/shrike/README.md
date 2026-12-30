# shrike — Pixel 11 bootstrap

Day-one ritual for a fresh phone (or post-wipe rebuild, e.g. when
GrapheneOS adds Pixel 11 support). After this, the phone converges with
`update` like every other host.

## 1. Stores

1. Browser → <https://f-droid.org> → download and install **F-Droid Basic**
   (allow "install unknown apps" for the browser when prompted). F-Droid
   Basic does silent background *updates* of everything it installs, via
   the official Android 12+ mechanism — no Shizuku, no adb.
2. From F-Droid Basic, install **Nix-on-Droid** (`com.termux.nix`).

## 2. Nix-on-Droid

Open the app, let it bootstrap, then:

```bash
# nix-config is public — anonymous https clone, no credentials on the
# phone (it only ever pulls). Flakes syntax, NOT nix-shell -p: the fresh
# install has no nixpkgs channel, so channel-era commands fail with
# "file 'nixpkgs' was not found in the Nix search path".
nix shell --extra-experimental-features 'nix-command flakes' nixpkgs#git \
  --command git clone https://github.com/joshsymonds/nix-config.git ~/nix-config

# The first switch ALSO needs git on PATH (nix shells out to git to read
# a git-repo flake, and pre-switch there is no git) — run it inside the
# same ephemeral shell. After this switch, git is in the closure and
# plain `update` works forever.
nix shell --extra-experimental-features 'nix-command flakes' nixpkgs#git \
  --command nix-on-droid switch --flake ~/nix-config#shrike
```

Post-switch, mint the phone's identity and register it (fleet +
GitHub — the git module's https→ssh rewrite means pulls go over ssh
once the closure is active):

```bash
ssh-keygen -t ed25519 -N "" -f ~/.ssh/id_ed25519 -C josh+shrike@joshsymonds.com
```

Add the pubkey to lib/ssh-keys.nix (fleet authorized_keys) and to the
GitHub account — read it over the tailnet
(`ssh shrike cat .ssh/id_ed25519.pub`), never through copy-paste.

### Seed the attic before the first switch (one command)

The config declares ultraviolet's attic as a substituter, but that only
takes effect *after* a switch. Seeding it first is not optional in
practice: without it the phone tries to *build* nix-on-droid's
source-dir packages (termux-am) on-device, and proot's unpackPhase
chokes on that. With Tailscale up, run the flake's seed app — github:
refs use the tarball fetcher, so this needs neither git nor the clone:

```bash
nix run --extra-experimental-features 'nix-command flakes' \
  github:joshsymonds/nix-config#seed
```

It writes the ultraviolet hosts entry (proot's resolv.conf can't see
MagicDNS pre-switch), the attic substituter + key, and
flakes-by-default into `~/.config/nix/nix.conf` — that command is the
last time the experimental-features flag is ever typed. Idempotent.
Seeding only speeds downloads; evaluation still happens on-device and
is slow under proot no matter what.

### Re-warming the cache after config changes

On vermissian (or gnomon — both have aarch64 binfmt):

```bash
nix build .#nixOnDroidConfigurations.shrike.activationPackage \
  --impure --no-link --print-out-paths \
  --extra-substituters https://nix-on-droid.cachix.org \
  --extra-trusted-public-keys 'nix-on-droid.cachix.org-1:56snoMJTXmDRC1Ei24CmKoUqvHJ9XCp+nidK7qkMQrU='
# then push that path's closure with attic push (post-build hooks only
# cover locally-BUILT paths; substituted deps need an explicit push).
# The server name is your interactive ~/.config/attic/config.toml's
# (`household` on vermissian); the hook's `h` lives in a config only
# the post-build hook reads.
attic push household:nix-config <generation-path>
```

First switch downloads the closure from cache.nixos.org — do it on wifi.
When the terminal settings change (font/colors), run
`termux-reload-settings` or restart the app.

## 3. Converge the app layer

```bash
update
```

- Grants: first run of anything touching `~/storage` needs
  `termux-setup-storage` (fires the Android permission prompt).
- F-Droid apps: `update` downloads each missing APK and fires the system
  install prompt — one confirmation tap per app.
- Play / Obtainium apps: `update` prints what's missing; install those by
  hand (Obtainium from its GitHub releases APK).
- Sideload apps (Tailscale, our tailscale-android build): `update` prints
  the rebuild command for each one. Run it from the flake, then install the
  APK over adb; the APK is kept on vermissian and is not committed.

## 4. The rest of the fleet glue (manual, once)

- Tailscale: sign in, join the tailnet.
- Termux (from F-Droid, never Play): SMS-bridge runtime — Termux:API
  addon must come from the same source as Termux itself.
- Android Settings → Apps → Nix-on-Droid → Battery: enable "Allow
  background usage", then **tap the label text (not the switch)** and
  pick **Unrestricted** — the toggle alone means Optimized, which still
  dozes the app. Android sometimes reverts this to Optimized; if sshd
  seems dead despite the open-the-app ritual, re-check here first.

## 5. SSH: outbound is the product, inbound is a debug tool

The phone's daily job is outbound. `p` is Vada's launcher. On shrike it
works like `vada open --remote` on vermissian over ssh, so `p`, `p WORD`,
`p new NAME` and `p WORDS...` open sessions there (on vermissian itself,
`p` works like `vada open` locally). The tmux plugin binds prefix `Space` to
the Vada tree and prefix `s` to a directory shell, and tmux titles are
`#S:#W`. `vada help` prints the cheatsheet, which ultraviolet serves
tailnet-only at https://ultraviolet.tail82223.ts.net:10003/. `ssh <host>`
works fleet-wide with the phone's own key.

The Vada Android app (`io.github.joshsymonds.vada`) is a separate install.
With adb connected, run `just android-install` in the Vada checkout.
Keep the previous app and its data until the new app connects to the
controller and receives a test notification through ntfy.

Inbound sshd exists but is started BY HAND when wanted:

```bash
sshd-start            # on the phone; then from a fleet machine:
ssh shrike            # tailnet name, port 8022, user nix-on-droid
ssh shrike update     # converge the phone remotely
sshd-stop             # when done (releases the wake lock)
```

It is deliberately NOT auto-armed: any daemon spawned from a session
chains that session's proot supervisor open (ptrace), making the
session unclosable — the "bricked on Ctrl-D" symptom. Same reason the
atuin daemon is disabled here (classic sqlite mode instead). The
session that runs `sshd-start` won't close until `sshd-stop`; that's
inherent, and fine for a debug session.

## Wallpaper: hexrain

Our Android live wallpaper **Hexrain** (`com.joshsymonds.hexrain`) lives in
`pkgs/hexrain-wallpaper`. The pinned [Halmasuit source](https://github.com/joshsymonds/halmasuit/tree/main/hexrain)
supplies the Satin shaders and scene through its `hexrain-android` package.
The scene scales tile sizes in dp
and fits the perspective to the screen. Hexrain renders at 60 frames a
second while visible and stops drawing when hidden.

Set Hexrain for both home and lock. The lock screen shows graphite tiles.
Unlocking turns them over to reveal the everyday palette over three seconds.
On systems that send Android's `android.wallpaper.keyguardgoingaway` command,
the turn starts as the lock screen leaves. Otherwise it starts when Android
reports the unlock. Waking the screen alone leaves the graphite wall up.
Bloom and shafts use a quarter of the screen width and height. Each
lighting sample uses eight rays for the halo and eight steps per shaft.
Six adjacent halo samples cover the 48-point spiral.

From the first moving frame, the turn uses half the screen width and
height. At 1344 × 2992 the color pass starts at 672 × 1496. Three
consecutive intervals near 30 fps drop it to 538 × 1197. Three more
drop it to 448 × 998. Smaller overruns need two slow windows to trigger
the first reduction. Five clean windows restore one step of detail.
All three sizes use the same texture. The last moving frame fades into
the native home scene over 100 ms.
Lock and home render at native resolution. The animation clock continues
behind apps, so returning home later won't replay an unlock.

To check timing, run
`adb shell dumpsys activity service com.joshsymonds.hexrain/.HexrainWallpaper`
and look for `Hexrain last dismissal lead (ms)`. This measures the interval
from the start of the turn to the first unlocked state observed by the
wallpaper. Zero means no head start and -1 means no completed unlock yet.
It does not measure when the display first showed the animation.

`update` offers it whenever `hosts/shrike/hexrain-wallpaper.apk` changed
since the last install it saw through: it opens the APK's
raw.githubusercontent.com URL at the checked-out commit in the browser; open the download and confirm
the install (the first time, allow the browser to install apps). Then: system wallpaper picker → Live wallpapers → Hexrain →
set for home + lock screen. Battery: Settings → Battery → Battery usage
lists it as Hexrain.

The APK is committed signed. After a Halmasuit update or an app change,
run `nix build --no-link .#checks.x86_64-linux.hexrain-wallpaper-sync`.
If the contents changed, rebuild and sign the APK. On a machine holding the user age key,
`nix run .#hexrain-wallpaper-release` rebuilds, bumps
`pkgs/hexrain-wallpaper/version`, signs with the keystore from
`secrets/user/hexrain-wallpaper-keystore.age` (in a temp dir, never the
store) and stages both; commit them.

## Known unverified-on-device bits

Written before the phone existed; check on first run:

- `pm list packages` is NOT usable from inside the sandbox (checked on
  the device): `update` installs local APKs on the strength of the
  confirmation and only prints the declared F-Droid / Obtainium / Play /
  sideload checklist.
- `system.stateVersion "24.05"` is the newest the docs list; bump when
  upstream adds newer.
