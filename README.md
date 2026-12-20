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
    Prov["tools/Elevated-AimProvisioner.ps1\n(Self-Contained High-IL AIM Provisioner)"]
    RAM["RAMDisk (<Drive>:\\[<RootSubfolder>\\])"]

    CLI -- "config.json / projects.json + POST /ipc/notify" --> Mgr
    CLI -- "NTFS Junctions + Env Overrides + Build Mutex" --> RAM
    Mgr <-- "window.sidecar.fetch + POST /api/stream" --> UI
    Mgr -- "POST /ipc/requests (Bearer + SSE)" --> Elev
    Elev -- "Click-1 + UAC" --> Prov
    Prov -- "Session-0 AIMtkRD Mount & Format" --> RAM
```

- **Dormant by Default**: Registering `cached-ram-build` makes zero disk, service, or `HKLM` registry changes. In `dormant` mode, `Invoke-CachedBuild.ps1` passes through cleanly to standard SSD builds.
- **Zero-UAC Adoption**: Automatically detects pre-existing AIM virtual disks (`HKLM:\SOFTWARE\AIM-tk` + CIM `VEN_ARSENAL&PROD_VIRTUAL`) and lets you adopt them with 0 UAC prompts and 0 wipes, preserving unrelated directories via customizable `rootSubfolder`.
- **Single-UAC Provisioning**: Downloads and verifies the pinned **`20260420`** AIM Toolkit archive by default (with explicit Dormant Advanced opt-in for `Latest SourceForge` or local `.zip`/`.cab`), unconditionally enforces Authenticode on signed Arsenal/Microsoft components (`aim_ll.exe`, `aim_cli.exe`, `aimapi.dll`, `phdskmnt.sys`), records all installed AIM binary digests into admin-only `HKLM:\SOFTWARE\CachedRamBuild\TrustedAimDigests` for zero-checkbox routine operations, optionally installs `ccache` in user space, and executes `Elevated-AimProvisioner.ps1` over `elevated-exec`.
- **3-Tier Settings Smart Diff**: Classifies edits into **Instant** (0 UAC, 0 wipe; including **transactional `MoveRootSubfolder`** with same-volume directory renames, reverse `undoMoves` rollback on failure, and junction relinking — not an OS-level atomic multi-directory rename), **Elevated In-Place** (UAC, 0 wipe — Defender exclusion toggle on verified active AIM volumes), or **Destructive Volume Rebuild** (explicit confirmation modal + automatic junction relinking + `pendingPostRebootMount` recovery if `REBOOT_REQUIRED`).

See [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) for schemas, state machine, concurrency/locking internals, versioned `pio-libdeps` pooling, and Side Pane UI details, and [`docs/SECURITY.md`](docs/SECURITY.md) for the trust boundary and threat model.

---

## Prerequisites

- **Windows 10 / 11 (x64 or arm64)** with **Windows PowerShell 5.1**
- **Google Antigravity** (provides `agy-node.cmd` and `sidecar_sdk`)
- **`Antigravity-ElevatedExecution` (`elevated-exec`)** installed and running (required only for installing, modifying, mounting, or unmounting `managed` AIM volumes; not required for `adopted` disks or dormant pass-through builds)

---

## Installation & Registration

Run `Register-Plugin.ps1` from a repository checkout:

```powershell
# Self-contained install into $HOME\.gemini\config\plugins\cached-ram-build
.\Register-Plugin.ps1

# Active development install (links sidecars/manager/main.mjs, prunes stale copied sidecar files, and junctions tools/)
.\Register-Plugin.ps1 -LinkSource

