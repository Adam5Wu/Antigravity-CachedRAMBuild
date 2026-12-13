# Antigravity Cached RAM Build (`cached-ram-build`)

A generalized, policy-agnostic **Google Antigravity Sidecar Plugin** that provisions and manages a dynamic NTFS RAMDisk on Windows (via **AIM Toolkit** + **`Antigravity-ElevatedExecution`**) and accelerates C/C++, PlatformIO, CMake, Cargo/Rust, Meson, and Python/`uv` builds with NTFS build-directory junctions, pooled `ccache`, pooled PlatformIO `lib_deps`, and automatic Hyper-V Dynamic Memory warm-up.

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

## Architecture & Lifecycle

```mermaid
flowchart LR
    CLI["Invoke-CachedBuild.ps1 & Enter-BuildEnv.ps1\n(Policy-Agnostic Build Wrapper + Hard Locks)"]
    Mgr["sidecars/manager/main.mjs\n(SidecarApp + Loopback IPC + Cursor Long-Poll + Scanner)"]
    UI["Auxiliary Side Pane UI\n(Dormant/Adopt, Active, Unmounted, Reboot, Settings)"]
    Elev["elevated-exec/broker\n(Click-1 + Windows UAC + High-IL Runner)"]
    Prov["tools/Elevated-AimProvisioner.ps1\n(Self-Contained High-IL AIM Toolkit Provisioner)"]
    RAM["RAMDisk (<Drive>:\<RootSubfolder>\)"]

    CLI -- "Read config.json / POST /ipc/notify" --> Mgr
    CLI -- "NTFS Junctions + Env Overrides" --> RAM
    Mgr <-- "window.sidecar.fetch + POST /api/stream" --> UI
    Mgr -- "POST /ipc/requests (Bearer + SSE)" --> Elev
    Elev -- "Click-1 + UAC" --> Prov
    Prov -- "Session-0 AIMtkRD Mount & Format" --> RAM
```

- **Dormant by Default**: Registering `cached-ram-build` makes zero disk or registry changes.
- **Zero-UAC Adoption**: Automatically detects pre-existing AIM virtual disks (`HKLM:\SOFTWARE\AIM-tk` + CIM `VEN_ARSENAL&PROD_VIRTUAL`) and lets you adopt them with 0 UAC prompts and 0 wipes, preserving unrelated directories via customizable `rootSubfolder`.
- **Single-UAC Provisioning**: Downloads & verifies AIM Toolkit from SourceForge (`sha256sum`, `bytes`, ZIP `files.cab` ZipSlip check, or offline `.zip`/`.cab`), optionally installs `ccache` in user space (Scoop or GitHub release zip), and runs a single `elevated-exec` UAC cycle using `Elevated-AimProvisioner.ps1`.
- **3-Tier Settings Smart Diff**: Live dirty-field highlighting (`Reset` / snapshot protection against `/api/stream`), classifying changes into **Instant** (0 UAC, 0 wipe; including atomic `rootSubfolder` moves + `.pio\libdeps` junction relinking), **Elevated In-Place** (UAC, 0 wipe — Defender exclusion when Windows Defender is present), or **Destructive Volume Rebuild** (explicit wipe confirmation + automatic junction relinking).

---

## Prerequisites

- **Windows 10 / 11 (x64 or arm64)** with **Windows PowerShell 5.1**
- **Google Antigravity** (provides `agy-node.cmd` and `sidecar_sdk`)
- **`Antigravity-ElevatedExecution` (`elevated-exec`)** installed and running (required only for installing/modifying/unmounting `managed` AIM volumes; not required for `adopted` disks or dormant pass-through builds)

---

## Installation & Registration

Run `Register-Plugin.ps1` from a repository checkout:

```powershell
# Self-contained install into $HOME\.gemini\config\plugins\cached-ram-build
.\Register-Plugin.ps1

# Active development install (links sidecars/manager/main.mjs AND creates a tools/ NTFS junction)
.\Register-Plugin.ps1 -LinkSource

# Optional: install thin forwarding shims into $HOME\Documents\AgentTooling
.\Register-Plugin.ps1 -LinkSource -InstallAgentToolingShims
```

---

## Auxiliary Side Pane UI

Open `[Cached RAM Build](sidecar://cached-ram-build/manager/)` in Antigravity:

