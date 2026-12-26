# Antigravity Cached RAM Build (`cached-ram-build`)

A generalized, policy-agnostic **Google Antigravity Sidecar Plugin** that provisions and manages a dynamic NTFS RAMDisk on Windows (via **AIM Toolkit** + **`Antigravity-ElevatedExecution`**) and accelerates C/C++, PlatformIO, CMake, Cargo/Rust, Meson, and Python/`uv` builds with NTFS build-directory junctions, pooled `ccache`, versioned PlatformIO `lib_deps` pooling, and automatic Hyper-V Dynamic Memory warm-up.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/panel-dark.png">
    <source media="(prefers-color-scheme: light)" srcset="assets/panel-light.png">
    <img alt="Cached RAM Build Auxiliary Side Pane — Active Dashboard and Settings" src="assets/panel-dark.png" width="820">
  </picture>
  <br>
  <em>Cached RAM Build Auxiliary Side Pane — Active Dashboard (left) and Settings (right)</em>
</p>

---

## Quick Start

1. **Register the plugin** (non-elevated): `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Register-Plugin.ps1`
2. **Open the side panel** in Antigravity: `[Cached RAM Build](sidecar://cached-ram-build/manager/)`
3. **Adopt or provision**: Adopt an existing AIM virtual disk (0 UAC, 0 wipes) or click **Install & Mount** (single `elevated-exec` UAC cycle).
4. **Run an accelerated build**: `& "$HOME\.gemini\config\plugins\cached-ram-build\tools\Invoke-CachedBuild.ps1" -- pio run`
5. **Inspect status anytime** (read-only): `& "$HOME\.gemini\config\plugins\cached-ram-build\tools\Manage-BuildRamDisk.ps1"`

---

## Architecture & Lifecycle

```mermaid
flowchart LR
    CLI["CLI Wrappers\n(Invoke-CachedBuild / Enter-BuildEnv / Manage-BuildRamDisk)"]
    Mgr["Sidecar Manager (ESM)\n(sidecars/manager/main.mjs + ps/*.ps1)"]
    UI["Auxiliary Side Pane UI\n(Dormant, Active, Unmounted, Reboot, Settings)"]
    Elev["elevated-exec/broker\n(Click-1 + Windows UAC + High-IL Runner)"]
    Prov["C:\\Program Files\\CachedRamBuild\\\nElevated-AimProvisioner.ps1\n(Admin-Protected High-IL Provisioner)"]
    RAM["RAMDisk (<Drive>:\\[<RootSubfolder>\\])"]

    CLI -- "config.json / projects.json + POST /ipc/notify" --> Mgr
    CLI -- "NTFS Junctions + Env Overrides + Build Mutex" --> RAM
    Mgr <-- "window.sidecar.fetch + POST /api/stream" --> UI
    Mgr -- "POST /ipc/requests (ScriptText + Bearer + SSE)" --> Elev
    Elev -- "Click-1 + UAC" --> Prov
    Prov -- "Session-0 AIMtkRD Mount & Format" --> RAM
```

- **Dormant by Default**: Registering `cached-ram-build` makes zero disk, service, or system registry changes; `Invoke-CachedBuild.ps1` passes through cleanly to standard SSD builds.
- **Zero-UAC Adoption**: Automatically detects pre-existing AIM virtual disks and lets you adopt them with 0 UAC prompts and 0 wipes, preserving unrelated directories via customizable `rootSubfolder`.
- **Admin-Protected Provisioner & Automatic Bootstrap**: On first elevated action (or self-heal), CRB's ~110–150 line GitHub bootstrapper fetches `v<sidecarVersion>` from `Adam5Wu/Antigravity-CachedRAMBuild` over locked-down HTTPS, verifies `SHA256SUMS.txt`, and installs the modular `provisioner/` into admin-only `C:\Program Files\CachedRamBuild\` (`1` UAC prompt total). Subsequent operations invoke `C:\Program Files\CachedRamBuild\Elevated-AimProvisioner.ps1` via a ~6–7 line `@p` trampoline with autonomous silent `SelfUpdate` (no extra Settings buttons).
- **Single-SoT Multi-Version Catalog (`trusted-aim-releases.json`)**: Replaces duplicated hardcoded version constants with a normalized multi-version catalog (defaulting to verified AIM Toolkit `20260420`, with explicit Dormant Advanced opt-in for `Latest SourceForge` or local `.zip`/`.cab`). Unconditional Authenticode checks and High-IL `HKLM` digests still guard every binary, and `#plugin-update-banner` notifies you when a newer major CRB release is published.
- **3-Tier Settings Smart Diff**: Routes edits cleanly by impact:

