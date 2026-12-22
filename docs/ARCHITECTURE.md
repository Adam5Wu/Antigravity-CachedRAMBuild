# Architecture (`cached-ram-build` v2.0.0)

`cached-ram-build` pairs a **Medium-IL Antigravity Sidecar Manager** (`sidecars/manager/`), **policy-agnostic PowerShell 5.1 CLI wrappers** (`tools/`), and a **self-contained High-IL AIM Toolkit provisioner** (`tools/Elevated-AimProvisioner.ps1`, invoked via `elevated-exec`) to manage a dynamic NTFS RAMDisk and redirect project build directories onto volatile RAM without disturbing source files on SSD.

---

## 1. Component & Module Layout

### PowerShell Libraries & CLI Entrypoints (`tools/`)

To preserve 100% backward compatibility for external consumers (such as `AgentTooling`) while avoiding monolithic script coupling, `_RamBuildCommon.ps1` and `_BuildEnvCommon.ps1` act as deterministic facades over focused modules in `tools/lib/`:

| File | Responsibility |
| :--- | :--- |
| `_RamBuildCommon.ps1` | Backward-compatible facade loading `CrbCore` -> `CrbConfig` -> `CrbProjectKey` -> `CrbJunctions` -> `CrbLocks` -> `CrbCcache` -> `CrbBuildEnv`. |
| `_BuildEnvCommon.ps1` | Backward-compatible facade ensuring `_RamBuildCommon` is loaded and adding `CrbPioDeps` and `CrbVmWarmup` for build/shell entrypoints. |
| `lib/CrbCore.ps1` | Path normalization, atomic UTF-8 no-BOM writes (`Write-TextFileAtomicUtf8NoBom`), `Invoke-WithCrbMutex`, `Invoke-CrbProcess` + MSVCRT argument quoting (`Format-CrbNativeArguments`), and `Invoke-CrbGit`. |
| `lib/CrbConfig.ps1` | `config.json` / `projects.json` defaults, normalization (including `pendingPostRebootMount.previousDriveLetter`), mutex-serialized RMW (`Upsert-CrbProjectEntry`, `Remove-CrbProjectEntry`), `Resolve-ActiveRamConfig`, and `Resolve-SafeRootSubfolder`. |
| `lib/CrbProjectKey.ps1` | Unified stack-marker table (`PlatformIO`, `Cargo`, `Meson`, `CMake`, `PythonUv`, `Generic`), per-invocation Git discovery caching (`GitConfigBuildDirs`, `CachedBuildDirsMap`), depth-2 `ProjectKey` calculation, and worktree collision disambiguation (`-hash8`). |
| `lib/CrbJunctions.ps1` | Reparse-safe deletion/copy (`Remove-DirectoryTreeSafe`), junction CRUD, dangling-junction healing (`Heal-ProjectDanglingJunctions`), and relinking. |
| `lib/CrbLocks.ps1` | Win32 `GetProcessTimes` (`CrbNativeProc`), `.build-locks\` CRUD (`Acquire-RamBuildLock` with check-after-publish), per-project build mutex (`Invoke-WithProjectBuildMutex`), and loopback `/ipc/notify` client. |
| `lib/CrbCcache.ps1` | `ccache` resolution (`config` -> `scoop` -> `portable` -> `PATH`), atomic `ccache.conf` sync, and `--print-stats` parser. |
| `lib/CrbPioDeps.ps1` | Separate stdout/stderr `pio project config --json-output` fingerprinting, atomic versioned `pio-libdeps` pooling (`Sync-PioLibDepsPool`), and lazy GC (`Invoke-PioLibDepsPoolGc`). |
| `lib/CrbVmWarmup.ps1` | Hyper-V Dynamic Memory balloon warm-up (`Invoke-VmMemoryWarmup` via `Local\Crb-VmWarmup`) and lightweight/upload command classifier (`Test-LightweightBuildCommand`). |
| `lib/CrbBuildEnv.ps1` | `Prepare-ProjectBuildEnv`, shared `Save`/`Apply`/`Restore-CrbEnvOverrides`, `.git/info/exclude` management, and `!! Manual Build Readme !!.md` generation. |
| `Invoke-CachedBuild.ps1` | Subprocess-scoped build runner; enforces per-project build mutex in active mode, applies `EnvOverrides` across active/dormant/SSD-fallback modes, and forwards embedded quotes safely. |
| `Enter-BuildEnv.ps1` | Interactive dot-sourced shell wrapper (`New-Module -AsCustomObject` closure preventing global `StrictMode`/`$ErrorActionPreference`/helper leakage); exports `Exit-BuildEnv`, `Invoke-VmMemoryWarmup`, `prompt`, and `$__CrbBuildEnvSnapshot`. |
| `Manage-BuildRamDisk.ps1` | Maintenance CLI (default read-only status, `-Attach` / `-Migrate`, `-Prune`, `-Detach`, `-PassThru`). |
| `Elevated-AimProvisioner.ps1` | Self-contained High-IL single-file script (zero relative dot-sourcing, zero `[bool]` CLI parameters) run via `elevated-exec`. |

### Sidecar Manager ESM Backend & Frontend (`sidecars/manager/`)

| Module | Responsibility |
| :--- | :--- |
| `main.mjs` | Entrypoint wiring stores, scanner, installer, elevated client, loopback IPC, `SidecarApp` routes, `probeMigration`, and action dispatcher; exports `startManager(options)`. |
| `config.mjs` | Defaults, `normalizeConfig`, field-by-field allowlists (`validateApplySettings`, `validateAimSource`, `validateMigrationMode`, `validateTrustRefreshParams`, `validateTrustResolutionParams`), `syncCcacheConf`, `updateConfigAtomic` / `updateProjectsAtomic` / `removeProjectsKeysSafe`. |
| `fsSafe.mjs` | Reparse-safe `deleteDirectorySafe`, `writeAtomicUtf8` / `writeAtomicUtf8Async`, `moveDirSameVolume`, `getDirBytesNoFollow` (`lstat` walk), shared `queryCurrentUserSid`, and `runPowerShellJson` (`CRB_PS_ARGS_B64`). |
| `locks.mjs` | Lock file parser (`<pid>-<startFt>-<kind>-<nonce8>.json` + legacy `<pid>-<startFt>.json` + `plugins\*\.locks\`), `scanLocks`, and `pruneDeadLocks`. |
| `scanner.mjs` | `detectSystemEnvironment` (forwards `PINNED_AIM_RELEASE.version` + `PINNED_AIM_INSTALLED_FILES` to `ps/detect-env.ps1`), `detectCcacheInfo`, `getCcacheStats`, `discoverAndScanRamDisk`, and `runAdoptionDiscovery`. |
| `installer.mjs` | Pinned `20260420` release (`PINNED_AIM_RELEASE` + `PINNED_AIM_INSTALLED_FILES`), 3-way acquisition (`'pinned' | 'latest' | 'local'`), upstream spot-fetch (`verifyInstalledAgainstUpstream`), background `best_release.json` check, ZipSlip-checked ZIP parser, dynamic `User-Agent`, and `ccache` installer. |
| `elevatedClient.mjs` | Broker discovery vs `toPublicElevatedExecPrereq()`, `assertElevatedOk`, `buildElevatedReason` warning banners, SSE client, Explorer refresh (`ps/refresh-explorer.ps1`), and `reconcilePendingJobOnStartup()`. |
| `ipc.mjs` | Loopback `127.0.0.1:0` `/ipc/notify` HTTP server (`timingSafeEqual` bearer auth, `256 KiB` body cap, `150 ms` trailing debounce). |
| `uiApi.mjs` | Exports `UI_SCRIPTS` and `MAX_STREAM_WAIT_MS`; serves `GET /` (`#crb-initial-state` hydration), `GET /ui/*.js`, `POST /api/state`, `POST /api/stream`, `POST /api/migration-plan`, `POST /api/browse-aim-installer`, and `POST /api/action`. |
| `actions/*.mjs` | `index.mjs` (`withPendingJob` + `actionInFlight`), `helpers.mjs` (shared installer, SID, rollback, VM warmup, and volume finalization helpers), `trustPreflight.mjs`, `adopt.mjs`, `install.mjs`, `settings.mjs`, `cleanup.mjs`, `uninstall.mjs`. |
| `ui/*.js` | Six zero-bundler strict-mode IIFE classic scripts (`state.js`, `dock.js`, `modals.js`, `settings.js`, `render.js`, `events.js`) sharing `globalThis.__crbUi`, loaded in `UI_SCRIPTS` order. |
| `ps/*.ps1` | `_ps-common.ps1` shared arg/mutex/atomic-write/Authenticode/SHA-256 helpers plus `detect-env.ps1`, `inspect-aim-cab.ps1`, `query-locks.ps1`, `relink-junctions.ps1`, `detach-project.ps1`, `clean-libdeps.ps1`, `config-rmw.ps1`, `projects-rmw.ps1`, `probe-migration.ps1`, `warmup-vm-memory.ps1`, `browse-file.ps1`, `refresh-explorer.ps1`, and standalone `probe-provisioner-mutex.ps1`. |

