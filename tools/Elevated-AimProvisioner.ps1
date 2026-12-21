#Requires -Version 5.1
<#
.SYNOPSIS
    Self-contained High-IL provisioner for AIM Toolkit RAMDisks.

.DESCRIPTION
    Executes administrative AIM Toolkit operations in a single High-IL UAC invocation:
      - Install              : Optional offline/verified AIM Toolkit install (-UpdateOnly skips mount & makes -DriveLetter optional) + AIMtkRD setup + mount + ACL + optional Defender exclusion
      - Mount                : Write <Letter>_* registry keys + ShellHWDetection suppression + 0-arg Start-Service AIMtkRD + ACL + optional Defender exclusion
      - Rebuild              : Unified 4-step migration & rebuild (optional TempRamDisk/OnDisk staging + dismount old + optional AIM upgrade + mount new + restore + cleanup)
      - SetDefenderExclusion : Toggle Windows Defender exclusion on <Drive>:\ without wipe (verified active AIM volume only)
      - SetVolumeLabel       : Update volume label in-place (Set-Volume + HKLM:\SOFTWARE\AIM-tk\<L>_Label) without dismounting
      - MoveDriveLetter      : Direct 1-copy move to a new drive letter (mount new + robocopy + dismount old)
      - Unmount              : Dismount <Drive>: + verify RamDyn.exe exit + clean <Letter>_* keys (+ unprefixed only if matching) + cleanup AIMtkRD if 0 disks remain
      - UninstallAll         : Optional unmount + multi-disk safety guard + config.exe /UAC /silentuninstall + ShellHWDetection original start-type restore

    Designed to run under AgentElevation Invoke-ElevatedRunner.ps1 (HKLM-only PATH, isolated TEMP).
    Zero relative dot-sourcing; zero [bool] parameters ([switch]/[int]/[string] only).
    Dot-sourcing this script skips top-level execution so pure helper functions can be unit-tested non-elevated.
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory = $false)]
    [ValidateSet('Install', 'Mount', 'Rebuild', 'SetDefenderExclusion', 'SetVolumeLabel', 'MoveDriveLetter', 'Unmount', 'UninstallAll')]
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
    [switch]$UpdateOnly,

    [Parameter(Mandatory = $false)]
    [switch]$AllowUnpinnedInstaller,

    [Parameter(Mandatory = $false)]
    [switch]$RefreshTrustedAimHashes,

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$ExpectedInstalledDigest = '',

    [Parameter(Mandatory = $false)]
    [switch]$CleanReinstall,

    [Parameter(Mandatory = $false)]
    [ValidateSet('None', 'TempRamDisk', 'OnDisk')]
    [string]$MigrationMode = 'None',

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$StagingDir = '',

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$TempRelPath = '',

    [Parameter(Mandatory = $false)]
    [ValidateRange(0, 128)]
    [int]$OldSizeGB = 0,

    [Parameter(Mandatory = $false)]
    [switch]$DismountOtherAimDisks
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ==============================================================================
# Constants (Self-Contained, Zero Relative Dot-Sourcing)
# ==============================================================================

$script:AimRegSubKey = 'SOFTWARE\AIM-tk'
$script:AimUninstallSubKey = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\AIM-tk'
$script:TrustedAimRegSubKey = 'SOFTWARE\CachedRamBuild\TrustedAimDigests'
$script:SessionManagerSubKey = 'SYSTEM\CurrentControlSet\Control\Session Manager'
$script:FileSystemSubKey = 'SYSTEM\CurrentControlSet\Control\FileSystem'
$script:ShellHwServiceSubKey = 'SYSTEM\CurrentControlSet\Services\ShellHWDetection'
$script:CrbOrigShellHwValueName = 'CrbOrigShellHWStart'
$script:ProvisionerActiveMutexName = 'Antigravity-CRB-Provisioner-Active'
$script:DefaultAimInstallDir = [System.IO.Path]::Combine([System.Environment]::GetFolderPath('ProgramFiles'), 'AIM Toolkit')
$script:PinnedAimVersion = '20260420'
$script:PinnedAimInstallerSha256 = '83B88E533DD10917EE38E6B2DE3181C7DABB830C9AFC76CEA366DDC662BBC400'
$script:PinnedAimInstalledFiles = @{
    'aim_cli.exe'         = '28986A8432CD4612A29F9EDDD01F41F364C9DDF658F38BDBB69FEA585058FA15'
    'aim_ll.exe'          = '667F63680654184998232D599E508D46EE16EBC4EA81580D0C3DEBB9882CE607'
    'aimapi.dll'          = '7DCA99ED272E1FFFCAD79D0A068A24E95057C28E2D3BA2EF5485617C5AF7B575'
    'aimtk-dlg.exe'       = '096293F2B09E3FAD98271506B534C9BF67AD4428083DBE776E46AB6DB329969D'
    'aimtk-svc.exe'       = 'F2E0F0D029A6C1DD551136F2E68FEA3CB4DA82026844235DE8443FCFD8827219'
    'config.exe'          = '75FA96818D6122FD2F6496D168ADD83637E4D62B8F8FE293A8C4D1B5950D802D'
    'driver:phdskmnt.sys' = '3C23DF3D22D2BD9ED34F4BBD12713EF9ADB131B6178F88C0CD3DBFCBDA9DF6F9'
    'mountimg.exe'        = '7169EA487B8F9787D615AE709C3D82B4EEE5D6850E113A07AF586D0C17AE44D9'
    'ramdiskui.exe'       = '294C6FEB7A7B5C4BD0A24BB855F05605D03540C47F40D0CA4761B8C7489A94C7'
    'ramdyn.exe'          = 'D3AD871D5FA825CA93E52EA133F8F66101267859D30F58BC3F7CA87E5AAAED8B'
}
$script:AimCoreBinaries = @('aim_ll.exe', 'aimapi.dll', 'RamDiskUI.exe', 'RamDyn.exe', 'config.exe')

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

function Assert-SafeOptionalTempRelPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$TempRelPath = ''
    )

    if ([string]::IsNullOrWhiteSpace($TempRelPath)) {
        return ''
    }

    if ($TempRelPath -match '[\x00-\x1F<>:"|?*]') {
        throw "Invalid -TempRelPath '${TempRelPath}': contains forbidden control or path characters."
    }
    if ($TempRelPath.StartsWith('\') -or $TempRelPath.StartsWith('/') -or $TempRelPath.EndsWith('\') -or $TempRelPath.EndsWith('/')) {
        throw "Invalid -TempRelPath '${TempRelPath}': leading or trailing slashes are forbidden."
    }
    if ($TempRelPath.StartsWith('-')) {
        throw "Invalid -TempRelPath '${TempRelPath}': leading '-' is forbidden."
    }

    $norm = $TempRelPath -replace '/', '\'
    $segments = $norm.Split([char[]]@('\'), [System.StringSplitOptions]::None)
    foreach ($seg in $segments) {
        if ([string]::IsNullOrWhiteSpace($seg) -or $seg -eq '.' -or $seg -eq '..') {
            throw "Invalid -TempRelPath '${TempRelPath}': empty, '.' or '..' path segments are forbidden."
        }
        if ($seg.StartsWith('-')) {
            throw "Invalid -TempRelPath '${TempRelPath}': segment '${seg}' must not start with '-'."
        }
    }

    return $norm
}

function Test-VolumeHasUserData {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DriveLetter,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$TempRelPath = ''
    )

    $upper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    $relTemp = Assert-SafeOptionalTempRelPath -TempRelPath $TempRelPath
    $rootPath = "${upper}:\"
    if (-not [System.IO.Directory]::Exists($rootPath)) {
        return $false
    }

    $excludedDirs = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    [void]$excludedDirs.Add("${upper}:\System Volume Information")
    [void]$excludedDirs.Add("${upper}:\`$RECYCLE.BIN")
    if (-not [string]::IsNullOrWhiteSpace($relTemp)) {
        [void]$excludedDirs.Add("${upper}:\${relTemp}")
    }

    $stack = New-Object System.Collections.Generic.Stack[System.IO.DirectoryInfo]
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
                return $true
            }
        }
    }

    return $false
}

function Get-SpareTempDriveLetter {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [string[]]$ExcludeLetters = @()
    )

    if (-not ('CrbProvDosDeviceQuery' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class CrbProvDosDeviceQuery {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern uint QueryDosDeviceW(string lpDeviceName, char[] lpTargetPath, uint ucchMax);
}
'@ -ErrorAction Stop
    }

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
        $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
        try {
            $aimKey = $baseKey.OpenSubKey($script:AimRegSubKey, $false)
            if ($null -ne $aimKey) {
                try {
                    foreach ($vn in @($aimKey.GetValueNames())) {
                        if ($vn -match '\A([A-Za-z])_WantedDrive\z') {
                            [void]$used.Add($matches[1].ToUpperInvariant())
                        }
                        elseif ($vn -eq 'WantedDrive') {
                            $code = 0
                            if ([int]::TryParse([string]$aimKey.GetValue($vn, ''), [ref]$code) -and $code -ge 65 -and $code -le 90) {
                                [void]$used.Add(([char]$code).ToString().ToUpperInvariant())
                            }
                        }
                    }
                }
                finally {
                    $aimKey.Close()
                }
            }
        }
        finally {
            $baseKey.Close()
        }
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

    throw 'No spare drive letter is available for temporary migration RAMDisk.'
}

