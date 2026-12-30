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
boot_chain = manifest.get("boot_chain")
if not isinstance(boot_chain, dict):
    raise SystemExit("manifest is missing boot_chain")
for key in ("u_boot_commit", "atf_commit", "rkbin_commit"):
    value = boot_chain.get(key, "")
    if len(value) != 40 or any(c not in "0123456789abcdef" for c in value):
        raise SystemExit(f"manifest does not contain an immutable boot_chain.{key}")
if boot_chain.get("u_boot_repository") != "https://github.com/u-boot/u-boot.git":
    raise SystemExit("manifest U-Boot repository is not the Armbian-selected mainline source")
if boot_chain.get("u_boot_ref") != "commit:" + boot_chain["u_boot_commit"]:
    raise SystemExit("manifest U-Boot ref is not pinned to its recorded commit")
if boot_chain.get("atf_repository") != "https://github.com/ARM-software/arm-trusted-firmware":
    raise SystemExit("manifest TF-A repository is not the Armbian-selected mainline source")
if boot_chain.get("atf_ref") != "commit:" + boot_chain["atf_commit"]:
    raise SystemExit("manifest TF-A ref is not pinned to its recorded commit")
if boot_chain.get("rkbin_repository") != "https://github.com/armbian/rkbin.git":
    raise SystemExit("manifest rkbin repository is not the selected Armbian source")
if boot_chain.get("rkbin_ref") != "commit:" + boot_chain["rkbin_commit"]:
    raise SystemExit("manifest rkbin ref is not pinned to its recorded commit")
if boot_chain.get("boot_scenario") != "tpl-blob-atf-mainline" or boot_chain.get("atf_compiled") is not True:
    raise SystemExit("manifest does not describe the RK3588 tpl-blob-atf-mainline boot scenario")
if boot_chain.get("ddr_blob") != "rk35/rk3588_ddr_lp4_2112MHz_lp5_2400MHz_v1.20_20250926.bin":
    raise SystemExit("manifest DDR blob does not match the RK3588 framework selection")
if "bl31_blob" in boot_chain:
    raise SystemExit("manifest still records a prebuilt BL31 blob; the mainline chain builds TF-A")
firmware = manifest.get("firmware")
if not isinstance(firmware, dict):
    raise SystemExit("manifest is missing firmware")
for key in ("armbian_firmware_commit", "linux_firmware_commit"):
    value = firmware.get(key, "")
    if len(value) != 40 or any(c not in "0123456789abcdef" for c in value):
        raise SystemExit(f"manifest does not contain an immutable firmware.{key}")
if firmware.get("armbian_firmware_repository") != "https://github.com/armbian/firmware.git":
    raise SystemExit("manifest Armbian firmware repository does not match the pinned Armbian firmware source")
if firmware.get("linux_firmware_repository") != "https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git":
    raise SystemExit("manifest Linux firmware repository does not match the canonical kernel.org source")
if firmware.get("armbian_firmware_ref") != "commit:" + firmware["armbian_firmware_commit"]:
    raise SystemExit("manifest Armbian firmware ref is not pinned to its recorded commit")
if firmware.get("linux_firmware_ref") != "tag:20261224":
    raise SystemExit("manifest Linux firmware tag does not match the pinned release")
if firmware.get("linux_firmware_commit") != "6569e83cfaab540272bc7ae4a28957a00e9f8d1a":
    raise SystemExit("manifest Linux firmware commit does not match the pinned release")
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
  usr/bin/clinfo \
  etc/OpenCL/vendors/rusticl.icd \
  usr/local/lib/mi50-bringup/mi50-bringup-collect.py \
  usr/local/lib/mi50-bringup/mi50-bringup-dashboard.py \
  usr/local/lib/mi50-bringup/check-mi50.sh \
  usr/local/sbin/mi50-amdgpu-bar-guard \
  usr/local/lib/mi50-bringup/mi50-vbios-identify.py \
  usr/local/sbin/mi50-vbios-identify \
  etc/modprobe.d/mi50-amdgpu-bar-guard.conf \
  usr/local/sbin/mi50-bringup \
  usr/local/sbin/mi50-bringup-collect \
  usr/local/sbin/mi50-bringup-dashboard \
  etc/profile.d/mi50-bringup.sh \
  etc/systemd/system/mi50-bringup-collect.service; do
  [ -e "$MNT/$rel" ] || fail "Missing image integration file: /$rel"
