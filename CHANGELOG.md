# Changelog

All notable changes to Antigravity Cached RAM Build are documented in this file.

---

## [Unreleased]

### Changed
- **Documentation split & shared submodule update:** Updated the `shared/` submodule and split contributor workflows (git submodule setup, `-LinkSource` and `-TestOnlyTrustSource` modes, testing policy linking to `shared/TESTING_STANDARDS.md`, and screenshot/CI notes) into repo-only `DEVELOPMENT.md` excluded from release zips and installed bundles, keeping `README.md`, `SKILL.md`, and `docs/ARCHITECTURE.md` focused on end-user documentation.
- **Shared library consolidation & test-harness unification:** Retired CRB-only test wrappers and duplicate helpers (`tests/lib/TestAssertions.ps1`, `tests/Test-EncodingAndSyntax.ps1`, `tools/lib/CrbTestEnv.ps1`, and local `TestSubstDrive` / `domSandbox` / `ReleaseSmokeCheck` / `fsSafeDelete` scaffolding) in favor of `shared/` equivalents (`shared/test/TestAssertions.ps1`, `shared/test/TestSubstDrive.ps1`, `shared/test/ReleaseSmokeCheck.ps1`, `shared/test/domSandbox.mjs`, `shared/test/Invoke-RepoEncodingAndDocsCheck.ps1`, `shared/ps/PsPrimitives.ps1`, `shared/js/fsSafeDelete.mjs`, `shared/js/sidecarBootstrap.mjs`, `shared/ui/components.css`), consolidated CRB test helpers (`TestGitFixtures.ps1`, `TestResolvers.ps1`, `TestSynergyHelpers.ps1`, `sidecarFixture.mjs`), removed retired command/parameter aliases across tools and `Run-ProgrammaticChecks.ps1`, removed legacy `vmWarmupTriggerMB` and pre-generation PIO fallback paths, enforced canonical `<pid>-<ft>-<kind>-<nonce8>.json` lock formatting and `steadyStateAcl.reasons` schema, and expanded the High-IL provisioner manifest to 12 files with `lib/PsPrimitives.ps1`.

### Added
- **Repository-owned SLoC configuration (`sloc.config.json`) & exclusion tests:** Added root `sloc.config.json` defining all five feature buckets and test patterns for parameterized `SLoC.md` generation, extended release-zip and copy-mode registration tests to assert both SLoC files are excluded from packaged bundles, and moved provisioner manifest-meta version and release-tag parity assertions into `tests/Test-EncodingAndSyntax.ps1`.
- **Clickable project-source links & Worktrees usage bar:** Added server-side resolved `project-source` Explorer links on non-orphan Cached Builds subtitles (distinct from build-cache title links, remaining clickable under view lock), added a dedicated Worktrees segment and legend item to the RAMDisk usage bar (backed by non-reparse `worktreesBytes` scanning in `scanner.mjs` and `WorktreesMB` in `Manage-BuildRamDisk.ps1 -Status`), and refreshed the dark/light panel screenshots.
- **Default 10-minute failed test retention & `-AlwaysClean`:** Failed test runs (including uncaught runner exceptions) retain their scratch directory with symlink-safe `.crb-retained.json` metadata and completion mtime before releasing the process lock, while passing runs and `-AlwaysClean` / `AGY_TEST_ALWAYS_CLEAN=1` wipe immediately across `Invoke-CachedTest.ps1`, `CrbTestEnv.ps1`, and `Run-ProgrammaticChecks.ps1`.
- **PID-free pin locks (`kind=pin`) & direct Pinned deletion:** Added restart-safe `tests\.locks\pin-<userKey>-<hash8>.json` locks with fail-closed `GetAttributes`/`lstatSync` directory probing, lightweight serialized `pin-test-run` / `unpin-test-run` actions, `PinnedTestLocks` reporting in `Manage-BuildRamDisk.ps1 -Status`, and direct two-click Delete on current-user pinned entries.
- **Cached Tests countdown UX, Explorer links & Guide button:** Added receding `--pin-progress` 10-minute countdowns with hover-to-Pin/Unpin toggles and 1s in-place ticker updates, clickable Explorer-link titles (`POST /api/open-folder`) across Cached Builds, Cached Tests, and Plugin Consumers with `[data-readonly="1"]` view-lock clickability, and a **Guide** button (`POST /api/build-guide`) opening `<RamBuildRoot>\Manual-Build-Guide.md` via `toggleAuxPane` `fileView` in embedded Antigravity or detached unquoted Explorer selection fallback.
- **Persistent PowerShell 5.1 sidecar worker:** Added `sidecars/manager/psWorker.mjs` and `sidecars/manager/ps/sidecar-worker.ps1` (and registered them in `Register-Plugin.ps1`) using UTF-8 no-BOM `OpenStandardInput`/`OpenStandardOutput` streams, monotonic request ID correlation, kill-on-timeout desync protection, and pre-dispatch-only fallback for `config-rmw`, `projects-rmw`, `query-locks`, and `probe-provisioner-mutex`.