function Assert-SafeOnDiskStagingDir {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$StagingDir,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$OldDriveLetter = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$NewDriveLetter = ''
    )

    if ([string]::IsNullOrWhiteSpace($StagingDir)) {
        throw 'StagingDir must not be empty when -MigrationMode OnDisk is selected.'
    }
    if ($StagingDir.StartsWith('\\') -or $StagingDir -match '\A[A-Za-z][A-Za-z0-9+.-]*://') {
        throw "Unsafe -StagingDir '${StagingDir}': UNC paths, device paths, and URIs are forbidden."
    }
    if (-not [regex]::IsMatch($StagingDir, '\A[A-Za-z]:\\') -or -not [System.IO.Path]::IsPathRooted($StagingDir)) {
        throw "Unsafe -StagingDir '${StagingDir}': must be a rooted local drive path (e.g. C:\...)."
    }

    $rawParts = $StagingDir.Split([char[]]@('\', '/'), [System.StringSplitOptions]::RemoveEmptyEntries)
    if ($rawParts -contains '..') {
        throw "Unsafe -StagingDir '${StagingDir}': parent traversal '..' segments are forbidden."
    }

    $fullPath = [System.IO.Path]::GetFullPath($StagingDir)
    if ($fullPath.Length -gt 3) {
        $fullPath = $fullPath.TrimEnd('\')
    }

    $root = [System.IO.Path]::GetPathRoot($fullPath)
    if (-not [regex]::IsMatch($root, '\A[A-Za-z]:\\\z')) {
        throw "Unsafe -StagingDir '${StagingDir}': unsupported root '${root}'."
    }

    $rootLetter = $root.Substring(0, 1).ToUpperInvariant()
    if (-not ('CrbProvDosDeviceQuery' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class CrbProvDosDeviceQuery {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern uint QueryDosDeviceW(string lpDeviceName, char[] lpTargetPath, uint ucchMax);
}
'@ -ErrorAction SilentlyContinue | Out-Null
    }
    $lettersToCheck = New-Object System.Collections.Generic.List[string]
    $lettersToCheck.Add($rootLetter)
    try {
        if ('CrbProvDosDeviceQuery' -as [type]) {
            $dosBuf = New-Object char[] 512
            $dosLen = [CrbProvDosDeviceQuery]::QueryDosDeviceW("${rootLetter}:", $dosBuf, [uint32]$dosBuf.Length)
            if ($dosLen -gt 0) {
                $dosTarget = (New-Object string($dosBuf, 0, [int]$dosLen)).Split([char]0)[0]
                if ($dosTarget -match '\A\\\?\?\\([A-Za-z]):\\') {
                    $realLetter = $matches[1].ToUpperInvariant()
                    if ($realLetter -ne $rootLetter) {
                        $lettersToCheck.Add($realLetter)
                    }
                }
            }
        }
    }
    catch {}

    foreach ($chkLetter in $lettersToCheck) {
        if ((-not [string]::IsNullOrWhiteSpace($OldDriveLetter)) -and $chkLetter.Equals($OldDriveLetter.ToUpperInvariant(), [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Unsafe -StagingDir '${StagingDir}': staging directory resolves to source RAMDisk ${OldDriveLetter}:\."
        }
        if ((-not [string]::IsNullOrWhiteSpace($NewDriveLetter)) -and $chkLetter.Equals($NewDriveLetter.ToUpperInvariant(), [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Unsafe -StagingDir '${StagingDir}': staging directory resolves to target RAMDisk ${NewDriveLetter}:\."
        }

        $driveInfo = New-Object System.IO.DriveInfo("${chkLetter}:\")
        if ($driveInfo.DriveType -eq [System.IO.DriveType]::Network -or
            $driveInfo.DriveType -eq [System.IO.DriveType]::Unknown -or
            $driveInfo.DriveType -eq [System.IO.DriveType]::NoRootDirectory -or
            $driveInfo.DriveType -eq [System.IO.DriveType]::Ram -or
            ([int]$driveInfo.DriveType) -eq 6) {
            throw "Unsafe -StagingDir '${StagingDir}': disallowed drive type '$($driveInfo.DriveType)' on ${chkLetter}:\."
        }

        try {
            $vols = @(Get-CimInstance -ClassName Win32_Volume -Filter "DriveLetter='${chkLetter}:'" -ErrorAction SilentlyContinue)
            foreach ($v in $vols) {
                if ($null -ne $v -and $null -ne $v.DriveType -and ([int]$v.DriveType) -eq 6) {
                    throw "Unsafe -StagingDir '${StagingDir}': volume ${chkLetter}: is a RAMDisk (Win32_Volume.DriveType=6)."
                }
            }
        }
        catch {
            if ($_.Exception.Message -match 'RAMDisk|Unsafe -StagingDir') { throw }
        }

        try {
            $parts = @(Get-CimInstance -Namespace 'root\Microsoft\Windows\Storage' -ClassName MSFT_Partition -Filter "DriveLetter='${chkLetter}'" -ErrorAction SilentlyContinue)
            foreach ($pt in $parts) {
                if ($null -eq $pt) { continue }
                $disks = @(Get-CimInstance -Namespace 'root\Microsoft\Windows\Storage' -ClassName MSFT_Disk -Filter "Number=$($pt.DiskNumber)" -ErrorAction SilentlyContinue)
                foreach ($dk in $disks) {
                    if ($null -eq $dk) { continue }
                    $diskDesc = "$($dk.FriendlyName) $($dk.Model) $($dk.Manufacturer)"
                    if ($diskDesc -match '(?i)Arsenal|ImDisk|RAMDisk') {
                        throw "Unsafe -StagingDir '${StagingDir}': backing disk for ${chkLetter}: is a virtual RAMDisk ($($dk.FriendlyName))."
                    }
                }
            }
        }
        catch {
            if ($_.Exception.Message -match 'Unsafe -StagingDir') { throw }
        }
    }

    # Walk segments from root down through deepest existing ancestor; reject ReparsePoint on any existing ancestor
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

    $deepestExisting = $root
    foreach ($seg in $segments) {
        if ([System.IO.File]::Exists($seg)) {
            throw "Unsafe -StagingDir '${StagingDir}': '${seg}' is a regular file, expected directory."
        }
        if ([System.IO.Directory]::Exists($seg)) {
            $attrs = [System.IO.File]::GetAttributes($seg)
            if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Unsafe -StagingDir '${StagingDir}': ReparsePoint detected at ancestor '${seg}'."
            }
            $deepestExisting = $seg
        }
        else {
            break
        }
    }

    return [pscustomobject]@{
        StagingBase     = $fullPath
        DeepestExisting = $deepestExisting
        RootLetter      = $rootLetter
    }
}

function New-OnDiskStagingRunDir {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$StagingBase,

        [Parameter(Mandatory = $true)]
        [string]$UserSid
    )

    $validSid = Assert-ValidUserSid -Sid $UserSid
    if (-not [System.IO.Directory]::Exists($StagingBase)) {
        [void][System.IO.Directory]::CreateDirectory($StagingBase)
    }
    Assert-PathNotReparsePoint -Path $StagingBase -ExpectDirectory -Context 'On-disk staging base'

    $runName = 'crb-stage-' + [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss') + '-' + ([guid]::NewGuid().ToString('N').Substring(0, 8))
    $runDir = [System.IO.Path]::Combine($StagingBase, $runName)
    [void][System.IO.Directory]::CreateDirectory($runDir)

    $icaclsExe = Get-System32ToolPath -ToolName 'icacls.exe'
    $aclRes = Invoke-NativeProcess -FilePath $icaclsExe -Arguments @(
        $runDir,
        '/grant', '*S-1-5-18:(OI)(CI)F',
        '/grant', '*S-1-5-32-544:(OI)(CI)F',
        '/grant', "*${validSid}:(OI)(CI)F"
    ) -TimeoutMs 30000
    if ($aclRes.ExitCode -ne 0) {
        try { [System.IO.Directory]::Delete($runDir, $true) } catch {}
        throw "icacls.exe failed granting permissions on staging directory '${runDir}' (exit $($aclRes.ExitCode)): $($aclRes.StdOut) $($aclRes.StdErr)"
    }

    return $runDir
}

function Remove-OnDiskStagingRunDirSafe {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$RunStagingDir = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$BaseStagingDir = ''
    )

    if (-not [string]::IsNullOrWhiteSpace($RunStagingDir) -and [System.IO.Directory]::Exists($RunStagingDir)) {
        try {
            Clear-DirectoryContentsReparseSafe -Path $RunStagingDir
            [System.IO.Directory]::Delete($RunStagingDir, $false)
        }
        catch {
            Write-Warning "Failed removing on-disk staging directory '${RunStagingDir}': $($_.Exception.Message)"
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($BaseStagingDir) -and [System.IO.Directory]::Exists($BaseStagingDir)) {
        try {
            $fullBase = [System.IO.Path]::GetFullPath($BaseStagingDir).TrimEnd('\')
            $rootPath = [System.IO.Path]::GetPathRoot($fullBase).TrimEnd('\')
            if (-not $fullBase.Equals($rootPath, [System.StringComparison]::OrdinalIgnoreCase)) {
                $attrs = [System.IO.File]::GetAttributes($fullBase)
                if ((($attrs -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) -and
                    (([System.IO.Directory]::GetFileSystemEntries($fullBase)).Count -eq 0)) {
                    [System.IO.Directory]::Delete($fullBase, $false)
                }
            }
        }
        catch {}
    }
}

function Invoke-RobocopyMirror {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$SourceDir,

        [Parameter(Mandatory = $true)]
        [string]$DestDir,

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [string[]]$ExcludeDirs = @()
    )

    $robocopyExe = Get-System32ToolPath -ToolName 'robocopy.exe'
    $srcArg = if ($SourceDir -match '\A[A-Za-z]:\\?\z') { $SourceDir.Substring(0, 2).ToUpperInvariant() + '\' } else { $SourceDir.TrimEnd('\') }
    $dstArg = if ($DestDir -match '\A[A-Za-z]:\\?\z') { $DestDir.Substring(0, 2).ToUpperInvariant() + '\' } else { $DestDir.TrimEnd('\') }

    $rcArgs = New-Object System.Collections.Generic.List[string]
    $rcArgs.Add($srcArg)
    $rcArgs.Add($dstArg)
    $rcArgs.Add('/E')
    $rcArgs.Add('/COPY:DAT')
    $rcArgs.Add('/XJ')
    $rcArgs.Add('/R:1')
    $rcArgs.Add('/W:1')
    $rcArgs.Add('/MT:8')
    if ($null -ne $ExcludeDirs -and $ExcludeDirs.Count -gt 0) {
        $rcArgs.Add('/XD')
        foreach ($xd in $ExcludeDirs) {
            if (-not [string]::IsNullOrWhiteSpace($xd)) {
                $rcArgs.Add($xd)
            }
        }
    }

    $res = Invoke-NativeProcess -FilePath $robocopyExe -Arguments @($rcArgs.ToArray()) -TimeoutMs 0
    if ($res.ExitCode -lt 0 -or $res.ExitCode -ge 8) {
        throw "robocopy.exe failed copying '${srcArg}' -> '${dstArg}' (exit $($res.ExitCode)): $($res.StdOut) $($res.StdErr)"
    }
    return $res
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
                try {
                    $taskkillExe = Get-System32ToolPath -ToolName 'taskkill.exe'
                    if ([System.IO.File]::Exists($taskkillExe)) {
                        $tkPsi = New-Object System.Diagnostics.ProcessStartInfo
                        $tkPsi.FileName = $taskkillExe
                        $tkPsi.Arguments = "/T /F /PID $($proc.Id)"
                        $tkPsi.UseShellExecute = $false
                        $tkPsi.CreateNoWindow = $true
                        $tkProc = [System.Diagnostics.Process]::Start($tkPsi)
                        if ($null -ne $tkProc) {
                            try { [void]$tkProc.WaitForExit(5000) } finally { $tkProc.Dispose() }
                        }
                    }
                }
                catch {}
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

function Set-AimDriveLabelRegistry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DriveLetter,

        [Parameter(Mandatory = $true)]
        [string]$Label,

        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$RegistrySubKey = $script:AimRegSubKey
    )

    $upper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    $validLabel = Assert-ValidVolumeLabel -VolumeLabel $Label
    $targetCode = [int][char]$upper

    $baseKey = $null
    $aimKey = $null
    try {
        $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey($RegistryHive, [Microsoft.Win32.RegistryView]::Registry64)
        $aimKey = $baseKey.CreateSubKey($RegistrySubKey, $true)
        if ($null -eq $aimKey) {
            throw "Failed to open or create registry key '${RegistryHive}:\${RegistrySubKey}'."
        }

        $aimKey.SetValue("${upper}_Label", [string]$validLabel, [Microsoft.Win32.RegistryValueKind]::String)

        $unprefWanted = $aimKey.GetValue('WantedDrive', $null)
        $unprefCode = -1
        if ($null -ne $unprefWanted -and [int]::TryParse([string]$unprefWanted, [ref]$unprefCode) -and $unprefCode -eq $targetCode) {
            $aimKey.SetValue('Label', [string]$validLabel, [Microsoft.Win32.RegistryValueKind]::String)
        }
    }
    finally {
        if ($null -ne $aimKey) { $aimKey.Close() }
        if ($null -ne $baseKey) { $baseKey.Close() }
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
            if ($regLetter -ne $ExcludeDriveUpper) {
                $findings.Add([pscustomobject]@{
                    Source      = 'RegistryPrefixed'
                    DriveLetter = $regLetter
                    Detail      = "${kStr}=$($RegistrySnapshot[$k])"
                })
            }
        }
        elseif ($kStr -eq 'WantedDrive') {
            $code = 0
            if ([int]::TryParse([string]$RegistrySnapshot[$k], [ref]$code) -and $code -ge 65 -and $code -le 90) {
                $unprefLetter = ([char]$code).ToString().ToUpperInvariant()
                if ($unprefLetter -ne $ExcludeDriveUpper) {
                    $findings.Add([pscustomobject]@{
                        Source      = 'RegistryUnprefixed'
                        DriveLetter = $unprefLetter
                        Detail      = "WantedDrive=$code ($unprefLetter)"
                    })
                }
            }
        }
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

function Get-FileSha256Hex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath
    )

    if (-not [System.IO.File]::Exists($FilePath)) {
        throw "Cannot compute SHA-256: file '${FilePath}' does not exist."
    }

    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = $null
    try {
        $fs = [System.IO.File]::Open($FilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
        $hashBytes = $sha.ComputeHash($fs)
        return ([System.BitConverter]::ToString($hashBytes) -replace '-', '').ToUpperInvariant()
    }
    finally {
        if ($null -ne $fs) { $fs.Dispose() }
        $sha.Dispose()
    }
}

function Assert-PathNotReparsePoint {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $false)]
        [switch]$ExpectDirectory,

        [Parameter(Mandatory = $false)]
        [string]$Context = 'AIM Toolkit path'
    )

    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw "${Context} path must not be empty."
    }

    if ($ExpectDirectory) {
        if (-not [System.IO.Directory]::Exists($Path)) {
            throw "${Context} directory missing: '${Path}'."
        }
    }
    else {
        if (-not [System.IO.File]::Exists($Path)) {
            throw "${Context} file missing: '${Path}'."
        }
    }

    $attrs = [System.IO.File]::GetAttributes($Path)
    if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Unsafe ${Context} '${Path}': ReparsePoint detected."
    }
}

function Resolve-AimDriverPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$DriverPath = ''
    )

    if (-not [string]::IsNullOrWhiteSpace($DriverPath)) {
        return $DriverPath
    }
    return (Get-System32ToolPath -ToolName 'drivers\phdskmnt.sys')
}

function Test-InstalledAimAuthenticode {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$AimInstallDir = $script:DefaultAimInstallDir,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$DriverPath = '',

        [Parameter(Mandatory = $false)]
        [switch]$SkipServiceCheck
    )

    $resolvedDriver = Resolve-AimDriverPath -DriverPath $DriverPath
    $driverParent = [System.IO.Path]::GetDirectoryName($resolvedDriver)

    Assert-PathNotReparsePoint -Path $AimInstallDir -ExpectDirectory -Context 'AIM Toolkit install directory'
    Assert-PathNotReparsePoint -Path $driverParent -ExpectDirectory -Context 'AIM driver parent directory'
    Assert-PathNotReparsePoint -Path $resolvedDriver -Context 'AIM driver binary'

    foreach ($arsenalBin in @('aim_ll.exe', 'aim_cli.exe', 'aimapi.dll')) {
        $binPath = [System.IO.Path]::Combine($AimInstallDir, $arsenalBin)
        Assert-PathNotReparsePoint -Path $binPath -Context "AIM signed binary '${arsenalBin}'"
        Test-AimAuthenticodeSubject -FilePath $binPath -ExpectedCommonName 'Arsenal Consulting, Inc.'
    }

    Test-AimAuthenticodeSubject -FilePath $resolvedDriver -ExpectedCommonName 'Microsoft Windows Hardware Compatibility Publisher'

    if (-not $SkipServiceCheck) {
        $drv = Get-Service -Name 'phdskmnt' -ErrorAction SilentlyContinue
        if ($null -eq $drv) {
            throw 'AIM Toolkit driver service "phdskmnt" is not registered.'
        }
    }
}

function Test-AimLlSigned {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$AimInstallDir = $script:DefaultAimInstallDir,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$DriverPath = '',

        [Parameter(Mandatory = $false)]
        [switch]$SkipServiceCheck
    )

    $resolvedDriver = Resolve-AimDriverPath -DriverPath $DriverPath
    $driverParent = [System.IO.Path]::GetDirectoryName($resolvedDriver)

    Assert-PathNotReparsePoint -Path $AimInstallDir -ExpectDirectory -Context 'AIM Toolkit install directory'
    Assert-PathNotReparsePoint -Path $driverParent -ExpectDirectory -Context 'AIM driver parent directory'
    if ([System.IO.File]::Exists($resolvedDriver) -or [System.IO.Directory]::Exists($resolvedDriver)) {
        Assert-PathNotReparsePoint -Path $resolvedDriver -Context 'AIM driver binary'
    }

    foreach ($arsenalBin in @('aim_ll.exe', 'aimapi.dll')) {
        $binPath = [System.IO.Path]::Combine($AimInstallDir, $arsenalBin)
        Assert-PathNotReparsePoint -Path $binPath -Context "AIM signed binary '${arsenalBin}'"
        Test-AimAuthenticodeSubject -FilePath $binPath -ExpectedCommonName 'Arsenal Consulting, Inc.'
    }

    if (-not $SkipServiceCheck) {
        $drv = Get-Service -Name 'phdskmnt' -ErrorAction SilentlyContinue
        if ($null -eq $drv) {
            throw 'AIM Toolkit driver service "phdskmnt" is not registered.'
        }
    }
}

function Get-CanonicalAimManifestSha256 {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Files
    )

    $normalized = @{}
    foreach ($k in $Files.Keys) {
        $normalized[([string]$k).ToLowerInvariant()] = ([string]$Files[$k]).Trim().ToUpperInvariant()
    }
    $sortedKeys = [string[]]@($normalized.Keys)
    [System.Array]::Sort($sortedKeys, [System.StringComparer]::Ordinal)
    $lines = New-Object System.Collections.Generic.List[string]
    foreach ($k in $sortedKeys) {
        $lines.Add("${k}=$($normalized[$k])")
    }
    $canonicalText = ($lines.ToArray() -join "`n")
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $payloadBytes = $utf8NoBom.GetBytes($canonicalText)

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hashBytes = $sha.ComputeHash($payloadBytes)
        return ([System.BitConverter]::ToString($hashBytes) -replace '-', '').ToUpperInvariant()
    }
    finally {
        $sha.Dispose()
    }
}

$script:PinnedAimManifestSha256 = Get-CanonicalAimManifestSha256 -Files $script:PinnedAimInstalledFiles

function Test-SnapshotMatchesPinnedAim {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Snapshot,

        [Parameter(Mandatory = $false)]
        [hashtable]$PinnedFiles = $script:PinnedAimInstalledFiles
    )

    if ($null -eq $Snapshot -or $null -eq $Snapshot.Files -or [string]::IsNullOrWhiteSpace([string]$Snapshot.ManifestSha256)) {
        return $false
    }
    $expectedManifest = Get-CanonicalAimManifestSha256 -Files $PinnedFiles
    if (([string]$Snapshot.ManifestSha256).Trim().ToUpperInvariant() -ne $expectedManifest) {
        return $false
    }
    $changes = @(Get-AimChangedFiles -RecordedFiles $PinnedFiles -ActualFiles $Snapshot.Files)
    return ($changes.Count -eq 0)
}

function Get-InstalledAimBinarySnapshot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$AimInstallDir = $script:DefaultAimInstallDir,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$DriverPath = ''
    )

    $resolvedDriver = Resolve-AimDriverPath -DriverPath $DriverPath
    $driverParent = [System.IO.Path]::GetDirectoryName($resolvedDriver)

    Assert-PathNotReparsePoint -Path $AimInstallDir -ExpectDirectory -Context 'AIM Toolkit install directory'
    Assert-PathNotReparsePoint -Path $driverParent -ExpectDirectory -Context 'AIM driver parent directory'
    Assert-PathNotReparsePoint -Path $resolvedDriver -Context 'AIM driver binary'

    foreach ($coreBin in $script:AimCoreBinaries) {
        $corePath = [System.IO.Path]::Combine($AimInstallDir, $coreBin)
        Assert-PathNotReparsePoint -Path $corePath -Context "AIM core binary '${coreBin}'"
    }

    $files = @{}
    $dirInfo = New-Object System.IO.DirectoryInfo($AimInstallDir)
    foreach ($fi in @($dirInfo.GetFiles('*', [System.IO.SearchOption]::TopDirectoryOnly))) {
        if ($null -eq $fi) { continue }
        $ext = $fi.Extension.ToLowerInvariant()
        if ($ext -ne '.exe' -and $ext -ne '.dll') {
            continue
        }
        if (($fi.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Unsafe installed AIM binary '$($fi.FullName)': ReparsePoint detected."
        }
        $key = $fi.Name.ToLowerInvariant()
        $files[$key] = Get-FileSha256Hex -FilePath $fi.FullName
    }

    $files['driver:phdskmnt.sys'] = Get-FileSha256Hex -FilePath $resolvedDriver

    $manifestSha256 = Get-CanonicalAimManifestSha256 -Files $files

    return [pscustomobject]@{
        Files          = $files
        ManifestSha256 = $manifestSha256
    }
}

function Get-AimChangedFiles {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [hashtable]$RecordedFiles = @{},

        [Parameter(Mandatory = $false)]
        [hashtable]$ActualFiles = @{}
    )

    $allKeysSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    if ($null -ne $RecordedFiles) {
        foreach ($k in $RecordedFiles.Keys) { [void]$allKeysSet.Add([string]$k) }
    }
    if ($null -ne $ActualFiles) {
        foreach ($k in $ActualFiles.Keys) { [void]$allKeysSet.Add([string]$k) }
    }

    $sortedKeys = [string[]]@($allKeysSet)
    [System.Array]::Sort($sortedKeys, [System.StringComparer]::Ordinal)

    $changes = New-Object System.Collections.Generic.List[pscustomobject]
    foreach ($name in $sortedKeys) {
        $hasRec = ($null -ne $RecordedFiles) -and $RecordedFiles.ContainsKey($name)
        $hasAct = ($null -ne $ActualFiles) -and $ActualFiles.ContainsKey($name)
        $recSha = if ($hasRec) { ([string]$RecordedFiles[$name]).ToUpperInvariant() } else { $null }
        $actSha = if ($hasAct) { ([string]$ActualFiles[$name]).ToUpperInvariant() } else { $null }

        if (-not $hasRec -and $hasAct) {
            $changes.Add([pscustomobject]@{ name = $name; kind = 'added'; recordedSha256 = $null; actualSha256 = $actSha })
        }
        elseif ($hasRec -and (-not $hasAct)) {
            $changes.Add([pscustomobject]@{ name = $name; kind = 'removed'; recordedSha256 = $recSha; actualSha256 = $null })
        }
        elseif ($recSha -ne $actSha) {
            $changes.Add([pscustomobject]@{ name = $name; kind = 'modified'; recordedSha256 = $recSha; actualSha256 = $actSha })
        }
    }

    return @($changes.ToArray())
}

