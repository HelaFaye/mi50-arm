#!/usr/bin/env python3
"""Static policy checks for the local-first Resolute image build and releases."""
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/mi50-resolute-image.yml"
CI_WORKFLOW = ROOT / ".github/workflows/ci.yml"
BUILDER = ROOT / "scripts/ci-build-mi50-resolute-image.sh"
LOCAL_RUNNER = ROOT / "scripts/run-mi50-resolute-image-local.sh"
VERIFIER = ROOT / "scripts/verify-mi50-resolute-image.sh"
ELF_CHECKER = ROOT / "scripts/check-mi50-image-elf-deps.py"
DOC = ROOT / "docs/MI50-IMAGE-CI.md"
READINESS = ROOT / "docs/RELEASE-READINESS.md"

for path in (WORKFLOW, CI_WORKFLOW, BUILDER, LOCAL_RUNNER, VERIFIER,
             ELF_CHECKER, DOC, READINESS):
    if not path.is_file():
        raise SystemExit(f"Required MI50 image-build file is missing: {path.relative_to(ROOT)}")

workflow = WORKFLOW.read_text()
ci_workflow = CI_WORKFLOW.read_text()
builder = BUILDER.read_text()
local_runner = LOCAL_RUNNER.read_text()
verifier = VERIFIER.read_text()
doc = DOC.read_text()
readiness = READINESS.read_text()

# The image build workflow must not queue a large build on every push when no
# dedicated self-hosted runner is configured. Ordinary hosted CI remains active.
if not re.search(r"(?m)^on:\s*workflow_dispatch:", workflow):
    raise SystemExit("The expensive image workflow must remain manually dispatched")
if re.search(r"(?m)^  push:", workflow):
    raise SystemExit("The full image build must not run automatically on source pushes")

for token in (
    "self-hosted, linux, x64, mi50-image-builder",
    "timeout-minutes: 360",
    "needs: validate_source",
    "needs: [validate_source, rebuild_rocm]",
    "contents: write",
    "gh release create",
    "--prerelease",
    "mi50-resolute-alpha-",
    "ALPHA PRE-RELEASE 70/100",
    "MI50_IMAGE_REPORT_DIR:",
):
    if token not in workflow:
        raise SystemExit(f"Manual Actions image workflow is missing required control: {token}")

for token in (
    "mi50-kernel-object:",
    "ubuntu-24.04-arm",
    "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.18.tar.xz",
    "amdgpu_ttm.o",
    "resolute-arm64-customizer:",
):
    if token not in ci_workflow:
        raise SystemExit(f"Hosted CI is missing required ARM64/kernel check: {token}")

for token in (
    "scripts/build-rocm-arm64-cross.sh",
    "scripts/prepare-mi50-resolute-image.sh",
    "ARMBIAN_BUILD_ARGS=(mi50-resolute PREFER_DOCKER=no)",
    './compile.sh "${ARMBIAN_BUILD_ARGS[@]}"',
    "Native Armbian image assembly is officially supported on Armbian/Debian 13 (Trixie)",
    "scripts/verify-mi50-resolute-image.sh",
    "amdgpu_ttm.o",
    "zstd -t",
    "split -b 1800M -d -a 3",
    "REASSEMBLED_SHA",
    '"release_channel": "pre-release"',
    '"tier": "alpha"',
    '"score": 70',
    '"included_source_component_compile"',
    '"image_integrity"',
    '"orangepi5_plus_boot"',
    '"mi50_pcie_driver_kfd"',
    '"mi50_hip_workload"',
    '"status": "not_tested"',
    "MIN_FREE_GIB=120",
    "MIN_FREE_GIB=40",
    "PREFER_DOCKER=no",
    "VERSION_CODENAME",
    "Armbian/Debian 13 (Trixie)",
    "arch-test arm64",
    "dpkg-architecture",
    ".mi50-ci-prefix-manifest",
    "PREFIX_INPUTS_SHA",
    "Recognized an interrupted --no-checkout clone",
    "rev-parse --git-path index",
    "worktree_entry=$(find",
):
    if token not in builder:
        raise SystemExit(f"Shared image builder is missing a required operation or manifest field: {token}")