### Changed
- **Shared library alignment & standardized environment variables:** Updated the `shared/` submodule for parameterized SLoC generation and Python discovery, passed PlatformIO and serial monitor environment hints from test resolvers, adopted `AGY_TEST_FIXED_TEMP_DIR`, `AGY_TEST_DRIVE_POOL`, and `encodePowerShellWireArgs` across tools, sidecar IPC, documentation, and tests, and removed the unused legacy warmup mutex constant.
- **ESLint 10 & generic disk terminology:** Updated the `shared/` submodule to install ESLint 10 on CI, replaced media-specific SSD wording with generic disk terminology across `Manual-Build-Guide.md`, CLI output, sidecar UI, skills, and documentation, and promoted `-AllowDiskFallback` with a backward-compatible `-AllowSsdFallback` alias.
- **Retired `Invoke-AgyTestOrphanGc` in favor of backoff-safe sidecar expiry:** Replaced lazy teardown eviction with a single unref'd 32-bit-clamped sidecar timer (`sweepExpiredTestRuns`, 15s–60s retry backoff floor on busy or undeletable entries) and manual Delete / Clear Caches (which bypass the 10s guard for valid `.crb-retained.json` while preserving running and pinned runs).
- **Purely eager RAMDisk-resident `Manual-Build-Guide.md`:** Retired repo-resident `!! Manual Build Readme !!.md`, `generateManualReadme`, and `.git/info/exclude` writes in favor of eagerly generating `<RamBuildRoot>\Manual-Build-Guide.md` for both Git and non-Git folders across `Initialize-ProjectBuildEnv`, `Manage-BuildRamDisk.ps1 -Attach`, and `relink-junctions.ps1` with single-quote-escaped `Set-Location -LiteralPath` commands.
- **Sidecar responsiveness & non-blocking refreshes:** Switched action finalizers and `ipc.onNotifyBurst` to `allowNetwork: false`, collapsed `userTestsDir` sizing into a single pass, reused warm `ccacheInfo` in `clearCaches`/`pruneOrphans`, added warm-cache-gated `skipBuildsScan` and `skipCcacheStats` with live `buildLocksByKey` re-projection, and standardized client job-log start lines to `Initiating …` / `Requesting …`.
- **Volume lock & security hardening:** Enforced `hasUnresolvedTestLocks` fail-closed guards across both primary and secondary RAMDisk roots in `withPendingJob` and `modals.js`, added `validateTestRunDir`, `readRetainedMetaSafe`, and logical-ID containment on `/api/open-folder` and `/api/build-guide`, and captured updated deterministic dark/light panel screenshots.

