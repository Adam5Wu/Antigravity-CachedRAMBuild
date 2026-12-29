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
Reset-TestDirectoryAclTree -RootPath $testRoot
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
Set-CrbDirectorySteadyStateAcl -Path `$aclRoot -DirectoryRole 'Root'
foreach (`$sub in @('builds', 'cache', 'plugins')) {
    `$sp = Join-Path `$aclRoot `$sub
    [System.IO.Directory]::CreateDirectory(`$sp) | Out-Null
    Set-CrbDirectorySteadyStateAcl -Path `$sp -DirectoryRole 'SharedContainer'
}
`$tp = Join-Path `$aclRoot 'temp'
[System.IO.Directory]::CreateDirectory(`$tp) | Out-Null
Set-CrbDirectorySteadyStateAcl -Path `$tp -DirectoryRole 'PrivateUserParent'

`$testsDir = Join-Path `$aclRoot 'tests'
[System.IO.Directory]::CreateDirectory(`$testsDir) | Out-Null
Set-CrbDirectorySteadyStateAcl -Path `$testsDir -DirectoryRole 'PrivateUserParent'

`$testsLocksDir = Join-Path `$testsDir '.locks'
[System.IO.Directory]::CreateDirectory(`$testsLocksDir) | Out-Null
Set-CrbDirectorySteadyStateAcl -Path `$testsLocksDir -DirectoryRole 'SharedLocksDir'

foreach (`$protDir in @(`$aclRoot, `$tp, `$testsDir)) {
    if (-not ([System.IO.Directory]::GetAccessControl(`$protDir)).AreAccessRulesProtected) {
        throw "Protected role boundary '`$protDir' must have AreAccessRulesProtected=true"
    }
}
foreach (`$inhDir in @((Join-Path `$aclRoot 'builds'), (Join-Path `$aclRoot 'cache'), (Join-Path `$aclRoot 'plugins'), `$testsLocksDir)) {
    if (([System.IO.Directory]::GetAccessControl(`$inhDir)).AreAccessRulesProtected) {
        throw "Inheriting role dir '`$inhDir' must have AreAccessRulesProtected=false"
    }
}

`$chkOk = Test-RamDiskSteadyStateAcl -RootPath `$aclRoot -RequireLayoutDirs -SkipOwnerCheck
if (-not `$chkOk.compliant) { throw ("Expected compliant steady-state ACL, got: " + (`$chkOk.reasons -join '; ')) }
if (`$chkOk.issues.Count -ne 0 -or `$chkOk.reasons.Count -ne 0) { throw 'Expected zero issues and zero reasons on compliant ACL' }
foreach (`$expectedChecked in @("`${aclRoot}\", (Join-Path `$aclRoot 'builds'), (Join-Path `$aclRoot 'cache'), (Join-Path `$aclRoot 'plugins'), `$tp, `$testsDir, `$testsLocksDir)) {
    if (`$chkOk.checkedPaths -notcontains `$expectedChecked) { throw "checkedPaths missing '`$expectedChecked'" }
}

`$inhNone = [System.Security.AccessControl.InheritanceFlags]::None
`$inhOiCi = ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)
`$propNone = [System.Security.AccessControl.PropagationFlags]::None
`$allowType = [System.Security.AccessControl.AccessControlType]::Allow
`$usersSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-545')
`$authSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-11')
`$rxMask = [int64]0x200A9L
`$createBothBits = [int64]0x6L
`$isAdminRun = `$(if ('$($script:IsCurrentAdmin)' -eq 'True') { `$true } else { `$false })

# Verify SharedContainer audit without SkipOwnerCheck
`$buildsPath = Join-Path `$aclRoot 'builds'
`$sharedAuditNoSkip = @(Test-CrbSingleSteadyStateAclTarget -TargetPath `$buildsPath -DirectoryRole 'SharedContainer')
if (`$isAdminRun) {
    if (`$sharedAuditNoSkip.Count -ne 0) { throw ("Elevated SharedContainer audit failed: " + (`$sharedAuditNoSkip -join '; ')) }
}
else {
    `$nonOwnerShared = @(`$sharedAuditNoSkip | Where-Object { `$_ -notmatch '^Non-admin owner' })
    if (`$nonOwnerShared.Count -ne 0) {
        throw ("Non-elevated SharedContainer audit must allow kernel-materialized owner ACE and emit only Non-admin owner (got: " + (`$nonOwnerShared -join '; ') + ')')
    }
}

