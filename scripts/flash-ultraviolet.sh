#!/usr/bin/env bash
# flash-ultraviolet.sh — installs ultraviolet onto the 2TB Crucial P310 NVMe
# (LUKS2 + btrfs impermanence + lanzaboote, hosts/ultraviolet/disko.nix)
# while it keeps serving from the old Transcend SATA drive, then cuts over
# in one short window.
#
# The P310 sits in the HX511's M-key slot, the Transcend in the B-key slot
# (or the P310 in a Thunderbolt NVMe enclosure: the by-id path is the same).
# disko mounts the target at /newroot via disko.rootMountPoint in disko.nix.
# Run from the root of the nix-config checkout on the ultraviolet-p310 branch,
# as root (sudo). Three stages:
#
#   (default)   Build, services keep running. Secure-erases the P310 (nvme
#               format --ses=1; it held gnomon's LUKS container), disko under
#               /newroot (not /mnt: nine NFS mounts live there), @root-blank,
#               sbctl keys, first rsync of every persisted path, then
#               nixos-install --no-bootloader with the persist dirs
#               bind-mounted so the install-time activation sees the real
#               /var/lib and /etc/age. No boot entry yet: an unplanned
#               reboot still lands on the Transcend.
#   --final     Cutover, at the console. Stops every non-essential service
#               and timer, final rsync --delete, installs the bootloader onto
#               the P310's ESP, adds its firmware entry BEHIND the Transcend
#               in BootOrder and sets BootNext to it. Reboot = one boot of the
#               new disk; another reboot = back on the Transcend.
#   --finish    On the new system, re-run until it says done. Makes the P310
#               first in BootOrder and drops the Transcend from it, enrolls
#               the sbctl keys when the firmware is in Setup Mode, and once
#               Secure Boot is on enrolls TPM2 (PCR 7).
#   --resume    Finish a build stage that stopped after the sbctl keys
#               (copy + nixos-install --no-bootloader); re-mounts if needed.
#   --dry-run   Preflight + disko's plan, nothing executed.
#
# Unattended driving: every prompt also takes input without a terminal. The
# "type ultraviolet" confirmations read stdin, and LUKS_PASSPHRASE_FILE (first
# line = the new disk's passphrase; keep it on tmpfs) replaces the passphrase
# prompts in the build stage, --final's re-open and --finish's TPM2 enrollment.
#
# Persisted paths come from the flake (btrfs-impermanence.persistDirectories
# and persistFiles), so this copies exactly what the new system binds back.
set -euo pipefail

HOST="ultraviolet"
FLAKE_ATTR=".#nixosConfigurations.${HOST}.config"
DISKO_FILE="hosts/${HOST}/disko.nix"
NEWROOT="/newroot"
MAPPER="cryptroot"

red()    { printf '\033[31m%s\033[0m\n' "$*" >&2; }
green()  { printf '\033[32m%s\033[0m\n' "$*"; }
yellow() { printf '\033[33m%s\033[0m\n' "$*"; }
bold()   { printf '\033[1m%s\033[0m\n' "$*"; }
log()    { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
abort()  { red "ABORT: $1"; exit 1; }

MODE="build"
case "${1:-}" in
  "") ;;
  --final) MODE="final" ;;
  --finish) MODE="finish" ;;
  --dry-run) MODE="dry-run" ;;
  --resume) MODE="resume" ;;
  -h|--help) sed -n '2,/^set -euo pipefail/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) abort "unknown argument: $1 (try --help)" ;;
esac

# ── Tooling ─────────────────────────────────────────────────────────────
NEEDED=(disko sbctl btrfs cryptsetup rsync nixos-install nvme jq efibootmgr git)
missing=()
for t in "${NEEDED[@]}"; do command -v "$t" >/dev/null 2>&1 || missing+=("$t"); done
if [ "${#missing[@]}" -gt 0 ]; then
  [ -z "${FLASH_ULTRAVIOLET_IN_SHELL:-}" ] || abort "still missing after nix shell: ${missing[*]}"
  yellow "Missing in PATH: ${missing[*]} — re-running under nix shell"
  exec env FLASH_ULTRAVIOLET_IN_SHELL=1 nix shell \
    nixpkgs#disko nixpkgs#sbctl nixpkgs#btrfs-progs nixpkgs#cryptsetup \
    nixpkgs#rsync nixpkgs#nixos-install-tools nixpkgs#nvme-cli nixpkgs#jq \
    nixpkgs#efibootmgr nixpkgs#git \
    --command bash "$(readlink -f "$0")" "$@"
