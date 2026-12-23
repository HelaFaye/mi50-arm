#!/usr/bin/env python3
"""Guard the RK3588 QEMU harness against stale or hard-coded image selection."""
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/mi50-resolute-rk3588-qemu.yml"
SCRIPT = ROOT / "scripts/ci/test-mi50-resolute-rk3588-qemu.sh"

workflow = WORKFLOW.read_text()
script = SCRIPT.read_text()

for token in (
    "workflow_dispatch:",
    "release_tag:",
    "image_commit:",
    "required: true",
    "pull_request:",
    "validate-harness:",
    "rk3588-image-boot:",
    "if: ${{ github.event_name == 'workflow_dispatch' }}",
    "needs: validate-harness",
    "MI50_IMAGE_RELEASE_TAG: ${{ inputs.release_tag }}",
    "MI50_IMAGE_COMMIT: ${{ inputs.image_commit }}",
    "python3 tests/test-mi50-resolute-qemu-contract.py",
):
    if token not in workflow:
        raise SystemExit(f"QEMU workflow is missing required control: {token}")

if 'RELEASE_ID="488281607"' in script or "mi50-resolute-alpha-448b0c8347d6-local" in script:
    raise SystemExit("QEMU harness still hard-codes the stale December 18 image release")

for token in (
    'MI50_IMAGE_RELEASE_TAG:?Set the immutable release tag',
    'MI50_IMAGE_COMMIT:?Set the exact 40-character image source commit',
    '[[ ! "$IMAGE_COMMIT" =~ ^[0-9a-f]{40}$ ]]',
    '[[ ! "$RELEASE_TAG" =~ ^mi50-resolute-alpha-([0-9a-f]{12})-run-[0-9]+-attempt-[0-9]+$ ]]',
    '${BASH_REMATCH[1]}',
    '${IMAGE_COMMIT:0:12}',
    '/releases/tags/$RELEASE_TAG',
    'RELEASE_ID="$(jq -er',
    ".id",
    '"$REPORT_DIR/release.json")"',
    '.target_commitish == $commit',
    'endswith(".img.manifest.json")',
    'expected exactly one .img.manifest.json asset',
):
    if token not in script:
        raise SystemExit(f"QEMU script is missing exact release-provenance guard: {token}")

if re.search(r'(?m)^RELEASE_ID="[0-9]+"$', script):
    raise SystemExit("QEMU script still embeds a fixed release ID")

print("PASS: QEMU image boot is manually dispatched with an explicit tag/source SHA; PRs only validate the harness.")
