---
name: cached-ram-build
description: Provision and manage a dynamic AIM NTFS RAMDisk, run zero-SSD-wear accelerated builds (Invoke-CachedBuild.ps1 / Enter-BuildEnv.ps1 / Manage-BuildRamDisk.ps1), pool ccache and PlatformIO libdeps, and inspect build/plugin RAMDisk locks in Antigravity on Windows. Activate when configuring a RAMDisk, running accelerated builds, troubleshooting RAMDisk junctions/locks, or opening the Cached RAM Build side panel.
---

# Cached RAM Build (`cached-ram-build`)

Provides a dynamic NTFS RAMDisk manager (**AIM Toolkit** via **Elevated Execution**), policy-agnostic NTFS build-directory junction wrappers (`Invoke-CachedBuild.ps1`, `Enter-BuildEnv.ps1`, `Manage-BuildRamDisk.ps1`), pooled `ccache` + versioned PlatformIO `lib_deps` acceleration, Hyper-V Dynamic Memory warm-up, and an Auxiliary Side Pane dashboard for Google Antigravity on Windows.

---

## 1. Opening Side Panels

Use clickable Antigravity sidecar pills in chat responses when directing the user to inspect or manage the RAMDisk or approve UAC requests:

- Open/toggle **Cached RAM Build**:
  ```markdown
  [Cached RAM Build](sidecar://cached-ram-build/manager/)
  ```
- Open/toggle **Elevated Execution** (required for `Install`, `Mount`, `Rebuild`, `FinishPostRebootMount`, `SetDefenderExclusion`, `Unmount`, `UninstallAll`, or AIM Toolkit updates):
  ```markdown
  [Elevated Execution](sidecar://elevated-exec/broker/)
  ```

---

## 2. Elevation & Lifecycle Rules