# Optional: install thin WIN11DEV forwarding shims into $HOME\Documents\AgentTooling
.\Register-Plugin.ps1 -LinkSource -InstallAgentToolingShims
```

`Register-Plugin.ps1` dynamically mirrors `tools\` (including `tools\lib\`), `sidecars\manager\` (including `actions\`, `ps\`), `assets\`, `skills\cached-ram-build\`, and `docs\`, pruning stale destination files. Outside `$HOME\.gemini\config\plugins\`, it refuses to modify or prune existing non-empty directories unless they already contain a `cached-ram-build` `plugin.json` or `-Force` is passed.

---

## Auxiliary Side Pane UI

Open `[Cached RAM Build](sidecar://cached-ram-build/manager/)` in Antigravity:

- **Dormant / Adoption**: Prerequisites strip (`elevated-exec`, `AIM Toolkit`, `ccache`), detected AIM disk adoption card, paired volume & cache inputs, conditional AIM update action (`→ 20260420 (pinned)` or latest), collapsible Advanced **AIM Toolkit Source** selector (`Pinned v20260420` default with zero unpinned checkboxes, `Latest SourceForge`, or `Local .zip/.cab`), and live phased progress log.
- **Active Dashboard**: Stacked usage bar (`lstat` without following junctions), live `ccache` hit-rate/size stats, Active Builds list with stack chips, `Building…` / `Shell Open` hard-lock badges, `Orphan` badges, conditional **Plugin Consumers** list (`In Use` PID locks), 2-click `1.5 s` Delete, and offline-safe 2-click **Clear Caches**.
- **Settings, `UNMOUNTED` & `REBOOT_REQUIRED`**: 3-tier smart diff with floating action dock (`#floating-dock`), unified radio-choice `#aim-trust-modal` surfaced only when pre-escalation checks detect unrecorded/mismatched/drifted on-disk AIM binaries or unavailable pinned releases (zero trust UI when `verified`, including exact pinned `20260420` auto-seeding; staged verified clean re-install with per-disk data-loss warnings), `Finish Mount After Reboot` recovery when `pendingPostRebootMount` is recorded, separate 2-click **Clear Deps (`pio-libdeps`)**, conditional **Update AIM** (one-click for pinned `20260420`, explicit opt-in only for newer unpinned releases), and 2-step **Remove** / **Disconnect**.

---

## CLI Flag Reference

All CLI scripts live under `<plugin-root>\tools\` (default `$HOME\.gemini\config\plugins\cached-ram-build\tools\`). Projects are keyed uniformly at depth 2: linked Git worktrees use `<safeRepo>\<safeWtId>` (automatically disambiguated as `<safeRepo>\<safeWtId>-<hash8>` on cross-repo/sanitization collisions), standard Git clones use `_projects\<safeRepo>-<hash8>`, and non-Git folders use `_projects\<safeFolder>-<hash8>`.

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
| `tools\Enter-BuildEnv.ps1` | *(must dot-source `.`)* | — | Enters an isolated interactive build shell (`Exit-BuildEnv`, `Invoke-VmMemoryWarmup`, `[RAM:<displayId>]` prompt) without leaking `StrictMode`, `$ErrorActionPreference`, or internal helpers. Holds the per-project build mutex only during setup so nested `Invoke-CachedBuild.ps1` calls work without deadlock. |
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
| | `-InstallAgentToolingShims` | `switch` | Installs guarded `Invoke-ProjectBuild.ps1` / `Enter-BuildEnv.ps1` forwarding shims into `-AgentToolingDir`. |
| | `-AgentToolingDir` | `string` (`$HOME\Documents\AgentTooling`) | Target directory for `AgentTooling` forwarding shims. |
| | `-Force` | `switch` | Overrides `-PluginRoot` safety guard and unrelated-script shim overwrite guard. |

---

## Locking, Concurrency & External Consumer Contracts

- **Lifecycle & Serialization Guards**:
  - **`.build-locks\` & `plugins\*\.locks\`**: Process-scoped lifecycle locks written as `<pid>-<startFileTimeUtc>-<kind>-<nonce8>.json` (`kind`: `"build"` or `"shell"`) under `<RamRoot>\builds\<projectKey>\.build-locks\`, or `<pid>-<startFileTimeUtc>.json` under `<RamRoot>\plugins\<pluginName>\.locks\`. They protect active trees from destructive sidecar operations (`Delete`, `Rebuild`, `MoveRootSubfolder`, `Clear Caches`, `Clear Deps`, `Prune Orphans`, `Unmount`).
  - **Per-Project Build Serialization**: `Invoke-CachedBuild.ps1` acquires a named mutex `Local\Antigravity-CRB-Build-<sha256_16(projectKey)>` for the entire build so two builds on the same project serialize cleanly instead of racing on `.pio` / `build` artifacts. `Enter-BuildEnv.ps1` holds this mutex only during initial setup, allowing nested `Invoke-CachedBuild.ps1` invocations inside an open build shell without deadlock.
  - **Win32 `GetProcessTimes` Liveness**: Both PowerShell (`CrbNativeProc`) and the sidecar (`ps/query-locks.ps1`) query `OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION)` + `GetExitCodeProcess` (`STILL_ACTIVE = 259`) + `GetProcessTimes` for exact 64-bit UTC `FILETIME` identity matching. On `ERROR_ACCESS_DENIED` (e.g., elevated/protected lock holders) or unreadable `GetProcessTimes`, liveness **fails closed** (`Alive = true, Unverified = true`) and locks are never auto-pruned. Read-only queries never delete files on disk.
- **External Plugin Consumers**:
  - **Data Consumers (e.g., `Antigravity-ESPRemoteSerial` / `serial-monitor`)**: Read `%ANTIGRAVITY_APP_DATA_DIR%\sidecar_data\cached-ram-build\manager\data\config.json` read-only (`schemaVersion === 1`, `state === "active"`, `pendingJob === null`), target `<RamRoot>\plugins\<pluginName>\`, write `<pid>-<startFileTimeUtc>.json` into `.locks\` **first**, re-read `config.json` to abort/unlink if `pendingJob != null` or `state !== "active"` (check-after-publish), and send best-effort loopback `POST /ipc/notify` (`event: "plugin-lock-change"`).
  - **Tooling Consumers (e.g., `AgentTooling`)**: Dot-source `$HOME\.gemini\config\plugins\cached-ram-build\tools\_RamBuildCommon.ps1` (which serves as a backward-compatible facade over `tools\lib\*.ps1`).

---

## Programmatic Tests

Run the non-elevated verification suite from the repository root:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-ProgrammaticChecks.ps1
```

