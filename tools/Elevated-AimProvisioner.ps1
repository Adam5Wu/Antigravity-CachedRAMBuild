#Requires -Version 5.1
<#
.SYNOPSIS
    Self-contained High-IL provisioner for AIM Toolkit RAMDisks.

.DESCRIPTION
    Executes administrative AIM Toolkit operations in a single High-IL UAC invocation:
      - Install              : Optional offline/verified AIM Toolkit install (-UpdateOnly skips mount) + AIMtkRD setup + mount + ACL + optional Defender exclusion
      - Mount                : Write <Letter>_* registry keys + ShellHWDetection suppression + 0-arg Start-Service AIMtkRD + ACL + optional Defender exclusion
      - Rebuild              : Dismount old drive + clean old keys + optional AIM update + mount new drive + ACL + optional Defender exclusion
      - SetDefenderExclusion : Toggle Windows Defender exclusion on <Drive>:\ without wipe
      - Unmount              : Dismount <Drive>: + verify RamDyn.exe exit + clean <Letter>_* keys (+ unprefixed only if matching) + cleanup AIMtkRD if 0 disks remain
      - UninstallAll         : Optional unmount + multi-disk safety guard + config.exe /UAC /silentuninstall + ShellHWDetection AUTO_START restore

    Designed to run under AgentElevation Invoke-ElevatedRunner.ps1 (HKLM-only PATH, isolated TEMP).
    Zero relative dot-sourcing; zero [bool] parameters ([switch]/[int]/[string] only).
    Dot-sourcing this script skips top-level execution so pure helper functions can be unit-tested non-elevated.
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory = $false)]
    [ValidateSet('Install', 'Mount', 'Rebuild', 'SetDefenderExclusion', 'Unmount', 'UninstallAll')]
    [string]$Action = '',

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$DriveLetter = '',

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$OldDriveLetter = '',

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$Label = 'RAMBUILD',

    [Parameter(Mandatory = $false)]
    [ValidateRange(1, 128)]
    [int]$SizeGB = 4,

    [Parameter(Mandatory = $false)]
    [ValidateRange(0, 1)]
    [int]$Dynamic = 1,

    [Parameter(Mandatory = $false)]
    [ValidateRange(12, 30)]
    [int]$BlockSizeExp = 17,

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$UserSid = '',

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$InstallerPath = '',

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$ExpectedSha256 = '',

    [Parameter(Mandatory = $false)]
    [switch]$ForceDismount,

    [Parameter(Mandatory = $false)]
    [ValidateRange(5, 300)]
    [int]$WaitTimeoutSec = 30,

    [Parameter(Mandatory = $false)]
    [Alias('DefenderExclusion')]
    [ValidateRange(0, 1)]
    [int]$SetDefenderExclusion = 1,

    [Parameter(Mandatory = $false)]
    [switch]$UninstallDriver,

    [Parameter(Mandatory = $false)]
    [switch]$UpdateOnly
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ==============================================================================
# Constants (Self-Contained, Zero Relative Dot-Sourcing)
# ==============================================================================

$script:AimRegSubKey = 'SOFTWARE\AIM-tk'
$script:AimUninstallSubKey = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\AIM-tk'
$script:SessionManagerSubKey = 'SYSTEM\CurrentControlSet\Control\Session Manager'
$script:FileSystemSubKey = 'SYSTEM\CurrentControlSet\Control\FileSystem'
$script:DefaultAimInstallDir = [System.IO.Path]::Combine([System.Environment]::GetFolderPath('ProgramFiles'), 'AIM Toolkit')
$script:AimCoreBinaries = @('aim_ll.exe', 'RamDiskUI.exe', 'RamDyn.exe')

$script:AimUnprefixedDiskValueNames = @(
    'DriveSize',
    'Unit',
    'Dynamic',
    'FileSystem',
    'TempFolder',
    'Cluster',
    'Label',
    'QuickFormat',
    'Awealloc',
    'Removable',
    'SectorSize',
    'DynMethod',
    'CleanRatio',
    'CleanTimer',
    'MaxActivity',
    'BlockSize',
    'RDMountPoint',
    'RunObject',
    'ImageFile',
    'SyncFlags',
    'WantedDrive',
    'RDMountCurrent',
    'WinBoot',
    'RDUseMP',
    'VolumeID',
    'SyncExcluded'
)

# ==============================================================================
# Environment & System Binary Resolution (HKLM-Only)
# ==============================================================================

function Get-System32ToolPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ToolName
    )

    $sysRoot = $env:SystemRoot
    if ([string]::IsNullOrWhiteSpace($sysRoot)) {
        return [System.IO.Path]::Combine([System.Environment]::SystemDirectory, $ToolName)
    }
    return [System.IO.Path]::Combine($sysRoot, 'System32', $ToolName)
}

function Initialize-HighIlHklmPath {
    [CmdletBinding()]
    param()

    $envKey = $null
    try {
        $envKey = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Control\Session Manager\Environment', $false)
        if ($null -ne $envKey) {
            $rawPath = $envKey.GetValue('Path', $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
            if ($null -ne $rawPath -and -not [string]::IsNullOrWhiteSpace([string]$rawPath)) {
                $expanded = [System.Environment]::ExpandEnvironmentVariables([string]$rawPath)
                $env:PATH = $expanded
                return
            }
        }
    }
    finally {
        if ($null -ne $envKey) {
            $envKey.Close()
        }
    }

    $env:PATH = [System.Environment]::SystemDirectory
}

# ==============================================================================
# Strict Input & Security Validation Helpers
# ==============================================================================

function Assert-ValidDriveLetter {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Letter,

        [Parameter(Mandatory = $false)]
        [string]$ParameterName = 'DriveLetter'
    )

    if ([string]::IsNullOrWhiteSpace($Letter) -or -not [regex]::IsMatch($Letter, '\A[A-Za-z]\z')) {
        throw "Invalid -${ParameterName} '${Letter}': must be a single ASCII drive letter A-Z (excluding C)."
    }

    $upper = $Letter.ToUpperInvariant()
    if ($upper -eq 'C') {
        throw "Invalid -${ParameterName} 'C': system drive C: is strictly forbidden."
    }

    return $upper
}

function Assert-ValidVolumeLabel {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$VolumeLabel
    )

    if ([string]::IsNullOrWhiteSpace($VolumeLabel) -or -not [regex]::IsMatch($VolumeLabel, '\A[A-Za-z0-9 _-]{1,32}\z')) {
        throw "Invalid -Label '${VolumeLabel}': must match ^[A-Za-z0-9 _-]{1,32}$ and not be whitespace-only."
    }

    return $VolumeLabel
}

function Assert-ValidUserSid {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Sid
    )

    if ([string]::IsNullOrWhiteSpace($Sid) -or -not [regex]::IsMatch($Sid, '\AS-1-(?:5-21|12-1)-[0-9]+(?:-[0-9]+)*\z')) {
        throw "Invalid -UserSid '${Sid}': must match ^S-1-(5-21|12-1)-[0-9]+(?:-[0-9]+)*$."
    }

    return $Sid
}

function Assert-ValidSha256 {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Sha256
    )

    if ([string]::IsNullOrWhiteSpace($Sha256) -or -not [regex]::IsMatch($Sha256, '\A[0-9a-fA-F]{64}\z')) {
        throw "Invalid -ExpectedSha256 '${Sha256}': must be a 64-character hexadecimal SHA-256 digest."
    }

    return $Sha256.ToLowerInvariant()
}