| Tier | Triggered Edits | Elevation & Data Impact |
|---|---|---|
| **Tier 1 — Instant** | Build/cache/warmup settings, `rootSubfolder` rename | 0 UAC, 0 wipe; `MoveRootSubfolder` renames managed subdirs on-volume with reverse rollback and relinks junctions. |
| **Tier 2 — Elevated In-Place** | `SetVolumeLabel`, `MoveDriveLetter` (unlocked), `SetDefenderExclusion` | Single UAC, 0 wipe; `MoveDriveLetter` mirrors data to the new drive before dismounting the old drive (preserving `REBOOT_REQUIRED` safety). |
| **Tier 3 — Rebuild / Upgrade** | Size, dynamic/static, block size, locked drive-letter fallback, active `Update AIM` | Single UAC with confirmation modal; supports data-preserving `TempRamDisk` (zero SSD wear) or Smart `OnDisk` staging and automatic junction relinking. |

See [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) for schemas, state machine, concurrency/locking internals, versioned `pio-libdeps` pooling, and Side Pane UI details, and [`docs/SECURITY.md`](docs/SECURITY.md) for the trust boundary and threat model.

---

## Prerequisites

- **Windows 10 / 11 (x64 or arm64)** with **Windows PowerShell 5.1**
- **Google Antigravity** (provides `agy-node.cmd` and `sidecar_sdk`)
- **`Antigravity-ElevatedExecution` (`elevated-exec`)** installed and running (required only for installing, modifying, mounting, or unmounting `managed` AIM volumes; not required for `adopted` disks or dormant builds)

---

## Installation & Registration

Run `Register-Plugin.ps1` from a repository checkout:

```powershell
# Self-contained install into $HOME\.gemini\config\plugins\cached-ram-build
.\Register-Plugin.ps1

# Active development install (links sidecars/manager/main.mjs, prunes stale copied sidecar files, and junctions tools/ + shared/)
.\Register-Plugin.ps1 -LinkSource

# Active development with isolated test provisioner (targets %LOCALAPPDATA%\CachedRamBuild-Test\; never touches Program Files)
.\Register-Plugin.ps1 -LinkSource -TestOnlyTrustSource
```

