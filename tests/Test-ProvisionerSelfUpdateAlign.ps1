#Requires -Version 5.1
<#
.SYNOPSIS
    AimSelfUpdate.ps1 autonomous protocol alignment, same-protocol downgrade refusal,
    protocol floor ceiling & smart catalog-only adoption tests.
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$provDir = Join-Path $repoRoot "provisioner"
$provPath = Join-Path $provDir "Elevated-AimProvisioner.ps1"

. (Join-Path $PSScriptRoot "lib\TestConcurrency.ps1")
. (Join-Path $repoRoot "shared\test\TestAssertions.ps1")
. (Join-Path $PSScriptRoot "lib\TestProvisionerFixtures.ps1")
Initialize-TestSuiteState

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_prov_sua_" + [Guid]::NewGuid().ToString("N"))
[System.IO.Directory]::CreateDirectory($testRoot) | Out-Null
$origPsLoc = (Get-Location).ProviderPath
$origEnvCwd = [System.Environment]::CurrentDirectory

. $provPath -TestOnlyTrustSource

$srv = $null
try {
    $srv = Start-LoopbackMockGitHubServer
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $baseCatObj = ([System.IO.File]::ReadAllText((Join-Path $provDir "trusted-aim-releases.json"), $utf8NoBom)) | ConvertFrom-Json
    $makeCatBytes = {
        param([int]$SchemaVer, [int]$CatVer)
        $def = $baseCatObj.releases.($baseCatObj.defaultVersion)
        $obj = [ordered]@{ schemaVersion = $SchemaVer; catalogVersion = $CatVer; defaultVersion = $baseCatObj.defaultVersion; releases = [ordered]@{ $baseCatObj.defaultVersion = $def } }
        return $utf8NoBom.GetBytes((($obj | ConvertTo-Json -Depth 8) + "`n"))
    }
    $catV1Bytes = & $makeCatBytes 1 1
    $catV2Bytes = & $makeCatBytes 1 2
    $catV3Bytes = & $makeCatBytes 1 3
    $zipV301 = New-SyntheticProvisionerZipBytes -Meta @{ protocol = 1; version = '3.0.1'; releaseTag = 'v3.0.1' } -CatalogOverride ($utf8NoBom.GetString($catV2Bytes))
    $zipV400 = New-SyntheticProvisionerZipBytes -Meta @{ protocol = 2; version = '4.0.0'; releaseTag = 'v4.0.0' } -CatalogOverride ($utf8NoBom.GetString($catV3Bytes))
    Set-MockReleaseRoutes -Server $srv -Tag 'v3.0.1' -ZipBytes $zipV301 -CatalogBytes $catV2Bytes
    Set-MockReleaseRoutes -Server $srv -Tag 'v4.0.0' -ZipBytes $zipV400 -CatalogBytes $catV3Bytes

    Register-TestCase "1. SelfUpdate protocol alignment & same-protocol downgrade refusal" {
        $invokeSelfUpCaptured = {
            param([string]$ScriptBlockArgs)
            $origOut = [Console]::Out
            $swCap = New-Object System.IO.StringWriter
            [Console]::SetOut($swCap)
            $capEc = 0
            $errMsgs = New-Object System.Collections.Generic.List[string]
            try { $capEc = & ([scriptblock]::Create($ScriptBlockArgs)) }
            catch { $errMsgs.Add($_.Exception.Message); $capEc = 1 }
            finally { [Console]::SetOut($origOut) }
            $outTxt = ($swCap.ToString() + "`n" + ($errMsgs -join "`n")).Trim()
            $swCap.Dispose()
            return [pscustomobject]@{ ExitCode = [int]$capEc; Output = $outTxt }
        }

        $instDir = Join-Path $testRoot "selfupdate_align_inst"
        $src400Dir = Join-Path $testRoot "src_v400"
        New-SyntheticProvisionerDir -DestinationDir $src400Dir -MetaOverride @{ protocol = 2; version = '4.0.0'; releaseTag = 'v4.0.0' } -CatalogOverride ($utf8NoBom.GetString($catV3Bytes))
        $null = Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $src400Dir -ReleaseTag 'v4.0.0' -TestOnlyTrustSource
        $pj400 = Read-ProvisionerJson -ProvisionerJsonPath (Join-Path $instDir "provisioner.json") -TestOnlyTrustSource
        Assert-Equal $pj400.protocol 2 "Expected protocol=2 installed before alignment"

        $srv.Routes["HEAD /Adam5Wu/Antigravity-CachedRAMBuild/releases/latest"] = [pscustomobject]@{
            StatusCode = 302; Headers = @{ Location = "$($srv.BaseUrl)/releases/tag/v4.0.0" }; Body = [byte[]]@()
        }
        $resAlign = & $invokeSelfUpCaptured "Invoke-AimActionSelfUpdate -MaxProtocol 1 -TargetTag 'v3.0.1' -InstallDir '$($instDir.Replace("'", "''"))' -TestOnlyTrustSource -MockGitHubBaseUrl '$($srv.BaseUrl)'"
        Assert-Equal $resAlign.ExitCode 0 "Autonomous protocol alignment SelfUpdate failed: $($resAlign.Output)"
        Assert-True ($resAlign.Output -match 'STATUS=SYNC_CATALOG_ONLY_OK|STATUS=SYNC_OK') "Expected alignment status: $($resAlign.Output)"
        $pjAligned = Read-ProvisionerJson -ProvisionerJsonPath (Join-Path $instDir "provisioner.json") -TestOnlyTrustSource
        Assert-Equal $pjAligned.protocol 1 "Aligned install must have protocol=1"
        Assert-Equal $pjAligned.version '3.0.1' "Aligned install must be v3.0.1"
        Assert-Equal $pjAligned.catalogVersion 3 "Aligned install must preserve catalogVersion=3"

        $src302Dir = Join-Path $testRoot "src_v302"
        New-SyntheticProvisionerDir -DestinationDir $src302Dir -MetaOverride @{ protocol = 1; version = '3.0.2'; releaseTag = 'v3.0.2' } -CatalogOverride ($utf8NoBom.GetString($catV2Bytes))
        $null = Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $src302Dir -ReleaseTag 'v3.0.2' -TestOnlyTrustSource
        $srv.Routes["HEAD /Adam5Wu/Antigravity-CachedRAMBuild/releases/latest"] = [pscustomobject]@{
            StatusCode = 302; Headers = @{ Location = "$($srv.BaseUrl)/releases/tag/v3.0.1" }; Body = [byte[]]@()
        }
        $resDown = & $invokeSelfUpCaptured "Invoke-AimActionSelfUpdate -MaxProtocol 1 -BestEffort -InstallDir '$($instDir.Replace("'", "''"))' -TestOnlyTrustSource -MockGitHubBaseUrl '$($srv.BaseUrl)'"
        Assert-Equal $resDown.ExitCode 1 "Same-protocol downgrade must fail closed even with -BestEffort"
        Assert-True ($resDown.Output -match 'Refusing same-protocol version downgrade') "Expected downgrade refusal: $($resDown.Output)"
    }

    Register-TestCase "2. SelfUpdate protocol floor + smart catalog-only adoption from higher release" {
        $instDir = Join-Path $testRoot "selfupdate_floor_inst"
        $src300Dir = Join-Path $testRoot "src_v300"
        New-SyntheticProvisionerDir -DestinationDir $src300Dir -MetaOverride @{ protocol = 1; version = '3.0.0'; releaseTag = 'v3.0.0' } -CatalogOverride ($utf8NoBom.GetString($catV1Bytes))
        $rcSeed = Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $src300Dir -ReleaseTag 'v3.0.0' -TestOnlyTrustSource
        Assert-Equal $rcSeed 0 "Initial v3.0.0 InstallSelf failed"

        $srv.Routes["HEAD /Adam5Wu/Antigravity-CachedRAMBuild/releases/latest"] = [pscustomobject]@{
            StatusCode = 302; Headers = @{ Location = "$($srv.BaseUrl)/releases/tag/v4.0.0" }; Body = [byte[]]@()
        }
        $origOut = [Console]::Out
        $swFlr = New-Object System.IO.StringWriter
        [Console]::SetOut($swFlr)
        try {
            $flrEc = Invoke-AimActionSelfUpdate -MaxProtocol 1 -TargetTag 'v3.0.1' -BestEffort -InstallDir $instDir -TestOnlyTrustSource -MockGitHubBaseUrl $srv.BaseUrl
        }
        finally {
            [Console]::SetOut($origOut)
        }
        $flrOut = $swFlr.ToString()
        $swFlr.Dispose()
        Assert-Equal $flrEc 0 "Floor+catalog-only SelfUpdate failed: $flrOut"
        Assert-True ($flrOut -match 'STATUS=SYNC_CATALOG_ONLY_OK') "Expected STATUS=SYNC_CATALOG_ONLY_OK: $flrOut"
        $pjFloor = Read-ProvisionerJson -ProvisionerJsonPath (Join-Path $instDir "provisioner.json") -TestOnlyTrustSource
        Assert-Equal $pjFloor.protocol 1 "Floor path must keep protocol=1"
        Assert-Equal $pjFloor.version '3.0.1' "Floor path must install TargetTag v3.0.1"
        Assert-Equal $pjFloor.catalogVersion 3 "Smart catalog-only must adopt catalogVersion=3"
        $catFloorSha = Get-AgySha256Hex -FilePath (Join-Path $instDir "trusted-aim-releases.json") -UpperCase
        Assert-Equal $pjFloor.files['trusted-aim-releases.json'] $catFloorSha "provisioner.json must update trusted-aim-releases.json hash"
        $instEntryPath = Join-Path $instDir 'Elevated-AimProvisioner.ps1'
        $rPostOut = (& $instEntryPath -Action InspectAimCab -CabPath 'C:\missing.cab' -AsJson -TestOnlyTrustSource 2>&1 | Out-String)
        Assert-Equal $LASTEXITCODE 0 "Self-check after smart catalog-only failed: $rPostOut"
    }

    Invoke-RegisteredTestCases -Salt 'ProvisionerSelfUpdateAlign'
}
finally {
    if ($null -ne $srv) { Stop-LoopbackMockGitHubServer -Server $srv }
    try { Set-Location -LiteralPath $origPsLoc } catch {}
    try { [System.Environment]::CurrentDirectory = $origEnvCwd } catch {}
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-TestSuite -SuiteName "Provisioner SelfUpdate Align"