function Assert-SafeLocalPathChain {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Path,

        [Parameter(Mandatory = $false)]
        [switch]$RequireLeafDirectory,

        [Parameter(Mandatory = $false)]
        [string[]]$AllowedExtensions = @()
    )

    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw 'Installer path must not be empty.'
    }
    if ($Path.StartsWith('\\') -or $Path -match '\A[A-Za-z][A-Za-z0-9+.-]*://') {
        throw "Unsafe path '${Path}': UNC paths, device paths, and URIs are forbidden."
    }
    if (-not [regex]::IsMatch($Path, '\A[A-Za-z]:\\') -or -not [System.IO.Path]::IsPathRooted($Path)) {
        throw "Unsafe path '${Path}': must be a rooted local drive path (e.g. C:\...)."
    }

    $rawParts = $Path.Split([char[]]@('\', '/'), [System.StringSplitOptions]::RemoveEmptyEntries)
    if ($rawParts -contains '..') {
        throw "Unsafe path '${Path}': parent traversal '..' segments are forbidden."
    }

    $fullPath = [System.IO.Path]::GetFullPath($Path)
    if ($fullPath.Length -gt 3) {
        $fullPath = $fullPath.TrimEnd('\')
    }

    $root = [System.IO.Path]::GetPathRoot($fullPath)
    if (-not [regex]::IsMatch($root, '\A[A-Za-z]:\\\z')) {
        throw "Unsafe path '${Path}': unsupported root '${root}'."
    }

    $driveInfo = New-Object System.IO.DriveInfo($root)
    if ($driveInfo.DriveType -eq [System.IO.DriveType]::Network -or
        $driveInfo.DriveType -eq [System.IO.DriveType]::Unknown -or
        $driveInfo.DriveType -eq [System.IO.DriveType]::NoRootDirectory) {
        throw "Unsafe path '${Path}': disallowed drive type '$($driveInfo.DriveType)'."
    }

    $segments = New-Object System.Collections.Generic.List[string]
    $segments.Add($root)
    if ($fullPath.Length -gt $root.Length) {
        $rel = $fullPath.Substring($root.Length)
        $parts = @($rel.Split([char[]]@('\'), [System.StringSplitOptions]::RemoveEmptyEntries))
        $acc = $root.TrimEnd('\')
        foreach ($part in $parts) {
            $acc = "$acc\$part"
            $segments.Add($acc)
        }
    }

    for ($i = 0; $i -lt $segments.Count; $i++) {
        $seg = $segments[$i]
        $isDir = [System.IO.Directory]::Exists($seg)
        $isFile = [System.IO.File]::Exists($seg)
        if (-not $isDir -and -not $isFile) {
            throw "Path does not exist at segment '${seg}'."
        }

        $attrs = [System.IO.File]::GetAttributes($seg)
        if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Unsafe path '${Path}': ReparsePoint detected at '${seg}'."
        }

        $isLast = ($i -eq ($segments.Count - 1))
        if (-not $isLast -or $RequireLeafDirectory) {
            if (-not $isDir) {
                throw "Expected directory at '${seg}'."
            }
        }
        else {
            if ($isDir) {
                throw "Expected regular file at '${seg}', found directory."
            }
        }
    }

    if ($null -ne $AllowedExtensions -and $AllowedExtensions.Count -gt 0) {
        $ext = [System.IO.Path]::GetExtension($fullPath).ToLowerInvariant()
        $normalizedAllowed = @($AllowedExtensions | ForEach-Object { ([string]$_).ToLowerInvariant() })
        if ($normalizedAllowed -notcontains $ext) {
            throw "Unsupported file extension '${ext}' for '${fullPath}' (allowed: $($normalizedAllowed -join ', '))."
        }
    }

    return $fullPath
}

function Test-ZipEntrySafePath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$EntryFullName,

        [Parameter(Mandatory = $true)]
        [string]$DestinationRoot
    )

    if ([string]::IsNullOrWhiteSpace($EntryFullName)) {
        throw 'Archive contains an empty entry name.'
    }
    if ($EntryFullName.IndexOf([char]0) -ge 0) {
        throw "Unsafe archive entry '${EntryFullName}': null byte detected."
    }
    if ($EntryFullName.StartsWith('/') -or $EntryFullName.StartsWith('\') -or $EntryFullName -match ':') {
        throw "Unsafe archive entry '${EntryFullName}': rooted or drive-qualified path is forbidden (ZipSlip)."
    }

    $normalizedRel = ($EntryFullName -replace '/', '\')
    $parts = $normalizedRel.Split([char[]]@('\'), [System.StringSplitOptions]::RemoveEmptyEntries)
    if ($parts -contains '..') {
        throw "Unsafe archive entry '${EntryFullName}': '..' traversal segment is forbidden (ZipSlip)."
    }

    $destRootFull = [System.IO.Path]::GetFullPath($DestinationRoot).TrimEnd('\')
    $destRootWithSep = $destRootFull + '\'
    $candidate = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($destRootFull, $normalizedRel))

    if (-not $candidate.StartsWith($destRootWithSep, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Unsafe archive entry '${EntryFullName}': resolved target escapes destination directory (ZipSlip)."
    }

    return $candidate
}

function Assert-StaticCommitHeadroom {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [int]$SizeGB,

        [Parameter(Mandatory = $true)]
        [int]$Dynamic,

        [Parameter(Mandatory = $false)]
        [Nullable[int64]]$FreeVirtualMemoryKB = $null
    )

    if ($Dynamic -ne 0) {
        return
    }

    [int64]$availKB = 0
    if ($null -ne $FreeVirtualMemoryKB) {
        $availKB = [int64]$FreeVirtualMemoryKB
    }
    else {
        $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        if ($null -eq $os -or $null -eq $os.FreeVirtualMemory) {
            throw 'Unable to query Win32_OperatingSystem.FreeVirtualMemory to verify static RAMDisk commit headroom.'
        }
        $availKB = [int64]$os.FreeVirtualMemory
    }

    [int64]$requiredKB = [int64]$SizeGB * 1048576L
    [int64]$minHeadroomKB = 524288L # 512 MiB safety floor
    [int64]$maxSafeKB = $availKB - $minHeadroomKB

    if ($requiredKB -gt $maxSafeKB) {
        throw "Static RAMDisk size ${SizeGB} GB (${requiredKB} KB) exceeds safe available virtual/commit memory headroom (FreeVirtualMemory=${availKB} KB, minimum ${minHeadroomKB} KB headroom required; max safe=$([math]::Max(0, $maxSafeKB)) KB)."
    }
}

# ==============================================================================
# Native Process Execution ([System.Diagnostics.Process], Deadlock-Free Async)
# ==============================================================================

function Format-NativeProcessArgument {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Argument
    )

    if ($Argument.Length -eq 0) {
        return '""'
    }
    if ($Argument -notmatch '[\s"]') {
        return $Argument
    }

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $backslashCount = 0

    foreach ($ch in $Argument.ToCharArray()) {
        if ($ch -eq '\') {
            $backslashCount++
        }
        elseif ($ch -eq '"') {
            if ($backslashCount -gt 0) {
                [void]$sb.Append('\', $backslashCount * 2)
                $backslashCount = 0
            }
            [void]$sb.Append('\"')
        }
        else {
            if ($backslashCount -gt 0) {
                [void]$sb.Append('\', $backslashCount)
                $backslashCount = 0
            }
            [void]$sb.Append($ch)
        }
    }

    if ($backslashCount -gt 0) {
        [void]$sb.Append('\', $backslashCount * 2)
    }
    [void]$sb.Append('"')

    return $sb.ToString()
}

function Format-NativeProcessArguments {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [string[]]$Arguments = @()
    )

    if ($null -eq $Arguments -or $Arguments.Count -eq 0) {
        return ''
    }

    $quoted = New-Object System.Collections.Generic.List[string]
    foreach ($arg in $Arguments) {
        $safeArg = if ($null -eq $arg) { '' } else { [string]$arg }
        $quoted.Add((Format-NativeProcessArgument -Argument $safeArg))
    }
    return ($quoted.ToArray() -join ' ')
}

function Invoke-NativeProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [string[]]$Arguments = @(),

        [Parameter(Mandatory = $false)]
        [string]$WorkingDirectory = '',

        [Parameter(Mandatory = $false)]
        [int]$TimeoutMs = 120000
    )

    $argString = Format-NativeProcessArguments -Arguments $Arguments

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $argString
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    if (-not [string]::IsNullOrWhiteSpace($WorkingDirectory)) {
        $psi.WorkingDirectory = $WorkingDirectory
    }

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi

    try {
        if (-not $proc.Start()) {
            throw "Failed to start native process '${FilePath}'."
        }

        # Read both streams asynchronously before WaitForExit() to prevent buffer deadlocks
        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()

        if ($TimeoutMs -gt 0) {
            if (-not $proc.WaitForExit($TimeoutMs)) {
                try { $proc.Kill() } catch {}
                throw "Native process '${FilePath}' timed out after ${TimeoutMs} ms."
            }
            $proc.WaitForExit()
        }
        else {
            $proc.WaitForExit()
        }

        $stdOut = $stdoutTask.GetAwaiter().GetResult()
        $stdErr = $stderrTask.GetAwaiter().GetResult()
        $exitCode = [int]$proc.ExitCode

        return [pscustomobject]@{
            FilePath = $FilePath
            ArgLine  = $argString
            ExitCode = $exitCode
            StdOut   = if ($null -eq $stdOut) { '' } else { $stdOut }
            StdErr   = if ($null -eq $stdErr) { '' } else { $stdErr }
        }
    }
    finally {
        $proc.Dispose()
    }
}

# ==============================================================================
# Registry Schema & Scoped Multi-Disk Cleanup Helpers
# ==============================================================================

function New-AimDriveRegistrySpec {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DriveLetter,

        [Parameter(Mandatory = $false)]
        [ValidateRange(1, 128)]
        [int]$SizeGB = 4,

        [Parameter(Mandatory = $false)]
        [ValidateRange(0, 1)]
        [int]$Dynamic = 1,

        [Parameter(Mandatory = $false)]
        [ValidateRange(12, 30)]
        [int]$BlockSizeExp = 17,

        [Parameter(Mandatory = $false)]
        [string]$Label = 'RAMBUILD'
    )

    $upper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    $validLabel = Assert-ValidVolumeLabel -VolumeLabel $Label
    $prefix = "${upper}_"
    $wantedCode = [int][char]$upper

    # 24 <Letter>_* values: 19 param_list + SyncFlags + 4 AIMtkRD mount-control values
    $entries = [System.Collections.ArrayList]::new()
    $addEntry = {
        param([string]$Suffix, [Microsoft.Win32.RegistryValueKind]$Kind, [object]$Val)
        [void]$entries.Add([pscustomobject]@{
            Suffix = $Suffix
            Name   = "${prefix}${Suffix}"
            Kind   = $Kind
            Value  = $Val
        })
    }

    # 19 param_list keys (SectorSize=512 matching live AIM Toolkit & RamDyn default)
    & $addEntry 'DriveSize'   ([Microsoft.Win32.RegistryValueKind]::DWord)  ([int]$SizeGB)
    & $addEntry 'Unit'        ([Microsoft.Win32.RegistryValueKind]::DWord)  2
    & $addEntry 'Dynamic'     ([Microsoft.Win32.RegistryValueKind]::DWord)  ([int]$Dynamic)
    & $addEntry 'FileSystem'  ([Microsoft.Win32.RegistryValueKind]::DWord)  0
    & $addEntry 'TempFolder'  ([Microsoft.Win32.RegistryValueKind]::DWord)  0
    & $addEntry 'Cluster'     ([Microsoft.Win32.RegistryValueKind]::DWord)  0
    & $addEntry 'Label'       ([Microsoft.Win32.RegistryValueKind]::String) ([string]$validLabel)
    & $addEntry 'QuickFormat' ([Microsoft.Win32.RegistryValueKind]::DWord)  1
    & $addEntry 'Awealloc'    ([Microsoft.Win32.RegistryValueKind]::DWord)  0
    & $addEntry 'Removable'   ([Microsoft.Win32.RegistryValueKind]::DWord)  0
    & $addEntry 'SectorSize'  ([Microsoft.Win32.RegistryValueKind]::DWord)  512
    & $addEntry 'DynMethod'   ([Microsoft.Win32.RegistryValueKind]::DWord)  0
    & $addEntry 'CleanRatio'  ([Microsoft.Win32.RegistryValueKind]::DWord)  10
    & $addEntry 'CleanTimer'  ([Microsoft.Win32.RegistryValueKind]::DWord)  10
    & $addEntry 'MaxActivity' ([Microsoft.Win32.RegistryValueKind]::DWord)  10
    & $addEntry 'BlockSize'   ([Microsoft.Win32.RegistryValueKind]::DWord)  ([int]$BlockSizeExp)
    & $addEntry 'RDMountPoint' ([Microsoft.Win32.RegistryValueKind]::String) ''
    & $addEntry 'RunObject'   ([Microsoft.Win32.RegistryValueKind]::String) ''
    & $addEntry 'ImageFile'   ([Microsoft.Win32.RegistryValueKind]::String) ''

    # SyncFlags + 4 AIMtkRD mount-control values
    & $addEntry 'SyncFlags'      ([Microsoft.Win32.RegistryValueKind]::DWord) 0
    & $addEntry 'WantedDrive'    ([Microsoft.Win32.RegistryValueKind]::DWord) $wantedCode
    & $addEntry 'RDMountCurrent' ([Microsoft.Win32.RegistryValueKind]::DWord) 1
    & $addEntry 'WinBoot'        ([Microsoft.Win32.RegistryValueKind]::DWord) 1
    & $addEntry 'RDUseMP'        ([Microsoft.Win32.RegistryValueKind]::DWord) 0

    $globalEntries = @(
        [pscustomobject]@{
            Name  = 'RunShellHWDetection'
            Kind  = [Microsoft.Win32.RegistryValueKind]::DWord
            Value = 1
        }
    )

    return [pscustomobject]@{
        DriveLetter   = $upper
        Prefix        = $prefix
        WantedDrive   = $wantedCode
        Entries       = @($entries.ToArray())
        GlobalEntries = $globalEntries
    }
}

function Get-AimCleanupValueNames {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DriveLetter,

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [string[]]$ExistingValueNames = @(),

        [Parameter(Mandatory = $false)]
        [object]$UnprefixedWantedDrive = $null
    )

    $upper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    $prefix = "${upper}_"
    $targetCode = [int][char]$upper

    $toDelete = New-Object System.Collections.Generic.List[string]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($vn in @($ExistingValueNames)) {
        if (-not [string]::IsNullOrEmpty($vn) -and $vn.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            if ($seen.Add($vn)) {
                $toDelete.Add($vn)
            }
        }
    }

    # Only clean unprefixed per-disk keys when unprefixed WantedDrive matches this target drive
    if ($null -ne $UnprefixedWantedDrive) {
        $unprefCode = -1
        if ([int]::TryParse([string]$UnprefixedWantedDrive, [ref]$unprefCode) -and $unprefCode -eq $targetCode) {
            $existingSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
            foreach ($vn in @($ExistingValueNames)) {
                if (-not [string]::IsNullOrEmpty($vn)) {
                    [void]$existingSet.Add($vn)
                }
            }
            foreach ($diskVal in $script:AimUnprefixedDiskValueNames) {
                if ($existingSet.Contains($diskVal) -and $seen.Add($diskVal)) {
                    $toDelete.Add($diskVal)
                }
            }
        }
    }

    return @($toDelete.ToArray())
}

function Write-AimDriveRegistryKeys {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DriveLetter,

        [Parameter(Mandatory = $true)]
        [int]$SizeGB,

        [Parameter(Mandatory = $true)]
        [int]$Dynamic,

        [Parameter(Mandatory = $true)]
        [int]$BlockSizeExp,

        [Parameter(Mandatory = $true)]
        [string]$Label,

        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$RegistrySubKey = $script:AimRegSubKey
    )

    $spec = New-AimDriveRegistrySpec `
        -DriveLetter $DriveLetter `
        -SizeGB $SizeGB `
        -Dynamic $Dynamic `
        -BlockSizeExp $BlockSizeExp `
        -Label $Label

    $baseKey = $null
    $aimKey = $null
    try {
        $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey($RegistryHive, [Microsoft.Win32.RegistryView]::Registry64)
        $aimKey = $baseKey.CreateSubKey($RegistrySubKey, $true)
        if ($null -eq $aimKey) {
            throw "Failed to open or create registry key '${RegistryHive}:\${RegistrySubKey}'."
        }

        # Clean stale <L>_* (e.g. VolumeID) and clean unprefixed keys ONLY if unprefixed WantedDrive == target
        $existingNames = @($aimKey.GetValueNames())
        $unprefWanted = $aimKey.GetValue('WantedDrive', $null)
        $cleanupNames = @(Get-AimCleanupValueNames -DriveLetter $spec.DriveLetter -ExistingValueNames $existingNames -UnprefixedWantedDrive $unprefWanted)
        foreach ($delName in $cleanupNames) {
            $aimKey.DeleteValue($delName, $false)
        }

        foreach ($entry in $spec.Entries) {
            $aimKey.SetValue($entry.Name, $entry.Value, $entry.Kind)
        }
        foreach ($gEntry in $spec.GlobalEntries) {
            $aimKey.SetValue($gEntry.Name, $gEntry.Value, $gEntry.Kind)
        }
    }
    finally {
        if ($null -ne $aimKey) { $aimKey.Close() }
        if ($null -ne $baseKey) { $baseKey.Close() }
    }

    return $spec
}

function Remove-AimDriveRegistryKeys {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DriveLetter,

        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$RegistrySubKey = $script:AimRegSubKey
    )

    $upper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    $deleted = New-Object System.Collections.Generic.List[string]

    $baseKey = $null
    $aimKey = $null
    try {
        $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey($RegistryHive, [Microsoft.Win32.RegistryView]::Registry64)
        $aimKey = $baseKey.OpenSubKey($RegistrySubKey, $true)
        if ($null -eq $aimKey) {
            return @()
        }

        $existingNames = @($aimKey.GetValueNames())
        $unprefWanted = $aimKey.GetValue('WantedDrive', $null)
        $cleanupNames = @(Get-AimCleanupValueNames -DriveLetter $upper -ExistingValueNames $existingNames -UnprefixedWantedDrive $unprefWanted)

        foreach ($delName in $cleanupNames) {
            $aimKey.DeleteValue($delName, $false)
            $deleted.Add($delName)
        }
    }
    finally {
        if ($null -ne $aimKey) { $aimKey.Close() }
        if ($null -ne $baseKey) { $baseKey.Close() }
    }

    return @($deleted.ToArray())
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

    $addFinding = {
        param([string]$Source, [string]$Drive, [string]$Detail)
        $key = "${Source}|${Drive}|${Detail}"
        if ($seenKeys.Add($key)) {
            $findings.Add([pscustomobject]@{
                Source      = $Source
                DriveLetter = $Drive
                Detail      = $Detail
            })
        }
    }

    # 1. Registry check (prefixed <L>_WantedDrive and unprefixed WantedDrive)
    if ($null -eq $RegistrySnapshot) {
        $RegistrySnapshot = @{}
        $baseKey = $null
        $aimKey = $null
        try {
            $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
            $aimKey = $baseKey.OpenSubKey($script:AimRegSubKey, $false)
            if ($null -ne $aimKey) {
                foreach ($vn in @($aimKey.GetValueNames())) {
                    $RegistrySnapshot[$vn] = $aimKey.GetValue($vn, $null)
                }
            }
        }
        finally {
            if ($null -ne $aimKey) { $aimKey.Close() }
            if ($null -ne $baseKey) { $baseKey.Close() }
        }
    }

    foreach ($k in $RegistrySnapshot.Keys) {
        $kStr = [string]$k
        if ($kStr -match '\A([A-Za-z])_WantedDrive\z') {
            $regLetter = $matches[1].ToUpperInvariant()
            if ($regLetter -ne $excludeUpper) {
                & $addFinding 'RegistryPrefixed' $regLetter "${kStr}=$($RegistrySnapshot[$k])"
            }
        }
        elseif ($kStr -eq 'WantedDrive') {
            $code = 0
            if ([int]::TryParse([string]$RegistrySnapshot[$k], [ref]$code) -and $code -ge 65 -and $code -le 90) {
                $unprefLetter = ([char]$code).ToString().ToUpperInvariant()
                if ($unprefLetter -ne $excludeUpper) {
                    & $addFinding 'RegistryUnprefixed' $unprefLetter "WantedDrive=$code ($unprefLetter)"
                }
            }
        }
    }

    # 2. Live aim_ll.exe -l output check
    if ($null -eq $AimListOutput) {
        $aimLl = [System.IO.Path]::Combine($script:DefaultAimInstallDir, 'aim_ll.exe')
        if ([System.IO.File]::Exists($aimLl)) {
            $res = Invoke-NativeProcess -FilePath $aimLl -Arguments @('-l') -TimeoutMs 15000
            $AimListOutput = ($res.StdOut + "`n" + $res.StdErr)
        }
        else {
            $AimListOutput = ''
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($AimListOutput)) {
        $mountedMatches = [regex]::Matches($AimListOutput, '(?im)Mounted at\s+([A-Za-z]):\\')
        $foundLetters = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($m in $mountedMatches) {
            $ml = $m.Groups[1].Value.ToUpperInvariant()
            [void]$foundLetters.Add($ml)
            if ($ml -ne $excludeUpper) {
                & $addFinding 'AimLlMounted' $ml "aim_ll -l Mounted at ${ml}:\"
            }
        }

        # Also catch drive-letterless or mountpoint AIM devices if ExcludeDriveLetter wasn't the only device
        $devCountMatch = [regex]::Match($AimListOutput, '(?im)^\s*(\d+)\s+devices?\s+found\.')
        if ($devCountMatch.Success) {
            $devCount = [int]$devCountMatch.Groups[1].Value
            if ($devCount -gt 0 -and $foundLetters.Count -eq 0) {
                & $addFinding 'AimLlDevice' '' "aim_ll -l reports $devCount active device(s)"
            }
            elseif ($devCount -gt 1 -and (-not [string]::IsNullOrEmpty($excludeUpper)) -and $foundLetters.Contains($excludeUpper) -and $foundLetters.Count -eq 1) {
                & $addFinding 'AimLlDevice' '' "aim_ll -l reports $devCount active devices"
            }
        }
    }

    # 3. CIM Win32_DiskDrive Arsenal virtual disk check
    if ($null -eq $CimVirtualDisks) {
        $cimList = New-Object System.Collections.Generic.List[pscustomobject]
        $drives = @(Get-CimInstance -ClassName Win32_DiskDrive -ErrorAction SilentlyContinue | Where-Object {
            ($null -ne $_.PNPDeviceID -and $_.PNPDeviceID -match '(?i)VEN_ARSENAL.*PROD_VIRTUAL') -or
            ($null -ne $_.Model -and $_.Model -match '(?i)Arsenal.*Virtual')
        })
        foreach ($d in $drives) {
            $letters = New-Object System.Collections.Generic.List[string]
            try {
                $parts = @(Get-CimAssociatedInstance -InputObject $d -ResultClassName Win32_DiskPartition -ErrorAction SilentlyContinue)
                foreach ($pt in $parts) {
                    $lds = @(Get-CimAssociatedInstance -InputObject $pt -ResultClassName Win32_LogicalDisk -ErrorAction SilentlyContinue)
                    foreach ($ld in $lds) {
                        if ($null -ne $ld.DeviceID -and $ld.DeviceID -match '\A([A-Za-z]):\z') {
                            $letters.Add($matches[1].ToUpperInvariant())
                        }
                    }
                }
            }
            catch {}
            $cimList.Add([pscustomobject]@{
                DeviceID     = [string]$d.DeviceID
                PNPDeviceID  = [string]$d.PNPDeviceID
                DriveLetters = @($letters.ToArray())
            })
        }
        $CimVirtualDisks = @($cimList.ToArray())
    }

    foreach ($vd in @($CimVirtualDisks)) {
        if ($null -eq $vd) { continue }
        $vdLetters = @()
        if ($null -ne $vd.PSObject.Properties['DriveLetters'] -and $null -ne $vd.DriveLetters) {
            $vdLetters = @($vd.DriveLetters)
        }
        if ($vdLetters.Count -eq 0) {
            & $addFinding 'CimDiskDrive' '' "Active Arsenal virtual disk $($vd.DeviceID) ($($vd.PNPDeviceID))"
        }
        else {
            foreach ($vl in $vdLetters) {
                $vlUpper = ([string]$vl).TrimEnd(':').ToUpperInvariant()
                if ($vlUpper -ne $excludeUpper) {
                    & $addFinding 'CimDiskDrive' $vlUpper "Arsenal virtual disk $($vd.DeviceID) at ${vlUpper}:"
                }
            }
        }
    }

    # 4. Running RamDyn.exe processes check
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
            if ($matchedLetters -contains $excludeUpper) {
                continue
            }
            $bareMatch = [regex]::Match($argsSegment, '(?i)(?:^|\s|")([A-Za-z]):\\?(?:"|\s|$)')
            $procLetter = if ($bareMatch.Success) { $bareMatch.Groups[1].Value.ToUpperInvariant() } else { $matchedLetters[0] }
            & $addFinding 'RamDynProcess' $procLetter "RamDyn.exe active for ${procLetter}:"
        }
        else {
            & $addFinding 'RamDynProcess' '' "RamDyn.exe active: $cmd"
        }
    }

    return @($findings.ToArray())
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
        $PendingFileRenameOperations = @()
        $baseKey = $null
        $smKey = $null
        try {
            $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
            $smKey = $baseKey.OpenSubKey($script:SessionManagerSubKey, $false)
            if ($null -ne $smKey) {
                $rawPfro = $smKey.GetValue('PendingFileRenameOperations', $null)
                if ($null -ne $rawPfro) {
                    $PendingFileRenameOperations = @($rawPfro | ForEach-Object { [string]$_ })
                }
            }
        }
        finally {
            if ($null -ne $smKey) { $smKey.Close() }
            if ($null -ne $baseKey) { $baseKey.Close() }
        }
    }

    foreach ($entry in @($PendingFileRenameOperations)) {
        if (-not [string]::IsNullOrWhiteSpace($entry) -and $entry -match '(?i)(?:phdskmnt\.sys|phdskmnt|\\AIM Toolkit\\)') {
            return $true
        }
    }

    # 2. If mount already succeeded and no phdskmnt replacement is pending, no reboot needed
    if ($MountSucceeded) {
        return $false
    }

    # 3. Mount failed: check if phdskmnt driver is not running or PnP reports ConfigManagerErrorCode=14 (CM_PROB_NEED_RESTART)
    if ($null -eq $PhdskmntStatus) {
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

# ==============================================================================
# AIM Toolkit Verification, Installation & Service Management
# ==============================================================================

function Test-AimAuthenticodeSubject {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [Parameter(Mandatory = $true)]
        [string]$ExpectedCommonName
    )

    if (-not [System.IO.File]::Exists($FilePath)) {
        throw "Required signed binary missing: '${FilePath}'."
    }

    $sig = Get-AuthenticodeSignature -LiteralPath $FilePath
    if ($null -eq $sig -or $sig.Status -ne [System.Management.Automation.SignatureStatus]::Valid) {
        $statusStr = if ($null -ne $sig) { [string]$sig.Status } else { 'Null' }
        throw "Authenticode signature verification failed for '${FilePath}' (Status=${statusStr})."
    }
    if ($null -eq $sig.SignerCertificate -or [string]::IsNullOrWhiteSpace($sig.SignerCertificate.Subject)) {
        throw "Authenticode signature for '${FilePath}' is missing SignerCertificate Subject."
    }

    $escapedCn = [regex]::Escape($ExpectedCommonName)
    $subject = [string]$sig.SignerCertificate.Subject
    if ($subject -notmatch "(?i)(?:^|,\s*)CN=`"?${escapedCn}`"?(?:,|$)") {
        throw "Authenticode signer mismatch for '${FilePath}': expected CN='${ExpectedCommonName}', got '${subject}'."
    }
}

function Ensure-AimTkRdService {
    [CmdletBinding()]
    param()

    $svc = Get-Service -Name 'AIMtkRD' -ErrorAction SilentlyContinue
    if ($null -ne $svc) {
        return
    }

    $scExe = Get-System32ToolPath -ToolName 'sc.exe'
    $ramDiskUiExe = [System.IO.Path]::Combine($script:DefaultAimInstallDir, 'RamDiskUI.exe')
    if (-not [System.IO.File]::Exists($ramDiskUiExe)) {
        throw "Cannot create AIMtkRD service: '${ramDiskUiExe}' was not found."
    }

    $binPathVal = "`"${ramDiskUiExe}`" SVC"
    $res = Invoke-NativeProcess -FilePath $scExe -Arguments @(
        'create',
        'AIMtkRD',
        'binPath=', $binPathVal,
        'start=', 'auto',
        'depend=', 'phdskmnt',
        'obj=', 'LocalSystem',
        'DisplayName=', 'AIM Toolkit RamDisk starter'
    )
    if ($res.ExitCode -ne 0) {
        throw "sc.exe create AIMtkRD failed (exit $($res.ExitCode)): $($res.StdOut) $($res.StdErr)"
    }

    # Best-effort service description
    Invoke-NativeProcess -FilePath $scExe -Arguments @(
        'description',
        'AIMtkRD',
        'Mounts a RamDisk at system startup.'
    ) | Out-Null
}

function Assert-AimToolkitInstalled {
    [CmdletBinding()]
    param()

    foreach ($bin in $script:AimCoreBinaries) {
        $p = [System.IO.Path]::Combine($script:DefaultAimInstallDir, $bin)
        if (-not [System.IO.File]::Exists($p)) {
            throw "AIM Toolkit binary missing: '${p}'. Install AIM Toolkit first."
        }
    }

    $drv = Get-Service -Name 'phdskmnt' -ErrorAction SilentlyContinue
    if ($null -eq $drv) {
        throw 'AIM Toolkit driver service "phdskmnt" is not registered.'
    }
}

function Expand-VerifiedAimPackage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$InstallerPath,

        [Parameter(Mandatory = $true)]
        [string]$ExpectedSha256
    )

    $safeInstaller = Assert-SafeLocalPathChain -Path $InstallerPath -AllowedExtensions @('.zip', '.cab')
    $expectedHashLower = Assert-ValidSha256 -Sha256 $ExpectedSha256

    # Re-verify SHA-256 directly on the validated local file before staging
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = $null
    try {
        $fs = [System.IO.File]::Open($safeInstaller, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
        $hashBytes = $sha.ComputeHash($fs)
        $actualHash = ([System.BitConverter]::ToString($hashBytes) -replace '-', '').ToLowerInvariant()
    }
    finally {
        if ($null -ne $fs) { $fs.Dispose() }
        $sha.Dispose()
    }

    if ($actualHash -ne $expectedHashLower) {
        throw "SHA-256 mismatch for '${safeInstaller}': expected '${expectedHashLower}', got '${actualHash}'."
    }

    $tempBase = [System.IO.Path]::GetTempPath()
    $runId = [guid]::NewGuid().ToString('N')
    $stageDir = [System.IO.Path]::Combine($tempBase, "aim-stage-${runId}")
    $extractDir = [System.IO.Path]::Combine($tempBase, "aim-extract-${runId}")

    $succeeded = $false
    try {
        [void][System.IO.Directory]::CreateDirectory($stageDir)
        [void][System.IO.Directory]::CreateDirectory($extractDir)

        $ext = [System.IO.Path]::GetExtension($safeInstaller).ToLowerInvariant()
        $stagedArchive = [System.IO.Path]::Combine($stageDir, "installer${ext}")
        [System.IO.File]::Copy($safeInstaller, $stagedArchive, $true)

        # Strip Mark-of-the-Web (:Zone.Identifier ADS) if present
        Remove-Item -LiteralPath $stagedArchive -Stream 'Zone.Identifier' -ErrorAction SilentlyContinue

        $cabPath = ''
        if ($ext -eq '.zip') {
            Add-Type -AssemblyName System.IO.Compression
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            $zip = [System.IO.Compression.ZipFile]::OpenRead($stagedArchive)
            try {
                $cabEntry = $null
                foreach ($entry in $zip.Entries) {
                    $resolvedEntry = Test-ZipEntrySafePath -EntryFullName $entry.FullName -DestinationRoot $stageDir
                    $entryLeaf = [System.IO.Path]::GetFileName($resolvedEntry)
                    if (-not [string]::IsNullOrEmpty($entryLeaf) -and $entryLeaf.Equals('files.cab', [System.StringComparison]::OrdinalIgnoreCase)) {
                        if ($null -eq $cabEntry -or $entry.FullName.Equals('files.cab', [System.StringComparison]::OrdinalIgnoreCase)) {
                            $cabEntry = $entry
                        }
                    }
                }
                if ($null -eq $cabEntry) {
                    throw "ZIP archive '${safeInstaller}' does not contain files.cab."
                }

                $cabPath = [System.IO.Path]::Combine($stageDir, 'files.cab')
                $entryStream = $cabEntry.Open()
                $outStream = [System.IO.File]::Create($cabPath)
                try {
                    $entryStream.CopyTo($outStream)
                }
                finally {
                    $outStream.Dispose()
                    $entryStream.Dispose()
                }
            }
            finally {
                $zip.Dispose()
            }
        }
        else {
            $cabPath = $stagedArchive
        }

        # Synchronous CUI extraction via expand.exe -F:* (preserves directory tree)
        $expandExe = Get-System32ToolPath -ToolName 'expand.exe'
        $expandRes = Invoke-NativeProcess -FilePath $expandExe -Arguments @($cabPath, '-F:*', $extractDir) -TimeoutMs 120000
        if ($expandRes.ExitCode -ne 0) {
            throw "expand.exe failed extracting '${cabPath}' (exit $($expandRes.ExitCode)): $($expandRes.StdOut) $($expandRes.StdErr)"
        }

        $extractedConfigExe = [System.IO.Path]::Combine($extractDir, 'config.exe')
        $extractedSys = [System.IO.Path]::Combine($extractDir, 'driver\Win10\x64\phdskmnt.sys')
        if (-not [System.IO.File]::Exists($extractedConfigExe)) {
            throw "Extracted AIM package missing 'config.exe' at '${extractedConfigExe}'."
        }
        if (-not [System.IO.File]::Exists($extractedSys)) {
            throw "Extracted AIM package missing driver at '${extractedSys}'."
        }

        # Verify Authenticode on extracted signed binaries & driver
        foreach ($arsenalBin in @('aim_ll.exe', 'aim_cli.exe', 'aimapi.dll')) {
            $match = Get-ChildItem -LiteralPath $extractDir -Filter $arsenalBin -File -Recurse | Select-Object -First 1
            if ($null -eq $match) {
                throw "Extracted AIM package missing signed binary '${arsenalBin}'."
            }
            Test-AimAuthenticodeSubject -FilePath $match.FullName -ExpectedCommonName 'Arsenal Consulting, Inc.'
        }
        Test-AimAuthenticodeSubject -FilePath $extractedSys -ExpectedCommonName 'Microsoft Windows Hardware Compatibility Publisher'

        $succeeded = $true
        return [pscustomobject]@{
            StageDir   = $stageDir
            ExtractDir = $extractDir
            ConfigExe  = $extractedConfigExe
        }
    }
    finally {
        if (-not $succeeded) {
            if ([System.IO.Directory]::Exists($extractDir)) {
                Remove-Item -LiteralPath $extractDir -Recurse -Force -ErrorAction SilentlyContinue
            }
            if ([System.IO.Directory]::Exists($stageDir)) {
                Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }
}

function Invoke-VerifiedAimInstaller {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [pscustomobject]$StagedPackage
    )

    $extractDir = [string]$StagedPackage.ExtractDir
    $stageDir = [string]$StagedPackage.StageDir
    $extractedConfigExe = [string]$StagedPackage.ConfigExe

    try {
        # Invoke config.exe via [System.Diagnostics.Process] with /UAC <configExe> /fullsilent
        $cfgRes = Invoke-NativeProcess -FilePath $extractedConfigExe -Arguments @(
            '/UAC',
            $extractedConfigExe,
            '/fullsilent',
            '/shortcuts_desktop:0',
            '/menu_entries:0'
        ) -WorkingDirectory $extractDir -TimeoutMs 180000
        if ($cfgRes.ExitCode -ne 0) {
            throw "AIM config.exe installer failed (exit $($cfgRes.ExitCode)): $($cfgRes.StdOut) $($cfgRes.StdErr)"
        }

        # Independently verify installed binaries, Uninstall key, and phdskmnt driver
        Assert-AimToolkitInstalled

        $baseKey = $null
        $uninstKey = $null
        try {
            $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
            $uninstKey = $baseKey.OpenSubKey($script:AimUninstallSubKey, $false)
            if ($null -eq $uninstKey) {
                throw "AIM Toolkit Uninstall registry key 'HKLM:\$($script:AimUninstallSubKey)' missing after installation."
            }
            $dispVer = [string]$uninstKey.GetValue('DisplayVersion', '')
            if ([string]::IsNullOrWhiteSpace($dispVer)) {
                throw "AIM Toolkit DisplayVersion missing in 'HKLM:\$($script:AimUninstallSubKey)' after installation."
            }
            [Console]::Out.WriteLine("[cached-ram-build] AIM_INSTALLED VERSION=${dispVer}")
        }
        finally {
            if ($null -ne $uninstKey) { $uninstKey.Close() }
            if ($null -ne $baseKey) { $baseKey.Close() }
        }

        Ensure-AimTkRdService
    }
    finally {
        if (-not [string]::IsNullOrWhiteSpace($extractDir) -and [System.IO.Directory]::Exists($extractDir)) {
            Remove-Item -LiteralPath $extractDir -Recurse -Force -ErrorAction SilentlyContinue
        }
        if (-not [string]::IsNullOrWhiteSpace($stageDir) -and [System.IO.Directory]::Exists($stageDir)) {
            Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Install-AimToolkitFromPackage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$InstallerPath,

        [Parameter(Mandatory = $true)]
        [string]$ExpectedSha256
    )

    $staged = Expand-VerifiedAimPackage -InstallerPath $InstallerPath -ExpectedSha256 $ExpectedSha256
    try {
        Invoke-VerifiedAimInstaller -StagedPackage $staged
    }
    finally {
        if ($null -ne $staged) {
            if (-not [string]::IsNullOrWhiteSpace($staged.ExtractDir) -and [System.IO.Directory]::Exists($staged.ExtractDir)) {
                Remove-Item -LiteralPath $staged.ExtractDir -Recurse -Force -ErrorAction SilentlyContinue
            }
            if (-not [string]::IsNullOrWhiteSpace($staged.StageDir) -and [System.IO.Directory]::Exists($staged.StageDir)) {
                Remove-Item -LiteralPath $staged.StageDir -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }
}

# ==============================================================================
# Defender Exclusion & TRIM Checks
# ==============================================================================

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

function Set-DefenderPathExclusion {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DriveLetter,

        [Parameter(Mandatory = $false)]
        [switch]$Enable,

        [Parameter(Mandatory = $false)]
        [switch]$NonFatal
    )

    $upper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    if (-not (Test-DefenderAvailable)) {
        [Console]::Out.WriteLine("[cached-ram-build] Defender (WinDefend/MpPreference) not present; skipping exclusion for ${upper}:\.")
        return $false
    }

    $pathTarget = "${upper}:\"
    try {
        if ($Enable) {
            Add-MpPreference -ExclusionPath $pathTarget -ErrorAction Stop
            [Console]::Out.WriteLine("[cached-ram-build] Defender exclusion added for ${pathTarget}")
        }
        else {
            Remove-MpPreference -ExclusionPath $pathTarget -ErrorAction Stop
            [Console]::Out.WriteLine("[cached-ram-build] Defender exclusion removed for ${pathTarget}")
        }
        return $true
    }
    catch {
        $msg = $_.Exception.Message
        $isTamperOrAccess = ($msg -match '(?i)tamper|0x80070005|access is denied|unauthorized|not authorized|permission')
        if ($NonFatal -or $isTamperOrAccess) {
            Write-Warning "Defender exclusion change for '${pathTarget}' could not be applied (Tamper Protection / policy): ${msg}"
            return $false
        }
        throw
    }
}

function Test-TrimEnabledWarning {
    [CmdletBinding()]
    param()

    $baseKey = $null
    $fsKey = $null
    try {
        $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
        $fsKey = $baseKey.OpenSubKey($script:FileSystemSubKey, $false)
        if ($null -eq $fsKey) {
            return
        }

        foreach ($valName in @('NtfsDisableDeleteNotification', 'DisableDeleteNotification')) {
            $raw = $fsKey.GetValue($valName, $null)
            if ($null -ne $raw) {
                $num = 0
                if ([int]::TryParse([string]$raw, [ref]$num) -and $num -ne 0) {
                    Write-Warning "NTFS TRIM appears disabled (${valName}=${num} in HKLM:\$($script:FileSystemSubKey)); RAMDisk space reclamation on delete may be degraded."
                }
            }
        }
    }
    finally {
        if ($null -ne $fsKey) { $fsKey.Close() }
        if ($null -ne $baseKey) { $baseKey.Close() }
    }
}

# ==============================================================================
# Core Actions: Mount, Dismount, Rebuild, UninstallAll
# ==============================================================================

function Invoke-DismountAimVolume {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DriveLetter,

        [Parameter(Mandatory = $false)]
        [switch]$Force
    )

    $upper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    $rootPath = "${upper}:\"
    $aimLl = [System.IO.Path]::Combine($script:DefaultAimInstallDir, 'aim_ll.exe')

    $driveMounted = [System.IO.Directory]::Exists($rootPath)
    $ramDynPids = @(Get-TargetRamDynProcessIds -DriveLetter $upper)
    $aimListed = $false

    if ([System.IO.File]::Exists($aimLl)) {
        $listRes = Invoke-NativeProcess -FilePath $aimLl -Arguments @('-l') -TimeoutMs 15000
        $listText = ($listRes.StdOut + "`n" + $listRes.StdErr)
        if ($listText -match "(?im)Mounted at\s+${upper}:\\") {
            $aimListed = $true
        }
    }

    if ($driveMounted -or $aimListed -or $ramDynPids.Count -gt 0) {
        if (-not [System.IO.File]::Exists($aimLl)) {
            throw "Cannot dismount ${upper}:: '${aimLl}' not found."
        }

        $dismountRes = Invoke-NativeProcess -FilePath $aimLl -Arguments @('-d', '-m', "${upper}:") -TimeoutMs 30000
        if ($dismountRes.ExitCode -ne 0) {
            if ($Force) {
                Write-Warning "Graceful dismount (-d) failed for ${upper}: (exit $($dismountRes.ExitCode)); retrying with forced dismount (-D)."
                $forceRes = Invoke-NativeProcess -FilePath $aimLl -Arguments @('-D', '-m', "${upper}:") -TimeoutMs 30000
                if ($forceRes.ExitCode -ne 0) {
                    throw "Forced dismount (-D) failed for ${upper}: (exit $($forceRes.ExitCode)): $($forceRes.StdOut) $($forceRes.StdErr)"
                }
            }
            else {
                throw "Failed to dismount ${upper}: cleanly (exit $($dismountRes.ExitCode)); open handles may be locking the volume. $($dismountRes.StdErr)"
            }
        }

        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $cleanExit = $false
        while ($sw.Elapsed.TotalSeconds -lt 15) {
            $stillDir = [System.IO.Directory]::Exists($rootPath)
            $stillPids = @(Get-TargetRamDynProcessIds -DriveLetter $upper)
            if ((-not $stillDir) -and ($stillPids.Count -eq 0)) {
                $cleanExit = $true
                break
            }
            Start-Sleep -Milliseconds 200
        }
        $sw.Stop()

        if (-not $cleanExit) {
            $remPids = @(Get-TargetRamDynProcessIds -DriveLetter $upper)
            throw "Timed out waiting for ${upper}:\ (${rootPath} exists=$([System.IO.Directory]::Exists($rootPath))) and RamDyn.exe (PIDs=$($remPids -join ',')) to exit after dismount."
        }
    }

    # Best-effort Defender exclusion removal
    Set-DefenderPathExclusion -DriveLetter $upper -Enable:$false -NonFatal | Out-Null

    # Scoped registry cleanup (deletes <Upper>_* and unprefixed ONLY if WantedDrive == [int][char]$upper)
    Remove-AimDriveRegistryKeys -DriveLetter $upper | Out-Null
}

function Invoke-MountAimVolume {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DriveLetter,

        [Parameter(Mandatory = $true)]
        [int]$SizeGB,

        [Parameter(Mandatory = $true)]
        [int]$Dynamic,

        [Parameter(Mandatory = $true)]
        [int]$BlockSizeExp,

        [Parameter(Mandatory = $true)]
        [string]$Label,

        [Parameter(Mandatory = $true)]
        [string]$UserSid,

        [Parameter(Mandatory = $true)]
        [int]$WaitTimeoutSec,

        [Parameter(Mandatory = $true)]
        [int]$DefenderExclusionFlag
    )

    $upper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    $validLabel = Assert-ValidVolumeLabel -VolumeLabel $Label
    $validSid = Assert-ValidUserSid -Sid $UserSid
    Assert-StaticCommitHeadroom -SizeGB $SizeGB -Dynamic $Dynamic
    Assert-AimToolkitInstalled
    Ensure-AimTkRdService

    $rootPath = "${upper}:\"
    $existingDrive = @([System.IO.DriveInfo]::GetDrives() | Where-Object { $_.Name.Equals($rootPath, [System.StringComparison]::OrdinalIgnoreCase) })
    if ([System.IO.Directory]::Exists($rootPath) -or $existingDrive.Count -gt 0) {
        throw "Target drive ${rootPath} is already occupied."
    }

    Write-AimDriveRegistryKeys `
        -DriveLetter $upper `
        -SizeGB $SizeGB `
        -Dynamic $Dynamic `
        -BlockSizeExp $BlockSizeExp `
        -Label $validLabel | Out-Null

    $scExe = Get-System32ToolPath -ToolName 'sc.exe'
    $shwSvc = Get-Service -Name 'ShellHWDetection' -ErrorAction SilentlyContinue
    $shwWasRunning = ($null -ne $shwSvc -and $shwSvc.Status -eq [System.ServiceProcess.ServiceControllerStatus]::Running)

    $mountSucceeded = $false
    try {
        if ($null -ne $shwSvc) {
            $cfgRes = Invoke-NativeProcess -FilePath $scExe -Arguments @('config', 'ShellHWDetection', 'start=', 'demand') -TimeoutMs 15000
            if ($cfgRes.ExitCode -ne 0) {
                Write-Warning "sc.exe config ShellHWDetection start= demand returned exit $($cfgRes.ExitCode): $($cfgRes.StdErr)"
            }
            if ($shwWasRunning) {
                Stop-Service -Name 'ShellHWDetection' -Force -ErrorAction SilentlyContinue
            }
        }

        # Wait briefly if AIMtkRD is still settling from a previous mount
        $settleWatch = [System.Diagnostics.Stopwatch]::StartNew()
        while ($settleWatch.Elapsed.TotalSeconds -lt 5) {
            $aimSvc = Get-Service -Name 'AIMtkRD' -ErrorAction Stop
            if ($aimSvc.Status -eq [System.ServiceProcess.ServiceControllerStatus]::Stopped) {
                break
            }
            Start-Sleep -Milliseconds 150
        }
        $settleWatch.Stop()

        # 0-arg Start-Service AIMtkRD (empirically verified in Phase 0 for Session-0 mount)
        try {
            Start-Service -Name 'AIMtkRD' -ErrorAction Stop
        }
        catch {
            Write-Warning "Start-Service AIMtkRD raised: $($_.Exception.Message)"
        }

        $mountWatch = [System.Diagnostics.Stopwatch]::StartNew()
        while ($mountWatch.Elapsed.TotalSeconds -lt $WaitTimeoutSec) {
            if ([System.IO.Directory]::Exists($rootPath)) {
                try {
                    $di = New-Object System.IO.DriveInfo($rootPath)
                    if ($di.IsReady -and $di.DriveFormat -eq 'NTFS') {
                        $probePath = [System.IO.Path]::Combine($rootPath, "._crb_mount_probe_$([guid]::NewGuid().ToString('N')).tmp")
                        [System.IO.File]::WriteAllText($probePath, 'ok')
                        $readBack = [System.IO.File]::ReadAllText($probePath)
                        [System.IO.File]::Delete($probePath)
                        if ($readBack -eq 'ok') {
                            $mountSucceeded = $true
                            break
                        }
                    }
                }
                catch {
                    # Volume still formatting or settling
                }
            }
            Start-Sleep -Milliseconds 200
        }
        $mountWatch.Stop()
    }
    finally {
        if ($shwWasRunning) {
            try {
                $curShw = Get-Service -Name 'ShellHWDetection' -ErrorAction SilentlyContinue
                if ($null -ne $curShw -and $curShw.Status -ne [System.ServiceProcess.ServiceControllerStatus]::Running) {
                    Start-Service -Name 'ShellHWDetection' -ErrorAction SilentlyContinue
                }
            }
            catch {}
        }
    }

    if (Test-AimRebootRequired -MountSucceeded:$mountSucceeded) {
        [Console]::Out.WriteLine('[cached-ram-build] STATUS=REBOOT_REQUIRED')
        return 0
    }

    if (-not $mountSucceeded) {
        throw "Timed out after ${WaitTimeoutSec}s waiting for ${rootPath} to mount as writable NTFS."
    }

    # Grant root ACL without /T (System Volume Information fails /T)
    $icaclsExe = Get-System32ToolPath -ToolName 'icacls.exe'
    $aclRes = Invoke-NativeProcess -FilePath $icaclsExe -Arguments @($rootPath, '/grant', "*${validSid}:(OI)(CI)F") -TimeoutMs 30000
    if ($aclRes.ExitCode -ne 0) {
        throw "icacls.exe failed granting permissions on '${rootPath}' for SID '${validSid}' (exit $($aclRes.ExitCode)): $($aclRes.StdOut) $($aclRes.StdErr)"
    }

    Test-TrimEnabledWarning

    if ($DefenderExclusionFlag -eq 1) {
        Set-DefenderPathExclusion -DriveLetter $upper -Enable:$true -NonFatal | Out-Null
    }

    [Console]::Out.WriteLine("[cached-ram-build] STATUS=OK DRIVE=${upper}:")
    return 0
}

function Invoke-CleanupEmptyAimServices {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ScExe
    )

    $aimSvc = Get-Service -Name 'AIMtkRD' -ErrorAction SilentlyContinue
    if ($null -ne $aimSvc) {
        if ($aimSvc.Status -ne [System.ServiceProcess.ServiceControllerStatus]::Stopped) {
            Stop-Service -Name 'AIMtkRD' -Force -ErrorAction SilentlyContinue
        }
        $delSvc = Invoke-NativeProcess -FilePath $ScExe -Arguments @('delete', 'AIMtkRD') -TimeoutMs 15000
        if ($delSvc.ExitCode -ne 0) {
            Write-Warning "sc.exe delete AIMtkRD returned exit $($delSvc.ExitCode): $($delSvc.StdErr)"
        }
    }

    $shwSvc = Get-Service -Name 'ShellHWDetection' -ErrorAction SilentlyContinue
    if ($null -ne $shwSvc) {
        Invoke-NativeProcess -FilePath $ScExe -Arguments @('config', 'ShellHWDetection', 'start=', 'auto') -TimeoutMs 15000 | Out-Null
        if ($shwSvc.Status -ne [System.ServiceProcess.ServiceControllerStatus]::Running) {
            Start-Service -Name 'ShellHWDetection' -ErrorAction SilentlyContinue
        }
    }
}

function Invoke-ProvisionerMain {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$BoundParams
    )

    if ([string]::IsNullOrWhiteSpace($Action)) {
        throw 'Missing required parameter -Action (expected: Install, Mount, Rebuild, SetDefenderExclusion, Unmount, UninstallAll).'
    }

    Initialize-HighIlHklmPath

    if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256) -and [string]::IsNullOrWhiteSpace($InstallerPath)) {
        throw '-ExpectedSha256 was provided without -InstallerPath.'
    }
    if (-not [string]::IsNullOrWhiteSpace($InstallerPath) -and ($Action -notin @('Install', 'Rebuild'))) {
        throw "-InstallerPath can only be used with -Action Install or -Action Rebuild (got '${Action}')."
    }
    if (-not [string]::IsNullOrWhiteSpace($InstallerPath) -and [string]::IsNullOrWhiteSpace($ExpectedSha256)) {
        throw '-ExpectedSha256 is required whenever -InstallerPath is provided.'
    }
    if ($UpdateOnly -and $Action -ne 'Install') {
        throw "-UpdateOnly can only be used with -Action Install (got '${Action}')."
    }
    if ($UpdateOnly -and [string]::IsNullOrWhiteSpace($InstallerPath)) {
        throw '-InstallerPath and -ExpectedSha256 are required when -UpdateOnly is specified.'
    }

    $scExe = Get-System32ToolPath -ToolName 'sc.exe'

    switch ($Action) {
        'Install' {
            if ($UpdateOnly) {
                $driveUpper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
                Install-AimToolkitFromPackage -InstallerPath $InstallerPath -ExpectedSha256 $ExpectedSha256
                if (Test-AimRebootRequired -MountSucceeded:$true) {
                    [Console]::Out.WriteLine('[cached-ram-build] STATUS=REBOOT_REQUIRED')
                    return 0
                }
                [Console]::Out.WriteLine('[cached-ram-build] STATUS=OK UPDATE_ONLY=1')
                return 0
            }

            $driveUpper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
            $validLabel = Assert-ValidVolumeLabel -VolumeLabel $Label
            $validSid = Assert-ValidUserSid -Sid $UserSid
            Assert-StaticCommitHeadroom -SizeGB $SizeGB -Dynamic $Dynamic

            $existingInstallDrive = @([System.IO.DriveInfo]::GetDrives() | Where-Object { $_.Name.Equals("${driveUpper}:\", [System.StringComparison]::OrdinalIgnoreCase) })
            if ([System.IO.Directory]::Exists("${driveUpper}:\") -or $existingInstallDrive.Count -gt 0) {
                throw "Target drive ${driveUpper}:\ is already occupied."
            }

            if (-not [string]::IsNullOrWhiteSpace($InstallerPath)) {
                Install-AimToolkitFromPackage -InstallerPath $InstallerPath -ExpectedSha256 $ExpectedSha256
                if (Test-AimRebootRequired -MountSucceeded:$true) {
                    [Console]::Out.WriteLine('[cached-ram-build] STATUS=REBOOT_REQUIRED')
                    return 0
                }
            }

            return (Invoke-MountAimVolume `
                -DriveLetter $driveUpper `
                -SizeGB $SizeGB `
                -Dynamic $Dynamic `
                -BlockSizeExp $BlockSizeExp `
                -Label $validLabel `
                -UserSid $validSid `
                -WaitTimeoutSec $WaitTimeoutSec `
                -DefenderExclusionFlag $SetDefenderExclusion)
        }

        'Mount' {
            $driveUpper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
            $validLabel = Assert-ValidVolumeLabel -VolumeLabel $Label
            $validSid = Assert-ValidUserSid -Sid $UserSid
            Assert-StaticCommitHeadroom -SizeGB $SizeGB -Dynamic $Dynamic

            return (Invoke-MountAimVolume `
                -DriveLetter $driveUpper `
                -SizeGB $SizeGB `
                -Dynamic $Dynamic `
                -BlockSizeExp $BlockSizeExp `
                -Label $validLabel `
                -UserSid $validSid `
                -WaitTimeoutSec $WaitTimeoutSec `
                -DefenderExclusionFlag $SetDefenderExclusion)
        }

        'Rebuild' {
            $driveUpper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
            $oldUpper = if ([string]::IsNullOrWhiteSpace($OldDriveLetter)) {
                $driveUpper
            }
            else {
                Assert-ValidDriveLetter -Letter $OldDriveLetter -ParameterName 'OldDriveLetter'
            }
            $validLabel = Assert-ValidVolumeLabel -VolumeLabel $Label
            $validSid = Assert-ValidUserSid -Sid $UserSid
            Assert-StaticCommitHeadroom -SizeGB $SizeGB -Dynamic $Dynamic

            $existingRebuildDrive = @([System.IO.DriveInfo]::GetDrives() | Where-Object { $_.Name.Equals("${driveUpper}:\", [System.StringComparison]::OrdinalIgnoreCase) })
            if (($driveUpper -ne $oldUpper) -and ([System.IO.Directory]::Exists("${driveUpper}:\") -or $existingRebuildDrive.Count -gt 0)) {
                throw "Target new drive ${driveUpper}:\ is already occupied."
            }

            # Validate & stage package (or verify installed AIM) BEFORE dismounting old drive
            $stagedPkg = $null
            if (-not [string]::IsNullOrWhiteSpace($InstallerPath)) {
                $stagedPkg = Expand-VerifiedAimPackage -InstallerPath $InstallerPath -ExpectedSha256 $ExpectedSha256
            }
            else {
                Assert-AimToolkitInstalled
            }

            try {
                # Abort before modifying new drive or installing if old drive fails to dismount
                Invoke-DismountAimVolume -DriveLetter $oldUpper -Force:$ForceDismount

                try {
                    if ($null -ne $stagedPkg) {
                        Invoke-VerifiedAimInstaller -StagedPackage $stagedPkg
                        if (Test-AimRebootRequired -MountSucceeded:$true) {
                            [Console]::Out.WriteLine('[cached-ram-build] STATUS=REBOOT_REQUIRED')
                            return 0
                        }
                    }

                    return (Invoke-MountAimVolume `
                        -DriveLetter $driveUpper `
                        -SizeGB $SizeGB `
                        -Dynamic $Dynamic `
                        -BlockSizeExp $BlockSizeExp `
                        -Label $validLabel `
                        -UserSid $validSid `
                        -WaitTimeoutSec $WaitTimeoutSec `
                        -DefenderExclusionFlag $SetDefenderExclusion)
                }
                catch {
                    [Console]::Out.WriteLine("[cached-ram-build] STATUS=UNMOUNTED OLD_DRIVE=${oldUpper}: NEW_DRIVE=${driveUpper}:")
                    throw
                }
            }
            finally {
                if ($null -ne $stagedPkg) {
                    if (-not [string]::IsNullOrWhiteSpace($stagedPkg.ExtractDir) -and [System.IO.Directory]::Exists($stagedPkg.ExtractDir)) {
                        Remove-Item -LiteralPath $stagedPkg.ExtractDir -Recurse -Force -ErrorAction SilentlyContinue
                    }
                    if (-not [string]::IsNullOrWhiteSpace($stagedPkg.StageDir) -and [System.IO.Directory]::Exists($stagedPkg.StageDir)) {
                        Remove-Item -LiteralPath $stagedPkg.StageDir -Recurse -Force -ErrorAction SilentlyContinue
                    }
                }
            }
        }

        'SetDefenderExclusion' {
            $driveUpper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
            Set-DefenderPathExclusion -DriveLetter $driveUpper -Enable:($SetDefenderExclusion -eq 1) | Out-Null
            [Console]::Out.WriteLine("[cached-ram-build] STATUS=OK DRIVE=${driveUpper}:")
            return 0
        }

        'Unmount' {
            $targetUpper = if (-not [string]::IsNullOrWhiteSpace($DriveLetter)) {
                Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
            }
            elseif (-not [string]::IsNullOrWhiteSpace($OldDriveLetter)) {
                Assert-ValidDriveLetter -Letter $OldDriveLetter -ParameterName 'OldDriveLetter'
            }
            else {
                throw 'DriveLetter (or OldDriveLetter) is required for Unmount.'
            }

            if ((-not [string]::IsNullOrWhiteSpace($DriveLetter)) -and (-not [string]::IsNullOrWhiteSpace($OldDriveLetter))) {
                $oldCheck = Assert-ValidDriveLetter -Letter $OldDriveLetter -ParameterName 'OldDriveLetter'
                if ($oldCheck -ne $targetUpper) {
                    throw "Ambiguous Unmount target: -DriveLetter '${targetUpper}' differs from -OldDriveLetter '${oldCheck}'."
                }
            }

            Invoke-DismountAimVolume -DriveLetter $targetUpper -Force:$ForceDismount

            $remaining = @(Get-OtherAimDisks -ExcludeDriveLetter $targetUpper)
            if ($remaining.Count -eq 0) {
                Invoke-CleanupEmptyAimServices -ScExe $scExe
            }

            [Console]::Out.WriteLine("[cached-ram-build] STATUS=OK UNMOUNTED=${targetUpper}:")
            return 0
        }

        'UninstallAll' {
            $shouldUninstallDriver = if ($BoundParams.ContainsKey('UninstallDriver')) {
                [bool]$UninstallDriver
            }
            else {
                $true
            }

            $targetUpper = ''
            if (-not [string]::IsNullOrWhiteSpace($DriveLetter)) {
                $targetUpper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
            }
            elseif (-not [string]::IsNullOrWhiteSpace($OldDriveLetter)) {
                $targetUpper = Assert-ValidDriveLetter -Letter $OldDriveLetter -ParameterName 'OldDriveLetter'
            }

            if ((-not [string]::IsNullOrWhiteSpace($DriveLetter)) -and (-not [string]::IsNullOrWhiteSpace($OldDriveLetter))) {
                $oldCheck = Assert-ValidDriveLetter -Letter $OldDriveLetter -ParameterName 'OldDriveLetter'
                if ($oldCheck -ne $targetUpper) {
                    throw "Ambiguous UninstallAll target: -DriveLetter '${targetUpper}' differs from -OldDriveLetter '${oldCheck}'."
                }
            }

            if ($shouldUninstallDriver) {
                $otherDisksBefore = @(Get-OtherAimDisks -ExcludeDriveLetter $targetUpper)
                if ($otherDisksBefore.Count -gt 0) {
                    $desc = ($otherDisksBefore | ForEach-Object { "$($_.Source):$($_.DriveLetter) ($($_.Detail))" }) -join '; '
                    throw "Refusing driver uninstall: other AIM RAMDisk(s) remain active or registered: ${desc}"
                }
            }

            if (-not [string]::IsNullOrEmpty($targetUpper)) {
                Invoke-DismountAimVolume -DriveLetter $targetUpper -Force:$ForceDismount
            }

            if ($shouldUninstallDriver) {
                $otherDisks = @(Get-OtherAimDisks)
                if ($otherDisks.Count -gt 0) {
                    $desc = ($otherDisks | ForEach-Object { "$($_.Source):$($_.DriveLetter) ($($_.Detail))" }) -join '; '
                    throw "Refusing driver uninstall: other AIM RAMDisk(s) remain active or registered: ${desc}"
                }

                $aimSvc = Get-Service -Name 'AIMtkRD' -ErrorAction SilentlyContinue
                if ($null -ne $aimSvc) {
                    if ($aimSvc.Status -ne [System.ServiceProcess.ServiceControllerStatus]::Stopped) {
                        Stop-Service -Name 'AIMtkRD' -Force -ErrorAction SilentlyContinue
                    }
                    Invoke-NativeProcess -FilePath $scExe -Arguments @('delete', 'AIMtkRD') -TimeoutMs 15000 | Out-Null
                }

                $installedConfigExe = [System.IO.Path]::Combine($script:DefaultAimInstallDir, 'config.exe')
                if ([System.IO.File]::Exists($installedConfigExe)) {
                    $uninstRes = Invoke-NativeProcess -FilePath $installedConfigExe -Arguments @(
                        '/UAC',
                        $installedConfigExe,
                        '/silentuninstall'
                    ) -WorkingDirectory $script:DefaultAimInstallDir -TimeoutMs 180000
                    if ($uninstRes.ExitCode -ne 0) {
                        throw "AIM config.exe /silentuninstall failed (exit $($uninstRes.ExitCode)): $($uninstRes.StdOut) $($uninstRes.StdErr)"
                    }
                }

                $shwSvc = Get-Service -Name 'ShellHWDetection' -ErrorAction SilentlyContinue
                if ($null -ne $shwSvc) {
                    Invoke-NativeProcess -FilePath $scExe -Arguments @('config', 'ShellHWDetection', 'start=', 'auto') -TimeoutMs 15000 | Out-Null
                    if ($shwSvc.Status -ne [System.ServiceProcess.ServiceControllerStatus]::Running) {
                        Start-Service -Name 'ShellHWDetection' -ErrorAction SilentlyContinue
                    }
                }

                if (Test-AimRebootRequired -MountSucceeded:$true) {
                    [Console]::Out.WriteLine('[cached-ram-build] STATUS=REBOOT_REQUIRED')
                    return 0
                }
            }
            else {
                $remaining = @(Get-OtherAimDisks -ExcludeDriveLetter $targetUpper)
                if ($remaining.Count -eq 0) {
                    Invoke-CleanupEmptyAimServices -ScExe $scExe
                }
            }

            [Console]::Out.WriteLine('[cached-ram-build] STATUS=OK UNINSTALLED=1')
            return 0
        }
    }

    return 0
}

# ==============================================================================
# Dot-Source Guard & Entrypoint
# ==============================================================================

if ($MyInvocation.InvocationName -ne '.') {
    $exitCode = 1
    try {
        $exitCode = [int](Invoke-ProvisionerMain -BoundParams $PSBoundParameters)
    }
    catch {
        [Console]::Error.WriteLine("[cached-ram-build] ERROR: $($_.Exception.Message)")
        $exitCode = 1
    }
    exit $exitCode
}