done
grep -Fqx 'export RUSTICL_ENABLE=radeonsi' "$MNT/etc/profile.d/mi50-bringup.sh" \
  || fail 'Bring-up profile does not enable Rusticl for radeonsi'
[ -L "$MNT/etc/systemd/system/multi-user.target.wants/mi50-bringup-collect.service" ] \
  || fail 'Boot-time diagnostic collection service is not enabled'
[ -x "$MNT/usr/local/sbin/mi50-bringup-collect" ] || fail 'Diagnostic collector is not executable'
[ -x "$MNT/usr/local/sbin/mi50-bringup-dashboard" ] || fail 'ncurses dashboard is not executable'
[ -x "$MNT/usr/local/sbin/mi50-amdgpu-bar-guard" ] || fail 'amdgpu BAR guard is not executable'
# shellcheck disable=SC2016 # $CMDLINE_OPTS is literal modprobe syntax
grep -Fqx 'install amdgpu /usr/local/sbin/mi50-amdgpu-bar-guard $CMDLINE_OPTS' \
  "$MNT/etc/modprobe.d/mi50-amdgpu-bar-guard.conf" || fail 'amdgpu BAR guard is not wired into modprobe'
[ -s "$MNT/usr/share/mi50-bringup/installed-packages.tsv" ] || fail 'Rootfs installed-package inventory is missing'
python3 - "$MNT/etc/mi50-bringup-image.json" "$MNT/usr/share/mi50-bringup/installed-packages.tsv" <<'PY'
import hashlib
import json
from pathlib import Path
import re
import sys

manifest = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
packages_path = Path(sys.argv[2])
packages = packages_path.read_text(encoding="utf-8").splitlines()
record = manifest.get("rootfs_packages", {})
digest = hashlib.sha256(packages_path.read_bytes()).hexdigest()
if record.get("sha256") != digest:
    raise SystemExit("installed package manifest SHA-256 does not match the image manifest")
if record.get("entries") != len(packages):
    raise SystemExit("installed package manifest entry count does not match the image manifest")
if not packages:
    raise SystemExit("installed package inventory is empty")
desktop = re.compile(
    r"^(plasma-desktop|kubuntu-desktop|ubuntu-desktop|ubuntu-desktop-minimal|"
    r"gnome-shell|gnome-session|xfce4|xserver-xorg-core|sddm|gdm3|lightdm)$"
)
unexpected = [line for line in packages if desktop.match(line.split("\t", 1)[0].split(":", 1)[0])]
if unexpected:
    raise SystemExit("headless image contains desktop packages: " + ", ".join(unexpected))
if manifest.get("rocm_payload_included") is not False:
    raise SystemExit("headless profile unexpectedly declares a ROCm payload")
print(f"PASS: {len(packages)} installed package versions recorded; no desktop meta/display manager packages")
PY
[ ! -d "$MNT/opt/rocm" ] || [ -z "$(find "$MNT/opt/rocm" -mindepth 1 -print -quit 2>/dev/null)" ] \
  || fail 'The headless image unexpectedly contains a populated /opt/rocm payload'
firmware_root=''
for root in "$MNT/lib/firmware/amdgpu" "$MNT/usr/lib/firmware/amdgpu"; do
  [ -d "$root" ] || continue
  if grep -q . < <(find "$root" -maxdepth 1 -name 'vega20_*' -print -quit); then
    firmware_root="$root"
    break
  fi
done
[ -n "$firmware_root" ] || fail 'The final image does not contain Vega20 firmware files'
log "Vega20 firmware directory: ${firmware_root#"$MNT"}"

log 'Headless MI50 image integrity audit passed.'
