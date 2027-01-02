#Requires -Version 5.1
<#
.SYNOPSIS
    Dual-mode AIM Toolkit discovery, registry/CIM/process enumeration, PFRO reboot
    detection, Defender availability, free drive-letter probing, and memory sizing.
    Depends ONLY on AimReadOnlyCommon.ps1. Zero High-IL dependencies.
#>

function Initialize-DosDeviceQueryType {
    [CmdletBinding()]
    param()

    if (-not ('CrbProvDosDeviceQuery' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class CrbProvDosDeviceQuery {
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

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern uint QueryDosDeviceW(string lpDeviceName, char[] lpTargetPath, uint ucchMax);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool GlobalMemoryStatusEx(ref MEMORYSTATUSEX lpBuffer);

    public static MEMORYSTATUSEX GetMemoryStatus() {
        MEMORYSTATUSEX mem = new MEMORYSTATUSEX();
        mem.dwLength = (uint)Marshal.SizeOf(typeof(MEMORYSTATUSEX));
        if (!GlobalMemoryStatusEx(ref mem)) {
            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        }
        return mem;
    }
}
'@ -ErrorAction Stop
    }
}

# ==============================================================================
# RamDyn.exe Detection, Multi-Disk Safety Guard & Reboot Detection Helpers
# ==============================================================================

function Get-CommandLineArgumentsSegment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$CommandLine
    )

    if ([string]::IsNullOrWhiteSpace($CommandLine)) {
        return ''
    }

    $trimmed = $CommandLine.TrimStart()
    $m = [regex]::Match($trimmed, '\A(?:"([^"]*)"|(\S+))(?:\s+(.*))?\z')
    if (-not $m.Success) {
        return $trimmed
    }

    $firstToken = if ($m.Groups[1].Success) { $m.Groups[1].Value } else { $m.Groups[2].Value }
    if ($firstToken -match '\A[A-Za-z]:\\?\z') {
        return $trimmed
    }

    if ($m.Groups[3].Success) {
        return $m.Groups[3].Value.TrimStart()
    }
    return ''
}

function Test-CommandLineMatchesDrive {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$CommandLine,

        [Parameter(Mandatory = $true)]
        [string]$DriveLetter
    )

    $argsSegment = Get-CommandLineArgumentsSegment -CommandLine $CommandLine
    if ([string]::IsNullOrWhiteSpace($argsSegment)) {
        return $false
    }
    $upper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    return [regex]::IsMatch($argsSegment, "(?i)(?:^|\s|`")${upper}:(?:\\|`"|\s|$)")
}

function Get-TargetRamDynProcessIds {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DriveLetter
    )

    $upper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    $pids = New-Object System.Collections.Generic.List[int]

    $procs = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='RamDyn.exe'" -ErrorAction SilentlyContinue)
    foreach ($p in $procs) {
        if ($null -ne $p -and $null -ne $p.CommandLine) {
            if (Test-CommandLineMatchesDrive -CommandLine ([string]$p.CommandLine) -DriveLetter $upper) {
                $pids.Add([int]$p.ProcessId)
            }
        }
    }

    return @($pids.ToArray())
}

function Read-AimRegistrySnapshot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$RegistrySubKey = $script:AimRegSubKey
    )

    $snapshot = @{}
    Invoke-WithRegistry64Key -RegistryHive $RegistryHive -SubKey $RegistrySubKey -Callback {
        param($baseKey, $aimKey)
        if ($null -eq $aimKey) { return }
        foreach ($vn in @($aimKey.GetValueNames())) {
            $snapshot[$vn] = $aimKey.GetValue($vn, $null)
        }
    } | Out-Null
    return $snapshot
}

function Resolve-AimUnprefixedDriveLetter {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [hashtable]$Snapshot,

        [Parameter(Mandatory = $false)]
        [switch]$AllowRdMountPointFallback
    )

    if ($Snapshot.ContainsKey('WantedDrive') -and $null -ne $Snapshot['WantedDrive']) {
        $code = 0
        if ([int]::TryParse([string]$Snapshot['WantedDrive'], [ref]$code) -and $code -ge 65 -and $code -le 90) {
            return [pscustomobject]@{
                DriveLetter = ([char]$code).ToString().ToUpperInvariant()
                WantedCode  = $code
            }
        }
    }
    if ($AllowRdMountPointFallback -and $Snapshot.ContainsKey('RDMountPoint') -and $Snapshot['RDMountPoint']) {
        if ([string]$Snapshot['RDMountPoint'] -match '^([A-Za-z]):') {
            return [pscustomobject]@{
                DriveLetter = $Matches[1].ToUpperInvariant()
                WantedCode  = $null
            }
        }
    }
    return $null
}

function Get-AimRegistryDisks {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$ExcludeDriveUpper = '',

        [Parameter(Mandatory = $false)]
        [hashtable]$RegistrySnapshot = $null
    )

    $findings = New-Object System.Collections.Generic.List[pscustomobject]

    if ($null -eq $RegistrySnapshot) {
        $RegistrySnapshot = Read-AimRegistrySnapshot
    }

    foreach ($k in $RegistrySnapshot.Keys) {
        $kStr = [string]$k
        if ($kStr -match '\A([A-Za-z])_WantedDrive\z') {
            $regLetter = $matches[1].ToUpperInvariant()
            if ($regLetter -ne $ExcludeDriveUpper) {
                $findings.Add([pscustomobject]@{
                    Source      = 'RegistryPrefixed'
                    DriveLetter = $regLetter
                    Detail      = "${kStr}=$($RegistrySnapshot[$k])"
                })
            }
        }
    }

    $unpref = Resolve-AimUnprefixedDriveLetter -Snapshot $RegistrySnapshot
    if ($null -ne $unpref -and $unpref.DriveLetter -ne $ExcludeDriveUpper) {
        $findings.Add([pscustomobject]@{
            Source      = 'RegistryUnprefixed'
            DriveLetter = $unpref.DriveLetter
            Detail      = "WantedDrive=$($unpref.WantedCode) ($($unpref.DriveLetter))"
        })
    }

    return @($findings.ToArray())
}

function Get-AimLlFullListOutput {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$AimLlPath
    )

    if ([string]::IsNullOrWhiteSpace($AimLlPath) -or (-not [System.IO.File]::Exists($AimLlPath))) {
        return ''
    }

    $res = Invoke-NativeProcess -FilePath $AimLlPath -Arguments @('-l') -TimeoutMs 15000
    $summary = ($res.StdOut + "`n" + $res.StdErr).Trim()
    if ([string]::IsNullOrWhiteSpace($summary)) {
        return ''
    }

    # Bare `aim_ll.exe -l` prints only device numbers ("Device number 000000") and total count.
    # Query each device with `-l -u <hex>` to retrieve mount points ("Mounted at R:\").
    $devNums = New-Object System.Collections.Generic.List[string]
    $seenDevs = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($m in [regex]::Matches($summary, '(?im)^\s*Device\s+number\s+([0-9a-f]{1,8})\b')) {
        $dn = $m.Groups[1].Value
        if ($seenDevs.Add($dn)) {
            $devNums.Add($dn)
        }
    }

    if ($devNums.Count -eq 0) {
        return $summary
    }

    $sb = New-Object System.Text.StringBuilder
    foreach ($dn in $devNums) {
        $detailRes = Invoke-NativeProcess -FilePath $AimLlPath -Arguments @('-l', '-u', $dn) -TimeoutMs 15000
        $detailTxt = ($detailRes.StdOut + "`n" + $detailRes.StdErr).Trim()
        [void]$sb.AppendLine("Device number ${dn}")
        if (-not [string]::IsNullOrWhiteSpace($detailTxt)) {
            [void]$sb.AppendLine($detailTxt)
        }
    }
    foreach ($sLine in ($summary -split "\r?\n")) {
        if (-not [string]::IsNullOrWhiteSpace($sLine) -and ($sLine -notmatch '^\s*Device\s+number\s+')) {
            [void]$sb.AppendLine($sLine.Trim())
        }
    }
    return $sb.ToString()
}

