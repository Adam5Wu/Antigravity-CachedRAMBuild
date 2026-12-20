# Security Model (`cached-ram-build` v1.3.0)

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

## 2. AIM Toolkit Verification, Pinned Archive Default & HKLM Canonical Manifest (Model 5B)

AIM Toolkit (`v77` on SourceForge) bundles commercially signed Arsenal Image Mounter components (`phdskmnt.sys`, `aim_ll.exe`, `aim_cli.exe`, `aimapi.dll`) alongside unsigned Win32 utilities (`config.exe`, `RamDiskUI.exe`, `RamDyn.exe`, `AIMtk-svc.exe`, `AIMtk-Dlg.exe`, `MountImg.exe`). Keeping `RamDyn.exe` is required for dynamic thin-provisioned RAMDisks with `SCSIOP_UNMAP` (TRIM), which `aim_ll.exe` (`TypeVM`/`AWEAlloc`) does not support. `Elevated-AimProvisioner.ps1` enforces a layered trust model:

1. **Pinned Release Archive Default (`20260420`) & `-AllowUnpinnedInstaller`**:
   - By default, both `sidecars/manager/installer.mjs` (`PINNED_AIM_RELEASE`) and `tools/Elevated-AimProvisioner.ps1` pin AIM Toolkit release **`20260420`** (`AIMtk.zip`, `2115314` bytes, SHA-256 `83b88e533dd10917ee38e6b2de3181c7dabb830c9afc76cea366ddc662bbc400`).
   - `Expand-VerifiedAimPackage` verifies the staged archive against `-ExpectedSha256` and, unless `-AllowUnpinnedInstaller` is explicitly passed, enforces the pinned `20260420` archive digest; non-pinned archives fail closed with `AIM_UNPINNED_INSTALLER: archive sha256=<actual> does not match pinned AIM Toolkit release 20260420 (<pinned>).`
   - Opting into an unpinned release (`aimSource: 'latest'` or `'local'` with `allowUnpinnedInstaller: true`) is restricted to explicit Dormant Advanced or conditional Settings Update UI flows and causes `elevatedClient.mjs` (`buildElevatedReason`) to prepend an unmistakable warning banner + short archive SHA-256 to the `elevated-exec` Click-1 `reason`:
     ```text
     [WARNING: UNPINNED AIM INSTALLER — installing non-pinned AIM Toolkit archive (unsigned config.exe / RamDiskUI.exe / RamDyn.exe)]
     ```
2. **Unconditional Authenticode Verification (`Test-AimAuthenticodeSubject`, `Test-InstalledAimAuthenticode`, `Test-AimLlSigned`)**:
   - **Never bypassable** by `-AllowUnpinnedInstaller`, `-RefreshTrustedAimHashes`, or any UI flag.
   - `aim_ll.exe`, `aim_cli.exe`, and `aimapi.dll` must have `SignatureStatus.Valid` with signer `CN="Arsenal Consulting, Inc."`.
   - `phdskmnt.sys` (extracted `driver\Win10\x64\phdskmnt.sys` and installed `%SystemRoot%\System32\drivers\phdskmnt.sys`) must have `SignatureStatus.Valid` with signer `CN="Microsoft Windows Hardware Compatibility Publisher"`.
   - Reparse points on `C:\Program Files\AIM Toolkit`, `%SystemRoot%\System32\drivers`, and every inspected binary path fail closed (`signature_invalid`).
