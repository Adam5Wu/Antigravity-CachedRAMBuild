# Architecture (`cached-ram-build` v1.3.0)

`cached-ram-build` pairs a **Medium-IL Antigravity Sidecar Manager** (`sidecars/manager/`), **policy-agnostic PowerShell 5.1 CLI wrappers** (`tools/`), and a **self-contained High-IL AIM Toolkit provisioner** (`tools/Elevated-AimProvisioner.ps1`, invoked via `elevated-exec`) to manage a dynamic NTFS RAMDisk and redirect project build directories onto volatile RAM without disturbing source files on SSD.

---

## 1. Component & Module Layout

### PowerShell Libraries & CLI Entrypoints (`tools/`)

To preserve 100% backward compatibility for external consumers (such as `AgentTooling`) while eliminating monolithic script coupling, `_RamBuildCommon.ps1` and `_BuildEnvCommon.ps1` act as thin deterministic facades over focused modules in `tools/lib/`:

| File | Responsibility |
| :--- | :--- |
| `_RamBuildCommon.ps1` | Backward-compatible facade loading `CrbCore` -> `CrbConfig` -> `CrbProjectKey` -> `CrbJunctions` -> `CrbLocks` -> `CrbCcache` -> `CrbBuildEnv` (so `_RamBuildCommon`-only callers like `_GitWorkflowCommon.ps1` and `Manage-BuildRamDisk.ps1` also receive `Sync-CcacheConfig`, `Ensure-GitExcludePattern`, `Write-ProjectManualBuildReadme`, and `Remove-ProjectManualBuildReadme`). |
| `_BuildEnvCommon.ps1` | Backward-compatible facade loading `_RamBuildCommon` (if not loaded) -> `CrbCcache` -> `CrbPioDeps` -> `CrbVmWarmup` -> `CrbBuildEnv` (adding `CrbPioDeps` and `CrbVmWarmup` for build/shell entrypoints). |
| `lib/CrbCore.ps1` | Path normalization, atomic UTF-8 no-BOM writes (`Write-TextFileAtomicUtf8NoBom`), `Invoke-WithCrbMutex`, unified `Invoke-CrbProcess` + MSVCRT argument quoting (`Format-CrbNativeArguments`), and `Invoke-CrbGit`. |
| `lib/CrbConfig.ps1` | `config.json` / `projects.json` defaults, normalization, mutex-serialized RMW (`Upsert-CrbProjectEntry`, `Remove-CrbProjectEntry`), `Resolve-ActiveRamConfig`, and `Resolve-SafeRootSubfolder`. |
| `lib/CrbProjectKey.ps1` | Unified stack-marker table (`PlatformIO`, `Cargo`, `Meson`, `CMake`, `PythonUv`, `Generic`), per-invocation Git discovery caching (`GitConfigBuildDirs`, `CachedBuildDirsMap`), depth-2 `ProjectKey` calculation, and worktree collision disambiguation (`-hash8`). |
| `lib/CrbJunctions.ps1` | Reparse-safe directory deletion/copy (`Remove-DirectoryTreeSafe`), junction CRUD, dangling-junction healing (`Heal-ProjectDanglingJunctions`), and relinking. |
| `lib/CrbLocks.ps1` | Win32 `GetProcessTimes` (`CrbNativeProc`), `.build-locks\` CRUD (`Acquire-RamBuildLock` with integrated check-after-publish), per-project build mutex (`Enter-ProjectBuildMutex` / `Exit-ProjectBuildMutex` / `Invoke-WithProjectBuildMutex`), and loopback `/ipc/notify` client. |
| `lib/CrbCcache.ps1` | `ccache` binary resolution (`config` -> `scoop` -> `portable` -> `PATH`), atomic `ccache.conf` sync, and `--print-stats` parser. |
| `lib/CrbPioDeps.ps1` | Separate stdout/stderr `pio project config --json-output` fingerprinting, atomic versioned `pio-libdeps` pooling (`Sync-PioLibDepsPool`), and lazy GC (`Invoke-PioLibDepsPoolGc`). |
| `lib/CrbVmWarmup.ps1` | Hyper-V Dynamic Memory balloon warm-up (`Invoke-VmMemoryWarmup` via `Local\Crb-VmWarmup`) and data-driven lightweight/upload command classifier (`Test-LightweightBuildCommand`). |
| `lib/CrbBuildEnv.ps1` | `Prepare-ProjectBuildEnv`, shared `Save`/`Apply`/`Restore-CrbEnvOverrides`, `.git/info/exclude` management, and `!! Manual Build Readme !!.md` generation. |
| `Invoke-CachedBuild.ps1` | Subprocess-scoped build runner; enforces per-project build mutex in active mode, applies `EnvOverrides` consistently across active/dormant/SSD-fallback modes, and bypasses PowerShell 5.1 native-quote mangling when args contain `"` or `""`. |
| `Enter-BuildEnv.ps1` | Interactive dot-sourced shell wrapper (`New-Module -AsCustomObject` closure preventing global `StrictMode`/`$ErrorActionPreference`/helper leakage); exports `global:Exit-BuildEnv`, `global:Invoke-VmMemoryWarmup`, `global:prompt`, and `$global:__CrbBuildEnvSnapshot`. |
| `Manage-BuildRamDisk.ps1` | Maintenance CLI (default read-only status, `-Attach` / `-Migrate`, `-Prune`, `-Detach`, `-PassThru`). |
| `Elevated-AimProvisioner.ps1` | Self-contained High-IL single-file script (zero relative dot-sourcing, zero `[bool]` parameters) run via `elevated-exec`. |

