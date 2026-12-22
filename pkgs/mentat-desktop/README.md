# Mentat on Gnomon

Run this on Gnomon as the logged-in desktop user. The source checkout lives
at ~/.local/state/mentat-desktop/source. From the checkout run
`bash pkgs/mentat-desktop/build.sh`. It uses the repository's locked
nixpkgs. The python symlink is also a Nix garbage collection root.

Enroll a separate device named gnomon with wakeOnly enabled on the Mentat
server. Save only its private device token in ~/.config/mentat/gnomon.key
with mode 0600. Never reuse another installation's credential.

From pkgs/mentat-desktop use:

    ../../../python/bin/python3 -B -m unittest test_listener
    ../../../python/bin/python3 -B listener.py --check
    systemctl --user enable --now "$PWD/mentat-desktop.service"

Stop listening with `systemctl --user stop mentat-desktop`. Disable it at
login too with `systemctl --user disable --now mentat-desktop`. Use
`journalctl --user -u mentat-desktop` for state transitions. Updates need
a daemon-reload and a service restart.

The HS80 takes precedence. Its mute never falls back to the webcam.
Without the HS80, both the C920 and the Katana must be available and
unmuted. PipeWire suspended means an available idle device. A physically
silent device that still advertises an active, unmuted USB path cannot be
distinguished from one ready to play. Device removal cancels current work.

Like the Android listener, detection is local. The last three seconds
plus 100 ms of new audio are sent for verification only on detection.
The normal Mentat wake history and clip policy applies. After winning a
shared election, Gnomon plays a cue and sends the question to Mentat.
While the session is active, Gnomon lowers music streams on the selected
output by about four decibels. It restores only the same streams if their
levels still match the temporary setting.
There is no manual-call fallback. The service does not store recordings.

The Hey Google model is from TaterTotterson/Tater-Wake-Words,
microWakeWordsV6 revision 9fdc1bf1fb42acb29f133e626a799932f0bafb03.
See hey-google.txt for its MIT license.

Desktop timers use an authenticated, desktop-only stream. Only typed timer
operations can reach it. The local queue survives reconnects and restarts.
Expiry plays four cues on the available route and posts a local desktop alarm.
If no audio route is available, only the visual alarm can be delivered.