`Register-Plugin.ps1` dynamically mirrors `tools\` (including `tools\lib\`), `sidecars\manager\` (including `actions\`, `ps\`, `ui\`), `assets\` (excluding PNG screenshots), `shared\` runtime helpers, `skills\cached-ram-build\`, `LICENSE`, and `docs\`, pruning stale destination files via `shared/ps/Mirror-PluginFiles.ps1`. In copy mode, it bundles only the 4 read-only fallback files (`AimReadOnlyCommon.ps1`, `AimDiscovery.ps1`, `AimTrust.ps1`, `trusted-aim-releases.json`) into `tools\lib-readonly\` and excludes all High-IL scripts from the installed plugin directory. Outside `$HOME\.gemini\config\plugins\`, it refuses to modify or prune non-empty directories unless they already contain a `cached-ram-build` `plugin.json` or `-Force` is passed.

### Air-Gapped / Manual Provisioner Install

If automatic GitHub Release bootstrap is unavailable (offline/air-gapped host or pre-release validation):

1. Download `CRB-Provisioner.zip` and `SHA256SUMS.txt` from the matching `vX.Y.Z` GitHub Release (or build locally with `.\scripts\Build-ProvisionerRelease.ps1`).
2. Verify the archive digest against `SHA256SUMS.txt` (`Get-FileHash -Algorithm SHA256 .\CRB-Provisioner.zip`) and extract `CRB-Provisioner.zip` (e.g., under `%USERPROFILE%\Downloads\CRB-Provisioner`).
3. From an **elevated Administrator** PowerShell window, run:
   ```powershell
   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Elevated-AimProvisioner.ps1 -Action InstallSelf -InstallDir 'C:\Program Files\CachedRamBuild'
   ```
   *(Browser-downloaded zips carry a `:Zone.Identifier` Mark-of-the-Web stream. `InstallSelf` safely exempts `:Zone.Identifier` on the staging input while rejecting any other unexpected ADS, and copies only raw `$DATA` bytes into protected `C:\Program Files\CachedRamBuild\` so subsequent High-IL runs pass strict ADS/ACL self-checks offline.)*

---

## Auxiliary Side Pane UI

Open `[Cached RAM Build](sidecar://cached-ram-build/manager/)` in Antigravity:

| View / Flow | Key Capabilities |
|---|---|
| **Dormant / Adoption** | Prerequisites strip (`elevated-exec`, `AIM Toolkit`, `ccache`), detected disk adoption card, paired volume/cache inputs, and live phased progress log. |
| **Installer Source Picker** | Advanced selector defaults to the catalog's verified release (initially `v20260420`); shows `Latest` conditionally when upstream differs or changed, or `Local .zip/.cab` with native `Browse…` picker. |
| **Active Dashboard** | `lstat` usage bar, live `ccache` hit-rate/size stats, Active Builds (`Building…`, `Shell Open`, `Orphan`), Plugin Consumers (`In Use`), and 2-click **Clear Caches**. |
| **Build & Orphan Cleanup** | Unlocked `Orphan` builds delete in a single click (and bulk **Prune Orphans**); active builds and plugin data use a 2-click `1.5 s` confirmation button. |
| **Settings & Migration** | 3-tier smart diff with sticky action dock, data-preserving Rebuild modal (`TempRamDisk` / Smart `OnDisk` staging), and 2-click **Clear Deps (`pio-libdeps`)** / **Remove**. |
| **Active AIM Update** | Zero-reboot active `Update AIM` routes through the upgrade confirmation modal with `OnDisk` staging and an optional **Dismount other AIM virtual disks** toggle. |
| **Trust, Sync & Banners** | Unified trust-resolution modal with 2-click confirmation on drift/unrecorded/unavailable states (auto-seeding verified catalog matches), `#plugin-update-banner` on newer major CRB releases, and **Finish Mount After Reboot** recovery. |

---

## CLI Flag Reference

All CLI scripts live under `<plugin-root>\tools\` (default `$HOME\.gemini\config\plugins\cached-ram-build\tools\`). Projects are keyed uniformly at depth 2: linked Git worktrees use `<safeRepo>\<safeWtId>` (`<safeRepo>\<safeWtId>-<hash8>` on collisions), standard Git clones use `_projects\<safeRepo>-<hash8>`, and non-Git folders use `_projects\<safeFolder>-<hash8>`.

| Script | Flag | Type / Default | Description |
|---|---|---|---|
| `tools\Invoke-CachedBuild.ps1` | `-ProjectPath` *(alias `-WorktreePath`)* | `string` (`""` = CWD) | Target project directory (Git worktree, Git clone, or folder). |
| | `-BuildDirs` | `string[]` (`@()`) | Additional relative build directories to junction onto RAMDisk (beyond auto-detected stack dirs, `.git/config` `rambuild.buildDir`/`worktree.buildDir`, and `extraDefaultBuildDirs`). |
| | `-AllowSsdFallback` | `switch` | Allows SSD build execution when RAMDisk is configured active but currently `unmounted`, `reboot_required`, `provisioning`, or `rebuilding`. |
| | `-NoCache` | `switch` | Disables compiler caches (`CCACHE_DISABLE=1`, suppresses `RUSTC_WRAPPER`/`SCCACHE_DIR`, skips `pio_build_cache.py`) across active, dormant, and SSD-fallback modes. |
| | `-RefreshDeps` | `switch` | Populates a fresh versioned `pio-libdeps` generation (`<depsHash>-g*`) and atomically updates `<depsHash>.active.json` without disrupting sibling worktree builds. |
| | `-IsolatedDeps` | `switch` | Bypasses shared `pio-libdeps` pooling and unlinks any live pooled `.pio\libdeps\<env>\<lib>` junctions for this project. |
| | `-Stats` | `switch` | Always prints the `[ccache]` hit/miss/size summary line after the build even when `total == 0`. |
| | `-SkipMemWarmup` | `switch` | Skips Hyper-V Dynamic Memory warm-up for this invocation. |
| | `-MemWarmupTriggerMB` | `Nullable[int]` (`$null`) | Overrides `build.vmWarmupTriggerMB` (minimum free commit floor before warm-up triggers). |
| | `-MemWarmupTargetMB` | `Nullable[int]` (`$null`) | Overrides `build.vmWarmupTargetMB` (commit target during Hyper-V balloon warm-up). |
| | `-RamDiskRoot` | `string` (`""`) | Explicit RAMDisk root override (bypasses `config.json` active/dormant lookup for this run). |
| | `-BuildLockTimeoutSec` | `int` (`600`) | Seconds to wait on the per-project build serialization mutex (`0` = fail fast, `< 0` = wait indefinitely). |
| | `-- <Command>` | `string[]` | Command and arguments to execute inside the build environment (supports MSVCRT-safe forwarding for embedded quotes and empty args). |
| `tools\Enter-BuildEnv.ps1` | *(must dot-source `.`)* | — | Enters an isolated interactive build shell (`Exit-BuildEnv`, `Invoke-VmMemoryWarmup`, `[RAM:<displayId>]` prompt) without leaking `StrictMode` or helpers. Holds the build mutex only during setup so nested builds work without deadlock. |
| | `-ProjectPath` *(alias `-WorktreePath`)* | `string` (`""` = CWD) | Target project directory. |
| | `-BuildDirs` | `string[]` (`@()`) | Additional relative build directories to junction onto RAMDisk. |
| | `-AllowSsdFallback` | `switch` | Allows entering an SSD-fallback shell when active RAMDisk is unavailable. |
| | `-NoCache` | `switch` | Sets `CCACHE_DISABLE=1` and suppresses `RUSTC_WRAPPER`/`SCCACHE_DIR`. |
| | `-RefreshDeps` | `switch` | Refreshes versioned `pio-libdeps` pool on shell entry. |
| | `-IsolatedDeps` | `switch` | Unlinks pooled `pio-libdeps` junctions for this project. |
| | `-RamDiskRoot` | `string` (`""`) | Explicit RAMDisk root override. |
| | `-BuildLockTimeoutSec` | `int` (`600`) | Seconds to wait on the per-project build serialization mutex during setup. |
| `tools\Manage-BuildRamDisk.ps1` | *(default, no action switches)* | — | Strictly read-only status report (RAMDisk mount/space, usage breakdown, junction health, live `.build-locks\`, and orphans). |
| | `-Attach` | `switch` | Attaches missing RAMDisk build junctions and heals dangling ones for discovered projects. |
| | `-Migrate` | `switch` | Combined with `-Attach`: moves existing non-empty SSD build directories onto the active RAMDisk before linking. |
| | `-Prune` | `switch` | Removes unlocked orphaned `<RamRoot>\builds\<lvl1>\<lvl2>` trees and runs unreferenced `pio-libdeps` pool GC. |
| | `-Detach` | `switch` | Unlinks RAMDisk junctions and removes `!! Manual Build Readme !!.md` (works in dormant/unmounted states; blocked by live locks). |
| | `-ProjectPath` *(alias `-WorktreePath`)* | `string` (`""`) | Scopes `-Attach`, `-Detach`, or status inspection to a single project. |
| | `-BuildDirs` | `string[]` (`@()`) | Additional relative build directories to consider during status/attach/detach. |
| | `-RamDiskRoot` | `string` (`""`) | Explicit RAMDisk root override. |
| | `-SearchRoots` *(alias `-CentralRoot`)* | `string[]` (`@()`) | Additional parent directories to scan for Git repositories/worktrees during discovery. |
| | `-PassThru` | `switch` | Emits the structured `[pscustomobject]` result to the pipeline (suppressed by default to avoid noisy dual console output). |
| `Register-Plugin.ps1` | `-PluginRoot` *(alias `-PluginDir`)* | `string` (`$HOME\.gemini\config\plugins\cached-ram-build`) | Target Antigravity plugin installation directory (guarded against overwriting non-CRB non-empty directories). |
| | `-LinkSource` | `switch` | Development mode: points `sidecar.json` at repo `main.mjs`, prunes stale copied sidecar files, and creates an NTFS junction for `tools\`. |
| | `-TestOnlyTrustSource` | `switch` | Development-only (requires `-LinkSource` and non-self `-PluginRoot`): wires `--test-trust-source-dir` and `--test-provisioner-install-dir` (`%LOCALAPPDATA%\CachedRamBuild-Test`) so test provisioner runs bypass `%ProgramFiles%` with a loud `[TEST-ONLY UNTRUSTED SOURCE]` Click-1 banner. |
| | `-InstallAgentToolingShims` | `switch` | Installs guarded `Invoke-ProjectBuild.ps1` / `Enter-BuildEnv.ps1` forwarding shims into `-AgentToolingDir`. |
| | `-AgentToolingDir` | `string` (`$HOME\Documents\AgentTooling`) | Target directory for `AgentTooling` forwarding shims. |
| | `-Force` | `switch` | Overrides `-PluginRoot` safety guard and unrelated-script shim overwrite guard. |

---

## Locking, Concurrency & External Consumer Contracts

- **`.build-locks\` & `plugins\*\.locks\`**: Process locks (`<pid>-<startFt>-<kind>-<nonce8>.json` / `<pid>-<startFt>.json`) guard active builds and plugins from destructive actions.
- **Per-Project Build Serialization**: `Invoke-CachedBuild.ps1` holds `Local\Antigravity-CRB-Build-<hash16>` across builds; `Enter-BuildEnv.ps1` holds it only during setup for nested builds.
- **Win32 `GetProcessTimes` Liveness**: `CrbNativeProc` and `ps/query-locks.ps1` verify 64-bit UTC `FILETIME`, fail closed (`Unverified`) on `ERROR_ACCESS_DENIED`, and never prune on read.
- **Data Consumers (e.g., `Antigravity-ESPRemoteSerial`)**: Read `config.json`, write `.locks\` first, re-read `config.json` (check-after-publish), and `POST /ipc/notify` (`plugin-lock-change`).
- **Tooling Consumers (e.g., `AgentTooling`)**: Dot-source `$HOME\.gemini\config\plugins\cached-ram-build\tools\_RamBuildCommon.ps1` (facade over `tools\lib\*.ps1`).

---

## Programmatic Tests

Run the parallelized non-elevated verification suite from the repository root:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-ProgrammaticChecks.ps1
```

| Runner Flag | Purpose |
|---|---|
| `-Only <name[]>` | Run only named suites (e.g. `EncodingAndSyntax,SidecarUi,ProvisionerContract`). |
| `-MaxParallel <int>` | Cap concurrent worker suites (`0` = auto-tuned to CPU/drive quota). |
| `-Sequential` (`-Serial`) | Run suites sequentially (`MaxParallel = 1`) for isolated debugging. |
| `-JsonReport <path>` | Write machine-readable slowest-first suite timings and budget status JSON. |
| `-CiOnly` | Run only host-independent suites (excludes `sidecar_sdk` and sibling-repo suites on CI runners). |
| `-QuietPass` | Suppress per-suite detail logs on passing suites (always prints on failures). |
| `-FailFast` | Abort scheduling remaining suites immediately after the first failure. |
| `-SkipCrossPlugin` | Skip optional `CrossPluginSynergy` integration suite. |

> **Note on Transient Test Artifacts**: `Run-ProgrammaticChecks.ps1` is strictly non-elevated and **never modifies live `R:\`, system registry keys, or live Antigravity plugin registrations**. Suites create temporary `subst` drives, NTFS junctions, and throwaway Git worktrees/test keys inside `%TEMP%` and clean them up on exit. Optional sibling-repo suites (`CrossPluginSynergy`, `AgentToolingWorkflow`) emit `[SKIP]` cleanly when sibling repos are absent.

---

## Uninstallation / Removal

1. **Unmount & Remove RAMDisk / Driver (if managed)**:
   - Open `[Cached RAM Build](sidecar://cached-ram-build/manager/)` -> **Settings** -> **Remove RAMDisk** (optionally check **Also silently uninstall AIM Toolkit driver** — which also cleanly removes `C:\Program Files\CachedRamBuild\`, `C:\ProgramData\CachedRamBuild\`, and `HKLM:\SOFTWARE\CachedRamBuild\TrustedAimDigests`), or **Disconnect** if `adopted` / `reboot_required`.
   - Alternatively, detach project junctions from any project via `Manage-BuildRamDisk.ps1 -Detach`.
2. **Remove Plugin Bundle & Data**:
   ```powershell
   # Remove registered plugin directory (default location)
   Remove-Item -LiteralPath "$HOME\.gemini\config\plugins\cached-ram-build" -Recurse -Force -ErrorAction SilentlyContinue

   # Optional: remove persisted sidecar config, projects registry, and cached portable tools
   $appData = if ($env:ANTIGRAVITY_APP_DATA_DIR) { $env:ANTIGRAVITY_APP_DATA_DIR } else { "$HOME\.gemini\antigravity" }
   Remove-Item -LiteralPath (Join-Path $appData "sidecar_data\cached-ram-build") -Recurse -Force -ErrorAction SilentlyContinue
   ```

---

## Troubleshooting

- **Missing `elevated-exec`**: Install/start `Antigravity-ElevatedExecution` and open `[Elevated Execution](sidecar://elevated-exec/broker/)` to verify its High-IL runner is installed.
- **First-run bootstrap fails offline or before release tag exists**: When `C:\Program Files\CachedRamBuild\` is not yet installed, the bootstrapper needs HTTPS access to `github.com` for `v<sidecarVersion>` (or pre-release `CRB-Provisioner.zip`). Restore connectivity and retry, or install `C:\Program Files\CachedRamBuild\` manually via **Air-Gapped / Manual Provisioner Install** above (or `-Action InstallSelf -LocalSourcePath <zip>`).
- **Active build fails with `RAMDisk state is 'unmounted'`**: Open `[Cached RAM Build](sidecar://cached-ram-build/manager/)` to click **Remount** (or **Finish Mount After Reboot**), or authorize `-AllowSsdFallback`.
- **Operation blocked by a lock**: Close the active `Invoke-CachedBuild.ps1` build, run `Exit-BuildEnv` in any open build shell, or stop the holding plugin consumer shown in **Plugin Consumers**.
- **Elevation denied (`1223`)**: User declined Click-1 or Windows UAC; sidecar preserves existing junctions and rolls back `pendingJob` cleanly.

---

## Repository Layout

```text
Antigravity-CachedRAMBuild/
├── plugin.json, LICENSE, README.md, CHANGELOG.md
├── Register-Plugin.ps1            # Dynamic plugin bundler via shared/ps/Mirror-PluginFiles.ps1, tools/lib-readonly/ sync, -LinkSource & -TestOnlyTrustSource
├── .github/workflows/             # Shared CI and release workflows (ci.yml, release.yml)
├── assets/                        # Plugin logo and Dark/Light Side Pane screenshots
├── docs/                          # ARCHITECTURE.md, SECURITY.md, and CONSUMER_CONTRACT.md
├── provisioner/                   # Modular High-IL & dual-mode provisioner, manifest-meta.json, trusted-aim-releases.json, lib/*.ps1
├── scripts/                       # Deterministic provisioner archive builder (Build-ProvisionerRelease.ps1)
├── shared/                        # Submodule (Antigravity-PluginCommon) runtime helpers, lint configs, and reusable workflows
├── sidecars/manager/              # Modular ESM backend, provisionerCatalog.mjs, actions/, ps/*.ps1, ui/*.js Side Pane UI
├── skills/cached-ram-build/       # Canonical agent skill (SKILL.md)
├── tests/                         # Parallel non-elevated programmatic verification suites & lib/
└── tools/                         # CLI wrappers, pio_build_cache.py, lib/*.ps1
```

---

## Documentation

- [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) — Config/project schemas, 3-tier resolution, immutable v1 `SelfUpdate` state machine, locking/concurrency model, versioned `pio-libdeps` pool, and IPC/UI internals
- [`docs/SECURITY.md`](docs/SECURITY.md) — Privilege boundaries, `C:\Program Files\CachedRamBuild\` self-checks, GitHub-origin `SHA256SUMS.txt` trust, AIM trust store, staging/volume ACLs, and validation allowlists
- [`docs/CONSUMER_CONTRACT.md`](docs/CONSUMER_CONTRACT.md) — External plugin and build wrapper contract for `config.json`, `runtime.json`, `/ipc/notify`, `.locks\`, per-user `temp\<userKey>`, and `tools\` APIs
- [`CHANGELOG.md`](CHANGELOG.md) — Release history (`v1.0.0` – `v3.0.0`)
- [`skills/cached-ram-build/SKILL.md`](skills/cached-ram-build/SKILL.md) — Agent usage instructions and diagnostic workflow