---

## 2. Persistent Schemas (`DATA_DIR` & `.rambuild-meta.json`)

Default `DATA_DIR`: `%ANTIGRAVITY_APP_DATA_DIR%\sidecar_data\cached-ram-build\manager\data` (fallback `$HOME\.gemini\antigravity\sidecar_data\cached-ram-build\manager\data`).

### `config.json` (`schemaVersion: 1`)

```json
{
  "schemaVersion": 1,
  "state": "active",
  "ownershipMode": "managed",
  "pendingJob": null,
  "pendingPostRebootMount": null,
  "volume": {
    "driveLetter": "R",
    "sizeGB": 4,
    "dynamic": true,
    "blockSizeExp": 17,
    "fileSystem": "NTFS",
    "label": "RAMBUILD",
    "defenderExclusion": true,
    "aimVersion": "20260420"
  },
  "build": {
    "rootSubfolder": "",
    "ccacheEnabled": true,
    "ccacheMaxSizeMB": 2048,
    "ccachePath": "",
    "vmWarmupEnabled": true,
    "vmWarmupTriggerMB": 1024,
    "vmWarmupTargetMB": 2048,
    "lowSpaceWarnMB": 1024,
    "generateManualReadme": true,
    "extraDefaultBuildDirs": []
  }
}
```

