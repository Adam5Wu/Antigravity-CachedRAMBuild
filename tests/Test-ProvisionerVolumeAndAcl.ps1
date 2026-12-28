#Requires -Version 5.1
<#
.SYNOPSIS
    Provisioner volume registry schema, multi-disk guard, Defender/ShellHWDetection,
    active mutex, steady-state ACL & drift detection, AimDiskInventory contracts, and
    Wave 2 rootSubfolder real-ACL & relocation contract tests.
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

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_prov_va_" + [Guid]::NewGuid().ToString("N"))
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
$fixedTestRoot = Join-Path $fixedTempBase ("crb_test_prov_va_fixed_" + [Guid]::NewGuid().ToString("N"))
[System.IO.Directory]::CreateDirectory($testRoot) | Out-Null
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

    Assert-Test "1. Complete <Letter>_* registry schema (24 entries) & scoped cleanup names" {
        $spec = New-AimDriveRegistrySpec -DriveLetter 'r' -SizeGB 8 -Dynamic 1 -BlockSizeExp 17 -Label 'TEST_RAM'
        Assert-Equal $spec.DriveLetter 'R' "Spec DriveLetter"
        Assert-Equal $spec.Entries.Count 24 "Expected 24 R_* entries"

        $entryMap = @{}
        foreach ($e in $spec.Entries) {
            Assert-True ($e.Name.StartsWith('R_')) "Entry '$($e.Name)' must start with R_"
            $entryMap[$e.Name] = $e.Value
        }
        $expectedValues = @{
            'R_DriveSize'      = 8
            'R_Unit'           = 2
            'R_Dynamic'        = 1
            'R_FileSystem'     = 0
            'R_TempFolder'     = 0
            'R_Cluster'        = 0
            'R_Label'          = 'TEST_RAM'
            'R_QuickFormat'    = 1
            'R_Awealloc'       = 0
            'R_Removable'      = 0
            'R_SectorSize'     = 512
            'R_DynMethod'      = 0
            'R_CleanRatio'     = 10
            'R_CleanTimer'     = 10
            'R_MaxActivity'    = 10
            'R_BlockSize'      = 17
            'R_RDMountPoint'   = ''
            'R_RunObject'      = ''
            'R_ImageFile'      = ''
            'R_SyncFlags'      = 0
            'R_WantedDrive'    = 82
            'R_RDMountCurrent' = 1
            'R_WinBoot'        = 1
            'R_RDUseMP'        = 0
        }
        foreach ($k in $expectedValues.Keys) {
            Assert-True ($entryMap.ContainsKey($k)) "Missing entry $k"
            Assert-Equal $entryMap[$k] $expectedValues[$k] "Mismatch for $k"
        }
        $hasShellHw = @($spec.GlobalEntries | Where-Object { $_.Name -eq 'RunShellHWDetection' -and $_.Value -eq 1 })
        Assert-Equal $hasShellHw.Count 1 "GlobalEntries must include RunShellHWDetection=1"

        $existingNames = @('R_DriveSize', 'R_WantedDrive', 'S_DriveSize', 'S_WantedDrive', 'WantedDrive', 'DriveSize', 'RunShellHWDetection')
        $cleanR = @(Get-AimCleanupValueNames -DriveLetter 'R' -ExistingValueNames $existingNames -UnprefixedWantedDrive 82)
        Assert-True ($cleanR -contains 'R_DriveSize') "R cleanup includes R_DriveSize"
        Assert-True ($cleanR -contains 'WantedDrive') "R cleanup includes unprefixed WantedDrive when WantedDrive=82"
        Assert-True ($cleanR -contains 'DriveSize') "R cleanup includes unprefixed DriveSize when WantedDrive=82"
        Assert-True ($cleanR -notcontains 'S_DriveSize') "R cleanup must preserve S_DriveSize"
        Assert-True ($cleanR -notcontains 'RunShellHWDetection') "R cleanup must preserve RunShellHWDetection"

        $cleanS = @(Get-AimCleanupValueNames -DriveLetter 'S' -ExistingValueNames $existingNames -UnprefixedWantedDrive 82)
        Assert-True ($cleanS -contains 'S_DriveSize') "S cleanup includes S_DriveSize"
        Assert-True ($cleanS -notcontains 'R_DriveSize') "S cleanup must preserve R_DriveSize"
        Assert-True ($cleanS -notcontains 'WantedDrive') "S cleanup must preserve unprefixed WantedDrive=82"
        Assert-True ($cleanS -notcontains 'DriveSize') "S cleanup must preserve unprefixed DriveSize"
    }

    Assert-Test "2. Multi-disk guard (Get-OtherAimDisks), Test-CommandLineMatchesDrive & Test-AimRebootRequired" {
        $zeroDisks = @(Get-OtherAimDisks -ExcludeDriveLetter 'R' -RegistrySnapshot @{ R_WantedDrive = 82; WantedDrive = 82 } -AimListOutput "Mounted at R:\" -CimVirtualDisks @() -RamDynCommandLines @())
        Assert-Equal $zeroDisks.Count 0 "Exclude R with only R entries must yield 0 findings"

        $otherReg = @(Get-OtherAimDisks -ExcludeDriveLetter 'R' -RegistrySnapshot @{ R_WantedDrive = 82; S_WantedDrive = 83 } -AimListOutput "Mounted at R:\" -CimVirtualDisks @() -RamDynCommandLines @())
        Assert-True ((@($otherReg | Where-Object { $_.DriveLetter -eq 'S' })).Count -ge 1) "Expected S finding from S_WantedDrive"

        $otherAim = @(Get-OtherAimDisks -ExcludeDriveLetter 'R' -RegistrySnapshot @{} -AimListOutput "Mounted at S:\" -CimVirtualDisks @() -RamDynCommandLines @())
        Assert-True ((@($otherAim | Where-Object { $_.DriveLetter -eq 'S' })).Count -ge 1) "Expected S finding from aim_ll output"

        $otherCim = @(Get-OtherAimDisks -ExcludeDriveLetter 'R' -RegistrySnapshot @{} -AimListOutput "" -CimVirtualDisks @([pscustomobject]@{ DeviceID = '\\.\PHYSICALDRIVE2'; PNPDeviceID = 'VEN_ARSENAL&PROD_VIRTUAL'; DriveLetters = @('S') }) -RamDynCommandLines @())
        Assert-True ((@($otherCim | Where-Object { $_.DriveLetter -eq 'S' })).Count -ge 1) "Expected S finding from CIM"

        $otherProc = @(Get-OtherAimDisks -ExcludeDriveLetter 'R' -RegistrySnapshot @{} -AimListOutput "" -CimVirtualDisks @() -RamDynCommandLines @('"C:\Program Files\AIM Toolkit\RamDyn.exe" S:'))
        Assert-Equal $otherProc.Count 1 "Expected exact 1 finding (S, not C)"
        Assert-Equal $otherProc[0].DriveLetter 'S' "Expected S from RamDyn.exe command line"

        $backingSelf = @(Get-OtherAimDisks -ExcludeDriveLetter 'R' -RegistrySnapshot @{} -AimListOutput "" -CimVirtualDisks @() -RamDynCommandLines @('"D:\Program Files\AIM\RamDyn.exe" "C:\Temp\backing.img" R:'))
        Assert-Equal $backingSelf.Count 0 "Backing image path before R: must not yield false finding"

        $backingOther = @(Get-OtherAimDisks -ExcludeDriveLetter 'R' -RegistrySnapshot @{} -AimListOutput "" -CimVirtualDisks @() -RamDynCommandLines @('"D:\Program Files\AIM\RamDyn.exe" "C:\Temp\backing.img" S:'))
        Assert-Equal $backingOther.Count 1 "Backing image path before S: must report S finding"
        Assert-Equal $backingOther[0].DriveLetter 'S' "Expected S finding when backing image path precedes S:"

        Assert-True (Test-CommandLineMatchesDrive -CommandLine '"D:\Tools\RamDyn.exe" R:' -DriveLetter 'R') "Matches R:"

        $twoStepAimDir = Join-Path $testRoot "fake_aim_twostep"
        [System.IO.Directory]::CreateDirectory($twoStepAimDir) | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $twoStepAimDir 'aim_ll.exe'), 'MZ-fake')
        $twoStepChild = Invoke-ProvisionerDotSourcedChild @"
`$script:DefaultAimInstallDir = '$twoStepAimDir'
function Invoke-NativeProcess {
    param([string]`$FilePath, [string[]]`$Arguments, [string]`$WorkingDirectory='', [int]`$TimeoutMs=0)
    `$argStr = (`$Arguments -join ' ')
    if (`$argStr -eq '-l') {
        return [pscustomobject]@{ ExitCode = 0; StdOut = "Device number 000000`r`nDevice number 000001`r`n2 devices found.`r`n"; StdErr = '' }
    }
    if (`$argStr -eq '-l -u 000000') {
        return [pscustomobject]@{ ExitCode = 0; StdOut = "Device is \\.\PhysicalDrive1`r`n  Mounted at R:\`r`n"; StdErr = '' }
    }
    if (`$argStr -eq '-l -u 000001') {
        return [pscustomobject]@{ ExitCode = 0; StdOut = "No volumes attached. Disk could be offline or not partitioned.`r`n"; StdErr = '' }
    }
    return [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = "unexpected args: `$argStr" }
}
function Get-CimAimDisks {
    param([string]`$ExcludeDriveUpper='')
    return @([pscustomobject]@{ Source = 'CimDiskDrive'; DriveLetter = 'R'; Detail = 'Arsenal virtual disk \\.\PHYSICALDRIVE1 at R:' })
}
function Get-RamDynProcessDisks { param([string]`$ExcludeDriveUpper='') return @() }
function Get-AimRegistryDisks { param([string]`$ExcludeDriveUpper='', [hashtable]`$RegistrySnapshot=`$null) return @() }

`$fullOut = Get-AimLlFullListOutput -AimLlPath (Join-Path `$script:DefaultAimInstallDir 'aim_ll.exe')
`$dev0Matches = [regex]::Matches(`$fullOut, '(?im)^\s*Device\s+number\s+000000\b')
if (`$dev0Matches.Count -ne 1) { throw "Expected Device number 000000 exactly once, got `$(`$dev0Matches.Count): `$fullOut" }
`$listFindings = @(Get-AimListDisks -ExcludeDriveUpper '' -AimListOutput `$fullOut)
if ((@(`$listFindings | Where-Object { `$_.Source -eq 'AimLlMounted' -and `$_.DriveLetter -eq 'R' })).Count -ne 1) {
    throw 'Expected AimLlMounted finding for R'
}
`$otherListFindings = @(Get-AimListDisks -ExcludeDriveUpper 'R' -AimListOutput `$fullOut)
if ((@(`$otherListFindings | Where-Object { `$_.Source -eq 'AimLlDevice' })).Count -ne 1) {
    throw 'Expected AimLlDevice finding for drive-letterless unit 000001 when excluding R'
}
if (-not (Test-ActiveAimVolume -DriveLetter 'R')) {
    throw 'Test-ActiveAimVolume must return true for R when aim_ll -l -u and CIM both report R'
}
function Get-Service { param([string]`$Name='', [string]`$ErrorAction='') return [pscustomobject]@{ Status = 'Running' } }
if (Test-AimRebootRequired -MountSucceeded:`$false -PendingFileRenameOperations @() -PhdskmntPnpErrorCodes @()) {
    throw 'Test-AimRebootRequired must return false when mocked phdskmnt service is Running'
}
Write-Output 'TWO_STEP_AIMLL_OK'
"@
        Assert-Equal $twoStepChild.ExitCode 0 "Two-step aim_ll enumeration child failed: $($twoStepChild.Output)"
        Assert-True ($twoStepChild.Output -match 'TWO_STEP_AIMLL_OK') "Expected TWO_STEP_AIMLL_OK"
        Assert-True (-not (Test-CommandLineMatchesDrive -CommandLine '"D:\Tools\RamDyn.exe" R:' -DriveLetter 'D')) "Must NOT match executable D:"
        Assert-True (-not (Test-CommandLineMatchesDrive -CommandLine '"D:\Tools\RamDyn.exe" R:' -DriveLetter 'S')) "Must NOT match S:"
        Assert-True (Test-CommandLineMatchesDrive -CommandLine 'R:' -DriveLetter 'R') "Bare drive arg preserved"

        Assert-True (Test-AimRebootRequired -MountSucceeded:$true -PendingFileRenameOperations @('\??\C:\Windows\System32\drivers\phdskmnt.sys')) "phdskmnt rename triggers reboot"
        Assert-True (Test-AimRebootRequired -MountSucceeded:$true -PendingFileRenameOperations @('\??\C:\Program Files\AIM Toolkit\aim_ll.exe')) "AIM Toolkit rename triggers reboot"
        Assert-True (-not (Test-AimRebootRequired -MountSucceeded:$true -PendingFileRenameOperations @('\??\C:\Users\adam\AppData\Local\Temp\foo.dll'))) "Unrelated temp rename must not trigger reboot"
        Assert-True (Test-AimRebootRequired -MountSucceeded:$false -PendingFileRenameOperations @() -PhdskmntStatus 'Stopped' -PhdskmntPnpErrorCodes @()) "Stopped phdskmnt on failed mount triggers reboot"
        Assert-True (Test-AimRebootRequired -MountSucceeded:$false -PendingFileRenameOperations @() -PhdskmntStatus 'Running' -PhdskmntPnpErrorCodes @(14)) "PnP error 14 on failed mount triggers reboot"
    }

    Assert-Test "3. Defender drive check, ShellHWDetection start-type preservation, Format-NativeProcessArgument, HKCU reg CRUD & Provisioner mutex" {
        $defChild = Invoke-ProvisionerDotSourcedChild @"
function Test-ActiveAimVolume { param([string]`$DriveLetter) return `$false }
function Test-ManagedAimDriveRegistry { param([string]`$DriveLetter) return `$false }
`$refused = `$false
try {
    Set-DefenderPathExclusion -DriveLetter 'Z' -Enable | Out-Null
} catch {
    `$refused = `$_.Exception.Message -match 'not an active AIM virtual volume'
}
if (-not `$refused) { throw 'Set-DefenderPathExclusion did not refuse non-AIM drive' }
Write-Output 'DEFENDER_GUARD_OK'
"@
        Assert-Equal $defChild.ExitCode 0 "Defender guard child failed: $($defChild.Output)"
        Assert-True ($defChild.Output -match 'DEFENDER_GUARD_OK') "Expected DEFENDER_GUARD_OK"

        Assert-Equal (Format-NativeProcessArgument -Argument "") '""' "Empty arg quoting"
        Assert-Equal (Format-NativeProcessArgument -Argument "plain") "plain" "Plain arg"
        Assert-Equal (Format-NativeProcessArgument -Argument "hello world") '"hello world"' "Space arg"
        Assert-Equal (Format-NativeProcessArgument -Argument 'a"b') '"a\"b"' "Embedded quote"
        Assert-Equal (Format-NativeProcessArgument -Argument 'C:\my dir\') '"C:\my dir\\"' "Trailing backslash with space"
        Assert-Equal (Format-NativeProcessArgument -Argument 'a\"b') '"a\\\"b"' "Backslash before quote"
        Assert-Equal (Format-NativeProcessArguments -Arguments @("p", "", "a b")) 'p "" "a b"' "Joined args"

        $hkcuBase = "Software\CachedRamBuildTest_" + [Guid]::NewGuid().ToString("N")
        $hkcuAimSub = "$hkcuBase\AIM-tk"
        $hkcuShwSub = "$hkcuBase\ShellHWDetection"
        try {
            $specW = Write-AimDriveRegistryKeys -DriveLetter 'R' -SizeGB 6 -Dynamic 1 -BlockSizeExp 17 -Label 'TESTHKCU' -RegistryHive CurrentUser -RegistrySubKey $hkcuAimSub
            Assert-Equal $specW.Entries.Count 24 "HKCU write 24 entries"
            Write-AimDriveRegistryKeys -DriveLetter 'S' -SizeGB 2 -Dynamic 0 -BlockSizeExp 16 -Label 'OTHER' -RegistryHive CurrentUser -RegistrySubKey $hkcuAimSub | Out-Null

            $deletedR = @(Remove-AimDriveRegistryKeys -DriveLetter 'R' -RegistryHive CurrentUser -RegistrySubKey $hkcuAimSub)
            Assert-True ($deletedR -contains 'R_DriveSize') "R_DriveSize must be deleted"
            $hkcuAimKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($hkcuAimSub, $false)
            try {
                Assert-Equal ($hkcuAimKey.GetValue('R_DriveSize', $null)) $null "R_DriveSize must be gone"
                Assert-Equal ([int]($hkcuAimKey.GetValue('S_DriveSize', 0))) 2 "S_DriveSize must remain"
            }
            finally {
                if ($null -ne $hkcuAimKey) { $hkcuAimKey.Close() }
            }

            $shwKey = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($hkcuShwSub, $true)
            $shwKey.SetValue('Start', 4, [Microsoft.Win32.RegistryValueKind]::DWord)
            $shwKey.Close()
            $savedDisabled = Save-ShellHWDetectionOriginalStart -RegistryHive CurrentUser -AimRegistrySubKey $hkcuAimSub -ShellHwServiceSubKey $hkcuShwSub
            Assert-Equal $savedDisabled 4 "Saved disabled start type"
            $shwKey2 = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($hkcuShwSub, $true)
            $shwKey2.SetValue('Start', 3, [Microsoft.Win32.RegistryValueKind]::DWord)
            $shwKey2.Close()
            Assert-Equal (Save-ShellHWDetectionOriginalStart -RegistryHive CurrentUser -AimRegistrySubKey $hkcuAimSub -ShellHwServiceSubKey $hkcuShwSub) 4 "Save must preserve first recorded start type"

            $restDis = Restore-ShellHWDetectionOriginalStart -RegistryHive CurrentUser -AimRegistrySubKey $hkcuAimSub -ShellHwServiceSubKey $hkcuShwSub
            Assert-Equal $restDis.RestoredStart 4 "RestoredStart=4"
            Assert-Equal $restDis.StartMode 'disabled' "StartMode=disabled"
            Assert-Equal $restDis.StartedService $false "Disabled must NOT start service"
            $shwCheckDis = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($hkcuShwSub, $false)
            Assert-Equal ([int]$shwCheckDis.GetValue('Start', -1)) 4 "HKCU Start must be restored to 4"
            $shwCheckDis.Close()

            $shwKey3 = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($hkcuShwSub, $true)
            $shwKey3.SetValue('Start', 2, [Microsoft.Win32.RegistryValueKind]::DWord)
            $shwKey3.Close()
            Assert-Equal (Save-ShellHWDetectionOriginalStart -RegistryHive CurrentUser -AimRegistrySubKey $hkcuAimSub -ShellHwServiceSubKey $hkcuShwSub) 2 "Saved auto start type"
            $restAuto = Restore-ShellHWDetectionOriginalStart -RegistryHive CurrentUser -AimRegistrySubKey $hkcuAimSub -ShellHwServiceSubKey $hkcuShwSub
            Assert-Equal $restAuto.StartMode 'auto' "StartMode=auto"
            Assert-Equal $restAuto.StartedService $true "Auto must indicate StartedService=true"
        }
        finally {
            try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($hkcuBase, $false) } catch {}
        }

        $curSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $probeMutexScript = Join-Path $repoRoot "sidecars\manager\ps\probe-provisioner-mutex.ps1"
        Invoke-WithProvisionerMutexTestLock {
            $mHandle = Enter-ProvisionerActiveMutex -UserSid $curSid
            $localFallbackMutex = $null
            try {
                if ($mHandle.Name -like 'Global\*') {
                    $localCreated = $false
                    $localFallbackMutex = New-Object System.Threading.Mutex($true, "Local\$($script:ProvisionerActiveMutexName)", [ref]$localCreated)
                }
                $probeHeldRes = Invoke-InRunspaceSession -Session $script:cliRunspaceSess -CaptureConsoleStreams -ScriptText "& '$($probeMutexScript.Replace("'", "''"))'"
                Assert-Equal $probeHeldRes.ExitCode 0 "probe-provisioner-mutex.ps1 failed while held: $($probeHeldRes.Output)"
                $probeHeld = $probeHeldRes.Output | ConvertFrom-Json
                Assert-Equal ([bool]$probeHeld.held) $true "probe-provisioner-mutex.ps1 must see held=true while provisioner mutex is held"

                $secondRes = Invoke-ProvisionerDotSourcedChild @"
try {
    Enter-ProvisionerActiveMutex -UserSid '$curSid' | Out-Null
    throw 'SECOND_MUTEX_SHOULD_FAIL'
} catch {
    if (`$_.Exception.Message -notmatch 'already active') { throw "Unexpected error: `$(`$_.Exception.Message)" }
}
Write-Output 'MUTEX_BUSY_OK'
"@
                Assert-Equal $secondRes.ExitCode 0 "Concurrent provisioner mutex probe failed: $($secondRes.Output)"
                Assert-True ($secondRes.Output -match 'MUTEX_BUSY_OK') "Expected MUTEX_BUSY_OK"

                $mTestHandle = Enter-ProvisionerActiveMutex -UserSid $curSid -TestOnlyTrustSource
                try {
                    Assert-Equal $mTestHandle.Name "Local\$($script:ProvisionerActiveMutexName)-Test" "Expected isolated -TestOnlyTrustSource mutex name"
                    $secondTestRes = Invoke-ProvisionerDotSourcedChild @"
try {
    Enter-ProvisionerActiveMutex -UserSid '$curSid' -TestOnlyTrustSource | Out-Null
    throw 'SECOND_TEST_MUTEX_SHOULD_FAIL'
} catch {
    if (`$_.Exception.Message -notmatch 'already active') { throw "Unexpected error: `$(`$_.Exception.Message)" }
}
Write-Output 'TEST_MUTEX_BUSY_OK'
"@
                    Assert-Equal $secondTestRes.ExitCode 0 "Concurrent -TestOnlyTrustSource mutex probe failed: $($secondTestRes.Output)"
                    Assert-True ($secondTestRes.Output -match 'TEST_MUTEX_BUSY_OK') "Expected TEST_MUTEX_BUSY_OK"
                }
                finally {
                    Exit-ProvisionerActiveMutex -Handle $mTestHandle
                }
            }
            finally {
                if ($null -ne $localFallbackMutex) {
                    try { $localFallbackMutex.ReleaseMutex() } catch {}
                    try { $localFallbackMutex.Dispose() } catch {}
                }
                Exit-ProvisionerActiveMutex -Handle $mHandle
            }

            $probeFreeRes = Invoke-InRunspaceSession -Session $script:cliRunspaceSess -CaptureConsoleStreams -ScriptText "& '$($probeMutexScript.Replace("'", "''"))'"
            Assert-Equal $probeFreeRes.ExitCode 0 "probe-provisioner-mutex.ps1 failed after release: $($probeFreeRes.Output)"
            $probeFree = $probeFreeRes.Output | ConvertFrom-Json
            Assert-Equal ([bool]$probeFree.held) $false "probe-provisioner-mutex.ps1 must report held=false after release"

            $mHandle2 = Enter-ProvisionerActiveMutex -UserSid $curSid
            Exit-ProvisionerActiveMutex -Handle $mHandle2
        }
    }

    Assert-Test "4. Amendments A/B/C: admin-only staging ACL, steady-state ACL & drift detection, multi-entry SHA256SUMS.txt" {
        $amTestDir = Join-Path $testRoot "amendments_abc"
        $invForeignBacking = Join-Path $amTestDir "inv_foreign_subst"
        Reset-TestSubstBackingDir -BackingPath $script:substBacking
        $invForeignMapped = $false
        $invForeignDrive = ''
        $t22Sess = New-TestRunspaceSession
        try {
            $null = Invoke-InRunspaceSession -Session $t22Sess -CaptureConsoleStreams -ScriptText "Add-Type -AssemblyName System.ServiceProcess; . '$($provPath.Replace("'", "''"))' -TestOnlyTrustSource"
            [System.IO.Directory]::CreateDirectory($amTestDir) | Out-Null

            $amChild = Invoke-InRunspaceSession -Session $t22Sess -CaptureConsoleStreams -ScriptText @"
`$utf8 = New-Object System.Text.UTF8Encoding(`$false)
`$zHash = ('a' * 64)
`$pHash = ('b' * 64)
`$cHash = ('c' * 64)
`$sumsRaw = "`${zHash}  CRB-Provisioner.zip`n`${pHash}  cached-ram-build-v3.0.0.zip`n`${cHash}  trusted-aim-releases.json`n"
`$sumsMap = Read-VerifiedSha256Sums -SumsBytes (`$utf8.GetBytes(`$sumsRaw))
if (`$sumsMap['CRB-Provisioner.zip'] -ne `$zHash.ToUpperInvariant()) { throw 'Multi-entry sums zip mismatch' }
if (`$sumsMap['cached-ram-build-v3.0.0.zip'] -ne `$pHash.ToUpperInvariant()) { throw 'Multi-entry sums plugin entry missing' }
if (`$sumsMap['trusted-aim-releases.json'] -ne `$cHash.ToUpperInvariant()) { throw 'Multi-entry sums catalog mismatch' }

`$stgBase = Join-Path '$($amTestDir.Replace("'", "''"))' 'stg_base'
[System.IO.Directory]::CreateDirectory(`$stgBase) | Out-Null
`$testSid = 'S-1-5-21-11111-22222-33333-1001'
`$runDir = New-OnDiskStagingRunDir -StagingBase `$stgBase -UserSid `$testSid
`$runAcl = [System.IO.Directory]::GetAccessControl(`$runDir)
if (-not `$runAcl.AreAccessRulesProtected) { throw 'OnDisk runDir must disable ACL inheritance' }
`$runSids = @(`$runAcl.GetAccessRules(`$true, `$false, [System.Security.Principal.SecurityIdentifier]) | ForEach-Object { `$_.IdentityReference.Value })
if (`$runSids -contains `$testSid) { throw 'OnDisk runDir must NOT grant UserSid during migration' }
if ((`$runSids -notcontains 'S-1-5-18') -or (`$runSids -notcontains 'S-1-5-32-544')) { throw 'OnDisk runDir must grant SYSTEM and Administrators' }

Grant-OnDiskStagingRecoveryAccess -RunStagingDir `$runDir -UserSid `$testSid
`$recAcl = [System.IO.Directory]::GetAccessControl(`$runDir)
`$recSids = @(`$recAcl.GetAccessRules(`$true, `$false, [System.Security.Principal.SecurityIdentifier]) | ForEach-Object { `$_.IdentityReference.Value })
if (`$recSids -notcontains `$testSid) { throw 'Recovery grant must add UserSid after stop' }

[System.IO.Directory]::SetAccessControl(`$runDir, (New-Object System.Security.AccessControl.DirectorySecurity))

`$aclRoot = Join-Path '$($amTestDir.Replace("'", "''"))' 'ram_acl_root'
[System.IO.Directory]::CreateDirectory(`$aclRoot) | Out-Null
Set-CrbDirectorySteadyStateAcl -Path `$aclRoot
foreach (`$sub in @('builds', 'cache', 'plugins')) {
    `$sp = Join-Path `$aclRoot `$sub
    [System.IO.Directory]::CreateDirectory(`$sp) | Out-Null
    Set-CrbDirectorySteadyStateAcl -Path `$sp
}
`$tp = Join-Path `$aclRoot 'temp'
[System.IO.Directory]::CreateDirectory(`$tp) | Out-Null
Set-CrbDirectorySteadyStateAcl -Path `$tp -IsTempDir

`$testsDir = Join-Path `$aclRoot 'tests'
[System.IO.Directory]::CreateDirectory(`$testsDir) | Out-Null
Set-CrbDirectorySteadyStateAcl -Path `$testsDir -DirectoryRole 'PrivateUserParent'

`$testsLocksDir = Join-Path `$testsDir '.locks'
[System.IO.Directory]::CreateDirectory(`$testsLocksDir) | Out-Null
Set-CrbDirectorySteadyStateAcl -Path `$testsLocksDir -DirectoryRole 'SharedLocksDir'

`$threwConflict = `$false
try {
    Set-CrbDirectorySteadyStateAcl -Path `$testsDir -IsTempDir -DirectoryRole 'Standard'
} catch {
    `$threwConflict = `$_.Exception.Message -match 'Conflicting parameters'
}
if (-not `$threwConflict) { throw 'Expected conflicting -IsTempDir/-DirectoryRole error' }

`$chkOk = Test-RamDiskSteadyStateAcl -RootPath `$aclRoot -RequireLayoutDirs -SkipOwnerCheck
if (-not `$chkOk.compliant) { throw ("Expected compliant steady-state ACL, got: " + (`$chkOk.reasons -join '; ')) }
if (`$chkOk.issues.Count -ne 0 -or `$chkOk.reasons.Count -ne 0) { throw 'Expected zero issues and zero reasons on compliant ACL' }
foreach (`$expectedChecked in @(`$tp, `$testsDir, `$testsLocksDir)) {
    if (`$chkOk.checkedPaths -notcontains `$expectedChecked) { throw "checkedPaths missing '`$expectedChecked'" }
}

`$inhNone = [System.Security.AccessControl.InheritanceFlags]::None
`$inhOiCi = ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)
`$propNone = [System.Security.AccessControl.PropagationFlags]::None
`$allowType = [System.Security.AccessControl.AccessControlType]::Allow
`$authSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-11')
`$expectedPrivateBits = [int64]0x200A4L

foreach (`$privDir in @(`$tp, `$testsDir)) {
    `$privAcl = [System.IO.Directory]::GetAccessControl(
        `$privDir,
        ([System.Security.AccessControl.AccessControlSections]::Owner -bor [System.Security.AccessControl.AccessControlSections]::Access)
    )
    `$authRules = @(`$privAcl.GetAccessRules(`$true, `$false, [System.Security.Principal.SecurityIdentifier]) | Where-Object { `$_.IdentityReference.Value -eq 'S-1-5-11' })
    if (`$authRules.Count -ne 1) { throw "Expected exactly 1 S-1-5-11 ACE on '`$privDir', got `$(`$authRules.Count)" }
    `$rPriv = ([int64][int]`$authRules[0].FileSystemRights) -band 0xFFFFFFFFL
    if (`$authRules[0].InheritanceFlags -ne `$inhNone -or `$authRules[0].PropagationFlags -ne `$propNone) {
        throw "PrivateUserParent S-1-5-11 ACE must be InheritanceFlags::None on '`$privDir'"
    }
    if ((`$rPriv -band `$expectedPrivateBits) -ne `$expectedPrivateBits) {
        throw ("PrivateUserParent missing CreateDirectories|Traverse|ReadAttributes|ReadPermissions on '`$privDir': 0x" + `$rPriv.ToString('X'))
    }
    if ((`$rPriv -band [int64]0x9L) -ne 0) {
        throw ("PrivateUserParent must not grant ListDirectory|ReadExtendedAttributes (0x9) on '`$privDir': 0x" + `$rPriv.ToString('X'))
    }
    `$singlePrivReasons = @(Test-CrbSingleSteadyStateAclTarget -TargetPath `$privDir -DirectoryRole 'PrivateUserParent' -SkipOwnerCheck)
    if (`$singlePrivReasons.Count -ne 0) { throw ("PrivateUserParent audit failed on '`$privDir': " + (`$singlePrivReasons -join '; ')) }
}

foreach (`$badBit in @([System.Security.AccessControl.FileSystemRights]::ListDirectory, [System.Security.AccessControl.FileSystemRights]::ReadExtendedAttributes)) {
    `$dPriv = [System.IO.Directory]::GetAccessControl(`$testsDir)
    `$dPriv.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(`$authSid, `$badBit, `$inhNone, `$propNone, `$allowType)))
    [System.IO.Directory]::SetAccessControl(`$testsDir, `$dPriv)
    `$rBad = @(Test-CrbSingleSteadyStateAclTarget -TargetPath `$testsDir -DirectoryRole 'PrivateUserParent' -SkipOwnerCheck)
    if (`$rBad.Count -eq 0 -or (`$rBad -join ';') -notmatch 'list/read-extended-attributes') {
        throw "Expected 0x9L drift rejection for `$badBit on tests/ (got: `$(`$rBad -join '; '))"
    }
    Set-CrbDirectorySteadyStateAcl -Path `$testsDir -DirectoryRole 'PrivateUserParent'
}

`$dPrivInh = [System.IO.Directory]::GetAccessControl(`$testsDir)
`$dPrivInh.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(`$authSid, ([System.Security.AccessControl.FileSystemRights]::CreateDirectories -bor [System.Security.AccessControl.FileSystemRights]::ReadPermissions), [System.Security.AccessControl.InheritanceFlags]::ContainerInherit, `$propNone, `$allowType)))
[System.IO.Directory]::SetAccessControl(`$testsDir, `$dPrivInh)
`$rPrivInh = @(Test-CrbSingleSteadyStateAclTarget -TargetPath `$testsDir -DirectoryRole 'PrivateUserParent' -SkipOwnerCheck)
if (`$rPrivInh.Count -eq 0 -or (`$rPrivInh -join ';') -notmatch 'non-inheritable') {
    throw "Expected inheritable ACE rejection on PrivateUserParent (got: `$(`$rPrivInh -join '; '))"
}

Set-CrbDirectorySteadyStateAcl -Path `$testsDir -DirectoryRole 'PrivateUserParent'
`$dNoReadPerms = [System.IO.Directory]::GetAccessControl(`$testsDir)
foreach (`$ar in @(`$dNoReadPerms.GetAccessRules(`$true, `$false, [System.Security.Principal.SecurityIdentifier]) | Where-Object { `$_.IdentityReference.Value -eq 'S-1-5-11' })) {
    [void]`$dNoReadPerms.RemoveAccessRule(`$ar)
}
`$noRpRights = ([System.Security.AccessControl.FileSystemRights]::CreateDirectories -bor [System.Security.AccessControl.FileSystemRights]::Traverse -bor [System.Security.AccessControl.FileSystemRights]::ReadAttributes)
`$dNoReadPerms.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(`$authSid, `$noRpRights, `$inhNone, `$propNone, `$allowType)))
[System.IO.Directory]::SetAccessControl(`$testsDir, `$dNoReadPerms)
`$rNoRp = @(Test-CrbSingleSteadyStateAclTarget -TargetPath `$testsDir -DirectoryRole 'PrivateUserParent' -SkipOwnerCheck)
if (`$rNoRp.Count -eq 0 -or (`$rNoRp -join ';') -notmatch 'ReadPermissions') {
    throw "Expected missing ReadPermissions rejection on PrivateUserParent (got: `$(`$rNoRp -join '; '))"
}
Set-CrbDirectorySteadyStateAcl -Path `$testsDir -DirectoryRole 'PrivateUserParent'

`$locksAcl = [System.IO.Directory]::GetAccessControl(`$testsLocksDir, ([System.Security.AccessControl.AccessControlSections]::Owner -bor [System.Security.AccessControl.AccessControlSections]::Access))
`$locksAuthRules = @(`$locksAcl.GetAccessRules(`$true, `$false, [System.Security.Principal.SecurityIdentifier]) | Where-Object { `$_.IdentityReference.Value -eq 'S-1-5-11' })
`$foundOiCiRx = `$false
`$foundNonInhCreateFiles = `$false
foreach (`$lr in `$locksAuthRules) {
    `$lrBits = ([int64][int]`$lr.FileSystemRights) -band 0xFFFFFFFFL
    if ((`$lrBits -band [int64]0x4L) -ne 0) {
        throw 'SharedLocksDir S-1-5-11 must never grant CreateDirectories (0x4)'
    }
    if ((`$lr.InheritanceFlags -eq `$inhOiCi) -and ((`$lrBits -band [int64]0x200A9L) -eq [int64]0x200A9L) -and ((`$lrBits -band [int64]0x2L) -eq 0)) {
        `$foundOiCiRx = `$true
    }
    if ((`$lr.InheritanceFlags -eq `$inhNone) -and ((`$lrBits -band [int64]0x2L) -eq [int64]0x2L)) {
        `$foundNonInhCreateFiles = `$true
    }
}
if (-not `$foundOiCiRx) { throw 'SharedLocksDir missing Authenticated Users (OI)(CI)(RX) ACE' }
if (-not `$foundNonInhCreateFiles) { throw 'SharedLocksDir missing non-inheritable Authenticated Users CreateFiles (0x2) ACE' }

`$dLocksInh2 = [System.IO.Directory]::GetAccessControl(`$testsLocksDir)
`$dLocksInh2.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(`$authSid, [System.Security.AccessControl.FileSystemRights]::CreateFiles, [System.Security.AccessControl.InheritanceFlags]::ObjectInherit, `$propNone, `$allowType)))
[System.IO.Directory]::SetAccessControl(`$testsLocksDir, `$dLocksInh2)
`$rLocksInh2 = @(Test-CrbSingleSteadyStateAclTarget -TargetPath `$testsLocksDir -DirectoryRole 'SharedLocksDir' -SkipOwnerCheck)
if (`$rLocksInh2.Count -eq 0 -or (`$rLocksInh2 -join ';') -notmatch 'must not inherit') {
    throw "Expected inheritable CreateFiles (0x2) rejection on SharedLocksDir (got: `$(`$rLocksInh2 -join '; '))"
}
Set-CrbDirectorySteadyStateAcl -Path `$testsLocksDir -DirectoryRole 'SharedLocksDir'

`$dLocksCd = [System.IO.Directory]::GetAccessControl(`$testsLocksDir)
`$dLocksCd.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(`$authSid, [System.Security.AccessControl.FileSystemRights]::CreateDirectories, `$inhNone, `$propNone, `$allowType)))
[System.IO.Directory]::SetAccessControl(`$testsLocksDir, `$dLocksCd)
`$rLocksCd = @(Test-CrbSingleSteadyStateAclTarget -TargetPath `$testsLocksDir -DirectoryRole 'SharedLocksDir' -SkipOwnerCheck)
if (`$rLocksCd.Count -eq 0 -or (`$rLocksCd -join ';') -notmatch 'CreateDirectories') {
    throw "Expected CreateDirectories rejection on SharedLocksDir (got: `$(`$rLocksCd -join '; '))"
}
Set-CrbDirectorySteadyStateAcl -Path `$testsLocksDir -DirectoryRole 'SharedLocksDir'

`$buildsPath = Join-Path `$aclRoot 'builds'
`$dBuildsCf = [System.IO.Directory]::GetAccessControl(`$buildsPath)
`$dBuildsCf.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(`$authSid, [System.Security.AccessControl.FileSystemRights]::CreateFiles, `$inhNone, `$propNone, `$allowType)))
[System.IO.Directory]::SetAccessControl(`$buildsPath, `$dBuildsCf)
`$rBuildsCf = @(Test-CrbSingleSteadyStateAclTarget -TargetPath `$buildsPath -DirectoryRole 'Standard' -SkipOwnerCheck)
if (`$rBuildsCf.Count -eq 0) { throw 'Standard role must still reject CreateFiles (0x2)' }
Set-CrbDirectorySteadyStateAcl -Path `$buildsPath

`$sampleLockFile = Join-Path `$testsLocksDir '1234-133800000000000000-test-deadbeef.json'
[System.IO.File]::WriteAllText(`$sampleLockFile, '{"kind":"test"}', `$utf8)
try {
    `$lockFileAcl = [System.IO.File]::GetAccessControl(`$sampleLockFile)
    `$curIdentity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    `$curUserSid = `$curIdentity.User.Value
    `$isAdmin = ([System.Security.Principal.WindowsPrincipal]::new(`$curIdentity)).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    `$fileOwnerSid = `$lockFileAcl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    if (-not (`$fileOwnerSid -eq `$curUserSid -or (`$isAdmin -and `$fileOwnerSid -eq 'S-1-5-32-544'))) {
        throw "Unexpected lock file owner '`$fileOwnerSid' (expected '`$curUserSid' or 'S-1-5-32-544' when elevated)"
    }
    `$lockRules = @(`$lockFileAcl.GetAccessRules(`$true, `$true, [System.Security.Principal.SecurityIdentifier]))
    `$lockAuthRules = @(`$lockRules | Where-Object { `$_.IdentityReference.Value -eq 'S-1-5-11' })
    if (`$lockAuthRules.Count -eq 0) { throw 'Child lock file must inherit Authenticated Users RX for cross-user lock visibility' }
    foreach (`$la in `$lockAuthRules) {
        `$laBits = ([int64][int]`$la.FileSystemRights) -band 0xFFFFFFFFL
        if ((`$laBits -band [int64]0xD0156L) -ne 0) {
            throw ("Cross-user lock file must NOT grant Authenticated Users write/append/delete rights (bits=0x" + `$laBits.ToString('X') + ')')
        }
        if ((`$laBits -band [int64]0x200A9L) -ne [int64]0x200A9L) {
            throw ("Cross-user lock file must grant Authenticated Users ReadAndExecute (bits=0x" + `$laBits.ToString('X') + ')')
        }
    }
    `$ownerFull = @(`$lockRules | Where-Object { `$_.IdentityReference.Value -eq `$fileOwnerSid -and ((([int64][int]`$_.FileSystemRights) -band [int64]0x1F01FFL) -eq [int64]0x1F01FFL) })
    if (`$ownerFull.Count -eq 0) {
        throw "Creator/owner '`$fileOwnerSid' must receive FullControl on own lock file via CREATOR OWNER:(OI)(CI)(IO)F"
    }
}
finally {
    if ([System.IO.File]::Exists(`$sampleLockFile)) { [System.IO.File]::Delete(`$sampleLockFile) }
}