function Read-TrustedAimDigests {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$RegistrySubKey = $script:TrustedAimRegSubKey
    )

    $baseKey = $null
    $rootKey = $null
    $filesKey = $null
    try {
        $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey($RegistryHive, [Microsoft.Win32.RegistryView]::Registry64)
        $rootKey = $baseKey.OpenSubKey($RegistrySubKey, $false)
        if ($null -eq $rootKey) {
            return $null
        }

        $rawSchema = $rootKey.GetValue('SchemaVersion', $null)
        $schemaVer = 0
        if ($null -eq $rawSchema -or (-not [int]::TryParse([string]$rawSchema, [ref]$schemaVer)) -or $schemaVer -ne 1) {
            return $null
        }

        $manifestSha = [string]$rootKey.GetValue('ManifestSha256', '')
        if ([string]::IsNullOrWhiteSpace($manifestSha) -or (-not [regex]::IsMatch($manifestSha, '\A[0-9a-fA-F]{64}\z'))) {
            return $null
        }

        $trustSource = [string]$rootKey.GetValue('TrustSource', '')
        if ($trustSource -notin @('pinned-install', 'unpinned-install', 'refreshed')) {
            return $null
        }

        $filesKey = $rootKey.OpenSubKey('Files', $false)
        if ($null -eq $filesKey) {
            return $null
        }

        $files = @{}
        foreach ($vn in @($filesKey.GetValueNames())) {
            if ([string]::IsNullOrWhiteSpace($vn)) { continue }
            $val = [string]$filesKey.GetValue($vn, '')
            if (-not [regex]::IsMatch($val, '\A[0-9a-fA-F]{64}\z')) {
                return $null
            }
            $files[$vn.ToLowerInvariant()] = $val.ToUpperInvariant()
        }
        if ($files.Count -eq 0) {
            return $null
        }

        return [pscustomobject]@{
            SchemaVersion   = $schemaVer
            DisplayVersion  = [string]$rootKey.GetValue('DisplayVersion', '')
            RecordedAtUtc   = [string]$rootKey.GetValue('RecordedAtUtc', '')
            TrustSource     = $trustSource
            InstallerSha256 = ([string]$rootKey.GetValue('InstallerSha256', '')).ToUpperInvariant()
            ManifestSha256  = $manifestSha.ToUpperInvariant()
            Files           = $files
        }
    }
    finally {
        if ($null -ne $filesKey) { $filesKey.Close() }
        if ($null -ne $rootKey) { $rootKey.Close() }
        if ($null -ne $baseKey) { $baseKey.Close() }
    }
}

function Write-TrustedAimDigests {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Snapshot,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$DisplayVersion = '',

        [Parameter(Mandatory = $true)]
        [ValidateSet('pinned-install', 'unpinned-install', 'refreshed')]
        [string]$TrustSource,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$InstallerSha256 = '',

        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$RegistrySubKey = $script:TrustedAimRegSubKey
    )

    if ($null -eq $Snapshot -or $null -eq $Snapshot.Files -or [string]::IsNullOrWhiteSpace([string]$Snapshot.ManifestSha256)) {
        throw 'Write-TrustedAimDigests requires a valid Snapshot with Files and ManifestSha256.'
    }

    $manifestUpper = ([string]$Snapshot.ManifestSha256).Trim().ToUpperInvariant()
    if (-not [regex]::IsMatch($manifestUpper, '\A[0-9A-F]{64}\z')) {
        throw "Invalid Snapshot ManifestSha256 '$($Snapshot.ManifestSha256)'."
    }

    $normInstallerSha = ''
    if ($TrustSource -ne 'refreshed' -and (-not [string]::IsNullOrWhiteSpace($InstallerSha256))) {
        $trimmedSha = $InstallerSha256.Trim()
        if (-not [regex]::IsMatch($trimmedSha, '\A[0-9a-fA-F]{64}\z')) {
            throw "Invalid InstallerSha256 '${InstallerSha256}': must be a 64-character hexadecimal SHA-256 digest."
        }
        $normInstallerSha = $trimmedSha.ToUpperInvariant()
    }

    $normDisplayVer = if ($null -eq $DisplayVersion) { '' } else { [string]$DisplayVersion }
    $recordedAtUtc = [DateTime]::UtcNow.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)

    $baseKey = $null
    $rootKey = $null
    $filesKey = $null
    try {
        $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey($RegistryHive, [Microsoft.Win32.RegistryView]::Registry64)
        $rootKey = $baseKey.CreateSubKey($RegistrySubKey, $true)
        if ($null -eq $rootKey) {
            throw "Failed to open or create registry key '${RegistryHive}:\${RegistrySubKey}'."
        }

        # Clear SchemaVersion & ManifestSha256 until Files subkey is completely rebuilt
        $rootKey.DeleteValue('SchemaVersion', $false)
        $rootKey.DeleteValue('ManifestSha256', $false)

        $rootKey.DeleteSubKeyTree('Files', $false)
        $filesKey = $rootKey.CreateSubKey('Files', $true)
        if ($null -eq $filesKey) {
            throw "Failed to create registry subkey '${RegistryHive}:\${RegistrySubKey}\Files'."
        }

        foreach ($entryKey in $Snapshot.Files.Keys) {
            $entryHash = ([string]$Snapshot.Files[$entryKey]).Trim().ToUpperInvariant()
            $filesKey.SetValue([string]$entryKey, $entryHash, [Microsoft.Win32.RegistryValueKind]::String)
        }
        $filesKey.Close()
        $filesKey = $null

        $rootKey.SetValue('DisplayVersion', $normDisplayVer, [Microsoft.Win32.RegistryValueKind]::String)
        $rootKey.SetValue('RecordedAtUtc', $recordedAtUtc, [Microsoft.Win32.RegistryValueKind]::String)
        $rootKey.SetValue('TrustSource', $TrustSource, [Microsoft.Win32.RegistryValueKind]::String)
        $rootKey.SetValue('InstallerSha256', $normInstallerSha, [Microsoft.Win32.RegistryValueKind]::String)

        $rootKey.SetValue('ManifestSha256', $manifestUpper, [Microsoft.Win32.RegistryValueKind]::String)
        $rootKey.SetValue('SchemaVersion', 1, [Microsoft.Win32.RegistryValueKind]::DWord)
    }
    finally {
        if ($null -ne $filesKey) { $filesKey.Close() }
        if ($null -ne $rootKey) { $rootKey.Close() }
        if ($null -ne $baseKey) { $baseKey.Close() }
    }
}

function Remove-TrustedAimDigests {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$RegistrySubKey = $script:TrustedAimRegSubKey
    )

    $baseKey = $null
    try {
        $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey($RegistryHive, [Microsoft.Win32.RegistryView]::Registry64)
        $baseKey.DeleteSubKeyTree($RegistrySubKey, $false)
    }
    finally {
        if ($null -ne $baseKey) { $baseKey.Close() }
    }
}

function Assert-InstalledAimTrusted {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [switch]$RefreshTrustedAimHashes,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$ExpectedInstalledDigest = '',

        [Parameter(Mandatory = $false)]
        [string]$AimInstallDir = $script:DefaultAimInstallDir,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$DriverPath = '',

        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$RegistrySubKey = $script:TrustedAimRegSubKey,

        [Parameter(Mandatory = $false)]
        [string]$UninstallSubKey = $script:AimUninstallSubKey,

        [Parameter(Mandatory = $false)]
        [switch]$SkipServiceCheck
    )

    # 1. Unconditional Authenticode verification on signed Arsenal/WHQL files (never bypassable)
    Test-InstalledAimAuthenticode -AimInstallDir $AimInstallDir -DriverPath $DriverPath -SkipServiceCheck:$SkipServiceCheck

    # 2. Compute current canonical snapshot & read recorded digests
    $snapshot = Get-InstalledAimBinarySnapshot -AimInstallDir $AimInstallDir -DriverPath $DriverPath
    $recorded = Read-TrustedAimDigests -RegistryHive $RegistryHive -RegistrySubKey $RegistrySubKey

    if ($null -ne $recorded) {
        $changed = @(Get-AimChangedFiles -RecordedFiles $recorded.Files -ActualFiles $snapshot.Files)
        if ($recorded.ManifestSha256 -eq $snapshot.ManifestSha256 -and $changed.Count -eq 0) {
            return
        }
    }
    elseif (Test-SnapshotMatchesPinnedAim -Snapshot $snapshot) {
        $dispVerAuto = $script:PinnedAimVersion
        $baseKeyAuto = $null
        $uninstKeyAuto = $null
        try {
            $baseKeyAuto = [Microsoft.Win32.RegistryKey]::OpenBaseKey($RegistryHive, [Microsoft.Win32.RegistryView]::Registry64)
            $uninstKeyAuto = $baseKeyAuto.OpenSubKey($UninstallSubKey, $false)
            if ($null -ne $uninstKeyAuto) {
                $rawDispAuto = $uninstKeyAuto.GetValue('DisplayVersion', '')
                if ($null -ne $rawDispAuto -and -not [string]::IsNullOrWhiteSpace([string]$rawDispAuto)) {
                    $dispVerAuto = [string]$rawDispAuto
                }
            }
        }
        finally {
            if ($null -ne $uninstKeyAuto) { $uninstKeyAuto.Close() }
            if ($null -ne $baseKeyAuto) { $baseKeyAuto.Close() }
        }

        Write-TrustedAimDigests `
            -Snapshot $snapshot `
            -DisplayVersion $dispVerAuto `
            -TrustSource 'pinned-install' `
            -InstallerSha256 $script:PinnedAimInstallerSha256 `
            -RegistryHive $RegistryHive `
            -RegistrySubKey $RegistrySubKey

        [Console]::Out.WriteLine("[cached-ram-build] TRUSTED_AIM_AUTO_SEEDED MANIFEST=$($snapshot.ManifestSha256)")
        return
    }

    # 3. Missing (unrecorded) or mismatched (drifted)
    if (-not $RefreshTrustedAimHashes) {
        if ($null -eq $recorded) {
            throw "AIM_TRUST_UNRECORDED: AIM Toolkit installed binaries have no trusted digest record in ${RegistryHive}:\${RegistrySubKey} (ManifestSha256=$($snapshot.ManifestSha256))."
        }
        $changed = @(Get-AimChangedFiles -RecordedFiles $recorded.Files -ActualFiles $snapshot.Files)
        $changedDesc = if ($changed.Count -gt 0) {
            ($changed | ForEach-Object { "$($_.kind):$($_.name)" }) -join ', '
        }
        else {
            'manifest_mismatch'
        }
        throw "AIM_TRUST_DRIFTED: AIM Toolkit installed binaries do not match trusted digest record (ManifestSha256=$($snapshot.ManifestSha256); changed: ${changedDesc})."
    }

    # 4. Explicit refresh path: bind to Medium-IL observed ExpectedInstalledDigest
    if ([string]::IsNullOrWhiteSpace($ExpectedInstalledDigest) -or (-not [regex]::IsMatch($ExpectedInstalledDigest, '\A[0-9a-fA-F]{64}\z'))) {
        throw '-RefreshTrustedAimHashes requires a 64-character hexadecimal -ExpectedInstalledDigest.'
    }
    $expectedUpper = $ExpectedInstalledDigest.Trim().ToUpperInvariant()
    if ($snapshot.ManifestSha256 -ne $expectedUpper) {
        throw "AIM_TRUST_DIGEST_MISMATCH: expected installed ManifestSha256 '${expectedUpper}', actual on-disk ManifestSha256 is '$($snapshot.ManifestSha256)'."
    }

    $dispVer = ''
    $baseKey = $null
    $uninstKey = $null
    try {
        $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey($RegistryHive, [Microsoft.Win32.RegistryView]::Registry64)
        $uninstKey = $baseKey.OpenSubKey($UninstallSubKey, $false)
        if ($null -ne $uninstKey) {
            $rawDisp = $uninstKey.GetValue('DisplayVersion', '')
            if ($null -ne $rawDisp) {
                $dispVer = [string]$rawDisp
            }
        }
    }
    finally {
        if ($null -ne $uninstKey) { $uninstKey.Close() }
        if ($null -ne $baseKey) { $baseKey.Close() }
    }

    Write-TrustedAimDigests `
        -Snapshot $snapshot `
        -DisplayVersion $dispVer `
        -TrustSource 'refreshed' `
        -InstallerSha256 '' `
        -RegistryHive $RegistryHive `
        -RegistrySubKey $RegistrySubKey

    [Console]::Out.WriteLine("[cached-ram-build] TRUSTED_AIM_REFRESHED MANIFEST=$($snapshot.ManifestSha256)")
}

function Test-AdminOnlyDirectoryAcl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if ([string]::IsNullOrWhiteSpace($Path) -or (-not [System.IO.Directory]::Exists($Path))) {
        return $false
    }

    try {
        $attrs = [System.IO.File]::GetAttributes($Path)
        if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            return $false
        }

        $acl = [System.IO.Directory]::GetAccessControl(
            $Path,
            ([System.Security.AccessControl.AccessControlSections]::Owner -bor [System.Security.AccessControl.AccessControlSections]::Access)
        )
        if ($null -eq $acl) {
            return $false
        }

        $ownerSid = $acl.GetOwner([System.Security.Principal.SecurityIdentifier])
        if ($null -eq $ownerSid) {
            return $false
        }

        $allowedAdminSids = @('S-1-5-32-544', 'S-1-5-18')
        if ($allowedAdminSids -notcontains $ownerSid.Value) {
            return $false
        }

        # Reject any Allow ACE granting write, create, delete, modify, change-ACL, or take-ownership to any non-admin SID
        $dangerousMask = [uint32](0x2 -bor 0x4 -bor 0x10 -bor 0x40 -bor 0x100 -bor 0x10000 -bor 0x40000 -bor 0x80000 -bor 0x10000000 -bor 0x40000000)
        $rules = $acl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])
        foreach ($rule in $rules) {
            if ($null -eq $rule) { continue }
            if ($rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) {
                continue
            }
            $sidVal = $rule.IdentityReference.Value
            if ($allowedAdminSids -contains $sidVal) {
                continue
            }
            $rightsMask = [uint32]([int]$rule.FileSystemRights)
            if (($rightsMask -band $dangerousMask) -ne 0) {
                return $false
            }
        }

        return $true
    }
    catch {
        return $false
    }
}

function Assert-AdminOnlyStagingBase {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$CandidatePath = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$FallbackPath = '',

        [Parameter(Mandatory = $false)]
        [switch]$NoFallback
    )

    $candidate = if ([string]::IsNullOrWhiteSpace($CandidatePath)) {
        [System.IO.Path]::GetTempPath()
    }
    else {
        $CandidatePath
    }

    if (Test-AdminOnlyDirectoryAcl -Path $candidate) {
        $fullCandidate = [System.IO.Path]::GetFullPath($candidate)
        if ($fullCandidate.Length -gt 3) {
            $fullCandidate = $fullCandidate.TrimEnd('\')
        }
        return $fullCandidate
    }

    if ($NoFallback) {
        throw "Staging directory '${candidate}' is not admin-only (failed owner/ACL verification)."
    }

    $fb = if (-not [string]::IsNullOrWhiteSpace($FallbackPath)) {
        $FallbackPath
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:ProgramData)) {
        [System.IO.Path]::Combine($env:ProgramData, 'CachedRamBuild', 'stage')
    }
    else {
        [System.IO.Path]::Combine([System.Environment]::GetFolderPath('CommonApplicationData'), 'CachedRamBuild', 'stage')
    }

    $fbFull = [System.IO.Path]::GetFullPath($fb)
    if ($fbFull.Length -gt 3) {
        $fbFull = $fbFull.TrimEnd('\')
    }

    $fbParent = [System.IO.Path]::GetDirectoryName($fbFull)
    if (-not [string]::IsNullOrWhiteSpace($fbParent) -and [System.IO.Directory]::Exists($fbParent)) {
        $parentAttrs = [System.IO.File]::GetAttributes($fbParent)
        if (($parentAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Unsafe fallback staging parent '${fbParent}': ReparsePoint detected."
        }
    }
    if ([System.IO.Directory]::Exists($fbFull)) {
        $fbAttrs = [System.IO.File]::GetAttributes($fbFull)
        if (($fbAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Unsafe fallback staging directory '${fbFull}': ReparsePoint detected."
        }
    }
    else {
        [void][System.IO.Directory]::CreateDirectory($fbFull)
    }

    $dirSec = New-Object System.Security.AccessControl.DirectorySecurity
    $adminSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
    $systemSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
    $dirSec.SetOwner($adminSid)
    $dirSec.SetAccessRuleProtection($true, $false)

    $inheritFlags = ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)
    $propFlags = [System.Security.AccessControl.PropagationFlags]::None
    $allowType = [System.Security.AccessControl.AccessControlType]::Allow
    $fullRights = [System.Security.AccessControl.FileSystemRights]::FullControl

    $dirSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($systemSid, $fullRights, $inheritFlags, $propFlags, $allowType)))
    $dirSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($adminSid, $fullRights, $inheritFlags, $propFlags, $allowType)))
    [System.IO.Directory]::SetAccessControl($fbFull, $dirSec)

    if (-not (Test-AdminOnlyDirectoryAcl -Path $fbFull)) {
        throw "Fallback staging directory '${fbFull}' failed admin-only ACL verification."
    }

    return $fbFull
}

