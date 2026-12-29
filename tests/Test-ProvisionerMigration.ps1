#Requires -Version 5.1
<#
.SYNOPSIS
    Provisioner migration, rebuild, clean-uninstall, driver-upgrade orchestration,
    and MoveDriveLetter contract tests.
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

function Reset-TestDirectoryAclTree {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootPath
    )
    if (-not [System.IO.Directory]::Exists($RootPath)) {
        return
    }
    $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
    $inh = ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)
    $meRule = New-Object System.Security.AccessControl.FileSystemAccessRule(
        $me,
        [System.Security.AccessControl.FileSystemRights]::FullControl,
        $inh,
        [System.Security.AccessControl.PropagationFlags]::None,
        [System.Security.AccessControl.AccessControlType]::Allow
    )
    $stack = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($RootPath)
    while ($stack.Count -gt 0) {
        $cur = $stack.Pop()
        try {
            $attrs = [System.IO.File]::GetAttributes($cur)
            if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                continue
            }
            $sec = [System.IO.Directory]::GetAccessControl($cur, [System.Security.AccessControl.AccessControlSections]::Access)
            $sec.SetAccessRuleProtection($false, $false)
            foreach ($r in @($sec.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]))) {
                [void]$sec.RemoveAccessRule($r)
            }
            $sec.AddAccessRule($meRule)
            [System.IO.Directory]::SetAccessControl($cur, $sec)
            foreach ($sub in [System.IO.Directory]::GetDirectories($cur)) {
                $stack.Push($sub)
            }
        }
        catch {}
    }
}