### Breaking Changes (Earlier Pre-Release Milestones)
- **Admin-protected High-IL provisioner split:** Replaced the monolithic tools provisioner script with modular Elevated-AimProvisioner.ps1, focused dual-mode and High-IL library modules, manifest-meta.json, and trusted-aim-releases.json. High-IL scripts are excluded from user plugin bundles; Register-Plugin.ps1 mirrors only the 4 read-only fallback files into `tools/lib-readonly/`.
- **ScriptText + `-Switch=true` `@p` wire format:** Switched elevatedClient.mjs from whole-script uploads to ScriptText trampolines over Elevated Execution IPC protocol version 2 with strict switch allowlists, value-pair encoding rejecting leading-colon injection, and `@p` splatting.
- **Single-SoT multi-version catalog:** Removed duplicated hardcoded AIM release constants across sidecar, UI, discovery scripts, and provisioner in favor of trusted-aim-releases.json.
- **Complete uninstall teardown:** Uninstalling the AIM driver cleanly purges Program Files, ProgramData staging, and the HKLM trust store after staging cleanup completes.
- **Configurable low-space percentage threshold (`build.lowSpaceWarnPct`):** Replaced `build.lowSpaceWarnMB` with `build.lowSpaceWarnPct` (5–20%, default 10%) across sidecar configuration, migration probes, and default test-runner scratch headroom.

### Added
- **First-class RAMDisk tests scratch facility:** Added Invoke-CachedTest.ps1 and CrbTestEnv.ps1 (delegating to `shared/ps/TestRamScratch.ps1`) so any project or test runner can acquire isolated per-run scratch under `<RamRoot>\tests\<userKey>\` with publish-then-check locks, fixed-disk temp preservation, and TOCTOU-safe lazy orphan cleanup.
- **Test lock sidecar and dashboard integration:** Added test lock parsing, fail-closed `hasUnresolvedTestLocks` cleanup protection, test-lock-change IPC notifications, TestsMB and active test lock reporting in Manage-BuildRamDisk.ps1, and the Test Runs usage segment and active test lock badge in the UI.
- **High-IL `ApplyInPlaceSettings` and subfolder relocation:** Added `ApplyInPlaceSettings` and shared `Invoke-CrbRelocateSubfolder` inside the High-IL provisioner so volume label, 5-directory root subfolder moves, steady-state ACL hardening, and Defender exclusion toggles execute in one UAC prompt, and forwarded `-TempRelPath` and `-NewTempRelPath` across Install, Mount, Rebuild, and MoveDriveLetter with preserved `previousRootSubfolder` across post-reboot relinks.
- **Post-reboot boot auto-initialization & Repair Permissions:** Added `InitVolumeAcl` (with `-TempRelPathB64`, `-RegisterBootHook`, 25 s active-provisioner mutex wait, 25 s early-boot settle/retry, and Windows Application Event Log error reporting under source `CachedRamBuild`), canonical `boot-<Drive>.cmd` + AIM `RunObject` / `<Drive>_RunObject` registration and cleanup across all 5 mount/move/rebuild/settings/init registration sites and 3 dismount/uninstall teardown sites, `Test-CrbVolumeBootHook` drift and `cimOnly` detection, startup layout auto-recreation with boot-hook mutex deferral in `scanner.mjs`, and the Settings gear drift dot (`#settings-drift-dot`) + in-Settings `#acl-drift-warn` banner and lock-free `repair-volume-acl` action.

