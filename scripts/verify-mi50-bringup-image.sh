#!/usr/bin/env bash
set -Eeuo pipefail

fail() { printf '[mi50-bringup-verify] ERROR: %s\n' "$*" >&2; exit 1; }
log() { printf '[mi50-bringup-verify] %s\n' "$*"; }

IMAGE=$1
[ -n "$IMAGE" ] || fail 'Usage: verify-mi50-bringup-image.sh IMAGE.img'
[ -f "$IMAGE" ] || fail "Image does not exist: $IMAGE"
IMAGE=$(realpath "$IMAGE")

for cmd in sha256sum fdisk blkid losetup mount umount mountpoint find python3; do
  command -v "$cmd" >/dev/null 2>&1 || fail "Missing verifier tool: $cmd"
done
sudo -n losetup --version >/dev/null 2>&1 || fail 'Passwordless sudo is required for read-only loop verification'
sudo -n mount --version >/dev/null 2>&1 || fail 'Passwordless sudo is required for read-only mount verification'
sudo -n umount --version >/dev/null 2>&1 || fail 'Passwordless sudo is required for read-only unmount verification'

if [ -f "$IMAGE.sha256" ]; then
  (cd "$(dirname "$IMAGE")" && sha256sum --check "$(basename "$IMAGE").sha256")
else
  sha256sum "$IMAGE"
fi

log 'Checking partition layout.'
FDISK=$(fdisk -l "$IMAGE")
printf '%s\n' "$FDISK"
grep -Fq 'Disklabel type: gpt' <<<"$FDISK" || fail 'Image partition table is not GPT'

LOOP=''
MNT=''
cleanup() {
  rc=$?
  trap - EXIT
  if [ -n "$MNT" ] && mountpoint -q "$MNT"; then
    sudo -n umount "$MNT" || rc=1
  fi
  if [ -n "$LOOP" ]; then
    sudo -n losetup -d "$LOOP" || rc=1
  fi
  if [ -n "$MNT" ] && [ -d "$MNT" ]; then
    rmdir "$MNT" || rc=1
  fi
  exit "$rc"
}
trap cleanup EXIT

log 'Attaching image read-only.'
LOOP=$(sudo -n losetup --find --show --read-only --partscan "$IMAGE")
PART="$LOOP"p1
[ -b "$PART" ] || fail "Expected root partition missing: $PART"
BLKID=$(sudo -n blkid "$PART")
printf '%s\n' "$BLKID"
grep -q 'TYPE="ext4"' <<<"$BLKID" || fail 'Root partition is not ext4'

MNT=$(mktemp -d /tmp/mi50-bringup-verify.XXXXXX)
sudo -n mount -o ro,noload "$PART" "$MNT"

log 'Checking OS, board identity and source manifest.'
[ -r "$MNT/etc/os-release" ] || fail 'Missing /etc/os-release'
grep -Fqx 'VERSION_CODENAME=resolute' "$MNT/etc/os-release" || fail 'Image is not Ubuntu Resolute'
grep -Fqx 'VERSION_ID="26.04"' "$MNT/etc/os-release" || fail 'Unexpected Ubuntu version'
[ -r "$MNT/etc/armbian-release" ] || fail 'Missing /etc/armbian-release'
grep -Eq '^(BOARD|BOARD_NAME)=.*orangepi5-plus' "$MNT/etc/armbian-release" || fail 'Armbian release metadata does not identify Orange Pi 5 Plus'
[ -s "$MNT/etc/mi50-bringup-image.json" ] || fail 'Missing embedded MI50 bring-up source manifest'
python3 - "$MNT/etc/mi50-bringup-image.json" <<'PY'
import json
import sys
from pathlib import Path

manifest = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
required = {
    "schema": "mi50-bringup-image-v1",
    "profile": "headless",
    "board": "orangepi5-plus",
    "distribution": "Ubuntu 26.04 Resolute",
    "kernel_series": "6.18.70",
    "build_desktop": False,
    "build_minimal": True,
    "rocm_payload_included": False,
}
for key, expected in required.items():
    if manifest.get(key) != expected:
        raise SystemExit(f"manifest field {key!r}: expected {expected!r}, found {manifest.get(key)!r}")
for key in ("mi50_arm_commit", "armbian_commit"):
    value = manifest.get(key, "")
    if len(value) != 40 or any(c not in "0123456789abcdef" for c in value):
        raise SystemExit(f"manifest does not contain an immutable {key}")
