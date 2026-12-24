#!/usr/bin/env python3
"""End-to-end fixture test for the isolated Resolute image preparation script."""
from __future__ import annotations

import hashlib
import os
from pathlib import Path, PurePosixPath
import shutil
import struct
import subprocess
import tarfile
import tempfile

REPO = Path(__file__).resolve().parents[1]
PREPARE = REPO / "scripts/prepare-mi50-resolute-image.sh"
CUSTOMIZER_SOURCE = REPO / "armbian/image/overlay/mi50-customize-image-resolute.sh"
EXTENSION = REPO / "armbian/extensions/mi50-amdgpu.sh"
KERNEL_PATCH = REPO / "patches/0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts.patch"
KERNEL_FAMILY_CONFIG_SOURCE = REPO / "armbian/config/sources/families/rockchip-rk3588.conf"
DOWNSTREAM_HELPER = REPO / "scripts/mi50-downstream-layer.sh"
RETIRED_HDMI_FIX_NAME = "rk3588-1302-mi50-drm-rockchip-dw-hdmi-qp-attach-hdmi-connector.patch"
RETIRED_HDMI_FIX_FIXTURE = REPO / "tests/fixtures" / ("retired-" + RETIRED_HDMI_FIX_NAME)
# Exact bytes earlier preparations staged (from mi50-arm 48c9b33); the only
# content the retirement path may delete.
RETIRED_HDMI_FIX_SHA256 = "9286401141eaf09f5dd6d055b74a8bfbe04c0539ca47afd95a6a0a1b4c25170d"


def run(args, *, env=None, cwd=None):
    result = subprocess.run(
        args, cwd=cwd, env=env, text=True,
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
    )
    if result.returncode:
        raise RuntimeError(f"command failed ({result.returncode}): {args}\n{result.stdout}")
    return result.stdout


def init_git(path: Path, *, dirty: bool = False):
    path.mkdir(parents=True)
    run(["git", "init", "-q", str(path)])
    run(["git", "-C", str(path), "config", "user.name", "CI test"])
    run(["git", "-C", str(path), "config", "user.email", "ci@example.invalid"])
    (path / "tracked.txt").write_text("committed baseline\n")
    run(["git", "-C", str(path), "add", "tracked.txt"])
    run(["git", "-C", str(path), "commit", "-qm", "fixture baseline"])
    if dirty:
        (path / "tracked.txt").write_text("pre-existing local modification\n")
        (path / "curl_response").write_text("pre-existing untracked data\n")


def write_aarch64_elf(path: Path, *, executable=False):
    """Write a valid minimal ELF64 little-endian AArch64 header for readelf."""
    ident = b"\x7fELF" + bytes([2, 1, 1, 0, 0]) + bytes(7)
    header = struct.pack(
        "<HHIQQQIHHHHHH",
        1,       # ET_REL
        183,     # EM_AARCH64
        1,
        0, 0, 0,
        0,
        64,
        56,
        0,
        64,
        0,
        0,
    )
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(ident + header)
    path.chmod(0o755 if executable else 0o644)


def make_target_prefix(prefix: Path):
    for rel in ("bin/hipcc", "bin/rocminfo", "llvm/bin/clang", "llvm/bin/clang++"):
        write_aarch64_elf(prefix / rel, executable=True)

    # These two build-host-absolute aliases must be rewritten in the image copy.
    (prefix / "bin/amdclang").symlink_to("/host/build/prefix/llvm/bin/clang")
    (prefix / "bin/amdclang++").symlink_to("/host/build/prefix/llvm/bin/clang++")

    lib = prefix / "lib"
    lib.mkdir(parents=True, exist_ok=True)
    for soname in (
        "libamdhip64.so.6.3.42134-a9a80e7",
        "libhsa-runtime64.so.1.14.0",
        "librocblas.so.4.3",
        "libhipblas.so.2.3",
    ):
        (lib / soname).write_bytes(b"synthetic shared library placeholder\n")
    (lib / "libamdhip64.so").symlink_to("libamdhip64.so.6.3.42134-a9a80e7")
    (lib / "libhsa-runtime64.so").symlink_to("libhsa-runtime64.so.1.14.0")
    (lib / "librocblas.so").symlink_to("librocblas.so.4.3")
    (lib / "libhipblas.so").symlink_to("libhipblas.so.2.3")

    # Confirm the two known Windows-only dangling aliases are pruned, not used
    # as justification for ignoring arbitrary dangling runtime symlinks.
    (prefix / "hip/bin").mkdir(parents=True, exist_ok=True)
    (prefix / "hip/bin/hipcc.bat").symlink_to("../../bin/hipcc.bat")
    (prefix / "hip/bin/hipconfig.bat").symlink_to("../../bin/hipconfig.bat")