function Reset-TestSubstBackingDir {
    param(
        [Parameter(Mandatory = $true)]
        [string]$BackingPath
    )
    if ([System.IO.Directory]::Exists($BackingPath)) {
        $entries = [System.IO.Directory]::GetFileSystemEntries($BackingPath)
        $isProt = ([System.IO.Directory]::GetAccessControl($BackingPath, [System.Security.AccessControl.AccessControlSections]::Access)).AreAccessRulesProtected
        if ($entries.Count -eq 0 -and (-not $isProt)) {
            return
        }
        Reset-TestDirectoryAclTree -RootPath $BackingPath
        Get-ChildItem -LiteralPath $BackingPath -Force -ErrorAction SilentlyContinue | ForEach-Object {
            Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    else {
        [void][System.IO.Directory]::CreateDirectory($BackingPath)
    }
}

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_prov_mig_" + [Guid]::NewGuid().ToString("N"))
$testStageBase = Join-Path $testRoot "test_stage_base"
$fixedTempBase = if (-not [string]::IsNullOrWhiteSpace($env:CRB_TEST_FIXED_TEMP_DIR)) {
    $env:CRB_TEST_FIXED_TEMP_DIR.Trim()
}
elseif (-not [string]::IsNullOrWhiteSpace($env:AGY_TEST_FIXED_TEMP_DIR)) {
    $env:AGY_TEST_FIXED_TEMP_DIR.Trim()
}
else {
    [System.IO.Path]::GetTempPath()
}
$fixedTempBase = [System.IO.Path]::GetFullPath($fixedTempBase)
$fixedTestRoot = Join-Path $fixedTempBase ("crb_test_prov_mig_fixed_" + [Guid]::NewGuid().ToString("N"))
[System.IO.Directory]::CreateDirectory($testRoot) | Out-Null
[System.IO.Directory]::CreateDirectory($testStageBase) | Out-Null
[System.IO.Directory]::CreateDirectory($fixedTestRoot) | Out-Null
$script:substBacking = Join-Path $testRoot "subst_occ"
[System.IO.Directory]::CreateDirectory($script:substBacking) | Out-Null
$script:substDrive = ''
$script:substMapped = $false
$script:cliRunspaceSess = $null
$origPsLoc = (Get-Location).ProviderPath
$origEnvCwd = [System.Environment]::CurrentDirectory

. $provPath -TestOnlyTrustSource

try {
    $script:cliRunspaceSess = New-TestRunspaceSession
    $script:substDrive = New-TestSubstDrive -BackingPath $script:substBacking
    $script:substMapped = $true

    Assert-Test "1. M5 reconciled provisioner guards (-UpdateOnly, Rebuild pre-dismount, UninstallAll)" {
        $substDrive = $script:substDrive
        Reset-TestSubstBackingDir -BackingPath $script:substBacking
        try {
            $dummyZip = Join-Path $testRoot "dummy_aim.zip"
            [System.IO.File]::WriteAllText($dummyZip, "not-a-real-aim-zip")

            Invoke-WithProvisionerMutexTestLock {
                $rNonInstall = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Mount", "-DriveLetter", $substDrive, "-UpdateOnly")
                Assert-Equal $rNonInstall.ExitCode 1 "-UpdateOnly with -Action Mount must fail"
                Assert-True ($rNonInstall.Output -match '-UpdateOnly can only be used with -Action Install') "Unexpected -UpdateOnly non-Install msg: $($rNonInstall.Output)"

                $rNoInstaller = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Install", "-DriveLetter", $substDrive, "-UpdateOnly")
                Assert-Equal $rNoInstaller.ExitCode 1 "-UpdateOnly without -InstallerPath must fail"
                Assert-True ($rNoInstaller.Output -match '-InstallerPath and -ExpectedSha256 are required when -UpdateOnly') "Unexpected -UpdateOnly missing installer msg: $($rNoInstaller.Output)"

                $rUpdateNoDrive = Invoke-ProvisionerDotSourcedChild @"
function Assert-AdminOnlyStagingBase { return '$testStageBase' }
`$Action = 'Install'
`$DriveLetter = ''
`$UpdateOnly = `$true
`$InstallerPath = '$dummyZip'
`$ExpectedSha256 = '$('0' * 64)'
try {
    Invoke-ProvisionerMain -BoundParams @{ UpdateOnly = `$true } | Out-Null
    throw 'Expected SHA-256 mismatch'
} catch {
    if (`$_.Exception.Message -notmatch 'SHA-256 mismatch') { throw "Unexpected error: `$(`$_.Exception.Message)" }
}
Write-Output 'UPDATE_NO_DRIVE_OK'
"@
                Assert-Equal $rUpdateNoDrive.ExitCode 0 "UpdateOnly without -DriveLetter failed: $($rUpdateNoDrive.Output)"
                Assert-True ($rUpdateNoDrive.Output -match 'UPDATE_NO_DRIVE_OK') "Expected UPDATE_NO_DRIVE_OK"

                $rFreshOcc = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Install", "-DriveLetter", $substDrive, "-UserSid", "S-1-5-21-1-2-3", "-InstallerPath", $dummyZip, "-ExpectedSha256", ("0" * 64))
                Assert-Equal $rFreshOcc.ExitCode 1 "Fresh Install on occupied drive must fail"
                Assert-True ($rFreshOcc.Output -match 'already occupied') "Fresh Install must report already occupied: $($rFreshOcc.Output)"

                $rUpdateOcc = Invoke-ProvisionerDotSourcedChild @"
function Assert-AdminOnlyStagingBase { return '$testStageBase' }
`$Action = 'Install'
`$DriveLetter = '$substDrive'
`$UpdateOnly = `$true
`$InstallerPath = '$dummyZip'
`$ExpectedSha256 = '$('0' * 64)'
try {
    Invoke-ProvisionerMain -BoundParams @{ UpdateOnly = `$true } | Out-Null
    throw 'Expected SHA-256 mismatch'
} catch {
    if (`$_.Exception.Message -notmatch 'SHA-256 mismatch') { throw "Unexpected error: `$(`$_.Exception.Message)" }
}
Write-Output 'UPDATE_OCC_OK'
"@
                Assert-Equal $rUpdateOcc.ExitCode 0 "Install -UpdateOnly on occupied drive failed: $($rUpdateOcc.Output)"
                Assert-True ($rUpdateOcc.Output -match 'UPDATE_OCC_OK') "Expected UPDATE_OCC_OK"

                $rRebuildCli = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Rebuild", "-DriveLetter", $substDrive, "-OldDriveLetter", $substDrive, "-UserSid", "S-1-5-21-1-2-3", "-InstallerPath", $dummyZip, "-ExpectedSha256", ("0" * 64))
                Assert-Equal $rRebuildCli.ExitCode 1 "Rebuild non-elevated CLI must exit 1"
                Assert-True ($rRebuildCli.Output -notmatch 'STATUS=UNMOUNTED') "Rebuild must abort BEFORE dismounting old drive"

                $rbRes = Invoke-ProvisionerDotSourcedChild @"
function Assert-AdminOnlyStagingBase { return '$testStageBase' }
function Invoke-DismountAimVolume { param([string]`$DriveLetter, [switch]`$Force) throw 'DISMOUNT_SHOULD_NOT_BE_CALLED' }
`$Action = 'Rebuild'
`$DriveLetter = 'W'
`$OldDriveLetter = 'W'
`$Label = 'RAMBUILD'
`$SizeGB = 4
`$Dynamic = 1
`$BlockSizeExp = 17
`$UserSid = 'S-1-5-21-1-2-3'
`$InstallerPath = '$dummyZip'
`$ExpectedSha256 = '$('0' * 64)'
try {
    Invoke-ProvisionerMain -BoundParams @{} | Out-Null
    throw 'Expected failure'
}
catch {
    if (`$_.Exception.Message -match 'DISMOUNT_SHOULD_NOT_BE_CALLED') { throw 'Invoke-DismountAimVolume was called before validation!' }
    if (`$_.Exception.Message -notmatch 'SHA-256 mismatch') { throw "Unexpected error: `$(`$_.Exception.Message)" }
}
Write-Output 'REBUILD_ORDER_OK'
"@
                Assert-Equal $rbRes.ExitCode 0 "Rebuild order child failed: $($rbRes.Output)"
                Assert-True ($rbRes.Output -match 'REBUILD_ORDER_OK') "Expected REBUILD_ORDER_OK"

                $rUninstMismatch = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "UninstallAll", "-DriveLetter", "W", "-OldDriveLetter", "Z")
                Assert-Equal $rUninstMismatch.ExitCode 1 "UninstallAll mismatch must fail"
                Assert-True ($rUninstMismatch.Output -match 'Ambiguous UninstallAll target') "Expected Ambiguous UninstallAll target: $($rUninstMismatch.Output)"

                $unRes = Invoke-ProvisionerDotSourcedChild @"
`$script:cleanedUp = `$false
function Invoke-DismountAimVolume { param([string]`$DriveLetter, [switch]`$Force) }
function Get-OtherAimDisks { param([string]`$ExcludeDriveLetter) return @() }
function Invoke-CleanupEmptyAimServices { param([string]`$ScExe) `$script:cleanedUp = `$true }
`$Action = 'UninstallAll'
`$DriveLetter = 'W'
`$OldDriveLetter = ''
`$UninstallDriver = `$false
`$rc = Invoke-ProvisionerMain -BoundParams @{ UninstallDriver = `$false }
if (`$rc -ne 0 -or (-not `$script:cleanedUp)) { throw 'UninstallAll -UninstallDriver:false did not call Invoke-CleanupEmptyAimServices' }

function Assert-InstalledAimTrusted { param([switch]`$RefreshTrustedAimHashes, [string]`$ExpectedInstalledDigest = '') }
function Get-OtherAimDisks { param([string]`$ExcludeDriveLetter) return @([pscustomobject]@{ Source = 'RegistryPrefixed'; DriveLetter = 'S'; Detail = 'S_WantedDrive=83' }) }
`$UninstallDriver = `$true
`$refused = `$false
try {
    Invoke-ProvisionerMain -BoundParams @{ UninstallDriver = `$true } | Out-Null
}
catch {
    `$refused = `$_.Exception.Message -match 'Refusing driver uninstall'
}
if (-not `$refused) { throw 'UninstallAll did not refuse when Get-OtherAimDisks non-empty' }
Write-Output 'UNINSTALL_GUARD_OK'
"@
                Assert-Equal $unRes.ExitCode 0 "UninstallAll guard child failed: $($unRes.Output)"
                Assert-True ($unRes.Output -match 'UNINSTALL_GUARD_OK') "Expected UNINSTALL_GUARD_OK"
            }
        }
        finally {
            Reset-TestSubstBackingDir -BackingPath $script:substBacking
        }
    }

    Assert-Test "2. R2 Clean Uninstall pnputil fallback (localized), sc delete phdskmnt, empty dir cleanup & *.old PFRO filter" {
        $zhPnputilOut = @"
Microsoft PnP 工具

发布名称:     oem12.inf
原始名称:     otherdrv.inf
驱动程序包提供程序:   Contoso

发布名称:     oem42.inf
原始名称:     phdskmnt.inf
驱动程序包提供程序:   Arsenal Consulting, Inc.
类:           SCSIAdapter

发布名称:     OEM42.INF
原始名称:     PHDSKMNT.INF

发布名称:     oem99.inf
原始名称:     unrelated.inf
"@
        $parsedOems = @(Get-PhdskmntOemInfNames -PnputilOutput $zhPnputilOut)
        Assert-Equal $parsedOems.Count 1 "Expected exactly 1 deduplicated oem#.inf, got $($parsedOems -join ', ')"
        Assert-Equal $parsedOems[0] 'oem42.inf' "Expected oem42.inf"
        Assert-Equal (@(Get-PhdskmntOemInfNames -PnputilOutput '')).Count 0 "Empty pnputil output yields empty array"

        Assert-Equal (Test-PfroHasAimRebootTrigger -PendingFileRenameOperations @('*1\??\C:\Program Files\AIM Toolkit\RamDyn.old', '')) $false "RamDyn.old + empty dst must be ignored"
        Assert-Equal (Test-PfroHasAimRebootTrigger -PendingFileRenameOperations @('\??\C:\Program Files\AIM Toolkit\RamDiskUI.old', '')) $false "Any *.old + empty dst in AIM Toolkit must be ignored"
        Assert-Equal (Test-PfroHasAimRebootTrigger -PendingFileRenameOperations @('\??\C:\Program Files\AIM Toolkit\RamDyn.old', '', '\??\C:\Temp\x.tmp', '')) $false "Multiple benign pairs must be ignored"
        Assert-Equal (Test-PfroHasAimRebootTrigger -PendingFileRenameOperations @('\??\C:\Program Files\AIM Toolkit\RamDyn.old', '\??\C:\Program Files\AIM Toolkit\RamDyn.exe')) $true "*.old with non-empty dst must trigger"
        Assert-Equal (Test-PfroHasAimRebootTrigger -PendingFileRenameOperations @('\??\C:\Temp\foo.old', '\??\C:\Program Files\AIM Toolkit\RamDyn.old')) $true "Non-empty dst targeting AIM Toolkit must trigger"
        Assert-Equal (Test-PfroHasAimRebootTrigger -PendingFileRenameOperations @('\??\C:\Program Files\AIM Toolkit\aim_ll.exe', '')) $true "aim_ll.exe PFRO must trigger"
        Assert-Equal (Test-PfroHasAimRebootTrigger -PendingFileRenameOperations @('\??\C:\Windows\System32\drivers\phdskmnt.sys', '')) $true "phdskmnt.sys PFRO must trigger"
        Assert-Equal (Test-PfroHasAimRebootTrigger -PendingFileRenameOperations @('\??\C:\Program Files\AIM Toolkit\RamDyn.old')) $true "Odd trailing element must trigger conservatively"
        Assert-Equal (Test-AimRebootRequired -MountSucceeded:$true -PendingFileRenameOperations @('*1\??\C:\Program Files\AIM Toolkit\RamDyn.old', '')) $false "Test-AimRebootRequired ignores RamDyn.old delete pair"

        $r2Hkcu = "Software\CachedRamBuildTest_" + [Guid]::NewGuid().ToString("N")
        try {
            $r2Child = Invoke-ProvisionerDotSourcedChild @"
`$hive = [Microsoft.Win32.RegistryHive]::CurrentUser
`$trustSub = '$r2Hkcu\TrustedAimDigests'
`$aimTkSub = '$r2Hkcu\AIM-tk'
`$uninstSub = '$r2Hkcu\Uninstall'
`$stageExt = Join-Path '$testRoot' 'r2_stage'
`$aimDirDelete = Join-Path '$testRoot' 'r2_aim_delete'
`$aimDirPreserve = Join-Path '$testRoot' 'r2_aim_preserve'
[System.IO.Directory]::CreateDirectory(`$stageExt) | Out-Null
[System.IO.Directory]::CreateDirectory(`$aimDirDelete) | Out-Null
[System.IO.Directory]::CreateDirectory(`$aimDirPreserve) | Out-Null
[System.IO.File]::WriteAllText((Join-Path `$stageExt 'aim_ll.exe'), 'MZ-staged')
[System.IO.File]::WriteAllText((Join-Path `$aimDirDelete 'phdskmnt.sys'), 'locked')
[System.IO.File]::WriteAllText((Join-Path `$aimDirPreserve 'phdskmnt.sys'), 'locked')
`$fakePkg = [pscustomobject]@{ StageDir = `$stageExt; ExtractDir = `$stageExt }

`$script:pnpDeletes = New-Object System.Collections.Generic.List[string]
`$script:scDeletes = New-Object System.Collections.Generic.List[string]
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
    `$argStr = (`$Arguments -join ' ')
    if (`$FilePath -like '*aim_ll.exe' -and `$argStr -eq '--uninstall') {
        return [pscustomobject]@{ ExitCode = 3; StdOut = '1 device(s) removed.'; StdErr = 'Access Denied' }
    }
    if (`$FilePath -like '*pnputil.exe' -and `$argStr -eq '/enum-drivers') {
        return [pscustomobject]@{ ExitCode = 0; StdOut = "发布名称: oem77.inf`r`n原始名称: phdskmnt.inf`r`n"; StdErr = '' }
    }
    if (`$FilePath -like '*pnputil.exe' -and `$Arguments[0] -eq '/delete-driver') {
        `$script:pnpDeletes.Add(`$argStr)
        return [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
    }
    if (`$FilePath -like '*sc.exe' -and `$Arguments[0] -eq 'delete') {
        `$script:scDeletes.Add(`$Arguments[1])
        return [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
    }
    return [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
}

`$r2BootDir = Join-Path '$testRoot' 'r2_boot'
[System.IO.Directory]::CreateDirectory(`$r2BootDir) | Out-Null
`$w = @()
Invoke-StagedCleanAimTeardown -StagedPackage `$fakePkg -ScExe 'sc.exe' -PreserveExternalAimConfig:`$false -AimInstallDir `$aimDirDelete -RegistryHive `$hive -TrustedRegistrySubKey `$trustSub -AimRegistrySubKey `$aimTkSub -UninstallSubKey `$uninstSub -BootDir `$r2BootDir -DriverUnloadRetryDelayMs 0 -WarningVariable w 3>`$null
if (`$script:pnpDeletes -notcontains '/delete-driver oem77.inf /uninstall /force') { throw "Missing pnputil /delete-driver fallback: `$(`$script:pnpDeletes -join '; ')" }
if (`$script:scDeletes -notcontains 'phdskmnt') { throw "Missing sc.exe delete phdskmnt: `$(`$script:scDeletes -join '; ')" }
if ([System.IO.Directory]::Exists(`$aimDirDelete)) { throw 'Empty AimInstallDir must be deleted when -PreserveExternalAimConfig:false' }

Invoke-StagedCleanAimTeardown -StagedPackage `$fakePkg -ScExe 'sc.exe' -PreserveExternalAimConfig:`$true -AimInstallDir `$aimDirPreserve -RegistryHive `$hive -TrustedRegistrySubKey `$trustSub -AimRegistrySubKey `$aimTkSub -UninstallSubKey `$uninstSub -BootDir `$r2BootDir -DriverUnloadRetryDelayMs 0 -WarningVariable w 3>`$null
if (-not [System.IO.Directory]::Exists(`$aimDirPreserve)) { throw 'AimInstallDir directory must remain when -PreserveExternalAimConfig:true' }
if (([System.IO.Directory]::GetFileSystemEntries(`$aimDirPreserve)).Count -ne 0) { throw 'AimInstallDir contents must be cleared' }

`$script:pnpDeletes.Clear()
function Get-Service { param([string]`$Name, [string]`$ErrorAction='') return `$null }
Invoke-StagedCleanAimTeardown -StagedPackage `$fakePkg -ScExe 'sc.exe' -PreserveExternalAimConfig:`$false -AimInstallDir `$aimDirPreserve -RegistryHive `$hive -TrustedRegistrySubKey `$trustSub -AimRegistrySubKey `$aimTkSub -UninstallSubKey `$uninstSub -BootDir `$r2BootDir -DriverUnloadRetryDelayMs 0
if (`$script:pnpDeletes -notcontains '/delete-driver oem77.inf /uninstall /force') { throw 'pnputil cleanup must run unconditionally even when phdskmnt service is missing' }
Write-Output 'R2_CLEAN_UNINSTALL_OK'
"@
            Assert-Equal $r2Child.ExitCode 0 "R2 clean uninstall child failed: $($r2Child.Output)"
            Assert-True ($r2Child.Output -match 'R2_CLEAN_UNINSTALL_OK') "Expected R2_CLEAN_UNINSTALL_OK"
        }
        finally {
            try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($r2Hkcu, $false) } catch {}
        }
    }

    Assert-Test "3. R3 Provisioner MoveDriveLetter (REBOOT_REQUIRED guard, robocopy, dismount rollback)" {
        Reset-TestSubstBackingDir -BackingPath $script:substBacking
        try {
            $rMoveSame = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "MoveDriveLetter", "-DriveLetter", "W", "-OldDriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3")
            Assert-Equal $rMoveSame.ExitCode 1 "MoveDriveLetter with same Old/New drive letter must fail"
            $rMoveBadTmp = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "MoveDriveLetter", "-DriveLetter", "W", "-OldDriveLetter", "Y", "-UserSid", "S-1-5-21-1-2-3", "-TempRelPath", "..\escape")
            Assert-Equal $rMoveBadTmp.ExitCode 1 "MoveDriveLetter must reject unsafe -TempRelPath"

            $r3SecondBacking = Join-Path $testRoot "r3_second_subst"
            [System.IO.Directory]::CreateDirectory($r3SecondBacking) | Out-Null
            $r3SecondDrive = ''
            $r3SecondMapped = $false
            $r3Hkcu = "Software\CachedRamBuildTest_" + [Guid]::NewGuid().ToString("N")
            try {
                $r3SecondDrive = New-TestSubstDrive -BackingPath $r3SecondBacking -ExcludeLetters @($script:substDrive)
                $r3SecondMapped = $true
                $r3Child = Invoke-ProvisionerDotSourcedChild @"
`$hive = [Microsoft.Win32.RegistryHive]::CurrentUser
`$aimTkSub = '$r3Hkcu\AIM-tk'
Write-AimDriveRegistryKeys -DriveLetter 'R' -SizeGB 4 -Dynamic 1 -BlockSizeExp 17 -Label 'OLDLBL' -RegistryHive `$hive -RegistrySubKey `$aimTkSub | Out-Null
`$ak = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$aimTkSub, `$true)
`$ak.SetValue('WantedDrive', 82, [Microsoft.Win32.RegistryValueKind]::DWord)
`$ak.SetValue('Label', 'OLDLBL', [Microsoft.Win32.RegistryValueKind]::String)
`$ak.Close()

`$r3BootDir = Join-Path '$testRoot' 'r3_boot'
[System.IO.Directory]::CreateDirectory(`$r3BootDir) | Out-Null
`$isAdminR3 = ([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not `$isAdminR3) {
    function Set-CrbBootDirAcl { param([string]`$Path) }
}
`$script:ensureSvcCalls = 0
function Assert-StaticCommitHeadroom { param([int]`$SizeGB, [int]`$Dynamic) throw 'MUST_SKIP_HEADROOM' }
function Assert-InstalledAimTrusted { param([switch]`$RefreshTrustedAimHashes, [string]`$ExpectedInstalledDigest='') throw 'MUST_SKIP_TRUST' }
function Assert-DriveUnoccupied { param([string]`$DriveLetter, [string]`$MessagePrefix='') throw 'MUST_SKIP_UNOCCUPIED' }
function Initialize-AimTkRdService { `$script:ensureSvcCalls++ }
function Set-CrbDirectoryAdminOnlyAcl { param([string]`$Path) }
function Set-RamDiskSteadyStateAcl { param([string]`$DriveLetter, [string]`$TempRelPath='') }
function Test-RamDiskSteadyStateAcl { param([string]`$RootPath, [string]`$TempRelPath='', [switch]`$RequireLayoutDirs, [switch]`$SkipOwnerCheck) return [ordered]@{ compliant = `$true; reasons = @(); checkedPaths = @() } }
function Get-Service { param([string]`$Name, [string]`$ErrorAction='') if (`$Name -eq 'AIMtkRD') { return [pscustomobject]@{ Status = [System.ServiceProcess.ServiceControllerStatus]::Stopped } }; return `$null }
function Start-Service { param([string]`$Name, [string]`$ErrorAction='') }
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$true }
[Console]::Out.WriteLine('---REAL_SKIP_CHECKS_BEGIN---')
`$rcRealSkip = Invoke-MountAimVolume -DriveLetter '$r3SecondDrive' -SizeGB 4 -Dynamic 1 -BlockSizeExp 17 -Label 'MOVED' -UserSid 'S-1-5-21-1-2-3' -WaitTimeoutSec 5 -DefenderExclusionFlag 0 -SkipPreMountChecks -SuppressStatusLine -RegistryHive `$hive -RegistrySubKey `$aimTkSub -BootDir `$r3BootDir -ProvisionerInstallDir '$($provDir.Replace("'", "''"))' -TestOnlyTrustSource
[Console]::Out.WriteLine('---REAL_SKIP_CHECKS_END---')
if (`$rcRealSkip -ne 0 -or `$script:ensureSvcCalls -ne 1) {
    throw "Real Invoke-MountAimVolume -SkipPreMountChecks failed (rc=`$rcRealSkip, ensureSvc=`$script:ensureSvcCalls)"
}

function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$false }
function Test-TrimEnabledWarning {}
`$rcAdminOnlyMount = Invoke-MountAimVolume -DriveLetter '$r3SecondDrive' -SizeGB 4 -Dynamic 1 -BlockSizeExp 17 -Label 'CRB_STAGE' -UserSid 'S-1-5-21-1-2-3' -WaitTimeoutSec 5 -DefenderExclusionFlag 0 -SkipPreMountChecks -SuppressStatusLine -AdminOnly -RegistryHive `$hive -RegistrySubKey `$aimTkSub -BootDir `$r3BootDir -ProvisionerInstallDir '$($provDir.Replace("'", "''"))' -TestOnlyTrustSource
if (`$rcAdminOnlyMount -ne 0) { throw "AdminOnly mount failed: `$rcAdminOnlyMount" }
`$akAdmOnly = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$aimTkSub, `$false)
if (`$akAdmOnly.GetValue("${r3SecondDrive}_RunObject", '<missing>') -ne '') {
    `$akAdmOnly.Close(); throw '-AdminOnly staging mount must leave <Drive>_RunObject = empty string'
}
`$akAdmOnly.Close()
if ([System.IO.File]::Exists((Join-Path `$r3BootDir "boot-${r3SecondDrive}.cmd"))) {
    throw '-AdminOnly staging mount must NOT create boot-<Drive>.cmd'
}

`$rcNonAdminMount = Invoke-MountAimVolume -DriveLetter '$r3SecondDrive' -SizeGB 4 -Dynamic 1 -BlockSizeExp 17 -Label 'MOVED' -UserSid 'S-1-5-21-1-2-3' -WaitTimeoutSec 5 -DefenderExclusionFlag 0 -SkipPreMountChecks -SuppressStatusLine -TempRelPath 'sub\temp' -RegistryHive `$hive -RegistrySubKey `$aimTkSub -BootDir `$r3BootDir -ProvisionerInstallDir '$($provDir.Replace("'", "''"))' -TestOnlyTrustSource
if (`$rcNonAdminMount -ne 0) { throw "Non-AdminOnly mount failed: `$rcNonAdminMount" }
`$expectedBootR3 = Join-Path `$r3BootDir "boot-${r3SecondDrive}.cmd"
if (-not [System.IO.File]::Exists(`$expectedBootR3)) {
    throw 'Non-AdminOnly mount must create boot-<Drive>.cmd'
}
`$akNonAdm = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$aimTkSub, `$false)
if (`$akNonAdm.GetValue("${r3SecondDrive}_RunObject", '') -ne `$expectedBootR3) {
    `$akNonAdm.Close(); throw 'Non-AdminOnly mount must register <Drive>_RunObject'
}
`$akNonAdm.Close()
Remove-CrbVolumeBootHook -DriveLetter '$r3SecondDrive' -RegistryHive `$hive -RegistrySubKey `$aimTkSub -BootDir `$r3BootDir

`$script:robocopyCalls = New-Object System.Collections.Generic.List[string]
`$script:dismountCalls = New-Object System.Collections.Generic.List[string]
`$script:trustCalls = 0
function Assert-InstalledAimTrusted { param([switch]`$RefreshTrustedAimHashes, [string]`$ExpectedInstalledDigest='') `$script:trustCalls++ }
function Assert-StaticCommitHeadroom { param([int]`$SizeGB, [int]`$Dynamic) }
function Assert-DriveUnoccupied { param([string]`$DriveLetter, [string]`$MessagePrefix='') }
function Invoke-MountAimVolume {
    param(`$DriveLetter, `$SizeGB, `$Dynamic, `$BlockSizeExp, `$Label, `$UserSid, `$WaitTimeoutSec, `$DefenderExclusionFlag, [switch]`$RefreshTrustedAimHashes, `$ExpectedInstalledDigest='', [switch]`$SkipPreMountChecks, [switch]`$SuppressStatusLine, [switch]`$AdminOnly, [string]`$TempRelPath='', [string]`$ProvisionerInstallDir='', [switch]`$TestOnlyTrustSource)
    if (-not `$SkipPreMountChecks) { Assert-InstalledAimTrusted }
    if (-not `$SuppressStatusLine) { [Console]::Out.WriteLine("[cached-ram-build] STATUS=OK DRIVE=`${DriveLetter}:") }
    return 0
}
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$true }
function Test-VolumeHasUserData { param([string]`$DriveLetter, [string]`$TempRelPath='') return `$true }
function Invoke-RobocopyMirror { param([string]`$SourceDir, [string]`$DestDir, [string[]]`$ExcludeDirs=@(), [switch]`$CopySecurity) `$script:robocopyCalls.Add("`$SourceDir->`$DestDir") }
function Invoke-DismountAimVolume {
    param([string]`$DriveLetter, [switch]`$Force, `$RegistryHive=`$null, [string]`$RegistrySubKey='', [string]`$BootDir='')
    `$script:dismountCalls.Add(`$DriveLetter)
    if (`$null -ne `$RegistryHive -and -not [string]::IsNullOrWhiteSpace(`$RegistrySubKey)) {
        Remove-CrbVolumeBootHook -DriveLetter `$DriveLetter -RegistryHive `$RegistryHive -RegistrySubKey `$RegistrySubKey -BootDir `$BootDir
        Remove-AimDriveRegistryKeys -DriveLetter `$DriveLetter -RegistryHive `$RegistryHive -RegistrySubKey `$RegistrySubKey | Out-Null
    }
}

`$Action = 'MoveDriveLetter'
`$OldDriveLetter = '$($script:substDrive)'
`$DriveLetter = '$r3SecondDrive'
`$Label = 'MOVED'
`$SizeGB = 4
`$Dynamic = 1
`$BlockSizeExp = 17
`$UserSid = 'S-1-5-21-1-2-3'
`$TempRelPath = 'sub\temp'
`$SetDefenderExclusion = 0
`$rcMoveReb = Invoke-AimActionMoveDriveLetter -RegistryHive `$hive -RegistrySubKey `$aimTkSub -BootDir `$r3BootDir -ProvisionerInstallDir '$($provDir.Replace("'", "''"))' -TestOnlyTrustSource
if (`$rcMoveReb -ne 0 -or `$script:robocopyCalls.Count -ne 0 -or `$script:dismountCalls.Count -ne 0) {
    throw 'MoveDriveLetter REBOOT_REQUIRED guard failed: must NOT robocopy or dismount OldDriveLetter'
}
if (`$script:trustCalls -ne 1) {
    throw "MoveDriveLetter REBOOT_REQUIRED must call Assert-InstalledAimTrusted exactly once (got `$script:trustCalls)"
}

`$oldSubstDrive = '$($script:substDrive)'
`$newTargetDrive = '$r3SecondDrive'
Write-AimDriveRegistryKeys -DriveLetter `$oldSubstDrive -SizeGB 4 -Dynamic 1 -BlockSizeExp 17 -Label 'OLDM' -RegistryHive `$hive -RegistrySubKey `$aimTkSub | Out-Null
Set-CrbVolumeBootHook -DriveLetter `$oldSubstDrive -TempRelPath 'sub\temp' -RegistryHive `$hive -RegistrySubKey `$aimTkSub -BootDir `$r3BootDir -ProvisionerInstallDir '$($provDir.Replace("'", "''"))' -TestOnlyTrustSource | Out-Null
Write-AimDriveRegistryKeys -DriveLetter `$newTargetDrive -SizeGB 4 -Dynamic 1 -BlockSizeExp 17 -Label 'MOVED' -RegistryHive `$hive -RegistrySubKey `$aimTkSub | Out-Null
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$false }
`$script:trustCalls = 0
`$script:robocopyCalls.Clear()
`$script:dismountCalls.Clear()
[Console]::Out.WriteLine('---MOVE_OK_BEGIN---')
`$rcMoveOk = Invoke-AimActionMoveDriveLetter -RegistryHive `$hive -RegistrySubKey `$aimTkSub -BootDir `$r3BootDir -ProvisionerInstallDir '$($provDir.Replace("'", "''"))' -TestOnlyTrustSource
[Console]::Out.WriteLine('---MOVE_OK_END---')
if (`$rcMoveOk -ne 0 -or `$script:robocopyCalls.Count -ne 1 -or `$script:dismountCalls.Count -ne 1 -or `$script:dismountCalls[0] -ne `$oldSubstDrive) {
    throw "MoveDriveLetter success path mismatch (rc=`$rcMoveOk, rcCalls=`$(`$script:robocopyCalls.Count), dismounts=`$(`$script:dismountCalls -join ','))"
}
if (`$script:trustCalls -ne 1) {
    throw "MoveDriveLetter success must call Assert-InstalledAimTrusted exactly once (got `$script:trustCalls)"
}
`$oldBootFile = Join-Path `$r3BootDir "boot-`${oldSubstDrive}.cmd"
`$newBootFile = Join-Path `$r3BootDir "boot-`${newTargetDrive}.cmd"
if ([System.IO.File]::Exists(`$oldBootFile)) { throw 'MoveDriveLetter success must remove old boot hook file' }
if (-not [System.IO.File]::Exists(`$newBootFile)) { throw 'MoveDriveLetter success must create new boot hook file' }
`$akMoveOk = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$aimTkSub, `$false)
if (`$akMoveOk.GetValue("`${newTargetDrive}_RunObject", '') -ne `$newBootFile -or `$null -ne `$akMoveOk.GetValue("`${oldSubstDrive}_RunObject", `$null)) {
    `$akMoveOk.Close(); throw 'MoveDriveLetter success RunObject registry mismatch'
}
`$akMoveOk.Close()

function Invoke-RobocopyMirror { param([string]`$SourceDir, [string]`$DestDir, [string[]]`$ExcludeDirs=@(), [switch]`$CopySecurity) throw 'ROBOCOPY_FAIL' }
`$DriveLetter = `$newTargetDrive
`$OldDriveLetter = `$oldSubstDrive
`$script:dismountCalls.Clear()
`$threwRc = `$false
[Console]::Out.WriteLine('---MOVE_FAIL_BEGIN---')
try { Invoke-AimActionMoveDriveLetter -RegistryHive `$hive -RegistrySubKey `$aimTkSub -BootDir `$r3BootDir -ProvisionerInstallDir '$($provDir.Replace("'", "''"))' -TestOnlyTrustSource | Out-Null } catch { `$threwRc = `$_.Exception.Message -match 'ROBOCOPY_FAIL' }
if (-not `$threwRc -or (`$script:dismountCalls -notcontains `$newTargetDrive) -or (`$script:dismountCalls -contains `$oldSubstDrive)) {
    throw "MoveDriveLetter robocopy failure must rollback `$newTargetDrive and preserve `$oldSubstDrive (dismounts: `$(`$script:dismountCalls -join ','))"
}

Write-AimDriveRegistryKeys -DriveLetter `$oldSubstDrive -SizeGB 4 -Dynamic 1 -BlockSizeExp 17 -Label 'OLDM' -RegistryHive `$hive -RegistrySubKey `$aimTkSub | Out-Null
Set-CrbVolumeBootHook -DriveLetter `$oldSubstDrive -TempRelPath 'sub\temp' -RegistryHive `$hive -RegistrySubKey `$aimTkSub -BootDir `$r3BootDir -ProvisionerInstallDir '$($provDir.Replace("'", "''"))' -TestOnlyTrustSource | Out-Null
Write-AimDriveRegistryKeys -DriveLetter `$newTargetDrive -SizeGB 4 -Dynamic 1 -BlockSizeExp 17 -Label 'MOVED' -RegistryHive `$hive -RegistrySubKey `$aimTkSub | Out-Null
function Test-VolumeHasUserData { param([string]`$DriveLetter, [string]`$TempRelPath='') return `$false }
function Invoke-DismountAimVolume {
    param([string]`$DriveLetter, [switch]`$Force, `$RegistryHive=`$null, [string]`$RegistrySubKey='', [string]`$BootDir='')
    `$script:dismountCalls.Add(`$DriveLetter)
    if (`$DriveLetter -eq `$oldSubstDrive) { throw 'OLD_DISMOUNT_LOCKED' }
    if (`$null -ne `$RegistryHive -and -not [string]::IsNullOrWhiteSpace(`$RegistrySubKey)) {
        Remove-CrbVolumeBootHook -DriveLetter `$DriveLetter -RegistryHive `$RegistryHive -RegistrySubKey `$RegistrySubKey -BootDir `$BootDir
        Remove-AimDriveRegistryKeys -DriveLetter `$DriveLetter -RegistryHive `$RegistryHive -RegistrySubKey `$RegistrySubKey | Out-Null
    }
}
`$script:dismountCalls.Clear()
`$threwOld = `$false
try { Invoke-AimActionMoveDriveLetter -RegistryHive `$hive -RegistrySubKey `$aimTkSub -BootDir `$r3BootDir -ProvisionerInstallDir '$($provDir.Replace("'", "''"))' -TestOnlyTrustSource | Out-Null } catch { `$threwOld = `$_.Exception.Message -match 'OLD_DISMOUNT_LOCKED' }
[Console]::Out.WriteLine('---MOVE_FAIL_END---')
if (-not `$threwOld -or (`$script:dismountCalls -notcontains `$oldSubstDrive) -or (`$script:dismountCalls -notcontains `$newTargetDrive)) {
    throw "MoveDriveLetter dismount failure must rollback `$newTargetDrive (dismounts: `$(`$script:dismountCalls -join ','))"
}
if ([System.IO.File]::Exists(`$newBootFile)) { throw 'MoveDriveLetter rollback must remove new boot hook file' }
if (-not [System.IO.File]::Exists(`$oldBootFile)) { throw 'MoveDriveLetter rollback must preserve old boot hook file' }
`$akMoveRb = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$aimTkSub, `$false)
if (`$akMoveRb.GetValue("`${oldSubstDrive}_RunObject", '') -ne `$oldBootFile -or `$null -ne `$akMoveRb.GetValue("`${newTargetDrive}_RunObject", `$null)) {
    `$akMoveRb.Close(); throw 'MoveDriveLetter rollback RunObject registry mismatch'
}
`$akMoveRb.Close()

Write-Output 'R3_PROVISIONER_OK'
"@
                Assert-Equal $r3Child.ExitCode 0 "R3 child failed: $($r3Child.Output)"
                Assert-True ($r3Child.Output -match 'R3_PROVISIONER_OK') "Expected R3_PROVISIONER_OK"
                Assert-True ($r3Child.Output -match '(?s)---REAL_SKIP_CHECKS_BEGIN---\r?\n(.*?)\r?\n---REAL_SKIP_CHECKS_END---') "Missing REAL_SKIP_CHECKS block"
                Assert-True ($Matches[1] -match 'STATUS=REBOOT_REQUIRED') "-SuppressStatusLine must never suppress STATUS=REBOOT_REQUIRED: $($Matches[1])"
                Assert-True ($r3Child.Output -match '(?s)---MOVE_OK_BEGIN---\r?\n(.*?)\r?\n---MOVE_OK_END---') "Missing MOVE_OK block"
                $moveOkLines = @($Matches[1] -split "`r?`n" | Where-Object { $_ -match 'STATUS=OK' })
                Assert-Equal $moveOkLines.Count 1 "MoveDriveLetter success must emit exactly 1 STATUS=OK (got $($moveOkLines.Count): $($Matches[1]))"
                Assert-True ($moveOkLines[0] -eq "[cached-ram-build] STATUS=OK DRIVE=${r3SecondDrive}: OLD_DRIVE=$($script:substDrive):") "Unexpected MoveDriveLetter STATUS=OK line: $($moveOkLines[0])"
                Assert-True ($r3Child.Output -match '(?s)---MOVE_FAIL_BEGIN---\r?\n(.*?)---MOVE_FAIL_END---') "Missing MOVE_FAIL block"
                $moveFailLines = @($Matches[1] -split "`r?`n" | Where-Object { $_ -match 'STATUS=OK' })
                Assert-Equal $moveFailLines.Count 0 "MoveDriveLetter rollback failures must emit zero STATUS=OK (got: $($moveFailLines -join '; '))"
            }
            finally {
                if ($r3SecondMapped) { Remove-TestSubstDrive -DriveLetter $r3SecondDrive }
                try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($r3Hkcu, $false) } catch {}
            }
        }
        finally {
            Reset-TestSubstBackingDir -BackingPath $script:substBacking
        }
    }

    Assert-Test "4. R4 Unified Migration (Assert-SafeOptionalTempRelPath, Test-VolumeHasUserData, Assert-SafeOnDiskStagingDir, TempRelPath acceptance, TempRamDisk/OnDisk & STAGED_DATA_PRESERVED)" {
        Reset-TestSubstBackingDir -BackingPath $script:substBacking
        try {
            Assert-Equal (Assert-SafeOptionalTempRelPath -TempRelPath '') '' "Empty TempRelPath"
            Assert-Equal (Assert-SafeOptionalTempRelPath -TempRelPath 'temp') 'temp' "Simple temp"
            Assert-Equal (Assert-SafeOptionalTempRelPath -TempRelPath 'rambuild/temp') 'rambuild\temp' "Normalized slash"
            foreach ($badRel in @('\temp', 'temp\', 'C:\temp', '..\temp', 'a/../b', '.', '-temp', 'sub/-temp', 'a|b', "a`0b")) {
                Assert-Throws { Assert-SafeOptionalTempRelPath -TempRelPath $badRel } "" "TempRelPath '$badRel' must throw"
            }

            $substRoot = "$($script:substDrive):\"
            $subTmp = Join-Path $substRoot "rambuild\temp"
            $subBuilds = Join-Path $substRoot "rambuild\builds"
            [System.IO.Directory]::CreateDirectory($subTmp) | Out-Null
            [System.IO.Directory]::CreateDirectory($subBuilds) | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $subTmp "junk.tmp"), "ignored-temp")
            Assert-Equal (Test-VolumeHasUserData -DriveLetter $script:substDrive -TempRelPath 'rambuild\temp') $false "Files strictly inside TempRelPath + empty skeleton dirs must yield false"

            $userFile = Join-Path $subBuilds "user.txt"
            [System.IO.File]::WriteAllText($userFile, "")
            Assert-Equal (Test-VolumeHasUserData -DriveLetter $script:substDrive -TempRelPath 'rambuild\temp') $true "Even 0-byte user file outside TempRelPath must yield true"
            Remove-Item -LiteralPath $userFile -Force

            $validLeaf = Join-Path $fixedTestRoot "nonexistent_leaf\staging"
            $stVal = Assert-SafeOnDiskStagingDir -StagingDir $validLeaf -OldDriveLetter 'R' -NewDriveLetter 'S'
            Assert-Equal $stVal.DeepestExisting $fixedTestRoot "DeepestExisting mismatch"
            Assert-Throws { Assert-SafeOnDiskStagingDir -StagingDir '' } "" "Empty StagingDir must throw"
            Assert-Throws { Assert-SafeOnDiskStagingDir -StagingDir '\\server\share\stg' } "" "UNC StagingDir must throw"
            Assert-Throws { Assert-SafeOnDiskStagingDir -StagingDir 'C:\a\..\b' } "" "Traversal StagingDir must throw"
            Assert-Throws { Assert-SafeOnDiskStagingDir -StagingDir "$($script:substDrive):\stg" -OldDriveLetter $script:substDrive } "" "StagingDir resolving to OldDriveLetter must throw"
            Assert-Throws { Assert-SafeOnDiskStagingDir -StagingDir "$($script:substDrive):\stg" -NewDriveLetter $script:substDrive } "" "StagingDir resolving to NewDriveLetter must throw"

            $testRootDriveLtr = $testRoot.Substring(0, 1).ToUpperInvariant()
            $fixedRootDriveLtr = $fixedTestRoot.Substring(0, 1).ToUpperInvariant()
            $testRootDriveInfo = New-Object System.IO.DriveInfo("${testRootDriveLtr}:\")
            if (($testRootDriveInfo.DriveType -eq [System.IO.DriveType]::Ram) -or
                (([int]$testRootDriveInfo.DriveType) -eq 6) -or
                ((-not [string]::IsNullOrWhiteSpace($env:CRB_TEST_FIXED_TEMP_DIR)) -and ($testRootDriveLtr -ne $fixedRootDriveLtr))) {
                Assert-Throws {
                    Assert-SafeOnDiskStagingDir -StagingDir (Join-Path $testRoot "ram_ondisk_rejected")
                } "disallowed drive type|Win32_Volume\.DriveType=6|virtual RAMDisk" "OnDisk staging on live RAMDisk must be rejected"
            }

            $fixedStgProbe = Join-Path $fixedTestRoot "ram_cim_probe"

            $dummyPkg = Join-Path $testRoot "r4_dummy.zip"
            [System.IO.File]::WriteAllText($dummyPkg, "zip")
            $dummySha = (Get-FileSha256Hex -FilePath $dummyPkg).ToLowerInvariant()
            $rTmpWithInst = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Rebuild", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-MigrationMode", "TempRamDisk", "-InstallerPath", $dummyPkg, "-ExpectedSha256", $dummySha)
            Assert-Equal $rTmpWithInst.ExitCode 1 "TempRamDisk with -InstallerPath must fail"
            Assert-True ($rTmpWithInst.Output -match 'TempRamDisk cannot be used when -InstallerPath') "Unexpected TempRamDisk error: $($rTmpWithInst.Output)"

            $rNonRebMode = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-MigrationMode", "OnDisk")
            Assert-Equal $rNonRebMode.ExitCode 1 "-MigrationMode on Mount must fail"

            # Verify -TempRelPath is rejected on non-tempRel actions, and ACCEPTED on Mount, Install, and Mount -CleanReinstall
            foreach ($badTmpAct in @('Unmount', 'UninstallAll')) {
                $rBadTmpAct = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", $badTmpAct, "-DriveLetter", "W", "-Label", "LBL", "-TempRelPath", "rambuild\temp")
                Assert-Equal $rBadTmpAct.ExitCode 1 "-TempRelPath on $badTmpAct must fail"
                Assert-True ($rBadTmpAct.Output -match '-TempRelPath can only be used with -Action') "Expected -TempRelPath action restriction error for $badTmpAct`: $($rBadTmpAct.Output)"
            }

            $rTmpAcceptedCli = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Mount", "-DriveLetter", $script:substDrive, "-UserSid", "S-1-5-21-1-2-3", "-TempRelPath", "rambuild\temp")
            Assert-True ($rTmpAcceptedCli.Output -notmatch '-TempRelPath can only be used with -Action') "-TempRelPath must be accepted on Mount (not rejected by action gate): $($rTmpAcceptedCli.Output)"

            $rTmpFwdChild = Invoke-WithProvisionerMutexTestLock {
                Invoke-ProvisionerDotSourcedChild @"
`$script:mountTmpCaptured = New-Object System.Collections.Generic.List[string]
function Assert-InstalledAimTrusted { param([switch]`$RefreshTrustedAimHashes, [string]`$ExpectedInstalledDigest='') }
function Assert-DriveUnoccupied { param([string]`$DriveLetter, [string]`$MessagePrefix='') }
function Install-AimToolkitFromPackage { param([string]`$InstallerPath, [string]`$ExpectedSha256, [switch]`$AllowUnpinnedInstaller) }
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$false }
function Invoke-MountAimVolume {
    param(`$DriveLetter, `$SizeGB, `$Dynamic, `$BlockSizeExp, `$Label, `$UserSid, `$WaitTimeoutSec, `$DefenderExclusionFlag, [switch]`$RefreshTrustedAimHashes, `$ExpectedInstalledDigest='', [switch]`$SkipPreMountChecks, [switch]`$SuppressStatusLine, [switch]`$AdminOnly, [string]`$TempRelPath='', [string]`$ProvisionerInstallDir='', [switch]`$TestOnlyTrustSource)
    `$script:mountTmpCaptured.Add(`$TempRelPath)
    return 0
}
function Invoke-CleanReinstallAndMount {
    param([string]`$ScExe, [string]`$InstallerPath='', [string]`$ExpectedSha256='', [switch]`$AllowUnpinnedInstaller, [string]`$DriveLetter='', [string]`$Label='RAMBUILD', [string]`$UserSid='', [string]`$TempRelPath='', [int]`$SizeGB=4, [int]`$Dynamic=1, [int]`$BlockSizeExp=17, [switch]`$ForceDismount, [int]`$WaitTimeoutSec=30, [int]`$SetDefenderExclusion=1, [switch]`$RequireDriveUnoccupiedBeforeTeardown, [switch]`$IsUpdateOnly, [string]`$ProvisionerInstallDir='', [switch]`$TestOnlyTrustSource)
    `$script:mountTmpCaptured.Add("clean:" + (Assert-SafeOptionalTempRelPath -TempRelPath `$TempRelPath))
    return 0
}

