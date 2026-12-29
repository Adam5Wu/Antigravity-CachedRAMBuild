#Requires -Version 5.1
<#
.SYNOPSIS
    Provisioner trusted AIM release catalog, Authenticode/trust manifest digests,
    signed-only escape hatch, CleanReinstall & Get-AimTrustInspection contract tests.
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
Initialize-CrbTestCounters

$script:IsCurrentAdmin = ([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

function Invoke-TestProvisionerCliInProcess {
    param(
        [string[]]$CliArgs,
        [string]$TargetPath = $provPath
    )
    $effectiveArgs = New-Object System.Collections.Generic.List[string]
    foreach ($a in @($CliArgs)) { $effectiveArgs.Add([string]$a) }
    $effectiveArgs.Add('-TestOnlyTrustSource')
    if ($null -eq $script:cliRunspaceSess) {
        return Invoke-ProvisionerCliInProcess -ProvisionerPath $TargetPath -CliArgs @($effectiveArgs.ToArray())
    }
    $paramMap = @{}
    $rawArgs = @($effectiveArgs.ToArray())
    for ($i = 0; $i -lt $rawArgs.Count; $i++) {
        $tok = [string]$rawArgs[$i]
        if ($tok -notmatch '^-([A-Za-z][A-Za-z0-9_]*)(?::(.*))?$') {
            throw "Unsupported CLI argument token '$tok' (expected -Name or -Name:Value)."
        }
        $name = $Matches[1]
        if ($Matches.ContainsKey(2)) {
            $rawVal = [string]$Matches[2]
            if ($rawVal -ieq 'true' -or $rawVal -ieq '$true') {
                $paramMap[$name] = $true
            }
            elseif ($rawVal -ieq 'false' -or $rawVal -ieq '$false') {
                $paramMap[$name] = $false
            }
            else {
                $paramMap[$name] = $rawVal
            }
        }
        elseif (($i + 1 -ge $rawArgs.Count) -or ([string]$rawArgs[$i + 1] -match '^-[A-Za-z]')) {
            $paramMap[$name] = $true
        }
        else {
            $paramMap[$name] = [string]$rawArgs[$i + 1]
            $i++
        }
    }
    $escapedPath = $TargetPath.Replace("'", "''")
    $cliScript = "& '$escapedPath' @CRB_CliParams`nif (-not `$?) { if (`$null -ne `$LASTEXITCODE -and `$LASTEXITCODE -ne 0) { exit `$LASTEXITCODE }; exit 1 }"
    return Invoke-InRunspaceSession -Session $script:cliRunspaceSess -CaptureConsoleStreams -Variables @{ CRB_CliParams = $paramMap } -ScriptText $cliScript
}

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

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_prov_tc_" + [Guid]::NewGuid().ToString("N"))
$testStageBase = Join-Path $testRoot "test_stage_base"
[System.IO.Directory]::CreateDirectory($testRoot) | Out-Null
[System.IO.Directory]::CreateDirectory($testStageBase) | Out-Null
$script:cliRunspaceSess = $null
$origPsLoc = (Get-Location).ProviderPath
$origEnvCwd = [System.Environment]::CurrentDirectory

. $provPath -TestOnlyTrustSource

try {
    $script:cliRunspaceSess = New-TestRunspaceSession

    Assert-Test "1. Trusted catalog 20260420 default contract, v1.3.0 parameter validation matrix & removal of legacy symbols" {
        $cat = Get-TrustedAimCatalog
        $defRel = $cat.releases[[string]$cat.defaultVersion]
        Assert-Equal $defRel.version '20260420' "Default catalog release must be 20260420"
        Assert-Equal $defRel.archiveSha256 '83B88E533DD10917EE38E6B2DE3181C7DABB830C9AFC76CEA366DDC662BBC400' "Default archiveSha256 mismatch"
        foreach ($oldVar in @('PinnedAimVersion', 'PinnedAimInstallerSha256', 'PinnedAimInstalledFiles', 'PinnedAimManifestSha256', 'PinnedAimBinaryHashes')) {
            Assert-True (-not (Test-Path "Variable:\$oldVar")) "Legacy variable '$oldVar' must be removed"
        }
        foreach ($oldFn in @('Assert-PinnedAimBinary', 'Assert-AimToolkitInstalled', 'Test-SnapshotMatchesPinnedAim')) {
            Assert-True (-not (Test-Path "Function:\$oldFn")) "Legacy function '$oldFn' must be removed"
        }

        $src = [System.IO.File]::ReadAllText($provPath)
        Assert-True ($src -notmatch 'AllowUnpinnedAimVersion') "v1.2.0 -AllowUnpinnedAimVersion parameter must be removed"

        $dummyPkg = Join-Path $testRoot "param_matrix_dummy.zip"
        [System.IO.File]::WriteAllText($dummyPkg, "dummy-pkg")
        $dummySha = (Get-FileSha256Hex -FilePath $dummyPkg).ToLowerInvariant()
        $otherDigest = ("a" * 64)

        $rUnpinNoPath = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-AllowUnpinnedInstaller")
        Assert-Equal $rUnpinNoPath.ExitCode 1 "-AllowUnpinnedInstaller without -InstallerPath must fail"
        Assert-True ($rUnpinNoPath.Output -match '-AllowUnpinnedInstaller can only be used when -InstallerPath is provided') "Unexpected error: $($rUnpinNoPath.Output)"

        $rRefWithPath = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Install", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-InstallerPath", $dummyPkg, "-ExpectedSha256", $dummySha, "-RefreshTrustedAimHashes", "-ExpectedInstalledDigest", $otherDigest)
        Assert-Equal $rRefWithPath.ExitCode 1 "-RefreshTrustedAimHashes with -InstallerPath must fail"
        Assert-True ($rRefWithPath.Output -match '-RefreshTrustedAimHashes cannot be used together with -InstallerPath') "Unexpected error: $($rRefWithPath.Output)"

        $rRefNoDig = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-RefreshTrustedAimHashes")
        Assert-Equal $rRefNoDig.ExitCode 1 "-RefreshTrustedAimHashes without -ExpectedInstalledDigest must fail"
        Assert-True ($rRefNoDig.Output -match '-RefreshTrustedAimHashes requires a 64-character hexadecimal -ExpectedInstalledDigest') "Unexpected error: $($rRefNoDig.Output)"

        $rRefBadDig = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-RefreshTrustedAimHashes", "-ExpectedInstalledDigest", "not-64-hex")
        Assert-Equal $rRefBadDig.ExitCode 1 "-RefreshTrustedAimHashes with malformed -ExpectedInstalledDigest must fail"
        Assert-True ($rRefBadDig.Output -match '-RefreshTrustedAimHashes requires a 64-character hexadecimal -ExpectedInstalledDigest') "Unexpected error: $($rRefBadDig.Output)"

        $rDigOnly = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-ExpectedInstalledDigest", $otherDigest)
        Assert-Equal $rDigOnly.ExitCode 1 "-ExpectedInstalledDigest without -RefreshTrustedAimHashes must fail"
        Assert-True ($rDigOnly.Output -match '-ExpectedInstalledDigest was provided without -RefreshTrustedAimHashes') "Unexpected error: $($rDigOnly.Output)"

        foreach ($badActArgs in @(
            @("-Action", "Unmount", "-DriveLetter", "W", "-RefreshTrustedAimHashes", "-ExpectedInstalledDigest", $otherDigest),
            @("-Action", "ApplyInPlaceSettings", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-SetDefenderExclusion", "1", "-RefreshTrustedAimHashes", "-ExpectedInstalledDigest", $otherDigest)
        )) {
            $rSignedOnly = Invoke-TestProvisionerCliInProcess -CliArgs $badActArgs
            Assert-Equal $rSignedOnly.ExitCode 1 "Signed-only action with -RefreshTrustedAimHashes must fail ($($badActArgs -join ' '))"
            Assert-True ($rSignedOnly.Output -match '-RefreshTrustedAimHashes cannot be used with action') "Unexpected signed-only error: $($rSignedOnly.Output)"
        }

        $rUninstFalseRef = Invoke-ProvisionerDotSourcedChild @"
`$Action = 'UninstallAll'
`$DriveLetter = 'W'
`$UninstallDriver = `$false
`$RefreshTrustedAimHashes = `$true
`$ExpectedInstalledDigest = '$otherDigest'
`$threwSignedOnly = `$false
try {
    Invoke-ProvisionerMain -BoundParams @{ UninstallDriver = `$false } | Out-Null
} catch {
    `$threwSignedOnly = `$_.Exception.Message -match '-RefreshTrustedAimHashes cannot be used with action'
}
if (-not `$threwSignedOnly) { throw 'Expected -RefreshTrustedAimHashes rejection on UninstallAll -UninstallDriver:false' }
Write-Output 'UNINSTALL_FALSE_REFRESH_REJECTED_OK'
"@
        Assert-Equal $rUninstFalseRef.ExitCode 0 "UninstallAll -UninstallDriver:false refresh rejection child failed: $($rUninstFalseRef.Output)"
        Assert-True ($rUninstFalseRef.Output -match 'UNINSTALL_FALSE_REFRESH_REJECTED_OK') "Expected UNINSTALL_FALSE_REFRESH_REJECTED_OK"
    }

    Assert-Test "2. Ancestor-aware Assert-AdminOnlyStagingBase, hash-after-stage TOCTOU, Assert-SafeExtractedTree & multi-version catalog zip->cab" {
        $userTempDir = Join-Path $testRoot "user_writable_stage"
        [System.IO.Directory]::CreateDirectory($userTempDir) | Out-Null
        Assert-Equal (Test-AdminOnlyDirectoryAcl -Path $userTempDir) $false "User-writable temp must fail Test-AdminOnlyDirectoryAcl"
        Assert-Throws { Assert-AdminOnlyStagingBase -CandidatePath $userTempDir -NoFallback } "not admin-only" "Assert-AdminOnlyStagingBase -NoFallback must reject user-writable temp"

        $genReadDir = Join-Path $testRoot "generic_read_acl"
        [System.IO.Directory]::CreateDirectory($genReadDir) | Out-Null
        $icaclsExe = Join-Path $env:SystemRoot "System32\icacls.exe"
        $icOut = (& $icaclsExe $genReadDir /grant "*S-1-5-32-545:(OI)(CI)(GR)" /grant "*S-1-5-18:(OI)(CI)(GR)" 2>&1 | Out-String)
        Assert-Equal $LASTEXITCODE 0 "icacls (GR) grant failed: $icOut"
        $grRulesCheck = @([System.IO.Directory]::GetAccessControl($genReadDir).GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]) | Where-Object { ([int]$_.FileSystemRights) -eq -2147483648 })
        Assert-True ($grRulesCheck.Count -ge 1) "Expected GenericRead (-2147483648) ACE on '$genReadDir'"
        Assert-Equal (Test-AdminOnlyDirectoryAcl -Path $genReadDir) $false "GenericRead (0x80000000) on non-admin dir must return false without UInt32 overflow"
        if ($script:IsCurrentAdmin) {
            $admGrAcl = New-Object System.Security.AccessControl.DirectorySecurity
            $admGrSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
            $sysGrSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
            $grInh = ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)
            $admGrAcl.SetOwner($admGrSid)
            $admGrAcl.SetAccessRuleProtection($true, $false)
            $admGrAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sysGrSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $grInh, [System.Security.AccessControl.PropagationFlags]::None, [System.Security.AccessControl.AccessControlType]::Allow)))
            $admGrAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($admGrSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $grInh, [System.Security.AccessControl.PropagationFlags]::None, [System.Security.AccessControl.AccessControlType]::Allow)))
            [System.IO.Directory]::SetAccessControl($genReadDir, $admGrAcl)
            $icOutAdm = (& $icaclsExe $genReadDir /grant "*S-1-5-32-545:(OI)(CI)(GR)" 2>&1 | Out-String)
            Assert-Equal $LASTEXITCODE 0 "icacls admin+GR failed: $icOutAdm"
            $grDiagAcl = [System.IO.Directory]::GetAccessControl($genReadDir, ([System.Security.AccessControl.AccessControlSections]::Owner -bor [System.Security.AccessControl.AccessControlSections]::Access))
            $grDiagOwner = $grDiagAcl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
            $grDiagRules = (@($grDiagAcl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]) | ForEach-Object { "$($_.IdentityReference.Value):$($_.AccessControlType):0x$((([int64][int]$_.FileSystemRights) -band 0xFFFFFFFFL).ToString('X8'))" }) -join ',')
            $grAdmCheck = @($grDiagAcl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]) | Where-Object { ([int]$_.FileSystemRights) -eq -2147483648 })
            Assert-True ($grAdmCheck.Count -ge 1) "Expected GenericRead (-2147483648) ACE after admin reset (rules=$grDiagRules)"
            Assert-Equal (Test-AdminOnlyDirectoryAcl -Path $genReadDir) $true "Admin-owned dir with Users GenericRead (0x80000000) ACE must pass without UInt32 overflow (owner=$grDiagOwner protected=$($grDiagAcl.AreAccessRulesProtected) noReparse=$(Test-PathHierarchyNoReparsePoint -Path $genReadDir) rules=$grDiagRules)"
        }

        $juncStageTarget = Join-Path $testRoot "stage_junc_target"
        $juncStageLink = Join-Path $testRoot "stage_junc_link"
        [System.IO.Directory]::CreateDirectory($juncStageTarget) | Out-Null
        $null = & cmd /c mklink /J "`"$juncStageLink`"" "`"$juncStageTarget`""
        try {
            Assert-Equal (Test-AdminOnlyDirectoryAcl -Path $juncStageLink) $false "ReparsePoint must fail Test-AdminOnlyDirectoryAcl"
            Assert-Throws { Assert-AdminOnlyStagingBase -CandidatePath $userTempDir -FallbackPath $juncStageLink } "ReparsePoint" "Fallback reparse point must throw"
        }
        finally {
            [System.IO.Directory]::Delete($juncStageLink, $false)
        }

        if ($script:IsCurrentAdmin) {
            $admBase = Join-Path $testRoot "adm_ancestor_parent"
            $admChild = Join-Path $admBase "child_run"
            [System.IO.Directory]::CreateDirectory($admChild) | Out-Null
            $admAcl = New-Object System.Security.AccessControl.DirectorySecurity
            $admSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
            $sysSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
            $inh = ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)
            $admAcl.SetOwner($admSid)
            $admAcl.SetAccessRuleProtection($true, $false)
            $admAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sysSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $inh, [System.Security.AccessControl.PropagationFlags]::None, [System.Security.AccessControl.AccessControlType]::Allow)))
            $admAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($admSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $inh, [System.Security.AccessControl.PropagationFlags]::None, [System.Security.AccessControl.AccessControlType]::Allow)))
            [System.IO.Directory]::SetAccessControl($admBase, $admAcl)
            [System.IO.Directory]::Delete($admChild, $false)
            [System.IO.Directory]::CreateDirectory($admChild) | Out-Null
            Assert-Equal (Test-AdminOnlyDirectoryAcl -Path $admChild) $true "Inheriting child under protected admin-only parent must pass ancestor-aware Test-AdminOnlyDirectoryAcl"
            Assert-Equal (Test-AdminOnlyDirectoryAcl -Path $admChild -RequireDirectProtection) $false "-RequireDirectProtection must reject inheriting child"
            Assert-Equal (Assert-AdminOnlyStagingBase -CandidatePath $admChild -NoFallback) $admChild "Assert-AdminOnlyStagingBase must accept inheriting child under protected admin-only parent"

            $fbCustom = Join-Path $testRoot "adm_fb_parent\stage"
            $fbParent = Split-Path -Parent $fbCustom
            $fbRes = Assert-AdminOnlyStagingBase -CandidatePath $userTempDir -FallbackPath $fbCustom
            Assert-Equal $fbRes $fbCustom "Hardened parent+child fallback returned unexpected path"
            Assert-Equal (Test-AdminOnlyDirectoryAcl -Path $fbParent -RequireDirectProtection) $true "Fallback parent must have direct protection"
            Assert-Equal (Test-AdminOnlyDirectoryAcl -Path $fbCustom -RequireDirectProtection) $true "Fallback child must have direct protection"

            $fbParentSec = [System.IO.Directory]::GetAccessControl($fbParent, ([System.Security.AccessControl.AccessControlSections]::Owner -bor [System.Security.AccessControl.AccessControlSections]::Access))
            Assert-True $fbParentSec.AreAccessRulesProtected "Fallback parent must protect ACL inheritance"
            $fbParentUsers = @($fbParentSec.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]) | Where-Object { $_.IdentityReference.Value -eq 'S-1-5-32-545' })
            Assert-Equal $fbParentUsers.Count 1 "Fallback parent must grant exactly 1 BUILTIN\Users Traverse|ReadAttributes ACE"
            $fbParentBits = ([int64][int]$fbParentUsers[0].FileSystemRights) -band 0xFFFFFFFFL
            Assert-Equal $fbParentUsers[0].InheritanceFlags ([System.Security.AccessControl.InheritanceFlags]::None) "Fallback parent Users ACE must be InheritanceFlags::None"
            Assert-True (($fbParentBits -band [int64]0xA0L) -eq [int64]0xA0L) "Fallback parent Users ACE must include Traverse|ReadAttributes (0xA0)"
            Assert-Equal ($fbParentBits -band [int64]0x500F015FL) ([int64]0) "Fallback parent Users ACE must not grant ListDirectory, ReadPermissions, or write/delete rights"

            $fbChildSec = [System.IO.Directory]::GetAccessControl($fbCustom, ([System.Security.AccessControl.AccessControlSections]::Owner -bor [System.Security.AccessControl.AccessControlSections]::Access))
            Assert-True $fbChildSec.AreAccessRulesProtected "Fallback stage child must protect ACL inheritance"
            $fbChildNonAdmin = @($fbChildSec.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]) | Where-Object { $_.IdentityReference.Value -notin @('S-1-5-18', 'S-1-5-32-544') })
            Assert-Equal $fbChildNonAdmin.Count 0 "Fallback stage child must remain strictly SYSTEM + Administrators only"
        }

        $extractCheckDir = Join-Path $testRoot "extract_tree_check"
        [System.IO.Directory]::CreateDirectory($extractCheckDir) | Out-Null
        $cleanCfg = Join-Path $extractCheckDir "config.exe"
        [System.IO.File]::WriteAllText($cleanCfg, "MZ-clean")
        Assert-SafeExtractedTree -ExtractRoot $extractCheckDir

        Set-Content -LiteralPath $cleanCfg -Stream "evil" -Value "ads-payload"
        Assert-Throws { Assert-SafeExtractedTree -ExtractRoot $extractCheckDir } "alternate data stream" "config.exe with ADS must fail Assert-SafeExtractedTree"
        Remove-Item -LiteralPath $cleanCfg -Stream "evil"

        $evilSubTarget = Join-Path $testRoot "evil_sub_target"
        $evilSubJunc = Join-Path $extractCheckDir "sub_link"
        [System.IO.Directory]::CreateDirectory($evilSubTarget) | Out-Null
        $null = & cmd /c mklink /J "`"$evilSubJunc`"" "`"$evilSubTarget`""
        try {
            Assert-Throws { Assert-SafeExtractedTree -ExtractRoot $extractCheckDir } "ReparsePoint" "ReparsePoint inside extract root must fail"
        }
        finally {
            [System.IO.Directory]::Delete($evilSubJunc, $false)
        }

        $cabSrc = Join-Path $testRoot "cab_src"
        $cabDrvDir = Join-Path $cabSrc "driver\Win10\x64"
        [System.IO.Directory]::CreateDirectory($cabDrvDir) | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $cabSrc "config.exe"), "MZ-synth-config")
        [System.IO.File]::WriteAllText((Join-Path $cabSrc "aim_ll.exe"), "MZ-synth-aimll")
        [System.IO.File]::WriteAllText((Join-Path $cabSrc "aim_cli.exe"), "MZ-synth-aimcli")
        [System.IO.File]::WriteAllText((Join-Path $cabSrc "aimapi.dll"), "MZ-synth-aimapi")
        [System.IO.File]::WriteAllText((Join-Path $cabDrvDir "phdskmnt.sys"), "MZ-synth-sys")

        $ddfPath = Join-Path $testRoot "make_synth.ddf"
        $cabOutDir = Join-Path $testRoot "cab_out"
        $infOut = Join-Path $testRoot "setup.inf"
        $rptOut = Join-Path $testRoot "setup.rpt"
        [System.IO.Directory]::CreateDirectory($cabOutDir) | Out-Null
        $ddfContent = @"
