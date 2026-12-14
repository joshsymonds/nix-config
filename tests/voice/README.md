# Living room voice checks

The device detects a candidate. Voice Support checks Kaldi's verdict first.
Only an accepted Hey Google with a competitor margin above 0.01 needs
Parakeet as well. Its score must be at most 0.70 on the 1,500 ms before
detection plus 100 ms after it. The CTC score uses the original detection
time even if Kaldi retries. The command still starts at Kaldi's boundary.

Home Assistant requires an explicit `hey_google_verified: true` from the
patched container before calling STT for Hey Google. With an old container
or a missing verdict it stays silent. The firmware waits for STT start
before showing the listening animation. It also clears the wake phrase
after acceptance so a follow-up stays a follow-up.

## Offline checks

Run from the repository root on ultraviolet. Load the new image from
Vermissian with `nix run .#voice-support-image -- load ultraviolet` first.
The following runs an isolated copy with no network, no HA connection and
read-only access to the local model and debug clips. Omit both mounts to
run just the synthetic checks. The verifier tests inject timeout and error
responses deliberately.

```sh
image=$(nix eval --raw .#voice-support-image.imageRef)
sudo podman run --rm --pull=never --network=none -i \
  --entrypoint /usr/src/.venv/bin/python3 \
  -v /var/lib/voice-support/models:/models:ro \
  -v /var/lib/voice-support/wake_debug/recordings:/clips:ro \
  "$image" -B - < tests/voice/verifier.py
```

Test the patched Assist pipeline with a mock STT provider, then check media
sentences and routing with simulated players. Use the Python
interpreter and import path from the Nix wrapper.

```sh
ha=$(nix build --no-link --print-out-paths .#nixosConfigurations.ultraviolet.config.services.home-assistant.package)
wrapper="$ha/bin/.hass-wrapped"
{ head -3 "$wrapper"; cat tests/voice/home_assistant.py; } | "$(head -1 "$wrapper" | cut -c3-)" -
{ head -3 "$wrapper"; cat tests/voice/media.py; } | "$(head -1 "$wrapper" | cut -c3-)" -
```

## Room trial

Switch ultraviolet with the matching image loaded, then install the firmware
from Vermissian with `nix run .#voice-pe-firmware -- install 172.31.0.83`
when the unit is online. Verify the button, a spoken command, and a follow-up
in a quiet room. Try normal commands from the couch with TV sound. Check
that a rejected detection produces no listening animation or reply. Count
missed requests separately from unwanted STT calls and replies. A recording
of the actual wake phrase played by the TV can pass both checks.

If false accepts recur, unplug or mute the satellite and review the local
verdict and CTC score. Rolling back the HA patch removes the requirement
for a verified result. For a rollback, keep the satellite muted until HA,
the image and the firmware are on compatible versions.