### Sidecar Manager ESM Backend (`sidecars/manager/`)

| Module | Responsibility |
| :--- | :--- |
| `main.mjs` | Thin entrypoint wiring stores, scanner, installer, elevated client, loopback IPC, `SidecarApp` routes, and action dispatcher; exports `startManager(options)`. |
| `config.mjs` | Defaults, strict `normalizeConfig` / `normalizeProjectsStore`, field-by-field `validateApplySettings` / `validateAimSource` / `validateTrustRefreshParams` allowlists, serialized `createSerialQueue()`, and `updateConfigAtomic` / `updateProjectsAtomic` / `removeProjectsKeysSafe`. |
| `fsSafe.mjs` | Reparse-safe `deleteDirectorySafe`, `writeAtomicUtf8` / `writeAtomicUtf8Async`, `moveDirSameVolume`, `getDirBytesNoFollow` (`lstat` walk), and `runPowerShellJson` (`CRB_PS_ARGS_B64`). |
| `locks.mjs` | Lock file parser (`<pid>-<startFt>-<kind>-<nonce8>.json` + legacy `<pid>-<startFt>.json` + `plugins\*\.locks\`), `resolveProcessStartTimesBatch`, pure read-only `scanLocks`, and explicit `pruneDeadLocks`. |
| `scanner.mjs` | `detectSystemEnvironment` (`ps/detect-env.ps1`, including AIM Authenticode + HKLM canonical manifest trust status), `detectCcacheInfo`, `getCcacheStats`, `discoverAndScanRamDisk` (with atomic state reconciliation), and `runAdoptionDiscovery`. |
| `installer.mjs` | Pinned `20260420` AIM release (`PINNED_AIM_RELEASE` + `PINNED_AIM_INSTALLED_FILES`), 3-way installer acquisition (`'pinned' | 'latest' | 'local'`), on-demand cached SourceForge spot-fetch (`verifyInstalledAgainstUpstream`), background `best_release.json` check, HTML interstitial & byte/SHA-256 verification, ZipSlip-checked ZIP parser, throttled download progress (`150 ms`), and non-elevated `ccache` installation. |
| `elevatedClient.mjs` | Private `elevated-exec` broker discovery vs sanitized `toPublicElevatedExecPrereq()`, `buildElevatedReason` warning banners (`UNPINNED_INSTALLER_WARNING_BANNER`, `TRUST_REFRESH_WARNING_BANNER`, `CLEAN_REINSTALL_WARNING_BANNER`, `CLEAN_UNINSTALL_WARNING_BANNER`), SSE client, Explorer volume cache refresh (`ps/refresh-explorer.ps1`), and `reconcilePendingJobOnStartup()`. |
| `ipc.mjs` | Loopback `127.0.0.1:0` `/ipc/notify` HTTP server (`timingSafeEqual` bearer check, `256 KiB` body cap, `150 ms` trailing debounce coalescing). |
| `uiApi.mjs` | `SidecarApp` HTML/static asset serving (`#crb-initial-state`), `/api/state`, `POST /api/stream` cursor long-polling, and `/api/action` (returning structured `code`, `trust`, and `resolutionPlan` on HTTP `409` trust/availability responses). |
| `actions/*.mjs` | Unified `withPendingJob()` wrapper + `actionInFlight` guard (`index.mjs`), shared `preflightInstalledAimTrust()` / `buildTrustResolutionPlan()` / `buildAffectedDisksSummary()` (`trustPreflight.mjs`), `adopt.mjs`, `install.mjs`, `settings.mjs`, `cleanup.mjs`, `uninstall.mjs`. |
| `ps/*.ps1` | Focused PowerShell helpers (`detect-env.ps1`, `inspect-aim-cab.ps1`, `query-locks.ps1`, `relink-junctions.ps1`, `detach-project.ps1`, `clean-libdeps.ps1`, `config-rmw.ps1`, `projects-rmw.ps1`, `probe-provisioner-mutex.ps1`, `refresh-explorer.ps1`) receiving UTF-8 Base64 JSON via `CRB_PS_ARGS_B64`. |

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
- **`ownershipMode`**: `"managed"` (provisioned or taken over by `cached-ram-build`) or `"adopted"` (existing external AIM disk; volume geometry fields are locked until **Take Over / Manage Volume**).
- **`pendingJob`**: `null`, or `{ requestId, action, startedAt, targetDriveLetter, scope?, targetKey? }` where `scope` is `"volume" | "builds" | "orphans" | "project" | "plugin"`.
- **`pendingPostRebootMount`**: `null`, or `{ driveLetter, sizeGB, dynamic, blockSizeExp, label, defenderExclusion, createdAt }`. Persisted when **Rebuild** dismounts the previous volume and AIM Toolkit returns `STATUS=REBOOT_REQUIRED`, allowing one-click **Finish Mount After Reboot** (`finish-post-reboot-mount` or `mount`) after restart; cleared on mount completion, `return-to-dormant`, `uninstall`, or external remount detection.

### `HKLM:\SOFTWARE\CachedRamBuild\TrustedAimDigests` (64-Bit Registry Trust Store)

Managed exclusively at High IL by `Elevated-AimProvisioner.ps1` and read read-only by `sidecars/manager/ps/detect-env.ps1` via `[Microsoft.Win32.RegistryView]::Registry64`, kept separate from `HKLM:\SOFTWARE\AIM-tk` so `config.exe` installs/upgrades cannot overwrite CRB trust state (removed on `UninstallAll -UninstallDriver:$true`):

- **Root values**:
  - `SchemaVersion` (`REG_DWORD`): `1`
  - `DisplayVersion` (`REG_SZ`): `DisplayVersion` from `HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\AIM-tk` (e.g. `"20260420"`, or `""` if absent on refresh)
  - `RecordedAtUtc` (`REG_SZ`): ISO-8601 UTC timestamp
  - `TrustSource` (`REG_SZ`): authoritative 3-value enum `'pinned-install' | 'unpinned-install' | 'refreshed'` (both unpinned SourceForge `'latest'` and non-pinned `'local'` archives record `'unpinned-install'`)
  - `InstallerSha256` (`REG_SZ`): uppercase 64-hex archive digest on install (`""` on refresh or when empty)
  - `ManifestSha256` (`REG_SZ`): uppercase 64-hex canonical manifest digest (SHA-256 of UTF-8 no-BOM `\n`-joined `Ordinal`-sorted `<key>=<UPPERCASE_SHA256>` lines)
- **Subkey `Files\`**: `<entryKey> = <UPPERCASE_64HEX_SHA256>` for every `*.exe` and `*.dll` directly under `C:\Program Files\AIM Toolkit\` (lowercased filename) plus `driver:phdskmnt.sys` (`%SystemRoot%\System32\drivers\phdskmnt.sys`). Written completely before committing `ManifestSha256` and `SchemaVersion`.

### State Snapshot (`prerequisites.aimToolkit`)

`main.mjs` (`assembleStateSnapshot`) exposes AIM Toolkit version, update targeting, and Model 5B trust status under `prerequisites.aimToolkit`:

```json
{
  "installed": true,
  "installedVersion": "20260420",
  "pinnedVersion": "20260420",
  "latestVersion": "20260420",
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
    "changedFiles": []
  }
}
```

- **`updateTargetVersion` / `updateTargetPinned`**: targets `PINNED_AIM_RELEASE.version` (`20260420`, `updateTargetPinned: true`) when `installedVersion < 20260420`, or `latestVersion` (`updateTargetPinned: false`) when `latestVersion > installedVersion >= 20260420`.
- **`trust.status`**: `'not_installed' | 'verified' | 'unrecorded' | 'drifted' | 'signature_invalid'`.
- **`trust.changedFiles`**: array of `{ name, kind: 'added' | 'removed' | 'modified', recordedSha256, actualSha256 }`.

### `projects.json` (`schemaVersion: 1`)

Map keyed by `projectKey`:

```json
{
  "schemaVersion": 1,
  "projects": {
    "MyRepo\\feat-x": {
      "projectKey": "MyRepo\\feat-x",
      "kind": "git-worktree",
      "name": "MyRepo",
      "worktreeId": "feat-x",
      "sourcePath": "C:\\Users\\adam\\Documents\\Worktrees\\feat-x",
      "gitCommonDir": "C:\\Users\\adam\\Documents\\GitHub\\MyRepo\\.git",
      "ramRoot": "R:\\",
      "historicalRamRoots": [],
      "junctionedDirs": [".pio"],
      "stack": "PlatformIO",
      "lastSeenAt": "2026-12-16T07:00:00.0000000Z"
    }
  }
}
```

### `.rambuild-meta.json` (`<RamRoot>\builds\<projectKey>\.rambuild-meta.json`)

Written atomically on build/shell setup and `-Attach` so adoption discovery and collision detection work even if `projects.json` is empty:

```json
{
  "projectKey": "MyRepo\\feat-x",
  "kind": "git-worktree",
  "name": "MyRepo",
  "worktreeId": "feat-x",
  "sourcePath": "C:\\Users\\adam\\Documents\\Worktrees\\feat-x",
  "gitCommonDir": "C:\\Users\\adam\\Documents\\GitHub\\MyRepo\\.git",
  "stack": "PlatformIO",
  "lastBuildAt": "2026-12-16T07:00:00.0000000Z"
}
```

---

## 3. Volume Lifecycle State Machine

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

    active --> rebuilding : apply-settings Tier 3 Rebuild (withPendingJob)
    rebuilding --> active : Rebuild & mount OK (+ relink-all)
    rebuilding --> reboot_required : STATUS=REBOOT_REQUIRED (persists pendingPostRebootMount)
    rebuilding --> unmounted : Old drive dismounted, new mount failed
    rebuilding --> active : Pre-dismount lock conflict / UAC denied (1223)

    reboot_required --> active : finish-post-reboot-mount / mount / remount detected
    reboot_required --> dormant : return-to-dormant / disconnect

    active --> dormant : uninstall / disconnect / return-to-dormant
    unmounted --> dormant : uninstall / disconnect / return-to-dormant
```

