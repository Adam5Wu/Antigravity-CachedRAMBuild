# Changelog

All notable changes to Antigravity Cached RAM Build are documented in this file.

---

## [Unreleased]

### Added
- **First-class `<RamRoot>\tests\` scratch facility:** Added `tools/Invoke-CachedTest.ps1` and `tools/lib/CrbTestEnv.ps1` (wired into `_RamBuildCommon.ps1`) so any project or test runner can acquire isolated per-run scratch under `<RamRoot>\tests\<userKey>\<project>-<timestamp>-<nonce>\` with publish-then-check locks under `tests\.locks\`, fixed-disk temp preservation, and TOCTOU-safe lazy orphan cleanup.
- **Test lock sidecar & dashboard integration:** Added `test` lock parsing, `hasUnresolvedTestLocks` fail-closed cleanup protection, `test-lock-change` IPC notifications, `TestsMB` and active test lock reporting in `Manage-BuildRamDisk.ps1 -Status`, and the Test Runs usage segment and active test lock badge in the dashboard UI.

### Security & Multi-User Hardening
- **PrivateUserParent & SharedLocksDir ACLs:** Refactored steady-state volume ACLs to apply `PrivateUserParent` on `temp` and `tests` (allowing non-elevated ACL auditing while keeping per-user subdirectories private) and `SharedLocksDir` on `tests\.locks` (allowing cross-user lock reads and own-lock creation while blocking cross-user overwrites), with pre-upgrade missing-layout drift detection (`-RequireLayoutDirs`).
- **Reserved subfolder & bundle hygiene:** Reserved `tests` in `rootSubfolder` validation across PowerShell and JavaScript, excluded `tests` from migration user-data walks and subfolder renames, and enforced exclusion of `shared\test` in `Register-Plugin.ps1`.

---

## [3.0.0] - 2026-12-26

### Breaking Changes
- **Admin-protected High-IL provisioner split:** Replaced the monolithic tools provisioner script with modular `provisioner/Elevated-AimProvisioner.ps1`, focused library modules (dual-mode vs High-IL), `manifest-meta.json`, and `trusted-aim-releases.json`. High-IL scripts are excluded from user plugin bundles; `Register-Plugin.ps1` mirrors only the 4 read-only fallback files into `tools/lib-readonly/`.
- **ScriptText + `-Switch=true` `@p` wire format:** Switched `elevatedClient.mjs` from whole-script uploads to `ScriptText` trampolines with strict switch allowlists, value-pair encoding rejecting leading-colon injection, and `@p` splatting.
- **Single-SoT multi-version catalog:** Removed duplicated hardcoded AIM release constants across sidecar, UI, discovery scripts, and provisioner in favor of `trusted-aim-releases.json`.
- **Complete uninstall teardown:** Uninstalling the AIM driver cleanly purges `C:\Program Files\CachedRamBuild\`, `C:\ProgramData\CachedRamBuild\`, and the HKLM trust store after staging cleanup completes.

### Security & Self-Update Hardening
- **High-IL self-check prelude & air-gapped `InstallSelf`:** Enforces protected directory ACLs, Administrators or SYSTEM ownership, zero non-admin write ACEs, zero ancestry reparse points, strict Alternate Data Stream inspection via PowerShell `-Stream *`, exact 11-file + `provisioner.json` inventory (including `lib/SafeDelete.ps1` flattened from the shared module), and SHA-256 verification before loading libraries. Air-gapped installs safely strip `:Zone.Identifier` and copy raw data bytes only.
- **Exclusive ProgramData OnDisk staging:** Restricted OnDisk migration staging solely to `C:\ProgramData\CachedRamBuild\staging`, keeping run directories admin-only during active migration and granting invoking user access only during recovery exits.
- **Multi-user `R:\` ACL hardening & per-user temp directories:** Newly mounted volumes stay admin-only through restore, then enforce steady-state multi-user ACLs (`R:\temp` allows directory creation without listing; user temp and ccache temp directories isolate under `temp\<userKey>`). Discovery surfaces ACL drift in the UI, and writability probes use directory creation to stay compatible with steady-state permissions.
- **Unified autonomous `SelfUpdate` & protocol alignment:** Downloads exclusively over locked-down GitHub HTTPS with TLS 1.2+ guards, bounded redirect allowlists, multi-entry `SHA256SUMS.txt` verification, zero runtime type compilation, and dual mutex handoff. Refuses same-protocol downgrades while supporting transparent protocol alignment on sidecar rollback and atomic in-dir catalog updates.

### Shared Submodule, Consolidation & Distribution
- **3-tier read-only resolution & Base64 arg forwarding:** Sidecar discovery and CAB inspection resolve read-only modules across installed, plugin-bundled, and source tiers, forwarding paths and `rootSubfolder` settings via `CRB_PS_ARGS_B64`.
- **Untrusted `advisory-catalog.json` UI cache & local policy:** Separates background UI update discovery (`#plugin-update-banner`) from authoritative High-IL catalog checks (`requiresCatalogSync`).
- **Shared `Antigravity-PluginCommon` integration & strict `POST`-only API:** Mounted the `shared` submodule for safe deletion, plugin mirroring, sidecar bootstrap, shared dataDir/subfolder validators, elevated IPC client, two-click arm controller, reusable CI/release workflows, and 3-asset release composition. Consolidated PowerShell core libraries, standardized approved verbs with global backward-compatible aliases, removed `Register-Plugin.ps1` shim generation, added `docs/CONSUMER_CONTRACT.md`, and enforced zero JSON data GET routes.
- **Isolated dev mode:** Added `-TestOnlyTrustSource` registration installing into user-local test storage while refusing `%ProgramFiles%` at High IL.