- **Dormant / Adoption**: Streamlined `Prerequisites` strip separating manual `elevated-exec` setup (with direct README link) from auto-installed `AIM Toolkit` and `ccache` status (version or `will auto-install`), detected AIM disk card (`Adopt <Drive>:\` / `Create New…`), paired volume & cache inputs, reactive `ccache` install checkbox with trade-off callout, opt-in AIM update toggle, collapsible offline `.zip`/`.cab` override, and live phased progress log.
- **Active Dashboard**:
  - Stacked usage bar (**Active Builds** | **Shared Caches** | **Plugin Data** *(when > 0)* | **Other / External** *(when > 0)* | **Free**) computed lazily via `lstat` without double-counting junctions.
  - Live `ccache` stats (`Cache: X MB / Y MB · Hit rate: Z%`, `—` at 0 lookups).
  - Active Builds list with stack chips, `Building…` / `Shell Open` hard-lock badges, `Orphan` badges, and **zero-shift 2-click `1.5 s` receding-bar Delete** (250 ms anti-double-click guard; deletes RAM tree and cleanly unlinks SSD junctions).
  - Conditional **Plugin Consumers** section listing `<RamRoot>\plugins\<name>\` usage, `In Use` PID locks, and 2-click Delete when unlocked.
  - Offline-safe 2-click **Clear Caches** (clears compiler + `temp\*` caches only, preserving `ccache.conf`, `temp\`, `pio-libdeps\`, and `plugins\`).
- **`UNMOUNTED` & `REBOOT_REQUIRED`**: Clear diagnostics, `Remount` / `Recheck`, and `Go Dormant`.
- **Settings**: Compact paired **RAMDisk Volume** inputs (`Drive Letter` + `Volume Label`, `Size` + `Block Size`), **Volume Security** Defender toggle, checkbox-titled **`ccache`** and **`Hyper-V VM Memory Warm-Up`** group boxes that enable/disable their contained settings, Windows UAC shield icons on elevated operations, 3-tier smart diff, `adopted` volume lock + `Manage Volume`, destructive Rebuild modal blocked by any live build/plugin lock, separate 2-click **Clear Deps (`pio-libdeps`)**, optional AIM Toolkit update, and 2-step **Remove** with multi-disk driver uninstall guard.

---

## Build & Shell CLI Reference

| Script | Purpose | Key Flags |
|---|---|---|
| `tools\Invoke-CachedBuild.ps1` | Run build command inside RAMDisk-backed env | `-ProjectPath`, `-BuildDirs`, `-AllowSsdFallback`, `-NoCache`, `-RefreshDeps`, `-IsolatedDeps`, `-Stats`, `-SkipMemWarmup`, `-- <cmd>` |
| `tools\Enter-BuildEnv.ps1` | Dot-source interactive RAMDisk shell (`Exit-BuildEnv`) | `-ProjectPath`, `-BuildDirs`, `-AllowSsdFallback`, `-NoCache`, `-RefreshDeps`, `-IsolatedDeps` |
| `tools\Manage-BuildRamDisk.ps1` | Read-only status, attach/migrate, prune orphans, detach | `-Attach`, `-Migrate`, `-Prune`, `-Detach`, `-ProjectPath`, `-SearchRoots` |

Supports linked Git worktrees (`<safeRepo>\<safeWtId>`), standard Git clones (`_projects\<safeRepo>-<hash8>`), and non-Git folders (`_projects\<safeFolder>-<hash8>`), automatically sanitizing spaces and invalid path characters in RAMDisk segments.

---

## External Plugin Consumer Contract (`<RamRoot>\plugins\<pluginName>\`)

Sibling Antigravity plugins (such as `serial-monitor`) can safely store high-churn logs or caches on the active RAMDisk without cross-plugin RPC:

1. **Read-Only Discovery**: Read `config.json` from `%ANTIGRAVITY_APP_DATA_DIR%\sidecar_data\cached-ram-build\manager\data\config.json` (fallback `%USERPROFILE%\.gemini\antigravity\...`). Target `<Drive>:\[<RootSubfolder>\]\plugins\<safePluginName>\` only when `state === "active"`, `pendingJob == null`, and the root is mounted & writable.
2. **Check-After-Publish Lock Ordering**:
   - Atomically write `<RamRoot>\plugins\<safePluginName>\.locks\<pid>-<startFileTimeUtc>.json` **first** (`startFileTimeUtc` serialized as an exact 64-bit decimal string from Win32 `FILETIME`, matching filename `<pid>-<startFileTimeUtc>.json`), then **re-read `config.json`** and abort/unlink if `state !== "active"` or `pendingJob != null`.
   - `main.mjs` mirrors this ordering by publishing `config.pendingJob` **first** before scanning `.build-locks\` and `plugins\*\.locks\`, rolling back `pendingJob` if any live lock exists.
3. **Live Dashboard Updates**: Send best-effort 200 ms loopback `POST http://127.0.0.1:<port>/ipc/notify` (Bearer token from `DATA_DIR\runtime.json`) with `{"event":"plugin-lock-change","plugin":"<safePluginName>"}`.

---

## Programmatic Tests

Run the non-elevated programmatic verification suite (never touches live `R:\` or live plugin registrations):

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-ProgrammaticChecks.ps1
```

---

## Troubleshooting

- **Missing `elevated-exec`**: Install/start `Antigravity-ElevatedExecution` and open `[Elevated Execution](sidecar://elevated-exec/broker/)` to verify its runner is installed.
- **Active build fails with `RAMDisk state is 'unmounted'`**: Open `[Cached RAM Build](sidecar://cached-ram-build/manager/)` to remount, or pass `-AllowSsdFallback` to `Invoke-CachedBuild.ps1` for an emergency SSD build.
- **Delete / Rebuild / Uninstall blocked by a lock**: Close the active `Invoke-CachedBuild.ps1` build, run `Exit-BuildEnv` in any open build shell, or stop the holding plugin consumer shown in `Plugin Consumers` (PID displayed in badge tooltip). Dead process locks are auto-pruned via Win32 `GetProcessTimes` `FILETIME` verification.
