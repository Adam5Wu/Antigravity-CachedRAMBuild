# Security Model (`cached-ram-build`)

`cached-ram-build` enforces strict privilege separation between Medium-IL build/UI components and High-IL Windows volume/driver administration, pairing `Antigravity-ElevatedExecution` (`elevated-exec`) with an admin-protected provisioner installation under `C:\Program Files\CachedRamBuild\`, GitHub-origin `SHA256SUMS.txt` verification, a single-Source-of-Truth multi-version AIM catalog (`trusted-aim-releases.json`), admin-only staging ACLs, TOCTOU-resistant verification, and injection-free subprocess invocation.

---

## 1. Trust Boundary & Privilege Separation

```text
CLI Wrappers / Build Processes (Medium IL)
  ──[config.json, projects.json, Loopback /ipc/notify]──>
Sidecar Manager (sidecars/manager/, Medium IL)
  ──[3-tier read-only catalog/discovery + DATA_DIR/advisory-catalog.json (UI-only)]──
  ──[POST /ipc/requests (ScriptText, targetMeta: null) + Bearer Token
       -> elevated-exec Click-1 + Windows UAC Click-2]──>
C:\Program Files\CachedRamBuild\Elevated-AimProvisioner.ps1 + lib\*.ps1
  (High IL, self-checked protected ACLs + provisioner.json SHA-256, HKLM-only PATH)
