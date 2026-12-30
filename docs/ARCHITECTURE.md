# Architecture (`cached-ram-build`)

Cached RAM Build pairs a Medium-IL Antigravity Sidecar Manager (`sidecars/manager/`), policy-agnostic PowerShell 5.1 CLI wrappers (`tools/`), and a modular, admin-protected High-IL AIM Toolkit provisioner (`C:\Program Files\CachedRamBuild\`, sourced from `provisioner/` and invoked via auditable Elevated Execution trampolines) to manage a dynamic NTFS RAMDisk and redirect build directories into RAM without touching source checkouts on SSD.

---

## 1. Component & Module Layout

### PowerShell Libraries & CLI Entrypoints

To preserve backward compatibility for external callers while avoiding monolithic script coupling, `_RamBuildCommon.ps1` and `_BuildEnvCommon.ps1` act as facades over focused library modules under `tools/lib/`:

| File | Responsibility |
|---|---|
| _RamBuildCommon.ps1 | Facade loading CrbCore, CrbConfig, CrbProjectKey, CrbJunctions, CrbLocks, CrbCcache, CrbBuildEnv, and CrbTestEnv. |
| _BuildEnvCommon.ps1 | Facade ensuring _RamBuildCommon is loaded and adding CrbPioDeps and CrbVmWarmup for build entrypoints. |
| lib/CrbCore.ps1 | Path helpers, atomic UTF-8 no-BOM writes, mutex helpers, native process runner (Invoke-CrbTargetCommand), sanitized user keys, and Git runners. |
| lib/CrbConfig.ps1 | Config and project store normalization, mutex-serialized RMW, active RAM config resolution, writable probe, and subfolder validation. |
| lib/CrbProjectKey.ps1 | Build stack detection, per-invocation Git config caching, depth-2 ProjectKey computation, and worktree collision disambiguation. |
| lib/CrbJunctions.ps1 | Reparse-safe deletion via SafeDelete, NTFS junction management, dangling-junction healing, and volume relinking. |
| lib/CrbLocks.ps1 | Win32 GetProcessTimes process identity, build lock CRUD with check-after-publish, per-project build mutex, and IPC client. |
| lib/CrbCcache.ps1 | ccache executable lookup, non-fatal shared ccache config sync, and stats parsing. |
| lib/CrbPioDeps.ps1 | PlatformIO dependency fingerprinting, atomic versioned libdeps generation pooling, and unreferenced pool GC. |
| lib/CrbVmWarmup.ps1 | CRB minimum-floor policy wrapper over shared/ps/VmMemoryWarmup.ps1 and lightweight build or test command classification. |
| lib/CrbBuildEnv.ps1 | Environment preparation (Initialize-ProjectBuildEnv), per-user temp overrides, git exclude updates, and manual build readme. |
| lib/CrbTestEnv.ps1 | Thin CRB wrapper over shared/ps/TestRamScratch.ps1 for ephemeral test scratch, proportional VM commit warm-up, publish-then-check test locks, and orphan cleanup. |
| Invoke-CachedBuild.ps1 | Subprocess-scoped build runner enforcing project serialization, environment overrides, and MSVCRT quote forwarding. |
| Invoke-CachedTest.ps1 | Generic test runner acquiring isolated RAMRoot tests scratch with memory estimation and lightweight skip flags, preserving fixed-disk temp vars, and delegating to Invoke-CrbTargetCommand. |
| Enter-BuildEnv.ps1 | Interactive dot-sourced shell wrapper using a module closure to avoid global StrictMode or helper leakage. |
| Manage-BuildRamDisk.ps1 | Maintenance CLI supporting read-only status (including test usage and locks), attach, SSD-to-RAM migration, orphan pruning, and safe detach. |
| lib-readonly/ | Installed-bundle-only folder holding strictly the 4 read-only fallback files (AimReadOnlyCommon.ps1, AimDiscovery.ps1, AimTrust.ps1, trusted-aim-releases.json). |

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
| provisionerCatalog.mjs | 3-tier read-only resolution, installed metadata reader, background advisory catalog check, monotonic merge, and 5-mode sync planning. |
| main.mjs | Entrypoint wiring stores, catalog, scanner, installer, elevated client, IPC, UI routes, shared dataDir/shutdown helpers, and state assembly (including `aclDrift` aggregation). |
| config.mjs | Config schema defaults, normalization, per-user temp key resolution, delegated `validateRootSubfolder`, field validators, and serialized store writes. |
| fsSafe.mjs | Reparse-safe deletion via shared module, atomic UTF-8 writes, directory writability probe, lstat byte walk, and Base64 PowerShell runner. |
| locks.mjs | Build, plugin, and test lock file parser, Win32 liveness filter, dead-lock pruning, `hasUnresolvedTestLocks`, and conflict formatter. |
| scanner.mjs | System environment discovery via Base64-forwarded args, ccache detection, boot-hook mutex race guard, startup layout auto-recreation, RAMDisk usage scan, and adoption discovery. |
| installer.mjs | Catalog-backed AIM installer download, CAB inspection bridge, ZipSlip-safe ZIP reader, and ccache installer. |
| elevatedClient.mjs | Elevated Execution broker client stripping secrets for UI, `@p` trampoline builders, ProgramData bootstrap ACL setup, shared IPC streaming, Explorer refresh, and startup reconciliation. |
| ipc.mjs | Authenticated loopback `/ipc/notify` HTTP server with bounded body parsing, timing-safe token validation, and coalesced state scans. |
| uiApi.mjs | Serves initial HTML hydration state, dynamic `/app.js` classic UI bundle, `/styles.css`, `/assets/logo.svg`, and POST-only JSON and stream endpoints via `registerClassicUiRoutes`. |
| actions/*.mjs | Action router, lock-scoped job wrapper, trust preflight plans, adopt, install, 3-tier settings smart diff, lock-free `repair-volume-acl`, EACCES-safe cleanup, and uninstall. |
| app.js & ui/*.js | Classic UI bundle frontend bootstrap and six UI modules (state, dock, modals, settings, render, events) bundled via `createClassicUiBundleServer` under the `__CRB_UI__` global namespace. |
| ps/*.ps1 | Thin PowerShell scripts sharing `_ps-common.ps1` over `CrbCore.ps1` for discovery, locks, migration probes, junction relinks, and RMW stores. |

### Release Packaging & Plugin Distribution

- `scripts/Build-ProvisionerRelease.ps1`: Verifies version parity across plugin, sidecar, and provisioner manifests, validates the AIM catalog, flattens `shared/ps/SafeDelete.ps1` into `lib/SafeDelete.ps1`, and builds standalone or composed 3-asset releases with unified `SHA256SUMS.txt`.
- Reusable GitHub Actions workflows in `.github/workflows/ci.yml` and `.github/workflows/release.yml` invoke `Antigravity-PluginCommon` for PSScriptAnalyzer, ESLint, Ruff, docs hygiene, `-CiOnly` CI checks (reserved for GitHub Actions; routine shuffle, reverse, and canonical runs execute in parallel via `Run-ProgrammaticChecks.ps1`, reserving `-Serial` / `-Sequential` strictly for failure triage or reproduction, with a 60 s parallel per-suite budget, 45 s solo target, and 180 s soft total budget exempted above 85% parallel utilization), and release publishing (opting `ps/TestRamScratch.ps1` and `ps/VmMemoryWarmup.ps1` into standalone plugin archives via `shared_include`).
- `Register-Plugin.ps1`: Mirrors the self-contained plugin bundle (including `LICENSE`, `shared/ps/VmMemoryWarmup.ps1`, `shared/ps/TestRamScratch.ps1`, and `shared/ui/` runtime helpers while excluding PNG screenshots, `shared/test`, and High-IL scripts, syncing the 4 read-only files into `tools/lib-readonly/`) or configures source-linked development mode.

---

## 2. Read-Only Resolution, Wire Trampolines & Self-Update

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

## 3. Persistent Schemas & State

Default state directory resolves via `ANTIGRAVITY_APP_DATA_DIR` (see [Consumer Contract](CONSUMER_CONTRACT.md) and `shared/js/dataDir.mjs`).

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
- `config.json`: Canonical defaults and allowed field ranges live in `sidecars/manager/config.mjs` (validated by [Consumer Contract](CONSUMER_CONTRACT.md) schema tests). Tracks state, ownershipMode, pendingJob, pendingPostRebootMount (including previousDriveLetter for post-reboot junction relinking), volume settings, and build settings.
- `projects.json` & `.rambuild-meta.json`: Track depth-2 project keys, source paths, Git common directories, and junctioned build directories for discovery and collision resolution.
- `HKLM:\SOFTWARE\CachedRamBuild\TrustedAimDigests`: 64-bit registry trust store recording canonical SHA-256 digests of installed AIM Toolkit executables, DLLs, and `phdskmnt.sys` separately from AIM's own registry key.

---

## 4. Volume Lifecycle & In-Place Operations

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

- **Tier 1 & Tier 2a ApplyInPlaceSettings**: Combines optional volume label edits, atomic 5-directory root subfolder relocation (`Invoke-CrbRelocateSubfolder` after validating non-overlap against reserved names), 4-role/3-boundary steady-state multi-user ACL re-application across all ancestor segments, boot-hook refresh, and optional Defender exclusion toggles into a single High-IL UAC prompt, relinking junctions cleanly after completion.
- **Tier 2b Unlocked Drive Move**: Unlocked drive-letter changes mount the new drive, mirror non-temp/non-test user data while admin-only, relocate subfolders when requested (`-NewTempRelPath`), apply steady-state multi-user ACLs, register the new drive's boot hook before dismounting the old drive, and preserve `previousDriveLetter` and `previousRootSubfolder` when reboot is required.
- **Tier 3 Data-Preserving Rebuild & Active AIM Update**: Migration probes prefer zero-SSD-wear TempRamDisk staging when virtual memory headroom allows, falling back to admin-only ProgramData OnDisk staging. Driver-binary upgrades skip OnDisk staging (with upfront modal warning) because `REBOOT_REQUIRED` is expected, and active AIM updates require zero other AIM units or helper processes before driver swaps.
- **Post-Reboot Boot Auto-Initialization & Repair**: Non-AdminOnly mounts, rebuilds, drive moves, in-place settings updates, and interactive `InitVolumeAcl -RegisterBootHook` calls register `C:\ProgramData\CachedRamBuild\boot\boot-<Drive>.cmd` in AIM `RunObject` / `<Drive>_RunObject` (while all three dismount/uninstall paths remove matching hooks and `BOOT_HOOK_SKIPPED=CIM_ONLY` flags CIM-only drives without AIM registry keys). At boot, `AIMtkRD` executes `boot-<Drive>.cmd` in Session 0 under LocalSystem, invoking `InitVolumeAcl` with `-TempRelPathB64`, a 25 s provisioner mutex wait, a 25 s NTFS settle/retry loop, steady-state ACL hardening, and Windows Application Event Log error reporting (`CachedRamBuild`). During sidecar startup scans, `scanner.mjs` defers layout writes via `probe-provisioner-mutex.ps1` and a 15 s background re-probe if `InitVolumeAcl` holds the mutex, then auto-recreates missing layout directories (including `rootSubfolder` and per-user trees) for Managed and Adopted drives. Active Managed drift (ACL or boot-hook) lights `#settings-drift-dot` on the Settings gear and reveals `#acl-drift-warn` + **Repair Permissions** (`repair-volume-acl` without volume-lock blocking) inside Settings.

---

## 5. Project Keying, Concurrency & Cache Pooling

1. **Uniform Depth-2 Project Keys**: Linked Git worktrees map to `<safeRepo>\<safeWtId>` (`-hash8` on gitCommonDir/sourcePath collisions), while clones and plain folders map to `_projects\<name>-<hash8>`. Discovery caches Git config build directories per project context.
2. **Win32 Process Locks & Mutexes**: Lock files record PID and 64-bit Win32 `GetProcessTimes` creation timestamps, failing closed on access denied and never mutating during read-only scans. Test locks under `tests\.locks` block volume-destructive actions when live or access-denied, while unparseable or `runDir`-less test locks set `hasUnresolvedTestLocks` to skip ephemeral run deletion. Centralized mutex names (defined in CrbCore, AimReadOnlyCommon, and config) serialize store RMW updates, per-project builds, dependency generation builds, VM memory warm-up, and active/install provisioner operations.
3. **Versioned PlatformIO Libdeps Pool**: Generates immutable dependency trees marked `.ready` plus atomic `.active.json` generation pointers so `--RefreshDeps` never breaks concurrent sibling worktree builds; lazy GC prunes unreferenced generations safely.
4. **Loopback IPC, Long-Polling & UI**: Authenticated `/ipc/notify` debounces filesystem rescans (including `test-lock-change`) and wakes long-polling `/api/stream` waiters. The UI loads the bundled classic `app.js` script and six UI modules using `TwoClickArmController`, shared `sidecarClient` and `themeSync` helpers, floating dock popovers, a Tests usage bar segment and active test lock badge, Settings gear drift dot (`#settings-drift-dot`), in-Settings ACL drift banner (`#acl-drift-warn`) with one-click Repair Permissions (`#btn-repair-acl`), and plugin update advisories (`#plugin-update-banner`). Tunable debounce, stream timeout, and confirmation intervals are defined directly in `ipc.mjs`, `uiApi.mjs`, and `shared/ui/twoClickArm.js`.