# Verify PrivateUserParent (temp\, tests\): Users:(None)RX + AuthUsers:(None)CreateFiles|CreateDirs, child subtree private
foreach (`$privDir in @(`$tp, `$testsDir)) {
    `$privAcl = [System.IO.Directory]::GetAccessControl(
        `$privDir,
        ([System.Security.AccessControl.AccessControlSections]::Owner -bor [System.Security.AccessControl.AccessControlSections]::Access)
    )
    `$usersRules = @(`$privAcl.GetAccessRules(`$true, `$false, [System.Security.Principal.SecurityIdentifier]) | Where-Object { `$_.IdentityReference.Value -eq 'S-1-5-32-545' })
    if (`$usersRules.Count -ne 1) { throw "Expected exactly 1 S-1-5-32-545 ACE on '`$privDir', got `$(`$usersRules.Count)" }
    `$rUsers = ([int64][int]`$usersRules[0].FileSystemRights) -band 0xFFFFFFFFL
    if (`$usersRules[0].InheritanceFlags -ne `$inhNone -or `$usersRules[0].PropagationFlags -ne `$propNone) {
        throw "PrivateUserParent S-1-5-32-545 ACE must be InheritanceFlags::None on '`$privDir'"
    }
    if ((`$rUsers -band `$rxMask) -ne `$rxMask -or (`$rUsers -band [int64]0x500D0156L) -ne 0) {
        throw ("PrivateUserParent S-1-5-32-545 must have exact RX without write bits on '`$privDir': 0x" + `$rUsers.ToString('X'))
    }
    `$authRules = @(`$privAcl.GetAccessRules(`$true, `$false, [System.Security.Principal.SecurityIdentifier]) | Where-Object { `$_.IdentityReference.Value -eq 'S-1-5-11' })
    if (`$authRules.Count -ne 1) { throw "Expected exactly 1 S-1-5-11 ACE on '`$privDir', got `$(`$authRules.Count)" }
    `$rPriv = ([int64][int]`$authRules[0].FileSystemRights) -band 0xFFFFFFFFL
    if (`$authRules[0].InheritanceFlags -ne `$inhNone -or `$authRules[0].PropagationFlags -ne `$propNone) {
        throw "PrivateUserParent S-1-5-11 ACE must be InheritanceFlags::None on '`$privDir'"
    }
    if ((`$rPriv -band `$createBothBits) -ne `$createBothBits -or (`$rPriv -band [int64]0x500D0150L) -ne 0) {
        throw ("PrivateUserParent S-1-5-11 must have CreateFiles|CreateDirectories without write/delete on '`$privDir': 0x" + `$rPriv.ToString('X'))
    }
    `$singlePrivReasons = @(Test-CrbSingleSteadyStateAclTarget -TargetPath `$privDir -DirectoryRole 'PrivateUserParent' -SkipOwnerCheck)
    if (`$singlePrivReasons.Count -ne 0) { throw ("PrivateUserParent audit failed on '`$privDir': " + (`$singlePrivReasons -join '; ')) }
}

`$privSubDir = Join-Path `$testsDir 'sub_private_user'
[System.IO.Directory]::CreateDirectory(`$privSubDir) | Out-Null
try {
    `$privSubRules = @([System.IO.Directory]::GetAccessControl(`$privSubDir).GetAccessRules(`$true, `$true, [System.Security.Principal.SecurityIdentifier]))
    `$privSubBadSids = @(`$privSubRules | Where-Object { `$_.IdentityReference.Value -in @('S-1-5-32-545', 'S-1-5-11') })
    if (`$privSubBadSids.Count -ne 0) {
        throw 'Child subdir inside PrivateUserParent must NOT inherit BUILTIN\Users or Authenticated Users'
    }
}
finally {
    if ([System.IO.Directory]::Exists(`$privSubDir)) { [System.IO.Directory]::Delete(`$privSubDir, `$false) }
}

`$dUsersInh = [System.IO.Directory]::GetAccessControl(`$testsDir)
`$dUsersInh.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(`$usersSid, [System.Security.AccessControl.FileSystemRights]::ReadAndExecute, `$inhOiCi, `$propNone, `$allowType)))
[System.IO.Directory]::SetAccessControl(`$testsDir, `$dUsersInh)
`$rUsersInh = @(Test-CrbSingleSteadyStateAclTarget -TargetPath `$testsDir -DirectoryRole 'PrivateUserParent' -SkipOwnerCheck)
if (`$rUsersInh.Count -eq 0 -or (`$rUsersInh -join ';') -notmatch 'non-inheritable') {
    throw "Expected inheritable BUILTIN\Users ACE rejection on PrivateUserParent (got: `$(`$rUsersInh -join '; '))"
}
Set-CrbDirectorySteadyStateAcl -Path `$testsDir -DirectoryRole 'PrivateUserParent'

# Verify SharedLocksDir (tests\.locks): Users:(OI)(CI)RX + AuthUsers:(None)CreateFiles
`$locksAcl = [System.IO.Directory]::GetAccessControl(`$testsLocksDir, ([System.Security.AccessControl.AccessControlSections]::Owner -bor [System.Security.AccessControl.AccessControlSections]::Access))
`$locksUsersRules = @(`$locksAcl.GetAccessRules(`$true, `$true, [System.Security.Principal.SecurityIdentifier]) | Where-Object { `$_.IdentityReference.Value -eq 'S-1-5-32-545' })
if ((@(`$locksUsersRules | Where-Object { (`$_.InheritanceFlags -eq `$inhOiCi) -and ((([int64][int]`$_.FileSystemRights) -band `$rxMask) -eq `$rxMask) })).Count -eq 0) {
    throw 'SharedLocksDir missing BUILTIN\Users (OI)(CI)(RX) ACE'
}
`$locksAuthRules = @(`$locksAcl.GetAccessRules(`$true, `$false, [System.Security.Principal.SecurityIdentifier]) | Where-Object { `$_.IdentityReference.Value -eq 'S-1-5-11' })
`$foundNonInhCreateFiles = `$false
foreach (`$lr in `$locksAuthRules) {
    `$lrBits = ([int64][int]`$lr.FileSystemRights) -band 0xFFFFFFFFL
    if ((`$lrBits -band [int64]0x4L) -ne 0) {
        throw 'SharedLocksDir S-1-5-11 must never grant CreateDirectories (0x4)'
    }
    if ((`$lr.InheritanceFlags -eq `$inhNone) -and ((`$lrBits -band [int64]0x2L) -eq [int64]0x2L)) {
        `$foundNonInhCreateFiles = `$true
    }
}
if (-not `$foundNonInhCreateFiles) { throw 'SharedLocksDir missing non-inheritable Authenticated Users CreateFiles (0x2) ACE' }

`$dLocksCd = [System.IO.Directory]::GetAccessControl(`$testsLocksDir)
`$dLocksCd.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(`$authSid, [System.Security.AccessControl.FileSystemRights]::CreateDirectories, `$inhNone, `$propNone, `$allowType)))
[System.IO.Directory]::SetAccessControl(`$testsLocksDir, `$dLocksCd)
`$rLocksCd = @(Test-CrbSingleSteadyStateAclTarget -TargetPath `$testsLocksDir -DirectoryRole 'SharedLocksDir' -SkipOwnerCheck)
if (`$rLocksCd.Count -eq 0 -or (`$rLocksCd -join ';') -notmatch 'CreateDirectories') {
    throw "Expected CreateDirectories rejection on SharedLocksDir (got: `$(`$rLocksCd -join '; '))"
}
Set-CrbDirectorySteadyStateAcl -Path `$testsLocksDir -DirectoryRole 'SharedLocksDir'

# Verify rejection of ANY inheritable S-1-5-11 ACE and 0x50000000L generic write mask across ALL 4 roles
`$icaclsExe = Join-Path `$env:SystemRoot 'System32\icacls.exe'
`$roleTargets = @(
    @{ Path = `$aclRoot; Role = 'Root' },
    @{ Path = `$buildsPath; Role = 'SharedContainer' },
    @{ Path = `$testsDir; Role = 'PrivateUserParent' },
    @{ Path = `$testsLocksDir; Role = 'SharedLocksDir' }
)
foreach (`$rt in `$roleTargets) {
    `$dInhAuth = [System.IO.Directory]::GetAccessControl(`$rt.Path)
    `$dInhAuth.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(`$authSid, [System.Security.AccessControl.FileSystemRights]::CreateFiles, [System.Security.AccessControl.InheritanceFlags]::ObjectInherit, `$propNone, `$allowType)))
    [System.IO.Directory]::SetAccessControl(`$rt.Path, `$dInhAuth)
    `$rInhAuth = @(Test-CrbSingleSteadyStateAclTarget -TargetPath `$rt.Path -DirectoryRole `$rt.Role -SkipOwnerCheck)
    if (`$rInhAuth.Count -eq 0 -or (`$rInhAuth -join ';') -notmatch 'non-inheritable') {
        throw "Expected inheritable S-1-5-11 ACE rejection on `$(`$rt.Role) (got: `$(`$rInhAuth -join '; '))"
    }
    Set-CrbDirectorySteadyStateAcl -Path `$rt.Path -DirectoryRole `$rt.Role

    `$gwOut = (& `$icaclsExe `$rt.Path /grant "*S-1-5-11:(GW)" 2>&1 | Out-String)
    if (`$LASTEXITCODE -ne 0) { throw "icacls (GW) grant failed on `$(`$rt.Path): `$gwOut" }
    `$rGenWriteAuth = @(Test-CrbSingleSteadyStateAclTarget -TargetPath `$rt.Path -DirectoryRole `$rt.Role -SkipOwnerCheck)
    if (`$rGenWriteAuth.Count -eq 0 -or (`$rGenWriteAuth -join ';') -notmatch 'disallowed write/delete') {
        throw "Expected 0x40000000 GenericWrite S-1-5-11 rejection on `$(`$rt.Role) (got: `$(`$rGenWriteAuth -join '; '))"
    }
    Set-CrbDirectorySteadyStateAcl -Path `$rt.Path -DirectoryRole `$rt.Role

    `$gaOut = (& `$icaclsExe `$rt.Path /grant "*S-1-5-32-545:(GA)" 2>&1 | Out-String)
    if (`$LASTEXITCODE -ne 0) { throw "icacls (GA) grant failed on `$(`$rt.Path): `$gaOut" }
    `$rGenAllUsers = @(Test-CrbSingleSteadyStateAclTarget -TargetPath `$rt.Path -DirectoryRole `$rt.Role -SkipOwnerCheck)
    if (`$rGenAllUsers.Count -eq 0 -or (`$rGenAllUsers -join ';') -notmatch 'disallowed write/delete') {
        throw "Expected 0x10000000 GenericAll S-1-5-32-545 rejection on `$(`$rt.Role) (got: `$(`$rGenAllUsers -join '; '))"
    }
    Set-CrbDirectorySteadyStateAcl -Path `$rt.Path -DirectoryRole `$rt.Role
}

# Verify Set-RamDiskSteadyStateAcl hardens temp\ and tests\ BEFORE R:\
`$origSetDirAclFn = (Get-Item Function:\Set-CrbDirectorySteadyStateAcl).ScriptBlock
`$script:hardenCalls = New-Object System.Collections.Generic.List[string]
try {
    function Set-CrbDirectorySteadyStateAcl {
        param([string]`$Path, [string]`$DirectoryRole='Root')
        `$script:hardenCalls.Add("`${DirectoryRole}|`${Path}")
    }
    Set-RamDiskSteadyStateAcl -DriveLetter '$($script:substDrive)' -TempRelPath 'sub\temp'
}
finally {
    Set-Item -Path Function:\Set-CrbDirectorySteadyStateAcl -Value `$origSetDirAclFn
}
`$idxTemp = `$script:hardenCalls.IndexOf("PrivateUserParent|$($script:substDrive):\sub\temp")
`$idxTests = `$script:hardenCalls.IndexOf("PrivateUserParent|$($script:substDrive):\sub\tests")
`$idxRoot = `$script:hardenCalls.IndexOf("Root|$($script:substDrive):\")
`$idxSub = `$script:hardenCalls.IndexOf("SharedContainer|$($script:substDrive):\sub")
`$idxLocks = `$script:hardenCalls.IndexOf("SharedLocksDir|$($script:substDrive):\sub\tests\.locks")
if (`$idxTemp -lt 0 -or `$idxTests -lt 0 -or `$idxRoot -lt 0 -or `$idxSub -lt 0 -or `$idxLocks -lt 0) {
    throw ("Missing expected hardening steps: " + (`$script:hardenCalls -join ', '))
}
if (`$idxTemp -gt `$idxRoot -or `$idxTests -gt `$idxRoot -or `$idxRoot -gt `$idxSub -or `$idxSub -gt `$idxLocks) {
    throw ("Expected temp/tests protected BEFORE Root, then SharedContainer, then SharedLocksDir; got: " + (`$script:hardenCalls -join ' -> '))
}

if (`$isAdminRun) {
    # Verify two-step SetOwner before unprotecting on inheriting roles when elevated
    `$twoStepDir = Join-Path `$aclRoot 'two_step_owner'
    [System.IO.Directory]::CreateDirectory(`$twoStepDir) | Out-Null
    `$curUserSidObj = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
    `$nonAdmSec = New-Object System.Security.AccessControl.DirectorySecurity
    `$nonAdmSec.SetOwner(`$curUserSidObj)
    `$nonAdmSec.SetAccessRuleProtection(`$true, `$false)
    `$nonAdmSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(`$curUserSidObj, [System.Security.AccessControl.FileSystemRights]::FullControl, `$inhOiCi, `$propNone, `$allowType)))
    `$nonAdmSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule((New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')), [System.Security.AccessControl.FileSystemRights]::FullControl, `$inhOiCi, `$propNone, `$allowType)))
    [System.IO.Directory]::SetAccessControl(`$twoStepDir, `$nonAdmSec)
    Set-CrbDirectorySteadyStateAcl -Path `$twoStepDir -DirectoryRole 'SharedContainer'
    `$afterTwoStep = [System.IO.Directory]::GetAccessControl(`$twoStepDir, ([System.Security.AccessControl.AccessControlSections]::Owner -bor [System.Security.AccessControl.AccessControlSections]::Access))
    if (`$afterTwoStep.GetOwner([System.Security.Principal.SecurityIdentifier]).Value -ne 'S-1-5-32-544') {
        throw 'Two-step SetOwner failed to set BUILTIN\Administrators owner before unprotecting'
    }
    if (`$afterTwoStep.AreAccessRulesProtected) {
        throw 'SharedContainer must be unprotected after two-step SetOwner'
    }
    `$twoStepReasons = @(Test-CrbSingleSteadyStateAclTarget -TargetPath `$twoStepDir -DirectoryRole 'SharedContainer')
    if (`$twoStepReasons.Count -ne 0) {
        throw ("Two-step SetOwner SharedContainer audit failed: " + (`$twoStepReasons -join '; '))
    }
}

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
    `$lockUsersRules = @(`$lockRules | Where-Object { `$_.IdentityReference.Value -eq 'S-1-5-32-545' })
    if (`$lockUsersRules.Count -eq 0) { throw 'Child lock file must inherit BUILTIN\Users RX for cross-user lock visibility' }
    foreach (`$lu in `$lockUsersRules) {
        `$luBits = ([int64][int]`$lu.FileSystemRights) -band 0xFFFFFFFFL
        if ((`$luBits -band [int64]0x500D0156L) -ne 0) {
            throw ("Cross-user lock file must NOT grant BUILTIN\Users write/append/delete rights (bits=0x" + `$luBits.ToString('X') + ')')
        }
        if ((`$luBits -band [int64]0x200A9L) -ne [int64]0x200A9L) {
            throw ("Cross-user lock file must grant BUILTIN\Users ReadAndExecute (bits=0x" + `$luBits.ToString('X') + ')')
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

Set-CrbDirectorySteadyStateAcl -Path `$aclRoot -DirectoryRole 'Root'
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

            Set-CrbDirectorySteadyStateAcl -Path "${actDrive}:\" -DirectoryRole 'Root'
            foreach ($sub in @('builds', 'cache', 'plugins')) {
                $sp = "${actDrive}:\${sub}"
                [System.IO.Directory]::CreateDirectory($sp) | Out-Null
                Set-CrbDirectorySteadyStateAcl -Path $sp -DirectoryRole 'SharedContainer'
            }
            $actTemp = "${actDrive}:\temp"
            [System.IO.Directory]::CreateDirectory($actTemp) | Out-Null
            Set-CrbDirectorySteadyStateAcl -Path $actTemp -DirectoryRole 'PrivateUserParent'

            Set-CrbDirectorySteadyStateAcl -Path "${invForeignDrive}:\" -DirectoryRole 'Root'

            $invCfgPath = Join-Path $amTestDir "inv_active_cfg.json"
            $invBootDir = Join-Path $amTestDir "inv_boot"
            [System.IO.Directory]::CreateDirectory($invBootDir) | Out-Null
            $invHkcuBase = "Software\CachedRamBuildTest_" + [Guid]::NewGuid().ToString("N")
            $invAimSub = "$invHkcuBase\AIM-tk"
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText($invCfgPath, "{`"schemaVersion`":1,`"volume`":{`"driveLetter`":`"$actDrive`"},`"build`":{`"rootSubfolder`":`"`"}}", $utf8NoBom)

            try {
                $invChild = Invoke-InRunspaceSession -Session $t22Sess -CaptureConsoleStreams -ScriptText @"
`$actDrv = '$actDrive'
`$forDrv = '$invForeignDrive'
`$cfgPath = '$($invCfgPath.Replace("'", "''"))'
`$invBoot = '$($invBootDir.Replace("'", "''"))'
`$invSub = '$invAimSub'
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

`$inv1 = Get-CrbAimDiskInventory -ConfigPath `$cfgPath -RegistryHive CurrentUser -RegistrySubKey `$invSub -BootDir `$invBoot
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
if (`$null -ne `$forDisk1.bootHook) { throw 'Foreign AIM disk must have bootHook=$null' }
if (`$null -eq `$actDisk1.bootHook -or `$actDisk1.bootHook.compliant -or (-not `$actDisk1.bootHook.cimOnly)) {
    throw 'Active CIM-only disk must report bootHook.compliant=false, cimOnly=true'
}

Set-RamDiskSteadyStateAcl -DriveLetter `$actDrv
`$inv2 = Get-CrbAimDiskInventory -ConfigPath `$cfgPath -RegistryHive CurrentUser -RegistrySubKey `$invSub -BootDir `$invBoot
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
            }
            finally {
                try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($invHkcuBase, $false) } catch {}
            }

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
            $icaclsExe = Join-Path $env:SystemRoot "System32\icacls.exe"
            $gwAncOut = (& $icaclsExe $ancPath /grant "*S-1-5-11:(GW)" 2>&1 | Out-String)
            Assert-Equal $LASTEXITCODE 0 "icacls (GW) on ancestor failed: $gwAncOut"

            $chkAncDrift = Test-RamDiskSteadyStateAcl -RootPath "${d}:\" -TempRelPath $rel -RequireLayoutDirs -SkipOwnerCheck:(-not $script:IsCurrentAdmin)
            Assert-Equal $chkAncDrift.compliant $false "Ancestor GenericWrite drift on '${ancPath}' must fail Test-RamDiskSteadyStateAcl"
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

            foreach ($badAct in @('Mount', 'Install', 'Unmount')) {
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
            $aipBootDir = Join-Path $testRoot "aip_boot"
            [System.IO.Directory]::CreateDirectory($aipBootDir) | Out-Null
            $aipChild = Invoke-ProvisionerDotSourcedChild @"
`$hive = [Microsoft.Win32.RegistryHive]::CurrentUser
`$aimTkSub = '$hkcuAip\AIM-tk'
`$bootDir = '$($aipBootDir.Replace("'", "''"))'
`$provInstallDir = '$($provDir.Replace("'", "''"))'
`$isAdmin = `$(if ('$($script:IsCurrentAdmin)' -eq 'True') { `$true } else { `$false })
if (-not `$isAdmin) {
    function Set-CrbBootDirAcl { param([string]`$Path) }
}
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
`$rc = Invoke-AimActionApplyInPlaceSettings -BoundParams `$bound -TargetNewTempRelPath `$NewTempRelPath -RegistryHive `$hive -RegistrySubKey `$aimTkSub -BootDir `$bootDir -ProvisionerInstallDir `$provInstallDir -TestOnlyTrustSource
[Console]::Out.WriteLine('---AIP_END---')
if (`$rc -ne 0) { throw "ApplyInPlaceSettings returned `$rc" }
if (`$script:setVolLbl -ne "${d}:NEW_SUB") { throw "Set-Volume not called: `$script:setVolLbl" }
if ((`$script:defArgs -join ',') -ne "${d}:True") { throw "Set-DefenderPathExclusion not called: `$(`$script:defArgs -join ',')" }

`$expectedAipBootCmd = Join-Path `$bootDir "boot-${d}.cmd"
if (-not [System.IO.File]::Exists(`$expectedAipBootCmd)) { throw 'ApplyInPlaceSettings subfolder relocation must rewrite boot-<Drive>.cmd' }
`$ak = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$aimTkSub, `$false)
if (`$ak.GetValue("${d}_Label") -ne 'NEW_SUB') { `$ak.Close(); throw 'Registry label not updated' }
if (`$ak.GetValue("${d}_RunObject", '') -ne `$expectedAipBootCmd) { `$ak.Close(); throw 'Registry RunObject not updated by ApplyInPlaceSettings' }
`$ak.Close()

`$aipSpec = Get-CrbExpectedBootHookSpec -DriveLetter '$d' -TempRelPath '$newRel' -BootDir `$bootDir -ProvisionerInstallDir `$provInstallDir
`$actualCmdTxt = [System.IO.File]::ReadAllText(`$expectedAipBootCmd, (New-Object System.Text.UTF8Encoding(`$false)))
if (`$actualCmdTxt -ne `$aipSpec.Content) { throw 'ApplyInPlaceSettings boot-<Drive>.cmd content did not match new TempRelPathB64' }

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
        Reset-TestDirectoryAclTree -RootPath $newDriveBacking
        $newDrive = ''
        $newMapped = $false
        $hkcu7 = "Software\CachedRamBuildTest_" + [Guid]::NewGuid().ToString("N")
        $bootDir7 = Join-Path $testRoot "boot7"
        [System.IO.Directory]::CreateDirectory($bootDir7) | Out-Null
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
`$hive = [Microsoft.Win32.RegistryHive]::CurrentUser
`$aimTkSub = '$hkcu7\AIM-tk'
`$bootDir = '$($bootDir7.Replace("'", "''"))'
`$provInstallDir = '$($provDir.Replace("'", "''"))'
`$isAdmin = `$(if ('$($script:IsCurrentAdmin)' -eq 'True') { `$true } else { `$false })
if (-not `$isAdmin) {
    function Set-CrbBootDirAcl { param([string]`$Path) }
}
Write-AimDriveRegistryKeys -DriveLetter `$oldDrv -SizeGB 4 -Dynamic 1 -BlockSizeExp 17 -Label 'OLD' -RegistryHive `$hive -RegistrySubKey `$aimTkSub | Out-Null
Write-AimDriveRegistryKeys -DriveLetter `$newDrv -SizeGB 4 -Dynamic 1 -BlockSizeExp 17 -Label 'RAMBUILD' -RegistryHive `$hive -RegistrySubKey `$aimTkSub | Out-Null
function Assert-StaticCommitHeadroom { param([int]`$SizeGB, [int]`$Dynamic) }
function Assert-InstalledAimTrusted { param([switch]`$RefreshTrustedAimHashes, [string]`$ExpectedInstalledDigest='') }
function Assert-DriveUnoccupied { param([string]`$DriveLetter, [string]`$MessagePrefix='') }
function Invoke-MountAimVolume {
    param(`$DriveLetter, `$SizeGB, `$Dynamic, `$BlockSizeExp, `$Label, `$UserSid, `$WaitTimeoutSec, `$DefenderExclusionFlag, [switch]`$SkipPreMountChecks, [switch]`$SuppressStatusLine, [switch]`$AdminOnly, [string]`$TempRelPath='', [string]`$ProvisionerInstallDir='', [switch]`$TestOnlyTrustSource)
    return 0
}
function New-OnDiskStagingRunDir {
    param([string]`$StagingBase, [string]`$UserSid)
    `$d = Join-Path `$StagingBase ('run_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    [System.IO.Directory]::CreateDirectory(`$d) | Out-Null
    return `$d
}
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$false }
function Invoke-DismountAimVolume {
    param([string]`$DriveLetter, [switch]`$Force, `$RegistryHive=`$null, [string]`$RegistrySubKey='', [string]`$BootDir='')
    if (`$null -ne `$RegistryHive -and -not [string]::IsNullOrWhiteSpace(`$RegistrySubKey)) {
        Remove-CrbVolumeBootHook -DriveLetter `$DriveLetter -RegistryHive `$RegistryHive -RegistrySubKey `$RegistrySubKey -BootDir `$BootDir
        Remove-AimDriveRegistryKeys -DriveLetter `$DriveLetter -RegistryHive `$RegistryHive -RegistrySubKey `$RegistrySubKey | Out-Null
    }
}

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
`$rcMove = Invoke-AimActionMoveDriveLetter -TargetNewTempRelPath `$NewTempRelPath -RegistryHive `$hive -RegistrySubKey `$aimTkSub -BootDir `$bootDir -ProvisionerInstallDir `$provInstallDir -TestOnlyTrustSource
if (`$rcMove -ne 0) { throw "MoveDriveLetter returned `$rcMove" }

if (-not [System.IO.File]::Exists("`${newDrv}:\work\crb\builds\app.bin")) { throw 'Moved build file missing under work\crb\builds' }
if (-not [System.IO.File]::Exists("`${newDrv}:\work\crb\cache\cc.dat")) { throw 'Moved cache file missing under work\crb\cache' }
if ([System.IO.File]::Exists("`${newDrv}:\work\crb\temp\scratch.tmp")) { throw 'Old temp scratch must be excluded from MoveDriveLetter' }
if ([System.IO.File]::Exists("`${newDrv}:\work\crb\tests\testrun.tmp")) { throw 'Old tests data must be excluded from MoveDriveLetter' }
if ([System.IO.Directory]::Exists("`${newDrv}:\legacy\builds")) { throw 'Legacy builds dir should have relocated cleanly out of legacy\' }

`$isAdmin = `$(if ('$($script:IsCurrentAdmin)' -eq 'True') { `$true } else { `$false })
`$chkNew = Test-RamDiskSteadyStateAcl -RootPath "`${newDrv}:\" -TempRelPath 'work\crb\temp' -RequireLayoutDirs -SkipOwnerCheck:(-not `$isAdmin)
if (-not `$chkNew.compliant) { throw ("Moved drive multi-segment steady-state ACL not compliant: " + (`$chkNew.reasons -join '; ')) }
`$expectedMoveBoot = Join-Path `$bootDir "boot-`${newDrv}.cmd"
if (-not [System.IO.File]::Exists(`$expectedMoveBoot)) { throw 'MoveDriveLetter must register boot-<New>.cmd' }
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
`$hive = [Microsoft.Win32.RegistryHive]::CurrentUser
`$aimTkSub = '$hkcu7\AIM-tk'
`$bootDir = '$($bootDir7.Replace("'", "''"))'
`$provInstallDir = '$($provDir.Replace("'", "''"))'
`$isAdmin = `$(if ('$($script:IsCurrentAdmin)' -eq 'True') { `$true } else { `$false })
if (-not `$isAdmin) {
    function Set-CrbBootDirAcl { param([string]`$Path) }
}
Write-AimDriveRegistryKeys -DriveLetter `$drv -SizeGB 4 -Dynamic 1 -BlockSizeExp 17 -Label 'REB_SUB' -RegistryHive `$hive -RegistrySubKey `$aimTkSub | Out-Null
function Assert-StaticCommitHeadroom { param([int]`$SizeGB, [int]`$Dynamic) }
function Assert-InstalledAimTrusted { param([switch]`$RefreshTrustedAimHashes, [string]`$ExpectedInstalledDigest='') }
function Invoke-DismountAimVolume { param([string]`$DriveLetter, [switch]`$Force) }
function Invoke-MountAimVolume {
    param(`$DriveLetter, `$SizeGB, `$Dynamic, `$BlockSizeExp, `$Label, `$UserSid, `$WaitTimeoutSec, `$DefenderExclusionFlag, [switch]`$SkipPreMountChecks, [switch]`$SuppressStatusLine, [switch]`$AdminOnly, [string]`$TempRelPath='', [string]`$ProvisionerInstallDir='', [switch]`$TestOnlyTrustSource)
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
`$rcReb = Invoke-AimActionRebuild -ScExe 'sc.exe' -TargetNewTempRelPath `$NewTempRelPath -RegistryHive `$hive -RegistrySubKey `$aimTkSub -BootDir `$bootDir -ProvisionerInstallDir `$provInstallDir -TestOnlyTrustSource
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
`$expectedRebBoot = Join-Path `$bootDir "boot-`${drv}.cmd"
if (-not [System.IO.File]::Exists(`$expectedRebBoot)) { throw 'Rebuild must register boot-<Drive>.cmd' }
Write-Output 'REBUILD_RELOCATE_OK'
"@
            Assert-Equal $rebRelocChild.ExitCode 0 "Rebuild relocate child failed: $($rebRelocChild.Output)"
            Assert-True ($rebRelocChild.Output -match 'REBUILD_RELOCATE_OK') "Expected REBUILD_RELOCATE_OK"
        }
        finally {
            try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($hkcu7, $false) } catch {}
            if ($newMapped) { Remove-TestSubstDrive -DriveLetter $newDrive }
            Reset-TestDirectoryAclTree -RootPath $newDriveBacking
            Reset-TestSubstBackingDir -BackingPath $script:substBacking
        }
    }

    Assert-Test "8. InitVolumeAcl action (-TempRelPathB64 validation, -RegisterBootHook opt-in, CIM_ONLY skip, signed-only aim_ll, boot EventLog & -WaitTimeoutMs mutex)" {
        Reset-TestSubstBackingDir -BackingPath $script:substBacking
        $hkcuInit = "Software\CachedRamBuildTest_" + [Guid]::NewGuid().ToString("N")
        try {
            $d = $script:substDrive
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            $validB64 = [Convert]::ToBase64String($utf8NoBom.GetBytes('crb\sub\temp'))
            $badPathB64 = [Convert]::ToBase64String($utf8NoBom.GetBytes('..\escape'))
            $badUtf8B64 = [Convert]::ToBase64String([byte[]]@(0xFF, 0xFE, 0xFD))
            $oversizedB64 = 'A' * 513

            $rB64OnMount = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-TempRelPathB64", $validB64)
            Assert-Equal $rB64OnMount.ExitCode 1 "-TempRelPathB64 must be rejected on non-InitVolumeAcl actions"
            Assert-True ($rB64OnMount.Output -match '-TempRelPathB64 can only be used with -Action InitVolumeAcl') "Unexpected msg: $($rB64OnMount.Output)"

            $rHookOnMount = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-RegisterBootHook")
            Assert-Equal $rHookOnMount.ExitCode 1 "-RegisterBootHook must be rejected on non-InitVolumeAcl actions"
            Assert-True ($rHookOnMount.Output -match '-RegisterBootHook can only be used with -Action InitVolumeAcl') "Unexpected msg: $($rHookOnMount.Output)"

            $rMutualEx = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "InitVolumeAcl", "-DriveLetter", "W", "-TempRelPath", "temp", "-TempRelPathB64", $validB64)
            Assert-Equal $rMutualEx.ExitCode 1 "-TempRelPath and -TempRelPathB64 mutual exclusion must fail"
            Assert-True ($rMutualEx.Output -match 'mutually exclusive') "Unexpected msg: $($rMutualEx.Output)"

            $rOversized = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "InitVolumeAcl", "-DriveLetter", "W", "-TempRelPathB64", $oversizedB64)
            Assert-Equal $rOversized.ExitCode 1 "Oversized -TempRelPathB64 must fail"
            Assert-True ($rOversized.Output -match 'exceeds maximum length') "Unexpected msg: $($rOversized.Output)"

            $rBadB64 = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "InitVolumeAcl", "-DriveLetter", "W", "-TempRelPathB64", "not!valid=b64")
            Assert-Equal $rBadB64.ExitCode 1 "Malformed Base64 -TempRelPathB64 must fail"

            $rBadUtf8 = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "InitVolumeAcl", "-DriveLetter", "W", "-TempRelPathB64", $badUtf8B64)
            Assert-Equal $rBadUtf8.ExitCode 1 "Invalid UTF-8 -TempRelPathB64 must fail"

            $rBadDecoded = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "InitVolumeAcl", "-DriveLetter", "W", "-TempRelPathB64", $badPathB64)
            Assert-Equal $rBadDecoded.ExitCode 1 "Unsafe decoded -TempRelPathB64 must fail"

            $rBadSid = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "InitVolumeAcl", "-DriveLetter", "W", "-UserSid", "not-a-sid")
            Assert-Equal $rBadSid.ExitCode 1 "Invalid -UserSid on InitVolumeAcl must fail"

            $provText = [System.IO.File]::ReadAllText($provPath)
            Assert-True ($provText -match "(?s)mutexWaitMs\s*=\s*if\s*\(\`$Action\s*-eq\s*'InitVolumeAcl'\)\s*\{\s*25000\s*\}") "Elevated-AimProvisioner must pass WaitTimeoutMs=25000 for InitVolumeAcl"

            # Verify Enter-ProvisionerActiveMutex -WaitTimeoutMs fails on timeout from another thread and waits cleanly
            Invoke-WithProvisionerMutexTestLock {
                $curSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
                $waitRs = [runspacefactory]::CreateRunspace()
                $waitRs.Open()
                $waitPs = [powershell]::Create()
                $waitPs.Runspace = $waitRs
                $heldSignal = New-Object System.Threading.ManualResetEventSlim($false)
                $waitRs.SessionStateProxy.SetVariable('CRB_HeldSignal', $heldSignal)
                $holderScript = @"
. '$($provPath.Replace("'", "''"))' -TestOnlyTrustSource
`$h = Enter-ProvisionerActiveMutex -UserSid '$curSid' -TestOnlyTrustSource
`$CRB_HeldSignal.Set()
Start-Sleep -Milliseconds 450
Exit-ProvisionerActiveMutex -Handle `$h
"@
                $null = $waitPs.AddScript($holderScript)
                $asyncHandle = $waitPs.BeginInvoke()
                try {
                    Assert-True ($heldSignal.Wait(10000)) "Background mutex holder did not signal acquisition in time"
                    $threwTimeout = $false
                    try {
                        Enter-ProvisionerActiveMutex -UserSid $curSid -WaitTimeoutMs 50 -TestOnlyTrustSource | Out-Null
                    }
                    catch {
                        $threwTimeout = $_.Exception.Message -match 'already active'
                    }
                    Assert-True $threwTimeout "Enter-ProvisionerActiveMutex -WaitTimeoutMs 50 must fail while mutex is held on another thread"

                    $mAcquired = Enter-ProvisionerActiveMutex -UserSid $curSid -WaitTimeoutMs 5000 -TestOnlyTrustSource
                    Assert-True ($null -ne $mAcquired -and $mAcquired.Owned) "Enter-ProvisionerActiveMutex -WaitTimeoutMs 5000 must acquire mutex once holder releases"
                    Exit-ProvisionerActiveMutex -Handle $mAcquired
                }
                finally {
                    try { $waitPs.EndInvoke($asyncHandle) | Out-Null } catch {}
                    $heldSignal.Dispose()
                    $waitPs.Dispose()
                    $waitRs.Dispose()
                }
            }

            $initBootDir = Join-Path $testRoot "init_boot"
            [System.IO.Directory]::CreateDirectory($initBootDir) | Out-Null
            $initChild = Invoke-ProvisionerDotSourcedChild @"
`$drv = '$d'
`$hive = [Microsoft.Win32.RegistryHive]::CurrentUser
`$aimTkSub = '$hkcuInit\AIM-tk'
`$bootDir = '$($initBootDir.Replace("'", "''"))'
`$provInstallDir = '$($provDir.Replace("'", "''"))'
`$isAdmin = `$(if ('$($script:IsCurrentAdmin)' -eq 'True') { `$true } else { `$false })
if (-not `$isAdmin) {
    function Set-CrbBootDirAcl { param([string]`$Path) }
}

`$script:aimLlSignedCalls = 0
`$script:eventLogs = New-Object System.Collections.Generic.List[string]
function Test-AimLlSigned { `$script:aimLlSignedCalls++ }
function Assert-InstalledAimTrusted { throw 'TRUST_MUST_NOT_RUN_FOR_INITVOLUMEACL' }
function Write-CrbBootInitEventLog { param([string]`$Message, `$EntryType=`$null) `$script:eventLogs.Add(`$Message) }

# 1. Non-AIM drive rejection in interactive (-RegisterBootHook) mode
function Test-ActiveAimVolume { param([string]`$DriveLetter) return `$false }
`$DriveLetter = `$drv
`$UserSid = ''
`$TempRelPath = ''
`$TempRelPathB64 = ''
`$threwNonAim = `$false
try {
    Invoke-AimActionInitVolumeAcl -ProvisionerInstallDir `$provInstallDir -RegistryHive `$hive -RegistrySubKey `$aimTkSub -BootDir `$bootDir -RegisterBootHookOverride -TestOnlyTrustSource | Out-Null
} catch {
    `$threwNonAim = `$_.Exception.Message -match 'not an active AIM virtual volume'
}
if (-not `$threwNonAim) { throw 'InitVolumeAcl must refuse non-AIM drive' }

# 2. Signed-only aim_ll + -RegisterBootHook CIM_ONLY output + omitted -UserSid + decoded -TempRelPathB64
function Test-ActiveAimVolume { param([string]`$DriveLetter) return (`$DriveLetter -eq `$drv) }
`$TempRelPathB64 = '$validB64'
[Console]::Out.WriteLine('---INIT_CIM_BEGIN---')
`$rcCim = Invoke-AimActionInitVolumeAcl -ProvisionerInstallDir `$provInstallDir -RegistryHive `$hive -RegistrySubKey `$aimTkSub -BootDir `$bootDir -RegisterBootHookOverride -TestOnlyTrustSource
[Console]::Out.WriteLine('---INIT_CIM_END---')
if (`$rcCim -ne 0) { throw "InitVolumeAcl CIM_ONLY failed: `$rcCim" }
if (`$script:aimLlSignedCalls -lt 2) { throw 'InitVolumeAcl must call Test-AimLlSigned' }
if ([System.IO.File]::Exists((Join-Path `$bootDir "boot-${d}.cmd"))) { throw 'CIM_ONLY InitVolumeAcl must NOT create boot-<Drive>.cmd' }
`$isAdmin = `$(if ('$($script:IsCurrentAdmin)' -eq 'True') { `$true } else { `$false })
`$chkInit = Test-RamDiskSteadyStateAcl -RootPath "`${drv}:\" -TempRelPath 'crb\sub\temp' -RequireLayoutDirs -SkipOwnerCheck:(-not `$isAdmin)
if (-not `$chkInit.compliant) { throw ("InitVolumeAcl ACL verify failed: " + (`$chkInit.reasons -join '; ')) }

# 3. -RegisterBootHook with prefixed registry creates boot-<Drive>.cmd & <Drive>_RunObject
Write-AimDriveRegistryKeys -DriveLetter `$drv -SizeGB 4 -Dynamic 1 -BlockSizeExp 17 -Label 'INIT' -RegistryHive `$hive -RegistrySubKey `$aimTkSub | Out-Null
`$rcHook = Invoke-AimActionInitVolumeAcl -ProvisionerInstallDir `$provInstallDir -RegistryHive `$hive -RegistrySubKey `$aimTkSub -BootDir `$bootDir -RegisterBootHookOverride -TestOnlyTrustSource
if (`$rcHook -ne 0) { throw "InitVolumeAcl with -RegisterBootHook failed: `$rcHook" }
`$bootCmdFile = Join-Path `$bootDir "boot-${d}.cmd"
if (-not [System.IO.File]::Exists(`$bootCmdFile)) { throw 'InitVolumeAcl -RegisterBootHook must create boot-<Drive>.cmd' }
`$akInit = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$aimTkSub, `$false)
if (`$akInit.GetValue("${d}_RunObject", '') -ne `$bootCmdFile) { `$akInit.Close(); throw 'InitVolumeAcl -RegisterBootHook must write <Drive>_RunObject' }
`$akInit.Close()

# 4. Boot-mode (-RegisterBootHook omitted): applies ACLs without rewriting boot hook
[System.IO.File]::Delete(`$bootCmdFile)
`$rcBoot = Invoke-AimActionInitVolumeAcl -ProvisionerInstallDir `$provInstallDir -RegistryHive `$hive -RegistrySubKey `$aimTkSub -BootDir `$bootDir -TestOnlyTrustSource
if (`$rcBoot -ne 0) { throw "InitVolumeAcl boot-mode failed: `$rcBoot" }
if ([System.IO.File]::Exists(`$bootCmdFile)) { throw 'Boot-mode InitVolumeAcl must NOT rewrite boot-<Drive>.cmd' }

# 5. Boot-mode failure logs to Event Log helper and rethrows
function Set-RamDiskSteadyStateAcl { param([string]`$DriveLetter, [string]`$TempRelPath='') throw 'SIMULATED_BOOT_FAIL' }
`$threwBootFail = `$false
try {
    Invoke-AimActionInitVolumeAcl -ProvisionerInstallDir `$provInstallDir -RegistryHive `$hive -RegistrySubKey `$aimTkSub -BootDir `$bootDir -TestOnlyTrustSource | Out-Null
} catch {
    `$threwBootFail = `$_.Exception.Message -match 'SIMULATED_BOOT_FAIL'
}
if (-not `$threwBootFail -or `$script:eventLogs.Count -ne 1 -or `$script:eventLogs[0] -notmatch 'SIMULATED_BOOT_FAIL') {
    throw 'Boot-mode failure must call Write-CrbBootInitEventLog and rethrow'
}
Write-Output 'INIT_VOLUME_ACL_OK'
"@
            Assert-Equal $initChild.ExitCode 0 "InitVolumeAcl child failed: $($initChild.Output)"
            Assert-True ($initChild.Output -match 'INIT_VOLUME_ACL_OK') "Expected INIT_VOLUME_ACL_OK"
            Assert-True ($initChild.Output -match 'BOOT_HOOK_SKIPPED=CIM_ONLY') "Expected BOOT_HOOK_SKIPPED=CIM_ONLY on CIM-only volume"
        }
        finally {
            try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($hkcuInit, $false) } catch {}
            Reset-TestSubstBackingDir -BackingPath $script:substBacking
        }
    }

    Assert-Test "9. Boot-hook lifecycle (Set/Remove/Test-CrbVolumeBootHook, Set-CrbProgramDataRootAcl, HKLM LPE guard, file ACL/ADS/reparse/BOM & Dismount cleanup)" {
        $bhRoot = Join-Path $testRoot "boot_hook_suite"
        $bhBootDir = Join-Path $bhRoot "boot"
        $bhBootAclDir = Join-Path $bhRoot "boot_acl_check"
        $bhPdDir = Join-Path $bhRoot "pd_root"
        [System.IO.Directory]::CreateDirectory($bhBootDir) | Out-Null
        [System.IO.Directory]::CreateDirectory($bhBootAclDir) | Out-Null
        [System.IO.Directory]::CreateDirectory($bhPdDir) | Out-Null

        # 1. Set-CrbProgramDataRootAcl & Set-CrbBootDirAcl boundary checks
        try {
            Set-CrbProgramDataRootAcl -Path $bhPdDir
            $pdSec = [System.IO.Directory]::GetAccessControl($bhPdDir, ([System.Security.AccessControl.AccessControlSections]::Owner -bor [System.Security.AccessControl.AccessControlSections]::Access))
            Assert-True $pdSec.AreAccessRulesProtected "Set-CrbProgramDataRootAcl must enable ACL protection"
            $pdUsers = @($pdSec.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]) | Where-Object { $_.IdentityReference.Value -eq 'S-1-5-32-545' })
            Assert-Equal $pdUsers.Count 1 "ProgramData root must have exactly 1 BUILTIN\Users ACE"
            $pdUsersBits = ([int64][int]$pdUsers[0].FileSystemRights) -band 0xFFFFFFFFL
            Assert-Equal $pdUsers[0].InheritanceFlags ([System.Security.AccessControl.InheritanceFlags]::None) "ProgramData Users ACE must be InheritanceFlags::None"
            Assert-True (($pdUsersBits -band [int64]0xA0L) -eq [int64]0xA0L) "ProgramData Users ACE must include Traverse|ReadAttributes (0xA0)"
            Assert-Equal ($pdUsersBits -band [int64]0x500F015FL) ([int64]0) "ProgramData Users ACE must not grant ListDirectory, ReadPermissions, or write/delete rights"
        }
        finally {
            Reset-TestDirectoryAclTree -RootPath $bhPdDir
        }

        try {
            Set-CrbBootDirAcl -Path $bhBootAclDir
            $bdSec = [System.IO.Directory]::GetAccessControl($bhBootAclDir, ([System.Security.AccessControl.AccessControlSections]::Owner -bor [System.Security.AccessControl.AccessControlSections]::Access))
            Assert-True $bdSec.AreAccessRulesProtected "Set-CrbBootDirAcl must enable ACL protection"
            $bdUsers = @($bdSec.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]) | Where-Object { $_.IdentityReference.Value -eq 'S-1-5-32-545' })
            Assert-Equal $bdUsers.Count 1 "boot\ dir must have exactly 1 BUILTIN\Users ACE"
            $bdUsersBits = ([int64][int]$bdUsers[0].FileSystemRights) -band 0xFFFFFFFFL
            Assert-Equal $bdUsers[0].InheritanceFlags ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit) "boot\ Users ACE must be (OI)(CI)"
            Assert-True (($bdUsersBits -band [int64]0x200A9L) -eq [int64]0x200A9L) "boot\ Users ACE must include RX"
            Assert-Equal ($bdUsersBits -band [int64]0x500D0156L) ([int64]0) "boot\ Users ACE must not grant write/delete rights"
        }
        finally {
            Reset-TestDirectoryAclTree -RootPath $bhBootAclDir
        }

        # 2. Get-CrbExpectedBootHookSpec canonical '' -> 'temp' parity & format
        $specEmpty = Get-CrbExpectedBootHookSpec -DriveLetter 'r' -TempRelPath '' -BootDir $bhBootDir -ProvisionerInstallDir $provDir
        $specTemp = Get-CrbExpectedBootHookSpec -DriveLetter 'R' -TempRelPath ' /temp/ ' -BootDir $bhBootDir -ProvisionerInstallDir $provDir
        Assert-Equal $specEmpty.CanonicalTempRelPath 'temp' "Empty TempRelPath must canonicalize to 'temp'"
        Assert-Equal $specEmpty.TempRelPathB64 'dGVtcA==' "Canonical 'temp' Base64 mismatch"
        Assert-Equal $specEmpty.Content $specTemp.Content "Empty and 'temp' boot specs must be identical"
        Assert-True ($specEmpty.Content.Contains("`r`n")) "Boot hook content must use CRLF line endings"
        Assert-True ($specEmpty.Content -match '-Action InitVolumeAcl -DriveLetter R -TempRelPathB64 "dGVtcA=="') "Boot hook command-line mismatch"

        # 3. -TestOnlyTrustSource / non-Program-Files production HKLM refusal
        Assert-Throws {
            Set-CrbVolumeBootHook -DriveLetter 'R' -RegistryHive LocalMachine -BootDir $bhBootDir -ProvisionerInstallDir $provDir -TestOnlyTrustSource
        } 'Refusing to register -TestOnlyTrustSource' "Production HKLM must refuse -TestOnlyTrustSource"
        Assert-Throws {
            Set-CrbVolumeBootHook -DriveLetter 'R' -RegistryHive LocalMachine -BootDir $bhBootDir -ProvisionerInstallDir $bhRoot
        } 'Refusing to register non-Program-Files' "Production HKLM must refuse non-Program-Files provisioner dir"

        # 4. Prefixed, unprefixed, CIM-only, file-level ACL/ADS/reparse/BOM, and Dismount/DismountAll cleanup
        if (-not $script:IsCurrentAdmin) {
            # Give $bhBootDir a protected SYSTEM+Admins+Users:RX+$me:FullControl ACL so no S-1-5-11 ACE inherits onto boot-*.cmd
            $bhMe = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
            $bhInh = ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)
            $bhBootSec = New-Object System.Security.AccessControl.DirectorySecurity
            $bhBootSec.SetAccessRuleProtection($true, $false)
            $bhBootSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(([System.Security.Principal.SecurityIdentifier]'S-1-5-18'), 'FullControl', $bhInh, 'None', 'Allow')))
            $bhBootSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(([System.Security.Principal.SecurityIdentifier]'S-1-5-32-544'), 'FullControl', $bhInh, 'None', 'Allow')))
            $bhBootSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(([System.Security.Principal.SecurityIdentifier]'S-1-5-32-545'), 'ReadAndExecute', $bhInh, 'None', 'Allow')))
            $bhBootSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($bhMe, 'FullControl', $bhInh, 'None', 'Allow')))
            [System.IO.Directory]::SetAccessControl($bhBootDir, $bhBootSec)
        }
        $bhFreeLetters = @(Get-FreeTestDriveLetters -Count 2)
        $bhDrvA = $bhFreeLetters[0]
        $bhDrvB = $bhFreeLetters[1]
        $hkcuBh = "Software\CachedRamBuildTest_" + [Guid]::NewGuid().ToString("N")
        try {
            $bhChild = Invoke-ProvisionerDotSourcedChild @"
`$drvA = '$bhDrvA'
`$drvB = '$bhDrvB'
`$hive = [Microsoft.Win32.RegistryHive]::CurrentUser
`$aimSub = '$hkcuBh\AIM-tk'
`$bootDir = '$($bhBootDir.Replace("'", "''"))'
`$provInstallDir = '$($provDir.Replace("'", "''"))'
`$isAdmin = `$(if ('$($script:IsCurrentAdmin)' -eq 'True') { `$true } else { `$false })
`$curSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
`$icaclsExe = Join-Path `$env:SystemRoot 'System32\icacls.exe'
if (-not `$isAdmin) {
    function Set-CrbBootDirAcl { param([string]`$Path) }
}

# CIM-only
`$cimKey = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey(`$aimSub, `$true)
`$cimKey.Close()
`$cimSet = Set-CrbVolumeBootHook -DriveLetter `$drvA -TempRelPath '' -RegistryHive `$hive -RegistrySubKey `$aimSub -BootDir `$bootDir -ProvisionerInstallDir `$provInstallDir -TestOnlyTrustSource
if (`$cimSet.Registered -or `$cimSet.Reason -ne 'CIM_ONLY') { throw 'CIM-only Set-CrbVolumeBootHook must return Registered=false, Reason=CIM_ONLY' }
`$cimChk = Test-CrbVolumeBootHook -DriveLetter `$drvA -TempRelPath '' -RegistryHive `$hive -RegistrySubKey `$aimSub -BootDir `$bootDir -ProvisionerInstallDir `$provInstallDir
if (`$cimChk.compliant -or (-not `$cimChk.cimOnly)) { throw 'CIM-only Test-CrbVolumeBootHook must return compliant=false, cimOnly=true' }

# Unprefixed schema (WantedDrive=[int][char]`$drvB, RDMountCurrent=1)
`$uKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$aimSub, `$true)
`$uKey.SetValue('WantedDrive', [int][char]`$drvB, [Microsoft.Win32.RegistryValueKind]::DWord)
`$uKey.SetValue('RDMountCurrent', 1, [Microsoft.Win32.RegistryValueKind]::DWord)
`$uKey.Close()
`$unprefSet = Set-CrbVolumeBootHook -DriveLetter `$drvB -TempRelPath '' -RegistryHive `$hive -RegistrySubKey `$aimSub -BootDir `$bootDir -ProvisionerInstallDir `$provInstallDir -TestOnlyTrustSource
if (-not `$unprefSet.Registered -or `$unprefSet.Schema -ne 'unprefixed' -or `$unprefSet.ValueName -ne 'RunObject') {
    throw 'Unprefixed Set-CrbVolumeBootHook mismatch'
}
`$unprefChk = Test-CrbVolumeBootHook -DriveLetter `$drvB -TempRelPath 'temp' -RegistryHive `$hive -RegistrySubKey `$aimSub -BootDir `$bootDir -ProvisionerInstallDir `$provInstallDir
`$unprefNonOwner = @(`$unprefChk.reasons | Where-Object { `$_ -notmatch ("non-admin owner|failed admin-only|disallowed write access to '" + [regex]::Escape(`$curSid) + "'") })
if (`$unprefNonOwner.Count -ne 0) { throw ("Unprefixed clean boot hook failed non-owner checks: " + (`$unprefNonOwner -join '; ')) }
if (`$isAdmin -and (-not `$unprefChk.compliant)) { throw ("Elevated unprefixed boot hook must pass: " + (`$unprefChk.reasons -join '; ')) }

# Prefixed schema (`$drvA) + pre-existing file/ADS replacement
Write-AimDriveRegistryKeys -DriveLetter `$drvA -SizeGB 4 -Dynamic 1 -BlockSizeExp 17 -Label 'TEST' -RegistryHive `$hive -RegistrySubKey `$aimSub | Out-Null
`$bootACmd = Join-Path `$bootDir "boot-`${drvA}.cmd"
[System.IO.File]::WriteAllText(`$bootACmd, 'stale')
Set-Content -LiteralPath `$bootACmd -Stream 'Zone.Identifier' -Value '[ZoneTransfer]'
`$prefSet = Set-CrbVolumeBootHook -DriveLetter `$drvA -TempRelPath 'crb\temp' -RegistryHive `$hive -RegistrySubKey `$aimSub -BootDir `$bootDir -ProvisionerInstallDir `$provInstallDir -TestOnlyTrustSource
if (-not `$prefSet.Registered -or `$prefSet.Schema -ne 'prefixed' -or `$prefSet.ValueName -ne "`${drvA}_RunObject") {
    throw 'Prefixed Set-CrbVolumeBootHook mismatch'
}
`$streamsAfter = @(Get-Item -LiteralPath `$bootACmd -Stream *)
if ((@(`$streamsAfter | Where-Object { `$_.Stream -ne ':`$DATA' })).Count -ne 0) {
    throw 'Set-CrbVolumeBootHook must strip unexpected ADS from boot-<Drive>.cmd'
}
`$prefChk = Test-CrbVolumeBootHook -DriveLetter `$drvA -TempRelPath 'crb\temp' -RegistryHive `$hive -RegistrySubKey `$aimSub -BootDir `$bootDir -ProvisionerInstallDir `$provInstallDir
`$prefNonOwner = @(`$prefChk.reasons | Where-Object { `$_ -notmatch ("non-admin owner|failed admin-only|disallowed write access to '" + [regex]::Escape(`$curSid) + "'") })
if (`$prefNonOwner.Count -ne 0) { throw ("Prefixed clean boot hook failed non-owner checks: " + (`$prefNonOwner -join '; ')) }