```

- **Medium-IL Cannot Self-Elevate**: All High-IL operations (`Install`, `Mount`, `Rebuild`, `SetVolumeLabel`, `MoveDriveLetter`, `SetDefenderExclusion`, `Unmount`, `UninstallAll`, `SelfUpdate`, `InstallSelf`) pass through `elevated-exec` (`Click-1` confirmation + Windows `consent.exe` UAC `Click-2`).
- **Admin-Protected High-IL Provisioner (`C:\Program Files\CachedRamBuild\`)**:
  - Replaces the legacy user-writable `tools/Elevated-AimProvisioner.ps1` with a thin front-end (`Elevated-AimProvisioner.ps1`), 8 `lib\*.ps1` modules (7 in `provisioner/lib/` plus `lib/SafeDelete.ps1` flattened from `shared/ps/SafeDelete.ps1`), `manifest-meta.json`, `trusted-aim-releases.json`, and install-time `provisioner.json` inside admin-only `C:\Program Files\CachedRamBuild\` (`SYSTEM` and `BUILTIN\Administrators` `FullControl`, inheritance disabled on root, `BUILTIN\Users` `ReadAndExecute`).
  - High-IL scripts are excluded from the installed plugin bundle (`$HOME\.gemini\config\plugins\cached-ram-build\tools\`); only the 4 read-only files (`AimReadOnlyCommon.ps1`, `AimDiscovery.ps1`, `AimTrust.ps1`, `trusted-aim-releases.json`) are mirrored into `tools\lib-readonly\` as offline Tier 2 fallback.
  - **Self-Check Prelude (before dot-sourcing any `lib\*.ps1` or reading `trusted-aim-releases.json`)**:
    1. Unless `-TestOnlyTrustSource` or `-Action InstallSelf` is passed, verifies `AreAccessRulesProtected -eq $true` on `$PSScriptRoot` (`C:\Program Files\CachedRamBuild\`).
    2. Verifies `$PSScriptRoot`, `lib\`, and every manifested file have zero ancestry reparse points, are owned by `Administrators` or `SYSTEM`, grant zero write/modify/ACL ACEs to non-admin SIDs, contain zero `:Zone.Identifier` or unexpected Alternate Data Streams (ADS) checked via **`Get-Item -LiteralPath <path> -Stream * -ErrorAction Stop`** *(never `[System.IO.File]::Exists($path + ':Zone.Identifier')`, which silently returns `False` in .NET 4.x / PowerShell 5.1)*, and match the **exact** 11-file + `provisioner.json` inventory (rejecting any extra `.ps1` or `.json` files).
    3. Loads `provisioner.json` and verifies the uppercase SHA-256 digest of all 11 manifested files before dot-sourcing `lib\*.ps1`.
    4. **Air-Gapped / Staging `InstallSelf` Exception**: Skips `provisioner.json` verification, `$PSScriptRoot` admin-ACL check, and `:Zone.Identifier` rejection so an Administrator extracting a browser-downloaded zip into `%USERPROFILE%\Downloads` can install manually. Still verifies Administrator role (unless `-TestOnlyTrustSource`), rejects UNC `-LocalSourcePath`, checks zero reparse points, rejects any **non-`:Zone.Identifier`** ADS via `Get-Item -Stream *`, validates `manifest-meta.json` + `trusted-aim-releases.json`, and asserts the exact 8 `lib\*.ps1` modules with zero stray `.ps1`/`.json` files.
    5. **Unit-Test Dot-Sourcing & Read-Only Actions**: Bypassing ACL/`provisioner.json` verification when dot-sourced (`$MyInvocation.InvocationName -eq '.'`) requires `-TestOnlyTrustSource`. `InspectAimTrust` and `InspectAimCab` are read-only Medium-IL actions that skip `Initialize-HighIlHklmPath` and `Enter-ProvisionerActiveMutex`.
- **Auditable Click-1 Trampoline & `-Switch=true` `@p` Wire Format (`elevatedClient.mjs`)**:
  - Submits `mode: 'ScriptText'`, `targetMeta: null` to `elevated-exec` so Click-1 displays the exact trampoline script and explicit arguments.
  - **Bootstrap trampoline (~110–150 lines)** when `provisioner.json` is absent or fails sidecar self-check (`bootstrap`): downloads `v<sidecarVersion>` from GitHub over locked-down HTTPS, verifies `SHA256SUMS.txt`, extracts safely, stages in verified `$env:TEMP` (or parent+child hardened `ProgramData\CachedRamBuild\stage\` fallback with `try/finally` reparse-safe cleanup), runs `InstallSelf -InstallDir 'C:\Program Files\CachedRamBuild' -ReleaseTag 'v<sidecarVersion>'`, optionally chains `SelfUpdate -MaxProtocol <N> [-BestEffort]`, and dispatches the requested action via `@p`.
  - **Routine trampoline (~6–7 lines)** when installed: optionally prepends `& 'C:\Program Files\CachedRamBuild\Elevated-AimProvisioner.ps1' -Action SelfUpdate -MaxProtocol <N> [-TargetTag 'v<S>'] [-BestEffort]` and `if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }`, parses `$args` into `$p = @{}`, invokes `& 'C:\Program Files\CachedRamBuild\Elevated-AimProvisioner.ps1' @p`, and exits `$LASTEXITCODE`.
  - **`encodeProvisionerWireArgs`**: Emits present `[switch]` parameters (from an explicit known-switch allowlist) as `-Switch=true` and omits absent switches (preserving `$PSBoundParameters.ContainsKey('UninstallDriver')`), emits value arguments as strict `['-Key', 'Value']` pairs, and rejects any value token matching `/^-.*:/` (preventing PowerShell 5.1 `-File` colon-token splitting while safely supporting leading-`-` labels like `-Label "-TESTRAM"`).
- **Subprocess Hygiene & Mutex Handoff**:
  - Resolves system binaries (`expand.exe`, `sc.exe`, `icacls.exe`, `taskkill.exe`, `robocopy.exe`, `pnputil.exe`) under `%SystemRoot%\System32` via `Get-System32ToolPath`, locks `$env:PATH` to `HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Environment`, formats arguments via MSVCRT-safe `Format-NativeProcessArguments`, and kills hung child process trees via `taskkill.exe /T /F /PID`.
  - `SelfUpdate` executes zero `Add-Type` calls and **holds** `Global\Antigravity-CRB-Provisioner-Active` (granting `SYNCHRONIZE` to `-UserSid`; `Local\` fallback in non-Session-0 tests) across the child `powershell.exe -NoProfile -ExecutionPolicy Bypass -File ... -Action InstallSelf` invocation, which acquires dedicated `Global\Antigravity-CRB-Provisioner-Install` (isolated/skipped under `-TestOnlyTrustSource`). `ps/probe-provisioner-mutex.ps1` probes both mutexes so sidecar restarts never drop `pendingJob` mid-update.
- **No Unattended UAC Retries**: Denied `Click-1` / UAC (`1223`) fails closed without auto-retrying; managed unmount runs `invokeElevatedProvisioner` **before** detaching project junctions so denials preserve active junctions.

---

## 2. GitHub-Origin Provisioner Trust, Autonomous `SelfUpdate` & AIM Trust Chain

### Locked-Down GitHub HTTPS + `SHA256SUMS.txt` Release Origin (`AimSelfUpdate.ps1`)

- **Hardcoded Origin & Tag Grammar**: Downloads exclusively from `Adam5Wu/Antigravity-CachedRAMBuild` GitHub Releases (never accepting URLs from Medium-IL). Production tag regex is `^v\d+\.\d+\.\d+$` (pre-release `-rc.\d+` tags are accepted only when `-TestOnlyTrustSource` is active).
- **Transport & Redirect Hardening**:
  - Enforces TLS 1.2+ with an `[Enum]::IsDefined([System.Net.SecurityProtocolType], 'Tls13')` guard for .NET 4.7.2 compatibility.
  - Manual redirect loop (max 5 hops) handling `[int]$resp.StatusCode -in @(301, 302, 303, 307, 308)`, resolving relative `Location` via `[Uri]::new($cur, $loc)`, enforcing host allowlist `{ github.com, objects.githubusercontent.com, release-assets.githubusercontent.com }` and `$nextUri.IsDefaultPort` (`443`), and rejecting HTTP downgrades.
  - `Resolve-LatestGitHubReleaseTag` treats `302 Location: .../releases` (no `/tag/...` segment) cleanly as `$null` ("no release published yet"). Loopback HTTP mock URLs are strictly gated behind `-TestOnlyTrustSource`.
- **Caps & Fail-Closed `-BestEffort`**: Enforces hard response caps (`SHA256SUMS.txt`: 64 KiB; `trusted-aim-releases.json`: 256 KiB; `CRB-Provisioner.zip`: 16 MiB) plus `Timeout`, `ReadWriteTimeout`, and overall deadline. Under `-BestEffort`, the 5 s timeout applies strictly to network I/O (`STATUS=SYNC_SKIPPED_OFFLINE`), never aborting `InstallSelf` mid-swap; any SHA-256 mismatch, disallowed redirect, same-protocol downgrade, or corrupt manifest exits non-zero and aborts the elevated operation.

### Unified Autonomous `SelfUpdate` & Hardened `InstallSelf`

- **Zero `-AllowDowngrade` Flag**: Neither `SelfUpdate` nor `InstallSelf` exposes `-AllowDowngrade`. Same-protocol version or catalog downgrades are **unconditionally refused** (`Assert-NotSameProtocolDowngrade`).
- **Click-1 Visibility on `-AllowProtocolAlignment`**: When a sidecar rollback results in `installed.protocol > expectedProtocol`, `SelfUpdate -MaxProtocol <expectedProtocol> -TargetTag v<sidecarVersion>` autonomously aligns to `-TargetTag` (`target.protocol <= MaxProtocol`) and passes narrow `-AllowProtocolAlignment` (which permits **only** `target.protocol < existing.protocol`) to child `InstallSelf`, surfaced visibly in Click-1 via `[Provisioner Protocol Alignment: vX.Y.Z -> vA.B.C]`, `-MaxProtocol`, and `-TargetTag`.
- **`SelfUpdate` Decision Flow**:
  1. **Fast path**: If `/releases/latest` is compatible (`protocol <= MaxProtocol`, same major as `-TargetTag`/installed) and newer (or `installed.protocol !== MaxProtocol` with `semver(latest) >= semver(TargetTag)`), stages and verifies `CRB-Provisioner.zip` against `SHA256SUMS.txt` and installs via child `InstallSelf`.
  2. **Floor / protocol-alignment path**: When `-TargetTag` is passed and `/releases/latest` is missing, higher-major, or `protocol > MaxProtocol`, if `installed.protocol !== MaxProtocol` or `semver(installed) < semver(TargetTag)`, installs `-TargetTag`'s verified zip first and then evaluates step 3.
  3. **Smart catalog-only fallback**: When `/releases/latest` is higher-major or `protocol > MaxProtocol`, verifies standalone `trusted-aim-releases.json` against `SHA256SUMS.txt`; if `schemaVersion === 1` and (`catalogVersion > current.catalogVersion` or local catalog is invalid/missing), writes `.tmp.<guid>` directly inside `$InstallDir` (preserving `Users: ReadAndExecute`), swaps with bounded retry + best-effort rollback of `trusted-aim-releases.json` if `provisioner.json` fails, and cleans up `.tmp.<guid>` in `finally` (`STATUS=SYNC_CATALOG_ONLY_OK`). Leaves disk untouched when `schemaVersion !== 1` (`STATUS=SYNC_SKIPPED_INCOMPATIBLE_SCHEMA`).
- **`InstallSelf` Hardening**:
  - Validates `-ReleaseTag` parity against `manifest-meta.json.releaseTag`; `-LocalSourcePath <zip>` enforces identical ZipSlip + exact-10-file + zero non-`:Zone.Identifier` ADS checks.
  - Creates `CachedRamBuild.new.<guid>` **directly under the parent of `$InstallDir`** (avoiding NTFS same-volume `Move` ACL preservation from `$env:TEMP`), applies protected ACLs (`SYSTEM`/`Administrators` `FullControl` + `Users` `ReadAndExecute`), copies **`$DATA` bytes only** (`ReadAllBytes`/`WriteAllBytes`, stripping `:Zone.Identifier`), moves both `Set-Location` and `[System.Environment]::CurrentDirectory` out of `$InstallDir` before renaming/deleting, swaps via unique-GUID sibling names with rollback, and writes `provisioner.json`.

### Multi-Version Catalog (`trusted-aim-releases.json`), `advisory-catalog.json` Boundary & Layered Trust

AIM Toolkit on SourceForge bundles commercially signed Arsenal Image Mounter components (`phdskmnt.sys`, `aim_ll.exe`, `aim_cli.exe`, `aimapi.dll`) alongside unsigned Win32 utilities (`config.exe`, `RamDiskUI.exe`, `RamDyn.exe`, `AIMtk-svc.exe`, `AIMtk-Dlg.exe`, `MountImg.exe`). `RamDyn.exe` is required for dynamic thin-provisioned RAMDisks with `SCSIOP_UNMAP` (TRIM). CRB enforces a 5-layer trust chain:

1. **Single-SoT Multi-Version Catalog (`trusted-aim-releases.json`) & `advisory-catalog.json` Boundary**:
   - Replaces duplicated hardcoded `20260420` constants with `provisioner/trusted-aim-releases.json` (`schemaVersion: 1`, non-decreasing `catalogVersion`, `defaultVersion` initially `"20260420"` with `AIMtk.zip`, `2115314` bytes, SHA-256 `83b88e533dd10917ee38e6b2de3181c7dabb830c9afc76cea366ddc662bbc400`, and 10 `installedFiles`).
   - **`DATA_DIR\advisory-catalog.json` is an untrusted Medium-IL UI discovery cache**: `mergeEffectiveCatalog` adopts `advisoryCatalog` only when `schemaVersion === 1 && advisory.catalogVersion > authoritative.catalogVersion` **strictly for UI discovery**. `ps/detect-env.ps1` evaluates on-disk trust strictly against **`authoritativeCatalog`** (3-tier read-only resolution: Tier 1 installed dir → Tier 2 `tools\lib-readonly\` → Tier 3 `provisioner\`).
   - Whenever an elevated action (`install`, `updateAim`, `mount` `clean_reinstall_pinned`, `rebuild`) targets a release present **only** in `advisoryCatalog`, the sidecar sets `requiresCatalogSync: true` (`self_update_required`), forcing High-IL to independently fetch and SHA-256-verify `trusted-aim-releases.json` from GitHub before `Expand-VerifiedAimPackage` / `Invoke-VerifiedAimInstaller`.
   - `Expand-VerifiedAimPackage` and `Invoke-VerifiedAimInstaller` verify against the **matched** release (`Find-TrustedAimReleaseByArchiveSha256`) unless `-AllowUnpinnedInstaller` is passed (otherwise failing closed with `AIM_UNPINNED_INSTALLER`).
   - **Offline `aimSource: 'local'` Policy**: If the local archive SHA-256 matches `authoritativeCatalog`, it is treated as `isPinned: true` (`requiresCatalogSync: false`). If it matches **only** `advisoryCatalog`: when `allowUnpinnedInstaller: true`, CRB triggers `-BestEffort` catalog sync + passes `-AllowUnpinnedInstaller` (online verifies all 10 `installedFiles` as `pinned-install`; offline degrades cleanly with Authenticode + Click-1 warning); when `allowUnpinnedInstaller: false`, CRB requires mandatory `requiresCatalogSync: true` and fails closed offline.
2. **Unconditional Authenticode Verification (`Test-AimAuthenticodeSubject`, `Test-InstalledAimAuthenticode`, `Test-AimLlSigned`)**:
   - **Never bypassable** by `-AllowUnpinnedInstaller`, `-RefreshTrustedAimHashes`, or any UI flag.
   - `aim_ll.exe`, `aim_cli.exe`, and `aimapi.dll` require `SignatureStatus.Valid` with signer `CN="Arsenal Consulting, Inc."`.
   - `phdskmnt.sys` (extracted `driver\Win10\x64\phdskmnt.sys` and installed `%SystemRoot%\System32\drivers\phdskmnt.sys`) requires `SignatureStatus.Valid` with signer `CN="Microsoft Windows Hardware Compatibility Publisher"`.
   - Reparse points on `C:\Program Files\AIM Toolkit`, `%SystemRoot%\System32\drivers`, or any inspected binary fail closed (`signature_invalid`).
3. **High-IL HKLM Canonical Manifest Trust Store (`HKLM:\SOFTWARE\CachedRamBuild\TrustedAimDigests`) & Multi-Version Auto-Seed**:
   - Stored in the 64-bit registry view separately from `HKLM:\SOFTWARE\AIM-tk` so `config.exe` cannot overwrite CRB trust state.
   - **Silent Auto-Seed**: When no HKLM record exists (`unrecorded`) and on-disk files pass Authenticode and match **any** listed release in `authoritativeCatalog` with zero extra files (`Find-TrustedAimReleaseByManifest`), `detect-env.ps1` reports `status: 'verified'` (`needsHklmSeed: true`) and High-IL `Assert-InstalledAimTrusted` auto-seeds `TrustedAimDigests` with `$matchedRelease.version` and `$matchedRelease.archiveSha256` (`TrustSource = 'pinned-install'`). Conversely, `Invoke-VerifiedAimInstaller` asserts the post-install snapshot matches the matched release's `installedFiles` (`AIM_PINNED_POST_INSTALL_MISMATCH`).
   - **Recorded Fields & Verification**: High IL records `SchemaVersion`, `DisplayVersion`, `RecordedAtUtc`, `TrustSource` (`'pinned-install' | 'unpinned-install' | 'refreshed'`), `InstallerSha256`, `ManifestSha256` (SHA-256 of UTF-8 no-BOM `\n`-joined `Ordinal`-sorted `<key>=<UPPERCASE_SHA256>` lines), and `Files\` entries for every top-level `*.exe`/`*.dll` + `driver:phdskmnt.sys`. `Assert-InstalledAimTrusted` fails closed with `AIM_TRUST_UNRECORDED` or `AIM_TRUST_DRIFTED` on any mismatch or extra/missing binary.
   - **Bound Refresh**: Explicit trust refresh requires **both** `-RefreshTrustedAimHashes` and `-ExpectedInstalledDigest <64-hex>` matching the live High-IL `ManifestSha256` (otherwise throwing `AIM_TRUST_DIGEST_MISMATCH`) and prepends `TRUST_REFRESH_WARNING_BANNER` to Click-1.
4. **On-Demand Upstream Spot-Fetch & Staged Verified Clean Re-install (`-CleanReinstall`)**:
   - On `unrecorded` / `drifted` (excluding `signature_invalid`), `preflightInstalledAimTrust` spot-fetches SourceForge (`verifyInstalledAgainstUpstream` + `ps/inspect-aim-cab.ps1`) against the multi-version `catalog.releases` map.
   - When the target release fails download (`bytes`/`sha256` mismatch or HTTP `404`/`410`), the sidecar returns HTTP `409` `AIM_PINNED_UNAVAILABLE` with a `resolutionPlan`.
   - `-CleanReinstall` invokes `Invoke-StagedCleanAimTeardown`, which **never executes on-disk binaries from `C:\Program Files\AIM Toolkit\`**: dismounts active AIM disks and uninstalls `phdskmnt` using only staged `aim_ll.exe`, cleans stale DriverStore OEM INF packages via `pnputil.exe`, stops/deletes `AIMtkRD` and `AIMtk-svc`, purges `C:\Program Files\AIM Toolkit\` reparse-safely (`Clear-DirectoryContentsReparseSafe`), clears `TrustedAimDigests`, preserves external `HKLM:\SOFTWARE\AIM-tk` configs during reinstall, and on full uninstall removes `C:\Program Files\CachedRamBuild\`, `C:\ProgramData\CachedRamBuild\`, and `TrustedAimDigests` after `finally { Remove-StagingDirsSafe }`.
5. **Action-Scoped Verification Matrix**:

| Provisioner Action | Case / Flags | Trust & Signature Enforcement |
| :--- | :--- | :--- |
| `SelfUpdate` | `-MaxProtocol <N> [-TargetTag] [-BestEffort]` | Locked GitHub HTTPS + `SHA256SUMS.txt` verification, zero `-AllowDowngrade`, same-protocol downgrade refusal, holds `Provisioner-Active` mutex across child `InstallSelf`. |
| `InstallSelf` | `[-InstallDir] [-LocalSourcePath] [-ReleaseTag] [-AllowProtocolAlignment]` | Admin role check (unless `-TestOnlyTrustSource`), non-UNC `-LocalSourcePath`, ZipSlip + exact 11-file + zero non-`:Zone.Identifier` ADS check, `-ReleaseTag` parity, direct-under-parent ACL + `$DATA`-only copy, `Provisioner-Install` mutex. |
| `InspectAimTrust` / `InspectAimCab` | Read-only Medium IL | Non-throwing Authenticode + snapshot + `TrustedAimDigests` + multi-version `trusted-aim-releases.json` check (skips HKLM write and mutex). |
| `Install` | With `-InstallerPath` (`Install` or `-UpdateOnly`) | `Expand-VerifiedAimPackage` -> `Invoke-VerifiedAimInstaller` (writes `TrustedAimDigests`) -> (`Invoke-MountAimVolume` runs `Assert-InstalledAimTrusted` if mounting). |
| `Install` | Without `-InstallerPath` (reusing AIM) | `Assert-InstalledAimTrusted` (honors `-RefreshTrustedAimHashes` + `-ExpectedInstalledDigest`) **before** registry/service writes. |
| `Mount` | N/A | `Assert-InstalledAimTrusted` **before** `Ensure-AimTkRdService`, `Write-AimDriveRegistryKeys`, or `Start-Service AIMtkRD`. |
| `Rebuild` | With `-InstallerPath` (driver upgrade / clean reinstall) | `Expand-VerifiedAimPackage` -> dismount old disk + enforce 0 remaining AIM units / 0 `RamDyn.exe` -> `Test-AimDriverBinaryChanged` (`Invoke-StagedCleanAimTeardown -SkipDismount` when driver changed or `-CleanReinstall`, else `Stop-AimServicesAndProcesses`) -> `Invoke-VerifiedAimInstaller` -> `Invoke-MountAimVolume`. |
| `Rebuild` | Without `-InstallerPath` | `Assert-InstalledAimTrusted` **before** optional `TempRamDisk`/`OnDisk` staging or `Invoke-DismountAimVolume`. |
| `SetVolumeLabel` | N/A | `Test-AimLlSigned` + active/managed AIM volume guard -> `Set-Volume` + registry label sync; unsigned drift does **not** block label edits. |
| `MoveDriveLetter` | N/A | `Assert-InstalledAimTrusted` + `Assert-StaticCommitHeadroom` + `Assert-DriveUnoccupied` -> `Invoke-MountAimVolume` -> Robocopy mirror excluding `<TempRelPath>` -> `Invoke-DismountAimVolume` on old drive (rolls back new drive on failure; leaves old drive intact on `REBOOT_REQUIRED`). |
| `UninstallAll` | `-UninstallDriver:$true` (default) | `Assert-InstalledAimTrusted` **before** `Get-OtherAimDisks`, dismount, or `config.exe /silentuninstall`; deletes `TrustedAimDigests`, `C:\Program Files\CachedRamBuild\`, and `C:\ProgramData\CachedRamBuild\` (`bootstrap` still precedes `skip_teardown` if provisioner was absent/corrupt). |
| `UninstallAll` | `-UninstallDriver:$false` | `Invoke-DismountAimVolume` (`Test-AimLlSigned` on `aim_ll.exe` + `aimapi.dll` + `phdskmnt` service only); preserves `TrustedAimDigests`. |
| `Unmount` / `SetDefenderExclusion` | N/A | `Test-AimLlSigned` only; unsigned drift does **not** block dismount or Defender toggles. |

### Accepted Threat-Model & Residual Boundaries

1. **GitHub Repository & Release-Asset Threat Boundary**: Provisioner release integrity relies on locked-down GitHub HTTPS transport + `SHA256SUMS.txt` (there is no Sigstore, GPG, or Authenticode signature on `CRB-Provisioner.zip`). Compromise of the `Adam5Wu/Antigravity-CachedRAMBuild` GitHub account or release assets is outside the local threat boundary.
2. **`elevated-exec` Residual Broker Boundary**: Any compromised local Medium-IL process holding the `elevated-exec` bearer token could still submit a completely unrelated inline script to `elevated-exec` (gated by Click-1 + UAC). Moving CRB's provisioner to admin-only `C:\Program Files\CachedRamBuild\` eliminates silent Medium-IL Trojanization of routine CRB operations without visibly changing Click-1 from a compact `Program Files` trampoline to an unexpected inline script.
3. **`-TestOnlyTrustSource` Boundary (`%ProgramFiles%` Refusal + Click-1 Banner)**: Because `sidecar.json` and `test-trust-source.json` live in user-writable `$HOME\.gemini\config\plugins\cached-ram-build\`, the security boundary preventing test-source abuse against production is **High-IL's unconditional refusal of `C:\Program Files\CachedRamBuild\` (and any `%ProgramFiles%` subpath)** when `-TestOnlyTrustSource` is active, paired with the loud `[TEST-ONLY UNTRUSTED SOURCE — DO NOT APPROVE IN PRODUCTION]` Click-1 banner.
4. **Elevated Execution Two-Click Boundary (`Click-1` Consent vs `Click-2` UAC)**: In Elevated Execution, `Click-1` establishes informed human consent on the exact script and parameters, while Windows UAC (`Click-2`) is the OS privilege boundary. Consent for `-AllowUnpinnedInstaller` and `-RefreshTrustedAimHashes` is gathered at Medium IL before `Click-1`, bounded by admin-only `C:\Program Files\AIM Toolkit\`, unconditional Authenticode enforcement, `-ExpectedInstalledDigest` binding, and transparent `Click-1` argument display.

---

## 3. Staging ACLs, Copy-to-Hash TOCTOU & Archive Extraction Defenses

- **Admin-Only Installer & Provisioner Staging Base (`Assert-AdminOnlyStagingBase`)**:
  - Uses ancestor-aware `Test-AdminOnlyDirectoryAcl`: verifies `$Path` has zero ancestry reparse points, is owned by `BUILTIN\Administrators` (`S-1-5-32-544`) or `NT AUTHORITY\SYSTEM` (`S-1-5-18`), grants zero write/modify/ACL ACEs to non-admin SIDs, and has `AreAccessRulesProtected -eq $true` on `$Path` **or** on an ancestor directory passing the same admin-only owner/ACE/non-reparse check (preferring `elevated-exec`'s verified admin-only `$env:TEMP` `tmp\<runId>`).
  - Otherwise falls back to `C:\ProgramData\CachedRamBuild\stage\` after hardening **both** the parent (`C:\ProgramData\CachedRamBuild`) and child (`stage\`) with `SetAccessRuleProtection($true, $false)` and explicit `FullControl` ACEs for `SYSTEM` and `Administrators` only, wrapped in `try/finally` reparse-safe cleanup.
- **Single-Copy-Then-Hash TOCTOU Closure (`Expand-VerifiedAimPackage`)**:
  - Validates `$InstallerPath` via `Assert-SafeLocalPathChain` (local fixed/removable drive only, no UNC/device/URI paths, no `..`, no reparse points on any segment, `.zip`/`.cab` extension allowlist).
  - Opens `$safeInstaller` once (`FileShare.Read`), streams it into `$stagedArchive` inside admin-only `$stageDir` (`FileShare.None`), strips `:Zone.Identifier`, and computes SHA-256 **exclusively on `$stagedArchive`**.
- **On-Disk Migration Staging Guards (`Assert-SafeOnDiskStagingDir`, `New-OnDiskStagingRunDir`, `Assert-SafeOptionalTempRelPath`)**:
  - `Assert-SafeOnDiskStagingDir` rejects reparse points along all path segments, rejects paths resolving (including `QueryDosDeviceW` `subst` targets) to `OldDriveLetter` or `NewDriveLetter`, rejects `Network`/`Unknown`/`NoRootDirectory`/`Ram` drives (`Win32_Volume.DriveType=6`), and rejects virtual RAMDisks (`MSFT_Disk` matching `Arsenal|ImDisk|RAMDisk`).
  - `New-OnDiskStagingRunDir` validates `$UserSid`, re-verifies the `C:\ProgramData\CachedRamBuild\staging` base is not a reparse point, creates a unique `crb-stage-<timestamp>-<rand8>` directory with inheritance stripped, and grants `FullControl` exclusively to `SYSTEM` (`S-1-5-18`) and `Administrators` (`S-1-5-32-544`) during active migration. The invoking user SID is granted access only inside the `STAGED_DATA_PRESERVED` failure-recovery exit path after elevated copies and deletes cease.
  - `Assert-SafeOptionalTempRelPath` rejects control/illegal characters (`<>:"|?*`), leading/trailing slashes, leading `-`, and empty/`.`/`..` segments before excluding `<OldDrive>:\<TempRelPath>` in Robocopy.
