#Requires -Version 5.1
<#
.SYNOPSIS
    Tests scripts/Build-ProvisionerRelease.ps1 deterministic artifact generation,
    exact zip inventory, encoding hygiene, SHA256SUMS.txt digests, and version parity.
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$buildScript = Join-Path $repoRoot "scripts\Build-ProvisionerRelease.ps1"

. (Join-Path $repoRoot "shared\ps\PsPrimitives.ps1")
. (Join-Path $repoRoot "shared\test\TestAssertions.ps1")
Initialize-TestSuiteState

Add-Type -AssemblyName System.IO.Compression.FileSystem

$utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_rel_" + [Guid]::NewGuid().ToString("N"))
[System.IO.Directory]::CreateDirectory($testRoot) | Out-Null

function Assert-HasUtf8Bom {
    param([byte[]]$Bytes, [string]$Label)
    Assert-True ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF) "Missing UTF-8 BOM in $Label"
    $payload = New-Object byte[] ($Bytes.Length - 3)
    [Array]::Copy($Bytes, 3, $payload, 0, $payload.Length)
    [void]$utf8Strict.GetString($payload)
}

function Assert-NoUtf8Bom {
    param([byte[]]$Bytes, [string]$Label)
    $hasBom = ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF)
    Assert-True (-not $hasBom) "Unexpected UTF-8 BOM in $Label"
    [void]$utf8Strict.GetString($Bytes)
}