function Get-AimListDisks {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$ExcludeDriveUpper = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$AimListOutput = $null
    )

    $findings = New-Object System.Collections.Generic.List[pscustomobject]

    if (-not $PSBoundParameters.ContainsKey('AimListOutput')) {
        $aimLl = [System.IO.Path]::Combine($script:DefaultAimInstallDir, 'aim_ll.exe')
        if ([System.IO.File]::Exists($aimLl)) {
            $AimListOutput = Get-AimLlFullListOutput -AimLlPath $aimLl
        }
        else {
            $AimListOutput = ''
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($AimListOutput)) {
        $mountedMatches = [regex]::Matches($AimListOutput, '(?im)Mounted at\s+([A-Za-z]):\\?')
        $foundLetters = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($m in $mountedMatches) {
            $ml = $m.Groups[1].Value.ToUpperInvariant()
            [void]$foundLetters.Add($ml)
            if ($ml -ne $ExcludeDriveUpper) {
                $findings.Add([pscustomobject]@{
                    Source      = 'AimLlMounted'
                    DriveLetter = $ml
                    Detail      = "aim_ll -l Mounted at ${ml}:\"
                })
            }
        }

        # Also catch drive-letterless or mountpoint AIM devices if ExcludeDriveUpper wasn't the only device
        $devCountMatch = [regex]::Match($AimListOutput, '(?im)^\s*(\d+)\s+devices?\s+found\.')
        if ($devCountMatch.Success) {
            $devCount = [int]$devCountMatch.Groups[1].Value
            if ($devCount -gt 0 -and $foundLetters.Count -eq 0) {
                $findings.Add([pscustomobject]@{
                    Source      = 'AimLlDevice'
                    DriveLetter = ''
                    Detail      = "aim_ll -l reports $devCount active device(s)"
                })
            }
            elseif ($devCount -gt 1 -and (-not [string]::IsNullOrEmpty($ExcludeDriveUpper)) -and $foundLetters.Contains($ExcludeDriveUpper) -and $foundLetters.Count -eq 1) {
                $findings.Add([pscustomobject]@{
                    Source      = 'AimLlDevice'
                    DriveLetter = ''
                    Detail      = "aim_ll -l reports $devCount active devices"
                })
            }
        }
    }

    return @($findings.ToArray())
}

function Get-CimArsenalVirtualDiskRecords {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [switch]$IncludeModelMatch
    )

    $records = New-Object System.Collections.Generic.List[pscustomobject]
    $drives = @(Get-CimInstance -ClassName Win32_DiskDrive -ErrorAction SilentlyContinue | Where-Object {
        ($null -ne $_.PNPDeviceID -and $_.PNPDeviceID -match '(?i)VEN_ARSENAL.*PROD_VIRTUAL') -or
        ($IncludeModelMatch -and $null -ne $_.Model -and $_.Model -match '(?i)Arsenal.*Virtual')
    })
    foreach ($d in $drives) {
        $logicalDisks = New-Object System.Collections.Generic.List[pscustomobject]
        $letters = New-Object System.Collections.Generic.List[string]
        try {
            $parts = @(Get-CimAssociatedInstance -InputObject $d -ResultClassName Win32_DiskPartition -ErrorAction SilentlyContinue)
            foreach ($pt in $parts) {
                $lds = @(Get-CimAssociatedInstance -InputObject $pt -ResultClassName Win32_LogicalDisk -ErrorAction SilentlyContinue)
                foreach ($ld in $lds) {
                    if ($null -ne $ld.DeviceID -and $ld.DeviceID -match '\A([A-Za-z]):\z') {
                        $ltr = $matches[1].ToUpperInvariant()
                        $letters.Add($ltr)
                        $logicalDisks.Add([pscustomobject]@{
                            DriveLetter = $ltr
                            VolumeName  = [string]$ld.VolumeName
                            TotalBytes  = [int64]$ld.Size
                            FreeBytes   = [int64]$ld.FreeSpace
                            FileSystem  = [string]$ld.FileSystem
                        })
                    }
                }
            }
        }
        catch {}
        $records.Add([pscustomobject]@{
            DeviceID      = [string]$d.DeviceID
            PNPDeviceID   = [string]$d.PNPDeviceID
            DiskSizeBytes = [int64]$d.Size
            Model         = [string]$d.Model
            DriveLetters  = @($letters.ToArray())
            LogicalDisks  = @($logicalDisks.ToArray())
        })
    }
    return @($records.ToArray())
}

function Get-CimAimDisks {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$ExcludeDriveUpper = '',

        [Parameter(Mandatory = $false)]
        [object[]]$CimVirtualDisks = $null
    )

    $findings = New-Object System.Collections.Generic.List[pscustomobject]

    if ($null -eq $CimVirtualDisks) {
        $CimVirtualDisks = @(Get-CimArsenalVirtualDiskRecords -IncludeModelMatch)
    }

    foreach ($vd in @($CimVirtualDisks)) {
        if ($null -eq $vd) { continue }
        $vdLetters = @()
        if ($null -ne $vd.PSObject.Properties['DriveLetters'] -and $null -ne $vd.DriveLetters) {
            $vdLetters = @($vd.DriveLetters)
        }
        if ($vdLetters.Count -eq 0) {
            $findings.Add([pscustomobject]@{
                Source      = 'CimDiskDrive'
                DriveLetter = ''
                Detail      = "Active Arsenal virtual disk $($vd.DeviceID) ($($vd.PNPDeviceID))"
            })
        }
        else {
            foreach ($vl in $vdLetters) {
                $vlUpper = ([string]$vl).TrimEnd(':').ToUpperInvariant()
                if ($vlUpper -ne $ExcludeDriveUpper) {
                    $findings.Add([pscustomobject]@{
                        Source      = 'CimDiskDrive'
                        DriveLetter = $vlUpper
                        Detail      = "Arsenal virtual disk $($vd.DeviceID) at ${vlUpper}:"
                    })
                }
            }
        }
    }

    return @($findings.ToArray())
}

function Get-RamDynProcessDisks {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$ExcludeDriveUpper = '',

        [Parameter(Mandatory = $false)]
        [string[]]$RamDynCommandLines = $null
    )

    $findings = New-Object System.Collections.Generic.List[pscustomobject]

    if ($null -eq $RamDynCommandLines) {
        $cmdList = New-Object System.Collections.Generic.List[string]
        $procs = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='RamDyn.exe'" -ErrorAction SilentlyContinue)
        foreach ($p in $procs) {
            if ($null -ne $p -and $null -ne $p.CommandLine) {
                $cmdList.Add([string]$p.CommandLine)
            }
        }
        $RamDynCommandLines = @($cmdList.ToArray())
    }

    foreach ($cmd in @($RamDynCommandLines)) {
        if ([string]::IsNullOrWhiteSpace($cmd)) { continue }
        $argsSegment = Get-CommandLineArgumentsSegment -CommandLine $cmd
        $driveMatches = [regex]::Matches($argsSegment, '(?i)(?:^|\s|")([A-Za-z]):(?:\\|"|\s|$)')
        if ($driveMatches.Count -gt 0) {
            $matchedLetters = New-Object System.Collections.Generic.List[string]
            foreach ($dm in $driveMatches) {
                $matchedLetters.Add($dm.Groups[1].Value.ToUpperInvariant())
            }
            if ($matchedLetters -contains $ExcludeDriveUpper) {
                continue
            }
            $bareMatch = [regex]::Match($argsSegment, '(?i)(?:^|\s|")([A-Za-z]):\\?(?:"|\s|$)')
            $procLetter = if ($bareMatch.Success) { $bareMatch.Groups[1].Value.ToUpperInvariant() } else { $matchedLetters[0] }
            $findings.Add([pscustomobject]@{
                Source      = 'RamDynProcess'
                DriveLetter = $procLetter
                Detail      = "RamDyn.exe active for ${procLetter}:"
            })
        }
        else {
            $findings.Add([pscustomobject]@{
                Source      = 'RamDynProcess'
                DriveLetter = ''
                Detail      = "RamDyn.exe active: $cmd"
            })
        }
    }

    return @($findings.ToArray())
}