1. **Dormant by Default**: Registering `cached-ram-build` never mounts a RAMDisk or modifies `HKLM:\SOFTWARE\AIM-tk`. All provisioning/adoption happens interactively in the [Cached RAM Build](sidecar://cached-ram-build/manager/) panel.
2. **Existing Disk Adoption (Zero UAC, Zero Wipe)**: If an AIM RAMDisk is already mounted (detected via `HKLM:\SOFTWARE\AIM-tk` + CIM `VEN_ARSENAL&PROD_VIRTUAL`), adopt it directly in the panel without UAC or wiping existing files.
3. **Never Run Raw Elevated AIM Commands Yourself**: All High-IL AIM Toolkit operations (`tools/Elevated-AimProvisioner.ps1`) are orchestrated by the manager sidecar over `elevated-exec` (`Click-1` modal + Windows UAC). Never invoke `config.exe`, `aim_ll.exe`, or `Start-Process -Verb RunAs` manually for routine builds.
4. **Pinned AIM Default & Pre-Escalation Trust (Model 5B)**: Fresh installs default to pinned AIM Toolkit `20260420` (recorded into `HKLM:\SOFTWARE\CachedRamBuild\TrustedAimDigests`). Verified installations and unrecorded exact-match `20260420` installs require zero trust checkboxes (High IL silently auto-seeds HKLM). If on-disk AIM binaries are `unrecorded`, `drifted`, `signature_invalid`, or if pinned `20260420` is unavailable upstream, direct the user to choose a resolution in the unified `#aim-trust-modal` (which spot-fetches upstream when needed, warns about affected RAMDisks, and offers staged verified clean re-install / clean uninstall). `signature_invalid` (Authenticode failure on `aim_ll.exe`, `aim_cli.exe`, `aimapi.dll`, or `phdskmnt.sys`) never offers a trust override; `Unmount` and `SetDefenderExclusion` rely solely on signed `aim_ll.exe` Authenticode so teardown is never blocked by unsigned-binary drift.
5. **Never Auto-Retry `1223`**: If the user denies Click-1 or UAC (`1223`), stop cleanly and ask the user whether to retry manually.
6. **Honor Active Locks**: Never delete, rebuild, unmount, or change `rootSubfolder` while any `.build-locks\*.json` (`Building…` / `Shell Open`) or `plugins\*\.locks\*.json` (`In Use`) process lock is live.

---

## 3. Build & Shell CLI Usage

Resolve `<plugin-root>` from this `SKILL.md` file's parent plugin directory (`<plugin-root>\skills\cached-ram-build\SKILL.md`, so tools live at `<plugin-root>\tools\...`; the default installed location is `$HOME\.gemini\config\plugins\cached-ram-build`).

### Precedence & Agent Execution Rules
- **Host-Wrapper Precedence**: If user or workspace instructions specify a host-level build wrapper (for example, `Invoke-ProjectBuild.ps1` in `$HOME\Documents\AgentTooling`), **always use that host wrapper** instead of calling `<plugin-root>\tools\Invoke-CachedBuild.ps1` directly so host-specific policy guards (such as refusing builds in canonical `dev` clones) remain enforced.
- **Agents Use `Invoke-CachedBuild.ps1` (Not `Enter-BuildEnv.ps1`)**: Each agent `run_command` call executes in a fresh, non-persistent PowerShell session. Always use `Invoke-CachedBuild.ps1` for agent-driven builds; `Enter-BuildEnv.ps1` is strictly for interactive human shells.
- **Explicit `-AllowSsdFallback` Policy**: If `Invoke-CachedBuild.ps1` fails fast because the configured RAMDisk is `unmounted`, `reboot_required`, `provisioning`, or `rebuilding`, **ask the user first** before passing `-AllowSsdFallback`. Never append `-AllowSsdFallback` silently.

### Run a Single Accelerated Build (`Invoke-CachedBuild.ps1`)
```powershell
$invoke = "<plugin-root>\tools\Invoke-CachedBuild.ps1"

# Standard build (works on linked git worktrees, git clones, and non-git folders)
& $invoke -- pio run
& $invoke -ProjectPath "C:\path\to\project" -- cmake --build build

# Bypass ccache for one run, refresh versioned lib_deps pool, or isolate deps
& $invoke -NoCache -- pio run
& $invoke -RefreshDeps -- pio run
& $invoke -IsolatedDeps -- pio run
```
- **Dormant behavior**: Passes through cleanly to standard SSD builds (skipping Hyper-V VM warm-up) with a 1-line notice.
- **Active-unmounted / intermediate state (`unmounted`, `reboot_required`, `provisioning`, `rebuilding`)**: Fails fast unless `-AllowSsdFallback` is explicitly authorized by the user.
- **Compile-Free vs. Upload/Flash Fast-Path**:
  - **Strictly compile-free commands** (`pio run -t nobuild`, `pio run -t erase`, `pio run -t clean` / `fullclean`, and `pio_hub4com_rfc2217.py`) skip Hyper-V VM memory warm-up while keeping `.build-locks\` and `/ipc/notify` active.
  - **Upload/flash fast-path** (`pio run --disable-auto-clean -t upload` or `-t uploadfs`) also skips VM warm-up, but disables only PlatformIO's auto-clean — modified `.cpp` files may still compile if out of date.
- **Concurrency**: Concurrent `Invoke-CachedBuild.ps1` runs on the same project serialize automatically via `Local\Antigravity-CRB-Build-*` (`-BuildLockTimeoutSec`, default `600 s`).

### Interactive Human Shell (`Enter-BuildEnv.ps1`)
Strictly for interactive human shells; must be **dot-sourced** (`.`) so `Exit-BuildEnv`, `Invoke-VmMemoryWarmup`, and `[RAM:<displayId>]` prompt enter the caller's session without leaking `StrictMode` or internal helpers:
```powershell
. "<plugin-root>\tools\Enter-BuildEnv.ps1" -ProjectPath "."
# ... run pio / cmake / cargo / uv commands ...
Exit-BuildEnv
```

### Maintenance & Junction Inspection (`Manage-BuildRamDisk.ps1`)
```powershell
$manage = "<plugin-root>\tools\Manage-BuildRamDisk.ps1"
& $manage                              # Read-only status (usage, junctions, locks, orphans)
& $manage -Attach -Migrate             # Attach junctions & migrate existing SSD build dirs
& $manage -Prune                       # Remove unlocked orphan build trees & unreferenced pio-libdeps pools
& $manage -Detach -ProjectPath "."     # Cleanly unlink RAMDisk junctions (works unmounted)
```

---

## 4. Diagnostics & Troubleshooting Workflow

1. **Inspect Live Status First (Read-Only)**: When encountering state, junction, or lock errors, run `& "<plugin-root>\tools\Manage-BuildRamDisk.ps1"` (and optionally check `%ANTIGRAVITY_APP_DATA_DIR%\sidecar_data\cached-ram-build\manager\data\config.json`, falling back to `$HOME\.gemini\antigravity\sidecar_data\cached-ram-build\manager\data\config.json`).
2. **Common Failure Causes**:
   - **`RAMDisk state is 'unmounted'` / `'reboot_required'`**: Direct the user to `[Cached RAM Build](sidecar://cached-ram-build/manager/)` to click **Remount** or **Finish Mount After Reboot** (or ask before using `-AllowSsdFallback`).
   - **Active lock / `409 Conflict` / build mutex timeout**: An active `Invoke-CachedBuild.ps1`, an open `Enter-BuildEnv` shell (`Exit-BuildEnv`), or a plugin consumer (`plugins\*\.locks\`) holds the target. Do not force-delete lock files manually; dead locks are automatically verified via Win32 `GetProcessTimes`.
   - **AIM Trust Drift / Signature Errors (`AIM_TRUST_CONFIRM_REQUIRED`, `AIM_PINNED_UNAVAILABLE`, `AIM_TRUST_DRIFTED`, `signature_invalid`, `AIM_UNPINNED_INSTALLER`)**: If on-disk AIM binaries are unrecorded, mismatched, drifted, or fail Authenticode, instruct the user to review the file diff and affected RAMDisk warnings in [Cached RAM Build](sidecar://cached-ram-build/manager/) (`#aim-trust-modal`) and select **Clean Re-install** (uses verified staged binaries, never executes on-disk `config.exe`), **Clean Uninstall**, or **Trust** (never offered for `signature_invalid`). On `AIM_UNPINNED_INSTALLER`, select `Pinned release v20260420` or explicitly opt into `Latest` / `Local` in Dormant Advanced.
   - **Exit `1223`**: User denied Click-1 or Windows UAC in `[Elevated Execution](sidecar://elevated-exec/broker/)` — report cleanly and ask whether to retry.
   - **Exit `1202`–`1206` / `1460`**: Session locked (`1202`), `elevated-exec` broker stopped (`1203`) or runner missing (`1204`), SHA-256/arg validation failure (`1205`/`1206`), or Click-1 timeout (`1460`) — direct user to `[Elevated Execution](sidecar://elevated-exec/broker/)`.

---

## 5. RAMDisk-Resident Checkouts Safety Note

- `Invoke-CachedBuild.ps1` and `Enter-BuildEnv.ps1` work cleanly even when `-ProjectPath` itself resides on the RAMDisk (e.g., an ephemeral detached-HEAD checkout under `<ActiveRamDrive>:\worktrees\...`), and still surface live `Building…` / `Shell Open` hard locks and build sizes on the dashboard.
- **Safety rules for RAMDisk-resident worktrees**:
  1. **Never** place source checkouts inside managed plugin subdirectories (`<RamRoot>\builds\`, `<RamRoot>\cache\`, `<RamRoot>\plugins\`, or `<RamRoot>\temp\`) — `Clear Caches`, `Delete`, `Prune Orphans`, and `Rebuild` wipe those trees.
  2. **Never** store unpushed feature work on a volatile RAMDisk (contents vanish on reboot or power loss). Use RAMDisk-resident checkouts only for ephemeral/throwaway survey or verification builds.