fi

# ── Common preflight ────────────────────────────────────────────────────
[ -f flake.nix ] && [ -f "$DISKO_FILE" ] || abort "run from the nix-config checkout root"
[ "$(hostname)" = "$HOST" ] || abort "this runs ON $HOST (hostname is $(hostname))"
[ "$MODE" = dry-run ] || [ "$(id -u)" = 0 ] || abort "run with sudo"

TARGET="$(sed -n 's/.*device = "\(\/dev\/disk\/by-id\/[^"]*\)".*/\1/p' "$DISKO_FILE" | head -1)"
[ -n "$TARGET" ] || abort "could not read the device path from $DISKO_FILE"
[ -e "$TARGET" ] || abort "$TARGET does not exist. P310 not seated / not detected?"
TARGET_DEV="$(readlink -f "$TARGET")"
TARGET_ESP="${TARGET}-part1"
TARGET_ROOT="${TARGET}-part2"

nix_eval() { nix eval --json "${FLAKE_ATTR}.$1"; }
mapfile -t PERSIST_DIRS < <(nix_eval btrfs-impermanence.persistDirectories | jq -r '.[]')
mapfile -t PERSIST_FILES < <(nix_eval btrfs-impermanence.persistFiles | jq -r '.[]')
KEYFILE="$(nix_eval btrfs-impermanence.luks.passwordFile | jq -r .)"
[ "${#PERSIST_DIRS[@]}" -gt 0 ] || abort "no persistDirectories from the flake"
[ "${#PERSIST_FILES[@]}" -gt 0 ] || abort "no persistFiles from the flake"
[[ "$KEYFILE" == /run/* ]] || abort "luks.passwordFile ($KEYFILE) is not on tmpfs /run"
# disko --flake builds its scripts from disko.rootMountPoint and ignores
# --root-mountpoint; its destroy step runs `umount -R` on that root.
DISKO_ROOT="$(nix_eval disko.rootMountPoint | jq -r .)"
[ "$DISKO_ROOT" = "$NEWROOT" ] || abort "disko.rootMountPoint is $DISKO_ROOT, not $NEWROOT; set it in $DISKO_FILE"

# Disk the running system booted from.
root_disk() { echo "/dev/$(lsblk -no PKNAME "$(findmnt -no SOURCE /boot)")"; }

disk_in_use() {
  local name
  [ -n "$(lsblk -no MOUNTPOINTS "$1" | tr -d '[:space:]')" ] && return 0
  for name in $(lsblk -lno NAME "$1"); do
    [ -n "$(ls -A "/sys/class/block/$name/holders" 2>/dev/null)" ] && return 0
  done
  return 1
}

confirm() {
  local typed
  read -rp "Type '$HOST' to proceed: " typed
  [ "$typed" = "$HOST" ] || abort "not confirmed (got '$typed')"
}

# First line of $LUKS_PASSPHRASE_FILE, without its newline.
passphrase_from_file() {
  local pw=""
  [ -s "$LUKS_PASSPHRASE_FILE" ] || abort "LUKS_PASSPHRASE_FILE $LUKS_PASSPHRASE_FILE is missing or empty"
  [ "$(wc -l <"$LUKS_PASSPHRASE_FILE")" -le 1 ] || abort "LUKS_PASSPHRASE_FILE has more than one line"
  IFS= read -r pw <"$LUKS_PASSPHRASE_FILE" || true
  [ -n "$pw" ] || abort "LUKS_PASSPHRASE_FILE: first line is empty"
  printf '%s' "$pw"
}

# ── Persist-dir bind mounts for nixos-install's chroot ──────────────────
bind_persist() {
  local d
  for d in "${PERSIST_DIRS[@]}"; do
    mkdir -p "$NEWROOT$d" "$NEWROOT/persist$d"
    mountpoint -q "$NEWROOT$d" || mount --bind "$NEWROOT/persist$d" "$NEWROOT$d"
  done
}
unbind_persist() {
  local i d
  for ((i = ${#PERSIST_DIRS[@]} - 1; i >= 0; i--)); do
    d="${PERSIST_DIRS[$i]}"
    if mountpoint -q "$NEWROOT$d"; then umount -R "$NEWROOT$d"; fi
  done
}

# ── Data copy ───────────────────────────────────────────────────────────
# rsync exit 24 = source files vanished mid-copy: expected while services
# and sessions run (and still possible in --final: user sessions stay up).
# Every other non-zero exit stops the script.
rs() {
  local rc=0
  rsync "$@" || rc=$?
  if [ "$rc" = 24 ]; then
    yellow "rsync: some source files vanished during the copy (expected on a live system)"
    return 0
  fi
  return "$rc"
}

# -x keeps rsync on the root filesystem: it skips rpc_pipefs under
# /var/lib/nfs and running containers' overlay mounts. /var/lib/sbctl only
# exists on the target (staged keys), so it is excluded, which also
# protects it from --delete.
copy_data() {
  local del=("$@") d f extra
  mountpoint -q "$NEWROOT/persist" || abort "$NEWROOT/persist is not mounted"
  mountpoint -q "$NEWROOT/home" || abort "$NEWROOT/home is not mounted"
  for d in "${PERSIST_DIRS[@]}"; do
    [ -d "$d" ] || { yellow "skip $d (absent on this system)"; continue; }
    mountpoint -q "$NEWROOT$d" && abort "$NEWROOT$d is bind-mounted; refusing to copy through it"
    extra=()
    [ "$d" = /var/lib ] && extra=(--exclude=/sbctl/)
    log "rsync $d -> $NEWROOT/persist$d"
    mkdir -p "$NEWROOT/persist$d"
    rs -aHAX -x --numeric-ids --info=progress2 "${del[@]}" "${extra[@]}" "$d/" "$NEWROOT/persist$d/"
  done
  log "rsync /home -> $NEWROOT/home"
  rs -aHAX -x --numeric-ids --info=progress2 "${del[@]}" /home/ "$NEWROOT/home/"
  log "rsync /var/log -> $NEWROOT/var/log"
  rs -aHAX -x --numeric-ids "${del[@]}" /var/log/ "$NEWROOT/var/log/"
  log "persisted files"
  for f in "${PERSIST_FILES[@]}"; do
    [ -e "$f" ] || { yellow "skip $f (absent on this system)"; continue; }
    mkdir -p "$(dirname "$NEWROOT/persist$f")"
    cp -a --remove-destination "$f" "$NEWROOT/persist$f"
    echo "  $f"
  done
}

# Mount the target under $NEWROOT if a reboot happened since the build.
ensure_mounted() {
  if mountpoint -q "$NEWROOT"; then return 0; fi
  log "Mounting $TARGET under $NEWROOT (LUKS passphrase for the new disk)"
  if ! cryptsetup status "$MAPPER" >/dev/null 2>&1; then
    if [ -n "${LUKS_PASSPHRASE_FILE:-}" ]; then
      # stdin without --key-file: the newline ends it, as at the boot prompt.
      printf '%s\n' "$(passphrase_from_file)" | cryptsetup open --allow-discards "$TARGET_ROOT" "$MAPPER"
    else
      cryptsetup open --allow-discards "$TARGET_ROOT" "$MAPPER"
    fi
  fi
  disko --mode mount --flake ".#${HOST}"
  mountpoint -q "$NEWROOT/persist" || abort "disko mount did not bring up $NEWROOT/persist"
}

# Firmware entries whose device path names a given partition GUID, the
# systemd-boot one first: the firmware also keeps its own fallback-path entry
# (EFI Hard Drive ...) for a disk, and refreshes it when the ESP changes.
entries_for_partuuid() {
  efibootmgr -v | awk -v u="$1" '
    tolower($0) ~ "gpt," u {
      n = substr($1, 5, 4)
      if (tolower($0) ~ /systemd-bootx64/) sd = sd n "\n"; else other = other n "\n"
    }
    END { printf "%s%s", sd, other }'
}

# Second half of the build stage: first copy, then nixos-install without a
# bootloader, persist dirs bind-mounted so the install-time activation sees
# the real /var/lib and /etc/age. Shared by the build stage and --resume.
build_tail() {
  copy_data

  log "nixos-install (no bootloader yet) with persist dirs bind-mounted"
  trap 'unbind_persist' EXIT
  bind_persist
  nixos-install --flake ".#${HOST}" --root "$NEWROOT" --no-root-passwd --no-channel-copy --no-bootloader
  unbind_persist
  trap - EXIT

  green "
═══════════════════════════════════════════════════════════════════════
  Built: $HOST on $TARGET (mounted at $NEWROOT; no boot entry yet)
═══════════════════════════════════════════════════════════════════════

Services are still running from the Transcend. When ready to cut over
(monitor + keyboard attached):

  sudo ./scripts/flash-ultraviolet.sh --final

Safe to leave it here for a while, and to reboot: --final re-mounts.
"
  exit 0
}

# ═══ dry-run / build ════════════════════════════════════════════════════
if [ "$MODE" = dry-run ] || [ "$MODE" = build ]; then
  [ "$(root_disk)" != "$TARGET_DEV" ] || abort "$TARGET_DEV IS the running system's boot disk"
  disk_in_use "$TARGET_DEV" && abort "$TARGET_DEV has mounted or open partitions"
  [ -e "/dev/mapper/$MAPPER" ] && abort "/dev/mapper/$MAPPER exists (earlier run?). Inspect, then: cryptsetup close $MAPPER"
  mountpoint -q "$NEWROOT" && abort "$NEWROOT is already mounted (earlier run?)"
  if ! git -c safe.directory='*' diff --quiet HEAD -- "$DISKO_FILE"; then
    abort "$DISKO_FILE has uncommitted changes; commit it first (flakes only see committed/staged files)"
  fi

  bold "ultraviolet -> P310 — preflight"
  echo "Target:  $TARGET -> $TARGET_DEV"
  echo "Running: $(findmnt -no SOURCE /) on $(root_disk) (not touched)"
  echo "Persist dirs:  ${PERSIST_DIRS[*]}"
  echo "Persist files: ${PERSIST_FILES[*]}"
  lsblk -o NAME,MODEL,SERIAL,SIZE,TYPE,MOUNTPOINTS
  echo

  if [ "$MODE" = dry-run ]; then
    log "disko --dry-run (prints the partitioning script, runs nothing)"
    disko --mode destroy,format,mount --dry-run --flake ".#${HOST}"
    green "Dry run complete."
    exit 0
  fi

  [ -e /var/lib/sbctl/keys ] && abort "/var/lib/sbctl/keys exists on the running system; refusing to overwrite"

  bold "About to SECURE-ERASE $TARGET and install $HOST onto it."
  yellow "The running system on $(root_disk) is not touched."
  confirm

  # Passphrase straight to tmpfs, no trailing newline (disko hands the file to
  # cryptsetup as --key-file, which keeps every byte); removed as soon as disko
  # has used it.
  if [ -n "${LUKS_PASSPHRASE_FILE:-}" ]; then
    (umask 077; passphrase_from_file >"$KEYFILE") || abort "no passphrase set"
  else
    (
      umask 077
      read -rsp "New LUKS passphrase for $HOST: " p1; echo
      read -rsp "Again: " p2; echo
      [ -n "$p1" ] && [ "$p1" = "$p2" ] || { red "passphrases empty or different"; exit 1; }
      printf '%s' "$p1" >"$KEYFILE"
    ) || abort "no passphrase set"
  fi
  trap 'rm -f "$KEYFILE"' EXIT

  log "nvme format --ses=1 (user-data erase: gnomon's old LUKS container goes)"
  cur_lbaf=$(( $(nvme id-ns -o json "$TARGET_DEV" | jq '.flbas') & 15 ))
  nvme format "$TARGET_DEV" --lbaf="$cur_lbaf" --ses=1 --force
  udevadm settle || true

  log "disko -> $NEWROOT"
  disko --mode destroy,format,mount --yes-wipe-all-disks --flake ".#${HOST}"
  rm -f "$KEYFILE"
  mountpoint -q "$NEWROOT/persist" || abort "disko finished but $NEWROOT/persist is not mounted"
  grep -q 'sector: 4096 \[bytes\]' <<<"$(cryptsetup luksDump "$TARGET_ROOT")" || abort "LUKS did not come out at 4096-byte sectors"
  if [ -n "${LUKS_PASSPHRASE_FILE:-}" ]; then
    printf '%s\n' "$(passphrase_from_file)" | cryptsetup open --test-passphrase "$TARGET_ROOT" \
      || abort "the new LUKS container does not open with the passphrase as typed at boot"
    green "Passphrase verified the way the boot prompt will read it."
  fi

  log "@root-blank snapshot"
  TOP="$(mktemp -d /run/btrfs-top.XXXXXX)"
  mount -t btrfs -o subvol=/ "/dev/mapper/$MAPPER" "$TOP"
  btrfs subvolume snapshot -r "$TOP/@root" "$TOP/@root-blank"
  umount "$TOP"; rmdir "$TOP"

  log "sbctl keys -> $NEWROOT/persist/var/lib/sbctl"
  sbctl create-keys
  mkdir -p "$NEWROOT/persist/var/lib/sbctl"
  cp -a /var/lib/sbctl/. "$NEWROOT/persist/var/lib/sbctl/"
  SBSTASH="/root/sbctl-generated-for-p310-$(date +%Y%m%d-%H%M%S)"
  mv /var/lib/sbctl "$SBSTASH"
  yellow "sbctl keys moved off the running system to $SBSTASH (the copy is on the P310)"

  rm -f "$KEYFILE"
  trap - EXIT
  build_tail
fi

# ═══ resume (finish a build stage that stopped after the sbctl keys) ════
if [ "$MODE" = resume ]; then
  [ "$(root_disk)" != "$TARGET_DEV" ] || abort "running from $TARGET_DEV; nothing to resume"
  ensure_mounted
  [ -d "$NEWROOT/persist/var/lib/sbctl/keys" ] || abort "no staged sbctl keys on the target; run the full build stage instead"
  TOP="$(mktemp -d /run/btrfs-top.XXXXXX)"
  mount -t btrfs -o subvol=/ "/dev/mapper/$MAPPER" "$TOP"
  grep -q ' path @root-blank$' <<<"$(btrfs subvolume list "$TOP")" || { umount "$TOP"; abort "@root-blank missing; run the full build stage instead"; }
  umount "$TOP"; rmdir "$TOP"
  build_tail
fi

# ═══ final ══════════════════════════════════════════════════════════════
if [ "$MODE" = final ]; then
  [ "$(root_disk)" != "$TARGET_DEV" ] || abort "already running from $TARGET_DEV; use --finish"
  ensure_mounted
  [ -d "$NEWROOT/persist/var/lib/sbctl/keys" ] || abort "no staged sbctl keys on the target; did the build stage finish?"

  bold "Cutover: stop services, final sync, bootloader, one-shot boot of the P310."
  confirm

  KEEP_RE='^(systemd-.*|dbus.*|getty@.*|serial-getty@.*|autovt@.*|console-getty.*|sshd.*|user@.*|user-runtime-dir@.*|nix-daemon.*|polkit.*|nscd.*|kmod-static-nodes.*|dhcpcd.*|firewall.*|nftables.*|flash-ultraviolet.*)\.(service|socket)$'
  STOPPED="/root/flash-ultraviolet-stopped-$(date +%Y%m%d-%H%M%S).txt"
  {
    systemctl list-units --type=timer --state=active --no-legend --plain | awk '{print $1}'
    systemctl list-units --type=service,socket --state=active --no-legend --plain | awk '{print $1}' | grep -Ev "$KEEP_RE"
  } >"$STOPPED"
  log "Stopping $(wc -l <"$STOPPED") timers/services/sockets (list: $STOPPED)"
  xargs -r systemctl stop <"$STOPPED" || yellow "some units did not stop cleanly; check: systemctl list-units --state=active"
  systemctl list-units --type=service --state=running --no-legend --plain | awk '{print $1}'

  copy_data --delete

  log "Bootloader onto the P310's ESP (nixos-install again; the closure is already built)"
  ORDER_BEFORE="$(efibootmgr | sed -n 's/^BootOrder: //p')"
  trap 'unbind_persist' EXIT
  bind_persist
  nixos-install --flake ".#${HOST}" --root "$NEWROOT" --no-root-passwd --no-channel-copy
  unbind_persist
  trap - EXIT

  log "Firmware boot entry: behind the Transcend, BootNext once"
  ESP_UUID="$(lsblk -dno PARTUUID "$TARGET_ESP" | tr '[:upper:]' '[:lower:]')"
  NEW_ENTRY="$(entries_for_partuuid "$ESP_UUID" | head -1)"
  if [ -z "$NEW_ENTRY" ]; then
    efibootmgr --create --disk "$TARGET_DEV" --part 1 --label "$HOST P310" \
      --loader '\EFI\systemd\systemd-bootx64.efi' >/dev/null
    NEW_ENTRY="$(entries_for_partuuid "$ESP_UUID" | head -1)"
  fi
  [ -n "$NEW_ENTRY" ] || abort "no firmware entry for the P310's ESP"
  OTHERS="$(tr ',' '\n' <<<"$ORDER_BEFORE" | { grep -vx "$NEW_ENTRY" || true; } | paste -sd, -)"
  efibootmgr -o "${OTHERS:+$OTHERS,}$NEW_ENTRY" >/dev/null
  efibootmgr -n "$NEW_ENTRY" >/dev/null
  efibootmgr

  umount -R "$NEWROOT"
  cryptsetup close "$MAPPER"

  green "
═══════════════════════════════════════════════════════════════════════
  Cutover ready. BootNext = $NEW_ENTRY (the P310), once.
═══════════════════════════════════════════════════════════════════════

  1. systemctl reboot. Type the P310's LUKS passphrase at the console.
  2. Check: systemctl --failed; tailscale status; hass, jellyfin, *arr,
     postgres, atticd; ssh host key unchanged from another host.
  3. sudo ./scripts/flash-ultraviolet.sh --finish   (repeat until done)

If the new system is wrong: reboot. The Transcend is still first in
BootOrder and boots with its services restarting normally. Its state is
only current until the P310 has run services of its own.
"
  exit 0
fi

# ═══ finish (on the new system) ═════════════════════════════════════════
[ "$(root_disk)" = "$TARGET_DEV" ] || abort "not booted from $TARGET_DEV; --finish runs on the new system"
ESP_UUID="$(lsblk -dno PARTUUID "$TARGET_ESP" | tr '[:upper:]' '[:lower:]')"
NEW_ENTRY="$(entries_for_partuuid "$ESP_UUID" | head -1)"
[ -n "$NEW_ENTRY" ] || abort "no firmware entry for $TARGET_ESP"

log "BootOrder: P310 first, Transcend out"
OLD_ESP="$(blkid -L UV-EFI 2>/dev/null || true)"
DROP=""
if [ -n "$OLD_ESP" ]; then
  DROP="$(entries_for_partuuid "$(lsblk -dno PARTUUID "$OLD_ESP" | tr '[:upper:]' '[:lower:]')")"
fi
ORDER="$(efibootmgr | sed -n 's/^BootOrder: //p' | tr ',' '\n' | { grep -vx "$NEW_ENTRY" || true; } | { grep -vxF "${DROP:-__none__}" || true; } | paste -sd, -)"
efibootmgr -o "${NEW_ENTRY}${ORDER:+,$ORDER}" >/dev/null
efibootmgr

log "Secure Boot"
SB_STATUS="$(sbctl status)"
echo "$SB_STATUS"
if grep -q 'Setup Mode:.*Enabled' <<<"$SB_STATUS"; then
  log "Firmware is in Setup Mode: enrolling the sbctl keys (+ Microsoft's)"
  sbctl enroll-keys --microsoft
  green "
Keys enrolled. Reboot into firmware setup, turn Secure Boot ON, boot, then
run --finish again for the TPM2 enrollment."
  exit 0
fi
if ! grep -q 'Secure Boot: enabled' <<<"$(bootctl status 2>/dev/null || true)"; then
  yellow "
Secure Boot is off and the firmware is not in Setup Mode. In firmware
setup, clear the Secure Boot keys / 'Reset to Setup Mode' (leave Secure
Boot itself off), boot, then run --finish again."
  exit 0
fi

PART="$(readlink -f "$TARGET_ROOT")"
if grep -q 'systemd-tpm2' <<<"$(cryptsetup luksDump "$PART")"; then
  green "TPM2 already enrolled."
else
  log "TPM2 enrollment, PCR 7 (asks for the LUKS passphrase)"
  if [ -n "${LUKS_PASSPHRASE_FILE:-}" ]; then
    PASSWORD="$(passphrase_from_file)" systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=7 "$PART"
  else
    systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=7 "$PART"
  fi
fi
systemd-cryptenroll "$PART"

green "
═══════════════════════════════════════════════════════════════════════
  Done: P310 boots first, Secure Boot on, TPM2 enrolled.
═══════════════════════════════════════════════════════════════════════

  1. Reboot once to confirm the unattended unlock.
  2. Merge ultraviolet-p310 into main; 'update' once (lanzaboote signs
     the new generation with the persisted keys).
  3. The Transcend still holds the agekey, host keys and all service
     state in plaintext, and is no longer in BootOrder. When you're
     satisfied, ATA secure-erase it (hdparm --security-erase) and pull it.
"
