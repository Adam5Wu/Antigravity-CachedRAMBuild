# Changelog

All notable changes to Antigravity Cached RAM Build are documented in this file.

---

## [Unreleased]

### Breaking Changes
- **Elevated Execution v2.0.0+ required:** Elevated actions now submit `ScriptText` `@p` trampolines over Elevated Execution IPC protocol version 2 with strict switch allowlists and leading-colon argument guards.
- **Modular High-IL provisioner & read-only fallback:** Split the provisioner into `Elevated-AimProvisioner.ps1`, focused library modules, `manifest-meta.json`, and the single-Source-of-Truth `trusted-aim-releases.json` catalog under `C:\Program Files\CachedRamBuild\`. High-IL scripts are excluded from installed plugin bundles, with only four read-only fallback files synced into `tools\lib-readonly\`. Driver uninstall cleanly removes Program Files, ProgramData staging, and the HKLM trust store.
- **Configuration resets & retired CLI flags:** Replaced `build.lowSpaceWarnMB` with percentage-based `build.lowSpaceWarnPct` (5–20%, default 10%) and `build.vmWarmupTriggerMB` with `vmWarmupMinMB` (default 512 MB) without legacy migration, and retired legacy CLI flags `-AllowSsdFallback`, `-MemWarmupTriggerMB`, `-PluginDir`, and `-Serial`.
- **Canonical lock filenames & reserved subfolder:** Enforced canonical `<pid>-<startFileTimeUtc>-<kind>-<nonce8>.json` lock filenames and reserved `tests` in `rootSubfolder` validation.
- **RAMDisk-resident build guide:** Replaced repo-resident `!! Manual Build Readme !!.md` and `.git/info/exclude` edits with eager `<RamBuildRoot>\Manual-Build-Guide.md` generation.

### Added
- **Ephemeral RAMDisk test scratch (`Invoke-CachedTest.ps1`):** Added isolated per-run scratch under `<RamRoot>\tests\<userKey>\` with process-verified locks, 10-minute keep-on-failure `.crb-retained.json` retention (`-AlwaysClean` or `AGY_TEST_ALWAYS_CLEAN=1` for immediate cleanup), PID-free `kind=pin` locks, countdown/Pin/Delete UI controls, and backoff-safe sidecar expiry sweeping.
- **Explorer links, Guide viewer & Worktrees bar:** Added clickable Explorer links for builds, test runs, plugin consumers, and server-resolved project source folders (`/api/open-folder`), a Guide button opening `<RamBuildRoot>\Manual-Build-Guide.md` (`/api/build-guide`), and dedicated Worktrees and Test Runs usage bars.
- **Single-UAC in-place settings & post-reboot boot initialization:** Added `ApplyInPlaceSettings` (label, root subfolder moves, ACLs, boot hook, and Defender toggle in one UAC prompt), post-reboot `InitVolumeAcl` AIM boot hooks, startup layout auto-recreation, and a Settings drift indicator with one-click Repair Permissions.
- **Persistent PowerShell worker & HTTP-first startup:** Added `sidecars/manager/psWorker.mjs` and `sidecars/manager/ps/sidecar-worker.ps1` for serialized `detect-env`, config/projects RMW, lock liveness, and mutex probes (recycling automatically after provisioner updates), plus non-blocking HTTP startup (`#view-loading`), cold-scan coalescing, end-to-end shutdown `AbortController`, and Win32 `GlobalMemoryStatusEx` memory sizing.
- **Shared infrastructure, PNG bundling & contributor docs:** Adopted `Antigravity-PluginCommon` `shared/` helpers (classic UI bundle, shared theme tokens/components CSS, `TestRunnerCore.ps1` matrix, `Invoke-PluginLint.ps1`, `SLoC.md` with `sloc.config.json`), bundled `assets/*.png` dark/light panel screenshots in release zips and installed plugins, moved contributor workflows into repo-only `DEVELOPMENT.md`, and added headless Chromium UI and screenshot checks.

### Changed
- **Unified memory warm-up & driver upgrade staging:** Unified Hyper-V memory warm-up across builds, migration probes, and test scratch via `shared/ps/VmMemoryWarmup.ps1`, and skipped `OnDisk` staging during driver-binary upgrades where reboot is expected.
- **Sidecar responsiveness & packaging:** Switched background notify bursts and action finalizers to offline-only refreshes, collapsed `userTestsDir` sizing into one pass, gated warm-cache build/ccache scans, standardized generic disk terminology, and updated `Register-Plugin.ps1` to mirror `LICENSE` and `assets/*.png` while excluding `DEVELOPMENT.md`, `SLoC.md`, `scripts/`, `shared/test`, and High-IL scripts.

### Security
- **Multi-user ACLs, ProgramData boundary & API containment:** Enforced 4-role / 3-boundary steady-state NTFS ACLs, unified `C:\ProgramData\CachedRamBuild\` traverse-only boundary checks, fail-closed data-directory ACL hardening before IPC bind, `hasUnresolvedTestLocks` blocking across primary and secondary RAMDisk roots, reparse-safe deletions, and POST-only JSON routes with logical-ID containment.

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
