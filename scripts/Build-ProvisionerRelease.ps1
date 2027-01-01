#Requires -Version 5.1
<#
.SYNOPSIS
    Deterministically builds CRB-Provisioner.zip, trusted-aim-releases.json, and
    SHA256SUMS.txt release assets from provisioner/.
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory = $false)]
    [string]$OutputDir = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$provDir = Join-Path $repoRoot 'provisioner'

if ([string]::IsNullOrWhiteSpace($OutputDir)) {
    $OutputDir = Join-Path $repoRoot 'dist'
}
$outFull = [System.IO.Path]::GetFullPath($OutputDir)

$utf8NoBomStrict = New-Object System.Text.UTF8Encoding($false, $true)

# 1. Validate version parity across plugin.json, package.json, and manifest-meta.json
$pluginJson = ([System.IO.File]::ReadAllText((Join-Path $repoRoot 'plugin.json'), $utf8NoBomStrict)) | ConvertFrom-Json
$pkgJson = ([System.IO.File]::ReadAllText((Join-Path $repoRoot 'sidecars\manager\package.json'), $utf8NoBomStrict)) | ConvertFrom-Json
$metaJson = ([System.IO.File]::ReadAllText((Join-Path $provDir 'manifest-meta.json'), $utf8NoBomStrict)) | ConvertFrom-Json

$pluginVer = [string]$pluginJson.version
$pkgVer = [string]$pkgJson.version
$metaVer = [string]$metaJson.version
if ([string]::IsNullOrWhiteSpace($pluginVer) -or $pluginVer -ne $pkgVer -or $pluginVer -ne $metaVer) {
    throw "Version mismatch: plugin.json='${pluginVer}', package.json='${pkgVer}', manifest-meta.json='${metaVer}'."
}
if ([int]$metaJson.protocol -lt 1) {
    throw "manifest-meta.json protocol must be >= 1 (got '$($metaJson.protocol)')."
}
if ([string]$metaJson.releaseTag -notmatch '\Av\d+\.\d+\.\d+(?:-rc\.\d+)?\z') {
    throw "manifest-meta.json releaseTag '$($metaJson.releaseTag)' is invalid."
}

# 2. Validate trusted-aim-releases.json schema via PsPrimitives + AimReadOnlyCommon + AimTrust
. (Join-Path $repoRoot 'shared\ps\PsPrimitives.ps1')
. (Join-Path $provDir 'lib\AimReadOnlyCommon.ps1')
. (Join-Path $provDir 'lib\AimTrust.ps1')

$srcCatalogPath = Join-Path $provDir 'trusted-aim-releases.json'
$srcCatalogBytes = [System.IO.File]::ReadAllBytes($srcCatalogPath)
if ($srcCatalogBytes.Length -ge 3 -and $srcCatalogBytes[0] -eq 0xEF -and $srcCatalogBytes[1] -eq 0xBB -and $srcCatalogBytes[2] -eq 0xBF) {
    throw "Unexpected UTF-8 BOM in '${srcCatalogPath}'."
}
$null = Read-TrustedAimCatalog -CatalogPath $srcCatalogPath

# 3. Verify all 12 expected files (10 under provisioner/ + shared/ps/{PsPrimitives,SafeDelete}.ps1 -> lib/{PsPrimitives,SafeDelete}.ps1) and encodings
# SYNC-INVARIANT [SYNC-CRB-PROVISIONER-FILES]: Mirror of CRB/provisioner/Elevated-AimProvisioner.ps1:$expectedCoreFiles, CRB/provisioner/lib/AimReadOnlyCommon.ps1:$ProvisionerExpectedFiles, CRB/sidecars/manager/provisionerCatalog.mjs:EXPECTED_PROVISIONER_FILES, and CRB/sidecars/manager/elevatedClient.mjs:$expectedFiles. Keep both implementations in sync.
$sourceFileMap = [ordered]@{
    'Elevated-AimProvisioner.ps1' = (Join-Path $provDir 'Elevated-AimProvisioner.ps1')
    'lib/AimReadOnlyCommon.ps1'   = (Join-Path $provDir 'lib\AimReadOnlyCommon.ps1')
    'lib/AimDiscovery.ps1'        = (Join-Path $provDir 'lib\AimDiscovery.ps1')
    'lib/AimTrust.ps1'            = (Join-Path $provDir 'lib\AimTrust.ps1')
    'lib/AimCommon.ps1'           = (Join-Path $provDir 'lib\AimCommon.ps1')
    'lib/AimInstaller.ps1'        = (Join-Path $provDir 'lib\AimInstaller.ps1')
    'lib/AimVolume.ps1'           = (Join-Path $provDir 'lib\AimVolume.ps1')
    'lib/AimSelfUpdate.ps1'       = (Join-Path $provDir 'lib\AimSelfUpdate.ps1')
    'lib/PsPrimitives.ps1'        = (Join-Path $repoRoot 'shared\ps\PsPrimitives.ps1')
    'lib/SafeDelete.ps1'          = (Join-Path $repoRoot 'shared\ps\SafeDelete.ps1')
    'manifest-meta.json'          = (Join-Path $provDir 'manifest-meta.json')
    'trusted-aim-releases.json'   = (Join-Path $provDir 'trusted-aim-releases.json')
}
# END SYNC-INVARIANT [SYNC-CRB-PROVISIONER-FILES]
$ps1RelFiles = @($sourceFileMap.Keys | Where-Object { $_.EndsWith('.ps1', [System.StringComparison]::OrdinalIgnoreCase) })
$jsonRelFiles = @($sourceFileMap.Keys | Where-Object { $_.EndsWith('.json', [System.StringComparison]::OrdinalIgnoreCase) })
$allRelFiles = @($sourceFileMap.Keys | Sort-Object)