function Assert-SafeExtractedTree {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ExtractRoot
    )

    if ([string]::IsNullOrWhiteSpace($ExtractRoot) -or (-not [System.IO.Directory]::Exists($ExtractRoot))) {
        throw "Extracted directory '${ExtractRoot}' does not exist."
    }

    $rootFull = [System.IO.Path]::GetFullPath($ExtractRoot).TrimEnd('\')
    $rootWithSep = $rootFull + '\'
    if (([System.IO.File]::GetAttributes($rootFull) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Unsafe extraction root '${rootFull}': ReparsePoint detected."
    }

    $dirInfo = New-Object System.IO.DirectoryInfo($rootFull)
    $items = $dirInfo.GetFileSystemInfos('*', [System.IO.SearchOption]::AllDirectories)
    foreach ($item in $items) {
        if ($null -eq $item) { continue }
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Unsafe extracted CAB entry '$($item.FullName)': ReparsePoint is forbidden."
        }

        $itemFull = [System.IO.Path]::GetFullPath($item.FullName)
        if (-not $itemFull.StartsWith($rootWithSep, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Unsafe extracted CAB entry '$($item.FullName)': resolved path escapes extraction root."
        }

        if (($item -is [System.IO.FileInfo]) -and $item.Name.Equals('config.exe', [System.StringComparison]::OrdinalIgnoreCase)) {
            $streams = @(Get-Item -LiteralPath $item.FullName -Stream * -ErrorAction Stop)
            $unexpectedStreams = @($streams | Where-Object { $_.Stream -ne ':$DATA' })
            if ($unexpectedStreams.Count -gt 0) {
                $names = ($unexpectedStreams | ForEach-Object { $_.Stream }) -join ', '
                throw "Unsafe extracted 'config.exe': unexpected alternate data stream(s) detected: ${names}."
            }
        }
    }
}

function Remove-StagingDirsSafe {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [pscustomobject]$StagedPackage = $null,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$StageDir = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$ExtractDir = ''
    )

    $eDir = $ExtractDir
    $sDir = $StageDir
    if ($null -ne $StagedPackage) {
        if ([string]::IsNullOrWhiteSpace($eDir) -and $null -ne $StagedPackage.PSObject.Properties['ExtractDir']) {
            $eDir = [string]$StagedPackage.ExtractDir
        }
        if ([string]::IsNullOrWhiteSpace($sDir) -and $null -ne $StagedPackage.PSObject.Properties['StageDir']) {
            $sDir = [string]$StagedPackage.StageDir
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($eDir) -and [System.IO.Directory]::Exists($eDir)) {
        Remove-Item -LiteralPath $eDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    if (-not [string]::IsNullOrWhiteSpace($sDir) -and [System.IO.Directory]::Exists($sDir)) {
        Remove-Item -LiteralPath $sDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Assert-DriveUnoccupied {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DriveLetter,

        [Parameter(Mandatory = $false)]
        [string]$MessagePrefix = 'Target drive'
    )

    $upper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    $rootPath = "${upper}:\"
    $existing = @([System.IO.DriveInfo]::GetDrives() | Where-Object { $_.Name.Equals($rootPath, [System.StringComparison]::OrdinalIgnoreCase) })
    if ([System.IO.Directory]::Exists($rootPath) -or $existing.Count -gt 0) {
        throw "${MessagePrefix} ${rootPath} is already occupied."
    }
}

function Resolve-TargetDriveLetter {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$DriveLetter = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$OldDriveLetter = '',

        [Parameter(Mandatory = $false)]
        [string]$ActionName = 'Action',

        [Parameter(Mandatory = $false)]
        [switch]$Required
    )

    $targetUpper = ''
    if (-not [string]::IsNullOrWhiteSpace($DriveLetter)) {
        $targetUpper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    }
    elseif (-not [string]::IsNullOrWhiteSpace($OldDriveLetter)) {
        $targetUpper = Assert-ValidDriveLetter -Letter $OldDriveLetter -ParameterName 'OldDriveLetter'
    }
    elseif ($Required) {
        throw "DriveLetter (or OldDriveLetter) is required for ${ActionName}."
    }

    if ((-not [string]::IsNullOrWhiteSpace($DriveLetter)) -and (-not [string]::IsNullOrWhiteSpace($OldDriveLetter))) {
        $oldCheck = Assert-ValidDriveLetter -Letter $OldDriveLetter -ParameterName 'OldDriveLetter'
        if ($oldCheck -ne $targetUpper) {
            throw "Ambiguous ${ActionName} target: -DriveLetter '${targetUpper}' differs from -OldDriveLetter '${oldCheck}'."
        }
    }

    return $targetUpper
}

function Expand-VerifiedAimPackage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$InstallerPath,

        [Parameter(Mandatory = $true)]
        [string]$ExpectedSha256,

        [Parameter(Mandatory = $false)]
        [switch]$AllowUnpinnedInstaller
    )

    $safeInstaller = Assert-SafeLocalPathChain -Path $InstallerPath -AllowedExtensions @('.zip', '.cab')
    $expectedHashLower = Assert-ValidSha256 -Sha256 $ExpectedSha256
    $pinnedHashLower = $script:PinnedAimInstallerSha256.ToLowerInvariant()

    $stagingBase = Assert-AdminOnlyStagingBase
    $runId = [guid]::NewGuid().ToString('N')
    $stageDir = [System.IO.Path]::Combine($stagingBase, "aim-stage-${runId}")
    $extractDir = [System.IO.Path]::Combine($stagingBase, "aim-extract-${runId}")

    $succeeded = $false
    try {
        [void][System.IO.Directory]::CreateDirectory($stageDir)
        [void][System.IO.Directory]::CreateDirectory($extractDir)

        $ext = [System.IO.Path]::GetExtension($safeInstaller).ToLowerInvariant()
        $stagedArchive = [System.IO.Path]::Combine($stageDir, "installer${ext}")

        # Copy once with FileShare.Read into admin-only staging, then hash ONLY $stagedArchive (closes TOCTOU)
        $srcStream = $null
        $dstStream = $null
        try {
            $srcStream = [System.IO.File]::Open($safeInstaller, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
            $dstStream = [System.IO.File]::Open($stagedArchive, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            $srcStream.CopyTo($dstStream)
        }
        finally {
            if ($null -ne $dstStream) { $dstStream.Dispose() }
            if ($null -ne $srcStream) { $srcStream.Dispose() }
        }

        # Strip Mark-of-the-Web (:Zone.Identifier ADS) if present
        Remove-Item -LiteralPath $stagedArchive -Stream 'Zone.Identifier' -ErrorAction SilentlyContinue

        $actualHash = (Get-FileSha256Hex -FilePath $stagedArchive).ToLowerInvariant()
        if ($actualHash -ne $expectedHashLower) {
            throw "SHA-256 mismatch for '${safeInstaller}': expected '${expectedHashLower}', got '${actualHash}'."
        }

        if ($actualHash -ne $pinnedHashLower) {
            if (-not $AllowUnpinnedInstaller) {
                throw "AIM_UNPINNED_INSTALLER: archive sha256=${actualHash} does not match pinned AIM Toolkit release $($script:PinnedAimVersion) (${pinnedHashLower})."
            }
            Write-Warning "ALLOW_UNPINNED_INSTALLER: archive sha256=${actualHash} is not pinned release $($script:PinnedAimVersion)."
        }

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

        # Verify extracted tree has no reparse points, root escapes, or config.exe ADS
        Assert-SafeExtractedTree -ExtractRoot $extractDir

        $extractedConfigExe = [System.IO.Path]::Combine($extractDir, 'config.exe')
        $extractedSys = [System.IO.Path]::Combine($extractDir, 'driver\Win10\x64\phdskmnt.sys')
        if (-not [System.IO.File]::Exists($extractedConfigExe)) {
            throw "Extracted AIM package missing 'config.exe' at '${extractedConfigExe}'."
        }
        if (-not [System.IO.File]::Exists($extractedSys)) {
            throw "Extracted AIM package missing driver at '${extractedSys}'."
        }

        # Unconditionally verify Authenticode on extracted signed binaries & driver
        foreach ($arsenalBin in @('aim_ll.exe', 'aim_cli.exe', 'aimapi.dll')) {
            $matches = @(Get-ChildItem -LiteralPath $extractDir -Filter $arsenalBin -File -Recurse)
            if ($matches.Count -eq 0) {
                throw "Extracted AIM package missing signed binary '${arsenalBin}'."
            }
            foreach ($m in $matches) {
                Test-AimAuthenticodeSubject -FilePath $m.FullName -ExpectedCommonName 'Arsenal Consulting, Inc.'
            }
        }
        Test-AimAuthenticodeSubject -FilePath $extractedSys -ExpectedCommonName 'Microsoft Windows Hardware Compatibility Publisher'

        $succeeded = $true
        return [pscustomobject]@{
            StageDir      = $stageDir
            ExtractDir    = $extractDir
            ConfigExe     = $extractedConfigExe
            ArchiveSha256 = $actualHash.ToUpperInvariant()
        }
    }
    finally {
        if (-not $succeeded) {
            Remove-StagingDirsSafe -StageDir $stageDir -ExtractDir $extractDir
        }
    }
}

function Invoke-VerifiedAimInstaller {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [pscustomobject]$StagedPackage,

        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$TrustedRegistrySubKey = $script:TrustedAimRegSubKey,

        [Parameter(Mandatory = $false)]
        [string]$UninstallSubKey = $script:AimUninstallSubKey
    )

    $extractDir = [string]$StagedPackage.ExtractDir
    $stageDir = [string]$StagedPackage.StageDir
    $extractedConfigExe = [string]$StagedPackage.ConfigExe
    $archiveSha256 = if ($null -ne $StagedPackage.PSObject.Properties['ArchiveSha256']) {
        ([string]$StagedPackage.ArchiveSha256).Trim().ToUpperInvariant()
    }
    else {
        ''
    }

    try {
        # Invoke config.exe via [System.Diagnostics.Process] with /UAC <configExe> /fullsilent
        # Explicitly enable /ramdiskui:1 and /mountimg:1 so all 10 AIM Toolkit binaries are installed
        # even when repairing or reinstalling over a partial/empty installation directory.
        $cfgRes = Invoke-NativeProcess -FilePath $extractedConfigExe -Arguments @(
            '/UAC',
            $extractedConfigExe,
            '/fullsilent',
            '/ramdiskui:1',
            '/mountimg:1',
            '/shortcuts_desktop:0',
            '/menu_entries:0'
        ) -WorkingDirectory $extractDir -TimeoutMs 180000
        if ($cfgRes.ExitCode -ne 0) {
            throw "AIM config.exe installer failed (exit $($cfgRes.ExitCode)): $($cfgRes.StdOut) $($cfgRes.StdErr)"
        }

        $dispVer = ''
        $baseKey = $null
        $uninstKey = $null
        try {
            $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey($RegistryHive, [Microsoft.Win32.RegistryView]::Registry64)
            $uninstKey = $baseKey.OpenSubKey($UninstallSubKey, $false)
            if ($null -eq $uninstKey) {
                throw "AIM Toolkit Uninstall registry key '${RegistryHive}:\${UninstallSubKey}' missing after installation."
            }
            $dispVer = [string]$uninstKey.GetValue('DisplayVersion', '')
            if ([string]::IsNullOrWhiteSpace($dispVer)) {
                throw "AIM Toolkit DisplayVersion missing in '${RegistryHive}:\${UninstallSubKey}' after installation."
            }
            [Console]::Out.WriteLine("[cached-ram-build] AIM_INSTALLED VERSION=${dispVer}")
        }
        finally {
            if ($null -ne $uninstKey) { $uninstKey.Close() }
            if ($null -ne $baseKey) { $baseKey.Close() }
        }

        # Independently verify installed signed binaries + driver Authenticode and record canonical manifest
        Test-InstalledAimAuthenticode
        $snapshot = Get-InstalledAimBinarySnapshot

        $isPinnedArchive = ($archiveSha256 -eq $script:PinnedAimInstallerSha256)
        if ($isPinnedArchive -and (-not (Test-SnapshotMatchesPinnedAim -Snapshot $snapshot))) {
            $postChanged = @(Get-AimChangedFiles -RecordedFiles $script:PinnedAimInstalledFiles -ActualFiles $snapshot.Files)
            $postDesc = if ($postChanged.Count -gt 0) {
                ($postChanged | ForEach-Object { "$($_.kind):$($_.name)" }) -join ', '
            }
            else {
                'manifest_mismatch'
            }
            throw "AIM_PINNED_POST_INSTALL_MISMATCH: installed binaries after pinned $($script:PinnedAimVersion) install do not match expected manifest (changed: ${postDesc})."
        }

        $trustSource = if ($isPinnedArchive) {
            'pinned-install'
        }
        else {
            'unpinned-install'
        }

        Write-TrustedAimDigests `
            -Snapshot $snapshot `
            -DisplayVersion $dispVer `
            -TrustSource $trustSource `
            -InstallerSha256 $archiveSha256 `
            -RegistryHive $RegistryHive `
            -RegistrySubKey $TrustedRegistrySubKey

        Ensure-AimTkRdService
    }
    finally {
        Remove-StagingDirsSafe -StageDir $stageDir -ExtractDir $extractDir
    }
}

function Install-AimToolkitFromPackage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$InstallerPath,

        [Parameter(Mandatory = $true)]
        [string]$ExpectedSha256,

        [Parameter(Mandatory = $false)]
        [switch]$AllowUnpinnedInstaller
    )

    $staged = Expand-VerifiedAimPackage -InstallerPath $InstallerPath -ExpectedSha256 $ExpectedSha256 -AllowUnpinnedInstaller:$AllowUnpinnedInstaller
    try {
        Invoke-VerifiedAimInstaller -StagedPackage $staged
    }
    finally {
        Remove-StagingDirsSafe -StagedPackage $staged
    }
}

# ==============================================================================
# Defender Exclusion & TRIM Checks
# ==============================================================================

function Test-ActiveAimVolume {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DriveLetter
    )

    $upper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    $allDisks = @(Get-OtherAimDisks -ExcludeDriveLetter '')
    $hasAimLl = (@($allDisks | Where-Object { $_.Source -eq 'AimLlMounted' -and $_.DriveLetter -eq $upper })).Count -gt 0
    $hasCim = (@($allDisks | Where-Object { $_.Source -eq 'CimDiskDrive' -and $_.DriveLetter -eq $upper })).Count -gt 0
    return ($hasAimLl -and $hasCim)
}

function Test-ManagedAimDriveRegistry {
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
    $targetCode = [int][char]$upper
    $baseKey = $null
    $aimKey = $null
    try {
        $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey($RegistryHive, [Microsoft.Win32.RegistryView]::Registry64)
        $aimKey = $baseKey.OpenSubKey($RegistrySubKey, $false)
        if ($null -eq $aimKey) {
            return $false
        }
        $prefVal = $aimKey.GetValue("${upper}_WantedDrive", $null)
        if ($null -ne $prefVal) {
            return $true
        }
        $unprefVal = $aimKey.GetValue('WantedDrive', $null)
        $code = -1
        if ($null -ne $unprefVal -and [int]::TryParse([string]$unprefVal, [ref]$code) -and $code -eq $targetCode) {
            return $true
        }
        return $false
    }
    finally {
        if ($null -ne $aimKey) { $aimKey.Close() }
        if ($null -ne $baseKey) { $baseKey.Close() }
    }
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

function Set-DefenderPathExclusion {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DriveLetter,

        [Parameter(Mandatory = $false)]
        [switch]$Enable,

        [Parameter(Mandatory = $false)]
        [switch]$NonFatal,

        [Parameter(Mandatory = $false)]
        [switch]$AllowRegisteredAim
    )

    $upper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    $isAllowed = Test-ActiveAimVolume -DriveLetter $upper
    if (-not $isAllowed -and $AllowRegisteredAim) {
        $isAllowed = Test-ManagedAimDriveRegistry -DriveLetter $upper
    }
    if (-not $isAllowed) {
        throw "Refusing Defender exclusion change for '${upper}:\': drive is not an active AIM virtual volume."
    }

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
# ShellHWDetection Start-Type Preservation & Service Cleanup
# ==============================================================================

function Get-ShellHWDetectionOriginalStart {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$AimRegistrySubKey = $script:AimRegSubKey
    )

    $baseKey = $null
    $aimKey = $null
    try {
        $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey($RegistryHive, [Microsoft.Win32.RegistryView]::Registry64)
        $aimKey = $baseKey.OpenSubKey($AimRegistrySubKey, $false)
        if ($null -eq $aimKey) {
            return $null
        }
        $raw = $aimKey.GetValue($script:CrbOrigShellHwValueName, $null)
        if ($null -eq $raw) {
            return $null
        }
        $parsed = 0
        if ([int]::TryParse([string]$raw, [ref]$parsed)) {
            return $parsed
        }
        return $null
    }
    finally {
        if ($null -ne $aimKey) { $aimKey.Close() }
        if ($null -ne $baseKey) { $baseKey.Close() }
    }
}

function Save-ShellHWDetectionOriginalStart {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$AimRegistrySubKey = $script:AimRegSubKey,

        [Parameter(Mandatory = $false)]
        [string]$ShellHwServiceSubKey = $script:ShellHwServiceSubKey
    )

    $baseKey = $null
    $aimKey = $null
    $shwKey = $null
    try {
        $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey($RegistryHive, [Microsoft.Win32.RegistryView]::Registry64)
        $aimKey = $baseKey.CreateSubKey($AimRegistrySubKey, $true)
        if ($null -eq $aimKey) {
            return $null
        }

        $existing = $aimKey.GetValue($script:CrbOrigShellHwValueName, $null)
        if ($null -ne $existing) {
            $parsedExisting = 0
            if ([int]::TryParse([string]$existing, [ref]$parsedExisting)) {
                return $parsedExisting
            }
            return $null
        }

        $shwKey = $baseKey.OpenSubKey($ShellHwServiceSubKey, $false)
        if ($null -eq $shwKey) {
            return $null
        }

        $rawStart = $shwKey.GetValue('Start', $null)
        $parsedStart = 0
        if ($null -ne $rawStart -and [int]::TryParse([string]$rawStart, [ref]$parsedStart)) {
            $aimKey.SetValue($script:CrbOrigShellHwValueName, [int]$parsedStart, [Microsoft.Win32.RegistryValueKind]::DWord)
            return $parsedStart
        }

        return $null
    }
    finally {
        if ($null -ne $shwKey) { $shwKey.Close() }
        if ($null -ne $aimKey) { $aimKey.Close() }
        if ($null -ne $baseKey) { $baseKey.Close() }
    }
}

