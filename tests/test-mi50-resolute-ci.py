#!/usr/bin/env python3
"""Static policy checks for the local-first Resolute image build and releases."""
from pathlib import Path
import re
import subprocess
import tempfile
from urllib.error import URLError
from urllib.request import Request, urlopen

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/mi50-resolute-image.yml"
CI_WORKFLOW = ROOT / ".github/workflows/ci.yml"
BUILDER = ROOT / "scripts/ci-build-mi50-resolute-image.sh"
LOCAL_RUNNER = ROOT / "scripts/run-mi50-resolute-image-local.sh"
VERIFIER = ROOT / "scripts/verify-mi50-resolute-image.sh"
ELF_CHECKER = ROOT / "scripts/check-mi50-image-elf-deps.py"
DOC = ROOT / "docs/MI50-IMAGE-CI.md"
READINESS = ROOT / "docs/RELEASE-READINESS.md"
ARMBIAN_TMP_PATCH = ROOT / "armbian/patches/0001-armbian-docker-tmp-bind-tmpfs.patch"

for path in (WORKFLOW, CI_WORKFLOW, BUILDER, LOCAL_RUNNER, VERIFIER,
             ELF_CHECKER, DOC, READINESS, ARMBIAN_TMP_PATCH):
    if not path.is_file():
        raise SystemExit(f"Required MI50 image-build file is missing: {path.relative_to(ROOT)}")

workflow = WORKFLOW.read_text()
ci_workflow = CI_WORKFLOW.read_text()
builder = BUILDER.read_text()
local_runner = LOCAL_RUNNER.read_text()
verifier = VERIFIER.read_text()
doc = DOC.read_text()
readiness = READINESS.read_text()
armbian_tmp_patch = ARMBIAN_TMP_PATCH.read_text()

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
    request = Request(armbian_url, headers={"User-Agent": "mi50-arm-ci"})
    with urlopen(request, timeout=45) as response:
        armbian_source = response.read().decode("utf-8")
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

