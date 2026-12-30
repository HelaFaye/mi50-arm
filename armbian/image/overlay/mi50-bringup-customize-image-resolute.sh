#!/usr/bin/env bash
set -Eeuo pipefail

RELEASE=$1
LINUXFAMILY=$2
BOARD=$3
BUILD_DESKTOP=$4
OVERLAY=/tmp/overlay

fail() { printf '[mi50-bringup-customizer] ERROR: %s\n' "$*" >&2; exit 1; }
log() { printf '[mi50-bringup-customizer] %s\n' "$*"; }

[ "$(id -u)" -eq 0 ] || fail 'must run as root inside the Armbian target-rootfs chroot'
[ "$(dpkg --print-architecture)" = arm64 ] || fail 'target rootfs is not arm64'
[ "$RELEASE" = resolute ] || fail "expected Resolute target (found $RELEASE)"
[ "$BOARD" = orangepi5-plus ] || fail "expected orangepi5-plus target (found $BOARD)"
[ "$BUILD_DESKTOP" = no ] || fail "bring-up image must remain headless (BUILD_DESKTOP=$BUILD_DESKTOP)"
[ -d "$OVERLAY" ] || fail "missing Armbian userpatches overlay: $OVERLAY"

for file in \
  "$OVERLAY/mi50-bringup-collect.py" \
  "$OVERLAY/mi50-bringup-dashboard.py" \
  "$OVERLAY/check-mi50.sh" \
  "$OVERLAY/mi50-amdgpu-bar-guard.sh" \
  "$OVERLAY/mi50-vbios-identify.py" \
  "$OVERLAY/mi50-bringup-image.json" \
  "$OVERLAY/mi50-bringup-collect.service" \
  "$OVERLAY/mi50-bringup.sh"; do
  [ -s "$file" ] || fail "missing staged bring-up file: $file"
done

log 'Installing the headless diagnostic userspace.'
export DEBIAN_FRONTEND=noninteractive
apt-get update
# The Armbian firmware-full artifact is installed before this customizer.
# Do not add Ubuntu's split firmware package here: it conflicts with the
# Armbian-provided linux-firmware replacement and would break provenance.
# OpenCL through Mesa Rusticl (radeonsi) submits work through the amdgpu DRM
# interface, so it needs neither /dev/kfd nor PCIe AtomicOps, which the RK3588
# root complex does not complete. mesa-opencl-icd and clinfo are in universe.
apt-get install -y --no-install-recommends \
  python3 pciutils kmod ethtool openssh-server \
  libvulkan1 mesa-vulkan-drivers vulkan-tools \
  ocl-icd-libopencl1 mesa-opencl-icd clinfo
python3 -c 'import curses, json, pathlib, subprocess' || fail 'Python curses/stdlib support is unavailable'
command -v lspci >/dev/null 2>&1 || fail 'pciutils did not install lspci'
command -v modinfo >/dev/null 2>&1 || fail 'kmod did not install modinfo'
command -v clinfo >/dev/null 2>&1 || fail 'clinfo did not install'
[ -s /etc/OpenCL/vendors/rusticl.icd ] || fail 'mesa-opencl-icd did not install the Rusticl ICD'

firmware_found=0
for path in /usr/lib/firmware/amdgpu/vega20_* /lib/firmware/amdgpu/vega20_*; do
  if [ -e "$path" ] || [ -L "$path" ]; then
    firmware_found=1
    break
  fi
done
[ "$firmware_found" -eq 1 ] || fail 'Vega20 firmware blobs were not installed'



install -d -m 0755 /usr/local/lib/mi50-bringup
install -m 0755 "$OVERLAY/mi50-bringup-collect.py" /usr/local/lib/mi50-bringup/mi50-bringup-collect.py
install -m 0755 "$OVERLAY/mi50-bringup-dashboard.py" /usr/local/lib/mi50-bringup/mi50-bringup-dashboard.py
install -m 0755 "$OVERLAY/check-mi50.sh" /usr/local/lib/mi50-bringup/check-mi50.sh
install -m 0755 "$OVERLAY/mi50-vbios-identify.py" /usr/local/lib/mi50-bringup/mi50-vbios-identify.py
install -m 0644 "$OVERLAY/mi50-bringup-image.json" /etc/mi50-bringup-image.json
# Capture the actual target userspace package set, not only the source pins.
# This makes apt snapshot drift visible in the final image audit.
install -d -m 0755 /usr/share/mi50-bringup
dpkg-query -W -f='${binary:Package}\t${Version}\n' | LC_ALL=C sort \
  > /usr/share/mi50-bringup/installed-packages.tsv