`$Action = 'Mount'
`$DriveLetter = 'W'
`$Label = 'RAMBUILD'
`$SizeGB = 4
`$Dynamic = 1
`$BlockSizeExp = 17
`$UserSid = 'S-1-5-21-1-2-3'
`$TempRelPath = 'crb/mount/temp'
`$InstallerPath = ''
`$ExpectedSha256 = ''
`$CleanReinstall = `$false
if ((Invoke-ProvisionerMain -BoundParams @{}) -ne 0) { throw 'Mount with -TempRelPath failed' }

`$Action = 'Install'
`$InstallerPath = '$($dummyPkg.Replace("'", "''"))'
`$ExpectedSha256 = '$dummySha'
`$TempRelPath = 'crb/inst/temp'
if ((Invoke-ProvisionerMain -BoundParams @{}) -ne 0) { throw 'Install with -TempRelPath failed' }

`$Action = 'Mount'
`$CleanReinstall = `$true
`$TempRelPath = 'crb/clean/temp'
if ((Invoke-ProvisionerMain -BoundParams @{}) -ne 0) { throw 'Mount -CleanReinstall with -TempRelPath failed' }

if ((`$script:mountTmpCaptured -join '|') -ne 'crb\mount\temp|crb\inst\temp|clean:crb\clean\temp') {
    throw ("Unexpected TempRelPath forwarding sequence: " + (`$script:mountTmpCaptured -join '|'))
}
Write-Output 'TEMPREL_FORWARD_OK'
"@
            }
            Assert-Equal $rTmpFwdChild.ExitCode 0 "TempRelPath forwarding child failed: $($rTmpFwdChild.Output)"
            Assert-True ($rTmpFwdChild.Output -match 'TEMPREL_FORWARD_OK') "Expected TEMPREL_FORWARD_OK"

            $r4SpareDrive = @(Get-FreeTestDriveLetters -Count 1 -ExcludeLetters @($script:substDrive))[0]
            $r4Child = Invoke-ProvisionerDotSourcedChild @"