**Transactional `MoveRootSubfolder` (Tier 1 Instant Settings):** When `build.rootSubfolder` changes on an active mounted volume, `actions/settings.mjs` validates non-overlapping paths and non-conflicting destinations, runs `withPendingJob('MoveRootSubfolder', scope: 'volume')`, renames each present managed subdirectory (`builds`, `cache`, `temp`, `plugins`) on the same NTFS volume without copy+delete fallback across open handles, records completed moves in `undoMoves` (rolling back in reverse order on any error), relinks all project junctions (`ps/relink-junctions.ps1`), and commits `config.json`.

---

## 4. Project Keying & Worktree Collision Disambiguation

1. **Uniform Depth-2 Keys**:
   - Linked Git worktree: `<safeRepo>\<safeWtId>` (`kind: "git-worktree"`).
   - Standard Git clone / main worktree: `_projects\<safeRepo>-<sha256_8(projectRoot)>` (`kind: "git-repo"`).
   - Non-Git folder: `_projects\<safeFolder>-<sha256_8(projectRoot)>` (`kind: "folder"`).
2. **Collision Detection & Sticky Disambiguation (`Resolve-WorktreeProjectKey`)**:
   - Checks `projects.json` first for a sticky disambiguated entry `<safeRepo>\<safeWtId>-*` matching the current `sourcePath` and `gitCommonDir` so a worktree keeps its key even if the colliding worktree is later deleted.
   - Otherwise checks `projects.json` and mounted `<RamRoot>\builds\<safeRepo>\<safeWtId>\.rambuild-meta.json` for a canonical entry whose `sourcePath` differs (or whose `gitCommonDir` differs when present; legacy pre-v1.2.0 entries lacking `gitCommonDir` fall back to `sourcePath`-only comparison).
   - On collision (e.g., two unrelated repos sharing the same folder name and worktree leaf, or lossy sanitization folding), deterministically keys the colliding worktree as `<safeRepo>\<safeWtId>-<sha256_8(gitCommonDir + '|' + projectRoot)>` and logs a one-line notice.
