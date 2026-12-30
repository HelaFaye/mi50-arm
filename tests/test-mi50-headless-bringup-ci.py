#!/usr/bin/env python3
"""Static contract tests for the staged MI50 headless image pipeline."""
from __future__ import annotations

import importlib.util
import re
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
PINS_PATH = ROOT / "armbian/config/mi50-bringup-source-pins.env"
PINS = dict(
    line.split("=", 1)
    for line in PINS_PATH.read_text(encoding="utf-8").splitlines()
    if line and not line.startswith("#")
)
FAMILY = (ROOT / "armbian/config/sources/families/rockchip-rk3588.conf").read_text()
PREPARE = (ROOT / "scripts/prepare-mi50-bringup-image.sh").read_text()
AUDIT = (ROOT / "scripts/audit-mi50-bringup-component.py").read_text()
COMPONENT = (ROOT / "scripts/ci-build-mi50-bringup-component.sh").read_text()
GATES = (ROOT / "scripts/verify-mi50-bringup-stage-gates.py").read_text()
IMAGE = (ROOT / "scripts/ci-build-mi50-bringup-image.sh").read_text()
VERIFY = (ROOT / "scripts/verify-mi50-bringup-image.sh").read_text()
WORKFLOW = (ROOT / ".github/workflows/mi50-headless-bringup.yml").read_text()
DOCS = (ROOT / "docs/MI50-IMAGE-CI.md").read_text()
LOCAL = (ROOT / "scripts/run-mi50-bringup-image-local.sh").read_text()