`$driftedSec = [System.IO.Directory]::GetAccessControl(`$aclRoot)
`$driftedSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(([System.Security.Principal.SecurityIdentifier]`$testSid), 'FullControl', `$inhOiCi, 'None', 'Allow')))
[System.IO.Directory]::SetAccessControl(`$aclRoot, `$driftedSec)
`$chkDrift1 = Test-RamDiskSteadyStateAcl -RootPath `$aclRoot -RequireLayoutDirs -SkipOwnerCheck
if (`$chkDrift1.compliant) { throw 'Expected drift when non-admin SID granted FullControl on root' }
if (`$chkDrift1.issues.Count -eq 0 -or (`$chkDrift1.issues -join '|') -ne (`$chkDrift1.reasons -join '|')) { throw 'Test-RamDiskSteadyStateAcl must populate matching reasons and issues arrays' }

`$cfgTmpPath = Join-Path '$($amTestDir.Replace("'", "''"))' 'cfg_temprel.json'
[System.IO.File]::WriteAllText(`$cfgTmpPath, '{"schemaVersion":1,"volume":{"driveLetter":"r"},"build":{"rootSubfolder":"crb/sub"}}', `$utf8)
`$relInfo = Get-CrbConfiguredTempRelInfo -ConfigPath `$cfgTmpPath
if (`$relInfo.DriveLetter -ne 'R' -or `$relInfo.TempRelPath -ne 'crb\sub\temp') { throw ("Unexpected TempRelInfo: " + `$relInfo.DriveLetter + ' / ' + `$relInfo.TempRelPath) }

Set-CrbDirectorySteadyStateAcl -Path `$aclRoot
`$tempDrift = [System.IO.Directory]::GetAccessControl(`$tp)
`$tempDrift.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(([System.Security.Principal.SecurityIdentifier]'S-1-5-11'), 'ReadAndExecute', `$inhOiCi, 'None', 'Allow')))
[System.IO.Directory]::SetAccessControl(`$tp, `$tempDrift)
`$chkDrift2 = Test-RamDiskSteadyStateAcl -RootPath `$aclRoot -RequireLayoutDirs -SkipOwnerCheck
if (`$chkDrift2.compliant) { throw 'Expected drift when Authenticated Users granted ReadAndExecute on temp/' }

Write-Output 'AMENDMENTS_ABC_OK'
"@
            Assert-Equal $amChild.ExitCode 0 "Amendments A/B/C test failed: $($amChild.Output)"
            Assert-True ($amChild.Output -match 'AMENDMENTS_ABC_OK') "Expected AMENDMENTS_ABC_OK"

            $actDrive = $script:substDrive
            [System.IO.Directory]::CreateDirectory($invForeignBacking) | Out-Null
            $invForeignDrive = New-TestSubstDrive -BackingPath $invForeignBacking -ExcludeLetters @($actDrive)
            $invForeignMapped = $true

            Set-CrbDirectorySteadyStateAcl -Path "${actDrive}:\"
            foreach ($sub in @('builds', 'cache', 'plugins')) {
                $sp = "${actDrive}:\${sub}"
                [System.IO.Directory]::CreateDirectory($sp) | Out-Null
                Set-CrbDirectorySteadyStateAcl -Path $sp
            }
            $actTemp = "${actDrive}:\temp"
            [System.IO.Directory]::CreateDirectory($actTemp) | Out-Null
            Set-CrbDirectorySteadyStateAcl -Path $actTemp -DirectoryRole 'PrivateUserParent'

            Set-CrbDirectorySteadyStateAcl -Path "${invForeignDrive}:\"

            $invCfgPath = Join-Path $amTestDir "inv_active_cfg.json"
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText($invCfgPath, "{`"schemaVersion`":1,`"volume`":{`"driveLetter`":`"$actDrive`"},`"build`":{`"rootSubfolder`":`"`"}}", $utf8NoBom)

            $invChild = Invoke-InRunspaceSession -Session $t22Sess -CaptureConsoleStreams -ScriptText @"
`$actDrv = '$actDrive'
`$forDrv = '$invForeignDrive'
`$cfgPath = '$($invCfgPath.Replace("'", "''"))'
`$isAdmin = `$(if ('$($script:IsCurrentAdmin)' -eq 'True') { `$true } else { `$false })

function Get-CrbAimRegistryDiskMap {
    param(`$RegistryHive, [string]`$RegistrySubKey='')
    `$used = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    [void]`$used.Add(`$actDrv)
    [void]`$used.Add(`$forDrv)
    return [pscustomobject]@{ RegDisks = @{}; UsedLetters = `$used }
}
function Get-CimMountedAimDiskMap {
    `$used = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    [void]`$used.Add(`$actDrv)
    [void]`$used.Add(`$forDrv)
    `$mounted = @{
        `$actDrv = @{ driveLetter = `$actDrv; volumeName = 'RAMBUILD'; totalBytes = 4GB; freeBytes = 3GB; fileSystem = 'NTFS'; diskSizeBytes = 4GB; model = 'Arsenal Virtual' }
        `$forDrv = @{ driveLetter = `$forDrv; volumeName = 'FOREIGN';  totalBytes = 2GB; freeBytes = 2GB; fileSystem = 'NTFS'; diskSizeBytes = 2GB; model = 'Arsenal Virtual' }
    }
    return [pscustomobject]@{ MountedByLetter = `$mounted; UsedLetters = `$used }
}

`$inv1 = Get-CrbAimDiskInventory -ConfigPath `$cfgPath
`$actDisk1 = @(`$inv1.Disks | Where-Object { `$_.driveLetter -eq `$actDrv })[0]
`$forDisk1 = @(`$inv1.Disks | Where-Object { `$_.driveLetter -eq `$forDrv })[0]

if (`$actDisk1.steadyStateAcl.compliant) { throw 'Pre-upgrade active drive missing tests/ must report compliant=false' }
if (`$actDisk1.steadyStateAcl.checkedPaths -notcontains "`${actDrv}:\tests" -or `$actDisk1.steadyStateAcl.checkedPaths -notcontains "`${actDrv}:\tests\.locks") {
    throw 'Active drive inventory must audit tests and tests\.locks via -RequireLayoutDirs'
}
`$actReasonsStr1 = (`$actDisk1.steadyStateAcl.reasons -join '; ')
if (`$actReasonsStr1 -notmatch "Directory missing: '`${actDrv}:\\tests'\." -or `$actReasonsStr1 -notmatch "Directory missing: '`${actDrv}:\\tests\\\.locks'\.") {
    throw "Expected missing tests/ and tests\.locks reasons on active drive, got: `$actReasonsStr1"
}

if (`$forDisk1.steadyStateAcl.checkedPaths.Count -ne 1 -or `$forDisk1.steadyStateAcl.checkedPaths[0] -ne "`${forDrv}:\") {
    throw ("Foreign AIM disk must remain in existence-only mode, checkedPaths=" + (`$forDisk1.steadyStateAcl.checkedPaths -join ','))
}
if ((`$forDisk1.steadyStateAcl.reasons -join '; ') -match 'Directory missing') {
    throw "Foreign AIM disk must not flag missing CRB layout dirs: `$(`$forDisk1.steadyStateAcl.reasons -join '; ')"
}

Set-RamDiskSteadyStateAcl -DriveLetter `$actDrv
`$inv2 = Get-CrbAimDiskInventory -ConfigPath `$cfgPath
`$actDisk2 = @(`$inv2.Disks | Where-Object { `$_.driveLetter -eq `$actDrv })[0]
`$nonOwnerIssues = @(`$actDisk2.steadyStateAcl.reasons | Where-Object { `$_ -notmatch '^Non-admin owner' })
if (`$nonOwnerIssues.Count -ne 0) {
    throw ("Upgraded active drive should have zero non-owner ACL issues, got: " + (`$nonOwnerIssues -join '; '))
}
if (`$isAdmin -and (-not `$actDisk2.steadyStateAcl.compliant)) {
    throw ("Elevated upgraded active drive must be compliant=true, got: " + (`$actDisk2.steadyStateAcl.reasons -join '; '))
}

Write-Output 'INVENTORY_REQUIRE_LAYOUT_OK'
"@
            Assert-Equal $invChild.ExitCode 0 "Get-CrbAimDiskInventory -RequireLayoutDirs child failed: $($invChild.Output)"
            Assert-True ($invChild.Output -match 'INVENTORY_REQUIRE_LAYOUT_OK') "Expected INVENTORY_REQUIRE_LAYOUT_OK"

            Reset-TestSubstBackingDir -BackingPath $script:substBacking
            $xdSub = @(Get-VolumeMigrationExcludeDirs -OldDriveUpper $actDrive -TempRelPath 'rambuild\temp')
            Assert-True ($xdSub -contains "${actDrive}:\rambuild\temp") "Subfoldered exclude must include rambuild\temp"
            Assert-True ($xdSub -contains "${actDrive}:\rambuild\tests") "Subfoldered exclude must include rambuild\tests"

            $subLocks = "${actDrive}:\rambuild\tests\.locks"
            $subRun = "${actDrive}:\rambuild\tests\adam_1001\proj-20261227-abc123"
            $subTempDir = "${actDrive}:\rambuild\temp"
            $subBuildsDir = "${actDrive}:\rambuild\builds"
            [System.IO.Directory]::CreateDirectory($subLocks) | Out-Null
            [System.IO.Directory]::CreateDirectory($subRun) | Out-Null
            [System.IO.Directory]::CreateDirectory($subTempDir) | Out-Null
            [System.IO.Directory]::CreateDirectory($subBuildsDir) | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $subTempDir "junk.tmp"), "ignored-temp")
            [System.IO.File]::WriteAllText((Join-Path $subLocks "123-456-test-deadbeef.json"), "{}")
            [System.IO.File]::WriteAllText((Join-Path $subRun "scratch.tmp"), "ignored-tests")
            Assert-Equal (Test-VolumeHasUserData -DriveLetter $actDrive -TempRelPath 'rambuild\temp') $false "Subfoldered files strictly in temp and tests must yield false"
            [System.IO.File]::WriteAllText((Join-Path $subBuildsDir "real.txt"), "user-data")
            Assert-Equal (Test-VolumeHasUserData -DriveLetter $actDrive -TempRelPath 'rambuild\temp') $true "Subfoldered file in builds must yield true"

            Reset-TestSubstBackingDir -BackingPath $script:substBacking
            $xdRootTemp = @(Get-VolumeMigrationExcludeDirs -OldDriveUpper $actDrive -TempRelPath 'temp')
            Assert-True ($xdRootTemp -contains "${actDrive}:\temp") "Root-temp exclude must include temp"
            Assert-True ($xdRootTemp -contains "${actDrive}:\tests") "Root-temp exclude must include tests"
            $xdRootEmpty = @(Get-VolumeMigrationExcludeDirs -OldDriveUpper $actDrive -TempRelPath '')
            Assert-True ($xdRootEmpty -contains "${actDrive}:\tests") "Empty TempRelPath exclude must include tests"

            $rootLocks = "${actDrive}:\tests\.locks"
            $rootRun = "${actDrive}:\tests\adam_1001\proj-20261227-def456"
            $rootTempDir = "${actDrive}:\temp"
            $rootBuildsDir = "${actDrive}:\builds"
            [System.IO.Directory]::CreateDirectory($rootLocks) | Out-Null
            [System.IO.Directory]::CreateDirectory($rootRun) | Out-Null
            [System.IO.Directory]::CreateDirectory($rootTempDir) | Out-Null
            [System.IO.Directory]::CreateDirectory($rootBuildsDir) | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $rootTempDir "junk.tmp"), "ignored-temp")
            [System.IO.File]::WriteAllText((Join-Path $rootLocks "789-012-test-cafebabe.json"), "{}")
            [System.IO.File]::WriteAllText((Join-Path $rootRun "scratch.tmp"), "ignored-tests")
            Assert-Equal (Test-VolumeHasUserData -DriveLetter $actDrive -TempRelPath 'temp') $false "Root layout files strictly in temp and tests must yield false"
            Remove-Item -LiteralPath $rootTempDir -Recurse -Force
            Assert-Equal (Test-VolumeHasUserData -DriveLetter $actDrive -TempRelPath '') $false "Empty TempRelPath with files strictly in tests must yield false"
            [System.IO.File]::WriteAllText((Join-Path $rootBuildsDir "real.txt"), "user-data")
            Assert-Equal (Test-VolumeHasUserData -DriveLetter $actDrive -TempRelPath 'temp') $true "Root layout file in builds with TempRelPath='temp' must yield true"
            Assert-Equal (Test-VolumeHasUserData -DriveLetter $actDrive -TempRelPath '') $true "Root layout file in builds with empty TempRelPath must yield true"
        }
        finally {
            Close-TestRunspaceSession -Session $t22Sess
            if ($invForeignMapped) { Remove-TestSubstDrive -DriveLetter $invForeignDrive }
            Reset-TestDirectoryAclTree -RootPath $amTestDir
            Reset-TestSubstBackingDir -BackingPath $script:substBacking
        }
    }

    Assert-Test "5. Multi-segment ancestor ACL hardening & verification (Set-RamDiskSteadyStateAcl & Test-RamDiskSteadyStateAcl on work\crb\temp)" {
        Reset-TestSubstBackingDir -BackingPath $script:substBacking
        try {
            $d = $script:substDrive
            $rel = 'work\crb\temp'

            $desc = Get-CrbRamLayoutDescriptor -RootPath "${d}:\" -TempRelPath $rel
            Assert-Equal $desc.CleanTempRel 'work\crb\temp' "CleanTempRel mismatch"
            Assert-Equal $desc.ParentSubfolder 'work\crb' "ParentSubfolder mismatch"
            Assert-Equal $desc.RamRoot "${d}:\work\crb" "RamRoot mismatch"
            Assert-Equal $desc.TempDir "${d}:\work\crb\temp" "TempDir mismatch"
            Assert-Equal $desc.AncestorDirs.Count 2 "Expected 2 multi-segment ancestor dirs"
            Assert-Equal $desc.AncestorDirs[0] "${d}:\work" "AncestorDirs[0] mismatch"
            Assert-Equal $desc.AncestorDirs[1] "${d}:\work\crb" "AncestorDirs[1] mismatch"

            Set-RamDiskSteadyStateAcl -DriveLetter $d -TempRelPath $rel

            $chkOk = Test-RamDiskSteadyStateAcl -RootPath "${d}:\" -TempRelPath $rel -RequireLayoutDirs -SkipOwnerCheck:(-not $script:IsCurrentAdmin)
            Assert-True $chkOk.compliant "Multi-segment steady-state ACL must pass: $($chkOk.reasons -join '; ')"
            Assert-Equal $chkOk.reasons.Count 0 "Expected 0 reasons on compliant multi-segment ACL"
            foreach ($expectedPath in @(
                "${d}:\",
                "${d}:\work",
                "${d}:\work\crb",
                "${d}:\work\crb\builds",
                "${d}:\work\crb\cache",
                "${d}:\work\crb\plugins",
                "${d}:\work\crb\temp",
                "${d}:\work\crb\tests",
                "${d}:\work\crb\tests\.locks"
            )) {
                Assert-True ($chkOk.checkedPaths -contains $expectedPath) "checkedPaths missing '$expectedPath'"
            }

            $ancPath = "${d}:\work"
            $ancSec = [System.IO.Directory]::GetAccessControl($ancPath)
            $authSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-11')
            $ancSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                $authSid,
                [System.Security.AccessControl.FileSystemRights]::CreateFiles,
                [System.Security.AccessControl.InheritanceFlags]::None,
                [System.Security.AccessControl.PropagationFlags]::None,
                [System.Security.AccessControl.AccessControlType]::Allow
            )))
            [System.IO.Directory]::SetAccessControl($ancPath, $ancSec)

            $chkAncDrift = Test-RamDiskSteadyStateAcl -RootPath "${d}:\" -TempRelPath $rel -RequireLayoutDirs -SkipOwnerCheck:(-not $script:IsCurrentAdmin)
            Assert-Equal $chkAncDrift.compliant $false "Ancestor CreateFiles drift on '${ancPath}' must fail Test-RamDiskSteadyStateAcl"
            Assert-True (($chkAncDrift.reasons -join '; ') -match [regex]::Escape($ancPath)) "Drift reason must identify '${ancPath}': $($chkAncDrift.reasons -join '; ')"

            Set-RamDiskSteadyStateAcl -DriveLetter $d -TempRelPath $rel
            $chkRestored = Test-RamDiskSteadyStateAcl -RootPath "${d}:\" -TempRelPath $rel -RequireLayoutDirs -SkipOwnerCheck:(-not $script:IsCurrentAdmin)
            Assert-True $chkRestored.compliant "Restored multi-segment ACL must pass again"

            Reset-TestSubstBackingDir -BackingPath $script:substBacking
            $repTarget = Join-Path $testRoot "anc_rep_target"
            [System.IO.Directory]::CreateDirectory($repTarget) | Out-Null
            $ancJunc = "${d}:\work"
            $null = & cmd /c mklink /J "`"$ancJunc`"" "`"$repTarget`""
            Assert-Equal $LASTEXITCODE 0 "mklink /J failed"
            try {
                Assert-Throws {
                    Set-RamDiskSteadyStateAcl -DriveLetter $d -TempRelPath $rel
                } "ReparsePoint" "Set-RamDiskSteadyStateAcl must reject reparse point at ancestor directory"
            }
            finally {
                [System.IO.Directory]::Delete($ancJunc, $false)
            }
        }
        finally {
            Reset-TestSubstBackingDir -BackingPath $script:substBacking
        }
    }

    Assert-Test "6. High-IL ApplyInPlaceSettings (1-UAC combined Label + 5-dir subfolder relocation + Defender) & Invoke-CrbRelocateSubfolder rollback" {
        Reset-TestSubstBackingDir -BackingPath $script:substBacking
        $hkcuAip = "Software\CachedRamBuildTest_" + [Guid]::NewGuid().ToString("N")
        try {
            $d = $script:substDrive

            foreach ($badAct in @('Mount', 'Install', 'Unmount', 'SetVolumeLabel')) {
                $rBadNewTmp = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", $badAct, "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-NewTempRelPath", "work\temp")
                Assert-Equal $rBadNewTmp.ExitCode 1 "-NewTempRelPath must be rejected on -Action $badAct"
                Assert-True ($rBadNewTmp.Output -match '-NewTempRelPath can only be used with -Action') "Unexpected msg on $badAct`: $($rBadNewTmp.Output)"
            }

            $rNoChange = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "ApplyInPlaceSettings", "-DriveLetter", $d, "-UserSid", "S-1-5-21-1-2-3")
            Assert-Equal $rNoChange.ExitCode 1 "ApplyInPlaceSettings without any setting change must fail"
            Assert-True ($rNoChange.Output -match 'requires at least one setting change') "Unexpected no-change error: $($rNoChange.Output)"

            $oldRel = 'oldroot\crb\temp'
            $newRel = 'work\crb\temp'
            foreach ($sub in @('builds', 'cache', 'plugins', 'temp', 'tests')) {
                $srcD = "${d}:\oldroot\crb\${sub}"
                [System.IO.Directory]::CreateDirectory($srcD) | Out-Null
                [System.IO.File]::WriteAllText((Join-Path $srcD "marker_${sub}.txt"), "data-${sub}")
            }

            $conflictTests = "${d}:\work\crb\tests"
            [System.IO.Directory]::CreateDirectory($conflictTests) | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $conflictTests "conflict.txt"), "occupied")
            Assert-Throws {
                Invoke-CrbRelocateSubfolder -DriveLetter $d -OldTempRelPath $oldRel -NewTempRelPath $newRel
            } "not empty" "Non-empty destination dir must throw"
            foreach ($sub in @('builds', 'cache', 'plugins', 'temp', 'tests')) {
                Assert-True ([System.IO.File]::Exists("${d}:\oldroot\crb\${sub}\marker_${sub}.txt")) "Source ${sub} must remain intact on pre-flight abort"
            }

            $rollbackChild = Invoke-ProvisionerDotSourcedChild @"
`$drv = '$d'
`$oldRel = '$oldRel'
`$newRel = 'roll\crb\temp'
`$openStream = [System.IO.File]::Open("`${drv}:\oldroot\crb\tests\marker_tests.txt", [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
`$threwMid = `$false
try {
    Invoke-CrbRelocateSubfolder -DriveLetter `$drv -OldTempRelPath `$oldRel -NewTempRelPath `$newRel -SkipSteadyStateAcl
} catch {
    `$threwMid = `$true
} finally {
    `$openStream.Dispose()
}
if (-not `$threwMid) { throw 'Expected mid-flight move failure on locked tests file' }
foreach (`$sub in @('builds', 'cache', 'plugins', 'temp', 'tests')) {
    if (-not [System.IO.File]::Exists("`${drv}:\oldroot\crb\`${sub}\marker_`${sub}.txt")) {
        throw "Rollback failed to restore `${sub} back to oldroot\crb\`${sub}"
    }
    if ([System.IO.Directory]::Exists("`${drv}:\roll\crb\`${sub}")) {
        throw "Rollback left partial destination roll\crb\`${sub}"
    }
}
Write-Output 'RELOC_ROLLBACK_OK'
"@
            Assert-Equal $rollbackChild.ExitCode 0 "Relocate rollback child failed: $($rollbackChild.Output)"
            Assert-True ($rollbackChild.Output -match 'RELOC_ROLLBACK_OK') "Expected RELOC_ROLLBACK_OK"

            $trapTarget = Join-Path $testRoot "reloc_trap_target"
            [System.IO.Directory]::CreateDirectory($trapTarget) | Out-Null
            $trapSrc = "${d}:\reproot\builds"
            [System.IO.Directory]::CreateDirectory("${d}:\reproot") | Out-Null
            $null = & cmd /c mklink /J "`"$trapSrc`"" "`"$trapTarget`""
            Assert-Equal $LASTEXITCODE 0 "mklink /J failed"
            try {
                Assert-Throws {
                    Invoke-CrbRelocateSubfolder -DriveLetter $d -OldTempRelPath 'reproot\temp' -NewTempRelPath 'work2\temp'
                } "ReparsePoint" "Invoke-CrbRelocateSubfolder must reject junction in managed dir"
            }
            finally {
                [System.IO.Directory]::Delete($trapSrc, $false)
            }

            Remove-Item -LiteralPath "${d}:\work" -Recurse -Force
            $aipChild = Invoke-ProvisionerDotSourcedChild @"
`$hive = [Microsoft.Win32.RegistryHive]::CurrentUser
`$aimTkSub = '$hkcuAip\AIM-tk'
Write-AimDriveRegistryKeys -DriveLetter '$d' -SizeGB 4 -Dynamic 1 -BlockSizeExp 17 -Label 'OLD_LBL' -RegistryHive `$hive -RegistrySubKey `$aimTkSub | Out-Null

`$script:setVolLbl = ''
`$script:defArgs = @()
function Test-AimLlSigned { }
function Test-ActiveAimVolume { param([string]`$DriveLetter) return (`$DriveLetter -eq '$d') }
function Test-ManagedAimDriveRegistry { param([string]`$DriveLetter, `$RegistryHive=`$null, [string]`$RegistrySubKey='') return (`$DriveLetter -eq '$d') }
function Set-Volume { param([string]`$DriveLetter, [string]`$NewFileSystemLabel, [string]`$ErrorAction='') `$script:setVolLbl = "`${DriveLetter}:`${NewFileSystemLabel}" }
function Set-DefenderPathExclusion { param([string]`$DriveLetter, [switch]`$Enable) `$script:defArgs += "`${DriveLetter}:`$([bool]`$Enable)"; return `$true }

`$DriveLetter = '$d'
`$UserSid = 'S-1-5-21-1-2-3'
`$Label = 'NEW_SUB'
`$SetDefenderExclusion = 1
`$TempRelPath = '$oldRel'
`$NewTempRelPath = '$newRel'
`$bound = @{ Label = `$Label; SetDefenderExclusion = `$SetDefenderExclusion; NewTempRelPath = `$NewTempRelPath }

[Console]::Out.WriteLine('---AIP_BEGIN---')
`$rc = Invoke-AimActionApplyInPlaceSettings -BoundParams `$bound -TargetNewTempRelPath `$NewTempRelPath -RegistryHive `$hive -RegistrySubKey `$aimTkSub
[Console]::Out.WriteLine('---AIP_END---')
if (`$rc -ne 0) { throw "ApplyInPlaceSettings returned `$rc" }
if (`$script:setVolLbl -ne "${d}:NEW_SUB") { throw "Set-Volume not called: `$script:setVolLbl" }
if ((`$script:defArgs -join ',') -ne "${d}:True") { throw "Set-DefenderPathExclusion not called: `$(`$script:defArgs -join ',')" }

`$ak = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$aimTkSub, `$false)
if (`$ak.GetValue("${d}_Label") -ne 'NEW_SUB') { `$ak.Close(); throw 'Registry label not updated' }
`$ak.Close()

foreach (`$sub in @('builds', 'cache', 'plugins', 'temp', 'tests')) {
    if (-not [System.IO.File]::Exists("${d}:\work\crb\`${sub}\marker_`${sub}.txt")) {
        throw "5-dir relocation missing marker_`${sub}.txt under work\crb\`${sub}"
    }
    if ([System.IO.Directory]::Exists("${d}:\oldroot\crb\`${sub}")) {
        throw "Old 5-dir directory oldroot\crb\`${sub} still exists"
    }
}

`$isAdmin = `$(if ('$($script:IsCurrentAdmin)' -eq 'True') { `$true } else { `$false })
`$aclChk = Test-RamDiskSteadyStateAcl -RootPath "${d}:\" -TempRelPath '$newRel' -RequireLayoutDirs -SkipOwnerCheck:(-not `$isAdmin)
if (-not `$aclChk.compliant) { throw ("Real ACL verify failed after ApplyInPlaceSettings: " + (`$aclChk.reasons -join '; ')) }
Write-Output 'AIP_COMBINED_OK'
"@
            Assert-Equal $aipChild.ExitCode 0 "ApplyInPlaceSettings combined child failed: $($aipChild.Output)"
            Assert-True ($aipChild.Output -match 'AIP_COMBINED_OK') "Expected AIP_COMBINED_OK"
            Assert-True ($aipChild.Output -match '(?s)---AIP_BEGIN---\r?\n(.*?)\r?\n---AIP_END---') "Missing AIP block"
            $statusLines = @($Matches[1] -split "`r?`n" | Where-Object { $_ -match 'STATUS=OK' })
            Assert-Equal $statusLines.Count 1 "ApplyInPlaceSettings must emit exactly 1 STATUS=OK"
            Assert-True ($statusLines[0] -eq "[cached-ram-build] STATUS=OK DRIVE=${d}:") "Unexpected STATUS=OK: $($statusLines[0])"
        }
        finally {
            try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($hkcuAip, $false) } catch {}
            Reset-TestSubstBackingDir -BackingPath $script:substBacking
        }
    }

    Assert-Test "7. MoveDriveLetter & Rebuild -NewTempRelPath subfolder relocation + real steady-state ACL verification" {
        Reset-TestSubstBackingDir -BackingPath $script:substBacking
        $newDriveBacking = Join-Path $testRoot "subst_new_target"
        [System.IO.Directory]::CreateDirectory($newDriveBacking) | Out-Null
        $newDrive = ''
        $newMapped = $false
        try {
            $oldDrive = $script:substDrive
            $newDrive = New-TestSubstDrive -BackingPath $newDriveBacking -ExcludeLetters @($oldDrive)
            $newMapped = $true

            foreach ($sub in @('builds', 'cache', 'plugins', 'temp', 'tests')) {
                [System.IO.Directory]::CreateDirectory("${oldDrive}:\legacy\${sub}") | Out-Null
            }
            [System.IO.File]::WriteAllText("${oldDrive}:\legacy\builds\app.bin", "moved-build")
            [System.IO.File]::WriteAllText("${oldDrive}:\legacy\cache\cc.dat", "moved-cache")
            [System.IO.File]::WriteAllText("${oldDrive}:\legacy\temp\scratch.tmp", "skip-temp")
            [System.IO.File]::WriteAllText("${oldDrive}:\legacy\tests\testrun.tmp", "skip-tests")

            $moveRelocChild = Invoke-ProvisionerDotSourcedChild @"
`$oldDrv = '$oldDrive'
`$newDrv = '$newDrive'
function Assert-StaticCommitHeadroom { param([int]`$SizeGB, [int]`$Dynamic) }
function Assert-InstalledAimTrusted { param([switch]`$RefreshTrustedAimHashes, [string]`$ExpectedInstalledDigest='') }
function Assert-DriveUnoccupied { param([string]`$DriveLetter, [string]`$MessagePrefix='') }
function Invoke-MountAimVolume {
    param(`$DriveLetter, `$SizeGB, `$Dynamic, `$BlockSizeExp, `$Label, `$UserSid, `$WaitTimeoutSec, `$DefenderExclusionFlag, [switch]`$SkipPreMountChecks, [switch]`$SuppressStatusLine, [switch]`$AdminOnly, [string]`$TempRelPath='')
    return 0
}
function New-OnDiskStagingRunDir {
    param([string]`$StagingBase, [string]`$UserSid)
    `$d = Join-Path `$StagingBase ('run_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [System.IO.Directory]::CreateDirectory(`$d) | Out-Null
    return `$d
}
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$false }
function Invoke-DismountAimVolume { param([string]`$DriveLetter, [switch]`$Force) }

`$Action = 'MoveDriveLetter'
`$OldDriveLetter = `$oldDrv
`$DriveLetter = `$newDrv
`$Label = 'RAMBUILD'
`$SizeGB = 4
`$Dynamic = 1
`$BlockSizeExp = 17
`$UserSid = 'S-1-5-21-1-2-3'
`$TempRelPath = 'legacy\temp'
`$NewTempRelPath = 'work\crb\temp'
`$SetDefenderExclusion = 0
`$rcMove = Invoke-AimActionMoveDriveLetter -TargetNewTempRelPath `$NewTempRelPath
if (`$rcMove -ne 0) { throw "MoveDriveLetter returned `$rcMove" }

if (-not [System.IO.File]::Exists("`${newDrv}:\work\crb\builds\app.bin")) { throw 'Moved build file missing under work\crb\builds' }
if (-not [System.IO.File]::Exists("`${newDrv}:\work\crb\cache\cc.dat")) { throw 'Moved cache file missing under work\crb\cache' }
if ([System.IO.File]::Exists("`${newDrv}:\work\crb\temp\scratch.tmp")) { throw 'Old temp scratch must be excluded from MoveDriveLetter' }
if ([System.IO.File]::Exists("`${newDrv}:\work\crb\tests\testrun.tmp")) { throw 'Old tests data must be excluded from MoveDriveLetter' }
if ([System.IO.Directory]::Exists("`${newDrv}:\legacy\builds")) { throw 'Legacy builds dir should have relocated cleanly out of legacy\' }

`$isAdmin = `$(if ('$($script:IsCurrentAdmin)' -eq 'True') { `$true } else { `$false })
`$chkNew = Test-RamDiskSteadyStateAcl -RootPath "`${newDrv}:\" -TempRelPath 'work\crb\temp' -RequireLayoutDirs -SkipOwnerCheck:(-not `$isAdmin)
if (-not `$chkNew.compliant) { throw ("Moved drive multi-segment steady-state ACL not compliant: " + (`$chkNew.reasons -join '; ')) }
Write-Output 'MOVE_RELOCATE_OK'
"@
            Assert-Equal $moveRelocChild.ExitCode 0 "MoveDriveLetter relocate child failed: $($moveRelocChild.Output)"
            Assert-True ($moveRelocChild.Output -match 'MOVE_RELOCATE_OK') "Expected MOVE_RELOCATE_OK"
            Assert-True ($moveRelocChild.Output -match ([regex]::Escape("[cached-ram-build] STATUS=OK DRIVE=${newDrive}: OLD_DRIVE=${oldDrive}:"))) "Expected STATUS=OK DRIVE=${newDrive}: OLD_DRIVE=${oldDrive}:"

            Reset-TestSubstBackingDir -BackingPath $script:substBacking
            [System.IO.Directory]::CreateDirectory("${oldDrive}:\oldsub\builds") | Out-Null
            [System.IO.File]::WriteAllText("${oldDrive}:\oldsub\builds\keep_rebuild.bin", "rebuild-data")
            $rebStgBase = Join-Path $fixedTestRoot "reb_sub_stg"
            [System.IO.Directory]::CreateDirectory($rebStgBase) | Out-Null

            $rebRelocChild = Invoke-ProvisionerDotSourcedChild @"
`$drv = '$oldDrive'
`$stgBase = '$($rebStgBase.Replace("'", "''"))'
function Assert-StaticCommitHeadroom { param([int]`$SizeGB, [int]`$Dynamic) }
function Assert-InstalledAimTrusted { param([switch]`$RefreshTrustedAimHashes, [string]`$ExpectedInstalledDigest='') }
function Invoke-DismountAimVolume { param([string]`$DriveLetter, [switch]`$Force) }
function Invoke-MountAimVolume {
    param(`$DriveLetter, `$SizeGB, `$Dynamic, `$BlockSizeExp, `$Label, `$UserSid, `$WaitTimeoutSec, `$DefenderExclusionFlag, [switch]`$SkipPreMountChecks, [switch]`$SuppressStatusLine, [switch]`$AdminOnly, [string]`$TempRelPath='')
    return 0
}
function New-OnDiskStagingRunDir {
    param([string]`$StagingBase, [string]`$UserSid)
    `$d = Join-Path `$StagingBase ('run_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [System.IO.Directory]::CreateDirectory(`$d) | Out-Null
    return `$d
}
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$false }

`$Action = 'Rebuild'
`$OldDriveLetter = `$drv
`$DriveLetter = `$drv
`$Label = 'REB_SUB'
`$SizeGB = 4
`$Dynamic = 1
`$BlockSizeExp = 17
`$UserSid = 'S-1-5-21-1-2-3'
`$MigrationMode = 'OnDisk'
`$StagingDir = `$stgBase
`$TempRelPath = 'oldsub\temp'
`$NewTempRelPath = 'rebuild\sub\temp'
`$SetDefenderExclusion = 0
`$rcReb = Invoke-AimActionRebuild -ScExe 'sc.exe' -TargetNewTempRelPath `$NewTempRelPath
if (`$rcReb -ne 0) { throw "Rebuild -TargetNewTempRelPath returned `$rcReb" }

if (-not [System.IO.File]::Exists("`${drv}:\rebuild\sub\builds\keep_rebuild.bin")) {
    throw 'Relocated rebuild build file missing under rebuild\sub\builds'
}
if ([System.IO.Directory]::Exists("`${drv}:\oldsub\builds")) {
    throw 'Old oldsub\builds should have relocated out on Rebuild'
}
`$isAdmin = `$(if ('$($script:IsCurrentAdmin)' -eq 'True') { `$true } else { `$false })
`$chkReb = Test-RamDiskSteadyStateAcl -RootPath "`${drv}:\" -TempRelPath 'rebuild\sub\temp' -RequireLayoutDirs -SkipOwnerCheck:(-not `$isAdmin)
if (-not `$chkReb.compliant) { throw ("Rebuilt drive multi-segment steady-state ACL not compliant: " + (`$chkReb.reasons -join '; ')) }
Write-Output 'REBUILD_RELOCATE_OK'
"@
            Assert-Equal $rebRelocChild.ExitCode 0 "Rebuild relocate child failed: $($rebRelocChild.Output)"
            Assert-True ($rebRelocChild.Output -match 'REBUILD_RELOCATE_OK') "Expected REBUILD_RELOCATE_OK"
        }
        finally {
            if ($newMapped) { Remove-TestSubstDrive -DriveLetter $newDrive }
            Reset-TestDirectoryAclTree -RootPath $newDriveBacking
            Reset-TestSubstBackingDir -BackingPath $script:substBacking
        }
    }

    Invoke-RegisteredCrbTests -Salt 'ProvisionerVolumeAndAcl'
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

Complete-CrbTestSuite -SuiteName "Provisioner Volume & ACL"
