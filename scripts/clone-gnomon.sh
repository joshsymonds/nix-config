#!/usr/bin/env bash
# clone-gnomon.sh — moves gnomon from its 2TB Crucial P310 onto a new NVMe
# (the 4TB SanDisk Optimus GX PRO 8100) by cloning the decrypted btrfs
# filesystem block-for-block into a fresh LUKS2 container.
#
# Why a clone rather than disko + nixos-install + rsync (flash-vermissian.sh)
# or `btrfs replace`: the clone carries every subvolume (@root-blank
# included), the sbctl Secure Boot keys, the host identity and all data
# exactly, needs no Nix config change, and leaves the P310 untouched as a
# complete fallback until the scrub on the new drive passes. `btrfs replace`
# would wipe the P310's superblock as it finished.
#
# The new LUKS2 container uses 4096-byte encryption sectors (the P310's has
# 512), and the drive is switched to a 4K LBA format first if it offers one.
# btrfs is already sectorsize 4096 / nodesize 16K, so it carries over as-is.
#
# Stages, each run as root from the nix-config checkout root:
#
#   1. prep  <new-disk>   On running gnomon, new drive seated in a chipset M.2
#                         slot (M2B_SB) beside the P310. 4K LBA format,
#                         GPT with TEMPORARY partlabels, ESP, LUKS2 (asks for
#                         the passphrase), age-encrypted identity backup
#                         copied to ultraviolet.
#      backup             Re-run just prep's identity backup.
#   2. clone <new-disk>   From a NixOS live USB (Secure Boot off). Opens the
#                         P310 read-only, dd's the decrypted filesystem onto
#                         the new container, grows it, scrubs it, copies the
#                         ESP, renames the partlabels to disk-main-*, adds a
#                         firmware boot entry.
#   3. enroll             On gnomon booted from the new drive (P310 removed,
#                         Secure Boot on). Enrolls both YubiKeys (FIDO2) and
#                         TPM2 (PCR 7), trims the space dd filled.
#
# <new-disk> is the new drive's /dev/disk/by-id/nvme-... path (no -partN).
# Passphrases come from the terminal, or from the first line of a file when
# set (keep those files on tmpfs): $LUKS_PASSPHRASE_FILE for the new drive
# (prep, clone), $OLD_LUKS_PASSPHRASE_FILE for the P310 (clone).
# Find it after seating the drive with: ls -l /dev/disk/by-id/ | grep nvme
#
# Partition labels: gnomon's config finds its LUKS partition and ESP by GPT
# partlabel (disk-main-root, disk-main-ESP), and disko formats through the
# same paths. The new drive carries gnomon-new-* labels until the clone is
# done, so nothing can resolve to the wrong disk while both are present. The
# P310 is never written to. After `clone` renames the labels, both drives
# carry disk-main-*: the P310 must be pulled before the next boot.
set -euo pipefail

OLD_DISK="/dev/disk/by-id/nvme-CT2000P310SSD8_25405384C3D7"
OLD_ESP_PART="${OLD_DISK}-part1"
OLD_ROOT_PART="${OLD_DISK}-part2"
TMP_ESP_LABEL="gnomon-new-ESP"
TMP_ROOT_LABEL="gnomon-new-root"
FINAL_ESP_LABEL="disk-main-ESP"
FINAL_ROOT_LABEL="disk-main-root"
LUKS_SECTOR=4096
# The SanDisk is 4TB; anything smaller is the wrong disk.
MIN_NEW_BYTES=3500000000000
# Identity backup lands here on ultraviolet (prepare-host-kit.sh's stash dir).
BACKUP_HOST="ultraviolet"
BACKUP_DIR=".local/share/host-kits/gnomon"

