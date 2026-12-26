# Changelog

All notable changes to `Antigravity-CachedRAMBuild` (`cached-ram-build`) are documented in this file.

---

## [3.0.0] - 2026-12-26

### Breaking Changes
- **Removed `tools/Elevated-AimProvisioner.ps1` in favor of admin-protected `C:\Program Files\CachedRamBuild\` (`provisioner/`):** Split the 5,162-line monolith into `provisioner/Elevated-AimProvisioner.ps1`, 7 focused `provisioner/lib/*.ps1` modules (3 `[DUAL-MODE]`, 4 `[HIGH-IL]`, zero dual-mode -> High-IL dependencies), `provisioner/manifest-meta.json`, and `provisioner/trusted-aim-releases.json`. High-IL scripts are excluded from installed plugin bundles; `Register-Plugin.ps1` mirrors only the 4 read-only fallback files into `tools/lib-readonly/`.
- **Switched `elevatedClient.mjs` to `ScriptText` + `-Switch=true` `@p` trampoline wire format:** Replaced whole-script uploads and `targetMeta` with `mode: 'ScriptText'`, `targetMeta: null`, centralized `encodeProvisionerWireArgs` (`-Switch=true` for present switches, absent switches omitted, strict `['-Key', 'Value']` pairs rejecting `/^-.*:/`), and `@p` hashtable splatting (preserving `$PSBoundParameters.ContainsKey('UninstallDriver')` and supporting leading-`-` label values like `-Label "-TESTRAM"`).
- **Removed single-version `20260420` JS exports (`PINNED_AIM_RELEASE`, `PINNED_AIM_INSTALLED_FILES`) and `$script:PinnedAim*` constants:** Replaced duplicated constants in `installer.mjs`, `main.mjs`, `detect-env.ps1`, `ui/*.js`, `index.html`, and the provisioner with `provisioner/trusted-aim-releases.json` as the single Source of Truth (consumed via `provisionerCatalog.mjs` and `AimTrust.ps1`).
- **Full `ProgramData` & provisioner teardown on `UninstallAll -UninstallDriver:$true`:** Cleanly removes `C:\Program Files\CachedRamBuild\` and `C:\ProgramData\CachedRamBuild\` (reparse-safely after `finally { Remove-StagingDirsSafe }`) alongside `HKLM:\SOFTWARE\CachedRamBuild\TrustedAimDigests` in both `-CleanReinstall` and standard uninstall (`STATUS=OK` and `STATUS=REBOOT_REQUIRED`).

### High-IL Self-Check, Immutable v1 Self-Update & GitHub-Origin Trust
- **High-IL self-check prelude & air-gapped `InstallSelf`:** Enforces `AreAccessRulesProtected -eq $true` on `$PSScriptRoot`, `Administrators`/`SYSTEM` ownership, zero non-admin write ACEs, zero ancestry reparse points, zero unexpected ADS via `Get-Item -LiteralPath <path> -Stream * -ErrorAction Stop`, exact 10-file + `provisioner.json` inventory, and `provisioner.json` SHA-256 verification before dot-sourcing `lib\*.ps1`. `InstallSelf` supports air-gapped manual Admin installation from browser-downloaded zips (exempting `:Zone.Identifier` on input while rejecting other ADS and copying `$DATA` bytes only into protected `CachedRamBuild.new.<guid>` directly under the target parent).
- **Unified autonomous `SelfUpdate` & protocol alignment (zero `-AllowDowngrade`):** Hardcoded locked-down GitHub HTTPS (`Adam5Wu/Antigravity-CachedRAMBuild`, TLS 1.2+ with `Tls13` `IsDefined` guard, 5-hop manual redirect allowlist, `302 -> .../releases` handling, byte caps, `SHA256SUMS.txt` verification, zero `Add-Type` calls, holding `Global\Antigravity-CRB-Provisioner-Active` across child `InstallSelf` with `Global\Antigravity-CRB-Provisioner-Install`). Unconditionally refuses same-protocol downgrades; narrow `-AllowProtocolAlignment` on child `InstallSelf` handles `installed.protocol > expectedProtocol` transparently with Click-1 visibility; smart cross-major catalog-only updates use `.tmp.<guid>` in-dir swaps with rollback (`STATUS=SYNC_CATALOG_ONLY_OK` / `STATUS=SYNC_SKIPPED_INCOMPATIBLE_SCHEMA`).
- **Parent+child staging ACL hardening & CWD handle release:** `Assert-AdminOnlyStagingBase` uses ancestor-aware `Test-AdminOnlyDirectoryAcl` (preferring verified `$env:TEMP`) and hardens both `C:\ProgramData\CachedRamBuild` and `stage\` on fallback with `try/finally` cleanup; `InstallSelf` and `Remove-InstalledProvisionerDir` release both `Set-Location` and `[System.Environment]::CurrentDirectory` before renaming/deleting `$InstallDir`.

### Sidecar Catalog, 3-Tier Resolution, UI & Release Tooling
- **3-tier read-only resolution & `CRB_PS_ARGS_B64` forwarding (`provisionerCatalog.mjs`, `scanner.mjs`, `installer.mjs`):** Resolves read-only PowerShell modules and `trusted-aim-releases.json` across Tier 1 (installed dir) -> Tier 2 (`tools\lib-readonly\`) -> Tier 3 (`provisioner\`), forwarding paths via `CRB_PS_ARGS_B64` into slimmed `ps/detect-env.ps1` (locked to `authoritativeCatalog`) and `ps/inspect-aim-cab.ps1`.
- **Untrusted `advisory-catalog.json` boundary & offline `local` policy:** `advisory-catalog.json` (`DATA_DIR`) drives UI discovery and `pluginUpdateAdvisory` (`#plugin-update-banner` inside `#main-scroll`) via monotonic merge (`schemaVersion === 1`); elevated actions targeting advisory-only releases enforce `requiresCatalogSync: true` (`self_update_required`), and `aimSource: 'local'` honors `allowUnpinnedInstaller` (`-BestEffort` sync + `-AllowUnpinnedInstaller` vs mandatory fail-closed sync).
- **Isolated dev mode (`-TestOnlyTrustSource`) & release automation:** Added `Register-Plugin.ps1 -LinkSource -TestOnlyTrustSource` (`--test-trust-source-dir` / `--test-provisioner-install-dir` via `sidecar.json` `args` + `test-trust-source.json` fallback, High-IL `%ProgramFiles%` refusal, `%LOCALAPPDATA%\CachedRamBuild-Test\`, loud Click-1 banner), `scripts/Build-ProvisionerRelease.ps1`, `.github/workflows/release-provisioner.yml` (with `--prerelease` for hyphenated tags), and `tests/Test-BuildProvisionerRelease.ps1`.

---

## [2.0.0] - 2026-12-22

### Breaking Changes
- **Replaced `-AllowUnpinnedAimVersion` / `allowUnpinnedAim` with Model 5B trust parameters:** Removed `[switch]$AllowUnpinnedAimVersion`, `$script:PinnedAimBinaryHashes`, and `Assert-PinnedAimBinary` from `tools/Elevated-AimProvisioner.ps1`, and removed `allowUnpinnedAim` from `config.mjs`, `tools/lib/CrbConfig.ps1`, `pendingPostRebootMount`, and `/api/action` payloads. Replaced with `-AllowUnpinnedInstaller`, `-RefreshTrustedAimHashes`, `-ExpectedInstalledDigest <sha256>`, `aimSource` (`'pinned' | 'latest' | 'local'`), and `aimTrustResolution`.
- **Retired `/app.js` and dead `'direct'` migration mode:** Replaced monolithic `sidecars/manager/app.js` with `UI_SCRIPTS` (`/ui/*.js`) routes in `uiApi.mjs` and removed unused `'direct'` from `VALID_MIGRATION_MODES`.

### Security & Trust Model (Model 5B)
- **Pinned `20260420` default & 2-way manifest parity (`Elevated-AimProvisioner.ps1`, `installer.mjs`, `scanner.mjs`, `ps/detect-env.ps1`):** Pinned AIM Toolkit `20260420` (`AIMtk.zip`, `2115314` bytes, SHA-256 `83b88e53...bbc400`) and embedded its 10-file installed manifest in `Elevated-AimProvisioner.ps1` and `installer.mjs`, forwarding it via `CRB_PS_ARGS_B64` to `detect-env.ps1` so exact `20260420` installs auto-seed silently while modified/unpinned installs fail closed unless explicitly authorized.
- **High-IL HKLM canonical manifest trust store & unconditional Authenticode:** Recorded `*.exe`/`*.dll` + `driver:phdskmnt.sys` digests in 64-bit `HKLM:\SOFTWARE\CachedRamBuild\TrustedAimDigests` (`TrustSource`: `'pinned-install' | 'unpinned-install' | 'refreshed'`), verified alongside Arsenal (`aim_ll.exe`, `aim_cli.exe`, `aimapi.dll`) and WHQL (`phdskmnt.sys`) Authenticode signatures and reparse-point checks. Lightweight operations (`Unmount`, `SetDefenderExclusion`, `SetVolumeLabel`, `UninstallAll -UninstallDriver:$false`) remain signed-only (`Test-AimLlSigned`).
- **Pre-escalation trust resolution & staged `-CleanReinstall` (`trustPreflight.mjs`, `ps/inspect-aim-cab.ps1`):** Added HTTP `409` `AIM_TRUST_CONFIRM_REQUIRED` / `AIM_PINNED_UNAVAILABLE` resolution plans, on-demand cached SourceForge spot-fetching, `-ExpectedInstalledDigest` TOCTOU binding, Click-1 warning banners, and `Invoke-StagedCleanAimTeardown` (using only staged `aim_ll.exe`, `pnputil.exe` DriverStore cleanup, and reparse-safe directory purging).
- **Broker isolation, TOCTOU closure, staging ACLs & input allowlists:** Added `toPublicElevatedExecPrereq()` to strip broker `token`/`port`; enforced `Assert-AdminOnlyStagingBase`, single-copy-then-hash `Expand-VerifiedAimPackage`, `Assert-SafeExtractedTree`, `Assert-SafeOnDiskStagingDir`, `New-OnDiskStagingRunDir` (`icacls`), and `Assert-SafeOptionalTempRelPath`; eliminated PowerShell string interpolation via `CRB_PS_ARGS_B64` + `ps/*.ps1`; added `validateApplySettings`, `validateTrustResolutionParams`, UNC rejection in `browse-file.ps1` / `computeSafeInitialDir`, and `Register-Plugin.ps1` directory/shim guards.

### In-Place Volume Management, Migration & UX (R1–R6)
- **In-place `SetVolumeLabel` and `MoveDriveLetter`:** Label-only edits update the volume label and registry without dismount or data loss; unlocked drive-letter edits mount the target drive, mirror data excluding `<TempRelPath>`, dismount the old drive, relink junctions, and persist `pendingPostRebootMount.previousDriveLetter` if `REBOOT_REQUIRED` occurs (falling back to the lock-aware Rebuild modal when locks exist).
- **Data-preserving `Rebuild` (`TempRamDisk` / Smart `OnDisk`) & VM warm-up:** Added `POST /api/migration-plan` (`ps/probe-migration.ps1`) and `ps/warmup-vm-memory.ps1` to stage volume data in a temporary dynamic RAMDisk (`CRB_STAGE`, zero SSD wear) or an `icacls`-hardened `OnDisk` staging directory, restoring data and relinking junctions automatically (`<RamRoot>\temp\` is always excluded and wiped).
- **Zero-reboot active `Update AIM`:** Active managed AIM Toolkit updates route through `#rebuild-modal` with `OnDisk` staging, optional `dismountOtherAimDisks`, `Test-AimDriverBinaryChanged` detection, and strict 0-unit / 0-`RamDyn.exe` verification before upgrade.
- **Streamlined Side Pane UI:** Added native `Browse…` local `.zip`/`.cab` picker (`POST /api/browse-aim-installer`), conditional `Latest` source option (`pinnedUpstreamMismatch`), single-click unlocked `Orphan` delete vs 2-click active build/plugin/trust confirmations, unified `#dock-job-popover` 5-mode notification card, synchronous `#crb-initial-state` hydration, and Explorer `MountPoints2` / `SHChangeNotify` refresh.

### Concurrency, CLI & Build Environment
- **Process-verified locks & build serialization (`CrbLocks.ps1`, `locks.mjs`, `ps/query-locks.ps1`):** Switched `.build-locks\` to `<pid>-<startFileTimeUtc>-<kind>-<nonce8>.json` with Win32 `GetProcessTimes` identity verification (failing closed on `ERROR_ACCESS_DENIED`) and per-project `Local\Antigravity-CRB-Build-*` mutex serialization (setup-only in `Enter-BuildEnv.ps1` for nested builds).
- **Atomic versioned `pio-libdeps` pooling & lazy GC (`CrbPioDeps.ps1`):** Populates `<depsHash>-g*` generations and flips `<depsHash>.active.json` atomically without breaking sibling worktrees; added separate stdout/stderr fingerprinting, `-IsolatedDeps`, and `Invoke-PioLibDepsPoolGc`.
- **Store queues, `withPendingJob()` & startup reconciliation (`config.mjs`, `actions/*.mjs`, `elevatedClient.mjs`):** Serialized `config.json` / `projects.json` updates, unified lock-scoped `withPendingJob()`, coalesced `/ipc/notify` (`150 ms`), probed `Global\Antigravity-CRB-Provisioner-Active` on startup, and made `MoveRootSubfolder` transactional with reverse rollback.
- **CLI & worktree improvements (`CrbProjectKey.ps1`, `Enter-BuildEnv.ps1`, `Invoke-CachedBuild.ps1`, `Manage-BuildRamDisk.ps1`):** Added sticky `-hash8` worktree collision disambiguation, isolated `New-Module -AsCustomObject` shell scope, MSVCRT-safe quote forwarding, `-NoCache` across all modes, and `-PassThru`.

### Architecture, Modularization & Code Quality
- **Modularized backend, `ps/*.ps1`, `tools/` & frontend (`ui/*.js`):** Split `main.mjs` into focused ESM modules + `actions/helpers.mjs`, `_RamBuildCommon.ps1`/`_BuildEnvCommon.ps1` over `tools/lib/Crb*.ps1`, and `app.js` into 6 zero-bundler strict-mode IIFE scripts (`ui/*.js`) sharing `UI_SCRIPTS`; consolidated 12 `ps/*.ps1` scripts onto `ps/_ps-common.ps1`; deduplicated `Elevated-AimProvisioner.ps1` in-file and fixed `STATUS=OK` emission (`-SuppressStatusLine`) and redundant pre-mount checks (`-SkipPreMountChecks`, `-SkipDismount`); replaced 8 inline UAC SVGs with `<symbol id="icon-uac-shield">` and fixed `CrbConfig.ps1` `pendingPostRebootMount` parity.
- **Parallel test suite & documentation:** Added parallel `Run-ProgrammaticChecks.ps1` (`-Only`, `-MaxParallel`, `-Serial`, `-QuietPass`, `-FailFast`, `-SkipCrossPlugin`), centralized `tests/lib/TestAssertions.ps1` & `TestResolvers.ps1`, split `Test-SidecarActionsCore.mjs`, `Test-SidecarMigrationAndTrust.mjs`, and `Test-SidecarUi.mjs`, added 2-way manifest & `plugin.json`/`package.json` version parity tests, and refreshed docs and Dark/Light screenshots.

---

## [1.1.1] - 2026-12-13 (`87a224f`)

- Replaced `#global-error-banner` and `#job-progress-card` with a shared app-wide zero-flow-height floating bottom dock (`#floating-dock`) housing unified job progress (`#dock-job-popover`), error popovers (`#dock-error-popover` with 5 s hover-paused auto-close and persistent dirty-Settings mode), and conditional `#settings-sticky-footer`.
- Added uniform view-level locking (`.main-scroll.is-view-locked`) and a shared `runOperation` runner with 200 ms anti-flicker delay for medium PowerShell actions and auto-transition to `Reboot Required` when `Update AIM…` or `Rebuild` requires a restart.
- Published backend `activeUiJob` entries for managed `Unmount`/`UninstallAll` and `SetDefenderExclusion` with action-aware High-IL `RUNNING` messages, eliminated Settings layout shifts, and expanded `Test-ManagerSidecar.mjs` coverage.

---

## [1.1.0] - 2026-12-13 (`8d33cf9`)

- Redesigned Settings with compact paired **RAMDisk Volume** inputs, **Volume Security** Defender toggle, and checkbox-titled **`ccache`** and **`Hyper-V VM Memory Warm-Up`** group boxes; upgraded destructive Rebuild confirmation into a diff-highlighted modal.
- Eliminated initial `Dormant` flash on panel open via synchronous `#crb-initial-state` HTML hydration, fast cached `/api/state`, non-blocking AIM release checks, and automatic Windows Explorer `MountPoints2` / `SHChangeNotify` volume cache refresh.
- Added contextual Windows UAC shield icons, stabilized two-click confirmation button widths, dropped the legacy `Manage-BuildRamDisk.ps1` `AgentTooling` shim in `Register-Plugin.ps1`, and added Dark/Light screenshots (`assets/panel-dark.png`, `assets/panel-light.png`).

---

## [1.0.0] - 2026-12-13 (`aa539d3`)

- Initial release of `Antigravity-CachedRAMBuild`: dynamic AIM NTFS RAMDisk manager sidecar (`sidecars/manager/`), self-contained High-IL provisioner (`tools/Elevated-AimProvisioner.ps1` via `elevated-exec`), policy-agnostic CLI wrappers (`Invoke-CachedBuild.ps1`, `Enter-BuildEnv.ps1`, `Manage-BuildRamDisk.ps1`), pooled `ccache` + PlatformIO `lib_deps` + `pio_build_cache.py`, Hyper-V Dynamic Memory warm-up, `Register-Plugin.ps1`, `SKILL.md`, and programmatic test suites.
