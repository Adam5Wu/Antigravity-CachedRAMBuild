# Antigravity Cached RAM Build (`cached-ram-build`)

A policy-agnostic Google Antigravity Sidecar Plugin that provisions and manages a dynamic NTFS RAMDisk on Windows (via AIM Toolkit and Antigravity Elevated Execution) and accelerates C/C++, PlatformIO, CMake, Cargo/Rust, Meson, and Python uv builds with NTFS build-directory junctions, pooled ccache, versioned PlatformIO library dependency pooling, and automatic Hyper-V Dynamic Memory warm-up.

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
- **Admin-Protected High-IL Provisioner**: Elevated actions run through `C:\Program Files\CachedRamBuild\Elevated-AimProvisioner.ps1` (bootstrapped and self-updated over locked-down HTTPS + SHA-256 verification) using compact `@p` trampolines through Elevated Execution. High-IL provisioner modules are excluded from installed user plugin bundles.
- **Multi-Version Trusted Catalog**: Verified AIM Toolkit releases and file digests are tracked in `trusted-aim-releases.json` as the single Source of Truth, backed by unconditional Authenticode checks and an admin-only HKLM manifest store.
- **Multi-User Isolation & Smart Migration**: Newly mounted volumes stay admin-only until restore completes, then enforce a 4-role / 3-boundary steady-state NTFS ACL model with per-user `temp` and `tests` directories. Managed volumes register an AIM `RunObject` boot hook for zero-UAC post-reboot ACL auto-initialization, while the sidecar recreates missing layout trees on startup and surfaces ACL or boot-hook drift via a Settings gear indicator and one-click Repair Permissions. Settings changes route through 3 tiers: instant on-volume updates, single-UAC `ApplyInPlaceSettings` (label, root subfolder, Defender exclusion, or drive-letter moves), and data-preserving TempRamDisk or ProgramData OnDisk rebuilds (skipping OnDisk staging on driver upgrades).

See [Architecture](docs/ARCHITECTURE.md), [Security Model](docs/SECURITY.md), and [Consumer Contract](docs/CONSUMER_CONTRACT.md) for internals and schemas.

---

## Quick Start / Install

### Prerequisites

- Windows 10 or Windows 11 (x64 or arm64) with Windows PowerShell 5.1.
- Google Antigravity desktop host.
- Elevated Execution (`elevated-exec` `v2.0.0+`, IPC protocol v2) plugin installed and running for installing, provisioning, mounting, or unmounting managed AIM volumes (not required for adopted disks or dormant disk builds).

### Option A: Standalone Release Zip

1. Download `cached-ram-build-v<version>.zip` and `SHA256SUMS.txt` from the GitHub Releases page and verify the checksum with PowerShell `Get-FileHash`.
2. Unpack the release archive (it already includes required runtime helpers from `shared/`).
3. Run the non-elevated registrar from the unpacked folder:

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Register-Plugin.ps1
```

### Option B: Recursive Git Submodule Checkout

Clone with submodules initialized so the `shared` submodule (`Antigravity-PluginCommon`) is present:

```powershell
git clone --recurse-submodules -b dev https://github.com/Adam5Wu/Antigravity-CachedRAMBuild.git
cd Antigravity-CachedRAMBuild
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Register-Plugin.ps1
```

If an existing checkout is missing the submodule contents, run `git submodule update --init --recursive` before registering.

### Development Registration Modes

```powershell
# Active development install (links sidecar entrypoint and junctions tools/ + shared/)
.\Register-Plugin.ps1 -LinkSource

# Isolated test provisioner targeting %LOCALAPPDATA%\CachedRamBuild-Test\ (never modifies Program Files)
.\Register-Plugin.ps1 -LinkSource -TestOnlyTrustSource
```

Registration options:

| Flag | Default | Purpose |
|---|---|---|
| `-PluginRoot` (`-PluginDir`) | `$HOME\.gemini\config\plugins\cached-ram-build` | Target Antigravity plugin installation directory. |
| `-LinkSource` | Off | Points sidecar manifest at repo source, prunes stale sidecar copies, and junctions tools and shared folders. |
| `-TestOnlyTrustSource` | Off | Requires `-LinkSource` and a `-PluginRoot` distinct from the source repository; activates isolated test provisioner mode targeting `%LOCALAPPDATA%\CachedRamBuild-Test\` with a Click-1 warning banner. |
| `-Force` | Off | Overrides non-empty target directory safety check outside the default plugins folder. |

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

- **Header & Dormant / Adoption**: Shows the `#panel-version` badge, status/ownership pills, prerequisite readiness (Elevated Execution protocol v2, AIM Toolkit, ccache), detected AIM disks for zero-UAC adoption, and a Dormant Advanced source selector (pinned catalog release, conditional Latest upstream option, or local archive picker).
- **Active Dashboard**: Displays lstat usage bars (including Worktrees and Test Runs), live ccache statistics, **Cached Builds** (with clickable Explorer-link titles opening cached build folders, clickable project-path links opening non-orphan source or worktree folders, and a **Guide** button opening `<RamBuildRoot>\Manual-Build-Guide.md` via embedded `fileView` or Windows Explorer selection), **Cached Tests** (with 10-minute failed-run countdown bars, hover-to-Pin/Unpin toggles, clickable Explorer-link titles, and direct two-click Delete for idle or current-user pinned runs), **Plugin Consumers** (with clickable Explorer-link titles), one-click orphan pruning, two-click cache clearing (preserving running and pinned test runs), and a Settings gear drift dot when permissions or boot hooks need repair, alongside plugin update banners.
- **Settings, Rebuild & Trust**: Provides 3-tier smart diffing with a sticky action dock, `Min Free Headroom (5–20%)`, in-Settings ACL drift banner with one-click **Repair Permissions**, `In-RAM` / `On-Disk` migration staging selection with target headroom checks, zero-reboot active AIM Toolkit updates, and a unified trust resolution dialog.

