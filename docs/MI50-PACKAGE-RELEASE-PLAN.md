# MI50 platform package release plan

**Status:** Active plan; implementation and publication are not yet enabled.  
**Last reviewed:** 2027-01-02  
**Scope:** ARM64 MI50 platform packages for Debian- and Ubuntu-based Armbian systems, plus optional Ubuntu-native package builds.

## 1. Release architecture

The canonical distribution channel for packages produced by the Armbian-based MI50 build is a **first-party, signed APT repository** operated for the MI50 platform. It must serve both Debian-based and Ubuntu-based Armbian installations. It complements the official Debian, Ubuntu and Armbian repositories; it does not replace them.

A Launchpad PPA is a **secondary Ubuntu-only build and distribution route** for packages that have proper Debian source packages and can be built and tested on the selected Launchpad Ubuntu series and architectures. A PPA is not a binary upload endpoint for the existing Armbian-built `.deb` files. Do not claim that a Launchpad build is byte-identical to an Armbian-local binary unless that exact equivalence is demonstrated.

GitHub Releases may carry immutable package bundles and their evidence while the signed APT archive is being established, or as a durable fallback. A Release asset by itself is not an APT repository.

### Archive channels

- **testing:** first publication of packages awaiting integration and upgrade validation.
- **stable:** packages that passed the package release gates and explicit promotion review.

Hardware qualification is recorded per package family and in the release manifest. It is not inferred from a successful build or from a package being present in the stable archive. Promotion from testing to stable copies the already-qualified package bytes; it does not rebuild them. A hardware-dependent package must not be described as hardware-qualified until the relevant physical tests pass.

## 2. Supported distribution matrix

ARM64 is the initial target architecture. The initial compatibility targets are:

| Distribution family | Initial target | Status |
|---|---|---|
| Ubuntu-based Armbian | Resolute | Primary image target; package compatibility still requires clean install/upgrade tests |
| Debian-based Armbian | Trixie | First Debian target to qualify |
| Ubuntu Noble, Debian Bookworm/Forky and other suites | Later candidates | Disabled until suite-specific dependency, ABI, install and upgrade tests pass |

The suite is the target OS codename, not the Armbian board name or kernel branch. A repository entry must identify the correct Debian/Ubuntu family, codename and architecture. Never publish one suite's binaries under another suite label merely because both use ARM64.

The supported matrix is data, not a promise that all combinations are currently available. Every suite/architecture pair must be explicitly enabled after validation.

## 3. Package ownership and families

| Family | Intended package contents | Policy |
|---|---|---|
| MI50 integration | Project-owned configuration, udev rules, systemd units, diagnostics and tuning tools | Create a dedicated project-owned Debian package after auditing which image-overlay files are independently installable |
| Kernel and AMDGPU/KFD | Armbian-produced kernel image, modules, headers and device trees incorporating the MI50 patch/configuration set | Preserve the audited Armbian binary package identity and full provenance; require explicit collision/version policy against the official Armbian archive |
| Firmware | Armbian full firmware package and required Vega20 payloads | Verify source revisions, package contents, licenses and hashes; account for the unusually large package size and avoid unnecessary duplicate versions |
| ROCm/HIP core | Separately versioned runtime, compiler and HIP components | Optional package family; preserve the production ROCm 6.3.3 baseline until another stack independently passes its migration gates |
| Compute libraries | rocBLAS, hipBLAS, PyTorch, bitsandbytes and other add-ons | Independently versioned and optional; do not imply they are installed in the current core-only image |
| RK3588 boot chain | U-Boot, SPL, DDR and BL31 assets | Initially publish as image-bound/recovery artifacts, not as packages that routine unattended APT upgrades can replace |

Do not invent final Debian package names before inspecting the actual package output, control metadata, dependency closure and existing Armbian package names. In particular, kernel and firmware package names may overlap with the official Armbian archive. Before publishing them, document version ordering, package selection and any package-specific APT preference required. Never introduce a global APT pin or repository priority that can replace unrelated distribution packages.

The dedicated `mi50-platform` package is project-owned user-space integration; it does not take ownership of kernel, AMDGPU/KFD, PCIe coherency, bootloader or firmware source code.

## 4. Signed APT archive contract

The archive publisher must generate repository metadata from the audited binary package set and publish signed `Release`/`InRelease` metadata. The signed metadata must cover the package indexes and their SHA-256 values. The installed keyring must be available independently of the repository it authenticates.