try {
    $outDir1 = Join-Path $testRoot "out1"
    $outDir2 = Join-Path $testRoot "out2"
    Assert-True ([System.IO.File]::Exists($buildScript)) "Missing scripts/Build-ProvisionerRelease.ps1"
    $global:LASTEXITCODE = 0
    & $buildScript -OutputDir $outDir1 | Out-Null
    if ($null -ne $LASTEXITCODE -and $LASTEXITCODE -ne 0) {
        throw "Build-ProvisionerRelease.ps1 preamble run exited with $LASTEXITCODE"
    }

    Register-TestCase "1. CRB manifest contracts and version parity across plugin.json, sidecar.json, package.json, and manifest-meta.json" {
        $pluginJson = ([System.IO.File]::ReadAllText((Join-Path $repoRoot "plugin.json"), $utf8Strict)) | ConvertFrom-Json
        Assert-Equal ([string]$pluginJson.name) "cached-ram-build" "plugin.json.name must be cached-ram-build"

        $sidecarJson = ([System.IO.File]::ReadAllText((Join-Path $repoRoot "sidecars\manager\sidecar.json"), $utf8Strict)) | ConvertFrom-Json
        Assert-Equal ([string]$sidecarJson.ui_config.views[0].entrypoint) "SIDECAR_UI_ENTRYPOINT_AUX_PANE" "sidecar.json entrypoint must be SIDECAR_UI_ENTRYPOINT_AUX_PANE"

        $pkgJson = ([System.IO.File]::ReadAllText((Join-Path $repoRoot "sidecars\manager\package.json"), $utf8Strict)) | ConvertFrom-Json
        Assert-True ($null -ne $pkgJson.PSObject.Properties['private'] -and $pkgJson.private -eq $true) "sidecars/manager/package.json.private must be true"

        $metaPath = Join-Path $repoRoot "provisioner\manifest-meta.json"
        Assert-True ([System.IO.File]::Exists($metaPath)) "Missing provisioner/manifest-meta.json"
        $metaJson = ([System.IO.File]::ReadAllText($metaPath, $utf8Strict)) | ConvertFrom-Json

        Assert-True (-not [string]::IsNullOrWhiteSpace([string]$pluginJson.version)) "plugin.json.version must be non-empty"
        Assert-True ([string]$pluginJson.version -match '^\d+\.\d+\.\d+') "plugin.json.version must match SemVer (got '$([string]$pluginJson.version)')"
        Assert-Equal ([string]$pkgJson.version) ([string]$pluginJson.version) "package.json.version must match plugin.json.version"
        Assert-Equal ([string]$metaJson.version) ([string]$pluginJson.version) "manifest-meta.json.version must match plugin.json.version"
        Assert-Equal ([string]$metaJson.releaseTag) ("v" + [string]$metaJson.version) "manifest-meta.json.releaseTag must match v<version>"
        Assert-True ($null -ne $metaJson.protocol -and [int]$metaJson.protocol -ge 1) "manifest-meta.json.protocol must be >= 1"
    }

    Register-TestCase "2. Build-ProvisionerRelease.ps1 produces exact artifacts and deterministic output" {
        if (Test-Path -LiteralPath $outDir2) {
            Remove-Item -LiteralPath $outDir2 -Recurse -Force -ErrorAction SilentlyContinue
        }

        Start-Sleep -Milliseconds 1100
        $global:LASTEXITCODE = 0
        & $buildScript -OutputDir $outDir2 | Out-Null
        if ($null -ne $LASTEXITCODE -and $LASTEXITCODE -ne 0) {
            throw "Build-ProvisionerRelease.ps1 second run exited with $LASTEXITCODE"
        }

        $actualNames = @(Get-ChildItem -LiteralPath $outDir1 -Force | Sort-Object Name | ForEach-Object { $_.Name })
        $expectedArtifacts = @("CRB-Provisioner.zip", "SHA256SUMS.txt", "trusted-aim-releases.json")
        Assert-Equal ($actualNames -join ",") ($expectedArtifacts -join ",") "OutputDir must contain exact 3 artifacts"

        foreach ($name in $expectedArtifacts) {
            $b1 = [System.IO.File]::ReadAllBytes((Join-Path $outDir1 $name))
            $b2 = [System.IO.File]::ReadAllBytes((Join-Path $outDir2 $name))
            Assert-Equal (Get-AgySha256Hex -Bytes $b1) (Get-AgySha256Hex -Bytes $b2) "Artifact '$name' must be byte-for-byte deterministic across runs"
        }
    }

    Register-TestCase "3. CRB-Provisioner.zip exact sorted 12-entry inventory, normalized timestamps & encodings" {
        $zipPath = Join-Path $outDir1 "CRB-Provisioner.zip"
        $expectedEntries = @(
            "Elevated-AimProvisioner.ps1",
            "lib/AimCommon.ps1",
            "lib/AimDiscovery.ps1",
            "lib/AimInstaller.ps1",
            "lib/AimReadOnlyCommon.ps1",
            "lib/AimSelfUpdate.ps1",
            "lib/AimTrust.ps1",
            "lib/AimVolume.ps1",
            "lib/PsPrimitives.ps1",
            "lib/SafeDelete.ps1",
            "manifest-meta.json",
            "trusted-aim-releases.json"
        ) | Sort-Object

        $zip = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
        try {
            $actualEntries = @($zip.Entries | ForEach-Object { $_.FullName -replace '\\', '/' })
            Assert-Equal $actualEntries.Count 12 "CRB-Provisioner.zip must contain exactly 12 entries"
            Assert-Equal ($actualEntries -join "|") ($expectedEntries -join "|") "CRB-Provisioner.zip entries must be exact and sorted"

            $firstTs = $zip.Entries[0].LastWriteTime.UtcDateTime
            foreach ($entry in $zip.Entries) {
                $normName = $entry.FullName -replace '\\', '/'
                Assert-Equal $entry.LastWriteTime.UtcDateTime $firstTs "Entry '$normName' timestamp must be normalized identically"

                $ms = New-Object System.IO.MemoryStream
                $stream = $entry.Open()
                try {
                    $stream.CopyTo($ms)
                }
                finally {
                    $stream.Dispose()
                }
                $entryBytes = $ms.ToArray()
                $ms.Dispose()

                if ($normName.EndsWith(".ps1", [System.StringComparison]::OrdinalIgnoreCase)) {
                    Assert-HasUtf8Bom -Bytes $entryBytes -Label "zip:$normName"
                    $srcFilePath = if ($normName -eq "lib/SafeDelete.ps1") {
                        Join-Path $repoRoot "shared\ps\SafeDelete.ps1"
                    }
                    elseif ($normName -eq "lib/PsPrimitives.ps1") {
                        Join-Path $repoRoot "shared\ps\PsPrimitives.ps1"
                    }
                    else {
                        Join-Path $repoRoot ("provisioner\" + ($normName -replace '/', '\'))
                    }
                    $srcBytes = [System.IO.File]::ReadAllBytes($srcFilePath)
                    Assert-Equal (Get-AgySha256Hex -Bytes $entryBytes) (Get-AgySha256Hex -Bytes $srcBytes) "zip:$normName must match $srcFilePath"
                }
                else {
                    Assert-NoUtf8Bom -Bytes $entryBytes -Label "zip:$normName"
                    $parsed = ($utf8Strict.GetString($entryBytes)) | ConvertFrom-Json
                    Assert-True ($null -ne $parsed) "zip:$normName must parse as JSON"
                }
            }
        }
        finally {
            $zip.Dispose()
        }
    }

    Register-TestCase "4. Standalone trusted-aim-releases.json & SHA256SUMS.txt formatting and digest verification" {
        $catPath = Join-Path $outDir1 "trusted-aim-releases.json"
        $catBytes = [System.IO.File]::ReadAllBytes($catPath)
        Assert-NoUtf8Bom -Bytes $catBytes -Label "output trusted-aim-releases.json"

        $srcCatBytes = [System.IO.File]::ReadAllBytes((Join-Path $repoRoot "provisioner\trusted-aim-releases.json"))
        Assert-Equal (Get-AgySha256Hex -Bytes $catBytes) (Get-AgySha256Hex -Bytes $srcCatBytes) "Standalone trusted-aim-releases.json must match provisioner/trusted-aim-releases.json"

        $catJson = ($utf8Strict.GetString($catBytes)) | ConvertFrom-Json
        Assert-Equal ([int]$catJson.schemaVersion) 1 "trusted-aim-releases.json schemaVersion must be 1"
        Assert-True ([int]$catJson.catalogVersion -ge 1) "trusted-aim-releases.json catalogVersion must be >= 1"
        Assert-True ([string]$catJson.defaultVersion -match '^\d{8}$') "defaultVersion must match ^\d{8}$"
        Assert-True ($null -ne $catJson.releases.PSObject.Properties[[string]$catJson.defaultVersion]) "defaultVersion must exist in releases"

        $sumsPath = Join-Path $outDir1 "SHA256SUMS.txt"
        $sumsBytes = [System.IO.File]::ReadAllBytes($sumsPath)
        Assert-NoUtf8Bom -Bytes $sumsBytes -Label "SHA256SUMS.txt"
        $sumsText = $utf8Strict.GetString($sumsBytes)
        Assert-True (-not $sumsText.Contains("`r")) "SHA256SUMS.txt must use LF line endings only"

        $lines = @($sumsText.TrimEnd("`n") -split "`n")
        Assert-Equal $lines.Count 2 "SHA256SUMS.txt must contain exactly 2 digest lines"

        $seenFiles = @{}
        foreach ($line in $lines) {
            Assert-True ($line -cmatch '^([0-9a-f]{64})  (CRB-Provisioner\.zip|trusted-aim-releases\.json)$') "Malformed SHA256SUMS.txt line: '$line'"
            $expectedHash = $Matches[1]
            $fileName = $Matches[2]
            $actualHash = Get-AgySha256Hex -Bytes ([System.IO.File]::ReadAllBytes((Join-Path $outDir1 $fileName)))
            Assert-Equal $actualHash $expectedHash "SHA256SUMS.txt digest mismatch for '$fileName'"
            $seenFiles[$fileName] = $true
        }
        Assert-True ($seenFiles.ContainsKey("CRB-Provisioner.zip") -and $seenFiles.ContainsKey("trusted-aim-releases.json")) "SHA256SUMS.txt must list both CRB-Provisioner.zip and trusted-aim-releases.json"
    }

    Invoke-RegisteredTestCases -Salt 'BuildProvisionerRelease'
}
finally {
    if (Test-Path -LiteralPath $testRoot) {
        Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Complete-TestSuite -SuiteName "BuildProvisionerRelease"