### Changed
- **Unified VM memory warm-up, test scratch headroom & queued runner:** Adopted shared/ps/VmMemoryWarmup.ps1 across build warm-up, migration probing, and TestRamScratch pre-checks; replaced vmWarmupTriggerMB and -MemWarmupTriggerMB with vmWarmupMinMB (default 512, 256-65536 MB) and -MemWarmupMinMB with legacy migration and compatibility aliases; added memory estimation and skip flags to Invoke-CachedTest.ps1; and enabled cross-repo test queue serialization and commit-gated parallel browser dispatch via shared TestRunnerCore.ps1.
- **Shared `Antigravity-PluginCommon` consolidation & release packaging:** Integrated the `shared` submodule for safe deletion, plugin mirroring, sidecar bootstrap, shared dataDir and subfolder validators, IPC v2 elevated client (`1223` `UAC_CANCELLED` alignment), two-click arm controller, shared browser UI helpers (`sidecarClient.js` and `themeSync.js`), `Invoke-RepoEncodingAndDocsCheck.ps1`, and shared `TestRunnerCore.ps1` orchestration with split test suites and `shared_include` release bundling of `ps/TestRamScratch.ps1`.
- **Classic UI bundle, shared theme tokens & scanner DI:** Bundled the sidecar frontend through the shared classic UI bundle server under `__CRB_UI__` and `registerClassicUiRoutes` (prepending `shared/ui/themeTokens.css` into `/styles.css`), added the sidecar version badge and directional IPC v2 prerequisite banner, clamped the low-space warning threshold to 5–20%, added dependency-injection overrides for RAMDisk and ccache scanning, removed the shadowed `Invoke-CrbTargetCommand` duplicate from Invoke-CachedBuild.ps1, deduplicated AimDiscovery.ps1 probes, adopted shared jsonError responses and `err.data` parsing, marked manager package.json private, and decomposed oversized provisioner and test functions.
- **Provisioner & config hardening:** Propagated `-ProvisionerInstallDir` and `-TestOnlyTrustSource` across Install, Mount, Rebuild, ApplyInPlaceSettings, MoveDriveLetter, and `Invoke-CleanReinstallAndMount`; wrapped `MoveDriveLetter` ACL hardening and boot-hook registration in full dismount-and-hook rollback; contained Enter-BuildEnv.ps1 compatibility aliases in module scope; added lock and mutex guards to Manage-BuildRamDisk.ps1 `-Attach`; tightened config normalization and rejected unsupported migration options on install and driver updates.
- **Shared helper adoption & dead-code retirement:** Unified trust registry readers, Program Files path checks, Base64 temp-path decoding, staging cleanup, `probeProvisionerMutexState`, VM memory helpers, and `AimSelfUpdate.ps1` single-extract staging with pre-release `-TargetTag` protection; adopted shared `FileAtomic.ps1`, `ProcessLiveness.ps1`, `TestRamScratch.ps1` (`Send-AgyCrbIpcNotify`), `fsAtomic.mjs`, `hardenDataDirAcls`, `inspectElevatedRuntime`, and `readSidecarVersion`; escaped Unicode single quotes in PowerShell trampolines; and retired `SetVolumeLabel`, `SetDefenderExclusion`, `-IsTempDir`, `'Standard'`, and unused legacy helpers.
- **Driver-upgrade `OnDisk` staging skip:** Skipped OnDisk staging during driver-binary upgrades where `REBOOT_REQUIRED` is expected (with upfront confirmation modal warnings) while preserving TempRamDisk and OnDisk migration for non-driver rebuilds.
- **Reproducible screenshot & packaging checks:** Added automated dark and light panel screenshot capture with deterministic mock fixtures and integrated dry-run screenshot verification plus release-bundle relative-link checks into the test suite.
- **Registration & documentation harmonization:** Updated Register-Plugin.ps1 (`PositionalBinding = $false`, Write-RegisteredSidecarManifest, required LICENSE, `shared/ps/TestRamScratch.ps1`, shared UI runtime modules including `themeTokens.css`, and `-LinkSource` layout validation), aligned README.md to the 8 unnumbered section headings, and synced SKILL.md and architecture docs.

