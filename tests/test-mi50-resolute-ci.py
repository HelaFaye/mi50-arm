#!/usr/bin/env python3
"""Static policy checks for the local-first Resolute image build and releases."""
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import time
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen


RETRYABLE_HTTP_STATUS = {500, 502, 503, 504}


def fetch_pinned_source(url, *, attempts=4, opener=urlopen, sleeper=time.sleep):
    """Fetch immutable upstream source, retrying only transient HTTP 5xx responses."""
    if attempts < 1:
        raise ValueError("attempts must be positive")
    request = Request(url, headers={"User-Agent": "mi50-arm-ci"})
    for attempt in range(1, attempts + 1):
        try:
            with opener(request, timeout=45) as response:
                return response.read().decode("utf-8")
        except HTTPError as exc:
            if exc.code not in RETRYABLE_HTTP_STATUS or attempt == attempts:
                raise
            delay = min(2 ** (attempt - 1), 8)
            print(
                f"Transient HTTP {exc.code} fetching pinned source; "
                f"retrying in {delay}s ({attempt}/{attempts - 1})"
            )
            sleeper(delay)
    raise RuntimeError("pinned-source fetch exhausted retries")


def test_pinned_source_fetch_retries_only_transient_http_errors():
    calls = 0

    class Response:
        def __enter__(self):
            return self

        def __exit__(self, *_):
            return False

        def read(self):
            return b"immutable pinned source"

    def transient_then_success(request, timeout):
        nonlocal calls
        calls += 1
        if calls < 3:
            raise HTTPError(request.full_url, 503, "temporary backend overload", None, None)
        return Response()

    result = fetch_pinned_source(
        "https://example.invalid/pinned-source",
        opener=transient_then_success,
        sleeper=lambda _: None,
    )
    if result != "immutable pinned source" or calls != 3:
        raise SystemExit("Transient HTTP 503 retry regression failed")

    missing_calls = 0

    def missing_source(request, timeout):
        nonlocal missing_calls
        missing_calls += 1
        raise HTTPError(request.full_url, 404, "not found", None, None)

    try:
        fetch_pinned_source(
            "https://example.invalid/missing-source",
            opener=missing_source,
            sleeper=lambda _: None,
        )
    except HTTPError as exc:
        if exc.code != 404:
            raise
    else:
        raise SystemExit("Pinned-source fetch unexpectedly accepted an HTTP 404")
    if missing_calls != 1:
        raise SystemExit("Pinned-source fetch retried a permanent HTTP 404")
    print("PASS: pinned-source fetch retries transient HTTP 5xx and rejects HTTP 404 immediately")


test_pinned_source_fetch_retries_only_transient_http_errors()

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/mi50-resolute-image.yml"
CI_WORKFLOW = ROOT / ".github/workflows/ci.yml"
BUILDER = ROOT / "scripts/ci-build-mi50-resolute-image.sh"
LOCAL_RUNNER = ROOT / "scripts/run-mi50-resolute-image-local.sh"
STORAGE_CHECKER = ROOT / "scripts/mi50-docker-storage.sh"
VERIFIER = ROOT / "scripts/verify-mi50-resolute-image.sh"
ELF_CHECKER = ROOT / "scripts/check-mi50-image-elf-deps.py"
DOC = ROOT / "docs/MI50-IMAGE-CI.md"
READINESS = ROOT / "docs/RELEASE-READINESS.md"
ARMBIAN_TMP_PATCH = ROOT / "armbian/patches/0001-armbian-docker-tmp-bind-tmpfs.patch"
KERNEL_FAMILY_CONFIG = ROOT / "armbian/config/sources/families/rockchip-rk3588.conf"
PATCH_LOG_CHECKER = ROOT / "scripts/verify-armbian-kernel-patch-log.py"
PATCH_LOG_TEST = ROOT / "tests/test-armbian-kernel-patch-log.py"
PREFIX_PROVENANCE = ROOT / "scripts/mi50-prefix-provenance.py"
PREFIX_PROVENANCE_TEST = ROOT / "tests/test-mi50-prefix-provenance.py"
SBOM_GENERATOR = ROOT / "scripts/create-mi50-resolute-sbom.py"
NOTICE_COLLECTOR = ROOT / "scripts/create-mi50-resolute-notice-bundle.sh"
SBOM_TEST = ROOT / "tests/test-mi50-resolute-sbom.py"

for path in (WORKFLOW, CI_WORKFLOW, BUILDER, LOCAL_RUNNER, STORAGE_CHECKER, VERIFIER,
             ELF_CHECKER, DOC, READINESS, ARMBIAN_TMP_PATCH, KERNEL_FAMILY_CONFIG,
             PATCH_LOG_CHECKER, PATCH_LOG_TEST, PREFIX_PROVENANCE,
             PREFIX_PROVENANCE_TEST, SBOM_GENERATOR, NOTICE_COLLECTOR, SBOM_TEST):
    if not path.is_file():
        raise SystemExit(f"Required MI50 image-build file is missing: {path.relative_to(ROOT)}")