- **`state`**: `"dormant" | "provisioning" | "active" | "unmounted" | "rebuilding" | "reboot_required"`.
- **`ownershipMode`**: `"managed"` (provisioned or taken over) or `"adopted"` (existing external AIM disk; geometry locked until **Take Over / Manage Volume**).
- **`pendingJob`**: `null`, or `{ requestId, action, startedAt, targetDriveLetter, scope?, targetKey? }` where `scope` is `"volume" | "builds" | "orphans" | "project" | "plugin"`.
- **`pendingPostRebootMount`**: `null`, or `{ driveLetter, previousDriveLetter, sizeGB, dynamic, blockSizeExp, label, defenderExclusion, createdAt }`. Persisted when **Rebuild**, **MoveDriveLetter**, or **UpdateAim** hits `STATUS=REBOOT_REQUIRED`; `previousDriveLetter` enables **Finish Mount After Reboot** to relink tracked project junctions from the old drive root. Cleared on mount completion, `return-to-dormant`, `uninstall`, or external remount detection.

### `HKLM:\SOFTWARE\CachedRamBuild\TrustedAimDigests` (64-Bit Registry Trust Store)

Managed exclusively at High IL by `Elevated-AimProvisioner.ps1` and read read-only by `ps/detect-env.ps1` via `[Microsoft.Win32.RegistryView]::Registry64`, kept separate from `HKLM:\SOFTWARE\AIM-tk` so `config.exe` installs/upgrades cannot overwrite CRB trust state (removed on `UninstallAll -UninstallDriver:$true`):

