# Consumer Contract

External plugins, build wrappers, and automation scripts integrate with Cached RAM Build (`cached-ram-build`) through the stable filesystem layouts, HTTP endpoints, and PowerShell interfaces documented below.

---

## Data Directory Resolution

CRB stores its runtime state under the Antigravity app data root (never reading `ANTIGRAVITY_EXECUTABLE_DATA_DIR`):

```text
<ANTIGRAVITY_APP_DATA_DIR>/sidecar_data/cached-ram-build/manager/data/
```

When `ANTIGRAVITY_APP_DATA_DIR` is unset, the root defaults to `$HOME\.gemini\antigravity`. For automated tests, `CACHED_RAM_BUILD_DATA_DIR` overrides the data directory directly.

---

## State & IPC Files

### config.json (schemaVersion 1)

Consumers read `config.json` to determine whether the RAMDisk is active before storing files under the effective RAMDisk root.

| Field | Type | Meaning |
|---|---|---|
| schemaVersion | integer | Always 1. |
| state | string | One of dormant, provisioning, active, unmounted, rebuilding, or reboot_required. |
| ownershipMode | string | Either managed or adopted. |
| pendingJob | object or null | Non-null while an exclusive volume or cleanup job holds or awaits locks. Consumers must fall back to SSD when non-null. |
| volume.driveLetter | string or null | Uppercase drive letter (for example R) when configured. |
| build.rootSubfolder | string | Relative folder under the drive root, or empty string for the drive root itself. |

The effective RAMDisk root is `<driveLetter>:\` when `rootSubfolder` is empty, or `<driveLetter>:\<rootSubfolder>`.

### runtime.json

Written by the running sidecar manager while its loopback notification server is listening, and removed on clean shutdown.

| Field | Type | Meaning |
|---|---|---|
| port | integer | Loopback TCP port (127.0.0.1). |
| token | string | Bearer token required in the Authorization header. |
| pid | integer | Process ID of the manager sidecar. |
| startedAt | string | ISO-8601 UTC start timestamp. |

---

## Loopback Notifications

Consumers that create or remove lock files notify the sidecar via POST to `http://127.0.0.1:<port>/ipc/notify` with a Bearer Authorization header and a JSON body under 256 KiB:

```json
{
  "event": "plugin-lock-change",
  "plugin": "serial-monitor",
  "state": "active"
}
```

Test runners send test lock updates with `"event": "test-lock-change"`, `"project"`, and `"state"` (`active` or `idle`). Accepted event values are build-start, build-end, shell-start, shell-end, plugin-lock-change, test-lock-change, and projects-change. Unknown events return HTTP 400; invalid tokens return HTTP 401.

---

## Plugin Lock & Data Layout