# File-level drift checks: ADS, UTF-8 BOM, non-admin write ACE, content drift, RunObject mismatch
Set-Content -LiteralPath `$bootACmd -Stream 'evil' -Value 'payload'
`$adsChk = Test-CrbVolumeBootHook -DriveLetter `$drvA -TempRelPath 'crb\temp' -RegistryHive `$hive -RegistrySubKey `$aimSub -BootDir `$bootDir -ProvisionerInstallDir `$provInstallDir
if ((`$adsChk.reasons -join '; ') -notmatch 'alternate data stream') { throw 'Test-CrbVolumeBootHook must reject unexpected ADS' }
Remove-Item -LiteralPath `$bootACmd -Stream 'evil'

`$utf8Bom = New-Object System.Text.UTF8Encoding(`$true)
`$expectedASpec = Get-CrbExpectedBootHookSpec -DriveLetter `$drvA -TempRelPath 'crb\temp' -BootDir `$bootDir -ProvisionerInstallDir `$provInstallDir
[System.IO.File]::WriteAllText(`$bootACmd, `$expectedASpec.Content, `$utf8Bom)
`$bomChk = Test-CrbVolumeBootHook -DriveLetter `$drvA -TempRelPath 'crb\temp' -RegistryHive `$hive -RegistrySubKey `$aimSub -BootDir `$bootDir -ProvisionerInstallDir `$provInstallDir
if ((`$bomChk.reasons -join '; ') -notmatch 'UTF-8 BOM') { throw 'Test-CrbVolumeBootHook must reject UTF-8 BOM' }

Set-CrbVolumeBootHook -DriveLetter `$drvA -TempRelPath 'crb\temp' -RegistryHive `$hive -RegistrySubKey `$aimSub -BootDir `$bootDir -ProvisionerInstallDir `$provInstallDir -TestOnlyTrustSource | Out-Null
`$gwFileOut = (& `$icaclsExe `$bootACmd /grant "*S-1-5-32-545:(GW)" 2>&1 | Out-String)
if (`$LASTEXITCODE -ne 0) { throw "icacls (GW) on boot-`${drvA}.cmd failed: `$gwFileOut" }
`$aceChk = Test-CrbVolumeBootHook -DriveLetter `$drvA -TempRelPath 'crb\temp' -RegistryHive `$hive -RegistrySubKey `$aimSub -BootDir `$bootDir -ProvisionerInstallDir `$provInstallDir
if ((`$aceChk.reasons -join '; ') -notmatch 'disallowed write access to ''S-1-5-32-545''') { throw 'Test-CrbVolumeBootHook must reject non-admin write ACE on file' }

Set-CrbVolumeBootHook -DriveLetter `$drvA -TempRelPath 'crb\temp' -RegistryHive `$hive -RegistrySubKey `$aimSub -BootDir `$bootDir -ProvisionerInstallDir `$provInstallDir -TestOnlyTrustSource | Out-Null
[System.IO.File]::WriteAllText(`$bootACmd, '@echo off', (New-Object System.Text.UTF8Encoding(`$false)))
`$cntChk = Test-CrbVolumeBootHook -DriveLetter `$drvA -TempRelPath 'crb\temp' -RegistryHive `$hive -RegistrySubKey `$aimSub -BootDir `$bootDir -ProvisionerInstallDir `$provInstallDir
if ((`$cntChk.reasons -join '; ') -notmatch 'content drift') { throw 'Test-CrbVolumeBootHook must reject content drift' }

# Reparse point detection on boot-<Drive>.cmd
[System.IO.File]::Delete(`$bootACmd)
`$juncTarget = Join-Path '$($bhRoot.Replace("'", "''"))' 'junc_target'
[System.IO.Directory]::CreateDirectory(`$juncTarget) | Out-Null
`$null = & cmd /c mklink /J "`"`$bootACmd`"" "`"`$juncTarget`""
try {
    `$repChk = Test-CrbVolumeBootHook -DriveLetter `$drvA -TempRelPath 'crb\temp' -RegistryHive `$hive -RegistrySubKey `$aimSub -BootDir `$bootDir -ProvisionerInstallDir `$provInstallDir
    if ((`$repChk.reasons -join '; ') -notmatch 'reparse point') { throw 'Test-CrbVolumeBootHook must reject reparse point at boot-<Drive>.cmd' }
}
finally {
    if ([System.IO.Directory]::Exists(`$bootACmd)) { [System.IO.Directory]::Delete(`$bootACmd, `$false) }
}

# Cleanup across Invoke-DismountAimVolume & Invoke-DismountAllAimUnits
Set-CrbVolumeBootHook -DriveLetter `$drvA -TempRelPath 'crb\temp' -RegistryHive `$hive -RegistrySubKey `$aimSub -BootDir `$bootDir -ProvisionerInstallDir `$provInstallDir -TestOnlyTrustSource | Out-Null
function Test-AimLlSigned { }
function Get-TargetRamDynProcessIds { param([string]`$DriveLetter) return @() }
function Test-ActiveAimVolume { param([string]`$DriveLetter) return `$false }
function Set-DefenderPathExclusion { param([string]`$DriveLetter, [switch]`$Enable, [switch]`$NonFatal, [switch]`$AllowRegisteredAim) return `$false }
function Invoke-NativeProcess { param([string]`$FilePath, [string[]]`$Arguments, [int]`$TimeoutMs=0) return [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' } }
Invoke-DismountAimVolume -DriveLetter `$drvA -RegistryHive `$hive -RegistrySubKey `$aimSub -BootDir `$bootDir
if ([System.IO.File]::Exists(`$bootACmd)) { throw "Invoke-DismountAimVolume must delete boot-`${drvA}.cmd" }
`$akAfterDism = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$aimSub, `$false)
if (`$null -ne `$akAfterDism.GetValue("`${drvA}_RunObject", `$null)) { `$akAfterDism.Close(); throw "Invoke-DismountAimVolume must remove `${drvA}_RunObject" }
`$akAfterDism.Close()

# Invoke-DismountAllAimUnits cleanup for unprefixed `$drvB
`$bootBCmd = Join-Path `$bootDir "boot-`${drvB}.cmd"
if (-not [System.IO.File]::Exists(`$bootBCmd)) { throw "Expected boot-`${drvB}.cmd before DismountAll test" }
function Get-AimLlFullListOutput { param([string]`$AimLlPath) return '' }
function Get-CimAimDisks { param([string]`$ExcludeDriveUpper='') return @([pscustomobject]@{ Source = 'CimDiskDrive'; DriveLetter = `$drvB; Detail = 'mock' }) }
function Get-RamDynProcessDisks { param([string]`$ExcludeDriveUpper='') return @() }
function Get-CimInstance { param([string]`$ClassName='', [string]`$Filter='', [string]`$ErrorAction='') return @() }
Invoke-DismountAllAimUnits -AimLlPath 'aim_ll.exe' -CleanManagedDriveRegistry -RegistryHive `$hive -RegistrySubKey `$aimSub -BootDir `$bootDir
if ([System.IO.File]::Exists(`$bootBCmd)) { throw "Invoke-DismountAllAimUnits must delete boot-`${drvB}.cmd" }
`$akAfterAll = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$aimSub, `$false)
if (`$null -ne `$akAfterAll.GetValue('RunObject', `$null)) { `$akAfterAll.Close(); throw 'Invoke-DismountAllAimUnits must remove unprefixed RunObject' }
`$akAfterAll.Close()

Write-Output 'BOOT_HOOK_LIFECYCLE_OK'
"@
            Assert-Equal $bhChild.ExitCode 0 "Boot hook lifecycle child failed: $($bhChild.Output)"
            Assert-True ($bhChild.Output -match 'BOOT_HOOK_LIFECYCLE_OK') "Expected BOOT_HOOK_LIFECYCLE_OK"
        }
        finally {
            Reset-TestDirectoryAclTree -RootPath $bhBootDir
            try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($hkcuBh, $false) } catch {}
        }
    }

    Assert-Test "14. Test-CrbSteadyStateAclRuleSet validates NTFS split (I)(F) + (I)(OI)(CI)(IO)(F) ACE pairs" {
        $inhOiCi = [System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit
        $inhNone = [System.Security.AccessControl.InheritanceFlags]::None
        $propNone = [System.Security.AccessControl.PropagationFlags]::None
        $propIo = [System.Security.AccessControl.PropagationFlags]::InheritOnly
        $propNpIo = [System.Security.AccessControl.PropagationFlags]::NoPropagateInherit -bor [System.Security.AccessControl.PropagationFlags]::InheritOnly
        $full = [System.Security.AccessControl.FileSystemRights]::FullControl
        $rx = [System.Security.AccessControl.FileSystemRights]::ReadAndExecute
        $createBoth = [System.Security.AccessControl.FileSystemRights]::CreateFiles -bor [System.Security.AccessControl.FileSystemRights]::CreateDirectories
        $createFiles = [System.Security.AccessControl.FileSystemRights]::CreateFiles
        $allow = [System.Security.AccessControl.AccessControlType]::Allow

        $newRule = {
            param([string]$Sid, $Rights, $Inh, $Prop, [bool]$IsInherited)
            [pscustomobject]@{
                IdentityReference = (New-Object System.Security.Principal.SecurityIdentifier($Sid))
                AccessControlType = $allow
                FileSystemRights  = $Rights
                InheritanceFlags  = $Inh
                PropagationFlags  = $Prop
                IsInherited       = $IsInherited
            }
        }

        $newSplitRules = {
            param([bool]$SplitAdmins, [bool]$SplitSys, [bool]$IncludeThisAdmin, [bool]$IncludeInhAdmin, [bool]$UseNpOnInhAdmin, [bool]$LocksRole)
            $list = New-Object System.Collections.Generic.List[object]
            if ($SplitSys) {
                $list.Add((& $newRule 'S-1-5-18' $full $inhNone $propNone $true))
                $list.Add((& $newRule 'S-1-5-18' $full $inhOiCi $propIo $true))
            }
            else {
                $list.Add((& $newRule 'S-1-5-18' $full $inhOiCi $propNone $true))
            }
            if ($SplitAdmins) {
                if ($IncludeThisAdmin) {
                    $list.Add((& $newRule 'S-1-5-32-544' $full $inhNone $propNone $true))
                }
                if ($IncludeInhAdmin) {
                    $inhProp = if ($UseNpOnInhAdmin) { $propNpIo } else { $propIo }
                    $list.Add((& $newRule 'S-1-5-32-544' $full $inhOiCi $inhProp $true))
                }
            }
            else {
                $list.Add((& $newRule 'S-1-5-32-544' $full $inhOiCi $propNone $true))
            }
            $list.Add((& $newRule 'S-1-3-0' $full $inhOiCi $propIo $true))
            $list.Add((& $newRule 'S-1-5-32-545' $rx $inhOiCi $propNone (-not $LocksRole)))
            $authRights = if ($LocksRole) { $createFiles } else { $createBoth }
            $list.Add((& $newRule 'S-1-5-11' $authRights $inhNone $propNone $false))
            return @($list.ToArray())
        }

        # 1. Split BUILTIN\Administrators passes SharedContainer & SharedLocksDir, fails Root
        $adminSplitShared = & $newSplitRules $true $false $true $true $false $false
        $rShared = @(Test-CrbSteadyStateAclRuleSet -TargetPath 'R:\builds' -DirectoryRole 'SharedContainer' -AreAccessRulesProtected $false -OwnerSid 'S-1-5-32-544' -AccessRules $adminSplitShared)
        Assert-Equal $rShared.Count 0 ("Split Administrators must pass SharedContainer; got: " + ($rShared -join '; '))

        $adminSplitLocks = & $newSplitRules $true $false $true $true $false $true
        $rLocks = @(Test-CrbSteadyStateAclRuleSet -TargetPath 'R:\tests\.locks' -DirectoryRole 'SharedLocksDir' -AreAccessRulesProtected $false -OwnerSid 'S-1-5-32-544' -AccessRules $adminSplitLocks)
        Assert-Equal $rLocks.Count 0 ("Split Administrators must pass SharedLocksDir; got: " + ($rLocks -join '; '))

        $rRoot = @(Test-CrbSteadyStateAclRuleSet -TargetPath 'R:\' -DirectoryRole 'Root' -AreAccessRulesProtected $true -OwnerSid 'S-1-5-32-544' -AccessRules $adminSplitShared)
        Assert-True (($rRoot -join '; ') -match 'Missing Administrators:\(OI\)\(CI\)F') ("Split Administrators must FAIL Root; got: " + ($rRoot -join '; '))

        # 2. Split NT AUTHORITY\SYSTEM passes SharedContainer
        $sysSplitShared = & $newSplitRules $false $true $false $false $false $false
        $rSys = @(Test-CrbSteadyStateAclRuleSet -TargetPath 'R:\builds' -DirectoryRole 'SharedContainer' -AreAccessRulesProtected $false -OwnerSid 'S-1-5-18' -AccessRules $sysSplitShared)
        Assert-Equal $rSys.Count 0 ("Split SYSTEM must pass SharedContainer; got: " + ($rSys -join '; '))

        # 3. Incomplete/invalid splits fail SharedContainer with Missing Administrators:(OI)(CI)F
        $onlyThis = & $newSplitRules $true $false $true $false $false $false
        $rOnlyThis = @(Test-CrbSteadyStateAclRuleSet -TargetPath 'R:\builds' -DirectoryRole 'SharedContainer' -AreAccessRulesProtected $false -OwnerSid 'S-1-5-32-544' -AccessRules $onlyThis)
        Assert-True (($rOnlyThis -join '; ') -match 'Missing Administrators:\(OI\)\(CI\)F') ("(I)(F) alone must fail; got: " + ($rOnlyThis -join '; '))

        $onlyInh = & $newSplitRules $true $false $false $true $false $false
        $rOnlyInh = @(Test-CrbSteadyStateAclRuleSet -TargetPath 'R:\builds' -DirectoryRole 'SharedContainer' -AreAccessRulesProtected $false -OwnerSid 'S-1-5-32-544' -AccessRules $onlyInh)
        Assert-True (($rOnlyInh -join '; ') -match 'Missing Administrators:\(OI\)\(CI\)F') ("(I)(OI)(CI)(IO)(F) alone must fail; got: " + ($rOnlyInh -join '; '))

        $npInh = & $newSplitRules $true $false $true $true $true $false
        $rNp = @(Test-CrbSteadyStateAclRuleSet -TargetPath 'R:\builds' -DirectoryRole 'SharedContainer' -AreAccessRulesProtected $false -OwnerSid 'S-1-5-32-544' -AccessRules $npInh)
        Assert-True (($rNp -join '; ') -match 'Missing Administrators:\(OI\)\(CI\)F') ("(I)(F) + (I)(OI)(CI)(NP)(IO)(F) must fail; got: " + ($rNp -join '; '))
    }

    Assert-Test "10. Negative -LinkSource -TestOnlyTrustSource boot-hook isolation (never defaults to Program Files or writes HKLM RunObject)" {
        $isoChild = Invoke-WithProvisionerMutexTestLock {
            Invoke-ProvisionerDotSourcedChild @"
`$script:capturedMountProvDir = ''
`$script:capturedMountTestOnly = `$false
function Assert-InstalledAimTrusted { param([switch]`$RefreshTrustedAimHashes, [string]`$ExpectedInstalledDigest='') }
function Assert-DriveUnoccupied { param([string]`$DriveLetter, [string]`$MessagePrefix='') }
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$false }
function Invoke-MountAimVolume {
    param(`$DriveLetter, `$SizeGB, `$Dynamic, `$BlockSizeExp, `$Label, `$UserSid, `$WaitTimeoutSec, `$DefenderExclusionFlag, [switch]`$RefreshTrustedAimHashes, `$ExpectedInstalledDigest='', [switch]`$SkipPreMountChecks, [switch]`$SuppressStatusLine, [switch]`$AdminOnly, [string]`$TempRelPath='', [string]`$ProvisionerInstallDir='', [switch]`$TestOnlyTrustSource)
    `$script:capturedMountProvDir = `$ProvisionerInstallDir
    `$script:capturedMountTestOnly = [bool]`$TestOnlyTrustSource
    return 0
}

`$Action = 'Mount'
`$DriveLetter = 'W'
`$Label = 'RAMBUILD'
`$SizeGB = 4
`$Dynamic = 1
`$BlockSizeExp = 17
`$UserSid = 'S-1-5-21-1-2-3'
`$InstallDir = ''
`$TestOnlyTrustSource = `$true
`$rcMount = Invoke-ProvisionerMain -BoundParams @{}
if (`$rcMount -ne 0) { throw "Mount returned `$rcMount" }
if (-not `$script:capturedMountTestOnly) { throw 'Mount must propagate -TestOnlyTrustSource to Invoke-MountAimVolume' }
if ([string]::IsNullOrWhiteSpace(`$script:capturedMountProvDir)) { throw 'Mount must propagate non-empty ProvisionerInstallDir' }
if (`$script:capturedMountProvDir.TrimEnd('\').Equals('C:\Program Files\CachedRamBuild\Provisioner', [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "TestOnlyTrustSource must never default ProvisionerInstallDir to Program Files (got `$(`$script:capturedMountProvDir))"
}

`$threwHklm = `$false
try {
    Set-CrbVolumeBootHook -DriveLetter 'W' -TempRelPath '' -RegistryHive ([Microsoft.Win32.RegistryHive]::LocalMachine) -ProvisionerInstallDir `$script:capturedMountProvDir -TestOnlyTrustSource | Out-Null
}
catch {
    `$threwHklm = `$_.Exception.Message -match 'Refusing to register -TestOnlyTrustSource boot hook into production HKLM'
}
if (-not `$threwHklm) { throw 'Set-CrbVolumeBootHook must refuse writing production HKLM RunObject under -TestOnlyTrustSource' }
Write-Output 'BOOT_HOOK_ISOLATION_OK'
"@
        }
        Assert-Equal $isoChild.ExitCode 0 "Boot-hook isolation child failed: $($isoChild.Output)"
        Assert-True ($isoChild.Output -match 'BOOT_HOOK_ISOLATION_OK') "Expected BOOT_HOOK_ISOLATION_OK"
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
