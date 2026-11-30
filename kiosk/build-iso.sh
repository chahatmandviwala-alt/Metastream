#!/usr/bin/env bash
# Run ONLY inside a privileged Debian 12 (bookworm) build container.
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive

ROOT="$(pwd)"
if [[ ! -f "$ROOT/package-lock.json" || ! -f "$ROOT/electron/main.js" || ! -f "$ROOT/kiosk/harden-electron.js" || ! -f "$ROOT/kiosk/firstboot-luks.sh" ]]; then
  echo 'ERROR: Run this from the Metastream repository root.' >&2
  exit 1
fi

printf '\n== Install ISO build tools ==\n'
apt-get update
apt-get install -y --no-install-recommends \
  live-build debootstrap xorriso squashfs-tools \
  syslinux isolinux syslinux-utils \
  grub-pc-bin grub-efi-amd64-bin grub-common mtools dosfstools \
  ca-certificates file python3 git

printf '\n== Install the app and build its unpacked Linux binary ==\n'
npm ci --no-audit --no-fund
node kiosk/harden-electron.js
npx --no-install electron-builder --linux dir --x64 --publish never

APP_DIR="$ROOT/dist/linux-unpacked"
if [[ ! -d "$APP_DIR" ]]; then
  echo "ERROR: Electron unpacked directory not found: $APP_DIR" >&2
  exit 1
fi
if [[ -x "$APP_DIR/metastream" ]]; then
  APP_EXEC=metastream
elif [[ -x "$APP_DIR/Metastream" ]]; then
  APP_EXEC=Metastream
else
  echo 'ERROR: Could not identify the Electron executable.' >&2
  ls -l "$APP_DIR" >&2
  exit 1
fi

printf '\n== Set up Debian Live ISO ==\n'
WORK="$ROOT/.kiosk-live-build"
rm -rf "$WORK"
mkdir -p "$WORK"
cd "$WORK"
lb config \
  --distribution bookworm \
  --architectures amd64 \
  --binary-images iso-hybrid \
  --bootloaders 'syslinux,grub-efi' \
  --iso-volume 'METASTREAM_KIOSK' \
  --debian-installer none \
  --apt-recommends false \
  --apt-indices false \
  --archive-areas 'main non-free-firmware' \
  --firmware-chroot false \
  --firmware-binary false \
  --bootappend-live 'boot=live noprompt persistence persistence-encryption=luks persistence-storage=filesystem swap=false ipv6.disable=1 live-config.noautologin live-config.noroot' \
  --bootappend-live-failsafe 'boot=live noprompt persistence persistence-encryption=luks persistence-storage=filesystem swap=false ipv6.disable=1 live-config.noautologin live-config.noroot nomodeset'

mkdir -p config/package-lists \
  config/includes.chroot/opt/metastream \
  config/includes.chroot/etc/live/config.conf.d \
  config/includes.chroot/etc/cryptsetup-initramfs \
  config/includes.chroot/etc/initramfs-tools \
  config/includes.chroot/etc/systemd/system/getty@tty1.service.d \
  config/includes.chroot/etc/systemd/logind.conf.d \
  config/includes.chroot/etc/X11/xorg.conf.d \
  config/includes.chroot/etc/X11 \
  config/includes.chroot/etc/modprobe.d \
  config/includes.chroot/etc/systemd/journald.conf.d \
  config/includes.chroot/etc/systemd/system \
  config/includes.chroot/usr/local/bin \
  config/hooks/live

cat > config/package-lists/metastream-kiosk.list.chroot <<'PACKAGES'
linux-image-amd64
live-boot
live-config
live-config-systemd
cryptsetup
cryptsetup-initramfs
fdisk
e2fsprogs
systemd-sysv
udev
dbus
libpam-systemd
polkitd
firmware-linux-free
firmware-amd-graphics
firmware-misc-nonfree
xserver-xorg-core
xserver-xorg-video-all
xserver-xorg-input-libinput
xserver-xorg-legacy
xinit
x11-xserver-utils
x11-utils
xfonts-base
libgl1
libegl1
libgl1-mesa-dri
matchbox-window-manager
dbus-x11
libgtk-3-0
libnss3
libasound2
libgbm1
libxss1
libxtst6
libx11-xcb1
libxkbcommon0
libatk-bridge2.0-0
libcups2
libdrm2
libxcomposite1
libxdamage1
libxrandr2
libxshmfence1
fonts-dejavu-core
ca-certificates
nftables
rfkill
iproute2
PACKAGES