.OPTION EXPLICIT
.Set CabinetNameTemplate=files.cab
.Set DiskDirectory1=$cabOutDir
.Set InfFileName=$infOut
.Set RptFileName=$rptOut
.Set CompressionType=MSZIP
.Set Cabinet=ON
.Set Compress=ON
"$(Join-Path $cabSrc 'config.exe')" "config.exe"
"$(Join-Path $cabSrc 'aim_ll.exe')" "aim_ll.exe"
"$(Join-Path $cabSrc 'aim_cli.exe')" "aim_cli.exe"
"$(Join-Path $cabSrc 'aimapi.dll')" "aimapi.dll"
.Set DestinationDir=driver\Win10\x64
"$(Join-Path $cabDrvDir 'phdskmnt.sys')" "phdskmnt.sys"
"@
        [System.IO.File]::WriteAllText($ddfPath, $ddfContent)
        $makecabExe = Join-Path $env:SystemRoot "System32\makecab.exe"
        Push-Location -LiteralPath $testRoot
        try {
            $mcOut = (& $makecabExe /F $ddfPath 2>&1 | Out-String)
        }
        finally {
            Pop-Location
        }
        Assert-Equal $LASTEXITCODE 0 "makecab.exe failed: $mcOut"
        $synthCab = Join-Path $cabOutDir "files.cab"
        Assert-True ([System.IO.File]::Exists($synthCab)) "files.cab missing after makecab"

        $synthZip = Join-Path $testRoot "synth_aim.zip"
        Add-Type -AssemblyName System.IO.Compression
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zipArch = [System.IO.Compression.ZipFile]::Open($synthZip, [System.IO.Compression.ZipArchiveMode]::Create)
        try {
            [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zipArch, $synthCab, "files.cab") | Out-Null
        }
        finally {
            $zipArch.Dispose()
        }
        $synthSha = (Get-FileSha256Hex -FilePath $synthZip).ToLowerInvariant()

        $extractChild = Invoke-ProvisionerDotSourcedChild @"