red()    { printf '\033[31m%s\033[0m\n' "$*" >&2; }
green()  { printf '\033[32m%s\033[0m\n' "$*"; }
yellow() { printf '\033[33m%s\033[0m\n' "$*"; }
bold()   { printf '\033[1m%s\033[0m\n' "$*"; }
log()    { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
abort()  { red "ABORT: $1"; exit 1; }

usage() {
  sed -n '2,/^set -euo pipefail/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

# ── Tooling: re-exec under nix shell if anything is missing ─────────────
# The live ISO and gnomon's running system both lack most of these.
NEEDED=(nvme cryptsetup btrfs sgdisk partprobe mkfs.vfat efibootmgr rsync jq age blockdev lsblk findmnt)
ensure_tools() {
  local missing=() t
  for t in "${NEEDED[@]}"; do command -v "$t" >/dev/null 2>&1 || missing+=("$t"); done
  [ "${#missing[@]}" -eq 0 ] && return 0
  [ -z "${CLONE_GNOMON_IN_SHELL:-}" ] || abort "still missing after nix shell: ${missing[*]}"
  yellow "Missing in PATH: ${missing[*]} — re-running under nix shell"
  exec env CLONE_GNOMON_IN_SHELL=1 nix --extra-experimental-features 'nix-command flakes' shell \
    nixpkgs#nvme-cli nixpkgs#cryptsetup nixpkgs#btrfs-progs nixpkgs#gptfdisk \
    nixpkgs#parted nixpkgs#dosfstools nixpkgs#efibootmgr nixpkgs#rsync \
    nixpkgs#jq nixpkgs#age nixpkgs#util-linux \
    --command bash "$(readlink -f "$0")" "$@"
}

require_root() { [ "$(id -u)" = 0 ] || abort "run as root (sudo $0 ...)"; }

confirm() {
  local typed
  read -rp "Type 'gnomon' to proceed: " typed
  [ "$typed" = "gnomon" ] || abort "not confirmed (got '$typed')"
}

# Resolve and sanity-check the new disk argument. Sets NEW_DISK, NEW_DEV,
# NEW_ESP_PART, NEW_ROOT_PART.
resolve_new_disk() {
  NEW_DISK="${1:-}"
  [ -n "$NEW_DISK" ] || abort "missing <new-disk> (/dev/disk/by-id/nvme-...)"
  [[ "$NEW_DISK" =~ ^/dev/disk/by-id/nvme-[^/]+$ ]] || abort "$NEW_DISK is not a /dev/disk/by-id/nvme-... path"
  [[ "$NEW_DISK" =~ -part[0-9]+$ ]] && abort "$NEW_DISK is a partition; pass the whole disk"
  [ "$NEW_DISK" != "$OLD_DISK" ] || abort "<new-disk> is the P310"
  [ -e "$NEW_DISK" ] || abort "$NEW_DISK does not exist (drive not seated, or wrong path)"
  NEW_DEV="$(readlink -f "$NEW_DISK")"
  if [ -e "$OLD_DISK" ] && [ "$(readlink -f "$OLD_DISK")" = "$NEW_DEV" ]; then
    abort "$NEW_DISK resolves to the same device as the P310"
  fi
  local bytes
  bytes="$(blockdev --getsize64 "$NEW_DEV")"
  [ "$bytes" -ge "$MIN_NEW_BYTES" ] || abort "$NEW_DEV is only $bytes bytes; expected the 4TB drive"
  NEW_ESP_PART="${NEW_DISK}-part1"
  NEW_ROOT_PART="${NEW_DISK}-part2"
}

# True if any partition of the disk is mounted or held (e.g. open LUKS).
disk_in_use() {
  local dev="$1" name
  [ -n "$(lsblk -no MOUNTPOINTS "$dev" | tr -d '[:space:]')" ] && return 0
  for name in $(lsblk -lno NAME "$dev"); do
    [ -n "$(ls -A "/sys/class/block/$name/holders" 2>/dev/null)" ] && return 0
  done
  return 1
}

partlabel_of() { lsblk -dno PARTLABEL "$1" 2>/dev/null; }

wait_for() {
  local i
  for i in $(seq 1 20); do
    [ -e "$1" ] && return 0
    udevadm settle 2>/dev/null || true
    sleep 0.5
  done
  return 1
}

# Print the passphrase held on the first (only) line of a file, newline-
# terminated. Fed to cryptsetup on stdin with no --key-file, the newline ends
# it exactly as it ends a passphrase typed at the boot prompt.
passphrase_from_file() {
  local f="$1" pw=""
  [ -s "$f" ] || abort "passphrase file $f is missing or empty"
  [ "$(wc -l <"$f")" -le 1 ] || abort "passphrase file $f has more than one line"
  IFS= read -r pw <"$f" || true
  [ -n "$pw" ] || abort "passphrase file $f: first line is empty"
  printf '%s\n' "$pw"
}

# Host keys, agekey, machine-id and sbctl keys as an age-encrypted tarball
# (recipients: the user keys in secrets/keys.nix), streamed to ultraviolet
# over ssh as the invoking user. No plaintext and no temp file on disk:
# a root write into a user-owned /tmp file is refused (protected_regular).
identity_backup() {
  [ -n "${SUDO_USER:-}" ] || abort "run via sudo from your user account (the backup is copied with your ssh key)"
  log "Identity backup (host keys, agekey, machine-id, sbctl keys) -> ${BACKUP_HOST}:~/${BACKUP_DIR}/"
  local recipients=() r dest
  while IFS= read -r r; do recipients+=(-r "$r"); done \
    < <(sudo -u "$SUDO_USER" nix eval --json --file secrets/keys.nix joshsymonds | jq -r '.[]')
  [ "${#recipients[@]}" -gt 0 ] || abort "no age recipients from secrets/keys.nix"
  dest="${BACKUP_DIR}/gnomon-identity-$(date +%Y%m%d-%H%M%S).tar.age"
  tar -C /persist -cf - etc/ssh etc/age etc/machine-id var/lib/sbctl \
    | age "${recipients[@]}" \
    | sudo -u "$SUDO_USER" ssh "$BACKUP_HOST" \
        "mkdir -p ~/${BACKUP_DIR} && chmod 700 ~/${BACKUP_DIR} && umask 077 && cat > ~/${dest}"
  green "Backed up to ${BACKUP_HOST}:~/${dest}"
}

cmd_backup() {
  require_root
  [ "$(hostname)" = gnomon ] || abort "backup runs on gnomon"
  [ -f flake.nix ] && [ -f secrets/keys.nix ] || abort "run from the nix-config checkout root"
  identity_backup
}

# ── stage 1: prep ───────────────────────────────────────────────────────
cmd_prep() {
  require_root
  [ "$(hostname)" = gnomon ] || abort "prep runs on gnomon (hostname is $(hostname))"
  [ -f flake.nix ] && [ -f secrets/keys.nix ] || abort "run from the nix-config checkout root"
  [ -n "${SUDO_USER:-}" ] || abort "run via sudo from your user account (the backup is copied with your ssh key)"
  resolve_new_disk "$1"

  # The running system must be on the P310, and the target must be idle.
  local boot_src boot_disk
  boot_src="$(findmnt -no SOURCE /boot)"
  boot_disk="/dev/$(lsblk -no PKNAME "$boot_src")"
  [ "$boot_disk" = "$(readlink -f "$OLD_DISK")" ] || abort "/boot is on $boot_disk, not the P310; is this the expected boot?"
  disk_in_use "$NEW_DEV" && abort "$NEW_DEV has mounted or open partitions"
  for l in "$TMP_ESP_LABEL" "$TMP_ROOT_LABEL"; do
    [ -e "/dev/disk/by-partlabel/$l" ] && abort "partlabel $l already exists on $(readlink -f "/dev/disk/by-partlabel/$l"); clean up first"
  done

  bold "gnomon clone — prep"
  echo "P310 (running system, not touched): $(readlink -f "$OLD_DISK")"
  echo "New drive (WILL BE ERASED):         $NEW_DISK -> $NEW_DEV"
  lsblk -o NAME,MODEL,SERIAL,SIZE,TYPE,MOUNTPOINTS "$NEW_DEV"
  echo

  # LBA formats, read as JSON: ds is log2(data size), ms metadata bytes.
  local idjson cur_idx cur_ds four_k_idx
  idjson="$(nvme id-ns -o json "$NEW_DEV")"
  cur_idx=$(( $(jq '.flbas' <<<"$idjson") & 15 ))
  cur_ds="$(jq ".lbafs[$cur_idx].ds" <<<"$idjson")"
  bold "LBA formats offered by the new drive:"
  jq -r '.lbafs | to_entries[] | "  \(.key): data \(pow(2; .value.ds)) bytes, metadata \(.value.ms), relative performance \(.value.rp)"' <<<"$idjson"
  echo "  in use: $cur_idx"
  four_k_idx="$(jq '[.lbafs | to_entries[] | select(.value.ds == 12 and .value.ms == 0) | .key][0] // empty' <<<"$idjson")"

  bold "About to ERASE $NEW_DISK: optional LBA reformat, new GPT, ESP, LUKS2."
  confirm

  if [ "$cur_ds" = 12 ]; then
    green "Already on a 4096-byte LBA format."
  elif [ -n "$four_k_idx" ]; then
    log "nvme format: LBA format $four_k_idx (4096-byte sectors)"
    nvme format "$NEW_DEV" --lbaf="$four_k_idx" --ses=0 --force
    blockdev --rereadpt "$NEW_DEV" 2>/dev/null || true
    udevadm settle || true
    local lbs
    lbs="$(cat "/sys/class/block/$(basename "$NEW_DEV")/queue/logical_block_size")"
    [ "$lbs" = 4096 ] || abort "after nvme format the logical block size is $lbs, not 4096"
  else
    yellow "No 4096-byte LBA format offered; staying on 512. LUKS still uses 4096-byte sectors."
  fi

  log "GPT: 1G ESP ($TMP_ESP_LABEL) + rest LUKS ($TMP_ROOT_LABEL)"
  sgdisk --zap-all "$NEW_DEV"
  sgdisk -n1:0:+1G -t1:ef00 -c1:"$TMP_ESP_LABEL" \
         -n2:0:0   -t2:8300 -c2:"$TMP_ROOT_LABEL" "$NEW_DEV"
  partprobe "$NEW_DEV"
  wait_for "$NEW_ESP_PART" || abort "$NEW_ESP_PART did not appear"
  wait_for "$NEW_ROOT_PART" || abort "$NEW_ROOT_PART did not appear"
  [ "$(partlabel_of "$NEW_ROOT_PART")" = "$TMP_ROOT_LABEL" ] || abort "partlabel check failed on $NEW_ROOT_PART"

  log "ESP filesystem"
  mkfs.vfat -F 32 "$NEW_ESP_PART"

  log "LUKS2, ${LUKS_SECTOR}-byte sectors — set the passphrase for the new drive"
  if [ -n "${LUKS_PASSPHRASE_FILE:-}" ]; then
    local pw
    pw="$(passphrase_from_file "$LUKS_PASSPHRASE_FILE")"
    printf '%s\n' "$pw" | cryptsetup luksFormat -q --type luks2 --sector-size "$LUKS_SECTOR" "$NEW_ROOT_PART"
    printf '%s\n' "$pw" | cryptsetup open --test-passphrase "$NEW_ROOT_PART" \
      || abort "the new container does not open with the passphrase from $LUKS_PASSPHRASE_FILE"
    pw=""
    green "Passphrase from $LUKS_PASSPHRASE_FILE set and verified."
  else
    cryptsetup luksFormat -q --type luks2 --sector-size "$LUKS_SECTOR" --verify-passphrase "$NEW_ROOT_PART"
  fi
  grep -q "sector: ${LUKS_SECTOR} \[bytes\]" <<<"$(cryptsetup luksDump "$NEW_ROOT_PART")" \
    || abort "new LUKS header does not report ${LUKS_SECTOR}-byte sectors"

  identity_backup

  green "
═══════════════════════════════════════════════════════════════════════
  prep done. The P310 is unchanged; gnomon still boots from it.
═══════════════════════════════════════════════════════════════════════

Next:
  1. Write a NixOS minimal ISO to a USB stick.
  2. Reboot into firmware setup: Secure Boot OFF (the ISO is not signed with
     your keys), boot the USB. Wired network must be up (nix shell fetches
     the tools).
  3. On the live system:
       curl -fsSLO https://raw.githubusercontent.com/joshsymonds/nix-config/main/scripts/clone-gnomon.sh
       sudo bash clone-gnomon.sh clone $NEW_DISK
"
}

# ── stage 2: clone (live USB) ───────────────────────────────────────────
cmd_clone() {
  require_root
  [ "$(hostname)" != gnomon ] || abort "clone runs from a live USB, not from gnomon's installed system"
  resolve_new_disk "$1"
  [ -e "$OLD_DISK" ] || abort "P310 not found at $OLD_DISK"
  local old_dev
  old_dev="$(readlink -f "$OLD_DISK")"
  disk_in_use "$old_dev" && abort "$old_dev (P310) has mounted or open partitions"
  disk_in_use "$NEW_DEV" && abort "$NEW_DEV has mounted or open partitions"
  for m in cryptold cryptnew; do
    [ -e "/dev/mapper/$m" ] && abort "/dev/mapper/$m exists (earlier run?). cryptsetup close $m"
  done
  [ "$(partlabel_of "$OLD_ROOT_PART")" = "$FINAL_ROOT_LABEL" ] || abort "$OLD_ROOT_PART is not labelled $FINAL_ROOT_LABEL"
  [ "$(partlabel_of "$OLD_ESP_PART")" = "$FINAL_ESP_LABEL" ] || abort "$OLD_ESP_PART is not labelled $FINAL_ESP_LABEL"
  [ "$(partlabel_of "$NEW_ROOT_PART")" = "$TMP_ROOT_LABEL" ] || abort "$NEW_ROOT_PART is not labelled $TMP_ROOT_LABEL (run prep first)"
  [ "$(partlabel_of "$NEW_ESP_PART")" = "$TMP_ESP_LABEL" ] || abort "$NEW_ESP_PART is not labelled $TMP_ESP_LABEL (run prep first)"
  grep -q "sector: ${LUKS_SECTOR} \[bytes\]" <<<"$(cryptsetup luksDump "$NEW_ROOT_PART")" \
    || abort "$NEW_ROOT_PART is not a ${LUKS_SECTOR}-byte-sector LUKS2 container (run prep first)"
  [ -d /sys/firmware/efi/efivars ] || abort "not booted in UEFI mode"

  bold "gnomon clone — clone"
  echo "Source (read-only): $OLD_DISK -> $old_dev"
  echo "Target (OVERWRITE): $NEW_DISK -> $NEW_DEV"
  lsblk -o NAME,MODEL,SERIAL,SIZE,TYPE,PARTLABEL "$old_dev" "$NEW_DEV"
  echo
  confirm

  log "Open the P310 read-only (old passphrase), then the new drive (new passphrase)"
  if [ -n "${OLD_LUKS_PASSPHRASE_FILE:-}" ]; then
    passphrase_from_file "$OLD_LUKS_PASSPHRASE_FILE" | cryptsetup open --readonly "$OLD_ROOT_PART" cryptold
  else
    cryptsetup open --readonly "$OLD_ROOT_PART" cryptold
  fi
  if [ -n "${LUKS_PASSPHRASE_FILE:-}" ]; then
    passphrase_from_file "$LUKS_PASSPHRASE_FILE" | cryptsetup open --allow-discards "$NEW_ROOT_PART" cryptnew
  else
    cryptsetup open --allow-discards "$NEW_ROOT_PART" cryptnew
  fi

  local old_bytes new_bytes
  old_bytes="$(blockdev --getsize64 /dev/mapper/cryptold)"
  new_bytes="$(blockdev --getsize64 /dev/mapper/cryptnew)"
  [ $((old_bytes % LUKS_SECTOR)) -eq 0 ] || abort "source size $old_bytes is not a multiple of $LUKS_SECTOR"
  [ "$old_bytes" -le "$new_bytes" ] || abort "target ($new_bytes) is smaller than source ($old_bytes)"

  log "dd $(numfmt --to=iec "$old_bytes") cryptold -> cryptnew"
  dd if=/dev/mapper/cryptold of=/dev/mapper/cryptnew bs=64M \
     iflag=direct,fullblock oflag=direct conv=fsync status=progress
  cryptsetup close cryptold
  # The kernel registered the btrfs device behind cryptold when it was
  # opened; the clone carries the same fsid, so drop the stale entry.
  btrfs device scan --forget

  local top
  top="$(mktemp -d /tmp/gnomon-top.XXXXXX)"
  mount -t btrfs -o subvol=/ /dev/mapper/cryptnew "$top"
  btrfs filesystem show "$top"
  [ "$(grep -c 'devid' <<<"$(btrfs filesystem show "$top")")" = 1 ] || abort "filesystem shows more than one device"
  grep -q ' path @root-blank$' <<<"$(btrfs subvolume list "$top")" || abort "@root-blank missing from the clone"

  log "Grow btrfs to the full drive"
  btrfs filesystem resize max "$top"

  log "Scrub (verifies every data and metadata checksum on the new drive)"
  btrfs scrub start -B "$top" || true
  local errs finished=0
  errs="$(btrfs scrub status -R "$top" | awk '/_errors:/ { s += $2 } END { print s + 0 }')"
  grep -Eq '^Status:[[:space:]]+finished' <<<"$(btrfs scrub status "$top")" && finished=1
  btrfs scrub status "$top"
  if [ "$errs" != 0 ] || [ "$finished" != 1 ]; then
    umount "$top"
    cryptsetup close cryptnew
    abort "scrub did not finish clean ($errs errors, finished=$finished). Do NOT pull the P310. Partlabels were not changed."
  fi
  green "Scrub clean."
  umount "$top"; rmdir "$top"
  cryptsetup close cryptnew

  log "ESP: copy the P310's ESP onto the new one"
  local e_old e_new
  e_old="$(mktemp -d /tmp/esp-old.XXXXXX)"; e_new="$(mktemp -d /tmp/esp-new.XXXXXX)"
  mount -o ro "$OLD_ESP_PART" "$e_old"
  mount "$NEW_ESP_PART" "$e_new"
  rsync -rt --delete "$e_old/" "$e_new/"
  diff -r "$e_old" "$e_new" || abort "ESP copy differs"
  umount "$e_old" "$e_new"; rmdir "$e_old" "$e_new"

  log "Partlabels: $TMP_ESP_LABEL/$TMP_ROOT_LABEL -> $FINAL_ESP_LABEL/$FINAL_ROOT_LABEL"
  sgdisk -c 1:"$FINAL_ESP_LABEL" -c 2:"$FINAL_ROOT_LABEL" "$NEW_DEV"
  partprobe "$NEW_DEV"
  udevadm settle || true
  [ "$(partlabel_of "$NEW_ROOT_PART")" = "$FINAL_ROOT_LABEL" ] || abort "relabel did not take"

  log "Firmware boot entry for the new ESP (first in BootOrder)"
  efibootmgr --create --disk "$NEW_DEV" --part 1 --label "gnomon" \
    --loader '\EFI\BOOT\BOOTX64.EFI' >/dev/null
  efibootmgr

  green "
═══════════════════════════════════════════════════════════════════════
  Clone verified. Both drives now carry disk-main-* partlabels.
═══════════════════════════════════════════════════════════════════════

Next, in this order:
  1. poweroff
  2. Pull the P310 out of M2A_CPU. Move the new drive from M2B_SB into
     M2A_CPU (the Gen5 slot). Do NOT boot with both drives in.
  3. Firmware setup: Secure Boot back ON. Boot. Enter the NEW passphrase.
  4. From ~/nix-config:  sudo ./scripts/clone-gnomon.sh enroll
"
}

# ── stage 3: enroll ─────────────────────────────────────────────────────
cmd_enroll() {
  require_root
  [ "$(hostname)" = gnomon ] || abort "enroll runs on gnomon"
  [ -e "$OLD_DISK" ] && abort "the P310 is still installed; pull it (both drives carry disk-main-* labels)"
  local part boot_disk
  part="$(readlink -f "/dev/disk/by-partlabel/$FINAL_ROOT_LABEL")"
  boot_disk="/dev/$(lsblk -no PKNAME "$(findmnt -no SOURCE /boot)")"
  [ "/dev/$(lsblk -no PKNAME "$part")" = "$boot_disk" ] || abort "LUKS partition and /boot are on different disks"
  grep -q "sector: ${LUKS_SECTOR} \[bytes\]" <<<"$(cryptsetup luksDump "$part")" \
    || abort "$part is not the new ${LUKS_SECTOR}-byte-sector container; booted from the wrong disk?"
  grep -q 'Secure Boot: enabled' <<<"$(bootctl status 2>/dev/null || true)" \
    || abort "Secure Boot is not enabled. Turn it on first: the TPM2 enrollment binds to PCR 7, which records the Secure Boot state."

  bold "gnomon clone — enroll on $part ($boot_disk)"
  systemd-cryptenroll "$part"
  echo

  local i
  for i in 1 2; do
    read -rp "Insert YubiKey $i (only that one), then press Enter. " _
    systemd-cryptenroll --fido2-device=auto "$part"
  done

  log "TPM2, PCR 7"
  systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=7 "$part"
  systemd-cryptenroll "$part"

  log "fstrim: dd wrote every block of the old filesystem, free space included"
  fstrim -v /
  fstrim -v /boot

  log "Firmware boot entries"
  efibootmgr -v
  local present stale
  present="$(lsblk -rno PARTUUID | tr '[:upper:]' '[:lower:]')"
  stale="$(efibootmgr -v | awk 'match($0, /HD\([0-9]+,GPT,[0-9a-fA-F-]+/) {
      split(substr($0, RSTART, RLENGTH), a, ","); print substr($1, 5, 4) " " tolower(a[3]) }' \
    | while read -r num uuid; do grep -qx "$uuid" <<<"$present" || echo "$num"; done)"
  if [ -n "$stale" ]; then
    yellow "Entries pointing at partitions that no longer exist (the P310's ESP):"
    for i in $stale; do echo "  efibootmgr -b $i -B"; done
  fi

  green "
═══════════════════════════════════════════════════════════════════════
  Enrolled: passphrase, 2x FIDO2, TPM2 (PCR 7).
═══════════════════════════════════════════════════════════════════════

Next:
  1. Reboot. It should unlock unattended (TPM2).
  2. Run 'update' once: proves lanzaboote signs onto the new ESP.
  3. The P310 is free for ultraviolet (scripts/flash-ultraviolet.sh).
"
}

case "${1:-}" in
  prep)   shift; ensure_tools prep "$@"; cmd_prep "${1:-}" ;;
  backup) shift; ensure_tools backup "$@"; cmd_backup ;;
  clone)  shift; ensure_tools clone "$@"; cmd_clone "${1:-}" ;;
  enroll) shift; ensure_tools enroll "$@"; cmd_enroll ;;
  -h|--help|help) usage 0 ;;
  *) usage 1 ;;
esac
