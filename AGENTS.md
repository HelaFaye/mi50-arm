# AGENTS.md

These shared rules apply throughout this repository. More-specific nested AGENTS.md files add or specialize rules for their subtree. Follow the repository's CONTRIBUTING, security, build, and test documentation too.

## 1. Understand the actual repository state
- Read this file, README, relevant architecture/design docs, contribution/build/test instructions, and the source involved. Trace call paths, data flow, ownership, and external contracts before editing.
- Inspect active branch, tracking/upstream refs, recent commits, status, staged/unstaged diffs, untracked/generated files, remotes, and submodules. Do not assume the default branch is active.
- Preserve user/other contributors' work. Never reset, clean, force-checkout, force-push, or overwrite changes for convenience. Fetching is not permission to merge or rebase.
- Verify actual source revisions, dependency pins, target architecture, board/device/game revision, and runtime configuration. Treat old notes, names, summaries, and third-party claims as leads, not proof.

## 2. Make small, evidence-led changes
- Prefer the smallest fix for a demonstrated problem. Follow existing architecture, APIs, naming, formatting, resource, timing, and compatibility constraints; avoid speculative abstractions and unrelated cleanup.
- Do not invent measurements, pinouts, register meanings, protocol behavior, supported versions, or performance results. Label facts, measurements, derived values, estimates, hypotheses, and plans distinctly.
- Before changing APIs, wire/file formats, binary layouts, persistent data, or cross-repository contracts, identify consumers and compatibility/migration consequences.
- Add focused regression coverage for confirmed bugs. Keep unrelated refactors separate.

## 3. Plans, progress, and handoffs
- For substantial work, read the existing plan, progress/status log, decisions, and handoff first. Continue the existing record; do not create competing documents.
- Update plans when scope, priority, dependencies, or sequence change. Update progress as evidence arrives. At the end of each work session/turn that advances the project, update the relevant progress and handoff.
- Record date, changes/rationale, exact files/commits, commands and CI run links, observed results, unresolved questions, and what remains unverified.
- A handoff must work without chat history: branch/ref and commit, worktree caveats, authoritative docs, verified facts, failed/blocked checks, artifacts/logs, risks, and ordered next steps.
- Do not create tracking docs for trivial edits. Keep README, roadmap, issues, plan, progress, and handoff status consistent.

## 4. Verify the actual target
- Identify target architecture, OS, toolchain, SDK/framework, board/device revision, runtime, and configuration. Run narrow tests first, then broader affected build/integration checks.
- Inspect output and exit status. Run applicable format, lint, static analysis, sanitizer, unit/integration, packaging, generated-file, and diff/whitespace checks.
- Use the most accurate emulator for the actual target/peripherals; prioritize fidelity over raw speed, then optimize runtime. Prefer running the real target firmware/software image over host-only approximations when supported.
- For ESP32 firmware, use qemu_esp32 for ESP32-S3/C5 checks when its SoC/board/peripheral models cover the path. Preserve chip differences; one variant's model does not prove another.
- For GBA behavior, use mGBA or another validated GBA emulator. For other non-x86 targets, select an emulator that models that actual architecture/peripherals.
- A host build, x86 CI, mock, simulator, emulator, static analysis, or ERC/DRC pass proves only what that method covers. Use physical hardware for electrical, analog, RF, thermal, acoustic, mechanical, sensor, or timing claims not faithfully modeled.
- Report exactly what passed, failed, was skipped, and remains unverified. Compilation alone does not prove runtime, compatibility, safety, or performance.

