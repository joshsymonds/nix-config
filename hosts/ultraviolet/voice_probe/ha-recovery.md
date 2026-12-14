# One attended living-room session on ultraviolet

The installed build, HA owner, microphone overlap, residual playback and
audible cutoff remain unknown until checked in the room. Arrange a maintenance
window for two HA restarts. Have a second operator at the physical mute switch.
Do not run during a call, alarm, announcement, timer, music or other Assist
activity. Check other alarm sources manually. Keep the unit muted during
startup and shutdown. Never use this procedure as a boot job or on a second
HA process alongside the service.

## Prepare the isolated verifier

On ultraviolet use the reviewed checkout, the already loaded pinned image and
the existing local model cache. Run the following in a dedicated foreground
terminal from the repo root. Stop on any failed check. Keep the normal service
on 10900 and its debug settings unchanged. Do not mount its data directory.

```sh
set -eu
image=$(nix eval --raw .#voice-support-image.imageRef)
test "$image" = localhost/voice-support:e8529c5-46be8771d29c
test "$(findmnt -n -o FSTYPE -T /run)" = tmpfs
sudo mkdir -m 0750 /run/voice-probe
sudo chgrp hass /run/voice-probe
sudo podman run --rm --pull=never --network=none --read-only --no-healthcheck \
  --security-opt=no-new-privileges --log-driver=none --ulimit core=0:0 \
  --tmpfs /tmp:rw,nosuid,nodev,size=512m,mode=1777 -e TMPDIR=/tmp \
  -e PROBE_IMAGE="$image" -e HA_GID="$(id -g hass)" \
  -v /run/voice-probe:/run/voice-probe:rw \
  -v /var/lib/voice-support/models:/models:ro \
  -v "$PWD/hosts/ultraviolet/voice_probe/ha_runtime.py:/probe.py:ro" \
  --entrypoint /usr/src/.venv/bin/python3 "$image" -B -c \
  'exec(compile(open("/probe.py").read(), "/probe.py", "exec"))'
```

Wait for the root-owned socket `/run/voice-probe/verify`. The worker imports
the patched Kaldi and CTC implementation directly. Its work tree and Kaldi's
temporary WAV files use tmpfs. There is no debug recorder, application server,
model download or persistent audio mount. The worker checks mounts and network
isolation before listening. HA checks the socket, peer UID and pinned readiness
message before sending a fixed 1800 ms window. A failed check means hold.
No fallback to the recording service is permitted.

## Load and operate

In another attended terminal on ultraviolet check that the running service
matches the pinned package and uses `--config /var/lib/hass`. Use the same
service environment. The example expects a reviewed local controller module
`trial.py` in a directory readable by hass, with a synchronous `run(session)`
callable. Supply its absolute directory as `controller_dir`. The controller
runs as hass and must be trusted. It must wait for the room operator's go
signal before preflight. It must leave stdin to the stop handler. Do not load
the hook if there is no such controller.

```sh
set -eu
: "${controller_dir:?path to reviewed attended controller}"
ha=$(nix build --no-link --print-out-paths .#nixosConfigurations.ultraviolet.config.services.home-assistant.package)
wrapper=$ha/bin/.hass-wrapped
systemctl show home-assistant -p ExecStart --value | grep -F "$ha/bin/hass"
p=$(nix eval --raw .#nixosConfigurations.ultraviolet.config.systemd.services.home-assistant.environment.PYTHONPATH)
path=$(nix eval --raw .#nixosConfigurations.ultraviolet.config.systemd.services.home-assistant.environment.PATH)
sudo test -S /run/voice-probe/verify
sudo cp -R hosts/ultraviolet/voice_probe /run/voice-probe/
{ head -3 "$wrapper"; cat <<'PY'
from voice_probe.ha_hook import attended
from trial import run
sys.exit(attended(run))
PY
} | sudo tee /run/voice-probe/foreground.py >/dev/null
sudo systemctl stop home-assistant
trap 'sudo systemctl start home-assistant' EXIT
sudo -u hass env HOME=/var/lib/hass PATH="$path" PYTHONPATH="$p:$controller_dir" \
  "$(head -1 "$wrapper" | cut -c3-)" -B /run/voice-probe/foreground.py --config /var/lib/hass
```