3. **Per-Invocation Git Discovery Cache**: `Get-ProjectGitConfigBuildDirs` and `Get-ProjectBuildDirs` cache discovered directory lists on `$ProjectContext` (`GitConfigBuildDirs` / `CachedBuildDirsMap`) so `Assert-SafeBuildDirs`, `Ensure-ProjectBuildJunctions`, and `Prepare-ProjectBuildEnv` avoid redundant `git` process spawns.

---

## 5. Concurrency, Locking & Startup Reconciliation

### Nested Build/Shell & Plugin Locks

- **Build & Shell Locks (`<RamRoot>\builds\<projectKey>\.build-locks\`)**:
  - Written by `Acquire-RamBuildLock`: `<pid>-<startFileTimeUtc>-<kind>-<nonce8>.json` (`kind` = `"build"` or `"shell"`), allowing `Invoke-CachedBuild.ps1` inside an `Enter-BuildEnv.ps1` shell (same `$PID`) to hold and release its `build` lock independently without overwriting or deleting the enclosing `shell` lock.
  - Payload: `{ pid, startFileTimeUtc, kind, nonce, startedAt, command }`.
  - Both `Get-RamBuildLocks` and `sidecars/manager/locks.mjs` parse the new `<pid>-<startFt>-<kind>-<nonce8>.json` format, legacy `<pid>-<startFt>.json`, and external plugin consumer locks under `<RamRoot>\plugins\<pluginName>\.locks\<pid>-<startFt>.json`.
- **Win32 `GetProcessTimes` & Fail-Closed Liveness**:
  - `CrbNativeProc` (`CrbLocks.ps1`) and `ps/query-locks.ps1` (`CrbProcLiveness`) call `OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION = 0x1000)` + `GetExitCodeProcess` (`STILL_ACTIVE = 259`) + `GetProcessTimes`, extracting the exact 64-bit UTC `FILETIME` decimal string (`((ulong)dwHighDateTime << 32) | (uint)dwLowDateTime`).
  - **Fail-Closed Rule**: On `ERROR_ACCESS_DENIED` (Win32 error `5`, e.g., elevated lock holder probed from Medium IL) or unreadable `GetProcessTimes` while `STILL_ACTIVE`, liveness reports `Alive = true, Unverified = true` and **never prunes** the lock.
  - **Read vs. Prune Separation**: `scanLocks` and `Get-RamBuildLocks` (without `-PruneDead`) are strictly read-only. Pruning occurs only in `Acquire-RamBuildLock`, `Manage-BuildRamDisk -Prune`, and sidecar `withPendingJob()` preflight (`pruneDeadLocks`).

### Named Mutexes

| Mutex Name | Scope & Purpose |
| :--- | :--- |
| `Local\Crb-ConfigJson` | Cross-process read-modify-write serialization for `config.json` (`ps/config-rmw.ps1`). |
| `Local\Crb-ProjectsJson` | Cross-process read-modify-write serialization for `projects.json` (`CrbConfig.ps1` / `ps/projects-rmw.ps1`). |
| `Local\Antigravity-CRB-Build-<sha256_16(projectKey.ToLowerInvariant())>` | Per-project build serialization (`Invoke-CachedBuild.ps1` holds across lock/setup/build/cleanup; `Enter-BuildEnv.ps1` holds only during `Prepare-ProjectBuildEnv` setup). Default wait `600 s` (`-BuildLockTimeoutSec`). |
| `Local\Crb-PioDeps-<safeMutexSeg>-<depsHash>` | Serializes versioned `pio-libdeps` generation population (`300 s` timeout). |
| `Local\Crb-VmWarmup` | Serializes Hyper-V Dynamic Memory balloon allocations. |
| `Global\Antigravity-CRB-Provisioner-Active` | Held by High-IL `Elevated-AimProvisioner.ps1` for its lifetime; grants `SYNCHRONIZE` right to `-UserSid` so Medium-IL `ps/probe-provisioner-mutex.ps1` can probe via `OpenExisting`/`WaitOne(0)` (falls back to `Local\Antigravity-CRB-Provisioner-Active` in non-Session-0 test contexts if `Global\` creation throws `UnauthorizedAccessException`). |

### Serialized Store Queues, `withPendingJob()` & Startup Reconciliation

- **In-Process Store Queues (`config.mjs`)**: `updateConfigAtomic(mutatorFn)` and `updateProjectsAtomic(mutatorFn)` serialize all writes through `createSerialQueue()`, always reading fresh disk state inside the queue before invoking `mutatorFn` and writing via cross-process mutex. Background refreshes (`discoverAndScanRamDisk`) never overwrite an active `pendingJob` or stale snapshot.
- **Unified `withPendingJob({ action, targetDriveLetter, scope, targetKey }, fn)`**:
  1. Atomically publishes `pendingJob` to `config.json` **first** (`updateConfigAtomic`).
  2. Scans live locks **after** `pendingJob` is on disk, scoped to `'volume'` (all `.build-locks\` + all `plugins\*\.locks\`), `'builds'` (all `.build-locks\` only — `clear-caches`, `clear-pooled-deps`), `'orphans'` (orphan `.build-locks\` only — `prune-orphans`), `'project'` (target `.build-locks\` — `delete-build`), or `'plugin'` (target `plugins\<name>\.locks\` — `delete-plugin-data`).
  3. On conflict or error, rolls back via a single `catch` path returning HTTP `409` with lock-holder details.
- **Startup Reconciliation (`reconcilePendingJobOnStartup`)**: Because `elevated-exec` detaches already-`RUNNING` High-IL jobs if the sidecar restarts, startup probes `Global\Antigravity-CRB-Provisioner-Active` (treating `AbandonedMutexException` as exited). While held, `pendingJob` remains intact and an async `400 ms` poll displays `"Resuming monitoring of active elevated operation…"` until the provisioner exits, then reconciles `aimDisks`, `rebootPending`, and `pendingPostRebootMount`.

---

## 6. Atomic Versioned `pio-libdeps` Pool & Lazy GC

- **Layout**: `<RamRoot>\cache\deps\pio-libdeps\<safePoolProject>\`
  - Generation directories: `<depsHash>-g<yyyyMMddHHmmss>-<rand4>\` containing `.ready` (written atomically only after `pio pkg install` exits `0`).
  - Active pointer: `<depsHash>.active.json` (`{ "generationDir", "depsHash", "updatedAt" }`), written via `Write-TextFileAtomicUtf8NoBom`. (Legacy `<depsHash>\.ready` without `.active.json` remains supported as a fallback.)
- **Fingerprinting (`Get-PioDepsFingerprint`)**: Invokes `pio project config --json-output` with separate stdout/stderr capture (`-SeparateStreams`) so PlatformIO stderr warnings never corrupt JSON, wraps parsing in `try/catch`, and hashes `env:*` dependency options plus `lib/*/library.{json,properties}` and `extra_configs` with an mtime cache (`.depshash-cache.json`).
- **Safe `-RefreshDeps` & Lazy GC**: `-RefreshDeps` populates a brand-new `<depsHash>-g*` directory under `Local\Crb-PioDeps-*`, writes `.ready`, atomically flips `<depsHash>.active.json`, and relinks only the calling project's `.pio\libdeps\<env>\<lib>` junctions — leaving sibling worktrees running against their existing generations untouched. `Invoke-PioLibDepsPoolGc` (run after `Sync-PioLibDepsPool`, `Manage-BuildRamDisk -Prune`, and `clear-pooled-deps`) deletes old unreferenced generation directories only after checking active pointers, `projects.json`, live `.pio\libdeps` junction targets, and active `.build-locks\`.
- **`-IsolatedDeps` / Zero-`lib_deps`**: `Remove-PooledPioLibDepsJunctions` unlinks live junctions pointing into `cache\deps\pio-libdeps\` so isolated builds never write back into shared pools.

---

## 7. Loopback IPC, Long-Polling & Auxiliary Side Pane UI

- **Loopback `/ipc/notify` (`ipc.mjs`)**: Binds `127.0.0.1:0` with a 256-bit random bearer token saved to `DATA_DIR\runtime.json`, enforces constant-time `crypto.timingSafeEqual` auth and a `256 KiB` body cap, accepts `build-start`, `build-end`, `shell-start`, `shell-end`, `plugin-lock-change`, and `projects-change`, bumps `stateSeq` immediately, and coalesces disk rescans behind a `150 ms` trailing debounce.
- **Cursor Long-Polling & Hydration (`uiApi.mjs`, `app.js`)**:
  - `GET /` injects synchronous `#crb-initial-state` JSON from the cached probe/scan to eliminate initial `Dormant` flash.
  - `POST /api/stream` waits up to `15 s` (`MAX_STREAM_WAIT_MS = 15000`) on `sinceSeq` and wakes immediately on `bumpSeq()`.
  - `app.js` drops out-of-order snapshots (`snap.seq < ui.seq`), tracks dirty settings fields against stream updates (`ui.dirtyFields` / `ui.draftValues`), and routes all view actions and floating feedback through `#floating-dock`.
- **Floating Dock & Unified Notification Popover (`index.html`, `styles.css`, `app.js`)**:
  - **`#floating-dock` Stacking Order**: Children stack top-to-bottom as `#rebuild-modal` -> `#aim-trust-modal` -> `#dock-job-popover` -> `#settings-sticky-footer` inside `.floating-dock` (`max-height: calc(100vh - 60px)`). `#rebuild-modal` and `#aim-trust-modal` use `.rebuild-popover` (`flex: 0 1 auto; min-height: 0; overflow-y: auto;`) while `#dock-job-popover` uses `flex-shrink: 0` so confirmation modals remain scrollable and unobstructed.
  - **Retired Legacy Popovers**: `#dock-error-popover` and `#toast-banner` (along with their JS/CSS helpers) are completely retired; all live progress, notices, and errors render in `#dock-job-popover`.
  - **5 `#dock-job-popover` Modes**:
    1. **Running** (`status: 'running'`, `role="status"`): Info-blue card with 5-line scrolling `.job-log` (`priorLines` + `initialLine` + `serverLines` + `extraLines`) and optional `elevatedState` badge; dismiss and countdown hidden.
    2. **Awaiting Confirmation** (`status: 'awaiting'`, `.is-awaiting`, `role="status"`): Amber card with `Action Required` badge (`summary-badge warn`), preserved across `syncJobProgressView` while `#aim-trust-modal` is open (Cancel transitions to `.is-complete.is-cancelled`; confirm retry snapshots accumulated log lines into `priorLines` and resumes `running`).
    3. **Completed** (`status: 'completed'`, `.is-complete` + optional `.is-reboot` or `.is-cancelled`, `role="status"`): `Done` (`live`), `Reboot Required` (`warn`, `.is-reboot`), or `Cancelled` (neutral/warn, `.is-cancelled`) badge, `×` dismiss (`#btn-dismiss-dock-job`), and `5000 ms` hover/focus-paused auto-close countdown.
    4. **Failed with Log** (`status: 'error'`, `.is-error`, `compact: false`, `role="alert"`): Red card preserving accumulated log lines + appended failure reason, `Failed` (`error`) badge, `×` dismiss, and `5000 ms` red countdown unless `persistent: true` (e.g., dirty Settings apply failures).
    5. **Compact Notice / Standalone Error** (`compact: true`, `.is-compact`): Auto-sized 1–5 line `.job-log` used for `.is-complete.is-compact` (`3600 ms` success notices via `showCompactSuccessNotice`) and `.is-error.is-compact` (`5000 ms` transient or `persistent: true` standalone errors via `failJobProgress`).
  - **Zero-Layout-Shift Countdown Bar**: `.dock-job-popover` sets `position: relative; overflow: hidden;` with `.card-header { min-height: 22px; }`, and `#dock-job-autoclose-track` is `position: absolute; left: 0; right: 0; bottom: 0; height: 3px; pointer-events: none;`, occupying zero vertical flow height so toggling the countdown causes no layout shift.
- **Dashboard & Confirmations**: Usage bar segments are computed via `lstat` (`getDirBytesNoFollow`) without double-counting junctions; destructive buttons use zero-shift 2-click `1.5 s` receding confirmation with a `250 ms` anti-double-click guard.
- **AIM Toolkit Trust Preflight & Model 5B UI Flow (`actions/trustPreflight.mjs`, `uiApi.mjs`, `#aim-trust-modal`)**:
  - **Dormant Source Selector & Conditional Settings Update**: Dormant Advanced exposes a 3-way `<select id="inst-aim-source">` (`pinned` default `v20260420` with zero warnings, `latest` SourceForge unpinned, and `local` `.zip`/`.cab` unpinned). Settings **Update AIM** offers one-click pinned updates when `updateTargetPinned === true` and requires `#set-update-confirm-unpinned` only when updating past `20260420` to an unpinned `latest` release.
  - **Pinned 10-File Auto-Seed & On-Demand Spot-Fetch (`detect-env.ps1`, `installer.mjs`, `ps/inspect-aim-cab.ps1`)**: Unrecorded installs that pass Authenticode and match all 10 pinned `20260420` digests are reported as `status: 'verified'` (`needsHklmSeed: true`) and silently auto-seeded by High IL (`Assert-InstalledAimTrusted`). For `unrecorded` / `drifted` mismatches, `preflightInstalledAimTrust` runs an on-demand cached SourceForge spot-fetch to classify upstream status (`pinned_unchanged`, `pinned_upstream_changed`, `matched`, `mismatched`, `unavailable`) and computes `affectedDisks` impact summaries (distinguishing CRB-managed, persistent external, and ephemeral `cim-only` disks).
  - **Unified Radio-Choice Resolution Modal (`#aim-trust-modal`)**: All trust and availability conflicts (`AIM_TRUST_CONFIRM_REQUIRED`, `AIM_PINNED_UNAVAILABLE`) across `Install`, `Mount`, `FinishPostRebootMount`, `Rebuild`, and `Uninstall` (with driver) route through the single `#aim-trust-modal` inside `#floating-dock` with radio option cards (`#aim-trust-options`), RAMDisk data-loss warning (`#aim-trust-disks-warning`), conditional Force Dismount (`#aim-trust-force-dismount`), and dynamic confirmation checkbox. `signature_invalid` offers verified clean re-install / clean uninstall only (Authenticode is never bypassable).