External plugins store shared data under `<RamRoot>\plugins\<pluginName>\` and place per-process JSON lock files under `.locks\<pid>-<startFileTimeUtc>[-<kind>-<nonce8>].json`:

```json
{
  "pid": 12345,
  "startFileTimeUtc": "133800000000000000",
  "plugin": "serial-monitor",
  "kind": "monitor",
  "reason": "rfc2217://127.0.0.1:3030"
}
```

- **Publish-then-check**: Write the lock file first, then re-read `config.json`. If `pendingJob` became non-null or state is no longer active, delete the lock file and fall back to local disk.
- **Process identity**: `startFileTimeUtc` must be the Win32 `GetProcessTimes` creation timestamp formatted as a decimal string. Access-denied processes fail closed as live.
- **Preservation guarantee**: Clear Caches, Clear Deps, and Prune Orphans never modify `<RamRoot>\plugins\`.

---

## Ephemeral Test Scratch & Lock Layout

Any project or test runner can acquire isolated ephemeral RAMDisk scratch under `<RamRoot>\tests\` without creating build junctions.

- **Two-part layout**: `<RamRoot>\tests\.locks\` holds per-process lock files readable across users, while `<RamRoot>\tests\<userKey>\<project>-<yyyyMMdd-HHmmss>-<nonce6>\` isolates per-run scratch inside a private user directory.
- **Lock filename and payload**: Locks use `<pid>-<startFileTimeUtc>-test-<nonce8>.json` written atomically as UTF-8 without BOM:

```json
{
  "pid": 12345,
  "startFileTimeUtc": "133800000000000000",
  "kind": "test",
  "nonce": "a1b2c3d4",
  "project": "my-project",
  "userKey": "user_1001",
  "runDir": "my-project-20261227-114000-f9e8d7",
  "startedAt": "2026-12-27T03:40:00.000Z"
}
```

- **Sanitization and reparse checks**: Project names allow alphanumeric characters, dots, underscores, and hyphens (trimmed of leading or trailing dots and underscores, capped at 64 characters, rejecting Windows reserved device stems, defaulting to test). Consumers must verify `tests`, `tests\.locks`, `tests\<userKey>`, and the run directory are not reparse points before creating or writing.
- **Publish-then-check and space threshold**: Preflight requires active state, null pendingJob, valid non-C drive letter, valid rootSubfolder, writable locks directory, and sufficient free space. Passing `-MinFreeMB 0` (the `Invoke-CachedTest.ps1` default) syncs the threshold dynamically with `config.json` `build.lowSpaceWarnPct` (5–20%, default 10%); a positive `-MinFreeMB` overrides it explicitly. Write the lock atomically, re-read config.json, create the run directory, and send a best-effort `test-lock-change` active notification.
- **Fail-closed `hasUnresolvedTestLocks` cleanup**: On teardown, remove the run directory and own lock file, run TOCTOU-safe lazy orphan cleanup (enumerate candidate directories first, read locks second, delete dead locks owned by the current user, and delete unreferenced directories older than 10 seconds), and send an idle notification. If any lock file is unparseable or live without a `runDir` field, `hasUnresolvedTestLocks` fails closed and aborts directory pruning in both lazy cleanup and Clear Caches. Verified live and access-denied test locks block volume unmount, rebuild, root subfolder move, and uninstall.
- **Environment wiring and re-entrancy**: Active test runs set `TEMP` and `TMP` to the run directory, preserve the original fixed-disk path in `CRB_TEST_FIXED_TEMP_DIR` and `AGY_TEST_FIXED_TEMP_DIR`, and set `AGY_TEST_RAM_SCRATCH_ACTIVE` to 1 so nested child processes do not double-acquire.

---

## Multi-User Temporary Directories, Auto-Layout & Environment Variables

Under the 4-role / 3-boundary steady-state NTFS ACL model, `<RamRoot>\temp` and `<RamRoot>\tests` grant `BUILTIN\Users` non-inheritable ReadAndExecute (`This folder only`) and `Authenticated Users` non-inheritable CreateFiles and CreateDirectories (`This folder only`), while per-user `<RamRoot>\temp\<userKey>` and `<RamRoot>\tests\<userKey>` stay private to the creating user, SYSTEM, and Administrators. `<RamRoot>\tests\.locks` grants `BUILTIN\Users` inherited ReadAndExecute and `Authenticated Users` non-inheritable CreateFiles so consumers can read all lock files without modifying another user's locks.

On active Managed and Adopted volumes, the sidecar automatically recreates missing layout directories (including `rootSubfolder`, builds, `cache\ccache`, plugins, temp, tests, `tests\.locks`, and current-user scratch directories) on startup after any active `InitVolumeAcl` boot-hook mutex settles. Managed volumes also auto-initialize steady-state ACLs on post-reboot mount via AIM `RunObject` (`InitVolumeAcl`).

- User temp and test roots: `<RamRoot>\temp\<userKey>` and `<RamRoot>\tests\<userKey>` (generated by `Get-SanitizedCrbUserKey` and `sanitizeCrbUserKey` as lowercase sanitized name plus SID RID), with per-user ccache temp at `<RamRoot>\temp\<userKey>\ccache`.
- Wrapper environment variables injected during active builds: TEMP, TMP, `CCACHE_DIR`, `CCACHE_TEMPDIR`, `CCACHE_MAXSIZE`, `CRB_CCACHE_EXE`, SCCACHE_DIR, GOCACHE, RUSTC_WRAPPER, and `PLATFORMIO_EXTRA_SCRIPTS`.

---

## Tooling Entrypoints

External workflow helpers dot-source `<pluginRoot>\tools\_RamBuildCommon.ps1` (or `_BuildEnvCommon.ps1`) and invoke `Invoke-CachedBuild.ps1`, `Invoke-CachedTest.ps1`, `Enter-BuildEnv.ps1` (which exports Exit-BuildEnv and a scoped prompt override), or `Manage-BuildRamDisk.ps1` (whose status output reports `TestsMB` and active test lock counts alongside build, cache, plugin, and temp usage).

Backward-compatible dot-sourced PowerShell aliases are exported for legacy helper names: Prepare-ProjectBuildEnv, Apply-CrbEnvOverrides, Acquire-RamBuildLock, Release-RamBuildLock, Upsert-CrbProjectEntry, Ensure-ProjectBuildJunctions, and Normalize-RamDiskRoot.