`$probePath = '$($fixedStgProbe.Replace("'", "''"))'
`$probeDrive = '$fixedRootDriveLtr'
`$script:cimMode = 'vol6'
function Get-CimInstance {
    param([string]`$Namespace='', [string]`$ClassName='', [string]`$Filter='', [string]`$ErrorAction='')
    if (`$script:cimMode -eq 'vol6' -and `$ClassName -eq 'Win32_Volume') {
        return @([pscustomobject]@{ DriveLetter = "`${probeDrive}:"; DriveType = 6 })
    }
    if (`$script:cimMode -eq 'msft' -and `$ClassName -eq 'MSFT_Partition') {
        return @([pscustomobject]@{ DiskNumber = 99 })
    }
    if (`$script:cimMode -eq 'msft' -and `$ClassName -eq 'MSFT_Disk') {
        return @([pscustomobject]@{ FriendlyName = 'Arsenal Virtual Disk'; Model = 'Virtual'; Manufacturer = 'Arsenal' })
    }
    return @()
}

`$threwVol6 = `$false
try {
    Assert-SafeOnDiskStagingDir -StagingDir `$probePath | Out-Null
} catch {
    `$threwVol6 = `$_.Exception.Message -match 'Win32_Volume\.DriveType=6'
}
if (-not `$threwVol6) { throw 'Assert-SafeOnDiskStagingDir must reject Win32_Volume.DriveType=6' }