function Get-OtherAimDisks {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$ExcludeDriveLetter = '',

        [Parameter(Mandatory = $false)]
        [hashtable]$RegistrySnapshot = $null,

        [Parameter(Mandatory = $false)]
        [string]$AimListOutput = $null,

        [Parameter(Mandatory = $false)]
        [object[]]$CimVirtualDisks = $null,

        [Parameter(Mandatory = $false)]
        [string[]]$RamDynCommandLines = $null
    )

    $excludeUpper = ''
    if (-not [string]::IsNullOrWhiteSpace($ExcludeDriveLetter)) {
        $excludeUpper = Assert-ValidDriveLetter -Letter $ExcludeDriveLetter -ParameterName 'ExcludeDriveLetter'
    }

    $findings = New-Object System.Collections.Generic.List[pscustomobject]
    $seenKeys = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    $candidates = New-Object System.Collections.Generic.List[pscustomobject]
    $regParams = @{ ExcludeDriveUpper = $excludeUpper }
    if ($PSBoundParameters.ContainsKey('RegistrySnapshot')) { $regParams['RegistrySnapshot'] = $RegistrySnapshot }
    foreach ($f in @(Get-AimRegistryDisks @regParams)) {
        $candidates.Add($f)
    }
    $listParams = @{ ExcludeDriveUpper = $excludeUpper }
    if ($PSBoundParameters.ContainsKey('AimListOutput')) { $listParams['AimListOutput'] = $AimListOutput }
    foreach ($f in @(Get-AimListDisks @listParams)) {
        $candidates.Add($f)
    }
    $cimParams = @{ ExcludeDriveUpper = $excludeUpper }
    if ($PSBoundParameters.ContainsKey('CimVirtualDisks')) { $cimParams['CimVirtualDisks'] = $CimVirtualDisks }
    foreach ($f in @(Get-CimAimDisks @cimParams)) {
        $candidates.Add($f)
    }
    $rdParams = @{ ExcludeDriveUpper = $excludeUpper }
    if ($PSBoundParameters.ContainsKey('RamDynCommandLines')) { $rdParams['RamDynCommandLines'] = $RamDynCommandLines }
    foreach ($f in @(Get-RamDynProcessDisks @rdParams)) {
        $candidates.Add($f)
    }

    foreach ($item in $candidates) {
        if ($null -eq $item) { continue }
        $key = "$($item.Source)|$($item.DriveLetter)|$($item.Detail)"
        if ($seenKeys.Add($key)) {
            $findings.Add($item)
        }
    }

    return @($findings.ToArray())
}

function Test-PfroHasAimRebootTrigger {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowNull()]
        [string[]]$PendingFileRenameOperations = @()
    )

    if ($null -eq $PendingFileRenameOperations -or $PendingFileRenameOperations.Count -eq 0) {
        return $false
    }

    $count = $PendingFileRenameOperations.Count
    for ($i = 0; $i -lt $count; $i += 2) {
        $src = [string]$PendingFileRenameOperations[$i]
        $hasDst = ($i + 1) -lt $count
        $dst = if ($hasDst) { [string]$PendingFileRenameOperations[$i + 1] } else { $null }

        if ($hasDst -and [string]::IsNullOrWhiteSpace($dst) -and (-not [string]::IsNullOrWhiteSpace($src)) -and
            ($src -match '(?i)^\*?\d*\\\?\?\\.*\\AIM Toolkit\\[^\\]+\.old$')) {
            continue
        }

        if ((-not [string]::IsNullOrWhiteSpace($src) -and ($src -match '(?i)(?:phdskmnt\.sys|phdskmnt|\\AIM Toolkit\\)')) -or
            ($hasDst -and (-not [string]::IsNullOrWhiteSpace($dst)) -and ($dst -match '(?i)(?:phdskmnt\.sys|phdskmnt|\\AIM Toolkit\\)'))) {
            return $true
        }
    }

    return $false
}

function Get-PendingFileRenameOperations {
    [CmdletBinding()]
    param()

    $rawPfro = Invoke-WithRegistry64Key -RegistryHive LocalMachine -SubKey $script:SessionManagerSubKey -Callback {
        param($baseKey, $smKey)
        if ($null -ne $smKey) {
            return $smKey.GetValue('PendingFileRenameOperations', $null)
        }
        return $null
    }
    if ($null -ne $rawPfro) {
        return @($rawPfro | ForEach-Object { [string]$_ })
    }
    return @()
}

function Test-AimRebootRequired {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [switch]$MountSucceeded,

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [string[]]$PendingFileRenameOperations = $null,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$PhdskmntStatus = $null,

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [int[]]$PhdskmntPnpErrorCodes = $null
    )

    # 1. Check PendingFileRenameOperations strictly for AIM/phdskmnt-specific entries
    if ($null -eq $PendingFileRenameOperations) {
        $PendingFileRenameOperations = Get-PendingFileRenameOperations
    }

    if (Test-PfroHasAimRebootTrigger -PendingFileRenameOperations $PendingFileRenameOperations) {
        return $true
    }

    # 2. If mount already succeeded and no phdskmnt replacement is pending, no reboot needed
    if ($MountSucceeded) {
        return $false
    }

    # 3. Mount failed: check if phdskmnt driver is not running or PnP reports ConfigManagerErrorCode=14 (CM_PROB_NEED_RESTART)
    if (-not $PSBoundParameters.ContainsKey('PhdskmntStatus')) {
        $drvSvc = Get-Service -Name 'phdskmnt' -ErrorAction SilentlyContinue
        $PhdskmntStatus = if ($null -ne $drvSvc) { [string]$drvSvc.Status } else { 'Missing' }
    }

    if ($PhdskmntStatus -ne 'Running') {
        return $true
    }

    if ($null -eq $PhdskmntPnpErrorCodes) {
        $codes = New-Object System.Collections.Generic.List[int]
        $pnpDevs = @(Get-CimInstance -ClassName Win32_PnPEntity -Filter "Service='phdskmnt'" -ErrorAction SilentlyContinue)
        foreach ($dev in $pnpDevs) {
            if ($null -ne $dev -and $null -ne $dev.ConfigManagerErrorCode) {
                $codes.Add([int]$dev.ConfigManagerErrorCode)
            }
        }
        $PhdskmntPnpErrorCodes = @($codes.ToArray())
    }

    if (@($PhdskmntPnpErrorCodes) -contains 14) {
        return $true
    }

    return $false
}

function Test-DefenderAvailable {
    [CmdletBinding()]
    param()

    $wdSvc = Get-Service -Name 'WinDefend' -ErrorAction SilentlyContinue
    if ($null -eq $wdSvc) {
        return $false
    }
    $addCmd = Get-Command -Name 'Add-MpPreference' -ErrorAction SilentlyContinue
    $remCmd = Get-Command -Name 'Remove-MpPreference' -ErrorAction SilentlyContinue
    return (($null -ne $addCmd) -and ($null -ne $remCmd))
}

# ==============================================================================
# Read-Only Environment Discovery Helpers (Shared by Sidecar ps/detect-env.ps1)
# ==============================================================================

function ConvertTo-AimRegistryDiskRecord {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [hashtable]$Snapshot,

        [Parameter(Mandatory = $true)]
        [string]$DriveLetter,

        [Parameter(Mandatory = $false)]
        [string]$Prefix = '',

        [Parameter(Mandatory = $true)]
        [ValidateSet('unprefixed', 'prefixed')]
        [string]$Source,

        [Parameter(Mandatory = $false)]
        [switch]$DefaultMountedTrue
    )

    $getVal = {
        param([string]$Name, $Def)
        $fullName = "${Prefix}${Name}"
        if ($Snapshot.ContainsKey($fullName) -and $null -ne $Snapshot[$fullName]) { $Snapshot[$fullName] } else { $Def }
    }
    $rawSize = [int64](& $getVal 'DriveSize' 4)
    $unit = [int](& $getVal 'Unit' 2)
    $sizeGB = switch ($unit) {
        0 { [math]::Max(1, [int][math]::Round($rawSize / 1GB)) }
        1 { [math]::Max(1, [int][math]::Round($rawSize / 1024)) }
        2 { [int]$rawSize }
        default { 4 }
    }
    $mountedFlag = if ($DefaultMountedTrue) { $true } else { ([int](& $getVal 'RDMountCurrent' 0)) -ne 0 }
    return @{
        driveLetter  = $DriveLetter
        sizeGB       = $sizeGB
        dynamic      = ([int](& $getVal 'Dynamic' 1)) -ne 0
        blockSizeExp = [int](& $getVal 'BlockSize' 17)
        label        = [string](& $getVal 'Label' 'RAMBUILD')
        mountedFlag  = $mountedFlag
        source       = $Source
    }
}

