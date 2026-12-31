---
name: cached-ram-build
description: Provision and manage a dynamic AIM NTFS RAMDisk, run zero-disk-wear accelerated builds and isolated tests (Invoke-CachedBuild.ps1 / Invoke-CachedTest.ps1 / Enter-BuildEnv.ps1 / Manage-BuildRamDisk.ps1), pool ccache and PlatformIO libdeps, and inspect build/test/plugin RAMDisk locks in Antigravity on Windows. Activate when configuring a RAMDisk, running accelerated builds or tests, troubleshooting RAMDisk junctions/locks, or opening the Cached RAM Build side panel.
---

# Cached RAM Build (`cached-ram-build`)

Dynamic NTFS RAMDisk manager (AIM Toolkit via Elevated Execution), policy-agnostic build-directory junction wrappers, pooled ccache and versioned PlatformIO dependency acceleration, Hyper-V memory warm-up, and an Auxiliary Side Pane for Google Antigravity on Windows. For full CLI flags and architecture details, see [README.md](../../README.md) and [Consumer Contract](../../docs/CONSUMER_CONTRACT.md).

---

## Opening Side Panels

Use clickable sidecar links when directing the user to manage the RAMDisk or approve UAC:

- **Cached RAM Build**: `[Cached RAM Build](sidecar://cached-ram-build/manager/)`
- **Elevated Execution** (required for volume lifecycle, settings/ACL repair, driver updates, or uninstall): `[Elevated Execution](sidecar://elevated-exec/broker/)`

---

## Elevation & Lifecycle Rules

1. **Dormant by Default**: Registering the plugin makes zero disk, service, or registry changes; provisioning happens only through the Cached RAM Build side panel.
2. **Existing Disk Adoption (Zero UAC, Zero Wipe)**: Existing AIM virtual disks are detected automatically and adopted without UAC or wiping files.
3. **Never Run Raw Elevated AIM Commands**: High-IL operations must run through admin-protected `C:\Program Files\CachedRamBuild\Elevated-AimProvisioner.ps1` via Elevated Execution (High-IL scripts are excluded from installed plugin bundles). Never invoke `config.exe`, `aim_ll.exe`, or `Start-Process -Verb RunAs` directly.
4. **Catalog-Driven Trust & Authenticode**: Authoritative catalog entries in `trusted-aim-releases.json` govern pinned releases and silent auto-seeding, while untrusted background discovery caches prompt High-IL catalog sync before use. Resolve unrecorded or drifted trust states in the side panel trust dialog; Authenticode verification is never bypassable. Dismount, Defender exclusion, and label edits require only signed `aim_ll.exe` Authenticode.
5. **Never Auto-Retry Cancellations**: If Click-1 or UAC (exit `1223`) is denied, stop and ask the user whether to retry.
6. **Honor Active Locks**: Never delete, rebuild, unmount, move drive letters, or rename the root subfolder while active build, test (including PID-free pinned test locks under `tests\.locks\pin-*.json`), or plugin locks exist. Use the Cached RAM Build panel to unpin or directly Delete a current-user pinned test run before running volume-level operations.

---

## Build & Shell CLI Usage