function Restore-ShellHWDetectionOriginalStart {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$ScExe = '',

        [Parameter(Mandatory = $false)]
        [Nullable[int]]$SavedStartType = $null,

        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$AimRegistrySubKey = $script:AimRegSubKey,

        [Parameter(Mandatory = $false)]
        [string]$ShellHwServiceSubKey = $script:ShellHwServiceSubKey
    )

    $origStart = $SavedStartType
    $baseKey = $null
    $aimKey = $null
    $shwKey = $null
    try {
        $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey($RegistryHive, [Microsoft.Win32.RegistryView]::Registry64)
        $aimKey = $baseKey.OpenSubKey($AimRegistrySubKey, $true)
        if ($null -ne $aimKey) {
            if ($null -eq $origStart) {
                $rawOrig = $aimKey.GetValue($script:CrbOrigShellHwValueName, $null)
                $parsedOrig = 0
                if ($null -ne $rawOrig -and [int]::TryParse([string]$rawOrig, [ref]$parsedOrig)) {
                    $origStart = $parsedOrig
                }
            }
            $aimKey.DeleteValue('RunShellHWDetection', $false)
            $aimKey.DeleteValue($script:CrbOrigShellHwValueName, $false)
        }

        $startMode = $null
        if ($null -ne $origStart) {
            switch ([int]$origStart) {
                2 { $startMode = 'auto' }
                3 { $startMode = 'demand' }
                4 { $startMode = 'disabled' }
            }
        }

        $startedService = $false
        if ($null -ne $startMode) {
            if ($RegistryHive -eq [Microsoft.Win32.RegistryHive]::LocalMachine) {
                $resolvedSc = if ([string]::IsNullOrWhiteSpace($ScExe)) {
                    Get-System32ToolPath -ToolName 'sc.exe'
                }
                else {
                    $ScExe
                }
                $shwSvc = Get-Service -Name 'ShellHWDetection' -ErrorAction SilentlyContinue
                if ($null -ne $shwSvc) {
                    Invoke-NativeProcess -FilePath $resolvedSc -Arguments @('config', 'ShellHWDetection', 'start=', $startMode) -TimeoutMs 15000 | Out-Null
                    if ([int]$origStart -eq 2) {
                        if ($shwSvc.Status -ne [System.ServiceProcess.ServiceControllerStatus]::Running) {
                            Start-Service -Name 'ShellHWDetection' -ErrorAction SilentlyContinue
                        }
                        $startedService = $true
                    }
                }
            }
            else {
                $shwKey = $baseKey.CreateSubKey($ShellHwServiceSubKey, $true)
                if ($null -ne $shwKey) {
                    $shwKey.SetValue('Start', [int]$origStart, [Microsoft.Win32.RegistryValueKind]::DWord)
                }
                $startedService = ([int]$origStart -eq 2)
            }
        }

        return [pscustomobject]@{
            RestoredStart  = $origStart
            StartMode      = $startMode
            StartedService = $startedService
        }
    }
    finally {
        if ($null -ne $shwKey) { $shwKey.Close() }
        if ($null -ne $aimKey) { $aimKey.Close() }
        if ($null -ne $baseKey) { $baseKey.Close() }
    }
}

function Stop-AndRemoveAimServices {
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
}

# ==============================================================================
# Core Actions: Mount, Dismount, Cleanup, Dispatch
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
    $aimLlExists = [System.IO.File]::Exists($aimLl)

    # Verify signed aim_ll.exe/aimapi.dll BEFORE Test-ActiveAimVolume / aim_ll.exe -l when present or volume/RamDyn active
    if ($aimLlExists -or $driveMounted -or $ramDynPids.Count -gt 0) {
        Test-AimLlSigned
    }

    $wasManagedAimDrive = (Test-ActiveAimVolume -DriveLetter $upper) -or (Test-ManagedAimDriveRegistry -DriveLetter $upper)

    $aimListed = $false
    if ($aimLlExists) {
        $listRes = Invoke-NativeProcess -FilePath $aimLl -Arguments @('-l', '-m', "${upper}:") -TimeoutMs 15000
        $listText = ($listRes.StdOut + "`n" + $listRes.StdErr)
        if ($listRes.ExitCode -eq 0 -and ($listText -match "(?im)Mounted at\s+${upper}:\\?" -or $listText -match '(?im)Device is\s+\\\\\?\\')) {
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

    # Best-effort Defender exclusion removal ONLY when drive matched managed AIM state/registry
    if ($wasManagedAimDrive -or (Test-ManagedAimDriveRegistry -DriveLetter $upper)) {
        Set-DefenderPathExclusion -DriveLetter $upper -Enable:$false -NonFatal -AllowRegisteredAim | Out-Null
    }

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
        [int]$DefenderExclusionFlag,

        [Parameter(Mandatory = $false)]
        [switch]$RefreshTrustedAimHashes,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$ExpectedInstalledDigest = ''
    )

    $upper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    $validLabel = Assert-ValidVolumeLabel -VolumeLabel $Label
    $validSid = Assert-ValidUserSid -Sid $UserSid
    Assert-StaticCommitHeadroom -SizeGB $SizeGB -Dynamic $Dynamic
    Assert-InstalledAimTrusted -RefreshTrustedAimHashes:$RefreshTrustedAimHashes -ExpectedInstalledDigest $ExpectedInstalledDigest
    Ensure-AimTkRdService
    Assert-DriveUnoccupied -DriveLetter $upper -MessagePrefix 'Target drive'

    $rootPath = "${upper}:\"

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
            Save-ShellHWDetectionOriginalStart | Out-Null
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
        Set-DefenderPathExclusion -DriveLetter $upper -Enable:$true -NonFatal -AllowRegisteredAim | Out-Null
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

    Stop-AndRemoveAimServices -ScExe $ScExe
    Restore-ShellHWDetectionOriginalStart -ScExe $ScExe | Out-Null
}

# ==============================================================================
# Provisioner Active Mutex & Per-Action Entry Helpers
# ==============================================================================

function Enter-ProvisionerActiveMutex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$UserSid = ''
    )

    $mutexSec = $null
    try {
        $mutexSec = New-Object System.Security.AccessControl.MutexSecurity
        $systemSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
        $adminSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
        $allowType = [System.Security.AccessControl.AccessControlType]::Allow

        $mutexSec.AddAccessRule((New-Object System.Security.AccessControl.MutexAccessRule($systemSid, [System.Security.AccessControl.MutexRights]::FullControl, $allowType)))
        $mutexSec.AddAccessRule((New-Object System.Security.AccessControl.MutexAccessRule($adminSid, [System.Security.AccessControl.MutexRights]::FullControl, $allowType)))

        if (-not [string]::IsNullOrWhiteSpace($UserSid) -and [regex]::IsMatch($UserSid, '\AS-1-(?:5-21|12-1)-[0-9]+(?:-[0-9]+)*\z')) {
            $userSecId = New-Object System.Security.Principal.SecurityIdentifier($UserSid)
            $mutexSec.AddAccessRule((New-Object System.Security.AccessControl.MutexAccessRule($userSecId, [System.Security.AccessControl.MutexRights]::Synchronize, $allowType)))
        }
    }
    catch {
        $mutexSec = $null
    }

    $candidates = @("Global\$($script:ProvisionerActiveMutexName)", "Local\$($script:ProvisionerActiveMutexName)")
    $lastUnauthorized = $null
    foreach ($mutexName in $candidates) {
        $mutex = $null
        $createdNew = $false
        try {
            if ($mutexName.StartsWith('Global\') -and $null -ne $mutexSec) {
                $mutex = New-Object System.Threading.Mutex($false, $mutexName, [ref]$createdNew, $mutexSec)
                if (-not $createdNew) {
                    try { $mutex.SetAccessControl($mutexSec) } catch {}
                }
            }
            else {
                $mutex = New-Object System.Threading.Mutex($false, $mutexName, [ref]$createdNew)
            }

            $acquired = $false
            try {
                $acquired = $mutex.WaitOne(0)
            }
            catch [System.Threading.AbandonedMutexException] {
                $acquired = $true
            }

            if (-not $acquired) {
                $mutex.Dispose()
                throw "Another Elevated-AimProvisioner instance is already active (${mutexName})."
            }

            return [pscustomobject]@{
                Mutex = $mutex
                Owned = $true
                Name  = $mutexName
            }
        }
        catch [System.UnauthorizedAccessException] {
            $lastUnauthorized = $_
            if ($null -ne $mutex) {
                try { $mutex.Dispose() } catch {}
            }
            continue
        }
        catch {
            if ($null -ne $mutex) {
                try { $mutex.Dispose() } catch {}
            }
            throw
        }
    }

    if ($null -ne $lastUnauthorized) {
        throw $lastUnauthorized.Exception
    }
    throw 'Failed to acquire provisioner active mutex.'
}

function Exit-ProvisionerActiveMutex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [pscustomobject]$Handle = $null
    )

    if ($null -eq $Handle) {
        return
    }

    if ($null -ne $Handle.Mutex) {
        if ($Handle.Owned) {
            try { $Handle.Mutex.ReleaseMutex() } catch {}
        }
        try { $Handle.Mutex.Dispose() } catch {}
    }
}

