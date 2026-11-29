#!/usr/bin/env bash
# First-boot LUKS2 encrypted wallet persistence initializer for Metastream Kiosk.
#
# Runs once per boot via metastream-firstboot-luks.service BEFORE getty@tty1.service
# (and after metastream-network-down.service so the system is already air-gapped):
#   1. If /home/kiosk/wallet is already mounted from persistence -> exits immediately.
#   2. If a LUKS partition already exists on the boot USB (e.g., user skipped unlock
#      at initramfs) -> leaves it untouched and continues in ephemeral mode.
#   3. Otherwise, if the boot USB has >= 256 MiB of unallocated space after the ISO
#      partitions, offers to create a 256 MiB LUKS2-encrypted ext4 partition labeled
#      "persistence" containing ONLY /home/kiosk/wallet in persistence.conf, and
#      bind-mounts it immediately so persistence works on Boot #1 and all future boots.
set -Eeuo pipefail
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

PERSIST_DIR="/home/kiosk/wallet"
PERSIST_SIZE_MIB=256
PERSIST_SECTORS=$(( PERSIST_SIZE_MIB * 2048 ))
KIOSK_UID=1000
KIOSK_GID=1000
LUKS_NAME="kiosk_persist"
BACKING_MNT="/run/live/persistence/${LUKS_NAME}"

cleanup_on_shutdown() {
  set +e
  # Only tear down mounts created by this first-boot script (never interfere with
  # live-boot's own persistence mount paths on subsequent boots).
  if findmnt -rno TARGET "$BACKING_MNT" >/dev/null 2>&1; then
    sync
    if findmnt -rno TARGET "$PERSIST_DIR" >/dev/null 2>&1; then
      umount "$PERSIST_DIR" 2>/dev/null || umount -l "$PERSIST_DIR" 2>/dev/null || true
    fi
    umount "$BACKING_MNT" 2>/dev/null || umount -l "$BACKING_MNT" 2>/dev/null || true
    if [[ -e "/dev/mapper/${LUKS_NAME}" ]]; then
      cryptsetup close "$LUKS_NAME" 2>/dev/null || true
    fi
    sync
  fi
  exit 0
}

if [[ "${1:-}" == "--cleanup" ]]; then
  cleanup_on_shutdown
fi

# Track kernel printk console loglevel so we can silence kernel noise during prompts
# and restore it cleanly on exit.
ORIG_PRINTK=""
if [[ -r /proc/sys/kernel/printk ]]; then
  ORIG_PRINTK="$(awk '{print $1}' /proc/sys/kernel/printk 2>/dev/null || true)"
fi

CREATED_PART_DISK=""
CREATED_PART_NUM=""
CREATED_PART_DEV=""

restore_console() {
  set +e
  if [[ -n "$ORIG_PRINTK" && -w /proc/sys/kernel/printk ]]; then
    printf '%s\n' "$ORIG_PRINTK" > /proc/sys/kernel/printk 2>/dev/null || true
  fi
}

rollback_empty_partition() {
  set +e
  if [[ -n "$CREATED_PART_DISK" && -n "$CREATED_PART_NUM" ]]; then
    echo "[Metastream] Rolling back incomplete persistence partition ${CREATED_PART_NUM} on ${CREATED_PART_DISK}..."
    if findmnt -rno TARGET "$PERSIST_DIR" >/dev/null 2>&1; then
      umount "$PERSIST_DIR" 2>/dev/null || umount -l "$PERSIST_DIR" 2>/dev/null || true
    fi
    if findmnt -rno TARGET "$BACKING_MNT" >/dev/null 2>&1; then
      umount "$BACKING_MNT" 2>/dev/null || umount -l "$BACKING_MNT" 2>/dev/null || true
    fi
    if [[ -e "/dev/mapper/${LUKS_NAME}" ]]; then
      cryptsetup close "$LUKS_NAME" 2>/dev/null || true
    fi
    if [[ -n "$CREATED_PART_DEV" && -b "$CREATED_PART_DEV" ]]; then
      wipefs -a "$CREATED_PART_DEV" >/dev/null 2>&1 || true
    fi
    partx -d --nr "$CREATED_PART_NUM" "$CREATED_PART_DISK" 2>/dev/null || true
    sfdisk --delete --no-reread "$CREATED_PART_DISK" "$CREATED_PART_NUM" >/dev/null 2>&1 || true
    udevadm settle 2>/dev/null || true
    sync
    CREATED_PART_DISK=""
    CREATED_PART_NUM=""
    CREATED_PART_DEV=""
  fi
}