3. **High-IL HKLM Canonical Manifest Trust Store (`HKLM:\SOFTWARE\CachedRamBuild\TrustedAimDigests`) & Pinned 10-File Auto-Seed**:
   - Stored in the 64-bit registry view separately from `HKLM:\SOFTWARE\AIM-tk` so `config.exe` installs, upgrades, and uninstalls cannot clobber CRB trust state.
   - Both `Elevated-AimProvisioner.ps1` (`$script:PinnedAimInstalledFiles`) and `sidecars/manager/ps/detect-env.ps1` / `installer.mjs` (`PINNED_AIM_INSTALLED_FILES`) embed the exact 10-file installed SHA-256 manifest for pinned release `20260420` (all 9 top-level `*.exe`/`*.dll` + `driver:phdskmnt.sys`).
   - When no HKLM record exists yet (`unrecorded`) and live on-disk binaries pass Authenticode **and** match all 10 pinned `20260420` digests with zero extra files, `detect-env.ps1` reports `status: 'verified'` (`needsHklmSeed: true`) and High-IL `Assert-InstalledAimTrusted` silently auto-seeds `TrustedAimDigests` (`TrustSource = 'pinned-install'`). Conversely, `Invoke-VerifiedAimInstaller` asserts the post-install snapshot matches the pinned manifest after a pinned install (`AIM_PINNED_POST_INSTALL_MISMATCH`) so leftover/planted DLLs cannot be blessed as `pinned-install`.
   - Upon verified install (`Invoke-VerifiedAimInstaller`) or explicit trust refresh, High IL records `SchemaVersion`, `DisplayVersion`, `RecordedAtUtc`, `TrustSource` (`'pinned-install' | 'unpinned-install' | 'refreshed'`), `InstallerSha256`, `ManifestSha256`, and a `Files` subkey mapping every `*.exe` and `*.dll` directly under `C:\Program Files\AIM Toolkit\` (lowercased filename, catching unexpected/planted DLLs as well as modified or missing core binaries) plus `driver:phdskmnt.sys` to uppercase 64-hex SHA-256 digests.
   - `ManifestSha256` is the SHA-256 of the UTF-8 (no-BOM) `\n`-joined `Ordinal`-sorted `<key>=<UPPERCASE_SHA256>` manifest.
   - `Assert-InstalledAimTrusted` runs `Test-InstalledAimAuthenticode` first, computes the live `Get-InstalledAimBinarySnapshot`, and fails closed with `AIM_TRUST_UNRECORDED` or `AIM_TRUST_DRIFTED` on any missing record (when not an exact pinned match), manifest mismatch, added/removed/modified file, or core binary absence.
   - Explicit trust refresh requires **both** `-RefreshTrustedAimHashes` and `-ExpectedInstalledDigest <64-hex>` matching the live High-IL `ManifestSha256` (otherwise throwing `AIM_TRUST_DIGEST_MISMATCH`), and causes `buildElevatedReason` to prepend:
     ```text
     [WARNING: REFRESH TRUSTED AIM HASHES — recording modified or unrecorded on-disk AIM binaries into HKLM]
     ```
4. **On-Demand Upstream Spot-Fetch & Staged Verified Clean Re-install (`-CleanReinstall`)**:
   - When an action hits `unrecorded` / `drifted` (excluding `signature_invalid`), `preflightInstalledAimTrust` performs an on-demand, cached SourceForge spot-fetch (`verifyInstalledAgainstUpstream` + `ps/inspect-aim-cab.ps1`) to determine whether upstream `20260420` is unchanged/re-uploaded or whether an unrecorded non-pinned version `V` matches official SourceForge `V`.
   - If the pinned `20260420` archive fails download with size mismatch, SHA-256 mismatch, or HTTP `404`/`410`, the sidecar surfaces HTTP `409` `AIM_PINNED_UNAVAILABLE` with a `resolutionPlan` offering explicit unpinned fallback to `latest`.
   - Passing `-CleanReinstall` (with `-InstallerPath` + `-ExpectedSha256`) invokes `Invoke-StagedCleanAimTeardown`, which **never executes on-disk binaries from `C:\Program Files\AIM Toolkit\`**: it dismounts active disks and uninstalls `phdskmnt` using only the verified staged `aim_ll.exe`, stops/deletes `AIMtkRD` and `AIMtk-svc`, purges `C:\Program Files\AIM Toolkit\` reparse-safely (`Clear-DirectoryContentsReparseSafe`), clears `TrustedAimDigests`, and preserves external persistent `HKLM:\SOFTWARE\AIM-tk` configs during reinstall (or deletes all keys and restores `ShellHWDetection` during verified clean uninstall). `buildElevatedReason` prepends `CLEAN_REINSTALL_WARNING_BANNER` or `CLEAN_UNINSTALL_WARNING_BANNER` plus affected drive letters.
4. **Action-Scoped Verification Matrix**:

| Provisioner Action | Installer Case | Trust & Signature Enforcement |
| :--- | :--- | :--- |
| `Install` | With `-InstallerPath` (`Install` or `-UpdateOnly`) | `Expand-VerifiedAimPackage` (archive SHA-256 + pinned `20260420` check unless `-AllowUnpinnedInstaller` + extracted Authenticode) -> `Invoke-VerifiedAimInstaller` (installed Authenticode + writes `TrustedAimDigests`) -> (`Invoke-MountAimVolume` runs `Assert-InstalledAimTrusted` if mounting). |
| `Install` | Without `-InstallerPath` (reusing existing AIM) | `Assert-InstalledAimTrusted` (honors `-RefreshTrustedAimHashes` + `-ExpectedInstalledDigest`) **before** registry/service writes. |
| `Mount` | N/A | `Assert-InstalledAimTrusted` (honors `-RefreshTrustedAimHashes` + `-ExpectedInstalledDigest`) **before** `Ensure-AimTkRdService`, `Write-AimDriveRegistryKeys`, or `Start-Service AIMtkRD`. |
| `Rebuild` | With `-InstallerPath` | `Expand-VerifiedAimPackage` (before dismount) -> `Invoke-DismountAimVolume` (`Test-AimLlSigned` when `aim_ll.exe` exists or volume/process active) -> `Invoke-VerifiedAimInstaller` (writes `TrustedAimDigests`) -> `Invoke-MountAimVolume`. |
| `Rebuild` | Without `-InstallerPath` | `Assert-InstalledAimTrusted` (honors `-RefreshTrustedAimHashes` + `-ExpectedInstalledDigest`) **before** `Invoke-DismountAimVolume`. |
| `UninstallAll` | `-UninstallDriver:$true` (default) | `Assert-InstalledAimTrusted` **before** `Get-OtherAimDisks` (`aim_ll.exe -l`), dismount, or `config.exe /silentuninstall`; deletes `HKLM:\SOFTWARE\CachedRamBuild\TrustedAimDigests` via `Remove-TrustedAimDigests` after uninstall. |
| `UninstallAll` | `-UninstallDriver:$false` | `Invoke-DismountAimVolume` (`Test-AimLlSigned` on `aim_ll.exe` + `aimapi.dll` + `phdskmnt` service only); unsigned binary drift does **not** block teardown; preserves `TrustedAimDigests`. |
| `Unmount` | N/A | `Invoke-DismountAimVolume` (`Test-AimLlSigned` only); unsigned drift does **not** block volume dismount. |
| `SetDefenderExclusion` | N/A | `Invoke-AimActionSetDefenderExclusion` runs `Test-AimLlSigned` **before** `Set-DefenderPathExclusion`; unsigned drift does **not** block Defender toggles. |

### Accepted Threat-Model Boundary (Medium-IL Pre-Escalation Consent — Model 5B)

- **Known Minor Security Gap**: Under Model 5B, pre-escalation confirmation for unpinned archives (`-AllowUnpinnedInstaller`) and drifted/unrecorded on-disk binaries (`-RefreshTrustedAimHashes`) is gathered in the Medium-IL sidecar UI (`#aim-trust-modal`, `#rebuild-modal`, Dormant Advanced, Settings Update AIM) **before** submitting the request to `elevated-exec`. A compromised local Medium-IL process that already possesses the `elevated-exec` bearer token could programmatically pass `-RefreshTrustedAimHashes` (together with a matching `-ExpectedInstalledDigest`) or `-AllowUnpinnedInstaller` alongside a benign-looking `-Reason` string.
- **Why Local Impact Is Bounded & Mitigations**:
  1. **Admin-Only On-Disk Binary Directory**: Medium IL cannot write to `C:\Program Files\AIM Toolkit\` or `%SystemRoot%\System32\drivers\`. Forging `-RefreshTrustedAimHashes` can therefore only trust binaries an Administrator already placed on disk — it cannot inject attacker-controlled binaries into the AIM Toolkit directory.
  2. **Transparent `elevated-exec` Click-1 Inspection**: `elevated-exec` Click-1 displays the exact script path (`Elevated-AimProvisioner.ps1`) and the full `-ArgumentList` (`-AllowUnpinnedInstaller`, `-RefreshTrustedAimHashes`, `-ExpectedInstalledDigest`, `-InstallerPath`) before Windows UAC (`Click-2`) is triggered, independently of the `-Reason` text.
  3. **Equivalent Local-Token Privilege**: Any local attacker that already controls the Medium-IL session and holds the `elevated-exec` bearer token can already submit arbitrary `-ScriptBlock` payloads to `elevated-exec` directly, making Click-1 script/argument inspection the primary local defense boundary.
  4. **Unbypassable Authenticode & Digest Binding**: Arsenal/WHQL Authenticode checks (`Test-InstalledAimAuthenticode` / `Test-AimAuthenticodeSubject`) are never bypassable (`signature_invalid` always fails closed with HTTP `409` / High-IL error), and `-ExpectedInstalledDigest` cryptographically binds the Medium-IL observed snapshot to High-IL execution to close Medium-to-High-IL TOCTOU races.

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
  - `validateAimSource` restricts installer source selection to `'pinned' | 'latest' | 'local'`; `validateTrustRefreshParams` enforces strict boolean `refreshTrustedAimHashes` paired with a 64-hex `expectedInstalledDigest` matching the live `preflightInstalledAimTrust` probe (failing closed with HTTP `409` `AIM_TRUST_CONFIRM_REQUIRED` on drift/unrecorded installs or hard `409` on `signature_invalid`).
- **Zero String-Interpolated PowerShell (`fsSafe.mjs`, `ps/*.ps1`)**:
  - Sidecar helpers never interpolate paths or user strings into PowerShell source (`esc()` eliminated). Arguments are serialized as UTF-8 JSON, Base64-encoded into `CRB_PS_ARGS_B64`, and decoded inside static `sidecars/manager/ps/*.ps1` scripts — preventing injection and surviving Unicode/typographic quotes (`U+2018`–`U+201B`) in repo paths.
- **Registration & Shim Safety (`Register-Plugin.ps1`)**:
  - `Assert-SafePluginRoot` refuses to modify or prune existing non-empty directories outside `$HOME\.gemini\config\plugins\` unless they already contain a `cached-ram-build` `plugin.json` or `-Force` is supplied.
  - `-InstallAgentToolingShims` checks the `Resolve-CrbShimPluginToolsDir` marker before overwriting existing scripts unless `-Force` is passed.