function Clear-DirectoryContentsReparseSafe {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    Assert-PathNotReparsePoint -Path $Path -ExpectDirectory -Context 'Directory to clear'

    $dirInfo = New-Object System.IO.DirectoryInfo($Path)
    foreach ($entry in @($dirInfo.GetFileSystemInfos())) {
        if ($null -eq $entry) { continue }
        $isReparse = (($entry.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
        if ($entry -is [System.IO.DirectoryInfo]) {
            if ($isReparse) {
                [System.IO.Directory]::Delete($entry.FullName, $false)
            }
            else {
                Clear-DirectoryContentsReparseSafe -Path $entry.FullName
                [System.IO.Directory]::Delete($entry.FullName, $false)
            }
        }
        else {
            if ($isReparse) {
                [System.IO.File]::Delete($entry.FullName)
            }
            else {
                $attrs = [System.IO.File]::GetAttributes($entry.FullName)
                if (($attrs -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {
                    [System.IO.File]::SetAttributes($entry.FullName, ($attrs -band (-bnot [System.IO.FileAttributes]::ReadOnly)))
                }
                [System.IO.File]::Delete($entry.FullName)
            }
        }
    }
}

function Stop-AndRemoveNamedService {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ScExe,

        [Parameter(Mandatory = $true)]
        [string]$ServiceName
    )

    $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if ($null -ne $svc) {
        if ($svc.Status -ne [System.ServiceProcess.ServiceControllerStatus]::Stopped) {
            Stop-Service -Name $ServiceName -Force -ErrorAction SilentlyContinue
        }
        $delSvc = Invoke-NativeProcess -FilePath $ScExe -Arguments @('delete', $ServiceName) -TimeoutMs 15000
        if ($delSvc.ExitCode -ne 0) {
            Write-Warning "sc.exe delete ${ServiceName} returned exit $($delSvc.ExitCode): $($delSvc.StdErr)"
        }
    }
}

function Get-PhdskmntOemInfNames {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$PnputilOutput = ''
    )

    if ([string]::IsNullOrWhiteSpace($PnputilOutput)) {
        return @()
    }

    $results = New-Object System.Collections.Generic.List[string]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    $coarseBlocks = $PnputilOutput -split '\r?\n\s*\r?\n'
    foreach ($coarse in $coarseBlocks) {
        if ([string]::IsNullOrWhiteSpace($coarse)) { continue }
        $subBlocks = $coarse -split '(?m)(?=^[^\r\n]*\boem\d+\.inf\b)'
        foreach ($blk in $subBlocks) {
            if ([string]::IsNullOrWhiteSpace($blk)) { continue }
            if ($blk -match '(?i)\bphdskmnt\.inf\b') {
                $oemMatch = [regex]::Match($blk, '(?i)\b(oem\d+\.inf)\b')
                if ($oemMatch.Success) {
                    $oemName = $oemMatch.Groups[1].Value.ToLowerInvariant()
                    if ($seen.Add($oemName)) {
                        $results.Add($oemName)
                    }
                }
            }
        }
    }

    return @($results.ToArray())
}

function Invoke-StagedCleanAimTeardown {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [pscustomobject]$StagedPackage,

        [Parameter(Mandatory = $true)]
        [string]$ScExe,

        [Parameter(Mandatory = $false)]
        [switch]$Force,

        [Parameter(Mandatory = $false)]
        [switch]$PreserveExternalAimConfig,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$CleanupDriveLetter = '',

        [Parameter(Mandatory = $false)]
        [string]$AimInstallDir = $script:DefaultAimInstallDir,

        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$TrustedRegistrySubKey = $script:TrustedAimRegSubKey,

        [Parameter(Mandatory = $false)]
        [string]$AimRegistrySubKey = $script:AimRegSubKey,

        [Parameter(Mandatory = $false)]
        [string]$UninstallSubKey = $script:AimUninstallSubKey,

        [Parameter(Mandatory = $false)]
        [ValidateRange(0, 10000)]
        [int]$DriverUnloadRetryDelayMs = 1000
    )

    # SECURITY INVARIANT: Never execute any binary from $AimInstallDir.
    # Use ONLY the verified staged aim_ll.exe extracted from $StagedPackage.
    $stagedAimLl = [System.IO.Path]::Combine([string]$StagedPackage.ExtractDir, 'aim_ll.exe')
    if (-not [System.IO.File]::Exists($stagedAimLl)) {
        throw "Verified staged aim_ll.exe missing at '${stagedAimLl}'."
    }

    $mountedLetters = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $unitOnlyIds = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)

    $listText = Get-AimLlFullListOutput -AimLlPath $stagedAimLl
    if (-not [string]::IsNullOrWhiteSpace($listText)) {
        foreach ($m in [regex]::Matches($listText, '(?im)Mounted at\s+([A-Za-z]):\\?')) {
            [void]$mountedLetters.Add($m.Groups[1].Value.ToUpperInvariant())
        }
        $blocks = $listText -split '(?im)(?=^\s*(?:Device\s+number\s+[0-9a-f]+|Unit\s+\d+))'
        foreach ($blk in $blocks) {
            $um = [regex]::Match($blk, '(?im)^\s*(?:Device\s+number\s+([0-9a-f]{1,8})|Unit\s+(\d+))')
            if ($um.Success -and ($blk -notmatch '(?im)Mounted at\s+[A-Za-z]:\\?')) {
                $uid = if ($um.Groups[1].Success) { $um.Groups[1].Value } else { $um.Groups[2].Value }
                [void]$unitOnlyIds.Add($uid)
            }
        }
    }

    foreach ($cf in @(Get-CimAimDisks -ExcludeDriveUpper '')) {
        if (-not [string]::IsNullOrWhiteSpace($cf.DriveLetter)) {
            [void]$mountedLetters.Add($cf.DriveLetter.ToUpperInvariant())
        }
    }
    foreach ($pf in @(Get-RamDynProcessDisks -ExcludeDriveUpper '')) {
        if (-not [string]::IsNullOrWhiteSpace($pf.DriveLetter)) {
            [void]$mountedLetters.Add($pf.DriveLetter.ToUpperInvariant())
        }
    }

    # Step 1: Dismount all active AIM virtual disks via verified staged aim_ll.exe
    foreach ($ltr in @($mountedLetters)) {
        if ($ltr -eq 'C') { continue }
        $dismRes = Invoke-NativeProcess -FilePath $stagedAimLl -Arguments @('-d', '-m', "${ltr}:") -TimeoutMs 30000
        if ($dismRes.ExitCode -ne 0) {
            if ($Force) {
                Write-Warning "Graceful dismount (-d) failed for ${ltr}: (exit $($dismRes.ExitCode)); retrying with forced dismount (-D)."
                $forceRes = Invoke-NativeProcess -FilePath $stagedAimLl -Arguments @('-D', '-m', "${ltr}:") -TimeoutMs 30000
                if ($forceRes.ExitCode -ne 0) {
                    throw "Forced dismount (-D) failed for ${ltr}: (exit $($forceRes.ExitCode)): $($forceRes.StdOut) $($forceRes.StdErr)"
                }
            }
            else {
                throw "Failed to dismount ${ltr}: cleanly (exit $($dismRes.ExitCode)); open handles may be locking the volume. $($dismRes.StdErr)"
            }
        }
    }

    foreach ($unitId in @($unitOnlyIds)) {
        $dismUnit = Invoke-NativeProcess -FilePath $stagedAimLl -Arguments @('-d', '-u', $unitId) -TimeoutMs 30000
        if ($dismUnit.ExitCode -ne 0) {
            if ($Force) {
                Write-Warning "Graceful dismount (-d) failed for unit ${unitId} (exit $($dismUnit.ExitCode)); retrying with forced dismount (-D)."
                $forceUnit = Invoke-NativeProcess -FilePath $stagedAimLl -Arguments @('-D', '-u', $unitId) -TimeoutMs 30000
                if ($forceUnit.ExitCode -ne 0) {
                    throw "Forced dismount (-D) failed for unit ${unitId} (exit $($forceUnit.ExitCode)): $($forceUnit.StdOut) $($forceUnit.StdErr)"
                }
            }
            else {
                throw "Failed to dismount AIM unit ${unitId} cleanly (exit $($dismUnit.ExitCode))."
            }
        }
    }

    if ($mountedLetters.Count -gt 0 -or $unitOnlyIds.Count -gt 0) {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $allExited = $false
        while ($sw.Elapsed.TotalSeconds -lt 15) {
            $stillMounted = $false
            foreach ($ltr in @($mountedLetters)) {
                if ($ltr -ne 'C' -and [System.IO.Directory]::Exists("${ltr}:\")) {
                    $stillMounted = $true
                    break
                }
            }
            $remRamDyn = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='RamDyn.exe'" -ErrorAction SilentlyContinue)
            if ((-not $stillMounted) -and ($remRamDyn.Count -eq 0)) {
                $allExited = $true
                break
            }
            Start-Sleep -Milliseconds 200
        }
        $sw.Stop()
        if (-not $allExited) {
            throw 'Timed out waiting for AIM virtual disk(s) and RamDyn.exe processes to exit during clean teardown.'
        }
    }

    # Step 2: Stop AIM services & terminate residual helper processes after dismount succeeded
    foreach ($svcName in @('AIMtkRD', 'AIMtk-svc')) {
        $svc = Get-Service -Name $svcName -ErrorAction SilentlyContinue
        if ($null -ne $svc -and $svc.Status -ne [System.ServiceProcess.ServiceControllerStatus]::Stopped) {
            Stop-Service -Name $svcName -Force -ErrorAction SilentlyContinue
        }
    }
    $taskkillExe = Get-System32ToolPath -ToolName 'taskkill.exe'
    if ([System.IO.File]::Exists($taskkillExe)) {
        foreach ($img in @('AIMtk-svc.exe', 'RamDyn.exe')) {
            Invoke-NativeProcess -FilePath $taskkillExe -Arguments @('/F', '/IM', $img) -TimeoutMs 10000 | Out-Null
        }
    }

    # Step 3: Uninstall kernel driver using verified staged aim_ll.exe, then unconditionally clean DriverStore via pnputil.exe
    # Immediately after removing ROOT\SCSIADAPTER\0000 ("1 device(s) removed"), Windows may take
    # a short moment to finish unloading phdskmnt.sys, causing DeleteFile Access Denied (exit 3).
    # Wait for phdskmnt to stop/unload and retry --uninstall once when the first call returns non-zero.
    $phdskSvc = Get-Service -Name 'phdskmnt' -ErrorAction SilentlyContinue
    if ($null -ne $phdskSvc) {
        $unDrv = Invoke-NativeProcess -FilePath $stagedAimLl -Arguments @('--uninstall') -TimeoutMs 60000
        if ($unDrv.ExitCode -ne 0) {
            $swDrv = [System.Diagnostics.Stopwatch]::StartNew()
            while ($swDrv.Elapsed.TotalSeconds -lt 5) {
                $curDrv = Get-Service -Name 'phdskmnt' -ErrorAction SilentlyContinue
                if ($null -eq $curDrv -or $curDrv.Status -eq [System.ServiceProcess.ServiceControllerStatus]::Stopped) {
                    break
                }
                Start-Sleep -Milliseconds 200
            }
            $swDrv.Stop()
            if ($DriverUnloadRetryDelayMs -gt 0) {
                Start-Sleep -Milliseconds $DriverUnloadRetryDelayMs
            }
            $curDrvAfter = Get-Service -Name 'phdskmnt' -ErrorAction SilentlyContinue
            if ($null -ne $curDrvAfter) {
                $unDrvRetry = Invoke-NativeProcess -FilePath $stagedAimLl -Arguments @('--uninstall') -TimeoutMs 60000
                if ($unDrvRetry.ExitCode -ne 0) {
                    Write-Warning "Staged aim_ll.exe --uninstall returned exit $($unDrvRetry.ExitCode) after retry (initial exit $($unDrv.ExitCode)): $($unDrvRetry.StdOut) $($unDrvRetry.StdErr)"
                }
            }
        }
    }

    $pnputilExe = Get-System32ToolPath -ToolName 'pnputil.exe'
    $enumRes = Invoke-NativeProcess -FilePath $pnputilExe -Arguments @('/enum-drivers') -TimeoutMs 30000
    $enumText = ($enumRes.StdOut + "`n" + $enumRes.StdErr)
    if ($enumRes.ExitCode -eq 0 -and (-not [string]::IsNullOrWhiteSpace($enumText))) {
        foreach ($oemInf in @(Get-PhdskmntOemInfNames -PnputilOutput $enumText)) {
            $delDrv = Invoke-NativeProcess -FilePath $pnputilExe -Arguments @('/delete-driver', $oemInf, '/uninstall', '/force') -TimeoutMs 60000
            if ($delDrv.ExitCode -ne 0) {
                Write-Warning "pnputil.exe /delete-driver ${oemInf} /uninstall /force returned exit $($delDrv.ExitCode): $($delDrv.StdOut) $($delDrv.StdErr)"
            }
        }
    }

    # Step 4: Remove AIM services (including phdskmnt if still registered)
    Stop-AndRemoveNamedService -ScExe $ScExe -ServiceName 'AIMtkRD'
    Stop-AndRemoveNamedService -ScExe $ScExe -ServiceName 'AIMtk-svc'
    $phdskAfter = Get-Service -Name 'phdskmnt' -ErrorAction SilentlyContinue
    if ($null -ne $phdskAfter) {
        Stop-Service -Name 'phdskmnt' -Force -ErrorAction SilentlyContinue
        Stop-AndRemoveNamedService -ScExe $ScExe -ServiceName 'phdskmnt'
    }

    # Step 5: Purge all files/subdirectories inside $AimInstallDir (reparse-safe)
    if ([System.IO.Directory]::Exists($AimInstallDir)) {
        Clear-DirectoryContentsReparseSafe -Path $AimInstallDir
        if ((-not $PreserveExternalAimConfig) -and (([System.IO.Directory]::GetFileSystemEntries($AimInstallDir)).Count -eq 0)) {
            [System.IO.Directory]::Delete($AimInstallDir, $false)
        }
    }

    # Step 6: Clear trusted digests store
    Remove-TrustedAimDigests -RegistryHive $RegistryHive -RegistrySubKey $TrustedRegistrySubKey

    # Step 7: Registry cleanup (preserve external configs vs full clean uninstall)
    $cleanupUpper = ''
    if (-not [string]::IsNullOrWhiteSpace($CleanupDriveLetter)) {
        $cleanupUpper = Assert-ValidDriveLetter -Letter $CleanupDriveLetter -ParameterName 'CleanupDriveLetter'
    }

    if ($PreserveExternalAimConfig) {
        if (-not [string]::IsNullOrEmpty($cleanupUpper)) {
            if (Test-ManagedAimDriveRegistry -DriveLetter $cleanupUpper -RegistryHive $RegistryHive -RegistrySubKey $AimRegistrySubKey) {
                if ($RegistryHive -eq [Microsoft.Win32.RegistryHive]::LocalMachine) {
                    Set-DefenderPathExclusion -DriveLetter $cleanupUpper -Enable:$false -NonFatal -AllowRegisteredAim | Out-Null
                }
                Remove-AimDriveRegistryKeys -DriveLetter $cleanupUpper -RegistryHive $RegistryHive -RegistrySubKey $AimRegistrySubKey | Out-Null
            }
        }
        # Clear Uninstall\AIM-tk and AIM-tk\DriverVersion while keeping external <Drive>_* keys,
        # so the subsequent config.exe /fullsilent performs a full fresh driver + 10-file install
        # instead of entering partial upgrade mode over the purged AIM Toolkit folder.
        $baseKeyKeep = $null
        try {
            $baseKeyKeep = [Microsoft.Win32.RegistryKey]::OpenBaseKey($RegistryHive, [Microsoft.Win32.RegistryView]::Registry64)
            $baseKeyKeep.DeleteSubKeyTree($UninstallSubKey, $false)
            $aimRegKeep = $baseKeyKeep.OpenSubKey($AimRegistrySubKey, $true)
            if ($null -ne $aimRegKeep) {
                try {
                    $aimRegKeep.DeleteValue('DriverVersion', $false)
                }
                finally {
                    $aimRegKeep.Close()
                }
            }
        }
        finally {
            if ($null -ne $baseKeyKeep) { $baseKeyKeep.Close() }
        }
    }
    else {
        if (-not [string]::IsNullOrEmpty($cleanupUpper) -and $RegistryHive -eq [Microsoft.Win32.RegistryHive]::LocalMachine) {
            if (Test-ManagedAimDriveRegistry -DriveLetter $cleanupUpper -RegistryHive $RegistryHive -RegistrySubKey $AimRegistrySubKey) {
                Set-DefenderPathExclusion -DriveLetter $cleanupUpper -Enable:$false -NonFatal -AllowRegisteredAim | Out-Null
            }
        }
        $savedShwStart = Get-ShellHWDetectionOriginalStart -RegistryHive $RegistryHive -AimRegistrySubKey $AimRegistrySubKey
        $baseKey = $null
        try {
            $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey($RegistryHive, [Microsoft.Win32.RegistryView]::Registry64)
            $baseKey.DeleteSubKeyTree($AimRegistrySubKey, $false)
            $baseKey.DeleteSubKeyTree($UninstallSubKey, $false)
            if ($RegistryHive -eq [Microsoft.Win32.RegistryHive]::LocalMachine) {
                foreach ($ctxKey in @(
                    'SOFTWARE\Classes\*\shell\AIMtkMountFile',
                    'SOFTWARE\Classes\Drive\shell\AIMtkSaveImage',
                    'SOFTWARE\Classes\Drive\shell\AIMtkUnmount'
                )) {
                    $baseKey.DeleteSubKeyTree($ctxKey, $false)
                }
            }
        }
        finally {
            if ($null -ne $baseKey) { $baseKey.Close() }
        }
        Restore-ShellHWDetectionOriginalStart -ScExe $ScExe -SavedStartType $savedShwStart -RegistryHive $RegistryHive -AimRegistrySubKey $AimRegistrySubKey | Out-Null
    }
}

function Invoke-AimActionInstall {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$ScExe = ''
    )

    if ([string]::IsNullOrWhiteSpace($ScExe)) {
        $ScExe = Get-System32ToolPath -ToolName 'sc.exe'
    }

    if ($CleanReinstall) {
        $stagedPkg = Expand-VerifiedAimPackage `
            -InstallerPath $InstallerPath `
            -ExpectedSha256 $ExpectedSha256 `
            -AllowUnpinnedInstaller:$AllowUnpinnedInstaller
        try {
            $driveUpper = if ($UpdateOnly) {
                ''
            }
            else {
                Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
            }
            if (-not $UpdateOnly) {
                $validLabel = Assert-ValidVolumeLabel -VolumeLabel $Label
                $validSid = Assert-ValidUserSid -Sid $UserSid
                Assert-StaticCommitHeadroom -SizeGB $SizeGB -Dynamic $Dynamic
                Assert-DriveUnoccupied -DriveLetter $driveUpper -MessagePrefix 'Target drive'
            }

            Invoke-StagedCleanAimTeardown `
                -StagedPackage $stagedPkg `
                -ScExe $ScExe `
                -Force:$ForceDismount `
                -PreserveExternalAimConfig `
                -CleanupDriveLetter $driveUpper

            Invoke-VerifiedAimInstaller -StagedPackage $stagedPkg

            if (Test-AimRebootRequired -MountSucceeded:$true) {
                [Console]::Out.WriteLine('[cached-ram-build] STATUS=REBOOT_REQUIRED')
                return 0
            }

            if ($UpdateOnly) {
                $extRegDisks = @(Get-AimRegistryDisks)
                if ($extRegDisks.Count -gt 0) {
                    Ensure-AimTkRdService
                    Start-Service -Name 'AIMtkRD' -ErrorAction SilentlyContinue
                }
                [Console]::Out.WriteLine('[cached-ram-build] STATUS=OK UPDATE_ONLY=1')
                return 0
            }

            Assert-DriveUnoccupied -DriveLetter $driveUpper -MessagePrefix 'Target drive'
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
        finally {
            Remove-StagingDirsSafe -StagedPackage $stagedPkg
        }
    }

    if ($UpdateOnly) {
        Install-AimToolkitFromPackage `
            -InstallerPath $InstallerPath `
            -ExpectedSha256 $ExpectedSha256 `
            -AllowUnpinnedInstaller:$AllowUnpinnedInstaller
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
    Assert-DriveUnoccupied -DriveLetter $driveUpper -MessagePrefix 'Target drive'

    if (-not [string]::IsNullOrWhiteSpace($InstallerPath)) {
        Install-AimToolkitFromPackage `
            -InstallerPath $InstallerPath `
            -ExpectedSha256 $ExpectedSha256 `
            -AllowUnpinnedInstaller:$AllowUnpinnedInstaller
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
        -DefenderExclusionFlag $SetDefenderExclusion `
        -RefreshTrustedAimHashes:$RefreshTrustedAimHashes `
        -ExpectedInstalledDigest $ExpectedInstalledDigest)
}

function Invoke-AimActionMount {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$ScExe = ''
    )

    if ([string]::IsNullOrWhiteSpace($ScExe)) {
        $ScExe = Get-System32ToolPath -ToolName 'sc.exe'
    }

    $driveUpper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    $validLabel = Assert-ValidVolumeLabel -VolumeLabel $Label
    $validSid = Assert-ValidUserSid -Sid $UserSid
    Assert-StaticCommitHeadroom -SizeGB $SizeGB -Dynamic $Dynamic

    if ($CleanReinstall) {
        $stagedPkg = Expand-VerifiedAimPackage `
            -InstallerPath $InstallerPath `
            -ExpectedSha256 $ExpectedSha256 `
            -AllowUnpinnedInstaller:$AllowUnpinnedInstaller
        try {
            Invoke-StagedCleanAimTeardown `
                -StagedPackage $stagedPkg `
                -ScExe $ScExe `
                -Force:$ForceDismount `
                -PreserveExternalAimConfig `
                -CleanupDriveLetter $driveUpper

            Invoke-VerifiedAimInstaller -StagedPackage $stagedPkg

            if (Test-AimRebootRequired -MountSucceeded:$true) {
                [Console]::Out.WriteLine('[cached-ram-build] STATUS=REBOOT_REQUIRED')
                return 0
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
        finally {
            Remove-StagingDirsSafe -StagedPackage $stagedPkg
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
        -DefenderExclusionFlag $SetDefenderExclusion `
        -RefreshTrustedAimHashes:$RefreshTrustedAimHashes `
        -ExpectedInstalledDigest $ExpectedInstalledDigest)
}

function Test-AimDriverBinaryChanged {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [pscustomobject]$StagedPackage,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$DriverPath = ''
    )

    $resolvedDriver = Resolve-AimDriverPath -DriverPath $DriverPath
    $extractedSys = [System.IO.Path]::Combine([string]$StagedPackage.ExtractDir, 'driver\Win10\x64\phdskmnt.sys')
    if (-not [System.IO.File]::Exists($extractedSys)) {
        throw "Extracted AIM driver missing at '${extractedSys}'."
    }
    if (-not [System.IO.File]::Exists($resolvedDriver)) {
        return $true
    }

    $installedHash = Get-FileSha256Hex -FilePath $resolvedDriver
    $extractedHash = Get-FileSha256Hex -FilePath $extractedSys
    return ($installedHash -ne $extractedHash)
}

function Get-AimLlUnitIdList {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$AimLlPath
    )

    if ([string]::IsNullOrWhiteSpace($AimLlPath) -or (-not [System.IO.File]::Exists($AimLlPath))) {
        return @()
    }

    $res = Invoke-NativeProcess -FilePath $AimLlPath -Arguments @('-l') -TimeoutMs 15000
    $summary = ($res.StdOut + "`n" + $res.StdErr).Trim()
    if ([string]::IsNullOrWhiteSpace($summary)) {
        return @()
    }

    $ids = New-Object System.Collections.Generic.List[string]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($m in [regex]::Matches($summary, '(?im)^\s*(?:Device\s+number\s+([0-9a-f]{1,8})|Unit\s+(\d+))\b')) {
        $uid = if ($m.Groups[1].Success) { $m.Groups[1].Value } else { $m.Groups[2].Value }
        if ($seen.Add($uid)) {
            $ids.Add($uid)
        }
    }
    return @($ids.ToArray())
}

