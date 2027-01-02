# Antigravity Cached RAM Build (`cached-ram-build`)

A Google Antigravity Sidecar Plugin that manages a dynamic NTFS RAMDisk on Windows (via AIM Toolkit and Elevated Execution) to accelerate C/C++, PlatformIO, CMake, Cargo/Rust, Meson, and Python uv builds without disk wear.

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

## Overview

- **Dormant by Default**: Registering the plugin makes zero disk, service, or system registry changes; build wrappers pass through cleanly to standard disk builds.
- **Zero-UAC Adoption**: Automatically detects pre-existing AIM virtual disks and adopts them with zero UAC prompts and zero wipes, preserving unrelated directories via a configurable root subfolder.
- **Admin-Protected High-IL Provisioner**: Elevated actions run through `C:\Program Files\CachedRamBuild\Elevated-AimProvisioner.ps1` (bootstrapped and self-updated over locked-down HTTPS with SHA-256 verification) via Elevated Execution with two-click UAC approval. High-IL provisioner modules are excluded from installed user plugin bundles.
- **Multi-Version Trusted Catalog**: Verified AIM Toolkit releases and file digests are tracked in `trusted-aim-releases.json` as the single Source of Truth, backed by unconditional Authenticode checks and an admin-only HKLM manifest store.
- **Multi-User Isolation & Smart Migration**: Newly mounted volumes stay admin-only until restore completes, then enforce multi-user steady-state NTFS permissions with private per-user `temp` and `tests` directories. Managed volumes register an AIM boot hook for zero-UAC post-reboot permission initialization, while the sidecar recreates missing layout trees on startup and surfaces permission or boot-hook drift via a Settings warning dot and one-click Repair Permissions. Settings changes route through three tiers: instant on-volume updates, single-UAC in-place settings updates (label, root subfolder, Defender exclusion, or drive-letter moves), and data-preserving in-RAM or on-disk rebuilds (skipping on-disk staging during driver upgrades).

See [Architecture](docs/ARCHITECTURE.md), [Security Model](docs/SECURITY.md), and [Consumer Contract](docs/CONSUMER_CONTRACT.md) for internals and schemas.

---

## Quick Start / Install

### Prerequisites

- Windows 10 or Windows 11 (x64 or arm64) with Windows PowerShell 5.1.
- Google Antigravity desktop host.
- Elevated Execution (`elevated-exec` `v2.0.0+`, IPC protocol v2) plugin installed and running for installing, provisioning, mounting, or unmounting managed AIM volumes (not required for adopted disks or dormant disk builds).

### Standalone Release Zip

1. Download `cached-ram-build-v<version>.zip` and `SHA256SUMS.txt` from the GitHub Releases page and verify the archive digest with `Get-FileHash`.
2. Unpack the release archive (it already includes required runtime helpers from `shared/`).
3. Run the non-elevated registrar from the unpacked folder:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Register-Plugin.ps1
```

Pass `-PluginRoot <path>` to target a custom plugin location or `-Force` to override the non-empty directory guard. For source checkouts, `-LinkSource` or `-TestOnlyTrustSource` development modes, and automated verification, see `DEVELOPMENT.md` in the [source repository](https://github.com/Adam5Wu/Antigravity-CachedRAMBuild/blob/main/DEVELOPMENT.md).

### Upgrading from an Earlier `git clone` Install

Because `Register-Plugin.ps1` preserves `.git` folders, if you previously cloned this repository directly into `$HOME\.gemini\config\plugins\cached-ram-build`, delete that legacy clone directory first and then run `Register-Plugin.ps1` from the unpacked release zip.

### Upgrading from `v2.x` to `v3.0.0`

- **Elevated Execution prerequisite**: Update `elevated-exec` to `v2.0.0` or newer (IPC protocol v2) before managing or mounting volumes.
- **Configuration defaults**: `vmWarmupTriggerMB` and `lowSpaceWarnMB` are replaced by `vmWarmupMinMB` (default `512` MB) and `lowSpaceWarnPct` (default `10%`). Custom `v2.x` values are not migrated automatically and reset to defaults on first save, so re-apply any custom thresholds in **Settings**.
- **Retired CLI flags**: `-MemWarmupTriggerMB` and `-AllowSsdFallback` are removed; use `-MemWarmupMinMB` and `-AllowDiskFallback` instead.

### Air-Gapped / Manual Provisioner Install

For offline hosts where GitHub bootstrap is unavailable, download `CRB-Provisioner.zip` and `SHA256SUMS.txt`, verify the SHA-256 digest, extract to a staging folder, and run from an elevated Administrator PowerShell prompt:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Elevated-AimProvisioner.ps1 -Action InstallSelf -InstallDir 'C:\Program Files\CachedRamBuild'
```

