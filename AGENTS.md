# Agent Instructions

## Working method
- Read this file, the README, contribution/build instructions, and relevant source before editing. Trace the actual call path and data flow; do not infer behavior from filenames or old notes alone.
- Check the current branch, worktree status, diff, remotes, and submodules before changing anything. Preserve existing user edits and uncommitted work; never reset, clean, force-push, or overwrite it to make a task easier.
- Make small, reviewable changes. Prefer short sequential shell commands whose failures remain visible; do not use `set -e`, `exec`, or `exit` to bundle multi-step work.
- Distinguish implemented behavior from plans, guesses, simulation output, and unverified hardware behavior.

## Plans, progress, and handoffs
- For substantial or multi-step work, keep the repository's plan, progress log, and engineering handoff current. Read them before work, update them as decisions or evidence change, and update relevant documents at the end of each work session.
- Record what changed, why, exact verification performed (commands and CI run links when available), results, remaining gaps, and next actionable steps. Do not mark work complete merely because code was written.
- Reuse the existing documentation structure. Create a new plan/progress/handoff document only when the work warrants a durable record; avoid duplicate or stale status documents.

## Verification and claims
- Before claiming success, inspect the diff and run the narrowest relevant tests, then broader build/integration checks affected by the change. Check formatting, generated outputs, and CI results where applicable.
- Add deterministic regression tests for bugs. Prefer fixtures and mocks; do not turn a test into a destructive or live-device operation.
- State exactly what passed, what failed, what was skipped, and what remains unverified. A host test, mock, emulator, or design-rule check is not proof of physical-device behavior.

## Automation and upstream work
- Put repeatable, deterministic checks in CI when practical, extending existing workflows rather than adding redundant jobs.
- When a change fixes an upstream defect or dependency issue, inspect the source project's current implementation and contribution rules. Keep local changes separable, preserve attribution and license notices, and send a focused upstream fix/backport when useful. Do not blindly merge upstream or overwrite project-specific work.

## Project-specific guidance
This repository targets AMD Instinct MI50/gfx906 acceleration from ARM64 hosts, especially RK3588/Orange Pi 5 Plus, through kernel, ROCm, Vulkan, and llama.cpp integration.

- Read the current `README.md`, branch-specific plan/testing notes, build scripts, overlay manifests, and source patch provenance before changing compatibility code. Record the exact kernel, distro/toolchain, ROCm, Mesa, llama.cpp, GPU and host revisions.
- Keep ARM64 cross-compilation, x86-64 host tests, QEMU guest tests, and real RK3588+MI50 execution as separate evidence categories. QEMU can test generic ARM64 userspace/kernel paths; it cannot emulate the gfx906 GPU, its VRAM, PCIe behavior, KFD, or ROCm execution.
- Use CI to compile the supported gfx906/ARM64 combinations, validate patch application, run static checks and host tests, and retain build artifacts/logs. Do not claim GPU runtime support from a successful cross-build.
- Preserve patch provenance, hashes, license notices, and reproducible overlay application/check scripts. Do not replace a validated overlay with a stale or unverified archive.
- For kernel/cache-coherency, DMA, VRAM BAR, PCIe, and GPU memory behavior, state the precise target hardware assumptions and keep the result marked unverified until exercised on the actual RK3588/MI50 system.

## Regular upstream and dependency review

This repository integrates upstream ROCm, LLVM, Mesa/Vulkan, llama.cpp and kernel components through patches and overlays.
- At the start of work touching an integration, check the authoritative upstream repository, supported development branch, recent commits, tags/releases, changelog, and relevant security advisories.
- While the integration remains active, repeat this review at least monthly and before releases or major integration milestones. Record the review date, exact upstream refs/versions, relevant changes, and whether each was adopted, deferred, or rejected with a reason.
- Check for upstream fixes to known local issues, API/ABI changes, compatibility breaks, and security fixes. Do not assume a locally pinned version is current merely because it builds.
- Compare changes before adopting them. Prefer narrow, reproducible updates or backports over blind merges. Preserve local modifications, patch provenance, hashes, attribution, and license notices.
- Run the upstream component's applicable tests and this repository's integration tests after updates. Keep version pins when a newer revision is not yet validated, and explain why.
- Contribute generally useful fixes to the project that owns the defect when appropriate; link the upstream issue, PR, or commit in the local progress/handoff record.
