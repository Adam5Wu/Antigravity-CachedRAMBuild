# Security Model (`cached-ram-build` v1.2.0)

`cached-ram-build` enforces strict privilege separation between Medium-IL build/UI components and High-IL Windows volume/driver administration, pairing `Antigravity-ElevatedExecution` (`elevated-exec`) with cryptographic binary pinning, admin-only staging ACLs, TOCTOU-resistant verification, and injection-free subprocess invocation.

---

## 1. Trust Boundary & Privilege Separation

```text
CLI Wrappers / Build Processes (Medium IL)
  ──[config.json, projects.json, Loopback /ipc/notify]──>
Sidecar Manager (sidecars/manager/, Medium IL)
  ──[POST /ipc/requests + Bearer Token -> elevated-exec Click-1 + Windows UAC Click-2]──>
Elevated-AimProvisioner.ps1 (High IL, HKLM-only PATH, isolated TEMP)
```

- **Medium-IL Cannot Self-Elevate**: All High-IL operations (`Install`, `Mount`, `Rebuild`, `SetDefenderExclusion`, `Unmount`, `UninstallAll`) pass through `elevated-exec` (`Click-1` confirmation modal/panel + Windows `consent.exe` UAC `Click-2`).
- **Self-Contained High-IL Provisioner (`tools/Elevated-AimProvisioner.ps1`)**:
  - Single self-contained `.ps1` file with **zero** relative dot-sourcing of mutable library files, **zero** `[bool]` parameters (`[switch]`/`[int]`/`[string]` only), explicit `exit $exitCode`, and `Get-System32ToolPath` (`expand.exe`, `sc.exe`, `icacls.exe`, `taskkill.exe`) resolution under `%SystemRoot%\System32`.
  - Locks `$env:PATH` to `HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Environment` (`Initialize-HighIlHklmPath`), uses `[System.Diagnostics.ProcessStartInfo]` with MSVCRT-safe argument quoting (`Format-NativeProcessArguments`), and kills hung child process trees via `taskkill.exe /T /F /PID` on timeout.
  - Holds `Global\Antigravity-CRB-Provisioner-Active` (granting `SYNCHRONIZE` right to `-UserSid`, falling back to `Local\` only in non-Session-0 test contexts) so sidecar restarts never clear `pendingJob` while an elevated wipe/rebuild is actively executing.
- **No Unattended UAC Retries**: Denied `Click-1` / UAC (`1223`) fails closed without auto-retrying, and managed unmount runs `invokeElevatedProvisioner` **before** detaching project junctions so denials preserve active junctions.

---

## 2. AIM Toolkit Verification, Binary Pinning & `-AllowUnpinnedAimVersion`

AIM Toolkit ships signed Arsenal/Microsoft components alongside unsigned GUI/service executables (`config.exe`, `RamDiskUI.exe`, `RamDyn.exe`, `AIMtk-svc.exe`, `AIMtk-Dlg.exe`, `MountImg.exe`). `Elevated-AimProvisioner.ps1` verifies both layers:

1. **Authenticode Verification (`Test-AimAuthenticodeSubject`)**:
   - `aim_ll.exe`, `aim_cli.exe`, `aimapi.dll`: requires `SignatureStatus.Valid` with signer CN `Arsenal Consulting, Inc.`
   - `driver\Win10\x64\phdskmnt.sys`: requires `SignatureStatus.Valid` with signer CN `Microsoft Windows Hardware Compatibility Publisher`.
2. **Pinned SHA-256 Manifest (`$script:PinnedAimBinaryHashes` / `Assert-PinnedAimBinary`)**:
   - Verified on **both** extracted CAB payloads (`Expand-VerifiedAimPackage`) and installed binaries in `C:\Program Files\AIM Toolkit\` (`Assert-AimToolkitInstalled`, `Invoke-VerifiedAimInstaller`):
     - `config.exe`: `75FA96818D6122FD2F6496D168ADD83637E4D62B8F8FE293A8C4D1B5950D802D`
     - `RamDiskUI.exe`: `294C6FEB7A7B5C4BD0A24BB855F05605D03540C47F40D0CA4761B8C7489A94C7`
     - `RamDyn.exe`: `D3AD871D5FA825CA93E52EA133F8F66101267859D30F58BC3F7CA87E5AAAED8B`
     - `AIMtk-svc.exe`: `F2E0F0D029A6C1DD551136F2E68FEA3CB4DA82026844235DE8443FCFD8827219`
     - `AIMtk-Dlg.exe`: `096293F2B09E3FAD98271506B534C9BF67AD4428083DBE776E46AB6DB329969D`
     - `MountImg.exe`: `7169EA487B8F9787D615AE709C3D82B4EEE5D6850E113A07AF586D0C17AE44D9`
   - Without `-AllowUnpinnedAimVersion`, any missing or mismatched hash fails closed with `AIM_UNPINNED_VERSION: <binary> sha256=<actual> is not in the pinned AIM Toolkit manifest.`
3. **Explicit `-AllowUnpinnedAimVersion` Opt-In & Click-1 Warning**:
   - Intended only when intentionally installing or updating to a newer unpinned AIM Toolkit release.
   - Because these unsigned binaries run at High IL (and `RamDiskUI.exe` is registered as the `LocalSystem` `AIMtkRD` service), opting in trusts the installer's SourceForge `sha256sum` / offline archive digest rather than a pinned binary hash.
   - Requires explicit UI checkbox opt-in (`allowUnpinnedAim: true`) and causes `elevatedClient.mjs` (`buildElevatedReason`) to prepend an unmistakable warning banner to the `elevated-exec` Click-1 `reason`:
     ```text
     [WARNING: UNPINNED AIM VERSION — unsigned AIM binaries (config.exe / RamDiskUI.exe) are NOT in the pinned hash manifest]
     ```

---

## 3. Staging ACLs, Copy-to-Hash TOCTOU & Archive Extraction Defenses

- **Admin-Only Staging Directory (`Assert-AdminOnlyStagingBase`)**:
  - Verifies candidate staging root (`%TEMP%`) is not a reparse point, is owned by `BUILTIN\Administrators` (`S-1-5-32-544`) or `NT AUTHORITY\SYSTEM` (`S-1-5-18`), and grants zero write/create/delete/modify/change-ACL/take-ownership `Allow` ACEs to any non-admin SID.
  - If `%TEMP%` fails this check, falls back to `$env:ProgramData\CachedRamBuild\stage` with inheritance disabled (`SetAccessRuleProtection($true, $false)`) and explicit `FullControl` ACEs for `SYSTEM` and `Administrators` only (rejecting reparse points on parent/target).
- **Single-Copy-Then-Hash TOCTOU Closure (`Expand-VerifiedAimPackage`)**:
  - Validates `$InstallerPath` via `Assert-SafeLocalPathChain` (local fixed/removable drive only, no UNC/device/URI paths, no `..`, no reparse points on any segment, `.zip`/`.cab` extension allowlist).
  - Opens `$safeInstaller` once with `FileShare.Read`, streams it into `$stagedArchive` inside the admin-only `$stageDir` (`FileShare.None`), strips any `:Zone.Identifier` ADS, and computes/verifies SHA-256 **exclusively on `$stagedArchive`** — never re-opening the user-writable source path.
- **Download & Archive Guards (`installer.mjs`, `Expand-VerifiedAimPackage`)**:
  - Sidecar `acquireAimInstaller` rejects `//server/share` and `\\...` UNC paths for `localInstallerPath`, rejects HTML interstitial responses (`<!doctype`/`<html`), verifies `bytes` and `sha256sum`, and validates ZIP central directory entries against rooted paths, drive prefixes, null bytes, and `..` / `.` traversal (`parseZipEntries` + `Test-ZipEntrySafePath`).
  - After `expand.exe <cab> -F:* <extractDir>`, `Assert-SafeExtractedTree` walks every `FileSystemInfo` under `$extractDir` (`SearchOption.AllDirectories`), rejecting any `ReparsePoint`, any resolved path escaping `$extractDir\`, and any unexpected alternate data stream (other than `:$DATA`) on `config.exe`.

---

## 4. Volume, Defender, Service & Reparse-Safe Filesystem Controls

- **AIM-Volume-Restricted Defender Exclusions (`Set-DefenderPathExclusion`)**:
  - Refuses `C:` (`Assert-ValidDriveLetter`) and verifies `$driveUpper` is an active AIM virtual volume (`aim_ll -l` + CIM `VEN_ARSENAL`) before calling `Add-MpPreference` / `Remove-MpPreference` (also allowing registered managed AIM drives via `Test-ManagedAimDriveRegistry` during dismount/cleanup). Arbitrary SSD/USB drives are rejected.
- **`ShellHWDetection` Preservation (`Save`/`Restore-ShellHWDetectionOriginalStart`)**:
  - Saves the pre-existing `HKLM:\SYSTEM\CurrentControlSet\Services\ShellHWDetection\Start` value into `HKLM:\SOFTWARE\AIM-tk\CrbOrigShellHWStart` once before temporarily setting `demand` during mount, restores the original `auto`/`demand`/`disabled` start type on last-disk cleanup, and only calls `Start-Service ShellHWDetection` when the saved original value was `2` (`auto`).
- **Reparse-Safe Deletion & Sizing**:
  - `Remove-DirectoryTreeSafe` (PowerShell) and `deleteDirectorySafe` / `getDirBytesNoFollow` (Node.js) check `ReparsePoint` / `lstatSync().isSymbolicLink()` before descending, unlinking junctions without traversing into target trees and refusing drive roots or empty paths.

---

## 5. Broker Secret Isolation, Input Validation & Subprocess Hygiene

- **Broker `token` / `port` Isolation (`elevatedClient.mjs`, `uiApi.mjs`)**:
  - `detectElevatedExecPrereq()` reads `elevated-exec\broker\data\runtime.json` only inside manager memory when posting to `http://127.0.0.1:<port>/ipc/requests`.
  - `toPublicElevatedExecPrereq()` strips `token` and `port`, exposing only `{ status, ready, runnerPath, runnerExists, remediation }`. `/api/state`, `/api/stream`, `/api/action`, and `GET /` `#crb-initial-state` contain zero broker secrets.
  - `hardenDataDirAcls()` restricts `DATA_DIR` (`runtime.json`, `config.json`, `projects.json`, `downloads/`, `bin/`) to `SYSTEM`, `Administrators`, and the current user SID.
- **Strict Input Allowlists (`config.mjs`, `CrbProjectKey.ps1`, `CrbConfig.ps1`)**:
  - `validateApplySettings` performs field-by-field validation instead of raw object merging: `validateBooleanStrict` rejects non-booleans (e.g. `"false"`), `validateIntRange` enforces integer bounds, `validateDriveLetter` rejects `C`, `validateRootSubfolder` / `validateExtraDefaultBuildDirs` reject traversal, whitespace, `.git`, reserved Windows device names (`CON`, `NUL`, etc.), and reserved RAMDisk top-level folders (`builds`, `cache`, `temp`, `plugins`), `validateCcachePath` rejects shell metacharacters and non-`ccache(.exe)` targets, and `validatePluginName` / `validateProjectKey` reject `.`, `..`, and dot-only segments.
- **Zero String-Interpolated PowerShell (`fsSafe.mjs`, `ps/*.ps1`)**:
  - Sidecar helpers never interpolate paths or user strings into PowerShell source (`esc()` eliminated). Arguments are serialized as UTF-8 JSON, Base64-encoded into `CRB_PS_ARGS_B64`, and decoded inside static `sidecars/manager/ps/*.ps1` scripts — preventing injection and surviving Unicode/typographic quotes (`U+2018`–`U+201B`) in repo paths.
- **Registration & Shim Safety (`Register-Plugin.ps1`)**:
  - `Assert-SafePluginRoot` refuses to modify or prune existing non-empty directories outside `$HOME\.gemini\config\plugins\` unless they already contain a `cached-ram-build` `plugin.json` or `-Force` is supplied.
  - `-InstallAgentToolingShims` checks the `Resolve-CrbShimPluginToolsDir` marker before overwriting existing scripts unless `-Force` is passed.
