---
name: cached-ram-build
description: Provision and manage a dynamic AIM NTFS RAMDisk, run zero-SSD-wear accelerated builds (Invoke-CachedBuild.ps1 / Enter-BuildEnv.ps1 / Manage-BuildRamDisk.ps1), pool ccache and PlatformIO libdeps, and inspect build/plugin RAMDisk locks in Antigravity on Windows. Activate when configuring a RAMDisk, running accelerated builds, troubleshooting RAMDisk junctions/locks, or opening the Cached RAM Build side panel.
---

# Cached RAM Build (`cached-ram-build`)

Provides a dynamic NTFS RAMDisk manager (**AIM Toolkit** via **Elevated Execution**), policy-agnostic NTFS build-directory junction wrappers (`Invoke-CachedBuild.ps1`, `Enter-BuildEnv.ps1`, `Manage-BuildRamDisk.ps1`), pooled `ccache` + PlatformIO `lib_deps` acceleration, Hyper-V Dynamic Memory warm-up, and an Auxiliary Side Pane dashboard for Google Antigravity on Windows.

---

## 1. Opening Side Panels

Use clickable Antigravity sidecar pills in chat responses when directing the user to inspect or manage the RAMDisk or approve UAC requests:

- Open/toggle **Cached RAM Build**:
  ```markdown
  [Cached RAM Build](sidecar://cached-ram-build/manager/)
  ```
- Open/toggle **Elevated Execution** (required for `Install`, `Mount`, `Rebuild`, `SetDefenderExclusion`, `Unmount`, `UninstallAll`, or AIM Toolkit updates):
  ```markdown
  [Elevated Execution](sidecar://elevated-exec/broker/)
  ```

---

## 2. Elevation & Lifecycle Rules

1. **Dormant by Default**: Registering `cached-ram-build` never mounts a RAMDisk or modifies `HKLM:\SOFTWARE\AIM-tk`. All provisioning/adoption happens interactively in the [Cached RAM Build](sidecar://cached-ram-build/manager/) panel.
2. **Existing Disk Adoption (Zero UAC, Zero Wipe)**: If an AIM RAMDisk is already mounted (detected via `HKLM:\SOFTWARE\AIM-tk` + CIM `VEN_ARSENAL&PROD_VIRTUAL`), adopt it directly in the panel without UAC or wiping existing files.
3. **Never Run Raw Elevated AIM Commands Yourself**: All High-IL AIM Toolkit operations (`tools/Elevated-AimProvisioner.ps1`) are orchestrated by the manager sidecar over `elevated-exec` (`Click-1` modal + Windows UAC). Never invoke `config.exe`, `aim_ll.exe`, or `Start-Process -Verb RunAs` manually for routine builds.
4. **Never Auto-Retry `1223`**: If the user denies Click-1 or UAC (`1223`), stop cleanly and ask the user whether to retry manually.
5. **Honor Active Locks**: Never delete, rebuild, unmount, or change `rootSubfolder` while any `.build-locks\*.json` (`Building…` / `Shell Open`) or `plugins\*\.locks\*.json` (`In Use`) process lock is live.

---

## 3. Build & Shell CLI Usage

Relative to this `SKILL.md` file (`<plugin-root>\skills\cached-ram-build\SKILL.md`), the CLI tools live in `<plugin-root>\tools\`:

### Run a Single Accelerated Build (`Invoke-CachedBuild.ps1`)
```powershell
$invoke = "$HOME\.gemini\config\plugins\cached-ram-build\tools\Invoke-CachedBuild.ps1"

# Standard build (works on linked git worktrees, git clones, and non-git folders)
& $invoke -- pio run
& $invoke -ProjectPath "C:\path\to\project" -- cmake --build build

# Bypass ccache for one run, refresh floating lib_deps, or allow SSD fallback if unmounted
& $invoke -NoCache -- pio run
& $invoke -RefreshDeps -- pio run
& $invoke -AllowSsdFallback -- pio run
```
- **Dormant behavior**: Passes through cleanly to standard SSD builds (skipping Hyper-V VM warm-up) with a 1-line notice.
- **Active-unmounted / intermediate state (`unmounted`, `reboot_required`, `provisioning`, `rebuilding`)**: Fails fast unless `-AllowSsdFallback` is passed.
- **Lightweight upload fast-path**: Pure flash commands (`pio run -t nobuild`, `pio run --disable-auto-clean -t upload/uploadfs/erase`, and `pio_hub4com_rfc2217.py`) skip Hyper-V VM memory warm-up while keeping `.build-locks\` and `/ipc/notify` active.

### Interactive Build Shell (`Enter-BuildEnv.ps1`)
Must be **dot-sourced** so environment overrides, `[RAM:<displayId>]` prompt, `Invoke-VmMemoryWarmup`, and `Exit-BuildEnv` enter the caller's shell scope:
```powershell
. "$HOME\.gemini\config\plugins\cached-ram-build\tools\Enter-BuildEnv.ps1" -ProjectPath "."
# ... run pio / cmake / cargo / uv commands ...
Exit-BuildEnv
```

### Maintenance & Junction Inspection (`Manage-BuildRamDisk.ps1`)
```powershell
$manage = "$HOME\.gemini\config\plugins\cached-ram-build\tools\Manage-BuildRamDisk.ps1"
& $manage                              # Read-only status (usage, junctions, locks, orphans)
& $manage -Attach -Migrate             # Attach junctions & migrate existing SSD build dirs
& $manage -Prune                       # Remove unlocked orphan build trees
& $manage -Detach -ProjectPath "."     # Cleanly unlink RAMDisk junctions (works unmounted)
```

---

## 4. RAMDisk-Resident Checkouts Safety Note

- `Invoke-CachedBuild.ps1` and `Enter-BuildEnv.ps1` work cleanly even when `-ProjectPath` itself resides on the RAMDisk (e.g., an ephemeral detached-HEAD checkout under `<ActiveRamDrive>:\worktrees\...`), and still surface live `Building…` / `Shell Open` hard locks and build sizes on the dashboard.
- **Safety rules for RAMDisk-resident worktrees**:
  1. **Never** place source checkouts inside managed plugin subdirectories (`<RamRoot>\builds\`, `<RamRoot>\cache\`, `<RamRoot>\plugins\`, or `<RamRoot>\temp\`) — `Clear Caches`, `Delete`, `Prune Orphans`, and `Rebuild` wipe those trees.
  2. **Never** store unpushed feature work on a volatile RAMDisk (contents vanish on reboot or power loss). Use RAMDisk-resident checkouts only for ephemeral/throwaway survey or verification builds.