`$Action = 'Rebuild'
`$DriveLetter = '$($script:substDrive)'
`$OldDriveLetter = '$($script:substDrive)'
`$Label = 'REB'
`$SizeGB = 4
`$Dynamic = 1
`$BlockSizeExp = 17
`$UserSid = 'S-1-5-21-1-2-3'
`$MigrationMode = 'OnDisk'
`$StagingDir = `$probePath
`$threwRebuildRam = `$false
try {
    Invoke-AimActionRebuild -ScExe 'sc.exe' | Out-Null
} catch {
    `$threwRebuildRam = `$_.Exception.Message -match 'Win32_Volume\.DriveType=6'
}
if (-not `$threwRebuildRam) { throw 'Invoke-AimActionRebuild -MigrationMode OnDisk must reject RAMDisk StagingDir' }
if ([System.IO.Directory]::Exists(`$probePath)) { throw 'Rejected RAMDisk StagingDir must not be created' }

`$script:cimMode = 'msft'
`$threwMsft = `$false
try {
    Assert-SafeOnDiskStagingDir -StagingDir `$probePath | Out-Null
} catch {
    `$threwMsft = `$_.Exception.Message -match 'virtual RAMDisk'
}
if (-not `$threwMsft) { throw 'Assert-SafeOnDiskStagingDir must reject Arsenal MSFT_Disk backing disk' }
function Get-CimInstance { param([string]`$Namespace='', [string]`$ClassName='', [string]`$Filter='', [string]`$ErrorAction='') return @() }
Write-Output 'RAMDISK_ONDISK_REJECT_OK'

`$oldDrv = '$($script:substDrive)'
[System.IO.File]::WriteAllText("`${oldDrv}:\keep.txt", 'keep-me')
`$script:steps = New-Object System.Collections.Generic.List[string]
`$script:dismountedDrives = New-Object System.Collections.Generic.List[string]
`$script:removedRegDrives = New-Object System.Collections.Generic.List[string]
`$script:robocopyExcludes = @()
`$script:mountSuppressFlags = New-Object System.Collections.Generic.List[bool]
function Assert-InstalledAimTrusted { param([switch]`$RefreshTrustedAimHashes, [string]`$ExpectedInstalledDigest='') }
function Assert-StaticCommitHeadroom { param([int]`$SizeGB, [int]`$Dynamic) }
function Get-SpareTempDriveLetter { param([string[]]`$ExcludeLetters=@()) return `$oldDrv }
function Invoke-MountAimVolume {
    param(`$DriveLetter, `$SizeGB, `$Dynamic, `$BlockSizeExp, `$Label, `$UserSid, `$WaitTimeoutSec, `$DefenderExclusionFlag, [switch]`$SkipPreMountChecks, [switch]`$SuppressStatusLine, [switch]`$AdminOnly, [string]`$TempRelPath='', [string]`$ProvisionerInstallDir='', [switch]`$TestOnlyTrustSource)
    `$script:mountSuppressFlags.Add([bool]`$SuppressStatusLine)
    `$script:steps.Add("Mount:`${DriveLetter}:`${Label}")
    if (-not `$SuppressStatusLine) {
        [Console]::Out.WriteLine("[cached-ram-build] STATUS=OK DRIVE=`${DriveLetter}:")
    }
    return 0
}
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$false }
function Invoke-RobocopyMirror {
    param([string]`$SourceDir, [string]`$DestDir, [string[]]`$ExcludeDirs=@(), [switch]`$CopySecurity)
    `$script:steps.Add("Robocopy:`$SourceDir->`$DestDir")
    if (`$script:robocopyExcludes.Count -eq 0) {
        `$script:robocopyExcludes = @(`$ExcludeDirs)
    }
}
function Set-RamDiskSteadyStateAcl { param([string]`$DriveLetter, [string]`$TempRelPath='') }
function Test-RamDiskSteadyStateAcl { param([string]`$RootPath, [string]`$TempRelPath='', [switch]`$RequireLayoutDirs, [switch]`$SkipOwnerCheck) return [ordered]@{ compliant = `$true; reasons = @(); checkedPaths = @() } }
function Set-CrbVolumeBootHook { param([string]`$DriveLetter, [string]`$TempRelPath='', `$RegistryHive=`$null, [string]`$RegistrySubKey='', [string]`$BootDir='', [string]`$ProvisionerInstallDir='', [switch]`$TestOnlyTrustSource) return [pscustomobject]@{ Registered = `$true; Reason = '' } }
function Remove-CrbVolumeBootHook { param([string]`$DriveLetter, `$RegistryHive=`$null, [string]`$RegistrySubKey='', [string]`$BootDir='') }
function Grant-OnDiskStagingRecoveryAccess { param([string]`$RunStagingDir, [string]`$UserSid) }
function Invoke-DismountAimVolume {
    param([string]`$DriveLetter, [switch]`$Force)
    `$script:steps.Add("Dismount:`$DriveLetter")
    `$script:dismountedDrives.Add(`$DriveLetter)
}
function Remove-AimDriveRegistryKeys {
    param([string]`$DriveLetter, `$RegistryHive=`$null, [string]`$RegistrySubKey='')
    `$script:removedRegDrives.Add(`$DriveLetter)
    return @("`${DriveLetter}_WantedDrive")
}

