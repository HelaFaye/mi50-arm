#!/usr/bin/env python3
"""Validate the AArch64 KFD GET_VERSION ioctl ABI and expected non-KFD ENOTTY boundary.

This deliberately opens /dev/null, not /dev/kfd. Under qemu-user it validates
the ARM64 userspace ioctl encoding and the host-kernel error path only; it does
not emulate KFD, an AMDGPU device, or GPU execution.
"""
import ctypes
import errno
import fcntl
import os
import platform

machine = platform.machine().lower()
if machine not in {"aarch64", "arm64"}:
    raise SystemExit(f"expected ARM64 userspace, found {machine!r}")


class KfdGetVersionArgs(ctypes.Structure):
    _fields_ = [
        ("major_version", ctypes.c_uint32),
        ("minor_version", ctypes.c_uint32),
    ]


size = ctypes.sizeof(KfdGetVersionArgs)
if size != 8:
    raise SystemExit(f"KFD GET_VERSION UAPI struct must be 8 bytes, got {size}")
if KfdGetVersionArgs.major_version.offset != 0 or KfdGetVersionArgs.minor_version.offset != 4:
    raise SystemExit("KFD GET_VERSION UAPI field offsets do not match the Linux ABI")

# Linux asm-generic ioctl encoding: _IOC(_IOC_READ, 'K', 0x01, 8).
request = (2 << 30) | (size << 16) | (ord("K") << 8) | 0x01
if request != 0x80084B01:
    raise SystemExit(f"unexpected AMDKFD_IOC_GET_VERSION request: 0x{request:08x}")

fd = os.open("/dev/null", os.O_RDWR | os.O_CLOEXEC)
try:
    try:
        fcntl.ioctl(fd, request, bytearray(size), True)
    except OSError as exc:
        if exc.errno != errno.ENOTTY:
            raise SystemExit(
                f"non-KFD descriptor returned errno {exc.errno}, expected ENOTTY"
            ) from exc
    else:
        raise SystemExit("non-KFD descriptor unexpectedly accepted KFD GET_VERSION")
finally:
    os.close(fd)

print("PASS: ARM64 KFD GET_VERSION structure layout (8 bytes)")
print("PASS: AMDKFD_IOC_GET_VERSION encoding is 0x80084b01")
print("PASS: non-KFD descriptor returns ENOTTY at the ioctl boundary")
print("LIMIT: this does not emulate /dev/kfd, KFD version negotiation, an MI50, or GPU execution")