# Verify the Electron-bundled multimedia library was packaged.
if [[ ! -s "$APP_DIR/libffmpeg.so" ]]; then
  echo 'ERROR: Electron packaging did not include libffmpeg.so.' >&2
  echo "Expected: $APP_DIR/libffmpeg.so" >&2
  find "$APP_DIR" -maxdepth 2 -name '*ffmpeg*' -print >&2 || true
  exit 1
fi

cp -a "$APP_DIR/." config/includes.chroot/opt/metastream/

# Important: do NOT launch the Electron binary through a symlink.
# Linux dynamic linking may fail to resolve bundled libraries relative to
# symlinked executables. Execute the real binary directly instead.
cat > config/includes.chroot/usr/local/bin/metastream <<LAUNCHER
#!/bin/sh
export LD_LIBRARY_PATH="/opt/metastream\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
exec "/opt/metastream/$APP_EXEC" "\$@"
LAUNCHER
chmod 0755 config/includes.chroot/usr/local/bin/metastream

cat > config/includes.chroot/etc/nftables.conf <<'NFT'
#!/usr/sbin/nft -f
flush ruleset
# The app's HTTP API operates only on 127.0.0.1. No external IP traffic is permitted.
table inet filter {
  chain input {
    type filter hook input priority 0; policy drop;
    iifname "lo" accept
  }
  chain output {
    type filter hook output priority 0; policy drop;
    oifname "lo" accept
  }
  chain forward {
    type filter hook forward priority 0; policy drop;
  }
}
NFT

cat > config/includes.chroot/etc/modprobe.d/metastream-no-network.conf <<'MODPROBE'
# Defense in depth; not an exhaustive list of all possible network hardware.
blacklist iwlwifi
blacklist ath9k
blacklist ath10k_pci
blacklist rtw88_pci
blacklist btusb
blacklist bluetooth
blacklist r8169
blacklist e1000e
blacklist igc
blacklist cdc_ether
blacklist rndis_host
blacklist usbnet
MODPROBE

cat > config/includes.chroot/etc/live/config.conf.d/10-metastream.conf <<'LIVECONF'
# Prevent live-config from overriding tty1 autologin, writing
# /etc/profile.d/zz-live-config_xinit.sh (which hijacks tty1 before
# ~/.bash_profile), or creating a default live user/sudo account.
LIVE_HOSTNAME="metastream"
LIVE_CONFIG_NOAUTOLOGIN="true"
LIVE_CONFIG_NOTTYAUTOLOGIN="true"
LIVE_CONFIG_NOX11AUTOLOGIN="true"
LIVE_CONFIG_NOROOT="true"
LIVE_CONFIG_NOCOMPONENTS="user-setup,sudo,xinit"
LIVECONF

cat > config/includes.chroot/etc/cryptsetup-initramfs/conf-hook <<'CRYPTHOOK'
# Force cryptsetup and askpass into the initramfs even without a build-time
# /etc/crypttab entry, so live-boot can prompt for and unlock LUKS2 persistence.
CRYPTSETUP=y
ASKPASS=y
CRYPTHOOK

cat > config/includes.chroot/etc/initramfs-tools/modules <<'INITRAMFSMODS'
# Kernel modules required for live-boot LUKS2 persistence in initramfs.
dm_mod
dm_crypt
xts
af_alg
algif_skcipher
algif_hash
sha512_generic
INITRAMFSMODS

cat > config/includes.chroot/etc/systemd/system/getty@tty1.service.d/autologin.conf <<'GETTY'
[Service]
ExecStart=
ExecStart=-/sbin/agetty --autologin kiosk --noclear %I $TERM
Type=idle
GETTY

