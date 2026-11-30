#!/usr/bin/env python3
"""Static safety checks for the manual self-hosted Resolute rebuild workflow."""
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/mi50-resolute-image.yml"
BUILDER = ROOT / "scripts/ci-build-mi50-resolute-image.sh"
VERIFIER = ROOT / "scripts/verify-mi50-resolute-image.sh"
ELF_CHECKER = ROOT / "scripts/check-mi50-image-elf-deps.py"
DOC = ROOT / "docs/MI50-IMAGE-CI.md"

for path in (WORKFLOW, BUILDER, VERIFIER, ELF_CHECKER, DOC):
    if not path.is_file():
        raise SystemExit(f"Required MI50 CI file is missing: {path.relative_to(ROOT)}")

workflow = WORKFLOW.read_text()
builder = BUILDER.read_text()
verifier = VERIFIER.read_text()
doc = DOC.read_text()

for token in (
    "workflow_dispatch:",
    "push:",
    "claude/wonderful-mendel-d4h4r7",
    "tests/test-mi50-resolute-*",
    "rebuild_rocm:",
    "github.event_name == 'push' || inputs.rebuild_rocm",
    "needs: validate_source",
    "needs: [validate_source, rebuild_rocm]",
    "self-hosted, linux, x64, mi50-image-builder",
    "timeout-minutes: 360",
    "actions/upload-artifact@v4",
    "mi50-resolute-orangepi5-plus-",
    "MI50_IMAGE_REPORT_DIR:",
    "compression-level: 0",
):
    if token not in workflow:
        raise SystemExit(f"Workflow is missing required control: {token}")

for token in (
    "COMMON_TOOLS=(git python3 readelf findmnt tar patch sha256sum file)",
    "MODE_TOOLS=(clang clang++ ld.lld llvm-objcopy llvm-strip cmake ninja pkg-config qemu-aarch64-static mmdebstrap)",
    "MODE_TOOLS=(docker zstd fdisk blkid losetup mount umount mountpoint)",
    "STAGE=\"$AREA/mi50-resolute-stage\"",
    "Invalidating stale image staging tree after successful ROCm rebuild",
    "rm -rf -- \"$STAGE\"",
    "scripts/build-rocm-arm64-cross.sh",
    "scripts/prepare-mi50-resolute-image.sh",
    "./compile.sh mi50-resolute",
    "scripts/verify-mi50-resolute-image.sh",
    "0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts",
    "amdgpu_gtt_mgr.o",
    "zstd -t",
    'cp -f "$COMPRESSED" "$MANIFEST" "$IMAGE_SHA_FILE" "$COMPRESSED_SHA_FILE" "$REPORT_DIR/"',
    "REPORT_FREE_KB",
    "REQUIRED_FREE_KB",
    "120 * 1024 * 1024",
    ".mi50-ci-prefix-manifest",
    "PREFIX_INPUTS_SHA",
):
    if token not in builder:
        raise SystemExit(f"Builder is missing required operation or guard: {token}")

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
        raise SystemExit(f"Image verifier is missing required assertion: {token}")

for token in ("DT_NEEDED", "readelf", "resolve_in_root", "/usr/lib"):
    if token not in ELF_CHECKER.read_text():
        raise SystemExit(f"Rootfs dependency checker is missing required behavior: {token}")

if "uploaded as one GitHub Actions" not in doc:
    raise SystemExit("Documentation must explain that the compressed image is published as a workflow artifact")
if "raw image remains on the self-hosted builder" not in doc:
    raise SystemExit("Documentation must explain that the raw image remains on persistent builder storage")
if "exactly one online runner" not in doc:
    raise SystemExit("Documentation must explain the single-runner persistent-workspace constraint")

print("PASS: path-filtered default-branch pushes and manual rebuild controls are wired")
print("PASS: compressed image and verification report are staged for artifact upload")
print("PASS: manual rebuild workflow is self-hosted, sequenced, and bounded")
print("PASS: cross-build and Armbian image stages are both wired")
print("PASS: image audit covers identity, integrity, ROCm, and MI50 integration")
print("PASS: cross-build and Resolute ELF dependency regression tests are wired")
print("PASS: build output retention and runner requirements are documented")