---

## [2.0.0] - 2026-12-22

### Breaking Changes
- Replaced unpinned override switches and embedded binary hash lists with explicit AIM trust parameters (`-AllowUnpinnedInstaller`, `-RefreshTrustedAimHashes`, `-ExpectedInstalledDigest`, installer source selection, and trust resolution plans).
- Retired the monolithic frontend script in favor of modular sidecar UI scripts and removed the unused direct migration mode.

### Security & AIM Trust Model
- Added multi-layer trust verification combining pinned upstream SHA-256 digests, Arsenal and WHQL Authenticode signature checks, and the 64-bit HKLM canonical manifest trust store (`TrustedAimDigests`).
- Added HTTP 409 trust resolution preflight flows, on-demand CAB inspection, and staged clean teardown using staged `aim_ll.exe` and `pnputil.exe` OEM INF removal.
- Closed copy-to-hash TOCTOU races, stripped broker secrets before UI serialization, enforced reparse-safe staging/tree checks, and moved sidecar helper calls onto Base64 `CRB_PS_ARGS_B64`.

### Volume Management, Migration & Build Tooling
- Added in-place volume label updates and drive-letter moves, TempRamDisk and OnDisk data-preserving rebuilds, zero-reboot active AIM updates, native local archive browsing, and Explorer shell notifications.
- Switched build and plugin locks to Win32 `GetProcessTimes` creation-time identity verification, atomic versioned PlatformIO library dependency pooling, worktree collision disambiguation, isolated shell scoping, and parallel programmatic checks.

---

## [1.1.1] - 2026-12-13

- Unified transient UI feedback into a zero-flow-height floating bottom dock with progress popovers, auto-closing error popovers, and a sticky settings footer.
- Added view-level operation locking and backend active job tracking for unmount, uninstall, and Defender exclusion changes.

---

## [1.1.0] - 2026-12-13

- Redesigned Settings with paired volume inputs, Defender security toggle, ccache/warmup group boxes, diff-highlighted rebuild confirmation modals, and Dark/Light theme screenshots.
- Eliminated startup status flicker via synchronous initial HTML state hydration and automatic Windows Explorer volume cache refresh.

---

## [1.0.0] - 2026-12-13

- Initial release featuring the dynamic AIM NTFS RAMDisk sidecar manager, elevated provisioner integration, policy-agnostic build wrappers, pooled ccache and PlatformIO caches, Hyper-V memory warm-up, plugin registration, agent skill documentation, and automated verification suites.
