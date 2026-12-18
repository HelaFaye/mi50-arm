#!/usr/bin/env bash
set -Eeuo pipefail

[ "$(dpkg --print-architecture)" = arm64 ]
mkdir -p /tmp/overlay /tmp/payload-root/opt/rocm/{bin,llvm/bin,lib}
cp /workspace/armbian/image/overlay/mi50-customize-image-resolute.sh \
  /tmp/overlay/mi50-customize-image.sh
cp -a /workspace/armbian/image/overlay/etc /tmp/overlay/
cp -a /workspace/armbian/image/overlay/usr /tmp/overlay/
chmod 0755 /tmp/overlay/mi50-customize-image.sh \
  /tmp/overlay/usr/local/sbin/mi50-set-power-cap \
  /tmp/overlay/usr/local/sbin/mi50-add-users-to-gpu-groups

# --root enables units offline without starting systemd in this container.
cat > /usr/local/sbin/systemctl <<'EOF'
#!/bin/sh
if [ "$1" = "--root=/" ] && [ "$2" = "enable" ]; then
  printf '%s\n' "$*" > /run/mi50-systemctl-test.log
  shift 2
elif [ "$1" = "disable" ] && [ "$2" = "--now" ]; then
  exit 0
else
  exit 2
fi
for unit in "$@"; do
  case "$unit" in
    mi50-power-cap.service)
      mkdir -p /etc/systemd/system/multi-user.target.wants
      ln -sfn ../mi50-power-cap.service /etc/systemd/system/multi-user.target.wants/mi50-power-cap.service
      ;;
    mi50-device-access.timer)
      mkdir -p /etc/systemd/system/timers.target.wants
      ln -sfn ../mi50-device-access.timer /etc/systemd/system/timers.target.wants/mi50-device-access.timer
      ;;
    *) exit 2 ;;
  esac
done
EOF
chmod 0755 /usr/local/sbin/systemctl

for rel in \
  opt/rocm/bin/hipcc \
  opt/rocm/bin/rocminfo \
  opt/rocm/llvm/bin/clang \
  opt/rocm/llvm/bin/clang++; do
  mkdir -p "/tmp/payload-root/$(dirname "$rel")"
  printf '#!/bin/sh\nexit 0\n' > "/tmp/payload-root/$rel"
  chmod 0755 "/tmp/payload-root/$rel"
done
ln -s ../llvm/bin/clang /tmp/payload-root/opt/rocm/bin/amdclang
ln -s ../llvm/bin/clang++ /tmp/payload-root/opt/rocm/bin/amdclang++
printf 'test shared object placeholder\n' > /tmp/payload-root/opt/rocm/lib/libamdhip64.so.6
printf 'test shared object placeholder\n' > /tmp/payload-root/opt/rocm/lib/libhsa-runtime64.so.1
ln -s libamdhip64.so.6 /tmp/payload-root/opt/rocm/lib/libamdhip64.so
ln -s libhsa-runtime64.so.1 /tmp/payload-root/opt/rocm/lib/libhsa-runtime64.so

tar -C /tmp/payload-root -czf /tmp/overlay/mi50-rocm-arm64.tar.gz opt/rocm

/tmp/overlay/mi50-customize-image.sh resolute rockchip64 orangepi5-plus yes

[ -x /opt/rocm/bin/hipcc ]
[ -x /opt/rocm/bin/rocminfo ]
[ "$(readlink /opt/rocm/bin/amdclang)" = "../llvm/bin/clang" ]
[ "$(readlink /opt/rocm/bin/amdclang++)" = "../llvm/bin/clang++" ]
[ -f /etc/mi50-rocm.env ]
[ -f /etc/profile.d/mi50-rocm.sh ]
[ -f /etc/ld.so.conf.d/mi50-rocm.conf ]
[ -f /etc/udev/rules.d/70-mi50-rocm.rules ]
[ -f /etc/systemd/system/mi50-power-cap.service ]
[ -f /etc/systemd/system/mi50-device-access.timer ]
grep -Fq -- '--root=/ enable mi50-power-cap.service mi50-device-access.timer' \
  /run/mi50-systemctl-test.log
[ -L /etc/systemd/system/multi-user.target.wants/mi50-power-cap.service ]
[ -L /etc/systemd/system/timers.target.wants/mi50-device-access.timer ]

for package in libdrm2 libdrm-amdgpu1 libelf1t64 libnuma1 libzstd1 zlib1g; do
  # shellcheck disable=SC2016 # dpkg-query needs its own format variable expansion.
  [ "$(dpkg-query -W -f='${db:Status-Status}' "$package")" = installed ]
