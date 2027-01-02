# Security Model (`cached-ram-build`)

Cached RAM Build enforces strict privilege separation between Medium-IL build/UI components and High-IL Windows volume and driver administration, pairing Antigravity Elevated Execution with an admin-protected provisioner under `C:\Program Files\CachedRamBuild\`, locked-down GitHub checksum verification, a single-Source-of-Truth AIM catalog, admin-only staging ACLs, TOCTOU-resistant verification, and injection-free subprocess invocation.

---

## Trust Boundary & Privilege Separation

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

- **Medium-IL Cannot Self-Elevate**: All High-IL actions pass through Elevated Execution, where Click-1 confirmation establishes informed human consent on the exact script and parameters, and Windows UAC (Click-2) acts as the OS security boundary.
- **Admin-Protected High-IL Provisioner**: Production High-IL scripts run from `C:\Program Files\CachedRamBuild\` (protected ACLs with inheritance disabled, owned by Administrators or SYSTEM, Users read-only) and are excluded from installed user plugin bundles (only the 4 read-only fallback files sync into `tools\lib-readonly\`).
- **Self-Check Prelude**: Before loading libraries, routine High-IL runs verify protected root ACLs, admin ownership, zero non-admin write ACEs, zero ancestry reparse points, zero alternate data streams via PowerShell `-Stream *`, the exact 12-file manifest inventory (including `lib/PsPrimitives.ps1` and `lib/SafeDelete.ps1`), and every file's uppercase SHA-256 against `provisioner.json`. Air-gapped `-Action InstallSelf` exempts `:Zone.Identifier` on input while rejecting other ADS and copying raw `$DATA` bytes only into protected sibling directories.
- **Click-1 Trampoline & `@p` Wire Format**: Sidecar requests submit `ScriptText` with `targetMeta: null`. Present switches encode as `-Switch=true`, absent switches are omitted, and value arguments reject leading-colon values to prevent PowerShell `-File` token splitting.
- **Subprocess Hygiene & Mutex Handoff**: High-IL resolves system tools under System32, locks PATH to HKLM machine defaults, formats native arguments safely, kills timed-out child trees, and hands off active and install mutexes cleanly across self-update restarts. Denied UAC prompts (`1223`) fail closed without auto-retry.

---

## GitHub-Origin Provisioner & AIM Trust Chain

### Locked-Down GitHub HTTPS & Release Checksums

- **Origin & Tag Grammar**: Provisioner self-update downloads exclusively from `Adam5Wu/Antigravity-CachedRAMBuild` over TLS 1.2+ with manual redirect checks constrained to trusted GitHub release hosts. Production builds accept only release tags (`-rc.N` and loopback HTTP mocks are gated behind `-TestOnlyTrustSource`).
- **Fail-Closed Checksums & Caps**: Every download verifies size limits and SHA-256 digests against multi-entry `SHA256SUMS.txt`. Neither `SelfUpdate` nor `InstallSelf` exposes downgrade flags; same-protocol version or catalog downgrades are refused, while sidecar rollbacks use narrow `-AllowProtocolAlignment` surfaced visibly at Click-1.
- **Smart Catalog-Only Updates**: Incompatible major releases cannot overwrite an incompatible provisioner, while schema-compatible catalog updates perform bounded atomic in-dir swaps with rollback.

### Multi-Version Catalog, Advisory Boundary & Layered Verification

AIM Toolkit distributions pair Arsenal Authenticode-signed components (`aim_ll.exe`, `aim_cli.exe`, `aimapi.dll`, and WHQL-signed `phdskmnt.sys`) with unsigned utilities (`RamDyn.exe` is required for dynamic thin-provisioned disks). CRB enforces five trust layers:

1. **Authoritative Catalog vs Untrusted Advisory Cache**: Discovery (`detect-env.ps1`) and High-IL trust checks evaluate solely against `authoritativeCatalog` (resolved via 3-tier fallback). Background `advisory-catalog.json` drives UI update discovery only; targeting advisory-only releases sets `requiresCatalogSync` to force High-IL checksum-verified sync before unpacking.
2. **Unconditional Authenticode**: Never bypassable by any flag. Core Arsenal binaries must verify `CN="Arsenal Consulting, Inc."`, and `phdskmnt.sys` must verify `CN="Microsoft Windows Hardware Compatibility Publisher"` with zero reparse points along parent paths.
3. **64-Bit HKLM Canonical Manifest Store**: Digests of top-level executables, DLLs, and `driver:phdskmnt.sys` are stored under `HKLM:\SOFTWARE\CachedRamBuild\TrustedAimDigests` separately from AIM's own registry key. Unrecorded installs matching any verified authoritative catalog entry auto-seed silently; unexpected drift fails closed unless explicitly refreshed with matching `-ExpectedInstalledDigest` TOCTOU binding.
4. **Staged Clean Teardown**: Clean reinstall never executes untrusted binaries from AIM's install folder; it uses only verified staged tools, removes stale DriverStore OEM packages via `pnputil.exe`, cleans empty service keys, and purges folders reparse-safely.
5. **Action-Scoped Enforcement**:

| Action / Case | Trust & Signature Enforcement |
|---|---|
| SelfUpdate | Locked GitHub HTTPS + checksum verification, downgrade refusal, dual mutex handoff. |
| InstallSelf | Admin role check (unless test-only), non-UNC input, ZipSlip + exact 12-file + ADS checks, protected ACL + data-only copy. |
| InspectAimTrust / Cab | Uncached, non-throwing Authenticode, snapshot, HKLM digest, and authoritative catalog checks (zero HKLM writes; Get-AimTrustInspection stays uncached and fail-closed on every discovery pass). |
| Install / Mount / Move | Verified package extraction or `Assert-InstalledAimTrusted` before any registry, service, or mount mutations. |
| Rebuild | Verified staging, dismount + zero-unit / zero-process verification, driver-change teardown, and trusted mount. |
| InitVolumeAcl | Boot mode runs active-mutex wait and NTFS settle loop (`Elevated-AimProvisioner.ps1` / `AimVolume.ps1`) plus `Test-AimLlSigned` and volume check; interactive `-RegisterBootHook` enforces Program Files / admin-ACL HKLM guard. |
| Unmount / Label / Defender | Signed-only escape hatch (`Test-AimLlSigned` Authenticode only) so unsigned tool drift never blocks teardown, label edits, or Defender toggles. |
| UninstallAll | Verified driver uninstall removes HKLM trust store, Program Files provisioner, ProgramData (`boot\` and staging), and boot hooks; dismount-only stays signed-only. |

### Accepted Residual & Test-Only Boundaries

- **Upstream Repository Boundary**: Provisioner ZIP integrity depends on GitHub HTTPS transport and release checksums rather than external PGP/Sigstore signatures.
- **Test-Only Trust Boundary**: Because local plugin registration files are user-writable, High-IL unconditionally refuses any Program Files target when `-TestOnlyTrustSource` is active, pairing with a loud Click-1 warning banner (`TEST_ONLY_TRUST_SOURCE_BANNER`).
- **Two-Click Boundary**: Medium-IL settings consent never bypasses Windows UAC (Click-2) or unconditional Authenticode checks, and Click-1 always displays exact script arguments.

---

## Staging ACLs, ProgramData Boundary, TOCTOU & Archive Guards

- **ProgramData Boundary (`C:\ProgramData\CachedRamBuild\`)**: All four writers (`Set-CrbProgramDataRootAcl` in `AimVolume.ps1`, `Assert-AdminOnlyStagingBase` in `AimInstaller.ps1`, `New-OnDiskStagingRunDir` in `AimVolume.ps1`, and `buildBootstrapTrampoline` in `elevatedClient.mjs`) enforce a protected Administrators-owned root granting SYSTEM and Administrators FullControl and `BUILTIN\Users` solely non-inheritable `Traverse, ReadAttributes` (zero `ListDirectory`, `ReadPermissions`, or write/delete rights). This lets Medium-IL discovery inspect the boot hook path without exposing staging trees.
- **Admin-Only Staging (`stage\` and `staging\`)**: `Assert-AdminOnlyStagingBase` verifies the staging root and ancestors have zero reparse points, admin ownership, zero non-admin write ACEs, and protected inheritance, falling back to hardened `C:\ProgramData\CachedRamBuild\stage\` (`SYSTEM` and `Administrators` only). `New-OnDiskStagingRunDir` restricts OnDisk migration staging solely to `C:\ProgramData\CachedRamBuild\staging\`, granting the invoking user SID access only inside `STAGED_DATA_PRESERVED` recovery exits after elevated operations stop.
- **Copy-to-Hash TOCTOU Closure**: Installer packages are validated via `Assert-SafeLocalPathChain`, opened once with read lock, streamed into admin-only staging, stripped of `:Zone.Identifier`, and SHA-256 verified exclusively on the staged copy.
- **Download, Zip & Picker Guards**: Rejects UNC paths, HTML interstitials, size/hash mismatches, ZipSlip traversals, and post-extract reparse points or unexpected streams.

---

## Multi-User Volume ACLs, Boot Auto-Initialization & Reparse-Safe Controls

- **Admin-Only Mount-to-Restore**: Newly mounted `R:\` and `CRB_STAGE` volumes strip defaults and stay strictly SYSTEM/Administrators-only throughout robocopy restore (and `-AdminOnly` staging mounts skip boot-hook registration).
- **Simplified 4-Role / 3-Boundary Steady-State ACLs**: After restore finishes, `Set-RamDiskSteadyStateAcl` protects `temp\` and `tests\` first (so `Users:(OI)(CI)RX` never transiently propagates into existing per-user trees), then protects volume root `R:\`, leaving only three protected boundaries (`AreAccessRulesProtected = $true`: root, `temp\`, and `tests\`). All inheriting roles perform a two-step `SetOwner` to Administrators before unprotecting so no prior non-admin owner retains `WRITE_DAC` or `WRITE_OWNER`:
  - **Root** (`R:\`, protected): SYSTEM FullControl, Administrators FullControl, CREATOR OWNER `(OI)(CI)(IO)F`, `BUILTIN\Users:(OI)(CI)RX`, and `Authenticated Users:(None) CreateFiles, CreateDirectories`.
  - **SharedContainer** (`<rootSubfolder>\`, `builds\`, `cache\`, `plugins\`, unprotected): Inherits SYSTEM, Administrators, CREATOR OWNER, and `BUILTIN\Users:(OI)(CI)RX` from root, adding explicit `Authenticated Users:(None) CreateFiles, CreateDirectories`. User-created child folders do not grant cross-user create rights.
  - **PrivateUserParent** (`temp\` and `tests\`, protected): Breaks `Users:(OI)(CI)RX` inheritance and grants `BUILTIN\Users:(None) RX` plus `Authenticated Users:(None) CreateFiles, CreateDirectories`, keeping `temp\<userKey>` and `tests\<userKey>` private per user.
  - **SharedLocksDir** (`tests\.locks\`, unprotected): Inherits SYSTEM, Administrators, and CREATOR OWNER FullControl, adding explicit `BUILTIN\Users:(OI)(CI)RX` and `Authenticated Users:(None) CreateFiles` (omitting `CreateDirectories`) so users can read all lock files while deleting only their own.
- **Fail-Closed ACL Auditing**: `Test-CrbSingleSteadyStateAclTarget` rejects any Deny ACE, any inheritable `Authenticated Users` ACE across all four roles, and any `0x50000000L` generic write masks (`0x500D0156L` for Users, `0x500D0150L` for Authenticated Users), while unconditionally allowing kernel-materialized inherited `Owner:(None)F` ACEs on inheriting roles (`SharedContainer`, `SharedLocksDir`).
- **Boot-Time Auto-Initialization & Boot-Hook Guards**: Managed mounts register `AIMtkRD` `RunObject` / `<Drive>_RunObject` pointing to `C:\ProgramData\CachedRamBuild\boot\boot-<Drive>.cmd` (inside a protected `boot\` directory granting `BUILTIN\Users:(OI)(CI)(RX)`). Before writing, `Set-CrbVolumeBootHook` refuses `-TestOnlyTrustSource` or non-Program-Files provisioner paths on production `HKLM`, reparse-safely deletes and recreates pre-existing `.cmd` files under a fresh non-protected `FileSecurity`, and strips unexpected alternate data streams. At boot, `InitVolumeAcl` (with `-TempRelPathB64`) waits on the active provisioner mutex (`Elevated-AimProvisioner.ps1`) and NTFS readiness (`AimVolume.ps1`), verifies `Test-AimLlSigned` and active AIM disk identity, applies steady-state ACLs, and logs boot failures to the Windows `Application` Event Log (source `CachedRamBuild`). `Test-CrbVolumeBootHook` verifies registry persistence, non-reparse paths, `boot\` ACLs, file owner/ACLs/ADS, and exact script contents at Medium IL (`cimOnly` flags missing AIM registry persistence).
- **Defender & Reparse Safety**: Active discovery audits both steady-state ACLs and boot hooks (`aclDrift` is suppressed while `InitVolumeAcl` holds the provisioner mutex). Defender exclusions refuse `C:` and apply only to verified AIM volumes. All PowerShell and Node.js deletions inspect reparse points before descending, test scratch initialization verifies `tests`, `tests\.locks`, `tests\<userKey>`, and run directories are non-reparse, and `Exit-TestRamScratch` refuses to overwrite a symlinked `.crb-retained.json` while `readRetainedMetaSafe` reads retained metadata strictly via `lstatSync` (regular non-symlink file `<= 16384` bytes, `schemaVersion === 1`, `status === 'failed'`, and bounded ISO timestamps).
- **Fail-Closed Pin Locks & Guide Hygiene**: `kind=pin` test locks (`tests\.locks\pin-<userKey>-<hash8>.json`) are gated strictly to the test lock scope and validate single-segment `runDir`, `userKey` parity, and SHA-256 `hash8` parity. Both PowerShell (`[System.IO.File]::GetAttributes`) and Node (`isSafePathChain` plus `lstatSync`) fail closed on access errors (`UnauthorizedAccessException`, `EACCES`, `EPERM`) by keeping the pin lock live, classifying missing current-user pin targets as dead only on not-found errors. Corrupt or mismatched pin locks set `hasUnresolvedTestLocks`, blocking expiry sweeps, Clear Caches, and volume-destructive actions across both `ramRoot` and `secondaryRamRoot`. Eager `Manual-Build-Guide.md` generation writes solely inside verified non-reparse `<RamBuildRoot>`, refuses symlinked guide targets, single-quote-escapes `Set-Location -LiteralPath` blocks, and makes zero writes to `.git/info/exclude`.

---

## Broker Secret Isolation, Input Validation & HTTP Surface

- **Secret Stripping & Data ACLs**: Sidecar memory strips Elevated Execution broker tokens and ports before serializing any state or SSE payload. Startup runs `loadSidecarSdk()` and `hardenDataDirAcls()` concurrently and gates `ipc.listen()` strictly on both succeeding (fail-closed if data-directory ACL hardening fails), restricting state directories to SYSTEM, Administrators, and the invoking user SID. `getCachedUserSid()` in `shared/js/dataDir.mjs` and `fsSafe.mjs` reuse the verified SID across sync and async lookups under strict domain-SID or loose SID regex validation, spawning `whoami.exe` only on cache miss or regex mismatch.
- **Canonical Input & Cross-Language Parity**: Both PowerShell (CrbConfig.ps1, CrbCore.ps1, shared/ps/TestRamScratch.ps1) and JavaScript (shared/js/dataDir.mjs, config.mjs) enforce identical allowlists for `rootSubfolder` (rejecting reserved top-level names including `tests`, colons, leading/trailing slashes, and Windows device stems), `Get-AgyTestSanitizedUserKey` / `sanitizeCrbUserKey`, `validateTestRunDir` (rejecting path separators, `..`, trailing dots, control chars, and Windows reserved names), and sanitized test project names. Sidecar PowerShell helpers receive JSON parameters strictly via Base64 `CRB_PS_ARGS_B64`, and the persistent `psWorker` uses dedicated UTF-8 stdio pipes (`OpenStandardInput`/`OpenStandardOutput`), monotonic request IDs, kill-on-timeout desync protection, pre-dispatch-only one-shot fallback, and `queueTail`-serialized `psWorker.recycle()` after `STATUS=SYNC_OK` or `STATUS=INSTALL_SELF_OK` provisioner updates to enforce AppDomain isolation between old and updated read-only modules.
- **POST-Only JSON API, Logical-ID Containment & Bundle Exclusion**: Sidecar JSON and long-poll routes accept POST only (zero JSON GET routes), reject unauthenticated requests with 401 and wrong methods with 405, and keep High-IL scripts and dev-only test helpers (`shared\test`) excluded from installed user plugin bundles (`Register-Plugin.ps1` + `Mirror-PluginFiles.ps1`). `/api/open-folder` and `/api/build-guide` accept only logical identifiers (`kind: test|build|project-source|plugin`, `runDir`, `projectKey`, `pluginName`): RAMDisk targets verify `isSafePathChain` and non-reparse `lstatSync` file types under the active RAMDisk root, `project-source` resolves the project path strictly server-side from non-symlink `.rambuild-meta.json` or `projects.json` and verifies a local non-UNC directory target via `realpathSync.native`, `/api/build-guide` rejects whitespace/quotes before unquoted `/select,<guidePath>` Explorer invocation, and both spawn detached `explorer.exe` via argument arrays without shell interpolation.