function Get-CrbAimRegistryDiskMap {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$RegistrySubKey = $script:AimRegSubKey
    )

    $regDisks = @{}
    $usedAimLetters = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    $snapshot = Read-AimRegistrySnapshot -RegistryHive $RegistryHive -RegistrySubKey $RegistrySubKey

    if ($snapshot.Count -gt 0) {
        $unpref = Resolve-AimUnprefixedDriveLetter -Snapshot $snapshot -AllowRdMountPointFallback
        if ($null -ne $unpref) {
            [void]$usedAimLetters.Add($unpref.DriveLetter)
            $regDisks[$unpref.DriveLetter] = ConvertTo-AimRegistryDiskRecord -Snapshot $snapshot -DriveLetter $unpref.DriveLetter -Source 'unprefixed'
        }

        foreach ($propName in @($snapshot.Keys)) {
            if ([string]$propName -match '^([A-Za-z])_DriveSize$') {
                $ltr = $Matches[1].ToUpperInvariant()
                [void]$usedAimLetters.Add($ltr)
                $regDisks[$ltr] = ConvertTo-AimRegistryDiskRecord -Snapshot $snapshot -DriveLetter $ltr -Prefix "${ltr}_" -Source 'prefixed' -DefaultMountedTrue
            }
        }
    }

    return [pscustomobject]@{
        RegDisks    = $regDisks
        UsedLetters = $usedAimLetters
    }
}

function Get-CimMountedAimDiskMap {
    [CmdletBinding()]
    param()

    $mountedByLetter = @{}
    $usedLetters = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($dd in @(Get-CimArsenalVirtualDiskRecords)) {
        foreach ($ld in @($dd.LogicalDisks)) {
            $ltr = $ld.DriveLetter
            [void]$usedLetters.Add($ltr)
            $mountedByLetter[$ltr] = @{
                driveLetter   = $ltr
                volumeName    = $ld.VolumeName
                totalBytes    = $ld.TotalBytes
                freeBytes     = $ld.FreeBytes
                fileSystem    = $ld.FileSystem
                diskSizeBytes = $dd.DiskSizeBytes
                model         = $dd.Model
            }
        }
    }

    return [pscustomobject]@{
        MountedByLetter = $mountedByLetter
        UsedLetters     = $usedLetters
    }
}

function Test-CrbSteadyStateAclRuleSet {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$TargetPath,

        [Parameter(Mandatory = $true)]
        [ValidateSet('Root', 'SharedContainer', 'PrivateUserParent', 'SharedLocksDir')]
        [string]$DirectoryRole,

        [Parameter(Mandatory = $true)]
        [bool]$AreAccessRulesProtected,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$OwnerSid = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [object[]]$AccessRules = @(),

        [Parameter(Mandatory = $false)]
        [switch]$SkipOwnerCheck
    )

    $effectiveRole = $DirectoryRole
    $reasons = New-Object System.Collections.Generic.List[string]

    $isProtectedRole = ($effectiveRole -in @('Root', 'PrivateUserParent'))
    if ($isProtectedRole -and (-not $AreAccessRulesProtected)) {
        $reasons.Add("ACL inheritance is not protected on '${TargetPath}'.")
    }

    $adminSids = @('S-1-5-18', 'S-1-5-32-544')
    if (-not $SkipOwnerCheck) {
        if ([string]::IsNullOrEmpty($OwnerSid) -or ($adminSids -notcontains $OwnerSid)) {
            $ownerStr = if (-not [string]::IsNullOrEmpty($OwnerSid)) { $OwnerSid } else { '<null>' }
            $reasons.Add("Non-admin owner '${ownerStr}' on '${TargetPath}'.")
        }
    }

    $allowedSids = @('S-1-5-18', 'S-1-5-32-544', 'S-1-3-0', 'S-1-5-32-545', 'S-1-5-11')
    $inhOiCi = ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)
    $inhNone = [System.Security.AccessControl.InheritanceFlags]::None
    $propNone = [System.Security.AccessControl.PropagationFlags]::None
    $propIo = [System.Security.AccessControl.PropagationFlags]::InheritOnly
    $fullMask = [int64]0x1F01FFL
    $rxMask = [int64]0x200A9L
    $createFilesBit = [int64]0x2L
    $createDirsBit = [int64]0x4L
    $forbiddenUsersWriteMask = [int64]0x500D0156L
    $forbiddenAuthWriteMask = [int64]0x500D0150L
    $isInheritingRole = ($effectiveRole -in @('SharedContainer', 'SharedLocksDir'))

    $hasSystemThis = $false
    $hasSystemInh = $false
    $hasAdminsThis = $false
    $hasAdminsInh = $false
    $hasCreatorOwner = $false
    $hasUsersRx = $false
    $hasAuthCreateFiles = $false
    $hasAuthCreateDirs = $false

    foreach ($rule in $AccessRules) {
        if ($null -eq $rule) { continue }
        if ($rule.AccessControlType -eq [System.Security.AccessControl.AccessControlType]::Deny) {
            $reasons.Add("Unexpected Deny ACE for '$($rule.IdentityReference.Value)' on '${TargetPath}'.")
            continue
        }
        $sid = $rule.IdentityReference.Value
        $inh = $rule.InheritanceFlags
        $prop = $rule.PropagationFlags

        # Kernel-materialized inherited owner ACE on inheriting roles under CREATOR OWNER:(OI)(CI)(IO)F.
        # Unconditional allowance for non-allowed SIDs (e.g. standard user SIDs) so non-elevated inventory
        # sees 0 non-owner issues. SYSTEM and Administrators flow through so their split (F) + (OI)(CI)(IO)(F)
        # inheritance pair is validated explicitly below.
        if ($isInheritingRole -and
            $rule.IsInherited -and
            ($inh -eq $inhNone) -and
            ($prop -eq $propNone) -and
            (-not [string]::IsNullOrEmpty($OwnerSid)) -and
            ($sid -eq $OwnerSid) -and
            ($allowedSids -notcontains $sid)) {
            continue
        }

        if ($allowedSids -notcontains $sid) {
            $reasons.Add("Unexpected principal '${sid}' granted access on '${TargetPath}'.")
            continue
        }

        $rights = ([int64][int]$rule.FileSystemRights) -band 0xFFFFFFFFL

        if ($sid -eq 'S-1-5-18') {
            if (($rights -band $fullMask) -eq $fullMask) {
                if (($inh -eq $inhOiCi) -and ($prop -eq $propNone)) {
                    $hasSystemThis = $true
                    $hasSystemInh = $true
                }
                elseif ($isInheritingRole) {
                    if (($inh -eq $inhNone) -and ($prop -eq $propNone)) {
                        $hasSystemThis = $true
                    }
                    elseif (($inh -eq $inhOiCi) -and ($prop -eq $propIo)) {
                        $hasSystemInh = $true
                    }
                }
            }
        }
        elseif ($sid -eq 'S-1-5-32-544') {
            if (($rights -band $fullMask) -eq $fullMask) {
                if (($inh -eq $inhOiCi) -and ($prop -eq $propNone)) {
                    $hasAdminsThis = $true
                    $hasAdminsInh = $true
                }
                elseif ($isInheritingRole) {
                    if (($inh -eq $inhNone) -and ($prop -eq $propNone)) {
                        $hasAdminsThis = $true
                    }
                    elseif (($inh -eq $inhOiCi) -and ($prop -eq $propIo)) {
                        $hasAdminsInh = $true
                    }
                }
            }
        }
        elseif ($sid -eq 'S-1-3-0') {
            if ((($rights -band $fullMask) -eq $fullMask) -and ($inh -eq $inhOiCi) -and (($prop -band $propIo) -eq $propIo)) {
                $hasCreatorOwner = $true
            }
        }
        elseif ($sid -eq 'S-1-5-32-545') {
            if (($rights -band $forbiddenUsersWriteMask) -ne 0) {
                $reasons.Add("BUILTIN\Users grants disallowed write/delete rights on '${TargetPath}'.")
            }
            if ($effectiveRole -eq 'PrivateUserParent') {
                if ($inh -ne $inhNone) {
                    $reasons.Add("BUILTIN\Users ACE must be non-inheritable (this folder only) on '${TargetPath}'.")
                }
                elseif ((($rights -band $rxMask) -eq $rxMask) -and ($prop -eq $propNone)) {
                    $hasUsersRx = $true
                }
            }
            else {
                if ((($rights -band $rxMask) -eq $rxMask) -and ($inh -eq $inhOiCi) -and ($prop -eq $propNone)) {
                    $hasUsersRx = $true
                }
            }
        }
        elseif ($sid -eq 'S-1-5-11') {
            if ($inh -ne $inhNone) {
                $reasons.Add("Authenticated Users ACE must be non-inheritable (this folder only) on '${TargetPath}'.")
            }
            if (($rights -band $forbiddenAuthWriteMask) -ne 0) {
                $reasons.Add("Authenticated Users grants disallowed write/delete rights on '${TargetPath}'.")
            }
            if ($effectiveRole -eq 'SharedLocksDir') {
                if (($rights -band $createDirsBit) -ne 0) {
                    $reasons.Add("Authenticated Users must not have CreateDirectories on '${TargetPath}'.")
                }
                if (($inh -eq $inhNone) -and ($prop -eq $propNone) -and (($rights -band $createFilesBit) -eq $createFilesBit)) {
                    $hasAuthCreateFiles = $true
                }
            }
            else {
                if (($inh -eq $inhNone) -and ($prop -eq $propNone)) {
                    if (($rights -band $createFilesBit) -eq $createFilesBit) {
                        $hasAuthCreateFiles = $true
                    }
                    if (($rights -band $createDirsBit) -eq $createDirsBit) {
                        $hasAuthCreateDirs = $true
                    }
                }
            }
        }
    }

    $hasSystem = ($hasSystemThis -and $hasSystemInh)
    $hasAdmins = ($hasAdminsThis -and $hasAdminsInh)
    if (-not $hasSystem) { $reasons.Add("Missing SYSTEM:(OI)(CI)F on '${TargetPath}'.") }
    if (-not $hasAdmins) { $reasons.Add("Missing Administrators:(OI)(CI)F on '${TargetPath}'.") }
    if (-not $hasCreatorOwner) { $reasons.Add("Missing CREATOR OWNER:(OI)(CI)(IO)F on '${TargetPath}'.") }
    if ($effectiveRole -eq 'PrivateUserParent') {
        if (-not $hasUsersRx) { $reasons.Add("Missing BUILTIN\Users:(RX) on '${TargetPath}'.") }
    }
    else {
        if (-not $hasUsersRx) { $reasons.Add("Missing BUILTIN\Users:(OI)(CI)RX on '${TargetPath}'.") }
    }
    if ($effectiveRole -eq 'SharedLocksDir') {
        if (-not $hasAuthCreateFiles) { $reasons.Add("Missing Authenticated Users:(CreateFiles) on '${TargetPath}'.") }
    }
    else {
        if (-not $hasAuthCreateFiles) { $reasons.Add("Missing Authenticated Users:(CreateFiles) on '${TargetPath}'.") }
        if (-not $hasAuthCreateDirs) { $reasons.Add("Missing Authenticated Users:(CreateDirectories) on '${TargetPath}'.") }
    }

    return @($reasons.ToArray())
}