chmod 0644 /usr/share/mi50-bringup/installed-packages.tsv
python3 - /etc/mi50-bringup-image.json /usr/share/mi50-bringup/installed-packages.tsv <<'PY'
import hashlib
import json
from pathlib import Path
import sys

manifest_path = Path(sys.argv[1])
packages_path = Path(sys.argv[2])
manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
manifest["rootfs_packages"] = {
    "manifest_path": "/usr/share/mi50-bringup/installed-packages.tsv",
    "sha256": hashlib.sha256(packages_path.read_bytes()).hexdigest(),
    "entries": sum(1 for _ in packages_path.open(encoding="utf-8")),
}
manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
PY
install -m 0644 "$OVERLAY/mi50-bringup-collect.service" /etc/systemd/system/mi50-bringup-collect.service
install -m 0644 "$OVERLAY/mi50-bringup.sh" /etc/profile.d/mi50-bringup.sh

# Load amdgpu only when every MI50 has its VRAM BAR assigned (after a
# Resizable BAR shrink to 256 MiB when the card supports one); see
# docs/HARDWARE.md. Kernel command line: mi50.bar_guard=off disables it.
install -m 0755 "$OVERLAY/mi50-amdgpu-bar-guard.sh" /usr/local/sbin/mi50-amdgpu-bar-guard
cat > /etc/modprobe.d/mi50-amdgpu-bar-guard.conf <<'MODPROBE'
# Installed by mi50-arm: refuse to load amdgpu while an MI50's BAR0 is unassigned.
install amdgpu /usr/local/sbin/mi50-amdgpu-bar-guard $CMDLINE_OPTS
MODPROBE
chmod 0644 /etc/modprobe.d/mi50-amdgpu-bar-guard.conf

cat > /usr/local/sbin/mi50-bringup-collect <<'SCRIPT'
#!/bin/sh
exec /usr/bin/python3 /usr/local/lib/mi50-bringup/mi50-bringup-collect.py "$@"
SCRIPT
cat > /usr/local/sbin/mi50-bringup-dashboard <<'SCRIPT'
#!/bin/sh
exec /usr/bin/python3 /usr/local/lib/mi50-bringup/mi50-bringup-dashboard.py "$@"
SCRIPT
cat > /usr/local/sbin/mi50-bringup <<'SCRIPT'
#!/bin/sh
/usr/local/sbin/mi50-bringup-collect "$@"
status=$?
[ "$status" -eq 0 ] || exit "$status"
exec /usr/local/sbin/mi50-bringup-dashboard
SCRIPT
cat > /usr/local/sbin/mi50-vbios-identify <<'SCRIPT'
#!/bin/sh
exec /usr/bin/python3 /usr/local/lib/mi50-bringup/mi50-vbios-identify.py "$@"
SCRIPT
chmod 0755 /usr/local/sbin/mi50-bringup /usr/local/sbin/mi50-bringup-collect /usr/local/sbin/mi50-bringup-dashboard \
  /usr/local/sbin/mi50-vbios-identify

install -d -m 0700 -o root -g root /var/log/mi50-bringup
# VBIOS backups (AMD proprietary firmware) live apart from shareable reports.
install -d -m 0700 -o root -g root /var/lib/mi50-bringup /var/lib/mi50-bringup/vbios
systemctl --root=/ enable mi50-bringup-collect.service
apt-get clean
log "Installed headless MI50 diagnostics: board=$BOARD release=$RELEASE family=$LINUXFAMILY"
log 'Automatic boot collection is enabled; run sudo mi50-bringup-dashboard for the ncurses view.'