- **Download, Archive & File-Picker Guards (`installer.mjs`, `uiApi.mjs`, `ps/browse-file.ps1`, `Expand-VerifiedAimPackage`)**:
  - `acquireAimInstaller`, `uiApi.mjs` (`computeSafeInitialDir`), and `ps/browse-file.ps1` reject UNC/network paths (`^[/\\]{2}` / non-drive-rooted paths) before any filesystem probe.
  - `installer.mjs` rejects HTML interstitial responses (`<!doctype`/`<html`), verifies `bytes` and `sha256sum`, and validates ZIP central directory entries against rooted paths, drive prefixes, null bytes, and `..`/`.` traversal (`parseZipEntries` + `Test-ZipEntrySafePath`).
  - `Assert-SafeExtractedTree` walks every entry under `$extractDir` (`AllDirectories`), rejecting any `ReparsePoint`, root escape, or unexpected ADS on `config.exe`.

---

## 4. Volume, Multi-User ACLs, Defender, Service & Reparse-Safe Controls

- **Admin-Only Mount-to-Restore & Steady-State Multi-User `R:\` ACLs**:
  - `Invoke-MountAimVolume` immediately strips inherited ACLs on `R:\` (and any `CRB_STAGE` temporary volume) and locks access to `SYSTEM` and `Administrators`. Data restoration (`robocopy /E /XJ /COPY:DATSO`) runs strictly while admin-only.
  - Only after restore finishes does `Set-RamDiskSteadyStateAcl` grant multi-user access (`R:\`, `builds`, `cache`, `plugins`: `SYSTEM`/`Administrators` FullControl, `CREATOR OWNER` IO FullControl, `Authenticated Users` RX + AddDirectory; `R:\temp`: `Authenticated Users` AddDirectory only with zero directory listing; `R:\temp\<userKey>`: inherited private per-user). `Test-RamDiskSteadyStateAcl` verifies compliance on mount, rebuild, and `detect-env.ps1` (`aclDrift`).

- **AIM-Volume-Restricted Defender Exclusions (`Set-DefenderPathExclusion`)**:
  - Refuses `C:` (`Assert-ValidDriveLetter`) and verifies `$driveUpper` is an active AIM virtual volume (`aim_ll -l` + CIM `VEN_ARSENAL`) or registered managed AIM drive (`Test-ManagedAimDriveRegistry` during dismount/cleanup) before calling `Add-MpPreference` / `Remove-MpPreference`.
- **`ShellHWDetection` Preservation (`Save`/`Restore-ShellHWDetectionOriginalStart`)**:
  - Saves pre-existing `HKLM:\SYSTEM\CurrentControlSet\Services\ShellHWDetection\Start` into `HKLM:\SOFTWARE\AIM-tk\CrbOrigShellHWStart` before temporarily setting `demand` during mount, restores the original start type on last-disk cleanup, and restarts `ShellHWDetection` only if original value was `2` (`auto`).
- **Reparse-Safe Deletion & Sizing**:
  - `Remove-DirectoryTreeSafe` / `Remove-InstalledProvisionerDir` (PowerShell) and `deleteDirectorySafe` / `getDirBytesNoFollow` (Node.js) check `ReparsePoint` / `lstatSync().isSymbolicLink()` before descending, unlinking junctions without traversing into targets.

---

## 5. Broker Secret Isolation, Input Validation & Subprocess Hygiene

- **Broker `token` / `port` Isolation (`elevatedClient.mjs`, `uiApi.mjs`)**:
  - `detectElevatedExecPrereq()` reads `elevated-exec\broker\data\runtime.json` only inside manager memory for loopback `POST /ipc/requests`.
  - `toPublicElevatedExecPrereq()` strips `token` and `port`, exposing only `{ status, ready, runnerPath, runnerExists, remediation }`. `/api/state`, `/api/stream`, `/api/action`, and `#crb-initial-state` contain zero broker secrets.
  - `hardenDataDirAcls()` restricts `DATA_DIR` (`runtime.json`, `config.json`, `projects.json`, `advisory-catalog.json`, `downloads/`, `bin/`) to `SYSTEM`, `Administrators`, and the current user SID (`queryCurrentUserSid`).