function Test-CrbSingleSteadyStateAclTarget {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$TargetPath,

        [Parameter(Mandatory = $false)]
        [ValidateSet('Root', 'SharedContainer', 'PrivateUserParent', 'SharedLocksDir')]
        [string]$DirectoryRole = 'SharedContainer',

        [Parameter(Mandatory = $false)]
        [switch]$SkipOwnerCheck
    )

    $effectiveRole = $DirectoryRole

    $reasons = New-Object System.Collections.Generic.List[string]
    if (-not [System.IO.Directory]::Exists($TargetPath)) {
        $reasons.Add("Directory missing: '${TargetPath}'.")
        return @($reasons.ToArray())
    }

    try {
        $attrs = [System.IO.File]::GetAttributes($TargetPath)
        if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            $reasons.Add("Unsafe reparse point at '${TargetPath}'.")
            return @($reasons.ToArray())
        }
        $sec = [System.IO.Directory]::GetAccessControl(
            $TargetPath,
            ([System.Security.AccessControl.AccessControlSections]::Owner -bor [System.Security.AccessControl.AccessControlSections]::Access)
        )
    }
    catch {
        $reasons.Add("Failed reading ACL on '${TargetPath}': $($_.Exception.Message)")
        return @($reasons.ToArray())
    }

    $ownerObj = $sec.GetOwner([System.Security.Principal.SecurityIdentifier])
    $ownerSid = if ($null -ne $ownerObj) { $ownerObj.Value } else { '' }
    return @(Test-CrbSteadyStateAclRuleSet `
        -TargetPath $TargetPath `
        -DirectoryRole $effectiveRole `
        -AreAccessRulesProtected ([bool]$sec.AreAccessRulesProtected) `
        -OwnerSid $ownerSid `
        -AccessRules @($sec.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])) `
        -SkipOwnerCheck:$SkipOwnerCheck)
}

function Test-RamDiskSteadyStateAcl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootPath,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$TempRelPath = '',

        [Parameter(Mandatory = $false)]
        [switch]$RequireLayoutDirs,

        [Parameter(Mandatory = $false)]
        [switch]$SkipOwnerCheck
    )

    $layout = Get-CrbRamLayoutDescriptor -RootPath $RootPath -TempRelPath $TempRelPath
    $rootFull = $layout.RootPath
    $baseLayoutRoot = $layout.RamRoot
    $tempTarget = $layout.TempDir

    $checked = New-Object System.Collections.Generic.List[string]
    $reasons = New-Object System.Collections.Generic.List[string]

    $checked.Add($rootFull)
    foreach ($r in @(Test-CrbSingleSteadyStateAclTarget -TargetPath $rootFull -DirectoryRole 'Root' -SkipOwnerCheck:$SkipOwnerCheck)) {
        $reasons.Add($r)
    }

    foreach ($ancDir in $layout.AncestorDirs) {
        if ($RequireLayoutDirs -or [System.IO.Directory]::Exists($ancDir)) {
            $checked.Add($ancDir)
            foreach ($r in @(Test-CrbSingleSteadyStateAclTarget -TargetPath $ancDir -DirectoryRole 'SharedContainer' -SkipOwnerCheck:$SkipOwnerCheck)) {
                $reasons.Add($r)
            }
        }
    }

    foreach ($sub in @('builds', 'cache', 'plugins')) {
        $subPath = [System.IO.Path]::Combine($baseLayoutRoot, $sub)
        if ($RequireLayoutDirs -or [System.IO.Directory]::Exists($subPath)) {
            $checked.Add($subPath)
            foreach ($r in @(Test-CrbSingleSteadyStateAclTarget -TargetPath $subPath -DirectoryRole 'SharedContainer' -SkipOwnerCheck:$SkipOwnerCheck)) {
                $reasons.Add($r)
            }
        }
    }

    if ($RequireLayoutDirs -or [System.IO.Directory]::Exists($tempTarget)) {
        $checked.Add($tempTarget)
        foreach ($r in @(Test-CrbSingleSteadyStateAclTarget -TargetPath $tempTarget -DirectoryRole 'PrivateUserParent' -SkipOwnerCheck:$SkipOwnerCheck)) {
            $reasons.Add($r)
        }
    }

    $testsTarget = [System.IO.Path]::Combine($baseLayoutRoot, 'tests')
    if ($RequireLayoutDirs -or [System.IO.Directory]::Exists($testsTarget)) {
        $checked.Add($testsTarget)
        foreach ($r in @(Test-CrbSingleSteadyStateAclTarget -TargetPath $testsTarget -DirectoryRole 'PrivateUserParent' -SkipOwnerCheck:$SkipOwnerCheck)) {
            $reasons.Add($r)
        }
    }

    $testsLocksTarget = [System.IO.Path]::Combine($testsTarget, '.locks')
    if ($RequireLayoutDirs -or [System.IO.Directory]::Exists($testsLocksTarget)) {
        $checked.Add($testsLocksTarget)
        foreach ($r in @(Test-CrbSingleSteadyStateAclTarget -TargetPath $testsLocksTarget -DirectoryRole 'SharedLocksDir' -SkipOwnerCheck:$SkipOwnerCheck)) {
            $reasons.Add($r)
        }
    }

    $reasonArr = @($reasons.ToArray())
    return [ordered]@{
        compliant    = ($reasonArr.Count -eq 0)
        reasons      = $reasonArr
        checkedPaths = @($checked.ToArray())
    }
}