on_exit() {
  local rc=$?
  set +e
  restore_console
  # Never leave an empty, unformatted persistence partition behind on abort.
  rollback_empty_partition
  if (( rc != 0 )); then
    echo ""
    echo "[Metastream] First-boot persistence setup did not complete; continuing in ephemeral mode."
    sleep 3
  fi
  # Always exit 0 so systemd proceeds smoothly to the locked-down kiosk session
  # (never dropping to a root/emergency shell).
  exit 0
}
trap on_exit EXIT INT TERM

# ---------------------------------------------------------------------------
# 1. Already persisted? Nothing to do (fast path for Boot #2+ and flash-luks-usb.sh).
# ---------------------------------------------------------------------------
if findmnt -rno TARGET "$PERSIST_DIR" >/dev/null 2>&1; then
  exit 0
fi

# ---------------------------------------------------------------------------
# 2. Identify the live boot medium and its underlying whole disk.
# ---------------------------------------------------------------------------
MEDIUM_SRC="$(findmnt -rno SOURCE /run/live/medium 2>/dev/null || true)"
if [[ -z "$MEDIUM_SRC" || ! -b "$MEDIUM_SRC" ]]; then
  exit 0
fi

MEDIUM_TYPE="$(lsblk -dn -o TYPE "$MEDIUM_SRC" 2>/dev/null | tr -d '[:space:]' || true)"
if [[ "$MEDIUM_TYPE" == "disk" ]]; then
  BOOT_DISK="$MEDIUM_SRC"
else
  PKNAME="$(lsblk -dn -o PKNAME "$MEDIUM_SRC" 2>/dev/null | tr -d '[:space:]' || true)"
  if [[ -z "$PKNAME" ]]; then
    exit 0
  fi
  BOOT_DISK="/dev/${PKNAME}"
fi

if [[ ! -b "$BOOT_DISK" ]]; then
  exit 0
fi

# Never touch optical drives, loop devices (e.g., Ventoy/findiso), or RAM disks.
case "$BOOT_DISK" in
  /dev/sr*|/dev/loop*|/dev/ram*|/dev/zram*)
    exit 0
    ;;
esac

DISK_NAME="${BOOT_DISK#/dev/}"
if [[ ! -r "/sys/block/${DISK_NAME}/size" ]]; then
  exit 0
fi
if [[ -r "/sys/block/${DISK_NAME}/ro" && "$(cat "/sys/block/${DISK_NAME}/ro")" == "1" ]]; then
  exit 0
fi

# ---------------------------------------------------------------------------
# 3. Check if a LUKS partition already exists on the boot disk.
#    If so, the user already initialized persistence earlier (and likely skipped
#    unlocking at boot). Never overwrite or prompt to re-initialize it.
# ---------------------------------------------------------------------------
while IFS= read -r part; do
  [[ -n "$part" && -b "$part" ]] || continue
  if cryptsetup isLuks "$part" 2>/dev/null; then
    printf '\n[Metastream] Existing encrypted wallet partition detected on %s (locked).\n' "$part"
    printf '[Metastream] Continuing in temporary ephemeral mode — reboot to unlock your wallet.\n'
    sleep 3
    exit 0
  fi
done < <(lsblk -nr -o PATH,TYPE "$BOOT_DISK" 2>/dev/null | awk '$2 == "part" {print $1}')

# ---------------------------------------------------------------------------
# 4. Verify MBR layout, free partition slot, non-whole-disk mount, and free space.
# ---------------------------------------------------------------------------
if [[ "$MEDIUM_SRC" == "$BOOT_DISK" ]]; then
  printf '\n[Metastream] Boot medium %s is mounted as a whole disk; skipping first-boot partitioning.\n' "$BOOT_DISK"
  printf '[Metastream] Continuing in ephemeral-only mode.\n'
  sleep 3
  exit 0
fi

SFDISK_DUMP="$(sfdisk -d "$BOOT_DISK" 2>/dev/null || true)"
if [[ -z "$SFDISK_DUMP" ]]; then
  exit 0
fi

DISK_LABEL="$(printf '%s\n' "$SFDISK_DUMP" | awk -F': ' '/^label:/ {print $2; exit}')"
if [[ "$DISK_LABEL" != "dos" ]]; then
  printf '\n[Metastream] Boot disk %s uses partition table "%s" (expected MBR/dos); skipping first-boot setup.\n' \
    "$BOOT_DISK" "${DISK_LABEL:-unknown}"
  printf '[Metastream] Continuing in ephemeral-only mode.\n'
  sleep 3
  exit 0
fi