function Assert-AdminOnlyStagingBase { return '$testStageBase' }
function Test-AimAuthenticodeSubject { param([string]`$FilePath, [string]`$ExpectedCommonName) }
`$script:hashedPaths = New-Object System.Collections.Generic.List[string]
`$origHashFn = (Get-Item Function:\Get-FileSha256Hex).ScriptBlock
function Get-FileSha256Hex {
    param([Parameter(Mandatory=`$true)][string]`$FilePath)
    `$script:hashedPaths.Add(`$FilePath)
    return (& `$origHashFn -FilePath `$FilePath)
}

`$failedUnpinned = `$false
try {
    Expand-VerifiedAimPackage -InstallerPath '$synthZip' -ExpectedSha256 '$synthSha' | Out-Null
} catch {
    `$failedUnpinned = `$_.Exception.Message -match 'AIM_UNPINNED_INSTALLER'
}
if (-not `$failedUnpinned) { throw 'Expected AIM_UNPINNED_INSTALLER for non-pinned archive' }

`$zipHashes = @(`$script:hashedPaths | Where-Object { `$_.EndsWith('installer.zip') })
if (`$zipHashes.Count -ne 1 -or (-not `$zipHashes[0].StartsWith('$testStageBase', [System.StringComparison]::OrdinalIgnoreCase))) {
    throw "Expected single hash on staged installer.zip inside '$testStageBase', got: `$(`$script:hashedPaths -join '; ')"
}

