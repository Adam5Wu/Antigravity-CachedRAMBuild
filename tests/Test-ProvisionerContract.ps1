#Requires -Version 5.1
<#
.SYNOPSIS
    Non-elevated contract & security test of tools/Elevated-AimProvisioner.ps1,
    covering AST High-IL contract, -File parameter binding, strict input/path/ZipSlip/SHA-256 validation,
    pinned AIM binary hashes, admin-only staging ACLs, CAB post-extract guards, Defender volume checks,
    ShellHWDetection start-type preservation, complete <Letter>_* registry schema, multi-disk guard,
    reboot detection, provisioner active mutex, and M5 alignment guards.
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$provPath = Join-Path $repoRoot "tools\Elevated-AimProvisioner.ps1"
$psExe = Join-Path $PSHOME "powershell.exe"

. (Join-Path $PSScriptRoot "lib\TestConcurrency.ps1")
. (Join-Path $PSScriptRoot "lib\TestRunspace.ps1")
. (Join-Path $PSScriptRoot "lib\TestAssertions.ps1")
Initialize-CrbTestCounters

function Invoke-ProvisionerCli {
    param([string[]]$CliArgs)
    $prevEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        $out = (& $psExe -NoProfile -ExecutionPolicy Bypass -File $provPath @CliArgs 2>&1 | Out-String -Width 4096)
        $ec = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $prevEap
    }
    return [pscustomobject]@{ ExitCode = $ec; Output = $out }
}