cat > config/includes.chroot/etc/systemd/logind.conf.d/kiosk.conf <<'LOGIND'
[Login]
NAutoVTs=1
ReserveVT=0
LOGIND

cat > config/includes.chroot/etc/X11/Xwrapper.config <<'XWRAPPER'
allowed_users=console
needs_root_rights=auto
XWRAPPER

cat > config/includes.chroot/etc/X11/xorg.conf.d/50-metastream-kiosk.conf <<'XCONF'
Section "ServerFlags"
  Option "DontVTSwitch" "true"
  Option "DontZap" "true"
  Option "DontZoom" "true"
EndSection
XCONF

cat > config/includes.chroot/etc/systemd/journald.conf.d/kiosk.conf <<'JOURNAL'
[Journal]
Storage=volatile
RuntimeMaxUse=16M
JOURNAL

cat > config/includes.chroot/usr/local/bin/metastream-start-session <<'STARTSESSION'
#!/bin/bash
# Called after tty1 auto-login. Keep failures visible instead of restarting
# agetty and hiding Xorg errors behind a blinking cursor.
set -u
export HOME=/home/kiosk
cd "$HOME" || exit 1
LOG="$HOME/metastream-startx.log"  # Volatile: live system uses RAM overlay.
printf '\n[Metastream] Starting graphical kiosk...\n'
# Pass -keeptty alongside vt1 so rootless Xorg stays attached to the active
# systemd-logind console session on KMS hardware.
/usr/bin/startx /usr/local/bin/metastream-kiosk-session -- :0 vt1 -keeptty -nolisten tcp >"$LOG" 2>&1
RC=$?
printf '\n[Metastream] Graphical session exited (code %s).\n' "$RC"
printf '[Metastream] Last lines of Xorg/startx log:\n'
tail -n 65 "$LOG" 2>/dev/null || true
printf '\n[Metastream] Startup stopped for diagnosis; no login shell is available.\n'
# Avoid rapidly restarting getty and losing the failure message.
while :; do sleep 3600; done
STARTSESSION
chmod 0755 config/includes.chroot/usr/local/bin/metastream-start-session

cat > config/includes.chroot/usr/local/bin/metastream-kiosk-session <<'SESSION'
#!/bin/bash
# Air-gapped kiosk session: no terminal, desktop, network, or disk persistence.
set -u
export METASTREAM_KIOSK=1
export HOST=127.0.0.1
export PORT=43110
export ELECTRON_ENABLE_LOGGING=1
export LIBGL_ALWAYS_SOFTWARE=1
unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY

APPLOG="$HOME/metastream-electron.log"
XLOG="$HOME/metastream-x11-check.log"
FAILSCREEN="$HOME/metastream-failure.txt"

# Verify that an X client can connect to the display.
if ! /usr/bin/xdpyinfo -display "${DISPLAY:-:0}" >"$XLOG" 2>&1; then
  echo '[Metastream] ERROR: Xorg is running but X clients cannot connect.' >&2
  tail -n 12 "$XLOG" >&2
  exit 23
fi

/usr/bin/xset s off 2>/dev/null || true
/usr/bin/xset -dpms 2>/dev/null || true
/usr/bin/xset s noblank 2>/dev/null || true
/usr/bin/xsetroot -solid '#0f172a' 2>/dev/null || true
/usr/bin/matchbox-window-manager -use_titlebar no >>"$HOME/metastream-wm.log" 2>&1 &
sleep 0.5

