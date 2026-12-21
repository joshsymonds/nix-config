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
   the units together. Wait for calls to finish. Ensure podman-mentat-wake, mentatd,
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

Upgrade the daemon before Android. A mismatched pair leaves automatic
wakes silent until both sides support /v1/wake/verify. Preserve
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

## Private voice history on Ultraviolet

Use `sudo mentat-history --minutes 60 --stats` for counts, usage and average
timings. Omit `--stats` for exact recent JSONL, optionally filtering with
`--session voice-android-...` (a session ID prefix). Keep this output private.
Use the claim UUID to join a winning phone wake to session.bound. The turn
UUID links the request to the route, model calls, reply and speech segments.
Raw recognition can precede turn assignment. Use session and timestamp for it.

This covers Josh's registered phone, satellite wake results, the living-room
duplex broker and HA requests that reach Mentat. Justin's phone is excluded.
Shared speakers can capture anyone nearby during an interaction. Local HA
actions that bypass Mentat have no model history. The worker records partial
and final recognition, accepted questions and the text consumed for synthesis.
An interrupted synthesis may contain words nobody heard. Voice history excludes
conversation recordings, hidden reasoning, contextual prompts, credentials and tool bodies.
Spoken words and visible replies can themselves contain private information.
The diagnostic store is independent of memory and prompt construction.

### Wake clips

Each enrolled phone keeps a rolling three seconds in RAM. After a local
detection it sends that audio and the next 100 ms to /v1/wake/verify
in one authenticated request. On Ultraviolet, podman-mentat-wake uses
the satellite Kaldi and Parakeet models without network access. It needs
the same preloaded Voice Support image and models as the satellites.
Only a verified detection enters the election. Missing audio, a timeout
or an unavailable verifier leaves that phone silent. Manual calls still work.

For Josh's phone, wake.verification records accepted, rejected or
unavailable and the verification time. A rejected detection counts as a
loss in wake.result. The archive can include the pre-roll even for a
rejection. The extra 100 ms is used only for verification. Justin's phone
sends audio for verification but has no history entries or archived clips.

Home Assistant uses up to three seconds already sent by a satellite.
Only satellites use /v1/wake/claim and the optional /v1/wake/clip upload.
A verified satellite can upload even if another device won. Manual
activations submit no wake clips. Clips can include nearby voices or TV.

The private archive includes a wake.clip event with a matching claim UUID,
device, outcome, duration and base64 pcm16le (16 kHz mono). Normal history
output omits the audio field. Find an ID and extract a WAV privately with

```sh
sudo mentat-history --minutes 60 --session wake- | jq 'select(.event == "wake.clip")'
umask 077
sudo mentat-history --clip "$claim" > wake.wav
```

Use the complete claim UUID. For older clips pipe the decrypted JSONL from
the archive command below to `mentat-history --clip "$claim" --from-stdin`.
Missing or late uploads leave the decision intact. The archive shares the
same retention and access controls as other diagnostics. Delete extracted
WAV files after review.

Use turn.result for reported USD cost and aggregate token totals. A local
answer has zero model usage. Model invocation details overlap those totals.
Reported costs may differ from the subscription bill. Missing measurements
stay unknown. Speech metrics include audio durations and character counts.
With the living-room provider credential provisioned, a separate service
samples [ElevenLabs subscription usage](https://elevenlabs.io/docs/api-reference/user/subscription/get)
before a nonempty batch. Account snapshots cover other clients too.

Only the history service account and root can read the local SQLite log under
`/var/lib/mentat-history`. Voice services submit bounded events to a write-only
protocol and never wait for storage. A failed collector, overload or oversized
records can cause gaps. The collector limits the main database to 1 GiB and
prunes only successfully archived events after seven days. Investigate export
failures before the queue fills. Check `systemctl status mentat-history-export.timer`
and `journalctl -u mentat-history -u mentat-history-export`.

The persistent timer runs at 00:15, 06:15, 12:15 and 18:15 local time.
An empty run skips the NAS. Each gzip JSONL batch is encrypted to the
Ultraviolet host age identity before publication under
`/mnt/backups/mentat/voice/YYYY-MM-DD/` (UTC). Files are retained until
explicitly removed. Preserve the host age identity with system backups.
To inspect a specific file privately, pipe
`sudo -u mentat-history cat "$archive" | sudo age -d -i /etc/age/ultraviolet.agekey | gzip -dc`
with age available. A failed upload remains queued for the next run.

### Wake-only installations

A desktop can join the same verified wake election using its own registry
entry of kind phone with wakeOnly set to true. Never copy an existing phone
credential. This flag disables manual calls and the Android command channel.
The authenticated owner selects the account. Voice calls remain restricted
to the same shared capabilities as a verified phone wake. Before restoring
a daemon predating wakeOnly, remove that entry from the private registry
and stop its listener. Older builds reject the new configuration field.