---

## Usage

1. Open `sidecar://cached-ram-build/manager/` in Antigravity to adopt an existing AIM volume or install and mount a managed RAMDisk.
2. Wrap builds from any project directory, Git clone, or linked Git worktree using `Invoke-CachedBuild.ps1`, or run isolated tests against `<RamRoot>\tests\` using `Invoke-CachedTest.ps1`:

```powershell
$tools = "$HOME\.gemini\config\plugins\cached-ram-build\tools"
& "$tools\Invoke-CachedBuild.ps1" -- pio run
& "$tools\Invoke-CachedTest.ps1" -- pytest
& "$tools\Manage-BuildRamDisk.ps1" -Status
```

### Auxiliary Side Pane UI

- **Header & Dormant / Adoption**: Shows the plugin version badge, status/ownership pills, prerequisite readiness (Elevated Execution protocol v2, AIM Toolkit, ccache), detected AIM disks for zero-UAC adoption, and a Dormant Advanced source selector (pinned catalog release, conditional Latest upstream option, or local archive picker).
- **Active Dashboard**: Displays live usage bars (including Worktrees and Test Runs), live ccache statistics, **Cached Builds** (with clickable Explorer-link titles opening cached build folders, clickable project-path links opening source or worktree folders, and a **Guide** button opening `<RamBuildRoot>\Manual-Build-Guide.md` in the editor or Windows Explorer), **Cached Tests** (with 10-minute failed-run countdown bars, hover-to-Pin/Unpin toggles, clickable Explorer-link titles, and direct two-click Delete for idle or current-user pinned runs), **Plugin Consumers** (with clickable Explorer-link titles), one-click orphan pruning, two-click cache clearing (preserving running and pinned test runs), and a Settings gear drift dot when permissions or boot hooks need repair, alongside plugin update banners.
- **Settings, Rebuild & Trust**: Provides 3-tier smart diffing with a sticky action dock, `Min Free Headroom (5–20%)`, in-Settings permission drift banner with one-click **Repair Permissions**, `In-RAM` / `On-Disk` migration staging selection with target headroom checks, zero-reboot active AIM Toolkit updates, and a unified trust resolution dialog.

### CLI Wrappers & Key Flags

| Script | Key Flags | Purpose |
|---|---|---|
| `Invoke-CachedBuild.ps1` | `-ProjectPath`, `-BuildDirs`, `-AllowDiskFallback`, `-NoCache`, `-RefreshDeps`, `-IsolatedDeps`, `-Stats`, `-SkipMemWarmup`, `-MemWarmupMinMB`, `-MemWarmupTargetMB`, `-RamDiskRoot`, `-BuildLockTimeoutSec`, `-- <cmd>` | Runs a command inside the RAMDisk build environment, managing build junctions, per-project mutexes, per-user temp directories, pooled ccache, versioned PlatformIO libdeps, and eager `<RamBuildRoot>\Manual-Build-Guide.md` creation. |
| `Invoke-CachedTest.ps1` | `-ProjectName`, `-MinFreeMB` (`0` default syncs with `build.lowSpaceWarnPct`), `-EstimatedRamDiskMB`, `-AdditionalRamTargetMB`, `-AdditionalRamMinMB`, `-SkipMemWarmup`, `-AlwaysClean`, `-RamDiskRoot`, `-- <cmd>` | Runs any test command inside an isolated `<RamRoot>\tests\` scratch directory with proportional VM memory warm-up, per-process lock protection, 10-minute retention on failure (pass `-AlwaysClean` or set `AGY_TEST_ALWAYS_CLEAN=1` to wipe immediately), and fixed-disk temp preservation. |
| `Enter-BuildEnv.ps1` | `-ProjectPath`, `-BuildDirs`, `-AllowDiskFallback`, `-NoCache`, `-RefreshDeps`, `-IsolatedDeps`, `-RamDiskRoot`, `-BuildLockTimeoutSec` (must be dot-sourced) | Enters an isolated interactive shell session with `Exit-BuildEnv` and a `[RAM:<displayId>]` prompt without leaking StrictMode or helpers globally. |
| `Manage-BuildRamDisk.ps1` | `-Status` (default), `-Attach`, `-Migrate`, `-Prune`, `-Detach`, `-ProjectPath`, `-BuildDirs`, `-RamDiskRoot`, `-SearchRoots`, `-PassThru` | Read-only status inspection by default (reporting builds, cache, worktrees, plugins, temp, `TestsMB`, total `TestLocks`, and `PinnedTestLocks`); attaches/heals junctions and eagerly writes `Manual-Build-Guide.md`, migrates disk build folders, prunes unlocked orphans, or safely detaches junctions. |

Projects are keyed at depth 2: linked Git worktrees map to `<safeRepo>\<safeWtId>` (`-hash8` suffix on collisions), while standard Git clones and plain folders map to `_projects\<name>-<hash8>`.

---

## Configuration / Env Vars

State files reside under the Antigravity app data root (defaulting to `$HOME\.gemini\antigravity` when unset). Cached RAM Build intentionally ignores `ANTIGRAVITY_EXECUTABLE_DATA_DIR` so the sidecar manager and CLI build/test wrappers always share the same state:

```text
<ANTIGRAVITY_APP_DATA_DIR>/sidecar_data/cached-ram-build/manager/data/
```

| Environment Variable | Role |
|---|---|
| `ANTIGRAVITY_APP_DATA_DIR` | Overrides the base Antigravity app data directory holding plugin state (`config.json`, `projects.json`, `runtime.json`, `advisory-catalog.json`). |
| `ANTIGRAVITY_EXECUTABLE_DATA_DIR` | Intentionally ignored so sidecar and CLI wrappers never split state directories. |
| `TEMP`, `TMP`, `CCACHE_TEMPDIR` | Redirected per-user onto `<RamRoot>\temp\<userKey>` and `<RamRoot>\temp\<userKey>\ccache` during active builds, or `<RamRoot>\tests\<userKey>\<runDir>` during `Invoke-CachedTest.ps1` test runs. |
| `AGY_TEST_FIXED_TEMP_DIR`, `AGY_TEST_RAM_SCRATCH_ACTIVE`, `AGY_TEST_ALWAYS_CLEAN` | Preserved fixed-disk temp root, re-entrancy guard, and immediate failure-cleanup opt-out (`=1`) during active RAMDisk test scratch runs. |
| `CCACHE_DIR`, `CCACHE_MAXSIZE`, `CRB_CCACHE_EXE`, `SCCACHE_DIR`, `GOCACHE`, `RUSTC_WRAPPER`, `PLATFORMIO_EXTRA_SCRIPTS` | Build cache environment overrides injected automatically unless `-NoCache` is passed or ccache is disabled. |

External plugins and wrappers integrate against [Consumer Contract](docs/CONSUMER_CONTRACT.md) (check-after-publish plugin lock files and `/ipc/notify` notifications).

---

## Troubleshooting

- **Active state blocked or unmounted**: Open `sidecar://cached-ram-build/manager/` to remount or finish a pending post-reboot mount, or pass `-AllowDiskFallback` only with user consent.
- **Active lock conflict**: Wait for running builds or test runs, exit active `Enter-BuildEnv.ps1` shells (`Exit-BuildEnv`), unpin or delete pinned test runs in the Cached RAM Build panel, or stop plugin consumers; never manually delete `.build-locks` or `tests\.locks` files. Headless failed test runs created while the sidecar is closed persist until the sidecar starts, Clear Caches runs, or reboot.
- **Permission drift indicator & Repair Permissions**: When multi-user permission or boot-hook verification reports drift on an active Managed volume, a warning dot appears on the Settings gear icon. Open **Settings** and click **Repair Permissions** to repair live multi-user permissions and boot auto-initialization in one UAC prompt without volume-lock blocking. If AIM registry boot persistence is missing, live permissions are repaired and Remount or Rebuild is required to enable boot auto-initialization; check the Windows `Application` Event Log (source `CachedRamBuild`) if post-reboot initialization fails.
- **Trust prompt or signature errors**: Use the sidecar Trust modal (Clean Reinstall, Clean Uninstall, or Trust after verifying changes; Authenticode failures are never bypassable).
- **Elevation failures (`1223` / `1201` / `1203` / `1207`)**: Exit `1223` indicates user cancellation at UAC; `1201` indicates request cancellation, `1203` indicates `SIDECAR_UNAVAILABLE` or IPC protocol mismatch (update `elevated-exec` to v2.0.0+), and `1207` indicates process termination in `sidecar://elevated-exec/broker/`. Do not auto-retry denied prompts.

---

## Uninstall

1. Open `sidecar://cached-ram-build/manager/`, go to Settings, and select **Remove RAMDisk** (optionally check silent AIM Toolkit driver uninstall to also remove `C:\Program Files\CachedRamBuild\`, `C:\ProgramData\CachedRamBuild\`, and the HKLM trust registry store), or select **Disconnect** for adopted volumes.
2. Remove the registered plugin folder (`$HOME\.gemini\config\plugins\cached-ram-build` or your custom `-PluginRoot`) and optional user data under `%ANTIGRAVITY_APP_DATA_DIR%\sidecar_data\cached-ram-build\`.

---

## License

Licensed under the terms in [LICENSE](LICENSE).