### CLI Wrappers & Key Flags

| Script | Key Flags | Purpose |
|---|---|---|
| `Invoke-CachedBuild.ps1` | `-ProjectPath` (`-WorktreePath`), `-BuildDirs`, `-AllowDiskFallback`, `-NoCache`, `-RefreshDeps`, `-IsolatedDeps`, `-Stats`, `-SkipMemWarmup`, `-MemWarmupMinMB`, `-MemWarmupTargetMB`, `-RamDiskRoot`, `-BuildLockTimeoutSec`, `-- <cmd>` | Runs a command inside the RAMDisk build environment, managing build junctions, per-project mutexes, per-user temp directories, pooled ccache, versioned PlatformIO libdeps, and eager `<RamBuildRoot>\Manual-Build-Guide.md` creation. |
| `Invoke-CachedTest.ps1` | `-ProjectName`, `-MinFreeMB` (`0` default syncs with `build.lowSpaceWarnPct`), `-EstimatedRamDiskMB`, `-AdditionalRamTargetMB`, `-AdditionalRamMinMB`, `-SkipMemWarmup`, `-AlwaysClean`, `-RamDiskRoot`, `-- <cmd>` | Runs any test command inside an isolated `<RamRoot>\tests\` scratch directory with proportional VM memory warm-up, per-process lock protection, 10-minute retention on failure (pass `-AlwaysClean` or set `AGY_TEST_ALWAYS_CLEAN=1` to wipe immediately), and fixed-disk temp preservation. |
| `Enter-BuildEnv.ps1` | `-ProjectPath` (`-WorktreePath`), `-BuildDirs`, `-AllowDiskFallback`, `-NoCache`, `-RefreshDeps`, `-IsolatedDeps`, `-RamDiskRoot`, `-BuildLockTimeoutSec` (must be dot-sourced) | Enters an isolated interactive shell session with `Exit-BuildEnv` and a `[RAM:<displayId>]` prompt without leaking StrictMode or helpers globally. |
| `Manage-BuildRamDisk.ps1` | `-Status` (default), `-Attach`, `-Migrate`, `-Prune`, `-Detach`, `-ProjectPath`, `-BuildDirs`, `-RamDiskRoot`, `-SearchRoots`, `-PassThru` | Read-only status inspection by default (reporting builds, cache, worktrees, plugins, temp, `TestsMB`, total `TestLocks`, and `PinnedTestLocks`); attaches/heals junctions and eagerly writes `Manual-Build-Guide.md`, migrates disk build folders, prunes unlocked orphans, or safely detaches junctions. |

Projects are keyed at depth 2: linked Git worktrees map to `<safeRepo>\<safeWtId>` (`-hash8` suffix on collisions), while standard Git clones and plain folders map to `_projects\<name>-<hash8>`.

---

## Configuration / Env Vars

State files reside under the Antigravity app data root (defaulting to `$HOME\.gemini\antigravity` when unset):

```text
<ANTIGRAVITY_APP_DATA_DIR>/sidecar_data/cached-ram-build/manager/data/
```

| Environment Variable | Role |
|---|---|
| `ANTIGRAVITY_APP_DATA_DIR` | Overrides the base Antigravity app data directory holding plugin state (`config.json`, `projects.json`, `runtime.json`, `advisory-catalog.json`). |
| `CACHED_RAM_BUILD_DATA_DIR` | Direct data-directory override reserved for automated test harnesses (`ANTIGRAVITY_EXECUTABLE_DATA_DIR` is never read). |
| `TEMP`, `TMP`, `CCACHE_TEMPDIR` | Redirected per-user onto `<RamRoot>\temp\<userKey>` and `<RamRoot>\temp\<userKey>\ccache` during active builds, or `<RamRoot>\tests\<userKey>\<runDir>` during `Invoke-CachedTest.ps1` test runs. |
| `CRB_TEST_FIXED_TEMP_DIR`, `AGY_TEST_FIXED_TEMP_DIR`, `AGY_TEST_RAM_SCRATCH_ACTIVE`, `AGY_TEST_ALWAYS_CLEAN` | Preserved fixed-disk temp root, re-entrancy guard, and immediate failure-cleanup opt-out (`=1`) during active RAMDisk test scratch runs. |
| `CCACHE_DIR`, `CCACHE_MAXSIZE`, `CRB_CCACHE_EXE`, `SCCACHE_DIR`, `GOCACHE`, `RUSTC_WRAPPER`, `PLATFORMIO_EXTRA_SCRIPTS` | Build cache environment overrides injected automatically unless `-NoCache` is passed or ccache is disabled. |

External plugins and wrappers integrate against [Consumer Contract](docs/CONSUMER_CONTRACT.md) (check-after-publish plugin lock files, `/ipc/notify` notifications, and `_RamBuildCommon.ps1` aliases).

---

## Testing

Run the full parallelized non-elevated verification suite from the repository root (routine shuffle, reverse, and canonical runs execute in parallel; local development skips redundant `-CiOnly` runs and reserves `-CiOnly` for GitHub Actions CI):

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-ProgrammaticChecks.ps1
```