## 5. Integrate CI into existing workflows
- Before adding a workflow, inspect .github/workflows, triggers, jobs, matrices, permissions, and reusable workflows.
- When an existing workflow has the right trigger and purpose, add the check as a step, job, matrix entry, or reusable-workflow call. Do not duplicate triggers or repeat setup/build/test work in a separate workflow.
- Add a separate workflow only for a genuinely distinct trigger, permission boundary, schedule, runtime/isolation need, or lifecycle that materially benefits from separation; document why.
- Add deterministic regression tests and CI for reproducible defects. Use fixtures/mocks for external services/hardware; routine CI must not depend on live endpoints or destructive device operations.
- For non-x86 targets, use an appropriate emulator, cross-toolchain, container, or correctly configured self-hosted runner. Keep hardware and long performance runs separate from fast regression gates.
- Verify the workflow on the actual PR/branch head and inspect logs/artifacts. A workflow file or queued job is not a passing test.

## 6. Review upstream and dependencies regularly
Applies to forks and to copied/vendored code, submodules, patches, generated code, and material dependencies.
- At least monthly while an integration is active, and before releases/major integration work, check authoritative upstream commits, supported branches, tags/releases, changelogs, compatibility notes, security advisories, and fixes for known local issues.
- When touching an upstream-derived component, check again; compare the exact local pin/vendor/submodule revision with the relevant upstream revision. Verify the real source repository and fork parent.
- Record date, upstream repository and exact refs/versions inspected, relevant changes, and whether adopted/deferred/rejected with reason. Use existing dependency/plan/progress/handoff docs; add a tracker only when useful.
- Do not blindly merge or update to latest. Preserve local adaptations and patch provenance; review diffs and API/ABI changes; adopt focused, reversible updates. Explain intentional pins and unvalidated newer versions.
- After updates, run relevant upstream tests and this repository's integration/regression checks. Recheck licensing, attribution, and security.
- Contribute generally useful fixes to the owning upstream project when appropriate. Record issues/PRs/commits and local backports; avoid unexplained private divergence.

## 7. Provenance, safety, terminal and Git discipline
- Retain provenance for technical claims: source/path/commit, datasheet revision/page, firmware/model hash, tool version, setup, reproducible command, units, and uncertainty.
- Separate raw observations from interpretation. Preserve negative results and contradictions; resolve or label them unresolved.
- Do not commit credentials, private keys, proprietary firmware/BIOS, copyrighted ROMs/assets, private device data, or excluded generated files. Prefer synthetic fixtures and documented local inputs.
- Default physical/destructive operations to read-only/simulation. Require explicit authorization for flashing, writes, calibration, high-current or irreversible actions; record target, operation, safe state, and recovery path.
- Prefer short sequential terminal commands with visible output. Verify command paths, capitalization, options, branch names, and tool versions. Never force-push shared history.
- Review the final diff, status, generated files, and test results before reporting.

## Project-specific rules

This repository targets AMD Instinct MI50/gfx906 acceleration from ARM64 hosts, especially RK3588/Orange Pi 5 Plus, through kernel, ROCm, Vulkan, and llama.cpp integration.

- For image work that exceeds free GitHub-hosted CI resources, prefer a one-shot local build orchestrator that snapshots immutable source pins, requires successful free-CI evidence for the exact source SHA, reuses those CI results as validation gates, and produces the audited artifacts locally. Do not make a maintainer-operated persistent self-hosted runner, third-party runner App, paid compute, or external image-upload destination a prerequisite without explicit user authorization.

- Read the current `README.md`, branch-specific plan/testing notes, build scripts, overlay manifests, and source patch provenance before changing compatibility code. Record the exact kernel, distro/toolchain, ROCm, Mesa, llama.cpp, GPU and host revisions.
- Keep ARM64 cross-compilation, x86-64 host tests, QEMU guest tests, and real RK3588+MI50 execution as separate evidence categories. QEMU can test generic ARM64 userspace/kernel paths; it cannot emulate the gfx906 GPU, its VRAM, PCIe behavior, KFD, or ROCm execution.
- Use CI to compile the supported gfx906/ARM64 combinations, validate patch application, run static checks and host tests, and retain build artifacts/logs. Do not claim GPU runtime support from a successful cross-build.
- Preserve patch provenance, hashes, license notices, and reproducible overlay application/check scripts. Do not replace a validated overlay with a stale or unverified archive.
- For kernel/cache-coherency, DMA, VRAM BAR, PCIe, and GPU memory behavior, state the precise target hardware assumptions and keep the result marked unverified until exercised on the actual RK3588/MI50 system.