Every package release must retain:

- Exact MI50 source commit and Armbian framework commit.
- Upstream source URLs, immutable refs and resolved commits for each component.
- Build configuration, patches and overlay hashes.
- Debian package control metadata, architecture and dependency closure.
- Package SHA-256, size, build log, audit report and stage attestation.
- SBOM, copyright/license texts and third-party/firmware notices.
- Supported distribution suites and test evidence.
- Qualification status and known limitations.

APT source entries must use an explicit `Signed-By` keyring and only validated suite/component/architecture combinations. Keep the system's Debian/Ubuntu and official Armbian sources intact. Never weaken `apt-secure`, use `trusted=yes`, or require users to disable signature verification.

The archive implementation must support immutable promotion: testing and stable metadata may differ, but the promoted package files must have identical SHA-256 hashes. Archive index generation/signing and package publication must be auditable and repeatable.

### Armbian image integration

The pinned Armbian framework `3342199060c4d79079e2bca39b31ef089697429a` exposes the `custom_apt_repo` extension hook in `lib/functions/rootfs/distro-specific.sh`. It sets `CUSTOM_REPO_WHEN` to identify the invocation stage and documents `rootfs`, `image-early` and `image-late` behavior.

When the integration is implemented:

1. Continue installing the exact, audited local Armbian package artifacts during image construction. Do not make the build depend on a live public MI50 repository.
2. Do not add an APT source containing Armbian-produced packages during `rootfs` or `image-early`; the pinned Armbian hook explicitly warns against exposing build-produced packages at those stages.
3. Add the MI50 archive keyring and APT source only at `image-late`, after the image's package installation/upgrade phase, so the installed system can receive subsequent updates.
4. Derive and validate the target distribution family, codename and architecture from the target root filesystem. Fail closed for an unlisted suite or architecture.
5. Keep repository injection opt-in until the public archive URL, signing key/fingerprint and suite matrix are provisioned and tested.
6. Add regressions proving default builds remain unchanged, the hook is inert before `image-late`, and the resulting source file uses `Signed-By` and the exact validated suite/architecture.

The current `mi50-amdgpu.sh` extension does **not** yet implement this hook. The framework capability is verified; our repository integration is planned, not operational.

## 5. Launchpad PPA boundary

Use Launchpad only for source packages that can be built reproducibly by Launchpad's builders for an explicitly enabled Ubuntu series and ARM64 architecture. Candidate early contents are project-owned integration and metadata packages, not opaque Armbian binary artifacts.

Before enabling a PPA:

- Create proper Debian source packaging and verify copyright/DEP-5 and license completeness.
- Validate the target Ubuntu series and architecture with a real PPA build.
- Compare package dependencies and ABI against the target Armbian Ubuntu rootfs.
- Keep PPA versions and build provenance distinct from Armbian-local package builds.
- Document which package names are intentionally provided by the PPA and how they interact with the first-party MI50 APT archive.

The PPA is not a prerequisite for Debian-based Armbian and must not become a second, ambiguous source of the same binary package.

## 6. Build, test and publish pipeline

1. **Inventory:** collect package filenames, package/control metadata, architecture, dependencies, sizes, hashes, licenses and source attestations from a successful, fresh component build. Preserve Armbian outputs and failed runs.
2. **Package definition:** create source packaging for project-owned integration, and an explicit audited manifest for binary packages produced by Armbian. Review package-name/version collisions and upgrade ownership.
3. **Artifact audit:** require exact immutable source pins, a fresh package from the current stage, a passing component audit/attestation, complete payload checks and licensing/SBOM evidence. A package timestamp alone is insufficient.
4. **Repository test:** generate a disposable signed APT repository with test keys; verify signatures, index hashes, architecture/suite filtering and package resolution.
5. **Install/upgrade tests:** run clean ARM64 Debian Trixie and Ubuntu Resolute target environments; test install, dependency resolution, upgrade from the previous package set, remove/reinstall and documented recovery/rollback. Add other suites only when tested.
6. **Publication:** manual/opt-in only, after exact-source CI and all package gates pass. Publish package bytes, signed indexes, manifest, checksums, SBOM, notices and concise install/upgrade instructions.
7. **Promotion:** copy the same binaries from testing to stable; verify package SHA-256 equality and retain both publication records.
8. **Image consumption:** record the exact package names, versions and hashes included in each image manifest. Images consume the audited local build outputs; the installed system receives the signed repository source only at the final image stage.
9. **Downstream consumption:** Carbide and VexRock select explicit tested package sets and versions from the same platform release. They do not fork or independently rebuild the MI50 kernel/firmware foundation.

