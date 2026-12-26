import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { StringDecoder } from 'node:string_decoder';
import { queryCurrentUserSid, readJsonSafe, runPowerShellJson, stripBom } from './fsSafe.mjs';
import { DRIVE_LETTER_RE, USER_SID_RE } from './config.mjs';
import { isPidAliveBasic } from './locks.mjs';
import {
  computeProvisionerSyncPlan,
  createProvisionerCatalog,
  parseSemver,
  compareSemver,
} from './provisionerCatalog.mjs';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const DEFAULT_PKG_VERSION =
  readJsonSafe(path.join(__dirname, 'package.json'), null)?.version || '3.0.0';

export const DEFAULT_RUNNER_PATH = 'C:\\Program Files\\AgentElevation\\Invoke-ElevatedRunner.ps1';
export const UNPINNED_INSTALLER_WARNING_BANNER =
  '[WARNING: UNPINNED AIM INSTALLER — installing non-pinned AIM Toolkit archive (unsigned config.exe / RamDiskUI.exe / RamDyn.exe)]';
export const TRUST_REFRESH_WARNING_BANNER =
  '[WARNING: REFRESH TRUSTED AIM HASHES — recording modified or unrecorded on-disk AIM binaries into HKLM]';
export const CLEAN_REINSTALL_WARNING_BANNER =
  '[WARNING: CLEAN RE-INSTALL AIM TOOLKIT — dismounting all AIM RAMDisks, purging C:\\Program Files\\AIM Toolkit, and reinstalling]';
export const CLEAN_UNINSTALL_WARNING_BANNER =
  '[WARNING: VERIFIED CLEAN UNINSTALL AIM TOOLKIT — dismounting AIM RAMDisks and purging C:\\Program Files\\AIM Toolkit via staged verified binaries]';
export const TEST_ONLY_TRUST_SOURCE_BANNER =
  '[TEST-ONLY UNTRUSTED SOURCE — DO NOT APPROVE IN PRODUCTION]';

export const KNOWN_PROVISIONER_SWITCHES = new Set([
  'ForceDismount',
  'UninstallDriver',
  'UpdateOnly',
  'AllowUnpinnedInstaller',
  'RefreshTrustedAimHashes',
  'CleanReinstall',
  'DismountOtherAimDisks',
  'TestOnlyTrustSource',
  'BestEffort',
  'AllowProtocolAlignment',
  'AsJson',
]);

const PS_ARG_KEY_RE = /^-([A-Za-z0-9]+)$/;
const PS_COLON_ARG_RE = /^-.*:/;

export function encodeProvisionerWireArgs(psArgs) {
  if (!Array.isArray(psArgs)) {
    throw new Error('Provisioner arguments must be an array.');
  }
  const encoded = [];
  for (let i = 0; i < psArgs.length; i += 1) {
    const rawToken = String(psArgs[i] ?? '');
    const keyMatch = rawToken.match(PS_ARG_KEY_RE);
    if (!keyMatch) {
      throw new Error(`Invalid provisioner parameter token '${rawToken}'.`);
    }
    const key = keyMatch[1];
    if (KNOWN_PROVISIONER_SWITCHES.has(key)) {
      encoded.push(`-${key}=true`);
      continue;
    }
    if (i + 1 >= psArgs.length || psArgs[i + 1] === undefined || psArgs[i + 1] === null) {
      throw new Error(`Missing value for provisioner parameter '-${key}'.`);
    }
    const val = String(psArgs[i + 1]);
    i += 1;
    if (PS_COLON_ARG_RE.test(val)) {
      throw new Error(`Disallowed colon-prefixed value for '-${key}': '${val}'.`);
    }
    encoded.push(`-${key}`, val);
  }
  return encoded;
}

