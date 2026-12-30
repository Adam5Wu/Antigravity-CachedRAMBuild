# Architecture (`cached-ram-build`)

Cached RAM Build pairs a Medium-IL Antigravity Sidecar Manager (`sidecars/manager/`), policy-agnostic PowerShell 5.1 CLI wrappers (`tools/`), and a modular, admin-protected High-IL AIM Toolkit provisioner (`C:\Program Files\CachedRamBuild\`, sourced from `provisioner/` and invoked via auditable Elevated Execution trampolines) to manage a dynamic NTFS RAMDisk and redirect build directories into RAM without touching source checkouts on SSD.

---

## Component & Module Layout

### PowerShell Libraries, Build Helpers & CLI Entrypoints

`_RamBuildCommon.ps1` and `_BuildEnvCommon.ps1` act as facades over focused modules under `tools/lib/` and shared runtime helpers under `shared/ps/`:

| File | Responsibility |
|---|---|
| _RamBuildCommon.ps1 | Facade loading CrbCore, CrbConfig, CrbProjectKey, CrbJunctions, CrbLocks, CrbCcache, CrbBuildEnv, and CrbTestEnv. |
| _BuildEnvCommon.ps1 | Facade loading _RamBuildCommon plus CrbPioDeps and CrbVmWarmup for build entrypoints. |
| lib/CrbCore.ps1 | Path helpers, atomic UTF-8 writes (via `shared/ps/FileAtomic.ps1`), mutex helpers, native runner (`Invoke-CrbTargetCommand`), user keys, and Git runners. |
| lib/CrbConfig.ps1 | Config/project normalization, mutex RMW, active RAM config resolution, writable probe, and subfolder validation. |
| lib/CrbProjectKey.ps1 | Build stack detection, cached Git build dirs, depth-2 ProjectKey computation, and worktree disambiguation. |
| lib/CrbJunctions.ps1 | Reparse-safe deletion (`shared/ps/SafeDelete.ps1`), NTFS junctions, dangling-junction healing, and volume relinking. |
| lib/CrbLocks.ps1 | Process identity (`shared/ps/ProcessLiveness.ps1`), build lock CRUD, per-project mutex, and IPC client. |
| lib/CrbCcache.ps1 | ccache lookup, shared ccache config sync, and stats parsing. |
| lib/CrbPioDeps.ps1 | PlatformIO dependency fingerprinting, atomic versioned libdeps pooling, and unreferenced pool GC. |
| lib/CrbVmWarmup.ps1 | CRB minimum-floor policy wrapper over `shared/ps/VmMemoryWarmup.ps1` and lightweight build or test command classification. |
| lib/CrbBuildEnv.ps1 | Build env setup (`Initialize-ProjectBuildEnv`), per-user temp overrides, git exclude updates, and manual build readme. |
| lib/CrbTestEnv.ps1 | Wrapper over `shared/ps/TestRamScratch.ps1` for ephemeral test scratch, proportional VM commit warm-up, test locks, and orphan cleanup. |
| pio_build_cache.py | PlatformIO extra script wiring pooled ccache and compiler wrapper flags during RAMDisk builds. |
| Invoke-CachedBuild.ps1 | Subprocess-scoped build runner enforcing project serialization, env overrides, and MSVCRT quoting. |
| Invoke-CachedTest.ps1 | Generic test runner acquiring RAMRoot tests scratch (`-MinFreeMB 0` syncs with `build.lowSpaceWarnPct`) with memory estimation and lightweight skip flags, preserving fixed-disk temp. |
| Enter-BuildEnv.ps1 | Dot-sourced interactive shell wrapper using module closure to avoid global StrictMode/helper leakage. |
| Manage-BuildRamDisk.ps1 | CLI for status (`TestsMB` and locks), attach, migration, orphan pruning, and safe detach. |
| lib-readonly/ | Installed-bundle-only folder holding the 4 read-only fallback files (`AimReadOnlyCommon.ps1`, `AimDiscovery.ps1`, `AimTrust.ps1`, `trusted-aim-releases.json`). |

### Modular High-IL & Dual-Mode Provisioner

Installed into admin-protected `C:\Program Files\CachedRamBuild\` via GitHub bootstrap or manual Admin setup. Dual-mode libraries have zero dependencies on High-IL modules:

| File | Mode | Responsibility |
|---|---|---|
| Elevated-AimProvisioner.ps1 | Entrypoint | Thin front-end running ACL/ADS/manifest self-verification, High-IL %ProgramFiles% refusal in test mode, module load, and dispatch (including InitVolumeAcl with -TempRelPathB64 and -RegisterBootHook). |
| manifest-meta.json | Metadata | Release protocol and version metadata (see `provisioner/manifest-meta.json`). |
| trusted-aim-releases.json | Single SoT | Multi-version verified AIM Toolkit catalog schema, catalogVersion, defaultVersion, and releases map. |
| lib/AimReadOnlyCommon.ps1 | Dual-Mode | Shared constants, System32/Registry64 helpers, native process runner, SHA-256, canonical manifest hash, ancestor-aware ACL checks, and Get-CrbExpectedBootHookSpec. |
| lib/AimDiscovery.ps1 | Dual-Mode | AIM disk inventory, registry and CIM mapping, reboot-pending PFRO check, 4-role steady-state ACL drift probe, Test-CrbVolumeBootHook (with cimOnly detection), Defender probe, and RAM sizing. |
| lib/AimTrust.ps1 | Dual-Mode | Multi-version catalog normalization, Authenticode signature checks, HKLM digest store CRUD, auto-seeding, and CAB inspection. |
| lib/AimCommon.ps1 | High-IL | HKLM trust path init, path chain and ZipSlip validators, TempRelPath guard, and active provisioner mutex handoff with configurable WaitTimeoutMs. |
| lib/AimInstaller.ps1 | High-IL | Admin-only staging fallback, copy-to-hash package verification, CAB extraction, DriverStore OEM INF teardown, and driver-change checks. |
| lib/AimVolume.ps1 | High-IL | TempRamDisk/OnDisk migration staging, ProgramData root boundary ACLs, admin-only mount and restore, 4-role/3-boundary steady-state ACLs, boot-hook registration/cleanup, InitVolumeAcl, subfolder relocation, ApplyInPlaceSettings, Defender exclusions, and dismount. |
| lib/AimSelfUpdate.ps1 | High-IL | Locked GitHub HTTPS downloader, redirect allowlist, multi-entry checksum parser, self-update state machine, and atomic InstallSelf. |
| lib/SafeDelete.ps1 | Dual-Mode | Flattened by release packaging from `shared/ps/SafeDelete.ps1` for reparse-safe tree removal. |

### Sidecar Manager ESM Backend & Frontend

| Module | Responsibility |
|---|---|
| provisionerCatalog.mjs | 3-tier read-only resolution, installed metadata reader, advisory catalog check, monotonic merge, and sync planning. |
| main.mjs | Entrypoint wiring stores, `dataDir.mjs` (`hardenDataDirAcls`, `ANTIGRAVITY_EXECUTABLE_DATA_DIR` ignored), scanner, elevated client, IPC, UI routes, and state (`aclDrift`). |
| config.mjs | Config schema defaults (`build.lowSpaceWarnPct`), normalization, user temp keys, `validateRootSubfolder`, and serialized store writes. |
| fsSafe.mjs | Reparse-safe deletion, `fsAtomic.mjs` atomic writes, `hardenDataDirAcls` re-export, writability probe, lstat walk, and Base64 PS runner. |
| locks.mjs | Build, plugin, and test lock parser, Win32 liveness filter, dead-lock pruning, `hasUnresolvedTestLocks`, and conflict formatter. |
| scanner.mjs | System discovery, ccache detection, boot-hook mutex deferral, startup layout auto-recreation, RAMDisk scan, and DI scan hooks. |
| installer.mjs | Catalog-backed AIM installer download, CAB inspection bridge, ZipSlip-safe ZIP reader, and ccache installer. |
| elevatedClient.mjs | `inspectElevatedRuntime` client, secret stripping, `@p` trampolines (retiring `SetVolumeLabel`/`SetDefenderExclusion` for `ApplyInPlaceSettings`), ProgramData ACLs, and reconciliation. |
| ipc.mjs | Authenticated loopback `/ipc/notify` HTTP server with bounded body parsing, timing-safe auth, and coalesced state scans. |
| uiApi.mjs | HTML hydration, `registerClassicUiRoutes` bundling (`/app.js`, `/styles.css` with `shared/ui/themeTokens.css` prepended), and POST-only endpoints. |
| actions/*.mjs | Action router, lock-scoped jobs, trust plans, adopt, install, 3-tier settings (`ApplyInPlaceSettings`, `fitsInNewSize`), `repair-volume-acl`, `deleteTestRun` (`test-run` scope, 10 s mtime guard), and uninstall. |
| app.js & ui/*.js | Frontend bootstrap (`classicUiBundle.mjs`, `__CRB_UI__`) and UI modules rendering `#panel-version`, `#elev-compat-banner`, `In-RAM`/`On-Disk` modals, and drift alerts. |
| ps/*.ps1 | Thin scripts over `_ps-common.ps1` / `CrbCore.ps1` for discovery, locks, migration probes (`fitsInNewSize`), junction relinks, and RMW stores. |

### Release Packaging & Plugin Distribution

- `scripts/Build-ProvisionerRelease.ps1`: Verifies manifest version parity, validates the AIM catalog, flattens `SafeDelete.ps1`, and builds 3-asset releases with `SHA256SUMS.txt`.
- `.github/workflows/ci.yml` and `.github/workflows/release.yml` invoke `Antigravity-PluginCommon` for linting, docs hygiene, `-CiOnly` CI checks, and release publishing (`shared_include` for `ps/TestRamScratch.ps1` and `ps/VmMemoryWarmup.ps1`). Routine local checks run in parallel via `Run-ProgrammaticChecks.ps1` under shared runner budgets (`TESTING_STANDARDS.md`), reserving `-Sequential` for failure triage.
- `Register-Plugin.ps1`: Mirrors the self-contained bundle (including `LICENSE`, `shared/ps/VmMemoryWarmup.ps1`, `shared/ps/TestRamScratch.ps1`, and `shared/ui/themeTokens.css` while excluding `scripts/`, PNG screenshots, `shared/test`, and High-IL scripts) or configures `-LinkSource` development mode.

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
- **Tier 3 Data-Preserving Rebuild & Active AIM Update**: `probe-migration.ps1` checks `fitsInNewSize` (against `build.lowSpaceWarnPct` headroom) and prefers zero-SSD-wear TempRamDisk staging before ProgramData OnDisk staging. Driver-binary upgrades skip OnDisk staging (with upfront modal warnings) because `REBOOT_REQUIRED` is expected.
- **Post-Reboot Boot Auto-Initialization & Repair**: Non-AdminOnly managed actions register `C:\ProgramData\CachedRamBuild\boot\boot-<Drive>.cmd` in AIM `RunObject` / `<Drive>_RunObject` (cleaned up on dismount/uninstall; `BOOT_HOOK_SKIPPED=CIM_ONLY` flags missing registry keys). At boot, `AIMtkRD` launches `InitVolumeAcl` with `-TempRelPathB64`, waiting on the provisioner mutex and NTFS readiness (`Elevated-AimProvisioner.ps1` / `AimVolume.ps1`) before applying steady-state ACLs and logging errors to the `Application` Event Log (`CachedRamBuild`); see [Security Model](SECURITY.md) for the 4-role / 3-boundary ACL and boot-hook guards. During startup scans, `scanner.mjs` defers via `probe-provisioner-mutex.ps1` when `InitVolumeAcl` holds the mutex, then auto-recreates missing layout directories for Managed and Adopted drives. Drift lights `#settings-drift-dot` and reveals `#acl-drift-warn` + **Repair Permissions** (`repair-volume-acl`) inside Settings.

---

## Project Keying, Concurrency & Cache Pooling

1. **Uniform Depth-2 Project Keys**: Linked Git worktrees map to `<safeRepo>\<safeWtId>` (`-hash8` on collisions); clones and plain folders map to `_projects\<name>-<hash8>`.
2. **Win32 Process Locks & Mutexes**: Lock files record PID and Win32 `GetProcessTimes` timestamps, failing closed on access denied. Test locks under `tests\.locks` block volume-destructive actions when live, and `hasUnresolvedTestLocks` fails closed in lazy cleanup and Clear Caches (while `deleteTestRun` enforces `test-run` lock scope and the mtime guard in `cleanup.mjs`). Centralized mutexes serialize config writes, builds, libdeps pools, VM warm-up, and provisioner operations.
3. **Versioned PlatformIO Libdeps Pool**: Generates immutable dependency trees marked `.ready` plus atomic `.active.json` generation pointers so `--RefreshDeps` never breaks concurrent worktree builds; lazy GC prunes unreferenced generations.
4. **Loopback IPC, Long-Polling & UI**: Authenticated `/ipc/notify` debounces rescans (including `test-lock-change`) and wakes `/api/stream` waiters. The UI loads bundled `/app.js` and `/styles.css` (with `themeTokens.css` prepended), displaying `#panel-version`, `#elev-compat-banner` (when Elevated Execution IPC protocol mismatches), floating dock popovers, a Tests usage bar segment, Settings drift indicators, and `#plugin-update-banner`. Tunable debounce, stream, and confirmation intervals live in `ipc.mjs`, `uiApi.mjs`, and `shared/ui/twoClickArm.js`.