function Test-CrbVolumeBootHook {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DriveLetter,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$TempRelPath = '',

        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$RegistrySubKey = $script:AimRegSubKey,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$BootDir = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$ProvisionerInstallDir = ''
    )

    $upper = ''
    try {
        $upper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
        $spec = Get-CrbExpectedBootHookSpec `
            -DriveLetter $upper `
            -TempRelPath $TempRelPath `
            -BootDir $BootDir `
            -ProvisionerInstallDir $ProvisionerInstallDir

        $snapshot = Read-AimRegistrySnapshot -RegistryHive $RegistryHive -RegistrySubKey $RegistrySubKey
        $runObjectVal = $null
        $isPrefixed = $snapshot.ContainsKey("${upper}_DriveSize")
        $isUnprefixed = $false
        if (-not $isPrefixed) {
            $wantedCode = 0
            $mountCur = 0
            $hasWanted = $snapshot.ContainsKey('WantedDrive') -and $null -ne $snapshot['WantedDrive'] -and [int]::TryParse([string]$snapshot['WantedDrive'], [ref]$wantedCode)
            $hasMountCur = $snapshot.ContainsKey('RDMountCurrent') -and $null -ne $snapshot['RDMountCurrent'] -and [int]::TryParse([string]$snapshot['RDMountCurrent'], [ref]$mountCur)
            if ($hasWanted -and $hasMountCur -and ($wantedCode -eq [int][char]$upper) -and ($mountCur -ne 0)) {
                $isUnprefixed = $true
            }
        }

        if (-not $isPrefixed -and (-not $isUnprefixed)) {
            return [ordered]@{
                compliant = $false
                cimOnly   = $true
                reasons   = @('AIM registry persistence missing — remount or rebuild required for boot auto-init.')
            }
        }

        $runObjectVal = if ($isPrefixed) { $snapshot["${upper}_RunObject"] } else { $snapshot['RunObject'] }
        $runObjectStr = if ($null -eq $runObjectVal) { '' } else { [string]$runObjectVal }

        $reasons = New-Object System.Collections.Generic.List[string]
        if (-not $runObjectStr.Equals($spec.BootCmdPath, [System.StringComparison]::OrdinalIgnoreCase)) {
            $reasons.Add("AIM boot RunObject mismatch for '${upper}:' (expected '$($spec.BootCmdPath)', got '${runObjectStr}').")
        }

        if (-not [System.IO.Directory]::Exists($spec.BootDir)) {
            $reasons.Add("Boot hook directory missing: '$($spec.BootDir)'.")
        }
        else {
            if (-not (Test-PathHierarchyNoReparsePoint -Path $spec.BootCmdPath)) {
                $reasons.Add("Unsafe reparse point detected in boot hook path '$($spec.BootCmdPath)'.")
            }
            if (-not (Test-AdminOnlyDirectoryAcl -Path $spec.BootDir -RequireDirectProtection)) {
                $reasons.Add("Boot hook directory '$($spec.BootDir)' failed admin-only protected ACL verification.")
            }
        }

        if (-not [System.IO.File]::Exists($spec.BootCmdPath)) {
            $reasons.Add("Boot hook launcher missing: '$($spec.BootCmdPath)'.")
        }
        else {
            $fileAttrs = [System.IO.File]::GetAttributes($spec.BootCmdPath)
            if (($fileAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                $reasons.Add("Boot hook launcher '$($spec.BootCmdPath)' is an unsafe reparse point.")
            }
            else {
                $allowedAdminSids = @('S-1-5-32-544', 'S-1-5-18')
                $dangerousMask = [int64]0x500D0156L
                $fileSec = [System.IO.File]::GetAccessControl(
                    $spec.BootCmdPath,
                    ([System.Security.AccessControl.AccessControlSections]::Owner -bor [System.Security.AccessControl.AccessControlSections]::Access)
                )
                $fileOwner = $fileSec.GetOwner([System.Security.Principal.SecurityIdentifier])
                if ($null -eq $fileOwner -or ($allowedAdminSids -notcontains $fileOwner.Value)) {
                    $ownerDisp = if ($null -ne $fileOwner) { $fileOwner.Value } else { '<null>' }
                    $reasons.Add("Boot hook launcher '$($spec.BootCmdPath)' has non-admin owner '${ownerDisp}'.")
                }
                foreach ($fRule in $fileSec.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])) {
                    if ($null -eq $fRule) { continue }
                    if ($fRule.AccessControlType -eq [System.Security.AccessControl.AccessControlType]::Deny) {
                        $reasons.Add("Boot hook launcher '$($spec.BootCmdPath)' has unexpected Deny ACE for '$($fRule.IdentityReference.Value)'.")
                        continue
                    }
                    $fSid = $fRule.IdentityReference.Value
                    if ($allowedAdminSids -contains $fSid) { continue }
                    $fRights = ([int64][int]$fRule.FileSystemRights) -band 0xFFFFFFFFL
                    if (($fRights -band $dangerousMask) -ne 0) {
                        $reasons.Add("Boot hook launcher '$($spec.BootCmdPath)' grants disallowed write access to '${fSid}'.")
                    }
                }

                $streams = @(Get-Item -LiteralPath $spec.BootCmdPath -Stream * -ErrorAction Stop)
                foreach ($st in $streams) {
                    if ($st.Stream -ne ':$DATA') {
                        $reasons.Add("Boot hook launcher '$($spec.BootCmdPath)' has unexpected alternate data stream '$($st.Stream)'.")
                    }
                }

                $fileBytes = [System.IO.File]::ReadAllBytes($spec.BootCmdPath)
                $hasBom = ($fileBytes.Length -ge 3) -and ($fileBytes[0] -eq 0xEF) -and ($fileBytes[1] -eq 0xBB) -and ($fileBytes[2] -eq 0xBF)
                if ($hasBom) {
                    $reasons.Add("Boot hook launcher '$($spec.BootCmdPath)' must not contain a UTF-8 BOM.")
                }
                else {
                    $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
                    $actualContent = $utf8Strict.GetString($fileBytes)
                    if (-not [System.String]::Equals($actualContent, $spec.Content, [System.StringComparison]::Ordinal)) {
                        $reasons.Add("Boot hook launcher content drift detected in '$($spec.BootCmdPath)'.")
                    }
                }
            }
        }

        $reasonArr = @($reasons.ToArray())
        return [ordered]@{
            compliant = ($reasonArr.Count -eq 0)
            cimOnly   = $false
            reasons   = $reasonArr
        }
    }
    catch {
        $labelDrive = if ([string]::IsNullOrWhiteSpace($upper)) { $DriveLetter } else { $upper }
        return [ordered]@{
            compliant = $false
            cimOnly   = $false
            reasons   = @("Failed validating boot auto-init hook for '${labelDrive}:': $($_.Exception.Message)")
        }
    }
}

function Get-CrbConfiguredTempRelInfo {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$ConfigPath = ''
    )

    $cfgPath = $ConfigPath
    if ([string]::IsNullOrWhiteSpace($cfgPath)) {
        $dataDir = if (-not [string]::IsNullOrWhiteSpace($env:CACHED_RAM_BUILD_DATA_DIR)) {
            $env:CACHED_RAM_BUILD_DATA_DIR.Trim()
        }
        else {
            $appData = if (-not [string]::IsNullOrWhiteSpace($env:ANTIGRAVITY_APP_DATA_DIR)) {
                $env:ANTIGRAVITY_APP_DATA_DIR.Trim()
            }
            else {
                [System.IO.Path]::Combine([Environment]::GetFolderPath('UserProfile'), '.gemini', 'antigravity')
            }
            [System.IO.Path]::Combine($appData, 'sidecar_data', 'cached-ram-build', 'manager', 'data')
        }
        $cfgPath = [System.IO.Path]::Combine($dataDir, 'config.json')
    }

    $driveLetter = ''
    $tempRelPath = ''
    if ([System.IO.File]::Exists($cfgPath)) {
        try {
            $raw = [System.IO.File]::ReadAllText($cfgPath, (New-Object System.Text.UTF8Encoding($false))).TrimStart([char]0xFEFF)
            $cfgObj = $raw | ConvertFrom-Json
            if ($null -ne $cfgObj -and $null -ne $cfgObj.PSObject.Properties['volume'] -and $null -ne $cfgObj.volume -and $null -ne $cfgObj.volume.PSObject.Properties['driveLetter']) {
                $dl = [string]$cfgObj.volume.driveLetter
                if (-not [string]::IsNullOrWhiteSpace($dl)) { $driveLetter = $dl.Trim().ToUpperInvariant() }
            }
            if ($null -ne $cfgObj -and $null -ne $cfgObj.PSObject.Properties['build'] -and $null -ne $cfgObj.build -and $null -ne $cfgObj.build.PSObject.Properties['rootSubfolder']) {
                $sub = ([string]$cfgObj.build.rootSubfolder).Trim().Replace('/', '\').Trim('\')
                if (-not [string]::IsNullOrWhiteSpace($sub)) { $tempRelPath = "${sub}\temp" }
            }
        }
        catch {}
    }
    return [pscustomobject]@{
        DriveLetter = $driveLetter
        TempRelPath = $tempRelPath
    }
}

