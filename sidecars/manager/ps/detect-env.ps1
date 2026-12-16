#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'SilentlyContinue'
$ProgressPreference = 'SilentlyContinue'

if (-not ('CrbDriveProbe' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class CrbDriveProbe {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern uint QueryDosDeviceW(string lpDeviceName, StringBuilder lpTargetPath, uint ucchMax);
}
'@ -ErrorAction SilentlyContinue | Out-Null
}

# 1. AIM Toolkit install detection
$aimReg = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\AIM-tk' -ErrorAction SilentlyContinue
$aimDir = 'C:\Program Files\AIM Toolkit'
$aimBinsOk = (Test-Path (Join-Path $aimDir 'aim_ll.exe')) -and (Test-Path (Join-Path $aimDir 'RamDiskUI.exe')) -and (Test-Path (Join-Path $aimDir 'RamDyn.exe'))
$aimVersion = if ($aimReg -and $aimReg.DisplayVersion) { [string]$aimReg.DisplayVersion } else { $null }
$phdskSvc = Get-Service -Name 'phdskmnt' -ErrorAction SilentlyContinue
$pfro = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations
$rebootPending = $false
if ($pfro) {
    foreach ($line in @($pfro)) {
        if ([string]$line -match 'phdskmnt|AIM Toolkit') { $rebootPending = $true }
    }
}

# 2. HKLM:\SOFTWARE\AIM-tk unprefixed + <Letter>_* registry inspection
$aimTkKey = Get-Item 'HKLM:\SOFTWARE\AIM-tk' -ErrorAction SilentlyContinue
$aimTkProps = if ($aimTkKey) { Get-ItemProperty 'HKLM:\SOFTWARE\AIM-tk' -ErrorAction SilentlyContinue } else { $null }
$regDisks = @{}
$usedAimLetters = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

if ($aimTkProps) {
    $unprefLetter = $null
    $wantedProp = $aimTkProps.PSObject.Properties['WantedDrive']
    if ($null -ne $wantedProp -and $null -ne $wantedProp.Value) {
        try {
            $wd = [int]$wantedProp.Value
            if ($wd -ge 65 -and $wd -le 90) { $unprefLetter = [string][char]$wd }
        } catch {}
    }
    $rdMpProp = $aimTkProps.PSObject.Properties['RDMountPoint']
    if (-not $unprefLetter -and $null -ne $rdMpProp -and $rdMpProp.Value) {
        if ([string]$rdMpProp.Value -match '^([A-Za-z]):') { $unprefLetter = $Matches[1].ToUpperInvariant() }
    }
    if ($unprefLetter) {
        [void]$usedAimLetters.Add($unprefLetter)
        $getUnpref = { param($name, $def) $p = $aimTkProps.PSObject.Properties[$name]; if ($null -ne $p -and $null -ne $p.Value) { $p.Value } else { $def } }
        $rawSize = [int64](& $getUnpref 'DriveSize' 4)
        $unit = [int](& $getUnpref 'Unit' 2)
        $sizeGB = switch ($unit) { 0 { [math]::Max(1, [int][math]::Round($rawSize / 1GB)) } 1 { [math]::Max(1, [int][math]::Round($rawSize / 1024)) } 2 { [int]$rawSize } default { 4 } }
        $regDisks[$unprefLetter] = @{
            driveLetter  = $unprefLetter
            sizeGB       = $sizeGB
            dynamic      = ([int](& $getUnpref 'Dynamic' 1)) -ne 0
            blockSizeExp = [int](& $getUnpref 'BlockSize' 17)
            label        = [string](& $getUnpref 'Label' 'RAMBUILD')
            mountedFlag  = ([int](& $getUnpref 'RDMountCurrent' 0)) -ne 0
            source       = 'unprefixed'
        }
    }

    foreach ($prop in $aimTkProps.PSObject.Properties) {
        if ($prop.Name -match '^([A-Za-z])_DriveSize$') {
            $ltr = $Matches[1].ToUpperInvariant()
            [void]$usedAimLetters.Add($ltr)
            $getP = { param($suffix, $def) $n = ($ltr + '_' + $suffix); $p = $aimTkProps.PSObject.Properties[$n]; if ($null -ne $p -and $null -ne $p.Value) { $p.Value } else { $def } }
            $rawSize = [int64](& $getP 'DriveSize' 4)
            $unit = [int](& $getP 'Unit' 2)
            $sizeGB = switch ($unit) { 0 { [math]::Max(1, [int][math]::Round($rawSize / 1GB)) } 1 { [math]::Max(1, [int][math]::Round($rawSize / 1024)) } 2 { [int]$rawSize } default { 4 } }
            $regDisks[$ltr] = @{
                driveLetter  = $ltr
                sizeGB       = $sizeGB
                dynamic      = ([int](& $getP 'Dynamic' 1)) -ne 0
                blockSizeExp = [int](& $getP 'BlockSize' 17)
                label        = [string](& $getP 'Label' 'RAMBUILD')
                mountedFlag  = $true
                source       = 'prefixed'
            }
        }
    }
}

# 3. CIM Win32_DiskDrive *VEN_ARSENAL*PROD_VIRTUAL* -> Partition -> LogicalDisk
$mountedByLetter = @{}
$cimDisks = @(Get-CimInstance -ClassName Win32_DiskDrive -ErrorAction SilentlyContinue | Where-Object { $_.PNPDeviceID -like '*VEN_ARSENAL*PROD_VIRTUAL*' })
foreach ($dd in $cimDisks) {
    $parts = @(Get-CimAssociatedInstance -InputObject $dd -ResultClassName Win32_DiskPartition -ErrorAction SilentlyContinue)
    foreach ($pt in $parts) {
        $lds = @(Get-CimAssociatedInstance -InputObject $pt -ResultClassName Win32_LogicalDisk -ErrorAction SilentlyContinue)
        foreach ($ld in $lds) {
            if ($ld.DeviceID -match '^([A-Za-z]):$') {
                $ltr = $Matches[1].ToUpperInvariant()
                [void]$usedAimLetters.Add($ltr)
                $mountedByLetter[$ltr] = @{
                    driveLetter   = $ltr
                    volumeName    = [string]$ld.VolumeName
                    totalBytes    = [int64]$ld.Size
                    freeBytes     = [int64]$ld.FreeSpace
                    fileSystem    = [string]$ld.FileSystem
                    diskSizeBytes = [int64]$dd.Size
                    model         = [string]$dd.Model
                }
            }
        }
    }
}

$allLetters = @($regDisks.Keys) + @($mountedByLetter.Keys) | Select-Object -Unique
$aimDisks = @()
foreach ($ltr in $allLetters) {
    $regInfo = $regDisks[$ltr]
    $mntInfo = $mountedByLetter[$ltr]
    $totalBytes = if ($mntInfo) { [int64]$mntInfo.totalBytes } elseif ($regInfo) { [int64]$regInfo.sizeGB * 1GB } else { 0 }
    $freeBytes = if ($mntInfo) { [int64]$mntInfo.freeBytes } else { 0 }
    $label = if ($mntInfo -and $mntInfo.volumeName) { $mntInfo.volumeName } elseif ($regInfo) { $regInfo.label } else { 'RAMBUILD' }
    $aimDisks += [ordered]@{
        driveLetter    = $ltr
        mounted        = ($null -ne $mntInfo)
        totalBytes     = $totalBytes
        freeBytes      = $freeBytes
        sizeGB         = if ($regInfo) { [int]$regInfo.sizeGB } elseif ($totalBytes -gt 0) { [math]::Max(1, [int][math]::Round($totalBytes / 1GB)) } else { 4 }
        dynamic        = if ($regInfo) { [bool]$regInfo.dynamic } else { $true }
        blockSizeExp   = if ($regInfo) { [int]$regInfo.blockSizeExp } else { 17 }
        label          = $label
        fileSystem     = if ($mntInfo -and $mntInfo.fileSystem) { $mntInfo.fileSystem } else { 'NTFS' }
        registrySource = if ($regInfo) { $regInfo.source } else { 'cim-only' }
    }
}

# 4. Free drive letters (R..Z, M..Q)
$occupied = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
foreach ($ld in [System.Environment]::GetLogicalDrives()) {
    if ($ld -match '^([A-Za-z]):') { [void]$occupied.Add($Matches[1].ToUpperInvariant()) }
}
foreach ($ltr in $usedAimLetters) { [void]$occupied.Add($ltr) }
$netKey = Get-ChildItem 'HKCU:\Network' -ErrorAction SilentlyContinue
foreach ($nk in @($netKey)) {
    $nName = [string]$nk.PSChildName
    if ($nName -match '^([A-Za-z])$') { [void]$occupied.Add($Matches[1].ToUpperInvariant()) }
}
$sb = New-Object System.Text.StringBuilder 512
foreach ($ch in ([char[]]'ABCDEFGHIJKLMNOPQRSTUVWXYZ')) {
    $dev = ($ch + ':')
    if ([CrbDriveProbe]::QueryDosDeviceW($dev, $sb, 512) -gt 0) {
        [void]$occupied.Add([string]$ch)
    }
}
$freeLetters = @()
foreach ($cand in @('R','S','T','U','V','W','X','Y','Z','M','N','O','P','Q')) {
    if (-not $occupied.Contains($cand)) { $freeLetters += $cand }
}

# 5. Defender & Memory sizing
$winDef = Get-Service -Name 'WinDefend' -ErrorAction SilentlyContinue
$mpCmd = Get-Command 'Add-MpPreference' -ErrorAction SilentlyContinue
$defenderAvailable = ($null -ne $winDef) -and ($null -ne $mpCmd)

$osCim = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue
$freeVirtGB = if ($osCim -and $osCim.FreeVirtualMemory) { [math]::Floor(([int64]$osCim.FreeVirtualMemory * 1024) / 1GB) } else { 8 }
$totalVisGB = if ($osCim -and $osCim.TotalVisibleMemorySize) { [math]::Round(([int64]$osCim.TotalVisibleMemorySize * 1024) / 1GB, 1) } else { 8 }
$recDynamicGB = [math]::Min(8, [math]::Max(4, [int][math]::Floor($totalVisGB / 2)))
$maxStaticGB = [math]::Max(1, [int][math]::Floor($freeVirtGB * 0.75))

[ordered]@{
    aimToolkit = [ordered]@{
        installed      = $aimBinsOk
        version        = $aimVersion
        phdskmntStatus = if ($phdskSvc) { [string]$phdskSvc.Status } else { 'Missing' }
        rebootPending  = $rebootPending
    }
    aimDisks               = @($aimDisks)
    defenderAvailable      = $defenderAvailable
    freeDriveLetters       = @($freeLetters)
    recommendedDriveLetter = if ($freeLetters.Count -gt 0) { $freeLetters[0] } else { 'R' }
    recommendedSizeGB      = $recDynamicGB
    maxStaticSizeGB        = $maxStaticGB
    totalVisibleMemoryGB   = $totalVisGB
} | ConvertTo-Json -Depth 6 -Compress
exit 0