## Shared local builder and product isolation

- Keep Armbian source/package caches and the verified active Docker/containerd image store on the shared external builder volume where available. Never infer that a directory is active containerd storage; inspect the containerd process selected by dockerd and require an exact canonical-root match.
- Keep product build outputs, mutable Armbian customization worktrees, source pins, stage attestations, manifests and image release outputs isolated by product and immutable input identity. Share only artifacts whose complete source pins, patch/configuration hashes, architecture/ABI and content digests match.
- The headless bring-up runner keeps a 120 GiB fresh-build threshold. Its 80 GiB cache-reuse mode is accepted only for an explicitly selected existing Armbian checkout that passes origin, exact-framework-SHA, tracked-cleanliness, populated-cache, real-directory and unmounted-.tmp checks; per-stage capacity and artifact audits remain mandatory.
- Serialize builds that share mutable Armbian worktrees or containerd state. Do not run MI50, Carbide and VexRock image assembly concurrently against the same mutable worktree. Preserve existing cache directories and run outputs; no automatic prune/cleanup is permitted.

## Upstream/dependency scope

Major integrations include Linux kernel/amdgpu/KFD, ROCm/LLVM, Mesa/Vulkan, and llama.cpp. Track exact versions, patch applicability, and gfx906/ARM64 support; upstream main is not automatically compatible.

## 8. Keep AGENTS.md current as the project evolves

- Treat this file as a living set of operational instructions, not a one-time policy snapshot. When work reveals a durable project-specific rule, corrected path or command, new build/test entry point, changed dependency/upstream relationship, emulator limitation, hardware constraint, recurring failure, security boundary, or useful workflow preference, assess whether AGENTS.md should be updated.
- Update the narrowest applicable AGENTS.md in the same workstream/session once the change is verified. Put subtree-specific rules in the relevant nested file; put repository-wide rules at the root. Do not duplicate a rule across files when inheritance already covers it.
- Keep instructions evidence-based and actionable. Prefer a concise rule and a pointer to the authoritative design/procedure document over copying large explanations or volatile status into AGENTS.md.
- Remove or revise obsolete, contradicted, overly broad, or disproven instructions when new evidence supersedes them. Check the rest of the file and relevant nested guidance for conflicts before editing.
- Do not add one-off task notes, guesses, personal commentary, or temporary debugging steps. Record transient findings in progress/handoff docs instead.
- Verify referenced files, commands, workflow names, branch names, and dependency versions against the current tree before recording them. At the end of substantial work, include any AGENTS.md maintenance in the diff review and handoff/progress note.


## Resolute image build procedure

- The preferred full Orange Pi 5 Plus Resolute base-image entry point is
  `scripts/run-mi50-resolute-image-local.sh`; its host requirements, storage
  layout, output locations, and release evidence are documented in
  `docs/MI50-IMAGE-CI.md`.
- Run `all --check-only` before a complete ROCm/Armbian rebuild. Use
  `all` for a complete rebuild, `rocm` for the ARM64 ROCm/HIP core prefix,
  `patch` for Armbian kernel-patch-stack validation only, or `image` only
  when reusing a prefix with a matching provenance manifest. The `patch`
  mode must use the same checked Docker `.tmp` bind-mount workspace as image
  mode (sparse ext4 disk-backed by default; `MI50_ARMBIAN_TMP_BACKING=tmpfs`
  is an explicit RAM-backed override), and must not compile the kernel or
  touch the ROCm prefix.
  It must use Armbian's noninteractive `kernel-patches-to-git` command, not
  the interactive `kernel-patch` authoring command. Explicitly disable
  `PUSH_TO_GITHUB` and `PUSH_TO_REPO`, then inspect the log for individual
  patch errors and the failed-patch summary: patch-to-Git mode can return
  success even when it reports failed patches.