function Invoke-DismountAllAimUnitsWithAimLl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$AimLlPath,

        [Parameter(Mandatory = $false)]
        [switch]$Force,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$PrimaryOldDriveLetter = ''
    )

    if (-not [System.IO.File]::Exists($AimLlPath)) {
        throw "aim_ll.exe not found at '${AimLlPath}'."
    }

    $mountedLetters = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $unitOnlyIds = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    $listText = Get-AimLlFullListOutput -AimLlPath $AimLlPath
    if (-not [string]::IsNullOrWhiteSpace($listText)) {
        foreach ($m in [regex]::Matches($listText, '(?im)Mounted at\s+([A-Za-z]):\\?')) {
            [void]$mountedLetters.Add($m.Groups[1].Value.ToUpperInvariant())
        }
        $blocks = $listText -split '(?im)(?=^\s*(?:Device\s+number\s+[0-9a-f]+|Unit\s+\d+))'
        foreach ($blk in $blocks) {
            $um = [regex]::Match($blk, '(?im)^\s*(?:Device\s+number\s+([0-9a-f]{1,8})|Unit\s+(\d+))')
            if ($um.Success -and ($blk -notmatch '(?im)Mounted at\s+[A-Za-z]:\\?')) {
                $uid = if ($um.Groups[1].Success) { $um.Groups[1].Value } else { $um.Groups[2].Value }
                [void]$unitOnlyIds.Add($uid)
            }
        }
    }

    foreach ($cf in @(Get-CimAimDisks -ExcludeDriveUpper '')) {
        if (-not [string]::IsNullOrWhiteSpace($cf.DriveLetter)) {
            [void]$mountedLetters.Add($cf.DriveLetter.ToUpperInvariant())
        }
    }
    foreach ($pf in @(Get-RamDynProcessDisks -ExcludeDriveUpper '')) {
        if (-not [string]::IsNullOrWhiteSpace($pf.DriveLetter)) {
            [void]$mountedLetters.Add($pf.DriveLetter.ToUpperInvariant())
        }
    }

    $dismountFlag = if ($Force) { '-D' } else { '-d' }
    foreach ($ltr in @($mountedLetters)) {
        if ($ltr -eq 'C') { continue }
        $dismRes = Invoke-NativeProcess -FilePath $AimLlPath -Arguments @('-d', '-m', "${ltr}:") -TimeoutMs 30000
        if ($dismRes.ExitCode -ne 0) {
            if ($Force) {
                Write-Warning "Graceful dismount (-d) failed for ${ltr}: (exit $($dismRes.ExitCode)); retrying with forced dismount (-D)."
                $forceRes = Invoke-NativeProcess -FilePath $AimLlPath -Arguments @($dismountFlag, '-m', "${ltr}:") -TimeoutMs 30000
                if ($forceRes.ExitCode -ne 0) {
                    throw "Forced dismount (-D) failed for ${ltr}: (exit $($forceRes.ExitCode)): $($forceRes.StdOut) $($forceRes.StdErr)"
                }
            }
            else {
                throw "Failed to dismount ${ltr}: cleanly (exit $($dismRes.ExitCode)); open handles may be locking the volume. $($dismRes.StdErr)"
            }
        }
        if (Test-ManagedAimDriveRegistry -DriveLetter $ltr) {
            Set-DefenderPathExclusion -DriveLetter $ltr -Enable:$false -NonFatal -AllowRegisteredAim | Out-Null
            Remove-AimDriveRegistryKeys -DriveLetter $ltr | Out-Null
        }
    }

    foreach ($unitId in @($unitOnlyIds)) {
        $dismUnit = Invoke-NativeProcess -FilePath $AimLlPath -Arguments @('-d', '-u', $unitId) -TimeoutMs 30000
        if ($dismUnit.ExitCode -ne 0) {
            if ($Force) {
                Write-Warning "Graceful dismount (-d) failed for unit ${unitId} (exit $($dismUnit.ExitCode)); retrying with forced dismount (-D)."
                $forceUnit = Invoke-NativeProcess -FilePath $AimLlPath -Arguments @($dismountFlag, '-u', $unitId) -TimeoutMs 30000
                if ($forceUnit.ExitCode -ne 0) {
                    throw "Forced dismount (-D) failed for unit ${unitId} (exit $($forceUnit.ExitCode)): $($forceUnit.StdOut) $($forceUnit.StdErr)"
                }
            }
            else {
                throw "Failed to dismount AIM unit ${unitId} cleanly (exit $($dismUnit.ExitCode))."
            }
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($PrimaryOldDriveLetter)) {
        $oldClean = Assert-ValidDriveLetter -Letter $PrimaryOldDriveLetter -ParameterName 'OldDriveLetter'
        if (Test-ManagedAimDriveRegistry -DriveLetter $oldClean) {
            Set-DefenderPathExclusion -DriveLetter $oldClean -Enable:$false -NonFatal -AllowRegisteredAim | Out-Null
            Remove-AimDriveRegistryKeys -DriveLetter $oldClean | Out-Null
        }
    }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $allCleared = $false
    while ($sw.Elapsed.TotalSeconds -lt 15) {
        $stillMounted = $false
        foreach ($ltr in @($mountedLetters)) {
            if ($ltr -ne 'C' -and [System.IO.Directory]::Exists("${ltr}:\")) {
                $stillMounted = $true
                break
            }
        }
        $remUnits = @(Get-AimLlUnitIdList -AimLlPath $AimLlPath)
        $remRamDyn = @(Get-RamDynProcessDisks -ExcludeDriveUpper '')
        if ((-not $stillMounted) -and ($remUnits.Count -eq 0) -and ($remRamDyn.Count -eq 0)) {
            $allCleared = $true
            break
        }
        Start-Sleep -Milliseconds 200
    }
    $sw.Stop()
    if (-not $allCleared) {
        $remUnitsAfter = @(Get-AimLlUnitIdList -AimLlPath $AimLlPath)
        $remRamDynAfter = @(Get-RamDynProcessDisks -ExcludeDriveUpper '')
        throw "Timed out waiting for 0 AIM units ($($remUnitsAfter -join ',')) and 0 RamDyn.exe processes ($($remRamDynAfter.Count)) before upgrade."
    }
}

function Invoke-AimActionRebuild {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$ScExe = ''
    )

    if ([string]::IsNullOrWhiteSpace($ScExe)) {
        $ScExe = Get-System32ToolPath -ToolName 'sc.exe'
    }

    $driveUpper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    $oldUpper = if ([string]::IsNullOrWhiteSpace($OldDriveLetter)) {
        $driveUpper
    }
    else {
        Assert-ValidDriveLetter -Letter $OldDriveLetter -ParameterName 'OldDriveLetter'
    }
    $validLabel = Assert-ValidVolumeLabel -VolumeLabel $Label
    $validSid = Assert-ValidUserSid -Sid $UserSid
    $relTemp = Assert-SafeOptionalTempRelPath -TempRelPath $TempRelPath
    Assert-StaticCommitHeadroom -SizeGB $SizeGB -Dynamic $Dynamic

    if ($driveUpper -ne $oldUpper) {
        Assert-DriveUnoccupied -DriveLetter $driveUpper -MessagePrefix 'Target new drive'
    }

    if ($MigrationMode -eq 'TempRamDisk' -and ((-not [string]::IsNullOrWhiteSpace($InstallerPath)) -or $CleanReinstall)) {
        throw '-MigrationMode TempRamDisk cannot be used when -InstallerPath or -CleanReinstall is specified.'
    }

    $stagingValidation = $null
    if ($MigrationMode -eq 'OnDisk' -and (-not [string]::IsNullOrWhiteSpace($StagingDir))) {
        $stagingValidation = Assert-SafeOnDiskStagingDir -StagingDir $StagingDir -OldDriveLetter $oldUpper -NewDriveLetter $driveUpper
    }

    # Pre-flight: verify trust or stage/verify installer BEFORE touching any mounted volume or staging
    $stagedPkg = $null
    if (-not [string]::IsNullOrWhiteSpace($InstallerPath)) {
        $stagedPkg = Expand-VerifiedAimPackage `
            -InstallerPath $InstallerPath `
            -ExpectedSha256 $ExpectedSha256 `
            -AllowUnpinnedInstaller:$AllowUnpinnedInstaller
    }
    else {
        Assert-InstalledAimTrusted -RefreshTrustedAimHashes:$RefreshTrustedAimHashes -ExpectedInstalledDigest $ExpectedInstalledDigest
    }

    $tempLetter = ''
    $runStagingDir = ''
    $stagedDisplayPath = ''
    $stagedDataWritten = $false
    $oldDismounted = $false
    $preserveStagingOnExit = $false

    try {
        $hasUserData = $false
        if ($MigrationMode -ne 'None' -and [System.IO.Directory]::Exists("${oldUpper}:\")) {
            $hasUserData = Test-VolumeHasUserData -DriveLetter $oldUpper -TempRelPath $relTemp
        }

        if ($MigrationMode -eq 'OnDisk' -and $hasUserData -and [string]::IsNullOrWhiteSpace($StagingDir)) {
            throw "-StagingDir is required when -MigrationMode OnDisk is used and user data exists on ${oldUpper}:\."
        }

        $resolvedOldSizeGB = $OldSizeGB
        if ([System.IO.Directory]::Exists("${oldUpper}:\")) {
            try {
                $oldDi = New-Object System.IO.DriveInfo("${oldUpper}:\")
                if ($oldDi.IsReady -and $oldDi.TotalSize -gt 0) {
                    $queriedGB = [int][math]::Ceiling($oldDi.TotalSize / 1073741824.0)
                    if ($queriedGB -gt 0) {
                        $resolvedOldSizeGB = $queriedGB
                    }
                }
            }
            catch {}
        }
        if ($resolvedOldSizeGB -lt 1) {
            $resolvedOldSizeGB = $SizeGB
        }

        # Step 1: Stage out user data (skipped automatically when !hasUserData or MigrationMode == 'None')
        if ($hasUserData) {
            $xdList = New-Object System.Collections.Generic.List[string]
            $xdList.Add('System Volume Information')
            $xdList.Add('$RECYCLE.BIN')
            if (-not [string]::IsNullOrWhiteSpace($relTemp)) {
                $xdList.Add("${oldUpper}:\${relTemp}")
            }

            if ($MigrationMode -eq 'TempRamDisk') {
                $tempLetter = Get-SpareTempDriveLetter -ExcludeLetters @($oldUpper, $driveUpper)
                $tempSizeGB = [math]::Min(128, [math]::Max([math]::Max($resolvedOldSizeGB, $SizeGB), 1))
                $stagedDisplayPath = "${tempLetter}:\"

                try {
                    Invoke-MountAimVolume `
                        -DriveLetter $tempLetter `
                        -SizeGB $tempSizeGB `
                        -Dynamic 1 `
                        -BlockSizeExp 17 `
                        -Label 'CRB_STAGE' `
                        -UserSid $validSid `
                        -WaitTimeoutSec $WaitTimeoutSec `
                        -DefenderExclusionFlag 0 | Out-Null
                }
                catch {
                    try { Remove-AimDriveRegistryKeys -DriveLetter $tempLetter | Out-Null } catch {}
                    throw
                }

                $tempMounted = [System.IO.Directory]::Exists("${tempLetter}:\")
                if ((-not $tempMounted) -or (Test-AimRebootRequired -MountSucceeded:$tempMounted)) {
                    # Do NOT dismount $oldUpper: if mounting temp RAMDisk hit REBOOT_REQUIRED; clean up ${tempLetter}_* keys
                    if ($tempMounted) {
                        try { Invoke-DismountAimVolume -DriveLetter $tempLetter -Force | Out-Null } catch {}
                    }
                    try { Remove-AimDriveRegistryKeys -DriveLetter $tempLetter | Out-Null } catch {}
                    return 0
                }

                try {
                    Invoke-RobocopyMirror -SourceDir "${oldUpper}:\" -DestDir "${tempLetter}:\" -ExcludeDirs @($xdList.ToArray()) | Out-Null
                    $stagedDataWritten = $true
                }
                catch {
                    try { Invoke-DismountAimVolume -DriveLetter $tempLetter -Force | Out-Null } catch {}
                    throw
                }
            }
            elseif ($MigrationMode -eq 'OnDisk') {
                $runStagingDir = New-OnDiskStagingRunDir -StagingBase $stagingValidation.StagingBase -UserSid $validSid
                $stagedDisplayPath = $runStagingDir
                try {
                    Invoke-RobocopyMirror -SourceDir "${oldUpper}:\" -DestDir $runStagingDir -ExcludeDirs @($xdList.ToArray()) | Out-Null
                    $stagedDataWritten = $true
                }
                catch {
                    Remove-OnDiskStagingRunDirSafe -RunStagingDir $runStagingDir -BaseStagingDir $stagingValidation.StagingBase
                    $runStagingDir = ''
                    throw
                }
            }
        }

        try {
            # Step 2: Always dismount old volume (+ multi-disk / zero-unit & zero-RamDyn verification on upgrade)
            if ($null -ne $stagedPkg) {
                $stagedAimLl = [System.IO.Path]::Combine([string]$stagedPkg.ExtractDir, 'aim_ll.exe')
                if (-not [System.IO.File]::Exists($stagedAimLl)) {
                    throw "Verified staged aim_ll.exe missing at '${stagedAimLl}'."
                }

                if ($CleanReinstall) {
                    Invoke-DismountAllAimUnitsWithAimLl -AimLlPath $stagedAimLl -Force:$ForceDismount -PrimaryOldDriveLetter $oldUpper
                    $oldDismounted = $true
                }
                else {
                    Invoke-DismountAimVolume -DriveLetter $oldUpper -Force:$ForceDismount
                    $oldDismounted = $true

                    $installedAimLl = [System.IO.Path]::Combine($script:DefaultAimInstallDir, 'aim_ll.exe')
                    $checkAimLl = if ([System.IO.File]::Exists($installedAimLl)) {
                        Test-AimLlSigned
                        $installedAimLl
                    }
                    else {
                        $stagedAimLl
                    }

                    $listAfterOld = Get-AimLlFullListOutput -AimLlPath $checkAimLl
                    $otherMounted = @(Get-AimListDisks -ExcludeDriveUpper '' -AimListOutput $listAfterOld | Where-Object { $_.Source -eq 'AimLlMounted' })
                    $otherCim = @(Get-CimAimDisks -ExcludeDriveUpper '')
                    $otherRamDyn = @(Get-RamDynProcessDisks -ExcludeDriveUpper '')

                    if (-not $DismountOtherAimDisks) {
                        if ($otherMounted.Count -gt 0 -or $otherCim.Count -gt 0 -or $otherRamDyn.Count -gt 0) {
                            $remDesc = @($otherMounted + $otherCim + $otherRamDyn | ForEach-Object { "$($_.Source):$($_.DriveLetter) ($($_.Detail))" }) -join '; '
                            throw "Other AIM virtual disk(s) or RamDyn.exe processes remain active (${remDesc}). Aborting before AIM upgrade with -DismountOtherAimDisks:`$false."
                        }

                        # Dismount any drive-letterless leftover/zombie unit (0 mounted / 0 CIM / 0 RamDyn) and verify 0 units
                        $zombieUnits = @(Get-AimLlUnitIdList -AimLlPath $checkAimLl)
                        foreach ($zu in $zombieUnits) {
                            $zRes = Invoke-NativeProcess -FilePath $checkAimLl -Arguments @('-d', '-u', $zu) -TimeoutMs 30000
                            if ($zRes.ExitCode -ne 0 -and $ForceDismount) {
                                $zRes = Invoke-NativeProcess -FilePath $checkAimLl -Arguments @('-D', '-u', $zu) -TimeoutMs 30000
                            }
                            if ($zRes.ExitCode -ne 0) {
                                throw "Failed dismounting leftover AIM unit ${zu} before upgrade (exit $($zRes.ExitCode))."
                            }
                        }
                    }
                    else {
                        Invoke-DismountAllAimUnitsWithAimLl -AimLlPath $checkAimLl -Force:$ForceDismount -PrimaryOldDriveLetter $oldUpper
                    }

                    # Final strict 0-unit / 0-RamDyn.exe verification before Step 3
                    $finalUnits = @(Get-AimLlUnitIdList -AimLlPath $checkAimLl)
                    $finalRamDyn = @(Get-RamDynProcessDisks -ExcludeDriveUpper '')
                    if ($finalUnits.Count -gt 0 -or $finalRamDyn.Count -gt 0) {
                        throw "Cannot proceed with AIM upgrade: $($finalUnits.Count) AIM unit(s) ($($finalUnits -join ',')) and $($finalRamDyn.Count) RamDyn.exe process(es) remain."
                    }
                }

                # Step 3: Optional driver upgrade vs user-mode-only upgrade
                $driverChanged = Test-AimDriverBinaryChanged -StagedPackage $stagedPkg
                if ($driverChanged -or $CleanReinstall) {
                    Invoke-StagedCleanAimTeardown `
                        -StagedPackage $stagedPkg `
                        -ScExe $ScExe `
                        -Force:$ForceDismount `
                        -PreserveExternalAimConfig `
                        -CleanupDriveLetter $oldUpper
                }
                else {
                    foreach ($svcName in @('AIMtkRD', 'AIMtk-svc')) {
                        $svc = Get-Service -Name $svcName -ErrorAction SilentlyContinue
                        if ($null -ne $svc -and $svc.Status -ne [System.ServiceProcess.ServiceControllerStatus]::Stopped) {
                            Stop-Service -Name $svcName -Force -ErrorAction SilentlyContinue
                        }
                    }
                    $taskkillExe = Get-System32ToolPath -ToolName 'taskkill.exe'
                    if ([System.IO.File]::Exists($taskkillExe)) {
                        foreach ($img in @('AIMtk-svc.exe', 'RamDyn.exe')) {
                            Invoke-NativeProcess -FilePath $taskkillExe -Arguments @('/F', '/IM', $img) -TimeoutMs 10000 | Out-Null
                        }
                    }
                }

                Invoke-VerifiedAimInstaller -StagedPackage $stagedPkg

                if (Test-AimRebootRequired -MountSucceeded:$true) {
                    if ($MigrationMode -eq 'OnDisk' -and (-not [string]::IsNullOrWhiteSpace($runStagingDir))) {
                        Remove-OnDiskStagingRunDirSafe -RunStagingDir $runStagingDir -BaseStagingDir $stagingValidation.StagingBase
                        $runStagingDir = ''
                    }
                    elseif ($stagedDataWritten -and (-not [string]::IsNullOrWhiteSpace($stagedDisplayPath))) {
                        $preserveStagingOnExit = $true
                        [Console]::Out.WriteLine("[cached-ram-build] STAGED_DATA_PRESERVED=${stagedDisplayPath}")
                    }
                    [Console]::Out.WriteLine('[cached-ram-build] STATUS=REBOOT_REQUIRED')
                    return 0
                }
            }
            else {
                Invoke-DismountAimVolume -DriveLetter $oldUpper -Force:$ForceDismount
                $oldDismounted = $true
            }

            # Step 4: Mount fresh target volume
            Invoke-MountAimVolume `
                -DriveLetter $driveUpper `
                -SizeGB $SizeGB `
                -Dynamic $Dynamic `
                -BlockSizeExp $BlockSizeExp `
                -Label $validLabel `
                -UserSid $validSid `
                -WaitTimeoutSec $WaitTimeoutSec `
                -DefenderExclusionFlag $SetDefenderExclusion | Out-Null

            $targetMounted = [System.IO.Directory]::Exists("${driveUpper}:\")
            if ((-not $targetMounted) -or (Test-AimRebootRequired -MountSucceeded:$targetMounted)) {
                if ($stagedDataWritten) {
                    if ($MigrationMode -eq 'OnDisk' -and (-not [string]::IsNullOrWhiteSpace($InstallerPath))) {
                        Remove-OnDiskStagingRunDirSafe -RunStagingDir $runStagingDir -BaseStagingDir $stagingValidation.StagingBase
                        $runStagingDir = ''
                    }
                    else {
                        $preserveStagingOnExit = $true
                        [Console]::Out.WriteLine("[cached-ram-build] STAGED_DATA_PRESERVED=${stagedDisplayPath}")
                    }
                }
                return 0
            }

            # Step 5: Restore staged data
            if ($stagedDataWritten) {
                $restoreSrc = if ($MigrationMode -eq 'TempRamDisk') { "${tempLetter}:\" } else { $runStagingDir }
                Invoke-RobocopyMirror -SourceDir $restoreSrc -DestDir "${driveUpper}:\" -ExcludeDirs @('System Volume Information', '$RECYCLE.BIN') | Out-Null
            }

            # Step 6: Cleanup staging
            if ($stagedDataWritten) {
                if ($MigrationMode -eq 'TempRamDisk' -and (-not [string]::IsNullOrWhiteSpace($tempLetter))) {
                    Invoke-DismountAimVolume -DriveLetter $tempLetter -Force
                }
                elseif ($MigrationMode -eq 'OnDisk' -and (-not [string]::IsNullOrWhiteSpace($runStagingDir))) {
                    Remove-OnDiskStagingRunDirSafe -RunStagingDir $runStagingDir -BaseStagingDir $stagingValidation.StagingBase
                    $runStagingDir = ''
                }
            }

            return 0
        }
        catch {
            if ($oldDismounted) {
                [Console]::Out.WriteLine("[cached-ram-build] STATUS=UNMOUNTED OLD_DRIVE=${oldUpper}: NEW_DRIVE=${driveUpper}:")
            }
            if ($stagedDataWritten -and (-not [string]::IsNullOrWhiteSpace($stagedDisplayPath))) {
                $preserveStagingOnExit = $true
                [Console]::Out.WriteLine("[cached-ram-build] STAGED_DATA_PRESERVED=${stagedDisplayPath}")
                throw "$($_.Exception.Message) Staged data preserved at '${stagedDisplayPath}'."
            }
            throw
        }
    }
    finally {
        if ((-not $preserveStagingOnExit) -and (-not $stagedDataWritten) -and (-not [string]::IsNullOrWhiteSpace($runStagingDir))) {
            $baseToClean = if ($null -ne $stagingValidation) { $stagingValidation.StagingBase } else { '' }
            Remove-OnDiskStagingRunDirSafe -RunStagingDir $runStagingDir -BaseStagingDir $baseToClean
        }
        Remove-StagingDirsSafe -StagedPackage $stagedPkg
    }
}

function Invoke-AimActionSetVolumeLabel {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$RegistrySubKey = $script:AimRegSubKey
    )

    $driveUpper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    $validLabel = Assert-ValidVolumeLabel -VolumeLabel $Label
    Test-AimLlSigned

    $isManagedOrActive = (Test-ActiveAimVolume -DriveLetter $driveUpper) -or (Test-ManagedAimDriveRegistry -DriveLetter $driveUpper -RegistryHive $RegistryHive -RegistrySubKey $RegistrySubKey)
    if (-not $isManagedOrActive) {
        throw "Refusing SetVolumeLabel for '${driveUpper}:\': drive is not an active or managed AIM virtual volume."
    }

    if ([System.IO.Directory]::Exists("${driveUpper}:\")) {
        Set-Volume -DriveLetter $driveUpper -NewFileSystemLabel $validLabel -ErrorAction Stop
    }

    Set-AimDriveLabelRegistry -DriveLetter $driveUpper -Label $validLabel -RegistryHive $RegistryHive -RegistrySubKey $RegistrySubKey
    [Console]::Out.WriteLine("[cached-ram-build] STATUS=OK DRIVE=${driveUpper}: LABEL=${validLabel}")
    return 0
}

function Invoke-AimActionMoveDriveLetter {
    [CmdletBinding()]
    param()

    $newUpper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    $oldUpper = Assert-ValidDriveLetter -Letter $OldDriveLetter -ParameterName 'OldDriveLetter'
    if ($newUpper -eq $oldUpper) {
        throw "MoveDriveLetter requires -DriveLetter '${newUpper}' to differ from -OldDriveLetter '${oldUpper}'."
    }

    $validLabel = Assert-ValidVolumeLabel -VolumeLabel $Label
    $validSid = Assert-ValidUserSid -Sid $UserSid
    $relTemp = Assert-SafeOptionalTempRelPath -TempRelPath $TempRelPath
    Assert-StaticCommitHeadroom -SizeGB $SizeGB -Dynamic $Dynamic
    Assert-InstalledAimTrusted -RefreshTrustedAimHashes:$RefreshTrustedAimHashes -ExpectedInstalledDigest $ExpectedInstalledDigest
    Assert-DriveUnoccupied -DriveLetter $newUpper -MessagePrefix 'Target new drive'

    Invoke-MountAimVolume `
        -DriveLetter $newUpper `
        -SizeGB $SizeGB `
        -Dynamic $Dynamic `
        -BlockSizeExp $BlockSizeExp `
        -Label $validLabel `
        -UserSid $validSid `
        -WaitTimeoutSec $WaitTimeoutSec `
        -DefenderExclusionFlag $SetDefenderExclusion `
        -RefreshTrustedAimHashes:$RefreshTrustedAimHashes `
        -ExpectedInstalledDigest $ExpectedInstalledDigest | Out-Null

    $newMounted = [System.IO.Directory]::Exists("${newUpper}:\")
    if ((-not $newMounted) -or (Test-AimRebootRequired -MountSucceeded:$newMounted)) {
        # CRITICAL REBOOT_REQUIRED Guard: do NOT copy and do NOT dismount $oldUpper:
        return 0
    }

    if ([System.IO.Directory]::Exists("${oldUpper}:\") -and (Test-VolumeHasUserData -DriveLetter $oldUpper -TempRelPath $relTemp)) {
        $xdList = New-Object System.Collections.Generic.List[string]
        $xdList.Add('System Volume Information')
        $xdList.Add('$RECYCLE.BIN')
        if (-not [string]::IsNullOrWhiteSpace($relTemp)) {
            $xdList.Add("${oldUpper}:\${relTemp}")
        }
        try {
            Invoke-RobocopyMirror -SourceDir "${oldUpper}:\" -DestDir "${newUpper}:\" -ExcludeDirs @($xdList.ToArray()) | Out-Null
        }
        catch {
            try { Invoke-DismountAimVolume -DriveLetter $newUpper -Force | Out-Null } catch {}
            throw
        }
    }

    try {
        Invoke-DismountAimVolume -DriveLetter $oldUpper -Force:$ForceDismount
    }
    catch {
        try { Invoke-DismountAimVolume -DriveLetter $newUpper -Force | Out-Null } catch {}
        throw
    }

    [Console]::Out.WriteLine("[cached-ram-build] STATUS=OK DRIVE=${newUpper}: OLD_DRIVE=${oldUpper}:")
    return 0
}

function Invoke-AimActionSetDefenderExclusion {
    [CmdletBinding()]
    param()

    $driveUpper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    Test-AimLlSigned
    Set-DefenderPathExclusion -DriveLetter $driveUpper -Enable:($SetDefenderExclusion -eq 1) | Out-Null
    [Console]::Out.WriteLine("[cached-ram-build] STATUS=OK DRIVE=${driveUpper}:")
    return 0
}

function Invoke-AimActionUnmount {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ScExe
    )

    $targetUpper = Resolve-TargetDriveLetter -DriveLetter $DriveLetter -OldDriveLetter $OldDriveLetter -ActionName 'Unmount' -Required
    Invoke-DismountAimVolume -DriveLetter $targetUpper -Force:$ForceDismount

    $remaining = @(Get-OtherAimDisks -ExcludeDriveLetter $targetUpper)
    if ($remaining.Count -eq 0) {
        Invoke-CleanupEmptyAimServices -ScExe $ScExe
    }

    [Console]::Out.WriteLine("[cached-ram-build] STATUS=OK UNMOUNTED=${targetUpper}:")
    return 0
}

function Invoke-AimActionUninstallAll {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ScExe,

        [Parameter(Mandatory = $true)]
        [hashtable]$BoundParams
    )

    $shouldUninstallDriver = if ($BoundParams.ContainsKey('UninstallDriver')) {
        [bool]$UninstallDriver
    }
    else {
        $true
    }

    $targetUpper = Resolve-TargetDriveLetter -DriveLetter $DriveLetter -OldDriveLetter $OldDriveLetter -ActionName 'UninstallAll'

    if ($shouldUninstallDriver -and $CleanReinstall) {
        $stagedPkg = Expand-VerifiedAimPackage `
            -InstallerPath $InstallerPath `
            -ExpectedSha256 $ExpectedSha256 `
            -AllowUnpinnedInstaller:$AllowUnpinnedInstaller
        try {
            $stagedAimLl = [System.IO.Path]::Combine([string]$stagedPkg.ExtractDir, 'aim_ll.exe')
            if (-not [System.IO.File]::Exists($stagedAimLl)) {
                throw "Verified staged aim_ll.exe missing at '${stagedAimLl}'."
            }
            $stagedListOut = Get-AimLlFullListOutput -AimLlPath $stagedAimLl
            $otherDisksBefore = @(Get-OtherAimDisks -ExcludeDriveLetter $targetUpper -AimListOutput $stagedListOut)
            if ($otherDisksBefore.Count -gt 0) {
                $desc = ($otherDisksBefore | ForEach-Object { "$($_.Source):$($_.DriveLetter) ($($_.Detail))" }) -join '; '
                throw "Refusing driver uninstall: other AIM RAMDisk(s) remain active or registered: ${desc}"
            }

            Invoke-StagedCleanAimTeardown `
                -StagedPackage $stagedPkg `
                -ScExe $ScExe `
                -Force:$ForceDismount `
                -PreserveExternalAimConfig:$false `
                -CleanupDriveLetter $targetUpper

            if (Test-AimRebootRequired -MountSucceeded:$true) {
                [Console]::Out.WriteLine('[cached-ram-build] STATUS=REBOOT_REQUIRED')
                return 0
            }
            [Console]::Out.WriteLine('[cached-ram-build] STATUS=OK UNINSTALLED=1')
            return 0
        }
        finally {
            Remove-StagingDirsSafe -StagedPackage $stagedPkg
        }
    }

    if ($shouldUninstallDriver) {
        Assert-InstalledAimTrusted -RefreshTrustedAimHashes:$RefreshTrustedAimHashes -ExpectedInstalledDigest $ExpectedInstalledDigest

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

        # Preserve saved CrbOrigShellHWStart before config.exe /silentuninstall potentially removes HKLM:\SOFTWARE\AIM-tk
        $savedShwStart = Get-ShellHWDetectionOriginalStart

        Stop-AndRemoveAimServices -ScExe $ScExe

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

        Restore-ShellHWDetectionOriginalStart -ScExe $ScExe -SavedStartType $savedShwStart | Out-Null
        Remove-TrustedAimDigests

        if (Test-AimRebootRequired -MountSucceeded:$true) {
            [Console]::Out.WriteLine('[cached-ram-build] STATUS=REBOOT_REQUIRED')
            return 0
        }
    }
    else {
        if ([string]::IsNullOrEmpty($targetUpper)) {
            $aimLl = [System.IO.Path]::Combine($script:DefaultAimInstallDir, 'aim_ll.exe')
            if ([System.IO.File]::Exists($aimLl)) {
                Test-AimLlSigned
            }
        }
        $remaining = @(Get-OtherAimDisks -ExcludeDriveLetter $targetUpper)
        if ($remaining.Count -eq 0) {
            Invoke-CleanupEmptyAimServices -ScExe $ScExe
        }
    }

    [Console]::Out.WriteLine('[cached-ram-build] STATUS=OK UNINSTALLED=1')
    return 0
}

function Invoke-ProvisionerMain {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$BoundParams
    )

    if ([string]::IsNullOrWhiteSpace($Action)) {
        throw 'Missing required parameter -Action (expected: Install, Mount, Rebuild, SetDefenderExclusion, SetVolumeLabel, MoveDriveLetter, Unmount, UninstallAll).'
    }

    Initialize-HighIlHklmPath

    $isUninstallDriverFalse = ($Action -eq 'UninstallAll') -and $BoundParams.ContainsKey('UninstallDriver') -and (-not [bool]$UninstallDriver)

    if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256) -and [string]::IsNullOrWhiteSpace($InstallerPath)) {
        throw '-ExpectedSha256 was provided without -InstallerPath.'
    }
    if ($CleanReinstall) {
        if (($Action -notin @('Install', 'Mount', 'Rebuild', 'UninstallAll')) -or $isUninstallDriverFalse) {
            throw "-CleanReinstall cannot be used with action '${Action}' without driver uninstall."
        }
        if ([string]::IsNullOrWhiteSpace($InstallerPath) -or [string]::IsNullOrWhiteSpace($ExpectedSha256)) {
            throw '-InstallerPath and -ExpectedSha256 are required when -CleanReinstall is specified.'
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($InstallerPath)) {
        $allowedWithInstaller = if ($CleanReinstall) { @('Install', 'Mount', 'Rebuild', 'UninstallAll') } else { @('Install', 'Rebuild') }
        if ($Action -notin $allowedWithInstaller) {
            throw "-InstallerPath can only be used with -Action Install or -Action Rebuild (or Mount/UninstallAll with -CleanReinstall; got '${Action}')."
        }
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
    if ($AllowUnpinnedInstaller -and [string]::IsNullOrWhiteSpace($InstallerPath)) {
        throw '-AllowUnpinnedInstaller can only be used when -InstallerPath is provided.'
    }
    if ($RefreshTrustedAimHashes -and (-not [string]::IsNullOrWhiteSpace($InstallerPath))) {
        throw '-RefreshTrustedAimHashes cannot be used together with -InstallerPath.'
    }
    if ($RefreshTrustedAimHashes) {
        if (($Action -in @('Unmount', 'SetDefenderExclusion', 'SetVolumeLabel')) -or $isUninstallDriverFalse) {
            throw "-RefreshTrustedAimHashes cannot be used with action '${Action}' without driver uninstall."
        }
        if ([string]::IsNullOrWhiteSpace($ExpectedInstalledDigest) -or (-not [regex]::IsMatch($ExpectedInstalledDigest, '\A[0-9a-fA-F]{64}\z'))) {
            throw '-RefreshTrustedAimHashes requires a 64-character hexadecimal -ExpectedInstalledDigest.'
        }
    }
    elseif (-not [string]::IsNullOrEmpty($ExpectedInstalledDigest)) {
        throw '-ExpectedInstalledDigest was provided without -RefreshTrustedAimHashes.'
    }

    if ($Action -ne 'Rebuild') {
        if ($MigrationMode -ne 'None' -or (-not [string]::IsNullOrWhiteSpace($StagingDir)) -or $OldSizeGB -ne 0 -or $DismountOtherAimDisks) {
            throw "-MigrationMode, -StagingDir, -OldSizeGB, and -DismountOtherAimDisks can only be used with -Action Rebuild (got '${Action}')."
        }
    }
    elseif ($MigrationMode -eq 'TempRamDisk' -and ((-not [string]::IsNullOrWhiteSpace($InstallerPath)) -or $CleanReinstall)) {
        throw '-MigrationMode TempRamDisk cannot be used when -InstallerPath or -CleanReinstall is specified.'
    }
    if ((-not [string]::IsNullOrWhiteSpace($TempRelPath)) -and ($Action -notin @('Rebuild', 'MoveDriveLetter'))) {
        throw "-TempRelPath can only be used with -Action Rebuild or -Action MoveDriveLetter (got '${Action}')."
    }

    $scExe = Get-System32ToolPath -ToolName 'sc.exe'
    $provMutex = Enter-ProvisionerActiveMutex -UserSid $UserSid
    try {
        switch ($Action) {
            'Install'              { return (Invoke-AimActionInstall -ScExe $scExe) }
            'Mount'                { return (Invoke-AimActionMount -ScExe $scExe) }
            'Rebuild'              { return (Invoke-AimActionRebuild -ScExe $scExe) }
            'SetDefenderExclusion' { return (Invoke-AimActionSetDefenderExclusion) }
            'SetVolumeLabel'       { return (Invoke-AimActionSetVolumeLabel) }
            'MoveDriveLetter'      { return (Invoke-AimActionMoveDriveLetter) }
            'Unmount'              { return (Invoke-AimActionUnmount -ScExe $scExe) }
            'UninstallAll'         { return (Invoke-AimActionUninstallAll -ScExe $scExe -BoundParams $BoundParams) }
        }
        return 0
    }
    finally {
        Exit-ProvisionerActiveMutex -Handle $provMutex
    }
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