workflow = WORKFLOW.read_text()
ci_workflow = CI_WORKFLOW.read_text()
builder = BUILDER.read_text()
local_runner = LOCAL_RUNNER.read_text()
storage_checker = STORAGE_CHECKER.read_text()
verifier = VERIFIER.read_text()
doc = DOC.read_text()
readiness = READINESS.read_text()
armbian_tmp_patch = ARMBIAN_TMP_PATCH.read_text()
kernel_family_config = KERNEL_FAMILY_CONFIG.read_text()

# A first image or patch build has no isolated clean checkout yet;
# update_armbian_checkout creates it, so nothing may require it beforehand.
clean_update = 'update_armbian_checkout "$CLEAN"'
if builder.count(clean_update) != 1:
    raise SystemExit("The isolated Armbian checkout must be created/updated exactly once")
before_clean_update = builder.split(clean_update, 1)[0]
if re.search(r'\$CLEAN/\.git', before_clean_update):
    raise SystemExit("The builder requires the isolated Armbian checkout before creating it (first build fails)")
if 'fail "Refusing to use non-Git Armbian path: $path"' not in builder:
    raise SystemExit("update_armbian_checkout must still refuse a non-Git Armbian path")

if 'declare -g KERNELBRANCH="commit:faea3d7bf80f735e5d82e7aff9702cf9001fdb07"' not in kernel_family_config:
    raise SystemExit("Orange Pi 5 Plus current family override must pin Linux 6.18.70")

old_mount = '[".tmp"]="docker_kind_linux=anonymous docker_kind_darwin=anonymous"'
new_mount = '[".tmp"]="docker_kind_linux=bind docker_kind_darwin=anonymous"'
if old_mount not in armbian_tmp_patch or new_mount not in armbian_tmp_patch:
    raise SystemExit("Armbian compatibility patch must change only the Linux .tmp mount from anonymous to bind")
armbian_ref_match = re.search(
    r"(?m)^ARMBIAN_REF=\$\{MI50_ARMBIAN_REF:-([0-9a-f]{40})\}$",
    builder,
)
if not armbian_ref_match:
    raise SystemExit("Could not extract the immutable default Armbian ref from the image builder")
armbian_ref = armbian_ref_match.group(1)
armbian_url = (
    "https://raw.githubusercontent.com/armbian/build/"
    f"{armbian_ref}/lib/functions/host/mountpoints.sh"
)
try:
    armbian_source = fetch_pinned_source(armbian_url)
except (URLError, TimeoutError, UnicodeDecodeError) as exc:
    raise SystemExit(
        f"Could not fetch the pinned Armbian mountpoints.sh at {armbian_ref}: {exc}"
    ) from exc

if armbian_source.count(old_mount) != 1:
    raise SystemExit(
        "The pinned Armbian source does not contain exactly one expected "
        f"anonymous .tmp mount assignment: {armbian_url}"
    )
if new_mount in armbian_source:
    raise SystemExit(
        "The pinned Armbian source already contains the MI50-specific .tmp bind assignment"
    )

patch_lines = ARMBIAN_TMP_PATCH.read_text().splitlines(keepends=True)
removed_lines = [
    line[1:]
    for line in patch_lines
    if line.startswith("-") and not line.startswith("---")
]
added_lines = [
    line[1:]
    for line in patch_lines
    if line.startswith("+") and not line.startswith("+++")
]
if len(removed_lines) != 1 or len(added_lines) != 1:
    raise SystemExit("Armbian .tmp patch must contain exactly one removed and one added source line")
old_line, new_line = removed_lines[0], added_lines[0]
if armbian_source.count(old_line) != 1:
    raise SystemExit(
        "The exact pinned Armbian source does not contain the patch's removed line exactly once: "
        f"{armbian_url}"
    )
if new_line in armbian_source:
    raise SystemExit("The exact pinned Armbian source already contains the replacement line")
if old_mount not in old_line or new_mount not in new_line:
    raise SystemExit("Armbian .tmp patch lines do not implement the required anonymous-to-bind change")