done

# Validate the installed unit and udev syntax with the actual ARM64 tools.
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends systemd udev passwd
systemd-analyze verify \
  /etc/systemd/system/mi50-power-cap.service \
  /etc/systemd/system/mi50-device-access.service \
  /etc/systemd/system/mi50-device-access.timer
udevadm verify /etc/udev/rules.d/70-mi50-rocm.rules
printf 'PASS: systemd unit files and udev rules parse on ARM64 userspace\n'

# The installed login profile must provide the target ROCm environment without
# adding duplicate PATH entries when a shell sources it more than once.
env -i HOME=/root PATH=/usr/bin:/bin /bin/bash --noprofile --norc -c '
  . /etc/profile.d/mi50-rocm.sh
  . /etc/profile.d/mi50-rocm.sh
  [ "$ROCM_PATH" = /opt/rocm ]
  [ "$HIP_PATH" = /opt/rocm ]
  [ "$HIP_PLATFORM" = amd ]
  [ "$HSA_USERPTR_FOR_PAGED_MEM" = 0 ]
  [ "$(printf "%s" "$PATH" | tr ":" "\\n" | grep -xc /opt/rocm/bin)" -eq 1 ]
  [ "$(printf "%s" "$PATH" | tr ":" "\\n" | grep -xc /opt/rocm/llvm/bin)" -eq 1 ]
'
printf 'PASS: login ROCm environment and PATH setup is idempotent\n'

# Exercise the real first-boot group helper in this disposable ARM64 container.
getent group video >/dev/null || groupadd --system video
getent group render >/dev/null || groupadd --system render
useradd --uid 4242 --no-create-home --shell /bin/bash mi50-qemu-test
useradd --uid 4243 --no-create-home --shell /usr/sbin/nologin mi50-qemu-nologin
rm -f /var/lib/mi50-rocm/device-groups-configured
/usr/local/sbin/mi50-add-users-to-gpu-groups
id -nG mi50-qemu-test | tr ' ' '\\n' | grep -Fxq video
id -nG mi50-qemu-test | tr ' ' '\\n' | grep -Fxq render
if id -nG mi50-qemu-nologin | tr ' ' '\\n' | grep -Eq '^(video|render)mkdir -p /tmp/unsafe-payload
printf x > /tmp/unsafe-payload/not-rocm.txt
tar -C /tmp/unsafe-payload -czf /tmp/overlay/mi50-rocm-arm64.tar.gz .
if /tmp/overlay/mi50-customize-image.sh resolute rockchip64 orangepi5-plus yes \
    >/tmp/mi50-invalid-payload.log 2>&1; then
  echo "unsafe payload unexpectedly passed validation" >&2
  exit 1
fi
grep -q "payload contains unsafe paths" /tmp/mi50-invalid-payload.log

printf 'PASS: Resolute ARM64 apt dependency installation\n'
printf 'PASS: ROCm payload extraction and relative compiler aliases\n'
printf 'PASS: MI50 profile, udev, systemd, and helper installation\n'
printf 'PASS: unsafe archive path rejected\n'
; then
  echo 'nologin account was unexpectedly added to GPU groups' >&2
  exit 1
fi
[ -f /var/lib/mi50-rocm/device-groups-configured ]
SECOND_RUN=$(/usr/local/sbin/mi50-add-users-to-gpu-groups 2>&1)
[ -z "$SECOND_RUN" ]
printf 'PASS: first-boot GPU group assignment, nologin exclusion and idempotence\n'

# A payload containing anything outside opt/rocm must be rejected before use.
mkdir -p /tmp/unsafe-payload
printf x > /tmp/unsafe-payload/not-rocm.txt
tar -C /tmp/unsafe-payload -czf /tmp/overlay/mi50-rocm-arm64.tar.gz .
if /tmp/overlay/mi50-customize-image.sh resolute rockchip64 orangepi5-plus yes \
    >/tmp/mi50-invalid-payload.log 2>&1; then
  echo "unsafe payload unexpectedly passed validation" >&2
  exit 1
fi
grep -q "payload contains unsafe paths" /tmp/mi50-invalid-payload.log

printf 'PASS: Resolute ARM64 apt dependency installation\n'
printf 'PASS: ROCm payload extraction and relative compiler aliases\n'
printf 'PASS: MI50 profile, udev, systemd, and helper installation\n'
printf 'PASS: unsafe archive path rejected\n'