PART_COUNT="$(printf '%s\n' "$SFDISK_DUMP" | grep -c 'start=' || true)"
if (( PART_COUNT >= 4 )); then
  printf '\n[Metastream] Boot disk %s already has %d MBR partitions; no free slot for LUKS2 persistence.\n' \
    "$BOOT_DISK" "$PART_COUNT"
  printf '[Metastream] Continuing in ephemeral-only mode.\n'
  sleep 3
  exit 0
fi

# Find the highest used sector across all existing partitions, then align up to
# the next 1 MiB (2048-sector) boundary plus 1 MiB safety gap.
MAX_END="$(printf '%s\n' "$SFDISK_DUMP" | awk -F'[=,]' '
  /start=/ {
    s = $2; sz = $4
    gsub(/[^0-9]/, "", s)
    gsub(/[^0-9]/, "", sz)
    if (s != "" && sz != "") {
      e = s + sz
      if (e > max_end) max_end = e
    }
  }
  END { print max_end + 0 }
')"
if (( MAX_END <= 0 )); then
  exit 0
fi

NEXT_START=$(( ((MAX_END + 2047) / 2048) * 2048 + 2048 ))
DISK_SECTORS="$(cat "/sys/block/${DISK_NAME}/size")"
AVAIL_SECTORS=$(( DISK_SECTORS - NEXT_START ))
AVAIL_MIB=$(( AVAIL_SECTORS / 2048 ))

if (( AVAIL_SECTORS < PERSIST_SECTORS )); then
  printf '\n[Metastream] Insufficient free space on %s for %d MiB LUKS2 wallet partition (available: %d MiB).\n' \
    "$BOOT_DISK" "$PERSIST_SIZE_MIB" "$AVAIL_MIB"
  printf '[Metastream] Flash the ISO in raw/DD mode (balenaEtcher, Rufus DD mode, or dd) onto a >= 1 GB USB.\n'
  printf '[Metastream] Continuing in ephemeral-only mode...\n'
  sleep 4
  exit 0
fi

# ---------------------------------------------------------------------------
# 5. Interactive first-boot setup prompt on tty1.
# ---------------------------------------------------------------------------
if [[ -w /proc/sys/kernel/printk ]]; then
  printf '1\n' > /proc/sys/kernel/printk 2>/dev/null || true
fi

DISK_MODEL="$(lsblk -dn -o MODEL "$BOOT_DISK" 2>/dev/null | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' || true)"
DISK_SIZE="$(lsblk -dn -o SIZE "$BOOT_DISK" 2>/dev/null | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' || true)"

clear 2>/dev/null || printf '\033[2J\033[H'
cat <<BANNER
======================================================================
  Metastream Kiosk — First-Boot Encrypted Wallet Setup
======================================================================

  Boot USB device : ${BOOT_DISK} (${DISK_SIZE:-unknown}, ${DISK_MODEL:-unknown})
  New partition   : ${PERSIST_SIZE_MIB} MiB LUKS2-encrypted ext4 (label: persistence)
  Persisted path  : ${PERSIST_DIR}  (ONLY this directory persists)
  Everything else : Ephemeral in RAM (resets completely on reboot)

  All network interfaces are already disabled (air-gapped mode).
  Existing ISO boot partitions on ${BOOT_DISK} will NOT be modified.

BANNER

read -r -p "Initialize encrypted wallet persistence now? [Y/n]: " INIT_ANS
case "${INIT_ANS:-y}" in
  [nN]*)
    echo ""
    echo "[Metastream] Skipping persistence setup. Continuing in ephemeral-only mode."
    sleep 2
    exit 0
    ;;
  *)
    ;;
esac

# ---------------------------------------------------------------------------
# 6. Append the new 256 MiB Linux partition and notify the running kernel.
# ---------------------------------------------------------------------------
printf '\nCreating %d MiB Linux partition on %s (starting at sector %s)...\n' \
  "$PERSIST_SIZE_MIB" "$BOOT_DISK" "$NEXT_START"

if ! SFDISK_ERR="$(printf '%s,%s,L\n' "$NEXT_START" "$PERSIST_SECTORS" \
  | sfdisk --wipe=never --append --no-reread "$BOOT_DISK" 2>&1 >/dev/null)"; then
  printf '%s\n' "$SFDISK_ERR" >&2
  exit 1
fi

# Identify the exact device node and partition number created at NEXT_START.
NEW_PART="$(sfdisk -d "$BOOT_DISK" 2>/dev/null | awk -v target="$NEXT_START" '
  /start=/ {
    dev = $1
    line = $0
    sub(/^.*start=[[:space:]]*/, "", line)
    sub(/,.*$/, "", line)
    if (line + 0 == target + 0) { print dev; exit }
  }