for token in (
    "[all|rocm|image]",
    "--check-only",
    "CHECK_ONLY=1",
    "Preflight passed for mode",
    "--publish",
    "MI50_BUILDER_ROOT",
    "MIN_FREE_GIB=120",
    "MIN_FREE_GIB=40",
    "24 * 1024 * 1024",
    "dpkg-architecture",
    "arch-test arm64",
    "clang --print-targets",
    "sudo -n losetup",
    "Refreshing sudo authorization before the native Armbian image stage",
    "sudo -v",
    "scripts/ci-build-mi50-resolute-image.sh",
    "gh auth status",
    "gh api",
    "gh release create",
    "mi50-resolute-alpha-",
    "readiness.get('tier') != 'alpha'",
    "readiness.get('score') != 70",
    "'required_cold_boots', 3",
    "'required_cold_starts', 5",
    "'required_hip_smoke_passes', 10",
    "'required_inference_soak_minutes') != 30",
    "'sha256_and_split_reassembly'",
    "'arm64_rocm_hip_core_prefix'",
    "'mi50_amdgpu_kernel_module'",
    "gpu_parity_passed",
    "score = sum(",
):
    if token not in local_runner:
        raise SystemExit(f"Local image runner is missing a preflight/build/publication control: {token}")

for token in (
    "sha256sum --check",
    "Disklabel type: gpt",
    "VERSION_CODENAME=resolute",
    "Machine:.*AArch64",
    "70-mi50-rocm.rules",
    "mi50-power-cap.service",
    "mi50-device-access.timer",
    "amdgpu.ko",
    "check-mi50-image-elf-deps.py",
):
    if token not in verifier:
        raise SystemExit(f"Image verifier is missing a required assertion: {token}")

for token in ("DT_NEEDED", "readelf", "resolve_in_root", "/usr/lib"):
    if token not in ELF_CHECKER.read_text():
        raise SystemExit(f"Rootfs dependency checker is missing required behavior: {token}")

for token in (
    "run-mi50-resolute-image-local.sh all",
    "run-mi50-resolute-image-local.sh all --publish",
    "24 GiB RAM",
    "120 GiB free",
    "manual-only",
    "RELEASE-READINESS.md",
    "ALPHA (70/100)",
    "beta and release-candidate",
):
    if token not in doc:
        raise SystemExit(f"Image build documentation is missing local-first or maturity guidance: {token}")

for token in (
    "Alpha",
    "70/100",
    "Beta",
    "85/100",
    "Release candidate",
    "100/100",
    "3 of 3 successful cold boots",
    "5 of 5 successful board cold-start checks",
    "10/10 successful",
    "30 minutes",
    "exact raw image SHA-256",
    "RC is not a stable release",
):
    if token not in readiness:
        raise SystemExit(f"Release-readiness policy is missing a quantified qualification rule: {token}")

print("PASS: ordinary CI is separate from the manual full-image workflow")
host_guard = local_runner.index("Native Armbian image assembly is officially supported on Armbian/Debian 13 (Trixie)")
dpkg_checks = local_runner.index("for cmd in zstd fdisk")
if host_guard > dpkg_checks:
    raise SystemExit("Local preflight must reject unsupported hosts before checking Debian-only tools")
image_guard_call = builder.index('if [ "$MODE" = image ]; then\n  require_native_armbian_host')
mode_tool_checks = builder.index('for cmd in "${COMMON_TOOLS[@]}"')
if image_guard_call > mode_tool_checks:
    raise SystemExit("Shared image builder must reject unsupported hosts before checking image tools")
for forbidden in ("NO_HOST_RELEASE_CHECK=yes", "OFFLINE_WORK=yes"):
    if forbidden in local_runner or forbidden in builder:
        raise SystemExit(f"Unsupported native-host bypass must not be used: {forbidden}")
if "docker " in local_runner or "PREFER_DOCKER=yes" in builder:
    raise SystemExit("The local image build must not require or invoke Docker")

print("PASS: local builder checks host resources, native Armbian prerequisites, and read-only mount permissions")
print("PASS: local builder validates the alpha manifest before optional GitHub publication")
print("PASS: included components and image-integrity checks are explicit alpha gates")
print("PASS: beta and release-candidate promotions require exact-image hardware evidence")
print("PASS: image integrity, rootfs dependency, and MI50 integration audits are wired")