- **Root values**: `SchemaVersion` (`1`), `DisplayVersion`, `RecordedAtUtc`, `TrustSource` (`'pinned-install' | 'unpinned-install' | 'refreshed'`), `InstallerSha256`, and `ManifestSha256` (SHA-256 of UTF-8 no-BOM `\n`-joined `Ordinal`-sorted `<key>=<UPPERCASE_SHA256>` lines).
- **Subkey `Files\`**: `<entryKey> = <UPPERCASE_64HEX_SHA256>` for every `*.exe` and `*.dll` directly under `C:\Program Files\AIM Toolkit\` (lowercased filename) plus `driver:phdskmnt.sys` (`%SystemRoot%\System32\drivers\phdskmnt.sys`).

### State Snapshot (`prerequisites.aimToolkit` & `migrationPlan`)

`main.mjs` (`assembleStateSnapshot`) exposes AIM Toolkit version, update targeting, upstream mismatch status, and Model 5B trust status under `prerequisites.aimToolkit`:

```json
{
  "installed": true,
  "installedVersion": "20260420",
  "pinnedVersion": "20260420",
  "latestVersion": "20260420",
  "pinnedUpstreamMismatch": false,
  "updateTargetVersion": null,
  "updateTargetPinned": false,
  "updateAvailable": false,
  "phdskmntStatus": "Running",
  "rebootPending": false,
  "trust": {
    "status": "verified",
    "installedVersion": "20260420",
    "recordedVersion": "20260420",
    "recordedAtUtc": "2026-12-20T06:00:00Z",
    "trustSource": "pinned-install",
    "manifestSha256": "<UPPERCASE_64HEX>",
    "recordedManifestSha256": "<UPPERCASE_64HEX>",
    "signatureErrors": [],
    "changedFiles": [],
    "installedFiles": {},
    "pinnedMatch": true,
    "pinnedVersionMismatch": false,
    "needsHklmSeed": false
  }
}
```

- **`pinnedUpstreamMismatch`**: `true` when `aimLatest.version === pinnedVersion` but SourceForge's file size or SHA-256 differs from `PINNED_AIM_RELEASE`.
- **`updateTargetVersion` / `updateTargetPinned`**: targets `20260420` (`updateTargetPinned: true`) when `installedVersion < 20260420`, or `latestVersion` (`updateTargetPinned: false`) when `latestVersion > installedVersion >= 20260420`.
- **`trust.status`**: `'not_installed' | 'verified' | 'unrecorded' | 'drifted' | 'signature_invalid'`.
- **`trust.changedFiles`**: array of `{ name, kind: 'added' | 'removed' | 'modified', recordedSha256, actualSha256 }`.
- **4 `detect-env.ps1` trust fields**: `installedFiles` (live ordered SHA-256 map), `pinnedMatch` (exact 10-file `20260420` match), `pinnedVersionMismatch` (version matches `20260420` but file hashes differ), and `needsHklmSeed` (`true` when `verified` via exact pinned match before HKLM seeding).
- **`migrationPlan` (`POST /api/migration-plan` / `409` `MIGRATION_CONFIRM_REQUIRED`)**: `{ userDataBytes, hasUserData, neededMB, directMoveNeededMB, estimatedWriteMB, freeCommitMB, totalPhysMB, vmDynamicMemoryEnabled, maxMemoryMB, potentialHeadroomMB, tempRamDriveLetter, fitsInNewSize, inRamEligible, inRamReason, needsVmWarmup, directMoveEligible, onDisk: { eligible, stagingBase, stagingDrive, freeBytes, estimatedWriteMB, reason } }`.

### `projects.json` & `.rambuild-meta.json`

`projects.json` (`schemaVersion: 1`) maps `projectKey` -> `{ projectKey, kind, name, worktreeId, sourcePath, gitCommonDir, ramRoot, historicalRamRoots, junctionedDirs, stack, lastSeenAt }`. Each RAMDisk build directory also stores `<RamRoot>\builds\<projectKey>\.rambuild-meta.json` (`{ projectKey, kind, name, worktreeId, sourcePath, gitCommonDir, stack, lastBuildAt }`) atomically so adoption discovery and collision detection work even with an empty `projects.json`.

---

## 3. Volume Lifecycle State Machine & R1–R6 Operations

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

### In-Place Volume Edits, Migration & UX Enhancements (R1–R6)

- **Tier 1 `MoveRootSubfolder` (0 UAC)**: When `build.rootSubfolder` changes on an active disk, `actions/settings.mjs` validates non-overlapping paths, renames managed subdirectories (`builds`, `cache`, `temp`, `plugins`) on the same NTFS volume with reverse rollback on error, relinks all junctions (`ps/relink-junctions.ps1`), and updates `config.json`.
- **R1 — Tier 2 `SetVolumeLabel` & `MoveDriveLetter`**:
  - Label-only edits run `SetVolumeLabel` (signed-only `aim_ll.exe` check + `Set-Volume` + registry label sync) without dismounting or wiping data.
  - Unlocked drive-letter-only edits run `MoveDriveLetter`: mounts the new drive (using internal `-SkipPreMountChecks` and `-SuppressStatusLine` after pre-flight checks), mirrors user data (excluding `<TempRelPath>`), dismounts the old drive, refreshes Explorer, and relinks junctions. On `REBOOT_REQUIRED` during new-drive mount, the old drive stays mounted untouched and `pendingPostRebootMount.previousDriveLetter` is persisted; on mirror or dismount failure, the new drive is rolled back.
- **R2 / R3 — Data-Preserving `Rebuild` (`TempRamDisk` / Smart `OnDisk`) & Lock Fallback**:
  - `ps/probe-migration.ps1` inspects volume user data (excluding `<TempRelPath>`), virtual commit headroom, Hyper-V Dynamic Memory (`maxMemoryMB`), spare drive letters, and persistent local disk staging eligibility.
  - `TempRamDisk` mounts a temporary dynamic RAMDisk (`CRB_STAGE`), warms Hyper-V memory via `ps/warmup-vm-memory.ps1` if needed, mirrors data in RAM (zero SSD wear), rebuilds the target volume, restores data, and dismounts `CRB_STAGE`. Smart `OnDisk` stages into an `icacls`-hardened run directory when in-RAM staging is ineligible (e.g., driver upgrade or insufficient commit). `<RamRoot>\temp\` is always excluded and wiped.
  - When a drive-letter move has active locks, the UI routes it through the lock-aware Rebuild confirmation modal (`#rebuild-modal`).