')"
if [[ -z "$NEW_PART" ]]; then
  echo "ERROR: Could not locate newly created partition on ${BOOT_DISK}." >&2
  exit 1
fi
NEW_PART_NUM="$(printf '%s' "$NEW_PART" | sed -E 's/^.*[^0-9]([0-9]+)$/\1/')"
if [[ -z "$NEW_PART_NUM" ]]; then
  echo "ERROR: Could not parse partition number from ${NEW_PART}." >&2
  exit 1
fi

# Mark for automatic rollback until LUKS2 + ext4 + persistence.conf finish cleanly.
CREATED_PART_DISK="$BOOT_DISK"
CREATED_PART_NUM="$NEW_PART_NUM"
CREATED_PART_DEV="$NEW_PART"

partx -a --nr "$NEW_PART_NUM" "$BOOT_DISK"
udevadm settle 2>/dev/null || true

for _ in $(seq 1 50); do
  [[ -b "$NEW_PART" ]] && break
  sleep 0.1
done
if [[ ! -b "$NEW_PART" ]]; then
  echo "ERROR: Partition device ${NEW_PART} did not appear in /dev." >&2
  exit 1
fi

wipefs -a "$NEW_PART" >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
# 7. Interactive LUKS2 formatting (passphrase never echoed, logged, or stored).
# ---------------------------------------------------------------------------
echo ""
echo "Choose a strong passphrase for your encrypted wallet partition (${NEW_PART})."
echo "You will be asked to enter and verify your passphrase directly by cryptsetup."
echo ""

while true; do
  if cryptsetup luksFormat --type luks2 --batch-mode --verify-passphrase "$NEW_PART"; then
    break
  fi
  echo ""
  read -r -p "LUKS2 setup failed or passphrases did not match. Retry? [Y/n]: " RETRY_FMT
  if [[ "${RETRY_FMT:-y}" =~ ^[nN] ]]; then
    echo "Cancelled. Removing empty partition and continuing in ephemeral-only mode."
    exit 0
  fi
done

# ---------------------------------------------------------------------------
# 8. Unlock, format ext4 (label: persistence), write persistence.conf, and
#    bind-mount ONLY /home/kiosk/wallet immediately for this session.
# ---------------------------------------------------------------------------
echo ""
echo "Enter your new passphrase once to unlock and initialize the encrypted volume:"
while ! cryptsetup open "$NEW_PART" "$LUKS_NAME"; do
  echo ""
  read -r -p "Unlock failed. Retry? [Y/n]: " RETRY_OPEN
  if [[ "${RETRY_OPEN:-y}" =~ ^[nN] ]]; then
    echo "Cancelled. Rolling back incomplete LUKS2 partition and continuing in ephemeral-only mode."
    sleep 2
    exit 0
  fi
done

echo ""
echo "Formatting encrypted volume as ext4 (label: persistence)..."
mkfs.ext4 -q -F -L persistence "/dev/mapper/${LUKS_NAME}"

mkdir -p "$BACKING_MNT"
mount "/dev/mapper/${LUKS_NAME}" "$BACKING_MNT"

# Persist ONLY /home/kiosk/wallet; everything else stays ephemeral in RAM.
printf '%s\n' "$PERSIST_DIR" > "${BACKING_MNT}/persistence.conf"
chmod 0644 "${BACKING_MNT}/persistence.conf"

mkdir -p "${BACKING_MNT}${PERSIST_DIR}"
chmod 0755 "${BACKING_MNT}/home"
chown "${KIOSK_UID}:${KIOSK_GID}" "${BACKING_MNT}/home/kiosk"
chmod 0755 "${BACKING_MNT}/home/kiosk"
chown "${KIOSK_UID}:${KIOSK_GID}" "${BACKING_MNT}${PERSIST_DIR}"
chmod 0700 "${BACKING_MNT}${PERSIST_DIR}"

mkdir -p "$PERSIST_DIR"
chown "${KIOSK_UID}:${KIOSK_GID}" "$PERSIST_DIR"
chmod 0700 "$PERSIST_DIR"
mount --bind "${BACKING_MNT}${PERSIST_DIR}" "$PERSIST_DIR"
sync

# Initialization succeeded — commit the partition (disable rollback).
CREATED_PART_DISK=""
CREATED_PART_NUM=""
CREATED_PART_DEV=""

cat <<READY

======================================================================
  Encrypted wallet persistence is READY!
======================================================================

  Partition      : ${NEW_PART} (LUKS2 -> ext4 label "persistence")
  Persisted path : ${PERSIST_DIR} (active right now)
  Next boots     : Enter your passphrase when prompted at startup.

  Launching Metastream Kiosk...
READY
sleep 2
exit 0