foreach ($rel in $ps1RelFiles) {
    $fp = $sourceFileMap[$rel]
    if (-not [System.IO.File]::Exists($fp)) {
        throw "Required provisioner PS1 source missing: '${fp}' (for '${rel}')."
    }
    $bytes = [System.IO.File]::ReadAllBytes($fp)
    if ($bytes.Length -lt 3 -or $bytes[0] -ne 0xEF -or $bytes[1] -ne 0xBB -or $bytes[2] -ne 0xBF) {
        throw "Expected UTF-8 BOM in '${fp}'."
    }
    $payload = New-Object byte[] ($bytes.Length - 3)
    [Array]::Copy($bytes, 3, $payload, 0, $payload.Length)
    [void]$utf8NoBomStrict.GetString($payload)
}
foreach ($rel in $jsonRelFiles) {
    $fp = $sourceFileMap[$rel]
    $bytes = [System.IO.File]::ReadAllBytes($fp)
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        throw "Unexpected UTF-8 BOM in '${fp}'."
    }
    [void]$utf8NoBomStrict.GetString($bytes)
}

# 4. Build deterministic CRB-Provisioner.zip, trusted-aim-releases.json, and SHA256SUMS.txt
if (-not [System.IO.Directory]::Exists($outFull)) {
    [void][System.IO.Directory]::CreateDirectory($outFull)
}

$zipOutPath = Join-Path $outFull 'CRB-Provisioner.zip'
$catOutPath = Join-Path $outFull 'trusted-aim-releases.json'
$sumsOutPath = Join-Path $outFull 'SHA256SUMS.txt'

Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$fixedTimestamp = [DateTimeOffset]::new(2026, 1, 1, 0, 0, 0, [TimeSpan]::Zero)
$zipTmpPath = "${zipOutPath}.tmp.$([guid]::NewGuid().ToString('N'))"
try {
    $fsOut = [System.IO.File]::Open($zipTmpPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try {
        $archive = New-Object System.IO.Compression.ZipArchive($fsOut, [System.IO.Compression.ZipArchiveMode]::Create, $false)
        try {
            foreach ($rel in $allRelFiles) {
                $srcFile = $sourceFileMap[$rel]
                $rawBytes = [System.IO.File]::ReadAllBytes($srcFile)
                $entry = $archive.CreateEntry($rel, [System.IO.Compression.CompressionLevel]::Optimal)
                $entry.LastWriteTime = $fixedTimestamp
                $entryStream = $entry.Open()
                try {
                    $entryStream.Write($rawBytes, 0, $rawBytes.Length)
                }
                finally {
                    $entryStream.Dispose()
                }
            }
        }
        finally {
            $archive.Dispose()
        }
    }
    finally {
        $fsOut.Dispose()
    }

    if ([System.IO.File]::Exists($zipOutPath)) {
        [System.IO.File]::Delete($zipOutPath)
    }
    [System.IO.File]::Move($zipTmpPath, $zipOutPath)
}
finally {
    if ([System.IO.File]::Exists($zipTmpPath)) {
        try { [System.IO.File]::Delete($zipTmpPath) } catch {}
    }
}

[System.IO.File]::WriteAllBytes($catOutPath, $srcCatalogBytes)

$zipShaLower = Get-AgySha256Hex -FilePath $zipOutPath
$catShaLower = Get-AgySha256Hex -FilePath $catOutPath

$sumsContent = "${zipShaLower}  CRB-Provisioner.zip`n${catShaLower}  trusted-aim-releases.json`n"
[System.IO.File]::WriteAllText($sumsOutPath, $sumsContent, $utf8NoBomStrict)

Write-Output "Built CRB provisioner release assets in '${outFull}':"
Write-Output "  CRB-Provisioner.zip         $zipShaLower"
Write-Output "  trusted-aim-releases.json   $catShaLower"
Write-Output "  SHA256SUMS.txt"