- Armbian image assembly must use its supported `PREFER_DOCKER=yes` path.
  Do not bypass Docker host checks with native-host release-check overrides.
- When Docker uses an external containerd image/snapshot store, pass its
  verified active root as `MI50_CONTAINERD_ROOT`. The shared preflight checks
  at least 50 GiB there (10 GiB for patch-only mode) and retains a separate
  10 GiB minimum for a distinct Docker data-root holding metadata/volumes.
  The Carbide local launcher must verify the dockerd-selected containerd
  daemon before setting this variable; do not point it at an inactive store.
- For the Orange Pi 5 Plus, Armbian initially resolves the family override
  from `BOARDFAMILY=rockchip-rk3588` before the core family file changes
  `LINUXFAMILY` to `rockchip64`. Install current-branch overrides as
  `userpatches/config/sources/families/rockchip-rk3588.conf`, not
  `rockchip64.conf`. Keep the Linux 6.18.70 commit pin explicit and verify
  that the Armbian build log records the userpatches family file and selected
  `KERNELBRANCH`.
- Armbian's `ARMBIAN_FIRMWARE_BRANCH` is declared readonly in
  `do_main_configuration()` before the userpatch family file is sourced.
  Pin it with `ARMBIAN_FIRMWARE_BRANCH=commit:<sha>` as an early
  `compile.sh` key/value argument on every command that sources Armbian
  configuration; the CLI carries that argument into the Docker relaunch.
  Never redeclare it in a family override. Verify the selected ref in the
  Armbian build log and component audit.
- New ROCm prefixes must use path-independent
  `PREFIX_INPUTS_SHA_VERSION=2` input digests. Reuse an unversioned legacy
  prefix only through the validated Carbide adapter, with the exact original
  MI50 source commit, ROCm version, Armbian ref, historical
  `/Carbide/platform/mi50-arm` label, and a freshly recomputed legacy digest
  from current build-script/patch bytes. Do not bypass mismatches, rewrite the
  old manifest, or require an unrelated whole-repository commit match for
  versioned v2 prefixes. Preserve the original prefix source commit in the
  image provenance record.
- A downstream distribution must integrate through the validated optional hook contract in `scripts/mi50-downstream-layer.sh`; keep the kernel, AMDGPU/KFD, PCIe coherency, firmware, and ROCm/HIP stack owned by this repository. Require a clean downstream Git checkout, exact origin URL, full commit SHA, tracked relative hook path, and SHA-256 before staging. The hook runs after the core image customizer and may change only downstream user-space/distribution content; record its identity in the image manifest. An optional prebuilt asset may be supplied through the all-or-none `MI50_DOWNSTREAM_PAYLOAD_PATH`, `MI50_DOWNSTREAM_PAYLOAD_NAME`, and `MI50_DOWNSTREAM_PAYLOAD_SHA256` group. The shared core treats the payload as opaque bytes, validates and stages it under `/tmp/overlay`, and records only its safe name and digest.
- Keep the core-only build behavior when all `MI50_DOWNSTREAM_*` values are unset. Partial settings, stale staged hooks, and mismatched existing customization blocks must fail closed. Run `tests/test-mi50-downstream-layer.sh` and `tests/test-mi50-resolute-prepare.py` when changing this contract.
- The first core-only Resolute image may be labeled alpha only after the
  included components compile and the complete rootfs/image audit passes.
  It does not include PyTorch, rocBLAS, hipBLAS, or bitsandbytes, and it is
  not physical Orange Pi/MI50 qualification.
- The experimental ARM64 cross-build's Mesa/GLVND PPA runtime and GL/EGL
  development archives are pinned by version and SHA-256 in the build script.
  The package index is generated from those immutable records, not a live PPA
  index. Refresh all package pins together; do not follow a floating PPA
  revision. Run ARM64 chroots through the temporary device-enabled bind view
  rather than remounting the persistent builder volume globally.
