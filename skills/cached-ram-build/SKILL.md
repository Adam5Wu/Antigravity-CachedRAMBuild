---
name: cached-ram-build
description: Provision and manage a dynamic AIM NTFS RAMDisk, run zero-SSD-wear accelerated builds (Invoke-CachedBuild.ps1 / Enter-BuildEnv.ps1 / Manage-BuildRamDisk.ps1), pool ccache and PlatformIO libdeps, and inspect build/plugin RAMDisk locks in Antigravity on Windows. Activate when configuring a RAMDisk, running accelerated builds, troubleshooting RAMDisk junctions/locks, or opening the Cached RAM Build side panel.
---

# Cached RAM Build (`cached-ram-build`)

Dynamic NTFS RAMDisk manager (**AIM Toolkit** via **Elevated Execution**), policy-agnostic build-directory junction wrappers (`Invoke-CachedBuild.ps1`, `Enter-BuildEnv.ps1`, `Manage-BuildRamDisk.ps1`), pooled `ccache` + versioned PlatformIO `lib_deps` acceleration, Hyper-V Dynamic Memory warm-up, and an Auxiliary Side Pane for Google Antigravity on Windows.

---

## 1. Opening Side Panels

Use clickable sidecar pills when directing the user to manage the RAMDisk or approve UAC:

- **Cached RAM Build**: `[Cached RAM Build](sidecar://cached-ram-build/manager/)`
- **Elevated Execution** (required for `Install`, `Mount`, `Rebuild`, `FinishPostRebootMount`, `SetVolumeLabel`, `MoveDriveLetter`, `SetDefenderExclusion`, `Unmount`, `UninstallAll`, or AIM Toolkit updates): `[Elevated Execution](sidecar://elevated-exec/broker/)`

---

## 2. Elevation & Lifecycle Rules