function Invoke-ProvisionerDotSourcedChild {
    param([string]$BodyScript)
    $fullScript = @"
`$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
. '$($provPath.Replace("'", "''"))'
$BodyScript
"@
    return Invoke-InProcessPowerShell -CaptureConsoleStreams -ScriptText $fullScript
}

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_prov_" + [Guid]::NewGuid().ToString("N"))
$testStageBase = Join-Path $testRoot "test_stage_base"
[System.IO.Directory]::CreateDirectory($testRoot) | Out-Null
[System.IO.Directory]::CreateDirectory($testStageBase) | Out-Null
$script:substDrive = ''
$script:substMapped = $false

try {
    Assert-Test "1. Self-contained High-IL contract (zero relative dot-sourcing, zero [bool] params, exit code, expand.exe)" {
        $src = [System.IO.File]::ReadAllText($provPath)
        Assert-True ($src -notmatch '(?m)^\s*\.\s+(?:\$PSScriptRoot|\.\\)') "Provisioner must not relative dot-source"
        Assert-True ($src -match 'exit\s+\$exitCode') "Provisioner must terminate with explicit exit `$exitCode"
        Assert-True ($src -match "Get-System32ToolPath\s+-ToolName\s+'expand\.exe'") "Provisioner must use System32 expand.exe"
        Assert-True ($src -notmatch 'extrac32') "Provisioner must never use extrac32"

        $tokens = $null
        $parseErrs = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($provPath, [ref]$tokens, [ref]$parseErrs)
        Assert-Equal $parseErrs.Count 0 "Provisioner AST parse errors"
        foreach ($p in $ast.ParamBlock.Parameters) {
            $typeText = $p.StaticType.FullName
            Assert-True ($typeText -ne 'System.Boolean') "Parameter '$($p.Name.VariablePath.UserPath)' uses forbidden [bool] type"
        }
    }

    Assert-Test "2. PowerShell -File string argument binding & invalid arg rejection" {
        $r1 = Invoke-ProvisionerCli @("-Action", "Install", "-DriveLetter", "C", "-UserSid", "S-1-5-21-1-2-3")
        Assert-Equal $r1.ExitCode 1 "Drive C must exit 1"
        Assert-True ($r1.Output -match 'system drive C: is strictly forbidden') "Unexpected C: error: $($r1.Output)"

        $r2 = Invoke-ProvisionerCli @("-Action", "Install", "-DriveLetter", "R", "-Label", 'bad"inject&calc', "-UserSid", "S-1-5-21-1-2-3")
        Assert-Equal $r2.ExitCode 1 "Injection label must exit 1"
        Assert-True ($r2.Output -match 'Invalid -Label') "Unexpected label error: $($r2.Output)"

        $r3 = Invoke-ProvisionerCli @("-DriveLetter", "R", "-Dynamic", "1")
        Assert-Equal $r3.ExitCode 1 "Missing -Action must exit 1"
        Assert-True ($r3.Output -match 'Missing required parameter -Action') "Unexpected missing Action output: $($r3.Output)"

        $r4 = Invoke-ProvisionerCli @("-Action", "Install", "-DriveLetter", "R", "-Dynamic", "2")
        Assert-True ($r4.ExitCode -ne 0) "Invalid -Dynamic 2 must fail"
    }

    # Dot-source Elevated-AimProvisioner.ps1 (dot-source guard skips Invoke-ProvisionerMain)
    . $provPath
    $origAssertAdminOnlyStagingBase = (Get-Item -LiteralPath "Function:\Assert-AdminOnlyStagingBase").ScriptBlock

    Assert-Test "3. Strict input, security, NTFS reparse path chain, ZipSlip & SHA-256 validation" {
        Assert-Equal (Assert-ValidDriveLetter -Letter "r") "R" "Normalize drive letter"
        foreach ($badLtr in @("", "C", "c", "1", "AB")) {
            Assert-Throws { Assert-ValidDriveLetter -Letter $badLtr } "" "Drive '$badLtr' must throw"
        }

        Assert-Equal (Assert-ValidVolumeLabel -VolumeLabel "RAMBUILD") "RAMBUILD" "Valid label"
        Assert-Equal (Assert-ValidVolumeLabel -VolumeLabel "My RAM_1-2") "My RAM_1-2" "Valid label with space/underscore/dash"
        foreach ($badLbl in @("", "   ", 'RAM"calc', 'RAM\x', 'RAM%PATH%', ("A" * 33))) {
            Assert-Throws { Assert-ValidVolumeLabel -VolumeLabel $badLbl } "" "Label '$badLbl' must throw"
        }

        Assert-Equal (Assert-ValidUserSid -Sid "S-1-5-21-12345-67890-1001") "S-1-5-21-12345-67890-1001" "Valid user SID"
        Assert-Equal (Assert-ValidUserSid -Sid "S-1-12-1-123456789-987654321-111111111-222222222") "S-1-12-1-123456789-987654321-111111111-222222222" "Valid Entra ID user SID"
        foreach ($badSid in @("", "   ", "S-1-5-18", "bad", "S-1-5-21-abc", "S-1-12-1-abc", "S-1-12-2-123")) {
            Assert-Throws { Assert-ValidUserSid -Sid $badSid } "" "SID '$badSid' must throw"
        }
        $rEmptySid = Invoke-ProvisionerCliInProcess -ProvisionerPath $provPath -CliArgs @("-Action", "Install", "-DriveLetter", "W")
        Assert-Equal $rEmptySid.ExitCode 1 "Empty -UserSid CLI must exit 1"
        Assert-True ($rEmptySid.Output -match 'Invalid -UserSid') "Empty -UserSid CLI must report Invalid -UserSid: $($rEmptySid.Output)"

        $regularZip = Join-Path $testRoot "valid.zip"
        $regularCab = Join-Path $testRoot "valid.cab"
        [System.IO.File]::WriteAllText($regularZip, "dummy-zip")
        [System.IO.File]::WriteAllText($regularCab, "dummy-cab")
        Assert-Equal (Assert-SafeLocalPathChain -Path $regularZip -AllowedExtensions @('.zip', '.cab')) $regularZip "Regular zip accepted"
        Assert-Equal (Assert-SafeLocalPathChain -Path $regularCab -AllowedExtensions @('.zip', '.cab')) $regularCab "Regular cab accepted"

        foreach ($badPath in @("\\server\share\a.zip", "https://example.com/a.zip", "foo.zip", "C:\dir\..\foo.zip", (Join-Path $testRoot "bad.exe"))) {
            Assert-Throws { Assert-SafeLocalPathChain -Path $badPath -AllowedExtensions @('.zip', '.cab') } "" "Unsafe path '$badPath' must throw"
        }

        # ReparsePoint junction in path chain
        $realTarget = Join-Path $testRoot "real_pkg_dir"
        $junctionLink = Join-Path $testRoot "junction_pkg_dir"
        [System.IO.Directory]::CreateDirectory($realTarget) | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $realTarget "a.zip"), "zip")
        $cmdOut = & cmd /c mklink /J "`"$junctionLink`"" "`"$realTarget`"" 2>&1
        if ($LASTEXITCODE -ne 0) { throw "mklink /J failed: $cmdOut" }
        try {
            Assert-Throws { Assert-SafeLocalPathChain -Path (Join-Path $junctionLink "a.zip") -AllowedExtensions @('.zip', '.cab') } "ReparsePoint detected" "Junction segment must throw ReparsePoint detected"
        }
        finally {
            [System.IO.Directory]::Delete($junctionLink, $false)
        }

        # ZipSlip validation
        Assert-True (([string](Test-ZipEntrySafePath -EntryFullName "files.cab" -DestinationRoot $testRoot)) -ne "") "files.cab should pass"
        Assert-True (([string](Test-ZipEntrySafePath -EntryFullName "sub/files.cab" -DestinationRoot $testRoot)) -ne "") "sub/files.cab should pass"
        foreach ($evil in @("../evil", "..\evil", "/abs", "C:\abs", "a`0b", "")) {
            Assert-Throws { Test-ZipEntrySafePath -EntryFullName $evil -DestinationRoot $testRoot } "" "ZipSlip '$evil' must throw"
        }

        # Static commit headroom
        Assert-Throws { Assert-StaticCommitHeadroom -SizeGB 8 -Dynamic 0 -FreeVirtualMemoryKB (4L * 1048576L) } "" "Static commit headroom exceeded must throw"
        Assert-StaticCommitHeadroom -SizeGB 8 -Dynamic 1 -FreeVirtualMemoryKB (1L * 1048576L)

        # SHA-256 mismatch rejection (non-elevated scope overrides Assert-AdminOnlyStagingBase to $testStageBase)
        try {
            Set-Item -Path "Function:\Assert-AdminOnlyStagingBase" -Value ([scriptblock]::Create("return '$testStageBase'"))
            Assert-Throws { Install-AimToolkitFromPackage -InstallerPath $regularZip -ExpectedSha256 ("0" * 64) } "SHA-256 mismatch" "SHA-256 mismatch must throw"
        }
        finally {
            Set-Item -Path "Function:\Assert-AdminOnlyStagingBase" -Value $origAssertAdminOnlyStagingBase
        }
    }

    Assert-Test "4. Complete <Letter>_* registry schema (24 entries) & scoped cleanup names" {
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

    Assert-Test "5. Multi-disk guard (Get-OtherAimDisks), Test-CommandLineMatchesDrive & Test-AimRebootRequired" {
        $zeroDisks = @(Get-OtherAimDisks -ExcludeDriveLetter 'R' -RegistrySnapshot @{ R_WantedDrive = 82; WantedDrive = 82 } -AimListOutput "Mounted at R:\" -CimVirtualDisks @() -RamDynCommandLines @())
        Assert-Equal $zeroDisks.Count 0 "Exclude R with only R entries must yield 0 findings"

        $otherReg = @(Get-OtherAimDisks -ExcludeDriveLetter 'R' -RegistrySnapshot @{ R_WantedDrive = 82; S_WantedDrive = 83 } -AimListOutput "Mounted at R:\" -CimVirtualDisks @() -RamDynCommandLines @())
        Assert-True ((@($otherReg | Where-Object { $_.DriveLetter -eq 'S' })).Count -ge 1) "Expected S finding from S_WantedDrive"

        $otherAim = @(Get-OtherAimDisks -ExcludeDriveLetter 'R' -RegistrySnapshot @{} -AimListOutput "Mounted at S:\" -CimVirtualDisks @() -RamDynCommandLines @())
        Assert-True ((@($otherAim | Where-Object { $_.DriveLetter -eq 'S' })).Count -ge 1) "Expected S finding from aim_ll output"

        $otherCim = @(Get-OtherAimDisks -ExcludeDriveLetter 'R' -RegistrySnapshot @{} -AimListOutput "" -CimVirtualDisks @([pscustomobject]@{ DeviceID = '\\.\PHYSICALDRIVE2'; PNPDeviceID = 'VEN_ARSENAL&PROD_VIRTUAL'; DriveLetters = @('S') }) -RamDynCommandLines @())
        Assert-True ((@($otherCim | Where-Object { $_.DriveLetter -eq 'S' })).Count -ge 1) "Expected S finding from CIM"

        # Stripping executable path avoids false match on C:\Program Files\...
        $otherProc = @(Get-OtherAimDisks -ExcludeDriveLetter 'R' -RegistrySnapshot @{} -AimListOutput "" -CimVirtualDisks @() -RamDynCommandLines @('"C:\Program Files\AIM Toolkit\RamDyn.exe" S:'))
        Assert-Equal $otherProc.Count 1 "Expected exact 1 finding (S, not C)"
        Assert-Equal $otherProc[0].DriveLetter 'S' "Expected S from RamDyn.exe command line"

        # Backing/image path on another drive before target R: must NOT trigger otherAimDisks finding
        $backingSelf = @(Get-OtherAimDisks -ExcludeDriveLetter 'R' -RegistrySnapshot @{} -AimListOutput "" -CimVirtualDisks @() -RamDynCommandLines @('"D:\Program Files\AIM\RamDyn.exe" "C:\Temp\backing.img" R:'))
        Assert-Equal $backingSelf.Count 0 "Backing image path before R: must not yield false finding"

        $backingOther = @(Get-OtherAimDisks -ExcludeDriveLetter 'R' -RegistrySnapshot @{} -AimListOutput "" -CimVirtualDisks @() -RamDynCommandLines @('"D:\Program Files\AIM\RamDyn.exe" "C:\Temp\backing.img" S:'))
        Assert-Equal $backingOther.Count 1 "Backing image path before S: must report S finding"
        Assert-Equal $backingOther[0].DriveLetter 'S' "Expected S finding when backing image path precedes S:"

        Assert-True (Test-CommandLineMatchesDrive -CommandLine '"D:\Tools\RamDyn.exe" R:' -DriveLetter 'R') "Matches R:"

        # Regression: two-step aim_ll.exe -l -> -l -u <hex> enumeration feeds Get-AimListDisks & Test-ActiveAimVolume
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
# Verify Test-AimRebootRequired queries Get-Service when -PhdskmntStatus is omitted (no [string]=null coercion bug)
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

    Assert-Test "6. M5 reconciled provisioner guards (-UpdateOnly, Rebuild pre-dismount, UninstallAll)" {
        $backing = Join-Path $testRoot "subst_occ"
        [System.IO.Directory]::CreateDirectory($backing) | Out-Null
        $script:substDrive = New-TestSubstDrive -BackingPath $backing
        $script:substMapped = $true
        $substDrive = $script:substDrive

        $dummyZip = Join-Path $testRoot "dummy_aim.zip"
        [System.IO.File]::WriteAllText($dummyZip, "not-a-real-aim-zip")

        Invoke-WithProvisionerMutexTestLock {
            # 6a. -UpdateOnly parameter validation & optional -DriveLetter
            $rNonInstall = Invoke-ProvisionerCliInProcess -ProvisionerPath $provPath -CliArgs @("-Action", "Mount", "-DriveLetter", $substDrive, "-UpdateOnly")
            Assert-Equal $rNonInstall.ExitCode 1 "-UpdateOnly with -Action Mount must fail"
            Assert-True ($rNonInstall.Output -match '-UpdateOnly can only be used with -Action Install') "Unexpected -UpdateOnly non-Install msg: $($rNonInstall.Output)"

            $rNoInstaller = Invoke-ProvisionerCliInProcess -ProvisionerPath $provPath -CliArgs @("-Action", "Install", "-DriveLetter", $substDrive, "-UpdateOnly")
            Assert-Equal $rNoInstaller.ExitCode 1 "-UpdateOnly without -InstallerPath must fail"
            Assert-True ($rNoInstaller.Output -match '-InstallerPath and -ExpectedSha256 are required when -UpdateOnly') "Unexpected -UpdateOnly missing installer msg: $($rNoInstaller.Output)"

            # -UpdateOnly without -DriveLetter reaches Expand-VerifiedAimPackage cleanly (no Invalid -DriveLetter)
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

            # 6b. Fresh Install fails on occupied subst drive, whereas Install -UpdateOnly bypasses occupied-drive check
            $rFreshOcc = Invoke-ProvisionerCliInProcess -ProvisionerPath $provPath -CliArgs @("-Action", "Install", "-DriveLetter", $substDrive, "-UserSid", "S-1-5-21-1-2-3", "-InstallerPath", $dummyZip, "-ExpectedSha256", ("0" * 64))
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

            # 6c. Rebuild validates inputs and package BEFORE calling Invoke-DismountAimVolume
            $rRebuildCli = Invoke-ProvisionerCliInProcess -ProvisionerPath $provPath -CliArgs @("-Action", "Rebuild", "-DriveLetter", $substDrive, "-OldDriveLetter", $substDrive, "-UserSid", "S-1-5-21-1-2-3", "-InstallerPath", $dummyZip, "-ExpectedSha256", ("0" * 64))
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

            # 6d. UninstallAll validates mismatched -DriveLetter/-OldDriveLetter and cleans up AIMtkRD on -UninstallDriver:$false with 0 disks
            $rUninstMismatch = Invoke-ProvisionerCliInProcess -ProvisionerPath $provPath -CliArgs @("-Action", "UninstallAll", "-DriveLetter", "W", "-OldDriveLetter", "Z")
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

    Assert-Test "7. Pinned 20260420 archive contract, v1.3.0 parameter validation matrix & removal of v1.2.0 symbols" {
        Assert-Equal $script:PinnedAimVersion '20260420' "PinnedAimVersion must be 20260420"
        Assert-Equal $script:PinnedAimInstallerSha256 '83B88E533DD10917EE38E6B2DE3181C7DABB830C9AFC76CEA366DDC662BBC400' "PinnedAimInstallerSha256 mismatch"
        Assert-True (-not (Test-Path 'Variable:\PinnedAimBinaryHashes')) "v1.2.0 PinnedAimBinaryHashes must be removed"
        Assert-True (-not (Test-Path 'Function:\Assert-PinnedAimBinary')) "v1.2.0 Assert-PinnedAimBinary must be removed"
        Assert-True (-not (Test-Path 'Function:\Assert-AimToolkitInstalled')) "v1.2.0 Assert-AimToolkitInstalled must be removed"

        $src = [System.IO.File]::ReadAllText($provPath)
        Assert-True ($src -notmatch 'AllowUnpinnedAimVersion') "v1.2.0 -AllowUnpinnedAimVersion parameter must be removed"

        $dummyPkg = Join-Path $testRoot "param_matrix_dummy.zip"
        [System.IO.File]::WriteAllText($dummyPkg, "dummy-pkg")
        $dummySha = (Get-FileSha256Hex -FilePath $dummyPkg).ToLowerInvariant()
        $otherDigest = ("a" * 64)

        # -AllowUnpinnedInstaller requires -InstallerPath
        $rUnpinNoPath = Invoke-ProvisionerCliInProcess -ProvisionerPath $provPath -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-AllowUnpinnedInstaller")
        Assert-Equal $rUnpinNoPath.ExitCode 1 "-AllowUnpinnedInstaller without -InstallerPath must fail"
        Assert-True ($rUnpinNoPath.Output -match '-AllowUnpinnedInstaller can only be used when -InstallerPath is provided') "Unexpected error: $($rUnpinNoPath.Output)"

        # -RefreshTrustedAimHashes cannot be used with -InstallerPath
        $rRefWithPath = Invoke-ProvisionerCliInProcess -ProvisionerPath $provPath -CliArgs @("-Action", "Install", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-InstallerPath", $dummyPkg, "-ExpectedSha256", $dummySha, "-RefreshTrustedAimHashes", "-ExpectedInstalledDigest", $otherDigest)
        Assert-Equal $rRefWithPath.ExitCode 1 "-RefreshTrustedAimHashes with -InstallerPath must fail"
        Assert-True ($rRefWithPath.Output -match '-RefreshTrustedAimHashes cannot be used together with -InstallerPath') "Unexpected error: $($rRefWithPath.Output)"

        # -RefreshTrustedAimHashes requires 64-hex -ExpectedInstalledDigest
        $rRefNoDig = Invoke-ProvisionerCliInProcess -ProvisionerPath $provPath -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-RefreshTrustedAimHashes")
        Assert-Equal $rRefNoDig.ExitCode 1 "-RefreshTrustedAimHashes without -ExpectedInstalledDigest must fail"
        Assert-True ($rRefNoDig.Output -match '-RefreshTrustedAimHashes requires a 64-character hexadecimal -ExpectedInstalledDigest') "Unexpected error: $($rRefNoDig.Output)"

        $rRefBadDig = Invoke-ProvisionerCliInProcess -ProvisionerPath $provPath -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-RefreshTrustedAimHashes", "-ExpectedInstalledDigest", "not-64-hex")
        Assert-Equal $rRefBadDig.ExitCode 1 "-RefreshTrustedAimHashes with malformed -ExpectedInstalledDigest must fail"
        Assert-True ($rRefBadDig.Output -match '-RefreshTrustedAimHashes requires a 64-character hexadecimal -ExpectedInstalledDigest') "Unexpected error: $($rRefBadDig.Output)"

        # -ExpectedInstalledDigest without -RefreshTrustedAimHashes must fail
        $rDigOnly = Invoke-ProvisionerCliInProcess -ProvisionerPath $provPath -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-ExpectedInstalledDigest", $otherDigest)
        Assert-Equal $rDigOnly.ExitCode 1 "-ExpectedInstalledDigest without -RefreshTrustedAimHashes must fail"
        Assert-True ($rDigOnly.Output -match '-ExpectedInstalledDigest was provided without -RefreshTrustedAimHashes') "Unexpected error: $($rDigOnly.Output)"

        # -RefreshTrustedAimHashes rejected on signed-only actions (Unmount, SetDefenderExclusion, UninstallAll -UninstallDriver:$false)
        foreach ($badActArgs in @(
            @("-Action", "Unmount", "-DriveLetter", "W", "-RefreshTrustedAimHashes", "-ExpectedInstalledDigest", $otherDigest),
            @("-Action", "SetDefenderExclusion", "-DriveLetter", "W", "-SetDefenderExclusion", "1", "-RefreshTrustedAimHashes", "-ExpectedInstalledDigest", $otherDigest)
        )) {
            $rSignedOnly = Invoke-ProvisionerCliInProcess -ProvisionerPath $provPath -CliArgs $badActArgs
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

    Assert-Test "8. Real Assert-AdminOnlyStagingBase, hash-after-stage TOCTOU, Assert-SafeExtractedTree & synthetic zip->cab extraction" {
        # 8a. Real Assert-AdminOnlyStagingBase rejects user-writable temp and reparse points
        $userTempDir = Join-Path $testRoot "user_writable_stage"
        [System.IO.Directory]::CreateDirectory($userTempDir) | Out-Null
        Assert-Equal (Test-AdminOnlyDirectoryAcl -Path $userTempDir) $false "User-writable temp must fail Test-AdminOnlyDirectoryAcl"
        Assert-Throws { Assert-AdminOnlyStagingBase -CandidatePath $userTempDir -NoFallback } "not admin-only" "Assert-AdminOnlyStagingBase -NoFallback must reject user-writable temp"

        $juncStageTarget = Join-Path $testRoot "stage_junc_target"
        $juncStageLink = Join-Path $testRoot "stage_junc_link"
        [System.IO.Directory]::CreateDirectory($juncStageTarget) | Out-Null
        $null = & cmd /c mklink /J "`"$juncStageLink`"" "`"$juncStageTarget`""
        try {
            Assert-Equal (Test-AdminOnlyDirectoryAcl -Path $juncStageLink) $false "ReparsePoint must fail Test-AdminOnlyDirectoryAcl"
        }
        finally {
            [System.IO.Directory]::Delete($juncStageLink, $false)
        }

        # 8b. Assert-SafeExtractedTree rejects ReparsePoint and unexpected ADS on config.exe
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

        # 8c. Positive-path synthetic zip -> files.cab extraction via makecab.exe + Expand-VerifiedAimPackage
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

        # Verify hash-after-stage order: copy happens to $stageDir\installer.zip and only staged file is hashed;
        # positive path extracts files.cab with expand.exe and cleans up with Remove-StagingDirsSafe.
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

# 1. Without -AllowUnpinnedInstaller, non-pinned archive fails with AIM_UNPINNED_INSTALLER & cleans up staging dirs
`$failedUnpinned = `$false
try {
    Expand-VerifiedAimPackage -InstallerPath '$synthZip' -ExpectedSha256 '$synthSha' | Out-Null
} catch {
    `$failedUnpinned = `$_.Exception.Message -match 'AIM_UNPINNED_INSTALLER'
}
if (-not `$failedUnpinned) { throw 'Expected AIM_UNPINNED_INSTALLER for non-pinned archive' }

# Verify archive was hashed ONLY after copying into stagingBase (never re-opened at source path)
`$zipHashes = @(`$script:hashedPaths | Where-Object { `$_.EndsWith('installer.zip') })
if (`$zipHashes.Count -ne 1 -or (-not `$zipHashes[0].StartsWith('$testStageBase', [System.StringComparison]::OrdinalIgnoreCase))) {
    throw "Expected single hash on staged installer.zip inside '$testStageBase', got: `$(`$script:hashedPaths -join '; ')"
}

# 2. With -AllowUnpinnedInstaller, positive-path extraction succeeds and emits ALLOW_UNPINNED_INSTALLER warning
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

# 3. When archive matches PinnedAimInstallerSha256, Expand-VerifiedAimPackage passes WITHOUT -AllowUnpinnedInstaller
`$script:PinnedAimInstallerSha256 = '$synthSha'.ToUpperInvariant()
`$stagedPin = Expand-VerifiedAimPackage -InstallerPath '$synthZip' -ExpectedSha256 '$synthSha'
try {
    if (`$stagedPin.ArchiveSha256 -ne '$synthSha'.ToUpperInvariant()) { throw 'ArchiveSha256 mismatch on pinned pass' }
} finally {
    Remove-StagingDirsSafe -StagedPackage `$stagedPin
}
Write-Output 'SYNTH_EXTRACT_OK'
"@
        Assert-Equal $extractChild.ExitCode 0 "Synthetic extraction child failed: $($extractChild.Output)"
        Assert-True ($extractChild.Output -match 'SYNTH_EXTRACT_OK') "Expected SYNTH_EXTRACT_OK"
    }

    Assert-Test "9. Defender drive check, ShellHWDetection start-type preservation, Format-NativeProcessArgument, HKCU reg CRUD & Provisioner mutex" {
        # 9a. Set-DefenderPathExclusion refuses non-AIM drives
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

        # 9b. Format-NativeProcessArgument edge cases
        Assert-Equal (Format-NativeProcessArgument -Argument "") '""' "Empty arg quoting"
        Assert-Equal (Format-NativeProcessArgument -Argument "plain") "plain" "Plain arg"
        Assert-Equal (Format-NativeProcessArgument -Argument "hello world") '"hello world"' "Space arg"
        Assert-Equal (Format-NativeProcessArgument -Argument 'a"b') '"a\"b"' "Embedded quote"
        Assert-Equal (Format-NativeProcessArgument -Argument 'C:\my dir\') '"C:\my dir\\"' "Trailing backslash with space"
        Assert-Equal (Format-NativeProcessArgument -Argument 'a\"b') '"a\\\"b"' "Backslash before quote"
        Assert-Equal (Format-NativeProcessArguments -Arguments @("p", "", "a b")) 'p "" "a b"' "Joined args"

        # 9c. Write-AimDriveRegistryKeys / Remove-AimDriveRegistryKeys & ShellHWDetection against throwaway HKCU key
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

            # ShellHWDetection start-type preservation (auto=2, demand=3, disabled=4)
            $shwKey = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($hkcuShwSub, $true)
            $shwKey.SetValue('Start', 4, [Microsoft.Win32.RegistryValueKind]::DWord)
            $shwKey.Close()
            $savedDisabled = Save-ShellHWDetectionOriginalStart -RegistryHive CurrentUser -AimRegistrySubKey $hkcuAimSub -ShellHwServiceSubKey $hkcuShwSub
            Assert-Equal $savedDisabled 4 "Saved disabled start type"
            # Change Start to 3 (demand) and call Save again -> must NOT overwrite saved 4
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

            # Auto (2) case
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

        # 9d. Provisioner active mutex prevents concurrent execution, reports held via probe-provisioner-mutex.ps1, and releases cleanly
        $curSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $probeMutexScript = Join-Path $repoRoot "sidecars\manager\ps\probe-provisioner-mutex.ps1"
        Invoke-WithProvisionerMutexTestLock {
            $mHandle = Enter-ProvisionerActiveMutex -UserSid $curSid
            $localFallbackMutex = $null
            try {
                if ($mHandle.Name -like 'Global\*') {
                    # Non-elevated child cannot reopen Global\ ACL created with Synchronize-only UserSid and falls back to Local\
                    $localCreated = $false
                    $localFallbackMutex = New-Object System.Threading.Mutex($true, "Local\$($script:ProvisionerActiveMutexName)", [ref]$localCreated)
                }
                $probeHeldRes = Invoke-InProcessPowerShell -CaptureConsoleStreams -ScriptText "& '$($probeMutexScript.Replace("'", "''"))'"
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
            }
            finally {
                if ($null -ne $localFallbackMutex) {
                    try { $localFallbackMutex.ReleaseMutex() } catch {}
                    try { $localFallbackMutex.Dispose() } catch {}
                }
                Exit-ProvisionerActiveMutex -Handle $mHandle
            }

            $probeFreeRes = Invoke-InProcessPowerShell -CaptureConsoleStreams -ScriptText "& '$($probeMutexScript.Replace("'", "''"))'"
            Assert-Equal $probeFreeRes.ExitCode 0 "probe-provisioner-mutex.ps1 failed after release: $($probeFreeRes.Output)"
            $probeFree = $probeFreeRes.Output | ConvertFrom-Json
            Assert-Equal ([bool]$probeFree.held) $false "probe-provisioner-mutex.ps1 must report held=false after release"

            # After release, re-acquire succeeds
            $mHandle2 = Enter-ProvisionerActiveMutex -UserSid $curSid
            Exit-ProvisionerActiveMutex -Handle $mHandle2
        }
    }

    Assert-Test "10. Canonical manifest digest & HKCU TrustedAimDigests CRUD (TrustSource enum, Files subkey, Remove)" {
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

        # Verify canonical digest matches independent LF-joined SHA-256 calculation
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
            # Invalid TrustSource must be rejected by ValidateSet
            Assert-Throws {
                Write-TrustedAimDigests -Snapshot $snap -DisplayVersion '20260420' -TrustSource 'local-install' -InstallerSha256 $lowerArchSha -RegistryHive CurrentUser -RegistrySubKey $hkcuTrustSub
            } "" "Invalid TrustSource outside 3-value enum must throw"

            # pinned-install -> uppercase InstallerSha256 & Files subkey populated
            Write-TrustedAimDigests -Snapshot $snap -DisplayVersion '20260420' -TrustSource 'pinned-install' -InstallerSha256 $lowerArchSha -RegistryHive CurrentUser -RegistrySubKey $hkcuTrustSub
            $rec1 = Read-TrustedAimDigests -RegistryHive CurrentUser -RegistrySubKey $hkcuTrustSub
            Assert-True ($null -ne $rec1) "Read-TrustedAimDigests returned null"
            Assert-Equal $rec1.SchemaVersion 1 "SchemaVersion must be 1"
            Assert-Equal $rec1.DisplayVersion '20260420' "DisplayVersion mismatch"
            Assert-Equal $rec1.TrustSource 'pinned-install' "TrustSource mismatch"
            Assert-Equal $rec1.InstallerSha256 $lowerArchSha.ToUpperInvariant() "InstallerSha256 must be normalized uppercase"
            Assert-Equal $rec1.ManifestSha256 $snap.ManifestSha256 "Recorded ManifestSha256 mismatch"
            Assert-Equal $rec1.Files.Count 7 "Files subkey count mismatch"

            # Add an extra file, write 'unpinned-install', then remove it and write 'refreshed' -> stale Files entry must be purged & InstallerSha256 cleared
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

    Assert-Test "11. Assert-InstalledAimTrusted (verified, unrecorded, drifted add/mod/del, digest mismatch, refresh, unbypassable signature_invalid)" {
        $aimInstDir = Join-Path $testRoot "fake_aim_trust"
        $drvInstDir = Join-Path $testRoot "fake_drivers_trust"
        [System.IO.Directory]::CreateDirectory($aimInstDir) | Out-Null
        [System.IO.Directory]::CreateDirectory($drvInstDir) | Out-Null
        $drvInstFile = Join-Path $drvInstDir "phdskmnt.sys"

        foreach ($fName in @('aim_ll.exe', 'aim_cli.exe', 'aimapi.dll', 'RamDiskUI.exe', 'RamDyn.exe', 'config.exe')) {
            [System.IO.File]::WriteAllText((Join-Path $aimInstDir $fName), "signed-or-core-$fName")
        }
        [System.IO.File]::WriteAllText($drvInstFile, "signed-driver")

        # Real Test-InstalledAimAuthenticode must fail closed on unsigned synthetic files (even before HKLM check)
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

# 1. unrecorded -> AIM_TRUST_UNRECORDED
`$threwUnrec = `$false
try {
    Assert-InstalledAimTrusted -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$subKey -UninstallSubKey `$uninstKey -SkipServiceCheck
} catch { `$threwUnrec = `$_.Exception.Message -match 'AIM_TRUST_UNRECORDED' }
if (-not `$threwUnrec) { throw 'Expected AIM_TRUST_UNRECORDED' }

# 2. Refresh with mismatched ExpectedInstalledDigest -> AIM_TRUST_DIGEST_MISMATCH
`$snap0 = Get-InstalledAimBinarySnapshot -AimInstallDir `$aimDir -DriverPath `$drvFile
`$threwMismatch = `$false
try {
    Assert-InstalledAimTrusted -RefreshTrustedAimHashes -ExpectedInstalledDigest ('F' * 64) -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$subKey -UninstallSubKey `$uninstKey -SkipServiceCheck
} catch { `$threwMismatch = `$_.Exception.Message -match 'AIM_TRUST_DIGEST_MISMATCH' }
if (-not `$threwMismatch) { throw 'Expected AIM_TRUST_DIGEST_MISMATCH' }

# 3. Refresh with matching ExpectedInstalledDigest -> writes TrustSource='refreshed' and passes
Assert-InstalledAimTrusted -RefreshTrustedAimHashes -ExpectedInstalledDigest `$snap0.ManifestSha256 -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$subKey -UninstallSubKey `$uninstKey -SkipServiceCheck
`$rec = Read-TrustedAimDigests -RegistryHive `$hive -RegistrySubKey `$subKey
if (`$null -eq `$rec -or `$rec.TrustSource -ne 'refreshed' -or `$rec.DisplayVersion -ne '20260420' -or `$rec.InstallerSha256 -ne '') {
    throw 'Refresh did not write expected HKCU TrustedAimDigests record'
}

# 4. verified -> passes silently
Assert-InstalledAimTrusted -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$subKey -UninstallSubKey `$uninstKey -SkipServiceCheck

# 5. drifted (modified RamDyn.exe) -> AIM_TRUST_DRIFTED
[System.IO.File]::WriteAllText((Join-Path `$aimDir 'RamDyn.exe'), 'modified-ramdyn')
`$threwMod = `$false
try {
    Assert-InstalledAimTrusted -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$subKey -UninstallSubKey `$uninstKey -SkipServiceCheck
} catch { `$threwMod = `$_.Exception.Message -match 'AIM_TRUST_DRIFTED.*modified:ramdyn\.exe' }
if (-not `$threwMod) { throw 'Expected AIM_TRUST_DRIFTED for modified RamDyn.exe' }

# 6. drifted (added evil.dll) -> AIM_TRUST_DRIFTED
`$evilDll = Join-Path `$aimDir 'evil.dll'
[System.IO.File]::WriteAllText(`$evilDll, 'planted-dll')
`$threwAdd = `$false
try {
    Assert-InstalledAimTrusted -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$subKey -UninstallSubKey `$uninstKey -SkipServiceCheck
} catch { `$threwAdd = `$_.Exception.Message -match 'AIM_TRUST_DRIFTED.*added:evil\.dll' }
if (-not `$threwAdd) { throw 'Expected AIM_TRUST_DRIFTED for added evil.dll' }
Remove-Item -LiteralPath `$evilDll -Force

# 7. drifted (removed extra recorded file) -> AIM_TRUST_DRIFTED removed:...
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

# 8. signature_invalid NEVER bypassable even with -RefreshTrustedAimHashes and matching digest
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

    Assert-Test "12. Test-AimLlSigned signed-only escape hatch (Unmount / SetDefenderExclusion / UninstallDriver:false under unsigned drift)" {
        $aimEscDir = Join-Path $testRoot "fake_aim_escape"
        $drvEscDir = Join-Path $testRoot "fake_drivers_escape"
        [System.IO.Directory]::CreateDirectory($aimEscDir) | Out-Null
        [System.IO.Directory]::CreateDirectory($drvEscDir) | Out-Null
        $drvEscFile = Join-Path $drvEscDir "phdskmnt.sys"

        foreach ($fName in @('aim_ll.exe', 'aim_cli.exe', 'aimapi.dll', 'RamDiskUI.exe', 'RamDyn.exe', 'config.exe')) {
            [System.IO.File]::WriteAllText((Join-Path $aimEscDir $fName), "orig-$fName")
        }
        [System.IO.File]::WriteAllText($drvEscFile, "orig-driver")

        $testEscDrive = @(Get-FreeTestDriveLetters -Count 1 -ExcludeLetters @($script:substDrive))[0]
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

# Modify unsigned RamDyn.exe & omit HKLM TrustedAimDigests completely -> Test-AimLlSigned still passes
[System.IO.File]::WriteAllText((Join-Path `$aimDir 'RamDyn.exe'), 'drifted-unsigned-ramdyn')
Test-AimLlSigned -AimInstallDir `$aimDir -DriverPath `$drvFile -SkipServiceCheck

# Action wiring: Unmount, SetDefenderExclusion, and UninstallAll -UninstallDriver:false invoke Test-AimLlSigned (NOT Assert-InstalledAimTrusted)
`$origTestAimLlSigned = (Get-Item Function:\Test-AimLlSigned).ScriptBlock
`$script:signedCalls = 0
function Test-AimLlSigned { `$script:signedCalls++ }
function Assert-InstalledAimTrusted { throw 'TRUST_SHOULD_NOT_BE_CALLED_FOR_SIGNED_ONLY' }
function Test-ActiveAimVolume { param([string]`$DriveLetter) return `$true }
function Set-DefenderPathExclusion { param([string]`$DriveLetter, [switch]`$Enable, [switch]`$NonFatal, [switch]`$AllowRegisteredAim) return `$true }
function Get-OtherAimDisks { param([string]`$ExcludeDriveLetter) return @() }
function Invoke-CleanupEmptyAimServices { param([string]`$ScExe) }
function Get-TargetRamDynProcessIds { param([string]`$DriveLetter) return @() }
function Test-ManagedAimDriveRegistry { param([string]`$DriveLetter) return `$false }
function Remove-AimDriveRegistryKeys { param([string]`$DriveLetter) return @() }

`$Action = 'SetDefenderExclusion'
`$DriveLetter = '$testEscDrive'
`$SetDefenderExclusion = 1
if ((Invoke-ProvisionerMain -BoundParams @{}) -ne 0) { throw 'SetDefenderExclusion failed under unsigned drift' }

`$Action = 'Unmount'
`$OldDriveLetter = ''
if ((Invoke-ProvisionerMain -BoundParams @{}) -ne 0) { throw 'Unmount failed under unsigned drift' }

`$Action = 'UninstallAll'
`$DriveLetter = ''
`$OldDriveLetter = '$testEscDrive'
`$UninstallDriver = `$false
if ((Invoke-ProvisionerMain -BoundParams @{ UninstallDriver = `$false }) -ne 0) { throw 'UninstallAll -UninstallDriver:false failed under unsigned drift' }
if (`$script:signedCalls -lt 3) { throw "Expected Test-AimLlSigned to run on all 3 signed-only actions (got `$script:signedCalls)" }

# Verify Test-AimLlSigned itself still fails closed when aim_ll.exe fails Authenticode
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

    Assert-Test "13. Pinned 10-file manifest auto-seed, post-install pinned check, -CleanReinstall validation & staged teardown" {
        Assert-Equal $script:PinnedAimInstalledFiles.Count 10 "PinnedAimInstalledFiles must have 10 entries"
        Assert-True ($script:PinnedAimManifestSha256 -match '^[0-9A-F]{64}$') "PinnedAimManifestSha256 must be uppercase 64-hex"
        Assert-Equal $script:PinnedAimManifestSha256 (Get-CanonicalAimManifestSha256 -Files $script:PinnedAimInstalledFiles) "PinnedAimManifestSha256 must match canonical digest"

        $dummyPkg = Join-Path $testRoot "clean_reinstall_dummy.zip"
        [System.IO.File]::WriteAllText($dummyPkg, "dummy-clean-pkg")
        $dummySha = (Get-FileSha256Hex -FilePath $dummyPkg).ToLowerInvariant()

        # -CleanReinstall parameter validation matrix
        $rCrNoPath = Invoke-ProvisionerCliInProcess -ProvisionerPath $provPath -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-CleanReinstall")
        Assert-Equal $rCrNoPath.ExitCode 1 "-CleanReinstall without -InstallerPath must fail"
        Assert-True ($rCrNoPath.Output -match '-InstallerPath and -ExpectedSha256 are required when -CleanReinstall') "Unexpected msg: $($rCrNoPath.Output)"

        $rCrUnmount = Invoke-ProvisionerCliInProcess -ProvisionerPath $provPath -CliArgs @("-Action", "Unmount", "-DriveLetter", "W", "-InstallerPath", $dummyPkg, "-ExpectedSha256", $dummySha, "-CleanReinstall")
        Assert-Equal $rCrUnmount.ExitCode 1 "-CleanReinstall on Unmount must fail"
        Assert-True ($rCrUnmount.Output -match '-CleanReinstall cannot be used with action') "Unexpected msg: $($rCrUnmount.Output)"

        $rCrDef = Invoke-ProvisionerCliInProcess -ProvisionerPath $provPath -CliArgs @("-Action", "SetDefenderExclusion", "-DriveLetter", "W", "-SetDefenderExclusion", "1", "-InstallerPath", $dummyPkg, "-ExpectedSha256", $dummySha, "-CleanReinstall")
        Assert-Equal $rCrDef.ExitCode 1 "-CleanReinstall on SetDefenderExclusion must fail"

        $rMountInstNoClean = Invoke-ProvisionerCliInProcess -ProvisionerPath $provPath -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-InstallerPath", $dummyPkg, "-ExpectedSha256", $dummySha)
        Assert-Equal $rMountInstNoClean.ExitCode 1 "-InstallerPath on Mount without -CleanReinstall must fail"
        Assert-True ($rMountInstNoClean.Output -match 'Mount/UninstallAll with -CleanReinstall') "Unexpected msg: $($rMountInstNoClean.Output)"

        $rCrWithRef = Invoke-ProvisionerCliInProcess -ProvisionerPath $provPath -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-InstallerPath", $dummyPkg, "-ExpectedSha256", $dummySha, "-CleanReinstall", "-RefreshTrustedAimHashes", "-ExpectedInstalledDigest", ("a" * 64))
        Assert-Equal $rCrWithRef.ExitCode 1 "-CleanReinstall combined with -RefreshTrustedAimHashes must fail"

        # Clear-DirectoryContentsReparseSafe preserves junction target and refuses reparse-point root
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
            Assert-Throws { Clear-DirectoryContentsReparseSafe -Path $reparseRoot } "ReparsePoint" "Clear-DirectoryContentsReparseSafe must reject reparse-point root"
        }
        finally {
            [System.IO.Directory]::Delete($reparseRoot, $false)
        }

        # Auto-seed HKCU TrustedAimDigests when unrecorded AND exact pinned match, vs drifted staying un-seeded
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
            $uninstSeed = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey("$hkcuSeed\Uninstall", $true)
            $uninstSeed.SetValue('DisplayVersion', '20260420', [Microsoft.Win32.RegistryValueKind]::String)
            $uninstSeed.Close()

            $testFreeLtr = @(Get-FreeTestDriveLetters -Count 1 -ExcludeLetters @($script:substDrive))[0]
            $seedChild = Invoke-ProvisionerDotSourcedChild @"
function Test-AimAuthenticodeSubject { param([string]`$FilePath, [string]`$ExpectedCommonName) }
`$aimDir = '$aimSeedDir'
`$drvFile = '$drvSeedFile'
`$hive = [Microsoft.Win32.RegistryHive]::CurrentUser
`$trustSub = '$hkcuSeed\TrustedAimDigests'
`$uninstSub = '$hkcuSeed\Uninstall'
`$snap = Get-InstalledAimBinarySnapshot -AimInstallDir `$aimDir -DriverPath `$drvFile
`$script:PinnedAimInstalledFiles = `$snap.Files
`$script:PinnedAimManifestSha256 = `$snap.ManifestSha256

# Unrecorded + exact pinned match -> auto-seeds silently with TrustSource='pinned-install'
`$outLines = Assert-InstalledAimTrusted -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$trustSub -UninstallSubKey `$uninstSub -SkipServiceCheck
`$rec = Read-TrustedAimDigests -RegistryHive `$hive -RegistrySubKey `$trustSub
if (`$null -eq `$rec -or `$rec.TrustSource -ne 'pinned-install' -or `$rec.ManifestSha256 -ne `$snap.ManifestSha256) {
    throw 'Auto-seed did not populate pinned-install HKCU trust record'
}

# Remove record, tamper one binary -> must throw AIM_TRUST_UNRECORDED (never auto-seed mismatch)
Remove-TrustedAimDigests -RegistryHive `$hive -RegistrySubKey `$trustSub
[System.IO.File]::WriteAllText((Join-Path `$aimDir 'RamDyn.exe'), 'tampered')
`$threwBad = `$false
try {
    Assert-InstalledAimTrusted -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$trustSub -UninstallSubKey `$uninstSub -SkipServiceCheck
} catch { `$threwBad = `$_.Exception.Message -match 'AIM_TRUST_UNRECORDED' }
if (-not `$threwBad) { throw 'Mismatched unrecorded install must throw AIM_TRUST_UNRECORDED' }

# Staged clean teardown preserves external AIM-tk keys under -PreserveExternalAimConfig, deletes all under false
`$stageExt = Join-Path '$testRoot' 'staged_teardown_ext'
[System.IO.Directory]::CreateDirectory(`$stageExt) | Out-Null
[System.IO.File]::WriteAllText((Join-Path `$stageExt 'aim_ll.exe'), 'MZ-staged')
`$aimTkSub = '$hkcuSeed\AIM-tk'
Write-AimDriveRegistryKeys -DriveLetter 'R' -SizeGB 4 -Dynamic 1 -BlockSizeExp 17 -Label 'CRB' -RegistryHive `$hive -RegistrySubKey `$aimTkSub | Out-Null
Write-AimDriveRegistryKeys -DriveLetter 'S' -SizeGB 2 -Dynamic 1 -BlockSizeExp 17 -Label 'EXT' -RegistryHive `$hive -RegistrySubKey `$aimTkSub | Out-Null
`$akSeed = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$aimTkSub, `$true)
`$akSeed.SetValue('DriverVersion', '20251022', [Microsoft.Win32.RegistryValueKind]::String)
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

Invoke-StagedCleanAimTeardown -StagedPackage `$fakePkg -ScExe 'sc.exe' -PreserveExternalAimConfig -CleanupDriveLetter 'R' -AimInstallDir `$aimDir -RegistryHive `$hive -TrustedRegistrySubKey `$trustSub -AimRegistrySubKey `$aimTkSub -UninstallSubKey `$uninstSub -DriverUnloadRetryDelayMs 0
foreach (`$cp in `$script:nativeCalls) {
    if (`$cp.StartsWith(`$aimDir, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Invoke-StagedCleanAimTeardown executed on-disk binary: `$cp"
    }
}
if (([System.IO.Directory]::GetFileSystemEntries(`$aimDir)).Count -ne 0) { throw 'AimInstallDir was not purged by staged teardown' }
`$ak = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$aimTkSub, `$false)
if (`$null -eq `$ak -or `$null -ne `$ak.GetValue('R_DriveSize', `$null) -or `$null -eq `$ak.GetValue('S_DriveSize', `$null)) {
    throw 'PreserveExternalAimConfig did not preserve S_* while removing R_*'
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

Invoke-StagedCleanAimTeardown -StagedPackage `$fakePkg -ScExe 'sc.exe' -AimInstallDir `$aimDir -RegistryHive `$hive -TrustedRegistrySubKey `$trustSub -AimRegistrySubKey `$aimTkSub -UninstallSubKey `$uninstSub -DriverUnloadRetryDelayMs 0
`$ak2 = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$aimTkSub, `$false)
if (`$null -ne `$ak2) { `$ak2.Close(); throw 'Full clean teardown must remove AIM-tk key' }

# Verify staged teardown dismounts both drive-lettered (000000 -> -d -m <free>:) and drive-letterless (000001 -> -d -u 000001) units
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
Invoke-StagedCleanAimTeardown -StagedPackage `$fakePkg -ScExe 'sc.exe' -PreserveExternalAimConfig -AimInstallDir `$aimDir -RegistryHive `$hive -TrustedRegistrySubKey `$trustSub -AimRegistrySubKey `$aimTkSub -UninstallSubKey `$uninstSub
if (`$script:dismountArgs -notcontains "-d -m `${testFreeLtr}:") {
    throw ("Expected -d -m `${testFreeLtr}: in staged teardown dismount args, got: " + (`$script:dismountArgs -join ', '))
}
if (`$script:dismountArgs -notcontains '-d -u 000001') {
    throw ("Expected -d -u 000001 in staged teardown dismount args, got: " + (`$script:dismountArgs -join ', '))
}

# Verify Invoke-AimActionUninstallAll with -CleanReinstall calls Expand-VerifiedAimPackage BEFORE Get-OtherAimDisks
# and passes staged aim_ll.exe -l output via -AimListOutput (never executing on-disk aim_ll.exe)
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
`$rcUninst = Invoke-AimActionUninstallAll -ScExe 'sc.exe' -BoundParams @{ UninstallDriver = `$true }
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
`$retryWarns = @()
Invoke-StagedCleanAimTeardown -StagedPackage `$fakePkg -ScExe 'sc.exe' -PreserveExternalAimConfig -AimInstallDir `$aimDir -RegistryHive `$hive -TrustedRegistrySubKey `$trustSub -AimRegistrySubKey `$aimTkSub -UninstallSubKey `$uninstSub -DriverUnloadRetryDelayMs 0 -WarningVariable retryWarns 3>`$null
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
function Ensure-AimTkRdService {}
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
Write-Output 'RETRY_AND_FLAGS_OK'
"@
            Assert-Equal $retryAndFlagsChild.ExitCode 0 "Retry and component flags child failed: $($retryAndFlagsChild.Output)"
            Assert-True ($retryAndFlagsChild.Output -match 'RETRY_AND_FLAGS_OK') "Expected RETRY_AND_FLAGS_OK"
        }
        finally {
            try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($hkcuSeed, $false) } catch {}
        }
    }

    Assert-Test "14. R2 Clean Uninstall pnputil fallback (localized), sc delete phdskmnt, empty dir cleanup & *.old PFRO filter" {
        # 14a. Get-PhdskmntOemInfNames parses Chinese/localized pnputil /enum-drivers output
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

        # 14b. Test-PfroHasAimRebootTrigger & Test-AimRebootRequired *.old PFRO filtering
        Assert-Equal (Test-PfroHasAimRebootTrigger -PendingFileRenameOperations @('*1\??\C:\Program Files\AIM Toolkit\RamDyn.old', '')) $false "RamDyn.old + empty dst must be ignored"
        Assert-Equal (Test-PfroHasAimRebootTrigger -PendingFileRenameOperations @('\??\C:\Program Files\AIM Toolkit\RamDiskUI.old', '')) $false "Any *.old + empty dst in AIM Toolkit must be ignored"
        Assert-Equal (Test-PfroHasAimRebootTrigger -PendingFileRenameOperations @('\??\C:\Program Files\AIM Toolkit\RamDyn.old', '', '\??\C:\Temp\x.tmp', '')) $false "Multiple benign pairs must be ignored"
        Assert-Equal (Test-PfroHasAimRebootTrigger -PendingFileRenameOperations @('\??\C:\Program Files\AIM Toolkit\RamDyn.old', '\??\C:\Program Files\AIM Toolkit\RamDyn.exe')) $true "*.old with non-empty dst must trigger"
        Assert-Equal (Test-PfroHasAimRebootTrigger -PendingFileRenameOperations @('\??\C:\Temp\foo.old', '\??\C:\Program Files\AIM Toolkit\RamDyn.old')) $true "Non-empty dst targeting AIM Toolkit must trigger"
        Assert-Equal (Test-PfroHasAimRebootTrigger -PendingFileRenameOperations @('\??\C:\Program Files\AIM Toolkit\aim_ll.exe', '')) $true "aim_ll.exe PFRO must trigger"
        Assert-Equal (Test-PfroHasAimRebootTrigger -PendingFileRenameOperations @('\??\C:\Windows\System32\drivers\phdskmnt.sys', '')) $true "phdskmnt.sys PFRO must trigger"
        Assert-Equal (Test-PfroHasAimRebootTrigger -PendingFileRenameOperations @('\??\C:\Program Files\AIM Toolkit\RamDyn.old')) $true "Odd trailing element must trigger conservatively"
        Assert-Equal (Test-AimRebootRequired -MountSucceeded:$true -PendingFileRenameOperations @('*1\??\C:\Program Files\AIM Toolkit\RamDyn.old', '')) $false "Test-AimRebootRequired ignores RamDyn.old delete pair"

        # 14c. Invoke-StagedCleanAimTeardown: pnputil fallback on --uninstall exit 3, sc delete phdskmnt, empty dir removal vs preserve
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

`$w = @()
Invoke-StagedCleanAimTeardown -StagedPackage `$fakePkg -ScExe 'sc.exe' -PreserveExternalAimConfig:`$false -AimInstallDir `$aimDirDelete -RegistryHive `$hive -TrustedRegistrySubKey `$trustSub -AimRegistrySubKey `$aimTkSub -UninstallSubKey `$uninstSub -DriverUnloadRetryDelayMs 0 -WarningVariable w 3>`$null
if (`$script:pnpDeletes -notcontains '/delete-driver oem77.inf /uninstall /force') { throw "Missing pnputil /delete-driver fallback: `$(`$script:pnpDeletes -join '; ')" }
if (`$script:scDeletes -notcontains 'phdskmnt') { throw "Missing sc.exe delete phdskmnt: `$(`$script:scDeletes -join '; ')" }
if ([System.IO.Directory]::Exists(`$aimDirDelete)) { throw 'Empty AimInstallDir must be deleted when -PreserveExternalAimConfig:false' }

Invoke-StagedCleanAimTeardown -StagedPackage `$fakePkg -ScExe 'sc.exe' -PreserveExternalAimConfig:`$true -AimInstallDir `$aimDirPreserve -RegistryHive `$hive -TrustedRegistrySubKey `$trustSub -AimRegistrySubKey `$aimTkSub -UninstallSubKey `$uninstSub -DriverUnloadRetryDelayMs 0 -WarningVariable w 3>`$null
if (-not [System.IO.Directory]::Exists(`$aimDirPreserve)) { throw 'AimInstallDir directory must remain when -PreserveExternalAimConfig:true' }
if (([System.IO.Directory]::GetFileSystemEntries(`$aimDirPreserve)).Count -ne 0) { throw 'AimInstallDir contents must be cleared' }

# Also verify pnputil runs unconditionally even when phdskmnt service is already absent
`$script:pnpDeletes.Clear()
function Get-Service { param([string]`$Name, [string]`$ErrorAction='') return `$null }
Invoke-StagedCleanAimTeardown -StagedPackage `$fakePkg -ScExe 'sc.exe' -PreserveExternalAimConfig:`$false -AimInstallDir `$aimDirPreserve -RegistryHive `$hive -TrustedRegistrySubKey `$trustSub -AimRegistrySubKey `$aimTkSub -UninstallSubKey `$uninstSub -DriverUnloadRetryDelayMs 0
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

    Assert-Test "15. R3 Provisioner SetVolumeLabel & MoveDriveLetter (REBOOT_REQUIRED guard, robocopy, dismount rollback)" {
        $dummyPkg = Join-Path $testRoot "r3_dummy.zip"
        [System.IO.File]::WriteAllText($dummyPkg, "zip")
        $dummySha = (Get-FileSha256Hex -FilePath $dummyPkg).ToLowerInvariant()
        $dig64 = ("a" * 64)

        # 15a. CLI parameter rejections for SetVolumeLabel & MoveDriveLetter
        $rLblRef = Invoke-ProvisionerCliInProcess -ProvisionerPath $provPath -CliArgs @("-Action", "SetVolumeLabel", "-DriveLetter", "W", "-Label", "NEWLBL", "-RefreshTrustedAimHashes", "-ExpectedInstalledDigest", $dig64)
        Assert-Equal $rLblRef.ExitCode 1 "SetVolumeLabel must reject -RefreshTrustedAimHashes"
        $rLblInst = Invoke-ProvisionerCliInProcess -ProvisionerPath $provPath -CliArgs @("-Action", "SetVolumeLabel", "-DriveLetter", "W", "-Label", "NEWLBL", "-InstallerPath", $dummyPkg, "-ExpectedSha256", $dummySha)
        Assert-Equal $rLblInst.ExitCode 1 "SetVolumeLabel must reject -InstallerPath"
        $rMoveSame = Invoke-ProvisionerCliInProcess -ProvisionerPath $provPath -CliArgs @("-Action", "MoveDriveLetter", "-DriveLetter", "W", "-OldDriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3")
        Assert-Equal $rMoveSame.ExitCode 1 "MoveDriveLetter with same Old/New drive letter must fail"
        $rMoveBadTmp = Invoke-ProvisionerCliInProcess -ProvisionerPath $provPath -CliArgs @("-Action", "MoveDriveLetter", "-DriveLetter", "W", "-OldDriveLetter", "Y", "-UserSid", "S-1-5-21-1-2-3", "-TempRelPath", "..\escape")
        Assert-Equal $rMoveBadTmp.ExitCode 1 "MoveDriveLetter must reject unsafe -TempRelPath"

        # 15b. SetVolumeLabel signed-only, unmanaged rejection, mounted Set-Volume & HKCU label sync + MoveDriveLetter guards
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

function Test-AimLlSigned { }
function Assert-InstalledAimTrusted { throw 'TRUST_MUST_NOT_RUN_FOR_SETVOLUMELABEL' }
function Test-ActiveAimVolume { param([string]`$DriveLetter) return `$false }
function Test-ManagedAimDriveRegistry { param([string]`$DriveLetter, `$RegistryHive=`$null, [string]`$RegistrySubKey='') return `$false }

`$DriveLetter = 'R'
`$Label = 'UNMANAGED'
`$refusedUnm = `$false
try {
    Invoke-AimActionSetVolumeLabel -RegistryHive `$hive -RegistrySubKey `$aimTkSub | Out-Null
} catch { `$refusedUnm = `$_.Exception.Message -match 'not an active or managed' }
if (-not `$refusedUnm) { throw 'SetVolumeLabel must refuse unmanaged/inactive drive' }

function Test-ManagedAimDriveRegistry { param([string]`$DriveLetter, `$RegistryHive=`$null, [string]`$RegistrySubKey='') return (`$DriveLetter -eq 'R') }
`$script:setVolCalled = `$false
function Set-Volume { param([string]`$DriveLetter, [string]`$NewFileSystemLabel, [string]`$ErrorAction='') `$script:setVolCalled = `$true }
`$DriveLetter = 'R'
`$Label = 'NEWLBL'
# Unmounted managed drive skips Set-Volume if drive root absent, updates registry
`$rcLbl = Invoke-AimActionSetVolumeLabel -RegistryHive `$hive -RegistrySubKey `$aimTkSub
if (`$rcLbl -ne 0) { throw "SetVolumeLabel returned `$rcLbl" }
`$ak2 = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$aimTkSub, `$false)
if (`$ak2.GetValue('R_Label') -ne 'NEWLBL' -or `$ak2.GetValue('Label') -ne 'NEWLBL') {
    `$ak2.Close(); throw 'SetVolumeLabel did not update R_Label and matching unprefixed Label'
}
`$ak2.Close()

# Mounted subst drive invokes Set-Volume
`$DriveLetter = '$($script:substDrive)'
`$Label = 'MOUNTED_LBL'
function Test-ActiveAimVolume { param([string]`$DriveLetter) return (`$DriveLetter -eq '$($script:substDrive)') }
`$rcLbl2 = Invoke-AimActionSetVolumeLabel -RegistryHive `$hive -RegistrySubKey `$aimTkSub
if (-not `$script:setVolCalled) { throw 'SetVolumeLabel did not call Set-Volume for mounted drive' }

# 15c. Real Invoke-MountAimVolume -SkipPreMountChecks keeps Ensure-AimTkRdService active & emits REBOOT_REQUIRED even with -SuppressStatusLine
`$script:ensureSvcCalls = 0
function Assert-StaticCommitHeadroom { param([int]`$SizeGB, [int]`$Dynamic) throw 'MUST_SKIP_HEADROOM' }
function Assert-InstalledAimTrusted { param([switch]`$RefreshTrustedAimHashes, [string]`$ExpectedInstalledDigest='') throw 'MUST_SKIP_TRUST' }
function Assert-DriveUnoccupied { param([string]`$DriveLetter, [string]`$MessagePrefix='') throw 'MUST_SKIP_UNOCCUPIED' }
function Ensure-AimTkRdService { `$script:ensureSvcCalls++ }
function Write-AimDriveRegistryKeys { param(`$DriveLetter, `$SizeGB, `$Dynamic, `$BlockSizeExp, `$Label) return @() }
function Get-Service { param([string]`$Name, [string]`$ErrorAction='') if (`$Name -eq 'AIMtkRD') { return [pscustomobject]@{ Status = [System.ServiceProcess.ServiceControllerStatus]::Stopped } }; return `$null }
function Start-Service { param([string]`$Name, [string]`$ErrorAction='') }
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$true }
[Console]::Out.WriteLine('---REAL_SKIP_CHECKS_BEGIN---')
`$rcRealSkip = Invoke-MountAimVolume -DriveLetter '$r3SecondDrive' -SizeGB 4 -Dynamic 1 -BlockSizeExp 17 -Label 'MOVED' -UserSid 'S-1-5-21-1-2-3' -WaitTimeoutSec 5 -DefenderExclusionFlag 0 -SkipPreMountChecks -SuppressStatusLine
[Console]::Out.WriteLine('---REAL_SKIP_CHECKS_END---')
if (`$rcRealSkip -ne 0 -or `$script:ensureSvcCalls -ne 1) {
    throw "Real Invoke-MountAimVolume -SkipPreMountChecks failed (rc=`$rcRealSkip, ensureSvc=`$script:ensureSvcCalls)"
}

# 15d. MoveDriveLetter REBOOT_REQUIRED guard, single Assert-InstalledAimTrusted call, single STATUS=OK on success & zero STATUS=OK on rollback
`$script:robocopyCalls = New-Object System.Collections.Generic.List[string]
`$script:dismountCalls = New-Object System.Collections.Generic.List[string]
`$script:trustCalls = 0
function Assert-InstalledAimTrusted { param([switch]`$RefreshTrustedAimHashes, [string]`$ExpectedInstalledDigest='') `$script:trustCalls++ }
function Assert-StaticCommitHeadroom { param([int]`$SizeGB, [int]`$Dynamic) }
function Assert-DriveUnoccupied { param([string]`$DriveLetter, [string]`$MessagePrefix='') }
function Invoke-MountAimVolume {
    param(`$DriveLetter, `$SizeGB, `$Dynamic, `$BlockSizeExp, `$Label, `$UserSid, `$WaitTimeoutSec, `$DefenderExclusionFlag, [switch]`$RefreshTrustedAimHashes, `$ExpectedInstalledDigest='', [switch]`$SkipPreMountChecks, [switch]`$SuppressStatusLine)
    if (-not `$SkipPreMountChecks) { Assert-InstalledAimTrusted }
    if (-not `$SuppressStatusLine) { [Console]::Out.WriteLine("[cached-ram-build] STATUS=OK DRIVE=`${DriveLetter}:") }
    return 0
}
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$true }
function Test-VolumeHasUserData { param([string]`$DriveLetter, [string]`$TempRelPath='') return `$true }
function Invoke-RobocopyMirror { param([string]`$SourceDir, [string]`$DestDir, [string[]]`$ExcludeDirs=@()) `$script:robocopyCalls.Add("`$SourceDir->`$DestDir") }
function Invoke-DismountAimVolume { param([string]`$DriveLetter, [switch]`$Force) `$script:dismountCalls.Add(`$DriveLetter) }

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
`$rcMoveReb = Invoke-AimActionMoveDriveLetter
if (`$rcMoveReb -ne 0 -or `$script:robocopyCalls.Count -ne 0 -or `$script:dismountCalls.Count -ne 0) {
    throw 'MoveDriveLetter REBOOT_REQUIRED guard failed: must NOT robocopy or dismount OldDriveLetter'
}
if (`$script:trustCalls -ne 1) {
    throw "MoveDriveLetter REBOOT_REQUIRED must call Assert-InstalledAimTrusted exactly once (got `$script:trustCalls)"
}

# MoveDriveLetter success emits exactly one STATUS=OK and calls Assert-InstalledAimTrusted exactly once
`$oldSubstDrive = '$($script:substDrive)'
`$newTargetDrive = '$r3SecondDrive'
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$false }
`$script:trustCalls = 0
`$script:robocopyCalls.Clear()
`$script:dismountCalls.Clear()
[Console]::Out.WriteLine('---MOVE_OK_BEGIN---')
`$rcMoveOk = Invoke-AimActionMoveDriveLetter
[Console]::Out.WriteLine('---MOVE_OK_END---')
if (`$rcMoveOk -ne 0 -or `$script:robocopyCalls.Count -ne 1 -or `$script:dismountCalls.Count -ne 1 -or `$script:dismountCalls[0] -ne `$oldSubstDrive) {
    throw "MoveDriveLetter success path mismatch (rc=`$rcMoveOk, rcCalls=`$(`$script:robocopyCalls.Count), dismounts=`$(`$script:dismountCalls -join ','))"
}
if (`$script:trustCalls -ne 1) {
    throw "MoveDriveLetter success must call Assert-InstalledAimTrusted exactly once (got `$script:trustCalls)"
}

# MoveDriveLetter robocopy failure rolls back NewDriveLetter, preserves OldDriveLetter & emits zero STATUS=OK
function Invoke-RobocopyMirror { param([string]`$SourceDir, [string]`$DestDir, [string[]]`$ExcludeDirs=@()) throw 'ROBOCOPY_FAIL' }
`$DriveLetter = `$newTargetDrive
`$OldDriveLetter = `$oldSubstDrive
`$script:dismountCalls.Clear()
`$threwRc = `$false
[Console]::Out.WriteLine('---MOVE_FAIL_BEGIN---')
try { Invoke-AimActionMoveDriveLetter | Out-Null } catch { `$threwRc = `$_.Exception.Message -match 'ROBOCOPY_FAIL' }
if (-not `$threwRc -or (`$script:dismountCalls -notcontains `$newTargetDrive) -or (`$script:dismountCalls -contains `$oldSubstDrive)) {
    throw "MoveDriveLetter robocopy failure must rollback `$newTargetDrive and preserve `$oldSubstDrive (dismounts: `$(`$script:dismountCalls -join ','))"
}

# MoveDriveLetter dismount OldUpper failure rolls back NewUpper & emits zero STATUS=OK
function Test-VolumeHasUserData { param([string]`$DriveLetter, [string]`$TempRelPath='') return `$false }
function Invoke-DismountAimVolume {
    param([string]`$DriveLetter, [switch]`$Force)
    `$script:dismountCalls.Add(`$DriveLetter)
    if (`$DriveLetter -eq `$oldSubstDrive) { throw 'OLD_DISMOUNT_LOCKED' }
}
`$script:dismountCalls.Clear()
`$threwOld = `$false
try { Invoke-AimActionMoveDriveLetter | Out-Null } catch { `$threwOld = `$_.Exception.Message -match 'OLD_DISMOUNT_LOCKED' }
[Console]::Out.WriteLine('---MOVE_FAIL_END---')
if (-not `$threwOld -or (`$script:dismountCalls -notcontains `$oldSubstDrive) -or (`$script:dismountCalls -notcontains `$newTargetDrive)) {
    throw "MoveDriveLetter dismount failure must rollback `$newTargetDrive (dismounts: `$(`$script:dismountCalls -join ','))"
}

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

    Assert-Test "16. R4 Unified Migration (Assert-SafeOptionalTempRelPath, Test-VolumeHasUserData, Assert-SafeOnDiskStagingDir, TempRamDisk/OnDisk & STAGED_DATA_PRESERVED)" {
        # 16a. Assert-SafeOptionalTempRelPath
        Assert-Equal (Assert-SafeOptionalTempRelPath -TempRelPath '') '' "Empty TempRelPath"
        Assert-Equal (Assert-SafeOptionalTempRelPath -TempRelPath 'temp') 'temp' "Simple temp"
        Assert-Equal (Assert-SafeOptionalTempRelPath -TempRelPath 'rambuild/temp') 'rambuild\temp' "Normalized slash"
        foreach ($badRel in @('\temp', 'temp\', 'C:\temp', '..\temp', 'a/../b', '.', '-temp', 'sub/-temp', 'a|b', "a`0b")) {
            Assert-Throws { Assert-SafeOptionalTempRelPath -TempRelPath $badRel } "" "TempRelPath '$badRel' must throw"
        }

        # 16b. Test-VolumeHasUserData on subst drive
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

        # 16c. Assert-SafeOnDiskStagingDir
        $validLeaf = Join-Path $testRoot "nonexistent_leaf\staging"
        $stVal = Assert-SafeOnDiskStagingDir -StagingDir $validLeaf -OldDriveLetter 'R' -NewDriveLetter 'S'
        Assert-Equal $stVal.DeepestExisting $testRoot "DeepestExisting mismatch"
        Assert-Throws { Assert-SafeOnDiskStagingDir -StagingDir '' } "" "Empty StagingDir must throw"
        Assert-Throws { Assert-SafeOnDiskStagingDir -StagingDir '\\server\share\stg' } "" "UNC StagingDir must throw"
        Assert-Throws { Assert-SafeOnDiskStagingDir -StagingDir 'C:\a\..\b' } "" "Traversal StagingDir must throw"
        Assert-Throws { Assert-SafeOnDiskStagingDir -StagingDir "$($script:substDrive):\stg" -OldDriveLetter $script:substDrive } "" "StagingDir resolving to OldDriveLetter must throw"
        Assert-Throws { Assert-SafeOnDiskStagingDir -StagingDir "$($script:substDrive):\stg" -NewDriveLetter $script:substDrive } "" "StagingDir resolving to NewDriveLetter must throw"

        # 16d. CLI rejection of TempRamDisk with -InstallerPath / non-Rebuild actions
        $dummyPkg = Join-Path $testRoot "r4_dummy.zip"
        [System.IO.File]::WriteAllText($dummyPkg, "zip")
        $dummySha = (Get-FileSha256Hex -FilePath $dummyPkg).ToLowerInvariant()
        $rTmpWithInst = Invoke-ProvisionerCliInProcess -ProvisionerPath $provPath -CliArgs @("-Action", "Rebuild", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-MigrationMode", "TempRamDisk", "-InstallerPath", $dummyPkg, "-ExpectedSha256", $dummySha)
        Assert-Equal $rTmpWithInst.ExitCode 1 "TempRamDisk with -InstallerPath must fail"
        Assert-True ($rTmpWithInst.Output -match 'TempRamDisk cannot be used when -InstallerPath') "Unexpected TempRamDisk error: $($rTmpWithInst.Output)"

        $rNonRebMode = Invoke-ProvisionerCliInProcess -ProvisionerPath $provPath -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-MigrationMode", "OnDisk")
        Assert-Equal $rNonRebMode.ExitCode 1 "-MigrationMode on Mount must fail"
        $rNonRebTmp = Invoke-ProvisionerCliInProcess -ProvisionerPath $provPath -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-TempRelPath", "temp")
        Assert-Equal $rNonRebTmp.ExitCode 1 "-TempRelPath on Mount must fail"

        # 16e. Invoke-AimActionRebuild TempRamDisk flow + Step 4 REBOOT_REQUIRED guard (skips Step 5 robocopy, emits STAGED_DATA_PRESERVED) + Step 1 TempRamDisk guards
        $r4SpareDrive = @(Get-FreeTestDriveLetters -Count 1 -ExcludeLetters @($script:substDrive))[0]
        $r4Child = Invoke-ProvisionerDotSourcedChild @"
`$oldDrv = '$($script:substDrive)'
[System.IO.File]::WriteAllText("`${oldDrv}:\keep.txt", 'keep-me')
`$script:steps = New-Object System.Collections.Generic.List[string]
`$script:dismountedDrives = New-Object System.Collections.Generic.List[string]
`$script:removedRegDrives = New-Object System.Collections.Generic.List[string]
`$script:robocopyExcludes = @()
`$script:preservedOut = New-Object System.Collections.Generic.List[string]
`$script:mountSuppressFlags = New-Object System.Collections.Generic.List[bool]
function Assert-InstalledAimTrusted { param([switch]`$RefreshTrustedAimHashes, [string]`$ExpectedInstalledDigest='') }
function Assert-StaticCommitHeadroom { param([int]`$SizeGB, [int]`$Dynamic) }
function Get-SpareTempDriveLetter { param([string[]]`$ExcludeLetters=@()) return `$oldDrv }
function Invoke-MountAimVolume {
    param(`$DriveLetter, `$SizeGB, `$Dynamic, `$BlockSizeExp, `$Label, `$UserSid, `$WaitTimeoutSec, `$DefenderExclusionFlag, [switch]`$SkipPreMountChecks, [switch]`$SuppressStatusLine)
    `$script:mountSuppressFlags.Add([bool]`$SuppressStatusLine)
    `$script:steps.Add("Mount:`${DriveLetter}:`${Label}")
    if (-not `$SuppressStatusLine) {
        [Console]::Out.WriteLine("[cached-ram-build] STATUS=OK DRIVE=`${DriveLetter}:")
    }
    return 0
}
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$false }
function Invoke-RobocopyMirror {
    param([string]`$SourceDir, [string]`$DestDir, [string[]]`$ExcludeDirs=@())
    `$script:steps.Add("Robocopy:`$SourceDir->`$DestDir")
    if (`$script:robocopyExcludes.Count -eq 0) {
        `$script:robocopyExcludes = @(`$ExcludeDirs)
    }
}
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
`$expectedOrder = "Mount:`${oldDrv}:CRB_STAGE|Robocopy:`${oldDrv}:\->`${oldDrv}:\|Dismount:`${oldDrv}|Mount:`${oldDrv}:REB|Robocopy:`${oldDrv}:\->`${oldDrv}:\|Dismount:`${oldDrv}"
if ((`$script:steps -join '|') -ne `$expectedOrder) {
    throw "Unexpected TempRamDisk 4-step sequence: `$(`$script:steps -join '|')"
}

# Step 4 REBOOT_REQUIRED guard: never run Step 5 robocopy, preserve OnDisk staging for non-installer rebuild
`$stgBase = Join-Path '$testRoot' 'r4_ondisk_stg'
[System.IO.Directory]::CreateDirectory(`$stgBase) | Out-Null
`$script:steps.Clear()
`$script:mountCount = 0
function Invoke-MountAimVolume {
    param(`$DriveLetter, `$SizeGB, `$Dynamic, `$BlockSizeExp, `$Label, `$UserSid, `$WaitTimeoutSec, `$DefenderExclusionFlag, [switch]`$SkipPreMountChecks, [switch]`$SuppressStatusLine)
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

# 16f. Step 1 TempRamDisk REBOOT_REQUIRED and mount throw both clean up tempLetter registry keys without dismounting OldDriveLetter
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
    param(`$DriveLetter, `$SizeGB, `$Dynamic, `$BlockSizeExp, `$Label, `$UserSid, `$WaitTimeoutSec, `$DefenderExclusionFlag, [switch]`$SkipPreMountChecks, [switch]`$SuppressStatusLine)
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
        Assert-True ($r4Child.Output -match 'R4_MIGRATION_OK') "Expected R4_MIGRATION_OK"
        Assert-True ($r4Child.Output -match 'STAGED_DATA_PRESERVED=') "Expected STAGED_DATA_PRESERVED output marker"
        Assert-True ($r4Child.Output -match '(?s)---TRAM_OK_BEGIN---\r?\n(.*?)\r?\n---TRAM_OK_END---') "Missing TRAM_OK block"
        $tramStatusLines = @($Matches[1] -split "`r?`n" | Where-Object { $_ -match 'STATUS=OK' })
        Assert-Equal $tramStatusLines.Count 1 "TempRamDisk rebuild must emit exactly 1 STATUS=OK line (got $($tramStatusLines.Count): $($Matches[1]))"
        Assert-True ($tramStatusLines[0] -eq "[cached-ram-build] STATUS=OK DRIVE=$($script:substDrive):") "Unexpected TempRamDisk STATUS=OK line: $($tramStatusLines[0])"
        Assert-True ($tramStatusLines[0] -notmatch 'CRB_STAGE') "CRB_STAGE must never emit STATUS=OK"
    }

    Assert-Test "17. R5 Driver Upgrade Orchestration (Test-AimDriverBinaryChanged, zero-unit/zero-RamDyn, user-mode vs driver-change, REBOOT_REQUIRED cleanup)" {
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
`$stgBase = Join-Path '$testRoot' 'r5_stg'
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
function Invoke-RobocopyMirror { param([string]`$SourceDir, [string]`$DestDir, [string[]]`$ExcludeDirs=@()) }
function Get-AimLlFullListOutput { param([string]`$AimLlPath) return '' }
function Get-CimAimDisks { param([string]`$ExcludeDriveUpper='') return @() }
function Get-Service { param([string]`$Name, [string]`$ErrorAction='') return `$null }

# 17a. Active RamDyn.exe with -DismountOtherAimDisks:false aborts BEFORE Step 3 and preserves staged data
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

# 17b. Zombie unit 000002 dismounted via -d -u 000002; user-mode-only (Test-AimDriverBinaryChanged=false) skips Invoke-StagedCleanAimTeardown
# Keep real Get-AimListDisks unstubbed so AimLlDevice from drive-letterless unit 000002 proves it no longer blocks zombie cleanup.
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
function Invoke-MountAimVolume { param(`$DriveLetter, `$SizeGB, `$Dynamic, `$BlockSizeExp, `$Label, `$UserSid, `$WaitTimeoutSec, `$DefenderExclusionFlag, [switch]`$SkipPreMountChecks, [switch]`$SuppressStatusLine) return 0 }

`$rcUserMode = Invoke-AimActionRebuild -ScExe 'sc.exe'
if (`$rcUserMode -ne 0 -or (`$script:zombieDismounts -notcontains '000002') -or `$script:teardownCalls -ne 0 -or (-not `$script:installerRan)) {
    throw "User-mode upgrade failed (rc=`$rcUserMode, zombies=`$(`$script:zombieDismounts -join ','), teardown=`$script:teardownCalls, inst=`$script:installerRan)"
}

# 17c. Driver-changing upgrade + Step 3 REBOOT_REQUIRED calls Invoke-StagedCleanAimTeardown and deletes OnDisk runStagingDir
`$script:teardownCalls = 0
`$script:unitListPass = 0
function Get-AimLlFullListOutput { param([string]`$AimLlPath) return '' }
function Get-AimLlUnitIdList { param([string]`$AimLlPath) return @() }
function Test-AimDriverBinaryChanged { param([pscustomobject]`$StagedPackage, [string]`$DriverPath='') return `$true }
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$true }
`$stgBaseReb = Join-Path '$testRoot' 'r5_stg_reb'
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
}
finally {
    if ($script:substMapped) {
        Remove-TestSubstDrive -DriveLetter $script:substDrive
    }
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-CrbTestSuite -SuiteName "Provisioner Contract"