Wrapper scripts live under `<plugin-root>\tools\` (sibling to `skills\cached-ram-build\SKILL.md`, default `$HOME\.gemini\config\plugins\cached-ram-build`).

- **Host-Wrapper Precedence**: If workspace or user rules configure a repository host wrapper (such as `Invoke-ProjectBuild.ps1` or `Invoke-ProjectTest.ps1`), always prefer it over raw `Invoke-CachedBuild.ps1` or `Invoke-CachedTest.ps1`.
- **Agents Use `Invoke-CachedBuild.ps1` and `Invoke-CachedTest.ps1`**: Each shell command starts a fresh process; use `Invoke-CachedBuild.ps1` for builds (`Enter-BuildEnv.ps1` is for interactive human shells only) and `Invoke-CachedTest.ps1` to scope test temp directories into `<RamRoot>\tests\` without creating junctions (safe in canonical clones, worktrees, and non-Git folders).
- **Failed Test Retention & `-AlwaysClean`**: Passing test runs wipe their scratch directory immediately, while failing runs (including uncaught runner exceptions) retain `<RamRoot>\tests\<userKey>\<runDir>` for 10 minutes with `.crb-retained.json` so logs and artifacts can be inspected or pinned in the side panel (note that scripts whose own `finally` block deletes an inner subfolder leave only `.crb-retained.json` and remaining files). Pass `-AlwaysClean` (or set `AGY_TEST_ALWAYS_CLEAN=1`) for immediate cleanup on failure. Because `Invoke-AgyTestOrphanGc` is retired, headless failures created while the sidecar is closed persist until the sidecar starts, Clear Caches runs, or reboot.
- **RAMDisk-Resident Manual Build Guide**: Build setup and junction relinking eagerly write `<RamBuildRoot>\Manual-Build-Guide.md` for both Git and non-Git projects (zero `.git/info/exclude` or source-tree writes). Open it via the **Guide** button in the panel's Cached Builds section.
- **Explicit Disk Fallback**: If active builds fail because the volume is unmounted, rebuilding, or awaiting reboot, ask the user before passing `-AllowDiskFallback`.

```powershell
$tools = "<plugin-root>\tools"
& "$tools\Invoke-CachedBuild.ps1" -- pio run
& "$tools\Invoke-CachedTest.ps1" -- pytest
& "$tools\Invoke-CachedTest.ps1" -AlwaysClean -- pytest
& "$tools\Manage-BuildRamDisk.ps1" -Status
```

Dormant mode passes through to disk builds; compile-free commands (clean, erase, upload fast-paths) skip Hyper-V warm-up while keeping process locks active. Concurrent builds serialize via `Local\Antigravity-CRB-Build-*`.

---

## Data Resolution & Diagnostics

1. **Data Directory**: State files (`config.json`, `projects.json`, `runtime.json`) reside under `%ANTIGRAVITY_APP_DATA_DIR%\sidecar_data\cached-ram-build\manager\data\` (defaulting to `$HOME\.gemini\antigravity\...`, overridden in tests via `CACHED_RAM_BUILD_DATA_DIR`; `ANTIGRAVITY_EXECUTABLE_DATA_DIR` is never read). User temporary and test run directories live under `<RamRoot>\temp\<userKey>\` and `<RamRoot>\tests\<userKey>\`.
2. **Common Failures**:
   - **Unmounted or Reboot Required**: Direct the user to the side panel for Remount or Finish Mount After Reboot, or ask before `-AllowDiskFallback`.
   - **Active Lock / 409 Conflict**: Wait for running builds or tests, run `Exit-BuildEnv` in open shells, unpin or delete pinned test runs in the side panel, or stop holding plugin consumers; never remove lock files manually. `Manage-BuildRamDisk.ps1 -Status` reports total `TestLocks` and `PinnedTestLocks`.
   - **Boot Auto-Init & ACL Drift**: Managed volumes auto-reapply steady-state ACLs on post-reboot mount via `C:\ProgramData\CachedRamBuild\boot\boot-<Drive>.cmd`, and sidecar startup recreates missing layout directories once boot finishes. When `aclDrift` lights the Settings gear dot, direct the user to **Settings → Repair Permissions** (non-blocking on volume locks); if `cimOnly` is reported, live permissions are repaired and Remount or Rebuild is required for boot auto-init. Check the Windows `Application` Event Log (source `CachedRamBuild`) on boot failures.
   - **Trust / Signature Errors**: Direct the user to the side panel trust dialog (Clean Reinstall, Clean Uninstall, or Trust where offered).
   - **Bootstrap / Air-Gapped Install**: If Program Files provisioner verification fails, the next elevated action bootstraps over locked-down HTTPS, or an Administrator can install `CRB-Provisioner.zip` manually with `-Action InstallSelf`.
   - **Elevated Execution Exit Codes**: `1223` = UAC denied; `1201` = request cancelled; `1203` = sidecar unavailable or `ELEVATED_PROTOCOL_UNSUPPORTED` (update `elevated-exec` to v2.0.0+); `1207` = process terminated; `1202`, `1204`–`1206`, or `1460` = broker, runner, validation, or timeout failure in `[Elevated Execution](sidecar://elevated-exec/broker/)`.

---

## RAMDisk-Resident Checkouts Safety Note

Wrappers support projects residing directly on an active RAMDisk, provided source checkouts are never placed inside managed subdirectories (builds, cache, plugins, temp, tests). Clear Caches, Delete, and Prune Orphans wipe managed build, cache, temp, and unpinned/unlocked test trees (preserving running and pinned test runs), temp and test directories are never preserved across rebuilds or drive-letter moves, and unpushed volatile work on RAMDisk does not survive reboot or power loss.
