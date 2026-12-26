# Architecture (`cached-ram-build`)

`cached-ram-build` pairs a **Medium-IL Antigravity Sidecar Manager** (`sidecars/manager/`), **policy-agnostic PowerShell 5.1 CLI wrappers** (`tools/`), and a **modular, admin-protected High-IL AIM Toolkit provisioner** (`C:\Program Files\CachedRamBuild\`, sourced from `provisioner/` and invoked via auditable `elevated-exec` `ScriptText` trampolines) to manage a dynamic NTFS RAMDisk and redirect project build directories onto volatile RAM without disturbing source files on SSD.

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
| `lib-readonly/` *(installed bundle only)* | Contains **strictly** the 4 read-only Tier 2 fallback files synced by `Register-Plugin.ps1` (`AimReadOnlyCommon.ps1`, `AimDiscovery.ps1`, `AimTrust.ps1`, `trusted-aim-releases.json`). All High-IL scripts (`Elevated-AimProvisioner.ps1`, `AimCommon.ps1`, `AimInstaller.ps1`, `AimVolume.ps1`, `AimSelfUpdate.ps1`, `manifest-meta.json`) are excluded from the installed plugin bundle. |

### Modular High-IL & Dual-Mode Provisioner (`provisioner/`)

Installed into admin-protected `C:\Program Files\CachedRamBuild\` (via GitHub Release bootstrap or manual `InstallSelf`), replacing the legacy monolithic `tools/Elevated-AimProvisioner.ps1`. Dual-mode libraries have **zero** dependencies on High-IL modules:

| File | Mode | Responsibility |
| :--- | :--- | :--- |
| `Elevated-AimProvisioner.ps1` | Entrypoint | Thin front-end (~240 lines): High-IL self-check prelude (`AreAccessRulesProtected`, owner/ACE/non-reparse/`Get-Item -Stream *` ADS, exact 11-file + `provisioner.json` SHA-256 verification, `%ProgramFiles%` refusal under `-TestOnlyTrustSource`), module loading, and action dispatch (including Medium-IL read-only `InspectAimTrust` / `InspectAimCab`). |
| `manifest-meta.json` | Metadata | Tracked release metadata (`{ "protocol": 1, "version": "3.0.0", "releaseTag": "v3.0.0" }`). |
| `trusted-aim-releases.json` | Single SoT | Multi-version verified AIM Toolkit catalog (`schemaVersion`, non-decreasing `catalogVersion`, `defaultVersion`, `releases` map). |
| `lib/AimReadOnlyCommon.ps1` | `[DUAL-MODE]` | Shared `$script:*` constants (excluding `AimUnprefixedDiskValueNames`), `Get-System32ToolPath`, `Invoke-WithRegistry64Key`, `Assert-ValidDriveLetter`, `Format-NativeProcessArgument(s)`, `Invoke-NativeProcess`, `Get-FileSha256Hex`, `Assert-PathNotReparsePoint`, `Resolve-AimDriverPath`, `Test-AimAuthenticodeSubject`, `Get-CanonicalAimManifestSha256`, `Get-AimChangedFiles`, and ancestor-aware `Test-AdminOnlyDirectoryAcl`. |
| `lib/AimDiscovery.ps1` | `[DUAL-MODE]` | Depends only on `AimReadOnlyCommon`: `Initialize-DosDeviceQueryType`, command-line / `RamDyn` / `HKLM:\SOFTWARE\AIM-tk` / `aim_ll` / CIM `VEN_ARSENAL` disk discovery, `Test-PfroHasAimRebootTrigger`, `Test-AimRebootRequired`, `Test-DefenderAvailable`, plus free drive-letter and RAM-sizing helpers shared with `ps/detect-env.ps1`. |
| `lib/AimTrust.ps1` | `[DUAL-MODE]` | Depends only on `AimReadOnlyCommon`: multi-version catalog loader/validators/normalization (`Get-DefaultTrustedAimRelease`, `Find-TrustedAimReleaseByArchiveSha256`, `Find-TrustedAimReleaseByManifest`), `Test-AimCoreBinariesSigned`, `Test-InstalledAimAuthenticode`, `Test-AimLlSigned`, `Get-InstalledAimBinarySnapshot`, `Read`/`Write`/`Remove-TrustedAimDigests`, `Assert-InstalledAimTrusted` (auto-seeding `$matchedRelease.version` and `$matchedRelease.archiveSha256`), non-throwing trust inspection helper, and `Invoke-InspectAimCab`. |
| `lib/AimCommon.ps1` | `[HIGH-IL]` | `Initialize-HighIlHklmPath`, remaining input validators, `Resolve-ValidatedLocalPathSegments`, `Assert-SafeLocalPathChain`, `Test-ZipEntrySafePath`, `Assert-SafeOptionalTempRelPath`, and `Enter-`/`Exit-ProvisionerActiveMutex` (with explicit `-TestOnlyTrustSource` switch). |
| `lib/AimInstaller.ps1` | `[HIGH-IL]` | `Assert-AdminOnlyStagingBase` (`$env:TEMP` preferred, parent+child hardened `ProgramData\CachedRamBuild\stage\` fallback), `Assert-SafeExtractedTree`, `Remove-StagingDirsSafe`, `Expand-VerifiedAimPackage`, `Invoke-VerifiedAimInstaller`, `Install-AimToolkitFromPackage`, `Clear-DirectoryContentsReparseSafe`, `Stop-AndRemoveNamedService`, `Get-PhdskmntOemInfNames`, `Invoke-StagedCleanAimTeardown`, `Invoke-CleanReinstallAndMount`, and `Test-AimDriverBinaryChanged`. |
| `lib/AimVolume.ps1` | `[HIGH-IL]` | `$script:AimUnprefixedDiskValueNames`, on-disk/TempRamDisk migration staging, `Invoke-MountAimVolume`, `Invoke-DismountAimVolume`, `Set-DefenderPathExclusion`, `ShellHWDetection` preservation, `Invoke-AimAction*` handlers, and post-`finally` `Remove-InstalledProvisionerDir` + reparse-safe `C:\ProgramData\CachedRamBuild\` cleanup on `UninstallAll -UninstallDriver`. |
| `lib/AimSelfUpdate.ps1` | `[HIGH-IL]` | `Invoke-LockedGitHubDownload`, `Resolve-LatestGitHubReleaseTag`, `Read-VerifiedSha256Sums`, `Assert-NotSameProtocolDowngrade`, unified `Invoke-AimActionSelfUpdate`, hardened `Invoke-AimActionInstallSelf`, and `Remove-InstalledProvisionerDir` (`Set-Location` + `[System.Environment]::CurrentDirectory` release). |

| `lib/SafeDelete.ps1` | `[DUAL-MODE]` | Flattened by `Build-ProvisionerRelease.ps1` from `shared/ps/SafeDelete.ps1`; provides `Remove-DirectoryReparseSafe` and empty/root guards without duplication. |

### Sidecar Manager ESM Backend & Frontend (`sidecars/manager/`)

| Module | Responsibility |
| :--- | :--- |
| `provisionerCatalog.mjs` | **3-tier read-only resolution** (Tier 1 installed dir -> Tier 2 `tools\lib-readonly\` -> Tier 3 `provisioner\`), `readInstalledProvisionerMeta()`, `loadAuthoritativeCatalog()`, background `checkAdvisoryCatalog()` (`DATA_DIR\advisory-catalog.json`, `waitAdvisoryCheck()`), monotonic `mergeEffectiveCatalog()`, `computePluginUpdateAdvisory()`, `computeProvisionerSyncPlan()` (5 modes), and `invalidateProvisionerMetaCache()`. |
| `main.mjs` | Entrypoint wiring stores, `provisionerCatalog`, scanner, installer, elevated client, loopback IPC, `SidecarApp` routes, `probeMigration`, `resolveCrbDataDir` (`shared/js/dataDir.mjs`), shutdown handlers (`shared/js/sidecarBootstrap.mjs`), `parseCliArgs(argv)` (`--test-trust-source-dir` / `--test-provisioner-install-dir` + `test-trust-source.json` fallback), `close()` (`await waitAdvisoryCheck()`), and `assembleStateSnapshot` (`pluginUpdateAdvisory`, `updateRequiresCatalogSync`, `aclDrift`); exports `startManager(options)`. |
| `config.mjs` | Defaults, `normalizeConfig`, per-user `getCrbUserTempDir` (`sanitizeCrbUserKey`), field-by-field allowlists (`validateApplySettings`, `validateAimSource`, `validateMigrationMode`, `validateTrustRefreshParams`, `validateTrustResolutionParams`), `syncCcacheConf`, `updateConfigAtomic` / `updateProjectsAtomic` / `removeProjectsKeysSafe`. |
| `fsSafe.mjs` | Reparse-safe `deleteDirectorySafe` / `emptyDirectoryReparseSafe` (from `shared/js/fsSafeDelete.mjs`), `writeAtomicUtf8` / `writeAtomicUtf8Async`, `moveDirSameVolume`, `getDirBytesNoFollow` (`lstat` walk), shared `queryCurrentUserSid`, and `runPowerShellJson` (`CRB_PS_ARGS_B64`). |
| `locks.mjs` | Lock file parser (`<pid>-<startFt>-<kind>-<nonce8>.json` + legacy `<pid>-<startFt>.json` + `plugins\*\.locks\`), `scanLocks`, and `pruneDeadLocks`. |
| `scanner.mjs` | `detectSystemEnvironment` (forwards resolved Tier 1/2/3 install/lib/catalog paths via `CRB_PS_ARGS_B64` into `ps/detect-env.ps1`), `detectCcacheInfo`, `getCcacheStats`, `discoverAndScanRamDisk`, and `runAdoptionDiscovery`. |
| `installer.mjs` | Consumes normalized catalogs from `provisionerCatalog.mjs`, multi-version `acquireAimInstaller` (`'pinned' | 'latest' | 'local'`, `requiresCatalogSync`, offline `local` policy), `verifyInstalledAgainstUpstream` against `catalog.releases`, `CRB_PS_ARGS_B64` path forwarding into `ps/inspect-aim-cab.ps1`, ZipSlip-checked ZIP parser, and `ccache` installer. |
| `elevatedClient.mjs` | Broker discovery vs `toPublicElevatedExecPrereq()`, `encodeProvisionerWireArgs` and SSE streaming via `shared/js/elevatedClient.mjs`, `mode: 'ScriptText'` + `targetMeta: null` bootstrap and routine `@p` trampolines, Click-1 sync/alignment/test-only banners, SSE `STATUS=SYNC_*` parsing, `invalidateProvisionerMetaCache()` in `finally`, Explorer refresh (`ps/refresh-explorer.ps1`), and `reconcilePendingJobOnStartup()`. |
| `ipc.mjs` | Loopback `127.0.0.1:0` `/ipc/notify` HTTP server (`timingSafeEqual` bearer auth, capped request body, trailing debounce). |
| `uiApi.mjs` | Exports `UI_SCRIPTS` and `MAX_STREAM_WAIT_MS`; serves `GET /` (`#crb-initial-state` hydration), `GET /ui/*.js`, `GET /shared/ui/twoClickArm.js`, and `POST`-only JSON endpoints (`/api/state`, `/api/stream`, `/api/migration-plan`, `/api/browse-aim-installer`, `/api/action`). |
| `actions/*.mjs` | `index.mjs` (`withPendingJob` + `actionInFlight`), `helpers.mjs` (propagates `requiresCatalogSync` + `targetVersion`), `trustPreflight.mjs` (multi-version `catalog.releases`), `adopt.mjs`, `install.mjs`, `settings.mjs`, `cleanup.mjs` (per-user `temp\<userKey>` `EACCES`-safe clearing), `uninstall.mjs` (`clean_uninstall` from `authoritativeCatalog` only). |
| `ui/*.js` | Six ES-module UI scripts (`state.js`, `dock.js`, `modals.js`, `settings.js`, `render.js`, `events.js`) importing `TwoClickArmController` from `/shared/ui/twoClickArm.js` and sharing `globalThis.__crbUi` (including `#plugin-update-banner` and `#acl-drift-warn`). |
| `ps/*.ps1` | `_ps-common.ps1` (consolidated onto `tools/lib/CrbCore.ps1`), thin wrappers `detect-env.ps1` (locked to `authoritativeCatalog` and reporting `steadyStateAcl`), `inspect-aim-cab.ps1`, `probe-provisioner-mutex.ps1`, `query-locks.ps1`, `relink-junctions.ps1`, `detach-project.ps1`, `clean-libdeps.ps1`, `config-rmw.ps1`, `projects-rmw.ps1`, `probe-migration.ps1` (`ProgramData`-only `OnDisk` staging), `warmup-vm-memory.ps1`, `browse-file.ps1`, and `refresh-explorer.ps1`. |

### Release Packaging & Plugin Distribution (`scripts/`, `.github/workflows/`, `Register-Plugin.ps1`)

- **`scripts/Build-ProvisionerRelease.ps1`**: Verifies version parity across `plugin.json`, `sidecars/manager/package.json`, and `provisioner/manifest-meta.json`, validates `provisioner/trusted-aim-releases.json`, flattens `shared/ps/SafeDelete.ps1` into `lib/SafeDelete.ps1`, and composes standalone or `-ExtraAssetsScript` releases (`CRB-Provisioner.zip`, `cached-ram-build-vX.Y.Z.zip`, `trusted-aim-releases.json`, and unified `SHA256SUMS.txt`).
- **`.github/workflows/ci.yml` & `.github/workflows/release.yml`**: Reusable `Antigravity-PluginCommon` `windows-latest` workflows enforcing `PSScriptAnalyzer`, `ESLint`, `Ruff`, doc hygiene, `-CiOnly` tests, and deterministic 3-asset release publishing.
- **`Register-Plugin.ps1`**: Uses `shared/ps/Mirror-PluginFiles.ps1` to copy the self-contained bundle (including `LICENSE` and runtime `shared/` files, excluding PNGs and High-IL scripts, syncing the 4 read-only files into `tools/lib-readonly/`), or links source in dev mode (`-LinkSource` / `-TestOnlyTrustSource`).

---

## 2. 3-Tier Read-Only Resolution, `-Switch=true` Trampolines & Immutable v1 Self-Update

### 3-Tier Read-Only Resolution (`provisionerCatalog.mjs` & `CRB_PS_ARGS_B64`)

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

`scanner.mjs` and `installer.mjs` forward the resolved install/lib/catalog paths via Base64 `CRB_PS_ARGS_B64` into `ps/detect-env.ps1` and `ps/inspect-aim-cab.ps1` (both keep 3-tier resolution as a standalone fallback). `detect-env.ps1` evaluates on-disk AIM Toolkit trust strictly against `authoritativeCatalog`, while `mergeEffectiveCatalog` merges `advisory-catalog.json` monotonically for UI discovery.

### `-Switch=true` `@p` Trampoline & Immutable v1 State Machine

- **Wire Format (`encodeProvisionerWireArgs`)**: `elevatedClient.mjs` submits `mode: 'ScriptText'`, `targetMeta: null`. Present `[switch]` parameters from an explicit allowlist are encoded as `-Switch=true` (absent switches omitted, preserving `$PSBoundParameters.ContainsKey('UninstallDriver')`); value arguments are emitted as `['-Key', 'Value']` pairs (rejecting `/^-.*:/` values so PowerShell 5.1 `-File` never splits tokens). Trampolines set `$ErrorActionPreference = 'Stop'`, `$global:LASTEXITCODE = 0`, parse `$args` via `^-([A-Za-z0-9]+)=(true|false)$` and `^-([A-Za-z0-9]+)$` into `$p = @{}`, invoke `& ... @p`, and `exit $LASTEXITCODE`.
- **`computeProvisionerSyncPlan` (5 Modes)**:
  1. `bootstrap`: `installedMeta === null` (takes precedence over `skip_teardown`, e.g., when an adopted disk taken over via **Manage Volume** is uninstalled before a provisioner is installed). Runs the ~110–150 line GitHub bootstrap trampoline targeting `v<sidecarVersion>` (plus optional `SelfUpdate`), or `<testTrustSourceDir>\Elevated-AimProvisioner.ps1 -Action InstallSelf ... -TestOnlyTrustSource` in dev test mode.
  2. `skip_teardown`: `installedMeta !== null && actionName === 'uninstall' && uninstallDriver === true`. Runs the routine trampoline without `SelfUpdate`, then removes `C:\Program Files\CachedRamBuild\`, `C:\ProgramData\CachedRamBuild\`, and `HKLM:\SOFTWARE\CachedRamBuild\TrustedAimDigests`.
  3. `self_update_required`: `installedMeta.protocol !== expectedProtocol || semver(installedMeta.version) < semver(sidecarVersion) || requiresCatalogSync`. Prepends `SelfUpdate -MaxProtocol <N> [-TargetTag v<S>]` (no `-BestEffort`).
  4. `self_update_optional`: Same major when `semver(advisoryLatestTag) > semver(installedMeta.releaseTag) || advisoryCatalog?.catalogVersion > installedMeta.catalogVersion`; higher major **only** when `advisoryCatalog?.schemaVersion === 1 && advisoryCatalog.catalogVersion > installedMeta.catalogVersion` (preventing infinite cross-major loops). Prepends `SelfUpdate -MaxProtocol <N> -BestEffort`.
  5. `up_to_date`: Routine ~6–7 line trampoline with no `SelfUpdate` call.

```mermaid
flowchart TD
    Trigger["User Triggers Elevated Action"]
    Plan{"computeProvisionerSyncPlan()"}
    Trigger --> Plan

    Plan -->|"bootstrap"| Boot["~110-150 line Bootstrap Trampoline\n(fetch v<sidecarVersion>, TLS 1.2+, SHA256SUMS.txt,\nTEMP -> InstallSelf + optional SelfUpdate)"]
    Plan -->|"skip_teardown"| Tear["Routine Trampoline (Skip Sync)\n-> @p splat -> UninstallAll -> Remove Program Files & ProgramData"]
    Plan -->|"up_to_date"| Direct["Routine Trampoline (~6-7 lines)\n-> @p splat -> Action"]
    Plan -->|"self_update_required / optional"| Routine["Routine Trampoline\n-> SelfUpdate -MaxProtocol N [-TargetTag vS] [-BestEffort]\n-> check LASTEXITCODE"]

    Routine --> Resolve["Resolve /releases/latest (5 s net-only timeout in -BestEffort;\nzero Add-Type calls; holds Provisioner-Active mutex)"]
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

- **Immutable v1 `SelfUpdate` Status Markers**: `STATUS=SYNC_UP_TO_DATE`, `STATUS=SYNC_OK`, `STATUS=SYNC_CATALOG_ONLY_OK`, `STATUS=SYNC_SKIPPED_OFFLINE` (exit `0` only with `-BestEffort`), `STATUS=SYNC_SKIPPED_INCOMPATIBLE_SCHEMA` (exit `0` with `-BestEffort`, non-zero when mandatory). Neither `SelfUpdate` nor `InstallSelf` exposes `-AllowDowngrade`.

---

## 3. Persistent Schemas (`DATA_DIR`, `C:\Program Files\CachedRamBuild\`, & `.rambuild-meta.json`)

Default `DATA_DIR`: `%ANTIGRAVITY_APP_DATA_DIR%\sidecar_data\cached-ram-build\manager\data` (fallback `$HOME\.gemini\antigravity\sidecar_data\cached-ram-build\manager\data`).

### `trusted-aim-releases.json` & `manifest-meta.json` (Provisioner SoT)

- `provisioner/manifest-meta.json` (UTF-8 no-BOM): `{ "protocol": 1, "version": "3.0.0", "releaseTag": "v3.0.0" }`.
- `provisioner/trusted-aim-releases.json` (UTF-8 no-BOM): `{ "schemaVersion": 1, "catalogVersion": 1, "defaultVersion": "20260420", "releases": { "<YYYYMMDD>": { "url": "...", "bytes": 2115314, "archiveSha256": "...", "installedFiles": { ... } } } }`.
  - Loaders attach `.version = <key>` in memory (`provisionerCatalog.mjs` normalizes `archiveSha256` lowercase; `AimTrust.ps1` normalizes `archiveSha256` uppercase; both normalize `installedFiles` keys lowercase and values uppercase).
  - `catalogVersion` is positive and non-decreasing (`>=`) across releases.

### `C:\Program Files\CachedRamBuild\provisioner.json` (Install-Time Manifest)

Generated strictly at install/update time (never tracked in git):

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
    "lib/AimSelfUpdate.ps1": "<UPPERCASE_SHA256>"
  }
}
```

### `advisory-catalog.json` (`DATA_DIR` Untrusted UI Discovery Cache)

Persisted as `{ checkedAt, latestTag, catalog }` with a 10-minute TTL from background `HEAD /releases/latest` (`redirect: 'manual'`, handling `302 -> .../releases` cleanly as `null`) and `GET trusted-aim-releases.json`. Used strictly for UI discovery (`mergeEffectiveCatalog` and `pluginUpdateAdvisory`); never trusted by `ps/detect-env.ps1` or High-IL actions without independent GitHub `SHA256SUMS.txt` verification.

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

Managed exclusively at High IL by `C:\Program Files\CachedRamBuild\Elevated-AimProvisioner.ps1` (`AimTrust.ps1`) and read read-only by `ps/detect-env.ps1` via `[Microsoft.Win32.RegistryView]::Registry64`, kept separate from `HKLM:\SOFTWARE\AIM-tk` so `config.exe` installs/upgrades cannot overwrite CRB trust state (removed on `UninstallAll -UninstallDriver:$true` alongside `C:\Program Files\CachedRamBuild\` and `C:\ProgramData\CachedRamBuild\`):

- **Root values**: `SchemaVersion` (`1`), `DisplayVersion`, `RecordedAtUtc`, `TrustSource` (`'pinned-install' | 'unpinned-install' | 'refreshed'`), `InstallerSha256`, and `ManifestSha256` (SHA-256 of UTF-8 no-BOM `\n`-joined `Ordinal`-sorted `<key>=<UPPERCASE_SHA256>` lines).
- **Subkey `Files\`**: `<entryKey> = <UPPERCASE_64HEX_SHA256>` for every `*.exe` and `*.dll` directly under `C:\Program Files\AIM Toolkit\` (lowercased filename) plus `driver:phdskmnt.sys` (`%SystemRoot%\System32\drivers\phdskmnt.sys`).

### State Snapshot (`prerequisites.aimToolkit`, `pluginUpdateAdvisory` & `migrationPlan`)

`main.mjs` (`assembleStateSnapshot`) exposes AIM Toolkit version, catalog-sync targeting, verified trust status under `prerequisites.aimToolkit`, `aclDrift`, and top-level `pluginUpdateAdvisory`:

```json
{
  "pluginUpdateAdvisory": {
    "available": false,
    "latestTag": null,
    "currentVersion": "3.0.0",
    "schemaCompatible": true
  },
  "prerequisites": {
    "aimToolkit": {
      "installed": true,
      "installedVersion": "20260420",
      "pinnedVersion": "20260420",
      "latestVersion": "20260420",
      "pinnedUpstreamMismatch": false,
      "updateTargetVersion": null,
      "updateTargetPinned": false,
      "updateRequiresCatalogSync": false,
      "updateAvailable": false,
      "phdskmntStatus": "Running",
      "rebootPending": false,
      "trust": {
        "status": "verified",
        "installedVersion": "20260420",
        "recordedVersion": "20260420",
        "recordedAtUtc": "2026-12-26T00:00:00Z",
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
  }
}
```

- **`pinnedUpstreamMismatch`**: `true` when `aimLatest.version === pinnedVersion` and SourceForge's file size or `archiveSha256` differs from the catalog entry.
- **`updateTargetVersion` / `updateTargetPinned` / `updateRequiresCatalogSync`**: targets `pinnedVersion` (`updateTargetPinned: true`) when `installedVersion < pinnedVersion`, or `latestVersion` (`updateTargetPinned: false`) when `latestVersion > installedVersion >= pinnedVersion`; sets `updateRequiresCatalogSync: true` when the target exists only in `advisoryCatalog`.
- **`trust.status`**: `'not_installed' | 'verified' | 'unrecorded' | 'drifted' | 'signature_invalid'`.
- **`trust.changedFiles`**: array of `{ name, kind: 'added' | 'removed' | 'modified', recordedSha256, actualSha256 }`.
- **4 `detect-env.ps1` trust fields**: `installedFiles` (live ordered SHA-256 map), `pinnedMatch` (exact match against any listed release in `authoritativeCatalog`), `pinnedVersionMismatch` (version matches a listed release but file hashes differ), and `needsHklmSeed` (`true` when `verified` via exact catalog match before HKLM seeding).
- **`migrationPlan` (`POST /api/migration-plan` / `409` `MIGRATION_CONFIRM_REQUIRED`)**: `{ userDataBytes, hasUserData, neededMB, directMoveNeededMB, estimatedWriteMB, freeCommitMB, totalPhysMB, vmDynamicMemoryEnabled, maxMemoryMB, potentialHeadroomMB, tempRamDriveLetter, fitsInNewSize, inRamEligible, inRamReason, needsVmWarmup, directMoveEligible, onDisk: { eligible, stagingBase, stagingDrive, freeBytes, estimatedWriteMB, reason } }`.

### `projects.json` & `.rambuild-meta.json`

`projects.json` (`schemaVersion: 1`) maps `projectKey` -> `{ projectKey, kind, name, worktreeId, sourcePath, gitCommonDir, ramRoot, historicalRamRoots, junctionedDirs, stack, lastSeenAt }`. Each RAMDisk build directory also stores `<RamRoot>\builds\<projectKey>\.rambuild-meta.json` (`{ projectKey, kind, name, worktreeId, sourcePath, gitCommonDir, stack, lastBuildAt }`) atomically so adoption discovery and collision detection work even with an empty `projects.json`.

---

## 4. Volume Lifecycle State Machine & In-Place Operations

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

### In-Place Volume Edits, Migration & UX Enhancements

- **Tier 1 `MoveRootSubfolder` (0 UAC)**: When `build.rootSubfolder` changes on an active disk, `actions/settings.mjs` validates non-overlapping paths, renames managed subdirectories (`builds`, `cache`, `temp`, `plugins`) on the same NTFS volume with reverse rollback on error, relinks all junctions (`ps/relink-junctions.ps1`), and updates `config.json`.
- **Tier 2 `SetVolumeLabel` & `MoveDriveLetter`**:
  - Label-only edits run `SetVolumeLabel` (signed-only `aim_ll.exe` check + `Set-Volume` + registry label sync) without dismounting or wiping data.
  - Unlocked drive-letter-only edits run `MoveDriveLetter`: mounts the new drive (using internal `-SkipPreMountChecks` and `-SuppressStatusLine` after pre-flight checks), mirrors user data (excluding `<TempRelPath>`), dismounts the old drive, refreshes Explorer, and relinks junctions. On `REBOOT_REQUIRED` during new-drive mount, the old drive stays mounted untouched and `pendingPostRebootMount.previousDriveLetter` is persisted; on mirror or dismount failure, the new drive is rolled back.
- **Data-Preserving `Rebuild` (`TempRamDisk` / Smart `OnDisk`) & Lock Fallback**:
  - `ps/probe-migration.ps1` inspects volume user data (excluding `<TempRelPath>`), virtual commit headroom, Hyper-V Dynamic Memory (`maxMemoryMB`), spare drive letters, and persistent local disk staging eligibility.
  - `TempRamDisk` mounts a temporary dynamic RAMDisk (`CRB_STAGE`), warms Hyper-V memory via `ps/warmup-vm-memory.ps1` if needed, mirrors data in RAM (zero SSD wear), rebuilds the target volume, restores data, and dismounts `CRB_STAGE`. Smart `OnDisk` stages into an `icacls`-hardened run directory when in-RAM staging is ineligible (e.g., driver upgrade or insufficient commit). `<RamRoot>\temp\` is always excluded and wiped.
  - When a drive-letter move has active locks, the UI routes it through the lock-aware Rebuild confirmation modal (`#rebuild-modal`).
- **Single-Click Orphan Delete**: Active builds and plugin consumers require 2-click `1.5 s` confirmation via `TwoClickArmController` to delete; unlocked `Orphan` builds delete in a single click alongside bulk **Prune Orphans**.
- **Zero-Reboot Active `Update AIM`**: Active managed **Update AIM** routes through `#rebuild-modal` with Smart `OnDisk` staging (`C:\ProgramData\CachedRamBuild\staging`) and an optional **Dismount other AIM virtual disks** toggle (`dismountOtherAimDisks`). When `Test-AimDriverBinaryChanged` is false and zero other AIM units/`RamDyn.exe` remain, upgrade completes without reboot; if other AIM disks stay mounted, upgrade runs in-place and transitions to `reboot_required`.
- **Local Picker, Conditional `Latest` & 2-Click Trust Confirm**: `POST /api/browse-aim-installer` opens a native STA file picker (`ps/browse-file.ps1`) with UNC rejection; the source dropdown shows `Latest` only when `latestVersion !== pinnedVersion` or `pinnedUpstreamMismatch` is true; trust confirmation uses a 2-click receding confirm button (`#btn-confirm-aim-trust`).

---

## 5. Project Keying & Worktree Collision Disambiguation

1. **Uniform Depth-2 Keys**: Linked Git worktree -> `<safeRepo>\<safeWtId>` (`git-worktree`); standard Git clone -> `_projects\<safeRepo>-<sha256_8(projectRoot)>` (`git-repo`); non-Git folder -> `_projects\<safeFolder>-<sha256_8(projectRoot)>` (`folder`).
2. **Collision Detection (`Resolve-WorktreeProjectKey`)**: Checks `projects.json` first for a sticky disambiguated entry `<safeRepo>\<safeWtId>-*` matching `sourcePath` and `gitCommonDir`. Otherwise checks `projects.json` and `.rambuild-meta.json` for conflicting `sourcePath`/`gitCommonDir`, keying collisions deterministically as `<safeRepo>\<safeWtId>-<sha256_8(gitCommonDir + '|' + projectRoot)>`.
3. **Per-Invocation Git Cache**: `Get-ProjectGitConfigBuildDirs` and `Get-ProjectBuildDirs` cache discovered directory lists on `$ProjectContext` to avoid redundant `git` spawns.

---

## 6. Concurrency, Locking & Startup Reconciliation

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
| `Global\Antigravity-CRB-Provisioner-Active` | Held by High-IL `Elevated-AimProvisioner.ps1` (including across `SelfUpdate` -> child `InstallSelf`; grants `SYNCHRONIZE` to `-UserSid`; falls back to `Local\` in non-Session-0 tests) so `ps/probe-provisioner-mutex.ps1` detects active elevated jobs across sidecar restarts. |
| `Global\Antigravity-CRB-Provisioner-Install` | Held by child `InstallSelf` to serialize `C:\Program Files\CachedRamBuild\` swaps (isolated/skipped under `-TestOnlyTrustSource`; probed alongside `Active` by `ps/probe-provisioner-mutex.ps1`). |

### Store Queues, `withPendingJob()` & Startup Reconciliation

- **Serialized Queues (`config.mjs`)**: `updateConfigAtomic` and `updateProjectsAtomic` serialize writes in-process and re-read fresh disk state via cross-process mutex.
- **Unified `withPendingJob()`**: (1) Atomically publishes `pendingJob` to `config.json` first; (2) prunes dead locks and checks live locks for `scope` (`volume`, `builds`, `orphans`, `project`, `plugin`); (3) rolls back cleanly on conflict or error (HTTP `409`).
- **Startup Reconciliation (`reconcilePendingJobOnStartup`)**: Probes both `Antigravity-CRB-Provisioner-Active` and `Antigravity-CRB-Provisioner-Install` (treating `AbandonedMutexException` as exited). While held, `pendingJob` stays active and a `400 ms` poll surfaces `"Resuming monitoring of active elevated operation…"` until completion.

---

## 7. Atomic Versioned `pio-libdeps` Pool & Lazy GC

- **Layout (`<RamRoot>\cache\deps\pio-libdeps\<safePoolProject>\`)**: Immutable `<depsHash>-g<yyyyMMddHHmmss>-<rand4>\` generations (marked `.ready` after `pio pkg install` exits `0`) plus atomic `<depsHash>.active.json` pointer (`{ generationDir, depsHash, updatedAt }`). Legacy `<depsHash>\.ready` remains supported.
- **Fingerprinting (`Get-PioDepsFingerprint`)**: Runs `pio project config --json-output` with `-SeparateStreams` so stderr never corrupts JSON, and hashes `env:*` dependencies, `lib/*/library.{json,properties}`, and `extra_configs` using `.depshash-cache.json`.
- **Safe `-RefreshDeps` & Lazy GC**: `-RefreshDeps` populates a new generation and flips `<depsHash>.active.json` for the calling project without breaking sibling worktrees. `Invoke-PioLibDepsPoolGc` deletes unreferenced generations after checking active pointers, `projects.json`, live `.pio\libdeps` junctions, and `.build-locks\`. `-IsolatedDeps` unlinks pooled junctions.

---

## 8. Loopback IPC, Long-Polling & Modular Side Pane UI

- **Loopback `/ipc/notify` (`ipc.mjs`)**: Binds `127.0.0.1:0` with a 256-bit bearer token in `DATA_DIR\runtime.json`, checks auth via `timingSafeEqual`, caps bodies at `256 KiB`, accepts `build-start`, `build-end`, `shell-start`, `shell-end`, `plugin-lock-change`, and `projects-change`, bumps `stateSeq`, and coalesces scans (`150 ms` debounce).
- **Cursor Long-Polling & Hydration (`uiApi.mjs`, `ui/*.js`)**:
  - `GET /` injects `#crb-initial-state` JSON before the 6 `UI_SCRIPTS` tags (`?v=<mtime>` cache-busted; `GET /app.js` retired).
  - `POST /api/stream` waits up to `15000 ms` (`MAX_STREAM_WAIT_MS`) on `sinceSeq` and wakes on `bumpSeq()`.
  - `ui/render.js` drops out-of-order snapshots (`snap.seq < ui.seq`); `ui/settings.js` preserves `ui.dirtyFields` / `ui.draftValues` across stream refreshes; `ui/dock.js` routes all floating feedback and action locking through `#floating-dock`.
- **Plugin Major-Version Banner (`#plugin-update-banner`)**: Placed inside `#main-scroll` directly before `#view-dormant`, driven by `pluginUpdateAdvisory` (compatible notice vs. escalated incompatible-schema warning; zero extra Settings update buttons).
- **Floating Dock Stacking & `#dock-job-popover` State Machine (`index.html`, `ui/dock.js`)**:
  - `#floating-dock` stacks `#rebuild-modal` -> `#aim-trust-modal` -> `#dock-job-popover` -> `#settings-sticky-footer` (scrollable modals above the dock footer).
  - `#dock-job-popover` supports 5 modes: **Running** (`role="status"`, 5-line `.job-log`, surfacing `STATUS=SYNC_*` piggyback lines), **Awaiting Confirmation** (`status: 'awaiting'`, `Action Required` badge — preserved across `syncJobProgressView` while `#aim-trust-modal` or `#rebuild-modal` is open), **Completed** (`5000 ms` hover/focus-paused auto-close bar), **Failed with Log** (`role="alert"`, persistent on Settings apply errors), and **Compact Notice / Standalone Error** (`3600 ms` success / `5000 ms` error).
- **Dashboard & Confirmations (`ui/render.js`, `ui/events.js`)**:
  - Usage bar segments use `lstat` (`getDirBytesNoFollow`) without double-counting junctions.
  - Unlocked `Orphan` builds delete on single click; active builds, plugin consumers, **Clear Caches**, **Clear Deps**, **Remove**, and `#btn-confirm-aim-trust` use a zero-shift 2-click `1.5 s` receding confirm button (`250 ms` anti-double-click guard).
- **AIM Toolkit Source & Trust UI (`ui/modals.js`, `ui/render.js`, `actions/trustPreflight.mjs`)**:
  - Dormant Advanced `<select id="inst-aim-source">` exposes 2 static options (`pinned` hydrated dynamically from `aim.pinnedVersion` — never hardcoded `'20260420'` — and `local` `.zip`/`.cab` with native `Browse…` button) plus a conditional `latest` option shown only when `latestVersion !== pinnedVersion` or `pinnedUpstreamMismatch` is true.
  - Settings **Update AIM** offers 1-click updates when `updateTargetPinned === true` and requires `#set-update-confirm-unpinned` when updating past the verified catalog target; on active managed volumes, it opens `#rebuild-modal` (`update-aim` mode) with `OnDisk` staging and `dismountOtherAimDisks`.
  - Unrecorded installs matching any verified release in `authoritativeCatalog` auto-seed silently; mismatches run an on-demand SourceForge spot-fetch (`ps/inspect-aim-cab.ps1`) and open `#aim-trust-modal` with radio resolution cards (`#aim-trust-options`), affected-disk warnings (`#aim-trust-disks-warning`), conditional Force Dismount, and 2-click confirm (`#btn-confirm-aim-trust`). `signature_invalid` never offers a trust override.