| Runner Flag | Purpose |
|---|---|
| `-Only <name[]>` | Run only named sub-suites or groups (including `BrowserUi`, `ScreenshotCheck`, `EncodingAndSyntax`, `SidecarUi`, `ProvisionerContract`). |
| `-MaxWorkers <int>` | Cap concurrent worker suites (`0` auto-tunes to CPU and drive quota; alias `-MaxParallel`). |
| `-Sequential` (`-Serial`) | Reserved strictly for failure triage or reproduction; routine runs execute in parallel. |
| `-Order <mode>` | Parallel test order mode: `shuffle` (default), `reverse`, or `canonical`. |
| `-OrderSeed <int>` | Positive Int32 seed for deterministic `shuffle` order replay. |
| `-NoRamTemp` | Skip `<RamRoot>\tests\` RAM scratch and keep temporary files on fixed disk. |
| `-AlwaysClean` | Immediately delete failed test scratch directories instead of retaining them for 10 minutes. |
| `-JsonReport <path>` | Write machine-readable slowest-first suite timing and budget JSON. |
| `-CiOnly` | Run only host-independent suites (reserved for GitHub Actions CI; skip locally). |
| `-QuietPass` | Suppress per-suite output on passing suites while printing failures. |
| `-FailFast` | Abort remaining suites after the first failure. |
| `-SkipCrossPlugin` | Skip optional sibling-repo integration checks. |

The suite runs non-elevated using throwaway subst drives, temporary directories, loopback fixtures, and headless Chromium or Edge (`BrowserUi` and `ScreenshotCheck` dry-run), never modifying live RAMDisk volumes or user plugin registrations. See [Testing Standards](https://github.com/Adam5Wu/Antigravity-PluginCommon/blob/main/TESTING_STANDARDS.md) for shared runner budgets, order randomization, and GitHub-only lint gates.

---

## Troubleshooting

- **Active state blocked or unmounted**: Open `sidecar://cached-ram-build/manager/` to remount or finish a pending post-reboot mount, or pass `-AllowDiskFallback` only with user consent.
- **409 Conflict / active lock**: Wait for running builds, test runs, exit active `Enter-BuildEnv.ps1` shells (`Exit-BuildEnv`), unpin or delete pinned test runs in the Cached RAM Build panel, or stop plugin consumers; never manually delete `.build-locks` or `tests\.locks` files. Headless failed test runs created while the sidecar is closed persist until the sidecar starts, Clear Caches runs, or reboot.
- **ACL drift indicator & Repair Permissions**: When multi-user steady-state ACL or boot-hook verification reports drift on an active Managed volume, a warning dot appears on the Settings gear icon. Open **Settings** and click **Repair Permissions** to repair live 4-role/3-boundary ACLs and boot auto-initialization in one UAC prompt (without volume-lock blocking). If AIM registry persistence is missing (`cimOnly`), live permissions are repaired and Remount or Rebuild is required to enable boot auto-initialization; check the Windows `Application` Event Log (source `CachedRamBuild`) if post-reboot initialization fails.
- **Trust prompt or signature errors**: Use the sidecar Trust modal (Clean Reinstall, Clean Uninstall, or Trust after verifying changes; Authenticode failures are never bypassable).
- **Elevation failures (`1223` / `1201` / `1203` / `1207`)**: Exit `1223` indicates user cancellation at UAC; `1201` indicates request cancellation, `1203` indicates `SIDECAR_UNAVAILABLE` or IPC protocol mismatch (update `elevated-exec` to v2.0.0+), and `1207` indicates process termination in `sidecar://elevated-exec/broker/`. Do not auto-retry denied prompts.

---

## Uninstall

1. Open `sidecar://cached-ram-build/manager/`, go to Settings, and select **Remove RAMDisk** (optionally check silent AIM Toolkit driver uninstall to also remove `C:\Program Files\CachedRamBuild\`, `C:\ProgramData\CachedRamBuild\`, and the HKLM trust registry store), or select **Disconnect** for adopted volumes.
2. Remove the registered plugin folder (`$HOME\.gemini\config\plugins\cached-ram-build` or your custom `-PluginRoot`) and optional user data under `%ANTIGRAVITY_APP_DATA_DIR%\sidecar_data\cached-ram-build\`.

---

## License

Licensed under the terms in [LICENSE](LICENSE).