### Security & Multi-User Hardening
- **Fail-closed provisioner & data-dir ACLs:** Removed all `Remove-Item -Recurse -Force` calls from runtime provisioner scripts in favor of fail-loud reparse-safe removal, routed `%TEMP%` self-update probes under admin-only staging, replaced `SearchOption.AllDirectories` in staging recovery with non-reparse stack walks, and hardened `hardenDataDirAcls()` (imported from shared dataDir.mjs and re-exported by fsSafe.mjs) to fail closed before IPC binds in main.mjs.
- **4-role / 3-boundary steady-state ACLs & ProgramData boundary:** Simplified steady-state volume ACLs to 4 roles (`Root`, `SharedContainer`, `PrivateUserParent`, `SharedLocksDir`) with only 3 protected boundaries (root, temp, tests), two-step `SetOwner` before unprotecting on inheriting roles, safe hardening order (`temp\` and `tests\` protected before `R:\`), unconditional allowance of kernel-materialized owner ACEs on inheriting roles, rejection of any inheritable Authenticated Users ACE, `0x50000000L` generic write mask checks, `-TestOnlyTrustSource` HKLM boot-hook LPE refusal, and unified `C:\ProgramData\CachedRamBuild\` `Traverse, ReadAttributes` root boundary enforcement across `Set-CrbProgramDataRootAcl`, `Assert-AdminOnlyStagingBase`, `New-OnDiskStagingRunDir`, and `buildBootstrapTrampoline`. Also walked all intermediate ancestor segments for multi-segment `rootSubfolder` hardening and drift checks, and added parent-junction lstat guards plus snapshot-first `clearCaches()` ordering in cleanup.mjs and scanner.mjs.
- **Reserved subfolder, staging & bundle hygiene:** Reserved `tests` in rootSubfolder validation, restricted OnDisk migration staging solely to ProgramData, enforced strict POST-only JSON routes, required unconditional Authenticode and SHA-256 verification, and excluded PNG screenshots, High-IL scripts, and `shared/test` from installed plugin bundles.

---

## [2.0.0] - 2026-12-22

### Breaking Changes
- Replaced unpinned override switches and embedded binary hash lists with explicit AIM trust parameters (`-AllowUnpinnedInstaller`, `-RefreshTrustedAimHashes`, `-ExpectedInstalledDigest`, installer source selection, and trust resolution plans).
- Retired the monolithic frontend script in favor of modular sidecar UI scripts and removed the unused direct migration mode.

### Security & AIM Trust Model
- Added multi-layer trust verification combining pinned upstream SHA-256 digests, Arsenal and WHQL Authenticode signature checks, and the 64-bit HKLM canonical manifest trust store (`TrustedAimDigests`).
- Added HTTP 409 trust resolution preflight flows, on-demand CAB inspection, and staged clean teardown using staged aim_ll.exe and pnputil.exe OEM INF removal.
- Closed copy-to-hash TOCTOU races, stripped broker secrets before UI serialization, enforced reparse-safe staging/tree checks, and moved sidecar helper calls onto Base64 `CRB_PS_ARGS_B64`.

### Volume Management, Migration & Build Tooling
- Added in-place volume label updates and drive-letter moves, TempRamDisk and OnDisk data-preserving rebuilds, zero-reboot active AIM updates, native local archive browsing, and Explorer shell notifications.
- Switched build and plugin locks to Win32 `GetProcessTimes` creation-time identity verification, atomic versioned PlatformIO library dependency pooling, worktree collision disambiguation, isolated shell scoping, and parallel programmatic checks.

---

## [1.1.1] - 2026-12-14

- Unified transient UI feedback into a zero-flow-height floating bottom dock with progress popovers, auto-closing error popovers, and a sticky settings footer.
- Added view-level operation locking and backend active job tracking for unmount, uninstall, and Defender exclusion changes.

---

## [1.1.0] - 2026-12-14

- Redesigned Settings with paired volume inputs, Defender security toggle, ccache/warmup group boxes, diff-highlighted rebuild confirmation modals, and Dark/Light theme screenshots.
- Eliminated startup status flicker via synchronous initial HTML state hydration and automatic Windows Explorer volume cache refresh.

---

## [1.0.0] - 2026-12-13

- Initial release featuring the dynamic AIM NTFS RAMDisk sidecar manager, elevated provisioner integration, policy-agnostic build wrappers, pooled ccache and PlatformIO caches, Hyper-V memory warm-up, plugin registration, agent skill documentation, and automated verification suites.