with tempfile.TemporaryDirectory(prefix="mi50-armbian-tmp-patch-") as tmp:
    fixture = Path(tmp) / "lib/functions/host/mountpoints.sh"
    fixture.parent.mkdir(parents=True)
    fixture.write_text(armbian_source)
    subprocess.run(["git", "-C", tmp, "init", "-q"], check=True)
    checked = subprocess.run(
        ["git", "-C", tmp, "apply", "--check", str(ARMBIAN_TMP_PATCH)],
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    if checked.returncode:
        patch_lines = ARMBIAN_TMP_PATCH.read_text().splitlines()
        context_lines = [line[1:] for line in patch_lines if line.startswith(" ")]
        removed_lines = [line[1:] for line in patch_lines if line.startswith("-")]
        relevant_lines = [
            f"{number}: {line!r}"
            for number, line in enumerate(armbian_source.splitlines(keepends=True), start=1)
            if "ARMBIAN_MOUNTPOINTS_DESC_DICT" in line or '[".tmp"]' in line
        ]
        raw_patch = ARMBIAN_TMP_PATCH.read_bytes()
        normalized_patch = Path(tmp) / "normalized.patch"
        normalized_patch.write_text(ARMBIAN_TMP_PATCH.read_text())
        normalized_check = subprocess.run(
            ["git", "-C", tmp, "apply", "--check", str(normalized_patch)],
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        added_lines = [
            line[1:]
            for line in ARMBIAN_TMP_PATCH.read_text().splitlines(keepends=True)
            if line.startswith("+") and not line.startswith("+++")
        ]
        assignment_lines = [
            line
            for line in armbian_source.splitlines(keepends=True)
            if old_mount in line
        ]
        zero_context_check = None
        if len(added_lines) == 1 and len(assignment_lines) == 1:
            zero_patch = Path(tmp) / "zero-context.patch"
            zero_patch.write_text(
                "diff --git a/lib/functions/host/mountpoints.sh b/lib/functions/host/mountpoints.sh\n"
                "--- a/lib/functions/host/mountpoints.sh\n"
                "+++ b/lib/functions/host/mountpoints.sh\n"
                "@@ -31 +31 @@\n"
                + "-" + assignment_lines[0]
                + "+" + added_lines[0]
            )
            zero_context_check = subprocess.run(
                ["git", "-C", tmp, "apply", "--unidiff-zero", "--check", str(zero_patch)],
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
            )
        raise SystemExit(
            "Armbian .tmp compatibility patch failed git apply --check against "
            f"the exact pinned upstream source ({armbian_ref}): {checked.stdout}"
            + "\\nRelevant upstream lines (repr):\\n"
            + "\\n".join(relevant_lines)
            + f"\\nPatch context lines (repr): {context_lines!r}"
            + f"\\nPatch removed lines (repr): {removed_lines!r}"
            + f"\\nRaw patch CR bytes: {raw_patch.count(bytes([13]))}; LF bytes: {raw_patch.count(bytes([10]))}"
            + f"\\nNormalized patch check rc={normalized_check.returncode}: {normalized_check.stdout}"
            + f"\\nAssignment lines matched={len(assignment_lines)}; added patch lines={len(added_lines)}"
            + (
                f"\\nZero-context check rc={zero_context_check.returncode}: {zero_context_check.stdout}"
                if zero_context_check is not None
                else "\\nZero-context check was not generated because the match was not unique"
            )
        )
    applied = subprocess.run(
        ["git", "-C", tmp, "apply", str(ARMBIAN_TMP_PATCH)],
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    if applied.returncode:
        raise SystemExit(
            "Armbian .tmp compatibility patch failed git apply against the "
            f"exact pinned upstream source ({armbian_ref}): {applied.stdout}"
        )
    patched_source = fixture.read_text()
    expected_source = armbian_source.replace(old_mount, new_mount, 1)
    if patched_source != expected_source:
        raise SystemExit(
            "Armbian .tmp compatibility patch changed content outside the "
            "single intended mount assignment"
        )
    reversed_check = subprocess.run(
        ["git", "-C", tmp, "apply", "--reverse", "--check", str(ARMBIAN_TMP_PATCH)],
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    if reversed_check.returncode:
        raise SystemExit(
            "Armbian .tmp compatibility patch did not reverse cleanly against "
            f"the pinned upstream source: {reversed_check.stdout}"
        )
    reversed_apply = subprocess.run(
        ["git", "-C", tmp, "apply", "--reverse", str(ARMBIAN_TMP_PATCH)],
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )
    if reversed_apply.returncode or fixture.read_text() != armbian_source:
        raise SystemExit(
            "Armbian .tmp compatibility patch did not restore the exact pinned "
            f"upstream source: {reversed_apply.stdout}"
        )

print(
    "PASS: Armbian .tmp patch applies, changes only the intended assignment, "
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
    "https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.18.tar.xz",
    "amdgpu_ttm.o",
    "resolute-arm64-customizer:",
):
    if token not in ci_workflow:
        raise SystemExit(f"Hosted CI is missing required ARM64/kernel check: {token}")

for token in (
    "scripts/build-rocm-arm64-cross.sh",
    "scripts/prepare-mi50-resolute-image.sh",
    "ARMBIAN_BUILD_ARGS=(mi50-resolute PREFER_DOCKER=yes)",
    './compile.sh "${ARMBIAN_BUILD_ARGS[@]}"',
    "PREFER_DOCKER=yes",
    "docker info --format '{{.DockerRootDir}}'",
    "MIN_DOCKER_FREE_GIB=50",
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
    "MIN_FREE_GIB=50",
    "docker info --format '{{.DockerRootDir}}'",
    "MIN_DOCKER_FREE_GIB=50",
    ".mi50-ci-prefix-manifest",
    "PREFIX_INPUTS_SHA",
    "Recognized an interrupted --no-checkout clone",
    "rev-parse --path-format=absolute --git-path index",
    "worktree_entry=$(find",
    'IMAGE_TMP_PATCH="$REPO_ROOT/armbian/patches/0001-armbian-docker-tmp-bind-tmpfs.patch"',
    'git -C "$CLEAN" apply --check "$IMAGE_TMP_PATCH"',
    'MI50_ARMBIAN_TMPFS_SIZE:-4G',
    'mode=1777,dev,exec,nosuid',
    'findmnt -T "$IMAGE_TMP_PATH"',
    'cleanup_image_tmp_mount',
    'sudo -n umount "$IMAGE_TMP_PATH"',
    'armbian_tmp_mount_patch_sha256',
    'Checked directory OK for mount options',
    "/armbian/.tmp ('main temporary dir')",
):
    if token not in builder:
        raise SystemExit(f"Shared image builder is missing a required operation or manifest field: {token}")


image_validation = builder.split('PREFIX="$WORK_ROOT/target-rocm"', 1)[1].split(
    "log 'Preparing the isolated Armbian Resolute profile and overlay.'", 1
)[0]
for token in (
    'CURRENT_MI50_REPO_SHA=$(git -C "$REPO_ROOT" rev-parse HEAD)',
    'grep -Fqx "MI50_REPO_SHA=$CURRENT_MI50_REPO_SHA" "$PREFIX_MANIFEST"',
    'grep -Fqx "ARMBIAN_REF=$ARMBIAN_REF" "$PREFIX_MANIFEST"',
):
    if token not in image_validation:
        raise SystemExit(f"Image mode is missing a cached-prefix provenance check: {token}")

for token in ("MI50_REPO_SHA=%s", "ARMBIAN_REF=%s"):
    if token not in builder:
        raise SystemExit(f"ROCm prefix manifest does not record required provenance: {token}")


if 'index_path=$(git -C "$path" rev-parse --path-format=absolute --git-path index)' not in builder:
    raise SystemExit("Armbian checkout helper must resolve each Git index to an absolute path")

if 'GIT_BRANCH="detached-${GIT_SHA:0:12}"' not in local_runner:
    raise SystemExit("Local image runner must support a clean detached submodule pin.")
if "Detached HEAD is not accepted" in local_runner:
    raise SystemExit("Local image runner must not require a branch inside a pinned submodule.")

if LOCAL_RUNNER.stat().st_mode & 0o111 == 0:
    raise SystemExit("Local image builder must be executable because the workflow and README invoke it directly.")

for token in (
    "[all|rocm|image]",
    "--check-only",
    "CHECK_ONLY=1",
    "Preflight passed for mode",
    "--publish",
    "MI50_BUILDER_ROOT",
    "MIN_FREE_GIB=120",
    "MIN_FREE_GIB=50",
    "24 * 1024 * 1024",
    "docker info --format '{{.DockerRootDir}}'",
    "MIN_DOCKER_FREE_GIB=50",
    "clang --print-targets",
    "sudo -n losetup",
    "Refreshing sudo authorization before the Armbian Docker image stage",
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
if "PREFER_DOCKER=yes" not in builder:
    raise SystemExit("The Armbian image build must use the supported Docker container path")
for script in (local_runner, builder):
    if "docker info --format '{{.DockerRootDir}}'" not in script or "MIN_DOCKER_FREE_GIB=50" not in script:
        raise SystemExit("Image preflight must verify Docker daemon access and separate Docker storage")
if "Native Armbian image assembly" in local_runner or "NO_HOST_RELEASE_CHECK=yes" in builder or "OFFLINE_WORK=yes" in builder:
    raise SystemExit("The Docker image build must not use the unsupported native-host bypass")

print("PASS: local builder checks Docker access/storage, host resources, and read-only image-audit permissions")
print("PASS: local builder validates the alpha manifest before optional GitHub publication")
print("PASS: included components and image-integrity checks are explicit alpha gates")
print("PASS: beta and release-candidate promotions require exact-image hardware evidence")
print("PASS: image integrity, rootfs dependency, and MI50 integration audits are wired")