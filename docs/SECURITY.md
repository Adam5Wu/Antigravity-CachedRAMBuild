# Security Model (`cached-ram-build` v2.0.0)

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

- **Medium-IL Cannot Self-Elevate**: All High-IL operations (`Install`, `Mount`, `Rebuild`, `SetVolumeLabel`, `MoveDriveLetter`, `SetDefenderExclusion`, `Unmount`, `UninstallAll`) pass through `elevated-exec` (`Click-1` confirmation + Windows `consent.exe` UAC `Click-2`).
- **Self-Contained High-IL Provisioner (`tools/Elevated-AimProvisioner.ps1`)**:
  - Single self-contained `.ps1` file with **zero** relative dot-sourcing of mutable library files, **zero** `[bool]` CLI parameters (`[switch]`/`[int]`/`[string]` only), and explicit `exit $exitCode`.
  - Resolves all system binaries (`expand.exe`, `sc.exe`, `icacls.exe`, `taskkill.exe`, `robocopy.exe`, `pnputil.exe`) under `%SystemRoot%\System32` via `Get-System32ToolPath`.
  - Locks `$env:PATH` to `HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Environment`, formats arguments via MSVCRT-safe `Format-NativeProcessArguments`, and kills hung child process trees via `taskkill.exe /T /F /PID` on timeout.
  - Holds `Global\Antigravity-CRB-Provisioner-Active` (granting `SYNCHRONIZE` right to `-UserSid`; `Local\` fallback only in non-Session-0 tests) so sidecar restarts never drop `pendingJob` mid-execution.
- **No Unattended UAC Retries**: Denied `Click-1` / UAC (`1223`) fails closed without auto-retrying; managed unmount runs `invokeElevatedProvisioner` **before** detaching project junctions so denials preserve active junctions.

---

## 2. AIM Toolkit Verification, Pinned Archive Default & HKLM Canonical Manifest (Model 5B)

AIM Toolkit (`v77` on SourceForge) bundles commercially signed Arsenal Image Mounter components (`phdskmnt.sys`, `aim_ll.exe`, `aim_cli.exe`, `aimapi.dll`) alongside unsigned Win32 utilities (`config.exe`, `RamDiskUI.exe`, `RamDyn.exe`, `AIMtk-svc.exe`, `AIMtk-Dlg.exe`, `MountImg.exe`). `RamDyn.exe` is required for dynamic thin-provisioned RAMDisks with `SCSIOP_UNMAP` (TRIM). `Elevated-AimProvisioner.ps1` enforces a 5-layer trust model:

1. **Pinned Release Archive Default (`20260420`) & `-AllowUnpinnedInstaller`**:
   - Both `sidecars/manager/installer.mjs` (`PINNED_AIM_RELEASE`) and `tools/Elevated-AimProvisioner.ps1` pin AIM Toolkit release **`20260420`** (`AIMtk.zip`, `2115314` bytes, SHA-256 `83b88e533dd10917ee38e6b2de3181c7dabb830c9afc76cea366ddc662bbc400`).
   - `Expand-VerifiedAimPackage` verifies the staged archive against `-ExpectedSha256` and enforces the pinned `20260420` digest unless `-AllowUnpinnedInstaller` is passed (otherwise failing closed with `AIM_UNPINNED_INSTALLER`).
   - Opting into `'latest'` or `'local'` with `allowUnpinnedInstaller: true` prepends `UNPINNED_INSTALLER_WARNING_BANNER` + short archive SHA-256 to the `elevated-exec` Click-1 `reason`.
2. **Unconditional Authenticode Verification (`Test-AimAuthenticodeSubject`, `Test-InstalledAimAuthenticode`, `Test-AimLlSigned`)**:
   - **Never bypassable** by `-AllowUnpinnedInstaller`, `-RefreshTrustedAimHashes`, or any UI flag.
   - `aim_ll.exe`, `aim_cli.exe`, and `aimapi.dll` require `SignatureStatus.Valid` with signer `CN="Arsenal Consulting, Inc."`.
   - `phdskmnt.sys` (extracted `driver\Win10\x64\phdskmnt.sys` and installed `%SystemRoot%\System32\drivers\phdskmnt.sys`) requires `SignatureStatus.Valid` with signer `CN="Microsoft Windows Hardware Compatibility Publisher"`.
   - Reparse points on `C:\Program Files\AIM Toolkit`, `%SystemRoot%\System32\drivers`, or any inspected binary fail closed (`signature_invalid`).
3. **High-IL HKLM Canonical Manifest Trust Store (`HKLM:\SOFTWARE\CachedRamBuild\TrustedAimDigests`) & Pinned 10-File Auto-Seed**:
   - Stored in the 64-bit registry view separately from `HKLM:\SOFTWARE\AIM-tk` so `config.exe` cannot overwrite CRB trust state.
   - **2-Way Pinned Manifest Parity**: Maintained in `Elevated-AimProvisioner.ps1` (`$script:PinnedAimInstalledFiles`) and `sidecars/manager/installer.mjs` (`PINNED_AIM_INSTALLED_FILES`), and forwarded by `scanner.mjs` into `ps/detect-env.ps1` via `CRB_PS_ARGS_B64` (eliminating a 3rd hardcoded copy).
   - **Silent Auto-Seed**: When no HKLM record exists (`unrecorded`) and on-disk files pass Authenticode and match all 10 pinned `20260420` digests with zero extra files, `detect-env.ps1` reports `status: 'verified'` (`needsHklmSeed: true`) and High-IL `Assert-InstalledAimTrusted` auto-seeds `TrustedAimDigests` (`TrustSource = 'pinned-install'`). Conversely, `Invoke-VerifiedAimInstaller` asserts the post-install snapshot matches the pinned manifest (`AIM_PINNED_POST_INSTALL_MISMATCH`).
   - **Recorded Fields & Verification**: High IL records `SchemaVersion`, `DisplayVersion`, `RecordedAtUtc`, `TrustSource` (`'pinned-install' | 'unpinned-install' | 'refreshed'`), `InstallerSha256`, `ManifestSha256` (SHA-256 of UTF-8 no-BOM `\n`-joined `Ordinal`-sorted `<key>=<UPPERCASE_SHA256>` lines), and `Files\` entries for every top-level `*.exe`/`*.dll` + `driver:phdskmnt.sys`. `Assert-InstalledAimTrusted` fails closed with `AIM_TRUST_UNRECORDED` or `AIM_TRUST_DRIFTED` on any mismatch or extra/missing binary.
   - **Bound Refresh**: Explicit trust refresh requires **both** `-RefreshTrustedAimHashes` and `-ExpectedInstalledDigest <64-hex>` matching the live High-IL `ManifestSha256` (otherwise throwing `AIM_TRUST_DIGEST_MISMATCH`) and prepends `TRUST_REFRESH_WARNING_BANNER` to Click-1.
4. **On-Demand Upstream Spot-Fetch & Staged Verified Clean Re-install (`-CleanReinstall`)**:
   - On `unrecorded` / `drifted` (excluding `signature_invalid`), `preflightInstalledAimTrust` spot-fetches SourceForge (`verifyInstalledAgainstUpstream` + `ps/inspect-aim-cab.ps1`) to classify upstream state (`pinned_unchanged`, `pinned_upstream_changed`, `matched`, `mismatched`, `unavailable`).
   - When pinned `20260420` fails download (`bytes`/`sha256` mismatch or HTTP `404`/`410`), the sidecar returns HTTP `409` `AIM_PINNED_UNAVAILABLE` with a `resolutionPlan`.
   - `-CleanReinstall` invokes `Invoke-StagedCleanAimTeardown`, which **never executes on-disk binaries from `C:\Program Files\AIM Toolkit\`**:
     - Dismounts active AIM disks and uninstalls `phdskmnt` using only the verified staged `aim_ll.exe`.
     - Cleans stale DriverStore OEM INF packages via `pnputil.exe /enum-drivers` and `/delete-driver <oem.inf> /uninstall /force`.
     - Stops/deletes `AIMtkRD` and `AIMtk-svc`, purges `C:\Program Files\AIM Toolkit\` reparse-safely (`Clear-DirectoryContentsReparseSafe`), clears `TrustedAimDigests`, and preserves external `HKLM:\SOFTWARE\AIM-tk` configs during reinstall (or wipes all keys and restores `ShellHWDetection` on clean uninstall).
5. **Action-Scoped Verification Matrix**:

| Provisioner Action | Case / Flags | Trust & Signature Enforcement |
| :--- | :--- | :--- |
| `Install` | With `-InstallerPath` (`Install` or `-UpdateOnly`) | `Expand-VerifiedAimPackage` -> `Invoke-VerifiedAimInstaller` (writes `TrustedAimDigests`) -> (`Invoke-MountAimVolume` runs `Assert-InstalledAimTrusted` if mounting). |
| `Install` | Without `-InstallerPath` (reusing AIM) | `Assert-InstalledAimTrusted` (honors `-RefreshTrustedAimHashes` + `-ExpectedInstalledDigest`) **before** registry/service writes. |
| `Mount` | N/A | `Assert-InstalledAimTrusted` **before** `Ensure-AimTkRdService`, `Write-AimDriveRegistryKeys`, or `Start-Service AIMtkRD`. |
| `Rebuild` | With `-InstallerPath` (R5 upgrade / clean reinstall) | `Expand-VerifiedAimPackage` (before dismount) -> dismount old disk + enforce 0 remaining AIM units / 0 `RamDyn.exe` (`Invoke-DismountAllAimUnitsWithAimLl` when `-DismountOtherAimDisks` or `-CleanReinstall`) -> `Test-AimDriverBinaryChanged` (`Invoke-StagedCleanAimTeardown -SkipDismount` when driver changed or `-CleanReinstall`, else `Stop-AimServicesAndProcesses`) -> `Invoke-VerifiedAimInstaller` -> `Invoke-MountAimVolume` (with optional `OnDisk` staging). |
| `Rebuild` | Without `-InstallerPath` | `Assert-InstalledAimTrusted` **before** optional `TempRamDisk`/`OnDisk` staging or `Invoke-DismountAimVolume`. |
| `SetVolumeLabel` | N/A | `Test-AimLlSigned` + active/managed AIM volume guard -> `Set-Volume` + registry label sync; unsigned drift does **not** block label edits. |
| `MoveDriveLetter` | N/A | `Assert-InstalledAimTrusted` + `Assert-StaticCommitHeadroom` + `Assert-DriveUnoccupied` -> `Invoke-MountAimVolume` (`-SkipPreMountChecks`, `-SuppressStatusLine`) -> Robocopy mirror excluding `<TempRelPath>` -> `Invoke-DismountAimVolume` on old drive (rolls back new drive on failure; leaves old drive intact on `REBOOT_REQUIRED`). |
| `UninstallAll` | `-UninstallDriver:$true` (default) | `Assert-InstalledAimTrusted` **before** `Get-OtherAimDisks` (`aim_ll.exe -l`), dismount, or `config.exe /silentuninstall`; deletes `TrustedAimDigests` via `Remove-TrustedAimDigests` after uninstall. |
| `UninstallAll` | `-UninstallDriver:$false` | `Invoke-DismountAimVolume` (`Test-AimLlSigned` on `aim_ll.exe` + `aimapi.dll` + `phdskmnt` service only); unsigned drift does **not** block teardown; preserves `TrustedAimDigests`. |
| `Unmount` | N/A | `Invoke-DismountAimVolume` (`Test-AimLlSigned` only); unsigned drift does **not** block dismount. |
| `SetDefenderExclusion` | N/A | `Test-AimLlSigned` **before** `Set-DefenderPathExclusion`; unsigned drift does **not** block Defender toggles. |

### Accepted Threat-Model Boundary (Medium-IL Pre-Escalation Consent — Model 5B)

- **Known Minor Security Gap**: Pre-escalation consent for unpinned archives (`-AllowUnpinnedInstaller`) and drifted/unrecorded binaries (`-RefreshTrustedAimHashes`) is gathered in the Medium-IL sidecar UI (`#aim-trust-modal`, `#rebuild-modal`, Dormant Advanced, Settings Update AIM) before submitting to `elevated-exec`. A compromised local Medium-IL process holding the `elevated-exec` bearer token could pass those flags with a benign `-Reason`.
- **Why Local Impact Is Bounded & Mitigations**:
  1. **Admin-Only Binary Directories**: Medium IL cannot write to `C:\Program Files\AIM Toolkit\` or `%SystemRoot%\System32\drivers\`; forging `-RefreshTrustedAimHashes` can only trust binaries an Administrator already placed on disk.
  2. **Transparent Click-1 Inspection**: `elevated-exec` Click-1 displays the exact script path (`Elevated-AimProvisioner.ps1`) and full `-ArgumentList` (`-AllowUnpinnedInstaller`, `-RefreshTrustedAimHashes`, `-ExpectedInstalledDigest`, `-InstallerPath`) independently of `-Reason`.
  3. **Equivalent Local-Token Privilege**: Any local attacker holding the `elevated-exec` bearer token can already submit arbitrary `-ScriptBlock` payloads to `elevated-exec`, making Click-1 inspection the primary local boundary.
  4. **Unbypassable Authenticode & Digest Binding**: Arsenal/WHQL Authenticode checks never bypass (`signature_invalid` always fails closed), and `-ExpectedInstalledDigest` binds the Medium-IL observed snapshot to High-IL execution.

---

## 3. Staging ACLs, Copy-to-Hash TOCTOU & Archive Extraction Defenses

- **Admin-Only Installer Staging Base (`Assert-AdminOnlyStagingBase`)**:
  - Verifies `%TEMP%` is not a reparse point, is owned by `BUILTIN\Administrators` (`S-1-5-32-544`) or `NT AUTHORITY\SYSTEM` (`S-1-5-18`), and grants zero write/modify/ACL ACEs to non-admin SIDs.
  - Otherwise falls back to `$env:ProgramData\CachedRamBuild\stage` with inheritance disabled (`SetAccessRuleProtection($true, $false)`) and explicit `FullControl` ACEs for `SYSTEM` and `Administrators` only.
- **Single-Copy-Then-Hash TOCTOU Closure (`Expand-VerifiedAimPackage`)**:
  - Validates `$InstallerPath` via `Assert-SafeLocalPathChain` (local fixed/removable drive only, no UNC/device/URI paths, no `..`, no reparse points on any segment, `.zip`/`.cab` extension allowlist).
  - Opens `$safeInstaller` once (`FileShare.Read`), streams it into `$stagedArchive` inside admin-only `$stageDir` (`FileShare.None`), strips `:Zone.Identifier`, and computes SHA-256 **exclusively on `$stagedArchive`**.
- **On-Disk Migration Staging Guards (`Assert-SafeOnDiskStagingDir`, `New-OnDiskStagingRunDir`, `Assert-SafeOptionalTempRelPath`)**:
  - `Assert-SafeOnDiskStagingDir` rejects reparse points along all path segments, rejects paths resolving (including `QueryDosDeviceW` `subst` targets) to `OldDriveLetter` or `NewDriveLetter`, rejects `Network`/`Unknown`/`NoRootDirectory`/`Ram` drives (`Win32_Volume.DriveType=6`), and rejects virtual RAMDisks (`MSFT_Disk` matching `Arsenal|ImDisk|RAMDisk`).
  - `New-OnDiskStagingRunDir` validates `$UserSid`, re-verifies the staging base is not a reparse point, creates a unique `crb-stage-<timestamp>-<rand8>` directory, and grants explicit `icacls.exe` `(OI)(CI)F` ACEs to `SYSTEM` (`S-1-5-18`), `Administrators` (`S-1-5-32-544`), and the current user SID.
  - `Assert-SafeOptionalTempRelPath` rejects control/illegal characters (`<>:"|?*`), leading/trailing slashes, leading `-`, and empty/`.`/`..` segments before excluding `<OldDrive>:\<TempRelPath>` in Robocopy.
- **Download, Archive & File-Picker Guards (`installer.mjs`, `uiApi.mjs`, `ps/browse-file.ps1`, `Expand-VerifiedAimPackage`)**:
  - `acquireAimInstaller`, `uiApi.mjs` (`computeSafeInitialDir`), and `ps/browse-file.ps1` reject UNC/network paths (`^[/\\]{2}` / non-drive-rooted paths) before any filesystem probe.
  - `installer.mjs` rejects HTML interstitial responses (`<!doctype`/`<html`), verifies `bytes` and `sha256sum`, and validates ZIP central directory entries against rooted paths, drive prefixes, null bytes, and `..`/`.` traversal (`parseZipEntries` + `Test-ZipEntrySafePath`).
  - `Assert-SafeExtractedTree` walks every entry under `$extractDir` (`AllDirectories`), rejecting any `ReparsePoint`, root escape, or unexpected ADS on `config.exe`.

---

## 4. Volume, Defender, Service & Reparse-Safe Filesystem Controls

- **AIM-Volume-Restricted Defender Exclusions (`Set-DefenderPathExclusion`)**:
  - Refuses `C:` (`Assert-ValidDriveLetter`) and verifies `$driveUpper` is an active AIM virtual volume (`aim_ll -l` + CIM `VEN_ARSENAL`) or registered managed AIM drive (`Test-ManagedAimDriveRegistry` during dismount/cleanup) before calling `Add-MpPreference` / `Remove-MpPreference`.
- **`ShellHWDetection` Preservation (`Save`/`Restore-ShellHWDetectionOriginalStart`)**:
  - Saves pre-existing `HKLM:\SYSTEM\CurrentControlSet\Services\ShellHWDetection\Start` into `HKLM:\SOFTWARE\AIM-tk\CrbOrigShellHWStart` before temporarily setting `demand` during mount, restores the original start type on last-disk cleanup, and restarts `ShellHWDetection` only if original value was `2` (`auto`).
- **Reparse-Safe Deletion & Sizing**:
  - `Remove-DirectoryTreeSafe` (PowerShell) and `deleteDirectorySafe` / `getDirBytesNoFollow` (Node.js) check `ReparsePoint` / `lstatSync().isSymbolicLink()` before descending, unlinking junctions without traversing into targets.

---

## 5. Broker Secret Isolation, Input Validation & Subprocess Hygiene

- **Broker `token` / `port` Isolation (`elevatedClient.mjs`, `uiApi.mjs`)**:
  - `detectElevatedExecPrereq()` reads `elevated-exec\broker\data\runtime.json` only inside manager memory for loopback `POST /ipc/requests`.
  - `toPublicElevatedExecPrereq()` strips `token` and `port`, exposing only `{ status, ready, runnerPath, runnerExists, remediation }`. `/api/state`, `/api/stream`, `/api/action`, and `#crb-initial-state` contain zero broker secrets.
  - `hardenDataDirAcls()` restricts `DATA_DIR` (`runtime.json`, `config.json`, `projects.json`, `downloads/`, `bin/`) to `SYSTEM`, `Administrators`, and the current user SID (`queryCurrentUserSid`).
- **Strict Input Allowlists (`config.mjs`, `CrbProjectKey.ps1`, `CrbConfig.ps1`)**:
  - `validateApplySettings` performs field-by-field allowlist validation: `validateBooleanStrict`, `validateIntRange`, `validateDriveLetter` (rejects `C`), `validateLabel`, `validateRootSubfolder` / `validateExtraDefaultBuildDirs` (reject traversal, whitespace, `.git`, reserved Windows device names, and `builds`/`cache`/`temp`/`plugins`), `validateCcachePath` (rejects shell metacharacters and non-`ccache`), `validateMigrationMode` (`'auto' | 'in-ram' | 'on-disk' | 'wipe' | 'none'`), and `validatePluginName` / `validateProjectKey` (reject `.`, `..`, dot-only segments).
  - `validateAimSource` restricts installer source to `'pinned' | 'latest' | 'local'`.
  - `validateTrustRefreshParams` pairs strict boolean `refreshTrustedAimHashes` with 64-hex `expectedInstalledDigest`; `validateTrustResolutionParams` enforces `VALID_AIM_TRUST_RESOLUTIONS` (`'trust_current' | 'clean_reinstall_pinned' | 'clean_reinstall_latest' | 'clean_uninstall'`), `confirmCleanReinstall: true` on destructive options, `allowUnpinnedInstaller: true` on `clean_reinstall_latest`, and conflict rejection against incompatible `refreshTrustedAimHashes`.
- **Zero String-Interpolated PowerShell (`fsSafe.mjs`, `ps/*.ps1`)**:
  - Sidecar helpers serialize UTF-8 JSON into Base64-encoded `CRB_PS_ARGS_B64` decoded by static `sidecars/manager/ps/*.ps1` scripts via `_ps-common.ps1` (`Get-CrbPsArgs`), preventing injection and surviving typographic quotes (`U+2018`–`U+201B`).
- **Registration & Shim Safety (`Register-Plugin.ps1`)**:
  - `Assert-SafePluginRoot` refuses to modify or prune non-empty directories outside `$HOME\.gemini\config\plugins\` unless they already contain a `cached-ram-build` `plugin.json` or `-Force` is passed.
  - `-InstallAgentToolingShims` verifies the `Resolve-CrbShimPluginToolsDir` marker before overwriting existing scripts unless `-Force` is passed.