while :; do
  : > "$APPLOG"
  printf '[Metastream] Launching Electron on DISPLAY=%s, port=%s\n' "${DISPLAY:-unset}" "$PORT" >>"$APPLOG"

  # Start an isolated D-Bus session for Chromium/Electron.
  if command -v dbus-run-session >/dev/null 2>&1; then
    dbus-run-session -- /usr/local/bin/metastream \
        --ozone-platform=x11 --disable-gpu >>"$APPLOG" 2>&1
    rc=$?
  else
    /usr/local/bin/metastream --ozone-platform=x11 --disable-gpu >>"$APPLOG" 2>&1
    rc=$?
  fi

  # Only the kiosk Exit button requests power-off. logind authorizes the active local session.
  if [ "$rc" -eq 42 ]; then
    until /usr/bin/systemctl --no-ask-password poweroff >>"$APPLOG" 2>&1; do
      /usr/bin/xmessage -center -buttons 'Retry:0' -title 'Metastream shutdown' \
        'Power-off failed. Select Retry to try again.'
    done
    exit 0
  fi

  # Other clean exits still restart a fresh session.
  if [ "$rc" -eq 0 ]; then
    sleep 1
    continue
  fi

  {
    printf 'Metastream Electron exited (code %s).\n' "$rc"
    printf 'X11 graphical session is running. App startup failed.\n\n'
    printf 'Last 20 Electron output lines:\n'
    tail -n 20 "$APPLOG" 2>/dev/null || true
    printf '\nThis screen will retry after you dismiss it.\n'
    printf 'Do NOT share private keys, seed phrases, or QR payloads.\n'
  } > "$FAILSCREEN"

  # Show unexpected crash details on the monitor instead of looping a blank screen.
  /usr/bin/xmessage -center -buttons 'Retry:0' \
      -title 'Metastream Electron startup error' -file "$FAILSCREEN" \
      >/dev/null 2>&1 || true
  sleep 2
done
SESSION
chmod 0755 config/includes.chroot/usr/local/bin/metastream-kiosk-session

cat > config/includes.chroot/usr/local/bin/metastream-network-down <<'NETWORK'
#!/bin/sh
# Disable every external interface visible when this service runs.
/usr/sbin/rfkill block all 2>/dev/null || true
for nic in /sys/class/net/*; do
  name="${nic##*/}"
  [ "$name" = lo ] && continue
  /usr/sbin/ip link set dev "$name" down 2>/dev/null || true
done
NETWORK
chmod 0755 config/includes.chroot/usr/local/bin/metastream-network-down

cat > config/includes.chroot/etc/systemd/system/metastream-network-down.service <<'NETUNIT'
[Unit]
Description=Disable hardware network interfaces for Metastream kiosk
After=systemd-udev-settle.service
Before=getty@tty1.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/metastream-network-down
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
NETUNIT

cp "$ROOT/kiosk/firstboot-luks.sh" config/includes.chroot/usr/local/bin/metastream-firstboot-luks
chmod 0755 config/includes.chroot/usr/local/bin/metastream-firstboot-luks

cat > config/includes.chroot/etc/systemd/system/metastream-firstboot-luks.service <<'FIRSTBOOTUNIT'
[Unit]
Description=First-boot LUKS2 encrypted wallet persistence initializer
After=local-fs.target systemd-udev-settle.service systemd-user-sessions.service metastream-network-down.service
Before=getty@tty1.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/metastream-firstboot-luks
ExecStop=/usr/local/bin/metastream-firstboot-luks --cleanup
StandardInput=tty
StandardOutput=tty
StandardError=tty
TTYPath=/dev/tty1
TTYReset=yes
TTYVHangup=yes
TTYVTDisallocate=no
RemainAfterExit=yes
TimeoutStartSec=infinity

[Install]
WantedBy=multi-user.target
FIRSTBOOTUNIT

cat > config/hooks/live/010-metastream-kiosk.hook.chroot <<'HOOK'
#!/bin/sh
set -eu

# Default kiosk user: no password, no sudo privileges.
if ! id kiosk >/dev/null 2>&1; then
  useradd -m -s /bin/bash kiosk
fi
passwd -l kiosk >/dev/null 2>&1 || true
passwd -l root >/dev/null 2>&1 || true
for group in video render audio input; do
  if getent group "$group" >/dev/null; then usermod -aG "$group" kiosk; fi
done

cat > /home/kiosk/.bash_profile <<'PROFILE'
# tty1 is the only permitted visible login; replace shell with X11 kiosk session.
if [ "$(tty)" = /dev/tty1 ] && [ -z "${DISPLAY:-}" ]; then
    exec /usr/local/bin/metastream-start-session
