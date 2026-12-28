#Requires -Version 5.1
<#
.SYNOPSIS
    AimSelfUpdate.ps1 fallthrough, rollback & offline edge tests:
    Step (1)->(2) fallthrough, Step (2) alignment with schemaVersion 2 warning,
    smart catalog-only rollback + temp cleanup, corrupt SHA-256 fail-closed & offline skip.
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$provDir = Join-Path $repoRoot "provisioner"
$provPath = Join-Path $provDir "Elevated-AimProvisioner.ps1"

. (Join-Path $PSScriptRoot "lib\TestConcurrency.ps1")
. (Join-Path $PSScriptRoot "lib\TestRunspace.ps1")
. (Join-Path $PSScriptRoot "lib\TestAssertions.ps1")
. (Join-Path $PSScriptRoot "lib\TestProvisionerFixtures.ps1")
Initialize-CrbTestCounters

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_prov_sue_" + [Guid]::NewGuid().ToString("N"))
[System.IO.Directory]::CreateDirectory($testRoot) | Out-Null
$origPsLoc = (Get-Location).ProviderPath
$origEnvCwd = [System.Environment]::CurrentDirectory

. $provPath -TestOnlyTrustSource

try {
    Assert-Test "1. Unified SelfUpdate edge paths (fallthrough, alignment+schema2 warning, rollback, corrupt SHA-256, offline)" {
        $srv = Start-LoopbackMockGitHubServer
        $selfUpSess = New-TestRunspaceSession
        try {
            $null = Invoke-InRunspaceSession -Session $selfUpSess -CaptureConsoleStreams -ScriptText ". '$($provPath.Replace("'", "''"))' -TestOnlyTrustSource"
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            $baseCatObj = ([System.IO.File]::ReadAllText((Join-Path $provDir "trusted-aim-releases.json"), $utf8NoBom)) | ConvertFrom-Json

            $makeCatBytes = {
                param([int]$SchemaVer, [int]$CatVer)
                $def = $baseCatObj.releases.($baseCatObj.defaultVersion)
                $obj = [ordered]@{
                    schemaVersion  = $SchemaVer
                    catalogVersion = $CatVer
                    defaultVersion = $baseCatObj.defaultVersion
                    releases       = [ordered]@{ $baseCatObj.defaultVersion = $def }
                }
                return $utf8NoBom.GetBytes((($obj | ConvertTo-Json -Depth 8) + "`n"))
            }

            $catV1Bytes = & $makeCatBytes 1 1
            $catV2Bytes = & $makeCatBytes 1 2
            $catV3Bytes = & $makeCatBytes 1 3
            $catSchema2Bytes = & $makeCatBytes 2 4

            $zipV300 = New-SyntheticProvisionerZipBytes -Meta @{ protocol = 1; version = '3.0.0'; releaseTag = 'v3.0.0' } -CatalogOverride ($utf8NoBom.GetString($catV1Bytes))
            $zipV301 = New-SyntheticProvisionerZipBytes -Meta @{ protocol = 1; version = '3.0.1'; releaseTag = 'v3.0.1' } -CatalogOverride ($utf8NoBom.GetString($catV2Bytes))
            $zipV302 = New-SyntheticProvisionerZipBytes -Meta @{ protocol = 1; version = '3.0.2'; releaseTag = 'v3.0.2' } -CatalogOverride ($utf8NoBom.GetString($catV2Bytes))
            $zipV400BadSchema = New-SyntheticProvisionerZipBytes -Meta @{ protocol = 2; version = '4.0.0'; releaseTag = 'v4.0.0' } -CatalogOverride ($utf8NoBom.GetString($catSchema2Bytes))

            Set-MockReleaseRoutes -Server $srv -Tag 'v3.0.0' -ZipBytes $zipV300 -CatalogBytes $catV1Bytes
            Set-MockReleaseRoutes -Server $srv -Tag 'v3.0.1' -ZipBytes $zipV301 -CatalogBytes $catV2Bytes
            Set-MockReleaseRoutes -Server $srv -Tag 'v3.0.2' -ZipBytes $zipV302 -CatalogBytes $catV2Bytes
            Set-MockReleaseRoutes -Server $srv -Tag 'v4.0.0' -ZipBytes $zipV400BadSchema -CatalogBytes $catSchema2Bytes

            $null = Invoke-InRunspaceSession -Session $selfUpSess -CaptureConsoleStreams -ScriptText @'
function Invoke-StageAndSpawnInstallSelf {
    param([string]$Tag, [string]$InstallDir, [byte[]]$ZipBytes, [switch]$AllowProtocolAlignment, [switch]$TestOnlyTrustSource)
    $stageDir = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), 'crb_selfup_' + [guid]::NewGuid().ToString('N'))
    try {
        $null = Expand-ProvisionerZipBytesToTemp -ZipBytes $ZipBytes -DestinationRoot $stageDir -TestOnlyTrustSource:$TestOnlyTrustSource
        $rc = Invoke-AimActionInstallSelf -InstallDir $InstallDir -LocalSourcePath $stageDir -ReleaseTag $Tag -AllowProtocolAlignment:$AllowProtocolAlignment -TestOnlyTrustSource:$TestOnlyTrustSource
        if ($rc -ne 0) { throw "In-runspace InstallSelf for '${Tag}' failed (exit $rc)." }
    }
    finally {
        if ([System.IO.Directory]::Exists($stageDir)) {
            try { Remove-DirectoryReparseSafe -Path $stageDir }
            catch { Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }
}
'@

            $instDir = Join-Path $testRoot "selfupdate_edge_inst"
            $src300Dir = Join-Path $testRoot "src_v300"
            $src400Dir = Join-Path $testRoot "src_v400"
            New-SyntheticProvisionerDir -DestinationDir $src300Dir -MetaOverride @{ protocol = 1; version = '3.0.0'; releaseTag = 'v3.0.0' } -CatalogOverride ($utf8NoBom.GetString($catV1Bytes))
            New-SyntheticProvisionerDir -DestinationDir $src400Dir -MetaOverride @{ protocol = 2; version = '4.0.0'; releaseTag = 'v4.0.0' } -CatalogOverride ($utf8NoBom.GetString($catV3Bytes))

            # 19i. Step (1)->(2) fallthrough
            $null = Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $src300Dir -ReleaseTag 'v3.0.0' -TestOnlyTrustSource
            $srv.Routes["HEAD /Adam5Wu/Antigravity-CachedRAMBuild/releases/latest"] = [pscustomobject]@{
                StatusCode = 302; Headers = @{ Location = "$($srv.BaseUrl)/releases/tag/v3.0.0" }; Body = [byte[]]@()
            }
            $resFallthrough = Invoke-InRunspaceSession -Session $selfUpSess -CaptureConsoleStreams -ScriptText "Invoke-AimActionSelfUpdate -MaxProtocol 1 -TargetTag 'v3.0.1' -InstallDir '$($instDir.Replace("'", "''"))' -TestOnlyTrustSource -MockGitHubBaseUrl '$($srv.BaseUrl)'"
            Assert-Equal $resFallthrough.ExitCode 0 "Step (1)->(2) fallthrough failed: $($resFallthrough.Output)"
            Assert-True ($resFallthrough.Output -match 'STATUS=SYNC_OK') "Expected STATUS=SYNC_OK on Step (1)->(2) fallthrough: $($resFallthrough.Output)"
            Assert-True ($resFallthrough.Output -notmatch 'STATUS=SYNC_UP_TO_DATE') "Must not emit STATUS=SYNC_UP_TO_DATE when installed < TargetTag"
            $pjFall = Read-ProvisionerJson -ProvisionerJsonPath (Join-Path $instDir "provisioner.json") -TestOnlyTrustSource
            Assert-Equal $pjFall.version '3.0.1' "Step (2) fallthrough must install TargetTag v3.0.1"

            # 19j. Step (2) alignment + Step (3) schemaVersion 2 warning -> repeat fails closed
            $null = Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $src400Dir -ReleaseTag 'v4.0.0' -TestOnlyTrustSource
            [System.IO.File]::WriteAllBytes((Join-Path $instDir "trusted-aim-releases.json"), $catSchema2Bytes)
            $pj400Raw = ([System.IO.File]::ReadAllText((Join-Path $instDir "provisioner.json"), $utf8NoBom)) | ConvertFrom-Json
            $pj400Raw.files.'trusted-aim-releases.json' = Get-FileSha256Hex -FilePath (Join-Path $instDir "trusted-aim-releases.json")
            [System.IO.File]::WriteAllText((Join-Path $instDir "provisioner.json"), (($pj400Raw | ConvertTo-Json -Depth 4) + "`n"), $utf8NoBom)

            $srv.Routes["HEAD /Adam5Wu/Antigravity-CachedRAMBuild/releases/latest"] = [pscustomobject]@{
                StatusCode = 302; Headers = @{ Location = "$($srv.BaseUrl)/releases/tag/v4.0.0" }; Body = [byte[]]@()
            }
            $resAlignSchema2 = Invoke-InRunspaceSession -Session $selfUpSess -CaptureConsoleStreams -ScriptText "Invoke-AimActionSelfUpdate -MaxProtocol 1 -TargetTag 'v3.0.0' -InstallDir '$($instDir.Replace("'", "''"))' -TestOnlyTrustSource -MockGitHubBaseUrl '$($srv.BaseUrl)'"
            Assert-Equal $resAlignSchema2.ExitCode 0 "Mandatory Step (2) alignment with Step (3) schemaVersion 2 must exit 0: $($resAlignSchema2.Output)"
            Assert-True ($resAlignSchema2.Output -match 'STATUS=SYNC_OK') "Expected STATUS=SYNC_OK after Step (2) alignment: $($resAlignSchema2.Output)"
            Assert-True ($resAlignSchema2.Output -match 'WARNING:.*incompatible') "Expected incompatible schema warning when alignment succeeded: $($resAlignSchema2.Output)"
            $pjAlignedS2 = Read-ProvisionerJson -ProvisionerJsonPath (Join-Path $instDir "provisioner.json") -TestOnlyTrustSource
            Assert-Equal $pjAlignedS2.protocol 1 "Aligned install must be protocol 1"
            Assert-Equal $pjAlignedS2.version '3.0.0' "Aligned install must be v3.0.0"
            $alignedCatObj = ([System.IO.File]::ReadAllText((Join-Path $instDir "trusted-aim-releases.json"), $utf8NoBom)) | ConvertFrom-Json
            Assert-Equal ([int]$alignedCatObj.schemaVersion) 1 "Aligned install must restore schemaVersion 1 catalog"

            $resRepeatSchema2 = Invoke-InRunspaceSession -Session $selfUpSess -CaptureConsoleStreams -ScriptText "Invoke-AimActionSelfUpdate -MaxProtocol 1 -TargetTag 'v3.0.0' -InstallDir '$($instDir.Replace("'", "''"))' -TestOnlyTrustSource -MockGitHubBaseUrl '$($srv.BaseUrl)'"
            Assert-Equal $resRepeatSchema2.ExitCode 1 "Repeat mandatory SelfUpdate without alignment must fail closed on schemaVersion 2"
            Assert-True ($resRepeatSchema2.Output -match "unsupported schemaVersion '2'") "Expected unsupported schemaVersion '2' error: $($resRepeatSchema2.Output)"

            # 19g. Smart catalog-only rollback + .tmp/.bak cleanup
            $origCatBytes = [System.IO.File]::ReadAllBytes((Join-Path $instDir "trusted-aim-releases.json"))
            $pjLockStream = [System.IO.File]::Open((Join-Path $instDir "provisioner.json"), [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
            try {
                Assert-Throws {
                    Invoke-SmartCatalogOnlyUpdate -InstallDir $instDir -CatalogBytes $catV3Bytes -InstalledMeta (Read-ProvisionerJson -ProvisionerJsonPath (Join-Path $instDir "provisioner.json") -TestOnlyTrustSource) -NewCatalogVersion 3
                } "" "Locked provisioner.json must fail Invoke-SmartCatalogOnlyUpdate"
            }
            finally {
                $pjLockStream.Dispose()
            }
            $afterRollbackBytes = [System.IO.File]::ReadAllBytes((Join-Path $instDir "trusted-aim-releases.json"))
            Assert-Equal (Get-BytesSha256Hex -Bytes $afterRollbackBytes) (Get-BytesSha256Hex -Bytes $origCatBytes) "trusted-aim-releases.json must be rolled back on provisioner.json swap failure"
            $leftoverTmps = @(Get-ChildItem -LiteralPath $instDir -Force | Where-Object { $_.Name -match '\.(tmp|bak)\.' })
            Assert-Equal $leftoverTmps.Count 0 "Zero .tmp.<guid> or .bak.<guid> files may remain after rollback"

            # 19h. Integrity fail-closed under -BestEffort vs offline skip
            Set-MockReleaseRoutes -Server $srv -Tag 'v3.0.3' -ZipBytes $zipV302 -CatalogBytes $catV3Bytes -ZipShaOverride ('e' * 64)
            $srv.Routes["HEAD /Adam5Wu/Antigravity-CachedRAMBuild/releases/latest"] = [pscustomobject]@{
                StatusCode = 302; Headers = @{ Location = "$($srv.BaseUrl)/releases/tag/v3.0.3" }; Body = [byte[]]@()
            }
            $resCorruptBest = Invoke-InRunspaceSession -Session $selfUpSess -CaptureConsoleStreams -ScriptText "Invoke-AimActionSelfUpdate -MaxProtocol 1 -BestEffort -InstallDir '$($instDir.Replace("'", "''"))' -TestOnlyTrustSource -MockGitHubBaseUrl '$($srv.BaseUrl)'"
            Assert-Equal $resCorruptBest.ExitCode 1 "SHA-256 mismatch MUST fail closed even with -BestEffort"
            Assert-True ($resCorruptBest.Output -match 'SHA-256 mismatch') "Expected SHA-256 mismatch: $($resCorruptBest.Output)"

            Stop-LoopbackMockGitHubServer -Server $srv
            $deadUrl = $srv.BaseUrl
            $srv = $null

            $resOfflineBest = Invoke-InRunspaceSession -Session $selfUpSess -CaptureConsoleStreams -ScriptText "Invoke-AimActionSelfUpdate -MaxProtocol 1 -BestEffort -InstallDir '$($instDir.Replace("'", "''"))' -TestOnlyTrustSource -MockGitHubBaseUrl '$deadUrl'"
            Assert-Equal $resOfflineBest.ExitCode 0 "-BestEffort offline must exit 0: $($resOfflineBest.Output)"
            Assert-True ($resOfflineBest.Output -match 'STATUS=SYNC_SKIPPED_OFFLINE') "Expected STATUS=SYNC_SKIPPED_OFFLINE: $($resOfflineBest.Output)"

            $resOfflineMand = Invoke-InRunspaceSession -Session $selfUpSess -CaptureConsoleStreams -ScriptText "Invoke-AimActionSelfUpdate -MaxProtocol 1 -InstallDir '$($instDir.Replace("'", "''"))' -TestOnlyTrustSource -MockGitHubBaseUrl '$deadUrl'"
            Assert-Equal $resOfflineMand.ExitCode 1 "Mandatory offline SelfUpdate must fail"
        }
        finally {
            Close-TestRunspaceSession -Session $selfUpSess
            if ($null -ne $srv) { Stop-LoopbackMockGitHubServer -Server $srv }
        }
    }

    Invoke-RegisteredCrbTests -Salt 'ProvisionerSelfUpdateEdge'
}
finally {
    try { Set-Location -LiteralPath $origPsLoc } catch {}
    try { [System.Environment]::CurrentDirectory = $origEnvCwd } catch {}
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-CrbTestSuite -SuiteName "Provisioner SelfUpdate Edge"