`$unpWarnings = `$null
`$staged = Expand-VerifiedAimPackage -InstallerPath '$synthZip' -ExpectedSha256 '$synthSha' -AllowUnpinnedInstaller -WarningVariable unpWarnings 3>`$null
try {
    if (-not ((`$unpWarnings | Out-String) -match 'ALLOW_UNPINNED_INSTALLER')) { throw 'Expected ALLOW_UNPINNED_INSTALLER warning' }
    if (-not [System.IO.File]::Exists(`$staged.ConfigExe)) { throw 'Missing extracted ConfigExe' }
    `$sysPath = Join-Path `$staged.ExtractDir 'driver\Win10\x64\phdskmnt.sys'
    if (-not [System.IO.File]::Exists(`$sysPath)) { throw 'Missing extracted phdskmnt.sys' }
} finally {
    Remove-StagingDirsSafe -StagedPackage `$staged
}
if ([System.IO.Directory]::Exists(`$staged.StageDir) -or [System.IO.Directory]::Exists(`$staged.ExtractDir)) {
    throw 'Remove-StagingDirsSafe did not clean up staging dirs'
}

`$baseCat = Get-TrustedAimCatalog
`$baseDef = `$baseCat.releases[[string]`$baseCat.defaultVersion]
`$synthFilesMap = @{}
foreach (`$k in `$baseDef.installedFiles.Keys) { `$synthFilesMap[`$k] = `$baseDef.installedFiles[`$k] }
`$synthCat = ConvertTo-NormalizedTrustedAimCatalog -RawCatalog @{
    schemaVersion  = 1
    catalogVersion = 2
    defaultVersion = '20260420'
    releases       = @{
        '20260420' = @{
            url            = `$baseDef.url
            bytes          = `$baseDef.bytes
            archiveSha256  = `$baseDef.archiveSha256
            installedFiles = `$synthFilesMap
        }
        '20260501' = @{
            url            = 'https://downloads.sourceforge.net/project/aim-toolkit/20260501/AIMtk.zip'
            bytes          = 123456
            archiveSha256  = '$synthSha'
            installedFiles = `$synthFilesMap
        }
    }
}
`$stagedPin = Expand-VerifiedAimPackage -InstallerPath '$synthZip' -ExpectedSha256 '$synthSha' -Catalog `$synthCat
try {
    if (`$stagedPin.ArchiveSha256 -ne '$synthSha'.ToUpperInvariant()) { throw 'ArchiveSha256 mismatch on pinned pass' }
    if (-not `$stagedPin.IsPinned -or `$stagedPin.MatchedRelease.version -ne '20260501') { throw 'Expected MatchedRelease 20260501' }
} finally {
    Remove-StagingDirsSafe -StagedPackage `$stagedPin
}
Write-Output 'SYNTH_EXTRACT_OK'
"@
        Assert-Equal $extractChild.ExitCode 0 "Synthetic extraction child failed: $($extractChild.Output)"
        Assert-True ($extractChild.Output -match 'SYNTH_EXTRACT_OK') "Expected SYNTH_EXTRACT_OK"
    }

    Assert-Test "3. Canonical manifest digest & HKCU TrustedAimDigests CRUD (TrustSource enum, Files subkey, Remove)" {
        $aimFakeDir = Join-Path $testRoot "fake_aim_manifest"
        $drvDir = Join-Path $testRoot "fake_drivers_manifest"
        [System.IO.Directory]::CreateDirectory($aimFakeDir) | Out-Null
        [System.IO.Directory]::CreateDirectory($drvDir) | Out-Null
        $drvFile = Join-Path $drvDir "phdskmnt.sys"

        foreach ($fName in @('aim_ll.exe', 'aim_cli.exe', 'aimapi.dll', 'RamDiskUI.exe', 'RamDyn.exe', 'config.exe')) {
            [System.IO.File]::WriteAllText((Join-Path $aimFakeDir $fName), "payload-$fName")
        }
        [System.IO.File]::WriteAllText($drvFile, "payload-phdskmnt")

        $snap = Get-InstalledAimBinarySnapshot -AimInstallDir $aimFakeDir -DriverPath $drvFile
        Assert-Equal $snap.Files.Count 7 "Expected 6 AIM binaries + driver:phdskmnt.sys"
        Assert-True ($snap.Files.ContainsKey('ramdiskui.exe')) "Entry key must be lowercased"
        Assert-True ($snap.Files.ContainsKey('driver:phdskmnt.sys')) "Entry key must include driver:phdskmnt.sys"
        Assert-True ($snap.ManifestSha256 -match '^[0-9A-F]{64}$') "ManifestSha256 must be uppercase 64-hex"

        $keysSorted = [string[]]@($snap.Files.Keys)
        [System.Array]::Sort($keysSorted, [System.StringComparer]::Ordinal)
        $canonStr = (($keysSorted | ForEach-Object { "$_=$($snap.Files[$_])" }) -join "`n")
        $canonBytes = ([System.Text.UTF8Encoding]::new($false)).GetBytes($canonStr)
        $shaObj = [System.Security.Cryptography.SHA256]::Create()
        try {
            $expectedMan = ([System.BitConverter]::ToString($shaObj.ComputeHash($canonBytes)) -replace '-', '').ToUpperInvariant()
        }
        finally { $shaObj.Dispose() }
        Assert-Equal $snap.ManifestSha256 $expectedMan "Canonical ManifestSha256 must match exact LF-joined Ordinal SHA-256"

        $hkcuTrustBase = "Software\CachedRamBuildTest_" + [Guid]::NewGuid().ToString("N")
        $hkcuTrustSub = "$hkcuTrustBase\TrustedAimDigests"
        $lowerArchSha = "abcd" * 16
        try {
            Assert-Throws {
                Write-TrustedAimDigests -Snapshot $snap -DisplayVersion '20260420' -TrustSource 'local-install' -InstallerSha256 $lowerArchSha -RegistryHive CurrentUser -RegistrySubKey $hkcuTrustSub
            } "" "Invalid TrustSource outside 3-value enum must throw"

            Write-TrustedAimDigests -Snapshot $snap -DisplayVersion '20260420' -TrustSource 'pinned-install' -InstallerSha256 $lowerArchSha -RegistryHive CurrentUser -RegistrySubKey $hkcuTrustSub
            $rec1 = Read-TrustedAimDigests -RegistryHive CurrentUser -RegistrySubKey $hkcuTrustSub
            Assert-True ($null -ne $rec1) "Read-TrustedAimDigests returned null"
            Assert-Equal $rec1.SchemaVersion 1 "SchemaVersion must be 1"
            Assert-Equal $rec1.DisplayVersion '20260420' "DisplayVersion mismatch"
            Assert-Equal $rec1.TrustSource 'pinned-install' "TrustSource mismatch"
            Assert-Equal $rec1.InstallerSha256 $lowerArchSha.ToUpperInvariant() "InstallerSha256 must be normalized uppercase"
            Assert-Equal $rec1.ManifestSha256 $snap.ManifestSha256 "Recorded ManifestSha256 mismatch"
            Assert-Equal $rec1.Files.Count 7 "Files subkey count mismatch"

            $extraDll = Join-Path $aimFakeDir "extra_plugin.dll"
            [System.IO.File]::WriteAllText($extraDll, "extra")
            $snapExtra = Get-InstalledAimBinarySnapshot -AimInstallDir $aimFakeDir -DriverPath $drvFile
            Write-TrustedAimDigests -Snapshot $snapExtra -DisplayVersion '20260501' -TrustSource 'unpinned-install' -InstallerSha256 $lowerArchSha -RegistryHive CurrentUser -RegistrySubKey $hkcuTrustSub
            $rec2 = Read-TrustedAimDigests -RegistryHive CurrentUser -RegistrySubKey $hkcuTrustSub
            Assert-Equal $rec2.TrustSource 'unpinned-install' "TrustSource unpinned-install"
            Assert-True ($rec2.Files.ContainsKey('extra_plugin.dll')) "extra_plugin.dll must be recorded"

            Remove-Item -LiteralPath $extraDll -Force
            Write-TrustedAimDigests -Snapshot $snap -DisplayVersion '20260420' -TrustSource 'refreshed' -InstallerSha256 $lowerArchSha -RegistryHive CurrentUser -RegistrySubKey $hkcuTrustSub
            $rec3 = Read-TrustedAimDigests -RegistryHive CurrentUser -RegistrySubKey $hkcuTrustSub
            Assert-Equal $rec3.TrustSource 'refreshed' "TrustSource refreshed"
            Assert-Equal $rec3.InstallerSha256 '' "InstallerSha256 must be empty on refreshed"
            Assert-True (-not $rec3.Files.ContainsKey('extra_plugin.dll')) "Stale extra_plugin.dll must be purged on rewrite"

            Remove-TrustedAimDigests -RegistryHive CurrentUser -RegistrySubKey $hkcuTrustSub
            Assert-Equal (Read-TrustedAimDigests -RegistryHive CurrentUser -RegistrySubKey $hkcuTrustSub) $null "Remove-TrustedAimDigests must delete subkey tree"
        }
        finally {
            try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($hkcuTrustBase, $false) } catch {}
        }
    }

    Assert-Test "4. Assert-InstalledAimTrusted (verified, unrecorded, drifted add/mod/del, digest mismatch, refresh, unbypassable signature_invalid)" {
        $aimInstDir = Join-Path $testRoot "fake_aim_trust"
        $drvInstDir = Join-Path $testRoot "fake_drivers_trust"
        [System.IO.Directory]::CreateDirectory($aimInstDir) | Out-Null
        [System.IO.Directory]::CreateDirectory($drvInstDir) | Out-Null
        $drvInstFile = Join-Path $drvInstDir "phdskmnt.sys"

        foreach ($fName in @('aim_ll.exe', 'aim_cli.exe', 'aimapi.dll', 'RamDiskUI.exe', 'RamDyn.exe', 'config.exe')) {
            [System.IO.File]::WriteAllText((Join-Path $aimInstDir $fName), "signed-or-core-$fName")
        }
        [System.IO.File]::WriteAllText($drvInstFile, "signed-driver")

        Assert-Throws {
            Assert-InstalledAimTrusted -AimInstallDir $aimInstDir -DriverPath $drvInstFile -SkipServiceCheck -RefreshTrustedAimHashes -ExpectedInstalledDigest ("0" * 64)
        } "Authenticode" "Real Assert-InstalledAimTrusted must fail closed on unsigned signed-binaries even with -RefreshTrustedAimHashes"

        $hkcuTrust2 = "Software\CachedRamBuildTest_" + [Guid]::NewGuid().ToString("N")
        $hkcuTrustSub2 = "$hkcuTrust2\TrustedAimDigests"
        $hkcuUninstSub2 = "$hkcuTrust2\UninstallAim"
        try {
            $uninstKey = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($hkcuUninstSub2, $true)
            $uninstKey.SetValue('DisplayVersion', '20260420', [Microsoft.Win32.RegistryValueKind]::String)
            $uninstKey.Close()

            $trustRes = Invoke-ProvisionerDotSourcedChild @"
`$script:failSigFor = ''
function Test-AimAuthenticodeSubject {
    param([string]`$FilePath, [string]`$ExpectedCommonName)
    if (`$script:failSigFor -and `$FilePath -like "*`$script:failSigFor*") {
        throw "Authenticode signature verification failed for '`$FilePath' (Status=NotSigned)."
    }
}
`$aimDir = '$aimInstDir'
`$drvFile = '$drvInstFile'
`$hive = [Microsoft.Win32.RegistryHive]::CurrentUser
`$subKey = '$hkcuTrustSub2'
`$uninstKey = '$hkcuUninstSub2'

`$threwUnrec = `$false
try {
    Assert-InstalledAimTrusted -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$subKey -UninstallSubKey `$uninstKey -SkipServiceCheck
} catch { `$threwUnrec = `$_.Exception.Message -match 'AIM_TRUST_UNRECORDED' }
if (-not `$threwUnrec) { throw 'Expected AIM_TRUST_UNRECORDED' }

`$snap0 = Get-InstalledAimBinarySnapshot -AimInstallDir `$aimDir -DriverPath `$drvFile
`$threwMismatch = `$false
try {
    Assert-InstalledAimTrusted -RefreshTrustedAimHashes -ExpectedInstalledDigest ('F' * 64) -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$subKey -UninstallSubKey `$uninstKey -SkipServiceCheck
} catch { `$threwMismatch = `$_.Exception.Message -match 'AIM_TRUST_DIGEST_MISMATCH' }
if (-not `$threwMismatch) { throw 'Expected AIM_TRUST_DIGEST_MISMATCH' }

Assert-InstalledAimTrusted -RefreshTrustedAimHashes -ExpectedInstalledDigest `$snap0.ManifestSha256 -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$subKey -UninstallSubKey `$uninstKey -SkipServiceCheck
`$rec = Read-TrustedAimDigests -RegistryHive `$hive -RegistrySubKey `$subKey
if (`$null -eq `$rec -or `$rec.TrustSource -ne 'refreshed' -or `$rec.DisplayVersion -ne '20260420' -or `$rec.InstallerSha256 -ne '') {
    throw 'Refresh did not write expected HKCU TrustedAimDigests record'
}

Assert-InstalledAimTrusted -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$subKey -UninstallSubKey `$uninstKey -SkipServiceCheck

[System.IO.File]::WriteAllText((Join-Path `$aimDir 'RamDyn.exe'), 'modified-ramdyn')
`$threwMod = `$false
try {
    Assert-InstalledAimTrusted -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$subKey -UninstallSubKey `$uninstKey -SkipServiceCheck
} catch { `$threwMod = `$_.Exception.Message -match 'AIM_TRUST_DRIFTED.*modified:ramdyn\.exe' }
if (-not `$threwMod) { throw 'Expected AIM_TRUST_DRIFTED for modified RamDyn.exe' }

`$evilDll = Join-Path `$aimDir 'evil.dll'
[System.IO.File]::WriteAllText(`$evilDll, 'planted-dll')
`$threwAdd = `$false
try {
    Assert-InstalledAimTrusted -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$subKey -UninstallSubKey `$uninstKey -SkipServiceCheck
} catch { `$threwAdd = `$_.Exception.Message -match 'AIM_TRUST_DRIFTED.*added:evil\.dll' }
if (-not `$threwAdd) { throw 'Expected AIM_TRUST_DRIFTED for added evil.dll' }
Remove-Item -LiteralPath `$evilDll -Force

`$extraExe = Join-Path `$aimDir 'AIMtk-Dlg.exe'
[System.IO.File]::WriteAllText(`$extraExe, 'dlg')
`$snapWithExtra = Get-InstalledAimBinarySnapshot -AimInstallDir `$aimDir -DriverPath `$drvFile
Assert-InstalledAimTrusted -RefreshTrustedAimHashes -ExpectedInstalledDigest `$snapWithExtra.ManifestSha256 -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$subKey -UninstallSubKey `$uninstKey -SkipServiceCheck
Remove-Item -LiteralPath `$extraExe -Force
`$threwRem = `$false
try {
    Assert-InstalledAimTrusted -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$subKey -UninstallSubKey `$uninstKey -SkipServiceCheck
} catch { `$threwRem = `$_.Exception.Message -match 'AIM_TRUST_DRIFTED.*removed:aimtk-dlg\.exe' }
if (-not `$threwRem) { throw 'Expected AIM_TRUST_DRIFTED for removed aimtk-dlg.exe' }

`$snapNow = Get-InstalledAimBinarySnapshot -AimInstallDir `$aimDir -DriverPath `$drvFile
`$script:failSigFor = 'aim_ll.exe'
`$threwSig = `$false
try {
    Assert-InstalledAimTrusted -RefreshTrustedAimHashes -ExpectedInstalledDigest `$snapNow.ManifestSha256 -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$subKey -UninstallSubKey `$uninstKey -SkipServiceCheck
} catch { `$threwSig = `$_.Exception.Message -match 'Authenticode signature verification failed' }
if (-not `$threwSig) { throw 'signature_invalid must NEVER be bypassable with -RefreshTrustedAimHashes' }

Write-Output 'ASSERT_TRUST_MATRIX_OK'
"@
            Assert-Equal $trustRes.ExitCode 0 "Assert-InstalledAimTrusted child failed: $($trustRes.Output)"
            Assert-True ($trustRes.Output -match 'ASSERT_TRUST_MATRIX_OK') "Expected ASSERT_TRUST_MATRIX_OK"
        }
        finally {
            try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($hkcuTrust2, $false) } catch {}
        }
    }

    Assert-Test "5. Test-AimLlSigned signed-only escape hatch (Unmount / ApplyInPlaceSettings -SetDefenderExclusion / UninstallDriver:false under unsigned drift)" {
        $aimEscDir = Join-Path $testRoot "fake_aim_escape"
        $drvEscDir = Join-Path $testRoot "fake_drivers_escape"
        [System.IO.Directory]::CreateDirectory($aimEscDir) | Out-Null
        [System.IO.Directory]::CreateDirectory($drvEscDir) | Out-Null
        $drvEscFile = Join-Path $drvEscDir "phdskmnt.sys"

        foreach ($fName in @('aim_ll.exe', 'aim_cli.exe', 'aimapi.dll', 'RamDiskUI.exe', 'RamDyn.exe', 'config.exe')) {
            [System.IO.File]::WriteAllText((Join-Path $aimEscDir $fName), "orig-$fName")
        }
        [System.IO.File]::WriteAllText($drvEscFile, "orig-driver")

        $testEscDrive = @(Get-FreeTestDriveLetters -Count 1)[0]
        $escChild = Invoke-WithProvisionerMutexTestLock {
            Invoke-ProvisionerDotSourcedChild @"
`$script:failSigFor = ''
function Test-AimAuthenticodeSubject {
    param([string]`$FilePath, [string]`$ExpectedCommonName)
    if (`$script:failSigFor -and `$FilePath -like "*`$script:failSigFor*") {
        throw "Authenticode signature verification failed for '`$FilePath' (Status=NotSigned)."
    }
}
`$aimDir = '$aimEscDir'
`$drvFile = '$drvEscFile'
`$script:DefaultAimInstallDir = `$aimDir