fi
# Any non-kiosk shell returns immediately rather than remaining interactive.
exit
PROFILE
chown kiosk:kiosk /home/kiosk/.bash_profile
chmod 0644 /home/kiosk/.bash_profile

# Ensure no live-config xinit profile hook can intercept tty1 login before ~/.bash_profile.
rm -f /etc/profile.d/zz-live-config_xinit.sh

# Trim wireless/NIC firmware blobs shipped by firmware-misc-nonfree while keeping GPU firmware.
rm -rf /lib/firmware/brcm /lib/firmware/3com /lib/firmware/e100 \
  /lib/firmware/cxgb3 /lib/firmware/cxgb4 /lib/firmware/tigon \
  /lib/firmware/tehuti /lib/firmware/kaweth /lib/firmware/wfx \
  /lib/firmware/agere_*.bin /lib/firmware/mt76* /lib/firmware/mts_*.fw \
  /lib/firmware/rt2*.bin /lib/firmware/rt3*.bin /lib/firmware/rt73.bin \
  /lib/firmware/vntwusb.fw

# Keep Chromium's sandbox; this helper is the standard fallback if user namespaces are unavailable.
if [ -f /opt/metastream/chrome-sandbox ]; then
  chown root:root /opt/metastream/chrome-sandbox
  chmod 4755 /opt/metastream/chrome-sandbox
fi

# Check the *real* Electron binary, not the /usr/local/bin launcher.
# Electron normally bundles libffmpeg.so next to the executable.
# LD_LIBRARY_PATH mirrors the runtime launcher to avoid false negatives.
if [ ! -s /opt/metastream/libffmpeg.so ]; then
  echo 'ERROR: Electron is missing its bundled libffmpeg.so.' >&2
  exit 1
fi
if [ -x /opt/metastream/metastream ]; then
  electron_bin=/opt/metastream/metastream
elif [ -x /opt/metastream/Metastream ]; then
  electron_bin=/opt/metastream/Metastream
else
  echo 'ERROR: Electron executable not found in /opt/metastream.' >&2
  exit 1
fi
missing_libs=$(LD_LIBRARY_PATH="/opt/metastream${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
  ldd "$electron_bin" | grep 'not found' || true)
if [ -n "$missing_libs" ]; then
  echo 'ERROR: Electron has missing shared libraries in live system:' >&2
  printf '%s\n' "$missing_libs" >&2
  exit 1
fi
echo '[Metastream] Electron bundled library check passed.'

systemctl enable getty@tty1.service
systemctl enable nftables.service
systemctl enable metastream-network-down.service
systemctl enable metastream-firstboot-luks.service
for svc in NetworkManager.service systemd-networkd.service wpa_supplicant.service bluetooth.service; do
  systemctl mask "$svc" 2>/dev/null || true
done
# Only tty1 autologins; other gettys do not offer a shell.
for n in 2 3 4 5 6; do
  systemctl mask "getty@tty${n}.service" 2>/dev/null || true
done
# Rebuild initramfs using /etc/cryptsetup-initramfs/conf-hook (CRYPTSETUP=y, ASKPASS=y)
# and /etc/initramfs-tools/modules, and fail loudly if any required LUKS2 component is missing.
update-initramfs -u -k all
initrd_checked=0
for initrd in /boot/initrd.img-*; do
  [ -f "$initrd" ] || continue
  initrd_checked=1
  initrd_list_file="$(mktemp /tmp/initrd-list.XXXXXX)"
  lsinitramfs "$initrd" > "$initrd_list_file"
  for pattern in \
    '(^|/)sbin/cryptsetup$' \
    '(^|/)lib/cryptsetup/askpass$' \
    'dm[-_]crypt\.ko' \
    'xts\.ko' \
    'algif_skcipher\.ko'; do
    if ! grep -Eq "$pattern" "$initrd_list_file"; then
      rm -f "$initrd_list_file"
      echo "ERROR: $initrd is missing required LUKS2 initramfs component matching: $pattern" >&2
      exit 1
    fi
  done
  rm -f "$initrd_list_file"
  echo "[Metastream] LUKS2 initramfs check passed: $initrd"