- **Strict Input Allowlists (`config.mjs`, `main.mjs`, `CrbProjectKey.ps1`, `CrbConfig.ps1`)**:
  - `validateApplySettings` performs field-by-field allowlist validation (`validateBooleanStrict`, `validateIntRange`, `validateDriveLetter`, `validateLabel`, `validateRootSubfolder`, `validateExtraDefaultBuildDirs`, `validateCcachePath`, `validateMigrationMode`, `validatePluginName`, `validateProjectKey`).
  - `validateAimSource` restricts installer source to `'pinned' | 'latest' | 'local'`.
  - `validateTrustRefreshParams` pairs strict boolean `refreshTrustedAimHashes` with 64-hex `expectedInstalledDigest`; `validateTrustResolutionParams` enforces `VALID_AIM_TRUST_RESOLUTIONS` (`'trust_current' | 'clean_reinstall_pinned' | 'clean_reinstall_latest' | 'clean_uninstall'`), `confirmCleanReinstall: true` on destructive options, `allowUnpinnedInstaller: true` on `clean_reinstall_latest`, and conflict rejection against incompatible `refreshTrustedAimHashes`.
  - `main.mjs` (`parseCliArgs(argv)`) parses `--test-trust-source-dir` and `--test-provisioner-install-dir` strictly from `process.argv` (falling back to `test-trust-source.json` next to `sidecar.json` only when omitted; never `process.env`).