- **R4 — Single-Click Orphan Delete**: Active builds and plugin consumers require 2-click `1.5 s` confirmation to delete; unlocked `Orphan` builds delete in a single click alongside bulk **Prune Orphans**.
- **R5 — Zero-Reboot Active `Update AIM`**: Active managed **Update AIM** routes through `#rebuild-modal` with Smart `OnDisk` staging and an optional **Dismount other AIM virtual disks** toggle (`dismountOtherAimDisks`). When `Test-AimDriverBinaryChanged` is false and zero other AIM units/`RamDyn.exe` remain, upgrade completes without reboot; if other AIM disks stay mounted, upgrade runs in-place and transitions to `reboot_required`.
- **R6 — Local Picker, Conditional `Latest` & 2-Click Trust Confirm**: `POST /api/browse-aim-installer` opens a native STA file picker (`ps/browse-file.ps1`) with UNC rejection; the source dropdown shows `Latest` only when `latestVersion !== pinnedVersion` or `pinnedUpstreamMismatch` is true; trust confirmation uses a 2-click receding confirm button (`#btn-confirm-aim-trust`).

---

## 4. Project Keying & Worktree Collision Disambiguation

1. **Uniform Depth-2 Keys**: Linked Git worktree -> `<safeRepo>\<safeWtId>` (`git-worktree`); standard Git clone -> `_projects\<safeRepo>-<sha256_8(projectRoot)>` (`git-repo`); non-Git folder -> `_projects\<safeFolder>-<sha256_8(projectRoot)>` (`folder`).
2. **Collision Detection (`Resolve-WorktreeProjectKey`)**: Checks `projects.json` first for a sticky disambiguated entry `<safeRepo>\<safeWtId>-*` matching `sourcePath` and `gitCommonDir`. Otherwise checks `projects.json` and `.rambuild-meta.json` for conflicting `sourcePath`/`gitCommonDir`, keying collisions deterministically as `<safeRepo>\<safeWtId>-<sha256_8(gitCommonDir + '|' + projectRoot)>`.
3. **Per-Invocation Git Cache**: `Get-ProjectGitConfigBuildDirs` and `Get-ProjectBuildDirs` cache discovered directory lists on `$ProjectContext` to avoid redundant `git` spawns.

---

## 5. Concurrency, Locking & Startup Reconciliation

### Nested Build/Shell & Plugin Locks