with tempfile.TemporaryDirectory(prefix="mi50-armbian-tmp-patch-") as tmp:
    fixture = Path(tmp) / "lib/functions/host/mountpoints.sh"
    fixture.parent.mkdir(parents=True)
    fixture.write_text(armbian_source)
    subprocess.run(["git", "-C", tmp, "init", "-q"], check=True)
    checked = subprocess.run(
        ["git", "-C", tmp, "apply", "--unidiff-zero", "--check", str(ARMBIAN_TMP_PATCH)],
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    if checked.returncode:
        raise SystemExit(
            "Armbian .tmp compatibility patch failed git apply --unidiff-zero --check "
            f"against pinned upstream source {armbian_ref}: {checked.stdout}"
        )
    applied = subprocess.run(
        ["git", "-C", tmp, "apply", "--unidiff-zero", str(ARMBIAN_TMP_PATCH)],
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    if applied.returncode:
        raise SystemExit(
            "Armbian .tmp compatibility patch failed to apply against pinned "
            f"upstream source {armbian_ref}: {applied.stdout}"
        )
    expected_source = armbian_source.replace(old_line, new_line, 1)
    if fixture.read_text() != expected_source:
        raise SystemExit(
            "Armbian .tmp compatibility patch changed content outside the "
            "single exact mount assignment"
        )
    reversed_check = subprocess.run(
        [
            "git", "-C", tmp, "apply", "--unidiff-zero",
            "--reverse", "--check", str(ARMBIAN_TMP_PATCH),
        ],
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    if reversed_check.returncode:
        raise SystemExit(
            "Armbian .tmp compatibility patch did not reverse cleanly against "
            f"pinned upstream source {armbian_ref}: {reversed_check.stdout}"
        )
    reversed_apply = subprocess.run(
        ["git", "-C", tmp, "apply", "--unidiff-zero", "--reverse", str(ARMBIAN_TMP_PATCH)],
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    if reversed_apply.returncode or fixture.read_text() != armbian_source:
        raise SystemExit(
            "Armbian .tmp compatibility patch did not restore the exact pinned "
            f"upstream source {armbian_ref}: {reversed_apply.stdout}"
        )

print(
    "PASS: Armbian .tmp patch applies, changes only the exact mount assignment, "
    f"and reverses against pinned framework source {armbian_ref}"
)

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
    "https://github.com/gregkh/linux/archive/faea3d7bf80f735e5d82e7aff9702cf9001fdb07.tar.gz",
    "SUBLEVEL = 70",
    "patches/0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts.patch",
    "patches/0002-amdgpu-log-vega20-sriov-detection.patch",
    "amdgpu_ttm.o",
    "amdgpu_virt.o",
    "amdgpu_device.o",
    "resolute-arm64-customizer:",
):
    if token not in ci_workflow:
        raise SystemExit(f"Hosted CI is missing required ARM64/kernel check: {token}")

for token in (
    "mi50-discovery-qemu:",
    "docker/setup-qemu-action@v3",
    "platforms: arm64",
    "timeout-minutes: 30",
    "ubuntu:26.04",
    "tests/test-mi50-kfd-abi.py",
    "tests/test-check-mi50.sh",
    "tests/test-mi50-power-cap.sh",
    "tests/fixtures/mi50-resolute/run-customizer-inside-resolute.sh",
):
    if token not in ci_workflow:
        raise SystemExit(f"ARM64 QEMU job is missing a protocol or runtime-path test: {token}")

for token in (
    "scripts/build-rocm-arm64-cross.sh",
    "scripts/mi50-prefix-provenance.py",
    "PREFIX_INPUTS_SHA_VERSION=2",
    "rocm_prefix_inputs_digest_version",
    "rocm_prefix_inputs_sha256",
    "kernel-patches-to-git",
    "PUSH_TO_GITHUB=",
    "PUSH_TO_REPO=",
    "KERNEL_FAMILY_CONFIG_REL=userpatches/config/sources/families/rockchip-rk3588.conf",
    "scripts/prepare-mi50-resolute-image.sh",
    "ARMBIAN_BUILD_ARGS=(mi50-resolute PREFER_DOCKER=yes)",
    './compile.sh "${ARMBIAN_BUILD_ARGS[@]}"',
    "PREFER_DOCKER=yes",
    "scripts/verify-mi50-resolute-image.sh",
    "amdgpu_ttm.o",
    "KERNEL_SOURCE_REF=commit:faea3d7bf80f735e5d82e7aff9702cf9001fdb07",
    "KERNEL_FAMILY_CONFIG_REL=userpatches/config/sources/families/rockchip-rk3588.conf",
    "kernel_family_config_sha256",
    "rocm_prefix_source_commit",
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
    "MIN_FREE_GIB=50",
    "MIN_FREE_GIB=10",
    'case "$MODE" in rocm|image|patch)',
    "prepare_image_tmpfs()",
    "prepare_image_tmpfs",
    "log-kernel-patches-to-git-*.log.ans",
    "verify-armbian-kernel-patch-log.py",
    "USERPATCH_KERNEL_DIR",
    "general-can-4",
    "general-can-5",
    "general-can-6",
    ".mi50-ci-prefix-manifest",
    "PREFIX_INPUTS_SHA",
    "Recognized an interrupted --no-checkout clone",
    "rev-parse --path-format=absolute --git-path index",
    "worktree_entry=$(find",
    'IMAGE_TMP_PATCH="$REPO_ROOT/armbian/patches/0001-armbian-docker-tmp-bind-tmpfs.patch"',
    'git -C "$CLEAN" apply --unidiff-zero --check "$IMAGE_TMP_PATCH"',
    'git -C "$CLEAN" apply --unidiff-zero "$IMAGE_TMP_PATCH"',
    'git -C "$CLEAN" apply --unidiff-zero --reverse --check "$IMAGE_TMP_PATCH"',
    'git -C "$CLEAN" apply --unidiff-zero --reverse "$IMAGE_TMP_PATCH"',
    'MI50_ARMBIAN_TMPFS_SIZE:-4G',
    'mode=1777,dev,exec,nosuid',
    'findmnt -T "$IMAGE_TMP_PATH"',
    'cleanup_image_tmp_mount',
    'sudo -n umount "$IMAGE_TMP_PATH"',
    '[ -t 0 ] && [ -t 2 ] && ! sudo -n true',
    'Sudo authorization expired; refreshing it for temporary workspace cleanup.',
    'if [ "$IMAGE_TMPFS_MOUNTED" -eq 0 ] && [ "$IMAGE_TMP_PATCH_APPLIED" -eq 1 ]; then',
    'Leaving the Armbian .tmp source patch applied because its tmpfs is still mounted.',
    'armbian_tmp_mount_patch_sha256',
    'Checked directory OK for mount options',
    "/armbian/.tmp ('main temporary dir')",
):
    if token not in builder:
        raise SystemExit(f"Shared image builder is missing a required operation or manifest field: {token}")

# Armbian builds the ~16 GiB Resolute image inside .tmp; the default 4 GiB tmpfs
# filled up and turned the image's ext4 read-only. The default backing must be
# a disk-backed scratch filesystem large enough for the image.
for token in (
    "IMAGE_TMP_BACKING=${MI50_ARMBIAN_TMP_BACKING:-disk}",
    "MI50_ARMBIAN_TMP_DISK_SIZE:-48G",
    'mkfs.ext4 -q -F -m 0 -L mi50-armbian-tmp "$IMAGE_TMP_DISK"',
    'sudo -n mount -o loop,dev,exec,nosuid "$IMAGE_TMP_DISK" "$IMAGE_TMP_PATH"',
    'sudo -n chmod 1777 "$IMAGE_TMP_PATH"',
    'rm -f -- "$IMAGE_TMP_DISK"',
    # The .tmp mount holds a loop device; Armbian's container only gets loop
    # nodes that exist at launch, so a free one must exist before it starts.
    "free_loop=$(sudo -n losetup -f)",
    '[ -b "$free_loop" ]',
):
    if token not in builder:
        raise SystemExit(f"Disk-backed Armbian .tmp workspace is missing: {token}")
if "MI50_ARMBIAN_TMP_BACKING" not in local_runner or "MI50_ARMBIAN_TMP_DISK_SIZE" not in local_runner:
    raise SystemExit("The local runner must document the Armbian .tmp backing options")

# Armbian's Docker stage outlives sudo's default timestamp; without a keepalive
# its cleanup and the image audit hit "sudo: a password is required".
keepalive = local_runner.split("sudo_keepalive() {", 1)
if len(keepalive) != 2:
    raise SystemExit("The local runner must keep the operator's sudo timestamp alive during builds")
if "sudo -n -v" not in keepalive[1].split("}", 1)[0]:
    raise SystemExit("The sudo keepalive must refresh without prompting (sudo -n -v)")
check_only_exit = local_runner.index('log "Preflight passed for mode')
if local_runner.index('sudo_keepalive "$$" &') < check_only_exit:
    raise SystemExit("The sudo keepalive must start only after the --check-only exit")
if "trap 'kill \"$SUDO_KEEPALIVE_PID\"" not in local_runner:
    raise SystemExit("The sudo keepalive must be stopped when the runner exits")

# A reused (cached) kernel package leaves no patch/compile lines in the image
# run's log. Kernel evidence must come from the retained log that built the
# exact installed package, and every kernel check must read that log.
kernel_checks = builder.split('KERNEL_PKG_VERSION=$(grep -o \'linux-image-current-rockchip64 = [^ ]*\' "$BUILD_LOG_TEXT"', 1)
if len(kernel_checks) != 2:
    raise SystemExit("The builder must identify the kernel package installed in the image")
kernel_checks = kernel_checks[1].split("log \"Running read-only image audit", 1)[0]
for token in (
    'KERNEL_EVIDENCE_DIR="$AREA/kernel-build-logs"',
    "if grep -Fq 'Building kernel' \"$BUILD_LOG_TEXT\"; then",
    'KERNEL_LOG=$KERNEL_EVIDENCE',
    'cp -f -- "$BUILD_LOG" "$KERNEL_EVIDENCE"',
    'grep -Fq "$KERNEL_PKG_VERSION" "$KERNEL_LOG_TEXT"',
):
    if token not in kernel_checks:
        raise SystemExit(f"Kernel evidence handling is missing: {token}")
for marker in ("0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts",
               "rk3588-1302-mi50-drm-rockchip-dw-hdmi-qp-attach-hdmi-connector",
               "rk3588-1301-drm-dw-hdmi-qp-HDMI-2.0-scrambling", "amdgpu_ttm.o"):
    if not re.search(re.escape(marker) + r"'? \"\$KERNEL_LOG_TEXT\"", kernel_checks):
        raise SystemExit(f"Kernel evidence check must read the kernel build log: {marker}")
if "Kernel build log shows the retired rk3588-1301/1302 HDMI patches" not in kernel_checks:
    raise SystemExit("Kernel evidence must reject a log that applies the retired HDMI patches")

# Armbian's .log.ans logs carry ANSI colour codes inside values such as
# KERNELBRANCH^[[0m=^[[0;34m'..., so no log check may grep a raw .ans log.
if "sed 's/\\x1b\\[[0-9;]*m//g'" not in builder.split("plain_log() {", 1)[-1].split("}", 1)[0]:
    raise SystemExit("plain_log must strip ANSI colour codes from Armbian logs")
for raw in ('"$BUILD_LOG"', '"$KERNEL_LOG"', '"$PATCH_LOG"'):
    for line in builder.splitlines():
        if re.search(r"\bgrep\b", line) and raw in line:
            raise SystemExit(f"Log checks must read the plain-text copy, not {raw}: {line.strip()}")
if 'cp -f -- "$BUILD_LOG" "$KERNEL_EVIDENCE"' in kernel_checks and \
        kernel_checks.index('cp -f -- "$BUILD_LOG" "$KERNEL_EVIDENCE"') < kernel_checks.index("amdgpu_ttm.o"):
    raise SystemExit("A kernel build log may be retained only after its checks pass")
if '"armbian_kernel_build_log"' not in builder or '"kernel_package_version"' not in builder:
    raise SystemExit("The manifest must record the kernel package and the log that built it")


patch_validation = builder.split('if [ "$MODE" = patch ]; then\n  FAMILY_CONFIG_SOURCE=', 1)[1].split(
    'if [ "$MODE" = rocm ]; then\n  PREFIX_INPUTS_SHA=', 1
)[0]
for token in (
    "kernel-patches-to-git",
    "PUSH_TO_GITHUB=",
    "PUSH_TO_REPO=",
    "KERNEL_SOURCE_REF",
    "USERPATCH_KERNEL_DIR",
    "general-can-4",
    "general-can-5",
    "general-can-6",
    "log-kernel-patches-to-git-*.log.ans",
    "verify-armbian-kernel-patch-log.py",
    "prepare_image_tmpfs",
    "cleanup_image_tmp_mount",
):
    if token not in patch_validation:
        raise SystemExit(f"Patch-only validation is missing a required guard: {token}")

patch_log_checker = PATCH_LOG_CHECKER.read_text()
for token in (
    "PATCH_ONLY is set, stopping.",
    "RETIRED_PATCHES",
    "rk3588-1302-mi50-drm-rockchip-dw-hdmi-qp-attach-hdmi-connector",
    "Done patching kernel",
    "FAILED",
    "Summary of failed patches",
    "with problems",
    "No changes detected!",
    "Press\\s+<ENTER>",
):
    if token not in patch_log_checker:
        raise SystemExit(f"Armbian patch-log verifier is missing required check: {token}")


image_validation = builder.split('PREFIX="$WORK_ROOT/target-rocm"', 1)[1].split(
    "log 'Preparing the isolated Armbian Resolute profile and overlay.'", 1
)[0]
for token in (
    'verify',
    '--manifest "$PREFIX_MANIFEST"',
    '--source-root "$REPO_ROOT"',
    '--rocm-version "$ROCM_VER"',
    '--armbian-ref "$ARMBIAN_REF"',
    '--legacy-source-label "$MI50_PREFIX_LEGACY_SOURCE_LABEL"',
    'PREFIX_INPUTS_SHA_VERIFIED_VERSION PREFIX_MI50_REPO_SHA PREFIX_INPUTS_SHA_VERIFIED',
    'MI50_PREFIX_PROVENANCE_ARGS+=(--legacy-source-label',
):
    if token not in image_validation:
        raise SystemExit(f"Image mode is missing a cached-prefix provenance check: {token}")

for token in ("MI50_REPO_SHA=%s", "ARMBIAN_REF=%s", "PREFIX_INPUTS_SHA_VERSION=2"):
    if token not in builder:
        raise SystemExit(f"ROCm prefix manifest does not record required provenance: {token}")


if 'index_path=$(git -C "$path" rev-parse --path-format=absolute --git-path index)' not in builder:
    raise SystemExit("Armbian checkout helper must resolve each Git index to an absolute path")

if 'GIT_BRANCH="detached-${GIT_SHA:0:12}"' not in local_runner:
    raise SystemExit("Local image runner must support a clean detached submodule pin.")
if "Detached HEAD is not accepted" in local_runner:
    raise SystemExit("Local image runner must not require a branch inside a pinned submodule.")

image_sudo_refresh = local_runner.split(
    'if [ "$MODE" = all ] || [ "$MODE" = image ]; then', 1
)[1].split("\nfi", 1)[0]
if "sudo -v" not in image_sudo_refresh:
    raise SystemExit("Interactive all/image builds must refresh sudo before the Armbian image stage")

if LOCAL_RUNNER.stat().st_mode & 0o111 == 0:
    raise SystemExit("Local image builder must be executable because the workflow and README invoke it directly.")

for token in (
    "[all|rocm|image|patch]",
    "--check-only",
    "CHECK_ONLY=1",
    "Preflight passed for mode",
    "--publish",
    "MI50_BUILDER_ROOT",
    "MIN_FREE_GIB=120",
    "MIN_FREE_GIB=50",
    "24 * 1024 * 1024",
    "clang --print-targets",
    "sudo -n losetup",
    "Refreshing sudo authorization before the Armbian Docker image stage",
    "sudo -v",
    "scripts/ci-build-mi50-resolute-image.sh",
    'ci-build-mi50-resolute-image.sh" patch',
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
    "rockchip-rk3588.conf",
    "kernel-patches-to-git",
    "Linux 6.18.70",
    "PREFIX_INPUTS_SHA",
    "rocm_prefix_source_commit",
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

# The ARM64 BLAS cross-build must be reproducible and must validate the
# target dynamic loader before invoking the full hipBLAS Fortran link.
CROSS_BUILDER = ROOT / "scripts/build-rocm-arm64-cross.sh"
cross_builder = CROSS_BUILDER.read_text()
PREPARE_IMAGE = ROOT / "scripts/prepare-mi50-resolute-image.sh"
prepare_image = PREPARE_IMAGE.read_text()
legacy_family_shas = (
    "648ee10ebfee30a11eada962c6a2561c5730ae30b52c239ed13add645e4062a9",  # Linux 6.18.67
    "2498517b19765c0c7d9afdb01ea05e00b48f1de89a5df614b857e6d5640fa97a",  # Linux 6.18.68
)
for label, script in (("patch mode", builder), ("image preparation", prepare_image)):
    for token in (
        *legacy_family_shas,
        "Migrating a recognized previous Linux 6.18 family override",
        'sha256sum "$FAMILY_CONFIG"',
        'cmp -s "$FAMILY_CONFIG_TMP" "$FAMILY_CONFIG"',
    ):
        if token not in script:
            raise SystemExit(f"{label} must migrate only the exact known previous family override: {token}")
    if '[ -L "$FAMILY_CONFIG" ]' not in script or '[ ! -f "$FAMILY_CONFIG" ]' not in script:
        raise SystemExit(f"{label} must reject symlink/non-regular family override paths")
for token in (
    "ROCM_CMAKE_COMMIT=d70c538dd6897b7a4d6006a625cc7cb51d7cbfcd",
    "LLVM_PROJECT_COMMIT=e5bf7e55c91490b07c49d8960fa7983d864936c4",
    "ROCR_RUNTIME_COMMIT=637eaec61186cc1f73480d99095ac4a3b2597242",
    "ROCMINFO_COMMIT=245f5e7d21f7a49c89a2ff304eaa80131c33dbf9",
    "HIP_COMMIT=4f263b6e90770c55c694af6beb0924db084b952f",
    "CLR_COMMIT=a9a80e791da96df2abca177321d11a0af5f1064a",
):
    if token not in cross_builder:
        raise SystemExit(f"ROCm cross-build is missing immutable source pin: {token}")
for token in (
    'lib/ld-linux-aarch64.so.1',
    'usr/lib/aarch64-linux-gnu/libc.so',
    '-Wl,--sysroot=$SYSROOT',
    '"-DCMAKE_SHARED_LINKER_FLAGS=$ld_flags"',
    '"-DCMAKE_MODULE_LINKER_FLAGS=$ld_flags"',
    'verify_blas_fortran_link()',
    'verify_blas_fortran_link',
    'aarch64-hip-gfortran',
):
    if token not in cross_builder:
        raise SystemExit(f"ROCm BLAS linker/sysroot validation is missing: {token}")
for token in (
    'opt/rocm/lib/librocblas.so',
    'opt/rocm/lib/libhipblas.so',
):
    if token not in prepare_image:
        raise SystemExit(f"Prepared image payload does not require BLAS library: {token}")
for token in ('lib/librocblas.so', 'lib/libhipblas.so', 'gfx906'):
    if token not in verifier:
        raise SystemExit(f"Final image verifier does not require BLAS/gfx906 artifact: {token}")


notice_collector = NOTICE_COLLECTOR.read_text()
for token in (
    "losetup --find --show --read-only --partscan",
    "mount -o ro,noload",
    "rocm_source_commits",
    "rocm-source-licenses",
    "kernel-source-licenses",
    "linux-kernel-worktree",
    "mi50_find_kernel_source",
    "mi50_copy_kernel_licenses",
    "kernel_source_ref",
    "os-package-and-firmware",
    "create-mi50-resolute-sbom.py",
    "mi50-resolute-notices-",
):
    if token not in notice_collector:
        raise SystemExit(f"Image notice collector is missing required artifact evidence: {token}")
if 'bash "$REPO_ROOT/scripts/create-mi50-resolute-notice-bundle.sh"' not in builder:
    raise SystemExit("Image builder does not invoke the artifact-bound SBOM/notice collector.")
for token in (
    "create-mi50-resolute-sbom.py",
    "mi50-image-sbom.spdx.json",
    "mi50-resolute-notices-",
    "README-notices.txt",
    "sha256sum",
):
    if token not in notice_collector:
        raise SystemExit(f"Image notice collector does not stage required SBOM/notice assets: {token}")
for token in (
    "README-notices.txt",
    "mi50-image-sbom.spdx.json",
    "mi50-resolute-notices-",
    "sha256sum --check",
):
    if token not in local_runner:
        raise SystemExit(f"Local pre-release gate does not require verified SBOM/notice assets: {token}")

for token in (
    "SPDX 2.3 inventory",
    "exact pinned-source and installed license",
    "NOASSERTION",
):
    if token not in doc:
        raise SystemExit(f"Image build documentation omits SBOM/notice publication requirements: {token}")

print("PASS: ordinary CI is separate from the manual full-image workflow")
if "PREFER_DOCKER=yes" not in builder:
    raise SystemExit("The Armbian image build must use the supported Docker container path")
for script in (local_runner, builder):
    if 'source "$REPO_ROOT/scripts/mi50-docker-storage.sh"' not in script:
        raise SystemExit("Both MI50 entry points must use the shared Docker/containerd storage preflight")
for token in (
    "docker info --format '{{.DockerRootDir}}'",
    "MI50_CONTAINERD_ROOT",
    "min_primary=50",
    "min_metadata=10",
    "containerd image/snapshot storage",
    "Docker data root",
):
    if token not in storage_checker:
        raise SystemExit(f"Shared containerd storage preflight is missing a capacity guard: {token}")
if 'FAMILY_CONFIG_TMP="$FAMILY_CONFIG.tmp.$$"' not in builder:
    raise SystemExit("Family config staging must use a process-unique temporary filename")
if "Native Armbian image assembly" in local_runner or "NO_HOST_RELEASE_CHECK=yes" in builder or "OFFLINE_WORK=yes" in builder:
    raise SystemExit("The Docker image build must not use the unsupported native-host bypass")

print("PASS: local builder checks Docker access/storage, host resources, and read-only image-audit permissions")
print("PASS: local builder validates the alpha manifest before optional GitHub publication")
print("PASS: included components and image-integrity checks are explicit alpha gates")
print("PASS: beta and release-candidate promotions require exact-image hardware evidence")
print("PASS: image integrity, rootfs dependency, and MI50 integration audits are wired")
prefix_provenance = PREFIX_PROVENANCE.read_text()
for token in (
    "LEGACY_MI50_REPO_SHA",
    "LEGACY_LABEL_SUFFIX",
    "prefix_inputs_sha_v2",
    "prefix_inputs_sha_v1",
    "PREFIX_INPUTS_SHA_VERSION",
    "legacy prefix requires the validated Carbide historical source-path label",
):
    if token not in prefix_provenance:
        raise SystemExit(f"MI50 prefix provenance checker is missing a required guard: {token}")

# Optional downstream distribution hooks must be tied to a clean, immutable
# Git checkout and remain separate from the shared kernel/ROCm platform layer.
DOWNSTREAM_HELPER = ROOT / "scripts/mi50-downstream-layer.sh"
DOWNSTREAM_TEST = ROOT / "tests/test-mi50-downstream-layer.sh"
PREPARE_IMAGE = ROOT / "scripts/prepare-mi50-resolute-image.sh"
for path in (DOWNSTREAM_HELPER, DOWNSTREAM_TEST, PREPARE_IMAGE):
    if not path.is_file():
        raise SystemExit(f"Downstream image-layer contract file is missing: {path.relative_to(ROOT)}")

downstream_helper = DOWNSTREAM_HELPER.read_text()
prepare_image = PREPARE_IMAGE.read_text()
for token in (
    "MI50_DOWNSTREAM_ID",
    "MI50_DOWNSTREAM_REPOSITORY",
    "MI50_DOWNSTREAM_COMMIT",
    "MI50_DOWNSTREAM_HOOK_PATH",
    "MI50_DOWNSTREAM_HOOK_SHA256",
    "MI50_DOWNSTREAM_PAYLOAD_PATH",
    "MI50_DOWNSTREAM_PAYLOAD_NAME",
    "MI50_DOWNSTREAM_PAYLOAD_SHA256",
    "payload_present",
    "regular, non-symlink file",
    "status --porcelain --untracked-files=all",
    "remote get-url origin",
    "ls-files --error-unmatch",
    "realpath -e",
    "bash -n",
):
    if token not in downstream_helper:
        raise SystemExit(f"Downstream source validation is missing a required guard: {token}")
for script in (local_runner, builder, prepare_image):
    if "mi50-downstream-layer.sh" not in script or "mi50_validate_downstream_layer" not in script:
        raise SystemExit("Every image entry point must validate an optional downstream layer.")
if '"downstream_layer": downstream_layer' not in builder:
    raise SystemExit("The image provenance manifest must record the optional downstream layer.")
for token in (
    "MI50_DOWNSTREAM_HOOK_ABS",
    "MI50_DOWNSTREAM_PAYLOAD_ABS",
    "mi50-downstream-payload-",
    "MI50_DOWNSTREAM_PAYLOAD_SHA256",
    "mi50-downstream-",
    "DOWNSTREAM_BEGIN_MARKER",
    "cmp -s",
    "previous downstream image layer remains",
):
    if token not in prepare_image:
        raise SystemExit(f"Downstream image staging is missing its safety/idempotence guard: {token}")
if "tests/test-mi50-downstream-layer.sh" not in ci_workflow:
    raise SystemExit("The standard CI workflow must run the downstream layer validation fixture.")
print("PASS: downstream distro customization is clean, pinned, hash-verified, ordered after the core, and recorded in image provenance")

# Patch mode (which Carbide's `build` runs before image mode) must retire the
# exact CAN override and HDMI fix an earlier preparation staged, before it
# refuses unexpected empty overrides. It used to fail on a builder prepared for
# the previous pin.
RETIRE_HELPER = ROOT / "scripts/mi50-retired-kernel-patches.sh"
if patch_validation.find("mi50_retire_kernel_userpatches") < 0 or \
        patch_validation.find("mi50_retire_kernel_userpatches") > patch_validation.find("EMPTY_OVERRIDES"):
    raise SystemExit("Patch mode must retire staged CAN/HDMI workarounds before checking empty overrides")
with tempfile.TemporaryDirectory(prefix="mi50-retire-") as tmp:
    tmp = Path(tmp)
    armbian = tmp / "armbian"
    (armbian / "patch/kernel/archive/rockchip64-6.18").mkdir(parents=True)
    userdir = tmp / "userpatches/kernel/archive/rockchip64-6.18"
    userdir.mkdir(parents=True)
    fixture = ROOT / "tests/fixtures/retired-rk3588-1302-mi50-drm-rockchip-dw-hdmi-qp-attach-hdmi-connector.patch"
    script = ('fail() { echo "FAIL: $*" >&2; exit 1; }; log() { echo "LOG: $*"; }; '
              f'source "{RETIRE_HELPER}"; mi50_retire_kernel_userpatches "$1" "$2"')

    def retire():
        return subprocess.run(["bash", "-c", script, "retire", str(armbian), str(userdir)],
                              capture_output=True, text=True)

    hdmi = userdir / "rk3588-1302-mi50-drm-rockchip-dw-hdmi-qp-attach-hdmi-connector.patch"
    can = userdir / "general-can-1-skb-make-echo-skb-freeing-safe-in-any-IRQ-contex.patch"
    keep = userdir / "0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts.patch"
    shutil.copyfile(fixture, hdmi)
    can.write_bytes(b"")
    keep.write_text("keep\n")
    res = retire()
    if res.returncode != 0 or hdmi.exists() or can.exists() or not keep.exists():
        raise SystemExit(f"retirement did not remove exactly the staged workarounds: {res.stdout}{res.stderr}")
    hdmi.write_text("local edit\n")
    res = retire()
    if res.returncode == 0 or not hdmi.exists() or "not the exact retired MI50 HDMI build fix" not in res.stderr:
        raise SystemExit("retirement accepted or deleted a modified HDMI fix")
    hdmi.unlink()
    (armbian / "patch/kernel/archive/rockchip64-6.18/rk3588-1301-drm-dw-hdmi-qp-HDMI-2.0-scrambling.patch").write_text("x\n")
    res = retire()
    if res.returncode == 0 or "still ships rk3588-1301" not in res.stderr:
        raise SystemExit("retirement accepted an Armbian ref that still ships rk3588-1301")
print("PASS: patch and image modes retire exactly the staged CAN/HDMI workarounds")