- **Zero String-Interpolated PowerShell (`fsSafe.mjs`, `ps/*.ps1`)**:
  - Sidecar helpers serialize UTF-8 JSON into Base64-encoded `CRB_PS_ARGS_B64` decoded by static `sidecars/manager/ps/*.ps1` scripts via `_ps-common.ps1` (`Get-CrbPsArgs`), preventing injection and surviving typographic quotes (`U+2018`–`U+201B`).
- **Registration & Bundle Exclusion Safety (`Register-Plugin.ps1`)**:
  - `Assert-SafePluginRoot` refuses to modify or prune non-empty directories outside `$HOME\.gemini\config\plugins\` unless they already contain a `cached-ram-build` `plugin.json` or `-Force` is passed.
  - Excludes `'lib-readonly'` from the `tools/` mirror and syncs/prunes only the 4 read-only files (`AimReadOnlyCommon.ps1`, `AimDiscovery.ps1`, `AimTrust.ps1`, `trusted-aim-releases.json`) into `tools\lib-readonly\`, keeping all High-IL scripts out of the installed plugin bundle.
  - `Test-PluginRegisteredLayout` (via `shared/ps/Mirror-PluginFiles.ps1`) verifies all required runtime files (including `shared/` helpers) and rejects High-IL scripts or stray bytecode artifacts; `-TestOnlyTrustSource` requires both `-LinkSource` and `-not $sameLocation` (and strips any `test-trust-source.json` / test `args` on normal re-registration).
- **POST-Only JSON Sidecar Endpoints (`uiApi.mjs`)**:
  - All state, long-poll, picker, and mutating routes (`/api/state`, `/api/stream`, `/api/migration-plan`, `/api/browse-aim-installer`, `/api/action`) enforce `POST`-only registration with zero JSON data `GET` routes.