[System.IO.File]::WriteAllText((Join-Path `$aimDir 'RamDyn.exe'), 'drifted-unsigned-ramdyn')
Test-AimLlSigned -AimInstallDir `$aimDir -DriverPath `$drvFile -SkipServiceCheck

`$origTestAimLlSigned = (Get-Item Function:\Test-AimLlSigned).ScriptBlock
`$script:signedCalls = 0
function Test-AimLlSigned { `$script:signedCalls++ }
function Assert-InstalledAimTrusted { throw 'TRUST_SHOULD_NOT_BE_CALLED_FOR_SIGNED_ONLY' }
function Invoke-NativeProcess { param([string]`$FilePath, [string[]]`$Arguments, [int]`$TimeoutMs) return [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = '' } }
function Test-ActiveAimVolume { param([string]`$DriveLetter) return `$true }
function Set-DefenderPathExclusion { param([string]`$DriveLetter, [switch]`$Enable, [switch]`$NonFatal, [switch]`$AllowRegisteredAim) return `$true }
function Get-OtherAimDisks { param([string]`$ExcludeDriveLetter) return @() }
function Invoke-CleanupEmptyAimServices { param([string]`$ScExe) }
function Get-TargetRamDynProcessIds { param([string]`$DriveLetter) return @() }
function Test-ManagedAimDriveRegistry { param([string]`$DriveLetter, `$RegistryHive=`$null, [string]`$RegistrySubKey='') return `$false }
`$script:removedBootHooks = New-Object System.Collections.Generic.List[string]
function Remove-CrbVolumeBootHook { param([string]`$DriveLetter, `$RegistryHive=`$null, [string]`$RegistrySubKey='', [string]`$BootDir='') `$script:removedBootHooks.Add(`$DriveLetter) }
function Remove-AimDriveRegistryKeys { param([string]`$DriveLetter, `$RegistryHive=`$null, [string]`$RegistrySubKey='') return @() }

`$Action = 'ApplyInPlaceSettings'
`$DriveLetter = '$testEscDrive'
`$UserSid = 'S-1-5-21-1-2-3'
`$SetDefenderExclusion = 1
if ((Invoke-ProvisionerMain -BoundParams @{ SetDefenderExclusion = 1 }) -ne 0) { throw 'ApplyInPlaceSettings -SetDefenderExclusion failed under unsigned drift' }

`$Action = 'Unmount'
`$OldDriveLetter = ''
if ((Invoke-ProvisionerMain -BoundParams @{}) -ne 0) { throw 'Unmount failed under unsigned drift' }

`$Action = 'UninstallAll'
`$DriveLetter = ''
`$OldDriveLetter = '$testEscDrive'
`$UninstallDriver = `$false
if ((Invoke-ProvisionerMain -BoundParams @{ UninstallDriver = `$false }) -ne 0) { throw 'UninstallAll -UninstallDriver:false failed under unsigned drift' }
if (`$script:signedCalls -lt 3) { throw "Expected Test-AimLlSigned to run on all 3 signed-only actions (got `$script:signedCalls)" }
if (`$script:removedBootHooks -notcontains '$testEscDrive') { throw 'Unmount/UninstallAll must invoke Remove-CrbVolumeBootHook' }

Set-Item -Path Function:\Test-AimLlSigned -Value `$origTestAimLlSigned
`$script:failSigFor = 'aim_ll.exe'
`$threwAimLl = `$false
try {
    Test-AimLlSigned -AimInstallDir `$aimDir -DriverPath `$drvFile -SkipServiceCheck
} catch { `$threwAimLl = `$_.Exception.Message -match 'Authenticode signature verification failed' }
if (-not `$threwAimLl) { throw 'Test-AimLlSigned must fail closed when aim_ll.exe fails Authenticode' }