- **Lock Files**: `Acquire-RamBuildLock` writes `<RamRoot>\builds\<projectKey>\.build-locks\<pid>-<startFileTimeUtc>-<kind>-<nonce8>.json` (`kind`: `"build"` or `"shell"`), isolating `Invoke-CachedBuild.ps1` inside an `Enter-BuildEnv.ps1` shell (same `$PID`). Both `Get-RamBuildLocks` and `locks.mjs` also read legacy `<pid>-<startFt>.json` and `<RamRoot>\plugins\<pluginName>\.locks\<pid>-<startFt>.json`.
- **Win32 `GetProcessTimes` & Fail-Closed Liveness**: `CrbNativeProc` (`CrbLocks.ps1`) and `ps/query-locks.ps1` query `OpenProcess(0x1000)` + `GetExitCodeProcess` + `GetProcessTimes` for exact 64-bit UTC `FILETIME` identity. On `ERROR_ACCESS_DENIED` (e.g., elevated lock holders), liveness fails closed (`Alive = true, Unverified = true`) and never prunes. Read-only scans (`scanLocks`, `Get-RamBuildLocks` without `-PruneDead`) never mutate files.

### Named Mutexes

| Mutex Name | Scope & Purpose |
| :--- | :--- |
| `Local\Crb-ConfigJson` | Cross-process RMW serialization for `config.json` (`ps/config-rmw.ps1`). |
| `Local\Crb-ProjectsJson` | Cross-process RMW serialization for `projects.json` (`CrbConfig.ps1` / `ps/projects-rmw.ps1`). |
| `Local\Antigravity-CRB-Build-<sha256_16(key)>` | Per-project build serialization (`Invoke-CachedBuild.ps1` full build; `Enter-BuildEnv.ps1` setup only; default `600 s`). |
| `Local\Crb-PioDeps-<safeSeg>-<depsHash>` | Serializes versioned `pio-libdeps` generation population (`300 s` timeout). |
| `Local\Crb-VmWarmup` | Serializes Hyper-V Dynamic Memory balloon allocations. |
| `Global\Antigravity-CRB-Provisioner-Active` | Held by High-IL `Elevated-AimProvisioner.ps1` (grants `SYNCHRONIZE` to `-UserSid`; falls back to `Local\` in non-Session-0 tests) so `ps/probe-provisioner-mutex.ps1` detects active elevated jobs across sidecar restarts. |

### Store Queues, `withPendingJob()` & Startup Reconciliation

- **Serialized Queues (`config.mjs`)**: `updateConfigAtomic` and `updateProjectsAtomic` serialize writes in-process and re-read fresh disk state via cross-process mutex.
- **Unified `withPendingJob()`**: (1) Atomically publishes `pendingJob` to `config.json` first; (2) prunes dead locks and checks live locks for `scope` (`volume`, `builds`, `orphans`, `project`, `plugin`); (3) rolls back cleanly on conflict or error (HTTP `409`).
- **Startup Reconciliation (`reconcilePendingJobOnStartup`)**: Probes `Global\Antigravity-CRB-Provisioner-Active` (treating `AbandonedMutexException` as exited). While held, `pendingJob` stays active and a `400 ms` poll surfaces `"Resuming monitoring of active elevated operation…"` until completion.

---

## 6. Atomic Versioned `pio-libdeps` Pool & Lazy GC

- **Layout (`<RamRoot>\cache\deps\pio-libdeps\<safePoolProject>\`)**: Immutable `<depsHash>-g<yyyyMMddHHmmss>-<rand4>\` generations (marked `.ready` after `pio pkg install` exits `0`) plus atomic `<depsHash>.active.json` pointer (`{ generationDir, depsHash, updatedAt }`). Legacy `<depsHash>\.ready` remains supported.
- **Fingerprinting (`Get-PioDepsFingerprint`)**: Runs `pio project config --json-output` with `-SeparateStreams` so stderr never corrupts JSON, and hashes `env:*` dependencies, `lib/*/library.{json,properties}`, and `extra_configs` using `.depshash-cache.json`.
- **Safe `-RefreshDeps` & Lazy GC**: `-RefreshDeps` populates a new generation and flips `<depsHash>.active.json` for the calling project without breaking sibling worktrees. `Invoke-PioLibDepsPoolGc` deletes unreferenced generations after checking active pointers, `projects.json`, live `.pio\libdeps` junctions, and `.build-locks\`. `-IsolatedDeps` unlinks pooled junctions.

---

## 7. Loopback IPC, Long-Polling & Modular Side Pane UI

- **Loopback `/ipc/notify` (`ipc.mjs`)**: Binds `127.0.0.1:0` with a 256-bit bearer token in `DATA_DIR\runtime.json`, checks auth via `timingSafeEqual`, caps bodies at `256 KiB`, accepts `build-start`, `build-end`, `shell-start`, `shell-end`, `plugin-lock-change`, and `projects-change`, bumps `stateSeq`, and coalesces scans (`150 ms` debounce).
- **Cursor Long-Polling & Hydration (`uiApi.mjs`, `ui/*.js`)**:
  - `GET /` injects `#crb-initial-state` JSON before the 6 `UI_SCRIPTS` tags (`?v=<mtime>` cache-busted; `GET /app.js` retired).
  - `POST /api/stream` waits up to `15000 ms` (`MAX_STREAM_WAIT_MS`) on `sinceSeq` and wakes on `bumpSeq()`.
  - `ui/render.js` drops out-of-order snapshots (`snap.seq < ui.seq`); `ui/settings.js` preserves `ui.dirtyFields` / `ui.draftValues` across stream refreshes; `ui/dock.js` routes all floating feedback and action locking through `#floating-dock`.
- **Floating Dock Stacking & `#dock-job-popover` State Machine (`index.html`, `ui/dock.js`)**:
  - `#floating-dock` stacks `#rebuild-modal` -> `#aim-trust-modal` -> `#dock-job-popover` -> `#settings-sticky-footer` (scrollable modals above the dock footer; legacy `#dock-error-popover` and `#toast-banner` retired).
  - `#dock-job-popover` supports 5 modes: **Running** (`role="status"`, 5-line `.job-log`), **Awaiting Confirmation** (`status: 'awaiting'`, `Action Required` badge — preserved across `syncJobProgressView` while `#aim-trust-modal` **or** `#rebuild-modal` is open on `409` `AIM_TRUST_CONFIRM_REQUIRED`, `AIM_PINNED_UNAVAILABLE`, `MIGRATION_CONFIRM_REQUIRED`, or `VM_WARMUP_STALLED`, with `setRebuildConfirmOpen(open, { cancelAwaiting, sync })` guarding handoffs), **Completed** (`5000 ms` hover/focus-paused auto-close bar), **Failed with Log** (`role="alert"`, persistent on Settings apply errors), and **Compact Notice / Standalone Error** (`3600 ms` success / `5000 ms` error).
- **Dashboard & Confirmations (`ui/render.js`, `ui/events.js`)**:
  - Usage bar segments use `lstat` (`getDirBytesNoFollow`) without double-counting junctions.
  - Unlocked `Orphan` builds delete on single click; active builds, plugin consumers, **Clear Caches**, **Clear Deps**, **Remove**, and `#btn-confirm-aim-trust` use a zero-shift 2-click `1.5 s` receding confirm button (`250 ms` anti-double-click guard).
- **AIM Toolkit Source & Trust UI (`ui/modals.js`, `ui/render.js`, `actions/trustPreflight.mjs`)**:
  - Dormant Advanced `<select id="inst-aim-source">` exposes 2 static options (`pinned` `v20260420` and `local` `.zip`/`.cab` with native `Browse…` button) plus a conditional `latest` option shown only when `latestVersion !== pinnedVersion` or `pinnedUpstreamMismatch` is true.
  - Settings **Update AIM** offers 1-click updates when `updateTargetPinned === true` and requires `#set-update-confirm-unpinned` when updating past `20260420`; on active managed volumes, it opens `#rebuild-modal` (`update-aim` mode) with `OnDisk` staging and `dismountOtherAimDisks`.
  - Unrecorded exact-match `20260420` installs auto-seed silently; mismatches run an on-demand SourceForge spot-fetch (`ps/inspect-aim-cab.ps1`) and open `#aim-trust-modal` with radio resolution cards (`#aim-trust-options`), affected-disk warnings (`#aim-trust-disks-warning`), conditional Force Dismount, and 2-click confirm (`#btn-confirm-aim-trust`). `signature_invalid` never offers a trust override.