def main():
    for required in (PREPARE, CUSTOMIZER_SOURCE, EXTENSION, KERNEL_PATCH, KERNEL_FAMILY_CONFIG_SOURCE, DOWNSTREAM_HELPER):
        if not required.is_file():
            raise SystemExit(f"Required fixture source missing: {required}")
    prepare_text = PREPARE.read_text()
    if "./compile.sh mi50-resolute PREFER_DOCKER=yes" not in prepare_text:
        raise SystemExit("Preparation output must recommend Armbian's supported Docker build command.")
    if "NO_HOST_RELEASE_CHECK=yes" in prepare_text or "OFFLINE_WORK=yes" in prepare_text:
        raise SystemExit("Preparation output must not recommend unsupported native-host overrides.")

    with tempfile.TemporaryDirectory(prefix="mi50-resolute-prep-ci-") as tmp:
        tmp = Path(tmp)
        volume = tmp / "external-volume"
        area = volume / "ArmbianOPi5P"
        original = area / "build"
        clean = area / "build-mi50-clean"
        root = original / "cache/mi50-arm64-cross"
        prefix = root / "target-rocm"
        stage = area / "mi50-resolute-stage"

        volume.mkdir(parents=True)
        init_git(original, dirty=True)
        init_git(clean)
        # The pinned Armbian ref (3342199) no longer ships the CAN patch or the
        # rk3588-1301 HDMI series; it still ships the CAN 4/5/6 series.
        can_name = "general-can-1-skb-make-echo-skb-freeing-safe-in-any-IRQ-contex.patch"
        hdmi_series_name = "rk3588-1301-drm-dw-hdmi-qp-HDMI-2.0-scrambling.patch"
        core_dir = clean / "patch/kernel/archive/rockchip64-6.18"
        core_dir.mkdir(parents=True)
        (core_dir / "general-can-4-rockchip_canfd-prevent-TX-stall-on-echo-skb-fail.patch").write_text(
            "Subject: can: rockchip_canfd: prevent TX stall on echo skb fail\n")
        run(["git", "-C", str(clean), "add", "patch"])
        run(["git", "-C", str(clean), "commit", "-qm", "fixture Armbian 6.18 patches"])
        make_target_prefix(prefix)

        original_status_before = run(["git", "-C", str(original), "status", "--porcelain"])
        original_tracked_before = (original / "tracked.txt").read_bytes()
        original_untracked_before = (original / "curl_response").read_bytes()

        # A valid Git worktree may store .git as a file pointing to a separate
        # Git directory. Exercise that layout and invoke the script from an
        # unrelated working directory so source discovery cannot depend on cwd.
        mi50_source = tmp / "mi50-source-worktree"
        mi50_gitdir = tmp / "mi50-source.git"
        mi50_source.mkdir()
        run([
            "git", "init", "--quiet",
            "--separate-git-dir", str(mi50_gitdir), str(mi50_source),
        ])
        run(["git", "-C", str(mi50_source), "config", "user.name", "CI test"])
        run(["git", "-C", str(mi50_source), "config", "user.email", "ci@example.invalid"])
        # The preparation script stages both the image overlay's etc/usr
        # trees and the individual MI50 extension/customizer/kernel patch files.
        shutil.copytree(REPO / "armbian/image/overlay", mi50_source / "armbian/image/overlay")
        source_files = (
            (EXTENSION, "armbian/extensions/mi50-amdgpu.sh"),
            (KERNEL_PATCH, "patches/0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts.patch"),
            (KERNEL_FAMILY_CONFIG_SOURCE, "armbian/config/sources/families/rockchip-rk3588.conf"),
            (DOWNSTREAM_HELPER, "scripts/mi50-downstream-layer.sh"),
            (REPO / "scripts/mi50-retired-kernel-patches.sh", "scripts/mi50-retired-kernel-patches.sh"),
        )
        for source, relative in source_files:
            destination = mi50_source / relative
            destination.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(source, destination)
        run(["git", "-C", str(mi50_source), "add", "."])
        run(["git", "-C", str(mi50_source), "commit", "-qm", "fixture MI50 source"])
        if not (mi50_source / ".git").is_file():
            raise AssertionError("fixture must use a separate-git-dir worktree with a .git file")

        downstream_source = tmp / "vexrock-source"
        init_git(downstream_source)
        run([
            "git", "-C", str(downstream_source), "remote", "add", "origin",
            "https://github.com/HelaFaye/VexRock.git",
        ])
        downstream_hook = downstream_source / "scripts/vexrock-customize-image.sh"
        downstream_hook.parent.mkdir(parents=True, exist_ok=True)
        downstream_hook.write_text(
            "#!/usr/bin/env bash\n"
            "set -euo pipefail\n"
            '[[ "$1" == "resolute" ]]\n'
            '[[ "$3" == "orangepi5-plus" ]]\n'
        )
        run(["git", "-C", str(downstream_source), "add", "scripts/vexrock-customize-image.sh"])
        run(["git", "-C", str(downstream_source), "commit", "-qm", "fixture VexRock hook"])
        downstream_commit = run(["git", "-C", str(downstream_source), "rev-parse", "HEAD"]).strip()
        downstream_hash = hashlib.sha256(downstream_hook.read_bytes()).hexdigest()
        downstream_payload = tmp / "vexrock-fex-runtime.tar.gz"
        downstream_payload.write_bytes(b"synthetic immutable downstream runtime archive\n")
        downstream_payload_hash = hashlib.sha256(downstream_payload.read_bytes()).hexdigest()

        env = os.environ.copy()
        env.update({
            "MI50_REPO": str(mi50_source),
            "MI50_VOLUME": str(volume),
            "MI50_AREA": str(area),
            "MI50_ROCM_WORK_ROOT": str(root),
        })

        # There is no built-in default volume: a run without MI50_VOLUME fails
        # before touching anything.
        no_volume = {k: v for k, v in env.items() if k != "MI50_VOLUME"}
        missing_volume = subprocess.run(["bash", str(PREPARE)], env=no_volume, cwd=tmp,
                                        capture_output=True, text=True)
        if missing_volume.returncode == 0 or "Set MI50_VOLUME" not in missing_volume.stderr:
            raise AssertionError("preparation ran without an explicit MI50_VOLUME")
        if "/run/media/" in PREPARE.read_text():
            raise AssertionError("preparation must not carry a machine-specific default volume path")

        # Seed the exact previous Linux 6.18.67 family override. Preparation
        # may migrate this known generated file, but must reject arbitrary edits.
        legacy_family_config = clean / "userpatches/config/sources/families/rockchip-rk3588.conf"
        legacy_family_config.parent.mkdir(parents=True)
        legacy_family_config.write_text(
            "# Armbian resolves this override from BOARDFAMILY before loading the\n"
            "# core rockchip-rk3588 family file. That file includes rockchip64_common.inc\n"
            "# and changes LINUXFAMILY to rockchip64 for the current branch, but Armbian\n"
            "# has already constructed the family-config paths by then. Keep this file\n"
            "# named rockchip-rk3588.conf so it is sourced after the core family config.\n"
            "#\n"
            "# Pin the current branch to the verified Linux 6.18.67 stable revision.\n"
            "if [[ \"${BRANCH:-}\" == \"current\" ]]; then\n"
            "    declare -g KERNELBRANCH=\"commit:18432203ad73e7a43af5a25973d8c8f0746a8121\"\n"
            "fi\n"
        )
        legacy_sha = hashlib.sha256(legacy_family_config.read_bytes()).hexdigest()
        if legacy_sha != "648ee10ebfee30a11eada962c6a2561c5730ae30b52c239ed13add645e4062a9":
            raise AssertionError(f"legacy family fixture SHA changed unexpectedly: {legacy_sha}")

        # Seed the exact retired kernel-patch workarounds an earlier preparation
        # staged; preparation must remove these and nothing else.
        user_kernel = clean / "userpatches/kernel/archive/rockchip64-6.18"
        user_kernel.mkdir(parents=True)
        retired_hdmi = user_kernel / RETIRED_HDMI_FIX_NAME
        shutil.copy2(RETIRED_HDMI_FIX_FIXTURE, retired_hdmi)
        if hashlib.sha256(retired_hdmi.read_bytes()).hexdigest() != RETIRED_HDMI_FIX_SHA256:
            raise AssertionError("retired HDMI fixture no longer matches the staged bytes")
        retired_can = user_kernel / can_name
        retired_can.write_bytes(b"")

        # Run twice: first migrates the known old pin; second checks idempotency.
        # The unrelated cwd verifies that source discovery uses MI50_REPO.
        first = run(["bash", str(PREPARE)], env=env, cwd=tmp)
        second = run(["bash", str(PREPARE)], env=env, cwd=tmp)
        output = first + "\n" + second
        if "Migrating a recognized previous Linux 6.18 family override" not in first:
            raise AssertionError("the exact previous kernel family override was not migrated")
        if retired_hdmi.exists() or retired_can.exists():
            raise AssertionError("retired HDMI fix or empty CAN override survived preparation")
        if "Removed the retired rk3588-1302 HDMI build fix" not in first \
                or "Removed the retired empty CAN patch override" not in first:
            raise AssertionError("retirement of staged kernel workarounds was not logged")

        # Unknown local edits are never overwritten by the migration path.
        family_after_migration = legacy_family_config.read_bytes()
        legacy_family_config.write_bytes(family_after_migration + b"# local edit must be preserved\n")
        unknown_before = legacy_family_config.read_bytes()
        unknown = subprocess.run(["bash", str(PREPARE)], env=env, cwd=tmp,
                                 capture_output=True, text=True)
        if unknown.returncode == 0 or "differs from both the current pin and the recognized previous pin" not in unknown.stderr:
            raise AssertionError("preparation accepted an unknown local family-config modification")
        if legacy_family_config.read_bytes() != unknown_before:
            raise AssertionError("preparation modified an unknown local family-config modification")

        # Restore the migrated fixture after verifying the rejection path. The
        # remaining staging assertions must run against the known-good pinned file.
        legacy_family_config.write_bytes(family_after_migration)

        payload = clean / "userpatches/overlay/mi50-rocm-arm64.tar.gz"
        config = clean / "userpatches/config-mi50-resolute.conf"
        hook = clean / "userpatches/customize-image.sh"
        customizer = clean / "userpatches/overlay/mi50-customize-image.sh"
        extension = clean / "userpatches/extensions/mi50-amdgpu.sh"
        patch = clean / "userpatches/kernel/archive/rockchip64-6.18/0001-drm-amdgpu-use-write-combined-GTT-on-non-coherent-hosts.patch"
        family_config = clean / "userpatches/config/sources/families/rockchip-rk3588.conf"

        for path in (payload, config, hook, customizer, extension, patch, family_config):
            if not path.is_file():
                raise AssertionError(f"expected generated file missing: {path}")
        if not os.access(customizer, os.X_OK):
            raise AssertionError("generated target-rootfs customizer is not executable")
        if customizer.read_bytes() != CUSTOMIZER_SOURCE.read_bytes():
            raise AssertionError("generated customizer differs from its tracked source")
        if extension.read_bytes() != EXTENSION.read_bytes():
            raise AssertionError("MI50 kernel extension changed while staging")
        if patch.read_bytes() != KERNEL_PATCH.read_bytes():
            raise AssertionError("GTT coherency patch changed while staging")
        if family_config.read_bytes() != KERNEL_FAMILY_CONFIG_SOURCE.read_bytes():
            raise AssertionError("pinned rockchip-rk3588 family override changed while staging")
        if 'declare -g KERNELBRANCH="commit:faea3d7bf80f735e5d82e7aff9702cf9001fdb07"' not in family_config.read_text():
            raise AssertionError("family override does not pin Linux 6.18.70")
        empty = [p.name for p in user_kernel.iterdir() if p.is_file() and p.stat().st_size == 0]
        if empty:
            raise AssertionError(f"no empty kernel patch override may remain staged: {empty}")

        # A modified copy of the retired HDMI fix is a local edit: refuse it and
        # leave it untouched.
        retired_hdmi.write_bytes(RETIRED_HDMI_FIX_FIXTURE.read_bytes() + b"# local edit\n")
        edited = subprocess.run(["bash", str(PREPARE)], env=env, cwd=tmp,
                                capture_output=True, text=True)
        if edited.returncode == 0 or "not the exact retired MI50 HDMI build fix" not in edited.stderr:
            raise AssertionError("preparation accepted a modified retired HDMI fix")
        if not retired_hdmi.is_file():
            raise AssertionError("preparation deleted a modified retired HDMI fix")
        retired_hdmi.unlink()

        # A non-empty file under the retired CAN override name is also refused.
        retired_can.write_text("local content\n")
        edited = subprocess.run(["bash", str(PREPARE)], env=env, cwd=tmp,
                                capture_output=True, text=True)
        if edited.returncode == 0 or "not the empty override an earlier preparation staged" not in edited.stderr:
            raise AssertionError("preparation accepted a non-empty retired CAN override")
        retired_can.unlink()

        # An Armbian ref that still ships either retired core patch predates the
        # pinned stack and must be re-reviewed rather than built.
        for retired_core in (can_name, hdmi_series_name):
            core_file = core_dir / retired_core
            core_file.write_text("Subject: retired\n")
            old_ref = subprocess.run(["bash", str(PREPARE)], env=env, cwd=tmp,
                                     capture_output=True, text=True)
            core_file.unlink()
            if old_ref.returncode == 0 or "still ships " + retired_core not in old_ref.stderr:
                raise AssertionError(f"preparation accepted an Armbian ref that still ships {retired_core}")

        conf = config.read_text()
        for required in (
            'BOARD="orangepi5-plus"',
            'BRANCH="current"',
            'RELEASE="resolute"',
            'DESKTOP_ENVIRONMENT="kde-plasma"',
            'DESKTOP_TIER="mid"',
            'ENABLE_EXTENSIONS="mi50-amdgpu"',
            'EXTRA_ROOTFS_MIB_SIZE="2048"',
        ):
            if required not in conf:
                raise AssertionError(f"missing image profile setting: {required}")

        hook_text = hook.read_text()
        if hook_text.count("BEGIN mi50-arm Resolute core image integration") != 1:
            raise AssertionError("customize-image hook marker is missing or duplicated")
        if hook_text.count("END mi50-arm Resolute core image integration") != 1:
            raise AssertionError("customize-image end marker is missing or duplicated")

        # Validate archive path safety and symlink containment.
        with tarfile.open(payload, "r:gz") as archive:
            members = archive.getmembers()
            names = {m.name for m in members}
            if not names or any(
                name.startswith("/") or ".." in PurePosixPath(name).parts
                or not (name == "opt/rocm" or name.startswith("opt/rocm/"))
                for name in names
            ):
                raise AssertionError("payload contains unsafe or out-of-prefix archive paths")
            for member in members:
                if member.issym() or member.islnk():
                    target = PurePosixPath(member.name).parent.joinpath(member.linkname)
                    normalized = []
                    for part in target.parts:
                        if part in ("", "."):
                            continue
                        if part == "..":
                            if not normalized:
                                raise AssertionError(f"symlink escapes payload: {member.name} -> {member.linkname}")
                            normalized.pop()
                        else:
                            normalized.append(part)
                    if not normalized or normalized[0] != "opt":
                        raise AssertionError(f"symlink escapes /opt: {member.name} -> {member.linkname}")
            required = {
                "opt/rocm/bin/hipcc", "opt/rocm/bin/rocminfo",
                "opt/rocm/bin/amdclang", "opt/rocm/bin/amdclang++",
                "opt/rocm/llvm/bin/clang", "opt/rocm/llvm/bin/clang++",
                "opt/rocm/lib/libamdhip64.so", "opt/rocm/lib/libhsa-runtime64.so",
                "opt/rocm/lib/librocblas.so", "opt/rocm/lib/libhipblas.so",
            }
            if required - names:
                raise AssertionError(f"payload missing entries: {sorted(required - names)}")
            if "opt/rocm/hip/bin/hipcc.bat" in names or "opt/rocm/hip/bin/hipconfig.bat" in names:
                raise AssertionError("dangling Windows-only .bat aliases were packaged")
            links = {m.name: m.linkname for m in members if m.issym()}
            if links.get("opt/rocm/bin/amdclang") != "../llvm/bin/clang":
                raise AssertionError("amdclang image alias is not relative")
            if links.get("opt/rocm/bin/amdclang++") != "../llvm/bin/clang++":
                raise AssertionError("amdclang++ image alias is not relative")

        if (stage / "opt/rocm/hip/bin/hipcc.bat").exists() or (stage / "opt/rocm/hip/bin/hipcc.bat").is_symlink():
            raise AssertionError("Windows-only alias remains in staged image tree")

        # VexRock is an optional downstream user-space layer. It is supplied
        # from its own clean, immutable checkout and must run after the MI50
        # core customizer without replacing the shared kernel/ROCm setup.
        downstream_env = env.copy()
        downstream_env.update({
            "MI50_DOWNSTREAM_ID": "vexrock",
            "MI50_DOWNSTREAM_ROOT": str(downstream_source),
            "MI50_DOWNSTREAM_REPOSITORY": "https://github.com/HelaFaye/VexRock.git",
            "MI50_DOWNSTREAM_COMMIT": downstream_commit,
            "MI50_DOWNSTREAM_HOOK_PATH": "scripts/vexrock-customize-image.sh",
            "MI50_DOWNSTREAM_HOOK_SHA256": downstream_hash,
            "MI50_DOWNSTREAM_PAYLOAD_PATH": str(downstream_payload),
            "MI50_DOWNSTREAM_PAYLOAD_NAME": "vexrock-fex-runtime.tar.gz",
            "MI50_DOWNSTREAM_PAYLOAD_SHA256": downstream_payload_hash,
        })
        third = run(["bash", str(PREPARE)], env=downstream_env, cwd=tmp)
        fourth = run(["bash", str(PREPARE)], env=downstream_env, cwd=tmp)
        downstream_staged = clean / "userpatches/overlay/mi50-downstream-vexrock-customize-image.sh"
        if downstream_staged.read_bytes() != downstream_hook.read_bytes():
            raise AssertionError("staged VexRock customizer differs from its pinned source")
        if hashlib.sha256(downstream_staged.read_bytes()).hexdigest() != downstream_hash:
            raise AssertionError("staged VexRock customizer does not match its declared SHA-256")
        staged_payload = clean / "userpatches/overlay/mi50-downstream-payload-vexrock-fex-runtime.tar.gz"
        if staged_payload.read_bytes() != downstream_payload.read_bytes():
            raise AssertionError("staged downstream payload differs from its verified source")
        if hashlib.sha256(staged_payload.read_bytes()).hexdigest() != downstream_payload_hash:
            raise AssertionError("staged downstream payload does not match its declared SHA-256")
        hook_text = hook.read_text()
        core_end = hook_text.index("# END mi50-arm Resolute core image integration")
        downstream_begin = hook_text.index("# BEGIN mi50-arm downstream image integration")
        downstream_end = hook_text.index("# END mi50-arm downstream image integration")
        if not (core_end < downstream_begin < downstream_end):
            raise AssertionError("downstream hook must run after the MI50 core customizer")
        if hook_text.count("# BEGIN mi50-arm downstream image integration") != 1:
            raise AssertionError("downstream hook block is missing or duplicated")
        if "vexrock @ " + downstream_commit not in hook_text:
            raise AssertionError("downstream hook block does not record its pinned source identity")
        stale = subprocess.run(["bash", str(PREPARE)], env=env, cwd=tmp,
                               capture_output=True, text=True)
        stale_diagnostics = (
            "A downstream customizer remains staged without a pinned downstream source",
            "previous downstream image layer remains",
            "A downstream payload remains staged without a pinned downstream source",
        )
        if stale.returncode == 0 or not any(
            message in stale.stderr for message in stale_diagnostics
        ):
            raise AssertionError(
                "core-only preparation did not reject a stale downstream layer: "
                f"exit={stale.returncode}, stderr={stale.stderr!r}"
            )

        status_after = run(["git", "-C", str(original), "status", "--porcelain"])
        if status_after != original_status_before:
            raise AssertionError("original Armbian checkout Git status changed")
        if (original / "tracked.txt").read_bytes() != original_tracked_before:
            raise AssertionError("original Armbian tracked file was modified")
        if (original / "curl_response").read_bytes() != original_untracked_before:
            raise AssertionError("original Armbian untracked file was modified")

        print("PASS: Resolute preparation fixture and repeat-run idempotency")
        print("PASS: separate-git-dir MI50 worktree resolves outside its checkout cwd")
        print("PASS: only known dangling Windows .bat aliases pruned")
        print("PASS: archive paths and symlinks contained under /opt/rocm")
        print("PASS: profile, pinned RK3588 family config, extension, kernel patch, customizer, and checksummed downstream payload staged")
        print("PASS: original Armbian checkout preserved")
        print(f"Payload fixture size: {payload.stat().st_size} bytes")
        print("Preparation output tail:")
        print("\n".join(output.strip().splitlines()[-12:]))


if __name__ == "__main__":
    main()