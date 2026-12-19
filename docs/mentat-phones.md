# Enrolling the two Mentat phones on Ultraviolet

Ultraviolet enables `services.mentat-phones.enable`. On a new host leave it off
until the Mentat flake input includes the phone hub, Android enrollment
and worker registration together. An assertion rejects the old pin.

## Rollout

1. Release the Mentat branch, update only its flake input and check the
   Ultraviolet configuration. Confirm that the patched HA package and
   living-room daemon connector build with that revision.
2. On Ultraviolet run `sudo python3 scripts/enroll-mentat-phones.py /var/lib/mentat-phones`
   from the checkout. It creates a new private directory and refuses to
   reuse it. It prints no keys. Back up this directory securely. Keep it
   out of Git, Nix inputs, deployment logs, tickets and chat.
3. Set `services.mentat-phones.enable = true;` on Ultraviolet and deploy
   the three units together. Stop active calls first. Ensure mentatd,
   mentat-voice, home-assistant and mentat-tailnet-serve have restarted.
   systemd supplies the registry to the daemon, a shared worker credential
   to the daemon and worker, and the satellite credential to HA.
4. Inspect the Serve mapping before granting phone access. HTTPS 8485 must
   point at loopback 8487. Only the four authenticated phone operations
   are available there. Trusted local clients continue to use 8484.
   Move any non-phone clients off tailnet 8485 before enabling this option.
   Retain the tailnet restriction for LiveKit signaling on 7443.
5. Install the matching Android build on each phone. Privately transfer
   only the token for the matching owner from devices.json to each device.
   Never transfer the full registry. On each phone use **Settings → This
   phone and Hey Google** and confirm the endpoint before saving. An initial
   unregistered call can receive HTTP 403. Reopen to make a manual call.
6. Turn off Google's own Hey Google listener. For Android builds starting
   with [Mentat 92a4e79](https://github.com/joshsymonds/mentat/commit/92a4e792b4888ad1396e6ae33072dffe7fbd5fa9),
   choose **Set Mentat as assistant** on each enrolled phone. If Android
   retained the older activity, select **None** and then **Mentat** again
   in the digital assistant picker. The app confirms the service selection.
7. Choose **Start listening** once on each phone and wait for the cue
   after a wake. The older app did not save this preference. The selected
   assistant can resume after updates, process loss and reboot. If Android
   blocks recovery, tap the paused notification or return to the phone
   settings. **Stop listening** disables automatic recovery. Changing the
   endpoint or replacing the device key also clears the preference.

The Android app can be updated independently of the server pin. Preserve
the package name, signer and application data during upgrades. Existing
satellite firmware needs no change for the verified Hey Google pipeline.

The phone identifies its enrolled owner. Treat wake calls as shared. All
wake calls and Justin's manual calls omit Josh's private context and
account tools. Android requires an unlocked phone for device actions.
The highest measured wake quality wins the 600 ms election. Headset and
phone activity break ties. Two independent requests in different rooms can
suppress each other. A delayed device outside the cooldown can wake again.
The selection does not establish who spoke.

## Recovery and checks

To revoke one phone, remove its entry or replace its token with a new
independent 32-byte random value encoded as lowercase hex in devices.json.
Keep the file root-only, restart mentatd and enroll the replacement. Restart
all consumers after rotating a shared credential. The daemon retains up to
131072 unique wake IDs per process and refuses further claims at capacity.

If the arbiter is unavailable, enrolled listeners stay silent for Hey Google.
To revert, stop listening and clear enrollment on both phones, restrict
tailnet access to trusted clients again, disable the option and redeploy.
Legacy mode restores the wider API on 8485 and a single phone stream.
Keep only one legacy phone connected.

Offline checks include `python3 scripts/tests/test_mentat_phones.py`,
`bash tests/voice/duplex-ha-check` and `bash tests/voice/duplex-adapter-check R5`.
The Mentat checkout has the Android build instructions and synthetic
two-phone, voice worker and election tests.
