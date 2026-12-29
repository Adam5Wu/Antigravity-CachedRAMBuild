#Requires -Version 5.1
<#
.SYNOPSIS
    AimSelfUpdate.ps1 contract tests: locked-down HTTPS allowlist, redirects,
    tag regex, SHA256SUMS.txt, admin-only probe staging base, InstallSelf,
    Remove-InstalledProvisionerDir, fast-path CLI upgrade & incompatible schemaVersion.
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

function Invoke-ProvisionerDotSourcedChild {
    param([string]$BodyScript)
    $fullScript = @"
`$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Add-Type -AssemblyName System.ServiceProcess
. '$($provPath.Replace("'", "''"))' -TestOnlyTrustSource
$BodyScript
"@
    return Invoke-InProcessPowerShell -CaptureConsoleStreams -ScriptText $fullScript
}

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_prov_su_" + [Guid]::NewGuid().ToString("N"))
[System.IO.Directory]::CreateDirectory($testRoot) | Out-Null
$origPsLoc = (Get-Location).ProviderPath
$origEnvCwd = [System.Environment]::CurrentDirectory

. $provPath -TestOnlyTrustSource
$sharedSrv = $null

try {
    $sharedSrv = Start-LoopbackMockGitHubServer
    Assert-Test "1. AimSelfUpdate.ps1 locked-down HTTPS allowlist, redirects, tag regex, SHA256SUMS.txt & admin-only probe staging base" {
        foreach ($okUri in @(
            'https://github.com/Adam5Wu/Antigravity-CachedRAMBuild/releases/latest',
            'https://objects.githubusercontent.com/github-production-release-asset/123',
            'https://release-assets.githubusercontent.com/github-production-release-asset/456'
        )) {
            Assert-AllowedDownloadUri -Uri ([System.Uri]$okUri)
        }
        foreach ($badUri in @(
            'http://github.com/Adam5Wu/Antigravity-CachedRAMBuild',
            'https://github.com:8443/Adam5Wu/Antigravity-CachedRAMBuild',
            'https://api.github.com/repos/Adam5Wu/Antigravity-CachedRAMBuild',
            'https://evil.example.com/CRB-Provisioner.zip',
            'http://127.0.0.1:8080/releases/latest'
        )) {
            Assert-Throws { Assert-AllowedDownloadUri -Uri ([System.Uri]$badUri) } "" "Disallowed URI '$badUri' must throw without -TestOnlyTrustSource"
        }
        Assert-Throws {
            Invoke-LockedGitHubDownload -RelativePath 'releases/latest' -MockGitHubBaseUrl 'http://127.0.0.1:1234/Adam5Wu/Antigravity-CachedRAMBuild'
        } "strictly forbidden without -TestOnlyTrustSource" "MockGitHubBaseUrl must be rejected without -TestOnlyTrustSource"

        Assert-Equal (Test-ValidReleaseTag -Tag 'v3.0.0') $true "v3.0.0 valid"
        Assert-Equal (Test-ValidReleaseTag -Tag 'v12.34.567') $true "Multi-digit semver valid"
        Assert-Equal (Test-ValidReleaseTag -Tag 'v3.0.0-rc.1') $false "-rc.1 invalid in production"
        Assert-Equal (Test-ValidReleaseTag -Tag 'v3.0.0-rc.1' -TestOnlyTrustSource) $true "-rc.1 valid with -TestOnlyTrustSource"
        Assert-Equal (Test-ValidReleaseTag -Tag '3.0.0') $false "Missing v prefix invalid"
        Assert-Equal (Test-ValidReleaseTag -Tag 'v3.0.0/../../evil') $false "Traversal tag invalid"

        # Wave 1: Invoke-WithStagedProvisionerRelease routes production ($TestOnlyTrustSource=$false) stage dir through Assert-AdminOnlyStagingBase
        $adminProbeBase = Join-Path $testRoot "adm_probe_stage"
        [System.IO.Directory]::CreateDirectory($adminProbeBase) | Out-Null
        $probeChild = Invoke-ProvisionerDotSourcedChild @"
`$script:admProbeCalls = 0
`$script:expandedDestRoots = New-Object System.Collections.Generic.List[string]
`$script:cleanedProbeDirs = New-Object System.Collections.Generic.List[string]
function Get-VerifiedReleaseSumsAndBytes {
    param([string]`$Tag, [string]`$AssetName, [int]`$TimeoutMs, [switch]`$TestOnlyTrustSource, [string]`$MockGitHubBaseUrl='')
    return [pscustomobject]@{ Bytes = [byte[]]@(1, 2, 3); Sha256 = ('a' * 64); SumsMap = @{} }
}
function Assert-AdminOnlyStagingBase {
    `$script:admProbeCalls++
    if (`$script:admProbeCalls -eq 2) { throw 'ADMIN_PROBE_FAIL_CLOSED' }
    return '$($adminProbeBase.Replace("'", "''"))'
}
function Expand-ProvisionerZipBytesToTemp {
    param([byte[]]`$ZipBytes, [string]`$DestinationRoot, [switch]`$TestOnlyTrustSource)
    `$script:expandedDestRoots.Add(`$DestinationRoot)
    return [pscustomobject]@{ Protocol = 1; Version = '3.0.0' }
}
function Remove-StagingDirsSafe {
    param([pscustomobject]`$StagedPackage = `$null, [string[]]`$Paths = @())
    foreach (`$p in @(`$Paths)) { `$script:cleanedProbeDirs.Add(`$p) }
}

`$rProd = Invoke-WithStagedProvisionerRelease -Tag 'v3.0.0' -TimeoutMs 5000 -StagePrefix 'prodprobe' -Callback { param(`$s) return 'CB_PROD' }
if (`$script:admProbeCalls -ne 1 -or `$null -eq `$rProd.Info -or `$rProd.Offline -or `$rProd.Result -ne 'CB_PROD') { throw 'Production probe did not invoke Assert-AdminOnlyStagingBase / Callback' }
if (-not `$script:expandedDestRoots[0].StartsWith('$($adminProbeBase.Replace("'", "''"))\prodprobe_', [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "Production probe used wrong staging dir: `$(`$script:expandedDestRoots[0])"
}
if (`$script:cleanedProbeDirs.Count -ne 1 -or `$script:cleanedProbeDirs[0] -ne `$script:expandedDestRoots[0]) {
    throw 'Production probe did not clean up stageDir'
}

`$threwAdmProbe = `$false
try {
    Invoke-WithStagedProvisionerRelease -Tag 'v3.0.0' -TimeoutMs 5000 -StagePrefix 'prodprobe2' -Callback { param(`$s) return `$true } | Out-Null
} catch {
    `$threwAdmProbe = `$_.Exception.Message -match 'ADMIN_PROBE_FAIL_CLOSED'
}
if (-not `$threwAdmProbe) { throw 'Invoke-WithStagedProvisionerRelease must fail closed when Assert-AdminOnlyStagingBase throws' }

`$rTestMode = Invoke-WithStagedProvisionerRelease -Tag 'v3.0.0' -TimeoutMs 5000 -StagePrefix 'testprobe' -TestOnlyTrustSource -Callback { param(`$s) return 'CB_TEST' }
if (`$script:admProbeCalls -ne 2 -or `$null -eq `$rTestMode.Info -or `$rTestMode.Result -ne 'CB_TEST') { throw '-TestOnlyTrustSource probe must bypass Assert-AdminOnlyStagingBase' }
Write-Output 'PROBE_ADMIN_STAGING_OK'
"@
        Assert-Equal $probeChild.ExitCode 0 "Probe admin staging child failed: $($probeChild.Output)"
        Assert-True ($probeChild.Output -match 'PROBE_ADMIN_STAGING_OK') "Expected PROBE_ADMIN_STAGING_OK"

        $srv = Start-LoopbackMockGitHubServer
        try {
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            $srv.Routes["GET /Adam5Wu/Antigravity-CachedRAMBuild/step1"] = [pscustomobject]@{
                StatusCode = 308
                Headers    = @{ Location = 'step2/target.txt' }
                Body       = [byte[]]@()
            }
            $srv.Routes["GET /Adam5Wu/Antigravity-CachedRAMBuild/step2/target.txt"] = [pscustomobject]@{
                StatusCode = 302
                Headers    = @{ Location = '/final/payload.txt' }
                Body       = [byte[]]@()
            }
            $srv.Routes["GET /final/payload.txt"] = [pscustomobject]@{
                StatusCode = 200
                Headers    = @{ 'Content-Type' = 'text/plain' }
                Body       = $utf8NoBom.GetBytes('HELLO_308')
            }
            $dl308 = Invoke-LockedGitHubDownload -RelativePath 'step1' -Method 'GET' -TestOnlyTrustSource -MockGitHubBaseUrl $srv.BaseUrl
            Assert-Equal $dl308.StatusCode 200 "308 + relative Location must succeed"
            Assert-Equal ($utf8NoBom.GetString($dl308.Bytes)) 'HELLO_308' "Payload mismatch after 308"

            $srv.Routes["GET /Adam5Wu/Antigravity-CachedRAMBuild/evil_host"] = [pscustomobject]@{
                StatusCode = 302
                Headers    = @{ Location = 'https://evil.example.com/payload.zip' }
                Body       = [byte[]]@()
            }
            Assert-Throws {
                Invoke-LockedGitHubDownload -RelativePath 'evil_host' -TestOnlyTrustSource -MockGitHubBaseUrl $srv.BaseUrl
            } "not in GitHub allowlist" "Redirect to disallowed host must throw"

            $srv.Routes["GET /Adam5Wu/Antigravity-CachedRAMBuild/http_downgrade"] = [pscustomobject]@{
                StatusCode = 301
                Headers    = @{ Location = 'http://github.com/Adam5Wu/Antigravity-CachedRAMBuild' }
                Body       = [byte[]]@()
            }
            Assert-Throws {
                Invoke-LockedGitHubDownload -RelativePath 'http_downgrade' -TestOnlyTrustSource -MockGitHubBaseUrl $srv.BaseUrl
            } "HTTPS is required" "HTTP downgrade redirect must throw"

            for ($h = 0; $h -le 6; $h++) {
                $srv.Routes["GET /Adam5Wu/Antigravity-CachedRAMBuild/loop$h"] = [pscustomobject]@{
                    StatusCode = 302
                    Headers    = @{ Location = "/Adam5Wu/Antigravity-CachedRAMBuild/loop$($h + 1)" }
                    Body       = [byte[]]@()
                }
            }
            Assert-Throws {
                Invoke-LockedGitHubDownload -RelativePath 'loop0' -TestOnlyTrustSource -MockGitHubBaseUrl $srv.BaseUrl
            } "Exceeded maximum redirect hops" "Excessive redirect hops must throw"

            $srv.Routes["HEAD /Adam5Wu/Antigravity-CachedRAMBuild/releases/latest"] = [pscustomobject]@{
                StatusCode = 302
                Headers    = @{ Location = "$($srv.BaseUrl)/releases" }
                Body       = [byte[]]@()
            }
            Assert-Equal (Resolve-LatestGitHubReleaseTag -TestOnlyTrustSource -MockGitHubBaseUrl $srv.BaseUrl) $null "302 -> .../releases must return null cleanly"

            $srv.Routes["HEAD /Adam5Wu/Antigravity-CachedRAMBuild/releases/latest"] = [pscustomobject]@{
                StatusCode = 302
                Headers    = @{ Location = "$($srv.BaseUrl)/releases/tag/v3.10.2" }
                Body       = [byte[]]@()
            }
            Assert-Equal (Resolve-LatestGitHubReleaseTag -TestOnlyTrustSource -MockGitHubBaseUrl $srv.BaseUrl) 'v3.10.2' "Must resolve multi-digit tag"

            $zip301 = New-SyntheticProvisionerZipBytes -Meta @{ protocol = 1; version = '3.0.1'; releaseTag = 'v3.0.1' }
            $catBytes = [System.IO.File]::ReadAllBytes((Join-Path $provDir "trusted-aim-releases.json"))
            Set-MockReleaseRoutes -Server $srv -Tag 'v3.0.1' -ZipBytes $zip301 -CatalogBytes $catBytes -ZipShaOverride ('f' * 64)
            Assert-Throws {
                Get-VerifiedReleaseSumsAndBytes -Tag 'v3.0.1' -AssetName 'CRB-Provisioner.zip' -TimeoutMs 10000 -TestOnlyTrustSource -MockGitHubBaseUrl $srv.BaseUrl
            } "SHA-256 mismatch" "SHA256SUMS.txt mismatch must fail closed"
        }
        finally {
            Stop-LoopbackMockGitHubServer -Server $srv
        }
    }

    Assert-Test "2. InstallSelf (-ReleaseTag parity, ZipSlip/10-file/-LocalSourcePath, :Zone.Identifier stripping, ACL+DATA copy, CWD unlock) & Remove-InstalledProvisionerDir" {
        $caseOrigPsLoc = (Get-Location).ProviderPath
        $caseOrigEnvCwd = [System.Environment]::CurrentDirectory
        try {
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            $catText = [System.IO.File]::ReadAllText((Join-Path $provDir "trusted-aim-releases.json"), $utf8NoBom)

            $instDir = Join-Path $testRoot "installself_zip_target"
            $zipOk = Join-Path $testRoot "prov_v300.zip"
            [System.IO.File]::WriteAllBytes($zipOk, (New-SyntheticProvisionerZipBytes -Meta @{ protocol = 1; version = '3.0.0'; releaseTag = 'v3.0.0' }))
            Set-Content -LiteralPath $zipOk -Stream "Zone.Identifier" -Value "[ZoneTransfer]`r`nZoneId=3"

            Assert-Throws {
                Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $zipOk -ReleaseTag 'v3.0.9' -TestOnlyTrustSource
            } "ReleaseTag parity mismatch" "Mismatched -ReleaseTag must throw"

            Set-Content -LiteralPath $zipOk -Stream "badads" -Value "evil"
            Assert-Throws {
                Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $zipOk -ReleaseTag 'v3.0.0' -TestOnlyTrustSource
            } "unexpected alternate data stream" "Non-Zone.Identifier ADS on zip must throw"
            Remove-Item -LiteralPath $zipOk -Stream "badads" -Force

            $rcZipOk = Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $zipOk -ReleaseTag 'v3.0.0' -TestOnlyTrustSource
            Assert-Equal $rcZipOk 0 "InstallSelf from :Zone.Identifier zip failed"

            $instAcl = [System.IO.Directory]::GetAccessControl($instDir)
            Assert-Equal $instAcl.AreAccessRulesProtected $true "Installed provisioner dir must have AreAccessRulesProtected=true"
            $usersRules = @($instAcl.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]) | Where-Object { $_.IdentityReference.Value -eq 'S-1-5-32-545' })
            Assert-True ($usersRules.Count -ge 1) "Installed provisioner dir must grant Users ReadAndExecute"
            foreach ($f in (Get-ChildItem -LiteralPath $instDir -Recurse -File)) {
                $streams = @(Get-Item -LiteralPath $f.FullName -Stream * | Where-Object { $_.Stream -ne ':$DATA' })
                Assert-Equal $streams.Count 0 "Installed file '$($f.Name)' must have zero non-DATA streams"
            }

            $zipSlip = Join-Path $testRoot "prov_zipslip.zip"
            [System.IO.File]::WriteAllBytes($zipSlip, (New-SyntheticProvisionerZipBytes -Meta @{ protocol = 1; version = '3.0.0'; releaseTag = 'v3.0.0' } -ExtraEntryName '../evil.ps1'))
            Assert-Throws { Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $zipSlip -TestOnlyTrustSource } "ZipSlip" "ZipSlip entry must throw"

            $zipExtra = Join-Path $testRoot "prov_extra.zip"
            [System.IO.File]::WriteAllBytes($zipExtra, (New-SyntheticProvisionerZipBytes -Meta @{ protocol = 1; version = '3.0.0'; releaseTag = 'v3.0.0' } -ExtraEntryName 'extra.ps1'))
            Assert-Throws { Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $zipExtra -TestOnlyTrustSource } "unexpected entry" "Extra 11th file in zip must throw"

            $zipMissing = Join-Path $testRoot "prov_missing.zip"
            [System.IO.File]::WriteAllBytes($zipMissing, (New-SyntheticProvisionerZipBytes -Meta @{ protocol = 1; version = '3.0.0'; releaseTag = 'v3.0.0' } -OmitFiles @('lib/AimSelfUpdate.ps1')))
            Assert-Throws { Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $zipMissing -TestOnlyTrustSource } "missing required file" "Missing 10th file in zip must throw"

            $airGapDir = Join-Path $testRoot "airgap_downloads_dir"
            New-SyntheticProvisionerDir -DestinationDir $airGapDir -MetaOverride @{ protocol = 1; version = '3.0.1'; releaseTag = 'v3.0.1' }
            $airGapEntry = Join-Path $airGapDir "Elevated-AimProvisioner.ps1"
            Set-Content -LiteralPath $airGapEntry -Stream "Zone.Identifier" -Value "[ZoneTransfer]`r`nZoneId=3"

            Set-Location -LiteralPath $instDir
            [System.Environment]::CurrentDirectory = $instDir
            $rcAirGap = Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $airGapDir -ReleaseTag 'v3.0.1' -TestOnlyTrustSource
            Assert-Equal $rcAirGap 0 "InstallSelf from air-gapped dir with :Zone.Identifier and CWD inside target failed"
            Assert-True (-not ((Get-Location).ProviderPath.TrimEnd('\').Equals($instDir.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase))) "Set-Location must move out of InstallDir"
            Assert-True (-not ([System.Environment]::CurrentDirectory.TrimEnd('\').Equals($instDir.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase))) "Environment.CurrentDirectory must move out of InstallDir"
            $installedEntryStreams = @(Get-Item -LiteralPath (Join-Path $instDir "Elevated-AimProvisioner.ps1") -Stream * | Where-Object { $_.Stream -ne ':$DATA' })
            Assert-Equal $installedEntryStreams.Count 0 ":Zone.Identifier must be stripped from installed Elevated-AimProvisioner.ps1"

            Set-Content -LiteralPath $airGapEntry -Stream "notzone" -Value "bad"
            Assert-Throws {
                Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $airGapDir -TestOnlyTrustSource
            } "Unexpected alternate data stream" "Air-gapped dir with non-Zone.Identifier ADS must be rejected"
            Remove-Item -LiteralPath $airGapEntry -Stream "notzone" -Force

            $src300 = Join-Path $testRoot "inst_v300"
            New-SyntheticProvisionerDir -DestinationDir $src300 -MetaOverride @{ protocol = 1; version = '3.0.0'; releaseTag = 'v3.0.0' }
            Assert-Throws {
                Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $src300 -TestOnlyTrustSource
            } "same-protocol version downgrade" "Same-protocol version downgrade 3.0.1 -> 3.0.0 must throw"

            $catV5 = ($catText | ConvertFrom-Json)
            $catV5.catalogVersion = 5
            $src301Cat5 = Join-Path $testRoot "inst_v301_cat5"
            New-SyntheticProvisionerDir -DestinationDir $src301Cat5 -MetaOverride @{ protocol = 1; version = '3.0.1'; releaseTag = 'v3.0.1' } -CatalogOverride $catV5
            $null = Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $src301Cat5 -TestOnlyTrustSource
            Assert-Throws {
                Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $airGapDir -TestOnlyTrustSource
            } "same-protocol catalog downgrade" "Same-version catalog downgrade 5 -> 1 must throw"

            $srcProto2 = Join-Path $testRoot "inst_v400_p2"
            New-SyntheticProvisionerDir -DestinationDir $srcProto2 -MetaOverride @{ protocol = 2; version = '4.0.0'; releaseTag = 'v4.0.0' }
            $null = Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $srcProto2 -TestOnlyTrustSource
            Assert-Throws {
                Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $src301Cat5 -TestOnlyTrustSource
            } "without -AllowProtocolAlignment" "Cross-protocol downgrade without -AllowProtocolAlignment must throw"
            $rcAlignInst = Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $src301Cat5 -AllowProtocolAlignment -TestOnlyTrustSource
            Assert-Equal $rcAlignInst 0 "Cross-protocol alignment with -AllowProtocolAlignment failed"

            # Up-to-date short-circuit (installed v3.0.1 cat5 matches/exceeds latest v3.0.1)
            $catV1Bytes = [System.IO.File]::ReadAllBytes((Join-Path $provDir "trusted-aim-releases.json"))
            $zipUtd301 = New-SyntheticProvisionerZipBytes -Meta @{ protocol = 1; version = '3.0.1'; releaseTag = 'v3.0.1' }
            Set-MockReleaseRoutes -Server $sharedSrv -Tag 'v3.0.1' -ZipBytes $zipUtd301 -CatalogBytes $catV1Bytes
            $sharedSrv.Routes["HEAD /Adam5Wu/Antigravity-CachedRAMBuild/releases/latest"] = [pscustomobject]@{
                StatusCode = 302; Headers = @{ Location = "$($sharedSrv.BaseUrl)/releases/tag/v3.0.1" }; Body = [byte[]]@()
            }
            $origOut = [Console]::Out
            $swUtd = New-Object System.IO.StringWriter
            [Console]::SetOut($swUtd)
            try {
                $rcUtd = Invoke-AimActionSelfUpdate -MaxProtocol 1 -BestEffort -InstallDir $instDir -TestOnlyTrustSource -MockGitHubBaseUrl $sharedSrv.BaseUrl
            }
            finally {
                [Console]::SetOut($origOut)
            }
            $utdOut = $swUtd.ToString()
            $swUtd.Dispose()
            Assert-Equal $rcUtd 0 "Up-to-date SelfUpdate failed: $utdOut"
            Assert-True ($utdOut -match 'STATUS=SYNC_UP_TO_DATE') "Expected STATUS=SYNC_UP_TO_DATE: $utdOut"

            Set-Location -LiteralPath $instDir
            [System.Environment]::CurrentDirectory = $instDir
            Remove-InstalledProvisionerDir -InstallDir $instDir -TestOnlyTrustSource
            Assert-Equal ([System.IO.Directory]::Exists($instDir)) $false "Remove-InstalledProvisionerDir must delete target dir even when CWD was inside it"

            $juncKeepTarget = Join-Path $testRoot "rem_junc_keep"
            $juncProvDir = Join-Path $testRoot "rem_junc_prov"
            [System.IO.Directory]::CreateDirectory($juncKeepTarget) | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $juncKeepTarget "keep.txt"), "safe")
            $null = & cmd /c mklink /J "`"$juncProvDir`"" "`"$juncKeepTarget`""
            Assert-Equal $LASTEXITCODE 0 "mklink /J failed"
            Remove-InstalledProvisionerDir -InstallDir $juncProvDir -TestOnlyTrustSource
            Assert-Equal ([System.IO.Directory]::Exists($juncProvDir)) $false "Junction InstallDir must be removed"
            Assert-Equal ([System.IO.File]::Exists((Join-Path $juncKeepTarget "keep.txt"))) $true "Junction target contents must NOT be deleted"
        }
        finally {
            try { Set-Location -LiteralPath $caseOrigPsLoc } catch {}
            try { [System.Environment]::CurrentDirectory = $caseOrigEnvCwd } catch {}
        }
    }

    Assert-Test "3. SelfUpdate fast-path CLI upgrade (v3.0.0 -> v3.0.1)" {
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
        $zipV301 = New-SyntheticProvisionerZipBytes -Meta @{ protocol = 1; version = '3.0.1'; releaseTag = 'v3.0.1' } -CatalogOverride ($utf8NoBom.GetString($catV2Bytes))
        Set-MockReleaseRoutes -Server $sharedSrv -Tag 'v3.0.1' -ZipBytes $zipV301 -CatalogBytes $catV2Bytes

        $src300Dir = Join-Path $testRoot "state_src_v300"
        $instDir = Join-Path $testRoot "state_inst"
        New-SyntheticProvisionerDir -DestinationDir $src300Dir -MetaOverride @{ protocol = 1; version = '3.0.0'; releaseTag = 'v3.0.0' } -CatalogOverride ($utf8NoBom.GetString($catV1Bytes))
        $rcSeed = Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $src300Dir -ReleaseTag 'v3.0.0' -TestOnlyTrustSource
        Assert-Equal $rcSeed 0 "Initial v3.0.0 InstallSelf failed"

        $sharedSrv.Routes["HEAD /Adam5Wu/Antigravity-CachedRAMBuild/releases/latest"] = [pscustomobject]@{
            StatusCode = 302; Headers = @{ Location = "$($sharedSrv.BaseUrl)/releases/tag/v3.0.1" }; Body = [byte[]]@()
        }
        $instEntry = Join-Path $instDir 'Elevated-AimProvisioner.ps1'
        $origOut = [Console]::Out
        $swCli = New-Object System.IO.StringWriter
        [Console]::SetOut($swCli)
        $cliEc = 0
        $cliPsOut = ""
        $prevGhBase = [System.Environment]::GetEnvironmentVariable('CRB_TEST_GITHUB_BASE_URL', 'Process')
        try {
            [System.Environment]::SetEnvironmentVariable('CRB_TEST_GITHUB_BASE_URL', $sharedSrv.BaseUrl, 'Process')
            $cliPsOut = (& $instEntry -Action SelfUpdate -MaxProtocol 1 -BestEffort -InstallDir $instDir -TestOnlyTrustSource 2>&1 | Out-String)
            $cliEc = if ($null -eq $LASTEXITCODE) { 0 } else { [int]$LASTEXITCODE }
        }
        finally {
            [System.Environment]::SetEnvironmentVariable('CRB_TEST_GITHUB_BASE_URL', $prevGhBase, 'Process')
            [Console]::SetOut($origOut)
        }
        $cliFastOut = ($swCli.ToString() + "`n" + $cliPsOut).Trim()
        $swCli.Dispose()
        Assert-Equal $cliEc 0 "CLI fast-path SelfUpdate failed: $cliFastOut"
        Assert-True ($cliFastOut -match 'STATUS=SYNC_OK') "Expected STATUS=SYNC_OK: $cliFastOut"
        $pj1 = Read-ProvisionerJson -ProvisionerJsonPath (Join-Path $instDir "provisioner.json") -TestOnlyTrustSource
        Assert-Equal $pj1.version '3.0.1' "Fast-path must upgrade to 3.0.1"
        Assert-Equal $pj1.catalogVersion 2 "Fast-path must update catalogVersion to 2"
    }

    Assert-Test "4. SelfUpdate incompatible schemaVersion handling (-BestEffort skip & mandatory fail-closed)" {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $baseCatObj = ([System.IO.File]::ReadAllText((Join-Path $provDir "trusted-aim-releases.json"), $utf8NoBom)) | ConvertFrom-Json
        $makeCatBytes = {
            param([int]$SchemaVer, [int]$CatVer)
            $def = $baseCatObj.releases.($baseCatObj.defaultVersion)
            $obj = [ordered]@{ schemaVersion = $SchemaVer; catalogVersion = $CatVer; defaultVersion = $baseCatObj.defaultVersion; releases = [ordered]@{ $baseCatObj.defaultVersion = $def } }
            return $utf8NoBom.GetBytes((($obj | ConvertTo-Json -Depth 8) + "`n"))
        }
        $catV1Bytes = & $makeCatBytes 1 1
        $catSchema2Bytes = & $makeCatBytes 2 4
        $zipV400BadSchema = New-SyntheticProvisionerZipBytes -Meta @{ protocol = 2; version = '4.0.0'; releaseTag = 'v4.0.0' } -CatalogOverride ($utf8NoBom.GetString($catSchema2Bytes))
        Set-MockReleaseRoutes -Server $sharedSrv -Tag 'v4.0.0' -ZipBytes $zipV400BadSchema -CatalogBytes $catSchema2Bytes

        $src300Dir = Join-Path $testRoot "badschema_src_v300"
        $instDir = Join-Path $testRoot "badschema_inst"
        New-SyntheticProvisionerDir -DestinationDir $src300Dir -MetaOverride @{ protocol = 1; version = '3.0.0'; releaseTag = 'v3.0.0' } -CatalogOverride ($utf8NoBom.GetString($catV1Bytes))
        $rcSeed = Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $src300Dir -ReleaseTag 'v3.0.0' -TestOnlyTrustSource
        Assert-Equal $rcSeed 0 "Initial v3.0.0 InstallSelf failed"

        $sharedSrv.Routes["HEAD /Adam5Wu/Antigravity-CachedRAMBuild/releases/latest"] = [pscustomobject]@{
            StatusCode = 302; Headers = @{ Location = "$($sharedSrv.BaseUrl)/releases/tag/v4.0.0" }; Body = [byte[]]@()
        }
        $invokeSelfUpCap = {
            param([scriptblock]$Body)
            $origOut = [Console]::Out
            $swCap = New-Object System.IO.StringWriter
            [Console]::SetOut($swCap)
            $capEc = 0
            $errMsgs = New-Object System.Collections.Generic.List[string]
            try { $capEc = & $Body }
            catch { $errMsgs.Add($_.Exception.Message); $capEc = 1 }
            finally { [Console]::SetOut($origOut) }
            $outTxt = ($swCap.ToString() + "`n" + ($errMsgs -join "`n")).Trim()
            $swCap.Dispose()
            return [pscustomobject]@{ ExitCode = [int]$capEc; Output = $outTxt }
        }
        $beforeCatSha = Get-FileSha256Hex -FilePath (Join-Path $instDir "trusted-aim-releases.json")
        $resBadSchemaBest = & $invokeSelfUpCap { Invoke-AimActionSelfUpdate -MaxProtocol 1 -BestEffort -InstallDir $instDir -TestOnlyTrustSource -MockGitHubBaseUrl $sharedSrv.BaseUrl }
        Assert-Equal $resBadSchemaBest.ExitCode 0 "-BestEffort incompatible schema must exit 0: $($resBadSchemaBest.Output)"
        Assert-True ($resBadSchemaBest.Output -match 'STATUS=SYNC_SKIPPED_INCOMPATIBLE_SCHEMA') "Expected SYNC_SKIPPED_INCOMPATIBLE_SCHEMA: $($resBadSchemaBest.Output)"
        Assert-Equal (Get-FileSha256Hex -FilePath (Join-Path $instDir "trusted-aim-releases.json")) $beforeCatSha "Disk must remain untouched on incompatible schema"

        $resBadSchemaMand = & $invokeSelfUpCap { Invoke-AimActionSelfUpdate -MaxProtocol 1 -InstallDir $instDir -TestOnlyTrustSource -MockGitHubBaseUrl $sharedSrv.BaseUrl }
        Assert-Equal $resBadSchemaMand.ExitCode 1 "Mandatory incompatible schema must fail closed"
    }

    Invoke-RegisteredCrbTests -Salt 'ProvisionerSelfUpdate'
}
finally {
    if ($null -ne $sharedSrv) { Stop-LoopbackMockGitHubServer -Server $sharedSrv }
    try { Set-Location -LiteralPath $origPsLoc } catch {}
    try { [System.Environment]::CurrentDirectory = $origEnvCwd } catch {}
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-CrbTestSuite -SuiteName "Provisioner SelfUpdate"