Write-Output 'SIGNED_ONLY_ESCAPE_OK'
"@
        }
        Assert-Equal $escChild.ExitCode 0 "Signed-only escape hatch child failed: $($escChild.Output)"
        Assert-True ($escChild.Output -match 'SIGNED_ONLY_ESCAPE_OK') "Expected SIGNED_ONLY_ESCAPE_OK"
    }

    Assert-Test "6. Multi-version catalog auto-seed (matched version/sha), post-install matched check, -CleanReinstall & staged teardown" {
        $cat6 = Get-TrustedAimCatalog
        $defCatRel = $cat6.releases[[string]$cat6.defaultVersion]
        Assert-Equal $defCatRel.installedFiles.Count 10 "Default release installedFiles must have 10 entries"
        Assert-True ($defCatRel.manifestSha256 -match '^[0-9A-F]{64}$') "manifestSha256 must be uppercase 64-hex"
        Assert-Equal $defCatRel.manifestSha256 (Get-CanonicalAimManifestSha256 -Files $defCatRel.installedFiles) "manifestSha256 must match canonical digest"

        $normCat = ConvertTo-NormalizedTrustedAimCatalog -RawCatalog @{
            schemaVersion  = 1
            catalogVersion = 3
            defaultVersion = '20260420'
            releases       = @{
                '20260420' = @{
                    url            = 'https://downloads.sourceforge.net/project/aim-toolkit/20260420/AIMtk.zip'
                    bytes          = 100
                    archiveSha256  = ('ab' * 32)
                    installedFiles = @{
                        'AIM_LL.EXE'          = ('cd' * 32)
                        'aim_cli.exe'         = ('ef' * 32)
                        'aimapi.dll'          = ('11' * 32)
                        'config.exe'          = ('22' * 32)
                        'RamDiskUI.exe'       = ('33' * 32)
                        'RamDyn.exe'          = ('44' * 32)
                        'driver:phdskmnt.sys' = ('55' * 32)
                    }
                }
            }
        }
        Assert-Equal $normCat.releases['20260420'].archiveSha256 (('AB' * 32)) "archiveSha256 must normalize uppercase in AimTrust"
        Assert-True ($normCat.releases['20260420'].installedFiles.ContainsKey('aim_ll.exe')) "installedFiles keys must normalize lowercase"
        Assert-Equal $normCat.releases['20260420'].installedFiles['aim_ll.exe'] (('CD' * 32)) "installedFiles values must normalize uppercase"

        Assert-Throws { ConvertTo-NormalizedTrustedAimCatalog -RawCatalog @{ schemaVersion = 2; catalogVersion = 1; defaultVersion = '20260420'; releases = @{} } } "schemaVersion" "Must reject schemaVersion != 1"
        Assert-Throws { ConvertTo-NormalizedTrustedAimCatalog -RawCatalog @{ schemaVersion = 1; catalogVersion = 1; defaultVersion = '20260420'; releases = @{ '20260420' = @{ url = 'https://evil.com/x.zip'; bytes = 1; archiveSha256 = ('a'*64); installedFiles = @{} } } } } "sourceforge" "Must reject non-SourceForge URL"

        $dummyPkg = Join-Path $testRoot "clean_reinstall_dummy.zip"
        [System.IO.File]::WriteAllText($dummyPkg, "dummy-clean-pkg")
        $dummySha = (Get-FileSha256Hex -FilePath $dummyPkg).ToLowerInvariant()

        $rCrNoPath = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-CleanReinstall")
        Assert-Equal $rCrNoPath.ExitCode 1 "-CleanReinstall without -InstallerPath must fail"
        Assert-True ($rCrNoPath.Output -match '-InstallerPath and -ExpectedSha256 are required when -CleanReinstall') "Unexpected msg: $($rCrNoPath.Output)"

        $rCrUnmount = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Unmount", "-DriveLetter", "W", "-InstallerPath", $dummyPkg, "-ExpectedSha256", $dummySha, "-CleanReinstall")
        Assert-Equal $rCrUnmount.ExitCode 1 "-CleanReinstall on Unmount must fail"
        Assert-True ($rCrUnmount.Output -match '-CleanReinstall cannot be used with action') "Unexpected msg: $($rCrUnmount.Output)"

        $rCrDef = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "ApplyInPlaceSettings", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-SetDefenderExclusion", "1", "-InstallerPath", $dummyPkg, "-ExpectedSha256", $dummySha, "-CleanReinstall")
        Assert-Equal $rCrDef.ExitCode 1 "-CleanReinstall on ApplyInPlaceSettings must fail"

        $rMountInstNoClean = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-InstallerPath", $dummyPkg, "-ExpectedSha256", $dummySha)
        Assert-Equal $rMountInstNoClean.ExitCode 1 "-InstallerPath on Mount without -CleanReinstall must fail"
        Assert-True ($rMountInstNoClean.Output -match 'Mount/UninstallAll with -CleanReinstall') "Unexpected msg: $($rMountInstNoClean.Output)"

        $rCrWithRef = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-InstallerPath", $dummyPkg, "-ExpectedSha256", $dummySha, "-CleanReinstall", "-RefreshTrustedAimHashes", "-ExpectedInstalledDigest", ("a" * 64))
        Assert-Equal $rCrWithRef.ExitCode 1 "-CleanReinstall combined with -RefreshTrustedAimHashes must fail"

        $purgeRoot = Join-Path $testRoot "purge_root"
        $purgeSub = Join-Path $purgeRoot "sub"
        $outsideKeep = Join-Path $testRoot "outside_keep"
        [System.IO.Directory]::CreateDirectory($purgeSub) | Out-Null
        [System.IO.Directory]::CreateDirectory($outsideKeep) | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $purgeRoot "top.dll"), "evil-dll")
        $roF = Join-Path $purgeSub "ro.exe"
        [System.IO.File]::WriteAllText($roF, "ro")
        [System.IO.File]::SetAttributes($roF, [System.IO.FileAttributes]::ReadOnly)
        [System.IO.File]::WriteAllText((Join-Path $outsideKeep "sentinel.txt"), "keep")
        $childJunc = Join-Path $purgeRoot "junc_link"
        $null = & cmd /c mklink /J "`"$childJunc`"" "`"$outsideKeep`""
        Assert-Equal $LASTEXITCODE 0 "mklink /J failed"
        Clear-DirectoryContentsReparseSafe -Path $purgeRoot
        Assert-Equal ([System.IO.Directory]::GetFileSystemEntries($purgeRoot).Count) 0 "purge_root must be empty after Clear-DirectoryContentsReparseSafe"
        Assert-True ([System.IO.File]::Exists((Join-Path $outsideKeep "sentinel.txt"))) "Junction target sentinel must be preserved"

        $reparseRoot = Join-Path $testRoot "reparse_root"
        $null = & cmd /c mklink /J "`"$reparseRoot`"" "`"$outsideKeep`""
        try {
            Assert-Throws { Clear-DirectoryContentsReparseSafe -Path $reparseRoot } "ReparsePoint|reparse point" "Clear-DirectoryContentsReparseSafe must reject reparse-point root"
        }
        finally {
            [System.IO.Directory]::Delete($reparseRoot, $false)
        }

        $aimSeedDir = Join-Path $testRoot "fake_aim_autoseed"
        $drvSeedDir = Join-Path $testRoot "fake_drivers_autoseed"
        [System.IO.Directory]::CreateDirectory($aimSeedDir) | Out-Null
        [System.IO.Directory]::CreateDirectory($drvSeedDir) | Out-Null
        $drvSeedFile = Join-Path $drvSeedDir "phdskmnt.sys"
        foreach ($fName in @('aim_ll.exe', 'aim_cli.exe', 'aimapi.dll', 'RamDiskUI.exe', 'RamDyn.exe', 'config.exe')) {
            [System.IO.File]::WriteAllText((Join-Path $aimSeedDir $fName), "seed-$fName")
        }
        [System.IO.File]::WriteAllText($drvSeedFile, "seed-drv")

        $hkcuSeed = "Software\CachedRamBuildTest_" + [Guid]::NewGuid().ToString("N")
        try {
            $testFreeLtr = @(Get-FreeTestDriveLetters -Count 1)[0]
            $seedChild = Invoke-ProvisionerDotSourcedChild @"
function Test-AimAuthenticodeSubject { param([string]`$FilePath, [string]`$ExpectedCommonName) }
`$aimDir = '$aimSeedDir'
`$drvFile = '$drvSeedFile'
`$hive = [Microsoft.Win32.RegistryHive]::CurrentUser
`$trustSub = '$hkcuSeed\TrustedAimDigests'
`$uninstSub = '$hkcuSeed\Uninstall'
`$snap = Get-InstalledAimBinarySnapshot -AimInstallDir `$aimDir -DriverPath `$drvFile

`$otherFiles = @{}
foreach (`$k in `$snap.Files.Keys) { `$otherFiles[`$k] = ('1' * 64) }
`$synthMultiCat = ConvertTo-NormalizedTrustedAimCatalog -RawCatalog @{
    schemaVersion  = 1
    catalogVersion = 5
    defaultVersion = '20260701'
    releases       = @{
        '20260701' = @{
            url            = 'https://downloads.sourceforge.net/project/aim-toolkit/20260701/AIMtk.zip'
            bytes          = 999999
            archiveSha256  = ('A' * 64)
            installedFiles = `$otherFiles
        }
        '20260501' = @{
            url            = 'https://downloads.sourceforge.net/project/aim-toolkit/20260501/AIMtk.zip'
            bytes          = 888888
            archiveSha256  = ('B' * 64)
            installedFiles = `$snap.Files
        }
    }
}

`$null = Assert-InstalledAimTrusted -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$trustSub -UninstallSubKey `$uninstSub -Catalog `$synthMultiCat -SkipServiceCheck
`$rec = Read-TrustedAimDigests -RegistryHive `$hive -RegistrySubKey `$trustSub
if (`$null -eq `$rec -or `$rec.TrustSource -ne 'pinned-install' -or `$rec.ManifestSha256 -ne `$snap.ManifestSha256) {
    throw 'Auto-seed did not populate pinned-install HKCU trust record'
}
if (`$rec.DisplayVersion -ne '20260501' -or `$rec.InstallerSha256 -ne ('B' * 64)) {
    throw "Auto-seed must record matchedRelease.version ('20260501') and archiveSha256 ('B'*64), got DisplayVersion='`$(`$rec.DisplayVersion)' InstallerSha256='`$(`$rec.InstallerSha256)'"
}

Remove-TrustedAimDigests -RegistryHive `$hive -RegistrySubKey `$trustSub
[System.IO.File]::WriteAllText((Join-Path `$aimDir 'RamDyn.exe'), 'tampered')
`$threwBad = `$false
try {
    Assert-InstalledAimTrusted -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$trustSub -UninstallSubKey `$uninstSub -Catalog `$synthMultiCat -SkipServiceCheck
} catch { `$threwBad = `$_.Exception.Message -match 'AIM_TRUST_UNRECORDED' }
if (-not `$threwBad) { throw 'Mismatched unrecorded install must throw AIM_TRUST_UNRECORDED' }

`$stageExt = Join-Path '$testRoot' 'staged_teardown_ext'
`$seedBootDir = Join-Path '$testRoot' 'staged_teardown_boot'
[System.IO.Directory]::CreateDirectory(`$stageExt) | Out-Null
[System.IO.Directory]::CreateDirectory(`$seedBootDir) | Out-Null
[System.IO.File]::WriteAllText((Join-Path `$stageExt 'aim_ll.exe'), 'MZ-staged')
`$aimTkSub = '$hkcuSeed\AIM-tk'
Write-AimDriveRegistryKeys -DriveLetter 'R' -SizeGB 4 -Dynamic 1 -BlockSizeExp 17 -Label 'CRB' -RegistryHive `$hive -RegistrySubKey `$aimTkSub | Out-Null
Write-AimDriveRegistryKeys -DriveLetter 'S' -SizeGB 2 -Dynamic 1 -BlockSizeExp 17 -Label 'EXT' -RegistryHive `$hive -RegistrySubKey `$aimTkSub | Out-Null
`$bootR = Join-Path `$seedBootDir 'boot-R.cmd'
`$bootS = Join-Path `$seedBootDir 'boot-S.cmd'
[System.IO.File]::WriteAllText(`$bootR, '@echo off')
[System.IO.File]::WriteAllText(`$bootS, '@echo off')
`$akSeed = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$aimTkSub, `$true)
`$akSeed.SetValue('DriverVersion', '20251022', [Microsoft.Win32.RegistryValueKind]::String)
`$akSeed.SetValue('R_RunObject', `$bootR, [Microsoft.Win32.RegistryValueKind]::String)
`$akSeed.SetValue('S_RunObject', `$bootS, [Microsoft.Win32.RegistryValueKind]::String)
`$akSeed.Close()
`$fakePkg = [pscustomobject]@{ StageDir = `$stageExt; ExtractDir = `$stageExt }
if (-not (Get-Command Get-CimAimDisks).Parameters.ContainsKey('ExcludeDriveUpper')) { throw 'Get-CimAimDisks must declare -ExcludeDriveUpper' }
if (-not (Get-Command Get-RamDynProcessDisks).Parameters.ContainsKey('ExcludeDriveUpper')) { throw 'Get-RamDynProcessDisks must declare -ExcludeDriveUpper' }
`$script:nativeCalls = New-Object System.Collections.Generic.List[string]
function Invoke-NativeProcess {
    param([string]`$FilePath, [string[]]`$Arguments, [string]`$WorkingDirectory='', [int]`$TimeoutMs=0)
    `$script:nativeCalls.Add(`$FilePath)
    return [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
}
function Get-CimAimDisks { param([string]`$ExcludeDriveUpper='') return @() }
function Get-RamDynProcessDisks { param([string]`$ExcludeDriveUpper='') return @() }
function Get-Service { param([string]`$Name, [string]`$ErrorAction='') return `$null }

Invoke-StagedCleanAimTeardown -StagedPackage `$fakePkg -ScExe 'sc.exe' -PreserveExternalAimConfig -CleanupDriveLetter 'R' -AimInstallDir `$aimDir -RegistryHive `$hive -TrustedRegistrySubKey `$trustSub -AimRegistrySubKey `$aimTkSub -UninstallSubKey `$uninstSub -BootDir `$seedBootDir -DriverUnloadRetryDelayMs 0
foreach (`$cp in `$script:nativeCalls) {
    if (`$cp.StartsWith(`$aimDir, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Invoke-StagedCleanAimTeardown executed on-disk binary: `$cp"
    }
}
if (([System.IO.Directory]::GetFileSystemEntries(`$aimDir)).Count -ne 0) { throw 'AimInstallDir was not purged by staged teardown' }
if ([System.IO.File]::Exists(`$bootR)) { throw 'PreserveExternalAimConfig must remove boot-R.cmd for CleanupDriveLetter=R' }
if (-not [System.IO.File]::Exists(`$bootS)) { throw 'PreserveExternalAimConfig must preserve boot-S.cmd for external drive S' }
`$ak = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$aimTkSub, `$false)
if (`$null -eq `$ak -or `$null -ne `$ak.GetValue('R_DriveSize', `$null) -or `$null -eq `$ak.GetValue('S_DriveSize', `$null)) {
    throw 'PreserveExternalAimConfig did not preserve S_* while removing R_*'
}
if (`$ak.GetValue('S_RunObject', '') -ne `$bootS) {
    `$ak.Close()
    throw 'PreserveExternalAimConfig must preserve S_RunObject'
}
if (`$null -ne `$ak.GetValue('DriverVersion', `$null)) {
    `$ak.Close()
    throw 'PreserveExternalAimConfig must remove AIM-tk\DriverVersion so config.exe performs a clean reinstall'
}
`$ak.Close()
`$ukCheck = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$uninstSub, `$false)
if (`$null -ne `$ukCheck) {
    `$ukCheck.Close()
    throw 'PreserveExternalAimConfig must delete Uninstall\AIM-tk so config.exe performs a clean reinstall'
}

Invoke-StagedCleanAimTeardown -StagedPackage `$fakePkg -ScExe 'sc.exe' -AimInstallDir `$aimDir -RegistryHive `$hive -TrustedRegistrySubKey `$trustSub -AimRegistrySubKey `$aimTkSub -UninstallSubKey `$uninstSub -BootDir `$seedBootDir -DriverUnloadRetryDelayMs 0
`$ak2 = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$aimTkSub, `$false)
if (`$null -ne `$ak2) { `$ak2.Close(); throw 'Full clean teardown must remove AIM-tk key' }
if ([System.IO.File]::Exists(`$bootS)) { throw 'Full clean teardown must remove remaining boot-S.cmd' }

`$testFreeLtr = '$testFreeLtr'
function Get-CimInstance { param([string]`$ClassName='', [string]`$Filter='', [string]`$ErrorAction='') return @() }
`$script:dismountArgs = New-Object System.Collections.Generic.List[string]
function Invoke-NativeProcess {
    param([string]`$FilePath, [string[]]`$Arguments, [string]`$WorkingDirectory='', [int]`$TimeoutMs=0)
    `$script:nativeCalls.Add(`$FilePath)
    `$argStr = (`$Arguments -join ' ')
    if (`$argStr -eq '-l') {
        return [pscustomobject]@{ ExitCode = 0; StdOut = "Device number 000000`r`nDevice number 000001`r`n2 devices found.`r`n"; StdErr = '' }
    }
    if (`$argStr -eq '-l -u 000000') {
        return [pscustomobject]@{ ExitCode = 0; StdOut = "  Mounted at `${testFreeLtr}:\`r`n"; StdErr = '' }
    }
    if (`$argStr -eq '-l -u 000001') {
        return [pscustomobject]@{ ExitCode = 0; StdOut = "No volumes attached.`r`n"; StdErr = '' }
    }
    if (`$argStr -like '-d *') {
        `$script:dismountArgs.Add(`$argStr)
    }
    return [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
}
Invoke-StagedCleanAimTeardown -StagedPackage `$fakePkg -ScExe 'sc.exe' -PreserveExternalAimConfig -AimInstallDir `$aimDir -RegistryHive `$hive -TrustedRegistrySubKey `$trustSub -AimRegistrySubKey `$aimTkSub -UninstallSubKey `$uninstSub -BootDir `$seedBootDir
if (`$script:dismountArgs -notcontains "-d -m `${testFreeLtr}:") {
    throw ("Expected -d -m `${testFreeLtr}: in staged teardown dismount args, got: " + (`$script:dismountArgs -join ', '))
}
if (`$script:dismountArgs -notcontains '-d -u 000001') {
    throw ("Expected -d -u 000001 in staged teardown dismount args, got: " + (`$script:dismountArgs -join ', '))
}

`$script:callOrder = New-Object System.Collections.Generic.List[string]
`$script:sawStagedAimList = `$false
`$script:nativeCalls.Clear()
function Expand-VerifiedAimPackage {
    param([string]`$InstallerPath, [string]`$ExpectedSha256, [switch]`$AllowUnpinnedInstaller)
    `$script:callOrder.Add('Expand')
    return [pscustomobject]@{ StageDir = `$stageExt; ExtractDir = `$stageExt; ConfigExe = (Join-Path `$stageExt 'config.exe'); ArchiveSha256 = ('0' * 64) }
}
function Get-OtherAimDisks {
    param([string]`$ExcludeDriveLetter='', [string]`$AimListOutput=`$null)
    `$script:callOrder.Add('GetOther')
    if (`$null -ne `$AimListOutput) { `$script:sawStagedAimList = `$true }
    return @()
}
function Invoke-StagedCleanAimTeardown {
    param([pscustomobject]`$StagedPackage, [string]`$ScExe, [switch]`$Force, [bool]`$PreserveExternalAimConfig=`$false, [string]`$CleanupDriveLetter='')
    `$script:callOrder.Add('Teardown')
}
function Test-AimRebootRequired { param([bool]`$MountSucceeded=`$false) return `$false }
`$InstallerPath = `$stageExt
`$ExpectedSha256 = ('0' * 64)
`$AllowUnpinnedInstaller = `$false
`$CleanReinstall = `$true
`$ForceDismount = `$false
`$DriveLetter = ''
`$OldDriveLetter = 'R'
`$UninstallDriver = `$true
`$rcUninst = Invoke-AimActionUninstallAll -ScExe 'sc.exe' -BoundParams @{ UninstallDriver = `$true } -TestOnlyTrustSource
if (`$rcUninst -ne 0) { throw "Invoke-AimActionUninstallAll clean teardown returned `$rcUninst" }
if (`$script:callOrder.Count -lt 3 -or `$script:callOrder[0] -ne 'Expand' -or `$script:callOrder[1] -ne 'GetOther' -or `$script:callOrder[2] -ne 'Teardown') {
    throw ("Unexpected UninstallAll clean call order: " + (`$script:callOrder -join ' -> '))
}
if (-not `$script:sawStagedAimList) { throw 'Get-OtherAimDisks must receive -AimListOutput from staged aim_ll.exe' }
foreach (`$cp in `$script:nativeCalls) {
    if (`$cp.StartsWith(`$aimDir, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Invoke-AimActionUninstallAll clean teardown executed on-disk binary: `$cp"
    }
}
Write-Output 'CLEAN_REINSTALL_CONTRACT_OK'
"@
            Assert-Equal $seedChild.ExitCode 0 "Clean reinstall contract child failed: $($seedChild.Output)"
            Assert-True ($seedChild.Output -match 'CLEAN_REINSTALL_CONTRACT_OK') "Expected CLEAN_REINSTALL_CONTRACT_OK"

            $retryAndFlagsChild = Invoke-ProvisionerDotSourcedChild @"
`$hive = [Microsoft.Win32.RegistryHive]::CurrentUser
`$trustSub = '$hkcuSeed\TrustedAimDigests'
`$aimTkSub = '$hkcuSeed\AIM-tk'
`$uninstSub = '$hkcuSeed\Uninstall'
`$aimDir = '$aimSeedDir'
`$stageExt = Join-Path '$testRoot' 'staged_retry_ext'
[System.IO.Directory]::CreateDirectory(`$stageExt) | Out-Null
[System.IO.File]::WriteAllText((Join-Path `$stageExt 'aim_ll.exe'), 'MZ-staged-retry')
`$fakePkg = [pscustomobject]@{ StageDir = `$stageExt; ExtractDir = `$stageExt }
`$script:uninstCalls = 0
function Get-CimAimDisks { param([string]`$ExcludeDriveUpper='') return @() }
function Get-RamDynProcessDisks { param([string]`$ExcludeDriveUpper='') return @() }
function Get-Service {
    param([string]`$Name, [string]`$ErrorAction='')
    if (`$Name -eq 'phdskmnt') {
        return [pscustomobject]@{ Name = 'phdskmnt'; Status = [System.ServiceProcess.ServiceControllerStatus]::Stopped }
    }
    return `$null
}
function Invoke-NativeProcess {
    param([string]`$FilePath, [string[]]`$Arguments, [string]`$WorkingDirectory='', [int]`$TimeoutMs=0)
    if ((`$Arguments -join ' ') -eq '--uninstall') {
        `$script:uninstCalls++
        if (`$script:uninstCalls -eq 1) {
            return [pscustomobject]@{ ExitCode = 3; StdOut = '1 device(s) removed.'; StdErr = 'Access denied' }
        }
    }
    return [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
}
`$retryBootDir = Join-Path '$testRoot' 'staged_retry_boot'
[System.IO.Directory]::CreateDirectory(`$retryBootDir) | Out-Null
`$retryWarns = @()
Invoke-StagedCleanAimTeardown -StagedPackage `$fakePkg -ScExe 'sc.exe' -PreserveExternalAimConfig -AimInstallDir `$aimDir -RegistryHive `$hive -TrustedRegistrySubKey `$trustSub -AimRegistrySubKey `$aimTkSub -UninstallSubKey `$uninstSub -BootDir `$retryBootDir -DriverUnloadRetryDelayMs 0 -WarningVariable retryWarns 3>`$null
if (`$script:uninstCalls -ne 2) { throw "Expected 2 --uninstall calls on exit-3 retry, got `$script:uninstCalls" }
if (`$retryWarns.Count -ne 0) { throw "Expected zero warnings when --uninstall retry succeeds, got: `$(`$retryWarns -join '; ')" }

`$script:capturedCfgArgs = @()
function Invoke-NativeProcess {
    param([string]`$FilePath, [string[]]`$Arguments, [string]`$WorkingDirectory='', [int]`$TimeoutMs=0)
    if (`$FilePath -like '*config.exe') {
        `$script:capturedCfgArgs = @(`$Arguments)
    }
    return [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
}
function Test-InstalledAimAuthenticode {}
function Initialize-AimTkRdService {}
function Get-InstalledAimBinarySnapshot { return [pscustomobject]@{ Files = @{}; ManifestSha256 = ('0' * 64) } }
function Write-TrustedAimDigests { param(`$Snapshot, [string]`$DisplayVersion, [string]`$TrustSource, [string]`$InstallerSha256, `$RegistryHive, [string]`$RegistrySubKey) }
`$ukRecreate = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey(`$uninstSub, `$true)
`$ukRecreate.SetValue('DisplayVersion', '20260420', [Microsoft.Win32.RegistryValueKind]::String)
`$ukRecreate.Close()
`$cfgPkgDir = Join-Path '$testRoot' 'cfg_args_stage'
[System.IO.Directory]::CreateDirectory(`$cfgPkgDir) | Out-Null
`$cfgPkg = [pscustomobject]@{ StageDir = `$cfgPkgDir; ExtractDir = `$cfgPkgDir; ConfigExe = (Join-Path `$cfgPkgDir 'config.exe'); ArchiveSha256 = ('1' * 64) }
Invoke-VerifiedAimInstaller -StagedPackage `$cfgPkg -RegistryHive `$hive -TrustedRegistrySubKey `$trustSub -UninstallSubKey `$uninstSub
foreach (`$reqFlag in @('/fullsilent', '/ramdiskui:1', '/mountimg:1', '/shortcuts_desktop:0', '/menu_entries:0')) {
    if (`$script:capturedCfgArgs -notcontains `$reqFlag) {
        throw "Invoke-VerifiedAimInstaller missing required config.exe flag '`$reqFlag' (got: `$(`$script:capturedCfgArgs -join ' '))"
    }
}

`$matchedMockRel = [pscustomobject]@{
    version        = '20260501'
    archiveSha256  = ('C' * 64)
    installedFiles = @{ 'aim_ll.exe' = ('9' * 64) }
    manifestSha256 = ('8' * 64)
}
`$cfgPkgPinned = [pscustomobject]@{ StageDir = `$cfgPkgDir; ExtractDir = `$cfgPkgDir; ConfigExe = (Join-Path `$cfgPkgDir 'config.exe'); ArchiveSha256 = ('C' * 64); MatchedRelease = `$matchedMockRel }
[System.IO.Directory]::CreateDirectory(`$cfgPkgDir) | Out-Null
`$threwPostMis = `$false
try {
    Invoke-VerifiedAimInstaller -StagedPackage `$cfgPkgPinned -RegistryHive `$hive -TrustedRegistrySubKey `$trustSub -UninstallSubKey `$uninstSub
} catch { `$threwPostMis = `$_.Exception.Message -match 'AIM_PINNED_POST_INSTALL_MISMATCH' }
if (-not `$threwPostMis) { throw 'Expected AIM_PINNED_POST_INSTALL_MISMATCH when post-install snapshot mismatches matchedRelease' }
Write-Output 'RETRY_AND_FLAGS_OK'
"@
            Assert-Equal $retryAndFlagsChild.ExitCode 0 "Retry and component flags child failed: $($retryAndFlagsChild.Output)"
            Assert-True ($retryAndFlagsChild.Output -match 'RETRY_AND_FLAGS_OK') "Expected RETRY_AND_FLAGS_OK"
        }
        finally {
            try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($hkcuSeed, $false) } catch {}
        }
    }

    Assert-Test "7. Get-AimTrustInspection & Invoke-InspectAimTrust non-empty AimInstallDir regression (not_installed, unrecorded, verified, drifted, signature_invalid)" {
        $emptyInspDir = Join-Path $testRoot "insp_empty"
        [System.IO.Directory]::CreateDirectory($emptyInspDir) | Out-Null
        $resNotInst = Get-AimTrustInspection -AimInstallDir $emptyInspDir -SkipServiceCheck
        Assert-Equal $resNotInst.status 'not_installed' "Empty AimInstallDir must report not_installed"
        Assert-Equal $resNotInst.installedFiles.Count 0 "not_installed must have empty installedFiles"

        $aimInspDir = Join-Path $testRoot "insp_aim_dir"
        $drvInspDir = Join-Path $testRoot "insp_drv_dir"
        [System.IO.Directory]::CreateDirectory($aimInspDir) | Out-Null
        [System.IO.Directory]::CreateDirectory($drvInspDir) | Out-Null
        $drvInspFile = Join-Path $drvInspDir "phdskmnt.sys"
        foreach ($fName in @('aim_ll.exe', 'aim_cli.exe', 'aimapi.dll', 'RamDiskUI.exe', 'RamDyn.exe', 'config.exe')) {
            [System.IO.File]::WriteAllText((Join-Path $aimInspDir $fName), "insp-$fName")
        }
        [System.IO.File]::WriteAllText($drvInspFile, "insp-driver")

        $hkcuInspBase = "Software\CachedRamBuildTest_" + [Guid]::NewGuid().ToString("N")
        $hkcuInspTrust = "$hkcuInspBase\TrustedAimDigests"
        $hkcuInspUninst = "$hkcuInspBase\UninstallAim"
        try {
            $ukInsp = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($hkcuInspUninst, $true)
            $ukInsp.SetValue('DisplayVersion', '20260420', [Microsoft.Win32.RegistryValueKind]::String)
            $ukInsp.Close()

            $resUnmockedSig = Get-AimTrustInspection -AimInstallDir $aimInspDir -DriverPath $drvInspFile -RegistryHive CurrentUser -RegistrySubKey $hkcuInspTrust -UninstallSubKey $hkcuInspUninst -SkipServiceCheck
            Assert-Equal $resUnmockedSig.status 'signature_invalid' "Unmocked unsigned files must yield signature_invalid"
            Assert-True ($resUnmockedSig.signatureErrors.Count -gt 0) "Unmocked signature_invalid must populate signatureErrors"
            Assert-True ($resUnmockedSig.manifestSha256 -match '^[0-9A-F]{64}$') "Unmocked inspection must compute manifestSha256 cleanly (no -FileMap binding error)"
            Assert-Equal $resUnmockedSig.installedFiles.Count 7 "Expected 7 installedFiles entries"

            $inspCatPath = Join-Path $testRoot "insp_catalog.json"
            $inspChild = Invoke-ProvisionerDotSourcedChild @"
`$script:mockSigErr = `$null
function Test-AimAuthenticodeSignerNonThrowing {
    param([string]`$FilePath, [string]`$ExpectedCommonName)
    return `$script:mockSigErr
}
`$script:DefaultAimInstallDir = '$($aimInspDir.Replace("'", "''"))'
function Resolve-AimDriverPath { param([string]`$DriverPath = '') return '$($drvInspFile.Replace("'", "''"))' }
function Get-Service { param([string]`$Name, [string]`$ErrorAction='') return [pscustomobject]@{ Name = 'phdskmnt'; Status = 'Running' } }

`$aimDir = '$($aimInspDir.Replace("'", "''"))'
`$drvFile = '$($drvInspFile.Replace("'", "''"))'
`$hive = [Microsoft.Win32.RegistryHive]::CurrentUser
`$trustSub = '$hkcuInspTrust'
`$uninstSub = '$hkcuInspUninst'

`$rUnrec = Get-AimTrustInspection -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$trustSub -UninstallSubKey `$uninstSub -SkipServiceCheck
if (`$rUnrec.status -ne 'unrecorded' -or `$rUnrec.needsHklmSeed) {
    throw "Expected unrecorded with needsHklmSeed=false, got status=`$(`$rUnrec.status) seed=`$(`$rUnrec.needsHklmSeed)"
}

`$snapInsp = Get-InstalledAimBinarySnapshot -AimInstallDir `$aimDir -DriverPath `$drvFile
`$catPayload = [ordered]@{
    schemaVersion  = 1
    catalogVersion = 1
    defaultVersion = '20260420'
    releases       = [ordered]@{
        '20260420' = [ordered]@{
            url            = 'https://downloads.sourceforge.net/project/aim-toolkit/20260420/AIMtk.zip'
            bytes          = 12345
            archiveSha256  = ('A' * 64)
            installedFiles = `$snapInsp.Files
        }
    }
}
[System.IO.File]::WriteAllText('$($inspCatPath.Replace("'", "''"))', ((`$catPayload | ConvertTo-Json -Depth 6) + "`n"), [System.Text.UTF8Encoding]::new(`$false))

`$rPinnedUnrec = Get-AimTrustInspection -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$trustSub -UninstallSubKey `$uninstSub -CatalogPath '$($inspCatPath.Replace("'", "''"))' -SkipServiceCheck
if (`$rPinnedUnrec.status -ne 'verified' -or `$rPinnedUnrec.trustSource -ne 'pinned-unrecorded' -or (-not `$rPinnedUnrec.needsHklmSeed) -or (-not `$rPinnedUnrec.pinnedMatch)) {
    throw "Expected verified/pinned-unrecorded/needsHklmSeed=true, got: `$(`$rPinnedUnrec | ConvertTo-Json -Compress)"
}

Write-TrustedAimDigests -Snapshot `$snapInsp -DisplayVersion '20260420' -TrustSource 'pinned-install' -InstallerSha256 ('A' * 64) -RegistryHive `$hive -RegistrySubKey `$trustSub
`$rVerRec = Invoke-InspectAimTrust -CatalogPath '$($inspCatPath.Replace("'", "''"))' -RegistryHive `$hive -RegistrySubKey `$trustSub -AsJson
if (`$rVerRec.status -ne 'verified' -or `$rVerRec.needsHklmSeed -or `$rVerRec.trustSource -ne 'pinned-install' -or `$rVerRec.recordedVersion -ne '20260420') {
    throw "Expected recorded verified from Invoke-InspectAimTrust, got: `$(`$rVerRec | ConvertTo-Json -Compress)"
}

[System.IO.File]::WriteAllText((Join-Path `$aimDir 'RamDyn.exe'), 'insp-drifted-ramdyn')
`$rDrifted = Get-AimTrustInspection -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$trustSub -UninstallSubKey `$uninstSub -CatalogPath '$($inspCatPath.Replace("'", "''"))' -SkipServiceCheck
if (`$rDrifted.status -ne 'drifted' -or @(`$rDrifted.changedFiles | Where-Object { `$_.name -eq 'ramdyn.exe' -and `$_.kind -eq 'modified' }).Count -ne 1) {
    throw "Expected drifted with modified ramdyn.exe, got: `$(`$rDrifted | ConvertTo-Json -Compress)"
}

`$script:mockSigErr = 'Authenticode signature verification failed (mock).'
`$rMockSig = Get-AimTrustInspection -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$trustSub -UninstallSubKey `$uninstSub -CatalogPath '$($inspCatPath.Replace("'", "''"))' -SkipServiceCheck
if (`$rMockSig.status -ne 'signature_invalid' -or `$rMockSig.signatureErrors.Count -lt 1) {
    throw "Expected signature_invalid with signatureErrors, got: `$(`$rMockSig | ConvertTo-Json -Compress)"
}
Write-Output 'INSPECT_AIM_TRUST_ALL_OK'
"@
            Assert-Equal $inspChild.ExitCode 0 "Get-AimTrustInspection child failed: $($inspChild.Output)"
            Assert-True ($inspChild.Output -match 'INSPECT_AIM_TRUST_ALL_OK') "Expected INSPECT_AIM_TRUST_ALL_OK"
            $jsonLines = @($inspChild.Output -split "`r?`n" | Where-Object { $_ -match '^\{.*"status":"verified".*\}$' })
            Assert-Equal $jsonLines.Count 1 "Expected Invoke-InspectAimTrust -AsJson to emit verified JSON line"
        }
        finally {
            try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($hkcuInspBase, $false) } catch {}
        }
    }

    Invoke-RegisteredCrbTests -Salt 'ProvisionerTrustAndCatalog'
}
finally {
    Close-TestRunspaceSession -Session $script:cliRunspaceSess
    try { Set-Location -LiteralPath $origPsLoc } catch {}
    try { [System.Environment]::CurrentDirectory = $origEnvCwd } catch {}
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-CrbTestSuite -SuiteName "Provisioner Trust & Catalog"
