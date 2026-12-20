# Changelog

All notable changes to `Antigravity-CachedRAMBuild` (`cached-ram-build`) are documented in this file.

---

## [1.3.0] - 2026-12-20

### Breaking Changes
- **Replaced `-AllowUnpinnedAimVersion` and `allowUnpinnedAim`:** Removed `[switch]$AllowUnpinnedAimVersion`, `$script:PinnedAimBinaryHashes`, and `Assert-PinnedAimBinary` from `tools/Elevated-AimProvisioner.ps1`, and removed `allowUnpinnedAim` from `sidecars/manager/config.mjs`, `tools/lib/CrbConfig.ps1`, `pendingPostRebootMount`, and `/api/action` payloads. Replaced with `-AllowUnpinnedInstaller`, `-RefreshTrustedAimHashes`, and `-ExpectedInstalledDigest <sha256>` on `Elevated-AimProvisioner.ps1`, and `aimSource` (`'pinned' | 'latest' | 'local'`), `allowUnpinnedInstaller`, `refreshTrustedAimHashes`, and `expectedInstalledDigest` in the sidecar API.

### Security & Trust Model (Model 5B)
- **Pinned `20260420` `AIMtk.zip` default (`Elevated-AimProvisioner.ps1`, `installer.mjs`):** Pinned AIM Toolkit release `20260420` (`2115314` bytes, SHA-256 `83b88e533dd10917ee38e6b2de3181c7dabb830c9afc76cea366ddc662bbc400`) via `PINNED_AIM_RELEASE` independent of `best_release.json`, failing closed with `AIM_UNPINNED_INSTALLER` unless `-AllowUnpinnedInstaller` is explicitly authorized.
- **HKLM canonical manifest trust store (`HKLM:\SOFTWARE\CachedRamBuild\TrustedAimDigests`):** High-IL installs and explicit trust refreshes record SHA-256 digests for every `*.exe` / `*.dll` directly under `C:\Program Files\AIM Toolkit\` plus `driver:phdskmnt.sys` in the 64-bit registry view (`TrustSource`: `'pinned-install' | 'unpinned-install' | 'refreshed'`), verified by `Assert-InstalledAimTrusted` and `sidecars/manager/ps/detect-env.ps1` using identical `Ordinal`-sorted UTF-8 canonical manifests and reparse-point checks.
- **Unconditional Authenticode & action-scoped verification:** `aim_ll.exe`, `aim_cli.exe`, `aimapi.dll` (`CN="Arsenal Consulting, Inc."`), and `phdskmnt.sys` (`CN="Microsoft Windows Hardware Compatibility Publisher"`) Authenticode checks are never bypassable. `Install` (reusing AIM), `Mount`, `Rebuild` (without installer), and `UninstallAll` (`-UninstallDriver:$true`) enforce full `Assert-InstalledAimTrusted` before touching services, registry keys, or `aim_ll.exe -l`; `Unmount`, `SetDefenderExclusion`, and `UninstallAll -UninstallDriver:$false` invoke lightweight signed-only `Test-AimLlSigned` so unsigned drift never blocks teardown or Defender toggles.
- **Pre-escalation drift detection & Click-1 binding (`trustPreflight.mjs`, `uiApi.mjs`, `elevatedClient.mjs`):** Added `preflightInstalledAimTrust` returning HTTP `409` `AIM_TRUST_CONFIRM_REQUIRED` with `trust` diff payload on `unrecorded` / `drifted` installs and hard-blocking `signature_invalid`. Added `UNPINNED_INSTALLER_WARNING_BANNER` and `TRUST_REFRESH_WARNING_BANNER` in `buildElevatedReason`, plus `-ExpectedInstalledDigest` TOCTOU binding.

### Side Panel UI & Documentation
- **Streamlined trust UX (`index.html`, `app.js`, `styles.css`):** Removed the 5 scattered `Allow unpinned` checkboxes (`#inst-allow-unpinned`, `#unmounted-allow-unpinned`, `#reboot-allow-unpinned`, `#set-update-allow-unpinned`, `#rebuild-allow-unpinned`). Added the 3-way Dormant Advanced **AIM Toolkit Source** selector (`#inst-aim-source`), conditional one-click vs confirmed Settings **Update AIM** (`#set-update-confirm-unpinned`), and the unified radio-choice `#aim-trust-modal` popover inside `#floating-dock` (covering trust refresh, clean re-install, verified clean uninstall, and `AIM_PINNED_UNAVAILABLE` fallback across all elevated actions including Rebuild).
- **Pinned 10-file manifest auto-seeding, upstream spot-fetch & staged `-CleanReinstall`:** Embedded the 10-file `20260420` installed manifest (`$script:PinnedAimInstalledFiles` / `PINNED_AIM_INSTALLED_FILES`) so valid unrecorded `20260420` installs auto-seed `HKLM:\SOFTWARE\CachedRamBuild\TrustedAimDigests` silently with zero confirmation modal; added `AIM_PINNED_POST_INSTALL_MISMATCH` post-install verification; added on-demand cached SourceForge spot-fetch (`verifyInstalledAgainstUpstream` + `ps/inspect-aim-cab.ps1`); and added `-CleanReinstall` (`Invoke-StagedCleanAimTeardown`) executing only verified staged `aim_ll.exe`, purging `C:\Program Files\AIM Toolkit\` reparse-safely, and preserving external persistent `HKLM:\SOFTWARE\AIM-tk` configs while clearly warning about affected RAMDisks.
- **Docs, version bump & tests:** Bumped `plugin.json` and `sidecars/manager/package.json` to `1.3.0`; updated `docs/SECURITY.md` (including the **Accepted Threat-Model Boundary (Medium-IL Pre-Escalation Consent — Model 5B)** subsection), `docs/ARCHITECTURE.md`, `README.md`, `skills/cached-ram-build/SKILL.md`, and the programmatic test suites (`Test-ProvisionerContract.ps1`, `Test-Sidecar*.mjs`, `sidecarFixture.mjs`).

---

## [1.2.0] - 2026-12-16

### Security
- **Eliminated `elevated-exec` broker secret leak (`elevatedClient.mjs`, `uiApi.mjs`):** Added `toPublicElevatedExecPrereq()` to strip `token` and `port` from `/api/state`, `/api/stream`, `/api/action`, and `GET /` `#crb-initial-state` HTML hydration while retaining broker credentials strictly in sidecar memory.
- **Pinned unsigned AIM Toolkit binaries (`Elevated-AimProvisioner.ps1`):** Added `$script:PinnedAimBinaryHashes` (`config.exe`, `RamDiskUI.exe`, `RamDyn.exe`, `AIMtk-svc.exe`, `AIMtk-Dlg.exe`, `MountImg.exe`) verified on both extracted CAB payloads and installed binaries, with explicit `-AllowUnpinnedAimVersion` opt-in that prepends a warning banner to the `elevated-exec` Click-1 prompt.
- **Closed copy-to-hash TOCTOU, staging ACL & CAB traversal gaps (`Elevated-AimProvisioner.ps1`):** Added `Assert-AdminOnlyStagingBase` (with protected `$env:ProgramData\CachedRamBuild\stage` fallback), single-copy-then-hash streaming (`FileShare.Read` into staged archive before SHA-256 verification), and `Assert-SafeExtractedTree` rejecting reparse points, root escapes, and unexpected ADS on `config.exe`.
- **Hardened provisioner edge cases (`Elevated-AimProvisioner.ps1`):** Restricted `Set-DefenderPathExclusion` to verified active AIM volumes (or registered managed drives on cleanup), preserved and restored original `ShellHWDetection` start types (`CrbOrigShellHWStart`), added `taskkill.exe /T /F` process-tree cleanup on timeout, and made `-DriveLetter` optional for `-Action Install -UpdateOnly`.
- **Eliminated PowerShell string interpolation (`fsSafe.mjs`, `sidecars/manager/ps/*.ps1`):** Replaced interpolated `'${esc(x)}'` scriptlets with static `ps/*.ps1` scripts receiving UTF-8 Base64 JSON via `CRB_PS_ARGS_B64` (safe on typographic quotes `U+2018`–`U+201B` and special characters).
- **Strict input validation (`config.mjs`, `installer.mjs`):** Replaced raw `apply-settings` object spread with field-by-field `validateApplySettings` (strict boolean checks, `validateCcachePath`, `validateExtraDefaultBuildDirs`), rejected `//server/share` UNC paths in `localInstallerPath`, and rejected `.` / `..` / dot-only segments in `validatePluginName` and `validateProjectKey`.
- **Registration & shim guards (`Register-Plugin.ps1`):** Added `Assert-SafePluginRoot` deletion guard for non-CRB directories outside `$HOME\.gemini\config\plugins\`, shim marker verification before overwriting `Invoke-ProjectBuild.ps1` / `Enter-BuildEnv.ps1`, and explicit `$global:LASTEXITCODE = 0` reset in shims.

### Concurrency & State Management
- **Nested build-in-shell lock isolation (`CrbLocks.ps1`, `locks.mjs`):** Switched build/shell lock filenames to `<pid>-<startFileTimeUtc>-<kind>-<nonce8>.json` while preserving backward compatibility for legacy `<pid>-<startFt>.json` and `plugins\*\.locks\`.
- **True Win32 `GetProcessTimes` & fail-closed liveness (`CrbLocks.ps1`, `ps/query-locks.ps1`, `locks.mjs`):** Replaced `.NET Process.StartTime` local-time round-tripping with Win32 `OpenProcess(0x1000)` + `GetExitCodeProcess` + `GetProcessTimes` exact UTC `FILETIME`; fail closed (`Alive = true, Unverified = true`) on `ERROR_ACCESS_DENIED` and keep read-only scans (`scanLocks`, `Get-RamBuildLocks`) non-mutating.
- **Per-project build serialization mutex (`CrbLocks.ps1`, `Invoke-CachedBuild.ps1`, `Enter-BuildEnv.ps1`):** Added `Local\Antigravity-CRB-Build-<sha256_16(projectKey)>` (`-BuildLockTimeoutSec`, default `600 s`). `Invoke-CachedBuild.ps1` holds it across setup/build/cleanup while `Enter-BuildEnv.ps1` holds it only during initial setup to prevent nested-build deadlocks.
- **Atomic versioned `pio-libdeps` pooling & lazy GC (`CrbPioDeps.ps1`):** `-RefreshDeps` populates immutable `<depsHash>-g<yyyyMMddHHmmss>-<rand4>\` generations and atomically flips `<depsHash>.active.json` without breaking sibling worktree junctions; added `Invoke-PioLibDepsPoolGc` and live junction unlinking for `-IsolatedDeps` / zero-`lib_deps`.
- **Serialized config queue, unified `withPendingJob()` & startup reconciliation (`config.mjs`, `actions/*.mjs`, `elevatedClient.mjs`, `ipc.mjs`):** Serialized all `config.json` / `projects.json` updates, routed all mutating/destructive sidecar actions through `withPendingJob()` with 5 lock scopes (`volume`, `builds`, `orphans`, `project`, `plugin`), coalesced `/ipc/notify` bursts (`150 ms` debounce), dropped out-of-order snapshots in `app.js`, and probed `Global\Antigravity-CRB-Provisioner-Active` on startup to resume monitoring detached `RUNNING` elevated jobs.
- **Post-reboot `Rebuild` recovery & transactional `MoveRootSubfolder` (`actions/settings.mjs`, `actions/install.mjs`, `actions/uninstall.mjs`):** Persisted `pendingPostRebootMount` on `Rebuild` `REBOOT_REQUIRED` for one-click **Finish Mount After Reboot**, hardened `MoveRootSubfolder` with same-volume renames and reverse `undoMoves` rollback without copy+delete fallback, and ordered managed unmount elevation before junction detachment so UAC `1223` preserves junctions.
- **Worktree collision disambiguation (`CrbProjectKey.ps1`):** Recorded `gitCommonDir` in `projects.json` and `.rambuild-meta.json`, detected cross-repo/sanitization collisions on `<safeRepo>\<safeWtId>`, and disambiguated colliding keys deterministically as `<safeRepo>\<safeWtId>-<hash8>` with sticky persistence.

### CLI & Build Environment
- **Isolated `Enter-BuildEnv.ps1` scope:** Enforced strict dot-sourcing (`.`), encapsulated `_BuildEnvCommon.ps1` inside a private `New-Module -AsCustomObject` closure, prevented `StrictMode`/`$ErrorActionPreference`/helper leakage, and cleaned up both `Exit-BuildEnv` and `Invoke-VmMemoryWarmup` on exit.
- **Build wrapper correctness (`Invoke-CachedBuild.ps1`, `CrbBuildEnv.ps1`, `CrbPioDeps.ps1`, `CrbVmWarmup.ps1`, `Manage-BuildRamDisk.ps1`):** Made `$Command` non-mandatory for friendly errors, added MSVCRT-safe native argument launching for embedded quotes / empty args, applied `-NoCache` (`CCACHE_DISABLE=1`, `RUSTC_WRAPPER`/`SCCACHE_DIR` suppression) across active/dormant/SSD-fallback modes, separated stdout/stderr in `Get-PioDepsFingerprint`, prevented `ctest -V` from matching primary version queries, cached per-invocation Git build-dir discovery, made config/readme/exclude writes atomic UTF-8 no-BOM, and added `-PassThru` to `Manage-BuildRamDisk.ps1`.

### Architecture & Modularization
- **Split `sidecars/manager/main.mjs` into focused ESM modules:** Extracted `config.mjs`, `fsSafe.mjs`, `locks.mjs`, `scanner.mjs`, `installer.mjs`, `elevatedClient.mjs`, `ipc.mjs`, `uiApi.mjs`, `actions/*.mjs`, and `ps/*.ps1`.
- **Split PowerShell common libraries behind backward-compatible facades:** Organized `_RamBuildCommon.ps1` and `_BuildEnvCommon.ps1` over `tools/lib/Crb*.ps1` while preserving existing public function contracts.
- **Dynamic bundle mirroring (`Register-Plugin.ps1`):** Mirrored `tools/`, `sidecars/manager/`, `assets/`, `skills/`, and `docs/` with stale-file pruning and `-LinkSource` sidecar cleanup.

### Tests & Documentation
- Decomposed `Test-ManagerSidecar.mjs` into `tests/lib/sidecarFixture.mjs` and focused `tests/Test-Sidecar*.mjs` suites, added `tests/Test-Registration.ps1`, made cross-plugin/AgentTooling tests portable with `[SKIP]`, and added Phase 1–3 regression coverage.
- Restructured `README.md`, added `docs/ARCHITECTURE.md`, `docs/SECURITY.md`, and `CHANGELOG.md`, updated `skills/cached-ram-build/SKILL.md`, and bumped manifest versions to `1.2.0`.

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