function Get-CrbAimDiskInventory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$RegistrySubKey = $script:AimRegSubKey,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$TempRelPath = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$ActiveDriveLetter = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$ConfigPath = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$BootDir = ''
    )

    $effectiveTempRel = $TempRelPath.Trim()
    $effectiveActiveDrive = $ActiveDriveLetter.Trim().ToUpperInvariant()
    if ([string]::IsNullOrWhiteSpace($effectiveTempRel)) {
        $cfgInfo = Get-CrbConfiguredTempRelInfo -ConfigPath $ConfigPath
        $effectiveTempRel = $cfgInfo.TempRelPath
        if ([string]::IsNullOrWhiteSpace($effectiveActiveDrive)) {
            $effectiveActiveDrive = $cfgInfo.DriveLetter
        }
    }

    $regRes = Get-CrbAimRegistryDiskMap -RegistryHive $RegistryHive -RegistrySubKey $RegistrySubKey
    $cimRes = Get-CimMountedAimDiskMap
    $regDisks = $regRes.RegDisks
    $mountedByLetter = $cimRes.MountedByLetter

    $usedAimLetters = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($u in $regRes.UsedLetters) { [void]$usedAimLetters.Add($u) }
    foreach ($u in $cimRes.UsedLetters) { [void]$usedAimLetters.Add($u) }

    $allLetters = @($regDisks.Keys) + @($mountedByLetter.Keys) | Select-Object -Unique
    $aimDisks = New-Object System.Collections.Generic.List[object]
    foreach ($ltr in $allLetters) {
        $regInfo = $regDisks[$ltr]
        $mntInfo = $mountedByLetter[$ltr]
        $totalBytes = if ($mntInfo) { [int64]$mntInfo.totalBytes } elseif ($regInfo) { [int64]$regInfo.sizeGB * 1GB } else { 0 }
        $freeBytes = if ($mntInfo) { [int64]$mntInfo.freeBytes } else { 0 }
        $label = if ($mntInfo -and $mntInfo.volumeName) { $mntInfo.volumeName } elseif ($regInfo) { $regInfo.label } else { 'RAMBUILD' }
        $isActiveConfiguredDrive = (-not [string]::IsNullOrWhiteSpace($effectiveActiveDrive)) -and $effectiveActiveDrive.Equals($ltr, [System.StringComparison]::OrdinalIgnoreCase)
        $diskTempRel = if (-not [string]::IsNullOrWhiteSpace($effectiveTempRel) -and ([string]::IsNullOrWhiteSpace($effectiveActiveDrive) -or $isActiveConfiguredDrive)) {
            $effectiveTempRel
        }
        else {
            ''
        }
        $aclCheck = if ($null -ne $mntInfo) {
            Test-RamDiskSteadyStateAcl -RootPath "${ltr}:\" -TempRelPath $diskTempRel -RequireLayoutDirs:$isActiveConfiguredDrive
        }
        else {
            $null
        }
        $bootHookCheck = if ($isActiveConfiguredDrive) {
            Test-CrbVolumeBootHook -DriveLetter $ltr -TempRelPath $diskTempRel -RegistryHive $RegistryHive -RegistrySubKey $RegistrySubKey -BootDir $BootDir
        }
        else {
            $null
        }
        $aimDisks.Add([ordered]@{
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
            steadyStateAcl = $aclCheck
            bootHook       = $bootHookCheck
        })
    }

    return [pscustomobject]@{
        Disks       = @($aimDisks.ToArray())
        UsedLetters = $usedAimLetters
    }
}

function Get-FreeDriveLetters {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [string[]]$ExtraOccupiedLetters = @()
    )

    $occupied = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($ld in [System.Environment]::GetLogicalDrives()) {
        if ($ld -match '^([A-Za-z]):') { [void]$occupied.Add($Matches[1].ToUpperInvariant()) }
    }
    foreach ($ltr in @($ExtraOccupiedLetters)) {
        if (-not [string]::IsNullOrWhiteSpace($ltr) -and $ltr -match '\A[A-Za-z]\z') {
            [void]$occupied.Add($ltr.ToUpperInvariant())
        }
    }
    try {
        $netKey = Get-ChildItem 'HKCU:\Network' -ErrorAction SilentlyContinue
        foreach ($nk in @($netKey)) {
            $nName = [string]$nk.PSChildName
            if ($nName -match '^([A-Za-z])$') { [void]$occupied.Add($Matches[1].ToUpperInvariant()) }
        }
    }
    catch {}

    try {
        Initialize-DosDeviceQueryType
        $buf = New-Object char[] 512
        foreach ($ch in ([char[]]'ABCDEFGHIJKLMNOPQRSTUVWXYZ')) {
            $dev = ($ch + ':')
            if ([CrbProvDosDeviceQuery]::QueryDosDeviceW($dev, $buf, [uint32]512) -gt 0) {
                [void]$occupied.Add([string]$ch)
            }
        }
    }
    catch {}

    $freeLetters = New-Object System.Collections.Generic.List[string]
    foreach ($cand in @('R', 'S', 'T', 'U', 'V', 'W', 'X', 'Y', 'Z', 'M', 'N', 'O', 'P', 'Q')) {
        if (-not $occupied.Contains($cand)) {
            $freeLetters.Add($cand)
        }
    }
    return @($freeLetters.ToArray())
}

function Get-CrbTestsRelPathFromTempRelPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$TempRelPath = ''
    )

    $relTemp = Assert-SafeOptionalTempRelPath -TempRelPath $TempRelPath
    if ([string]::IsNullOrWhiteSpace($relTemp)) {
        return 'tests'
    }
    $parentSeg = [System.IO.Path]::GetDirectoryName($relTemp)
    if ([string]::IsNullOrWhiteSpace($parentSeg)) {
        return 'tests'
    }
    return [System.IO.Path]::Combine($parentSeg, 'tests')
}

function Measure-VolumeUserData {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DriveLetter,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$TempRelPath = '',

        [Parameter(Mandatory = $false)]
        [switch]$StopAtFirstFile
    )

    $upper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    $relTemp = Assert-SafeOptionalTempRelPath -TempRelPath $TempRelPath
    $testsRelPath = Get-CrbTestsRelPathFromTempRelPath -TempRelPath $relTemp
    $rootPath = "${upper}:\"
    [int64]$fileCount = 0
    [int64]$totalBytes = 0

    if (-not [System.IO.Directory]::Exists($rootPath)) {
        return [pscustomobject]@{
            HasUserData = $false
            FileCount   = $fileCount
            TotalBytes  = $totalBytes
        }
    }

    $rootAttr = [System.IO.File]::GetAttributes($rootPath)
    if (($rootAttr -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        return [pscustomobject]@{
            HasUserData = $false
            FileCount   = $fileCount
            TotalBytes  = $totalBytes
        }
    }

    $excludedDirs = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    [void]$excludedDirs.Add("${upper}:\System Volume Information")
    [void]$excludedDirs.Add("${upper}:\`$RECYCLE.BIN")
    if (-not [string]::IsNullOrWhiteSpace($relTemp)) {
        [void]$excludedDirs.Add("${upper}:\${relTemp}")
    }
    [void]$excludedDirs.Add("${upper}:\${testsRelPath}")

    $stack = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
    $stack.Push((New-Object System.IO.DirectoryInfo($rootPath)))

    while ($stack.Count -gt 0) {
        $dir = $stack.Pop()
        $entries = $null
        try {
            $entries = $dir.GetFileSystemInfos()
        }
        catch {
            continue
        }

        foreach ($item in @($entries)) {
            if ($null -eq $item) { continue }
            if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                continue
            }

            if ($item -is [System.IO.DirectoryInfo]) {
                $normDir = $item.FullName.TrimEnd('\')
                if ($excludedDirs.Contains($normDir)) {
                    continue
                }
                $stack.Push($item)
            }
            elseif ($item -is [System.IO.FileInfo]) {
                $fileCount++
                $totalBytes += [int64]$item.Length
                if ($StopAtFirstFile) {
                    return [pscustomobject]@{
                        HasUserData = $true
                        FileCount   = $fileCount
                        TotalBytes  = $totalBytes
                    }
                }
            }
        }
    }

    return [pscustomobject]@{
        HasUserData = ($fileCount -gt 0)
        FileCount   = $fileCount
        TotalBytes  = $totalBytes
    }
}

