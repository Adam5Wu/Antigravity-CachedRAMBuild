#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
. (Join-Path $PSScriptRoot '_ps-common.ps1')

$argsObj = Get-CrbPsArgs -Optional

if (-not ('CrbMigrationProbe' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class CrbMigrationProbe {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Auto)]
    public struct MEMORYSTATUSEX {
        public uint dwLength;
        public uint dwMemoryLoad;
        public ulong ullTotalPhys;
        public ulong ullAvailPhys;
        public ulong ullTotalPageFile;
        public ulong ullAvailPageFile;
        public ulong ullTotalVirtual;
        public ulong ullAvailVirtual;
        public ulong ullAvailExtendedVirtual;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool GlobalMemoryStatusEx(ref MEMORYSTATUSEX lpBuffer);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern uint QueryDosDeviceW(string lpDeviceName, StringBuilder lpTargetPath, uint ucchMax);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr CreateFileW(
        string lpFileName,
        uint dwDesiredAccess,
        uint dwShareMode,
        IntPtr lpSecurityAttributes,
        uint dwCreationDisposition,
        uint dwFlagsAndAttributes,
        IntPtr hTemplateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool CloseHandle(IntPtr hObject);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern uint GetFinalPathNameByHandleW(IntPtr hFile, StringBuilder lpszFilePath, uint cchFilePath, uint dwFlags);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool GetVolumeNameForVolumeMountPointW(string lpszVolumeMountPoint, StringBuilder lpszVolumeName, uint cchBufferLength);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool GetDiskFreeSpaceExW(
        string lpDirectoryName,
        out ulong lpFreeBytesAvailableToCaller,
        out ulong lpTotalNumberOfBytes,
        out ulong lpTotalNumberOfFreeBytes);

    public static MEMORYSTATUSEX GetMemStatus() {
        var ms = new MEMORYSTATUSEX();
        ms.dwLength = (uint)Marshal.SizeOf(typeof(MEMORYSTATUSEX));
        if (!GlobalMemoryStatusEx(ref ms)) {
            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        }
        return ms;
    }

    public static string GetFinalVolumeGuidPath(string dirPath) {
        IntPtr h = CreateFileW(dirPath, 0u, 7u, IntPtr.Zero, 3u, 0x02000000u, IntPtr.Zero);
        if (h == new IntPtr(-1)) {
            return null;
        }
        try {
            var sb = new StringBuilder(1024);
            uint len = GetFinalPathNameByHandleW(h, sb, (uint)sb.Capacity, 1u);
            if (len == 0) {
                return null;
            }
            if (len > sb.Capacity) {
                sb = new StringBuilder((int)len + 2);
                len = GetFinalPathNameByHandleW(h, sb, (uint)sb.Capacity, 1u);
                if (len == 0) return null;
            }
            return sb.ToString();
        }
        finally {
            CloseHandle(h);
        }
    }
}
'@
}

$rawCurr = [string](Get-CrbPsProp -Object $argsObj -Name 'currentDriveLetter' -Default '')
$currentDriveUpper = if ($rawCurr.Trim() -match '^([A-Za-z])$') { $Matches[1].ToUpperInvariant() } else { '' }

$rawTarget = [string](Get-CrbPsProp -Object $argsObj -Name 'targetDriveLetter' -Default '')
$targetDriveUpper = if ($rawTarget.Trim() -match '^([A-Za-z])$') { $Matches[1].ToUpperInvariant() } else { $currentDriveUpper }

$newSizeGB = 4
[void][int]::TryParse([string](Get-CrbPsProp -Object $argsObj -Name 'sizeGB' -Default 4), [ref]$newSizeGB)
if ($newSizeGB -lt 1) { $newSizeGB = 1 }

$dynRaw = Get-CrbPsProp -Object $argsObj -Name 'dynamic' -Default $true
$dynamic = [bool]$dynRaw

$isDriverUpgradeRaw = Get-CrbPsProp -Object $argsObj -Name 'isDriverUpgrade' -Default $false
$isDriverUpgrade = [bool]$isDriverUpgradeRaw

$minFreePct = 10
$rawMinFreePct = Get-CrbPsProp -Object $argsObj -Name 'minFreePct' -Default $null
if ($null -ne $rawMinFreePct -and -not ($rawMinFreePct -is [bool])) {
    $parsedMinFree = 0
    if ([int]::TryParse([string]$rawMinFreePct, [ref]$parsedMinFree) -and $parsedMinFree -ge 5 -and $parsedMinFree -le 20) {
        $minFreePct = $parsedMinFree
    }
}

$rootSubfolder = ([string](Get-CrbPsProp -Object $argsObj -Name 'rootSubfolder' -Default '')).Trim().Replace('/', '\').Trim('\')
$tempRelArg = ([string](Get-CrbPsProp -Object $argsObj -Name 'tempRelPath' -Default '')).Trim().Replace('/', '\').Trim('\')
$tempRelNorm = if (-not [string]::IsNullOrWhiteSpace($tempRelArg)) {
    $tempRelArg
} elseif (-not [string]::IsNullOrWhiteSpace($rootSubfolder)) {
    "$rootSubfolder\temp"
} else {
    'temp'
}
$tempParent = if (-not [string]::IsNullOrWhiteSpace($tempRelNorm)) { [System.IO.Path]::GetDirectoryName($tempRelNorm) } else { '' }
$testsRelNorm = if (-not [string]::IsNullOrWhiteSpace($tempParent)) {
    "$tempParent\tests"
} elseif (-not [string]::IsNullOrWhiteSpace($rootSubfolder)) {
    "$rootSubfolder\tests"
} else {
    'tests'
}

# 1. Unified hasUserData & userDataBytes measurement
[int64]$userDataBytes = 0
[int64]$userFileCount = 0
if (-not [string]::IsNullOrWhiteSpace($currentDriveUpper)) {
    $curRoot = "${currentDriveUpper}:\"
    if ([System.IO.Directory]::Exists($curRoot)) {
        $rootAttr = [System.IO.File]::GetAttributes($curRoot)
        if (($rootAttr -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
            $stack = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
            $stack.Push((New-Object System.IO.DirectoryInfo($curRoot)))
            while ($stack.Count -gt 0) {
                $dirInfo = $stack.Pop()
                $entries = $null
                try {
                    $entries = $dirInfo.GetFileSystemInfos()
                }
                catch {
                    continue
                }
                foreach ($ent in $entries) {
                    if (($ent.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                        continue
                    }
                    $relPath = $ent.FullName.Substring($curRoot.Length).TrimStart('\')
                    if ($relPath.Equals('System Volume Information', [System.StringComparison]::OrdinalIgnoreCase) -or
                        $relPath.Equals('$RECYCLE.BIN', [System.StringComparison]::OrdinalIgnoreCase) -or
                        (-not [string]::IsNullOrEmpty($tempRelNorm) -and $relPath.Equals($tempRelNorm, [System.StringComparison]::OrdinalIgnoreCase)) -or
                        (-not [string]::IsNullOrEmpty($testsRelNorm) -and $relPath.Equals($testsRelNorm, [System.StringComparison]::OrdinalIgnoreCase))) {
                        continue
                    }
                    if ($ent -is [System.IO.DirectoryInfo]) {
                        $stack.Push($ent)
                    }
                    elseif ($ent -is [System.IO.FileInfo]) {
                        $userFileCount++
                        $userDataBytes += [int64]$ent.Length
                    }
                }
            }
        }
    }
}

$hasUserData = ($userFileCount -gt 0)
[int64]$estimatedWriteMB = if ($hasUserData) { [int64][math]::Ceiling([double]$userDataBytes / 1MB) } else { 0L }
[int64]$neededBytes = if ($hasUserData) { [int64][math]::Ceiling([double]$userDataBytes * 1.25) + (512L * 1MB) } else { 0L }
[int64]$neededMB = [int64][math]::Ceiling([double]$neededBytes / 1MB)
[int64]$directMoveNeededMB = if (-not $dynamic) { [int64][math]::Max($neededMB, ([int64]$newSizeGB * 1024L) + 512L) } else { $neededMB }

# 2. Memory & Hyper-V Dynamic Memory probing
$ms = [CrbMigrationProbe]::GetMemStatus()
[int64]$freeCommitMB = [int64][math]::Floor([double]$ms.ullAvailPageFile / 1MB)
[int64]$totalPhysMB = [int64][math]::Floor([double]$ms.ullTotalPhys / 1MB)

$vmDynamicMemoryEnabled = $false
try {
    $regVal = [Microsoft.Win32.Registry]::GetValue(
        'HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Virtual Machine\Guest\Parameters',
        'VirtualMachineDynamicMemoryBalancingEnabled',
        $null
    )
    $vmDynamicMemoryEnabled = ($null -ne $regVal -and ([int]$regVal -eq 1))
}
catch {
    $vmDynamicMemoryEnabled = $false
}

[int64]$maxMemoryMB = 0L
if ($vmDynamicMemoryEnabled) {
    try {
        $hvCounter = Get-CimInstance -ClassName 'Win32_PerfRawData_Counters_HyperVDynamicMemoryIntegrationService' -ErrorAction SilentlyContinue
        if ($null -ne $hvCounter -and $null -ne $hvCounter.MaximumMemoryMbytes) {
            $maxMemoryMB = [int64]$hvCounter.MaximumMemoryMbytes
        }
    }
    catch {
        $maxMemoryMB = 0L
    }
}

[int64]$potentialHeadroomMB = if ($vmDynamicMemoryEnabled -and $maxMemoryMB -gt 0) {
    $freeCommitMB + [int64][math]::Max(0L, $maxMemoryMB - $totalPhysMB - 256L)
} else {
    $freeCommitMB
}

# 3. Spare tempRamDriveLetter scan (Z down to A)
$occupied = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
[void]$occupied.Add('C')
if (-not [string]::IsNullOrWhiteSpace($currentDriveUpper)) { [void]$occupied.Add($currentDriveUpper) }
if (-not [string]::IsNullOrWhiteSpace($targetDriveUpper)) { [void]$occupied.Add($targetDriveUpper) }

foreach ($ld in [System.Environment]::GetLogicalDrives()) {
    if ($ld -match '^([A-Za-z]):') { [void]$occupied.Add($Matches[1].ToUpperInvariant()) }
}
try {
    $netKey = Get-ChildItem 'HKCU:\Network' -ErrorAction SilentlyContinue
    foreach ($nk in @($netKey)) {
        $nName = [string]$nk.PSChildName
        if ($nName -match '^([A-Za-z])$') { [void]$occupied.Add($Matches[1].ToUpperInvariant()) }
    }
} catch {}
try {
    $aimProps = Get-ItemProperty 'HKLM:\SOFTWARE\AIM-tk' -ErrorAction SilentlyContinue
    if ($null -ne $aimProps) {
        $wdProp = $aimProps.PSObject.Properties['WantedDrive']
        if ($null -ne $wdProp -and $null -ne $wdProp.Value) {
            $wdInt = 0
            if ([int]::TryParse([string]$wdProp.Value, [ref]$wdInt) -and $wdInt -ge 65 -and $wdInt -le 90) {
                [void]$occupied.Add(([string][char]$wdInt).ToUpperInvariant())
            }
        }
        $rdProp = $aimProps.PSObject.Properties['RDMountPoint']
        if ($null -ne $rdProp -and $null -ne $rdProp.Value -and ([string]$rdProp.Value -match '^([A-Za-z]):')) {
            [void]$occupied.Add($Matches[1].ToUpperInvariant())
        }
        foreach ($prop in $aimProps.PSObject.Properties) {
            if ($prop.Name -match '^([A-Za-z])_(?:WantedDrive|DriveSize)$') {
                [void]$occupied.Add($Matches[1].ToUpperInvariant())
            }
        }
    }
} catch {}
$dosSb = New-Object System.Text.StringBuilder 512
foreach ($ch in ([char[]]'ABCDEFGHIJKLMNOPQRSTUVWXYZ')) {
    if ([CrbMigrationProbe]::QueryDosDeviceW(($ch + ':'), $dosSb, 512) -gt 0) {
        [void]$occupied.Add(([string]$ch).ToUpperInvariant())
    }
}

$tempRamDriveLetter = $null
foreach ($ch in ([char[]]'ZYXWVUTSRQPONMLKJIHGFEDCBA')) {
    $candLtr = [string]$ch
    if (-not $occupied.Contains($candLtr)) {
        $tempRamDriveLetter = $candLtr
        break
    }
}

# 4. Eligibility calculations
$maxStaticSizeGB = 0
[void][int]::TryParse([string](Get-CrbPsProp -Object $argsObj -Name 'maxStaticSizeGB' -Default 0), [ref]$maxStaticSizeGB)
if ($maxStaticSizeGB -le 0) {
    try {
        $osCim = Get-CimInstance -ClassName 'Win32_OperatingSystem' -ErrorAction SilentlyContinue
        $freeVirtGB = if ($osCim -and $osCim.FreeVirtualMemory) { [math]::Floor(([int64]$osCim.FreeVirtualMemory * 1024) / 1GB) } else { [math]::Floor($freeCommitMB / 1024.0) }
        $maxStaticSizeGB = [math]::Max(1, [int][math]::Floor($freeVirtGB * 0.75))
    }
    catch {
        $maxStaticSizeGB = [math]::Max(1, [int][math]::Floor(($freeCommitMB / 1024.0) * 0.75))
    }
}

$fitsStaticCap = $dynamic -or ($newSizeGB -le $maxStaticSizeGB)
$usableFraction = (100.0 - [double]$minFreePct) / 100.0
$fitsTargetHeadroom = (-not $hasUserData) -or ([double]$userDataBytes -le ([double]$newSizeGB * 1073741824.0 * $usableFraction))
$fitsInNewSize = $fitsStaticCap -and $fitsTargetHeadroom

$inRamReason = ''
if ($isDriverUpgrade) {
    $inRamEligible = $false
    $inRamReason = 'Data migration is not offered for AIM Toolkit driver upgrades.'
}
elseif (-not $fitsStaticCap) {
    $inRamEligible = $false
    $inRamReason = "Static target size (${newSizeGB} GB) exceeds safe static capacity (${maxStaticSizeGB} GB)."
}
elseif (-not $fitsTargetHeadroom) {
    $inRamEligible = $false
    $inRamReason = "User data (${estimatedWriteMB} MiB) exceeds target volume capacity with ${minFreePct}% free headroom (${newSizeGB} GB)."
}
elseif (-not $hasUserData) {
    $inRamEligible = $true
}
elseif ($null -eq $tempRamDriveLetter) {
    $inRamEligible = $false
    $inRamReason = 'No spare drive letter is available for a temporary RAMDisk.'
}
elseif ($potentialHeadroomMB -lt $neededMB) {
    $inRamEligible = $false
    $inRamReason = "Insufficient memory headroom (${potentialHeadroomMB} MiB available, ${neededMB} MiB needed)."
}
else {
    $inRamEligible = $true
}

$directMoveEligible = if (-not $hasUserData) {
    $dynamic -or ($potentialHeadroomMB -ge $directMoveNeededMB)
} else {
    (-not [string]::IsNullOrWhiteSpace($targetDriveUpper)) -and ($potentialHeadroomMB -ge $directMoveNeededMB)
}

$warmupCheckMB = if (-not [string]::IsNullOrWhiteSpace($targetDriveUpper) -and ($targetDriveUpper -ne $currentDriveUpper)) {
    $directMoveNeededMB
} else {
    $neededMB
}
$needsVmWarmup = [bool]($vmDynamicMemoryEnabled -and ($warmupCheckMB -gt 0) -and ($freeCommitMB -lt $warmupCheckMB))

# 5. On-Disk Staging Candidate Selection
$currentRamVolumeGuid = $null
if (-not [string]::IsNullOrWhiteSpace($currentDriveUpper) -and [System.IO.Directory]::Exists("${currentDriveUpper}:\")) {
    $volSb = New-Object System.Text.StringBuilder 128
    if ([CrbMigrationProbe]::GetVolumeNameForVolumeMountPointW("${currentDriveUpper}:\", $volSb, [uint32]$volSb.Capacity)) {
        $currentRamVolumeGuid = $volSb.ToString().TrimEnd('\').ToLowerInvariant()
    }
}

$volumesByGuid = @{}
$volumesByDrive = @{}
try {
    foreach ($v in @(Get-CimInstance -ClassName 'Win32_Volume' -ErrorAction SilentlyContinue)) {
        if ($v.DeviceID -match '^(\\\\\?\\Volume\{[0-9a-fA-F-]+\})') {
            $volumesByGuid[$Matches[1].ToLowerInvariant()] = $v
        }
        if (-not [string]::IsNullOrWhiteSpace($v.DriveLetter)) {
            $volumesByDrive[$v.DriveLetter.TrimEnd('\').ToUpperInvariant()] = $v
        }
    }
} catch {}

$disksByNum = @{}
$diskPropsByGuid = @{}
$diskPropsByDrive = @{}
try {
    foreach ($d in @(Get-CimInstance -Namespace 'root\Microsoft\Windows\Storage' -ClassName 'MSFT_Disk' -ErrorAction SilentlyContinue)) {
        $disksByNum[[int]$d.Number] = $d
    }
    foreach ($p in @(Get-CimInstance -Namespace 'root\Microsoft\Windows\Storage' -ClassName 'MSFT_Partition' -ErrorAction SilentlyContinue)) {
        $dObj = if ($disksByNum.ContainsKey([int]$p.DiskNumber)) { $disksByNum[[int]$p.DiskNumber] } else { $null }
        if ($null -eq $dObj) { continue }
        $desc = (@($dObj.FriendlyName, $dObj.Model, $dObj.Manufacturer) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join ' '
        if ($p.DriveLetter -and [char]$p.DriveLetter -match '[A-Za-z]') {
            $dlKey = ([string][char]$p.DriveLetter).ToUpperInvariant() + ':'
            $diskPropsByDrive[$dlKey] = $desc
        }
        foreach ($ap in @($p.AccessPaths)) {
            if ([string]$ap -match '^(\\\\\?\\Volume\{[0-9a-fA-F-]+\})') {
                $diskPropsByGuid[$Matches[1].ToLowerInvariant()] = $desc
            }
        }
    }
} catch {}

$candidates = New-Object 'System.Collections.Generic.List[string]'
$progData = if (-not [string]::IsNullOrWhiteSpace($env:ProgramData)) {
    $env:ProgramData
}
elseif (-not [string]::IsNullOrWhiteSpace($env:SystemDrive)) {
    ($env:SystemDrive.TrimEnd('\')) + '\ProgramData'
}
else {
    [System.Environment]::GetFolderPath('CommonApplicationData')
}
if (-not [string]::IsNullOrWhiteSpace($progData)) {
    $candidates.Add([System.IO.Path]::Combine($progData, 'CachedRamBuild\staging'))
}

$onDisk = [ordered]@{
    eligible         = $false
    stagingBase      = $null
    stagingDrive     = $null
    freeBytes        = 0
    estimatedWriteMB = $estimatedWriteMB
    reason           = ''
}
$rejectReasons = New-Object 'System.Collections.Generic.List[string]'

if ($isDriverUpgrade) {
    $rejectReasons.Add('Data migration is not offered for AIM Toolkit driver upgrades.')
}
elseif (-not $fitsStaticCap) {
    $rejectReasons.Add("Static target size (${newSizeGB} GB) exceeds safe static capacity (${maxStaticSizeGB} GB).")
}
elseif (-not $fitsTargetHeadroom) {
    $rejectReasons.Add("User data (${estimatedWriteMB} MiB) exceeds target volume capacity with ${minFreePct}% free headroom (${newSizeGB} GB).")
}
else {
foreach ($cand in $candidates) {
    if ([string]::IsNullOrWhiteSpace($cand) -or ($cand -notmatch '^[A-Za-z]:\\')) {
        $rejectReasons.Add("Invalid candidate path '$cand'")
        continue
    }

    # Find deepest existing ancestor
    $ancestor = $cand
    while (-not [string]::IsNullOrWhiteSpace($ancestor) -and (-not [System.IO.Directory]::Exists($ancestor))) {
        $parent = [System.IO.Path]::GetDirectoryName($ancestor)
        if ($parent -eq $ancestor) { $ancestor = ''; break }
        $ancestor = $parent
    }
    if ([string]::IsNullOrWhiteSpace($ancestor)) {
        $rejectReasons.Add("No existing ancestor for '$cand'")
        continue
    }

    # Check DriveInfo on ancestor root
    $rootDrive = [System.IO.Path]::GetPathRoot($ancestor)
    if (-not [string]::IsNullOrWhiteSpace($rootDrive)) {
        try {
            $di = New-Object System.IO.DriveInfo($rootDrive)
            if ($di.DriveType -in @([System.IO.DriveType]::Ram, [System.IO.DriveType]::Network, [System.IO.DriveType]::CDRom, [System.IO.DriveType]::Unknown, [System.IO.DriveType]::NoRootDirectory)) {
                $rejectReasons.Add("'$cand' backing DriveType is '$($di.DriveType)'")
                continue
            }
        }
        catch {}
    }

    $finalPath = [CrbMigrationProbe]::GetFinalVolumeGuidPath($ancestor)
    if ([string]::IsNullOrWhiteSpace($finalPath)) {
        $rejectReasons.Add("Unable to resolve volume GUID for '$cand'")
        continue
    }
    if ($finalPath -notmatch '^(\\\\\?\\Volume\{[0-9a-fA-F-]+\})') {
        $rejectReasons.Add("Non-local volume path '$finalPath' for '$cand'")
        continue
    }
    $candVolGuid = $Matches[1].ToLowerInvariant()

    if ($null -ne $currentRamVolumeGuid -and $candVolGuid -eq $currentRamVolumeGuid) {
        $rejectReasons.Add("'$cand' resides on the active RAMDisk volume")
        continue
    }

    $driveKey = if ($rootDrive -match '^([A-Za-z]):') { $Matches[1].ToUpperInvariant() + ':' } else { '' }
    $volObj = if ($volumesByGuid.ContainsKey($candVolGuid)) { $volumesByGuid[$candVolGuid] } elseif ($driveKey -and $volumesByDrive.ContainsKey($driveKey)) { $volumesByDrive[$driveKey] } else { $null }
    if ($null -ne $volObj) {
        if ([int]$volObj.DriveType -eq 6 -or [int]$volObj.DriveType -eq 4 -or [int]$volObj.DriveType -eq 5) {
            $rejectReasons.Add("'$cand' Win32_Volume DriveType=$($volObj.DriveType) is not persistent local storage")
            continue
        }
    }

    $diskDesc = if ($diskPropsByGuid.ContainsKey($candVolGuid)) { $diskPropsByGuid[$candVolGuid] } elseif ($driveKey -and $diskPropsByDrive.ContainsKey($driveKey)) { $diskPropsByDrive[$driveKey] } else { '' }
    if ($diskDesc -match '(?i)Arsenal|ImDisk|RAMDisk') {
        $rejectReasons.Add("'$cand' resides on virtual RAM disk '$diskDesc'")
        continue
    }

    [uint64]$freeAvail = 0
    [uint64]$totalB = 0
    [uint64]$totalFreeB = 0
    if (-not [CrbMigrationProbe]::GetDiskFreeSpaceExW($ancestor, [ref]$freeAvail, [ref]$totalB, [ref]$totalFreeB)) {
        $rejectReasons.Add("Unable to query free space for '$cand'")
        continue
    }

    if ([int64]$freeAvail -lt $neededBytes) {
        $freeMb = [math]::Floor([double]$freeAvail / 1MB)
        $rejectReasons.Add("'$cand' has ${freeMb} MiB free (< ${neededMB} MiB needed)")
        continue
    }

    $onDisk.eligible = $true
    $onDisk.stagingBase = $cand
    $onDisk.stagingDrive = if ($rootDrive) { $rootDrive.ToUpperInvariant() } else { '' }
    $onDisk.freeBytes = [int64]$freeAvail
    $onDisk.reason = ''
    break
}
}

if (-not $onDisk.eligible) {
    $onDisk.reason = if ($rejectReasons.Count -gt 0) { $rejectReasons -join '; ' } else { 'No eligible persistent staging directory found.' }
}

[ordered]@{
    userDataBytes          = $userDataBytes
    hasUserData            = $hasUserData
    neededMB               = $neededMB
    directMoveNeededMB     = $directMoveNeededMB
    estimatedWriteMB       = $estimatedWriteMB
    freeCommitMB           = $freeCommitMB
    totalPhysMB            = $totalPhysMB
    vmDynamicMemoryEnabled = $vmDynamicMemoryEnabled
    maxMemoryMB            = $maxMemoryMB
    potentialHeadroomMB    = $potentialHeadroomMB
    tempRamDriveLetter     = $tempRamDriveLetter
    minFreePct             = $minFreePct
    fitsStaticCap          = $fitsStaticCap
    fitsTargetHeadroom     = $fitsTargetHeadroom
    fitsInNewSize          = $fitsInNewSize
    inRamEligible          = $inRamEligible
    inRamReason            = $inRamReason
    needsVmWarmup          = $needsVmWarmup
    directMoveEligible     = $directMoveEligible
    onDisk                 = $onDisk
} | ConvertTo-Json -Depth 5 -Compress
exit 0