`$Action = 'Rebuild'
`$DriveLetter = `$oldDrv
`$OldDriveLetter = `$oldDrv
`$Label = 'REB'
`$SizeGB = 6
`$Dynamic = 1
`$BlockSizeExp = 17
`$UserSid = 'S-1-5-21-1-2-3'
`$MigrationMode = 'TempRamDisk'
`$TempRelPath = 'rambuild\temp'
`$SetDefenderExclusion = 0
[Console]::Out.WriteLine('---TRAM_OK_BEGIN---')
`$rc1 = Invoke-AimActionRebuild -ScExe 'sc.exe'
[Console]::Out.WriteLine('---TRAM_OK_END---')
if (`$rc1 -ne 0) { throw "TempRamDisk rebuild returned `$rc1" }
if (`$script:mountSuppressFlags.Count -ne 2 -or (`$script:mountSuppressFlags -contains `$false)) {
    throw "TempRamDisk rebuild must pass -SuppressStatusLine to both Invoke-MountAimVolume calls (got: `$(`$script:mountSuppressFlags -join ','))"
}
if (`$script:robocopyExcludes -notcontains "`${oldDrv}:\rambuild\temp") { throw "Expected exact TempRelPath exclusion, got: `$(`$script:robocopyExcludes -join ',')" }
if (`$script:robocopyExcludes -notcontains "`${oldDrv}:\rambuild\tests") { throw "Expected exact tests exclusion, got: `$(`$script:robocopyExcludes -join ',')" }
`$expectedOrder = "Mount:`${oldDrv}:CRB_STAGE|Robocopy:`${oldDrv}:\->`${oldDrv}:\|Dismount:`${oldDrv}|Mount:`${oldDrv}:REB|Robocopy:`${oldDrv}:\->`${oldDrv}:\|Dismount:`${oldDrv}"
if ((`$script:steps -join '|') -ne `$expectedOrder) {
    throw "Unexpected TempRamDisk 4-step sequence: `$(`$script:steps -join '|')"
}

`$stgBase = Join-Path '$($fixedTestRoot.Replace("'", "''"))' 'r4_ondisk_stg'
[System.IO.Directory]::CreateDirectory(`$stgBase) | Out-Null
`$script:steps.Clear()
`$script:mountCount = 0
function Invoke-MountAimVolume {
    param(`$DriveLetter, `$SizeGB, `$Dynamic, `$BlockSizeExp, `$Label, `$UserSid, `$WaitTimeoutSec, `$DefenderExclusionFlag, [switch]`$SkipPreMountChecks, [switch]`$SuppressStatusLine, [switch]`$AdminOnly, [string]`$TempRelPath='', [string]`$ProvisionerInstallDir='', [switch]`$TestOnlyTrustSource)
    `$script:mountCount++
    `$script:steps.Add("Mount:`$DriveLetter")
    return 0
}
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$true }
function New-OnDiskStagingRunDir { param([string]`$StagingBase, [string]`$UserSid) `$d = Join-Path `$StagingBase 'run1'; [System.IO.Directory]::CreateDirectory(`$d) | Out-Null; return `$d }
`$MigrationMode = 'OnDisk'
`$StagingDir = `$stgBase
`$rc2 = Invoke-AimActionRebuild -ScExe 'sc.exe'
if (`$rc2 -ne 0) { throw "OnDisk REBOOT_REQUIRED returned `$rc2" }
if (@(`$script:steps | Where-Object { `$_ -like 'Robocopy:*' }).Count -ne 1) {
    throw "Step 5 Robocopy MUST be skipped when Step 4 returns REBOOT_REQUIRED (steps: `$(`$script:steps -join '|'))"
}
if (-not [System.IO.Directory]::Exists((Join-Path `$stgBase 'run1'))) {
    throw 'Non-installer OnDisk staging dir must be preserved on Step 4 REBOOT_REQUIRED'
}

`$tempSpare = '$r4SpareDrive'
function Get-SpareTempDriveLetter { param([string[]]`$ExcludeLetters=@()) return `$tempSpare }
`$MigrationMode = 'TempRamDisk'
`$StagingDir = ''
`$script:steps.Clear()
`$script:dismountedDrives.Clear()
`$script:removedRegDrives.Clear()
`$rcStep1Reb = Invoke-AimActionRebuild -ScExe 'sc.exe'
if (`$rcStep1Reb -ne 0) { throw "Step 1 TempRamDisk REBOOT_REQUIRED returned `$rcStep1Reb" }
if (`$script:removedRegDrives -notcontains `$tempSpare) {
    throw "Step 1 TempRamDisk REBOOT_REQUIRED must invoke Remove-AimDriveRegistryKeys for `$tempSpare (got: `$(`$script:removedRegDrives -join ','))"
}
if (`$script:dismountedDrives -contains `$oldDrv) {
    throw "Step 1 TempRamDisk REBOOT_REQUIRED must NOT dismount OldDriveLetter `$oldDrv (dismounts: `$(`$script:dismountedDrives -join ','))"
}

function Invoke-MountAimVolume {
    param(`$DriveLetter, `$SizeGB, `$Dynamic, `$BlockSizeExp, `$Label, `$UserSid, `$WaitTimeoutSec, `$DefenderExclusionFlag, [switch]`$SkipPreMountChecks, [switch]`$SuppressStatusLine, [switch]`$AdminOnly, [string]`$TempRelPath='', [string]`$ProvisionerInstallDir='', [switch]`$TestOnlyTrustSource)
    throw 'STEP1_TEMP_MOUNT_FAIL'
}
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$false }
`$script:dismountedDrives.Clear()
`$script:removedRegDrives.Clear()
`$threwStep1Mount = `$false
try {
    Invoke-AimActionRebuild -ScExe 'sc.exe' | Out-Null
}
catch {
    `$threwStep1Mount = `$_.Exception.Message -match 'STEP1_TEMP_MOUNT_FAIL'
}
if (-not `$threwStep1Mount) { throw 'Step 1 TempRamDisk mount throw did not propagate STEP1_TEMP_MOUNT_FAIL' }
if (`$script:removedRegDrives -notcontains `$tempSpare) {
    throw "Step 1 TempRamDisk mount throw must invoke Remove-AimDriveRegistryKeys for `$tempSpare (got: `$(`$script:removedRegDrives -join ','))"
}
if (`$script:dismountedDrives -contains `$oldDrv) {
    throw "Step 1 TempRamDisk mount throw must NOT dismount OldDriveLetter `$oldDrv (dismounts: `$(`$script:dismountedDrives -join ','))"
}
Write-Output 'R4_MIGRATION_OK'
"@
            Assert-Equal $r4Child.ExitCode 0 "R4 migration child failed: $($r4Child.Output)"
            Assert-True ($r4Child.Output -match 'RAMDISK_ONDISK_REJECT_OK') "Expected RAMDISK_ONDISK_REJECT_OK"
            Assert-True ($r4Child.Output -match 'R4_MIGRATION_OK') "Expected R4_MIGRATION_OK"
            Assert-True ($r4Child.Output -match 'STAGED_DATA_PRESERVED=') "Expected STAGED_DATA_PRESERVED output marker"
            Assert-True ($r4Child.Output -match '(?s)---TRAM_OK_BEGIN---\r?\n(.*?)\r?\n---TRAM_OK_END---') "Missing TRAM_OK block"
            $tramStatusLines = @($Matches[1] -split "`r?`n" | Where-Object { $_ -match 'STATUS=OK' })
            Assert-Equal $tramStatusLines.Count 1 "TempRamDisk rebuild must emit exactly 1 STATUS=OK line (got $($tramStatusLines.Count): $($Matches[1]))"
            Assert-True ($tramStatusLines[0] -eq "[cached-ram-build] STATUS=OK DRIVE=$($script:substDrive):") "Unexpected TempRamDisk STATUS=OK line: $($tramStatusLines[0])"
            Assert-True ($tramStatusLines[0] -notmatch 'CRB_STAGE') "CRB_STAGE must never emit STATUS=OK"
        }
        finally {
            Reset-TestSubstBackingDir -BackingPath $script:substBacking
        }
    }

    Assert-Test "5. R5 Driver Upgrade Orchestration (Test-AimDriverBinaryChanged, zero-unit/zero-RamDyn, user-mode vs driver-change, REBOOT_REQUIRED cleanup)" {
        Reset-TestSubstBackingDir -BackingPath $script:substBacking
        try {
            $drvA = Join-Path $testRoot "r5_installed.sys"
            $extDir = Join-Path $testRoot "r5_extract"
            $extDrvDir = Join-Path $extDir "driver\Win10\x64"
            [System.IO.Directory]::CreateDirectory($extDrvDir) | Out-Null
            [System.IO.File]::WriteAllText($drvA, "driver-v1")
            [System.IO.File]::WriteAllText((Join-Path $extDrvDir "phdskmnt.sys"), "driver-v1")
            $fakePkg = [pscustomobject]@{ StageDir = $extDir; ExtractDir = $extDir; ConfigExe = (Join-Path $extDir 'config.exe'); ArchiveSha256 = ('1' * 64) }

            Assert-Equal (Test-AimDriverBinaryChanged -StagedPackage $fakePkg -DriverPath $drvA) $false "Identical driver SHA-256 -> false"
            [System.IO.File]::WriteAllText((Join-Path $extDrvDir "phdskmnt.sys"), "driver-v2")
            Assert-Equal (Test-AimDriverBinaryChanged -StagedPackage $fakePkg -DriverPath $drvA) $true "Changed driver SHA-256 -> true"
            Assert-Equal (Test-AimDriverBinaryChanged -StagedPackage $fakePkg -DriverPath (Join-Path $testRoot "missing.sys")) $true "Missing installed driver -> true"

            $r5Child = Invoke-ProvisionerDotSourcedChild @"
`$oldDrv = '$($script:substDrive)'
[System.IO.File]::WriteAllText("`${oldDrv}:\proj_data.txt", 'data')
`$extDir = '$extDir'
`$stgBase = Join-Path '$($fixedTestRoot.Replace("'", "''"))' 'r5_stg'
[System.IO.Directory]::CreateDirectory(`$stgBase) | Out-Null
[System.IO.File]::WriteAllText((Join-Path `$extDir 'aim_ll.exe'), 'MZ-staged')

function Expand-VerifiedAimPackage {
    param([string]`$InstallerPath, [string]`$ExpectedSha256, [switch]`$AllowUnpinnedInstaller)
    return [pscustomobject]@{ StageDir = `$extDir; ExtractDir = `$extDir; ConfigExe = (Join-Path `$extDir 'config.exe'); ArchiveSha256 = ('1' * 64) }
}
function Remove-StagingDirsSafe { param([pscustomobject]`$StagedPackage) }
function Assert-StaticCommitHeadroom { param([int]`$SizeGB, [int]`$Dynamic) }
function Test-AimLlSigned { }
function Invoke-DismountAimVolume { param([string]`$DriveLetter, [switch]`$Force) }
function New-OnDiskStagingRunDir { param([string]`$StagingBase, [string]`$UserSid) `$d = Join-Path `$StagingBase ('run_' + [guid]::NewGuid().ToString('N').Substring(0,6)); [System.IO.Directory]::CreateDirectory(`$d) | Out-Null; return `$d }
function Invoke-RobocopyMirror { param([string]`$SourceDir, [string]`$DestDir, [string[]]`$ExcludeDirs=@(), [switch]`$CopySecurity) }
function Get-AimLlFullListOutput { param([string]`$AimLlPath) return '' }
function Get-CimAimDisks { param([string]`$ExcludeDriveUpper='') return @() }
function Get-Service { param([string]`$Name, [string]`$ErrorAction='') return `$null }

`$script:installerRan = `$false
function Invoke-VerifiedAimInstaller { param([pscustomobject]`$StagedPackage) `$script:installerRan = `$true }
function Get-RamDynProcessDisks { param([string]`$ExcludeDriveUpper='') return @([pscustomobject]@{ Source = 'RamDynProcess'; DriveLetter = 'T'; Detail = 'RamDyn T:' }) }
function Get-AimLlUnitIdList { param([string]`$AimLlPath) return @() }

`$Action = 'Rebuild'
`$DriveLetter = `$oldDrv
`$OldDriveLetter = `$oldDrv
`$Label = 'REB'
`$SizeGB = 4
`$Dynamic = 1
`$BlockSizeExp = 17
`$UserSid = 'S-1-5-21-1-2-3'
`$InstallerPath = 'C:\dummy\aim.zip'
`$ExpectedSha256 = ('1' * 64)
`$MigrationMode = 'OnDisk'
`$StagingDir = `$stgBase
`$DismountOtherAimDisks = `$false
`$threwOther = `$false
try {
    Invoke-AimActionRebuild -ScExe 'sc.exe' | Out-Null
} catch {
    `$threwOther = `$_.Exception.Message -match 'DismountOtherAimDisks.*false' -and `$_.Exception.Message -match 'Staged data preserved'
}
if (-not `$threwOther -or `$script:installerRan) { throw 'Must abort before Step 3 and preserve staged data when other RamDyn.exe remains' }

`$script:zombieDismounts = New-Object System.Collections.Generic.List[string]
`$script:teardownCalls = 0
`$script:unitListPass = 0
function Get-AimLlFullListOutput { param([string]`$AimLlPath) return "Device number 000002``r``nNo volumes attached.``r``n1 devices found." }
`$realDiskList = @(Get-AimListDisks -ExcludeDriveUpper '' -AimListOutput (Get-AimLlFullListOutput -AimLlPath 'aim_ll.exe'))
if (`$realDiskList.Count -ne 1 -or `$realDiskList[0].Source -ne 'AimLlDevice') {
    throw "Expected real Get-AimListDisks to emit AimLlDevice for zombie unit 000002 (got: `$(`$realDiskList | ConvertTo-Json -Compress))"
}
function Get-RamDynProcessDisks { param([string]`$ExcludeDriveUpper='') return @() }
function Get-AimLlUnitIdList {
    param([string]`$AimLlPath)
    `$script:unitListPass++
    if (`$script:unitListPass -eq 1) { return @('000002') }
    return @()
}
function Invoke-NativeProcess {
    param([string]`$FilePath, [string[]]`$Arguments, [string]`$WorkingDirectory='', [int]`$TimeoutMs=0)
    if (`$FilePath -like '*aim_ll.exe' -and (`$Arguments -join ' ') -eq '-d -u 000002') {
        `$script:zombieDismounts.Add('000002')
    }
    return [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
}
function Test-AimDriverBinaryChanged { param([pscustomobject]`$StagedPackage, [string]`$DriverPath='') return `$false }
function Invoke-StagedCleanAimTeardown { param([pscustomobject]`$StagedPackage, [string]`$ScExe, [switch]`$Force, [switch]`$PreserveExternalAimConfig, [string]`$CleanupDriveLetter='', [switch]`$SkipDismount) `$script:teardownCalls++ }
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$false }
function Invoke-MountAimVolume { param(`$DriveLetter, `$SizeGB, `$Dynamic, `$BlockSizeExp, `$Label, `$UserSid, `$WaitTimeoutSec, `$DefenderExclusionFlag, [switch]`$SkipPreMountChecks, [switch]`$SuppressStatusLine, [switch]`$AdminOnly, [string]`$TempRelPath='', [string]`$ProvisionerInstallDir='', [switch]`$TestOnlyTrustSource) return 0 }
function Set-CrbVolumeBootHook { param([string]`$DriveLetter, [string]`$TempRelPath='', `$RegistryHive=`$null, [string]`$RegistrySubKey='', [string]`$BootDir='', [string]`$ProvisionerInstallDir='', [switch]`$TestOnlyTrustSource) return [pscustomobject]@{ Registered = `$true; Reason = '' } }
function Remove-CrbVolumeBootHook { param([string]`$DriveLetter, `$RegistryHive=`$null, [string]`$RegistrySubKey='', [string]`$BootDir='') }

`$rcUserMode = Invoke-AimActionRebuild -ScExe 'sc.exe'
if (`$rcUserMode -ne 0 -or (`$script:zombieDismounts -notcontains '000002') -or `$script:teardownCalls -ne 0 -or (-not `$script:installerRan)) {
    throw "User-mode upgrade failed (rc=`$rcUserMode, zombies=`$(`$script:zombieDismounts -join ','), teardown=`$script:teardownCalls, inst=`$script:installerRan)"
}

`$script:teardownCalls = 0
`$script:unitListPass = 0
function Get-AimLlFullListOutput { param([string]`$AimLlPath) return '' }
function Get-AimLlUnitIdList { param([string]`$AimLlPath) return @() }
function Test-AimDriverBinaryChanged { param([pscustomobject]`$StagedPackage, [string]`$DriverPath='') return `$true }
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$true }
`$stgBaseReb = Join-Path '$($fixedTestRoot.Replace("'", "''"))' 'r5_stg_reb'
[System.IO.Directory]::CreateDirectory(`$stgBaseReb) | Out-Null
`$StagingDir = `$stgBaseReb
`$rcDrvReb = Invoke-AimActionRebuild -ScExe 'sc.exe'
if (`$rcDrvReb -ne 0 -or `$script:teardownCalls -ne 1) {
    throw "Driver-changing upgrade must call Invoke-StagedCleanAimTeardown once (got `$script:teardownCalls)"
}
if ([System.IO.Directory]::Exists(`$stgBaseReb)) {
    throw 'OnDisk staging dir must be deleted when -InstallerPath upgrade hits REBOOT_REQUIRED'
}
Write-Output 'R5_UPGRADE_OK'
"@
            Assert-Equal $r5Child.ExitCode 0 "R5 child failed: $($r5Child.Output)"
            Assert-True ($r5Child.Output -match 'R5_UPGRADE_OK') "Expected R5_UPGRADE_OK"
        }
        finally {
            Reset-TestSubstBackingDir -BackingPath $script:substBacking
        }
    }

    Assert-Test "6. probe-migration.ps1 unified minFreePct, fitsInNewSize (In-RAM & On-Disk) & Item 8 driver-upgrade reason" {
        $substDrive = $script:substDrive
        Reset-TestSubstBackingDir -BackingPath $script:substBacking
        try {
            $probeScript = Join-Path $repoRoot "sidecars\manager\ps\probe-migration.ps1"
            $buildsDir = "${substDrive}:\builds"
            [System.IO.Directory]::CreateDirectory($buildsDir) | Out-Null
            [System.IO.File]::WriteAllBytes((Join-Path $buildsDir "sample.bin"), (New-Object byte[] 4096))

            $savedArgsB64 = $env:CRB_PS_ARGS_B64
            try {
                $runProbe = {
                    param([hashtable]$ArgsMap)
                    $env:CRB_PS_ARGS_B64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes(($ArgsMap | ConvertTo-Json -Compress)))
                    return ((& $probeScript) | ConvertFrom-Json)
                }

                $pCustomPct = & $runProbe @{
                    currentDriveLetter = $substDrive
                    targetDriveLetter  = $substDrive
                    sizeGB             = 4
                    dynamic            = $true
                    minFreePct         = 15
                    isDriverUpgrade    = $false
                    maxStaticSizeGB    = 8
                }
                Assert-Equal $pCustomPct.minFreePct 15 "probe-migration must echo minFreePct=15"
                Assert-Equal $pCustomPct.fitsStaticCap $true "Dynamic target must satisfy fitsStaticCap"
                Assert-Equal $pCustomPct.fitsTargetHeadroom $true "4 KB userData must satisfy fitsTargetHeadroom"
                Assert-Equal $pCustomPct.fitsInNewSize $true "Expected fitsInNewSize=true"

                $pStaticTooBig = & $runProbe @{
                    currentDriveLetter = $substDrive
                    targetDriveLetter  = $substDrive
                    sizeGB             = 4
                    dynamic            = $false
                    minFreePct         = 10
                    isDriverUpgrade    = $false
                    maxStaticSizeGB    = 2
                }
                Assert-Equal $pStaticTooBig.fitsStaticCap $false "Static sizeGB=4 > maxStaticSizeGB=2 must set fitsStaticCap=false"
                Assert-Equal $pStaticTooBig.fitsInNewSize $false "fitsInNewSize must be false when fitsStaticCap is false"
                Assert-Equal $pStaticTooBig.inRamEligible $false "Unified fitsInNewSize=false must block In-RAM migration"
                Assert-Equal $pStaticTooBig.onDisk.eligible $false "Unified fitsInNewSize=false must block On-Disk migration"

                $pUpgrade = & $runProbe @{
                    currentDriveLetter = $substDrive
                    targetDriveLetter  = $substDrive
                    sizeGB             = 4
                    dynamic            = $true
                    minFreePct         = 10
                    isDriverUpgrade    = $true
                    maxStaticSizeGB    = 8
                }
                Assert-Equal $pUpgrade.inRamEligible $false "isDriverUpgrade must set inRamEligible=false"
                Assert-Equal $pUpgrade.onDisk.eligible $false "isDriverUpgrade must set onDisk.eligible=false"
                Assert-Equal $pUpgrade.inRamReason 'Data migration is not offered for AIM Toolkit driver upgrades.' "Item 8 driver-upgrade inRamReason mismatch"
            }
            finally {
                if ($null -eq $savedArgsB64) { Remove-Item Env:\CRB_PS_ARGS_B64 -ErrorAction SilentlyContinue } else { $env:CRB_PS_ARGS_B64 = $savedArgsB64 }
            }
        }
        finally {
            Reset-TestSubstBackingDir -BackingPath $script:substBacking
        }
    }

    Assert-Test "7. MoveDriveLetter dismounts newUpper and removes boot-<New>.cmd on Set-CrbVolumeBootHook failure, leaving oldUpper intact" {
        Reset-TestSubstBackingDir -BackingPath $script:substBacking
        $hookFailBacking = Join-Path $testRoot "hook_fail_subst"
        [System.IO.Directory]::CreateDirectory($hookFailBacking) | Out-Null
        $hookFailDrive = ''
        $hookFailMapped = $false
        $hkcuHook = "Software\CachedRamBuildTest_" + [Guid]::NewGuid().ToString("N")
        try {
            $hookFailDrive = New-TestSubstDrive -BackingPath $hookFailBacking -ExcludeLetters @($script:substDrive)
            $hookFailMapped = $true
            $hookBootDir = Join-Path $testRoot "hook_fail_boot"
            [System.IO.Directory]::CreateDirectory($hookBootDir) | Out-Null

            $hookChild = Invoke-ProvisionerDotSourcedChild @"
`$hive = [Microsoft.Win32.RegistryHive]::CurrentUser
`$aimTkSub = '$hkcuHook\AIM-tk'
`$oldDrv = '$($script:substDrive)'
`$newDrv = '$hookFailDrive'
`$bootDir = '$($hookBootDir.Replace("'", "''"))'
`$provInstallDir = '$($provDir.Replace("'", "''"))'
`$isAdminHook = ([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not `$isAdminHook) {
    function Set-CrbBootDirAcl { param([string]`$Path) }
}

Write-AimDriveRegistryKeys -DriveLetter `$oldDrv -SizeGB 4 -Dynamic 1 -BlockSizeExp 17 -Label 'OLDH' -RegistryHive `$hive -RegistrySubKey `$aimTkSub | Out-Null
Set-CrbVolumeBootHook -DriveLetter `$oldDrv -TempRelPath 'sub\temp' -RegistryHive `$hive -RegistrySubKey `$aimTkSub -BootDir `$bootDir -ProvisionerInstallDir `$provInstallDir -TestOnlyTrustSource | Out-Null
Write-AimDriveRegistryKeys -DriveLetter `$newDrv -SizeGB 4 -Dynamic 1 -BlockSizeExp 17 -Label 'NEWH' -RegistryHive `$hive -RegistrySubKey `$aimTkSub | Out-Null

`$script:dismounted = New-Object System.Collections.Generic.List[string]
function Test-AimLlSigned { }
function Assert-InstalledAimTrusted { param([switch]`$RefreshTrustedAimHashes, [string]`$ExpectedInstalledDigest='') }
function Assert-StaticCommitHeadroom { param([int]`$SizeGB, [int]`$Dynamic) }
function Assert-DriveUnoccupied { param([string]`$DriveLetter, [string]`$MessagePrefix='') }
function Invoke-MountAimVolume {
    param(`$DriveLetter, `$SizeGB, `$Dynamic, `$BlockSizeExp, `$Label, `$UserSid, `$WaitTimeoutSec, `$DefenderExclusionFlag, [switch]`$SkipPreMountChecks, [switch]`$SuppressStatusLine, [switch]`$AdminOnly, [string]`$TempRelPath='', [string]`$ProvisionerInstallDir='', [switch]`$TestOnlyTrustSource)
    return 0
}
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$false }
function Test-VolumeHasUserData { param([string]`$DriveLetter, [string]`$TempRelPath='') return `$false }
function Set-RamDiskSteadyStateAcl { param([string]`$DriveLetter, [string]`$TempRelPath='') }
function Test-RamDiskSteadyStateAcl { param([string]`$RootPath, [string]`$TempRelPath='', [switch]`$RequireLayoutDirs, [switch]`$SkipOwnerCheck) return [ordered]@{ compliant = `$true; reasons = @(); checkedPaths = @() } }
function Invoke-DismountAimVolume {
    param([string]`$DriveLetter, [switch]`$Force, `$RegistryHive=`$null, [string]`$RegistrySubKey='', [string]`$BootDir='')
    `$script:dismounted.Add(`$DriveLetter)
    if (`$null -ne `$RegistryHive -and -not [string]::IsNullOrWhiteSpace(`$RegistrySubKey)) {
        Remove-CrbVolumeBootHook -DriveLetter `$DriveLetter -RegistryHive `$RegistryHive -RegistrySubKey `$RegistrySubKey -BootDir `$BootDir
        Remove-AimDriveRegistryKeys -DriveLetter `$DriveLetter -RegistryHive `$RegistryHive -RegistrySubKey `$RegistrySubKey | Out-Null
    }
}
function Set-CrbVolumeBootHook {
    param([string]`$DriveLetter, [string]`$TempRelPath='', `$RegistryHive=`$null, [string]`$RegistrySubKey='', [string]`$BootDir='', [string]`$ProvisionerInstallDir='', [switch]`$TestOnlyTrustSource)
    if (`$DriveLetter -eq `$newDrv) {
        [System.IO.File]::WriteAllText((Join-Path `$BootDir "boot-`${newDrv}.cmd"), 'partial-boot-hook')
        throw 'BOOT_HOOK_FAIL'
    }
    return [pscustomobject]@{ Registered = `$true; Reason = '' }
}

`$Action = 'MoveDriveLetter'
`$OldDriveLetter = `$oldDrv
`$DriveLetter = `$newDrv
`$Label = 'NEWH'
`$SizeGB = 4
`$Dynamic = 1
`$BlockSizeExp = 17
`$UserSid = 'S-1-5-21-1-2-3'
`$TempRelPath = 'sub\temp'
`$SetDefenderExclusion = 0

`$threwBoot = `$false
try {
    Invoke-AimActionMoveDriveLetter -RegistryHive `$hive -RegistrySubKey `$aimTkSub -BootDir `$bootDir -ProvisionerInstallDir `$provInstallDir -TestOnlyTrustSource | Out-Null
}
catch {
    `$threwBoot = `$_.Exception.Message -match 'BOOT_HOOK_FAIL'
}
if (-not `$threwBoot) { throw 'Expected BOOT_HOOK_FAIL to propagate' }
if ((`$script:dismounted -notcontains `$newDrv) -or (`$script:dismounted -contains `$oldDrv)) {
    throw "Expected dismount of `$newDrv only, got: `$(`$script:dismounted -join ',')"
}
if ([System.IO.File]::Exists((Join-Path `$bootDir "boot-`${newDrv}.cmd"))) {
    throw 'Rollback must remove partial boot-<New>.cmd'
}
if (-not [System.IO.File]::Exists((Join-Path `$bootDir "boot-`${oldDrv}.cmd"))) {
    throw 'Rollback must preserve boot-<Old>.cmd'
}
`$akChk = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$aimTkSub, `$false)
if (`$akChk.GetValue("`${oldDrv}_RunObject", '') -ne (Join-Path `$bootDir "boot-`${oldDrv}.cmd") -or `$null -ne `$akChk.GetValue("`${newDrv}_RunObject", `$null)) {
    `$akChk.Close(); throw 'Rollback RunObject registry state mismatch'
}
`$akChk.Close()
Write-Output 'MOVE_BOOTHOOK_ROLLBACK_OK'
"@
            Assert-Equal $hookChild.ExitCode 0 "MoveDriveLetter boot-hook rollback child failed: $($hookChild.Output)"
            Assert-True ($hookChild.Output -match 'MOVE_BOOTHOOK_ROLLBACK_OK') "Expected MOVE_BOOTHOOK_ROLLBACK_OK"
        }
        finally {
            if ($hookFailMapped) { Remove-TestSubstDrive -DriveLetter $hookFailDrive }
            try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($hkcuHook, $false) } catch {}
            Reset-TestSubstBackingDir -BackingPath $script:substBacking
        }
    }

    Invoke-RegisteredCrbTests -Salt 'ProvisionerMigration'
}
finally {
    Close-TestRunspaceSession -Session $script:cliRunspaceSess
    try { Set-Location -LiteralPath $origPsLoc } catch {}
    try { [System.Environment]::CurrentDirectory = $origEnvCwd } catch {}
    if ($script:substMapped) {
        Remove-TestSubstDrive -DriveLetter $script:substDrive
    }
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $fixedTestRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-CrbTestSuite -SuiteName "Provisioner Migration & Rebuild"