function Get-SpareTempDriveLetter {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [string[]]$ExcludeLetters = @(),

        [Parameter(Mandatory = $false)]
        [switch]$AllowNull
    )

    Initialize-DosDeviceQueryType

    $used = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    [void]$used.Add('C')
    foreach ($ex in @($ExcludeLetters)) {
        if (-not [string]::IsNullOrWhiteSpace($ex) -and ($ex -match '\A[A-Za-z]\z')) {
            [void]$used.Add($ex.ToUpperInvariant())
        }
    }
    foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
        if ($null -ne $d -and $d.Name -match '\A([A-Za-z]):') {
            [void]$used.Add($matches[1].ToUpperInvariant())
        }
    }
    try {
        if (Test-Path -LiteralPath 'HKCU:\Network') {
            foreach ($nk in @(Get-ChildItem -LiteralPath 'HKCU:\Network' -ErrorAction SilentlyContinue)) {
                if ($nk.PSChildName -match '\A[A-Za-z]\z') {
                    [void]$used.Add($nk.PSChildName.ToUpperInvariant())
                }
            }
        }
    }
    catch {}
    try {
        Invoke-WithRegistry64Key -RegistryHive LocalMachine -SubKey $script:AimRegSubKey -Callback {
            param($baseKey, $aimKey)
            if ($null -eq $aimKey) { return }
            foreach ($vn in @($aimKey.GetValueNames())) {
                if ($vn -match '\A([A-Za-z])_(?:WantedDrive|DriveSize)\z') {
                    [void]$used.Add($matches[1].ToUpperInvariant())
                }
                elseif ($vn -eq 'WantedDrive') {
                    $code = 0
                    if ([int]::TryParse([string]$aimKey.GetValue($vn, ''), [ref]$code) -and $code -ge 65 -and $code -le 90) {
                        [void]$used.Add(([char]$code).ToString().ToUpperInvariant())
                    }
                }
                elseif ($vn -eq 'RDMountPoint') {
                    $rdVal = [string]$aimKey.GetValue($vn, '')
                    if ($rdVal -match '\A([A-Za-z]):') {
                        [void]$used.Add($matches[1].ToUpperInvariant())
                    }
                }
            }
        } | Out-Null
    }
    catch {}

    $buf = New-Object char[] 512
    for ($code = [int][char]'Z'; $code -ge [int][char]'A'; $code--) {
        $cand = [string][char]$code
        if ($used.Contains($cand)) { continue }
        if ([CrbProvDosDeviceQuery]::QueryDosDeviceW("${cand}:", $buf, [uint32]$buf.Length) -eq 0) {
            return $cand
        }
    }

    if ($AllowNull) {
        return $null
    }

    throw 'No spare drive letter is available for temporary migration RAMDisk.'
}

function Get-CrbSystemMemorySizing {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [double]$FallbackFreeVirtGB = 8
    )

    $ms = $null
    $usedWin32 = $false
    try {
        Initialize-DosDeviceQueryType
        if (('CrbProvDosDeviceQuery' -as [type]) -and ($null -ne [CrbProvDosDeviceQuery].GetMethod('GetMemoryStatus'))) {
            $ms = [CrbProvDosDeviceQuery]::GetMemoryStatus()
        }
    }
    catch {
        $ms = $null
    }

    if (($null -ne $ms) -and ($null -ne $ms.PSObject.Properties['ullTotalPhys']) -and ($null -ne $ms.PSObject.Properties['ullAvailPageFile']) -and ([double]$ms.ullTotalPhys -gt 0) -and ([double]$ms.ullAvailPageFile -gt 0)) {
        $freeVirtGB = [math]::Floor([double]$ms.ullAvailPageFile / 1GB)
        $totalVisGB = [math]::Round([double]$ms.ullTotalPhys / 1GB, 1)
        $usedWin32 = $true
    }

    if (-not $usedWin32) {
        $osCim = try { Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue } catch { $null }
        $freeVirtGB = if ($osCim -and $osCim.FreeVirtualMemory) { [math]::Floor(([int64]$osCim.FreeVirtualMemory * 1024) / 1GB) } else { $FallbackFreeVirtGB }
        $totalVisGB = if ($osCim -and $osCim.TotalVisibleMemorySize) { [math]::Round(([int64]$osCim.TotalVisibleMemorySize * 1024) / 1GB, 1) } else { 8 }
    }

    $recDynamicGB = [math]::Min(8, [math]::Max(4, [int][math]::Floor($totalVisGB / 2)))
    $maxStaticGB = [math]::Max(1, [int][math]::Floor($freeVirtGB * 0.75))

    return [ordered]@{
        recommendedSizeGB    = $recDynamicGB
        maxStaticSizeGB      = $maxStaticGB
        totalVisibleMemoryGB = $totalVisGB
    }
}

function Get-CrbEnvironmentDiscovery {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$AimInstallDir = $script:DefaultAimInstallDir,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$TempRelPath = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$ActiveDriveLetter = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$ConfigPath = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$BootDir = ''
    )

    $aimBinsOk = ([System.IO.File]::Exists([System.IO.Path]::Combine($AimInstallDir, 'aim_ll.exe'))) -and
                 ([System.IO.File]::Exists([System.IO.Path]::Combine($AimInstallDir, 'RamDiskUI.exe'))) -and
                 ([System.IO.File]::Exists([System.IO.Path]::Combine($AimInstallDir, 'RamDyn.exe')))

    $aimVersion = Invoke-WithRegistry64Key -RegistryHive LocalMachine -SubKey $script:AimUninstallSubKey -Callback {
        param($baseKey, $uninstKey)
        if ($null -eq $uninstKey) { return $null }
        $dv = $uninstKey.GetValue('DisplayVersion', $null)
        if ($null -ne $dv -and -not [string]::IsNullOrWhiteSpace([string]$dv)) {
            return [string]$dv
        }
        return $null
    }

    $phdskSvc = Get-Service -Name 'phdskmnt' -ErrorAction SilentlyContinue
    $phdskmntStatus = if ($null -ne $phdskSvc) { [string]$phdskSvc.Status } else { 'Missing' }

    $pfroArr = Get-PendingFileRenameOperations
    $rebootPending = Test-PfroHasAimRebootTrigger -PendingFileRenameOperations $pfroArr

    $inventory = Get-CrbAimDiskInventory -TempRelPath $TempRelPath -ActiveDriveLetter $ActiveDriveLetter -ConfigPath $ConfigPath -BootDir $BootDir
    $usedLettersArr = @($inventory.UsedLetters)
    $freeLetters = @(Get-FreeDriveLetters -ExtraOccupiedLetters $usedLettersArr)

    $defenderAvailable = Test-DefenderAvailable

    $memSizing = Get-CrbSystemMemorySizing

    return [ordered]@{
        aimInstalled           = $aimBinsOk
        aimVersion             = $aimVersion
        phdskmntStatus         = $phdskmntStatus
        rebootPending          = $rebootPending
        aimDisks               = @($inventory.Disks)
        defenderAvailable      = $defenderAvailable
        freeDriveLetters       = $freeLetters
        recommendedDriveLetter = if ($freeLetters.Count -gt 0) { $freeLetters[0] } else { 'R' }
        recommendedSizeGB      = $memSizing.recommendedSizeGB
        maxStaticSizeGB        = $memSizing.maxStaticSizeGB
        totalVisibleMemoryGB   = $memSizing.totalVisibleMemoryGB
    }
}
