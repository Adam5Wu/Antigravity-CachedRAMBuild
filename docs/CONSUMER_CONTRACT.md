# Consumer Contract

External plugins, build wrappers, and host automation scripts integrate with Cached RAM Build (`cached-ram-build`) through the stable filesystem layouts, HTTP endpoints, and PowerShell interfaces documented below.

---

## 1. Data Directory Resolution

CRB isolates its state under the Antigravity app data root (never reading `ANTIGRAVITY_EXECUTABLE_DATA_DIR`):

```text
<ANTIGRAVITY_APP_DATA_DIR>/sidecar_data/cached-ram-build/manager/data/
```

When `ANTIGRAVITY_APP_DATA_DIR` is unset, the root defaults to `$HOME\.gemini\antigravity`. For automated tests, `CACHED_RAM_BUILD_DATA_DIR` overrides the data directory directly.

---

## 2. State & IPC Files

### `config.json` (`schemaVersion: 1`)

Consumers read `config.json` to determine whether the RAMDisk is usable before storing files under `<RamRoot>`.

| Field | Type | Meaning |
|---|---|---|
| `schemaVersion` | integer | Always `1`. |
| `state` | string | One of `dormant`, `provisioning`, `active`, `unmounted`, `rebuilding`, `reboot_required`. |
| `ownershipMode` | string | Either `managed` or `adopted`. |
| `pendingJob` | object or null | Non-null while an exclusive volume or cleanup job holds or awaits locks. Consumers must fall back to SSD when `pendingJob` is non-null. |
| `volume.driveLetter` | string or null | Uppercase drive letter (for example `"R"`) when configured. |
| `build.rootSubfolder` | string | Relative folder under the drive root, or empty string `""` for the root itself. |

The effective RAMDisk root is `<volume.driveLetter>:\` when `build.rootSubfolder` is empty, or `<volume.driveLetter>:\<build.rootSubfolder>`.

### `runtime.json`

Written by the running sidecar manager while its loopback notification server is listening, and removed on clean shutdown.

| Field | Type | Meaning |
|---|---|---|
| `port` | integer | Loopback TCP port (`127.0.0.1`). |
| `token` | string | Bearer token required in the `Authorization` header. |
| `pid` | integer | Process ID of the manager sidecar. |
| `startedAt` | string | ISO-8601 UTC start timestamp. |

---

## 3. Loopback `/ipc/notify`

Consumers that create or remove lock files under `<RamRoot>\plugins\<pluginName>\.locks\` notify the sidecar via `POST http://127.0.0.1:<port>/ipc/notify` with `Authorization: Bearer <token>` and a JSON body under 256 KiB:

```json
{
  "event": "plugin-lock-change",
  "plugin": "serial-monitor",
  "state": "active"
}
```

Accepted `event` values: `build-start`, `build-end`, `shell-start`, `shell-end`, `plugin-lock-change`, and `projects-change`. Unknown events return HTTP `400`; invalid tokens return HTTP `401`.

---

## 4. Plugin Lock & Data Layout (`<RamRoot>\plugins\`)

External plugins store shared data under `<RamRoot>\plugins\<pluginName>\` and place per-process JSON lock files in `.locks\<pid>-<startFileTimeUtc>[-<kind>-<nonce8>].json`:

```json
{
  "pid": 12345,
  "startFileTimeUtc": "133800000000000000",
  "plugin": "serial-monitor",
  "kind": "monitor",
  "reason": "rfc2217://127.0.0.1:3030"
}
```

- **Publish-then-check**: Write the lock file first, then re-read `config.json`. If `pendingJob` became non-null or `state` is no longer `active`, delete the lock file and fall back to local disk.
- **Process identity**: `startFileTimeUtc` must be the Win32 `GetProcessTimes` creation timestamp formatted as a decimal string. Access-denied processes fail closed as live.
- **Preservation guarantee**: `Clear Caches`, `Clear Deps`, and `Prune Orphans` never modify `<RamRoot>\plugins\`.

---

## 5. Multi-User Temporary Directories & Environment Variables

Under steady-state permissions, `<RamRoot>\temp` allows authenticated users to create their own private subdirectory without listing or deleting other users' temp trees.

- User temp root: `<RamRoot>\temp\<userKey>` (from `Get-SanitizedCrbUserKey` / `sanitizeCrbUserKey`, formatted as `<safeUsername>_<rid>`).
- Per-user ccache temp dir: `<RamRoot>\temp\<userKey>\ccache`.
- Wrapper environment variables set during builds: `TEMP`, `TMP`, `CCACHE_DIR`, `CCACHE_TEMPDIR`, `CCACHE_MAXSIZE`, `CRB_CCACHE_EXE`, `SCCACHE_DIR`, `GOCACHE`, `RUSTC_WRAPPER`, and `PLATFORMIO_EXTRA_SCRIPTS`.

---

## 6. Tooling Entrypoints (`tools\`)

External workflow helpers dot-source `<pluginRoot>\tools\_RamBuildCommon.ps1` (or `_BuildEnvCommon.ps1`) and invoke the CLI scripts:

- `Invoke-CachedBuild.ps1`: Subprocess-scoped build runner (`-ProjectPath`, `-BuildDirs`, `-AllowSsdFallback`, `-NoCache`, `-RefreshDeps`, `-IsolatedDeps`, `-Stats`, `-SkipMemWarmup`, `-- <command>`).
- `Enter-BuildEnv.ps1`: Interactive dot-sourced shell session defining `Exit-BuildEnv`, `Invoke-VmMemoryWarmup`, and a scoped `prompt` override.
- `Manage-BuildRamDisk.ps1`: Status, `-Attach`, `-Migrate`, `-Prune`, `-Detach`, and `-PassThru`.

Backward-compatible global PowerShell aliases are exported for legacy helper names (`Prepare-ProjectBuildEnv`, `Apply-CrbEnvOverrides`, `Acquire-RamBuildLock`, `Release-RamBuildLock`, `Upsert-CrbProjectEntry`, `Ensure-ProjectBuildJunctions`, `Normalize-RamDiskRoot`).