> **Note on Transient Test Artifacts**: `Run-ProgrammaticChecks.ps1` is strictly non-elevated and **never modifies live `R:\`, `HKLM`, or live Antigravity plugin registrations**. During execution, individual suites create temporary `subst` drives, NTFS directory junctions, and throwaway Git worktrees/registries (`HKCU:\Software\CachedRamBuildTest`) inside `%TEMP%` and clean them up upon completion. Optional sibling-repo suites (`CrossPluginSynergy`, `AgentToolingWorkflow`) emit `[SKIP]` cleanly when sibling repos are absent.

---

## Uninstallation / Removal

1. **Unmount & Remove RAMDisk / Driver (if managed)**:
   - Open `[Cached RAM Build](sidecar://cached-ram-build/manager/)` -> **Settings** -> **Remove RAMDisk** (check **Uninstall AIM Toolkit driver** if no other AIM virtual disks exist), **or** click **Disconnect** if `adopted` / `reboot_required`.
   - Alternatively, detach project junctions from any project via `Manage-BuildRamDisk.ps1 -Detach`.
2. **Remove Plugin Bundle & Data**:
   ```powershell
   # Remove registered plugin directory (default location)
   Remove-Item -LiteralPath "$HOME\.gemini\config\plugins\cached-ram-build" -Recurse -Force -ErrorAction SilentlyContinue

   # Optional: remove persisted sidecar config, projects registry, and cached portable tools
   $appData = if ($env:ANTIGRAVITY_APP_DATA_DIR) { $env:ANTIGRAVITY_APP_DATA_DIR } else { "$HOME\.gemini\antigravity" }
   Remove-Item -LiteralPath (Join-Path $appData "sidecar_data\cached-ram-build") -Recurse -Force -ErrorAction SilentlyContinue
   ```
   *(If you installed `AgentTooling` forwarding shims with `-InstallAgentToolingShims`, also delete `Invoke-ProjectBuild.ps1` / `Enter-BuildEnv.ps1` from `$HOME\Documents\AgentTooling` if no longer wanted.)*

---

## Troubleshooting

- **Missing `elevated-exec`**: Install/start `Antigravity-ElevatedExecution` and open `[Elevated Execution](sidecar://elevated-exec/broker/)` to verify its High-IL runner is installed.
- **Active build fails with `RAMDisk state is 'unmounted'`**: Open `[Cached RAM Build](sidecar://cached-ram-build/manager/)` to click **Remount** (or **Finish Mount After Reboot** after an upgrade/rebuild reboot), or explicitly authorize `-AllowSsdFallback` on `Invoke-CachedBuild.ps1` for an emergency SSD build.
- **Operation blocked by a lock**: Close the active `Invoke-CachedBuild.ps1` build, run `Exit-BuildEnv` in any open build shell, or stop the holding plugin consumer shown in **Plugin Consumers** (PID displayed in badge tooltip).
- **Elevation denied (`1223`)**: User declined Click-1 or Windows UAC; sidecar preserves existing junctions and rolls back `pendingJob` cleanly.

---

## Repository Layout

```text
Antigravity-CachedRAMBuild/
├── plugin.json, LICENSE, README.md, CHANGELOG.md
├── Register-Plugin.ps1            # Dynamic plugin bundler, -LinkSource dev mode & shim installer
├── assets/                        # Plugin logo and Dark/Light Side Pane screenshots
├── docs/                          # ARCHITECTURE.md and SECURITY.md
├── sidecars/manager/              # Modular ESM backend, actions/, ps/*.ps1, Auxiliary Side Pane UI
├── skills/cached-ram-build/       # Canonical agent skill (SKILL.md)
├── tests/                         # Non-elevated programmatic verification suites
└── tools/                         # CLI wrappers, High-IL provisioner, pio_build_cache.py, lib/*.ps1
```

---

## Documentation

- [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) — Config/project schemas, state machine, locking/concurrency model, versioned `pio-libdeps` pool, and IPC/UI internals
- [`docs/SECURITY.md`](docs/SECURITY.md) — Privilege boundaries, pinned `20260420` AIM verification, HKLM canonical manifest trust store, Model 5B threat-model boundary, staging ACLs, TOCTOU/traversal defenses, and validation model
- [`CHANGELOG.md`](CHANGELOG.md) — Release history (`v1.0.0` – `v1.3.0`)
- [`skills/cached-ram-build/SKILL.md`](skills/cached-ram-build/SKILL.md) — Agent usage instructions and diagnostic workflow