Type `living-room` only with an operator present. Wait for HA to finish
starting and for the Enter-to-stop prompt. HA's ESPHome component first
subscribes, then negotiates wake audio after retrieving the configuration.
The hook supplies callbacks during HA's own pre-roll subscription. It never
subscribes itself. A configuration read with active Hey Google checks the
connection because ESPHome returns empty configuration to a non-owner.
Reconnection or changed ownership requires a new attended load.

With the room clear, the operator may unmute and signal the controller.
Use the shared HASession methods with absolute monotonic nanoseconds from
this host. Call inspect and check against EXPECTED. Call admit with a new
attempt UUID and say only Hey Google after arming. Missing phrase, follow-up,
short pre-roll, timeout or missing explicit verification cannot authorize.
Only the processed 16 kHz mono microphone goes to the probe after acceptance.
STT_START is the firmware LED event. No Assist pipeline runs for the attempt.

Supply only operator-selected local prerecorded mono signed 16-bit little
endian PCM at 16, 24 or 48 kHz, at most ten seconds. Use play_local with a
fresh response UUID. Pass microphone frames and the local reference directly
to LocalDetector.observe. On trigger call stop with that response UUID.
Discard samples immediately. The existing ESPHome HTTP proxy serves one
peer-bound random FLAC URL. Stop revokes that URL and closes only that
transfer. No blanket player or announcement STOP is safe here. The sink
may drain queued audio. Progress bounds run from zero to the whole reply
after transmission starts. Record actual audible cutoff separately.

## Stop, recovery and unload

Press **Enter** in the foreground HA terminal to revoke the lease, including
while the controller is blocked. If anything is unexpected, **physically mute
and hold**. Do not send another command or change a timer, alarm or volume.
The HA loop independently expires admission within 30 seconds, a candidate
within 1.85 seconds and an admitted session within 15 seconds. Disconnect,
controller exit and errors also revoke it. The hook clears only probe buffers and
ends the claimed voice run. After abort or verified handback, it ignores
late audio and stop callbacks until a fresh ordinary start on the original
subscription. HA then receives the start with wake pre-roll and subsequent
audio and stop callbacks. The selected pipeline and wake words stay unchanged.
Inspection requires an empty HA queue. Cleanup never drains it to allow
another probe.

Normally call cleanup in finally with time for a handback wake. Wait for
the handback prompt and idle media, then say only a fresh Hey Google.
The same HA subscription must receive and locally verify a new window.
This checks the owner and wake path without executing an intent. Require
all recovery flags and operator confirmation of silence and idle state.
On MUTE AND HOLD, lost terminal, missed deadline, hung HA or any uncertain
result, keep physical mute on. Never infer silence from HTTP completion.
If HA itself hangs, terminate only the foreground instance from a second
terminal after checking its PID. Verify it has exited before restarting
the original service. Keep mute on until a new attended check succeeds.

After handback mute for shutdown, exit foreground HA with Ctrl-C and let the
shell exit to restart the service. Confirm with `systemctl is-active
home-assistant`. If the shell was lost, first check there is no foreground
instance, then run `sudo systemctl start home-assistant`. Stop the disposable
verifier with Ctrl-C. Remove only this session's files in /run/voice-probe
and the directory. The installed wrapper and HA configuration were untouched.
Confirm normal ownership and the original mute state with the operator.

For offline evidence run `bash tests/voice/duplex-ha-check`. The redacted
protobuf messages were serialized offline using the pinned aioesphomeapi
library and the generated firmware fields. They are not a hardware capture.