done
if [ "$initrd_checked" -eq 0 ]; then
  echo 'ERROR: No /boot/initrd.img-* found to verify for LUKS2 support.' >&2
  exit 1
fi

# The running live system regenerates the machine ID in RAM.
: > /etc/machine-id
HOOK
chmod 0755 config/hooks/live/010-metastream-kiosk.hook.chroot

printf '\n== Build image (downloads OS packages only during CI) ==\n'
lb build
ISO="$(find . -maxdepth 1 -type f -name '*.iso' -print -quit)"
if [[ -z "$ISO" ]]; then
  echo 'ERROR: live-build did not output an ISO.' >&2
  exit 1
fi

printf '\n== Repack ISO with non-overlapping MBR (0x17 ISO9660 + 0xef ESP) ==\n'
# live-build's default iso-hybrid writes MBR partition 1 with type 0x00 and an
# overlapping EFI partition. Because Linux ignores type 0x00, live-boot mounts
# the whole disk (/dev/sdX), which both blacklists /dev/sdX from persistence
# scanning and prevents adding a 3rd partition live.
# Repacking with -iso_mbr_part_type 0x17 and -append_partition 2 0xef yields
# non-overlapping partitions so /dev/sdX1 mounts /run/live/medium and first-boot
# can safely append /dev/sdX3 for LUKS2 wallet persistence.
if [[ ! -d binary || ! -f binary/boot/grub/efi.img || ! -f binary/isolinux/isolinux.bin || ! -f /usr/lib/ISOLINUX/isohdpfx.bin ]]; then
  echo 'ERROR: Expected live-build binary/ tree or ISOLINUX/EFI boot files not found.' >&2
  exit 1
fi
mkdir -p "$ROOT/out"
OUT_ISO="$ROOT/out/Metastream-kiosk-amd64.iso"
rm -f "$OUT_ISO"
xorriso -as mkisofs \
  -R -r -J -joliet-long -l -cache-inodes -iso-level 3 \
  -isohybrid-mbr /usr/lib/ISOLINUX/isohdpfx.bin \
  -partition_offset 16 \
  -iso_mbr_part_type 0x17 \
  -A 'Metastream Kiosk' \
  -p 'Metastream live-build' \
  -V 'METASTREAM_KIOSK' \
  -b isolinux/isolinux.bin \
  -c isolinux/boot.cat \
  -no-emul-boot -boot-load-size 4 -boot-info-table \
  -eltorito-alt-boot \
  -e '--interval:appended_partition_2:::' \
  -no-emul-boot \
  -append_partition 2 0xef binary/boot/grub/efi.img \
  -o "$OUT_ISO" \
  binary

SYSAREA="$(xorriso -indev "$OUT_ISO" -report_system_area plain 2>/dev/null)"
read -r p1_status p1_type p1_start p1_blocks < <(
  printf '%s\n' "$SYSAREA" | awk '/^MBR partition[[:space:]]*:[[:space:]]*1[[:space:]]/ {print $5, $6, $7, $8}'
)
read -r p2_status p2_type p2_start p2_blocks < <(
  printf '%s\n' "$SYSAREA" | awk '/^MBR partition[[:space:]]*:[[:space:]]*2[[:space:]]/ {print $5, $6, $7, $8}'
)
if [[ "$p1_status" != "0x80" || "$p1_type" != "0x17" || "$p2_type" != "0xef" || -z "$p1_start" || -z "$p2_start" ]] || (( p2_start < p1_start + p1_blocks )); then
  printf '%s\n' "$SYSAREA" >&2
  echo "ERROR: Repacked ISO MBR layout check failed (p1=${p1_status}/${p1_type}@${p1_start}+${p1_blocks}, p2=${p2_type}@${p2_start}+${p2_blocks})." >&2
  exit 1
fi
echo "[Metastream] Non-overlapping MBR ISO check passed: part1=${p1_type}@${p1_start}+${p1_blocks}, part2=${p2_type}@${p2_start}+${p2_blocks}"
printf '\nISO created: %s\n' "$OUT_ISO"
ls -lh "$OUT_ISO"