Standard hosted CI should cover source-package lint, control-file validation, manifest and repository-index checks, synthetic signing/verification, and disposable APT install/upgrade fixtures. Large Armbian kernel/firmware builds remain on the established audited local builder unless free hosted CI can demonstrably handle them. Do not add paid compute, permanent self-hosted runners, new external services or automatic publication without explicit approval.

## 7. Package release readiness

Package maturity is separate from the image's 70/100 alpha, 85/100 beta and 100/100 RC score:

- **Package alpha:** exact source and build provenance; fresh package; complete control metadata, dependencies and payload audit; SHA-256; applicable license/SBOM/firmware notices; signed repository metadata; successful clean ARM64 installation.
- **Package beta:** alpha plus upgrade/removal/reinstall/recovery tests on every advertised distribution suite and architecture.
- **Hardware-qualified:** package-family-specific physical evidence. Kernel, firmware, AMDGPU/KFD and ROCm claims require the relevant Orange Pi/MI50 tests; pure user-space diagnostic packages do not inherit GPU qualification claims.
- **Stable:** explicit project acceptance, known upgrade path, retained evidence, and no unresolved release-blocking security/licensing or package ownership issues.

A package is not stable merely because an image containing it passed its image-integrity audit. Conversely, a package can be released independently of an image when its own gates pass.

## 8. Decisions and blockers

The following decisions are intentionally open and must be settled before public publication:

- Public archive hostname and static/object-storage provider, including storage/bandwidth and retention costs.
- Archive signing-key owner, offline/protected custody, fingerprint, backup and rotation/revocation procedure.
- Exact first supported Debian/Ubuntu suite matrix after install/upgrade testing.
- Actual package inventory and naming/version collision policy from the next successful fresh Armbian build.
- Whether the PPA is needed for any package that cannot be adequately distributed through the first-party archive.
- Publication automation and authorization boundary.

Do not commit a private signing key, publish placeholder repository URLs, enable an unprovisioned source in images, or claim an APT install command works before the archive and keyring are deployed.

## 9. Current verified state — 2027-01-02

- Branch `fix/rk3588-mi50-firstboot-diagnostics` at `7c9e4a0908d3cf7201da0267e20f9c3dbfba725a` passed standard CI run [53270098986](https://github.com/HelaFaye/mi50-arm/actions/runs/53270098986), including checks, ARM64 QEMU, AMDGPU TTM compile and Resolute ARM64 customizer.
- Optional gfx906 workflow [53270098943](https://github.com/HelaFaye/mi50-arm/actions/runs/53270098943) passed its three compile/audit jobs; the self-hosted MI50 job was skipped.
- The prior local headless run passed kernel and RK3588 boot-chain attestations but failed its firmware audit because the package's immutable-source/cache provenance was not established. The cache-bypass/freshness correction is present and CI-validated at the branch head; it has not yet been confirmed by a new local firmware stage.
- No first-party public MI50 APT archive, package signing key, Launchpad PPA or package publication workflow has been provisioned.
- No package family is being declared hardware-qualified by this plan.

## 10. Ordered next work

1. After the current firmware cache correction, run a fresh exact-head headless build and obtain a passing firmware package audit/attestation; do not reuse the failed firmware package.
2. Inventory all actual kernel, firmware and boot-chain package outputs and their control metadata from that passing run.
3. Design the project-owned `mi50-platform` package and a package manifest schema around the files already installed by the image customizer.
4. Implement a local, deterministic signed-repository fixture and its CI tests before selecting a public host.
5. Implement the opt-in Armbian `custom_apt_repo` integration at `image-late` only, with fail-closed suite/keyring tests.
6. Select the archive host and signing-key custody, then enable manual publication to testing.
7. Validate Debian Trixie and Ubuntu Resolute installation/upgrade, promote only exact package bytes, and evaluate the optional Launchpad source-package lane.
8. Connect Carbide and VexRock to explicit, compatible MI50 package sets after their own integration tests.
