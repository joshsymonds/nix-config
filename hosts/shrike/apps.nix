# shrike's declared Android app set. The nix-on-droid closure is the
# deterministic half of the phone; this file is the declared-but-imperative
# half. `update` on shrike reconciles against it: installs open in the
# browser or the store for one confirmation each (silent installs would
# need adb/Shizuku machinery we deliberately skipped), everything else is
# drift-reported with instructions.
#
# Categories:
#   local     — built in this repo (signed APK committed beside this file;
#               path = its place in the repo, which the browser fetches
#               from GitHub). `update` offers it when the APK changed
#               since the last install it saw through.
#   fdroid    — `update` opens the F-Droid page of each missing one.
#               id = Android package id as F-Droid names it.
#   obtainium — sourced from GitHub releases, tracked/updated by Obtainium
#               on-device. `update` only reports these missing.
#   play      — Play Store only; no programmatic path exists. `update`
#               reports these missing. This list IS the rebuild checklist.
#   sideload  — installed over adb. `update` reports the project's install
#               instructions or the local rebuild command for missing APKs.
#               `upstream` identifies a PR carried by a custom build.
{
  local = [
    # DMS's hexrain wallpaper as a live wallpaper (home + lock) — see
    # pkgs/hexrain-wallpaper and hosts/shrike/README.md.
    {
      id = "com.joshsymonds.hexrain";
      label = "Hexrain wallpaper";
      apk = ./hexrain-wallpaper.apk;
      path = "hosts/shrike/hexrain-wallpaper.apk";
    }
  ];

  fdroid = [
    # The store app itself is the one F-Droid app `update` can't install
    # (nothing exists to install it with); it's listed so drift-reporting
    # covers a fresh phone. Bootstrap: browser → f-droid.org.
    {
      id = "org.fdroid.basic";
      label = "F-Droid Basic";
    }
    # SMS-bridge runtime (Termux:API only works inside Termux proper, not
    # nix-on-droid). Must come from F-Droid, never Play — and all Termux
    # pieces from the same source.
    {
      id = "com.termux";
      label = "Termux";
    }
    {
      id = "com.termux.api";
      label = "Termux:API";
    }
    # Caffeine quick-settings tile: tap sets the screen timeout to never,
    # tap again restores the old value. Needs "modify system settings"
    # (adb: appops set com.elasticrock.keepscreenon WRITE_SETTINGS allow).
    # Chosen over Caff (cc.goll.caff), whose tile holds a wake lock from a
    # plain background process: Android's cached-app freezer froze it
    # ~90 s after the shade closed, its lock went DISABLED, and the screen
    # timed out anyway (shrike, Nov 16 2026).
    {
      id = "com.elasticrock.keepscreenon";
      label = "Keep Screen On";
    }
  ];

  obtainium = [
    {
      id = "dev.imranr.obtainium";
      label = "Obtainium";
      source = "https://github.com/ImranR98/Obtainium/releases";
    }
    # Patches the official Reddit app (ads hidden, links opened externally)
    # on-device from an APKMirror .apkm bundle. The patched Reddit it
    # installs is signed locally, so it's tracked by hand, not here.
    {
      id = "app.morphe.manager";
      label = "Morphe Manager";
      source = "https://github.com/MorpheApp/morphe-manager/releases";
    }
  ];

  play = [
    # UnifiedPush distributor for the Vada app, which pushes via the
    # controller's ntfy relay (the controller's tailnet name, port 8491).
    # Not subscribed to Vada's ntfy topic: a subscription here would
    # deliver every push a second time.
    {
      id = "io.heckel.ntfy";
      label = "ntfy";
    }
  ];

  sideload = [
    {
      id = "io.github.joshsymonds.vada";
      label = "Vada";
      install = "run just android-install in the Vada checkout with adb connected";
    }
    # Our tailscale-android build with PR 901 applied (pkgs/tailscale-android-shrike).
    {
      id = "com.tailscale.ipn";
      label = "Tailscale";
      version = "1.104.5-t788384763-g63ea6414d";
      sha256 = "ae038e5fde94200b6f0026f7bb0f4c81bb90dd9c50343f9d44d0bf804c944a4a";
      signer = "480a1879280503fc14f56272a69d5bd54167d696d32f9841eca1846fde6e3b21";
      rebuild = "nix run .#tailscale-android-shrike";
      kept = "~/.local/state/tailscale-android-shrike on vermissian";
      upstream = {
        repo = "tailscale/tailscale-android";
        pr = 901;
      };
    }
  ];
}