- Keep publication opt-in. A local build must retain its manifest, source
  revisions, patch/payload hashes, raw and compressed SHA-256 files, split
  reassembly evidence, and Armbian log.


## MI50 platform package releases

- Read `docs/MI50-PACKAGE-RELEASE-PLAN.md` before changing package ownership, versioning, repository generation, signing, publication or downstream consumption.
- The primary Armbian package channel is a first-party signed APT archive for validated Debian- and Ubuntu-based suites. A Launchpad PPA is optional for properly source-packaged Ubuntu builds; it does not accept our existing Armbian-built binary packages as a substitute.
- Keep image assembly on the exact local Armbian package artifacts and their audits. Do not make image builds depend on a live public MI50 APT archive.
- When implementing Armbian repository integration, use the pinned framework's `custom_apt_repo` hook, honor `CUSTOM_REPO_WHEN`, and add the MI50 source/keyring only at `image-late`, after package installation. Never add the MI50 package source at `rootfs` or `image-early` when it contains packages produced by Armbian. Preserve official Debian/Ubuntu and Armbian sources.
- Keep repository injection and publication opt-in. Require an explicit supported suite/architecture, `Signed-By` keyring, verified repository signatures, exact package hashes, source attestations and licensing/SBOM evidence. Never use `trusted=yes` or weaken `apt-secure`.
- Audit package-name/version collisions with official Armbian and distribution archives before publishing kernel or firmware packages. Do not use global APT pinning or permit routine APT upgrades to replace RK3588 boot-chain assets until a safe upgrade/recovery contract exists.
- Promote identical package bytes from testing to stable; record per-family physical hardware qualification separately from build and image-integrity checks.

## Isolated TheRock ARM64/gfx906 experiment

- Read `experiments/therock/README.md`, its immutable `lock.json`, the source audit, and the native build script before changing this track.
- Keep TheRock separate from the production ROCm 6.3.3 prefix, image, and builder. Never replace or mutate the production stack from an experimental build.
- Verify the pinned upstream commit, version, GPU target, component exclusions, dependency closure, and source/submodule provenance. Do not advance the pin without reviewing the exact source changes and support matrix.
- Treat source audit, host cross-build, native ARM64 build, Resolute ABI compatibility, and physical MI50 runtime as distinct evidence. None implies the next.
- The expensive native build is manual-only and must use a dedicated Ubuntu 24.04 AArch64 runner and persistent filesystem with at least 240 GiB free. Do not run it in the production image-builder workspace.
- Migration requires reproducible native ARM64 artifacts, a full dependency/ELF/ABI audit against Resolute, safe separate-prefix image packaging, and physical Orange Pi 5 Plus + MI50 validation. Until then, ROCm 6.3.3 remains the production baseline.

## Tool economy and cost control

- Before choosing a tool or external service, assess whether it consumes a finite quota, metered credits, paid compute, or other billable resources. Prefer methods that avoid recurring or finite usage costs when they can achieve the same result reliably.
- Prefer existing local capabilities, cached artifacts, built-in integrations, direct APIs, and free/public resources where appropriate. Use metered browser automation or paid external services only when the required interaction or capability is genuinely unavailable through lower-cost methods.
- Do not use a costly or quota-limited capability for routine work when an equivalent lower-cost method is available. Batch related read operations, avoid redundant polling and searches, reuse verified results, and keep test matrices and validation runs proportionate to the question being answered.
- Do not incur charges, purchase credits, enable paid services, start paid compute, or change billing plans without the repository owner's explicit approval. If a required operation has a material or uncertain cost, stop and explain the cost/benefit before proceeding.
- Never trade away correctness, security, provenance, or required validation merely to save cost. Record when a lower-cost check is only partial, synthetic, or otherwise weaker than the required qualification.