function escapePsSingleQuoted(value) {
  return String(value ?? '').replace(/'/g, "''");
}

function hasCompatibleAdvisoryForBootstrap({
  sidecarVersion,
  advisoryLatestTag,
  advisoryCatalog,
  authoritativeCatalog,
}) {
  if (advisoryLatestTag) {
    const advSem = parseSemver(advisoryLatestTag);
    const sideSem = parseSemver(sidecarVersion);
    if (advSem && sideSem && advSem.major === sideSem.major) {
      if (compareSemver(advisoryLatestTag, `v${String(sidecarVersion).replace(/^v/i, '')}`) > 0) {
        return true;
      }
    }
  }
  if (
    advisoryCatalog &&
    advisoryCatalog.schemaVersion === 1 &&
    authoritativeCatalog &&
    Number(advisoryCatalog.catalogVersion) > Number(authoritativeCatalog.catalogVersion)
  ) {
    return true;
  }
  return false;
}

export function buildSyncBannerLines(
  syncPlan,
  installedMeta,
  { sidecarVersion = DEFAULT_PKG_VERSION, testOnlyTrustSource = false } = {}
) {
  const lines = [];
  if (testOnlyTrustSource) {
    lines.push(TEST_ONLY_TRUST_SOURCE_BANNER);
  }
  if (!syncPlan || typeof syncPlan !== 'object') return lines;
  if (syncPlan.mode === 'bootstrap') {
    lines.push(`[Provisioner Sync: bootstrap -> v${String(sidecarVersion).replace(/^v/i, '')}]`);
  } else if (syncPlan.mode === 'self_update_required') {
    if (syncPlan.protocolAlignment) {
      lines.push(
        `[Provisioner Protocol Alignment: v${installedMeta?.version || '?'} -> v${String(sidecarVersion).replace(/^v/i, '')}]`
      );
    } else {
      lines.push('[Mandatory Provisioner/Catalog Sync]');
    }
  } else if (syncPlan.mode === 'self_update_optional') {
    lines.push(`[Provisioner Sync: v${installedMeta?.version || '?'} -> latest]`);
  }
  return lines;
}

export function buildRoutineTrampoline({
  installDir,
  syncPlan,
  expectedProtocol = 1,
  testOnlyTrustSource = false,
} = {}) {
  const entryScript = escapePsSingleQuoted(path.join(installDir, 'Elevated-AimProvisioner.ps1'));
  const escapedInstallDir = escapePsSingleQuoted(installDir);
  const testFlag = testOnlyTrustSource ? ' -TestOnlyTrustSource' : '';
  const lines = [
    "$ErrorActionPreference = 'Stop'",
    '$global:LASTEXITCODE = 0',
  ];

  if (syncPlan?.mode === 'self_update_required' || syncPlan?.mode === 'self_update_optional') {
    let syncCmd = `& '${entryScript}' -Action SelfUpdate -MaxProtocol ${Number(expectedProtocol)}`;
    if (syncPlan.targetTag) {
      syncCmd += ` -TargetTag '${escapePsSingleQuoted(syncPlan.targetTag)}'`;
    }
    if (syncPlan.bestEffort) {
      syncCmd += ' -BestEffort';
    }
    if (testOnlyTrustSource) {
      syncCmd += ` -InstallDir '${escapedInstallDir}' -TestOnlyTrustSource`;
    }
    lines.push(syncCmd);
    lines.push('if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }');
  }

  lines.push(
    "$p = @{}; for ($i = 0; $i -lt $args.Count; $i++) {",
    "  if ($args[$i] -match '^-([A-Za-z0-9]+)=(true|false)$') { $p[$Matches[1]] = ($Matches[2] -eq 'true') }",
    "  elseif ($args[$i] -match '^-([A-Za-z0-9]+)$' -and ($i + 1) -lt $args.Count) { $p[$Matches[1]] = $args[++$i] }",
    '  else { throw "Invalid arg token: $($args[$i])" }',
    '}',
    `& '${entryScript}'${testFlag} @p`,
    'exit $LASTEXITCODE'
  );
  return lines.join('\n');
}

export function buildBootstrapTrampoline({
  installDir,
  sidecarVersion = DEFAULT_PKG_VERSION,
  expectedProtocol = 1,
  syncPlan = null,
  chainSelfUpdate = false,
  testOnlyTrustSource = false,
  testTrustSourceDir = null,
} = {}) {
  const escapedInstallDir = escapePsSingleQuoted(installDir);
  const entryScript = escapePsSingleQuoted(path.join(installDir, 'Elevated-AimProvisioner.ps1'));
  const testFlag = testOnlyTrustSource ? ' -TestOnlyTrustSource' : '';

  if (testOnlyTrustSource && testTrustSourceDir) {
    const sourceEntry = escapePsSingleQuoted(
      path.join(String(testTrustSourceDir), 'Elevated-AimProvisioner.ps1')
    );
    return [
      "$ErrorActionPreference = 'Stop'",
      '$global:LASTEXITCODE = 0',
      `& '${sourceEntry}' -Action InstallSelf -InstallDir '${escapedInstallDir}' -TestOnlyTrustSource`,
      'if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }',
      "$p = @{}; for ($i = 0; $i -lt $args.Count; $i++) {",
      "  if ($args[$i] -match '^-([A-Za-z0-9]+)=(true|false)$') { $p[$Matches[1]] = ($Matches[2] -eq 'true') }",
      "  elseif ($args[$i] -match '^-([A-Za-z0-9]+)$' -and ($i + 1) -lt $args.Count) { $p[$Matches[1]] = $args[++$i] }",
      '  else { throw "Invalid arg token: $($args[$i])" }',
      '}',
      `& '${entryScript}' -TestOnlyTrustSource @p`,
      'exit $LASTEXITCODE',
    ].join('\n');
  }

  const cleanVer = String(sidecarVersion || DEFAULT_PKG_VERSION).trim().replace(/^v/i, '');
  const targetTag = `v${cleanVer}`;
  const needsChain = Boolean(chainSelfUpdate || syncPlan?.requiresCatalogSync);
  const chainBestEffort = syncPlan?.requiresCatalogSync && !syncPlan?.bestEffortCatalogSync ? '' : ' -BestEffort';

  const lines = [
    "$ErrorActionPreference = 'Stop'",
    '$global:LASTEXITCODE = 0',
    `$installDir = '${escapedInstallDir}'`,
    `$tag = '${escapePsSingleQuoted(targetTag)}'`,
    "$repo = 'Adam5Wu/Antigravity-CachedRAMBuild'",
    "$allowedHosts = @('github.com', 'objects.githubusercontent.com', 'release-assets.githubusercontent.com')",
    '$expectedFiles = @(',
    "  'Elevated-AimProvisioner.ps1', 'manifest-meta.json', 'trusted-aim-releases.json',",
    "  'lib/AimReadOnlyCommon.ps1', 'lib/AimDiscovery.ps1', 'lib/AimTrust.ps1',",
    "  'lib/AimCommon.ps1', 'lib/AimInstaller.ps1', 'lib/AimVolume.ps1', 'lib/AimSelfUpdate.ps1'",
    ')',
    '$secProto = [System.Net.SecurityProtocolType]::Tls12',
    "if ([Enum]::IsDefined([System.Net.SecurityProtocolType], 'Tls13')) { $secProto = $secProto -bor [System.Net.SecurityProtocolType]::Tls13 }",
    '[System.Net.ServicePointManager]::SecurityProtocol = $secProto',
    'function Invoke-CrbBootFetch([string]$RelPath, [int]$MaxBytes) {',
    '  $cur = [Uri]"https://github.com/$repo/$($RelPath.TrimStart(\'/\'))" ; $dl = [DateTime]::UtcNow.AddMilliseconds(30000)',
    '  for ($hop = 0; $hop -le 5; $hop++) {',
    '    if ($cur.Scheme -ne \'https\' -or -not $cur.IsDefaultPort -or ($allowedHosts -notcontains $cur.Host.ToLowerInvariant())) { throw "Disallowed URL: $cur" }',
    '    $rem = [int][math]::Ceiling(($dl - [DateTime]::UtcNow).TotalMilliseconds); if ($rem -le 0) { throw "Download timed out: $cur" }',
    '    $req = [System.Net.HttpWebRequest][System.Net.WebRequest]::Create($cur)',
    '    $req.AllowAutoRedirect = $false; $req.UserAgent = \'CRB-Bootstrap/3.0\'; $req.Timeout = $rem; $req.ReadWriteTimeout = $rem',
    '    $resp = $null',
    '    try {',
    '      try { $resp = [System.Net.HttpWebResponse]$req.GetResponse() } catch [System.Net.WebException] { if ($null -ne $_.Exception.Response) { $resp = [System.Net.HttpWebResponse]$_.Exception.Response } else { throw } }',
    '      $sc = [int]$resp.StatusCode',
    '      if ($sc -in @(301, 302, 303, 307, 308)) { $loc = $resp.Headers[\'Location\']; if ([string]::IsNullOrWhiteSpace($loc)) { throw "Missing Location" }; $cur = [Uri]::new($cur, $loc); continue }',
    '      if ($sc -lt 200 -or $sc -ge 300) { throw "HTTP $sc fetching $cur" }',
    '      if ($resp.ContentLength -gt $MaxBytes) { throw "Response exceeds max bytes ($MaxBytes)" }',
    '      $st = $resp.GetResponseStream(); $ms = New-Object System.IO.MemoryStream',
    '      try {',
    '        $buf = New-Object byte[] 16384; [int64]$tot = 0',
    '        while (($n = $st.Read($buf, 0, $buf.Length)) -gt 0) { $tot += $n; if ($tot -gt $MaxBytes) { throw "Exceeded $MaxBytes bytes" }; $ms.Write($buf, 0, $n) }',
    '        return ,$ms.ToArray()',
    '      } finally { $ms.Dispose(); if ($null -ne $st) { $st.Dispose() } }',
    '    } finally { if ($null -ne $resp) { $resp.Dispose() } }',
    '  }',
    '  throw "Too many redirects fetching $RelPath"',
    '}',
    'function Test-CrbAdminDir([string]$DirPath) {',
    '  if ([string]::IsNullOrWhiteSpace($DirPath) -or -not [System.IO.Directory]::Exists($DirPath)) { return $false }',
    '  $adm = @(\'S-1-5-32-544\', \'S-1-5-18\'); $mask = [int64]0x500D0156; $c = [System.IO.Path]::GetFullPath($DirPath).TrimEnd(\'\\\'); $root = [System.IO.Path]::GetPathRoot($c); $prot = $false',
    '  while (-not [string]::IsNullOrEmpty($c)) {',
    '    if (([System.IO.File]::GetAttributes($c) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { return $false }',
    '    $acl = [System.IO.Directory]::GetAccessControl($c, ([System.Security.AccessControl.AccessControlSections]::Owner -bor [System.Security.AccessControl.AccessControlSections]::Access))',
    '    $own = $acl.GetOwner([System.Security.Principal.SecurityIdentifier]); if ($null -eq $own -or ($adm -notcontains $own.Value)) { return $false }',
    '    foreach ($r in $acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])) {',
    '      if ($r.AccessControlType -eq \'Allow\' -and ($adm -notcontains $r.IdentityReference.Value) -and (((([int64][int]$r.FileSystemRights) -band 0xFFFFFFFFL) -band $mask) -ne 0)) { return $false }',
    '    }',
    '    if ($acl.AreAccessRulesProtected) { $prot = $true; break }',
    '    if ($c.Equals($root, \'OrdinalIgnoreCase\') -or $c.Equals($root.TrimEnd(\'\\\'), \'OrdinalIgnoreCase\')) { break }',
    '    $p = [System.IO.Directory]::GetParent($c); if ($null -eq $p) { break }; $c = $p.FullName',
    '  }',
    '  return $prot',
    '}',
    '$stageBase = $env:TEMP',
    'if (-not (Test-CrbAdminDir $stageBase)) {',
    '  $pd = Join-Path ([Environment]::GetFolderPath(\'CommonApplicationData\')) \'CachedRamBuild\'',
    '  $stageBase = Join-Path $pd \'stage\'',
    '  foreach ($d in @($pd, $stageBase)) {',
    '    if (-not [System.IO.Directory]::Exists($d)) { [void][System.IO.Directory]::CreateDirectory($d) }',
    '    if (([System.IO.File]::GetAttributes($d) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { throw "ReparsePoint in $d" }',
    '    $s = New-Object System.Security.AccessControl.DirectorySecurity',
    '    $s.SetOwner([System.Security.Principal.SecurityIdentifier]\'S-1-5-32-544\'); $s.SetAccessRuleProtection($true, $false)',
    '    $inh = [System.Security.AccessControl.InheritanceFlags]\'ContainerInherit,ObjectInherit\'',
    '    $s.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule([System.Security.Principal.SecurityIdentifier]\'S-1-5-18\', \'FullControl\', $inh, \'None\', \'Allow\')))',
    '    $s.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule([System.Security.Principal.SecurityIdentifier]\'S-1-5-32-544\', \'FullControl\', $inh, \'None\', \'Allow\')))',
    '    [System.IO.Directory]::SetAccessControl($d, $s)',
    '  }',
    '}',
    '$stageDir = Join-Path $stageBase (\'crb_boot_\' + [guid]::NewGuid().ToString(\'N\'))',
    '[void][System.IO.Directory]::CreateDirectory($stageDir)',
    'try {',
    '  $sumsTxt = ([System.Text.UTF8Encoding]::new($false, $true)).GetString((Invoke-CrbBootFetch "releases/download/$tag/SHA256SUMS.txt" 65536))',
    '  $expZipSha = $null',
    '  foreach ($ln in ($sumsTxt -split "\\r?\\n")) { if ($ln.Trim() -match \'\\A([0-9a-fA-F]{64})\\s+\\*?CRB-Provisioner\\.zip\\z\') { $expZipSha = $Matches[1].ToUpperInvariant(); break } }',
    '  if ([string]::IsNullOrWhiteSpace($expZipSha)) { throw "SHA256SUMS.txt missing CRB-Provisioner.zip" }',
    '  $zipBytes = Invoke-CrbBootFetch "releases/download/$tag/CRB-Provisioner.zip" 16777216',
    '  $sha = [System.Security.Cryptography.SHA256]::Create()',
    '  try { $actZipSha = ([BitConverter]::ToString($sha.ComputeHash($zipBytes)) -replace \'-\', \'\').ToUpperInvariant() } finally { $sha.Dispose() }',
    '  if ($actZipSha -ne $expZipSha) { throw "CRB-Provisioner.zip SHA-256 mismatch: expected $expZipSha, got $actZipSha" }',
    '  [void][System.Reflection.Assembly]::LoadWithPartialName(\'System.IO.Compression\'); [void][System.Reflection.Assembly]::LoadWithPartialName(\'System.IO.Compression.FileSystem\')',
    '  $ms = New-Object System.IO.MemoryStream(, $zipBytes); $zip = $null; $seen = New-Object \'System.Collections.Generic.HashSet[string]\' ([StringComparer]::Ordinal)',
    '  try {',
    '    $zip = New-Object System.IO.Compression.ZipArchive($ms, [System.IO.Compression.ZipArchiveMode]::Read, $false)',
    '    $rootWithSep = [System.IO.Path]::GetFullPath($stageDir).TrimEnd(\'\\\') + \'\\\'',
    '    foreach ($ent in $zip.Entries) {',
    '      if ([string]::IsNullOrEmpty($ent.Name) -and ($ent.FullName.EndsWith(\'/\') -or $ent.FullName.EndsWith(\'\\\'))) { continue }',
    '      $rel = ($ent.FullName -replace \'\\\\\', \'/\').TrimStart(\'/\')',
    '      if ($rel.Contains([char]0) -or $rel -match \':\' -or ($rel.Split([char[]]@(\'/\')) -contains \'..\') -or ($expectedFiles -notcontains $rel) -or (-not $seen.Add($rel))) { throw "Unsafe zip entry: $rel" }',
    '      $dst = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($stageDir, ($rel -replace \'/\', \'\\\')))',
    '      if (-not $dst.StartsWith($rootWithSep, \'OrdinalIgnoreCase\')) { throw "ZipSlip: $rel" }',
    '      $par = [System.IO.Path]::GetDirectoryName($dst); if (-not [System.IO.Directory]::Exists($par)) { [void][System.IO.Directory]::CreateDirectory($par) }',
    '      $es = $ent.Open(); $ems = New-Object System.IO.MemoryStream',
    '      try { $es.CopyTo($ems); [System.IO.File]::WriteAllBytes($dst, $ems.ToArray()) } finally { $ems.Dispose(); $es.Dispose() }',
    '    }',
    '  } finally { if ($null -ne $zip) { $zip.Dispose() }; $ms.Dispose() }',
    '  foreach ($rf in $expectedFiles) { if (-not $seen.Contains($rf)) { throw "Missing $rf in CRB-Provisioner.zip" } }',
    `  & (Join-Path $stageDir 'Elevated-AimProvisioner.ps1') -Action InstallSelf -InstallDir $installDir -ReleaseTag $tag${testFlag}`,
    '  if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }',
    '} finally {',
    '  if ([System.IO.Directory]::Exists($stageDir)) {',
    '    try {',
    '      $stk = New-Object System.Collections.Generic.Stack[string]; $stk.Push($stageDir); $dirs = New-Object System.Collections.Generic.List[string]',
    '      while ($stk.Count -gt 0) { $cur = $stk.Pop(); $dirs.Add($cur); $di = New-Object System.IO.DirectoryInfo($cur); foreach ($f in $di.GetFiles()) { $f.Attributes = \'Normal\'; $f.Delete() }; foreach ($sd in $di.GetDirectories()) { if (($sd.Attributes -band \'ReparsePoint\') -ne 0) { $sd.Delete($false) } else { $stk.Push($sd.FullName) } } }',
    '      for ($diIdx = $dirs.Count - 1; $diIdx -ge 0; $diIdx--) { [System.IO.Directory]::Delete($dirs[$diIdx], $false) }',
    '    } catch {}',
    '  }',
    '}',
  ];

  if (needsChain) {
    lines.push(
      `& '${entryScript}' -Action SelfUpdate -MaxProtocol ${Number(expectedProtocol)}${chainBestEffort}${testFlag ? ` -InstallDir '${escapedInstallDir}' -TestOnlyTrustSource` : ''}`,
      'if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }'
    );
  }

  lines.push(
    "$p = @{}; for ($i = 0; $i -lt $args.Count; $i++) {",
    "  if ($args[$i] -match '^-([A-Za-z0-9]+)=(true|false)$') { $p[$Matches[1]] = ($Matches[2] -eq 'true') }",
    "  elseif ($args[$i] -match '^-([A-Za-z0-9]+)$' -and ($i + 1) -lt $args.Count) { $p[$Matches[1]] = $args[++$i] }",
    '  else { throw "Invalid arg token: $($args[$i])" }',
    '}',
    `& '${entryScript}'${testFlag} @p`,
    'exit $LASTEXITCODE'
  );

  return lines.join('\n');
}

export function toPublicElevatedExecPrereq(internal) {
  return {
    status: internal?.status || 'not_installed',
    ready: Boolean(internal?.ready),
    runnerPath: internal?.runnerPath || DEFAULT_RUNNER_PATH,
    runnerExists: Boolean(internal?.runnerExists),
    remediation: internal?.remediation || '',
  };
}

export function buildElevatedReason(baseReason, opts = {}) {
  const o = opts && typeof opts === 'object' ? opts : {};
  const lines = [];
  if (Array.isArray(o.syncBanners)) {
    for (const b of o.syncBanners) {
      if (b && String(b).trim()) lines.push(String(b).trim());
    }
  }
  if (o.cleanReinstall) {
    lines.push(CLEAN_REINSTALL_WARNING_BANNER);
    if (Array.isArray(o.affectedDiskLetters) && o.affectedDiskLetters.length > 0) {
      lines.push(`Affected RAMDisks (files wiped): ${o.affectedDiskLetters.map((d) => `${d}:`).join(', ')}`);
    }
  } else if (o.cleanUninstall) {
    lines.push(CLEAN_UNINSTALL_WARNING_BANNER);
    if (Array.isArray(o.affectedDiskLetters) && o.affectedDiskLetters.length > 0) {
      lines.push(`Affected RAMDisks (files wiped): ${o.affectedDiskLetters.map((d) => `${d}:`).join(', ')}`);
    }
  }
  if (o.allowUnpinnedInstaller) {
    lines.push(UNPINNED_INSTALLER_WARNING_BANNER);
    if (o.installerSha256) {
      lines.push(`Archive SHA-256: ${String(o.installerSha256).slice(0, 16)}…`);
    }
  }
  if (o.refreshTrustedAimHashes) {
    lines.push(TRUST_REFRESH_WARNING_BANNER);
    if (o.expectedInstalledDigest) {
      lines.push(`Manifest SHA-256: ${String(o.expectedInstalledDigest).slice(0, 16)}…`);
    }
    if (Array.isArray(o.changedSummary) && o.changedSummary.length > 0) {
      lines.push(`Changed binaries: ${o.changedSummary.join(', ')}`);
    }
  }
  lines.push(baseReason);
  return lines.join('\n');
}

export function formatElevatedFailure(res) {
  const ec = Number(res?.exitCode);
  if (ec === 1223) return 'Elevation was denied by user (1223).';
  if (ec === 1201) return 'Elevation request was cancelled (1201).';
  if (ec === 1207) return 'Elevated process was terminated (1207).';
  if (ec === 1460) return 'Click-1 approval timed out (1460).';
  if (ec === 1202) return 'Interactive session unavailable (1202). Unlock WinSta0\\Default and retry.';
  if (ec === 1203) return 'Elevated Execution sidecar broker is unavailable (1203).';
  if (ec === 1204) return 'Elevated Execution High-IL runner is not installed (1204).';
  if (ec === 1205 || ec === 1206) return `Integrity or argument validation failed (${ec}): ${res?.message || ''}`.trim();
  return res?.message || `Provisioner failed with outcome '${res?.outcome || 'ERROR'}' (exit ${ec}).`;
}

export function assertElevatedOk(elevRes, { onError } = {}) {
  if (!elevRes?.ok) {
    const err = new Error(formatElevatedFailure(elevRes));
    err.httpStatus = elevRes?.exitCode === 1223 ? 409 : 500;
    err.exitCode = elevRes?.exitCode;
    err.outcome = elevRes?.outcome;
    if (typeof onError === 'function') {
      onError(err.message);
    }
    throw err;
  }
}

export function createElevatedClient({
  dataDir,
  elevatedDataDir,
  toolsDir,
  psDir,
  fetchFn,
  configStore,
  scanner,
  getActiveUiJob,
  setJobProgress,
  clearActiveUiJob,
  bumpSeq,
  isClosed,
  userSidOpt,
  refreshExplorerVolumeOpt,
  skipExplorerRefresh = false,
  probeProvisionerMutexOpt = null,
  provisionerCatalog = null,
  sidecarVersion = DEFAULT_PKG_VERSION,
  expectedProtocol = 1,
  testTrustSourceDir = null,
  testProvisionerInstallDir = null,
}) {
  let reconcileTimer = null;
  let cachedUserSid = null;

  const effectiveCatalog =
    provisionerCatalog ||
    createProvisionerCatalog({
      dataDir,
      toolsDir,
      testTrustSourceDir,
      testProvisionerInstallDir,
      fetchFn,
      bumpSeq,
      isClosed,
      disableAdvisoryFetch: true,
    });

  function detectElevatedExecPrereq() {
    const runnerPath = process.env.ELEVATED_EXEC_RUNNER_PATH || DEFAULT_RUNNER_PATH;
    const elevRtPath = path.join(elevatedDataDir, 'runtime.json');
    const runnerExists = fs.existsSync(runnerPath);
    const rt = readJsonSafe(elevRtPath, null);
    const rtPid = Number(rt?.pid || 0);
    const rtPort = Number(rt?.port || 0);
    const rtToken = typeof rt?.token === 'string' ? rt.token.trim() : '';
    const brokerAlive = rtPort >= 1 && rtPort <= 65535 && rtToken.length > 0 && isPidAliveBasic(rtPid);

    let status = 'not_installed';
    let remediation =
      'Install and enable Antigravity-ElevatedExecution (elevated-exec), then run its installer to set up Invoke-ElevatedRunner.ps1.';
    if (brokerAlive && runnerExists) {
      status = 'ready';
      remediation = '';
    } else if (!runnerExists && brokerAlive) {
      status = 'runner_not_installed';
      remediation = `High-IL runner '${runnerPath}' is missing. Open the Elevated Execution side panel and install the runner.`;
    } else if (runnerExists && !brokerAlive) {
      status = 'sidecar_stopped';
      remediation = 'Elevated Execution sidecar broker is not running. Open the Elevated Execution side panel to start it.';
    }

    return {
      status,
      ready: status === 'ready',
      port: brokerAlive ? rtPort : null,
      token: brokerAlive ? rtToken : null,
      runnerPath,
      runnerExists,
      remediation,
    };
  }

  function getPublicElevatedExecPrereq() {
    return toPublicElevatedExecPrereq(detectElevatedExecPrereq());
  }

  async function invokeElevatedProvisioner(reason, psArgs, opts = {}) {
    const elev = detectElevatedExecPrereq();
    if (!elev.ready) {
      const err = new Error(elev.remediation || 'Elevated Execution is not ready.');
      err.code = elev.status === 'runner_not_installed' ? 1204 : 1203;
      throw err;
    }

    const encodedArgs = encodeProvisionerWireArgs(psArgs);
    const installedMeta = effectiveCatalog.readInstalledProvisionerMeta();
    const advisoryState = effectiveCatalog.getCachedAdvisory();
    const authCatalog = effectiveCatalog.loadAuthoritativeCatalog();
    const isTestOnly =
      effectiveCatalog.isTestOnlyTrustSource() ||
      Boolean(testTrustSourceDir || testProvisionerInstallDir);
    const resolvedTestSourceDir = testTrustSourceDir || effectiveCatalog.getTestTrustSourceDir();
    const installDir = effectiveCatalog.getInstallDir();

    const syncPlan = computeProvisionerSyncPlan({
      installedMeta,
      expectedProtocol,
      sidecarVersion,
      advisoryLatestTag: advisoryState?.latestTag || null,
      advisoryCatalog: advisoryState?.catalog || null,
      actionName: opts?.actionName || '',
      uninstallDriver: Boolean(opts?.uninstallDriver),
      requiresCatalogSync: Boolean(opts?.requiresCatalogSync),
      bestEffortCatalogSync: Boolean(opts?.bestEffortCatalogSync),
    });

    const chainSelfUpdate =
      syncPlan.mode === 'bootstrap' &&
      (Boolean(opts?.requiresCatalogSync) ||
        hasCompatibleAdvisoryForBootstrap({
          sidecarVersion,
          advisoryLatestTag: advisoryState?.latestTag || null,
          advisoryCatalog: advisoryState?.catalog || null,
          authoritativeCatalog: authCatalog,
        }));

    const scriptText =
      syncPlan.mode === 'bootstrap'
        ? buildBootstrapTrampoline({
            installDir,
            sidecarVersion,
            expectedProtocol,
            syncPlan,
            chainSelfUpdate,
            testOnlyTrustSource: isTestOnly,
            testTrustSourceDir: resolvedTestSourceDir,
          })
        : buildRoutineTrampoline({
            installDir,
            syncPlan,
            expectedProtocol,
            testOnlyTrustSource: isTestOnly,
          });

    const bannerLines = buildSyncBannerLines(syncPlan, installedMeta, {
      sidecarVersion,
      testOnlyTrustSource: isTestOnly,
    });
    const fullReason =
      bannerLines.length > 0 ? `${bannerLines.join('\n')}\n${String(reason || '')}` : String(reason || '');

    if (syncPlan.mode === 'bootstrap') {
      setJobProgress({
        logLine: isTestOnly
          ? 'Bootstrapping test-only CRB provisioner…'
          : `Bootstrapping CRB provisioner v${String(sidecarVersion).replace(/^v/i, '')}…`,
      });
    } else if (syncPlan.mode === 'self_update_required' && syncPlan.protocolAlignment) {
      setJobProgress({ logLine: 'Aligning provisioner protocol…' });
    } else if (syncPlan.mode === 'self_update_required' || syncPlan.mode === 'self_update_optional') {
      setJobProgress({ logLine: 'Syncing verified AIM catalog…' });
    }

    const url = `http://127.0.0.1:${elev.port}/ipc/requests`;
    const body = {
      mode: 'ScriptText',
      reason: fullReason,
      script: scriptText,
      args: encodedArgs,
      workDir: dataDir,
      encoding: 'auto',
      normalWindow: false,
      targetMeta: null,
      sourceMeta: {
        conversationId: '',
        stepIndex: 0,
        toolCallId: '',
      },
    };

    try {
      const resp = await fetchFn(url, {
        method: 'POST',
        headers: {
          Authorization: `Bearer ${elev.token}`,
          'Content-Type': 'application/json; charset=utf-8',
          Accept: 'text/event-stream',
        },
        body: JSON.stringify(body),
      });

      if (!resp.ok) {
        let errJson = null;
        try {
          errJson = await resp.json();
        } catch {}
        const msg = errJson?.message || errJson?.error || `elevated-exec returned HTTP ${resp.status}`;
        const e = new Error(msg);
        e.httpStatus = resp.status;
        e.outcome = errJson?.outcome || null;
        e.exitCode = errJson?.exitCode ?? null;
        throw e;
      }

      const stdoutLines = [];
      const stderrLines = [];
      let finalOutcome = null;
      let currentEvent = 'message';
      let dataLines = [];
      const decoder = new StringDecoder('utf8');
      let lineBuf = '';

      const processLine = (rawLine) => {
        const line = rawLine.replace(/\r$/, '');
        if (line === '') {
          if (dataLines.length > 0) {
            const payloadStr = dataLines.join('\n');
            dataLines = [];
            let payload = null;
            try {
              payload = JSON.parse(payloadStr);
            } catch {
              payload = { text: payloadStr };
            }
            if (currentEvent === 'pending' || currentEvent === 'state') {
              const st = payload?.state || 'RUNNING';
              const runningMsgMap = {
                Unmount: 'Removing RAMDisk (High IL)…',
                UninstallAll: 'Removing RAMDisk & AIM Toolkit driver (High IL)…',
                UpdateAim: 'Updating AIM Toolkit (High IL)…',
                SetDefenderExclusion: 'Updating Windows Defender exclusion (High IL)…',
                SetVolumeLabel: 'Updating volume label (High IL)…',
                MoveDriveLetter: 'Moving RAMDisk drive letter (High IL)…',
                Rebuild: 'Rebuilding RAMDisk (High IL)…',
                Mount: 'Remounting RAMDisk (High IL)…',
                FinishPostRebootMount: 'Mounting RAMDisk after reboot (High IL)…',
              };
              const curJob = getActiveUiJob();
              const runningMsg = runningMsgMap[curJob?.action] || 'Provisioning RAMDisk (High IL)…';
              const msg =
                st === 'AWAITING_CLICK1'
                  ? 'Awaiting Click-1 Approval in Elevated Execution…'
                  : st === 'AWAITING_UAC'
                    ? 'Awaiting Windows UAC prompt…'
                    : st === 'RUNNING'
                      ? runningMsg
                      : `Queued (${st})…`;
              setJobProgress({ elevatedState: st, phase: st.toLowerCase(), message: msg });
            } else if (currentEvent === 'stdout' && payload?.text != null) {
              const txt = String(payload.text);
              for (const l of txt.split(/\r?\n/)) {
                if (l) {
                  stdoutLines.push(l);
                  setJobProgress({ logLine: l });
                  if (l.includes('[cached-ram-build] STATUS=SYNC_OK')) {
                    setJobProgress({ logLine: 'Provisioner & verified AIM catalog synchronized.' });
                  } else if (l.includes('[cached-ram-build] STATUS=SYNC_CATALOG_ONLY_OK')) {
                    setJobProgress({ logLine: 'Updated verified AIM catalog (compatibility fallback).' });
                  } else if (l.includes('[cached-ram-build] STATUS=SYNC_SKIPPED_OFFLINE')) {
                    setJobProgress({
                      logLine: `Provisioner sync skipped (offline; using installed v${installedMeta?.version || sidecarVersion}).`,
                    });
                  } else if (l.includes('[cached-ram-build] STATUS=SYNC_SKIPPED_INCOMPATIBLE_SCHEMA')) {
                    setJobProgress({
                      logLine: 'Skipped AIM catalog sync (newer catalog format requires plugin update).',
                    });
                  }
                }
              }
            } else if (currentEvent === 'stderr' && payload?.text != null) {
              const txt = String(payload.text);
              for (const l of txt.split(/\r?\n/)) {
                if (l) {
                  stderrLines.push(l);
                  setJobProgress({ logLine: `[stderr] ${l}` });
                }
              }
            } else if (currentEvent === 'outcome' || (currentEvent === 'done' && !finalOutcome)) {
              finalOutcome = payload;
            }
          }
          currentEvent = 'message';
          return;
        }
        if (line.startsWith(':')) return;
        if (line.startsWith('event:')) {
          currentEvent = line.slice(6).trim();
        } else if (line.startsWith('data:')) {
          dataLines.push(line.slice(5).trimStart());
        }
      };

      if (resp.body && typeof resp.body.getReader === 'function') {
        const reader = resp.body.getReader();
        while (true) {
          const { done, value } = await reader.read();
          if (done) break;
          lineBuf += decoder.write(Buffer.from(value));
          const parts = lineBuf.split('\n');
          lineBuf = parts.pop() || '';
          for (const p of parts) processLine(p);
        }
        lineBuf += decoder.end();
        if (lineBuf) {
          for (const p of lineBuf.split('\n')) processLine(p);
        }
        processLine('');
      } else {
        const fullText = await resp.text();
        for (const p of fullText.split('\n')) processLine(p);
        processLine('');
      }

      const rebootRequired = stdoutLines.some((l) => l.includes('[cached-ram-build] STATUS=REBOOT_REQUIRED'));
      const exitCode = finalOutcome?.exitCode ?? 0;
      const outcome = finalOutcome?.outcome || (exitCode === 0 ? 'COMPLETED' : 'FAILED');
      return {
        ok: outcome === 'COMPLETED' && exitCode === 0,
        outcome,
        exitCode,
        message: finalOutcome?.message || '',
        rebootRequired,
        stdoutLines,
        stderrLines,
      };
    } finally {
      effectiveCatalog.invalidateProvisionerMetaCache();
    }
  }

  async function refreshWindowsExplorerVolumeCache(newDriveLetter, oldDriveLetter = null) {
    const newLtr =
      typeof newDriveLetter === 'string' && DRIVE_LETTER_RE.test(newDriveLetter.trim())
        ? newDriveLetter.trim().toUpperCase()
        : '';
    const oldLtr =
      typeof oldDriveLetter === 'string' && DRIVE_LETTER_RE.test(oldDriveLetter.trim())
        ? oldDriveLetter.trim().toUpperCase()
        : '';
    if (typeof refreshExplorerVolumeOpt === 'function') {
      try {
        await refreshExplorerVolumeOpt({ driveLetter: newLtr || null, oldDriveLetter: oldLtr || null });
      } catch {}
      return;
    }
    if (skipExplorerRefresh || process.platform !== 'win32' || (!newLtr && !oldLtr)) {
      return;
    }
    try {
      await runPowerShellJson(
        'refresh-explorer.ps1',
        { newDriveLetter: newLtr, oldDriveLetter: oldLtr },
        { psDir, dataDir, timeoutMs: 12000 }
      );
    } catch {}
  }

  async function resolveCurrentUserSid() {
    if (userSidOpt !== undefined && userSidOpt !== null) {
      const cand = String(userSidOpt).trim();
      return USER_SID_RE.test(cand) ? cand : '';
    }
    if (cachedUserSid) return cachedUserSid;
    if (process.platform !== 'win32') {
      cachedUserSid = 'S-1-5-21-0-0-0-1000';
      return cachedUserSid;
    }
    const sid = await queryCurrentUserSid({ timeoutMs: 2000, strict: true });
    if (sid) cachedUserSid = sid;
    return sid;
  }

  async function probeProvisionerMutexState() {
    if (typeof probeProvisionerMutexOpt === 'function') {
      try {
        const res = await probeProvisionerMutexOpt();
        return { held: Boolean(res && typeof res === 'object' ? res.held : res), error: false };
      } catch (err) {
        console.warn('[elevatedClient] provisioner mutex mock probe failed:', err?.message || err);
        return { held: false, error: true };
      }
    }
    if (process.platform !== 'win32') return { held: false, error: false };
    try {
      const res = await runPowerShellJson('probe-provisioner-mutex.ps1', {}, { psDir, dataDir, timeoutMs: 25000 });
      return { held: Boolean(res?.held), error: false };
    } catch (err) {
      console.warn('[elevatedClient] provisioner mutex probe failed:', err?.message || err);
      return { held: false, error: true };
    }
  }

  async function finalizeReconciledPendingJob() {
    const sys = await scanner.detectSystemEnvironment().catch(() => null);
    await configStore.updateConfigAtomic((fresh) => {
      if (!fresh.pendingJob) return null;
      const driveLetter =
        fresh.pendingJob.targetDriveLetter || fresh.volume.driveLetter || fresh.pendingPostRebootMount?.driveLetter;
      const matchingDisk = driveLetter
        ? (sys?.aimDisks || []).find((d) => String(d.driveLetter).toUpperCase() === driveLetter.toUpperCase())
        : null;

      let nextState;
      let nextDrive = fresh.volume.driveLetter;
      let nextPostReboot = fresh.pendingPostRebootMount;

      if (matchingDisk?.mounted) {
        nextState = 'active';
        nextDrive = driveLetter.toUpperCase();
        nextPostReboot = null;
      } else if (sys?.aimToolkit?.rebootPending || fresh.pendingPostRebootMount) {
        nextState = 'reboot_required';
      } else if (fresh.volume.driveLetter && fresh.state !== 'dormant') {
        nextState = 'unmounted';
      } else {
        nextState = 'dormant';
      }

      return {
        ...fresh,
        state: nextState,
        pendingJob: null,
        pendingPostRebootMount: nextPostReboot,
        volume: {
          ...fresh.volume,
          driveLetter: nextDrive,
        },
      };
    });

    clearActiveUiJob();
    bumpSeq();
  }

  function scheduleReconcilePoll() {
    if (isClosed() || reconcileTimer) return;
    reconcileTimer = setTimeout(async () => {
      reconcileTimer = null;
      if (isClosed()) return;
      const cfg = configStore.readConfigSync();
      if (!cfg.pendingJob) {
        clearActiveUiJob();
        bumpSeq();
        return;
      }
      const probe = await probeProvisionerMutexState();
      if (isClosed()) return;
      if (probe.held || probe.error) {
        scheduleReconcilePoll();
        return;
      }
      await finalizeReconciledPendingJob().catch(() => {});
    }, 400);
    if (typeof reconcileTimer.unref === 'function') {
      reconcileTimer.unref();
    }
  }

  async function reconcilePendingJobOnStartup() {
    const cfg = configStore.readConfigSync();
    if (!cfg.pendingJob) return;

    const probe = await probeProvisionerMutexState();
    if (probe.held || probe.error) {
      setJobProgress({
        action: cfg.pendingJob.action || 'job',
        phase: 'resuming',
        message: probe.held
          ? 'Resuming monitoring of active elevated operation…'
          : 'Waiting to confirm elevated operation state…',
      });
      scheduleReconcilePoll();
      return;
    }

    await finalizeReconciledPendingJob();
  }

  function stopReconcilePoll() {
    if (reconcileTimer) {
      clearTimeout(reconcileTimer);
      reconcileTimer = null;
    }
  }

  return {
    detectElevatedExecPrereq,
    getPublicElevatedExecPrereq,
    invokeElevatedProvisioner,
    refreshWindowsExplorerVolumeCache,
    resolveCurrentUserSid,
    reconcilePendingJobOnStartup,
    stopReconcilePoll,
  };
}
