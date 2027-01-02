# Architecture (`cached-ram-build`)

Cached RAM Build pairs a Medium-IL Antigravity Sidecar Manager (`sidecars/manager/`), policy-agnostic PowerShell 5.1 CLI wrappers (`tools/`), and a modular, admin-protected High-IL AIM Toolkit provisioner (`C:\Program Files\CachedRamBuild\`, sourced from `provisioner/` and invoked via auditable Elevated Execution trampolines) to manage a dynamic NTFS RAMDisk and redirect build directories into RAM without touching source checkouts on disk.

---

## Component & Module Layout

### PowerShell Libraries, Build Helpers & CLI Entrypoints

`_RamBuildCommon.ps1` and `_BuildEnvCommon.ps1` act as facades over focused modules under `tools/lib/` and shared runtime helpers under `shared/ps/`:

| File | Responsibility |
|---|---|
| _RamBuildCommon.ps1 | Facade loading shared/ps/{PsPrimitives,FileAtomic,ProcessLiveness,VmMemoryWarmup,TestRamScratch}.ps1 (with dual-command PsPrimitives guards) and tools/lib/ (CrbCore through CrbBuildEnv). |
| _BuildEnvCommon.ps1 | Facade loading _RamBuildCommon plus CrbPioDeps and CrbVmWarmup for build entrypoints. |
| lib/CrbCore.ps1 | Path helpers, atomic UTF-8 writes (shared/ps/FileAtomic.ps1), SHA-256/native quoting (shared/ps/PsPrimitives.ps1), mutex helpers, native runner (Invoke-CrbTargetCommand), user keys, and Git runners; stays Add-Type-free on load by relying on lazy Initialize-* helpers in PluginCommon. |
| lib/CrbConfig.ps1 | Config/project normalization, mutex RMW, active RAM config resolution, writable probe, and subfolder validation. |
| lib/CrbProjectKey.ps1 | Build stack detection, cached Git build dirs, depth-2 ProjectKey computation, and worktree disambiguation. |
| lib/CrbJunctions.ps1 | Reparse-safe deletion (`shared/ps/SafeDelete.ps1`), NTFS junctions, dangling-junction healing, and volume relinking. |
| lib/CrbLocks.ps1 | Process identity (`shared/ps/ProcessLiveness.ps1`), build lock CRUD, per-project mutex, and IPC client. |
| lib/CrbCcache.ps1 | ccache lookup, shared ccache config sync, and stats parsing. |
| lib/CrbPioDeps.ps1 | PlatformIO dependency fingerprinting, atomic versioned libdeps pooling, and unreferenced pool GC. |
| lib/CrbVmWarmup.ps1 | CRB minimum-floor policy wrapper over `shared/ps/VmMemoryWarmup.ps1` and lightweight build or test command classification. |
| lib/CrbBuildEnv.ps1 | Build env setup (`Initialize-ProjectBuildEnv`), per-user temp overrides, and purely eager `<RamBuildRoot>\Manual-Build-Guide.md` generation for Git and non-Git folders (zero `.git/info/exclude` writes). |
| pio_build_cache.py | PlatformIO extra script wiring pooled ccache and compiler wrapper flags during RAMDisk builds. |
| Invoke-CachedBuild.ps1 | Subprocess-scoped build runner enforcing project serialization, env overrides, and MSVCRT quoting. |
| Invoke-CachedTest.ps1 | Generic test runner directly acquiring `shared/ps/TestRamScratch.ps1` scratch (`-MinFreeMB 0` syncs with `build.lowSpaceWarnPct`) with memory estimation, lightweight skip flags, 10-minute keep-on-failure retention, and `-AlwaysClean` immediate cleanup. |
| Enter-BuildEnv.ps1 | Dot-sourced interactive shell wrapper using module closure to avoid global StrictMode/helper leakage. |
| Manage-BuildRamDisk.ps1 | CLI for status (`WorktreesMB`, `TestsMB`, `TestLocks`, `PinnedTestLocks`), attach (with eager `Manual-Build-Guide.md`), migration, orphan pruning, and safe detach. |
| lib-readonly/ | Installed-bundle-only folder holding the 4 read-only fallback files (`AimReadOnlyCommon.ps1`, `AimDiscovery.ps1`, `AimTrust.ps1`, `trusted-aim-releases.json`). |

### Modular High-IL & Dual-Mode Provisioner

Installed into admin-protected `C:\Program Files\CachedRamBuild\` via GitHub bootstrap or manual Admin setup. Dual-mode libraries have zero dependencies on High-IL modules:

| File | Mode | Responsibility |
|---|---|---|
| Elevated-AimProvisioner.ps1 | Entrypoint | Thin front-end running ACL/ADS/manifest self-verification, High-IL %ProgramFiles% refusal in test mode, module load, and dispatch (including InitVolumeAcl with -TempRelPathB64 and -RegisterBootHook). |
| manifest-meta.json | Metadata | Release protocol and version metadata (see `provisioner/manifest-meta.json`). |
| trusted-aim-releases.json | Single SoT | Multi-version verified AIM Toolkit catalog schema, catalogVersion, defaultVersion, and releases map. |
| lib/AimReadOnlyCommon.ps1 | Dual-Mode | Shared constants, System32/Registry64 helpers, native process runner, SHA-256, canonical manifest hash, ancestor-aware ACL checks, and Get-CrbExpectedBootHookSpec. |
| lib/AimDiscovery.ps1 | Dual-Mode | AIM disk inventory, registry and CIM mapping, reboot-pending PFRO check, 4-role steady-state ACL drift probe, Test-CrbVolumeBootHook (with cimOnly detection), Defender probe, and Win32 GlobalMemoryStatusEx RAM sizing (Get-CrbSystemMemorySizing via CrbProvDosDeviceQuery::GetMemoryStatus with Win32_OperatingSystem fallback). |
| lib/AimTrust.ps1 | Dual-Mode | Multi-version catalog normalization, Authenticode signature checks, HKLM digest store CRUD, auto-seeding, and CAB inspection. |
| lib/AimCommon.ps1 | High-IL | HKLM trust path init, path chain and ZipSlip validators, TempRelPath guard, and active provisioner mutex handoff with configurable WaitTimeoutMs. |
| lib/AimInstaller.ps1 | High-IL | Admin-only staging fallback, copy-to-hash package verification, CAB extraction, DriverStore OEM INF teardown, and driver-change checks. |
| lib/AimVolume.ps1 | High-IL | TempRamDisk/OnDisk migration staging, ProgramData root boundary ACLs, admin-only mount and restore, 4-role/3-boundary steady-state ACLs, boot-hook registration/cleanup, InitVolumeAcl, subfolder relocation, ApplyInPlaceSettings, Defender exclusions, and dismount. |
| lib/AimSelfUpdate.ps1 | High-IL | Locked GitHub HTTPS downloader, redirect allowlist, multi-entry checksum parser, self-update state machine, and atomic InstallSelf. |
| lib/PsPrimitives.ps1 | Dual-Mode | Flattened by release packaging from `shared/ps/PsPrimitives.ps1` for SHA-256 hex hashing, property lookup, and native argument quoting. |
| lib/SafeDelete.ps1 | Dual-Mode | Flattened by release packaging from `shared/ps/SafeDelete.ps1` for reparse-safe tree removal. |

### Sidecar Manager ESM Backend & Frontend

| Module | Responsibility |
|---|---|
| provisionerCatalog.mjs | 3-tier read-only resolution, installed metadata reader, advisory catalog check, monotonic merge, and sync planning. |
| main.mjs | Entrypoint wiring stores, dataDir.mjs (concurrent `loadSidecarSdk` + `hardenDataDirAcls` strictly before `ipc.listen()`, `ANTIGRAVITY_EXECUTABLE_DATA_DIR` ignored), `psWorker`, scanner, elevated client, IPC (`allowNetwork: false` on notify bursts), UI routes, non-blocking HTTP-first startup (`initialScanPromise` with single unattended auto-retry and server-side freshness cooldown), end-to-end shutdown `AbortController`, single-timer backoff-safe test expiry scheduler, and state (`aclDrift`). |
| psWorker.mjs | Per-`startManager` persistent PowerShell 5.1 NDJSON worker over UTF-8 streams hosting `detect-env`, config/projects RMW, lock liveness, and mutex probes; supports monotonic request IDs, kill-on-timeout desync protection, `queueTail`-serialized `recycle()`, fast abort with bounded exit wait on idle or read-only ops, and pre-dispatch-only one-shot fallback. |
| config.mjs | Config schema defaults (`build.lowSpaceWarnPct`), normalization, user temp keys, `validateRootSubfolder`, and worker-backed serialized store writes. |
| fsSafe.mjs | Reparse-safe deletion, `fsAtomic.mjs` atomic writes, `getCachedUserSid()` strict/loose SID reuse, `validateTestRunDir`, `readRetainedMetaSafe` (symlink-safe `.crb-retained.json` reader), writability probe, lstat walk, and `AbortSignal`-aware Base64 PS/exe runners. |
| locks.mjs | Build, plugin, and test lock parser (including scope-gated PID-free `kind=pin` locks with fail-closed probing), Win32 liveness filter via `psWorker`, dead-lock pruning, `AbortSignal` threading, `hasUnresolvedTestLocks`, and conflict formatter. |
| scanner.mjs | System discovery via persistent `psWorker` `detect-env` (propagating cold probe errors while preserving warm caches), ccache detection, boot-hook mutex deferral, startup layout auto-recreation, single-pass `userTestsDir` sizing, non-reparse `worktrees\` sizing (`worktreesBytes`), `hasManualGuide` detection, warm-cache-gated `skipBuildsScan`/`skipCcacheStats` with live lock re-projection, shutdown `AbortSignal` checks, and DI scan hooks. |
| installer.mjs | Catalog-backed AIM installer download, `AbortSignal`-aware CAB inspection bridge (without poisoning verify cache on abort), ZipSlip-safe ZIP reader, and ccache installer. |
| elevatedClient.mjs | `inspectElevatedRuntime` client, secret stripping, `@p` trampolines (retiring `SetVolumeLabel`/`SetDefenderExclusion` for `ApplyInPlaceSettings`), `psWorker.recycle()` on `STATUS=SYNC_OK` / `STATUS=INSTALL_SELF_OK`, ProgramData ACLs, and reconciliation (triggering Branch A post-reconcile scan via `onPendingJobReconciled`). |
| ipc.mjs | Authenticated loopback `/ipc/notify` HTTP server with bounded body parsing, timing-safe auth, and coalesced state scans. |
| uiApi.mjs | HTML hydration, `registerClassicUiRoutes` bundling (`/app.js`, `/styles.css` with `shared/ui/themeTokens.css` and `shared/ui/components.css` prepended), POST-only state/stream (`buildStreamResponse` cold/warm payloads and `runOrJoinColdScan` coalescing)/action routes, logical-ID `/api/open-folder`, and `/api/build-guide`. |
| actions/*.mjs | Action router (`actionInFlight` lock, fail-closed `hasUnresolvedTestLocks` on primary and secondary roots, cold `refresh`/`recheck` coalescing via `runOrJoinColdScan`), trust plans, adopt, install, 3-tier settings, `repair-volume-acl`, `pinTestRun`/`unpinTestRun`/`sweepExpiredTestRuns` (with `AbortSignal` short-circuit), `deleteTestRun`, non-blocking `allowNetwork: false` finalizers, and uninstall. |
| app.js & ui/*.js | Frontend bootstrap (`classicUiBundle.mjs`, `__CRB_UI__`) and UI modules rendering `#view-loading` placeholder (after `#view-settings`) with single-attempt manual Retry via shared `retryInitialScan()`, `#panel-version`, `#elev-compat-banner`, Worktrees and Test Runs usage bars, clickable Explorer links (`data-readonly="1"`), 1s countdown/Pin ticker, `ui.seq` cold advancement, and Guide button. |
| ps/*.ps1 | Persistent `sidecar-worker.ps1` (`_worker-handlers.ps1` with `try/finally` `$ErrorActionPreference` restoration, script-scope lazy `$null = .` dot-sourcing, and `(path, mtime, length)` module cache invalidation for `detect-env` read-only modules) plus thin scripts over `Add-Type`-free `_ps-common.ps1` (fallback scripts dot-sourcing `CrbCore.ps1` explicitly). |

### Release Packaging & Plugin Distribution

- `scripts/Build-ProvisionerRelease.ps1`: Verifies manifest version parity, validates the AIM catalog, flattens `PsPrimitives.ps1` and `SafeDelete.ps1`, and builds 3-asset releases with `SHA256SUMS.txt`.
- `Register-Plugin.ps1`: Mirrors the self-contained bundle (including `LICENSE`, `sidecars/manager/psWorker.mjs`, `sidecars/manager/ps/sidecar-worker.ps1`, `sidecars/manager/ps/_worker-handlers.ps1`, `shared/ps/PsPrimitives.ps1`, `shared/ps/VmMemoryWarmup.ps1`, `shared/ps/TestRamScratch.ps1`, `shared/ui/themeTokens.css`, and `shared/ui/components.css` while excluding `scripts/`, PNG screenshots, `shared/test`, and High-IL scripts) or configures `-LinkSource` development mode.

---

## Read-Only Resolution, Wire Trampolines & Self-Update

### 3-Tier Read-Only Resolution

```mermaid
flowchart TD
    Probe["Medium-IL Sidecar & ps/*.ps1\n(detect-env.ps1, inspect-aim-cab.ps1, installer.mjs)"]
    Tier1{"Tier 1: Installed dir exists\n(Program Files or test install dir)\n& non-reparse & schemaVersion === 1?"}
    Probe --> Tier1

    Tier1 -->|"Yes (Authoritative SoT)"| PfLib["Load lib/AimReadOnlyCommon.ps1,\nAimDiscovery.ps1, AimTrust.ps1 +\ntrusted-aim-releases.json from installed dir"]
    Tier1 -->|"No (or unsupported schemaVersion)"| Tier2{"Tier 2: pluginRoot/tools/lib-readonly/\nexists?"}
    Tier2 -->|"Yes (Production bundle fallback)"| Bundled["Load read-only modules +\ntrusted-aim-releases.json from tools/lib-readonly/\n(no High-IL scripts present)"]
    Tier2 -->|"No (-LinkSource worktree)"| Tier3["Tier 3: repoRoot/provisioner/\n(lib/ + trusted-aim-releases.json)"]

    AdvMerge["Monotonic merge of DATA_DIR/advisory-catalog.json\n(only if schemaVersion === 1 & advisory > authoritative)\nSTRICTLY for UI update discovery (never detect-env.ps1)"]
    PfLib --> AdvMerge
    Bundled --> AdvMerge
    Tier3 --> AdvMerge
```

The scanner and installer forward resolved install, library, catalog, and `tempRelPath` settings via Base64 `CRB_PS_ARGS_B64` into discovery and CAB inspection scripts. Trust evaluation always uses the authoritative catalog, while UI discovery merges advisory releases monotonically.

### Wire Trampolines & Self-Update State Machine

Elevated client invocations submit `ScriptText` trampolines with `targetMeta: null`. Switches are emitted as `-Switch=true` (omitting absent flags to preserve parameter binding checks) and value arguments as strict pairs rejecting leading-colon tokens. The trampoline parses arguments into `$p` and splats `& ... @p`, returning the provisioner exit code.

`computeProvisionerSyncPlan` selects one of five modes: bootstrap (missing or corrupt install), skip teardown (driver uninstall), mandatory self-update (protocol/version mismatch or catalog sync needed), best-effort optional update (newer release or catalog version), or direct execution when up to date.

```mermaid
flowchart TD
    Trigger["User Triggers Elevated Action"]
    Plan{"computeProvisionerSyncPlan()"}
    Trigger --> Plan

    Plan -->|"bootstrap"| Boot["Bootstrap Trampoline\n(fetch release, TLS 1.2+, SHA256SUMS.txt,\nstage -> InstallSelf + optional SelfUpdate)"]
    Plan -->|"skip_teardown"| Tear["Routine Trampoline (Skip Sync)\n-> @p splat -> UninstallAll -> Remove Program Files & ProgramData"]
    Plan -->|"up_to_date"| Direct["Routine Trampoline\n-> @p splat -> Action"]
    Plan -->|"self_update_required / optional"| Routine["Routine Trampoline\n-> SelfUpdate -MaxProtocol N [-TargetTag vS] [-BestEffort]\n-> check LASTEXITCODE"]

    Routine --> Resolve["Resolve latest release\n(zero Add-Type calls; holds Provisioner-Active mutex)"]
    Resolve --> FastPath{"latest compatible?\n(proto <= MaxProto & same major\nas TargetTag/installed)"}
    FastPath -->|"Yes & newer (or proto mismatch)"| Stage["Direct-under-parent .new.<guid>\n(protected ACL + DATA-only copy -> GUID swap)\nvia child InstallSelf (Provisioner-Install mutex)"]
    FastPath -->|"No (higher major or proto > MaxProto)"| FloorCheck{"-TargetTag passed AND\n(proto != MaxProto or installed < TargetTag)?"}
    FloorCheck -->|"Yes"| Align["Fetch -TargetTag zip (proto <= MaxProto)\nChild InstallSelf (-AllowProtocolAlignment\nONLY if installed.proto > MaxProto)"]
    FloorCheck -->|"No"| CatOnly{"latest trusted-aim-releases.json\nschemaVersion === 1 &\n(catalogVersion > current or local invalid)?"}
    Align --> CatOnly
    CatOnly -->|"Yes"| SwapJson["In-dir .tmp.<guid> atomic swap\n+ patch provisioner.json + rollback\n(STATUS=SYNC_CATALOG_ONLY_OK)"]
    CatOnly -->|"No (incompatible schema)"| SkipSchema["Leave disk untouched\n(STATUS=SYNC_SKIPPED_INCOMPATIBLE_SCHEMA)"]

    Boot --> Direct
    Stage --> Direct
    SwapJson --> Direct
    SkipSchema -->|"-BestEffort only"| Direct
    Resolve -->|"Up to date / offline (-BestEffort)"| Direct
```

Self-update status markers distinguish up-to-date, full update, catalog-only update, offline best-effort skip, and incompatible-schema skip. Downgrade switches are never exposed.

---

## Persistent Schemas & State

Default state resolves via `ANTIGRAVITY_APP_DATA_DIR` (`shared/js/dataDir.mjs`); CRB intentionally ignores `ANTIGRAVITY_EXECUTABLE_DATA_DIR` (see [Consumer Contract](CONSUMER_CONTRACT.md)).

### Provisioner Catalog & Release Metadata

- `provisioner/manifest-meta.json`: Tracks protocol, version, and releaseTag parity (validated by `scripts/Build-ProvisionerRelease.ps1`).
- `provisioner/trusted-aim-releases.json`: Tracks schemaVersion, monotonic catalogVersion, defaultVersion, and verified releases with file digests. Both PowerShell and JavaScript normalize release entries consistently.

### Install-Time Provisioner Manifest (`provisioner.json`)

Generated strictly at install or self-update time inside `C:\Program Files\CachedRamBuild\`:

```json
{
  "protocol": 1,
  "version": "3.0.0",
  "releaseTag": "v3.0.0",
  "catalogVersion": 1,
  "installedAtUtc": "2026-12-26T00:00:00Z",
  "files": {
    "Elevated-AimProvisioner.ps1": "<UPPERCASE_SHA256>",
    "manifest-meta.json": "<UPPERCASE_SHA256>",
    "trusted-aim-releases.json": "<UPPERCASE_SHA256>",
    "lib/AimReadOnlyCommon.ps1": "<UPPERCASE_SHA256>",
    "lib/AimDiscovery.ps1": "<UPPERCASE_SHA256>",
    "lib/AimTrust.ps1": "<UPPERCASE_SHA256>",
    "lib/AimCommon.ps1": "<UPPERCASE_SHA256>",
    "lib/AimInstaller.ps1": "<UPPERCASE_SHA256>",
    "lib/AimVolume.ps1": "<UPPERCASE_SHA256>",
    "lib/AimSelfUpdate.ps1": "<UPPERCASE_SHA256>",
    "lib/PsPrimitives.ps1": "<UPPERCASE_SHA256>",
    "lib/SafeDelete.ps1": "<UPPERCASE_SHA256>"
  }
}
```

### Advisory Cache & Config Stores

- `advisory-catalog.json`: Untrusted UI discovery cache checked on background TTL (see `provisionerCatalog.mjs`), never trusted by discovery scripts or High-IL actions without independent checksum verification.
- `config.json`: Canonical defaults (`build.lowSpaceWarnPct`) and field ranges live in `sidecars/manager/config.mjs` (validated by [Consumer Contract](CONSUMER_CONTRACT.md) schema tests). Tracks state, ownershipMode, pendingJob, pendingPostRebootMount (with previousDriveLetter for post-reboot junction relinking), volume settings, and build settings.
- `projects.json` & `.rambuild-meta.json`: Track depth-2 project keys, source paths, Git common directories, and junctioned build directories for discovery and collision resolution.
- `HKLM:\SOFTWARE\CachedRamBuild\TrustedAimDigests`: 64-bit registry trust store recording canonical SHA-256 digests of installed AIM Toolkit executables, DLLs, and `phdskmnt.sys` separately from AIM's own registry key.

---

## Volume Lifecycle & In-Place Operations

```mermaid
stateDiagram-v2
    [*] --> dormant : Initial registration (zero OS changes)

    dormant --> active : adopt (0 UAC, 0 wipe)
    dormant --> provisioning : install (withPendingJob)

    provisioning --> active : High-IL mount OK
    provisioning --> reboot_required : STATUS=REBOOT_REQUIRED
    provisioning --> dormant : Lock conflict / UAC denied (1223) / error rollback

    active --> unmounted : Drive disappears (reboot / external dismount)
    unmounted --> active : mount (UAC) or external remount detected

    active --> rebuilding : Tier 2 MoveDriveLetter / Active UpdateAim / Tier 3 Rebuild
    rebuilding --> active : Rebuild / Move / UpdateAim OK (+ relink-all)
    rebuilding --> reboot_required : STATUS=REBOOT_REQUIRED (persists pendingPostRebootMount)
    rebuilding --> unmounted : Old drive dismounted, new mount failed
    rebuilding --> active : Pre-dismount lock conflict / UAC denied (1223)

    reboot_required --> active : finish-post-reboot-mount / mount / remount detected
    reboot_required --> dormant : return-to-dormant / disconnect

    active --> dormant : uninstall / disconnect / return-to-dormant
    unmounted --> dormant : uninstall / disconnect / return-to-dormant
```

- **Tier 1 & Tier 2a ApplyInPlaceSettings**: Combines label edits, atomic 5-directory root subfolder relocation (`Invoke-CrbRelocateSubfolder`), steady-state ACL hardening, boot-hook refresh, and Defender exclusion toggles into one High-IL UAC prompt (replacing retired `SetVolumeLabel` and `SetDefenderExclusion`), then relinks junctions.
- **Tier 2b Unlocked Drive Move**: Mounts the new drive, mirrors non-temp/non-test data while admin-only, relocates subfolders (`-NewTempRelPath`), applies steady-state ACLs and the new boot hook before dismounting the old drive, and preserves `previousDriveLetter` and `previousRootSubfolder` when reboot is required.
- **Tier 3 Data-Preserving Rebuild & Active AIM Update**: `probe-migration.ps1` checks `fitsInNewSize` (against `build.lowSpaceWarnPct` headroom) and prefers zero-disk-wear TempRamDisk staging before ProgramData OnDisk staging. Driver-binary upgrades skip OnDisk staging (with upfront modal warnings) because `REBOOT_REQUIRED` is expected.
- **Post-Reboot Boot Auto-Initialization & Repair**: Non-AdminOnly managed actions register `C:\ProgramData\CachedRamBuild\boot\boot-<Drive>.cmd` in AIM `RunObject` / `<Drive>_RunObject` (cleaned up on dismount/uninstall; `BOOT_HOOK_SKIPPED=CIM_ONLY` flags missing registry keys). At boot, `AIMtkRD` launches `InitVolumeAcl` with `-TempRelPathB64`, waiting on the provisioner mutex and NTFS readiness (`Elevated-AimProvisioner.ps1` / `AimVolume.ps1`) before applying steady-state ACLs and logging errors to the `Application` Event Log (`CachedRamBuild`); see [Security Model](SECURITY.md) for the 4-role / 3-boundary ACL and boot-hook guards. During startup scans, `scanner.mjs` defers via `probe-provisioner-mutex.ps1` when `InitVolumeAcl` holds the mutex, then auto-recreates missing layout directories for Managed and Adopted drives. Drift lights `#settings-drift-dot` and reveals `#acl-drift-warn` + **Repair Permissions** (`repair-volume-acl`) inside Settings.

---

## Project Keying, Concurrency & Cache Pooling

1. **Uniform Depth-2 Project Keys**: Linked Git worktrees map to `<safeRepo>\<safeWtId>` (`-hash8` on collisions); clones and plain folders map to `_projects\<name>-<hash8>`.
2. **Win32 Process Locks, Pin Locks & Expiry Sweep**: Process lock files record PID and Win32 `GetProcessTimes` timestamps, failing closed on access denied. Failed test runs retain their directory for 10 minutes with `.crb-retained.json` (`Invoke-AgyTestOrphanGc` is retired) and can be protected across restarts via PID-free `kind=pin` locks (`tests\.locks\pin-<userKey>-<hash8>.json`). Active sidecars reap unpinned expired runs using a single clamped timer with a 15s–60s backoff floor, while volume-destructive actions fail closed on live test/pin locks and `hasUnresolvedTestLocks` across primary and secondary roots. Centralized mutexes serialize config writes, builds, libdeps pools, VM warm-up, and provisioner operations.
3. **Versioned PlatformIO Libdeps Pool**: Generates immutable dependency trees marked `.ready` plus atomic `.active.json` generation pointers so `--RefreshDeps` never breaks concurrent worktree builds; lazy GC prunes unreferenced generations.
4. **Loopback IPC, Startup Orchestration, PS 5.1 Worker & UI**:
   - **Fail-Closed Concurrent Bootstrap & HTTP-First Startup**: main.mjs runs loadSidecarSdk and hardenDataDirAcls concurrently, opening ipc.listen() strictly after both succeed. After pending-job reconciliation, initialScanPromise launches in the background so app.run() binds HTTP immediately without blocking panel render. Cold clients receive `#view-loading` (positioned after `#view-settings` to preserve DOM indices) with a single unattended boot auto-retry, a single-attempt manual Retry bound to shared `retryInitialScan()`, `/api/stream` non-spinning `buildStreamResponse`, and client `ui.seq` advancement across `state: null` responses. Server-side `scheduleBackgroundRefresh` applies a freshness cooldown on non-forced refreshes, preserves forced follow-up flags for `onBootMutexSettled`, and Branch A crash-recovery invokes `onPendingJobReconciled` to rescan post-reconcile state without re-probing.
   - **Persistent PS 5.1 Worker & Lazy `Add-Type`**: sidecar-worker.ps1 hosts `detect-env` alongside RMW, lock, and mutex operations, keeping `_ps-common.ps1` and `CrbCore.ps1` `Add-Type`-free on load (relying on lazy `Initialize-*` helpers in PluginCommon) and dot-sourcing modules lazily at script scope (`$null = .`) with `(path, mtime, length)` invalidation over read-only AimReadOnlyCommon, AimDiscovery, and AimTrust libraries. `Invoke-WorkerDetectEnv` restores `$ErrorActionPreference` in `try/finally`, while `elevatedClient.mjs` triggers `queueTail`-serialized `psWorker.recycle()` after `STATUS=SYNC_OK` or `STATUS=INSTALL_SELF_OK` so updated provisioner files reload in a fresh process.
   - **End-to-End Shutdown Cancellation & IPC**: A unified `AbortController` in main.mjs cancels in-flight spawns, `fetch` requests, sweeps, and worker operations during `closeResources()`, while `psWorker.stop()` immediately terminates idle or read-only operations (`detect-env`, `query-locks`, `probe-provisioner-mutex`) with a bounded exit wait to release directory handles cleanly. Authenticated `/ipc/notify` debounces rescans (using `allowNetwork: false`, coalescing onto active cold scans) and wakes `/api/stream` waiters. Tunable intervals live in `ipc.mjs`, `uiApi.mjs`, `main.mjs`, and `shared/ui/twoClickArm.js`.