1. **Dormant by Default**: Registering `cached-ram-build` makes zero disk/service/registry changes; provisioning happens in `[Cached RAM Build](sidecar://cached-ram-build/manager/)`.
2. **Existing Disk Adoption (Zero UAC, Zero Wipe)**: Existing AIM virtual disks are auto-detected and adopted in the panel without UAC or wiping files.
3. **Never Run Raw Elevated AIM Commands**: High-IL operations invoke admin-protected `C:\Program Files\CachedRamBuild\Elevated-AimProvisioner.ps1` (auto-bootstrapped/updated from `Adam5Wu/Antigravity-CachedRAMBuild` GitHub Releases via `elevated-exec`; High-IL scripts are excluded from `<plugin-root>\tools\`). Never invoke `config.exe`, `aim_ll.exe`, or `Start-Process -Verb RunAs`.
4. **Catalog-Driven AIM Default & Pre-Escalation Trust**: Fresh installs target `trusted-aim-releases.json`'s `defaultVersion` (installed releases matching any verified entry in the authoritative catalog auto-seed silently; newer catalog entries discovered via `advisory-catalog.json` trigger mandatory High-IL GitHub catalog sync before use). On `unrecorded`, `drifted`, `signature_invalid`, or unavailable verified releases, resolve in the sidecar trust prompt (Authenticode is never bypassable). `Unmount`, `SetDefenderExclusion`, and `SetVolumeLabel` require only signed `aim_ll.exe` Authenticode so unsigned drift never blocks teardown, Defender toggles, or label edits.
5. **Never Auto-Retry `1223`**: If Click-1 or UAC (`1223`) is denied, stop and ask whether to retry.
6. **Honor Active Locks**: Never delete, rebuild, unmount, `MoveDriveLetter`, or change `rootSubfolder` while `.build-locks\*.json` or `plugins\*\.locks\*.json` locks are live.

---

## 3. Build & Shell CLI Usage

Tools live at `<plugin-root>\tools\` (sibling to `skills\cached-ram-build\SKILL.md`; default `$HOME\.gemini\config\plugins\cached-ram-build`).

### Execution Rules
- **Host-Wrapper Precedence**: If workspace/user rules define a host wrapper (e.g., `Invoke-ProjectBuild.ps1` in `$HOME\Documents\AgentTooling`), **always use it** instead of `Invoke-CachedBuild.ps1` so host guards stay enforced.
- **Agents Use `Invoke-CachedBuild.ps1`**: Each `run_command` runs in a fresh shell; use `Invoke-CachedBuild.ps1` (`Enter-BuildEnv.ps1` is for interactive human shells only).
- **Explicit `-AllowSsdFallback`**: If `Invoke-CachedBuild.ps1` fails fast (`unmounted`, `reboot_required`, `provisioning`, `rebuilding`), **ask the user first** before adding `-AllowSsdFallback`.

### CLI Commands
```powershell
$tools = "<plugin-root>\tools"

# Single build (git worktrees, git clones, or non-git folders)
& "$tools\Invoke-CachedBuild.ps1" -- pio run
& "$tools\Invoke-CachedBuild.ps1" -ProjectPath "C:\path\to\project" -NoCache -- cmake --build build
& "$tools\Invoke-CachedBuild.ps1" -RefreshDeps -- pio run      # new versioned lib_deps generation
& "$tools\Invoke-CachedBuild.ps1" -IsolatedDeps -- pio run     # bypass & unlink shared lib_deps pool

# Interactive human shell (must dot-source)
. "$tools\Enter-BuildEnv.ps1" -ProjectPath "."
Exit-BuildEnv

# Maintenance (read-only status by default)
& "$tools\Manage-BuildRamDisk.ps1"
& "$tools\Manage-BuildRamDisk.ps1" -Attach -Migrate
& "$tools\Manage-BuildRamDisk.ps1" -Prune
& "$tools\Manage-BuildRamDisk.ps1" -Detach -ProjectPath "."
```
- **Dormant / Fast-Path / Serialization**: `dormant` passes through to SSD builds; compile-free commands (`nobuild`, `erase`, `clean`/`fullclean`, `pio_hub4com_rfc2217.py`) and upload fast-paths (`--disable-auto-clean -t upload`/`uploadfs`) skip VM warm-up while keeping `.build-locks\` active. Concurrent builds serialize via `Local\Antigravity-CRB-Build-*`.

---

## 4. Diagnostics & Troubleshooting

1. **Inspect Status & Data Paths**: Run `& "<plugin-root>\tools\Manage-BuildRamDisk.ps1"` (or read `%ANTIGRAVITY_APP_DATA_DIR%\sidecar_data\cached-ram-build\manager\data\config.json`, fallback `$HOME\.gemini\antigravity\...`; `ANTIGRAVITY_EXECUTABLE_DATA_DIR` is never read). User temporary files live under `<RamRoot>\temp\<userKey>\`.
2. **Common Failures**:
   - **`unmounted` / `reboot_required`**: Direct user to `[Cached RAM Build](sidecar://cached-ram-build/manager/)` for **Remount** or **Finish Mount After Reboot** (or ask before `-AllowSsdFallback`).
   - **Active lock / `409 Conflict`**: Wait for `Invoke-CachedBuild.ps1`, run `Exit-BuildEnv`, or stop the holding plugin consumer; never delete lock files manually.
   - **Trust / Signature (`AIM_TRUST_CONFIRM_REQUIRED`, `AIM_PINNED_UNAVAILABLE`, `signature_invalid`, `AIM_UNPINNED_INSTALLER`)**: Direct user to `[Cached RAM Build](sidecar://cached-ram-build/manager/)` trust prompt (**Clean Reinstall**, **Clean Uninstall**, or **Trust** — never offered for `signature_invalid`), or select `Latest` / `Local` in Dormant Advanced.
   - **Provisioner Bootstrap / Air-Gapped / Offline Sync**: On first run (or if `C:\Program Files\CachedRamBuild\` fails integrity checks), the next elevated action bootstraps `v<sidecarVersion>` over locked-down GitHub HTTPS + `SHA256SUMS.txt`. In air-gapped environments (or before a release tag exists), extract `CRB-Provisioner.zip` after verifying `SHA256SUMS.txt` and run `powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\Elevated-AimProvisioner.ps1 -Action InstallSelf -InstallDir 'C:\Program Files\CachedRamBuild'` as Administrator (`InstallSelf` strips `:Zone.Identifier` safely). For local worktree dev testing, register with `Register-Plugin.ps1 -LinkSource -TestOnlyTrustSource` (installs to `%LOCALAPPDATA%\CachedRamBuild-Test\` and never touches `%ProgramFiles%`).
   - **Exit `1223` / `1201` / `1202`–`1207` / `1460`**: `1223` = UAC denied; `1201` = request cancelled; `1207` = process terminated; `1202`–`1206` / `1460` = broker, runner, validation, or timeout failure in `[Elevated Execution](sidecar://elevated-exec/broker/)`.

---

## 5. RAMDisk-Resident Checkouts Safety Note

- `Invoke-CachedBuild.ps1` and `Enter-BuildEnv.ps1` support `-ProjectPath` on the RAMDisk itself (e.g., single-session ephemeral or throwaway checkouts under `<ActiveRamDrive>:\worktrees\...`).
- **Safety rules**:
  1. **Never** place source checkouts inside managed folders (`<RamRoot>\builds\`, `<RamRoot>\cache\`, `<RamRoot>\plugins\`, `<RamRoot>\temp\`): `Clear Caches`, `Delete`, and `Prune Orphans` wipe them; `Rebuild` preserves managed trees only when data-preserving migration (`TempRamDisk` / `OnDisk`) is enabled, **while `<RamRoot>\temp\` is always wiped** even during data-preserving `Rebuild` or `MoveDriveLetter`.
  2. **Never** keep unpushed work on a volatile RAMDisk (lost on reboot or power loss).