for key in ("source_sha256", "staged_sha256"):
    hashes = manifest.get(key)
    if not isinstance(hashes, dict) or not hashes:
        raise SystemExit(f"manifest field {key!r} is missing")
    if any(len(value) != 64 for value in hashes.values()):
        raise SystemExit(f"manifest field {key!r} contains a malformed SHA-256")
print("PASS: embedded source provenance manifest is complete")
PY

log 'Checking preserved RK3588 boot artifacts.'
BOOT_SCRIPT=$(find "$MNT/boot" -maxdepth 2 -type f -name 'boot.scr' -print -quit 2>/dev/null || true)
[ -n "$BOOT_SCRIPT" ] || fail 'Armbian /boot/boot.scr is missing'
KERNEL=$(find "$MNT/boot" -maxdepth 2 -type f \( -name Image -o -name 'vmlinuz-*' \) -print -quit 2>/dev/null || true)
[ -n "$KERNEL" ] || fail 'Boot kernel image is missing'
DTB=$(find "$MNT/boot" -type f -name 'rk3588-orangepi-5-plus.dtb' -print -quit 2>/dev/null || true)
[ -n "$DTB" ] || fail 'Orange Pi 5 Plus RK3588 device tree is missing'
log "Boot script: $(printf '%s' "$BOOT_SCRIPT" | sed "s|^$MNT||")"
log "Kernel: $(printf '%s' "$KERNEL" | sed "s|^$MNT||")"
log "Device tree: $(printf '%s' "$DTB" | sed "s|^$MNT||")"

log 'Checking kernel configuration and AMDGPU module.'
CONFIG=$(find "$MNT/boot" -maxdepth 1 -type f -name 'config-*' -print -quit 2>/dev/null || true)
[ -n "$CONFIG" ] || fail 'Installed kernel config was not found in /boot'
grep -Eq '^CONFIG_DRM_AMDGPU=(m|y)$' "$CONFIG" || fail 'CONFIG_DRM_AMDGPU is not enabled'
grep -Fqx 'CONFIG_DRM_AMDGPU_USERPTR=y' "$CONFIG" || fail 'CONFIG_DRM_AMDGPU_USERPTR is not enabled'
grep -Fqx 'CONFIG_HSA_AMD=y' "$CONFIG" || fail 'CONFIG_HSA_AMD is not enabled'
AMDGPU=$(find "$MNT/lib/modules" -type f \( -name amdgpu.ko -o -name amdgpu.ko.xz -o -name amdgpu.ko.zst -o -name amdgpu.ko.gz \) -print -quit 2>/dev/null || true)
[ -n "$AMDGPU" ] || fail 'Installed kernel modules do not contain amdgpu.ko'
log "AMDGPU module: $(printf '%s' "$AMDGPU" | sed "s|^$MNT||")"

log 'Checking Vega20 firmware.'
FIRMWARE=$(find "$MNT/lib/firmware/amdgpu" "$MNT/usr/lib/firmware/amdgpu" -maxdepth 1 -type f -name 'vega20_*' -print -quit 2>/dev/null || true)
[ -n "$FIRMWARE" ] || fail 'No Vega20 firmware blobs are installed'
log "Vega20 firmware sample: $(printf '%s' "$FIRMWARE" | sed "s|^$MNT||")"

log 'Checking headless diagnostics and runtime packages.'
for rel in \
  usr/bin/python3 \
  usr/bin/lspci \
  usr/bin/vulkaninfo \
  usr/local/lib/mi50-bringup/mi50-bringup-collect.py \
  usr/local/lib/mi50-bringup/mi50-bringup-dashboard.py \
  usr/local/lib/mi50-bringup/check-mi50.sh \
  usr/local/sbin/mi50-bringup \
  usr/local/sbin/mi50-bringup-collect \
  usr/local/sbin/mi50-bringup-dashboard \
  etc/profile.d/mi50-bringup.sh \
  etc/systemd/system/mi50-bringup-collect.service; do
  [ -e "$MNT/$rel" ] || fail "Missing image integration file: /$rel"
done
[ -L "$MNT/etc/systemd/system/multi-user.target.wants/mi50-bringup-collect.service" ] \
  || fail 'Boot-time diagnostic collection service is not enabled'
[ -x "$MNT/usr/local/sbin/mi50-bringup-collect" ] || fail 'Diagnostic collector is not executable'
[ -x "$MNT/usr/local/sbin/mi50-bringup-dashboard" ] || fail 'ncurses dashboard is not executable'

log 'Headless MI50 image integrity audit passed.'