def nested_worktree_is_found() -> bool:
    spec = importlib.util.spec_from_file_location(
        "mi50_component_audit", ROOT / "scripts/audit-mi50-bringup-component.py"
    )
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load component audit helper")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    with tempfile.TemporaryDirectory(prefix="mi50-source-discovery-test-") as temp:
        build_root = Path(temp)
        checkout = build_root / "cache/sources/linux-kernel-worktree/6.18__rockchip64__arm64"
        checkout.mkdir(parents=True)
        subprocess.run(["git", "init", str(checkout)], check=True, capture_output=True)
        subprocess.run(["git", "-C", str(checkout), "config", "user.name", "MI50 test"], check=True)
        subprocess.run(["git", "-C", str(checkout), "config", "user.email", "mi50-test@example.invalid"], check=True)
        (checkout / "README").write_text("nested Armbian-style worktree\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(checkout), "add", "README"], check=True)
        subprocess.run(["git", "-C", str(checkout), "commit", "-m", "fixture"], check=True, capture_output=True)
        commit = subprocess.run(
            ["git", "-C", str(checkout), "rev-parse", "HEAD"],
            check=True, capture_output=True, text=True,
        ).stdout.strip()
        repository = "https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git"
        subprocess.run(["git", "-C", str(checkout), "remote", "add", "origin", repository], check=True)
        audit = module.Audit("kernel", ROOT, build_root, "test-run")
        return audit.find_git_source(repository, commit) == checkout


NESTED_WORKTREE_FOUND = nested_worktree_is_found()


def armbian_style_sources_are_matched() -> bool:
    """Remote-less Armbian checkouts match by commit; a wrong origin never does."""
    spec = importlib.util.spec_from_file_location(
        "mi50_component_audit_remoteless", ROOT / "scripts/audit-mi50-bringup-component.py"
    )
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    git = lambda *args: subprocess.run(["git", *args], check=True, capture_output=True, text=True).stdout.strip()
    repository = "https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git"
    with tempfile.TemporaryDirectory(prefix="mi50-remoteless-test-") as temp:
        build_root = Path(temp)
        checkout = build_root / "cache/sources/linux-kernel-worktree/6.18__rockchip64__arm64"
        checkout.mkdir(parents=True)
        git("init", "-q", str(checkout))
        (checkout / "README").write_text("remote-less Armbian worktree\n", encoding="utf-8")
        git("-C", str(checkout), "add", "README")
        git("-C", str(checkout), "-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-qm", "fixture")
        commit = git("-C", str(checkout), "rev-parse", "HEAD")
        audit = module.Audit("kernel", ROOT, build_root, "test-run")
        found_without_remote = audit.find_git_source(repository, commit) == checkout
        git("-C", str(checkout), "remote", "add", "origin", "https://example.invalid/other/linux.git")
        try:
            audit.find_git_source(repository, commit)
            wrong_origin_rejected = False
        except FileNotFoundError:
            wrong_origin_rejected = True
        trusts_foreign_owner = audit.command(["git", "--version"]).args[:3] == ["git", "-c", "safe.directory=*"]
        return found_without_remote and wrong_origin_rejected and trusts_foreign_owner


ARMBIAN_STYLE_SOURCES_MATCHED = armbian_style_sources_are_matched()


def deb_unpacks_without_dpkg() -> bool:
    """The audit's built-in .deb reader extracts data.tar like dpkg-deb -x."""
    import io
    import tarfile
    from unittest import mock
    spec = importlib.util.spec_from_file_location("mi50_component_audit_deb", ROOT / "scripts/audit-mi50-bringup-component.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)

    def tar_bytes(files: dict[str, bytes], mode: str) -> bytes:
        buffer = io.BytesIO()
        with tarfile.open(fileobj=buffer, mode=mode) as archive:
            for name, content in files.items():
                info = tarfile.TarInfo(name)
                info.size = len(content)
                archive.addfile(info, io.BytesIO(content))
        return buffer.getvalue()

    def ar_member(name: str, body: bytes) -> bytes:
        header = f"{name + '/':<16}{0:<12}{0:<6}{0:<6}{100644:<8}{len(body):<10}`\n".encode()
        return header + body + (b"\n" if len(body) % 2 else b"")

    ok = True
    for mode, member in (("w", "data.tar"), ("w:xz", "data.tar.xz"), ("w:gz", "data.tar.gz")):
        deb = (b"!<arch>\n" + ar_member("debian-binary", b"2.0\n")
               + ar_member("control.tar", tar_bytes({"./control": b"Package: t\nVersion: 1.0\nArchitecture: arm64\nDescription: x\n"}, "w"))
               + ar_member(member, tar_bytes({"./lib/modules/6.18.70/amdgpu.ko.zst": b"module"}, mode)))
        with tempfile.TemporaryDirectory(prefix="mi50-deb-test-") as temp:
            package = Path(temp) / "t.deb"
            package.write_bytes(deb)
            target = Path(temp) / "root"
            audit = module.Audit("kernel", ROOT, Path(temp), "test-run")
            with mock.patch.object(module.shutil, "which", return_value=None):
                audit.unpack_deb(package, target)
                fields = audit.deb_fields(package, ["Package", "Version", "Architecture"])
            ok &= (target / "lib/modules/6.18.70/amdgpu.ko.zst").read_bytes() == b"module"
            ok &= fields == "Package: t\nVersion: 1.0\nArchitecture: arm64\n"
    return ok


DEB_UNPACKS_WITHOUT_DPKG = deb_unpacks_without_dpkg()


KERNEL_URL = "https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git"
KERNEL_COMMIT = "faea3d7bf80f735e5d82e7aff9702cf9001fdb07"
KERNEL_COMMON_LINES = (
    "--> (0) CHANGE-TRACKING: change-tracking: after sourcing family config [ KERNELBRANCH='commit:%s' ]\n"
    "--> (2) CHANGE-TRACKING: change-tracking: after late_family_config hooks [ KERNELSOURCE='%s' ]\n"
    "--> (6) INFO: Using Kernel git revision [ %s at 'Sun Dec 20 16:22:15 UTC 2026' ]\n"
) % (KERNEL_COMMIT, KERNEL_URL, KERNEL_COMMIT)
# Lines from a real Armbian 3342199 kernel log whose commit was already local.
KERNEL_CACHE_HIT_LINES = (
    "--> (6) CACHEHIT: Git commit/sha1 already checked out [ kernel:6.18 commit:%s ]\n"
    "--> (6) CACHEHIT: Local copy is up to date, skipping git fetch [ kernel:6.18 commit:%s ]\n"
    "--> (6) COMMAND: git --no-pager checkout -f -q %s\n"
) % (KERNEL_COMMIT, KERNEL_COMMIT, KERNEL_COMMIT)
KERNEL_FETCH_LINE = "--> (6) INFO: Fetching SHA1 of 'commit' '%s' [ %s ]\n" % (KERNEL_COMMIT, KERNEL_URL)
OTHER_COMMIT = "0" * 40


def kernel_source_logs() -> dict[str, tuple[str, bool]]:
    """Kernel log variants and whether each must pass the source check."""
    return {
        "fetched": (KERNEL_COMMON_LINES + KERNEL_FETCH_LINE, True),
        "local cache hit": (KERNEL_COMMON_LINES + KERNEL_CACHE_HIT_LINES, True),
        "cache hit without the checkout": (KERNEL_COMMON_LINES + KERNEL_CACHE_HIT_LINES.splitlines(True)[0], False),
        "cache hit of another commit": (KERNEL_COMMON_LINES + KERNEL_CACHE_HIT_LINES.replace(
            "commit:" + KERNEL_COMMIT, "commit:" + OTHER_COMMIT), False),
        "checkout without a cache hit or fetch": (KERNEL_COMMON_LINES + KERNEL_CACHE_HIT_LINES.splitlines(True)[2], False),
        "fetch from another URL": (KERNEL_COMMON_LINES + KERNEL_FETCH_LINE.replace(KERNEL_URL, "https://example.invalid/linux.git"), False),
        "cache hit but no revision line": ((KERNEL_COMMON_LINES + KERNEL_CACHE_HIT_LINES).replace("Using Kernel git revision", "Using revision"), False),
    }


def kernel_source_paths_are_strict() -> bool:
    """The audit accepts a fetch or a full local cache checkout of the pinned commit, nothing less."""
    spec = importlib.util.spec_from_file_location("mi50_component_audit_source", ROOT / "scripts/audit-mi50-bringup-component.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    for name, (text, should_pass) in kernel_source_logs().items():
        path, _, missing = module.kernel_source_evidence(text, KERNEL_URL, KERNEL_COMMIT)
        if (not missing) != should_pass:
            print(f"  kernel source case {name!r}: missing={missing}")
            return False
        if should_pass and path != name:
            print(f"  kernel source case {name!r}: path={path!r}")
            return False
    return True


def image_stage_kernel_source_check_matches() -> bool:
    """The image stage's shell check accepts and rejects the same logs as the audit."""
    start = IMAGE.index("for KERNEL_FETCH_MARKER in")
    end = IMAGE.index("KERNEL_EVIDENCE_DIR=")
    block = IMAGE[start:end]
    with tempfile.TemporaryDirectory(prefix="mi50-kernel-source-") as temp:
        for name, (text, should_pass) in kernel_source_logs().items():
            log = Path(temp) / "kernel.log"
            log.write_text(text, encoding="utf-8")
            script = (
                "set -Eeuo pipefail\n"
                "fail() { printf '%s\\n' \"$*\" >&2; exit 1; }\n"
                f"MI50_KERNEL_SOURCE_URL='{KERNEL_URL}'\n"
                f"MI50_KERNEL_SOURCE_COMMIT='{KERNEL_COMMIT}'\n"
                f"KERNEL_SOURCE_REF='commit:{KERNEL_COMMIT}'\n"
                f"KERNEL_STAGE_LOG='{log}'\n" + block
            )
            result = subprocess.run(["bash", "-c", script], capture_output=True, text=True)
            if (result.returncode == 0) != should_pass:
                print(f"  image-stage case {name!r}: exit {result.returncode} {result.stderr.strip()}")
                return False
    return True


def reused_kernel_evidence_is_strict() -> bool:
    """Only an earlier PASSING audit of the same artifact SHA-256 counts."""
    import json as _json
    spec = importlib.util.spec_from_file_location("mi50_component_audit_reuse", ROOT / "scripts/audit-mi50-bringup-component.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    with tempfile.TemporaryDirectory(prefix="mi50-reuse-test-") as temp:
        runs = Path(temp) / "runs"
        def run(name: str, status: str, sha: str, evidence_of: str = "") -> Path:
            stage = runs / name / "kernel"
            stage.mkdir(parents=True)
            (stage / "armbian-build.log").write_text(f"log of {name}\n")
            details = {"kernel_evidence_log": evidence_of} if evidence_of else {}
            (stage / "audit.json").write_text(_json.dumps({
                "component_status": status, "run_id": name, "details": details,
                "artifacts": [{"kind": "kernel-deb-tar", "sha256": sha}]}))
            return stage
        good = run("built", "PASS", "a" * 64)
        run("failed", "FAIL", "a" * 64)
        run("other-kernel", "PASS", "b" * 64)
        run("reused-before", "PASS", "a" * 64, evidence_of=str(good / "armbian-build.log"))
        audit = module.Audit("kernel", ROOT, Path(temp), "current")
        audit.runs_root = runs
        found = audit.find_passing_kernel_evidence("a" * 64)
        missing = audit.find_passing_kernel_evidence("c" * 64)
        audit.run_id = "built"
        self_excluded = audit.find_passing_kernel_evidence("a" * 64)
        return (found is not None and found["log"] == good / "armbian-build.log"
                and missing is None and self_excluded is None)


REUSED_KERNEL_EVIDENCE_STRICT = reused_kernel_evidence_is_strict()


def fetched_firmware_commit_is_found_without_checkout() -> bool:
    spec = importlib.util.spec_from_file_location(
        "mi50_component_audit", ROOT / "scripts/audit-mi50-bringup-component.py"
    )
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load component audit helper")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    with tempfile.TemporaryDirectory(prefix="mi50-firmware-object-test-") as temp:
        build_root = Path(temp)
        checkout = build_root / "cache/sources/armbian-firmware-git"
        checkout.mkdir(parents=True)
        subprocess.run(["git", "init", str(checkout)], check=True, capture_output=True)
        subprocess.run(["git", "-C", str(checkout), "config", "user.name", "MI50 test"], check=True)
        subprocess.run(["git", "-C", str(checkout), "config", "user.email", "mi50-test@example.invalid"], check=True)
        readme = checkout / "README"
        readme.write_text("selected archive commit\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(checkout), "add", "README"], check=True)
        subprocess.run(["git", "-C", str(checkout), "commit", "-m", "selected"], check=True, capture_output=True)
        selected = subprocess.run(
            ["git", "-C", str(checkout), "rev-parse", "HEAD"],
            check=True, capture_output=True, text=True,
        ).stdout.strip()
        readme.write_text("later working tree head\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(checkout), "add", "README"], check=True)
        subprocess.run(["git", "-C", str(checkout), "commit", "-m", "later head"], check=True, capture_output=True)
        repository = "https://github.com/armbian/firmware.git"
        subprocess.run(["git", "-C", str(checkout), "remote", "add", "origin", repository], check=True)
        audit = module.Audit("firmware", ROOT, build_root, "test-run")
        found = audit.find_git_source(repository, selected, require_head=False)
        return found == checkout and audit.git_commit(found) != selected


ARMBIAN_FIRMWARE_OBJECT_FOUND = fetched_firmware_commit_is_found_without_checkout()

def tmp_patch_round_trips() -> bool:
    """Apply and reverse the zero-context .tmp patch the way the stages do."""
    import subprocess
    import tempfile
    patch = ROOT / "armbian/patches/0001-armbian-docker-tmp-bind-tmpfs.patch"
    removed = next(line[1:] for line in patch.read_text().splitlines()
                   if line.startswith("-") and not line.startswith("---"))
    with tempfile.TemporaryDirectory() as tmp:
        target = Path(tmp) / "lib/functions/host/mountpoints.sh"
        target.parent.mkdir(parents=True)
        target.write_text("".join(f"# line {n}\n" for n in range(1, 31)) + removed + "\n# tail\n")
        original = target.read_text()
        run = lambda *args: subprocess.run(["git", "-C", tmp, *args, str(patch)],
                                           capture_output=True, check=False).returncode == 0
        subprocess.run(["git", "init", "-q", tmp], check=True)
        without_flag = run("apply", "--check")
        forward = run("apply", "--unidiff-zero", "--check") and run("apply", "--unidiff-zero")
        reverse = run("apply", "--unidiff-zero", "--reverse", "--check") and run("apply", "--unidiff-zero", "--reverse")
        return not without_flag and forward and reverse and target.read_text() == original


checks = {
    "all source SHA pins are immutable": all(
        re.fullmatch(r"[0-9a-f]{40}", PINS[key])
        for key in (
            "MI50_ARMBIAN_FRAMEWORK_COMMIT",
            "MI50_KERNEL_SOURCE_COMMIT",
            "MI50_UBOOT_COMMIT",
            "MI50_ATF_COMMIT",
            "MI50_RKBIN_COMMIT",
            "MI50_ARMBIAN_FIRMWARE_COMMIT",
            "MI50_LINUX_FIRMWARE_COMMIT",
        )
    ),
    "U-Boot and TF-A resolve to the board hook's mainline sources": (
        PINS["MI50_UBOOT_SOURCE_URL"] == "https://github.com/u-boot/u-boot.git"
        and PINS["MI50_UBOOT_REF"] == "commit:" + PINS["MI50_UBOOT_COMMIT"]
        and PINS["MI50_ATF_SOURCE_URL"] == "https://github.com/ARM-software/arm-trusted-firmware"
        and PINS["MI50_ATF_REF"] == "commit:" + PINS["MI50_ATF_COMMIT"]
        and PINS["MI50_RK3588_BOOT_SCENARIO"] == "tpl-blob-atf-mainline"
        and "MI50_RK3588_BL31_BLOB" not in PINS
    ),
    "boot-chain pins are applied after the board hook, guarded by the expected tags": (
        "function post_family_config_branch_current__mi50_pin_rk3588_bootchain()" in FAMILY
        and '"${BOOTBRANCH}" == "tag:' + PINS["MI50_UBOOT_RELEASE_TAG"] + '"' in FAMILY
        and '"${ATFBRANCH}" == "tag:' + PINS["MI50_ATF_RELEASE_TAG"] + '"' in FAMILY
        and '        declare -g BOOTBRANCH="' + PINS["MI50_UBOOT_REF"] + '"\n' in FAMILY
        and '        declare -g ATFBRANCH="' + PINS["MI50_ATF_REF"] + '"\n' in FAMILY
        and PINS["MI50_RK3588_DDR_BLOB"] in FAMILY
        and "rk3588-atf-source-pin" in AUDIT
    ),
    "Armbian firmware ref is set where Armbian still accepts it": (
        "ARMBIAN_FIRMWARE_BRANCH" not in FAMILY
        and "printf 'ARMBIAN_FIRMWARE_BRANCH=\"%s\"\\n' \"$MI50_ARMBIAN_FIRMWARE_REF\"" in PREPARE
    ),
    "Linux firmware tag and commit are both audited": (
        PINS["MI50_LINUX_FIRMWARE_REF"] in FAMILY
        and PINS["MI50_LINUX_FIRMWARE_COMMIT"] in PINS_PATH.read_text()
        and "linux_firmware_commit" in AUDIT
    ),
    "component command pins full firmware explicitly despite no-board CLI mode": (
        'ARMBIAN_FIRMWARE_BRANCH="$MI50_ARMBIAN_FIRMWARE_REF"' in COMPONENT
        and 'MAINLINE_FIRMWARE_BRANCH="$MI50_LINUX_FIRMWARE_REF"' in COMPONENT
    ),
    "audit discovers nested Armbian kernel source worktrees": NESTED_WORKTREE_FOUND,
    "audit matches remote-less, foreign-owned Armbian checkouts by commit": ARMBIAN_STYLE_SOURCES_MATCHED,
    "audit unpacks .deb packages on hosts without dpkg-deb": DEB_UNPACKS_WITHOUT_DPKG,
    "reused kernel is accepted only against an earlier passing audit of the same artifact": (
        REUSED_KERNEL_EVIDENCE_STRICT
        and '--runs-root "$(dirname "$RUN_ROOT")"' in COMPONENT
        and 'evidence-build.log' in COMPONENT
        and 'kernel_evidence_log_sha256' in IMAGE and 'evidence-build.log' in IMAGE
    ),
    "boot chain and firmware always rebuild; the kernel may reuse its artifact": (
        COMPONENT.split("./compile.sh uboot", 1)[1].split("PREFER_DOCKER=yes", 1)[0].count("ARTIFACT_IGNORE_CACHE=yes") == 1
        and COMPONENT.split("./compile.sh firmware-full", 1)[1].split("PREFER_DOCKER=yes", 1)[0].count("ARTIFACT_IGNORE_CACHE=yes") == 1
        and "ARTIFACT_IGNORE_CACHE" not in COMPONENT.split("./compile.sh kernel", 1)[1].split("PREFER_DOCKER=yes", 1)[0]
    ),
    "audit finds re-versioned single-deb artifacts under output/debs": '"output/debs"' in AUDIT,
    "boot-scenario evidence uses the lines Armbian logs": all(
        marker in AUDIT for marker in ("ATF_COMPILE='yes'", "BL31=bl31.elf", "ROCKCHIP_TPL=/armbian/cache/sources/rkbin-tools/")
    ),
    "audit accepts Armbian firmware commits when do_checkout=no": ARMBIAN_FIRMWARE_OBJECT_FOUND,
    "kernel audit proves the immutable Armbian source-fetch invocation": (
        "kernel_fetch_markers" in AUDIT and "fetch_from_repo" in AUDIT
        and "Fetching SHA1 of 'commit'" in AUDIT and "Using Kernel git revision [" in AUDIT
        and "KERNEL_FETCH_MARKER" in IMAGE and "Fetching SHA1 of 'commit'" in IMAGE
        and "Using Kernel git revision [" in IMAGE
    ),
    "kernel audit accepts a fetch or a full local cache checkout of the pinned commit": kernel_source_paths_are_strict(),
    "image stage applies the same kernel source rule as the audit": image_stage_kernel_source_check_matches(),
    "stage keeps Armbian's stage log, not the Docker wrapper's": (
        "-name 'log-*.log.ans' ! -name 'log-docker-*'" in COMPONENT
    ),
    "audit finds Armbian 3342199 packages under output/packages-hashed": (
        '"output/packages-hashed"' in AUDIT
    ),
    "final image uses the already-audited kernel-stage log": (
        "$RUN_DIR/kernel/armbian-build.log" in IMAGE
        and "KERNEL_STAGE_LOG_ANS" in IMAGE
    ),
    "firmware audit checks the exact archive and Linux firmware install commands": (
        "armbian-firmware-git archive --format=tar {" in AUDIT
        and '"make DESTDIR=" in log_text' in AUDIT
    ),
    'source lookup recursively searches .git worktrees': 'rglob(".git")' in AUDIT,
    "kernel bootchain and firmware stages each run their own audit": (
        '--stage "$STAGE"' in COMPONENT and "audit-mi50-bringup-component.py" in COMPONENT
    ),
    "component stages require prior passing attestations": (
        'bootchain) REQUIRED_STAGES=kernel' in COMPONENT
        and 'firmware) REQUIRED_STAGES=kernel,bootchain' in COMPONENT
        and "verify-mi50-bringup-stage-gates.py" in COMPONENT
    ),
    "gate verifier binds report, source pins, runner, log and package hashes": all(
        token in GATES for token in (
            "audit_report_sha256", "source_pins_sha256",
            "runner_fingerprint_sha256", "build_log_sha256",
            "artifact SHA-256 mismatch", "component_status",
        )
    ),
    "final image builder requires all three component gates": (
        "verify-mi50-bringup-stage-gates.py" in IMAGE and "kernel,bootchain,firmware" in IMAGE
    ),
    "final image manifest validates canonical firmware source repositories": (
        "armbian_firmware_repository" in VERIFY and "linux_firmware_repository" in VERIFY
    ),
    "workflow uses built-in runner identity without unsupported runner context expressions": (
        "runner.name" not in WORKFLOW
        and "printenv RUNNER_NAME" in COMPONENT
    ),
    "docs describe the merged workflow as active on the default branch": (
        "merged the workflow to the default branch" in DOCS
        and "default branch `main`" in DOCS
        and "select `main` as the workflow dispatch ref" in DOCS
        and "manual-only" in DOCS
    ),
    "workflow is manual-only, sequential, and non-publishing": (
        "workflow_dispatch:" in WORKFLOW
        and "pull_request:" not in WORKFLOW
        and "build_bootchain:" in WORKFLOW
        and "build_firmware:" in WORKFLOW
        and "needs: build_kernel" in WORKFLOW
        and "needs: build_bootchain" in WORKFLOW
        and "contents: read" in WORKFLOW
        and "gh release create" not in WORKFLOW
    ),
    "zero-context .tmp patch applies and reverses only with --unidiff-zero": tmp_patch_round_trips(),
    "kernel stage uses the same shallow kernel tree as the image profile": (
        'KERNEL_GIT="shallow"' in PREPARE
        and "./compile.sh kernel BOARD=orangepi5-plus" in COMPONENT
        and "KERNEL_GIT=shallow" in COMPONENT.split("./compile.sh kernel", 1)[1].split("PREFER_DOCKER=yes", 1)[0]
    ),
    "every bring-up .tmp patch apply passes --unidiff-zero": all(
        "--unidiff-zero" in line
        for script in (COMPONENT, IMAGE)
        for line in script.splitlines()
        if " apply" in line and "TMP_PATCH" in line
    ) and sum(" apply" in l and "TMP_PATCH" in l for s in (COMPONENT, IMAGE) for l in s.splitlines()) == 12,
    "local launcher runs the workflow's stages in order with the same gates": (
        "for stage in kernel bootchain firmware; do" in LOCAL
        and 'bash "$REPO_ROOT/scripts/ci-build-mi50-bringup-component.sh" "$stage"' in LOCAL
        and 'MI50_BRINGUP_REPORT_DIR="$MI50_BRINGUP_RUN_DIR/image"' in LOCAL
        and 'bash "$REPO_ROOT/scripts/ci-build-mi50-bringup-image.sh" image' in LOCAL
        and 'export MI50_BRINGUP_RUN_DIR="$BUILDER_ROOT/mi50-bringup-runs/$RUN_ID-1-$GIT_SHA"' in LOCAL
        and 'export GITHUB_SHA="$GIT_SHA"' in LOCAL
        and "sudo -n true" in LOCAL and "sudo_keepalive" in LOCAL
        and "--check-only" in LOCAL
        and "run-mi50-bringup-image-local.sh" in DOCS
    ),
}
failed = []
for label, ok in checks.items():
    print(("PASS" if ok else "FAIL") + ": " + label)
    if not ok:
        failed.append(label)
if failed:
    raise SystemExit("Headless MI50 pipeline contract failed: " + "; ".join(failed))
