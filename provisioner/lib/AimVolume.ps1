#Requires -Version 5.1
<#
.SYNOPSIS
    [HIGH-IL] AIM Toolkit disk registry schema, volume data/staging/robocopy/commit
    helpers, mount/dismount, ShellHWDetection preservation, Defender exclusion,
    and per-action handlers (Install, Mount, Rebuild, SetDefenderExclusion,
    SetVolumeLabel, MoveDriveLetter, Unmount, UninstallAll).
#>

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
# Volume Data, Migration Staging, Robocopy & Commit Headroom Helpers
# ==============================================================================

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
    $testsRelPath = Get-CrbTestsRelPathFromTempRelPath -TempRelPath $relTemp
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
    [void]$excludedDirs.Add("${upper}:\${testsRelPath}")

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

    $resolved = Resolve-ValidatedLocalPathSegments `
        -Path $StagingDir `
        -EmptyMessage 'StagingDir must not be empty when -MigrationMode OnDisk is selected.' `
        -ErrorPrefix 'Unsafe -StagingDir' `
        -AllowNonExistentTail

    $rootLetter = $resolved.Root.Substring(0, 1).ToUpperInvariant()
    try { Initialize-DosDeviceQueryType } catch {}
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

    return [pscustomobject]@{
        StagingBase     = $resolved.FullPath
        DeepestExisting = $resolved.DeepestExisting
        RootLetter      = $rootLetter
    }
}

function Set-CrbProgramDataRootAcl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    Assert-PathNotReparsePoint -Path $Path -ExpectDirectory -Context 'ProgramData CachedRamBuild root'
    $isAdmin = ([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $sec = New-Object System.Security.AccessControl.DirectorySecurity
    $adminSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
    $systemSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
    $usersSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-545')
    $inhOiCi = ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)
    $inhNone = [System.Security.AccessControl.InheritanceFlags]::None
    $propNone = [System.Security.AccessControl.PropagationFlags]::None
    $allow = [System.Security.AccessControl.AccessControlType]::Allow

    if ($isAdmin) {
        $sec.SetOwner($adminSid)
    }
    $sec.SetAccessRuleProtection($true, $false)
    $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($systemSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $inhOiCi, $propNone, $allow)))
    $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($adminSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $inhOiCi, $propNone, $allow)))
    $traverseReadAttr = ([System.Security.AccessControl.FileSystemRights]::Traverse -bor [System.Security.AccessControl.FileSystemRights]::ReadAttributes)
    $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($usersSid, $traverseReadAttr, $inhNone, $propNone, $allow)))
    [System.IO.Directory]::SetAccessControl($Path, $sec)
}

function Set-CrbBootDirAcl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    Assert-PathNotReparsePoint -Path $Path -ExpectDirectory -Context 'ProgramData CachedRamBuild boot'
    $isAdmin = ([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $sec = New-Object System.Security.AccessControl.DirectorySecurity
    $adminSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
    $systemSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
    $usersSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-545')
    $inhOiCi = ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)
    $propNone = [System.Security.AccessControl.PropagationFlags]::None
    $allow = [System.Security.AccessControl.AccessControlType]::Allow

    if ($isAdmin) {
        $sec.SetOwner($adminSid)
    }
    $sec.SetAccessRuleProtection($true, $false)
    $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($systemSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $inhOiCi, $propNone, $allow)))
    $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($adminSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $inhOiCi, $propNone, $allow)))
    $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($usersSid, [System.Security.AccessControl.FileSystemRights]::ReadAndExecute, $inhOiCi, $propNone, $allow)))
    [System.IO.Directory]::SetAccessControl($Path, $sec)
}

function Set-CrbDirectoryAdminOnlyAcl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $isAdmin = ([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $sec = New-Object System.Security.AccessControl.DirectorySecurity
    $adminSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
    $systemSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
    $inhOiCi = ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)
    $propNone = [System.Security.AccessControl.PropagationFlags]::None
    $allow = [System.Security.AccessControl.AccessControlType]::Allow

    if ($isAdmin) {
        $sec.SetOwner($adminSid)
    }
    $sec.SetAccessRuleProtection($true, $false)
    $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($systemSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $inhOiCi, $propNone, $allow)))
    $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($adminSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $inhOiCi, $propNone, $allow)))
    [System.IO.Directory]::SetAccessControl($Path, $sec)
}

function Set-CrbDirectorySteadyStateAcl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $false)]
        [ValidateSet('Root', 'SharedContainer', 'PrivateUserParent', 'SharedLocksDir', 'Standard')]
        [string]$DirectoryRole = 'Root',

        [Parameter(Mandatory = $false)]
        [switch]$IsTempDir
    )

    $effectiveRole = if ($DirectoryRole -eq 'Standard') { 'SharedContainer' } else { $DirectoryRole }
    if ($IsTempDir) {
        if ($PSBoundParameters.ContainsKey('DirectoryRole') -and $DirectoryRole -ne 'PrivateUserParent') {
            throw "Conflicting parameters: -IsTempDir cannot be combined with -DirectoryRole '${DirectoryRole}'."
        }
        $effectiveRole = 'PrivateUserParent'
    }

    $isAdmin = ([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $adminSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
    $systemSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
    $creatorSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-3-0')
    $usersSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-545')
    $authSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-11')
    $inhOiCi = ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)
    $inhNone = [System.Security.AccessControl.InheritanceFlags]::None
    $propNone = [System.Security.AccessControl.PropagationFlags]::None
    $propIo = [System.Security.AccessControl.PropagationFlags]::InheritOnly
    $allow = [System.Security.AccessControl.AccessControlType]::Allow
    $createBothRights = ([System.Security.AccessControl.FileSystemRights]::CreateFiles -bor [System.Security.AccessControl.FileSystemRights]::CreateDirectories)

    if ($effectiveRole -in @('SharedContainer', 'SharedLocksDir')) {
        # Two-step SetOwner before unprotecting so Windows evaluates CREATOR OWNER inheritance
        # against BUILTIN\Administrators even on directories previously created at Medium IL.
        if ($isAdmin) {
            $ownerSec = New-Object System.Security.AccessControl.DirectorySecurity
            $ownerSec.SetOwner($adminSid)
            [System.IO.Directory]::SetAccessControl($Path, $ownerSec)
        }

        $daclSec = New-Object System.Security.AccessControl.DirectorySecurity
        $daclSec.SetAccessRuleProtection($false, $false)
        if ($effectiveRole -eq 'SharedLocksDir') {
            $daclSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($usersSid, [System.Security.AccessControl.FileSystemRights]::ReadAndExecute, $inhOiCi, $propNone, $allow)))
            $daclSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($authSid, [System.Security.AccessControl.FileSystemRights]::CreateFiles, $inhNone, $propNone, $allow)))
        }
        else {
            $daclSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($authSid, $createBothRights, $inhNone, $propNone, $allow)))
        }
        [System.IO.Directory]::SetAccessControl($Path, $daclSec)
        return
    }

    $sec = New-Object System.Security.AccessControl.DirectorySecurity
    if ($isAdmin) {
        $sec.SetOwner($adminSid)
    }
    $sec.SetAccessRuleProtection($true, $false)
    $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($systemSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $inhOiCi, $propNone, $allow)))
    $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($adminSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $inhOiCi, $propNone, $allow)))
    $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($creatorSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $inhOiCi, $propIo, $allow)))
    if ($effectiveRole -eq 'PrivateUserParent') {
        $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($usersSid, [System.Security.AccessControl.FileSystemRights]::ReadAndExecute, $inhNone, $propNone, $allow)))
    }
    else {
        $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($usersSid, [System.Security.AccessControl.FileSystemRights]::ReadAndExecute, $inhOiCi, $propNone, $allow)))
    }
    $sec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($authSid, $createBothRights, $inhNone, $propNone, $allow)))
    [System.IO.Directory]::SetAccessControl($Path, $sec)
}

function Set-RamDiskSteadyStateAcl {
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
    $rootPath = "${upper}:\"
    Assert-PathNotReparsePoint -Path $rootPath -ExpectDirectory -Context 'RAMDisk root'

    $layout = Get-CrbRamLayoutDescriptor -RootPath $rootPath -TempRelPath $TempRelPath
    $baseLayoutRoot = $layout.RamRoot
    $tempTarget = $layout.TempDir
    $testsTarget = [System.IO.Path]::Combine($baseLayoutRoot, 'tests')

    # Ensure subfolder ancestors exist (non-reparse) before creating/hardening temp\ and tests\.
    foreach ($ancDir in $layout.AncestorDirs) {
        if (-not [System.IO.Directory]::Exists($ancDir)) {
            [void][System.IO.Directory]::CreateDirectory($ancDir)
        }
        Assert-PathNotReparsePoint -Path $ancDir -ExpectDirectory -Context 'RAMDisk subfolder root'
    }

    if (-not [System.IO.Directory]::Exists($tempTarget)) {
        [void][System.IO.Directory]::CreateDirectory($tempTarget)
    }
    Assert-PathNotReparsePoint -Path $tempTarget -ExpectDirectory -Context 'RAMDisk temp directory'

    if (-not [System.IO.Directory]::Exists($testsTarget)) {
        [void][System.IO.Directory]::CreateDirectory($testsTarget)
    }
    Assert-PathNotReparsePoint -Path $testsTarget -ExpectDirectory -Context 'RAMDisk tests directory'

    # Harden private user boundaries FIRST so updating R:\ never transiently propagates
    # BUILTIN\Users:(OI)(CI)RX into existing per-user private subtrees.
    Set-CrbDirectorySteadyStateAcl -Path $tempTarget -DirectoryRole 'PrivateUserParent'
    Set-CrbDirectorySteadyStateAcl -Path $testsTarget -DirectoryRole 'PrivateUserParent'

    Set-CrbDirectorySteadyStateAcl -Path $rootPath -DirectoryRole 'Root'

    foreach ($ancDir in $layout.AncestorDirs) {
        Set-CrbDirectorySteadyStateAcl -Path $ancDir -DirectoryRole 'SharedContainer'
    }

    foreach ($sub in @('builds', 'cache', 'plugins')) {
        $subPath = [System.IO.Path]::Combine($baseLayoutRoot, $sub)
        if (-not [System.IO.Directory]::Exists($subPath)) {
            [void][System.IO.Directory]::CreateDirectory($subPath)
        }
        Assert-PathNotReparsePoint -Path $subPath -ExpectDirectory -Context "RAMDisk '${sub}' directory"
        Set-CrbDirectorySteadyStateAcl -Path $subPath -DirectoryRole 'SharedContainer'
    }

    $testsLocksTarget = [System.IO.Path]::Combine($testsTarget, '.locks')
    if (-not [System.IO.Directory]::Exists($testsLocksTarget)) {
        [void][System.IO.Directory]::CreateDirectory($testsLocksTarget)
    }
    Assert-PathNotReparsePoint -Path $testsLocksTarget -ExpectDirectory -Context 'RAMDisk tests\.locks directory'
    Set-CrbDirectorySteadyStateAcl -Path $testsLocksTarget -DirectoryRole 'SharedLocksDir'
}

function Grant-OnDiskStagingRecoveryAccess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RunStagingDir,

        [Parameter(Mandatory = $true)]
        [string]$UserSid
    )

    if ([string]::IsNullOrWhiteSpace($RunStagingDir) -or (-not [System.IO.Directory]::Exists($RunStagingDir))) {
        return
    }
    $validSid = Assert-ValidUserSid -Sid $UserSid
    Assert-PathNotReparsePoint -Path $RunStagingDir -ExpectDirectory -Context 'Preserved staging recovery directory'

    try {
        $sidObj = New-Object System.Security.Principal.SecurityIdentifier($validSid)
        $inhOiCi = ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)
        $propNone = [System.Security.AccessControl.PropagationFlags]::None
        $allow = [System.Security.AccessControl.AccessControlType]::Allow

        $rootSec = [System.IO.Directory]::GetAccessControl($RunStagingDir)
        $rootSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sidObj, [System.Security.AccessControl.FileSystemRights]::FullControl, $inhOiCi, $propNone, $allow)))
        [System.IO.Directory]::SetAccessControl($RunStagingDir, $rootSec)

        $stack = New-Object System.Collections.Generic.Stack[System.IO.DirectoryInfo]
        $stack.Push((New-Object System.IO.DirectoryInfo($RunStagingDir)))
        $normRootDir = [System.IO.Path]::GetFullPath($RunStagingDir).TrimEnd('\')

        while ($stack.Count -gt 0) {
            $curDir = $stack.Pop()
            if (($curDir.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                continue
            }
            $curFull = [System.IO.Path]::GetFullPath($curDir.FullName).TrimEnd('\')
            if (-not $curFull.Equals($normRootDir, [System.StringComparison]::OrdinalIgnoreCase)) {
                $sdSec = [System.IO.Directory]::GetAccessControl($curDir.FullName)
                if ($sdSec.AreAccessRulesProtected) {
                    $sdSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sidObj, [System.Security.AccessControl.FileSystemRights]::FullControl, $inhOiCi, $propNone, $allow)))
                    [System.IO.Directory]::SetAccessControl($curDir.FullName, $sdSec)
                }
            }

            foreach ($sd in @($curDir.GetDirectories())) {
                if (($sd.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    continue
                }
                $stack.Push($sd)
            }
            foreach ($fi in @($curDir.GetFiles())) {
                if (($fi.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    continue
                }
                $fiSec = [System.IO.File]::GetAccessControl($fi.FullName)
                if ($fiSec.AreAccessRulesProtected) {
                    $fiSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sidObj, [System.Security.AccessControl.FileSystemRights]::FullControl, [System.Security.AccessControl.InheritanceFlags]::None, $propNone, $allow)))
                    [System.IO.File]::SetAccessControl($fi.FullName, $fiSec)
                }
            }
        }
    }
    catch {
        Write-Warning "Failed granting recovery access on '${RunStagingDir}' to '${validSid}': $($_.Exception.Message)"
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

    $null = Assert-ValidUserSid -Sid $UserSid
    if (-not [System.IO.Directory]::Exists($StagingBase)) {
        [void][System.IO.Directory]::CreateDirectory($StagingBase)
    }
    Assert-PathNotReparsePoint -Path $StagingBase -ExpectDirectory -Context 'On-disk staging base'

    $baseFull = [System.IO.Path]::GetFullPath($StagingBase).TrimEnd('\')
    $progDataCrbClean = (Get-CrbProgramDataRootPath).TrimEnd('\')
    if ($baseFull.Equals($progDataCrbClean, [System.StringComparison]::OrdinalIgnoreCase) -or
        $baseFull.StartsWith($progDataCrbClean + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
        if (-not [System.IO.Directory]::Exists($progDataCrbClean)) {
            [void][System.IO.Directory]::CreateDirectory($progDataCrbClean)
        }
        Assert-PathNotReparsePoint -Path $progDataCrbClean -ExpectDirectory -Context 'ProgramData CachedRamBuild root'
        Set-CrbProgramDataRootAcl -Path $progDataCrbClean
        if (-not $baseFull.Equals($progDataCrbClean, [System.StringComparison]::OrdinalIgnoreCase)) {
            Set-CrbDirectoryAdminOnlyAcl -Path $baseFull
        }
    }

    $runName = 'crb-stage-' + [DateTime]::UtcNow.ToString('yyyyMMdd-HHmmss') + '-' + ([guid]::NewGuid().ToString('N').Substring(0, 8))
    $runDir = [System.IO.Path]::Combine($StagingBase, $runName)
    [void][System.IO.Directory]::CreateDirectory($runDir)

    try {
        Set-CrbDirectoryAdminOnlyAcl -Path $runDir
    }
    catch {
        try { Remove-DirectoryReparseSafe -Path $runDir } catch {}
        throw "Failed setting admin-only permissions on staging directory '${runDir}': $($_.Exception.Message)"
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
            Remove-DirectoryReparseSafe -Path $RunStagingDir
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
        [string[]]$ExcludeDirs = @(),

        [Parameter(Mandatory = $false)]
        [switch]$CopySecurity
    )

    $robocopyExe = Get-System32ToolPath -ToolName 'robocopy.exe'
    $srcArg = if ($SourceDir -match '\A[A-Za-z]:\\?\z') { $SourceDir.Substring(0, 2).ToUpperInvariant() + '\' } else { $SourceDir.TrimEnd('\') }
    $dstArg = if ($DestDir -match '\A[A-Za-z]:\\?\z') { $DestDir.Substring(0, 2).ToUpperInvariant() + '\' } else { $DestDir.TrimEnd('\') }

    $rcArgs = New-Object System.Collections.Generic.List[string]
    $rcArgs.Add($srcArg)
    $rcArgs.Add($dstArg)
    $rcArgs.Add('/E')
    if ($CopySecurity) {
        $rcArgs.Add('/COPY:DATSO')
    }
    else {
        $rcArgs.Add('/COPY:DAT')
    }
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
    [int64]$minHeadroomKB = 524288L
    [int64]$maxSafeKB = $availKB - $minHeadroomKB

    if ($requiredKB -gt $maxSafeKB) {
        throw "Static RAMDisk size ${SizeGB} GB (${requiredKB} KB) exceeds safe available virtual/commit memory headroom (FreeVirtualMemory=${availKB} KB, minimum ${minHeadroomKB} KB headroom required; max safe=$([math]::Max(0, $maxSafeKB)) KB)."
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

    & $addEntry 'DriveSize'    ([Microsoft.Win32.RegistryValueKind]::DWord)  ([int]$SizeGB)
    & $addEntry 'Unit'         ([Microsoft.Win32.RegistryValueKind]::DWord)  2
    & $addEntry 'Dynamic'      ([Microsoft.Win32.RegistryValueKind]::DWord)  ([int]$Dynamic)
    & $addEntry 'FileSystem'   ([Microsoft.Win32.RegistryValueKind]::DWord)  0
    & $addEntry 'TempFolder'   ([Microsoft.Win32.RegistryValueKind]::DWord)  0
    & $addEntry 'Cluster'      ([Microsoft.Win32.RegistryValueKind]::DWord)  0
    & $addEntry 'Label'        ([Microsoft.Win32.RegistryValueKind]::String) ([string]$validLabel)
    & $addEntry 'QuickFormat'  ([Microsoft.Win32.RegistryValueKind]::DWord)  1
    & $addEntry 'Awealloc'     ([Microsoft.Win32.RegistryValueKind]::DWord)  0
    & $addEntry 'Removable'    ([Microsoft.Win32.RegistryValueKind]::DWord)  0
    & $addEntry 'SectorSize'   ([Microsoft.Win32.RegistryValueKind]::DWord)  512
    & $addEntry 'DynMethod'    ([Microsoft.Win32.RegistryValueKind]::DWord)  0
    & $addEntry 'CleanRatio'   ([Microsoft.Win32.RegistryValueKind]::DWord)  10
    & $addEntry 'CleanTimer'   ([Microsoft.Win32.RegistryValueKind]::DWord)  10
    & $addEntry 'MaxActivity'  ([Microsoft.Win32.RegistryValueKind]::DWord)  10
    & $addEntry 'BlockSize'    ([Microsoft.Win32.RegistryValueKind]::DWord)  ([int]$BlockSizeExp)
    & $addEntry 'RDMountPoint' ([Microsoft.Win32.RegistryValueKind]::String) ''
    & $addEntry 'RunObject'    ([Microsoft.Win32.RegistryValueKind]::String) ''
    & $addEntry 'ImageFile'    ([Microsoft.Win32.RegistryValueKind]::String) ''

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

    Invoke-WithRegistry64Key -RegistryHive $RegistryHive -SubKey $RegistrySubKey -Create -Callback {
        param($baseKey, $aimKey)
        if ($null -eq $aimKey) {
            throw "Failed to open or create registry key '${RegistryHive}:\${RegistrySubKey}'."
        }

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
    } | Out-Null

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

    Invoke-WithRegistry64Key -RegistryHive $RegistryHive -SubKey $RegistrySubKey -Writable -Callback {
        param($baseKey, $aimKey)
        if ($null -eq $aimKey) { return }

        $existingNames = @($aimKey.GetValueNames())
        $unprefWanted = $aimKey.GetValue('WantedDrive', $null)
        $cleanupNames = @(Get-AimCleanupValueNames -DriveLetter $upper -ExistingValueNames $existingNames -UnprefixedWantedDrive $unprefWanted)

        foreach ($delName in $cleanupNames) {
            $aimKey.DeleteValue($delName, $false)
            $deleted.Add($delName)
        }
    } | Out-Null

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

    Invoke-WithRegistry64Key -RegistryHive $RegistryHive -SubKey $RegistrySubKey -Create -Callback {
        param($baseKey, $aimKey)
        if ($null -eq $aimKey) {
            throw "Failed to open or create registry key '${RegistryHive}:\${RegistrySubKey}'."
        }

        $aimKey.SetValue("${upper}_Label", [string]$validLabel, [Microsoft.Win32.RegistryValueKind]::String)

        $unprefWanted = $aimKey.GetValue('WantedDrive', $null)
        $unprefCode = -1
        if ($null -ne $unprefWanted -and [int]::TryParse([string]$unprefWanted, [ref]$unprefCode) -and $unprefCode -eq $targetCode) {
            $aimKey.SetValue('Label', [string]$validLabel, [Microsoft.Win32.RegistryValueKind]::String)
        }
    } | Out-Null
}

# ==============================================================================
# Service, Drive Occupancy, Defender, TRIM & ShellHWDetection Helpers
# ==============================================================================

function Initialize-AimTkRdService {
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

    Invoke-NativeProcess -FilePath $scExe -Arguments @(
        'description',
        'AIMtkRD',
        'Mounts a RamDisk at system startup.'
    ) | Out-Null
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
    return (Invoke-WithRegistry64Key -RegistryHive $RegistryHive -SubKey $RegistrySubKey -Callback {
        param($baseKey, $aimKey)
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
    })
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

    Invoke-WithRegistry64Key -RegistryHive LocalMachine -SubKey $script:FileSystemSubKey -Callback {
        param($baseKey, $fsKey)
        if ($null -eq $fsKey) { return }

        foreach ($valName in @('NtfsDisableDeleteNotification', 'DisableDeleteNotification')) {
            $raw = $fsKey.GetValue($valName, $null)
            if ($null -ne $raw) {
                $num = 0
                if ([int]::TryParse([string]$raw, [ref]$num) -and $num -ne 0) {
                    Write-Warning "NTFS TRIM appears disabled (${valName}=${num} in HKLM:\$($script:FileSystemSubKey)); RAMDisk space reclamation on delete may be degraded."
                }
            }
        }
    } | Out-Null
}

function Get-ShellHWDetectionOriginalStart {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$AimRegistrySubKey = $script:AimRegSubKey
    )

    return (Invoke-WithRegistry64Key -RegistryHive $RegistryHive -SubKey $AimRegistrySubKey -Callback {
        param($baseKey, $aimKey)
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
    })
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

    return (Invoke-WithRegistry64Key -RegistryHive $RegistryHive -SubKey $AimRegistrySubKey -Create -Callback {
        param($baseKey, $aimKey)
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

        $shwKey = $null
        try {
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
        }
        finally {
            if ($null -ne $shwKey) { $shwKey.Close() }
        }

        return $null
    })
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

    $origStart = Invoke-WithRegistry64Key -RegistryHive $RegistryHive -SubKey $AimRegistrySubKey -Writable -Callback {
        param($baseKey, $aimKey)
        $resolvedOrig = $SavedStartType
        if ($null -ne $aimKey) {
            if ($null -eq $resolvedOrig) {
                $rawOrig = $aimKey.GetValue($script:CrbOrigShellHwValueName, $null)
                $parsedOrig = 0
                if ($null -ne $rawOrig -and [int]::TryParse([string]$rawOrig, [ref]$parsedOrig)) {
                    $resolvedOrig = $parsedOrig
                }
            }
            $aimKey.DeleteValue('RunShellHWDetection', $false)
            $aimKey.DeleteValue($script:CrbOrigShellHwValueName, $false)
        }
        return $resolvedOrig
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
            Invoke-WithRegistry64Key -RegistryHive $RegistryHive -SubKey $ShellHwServiceSubKey -Create -Callback {
                param($baseKey, $shwKey)
                if ($null -ne $shwKey) {
                    $shwKey.SetValue('Start', [int]$origStart, [Microsoft.Win32.RegistryValueKind]::DWord)
                }
            } | Out-Null
            $startedService = ([int]$origStart -eq 2)
        }
    }

    return [pscustomobject]@{
        RestoredStart  = $origStart
        StartMode      = $startMode
        StartedService = $startedService
    }
}

# ==============================================================================
# Boot-Hook Lifecycle & Event Log Diagnostics
# ==============================================================================

function Test-CrbProgramFilesProvisionerPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Candidate = ''
    )

    if ([string]::IsNullOrWhiteSpace($Candidate)) { return $false }
    try { $full = [System.IO.Path]::GetFullPath($Candidate).TrimEnd('\') } catch { return $false }
    foreach ($pf in @(
        $env:ProgramFiles,
        ${env:ProgramFiles(x86)},
        $env:ProgramW6432,
        [System.Environment]::GetFolderPath('ProgramFiles'),
        [System.Environment]::GetFolderPath('ProgramFilesX86')
    )) {
        if ([string]::IsNullOrWhiteSpace($pf)) { continue }
        try {
            $pfFull = [System.IO.Path]::GetFullPath($pf).TrimEnd('\')
            if ($full.Equals($pfFull, [System.StringComparison]::OrdinalIgnoreCase) -or
                $full.StartsWith($pfFull + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
                return $true
            }
        }
        catch {}
    }
    return $false
}

function Write-CrbBootInitEventLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message,

        [Parameter(Mandatory = $false)]
        [System.Diagnostics.EventLogEntryType]$EntryType = [System.Diagnostics.EventLogEntryType]::Error
    )

    try {
        $sourceName = 'CachedRamBuild'
        $logName = 'Application'
        try {
            if (-not [System.Diagnostics.EventLog]::SourceExists($sourceName)) {
                [System.Diagnostics.EventLog]::CreateEventSource($sourceName, $logName)
            }
        }
        catch {
            $sourceName = 'Application'
        }
        [System.Diagnostics.EventLog]::WriteEntry($sourceName, $Message, $EntryType, 1001)
    }
    catch {}
}

function Set-CrbVolumeBootHook {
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
        [string]$ProvisionerInstallDir = '',

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource
    )

    $upper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    $effectiveProvDir = if (-not [string]::IsNullOrWhiteSpace($ProvisionerInstallDir)) {
        [System.IO.Path]::GetFullPath($ProvisionerInstallDir).TrimEnd('\')
    }
    else {
        $script:DefaultProvisionerInstallDir
    }

    if ($RegistryHive -eq [Microsoft.Win32.RegistryHive]::LocalMachine) {
        if ($TestOnlyTrustSource) {
            throw "Refusing to register -TestOnlyTrustSource boot hook into production HKLM:\${RegistrySubKey}."
        }
        if (-not (Test-CrbProgramFilesProvisionerPath -Candidate $effectiveProvDir)) {
            throw "Refusing to register non-Program-Files provisioner directory '${effectiveProvDir}' into production HKLM boot hook."
        }
        if (-not (Test-AdminOnlyDirectoryAcl -Path $effectiveProvDir -RequireDirectProtection)) {
            throw "Refusing to register untrusted provisioner directory '${effectiveProvDir}' into production HKLM boot hook."
        }
    }

    $snapshot = Read-AimRegistrySnapshot -RegistryHive $RegistryHive -RegistrySubKey $RegistrySubKey
    $schema = ''
    $regValueName = ''
    if ($snapshot.ContainsKey("${upper}_DriveSize")) {
        $schema = 'prefixed'
        $regValueName = "${upper}_RunObject"
    }
    else {
        $wantedCode = 0
        $mountCur = 0
        $hasWanted = $snapshot.ContainsKey('WantedDrive') -and $null -ne $snapshot['WantedDrive'] -and [int]::TryParse([string]$snapshot['WantedDrive'], [ref]$wantedCode)
        $hasMountCur = $snapshot.ContainsKey('RDMountCurrent') -and $null -ne $snapshot['RDMountCurrent'] -and [int]::TryParse([string]$snapshot['RDMountCurrent'], [ref]$mountCur)
        if ($hasWanted -and $hasMountCur -and ($wantedCode -eq [int][char]$upper) -and ($mountCur -ne 0)) {
            $schema = 'unprefixed'
            $regValueName = 'RunObject'
        }
        else {
            return [pscustomobject]@{
                Registered  = $false
                Reason      = 'CIM_ONLY'
                Schema      = 'cim-only'
                BootCmdPath = ''
                ValueName   = ''
            }
        }
    }

    $spec = Get-CrbExpectedBootHookSpec `
        -DriveLetter $upper `
        -TempRelPath $TempRelPath `
        -BootDir $BootDir `
        -ProvisionerInstallDir $effectiveProvDir

    $progDataCrbClean = [System.IO.Path]::GetFullPath((Get-CrbProgramDataRootPath)).TrimEnd('\')
    if ([string]::IsNullOrWhiteSpace($BootDir) -or
        $spec.BootDir.Equals($progDataCrbClean + '\boot', [System.StringComparison]::OrdinalIgnoreCase) -or
        $spec.BootDir.StartsWith($progDataCrbClean + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
        $progDataParent = [System.IO.Path]::GetDirectoryName($progDataCrbClean)
        if (-not [string]::IsNullOrWhiteSpace($progDataParent) -and [System.IO.Directory]::Exists($progDataParent)) {
            if (-not (Test-PathHierarchyNoReparsePoint -Path $progDataParent)) {
                throw "Unsafe ProgramData ancestor '${progDataParent}': ReparsePoint detected."
            }
        }
        if ([System.IO.File]::Exists($progDataCrbClean)) {
            throw "Unsafe ProgramData root '${progDataCrbClean}': regular file exists at path."
        }
        if (-not [System.IO.Directory]::Exists($progDataCrbClean)) {
            [void][System.IO.Directory]::CreateDirectory($progDataCrbClean)
        }
        Set-CrbProgramDataRootAcl -Path $progDataCrbClean
    }

    $bootParent = [System.IO.Path]::GetDirectoryName($spec.BootDir)
    if (-not [string]::IsNullOrWhiteSpace($bootParent) -and [System.IO.Directory]::Exists($bootParent)) {
        if (-not (Test-PathHierarchyNoReparsePoint -Path $bootParent)) {
            throw "Unsafe boot hook parent directory '${bootParent}': ReparsePoint detected."
        }
    }
    if ([System.IO.File]::Exists($spec.BootDir)) {
        throw "Unsafe boot hook directory '$($spec.BootDir)': regular file exists at path."
    }
    if (-not [System.IO.Directory]::Exists($spec.BootDir)) {
        [void][System.IO.Directory]::CreateDirectory($spec.BootDir)
    }
    Set-CrbBootDirAcl -Path $spec.BootDir

    $isAdmin = ([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if ($isAdmin -and (-not (Test-AdminOnlyDirectoryAcl -Path $spec.BootDir -RequireDirectProtection))) {
        throw "Boot hook directory '$($spec.BootDir)' failed admin-only ACL verification."
    }

    if ([System.IO.Directory]::Exists($spec.BootCmdPath)) {
        $dirAttrs = [System.IO.File]::GetAttributes($spec.BootCmdPath)
        if (($dirAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            [System.IO.Directory]::Delete($spec.BootCmdPath, $false)
        }
        else {
            throw "Cannot write boot hook launcher '$($spec.BootCmdPath)': directory exists at path."
        }
    }
    if ([System.IO.File]::Exists($spec.BootCmdPath)) {
        [System.IO.File]::Delete($spec.BootCmdPath)
    }

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($spec.BootCmdPath, $spec.Content, $utf8NoBom)

    $fileSec = New-Object System.Security.AccessControl.FileSecurity
    if ($isAdmin) {
        $adminSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
        $fileSec.SetOwner($adminSid)
    }
    $fileSec.SetAccessRuleProtection($false, $false)
    [System.IO.File]::SetAccessControl($spec.BootCmdPath, $fileSec)

    try {
        foreach ($st in @(Get-Item -LiteralPath $spec.BootCmdPath -Stream * -ErrorAction Stop)) {
            if ($st.Stream -ne ':$DATA') {
                Remove-Item -LiteralPath $spec.BootCmdPath -Stream $st.Stream -Force -ErrorAction SilentlyContinue
            }
        }
    }
    catch {}

    Invoke-WithRegistry64Key -RegistryHive $RegistryHive -SubKey $RegistrySubKey -Writable -Callback {
        param($baseKey, $aimKey)
        if ($null -eq $aimKey) {
            throw "AIM registry key '${RegistryHive}:\${RegistrySubKey}' not found."
        }
        $aimKey.SetValue($regValueName, [string]$spec.BootCmdPath, [Microsoft.Win32.RegistryValueKind]::String)
    } | Out-Null

    return [pscustomobject]@{
        Registered  = $true
        Reason      = ''
        Schema      = $schema
        BootCmdPath = $spec.BootCmdPath
        ValueName   = $regValueName
    }
}

function Remove-CrbVolumeBootHook {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DriveLetter,

        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$RegistrySubKey = $script:AimRegSubKey,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$BootDir = ''
    )

    $upper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    $spec = Get-CrbExpectedBootHookSpec -DriveLetter $upper -BootDir $BootDir

    if ([System.IO.File]::Exists($spec.BootCmdPath)) {
        try {
            [System.IO.File]::Delete($spec.BootCmdPath)
        }
        catch {
            Write-Warning "Failed removing boot hook launcher '$($spec.BootCmdPath)': $($_.Exception.Message)"
        }
    }
    elseif ([System.IO.Directory]::Exists($spec.BootCmdPath)) {
        try {
            $dirAttrs = [System.IO.File]::GetAttributes($spec.BootCmdPath)
            if (($dirAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                [System.IO.Directory]::Delete($spec.BootCmdPath, $false)
            }
        }
        catch {}
    }

    Invoke-WithRegistry64Key -RegistryHive $RegistryHive -SubKey $RegistrySubKey -Writable -Callback {
        param($baseKey, $aimKey)
        if ($null -eq $aimKey) { return }
        $aimKey.DeleteValue("${upper}_RunObject", $false)
        $unprefWanted = $aimKey.GetValue('WantedDrive', $null)
        $wantedCode = -1
        if ($null -ne $unprefWanted -and [int]::TryParse([string]$unprefWanted, [ref]$wantedCode) -and ($wantedCode -eq [int][char]$upper)) {
            $aimKey.DeleteValue('RunObject', $false)
        }
    } | Out-Null
}

function Invoke-AimActionInitVolumeAcl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$ProvisionerInstallDir = '',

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
        [string]$TempRelPathOverride = $null,

        [Parameter(Mandatory = $false)]
        [switch]$RegisterBootHookOverride,

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource
    )

    $driveUpper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    $rawUserSid = if (Test-Path -LiteralPath 'Variable:\UserSid') { [string]$UserSid } else { '' }
    if (-not [string]::IsNullOrWhiteSpace($rawUserSid)) {
        $null = Assert-ValidUserSid -Sid $rawUserSid
    }

    $relTemp = ''
    if ($PSBoundParameters.ContainsKey('TempRelPathOverride')) {
        $relTemp = Assert-SafeOptionalTempRelPath -TempRelPath $TempRelPathOverride
    }
    else {
        $rawB64 = if (Test-Path -LiteralPath 'Variable:\TempRelPathB64') { [string]$TempRelPathB64 } else { '' }
        $rawTmp = if (Test-Path -LiteralPath 'Variable:\TempRelPath') { [string]$TempRelPath } else { '' }
        if ((-not [string]::IsNullOrWhiteSpace($rawB64)) -and (-not [string]::IsNullOrWhiteSpace($rawTmp))) {
            throw '-TempRelPath and -TempRelPathB64 are mutually exclusive.'
        }
        if (-not [string]::IsNullOrWhiteSpace($rawB64)) {
            if ($rawB64.Length -gt 512) {
                throw '-TempRelPathB64 exceeds maximum length (512 characters).'
            }
            try {
                $decodedBytes = [System.Convert]::FromBase64String($rawB64)
                $decodedStr = ([System.Text.UTF8Encoding]::new($false, $true)).GetString($decodedBytes)
            }
            catch {
                throw "Invalid -TempRelPathB64: $($_.Exception.Message)"
            }
            $relTemp = Assert-SafeOptionalTempRelPath -TempRelPath $decodedStr
        }
        else {
            $relTemp = Assert-SafeOptionalTempRelPath -TempRelPath $rawTmp
        }
    }

    $regHook = if ($PSBoundParameters.ContainsKey('RegisterBootHookOverride')) {
        [bool]$RegisterBootHookOverride
    }
    elseif (Test-Path -LiteralPath 'Variable:\RegisterBootHook') {
        [bool]$RegisterBootHook
    }
    else {
        $false
    }

    $isBootMode = (-not $regHook)
    $rootPath = "${driveUpper}:\"
    $isCurrentAdmin = ([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

    $applyAndVerify = {
        Set-RamDiskSteadyStateAcl -DriveLetter $driveUpper -TempRelPath $relTemp
        $aclVerify = Test-RamDiskSteadyStateAcl -RootPath $rootPath -TempRelPath $relTemp -RequireLayoutDirs -SkipOwnerCheck:(-not $isCurrentAdmin)
        if (-not $aclVerify.compliant) {
            throw "Steady-state ACL verification failed on '${rootPath}': $($aclVerify.reasons -join '; ')"
        }
    }

    if ($isBootMode) {
        try {
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            $ready = $false
            $lastErr = 'volume not ready'
            while ($true) {
                try {
                    if ([System.IO.Directory]::Exists($rootPath)) {
                        $di = New-Object System.IO.DriveInfo($rootPath)
                        if ($di.IsReady -and $di.DriveFormat -eq 'NTFS') {
                            Test-AimLlSigned
                            if (Test-ActiveAimVolume -DriveLetter $driveUpper) {
                                $ready = $true
                                break
                            }
                            $lastErr = "drive ${rootPath} is not an active AIM virtual volume"
                        }
                        else {
                            $lastErr = "drive ${rootPath} is not ready as NTFS"
                        }
                    }
                    else {
                        $lastErr = "root directory ${rootPath} does not exist yet"
                    }
                }
                catch {
                    $lastErr = $_.Exception.Message
                }

                if ($sw.ElapsedMilliseconds -ge 25000) {
                    break
                }
                Start-Sleep -Milliseconds 500
            }
            $sw.Stop()

            if (-not $ready) {
                throw "Boot-time volume auto-initialization timed out after 25000ms for '${rootPath}': ${lastErr}"
            }

            & $applyAndVerify
        }
        catch {
            Write-CrbBootInitEventLog -Message "CachedRamBuild InitVolumeAcl failed for ${rootPath}: $($_.Exception.Message)" -EntryType ([System.Diagnostics.EventLogEntryType]::Error)
            throw
        }
    }
    else {
        $isReadyNtfs = $false
        if ([System.IO.Directory]::Exists($rootPath)) {
            try {
                $di = New-Object System.IO.DriveInfo($rootPath)
                $isReadyNtfs = ($di.IsReady -and $di.DriveFormat -eq 'NTFS')
            }
            catch {}
        }
        if (-not $isReadyNtfs) {
            throw "Refusing InitVolumeAcl for '${rootPath}': drive is not ready as NTFS."
        }
        Test-AimLlSigned
        if (-not (Test-ActiveAimVolume -DriveLetter $driveUpper)) {
            throw "Refusing InitVolumeAcl for '${rootPath}': drive is not an active AIM virtual volume."
        }

        & $applyAndVerify

        $hookRes = Set-CrbVolumeBootHook `
            -DriveLetter $driveUpper `
            -TempRelPath $relTemp `
            -RegistryHive $RegistryHive `
            -RegistrySubKey $RegistrySubKey `
            -BootDir $BootDir `
            -ProvisionerInstallDir $ProvisionerInstallDir `
            -TestOnlyTrustSource:$TestOnlyTrustSource

        if ((-not $hookRes.Registered) -and ($hookRes.Reason -eq 'CIM_ONLY')) {
            [Console]::Out.WriteLine('[cached-ram-build] BOOT_HOOK_SKIPPED=CIM_ONLY')
        }
    }

    [Console]::Out.WriteLine("[cached-ram-build] STATUS=OK DRIVE=${driveUpper}:")
    return 0
}

# ==============================================================================
# Core Actions: Mount, Dismount, Cleanup, Action Handlers
# ==============================================================================

function Invoke-DismountAimVolume {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DriveLetter,

        [Parameter(Mandatory = $false)]
        [switch]$Force,

        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$RegistrySubKey = $script:AimRegSubKey,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$BootDir = ''
    )

    $upper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    $rootPath = "${upper}:\"
    $aimLl = [System.IO.Path]::Combine($script:DefaultAimInstallDir, 'aim_ll.exe')

    $driveMounted = [System.IO.Directory]::Exists($rootPath)
    $ramDynPids = @(Get-TargetRamDynProcessIds -DriveLetter $upper)
    $aimLlExists = [System.IO.File]::Exists($aimLl)

    if ($aimLlExists -or $driveMounted -or $ramDynPids.Count -gt 0) {
        Test-AimLlSigned
    }

    $wasManagedAimDrive = (Test-ActiveAimVolume -DriveLetter $upper) -or (Test-ManagedAimDriveRegistry -DriveLetter $upper -RegistryHive $RegistryHive -RegistrySubKey $RegistrySubKey)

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

    if ($wasManagedAimDrive -or (Test-ManagedAimDriveRegistry -DriveLetter $upper -RegistryHive $RegistryHive -RegistrySubKey $RegistrySubKey)) {
        Set-DefenderPathExclusion -DriveLetter $upper -Enable:$false -NonFatal -AllowRegisteredAim | Out-Null
    }

    Remove-CrbVolumeBootHook -DriveLetter $upper -RegistryHive $RegistryHive -RegistrySubKey $RegistrySubKey -BootDir $BootDir
    Remove-AimDriveRegistryKeys -DriveLetter $upper -RegistryHive $RegistryHive -RegistrySubKey $RegistrySubKey | Out-Null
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
        [string]$ExpectedInstalledDigest = '',

        [Parameter(Mandatory = $false)]
        [switch]$SkipPreMountChecks,

        [Parameter(Mandatory = $false)]
        [switch]$SuppressStatusLine,

        [Parameter(Mandatory = $false)]
        [switch]$AdminOnly,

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
        [string]$ProvisionerInstallDir = '',

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource
    )

    $upper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    $validLabel = Assert-ValidVolumeLabel -VolumeLabel $Label
    $null = Assert-ValidUserSid -Sid $UserSid
    if (-not $SkipPreMountChecks) {
        Assert-StaticCommitHeadroom -SizeGB $SizeGB -Dynamic $Dynamic
        Assert-InstalledAimTrusted -RefreshTrustedAimHashes:$RefreshTrustedAimHashes -ExpectedInstalledDigest $ExpectedInstalledDigest
    }
    Initialize-AimTkRdService
    if (-not $SkipPreMountChecks) {
        Assert-DriveUnoccupied -DriveLetter $upper -MessagePrefix 'Target drive'
    }

    $rootPath = "${upper}:\"

    Write-AimDriveRegistryKeys `
        -DriveLetter $upper `
        -SizeGB $SizeGB `
        -Dynamic $Dynamic `
        -BlockSizeExp $BlockSizeExp `
        -Label $validLabel `
        -RegistryHive $RegistryHive `
        -RegistrySubKey $RegistrySubKey | Out-Null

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

        $settleWatch = [System.Diagnostics.Stopwatch]::StartNew()
        while ($settleWatch.Elapsed.TotalSeconds -lt 5) {
            $aimSvc = Get-Service -Name 'AIMtkRD' -ErrorAction Stop
            if ($aimSvc.Status -eq [System.ServiceProcess.ServiceControllerStatus]::Stopped) {
                break
            }
            Start-Sleep -Milliseconds 150
        }
        $settleWatch.Stop()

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

    Set-CrbDirectoryAdminOnlyAcl -Path $rootPath
    if (-not $AdminOnly) {
        $isCurrentAdmin = ([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        Set-RamDiskSteadyStateAcl -DriveLetter $upper -TempRelPath $TempRelPath
        $aclCheck = Test-RamDiskSteadyStateAcl -RootPath $rootPath -TempRelPath $TempRelPath -RequireLayoutDirs -SkipOwnerCheck:(-not $isCurrentAdmin)
        if (-not $aclCheck.compliant) {
            throw "Steady-state ACL verification failed after mounting '${rootPath}': $($aclCheck.reasons -join '; ')"
        }
        Set-CrbVolumeBootHook `
            -DriveLetter $upper `
            -TempRelPath $TempRelPath `
            -RegistryHive $RegistryHive `
            -RegistrySubKey $RegistrySubKey `
            -BootDir $BootDir `
            -ProvisionerInstallDir $ProvisionerInstallDir `
            -TestOnlyTrustSource:$TestOnlyTrustSource | Out-Null
    }

    Test-TrimEnabledWarning

    if ($DefenderExclusionFlag -eq 1) {
        Set-DefenderPathExclusion -DriveLetter $upper -Enable:$true -NonFatal -AllowRegisteredAim | Out-Null
    }

    if (-not $SuppressStatusLine) {
        [Console]::Out.WriteLine("[cached-ram-build] STATUS=OK DRIVE=${upper}:")
    }
    return 0
}

function Invoke-CleanupEmptyAimServices {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ScExe
    )

    Stop-AndRemoveNamedService -ScExe $ScExe -ServiceName 'AIMtkRD'
    Restore-ShellHWDetectionOriginalStart -ScExe $ScExe | Out-Null
}

function Get-VolumeMigrationExcludeDirs {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$OldDriveUpper,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$TempRelPath = ''
    )

    $upper = Assert-ValidDriveLetter -Letter $OldDriveUpper -ParameterName 'OldDriveUpper'
    $relTemp = Assert-SafeOptionalTempRelPath -TempRelPath $TempRelPath
    $testsRelPath = Get-CrbTestsRelPathFromTempRelPath -TempRelPath $relTemp

    $xdList = New-Object System.Collections.Generic.List[string]
    $xdList.Add('System Volume Information')
    $xdList.Add('$RECYCLE.BIN')
    if (-not [string]::IsNullOrWhiteSpace($relTemp)) {
        $xdList.Add("${upper}:\${relTemp}")
    }
    $testsFull = "${upper}:\${testsRelPath}"
    if (-not ($xdList -contains $testsFull)) {
        $xdList.Add($testsFull)
    }
    return @($xdList.ToArray())
}

function Assert-ValidRebuildTempRamDiskArgs {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$MigrationModeValue = $MigrationMode,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$InstallerPathValue = $InstallerPath,

        [Parameter(Mandatory = $false)]
        [switch]$IsCleanReinstall = $CleanReinstall
    )

    if ($MigrationModeValue -eq 'TempRamDisk' -and ((-not [string]::IsNullOrWhiteSpace($InstallerPathValue)) -or $IsCleanReinstall)) {
        throw '-MigrationMode TempRamDisk cannot be used when -InstallerPath or -CleanReinstall is specified.'
    }
}

function Test-CrbSubPathOrEqual {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ParentPath,

        [Parameter(Mandatory = $true)]
        [string]$ChildPath
    )

    $p = [System.IO.Path]::GetFullPath($ParentPath).TrimEnd('\')
    $c = [System.IO.Path]::GetFullPath($ChildPath).TrimEnd('\')
    if ($c.Equals($p, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $true
    }
    return $c.StartsWith($p + '\', [System.StringComparison]::OrdinalIgnoreCase)
}

function Assert-CrbRelocateSubfolderArgs {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DriveLetter,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$OldTempRelPath = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$NewTempRelPath = ''
    )

    $upper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    $oldRel = Assert-SafeOptionalTempRelPath -TempRelPath $OldTempRelPath
    $newRel = Assert-SafeOptionalTempRelPath -TempRelPath $NewTempRelPath

    $rootPath = "${upper}:\"
    $oldLayout = Get-CrbRamLayoutDescriptor -RootPath $rootPath -TempRelPath $oldRel
    $newLayout = Get-CrbRamLayoutDescriptor -RootPath $rootPath -TempRelPath $newRel

    foreach ($subVal in @($oldLayout.ParentSubfolder, $newLayout.ParentSubfolder)) {
        if ([string]::IsNullOrWhiteSpace($subVal)) { continue }
        $segs = @($subVal.Split([char[]]@('\'), [System.StringSplitOptions]::RemoveEmptyEntries))
        if ($segs.Count -gt 0 -and $segs[0] -imatch '^(?:builds|cache|temp|plugins|tests)$') {
            throw "Invalid rootSubfolder '${subVal}': '$($segs[0])' is reserved."
        }
        foreach ($seg in $segs) {
            $baseName = ($seg.Split('.', 2))[0]
            if ($seg.EndsWith('.') -or ($baseName -imatch '^(?:con|prn|aux|nul|com[1-9]|lpt[1-9])$')) {
                throw "Invalid rootSubfolder '${subVal}': reserved or invalid segment '${seg}'."
            }
        }
    }

    $sameSubfolder = $oldLayout.ParentSubfolder.Equals($newLayout.ParentSubfolder, [System.StringComparison]::OrdinalIgnoreCase)
    $sameTempDir = ([System.IO.Path]::GetFullPath($oldLayout.TempDir).TrimEnd('\')).Equals(([System.IO.Path]::GetFullPath($newLayout.TempDir).TrimEnd('\')), [System.StringComparison]::OrdinalIgnoreCase)

    $getManagedMap = {
        param([pscustomobject]$Lay)
        [ordered]@{
            builds  = [System.IO.Path]::Combine($Lay.RamRoot, 'builds')
            cache   = [System.IO.Path]::Combine($Lay.RamRoot, 'cache')
            temp    = $Lay.TempDir
            plugins = [System.IO.Path]::Combine($Lay.RamRoot, 'plugins')
            tests   = [System.IO.Path]::Combine($Lay.RamRoot, 'tests')
        }
    }

    $oldDirs = & $getManagedMap $oldLayout
    $newDirs = & $getManagedMap $newLayout

    if (-not ($sameSubfolder -and $sameTempDir)) {
        foreach ($ok in $oldDirs.Keys) {
            $oPath = $oldDirs[$ok]
            foreach ($nk in $newDirs.Keys) {
                $nPath = $newDirs[$nk]
                if ((Test-CrbSubPathOrEqual -ParentPath $oPath -ChildPath $nPath) -or
                    (Test-CrbSubPathOrEqual -ParentPath $nPath -ChildPath $oPath)) {
                    throw "Cannot relocate rootSubfolder from '$($oldLayout.ParentSubfolder)' to '$($newLayout.ParentSubfolder)': '${oPath}' and '${nPath}' overlap."
                }
            }
        }
    }

    return [pscustomobject]@{
        DriveUpper      = $upper
        RootPath        = $rootPath
        OldTempRel      = $oldRel
        NewTempRel      = $newRel
        OldLayout       = $oldLayout
        NewLayout       = $newLayout
        OldManagedDirs  = $oldDirs
        NewManagedDirs  = $newDirs
        Changed         = (-not ($sameSubfolder -and $sameTempDir))
    }
}

function Invoke-CrbRelocateSubfolder {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DriveLetter,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$OldTempRelPath = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$NewTempRelPath = '',

        [Parameter(Mandatory = $false)]
        [switch]$SkipTemp,

        [Parameter(Mandatory = $false)]
        [switch]$SkipSteadyStateAcl
    )

    $plan = Assert-CrbRelocateSubfolderArgs -DriveLetter $DriveLetter -OldTempRelPath $OldTempRelPath -NewTempRelPath $NewTempRelPath
    if (-not $plan.Changed) {
        if (-not $SkipSteadyStateAcl) {
            Set-RamDiskSteadyStateAcl -DriveLetter $plan.DriveUpper -TempRelPath $plan.NewTempRel
        }
        return
    }

    Assert-PathNotReparsePoint -Path $plan.RootPath -ExpectDirectory -Context 'RAMDisk root'
    foreach ($anc in @($plan.OldLayout.AncestorDirs + $plan.NewLayout.AncestorDirs)) {
        if ([System.IO.File]::Exists($anc)) {
            throw "Unsafe RAMDisk subfolder ancestor '${anc}': regular file exists at path."
        }
        if ([System.IO.Directory]::Exists($anc)) {
            Assert-PathNotReparsePoint -Path $anc -ExpectDirectory -Context 'RAMDisk subfolder ancestor'
        }
    }

    $dirsToCheck = if ($SkipTemp) { @('builds', 'cache', 'plugins', 'tests') } else { @('builds', 'cache', 'temp', 'plugins', 'tests') }
    $plannedMoves = New-Object System.Collections.Generic.List[object]

    foreach ($dirKey in $dirsToCheck) {
        $sPath = $plan.OldManagedDirs[$dirKey]
        $dPath = $plan.NewManagedDirs[$dirKey]

        if ([System.IO.File]::Exists($dPath)) {
            throw "Cannot relocate subfolder '${dirKey}': destination '${dPath}' is a regular file."
        }
        $destWasEmpty = $false
        if ([System.IO.Directory]::Exists($dPath)) {
            Assert-PathNotReparsePoint -Path $dPath -ExpectDirectory -Context "Destination '${dirKey}' directory"
            if (([System.IO.Directory]::GetFileSystemEntries($dPath)).Count -gt 0) {
                throw "Cannot relocate subfolder '${dirKey}': destination '${dPath}' already exists and is not empty."
            }
            $destWasEmpty = $true
        }

        if ([System.IO.File]::Exists($sPath)) {
            throw "Cannot relocate subfolder '${dirKey}': source '${sPath}' is a regular file."
        }
        if ([System.IO.Directory]::Exists($sPath)) {
            Assert-PathNotReparsePoint -Path $sPath -ExpectDirectory -Context "Source '${dirKey}' directory"
            $plannedMoves.Add([pscustomobject]@{
                Key          = $dirKey
                Source       = $sPath
                Dest         = $dPath
                DestWasEmpty = $destWasEmpty
            })
        }
    }

    if ($plannedMoves.Count -gt 0) {
        foreach ($anc in @($plan.NewLayout.AncestorDirs)) {
            if (-not [System.IO.Directory]::Exists($anc)) {
                [void][System.IO.Directory]::CreateDirectory($anc)
            }
            Assert-PathNotReparsePoint -Path $anc -ExpectDirectory -Context 'RAMDisk subfolder ancestor'
        }

        $undoMoves = New-Object System.Collections.Generic.List[object]
        try {
            foreach ($mv in $plannedMoves) {
                if ($mv.DestWasEmpty -and [System.IO.Directory]::Exists($mv.Dest)) {
                    Assert-PathNotReparsePoint -Path $mv.Dest -ExpectDirectory -Context "Destination '$($mv.Key)' directory"
                    if (([System.IO.Directory]::GetFileSystemEntries($mv.Dest)).Count -gt 0) {
                        throw "Cannot relocate subfolder '$($mv.Key)': destination '$($mv.Dest)' is no longer empty."
                    }
                    [System.IO.Directory]::Delete($mv.Dest, $false)
                }
                [System.IO.Directory]::Move($mv.Source, $mv.Dest)
                $undoMoves.Add([pscustomobject]@{
                    From             = $mv.Source
                    To               = $mv.Dest
                    RestoreEmptyDest = $mv.DestWasEmpty
                })
            }
        }
        catch {
            for ($i = $undoMoves.Count - 1; $i -ge 0; $i--) {
                $undo = $undoMoves[$i]
                try {
                    if ([System.IO.Directory]::Exists($undo.To) -and (-not [System.IO.Directory]::Exists($undo.From))) {
                        [System.IO.Directory]::Move($undo.To, $undo.From)
                    }
                    if ($undo.RestoreEmptyDest -and (-not [System.IO.Directory]::Exists($undo.To))) {
                        [void][System.IO.Directory]::CreateDirectory($undo.To)
                    }
                }
                catch {
                    Write-Warning "Failed rolling back relocated directory '$($undo.To)' -> '$($undo.From)': $($_.Exception.Message)"
                }
            }
            throw
        }
    }

    if (-not $SkipSteadyStateAcl) {
        Set-RamDiskSteadyStateAcl -DriveLetter $plan.DriveUpper -TempRelPath $plan.NewTempRel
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
        return (Invoke-CleanReinstallAndMount `
            -ScExe $ScExe `
            -RequireDriveUnoccupiedBeforeTeardown:(-not $UpdateOnly) `
            -IsUpdateOnly:$UpdateOnly)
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
    $relTemp = Assert-SafeOptionalTempRelPath -TempRelPath $TempRelPath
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
        -ExpectedInstalledDigest $ExpectedInstalledDigest `
        -TempRelPath $relTemp)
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
    $relTemp = Assert-SafeOptionalTempRelPath -TempRelPath $TempRelPath
    Assert-StaticCommitHeadroom -SizeGB $SizeGB -Dynamic $Dynamic

    if ($CleanReinstall) {
        return (Invoke-CleanReinstallAndMount -ScExe $ScExe)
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
        -ExpectedInstalledDigest $ExpectedInstalledDigest `
        -TempRelPath $relTemp)
}

function Resolve-EffectiveNewTempRelPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$OldRelTemp,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$TargetNewTempRelPath = $null,

        [Parameter(Mandatory = $false)]
        [bool]$TargetBound = $false
    )

    if ($TargetBound) {
        return (Assert-SafeOptionalTempRelPath -TempRelPath $TargetNewTempRelPath)
    }
    $scriptBoundVar = Get-Variable -Name 'NewTempRelPathExplicitlyBound' -Scope Script -ErrorAction SilentlyContinue
    $isScriptBound = ($null -ne $scriptBoundVar) -and [bool]$scriptBoundVar.Value
    $rawNew = if (Test-Path -LiteralPath 'Variable:\NewTempRelPath') { [string]$NewTempRelPath } else { '' }
    if ($isScriptBound -or (-not [string]::IsNullOrWhiteSpace($rawNew))) {
        return (Assert-SafeOptionalTempRelPath -TempRelPath $rawNew)
    }
    return $OldRelTemp
}

function Invoke-RebuildStageUserData {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$OldUpper,

        [Parameter(Mandatory = $true)]
        [string]$DriveUpper,

        [Parameter(Mandatory = $true)]
        [string]$ValidSid,

        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$OldRelTemp,

        [Parameter(Mandatory = $true)]
        [int]$ResolvedOldSizeGB,

        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [pscustomobject]$StagingValidation = $null
    )

    $xdArray = @(Get-VolumeMigrationExcludeDirs -OldDriveUpper $OldUpper -TempRelPath $OldRelTemp)
    if ($MigrationMode -eq 'TempRamDisk') {
        $tempLetter = Get-SpareTempDriveLetter -ExcludeLetters @($OldUpper, $DriveUpper)
        $tempSizeGB = [math]::Min(128, [math]::Max([math]::Max($ResolvedOldSizeGB, $SizeGB), 1))

        try {
            Invoke-MountAimVolume `
                -DriveLetter $tempLetter `
                -SizeGB $tempSizeGB `
                -Dynamic 1 `
                -BlockSizeExp 17 `
                -Label 'CRB_STAGE' `
                -UserSid $ValidSid `
                -WaitTimeoutSec $WaitTimeoutSec `
                -DefenderExclusionFlag 0 `
                -SuppressStatusLine `
                -AdminOnly | Out-Null
        }
        catch {
            try { Remove-AimDriveRegistryKeys -DriveLetter $tempLetter | Out-Null } catch {}
            throw
        }

        $tempMounted = [System.IO.Directory]::Exists("${tempLetter}:\")
        if ((-not $tempMounted) -or (Test-AimRebootRequired -MountSucceeded:$tempMounted)) {
            if ($tempMounted) {
                try { Invoke-DismountAimVolume -DriveLetter $tempLetter -Force | Out-Null } catch {}
            }
            try { Remove-AimDriveRegistryKeys -DriveLetter $tempLetter | Out-Null } catch {}
            return [pscustomobject]@{
                RebootRequired = $true
                TempLetter     = ''
                RunStagingDir  = ''
                DisplayPath    = ''
            }
        }

        try {
            Invoke-RobocopyMirror -SourceDir "${OldUpper}:\" -DestDir "${tempLetter}:\" -ExcludeDirs $xdArray -CopySecurity | Out-Null
        }
        catch {
            try { Invoke-DismountAimVolume -DriveLetter $tempLetter -Force | Out-Null } catch {}
            throw
        }

        return [pscustomobject]@{
            RebootRequired = $false
            TempLetter     = $tempLetter
            RunStagingDir  = ''
            DisplayPath    = "${tempLetter}:\"
        }
    }

    $runStagingDir = New-OnDiskStagingRunDir -StagingBase $StagingValidation.StagingBase -UserSid $ValidSid
    try {
        Invoke-RobocopyMirror -SourceDir "${OldUpper}:\" -DestDir $runStagingDir -ExcludeDirs $xdArray -CopySecurity | Out-Null
    }
    catch {
        Remove-OnDiskStagingRunDirSafe -RunStagingDir $runStagingDir -BaseStagingDir $StagingValidation.StagingBase
        throw
    }

    return [pscustomobject]@{
        RebootRequired = $false
        TempLetter     = ''
        RunStagingDir  = $runStagingDir
        DisplayPath    = $runStagingDir
    }
}

function Invoke-RebuildTeardownAndReinstall {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ScExe,

        [Parameter(Mandatory = $true)]
        [string]$OldUpper,

        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [pscustomobject]$StagedPkg,

        [Parameter(Mandatory = $true)]
        [ref]$OldDismountedRef
    )

    if ($null -eq $StagedPkg) {
        Invoke-DismountAimVolume -DriveLetter $OldUpper -Force:$ForceDismount
        $OldDismountedRef.Value = $true
        return $false
    }

    $stagedAimLl = [System.IO.Path]::Combine([string]$StagedPkg.ExtractDir, 'aim_ll.exe')
    if (-not [System.IO.File]::Exists($stagedAimLl)) {
        throw "Verified staged aim_ll.exe missing at '${stagedAimLl}'."
    }

    if ($CleanReinstall) {
        Invoke-DismountAllAimUnitsWithAimLl -AimLlPath $stagedAimLl -Force:$ForceDismount -PrimaryOldDriveLetter $OldUpper
        $OldDismountedRef.Value = $true
    }
    else {
        Invoke-DismountAimVolume -DriveLetter $OldUpper -Force:$ForceDismount
        $OldDismountedRef.Value = $true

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

            foreach ($zu in @(Get-AimLlUnitIdList -AimLlPath $checkAimLl)) {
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
            Invoke-DismountAllAimUnitsWithAimLl -AimLlPath $checkAimLl -Force:$ForceDismount -PrimaryOldDriveLetter $OldUpper
        }

        $finalUnits = @(Get-AimLlUnitIdList -AimLlPath $checkAimLl)
        $finalRamDyn = @(Get-RamDynProcessDisks -ExcludeDriveUpper '')
        if ($finalUnits.Count -gt 0 -or $finalRamDyn.Count -gt 0) {
            throw "Cannot proceed with AIM upgrade: $($finalUnits.Count) AIM unit(s) ($($finalUnits -join ',')) and $($finalRamDyn.Count) RamDyn.exe process(es) remain."
        }
    }

    $driverChanged = Test-AimDriverBinaryChanged -StagedPackage $StagedPkg
    if ($driverChanged -or $CleanReinstall) {
        Invoke-StagedCleanAimTeardown `
            -StagedPackage $StagedPkg `
            -ScExe $ScExe `
            -Force:$ForceDismount `
            -PreserveExternalAimConfig `
            -CleanupDriveLetter $OldUpper `
            -SkipDismount
    }
    else {
        Stop-AimServicesAndProcesses
    }

    Invoke-VerifiedAimInstaller -StagedPackage $StagedPkg
    return [bool](Test-AimRebootRequired -MountSucceeded:$true)
}

function Invoke-RebuildRestoreAndHarden {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DriveUpper,

        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$OldRelTemp,

        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$NewRelTemp,

        [Parameter(Mandatory = $true)]
        [bool]$SubfolderChanged,

        [Parameter(Mandatory = $true)]
        [bool]$StagedDataWritten,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$TempLetter = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$RunStagingDir = '',

        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [pscustomobject]$StagingValidation = $null,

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
        [string]$ProvisionerInstallDir = '',

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource
    )

    if ($StagedDataWritten) {
        $restoreSrc = if ($MigrationMode -eq 'TempRamDisk') { "${TempLetter}:\" } else { $RunStagingDir }
        Invoke-RobocopyMirror -SourceDir $restoreSrc -DestDir "${DriveUpper}:\" -ExcludeDirs @('System Volume Information', '$RECYCLE.BIN') -CopySecurity | Out-Null
        if ($SubfolderChanged) {
            Invoke-CrbRelocateSubfolder `
                -DriveLetter $DriveUpper `
                -OldTempRelPath $OldRelTemp `
                -NewTempRelPath $NewRelTemp `
                -SkipTemp `
                -SkipSteadyStateAcl
        }
    }

    $isCurrentAdmin = ([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    Set-RamDiskSteadyStateAcl -DriveLetter $DriveUpper -TempRelPath $NewRelTemp
    $aclVerify = Test-RamDiskSteadyStateAcl -RootPath "${DriveUpper}:\" -TempRelPath $NewRelTemp -RequireLayoutDirs -SkipOwnerCheck:(-not $isCurrentAdmin)
    if (-not $aclVerify.compliant) {
        throw "Steady-state ACL verification failed after rebuilding '${DriveUpper}:\': $($aclVerify.reasons -join '; ')"
    }

    Set-CrbVolumeBootHook `
        -DriveLetter $DriveUpper `
        -TempRelPath $NewRelTemp `
        -RegistryHive $RegistryHive `
        -RegistrySubKey $RegistrySubKey `
        -BootDir $BootDir `
        -ProvisionerInstallDir $ProvisionerInstallDir `
        -TestOnlyTrustSource:$TestOnlyTrustSource | Out-Null

    if ($StagedDataWritten) {
        if ($MigrationMode -eq 'TempRamDisk' -and (-not [string]::IsNullOrWhiteSpace($TempLetter))) {
            Invoke-DismountAimVolume -DriveLetter $TempLetter -Force
        }
        elseif ($MigrationMode -eq 'OnDisk' -and (-not [string]::IsNullOrWhiteSpace($RunStagingDir))) {
            Remove-OnDiskStagingRunDirSafe -RunStagingDir $RunStagingDir -BaseStagingDir $StagingValidation.StagingBase
        }
    }
}

function Invoke-AimActionRebuild {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$ScExe = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$TargetNewTempRelPath = $null,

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
        [string]$ProvisionerInstallDir = '',

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource
    )

    if ([string]::IsNullOrWhiteSpace($ScExe)) {
        $ScExe = Get-System32ToolPath -ToolName 'sc.exe'
    }

    $driveUpper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    $oldUpper = if ([string]::IsNullOrWhiteSpace($OldDriveLetter)) { $driveUpper } else { Assert-ValidDriveLetter -Letter $OldDriveLetter -ParameterName 'OldDriveLetter' }
    $validLabel = Assert-ValidVolumeLabel -VolumeLabel $Label
    $validSid = Assert-ValidUserSid -Sid $UserSid
    $oldRelTemp = Assert-SafeOptionalTempRelPath -TempRelPath $TempRelPath
    $newRelTemp = Resolve-EffectiveNewTempRelPath -OldRelTemp $oldRelTemp -TargetNewTempRelPath $TargetNewTempRelPath -TargetBound:($PSBoundParameters.ContainsKey('TargetNewTempRelPath'))
    $relocPlan = Assert-CrbRelocateSubfolderArgs -DriveLetter $driveUpper -OldTempRelPath $oldRelTemp -NewTempRelPath $newRelTemp
    Assert-StaticCommitHeadroom -SizeGB $SizeGB -Dynamic $Dynamic

    if ($driveUpper -ne $oldUpper) {
        Assert-DriveUnoccupied -DriveLetter $driveUpper -MessagePrefix 'Target new drive'
    }

    Assert-ValidRebuildTempRamDiskArgs -MigrationModeValue $MigrationMode -InstallerPathValue $InstallerPath -IsCleanReinstall:$CleanReinstall

    $stagingValidation = $null
    if ($MigrationMode -eq 'OnDisk' -and (-not [string]::IsNullOrWhiteSpace($StagingDir))) {
        $stagingValidation = Assert-SafeOnDiskStagingDir -StagingDir $StagingDir -OldDriveLetter $oldUpper -NewDriveLetter $driveUpper
    }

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
        $hasUserData = ($MigrationMode -ne 'None') -and [System.IO.Directory]::Exists("${oldUpper}:\") -and (Test-VolumeHasUserData -DriveLetter $oldUpper -TempRelPath $oldRelTemp)
        if ($MigrationMode -eq 'OnDisk' -and $hasUserData -and [string]::IsNullOrWhiteSpace($StagingDir)) {
            throw "-StagingDir is required when -MigrationMode OnDisk is used and user data exists on ${oldUpper}:\."
        }

        $resolvedOldSizeGB = $OldSizeGB
        if ([System.IO.Directory]::Exists("${oldUpper}:\")) {
            try {
                $oldDi = New-Object System.IO.DriveInfo("${oldUpper}:\")
                if ($oldDi.IsReady -and $oldDi.TotalSize -gt 0) {
                    $queriedGB = [int][math]::Ceiling($oldDi.TotalSize / 1073741824.0)
                    if ($queriedGB -gt 0) { $resolvedOldSizeGB = $queriedGB }
                }
            }
            catch {}
        }
        if ($resolvedOldSizeGB -lt 1) { $resolvedOldSizeGB = $SizeGB }

        if ($hasUserData) {
            $stageOut = Invoke-RebuildStageUserData `
                -OldUpper $oldUpper `
                -DriveUpper $driveUpper `
                -ValidSid $validSid `
                -OldRelTemp $oldRelTemp `
                -ResolvedOldSizeGB $resolvedOldSizeGB `
                -StagingValidation $stagingValidation
            if ($stageOut.RebootRequired) {
                return 0
            }
            $tempLetter = $stageOut.TempLetter
            $runStagingDir = $stageOut.RunStagingDir
            $stagedDisplayPath = $stageOut.DisplayPath
            $stagedDataWritten = $true
        }

        try {
            $reinstallReboot = Invoke-RebuildTeardownAndReinstall `
                -ScExe $ScExe `
                -OldUpper $oldUpper `
                -StagedPkg $stagedPkg `
                -OldDismountedRef ([ref]$oldDismounted)
            if ($reinstallReboot) {
                if ($MigrationMode -eq 'OnDisk' -and (-not [string]::IsNullOrWhiteSpace($runStagingDir))) {
                    Remove-OnDiskStagingRunDirSafe -RunStagingDir $runStagingDir -BaseStagingDir $stagingValidation.StagingBase
                    $runStagingDir = ''
                }
                [Console]::Out.WriteLine('[cached-ram-build] STATUS=REBOOT_REQUIRED')
                return 0
            }

            Invoke-MountAimVolume `
                -DriveLetter $driveUpper `
                -SizeGB $SizeGB `
                -Dynamic $Dynamic `
                -BlockSizeExp $BlockSizeExp `
                -Label $validLabel `
                -UserSid $validSid `
                -WaitTimeoutSec $WaitTimeoutSec `
                -DefenderExclusionFlag $SetDefenderExclusion `
                -SuppressStatusLine `
                -AdminOnly `
                -TempRelPath $newRelTemp | Out-Null

            $targetMounted = [System.IO.Directory]::Exists("${driveUpper}:\")
            if ((-not $targetMounted) -or (Test-AimRebootRequired -MountSucceeded:$targetMounted)) {
                if ($stagedDataWritten) {
                    if ($MigrationMode -eq 'OnDisk' -and (-not [string]::IsNullOrWhiteSpace($InstallerPath))) {
                        Remove-OnDiskStagingRunDirSafe -RunStagingDir $runStagingDir -BaseStagingDir $stagingValidation.StagingBase
                        $runStagingDir = ''
                    }
                    else {
                        if ($MigrationMode -eq 'OnDisk' -and (-not [string]::IsNullOrWhiteSpace($runStagingDir))) {
                            Grant-OnDiskStagingRecoveryAccess -RunStagingDir $runStagingDir -UserSid $validSid
                        }
                        $preserveStagingOnExit = $true
                        [Console]::Out.WriteLine("[cached-ram-build] STAGED_DATA_PRESERVED=${stagedDisplayPath}")
                    }
                }
                return 0
            }

            $restoreHookParams = @{}
            if ($PSBoundParameters.ContainsKey('RegistryHive')) { $restoreHookParams['RegistryHive'] = $RegistryHive }
            if ($PSBoundParameters.ContainsKey('RegistrySubKey')) { $restoreHookParams['RegistrySubKey'] = $RegistrySubKey }
            if (-not [string]::IsNullOrWhiteSpace($BootDir)) { $restoreHookParams['BootDir'] = $BootDir }
            if (-not [string]::IsNullOrWhiteSpace($ProvisionerInstallDir)) { $restoreHookParams['ProvisionerInstallDir'] = $ProvisionerInstallDir }
            if ($TestOnlyTrustSource) { $restoreHookParams['TestOnlyTrustSource'] = $true }

            Invoke-RebuildRestoreAndHarden `
                -DriveUpper $driveUpper `
                -OldRelTemp $oldRelTemp `
                -NewRelTemp $newRelTemp `
                -SubfolderChanged $relocPlan.Changed `
                -StagedDataWritten $stagedDataWritten `
                -TempLetter $tempLetter `
                -RunStagingDir $runStagingDir `
                -StagingValidation $stagingValidation `
                @restoreHookParams
            if ($MigrationMode -eq 'OnDisk') { $runStagingDir = '' }

            [Console]::Out.WriteLine("[cached-ram-build] STATUS=OK DRIVE=${driveUpper}:")
            return 0
        }
        catch {
            if ($oldDismounted) {
                [Console]::Out.WriteLine("[cached-ram-build] STATUS=UNMOUNTED OLD_DRIVE=${oldUpper}: NEW_DRIVE=${driveUpper}:")
            }
            if ($stagedDataWritten -and (-not [string]::IsNullOrWhiteSpace($stagedDisplayPath))) {
                if ($MigrationMode -eq 'OnDisk' -and (-not [string]::IsNullOrWhiteSpace($runStagingDir))) {
                    Grant-OnDiskStagingRecoveryAccess -RunStagingDir $runStagingDir -UserSid $validSid
                }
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

function Invoke-AimActionApplyInPlaceSettings {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [hashtable]$BoundParams = @{},

        [Parameter(Mandatory = $false)]
        [switch]$ApplyLabel,

        [Parameter(Mandatory = $false)]
        [switch]$ApplyDefenderExclusion,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$TargetNewTempRelPath = $null,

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
        [string]$ProvisionerInstallDir = '',

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource
    )

    $driveUpper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    $null = Assert-ValidUserSid -Sid $UserSid

    $hasBound = ($null -ne $BoundParams -and $BoundParams.Count -gt 0)
    $doLabel = [bool]$ApplyLabel -or ($hasBound -and $BoundParams.ContainsKey('Label'))
    $doDefender = [bool]$ApplyDefenderExclusion -or ($hasBound -and $BoundParams.ContainsKey('SetDefenderExclusion'))
    $oldRelTemp = Assert-SafeOptionalTempRelPath -TempRelPath $TempRelPath
    $hasNewTarget = $PSBoundParameters.ContainsKey('TargetNewTempRelPath') -or
        ($hasBound -and $BoundParams.ContainsKey('NewTempRelPath')) -or
        ((Test-Path -LiteralPath 'Variable:\NewTempRelPath') -and (-not [string]::IsNullOrWhiteSpace([string]$NewTempRelPath)))
    $newRelTemp = Resolve-EffectiveNewTempRelPath -OldRelTemp $oldRelTemp -TargetNewTempRelPath $TargetNewTempRelPath -TargetBound:($PSBoundParameters.ContainsKey('TargetNewTempRelPath'))

    $relocPlan = Assert-CrbRelocateSubfolderArgs -DriveLetter $driveUpper -OldTempRelPath $oldRelTemp -NewTempRelPath $newRelTemp
    if ((-not $doLabel) -and (-not $doDefender) -and (-not $hasNewTarget)) {
        throw 'ApplyInPlaceSettings requires at least one setting change (-Label, -SetDefenderExclusion, or -NewTempRelPath).'
    }

    $validLabel = ''
    if ($doLabel) {
        $validLabel = Assert-ValidVolumeLabel -VolumeLabel $Label
    }

    Test-AimLlSigned
    $isActive = Test-ActiveAimVolume -DriveLetter $driveUpper
    $isManaged = Test-ManagedAimDriveRegistry -DriveLetter $driveUpper -RegistryHive $RegistryHive -RegistrySubKey $RegistrySubKey
    if ($relocPlan.Changed) {
        if ((-not $isActive) -or (-not [System.IO.Directory]::Exists("${driveUpper}:\"))) {
            throw "Refusing subfolder relocation for '${driveUpper}:\': drive is not an active mounted AIM virtual volume."
        }
    }
    elseif ((-not $isActive) -and (-not $isManaged)) {
        throw "Refusing ApplyInPlaceSettings for '${driveUpper}:\': drive is not an active or managed AIM virtual volume."
    }

    if ($relocPlan.Changed) {
        Invoke-CrbRelocateSubfolder -DriveLetter $driveUpper -OldTempRelPath $oldRelTemp -NewTempRelPath $newRelTemp
        $isCurrentAdmin = ([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        $aclVerify = Test-RamDiskSteadyStateAcl -RootPath "${driveUpper}:\" -TempRelPath $newRelTemp -RequireLayoutDirs -SkipOwnerCheck:(-not $isCurrentAdmin)
        if (-not $aclVerify.compliant) {
            throw "Steady-state ACL verification failed after relocating '${driveUpper}:\': $($aclVerify.reasons -join '; ')"
        }
        Set-CrbVolumeBootHook `
            -DriveLetter $driveUpper `
            -TempRelPath $newRelTemp `
            -RegistryHive $RegistryHive `
            -RegistrySubKey $RegistrySubKey `
            -BootDir $BootDir `
            -ProvisionerInstallDir $ProvisionerInstallDir `
            -TestOnlyTrustSource:$TestOnlyTrustSource | Out-Null
    }

    if ($doLabel) {
        if ([System.IO.Directory]::Exists("${driveUpper}:\")) {
            Set-Volume -DriveLetter $driveUpper -NewFileSystemLabel $validLabel -ErrorAction Stop
        }
        Set-AimDriveLabelRegistry -DriveLetter $driveUpper -Label $validLabel -RegistryHive $RegistryHive -RegistrySubKey $RegistrySubKey
    }

    if ($doDefender) {
        Set-DefenderPathExclusion -DriveLetter $driveUpper -Enable:($SetDefenderExclusion -eq 1) | Out-Null
    }

    [Console]::Out.WriteLine("[cached-ram-build] STATUS=OK DRIVE=${driveUpper}:")
    return 0
}

function Invoke-AimActionMoveDriveLetter {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$TargetNewTempRelPath = $null,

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
        [string]$ProvisionerInstallDir = '',

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource
    )

    $newUpper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
    $oldUpper = Assert-ValidDriveLetter -Letter $OldDriveLetter -ParameterName 'OldDriveLetter'
    if ($newUpper -eq $oldUpper) {
        throw "MoveDriveLetter requires -DriveLetter '${newUpper}' to differ from -OldDriveLetter '${oldUpper}'."
    }

    $validLabel = Assert-ValidVolumeLabel -VolumeLabel $Label
    $validSid = Assert-ValidUserSid -Sid $UserSid
    $oldRelTemp = Assert-SafeOptionalTempRelPath -TempRelPath $TempRelPath
    $newRelTemp = Resolve-EffectiveNewTempRelPath -OldRelTemp $oldRelTemp -TargetNewTempRelPath $TargetNewTempRelPath -TargetBound:($PSBoundParameters.ContainsKey('TargetNewTempRelPath'))
    $relocPlan = Assert-CrbRelocateSubfolderArgs -DriveLetter $newUpper -OldTempRelPath $oldRelTemp -NewTempRelPath $newRelTemp

    Assert-StaticCommitHeadroom -SizeGB $SizeGB -Dynamic $Dynamic
    Assert-InstalledAimTrusted -RefreshTrustedAimHashes:$RefreshTrustedAimHashes -ExpectedInstalledDigest $ExpectedInstalledDigest
    Assert-DriveUnoccupied -DriveLetter $newUpper -MessagePrefix 'Target new drive'

    $dismountExtra = @{}
    if ($PSBoundParameters.ContainsKey('RegistryHive')) { $dismountExtra['RegistryHive'] = $RegistryHive }
    if ($PSBoundParameters.ContainsKey('RegistrySubKey')) { $dismountExtra['RegistrySubKey'] = $RegistrySubKey }
    if (-not [string]::IsNullOrWhiteSpace($BootDir)) { $dismountExtra['BootDir'] = $BootDir }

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
        -ExpectedInstalledDigest $ExpectedInstalledDigest `
        -SkipPreMountChecks `
        -SuppressStatusLine `
        -AdminOnly `
        -TempRelPath $newRelTemp | Out-Null

    $newMounted = [System.IO.Directory]::Exists("${newUpper}:\")
    if ((-not $newMounted) -or (Test-AimRebootRequired -MountSucceeded:$newMounted)) {
        return 0
    }

    if ([System.IO.Directory]::Exists("${oldUpper}:\") -and (Test-VolumeHasUserData -DriveLetter $oldUpper -TempRelPath $oldRelTemp)) {
        $xdArray = @(Get-VolumeMigrationExcludeDirs -OldDriveUpper $oldUpper -TempRelPath $oldRelTemp)
        try {
            Invoke-RobocopyMirror -SourceDir "${oldUpper}:\" -DestDir "${newUpper}:\" -ExcludeDirs $xdArray -CopySecurity | Out-Null
            if ($relocPlan.Changed) {
                Invoke-CrbRelocateSubfolder `
                    -DriveLetter $newUpper `
                    -OldTempRelPath $oldRelTemp `
                    -NewTempRelPath $newRelTemp `
                    -SkipTemp `
                    -SkipSteadyStateAcl
            }
        }
        catch {
            try { Invoke-DismountAimVolume -DriveLetter $newUpper -Force @dismountExtra | Out-Null } catch {}
            throw
        }
    }

    $isCurrentAdmin = ([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    Set-RamDiskSteadyStateAcl -DriveLetter $newUpper -TempRelPath $newRelTemp
    $aclVerify = Test-RamDiskSteadyStateAcl -RootPath "${newUpper}:\" -TempRelPath $newRelTemp -RequireLayoutDirs -SkipOwnerCheck:(-not $isCurrentAdmin)
    if (-not $aclVerify.compliant) {
        try { Invoke-DismountAimVolume -DriveLetter $newUpper -Force @dismountExtra | Out-Null } catch {}
        throw "Steady-state ACL verification failed on new drive '${newUpper}:\': $($aclVerify.reasons -join '; ')"
    }

    # Register boot-<New>.cmd + <New>_RunObject BEFORE dismounting OldDriveLetter so rollback cleans up boot-<New>.cmd
    Set-CrbVolumeBootHook `
        -DriveLetter $newUpper `
        -TempRelPath $newRelTemp `
        -RegistryHive $RegistryHive `
        -RegistrySubKey $RegistrySubKey `
        -BootDir $BootDir `
        -ProvisionerInstallDir $ProvisionerInstallDir `
        -TestOnlyTrustSource:$TestOnlyTrustSource | Out-Null

    try {
        Invoke-DismountAimVolume -DriveLetter $oldUpper -Force:$ForceDismount @dismountExtra
    }
    catch {
        try { Remove-CrbVolumeBootHook -DriveLetter $newUpper -RegistryHive $RegistryHive -RegistrySubKey $RegistrySubKey -BootDir $BootDir } catch {}
        try { Invoke-DismountAimVolume -DriveLetter $newUpper -Force @dismountExtra | Out-Null } catch {}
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

function Invoke-PostDriverUninstallProvisionerCleanup {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$ProvisionerInstallDir = '',

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource
    )

    $resolvedDir = if (-not [string]::IsNullOrWhiteSpace($ProvisionerInstallDir)) {
        $ProvisionerInstallDir
    }
    elseif ($TestOnlyTrustSource) {
        ''
    }
    else {
        $script:DefaultProvisionerInstallDir
    }

    if (-not [string]::IsNullOrWhiteSpace($resolvedDir)) {
        Remove-InstalledProvisionerDir -InstallDir $resolvedDir -TestOnlyTrustSource:$TestOnlyTrustSource
    }

    if (-not $TestOnlyTrustSource) {
        $progDataCrb = if (-not [string]::IsNullOrWhiteSpace($env:ProgramData)) {
            [System.IO.Path]::Combine($env:ProgramData, 'CachedRamBuild')
        }
        else {
            [System.IO.Path]::Combine([System.Environment]::GetFolderPath('CommonApplicationData'), 'CachedRamBuild')
        }
        if ([System.IO.Directory]::Exists($progDataCrb)) {
            try {
                Remove-DirectoryReparseSafe -Path $progDataCrb
            }
            catch {
                Write-Warning "Failed removing '${progDataCrb}': $($_.Exception.Message)"
            }
        }
    }
}

function Invoke-AimActionUninstallAll {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ScExe,

        [Parameter(Mandatory = $true)]
        [hashtable]$BoundParams,

        [Parameter(Mandatory = $false)]
        [string]$ProvisionerInstallDir = '',

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource
    )

    $shouldUninstallDriver = if ($BoundParams.ContainsKey('UninstallDriver')) {
        [bool]$UninstallDriver
    }
    else {
        $true
    }

    $targetUpper = Resolve-TargetDriveLetter -DriveLetter $DriveLetter -OldDriveLetter $OldDriveLetter -ActionName 'UninstallAll'

    if ($shouldUninstallDriver -and $CleanReinstall) {
        $rebootRequired = $false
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
                $rebootRequired = $true
            }
        }
        finally {
            Remove-StagingDirsSafe -StagedPackage $stagedPkg
        }

        Invoke-PostDriverUninstallProvisionerCleanup -ProvisionerInstallDir $ProvisionerInstallDir -TestOnlyTrustSource:$TestOnlyTrustSource

        if ($rebootRequired) {
            [Console]::Out.WriteLine('[cached-ram-build] STATUS=REBOOT_REQUIRED')
            return 0
        }
        [Console]::Out.WriteLine('[cached-ram-build] STATUS=OK UNINSTALLED=1')
        return 0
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

        $savedShwStart = Get-ShellHWDetectionOriginalStart

        Stop-AndRemoveNamedService -ScExe $ScExe -ServiceName 'AIMtkRD'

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

        $rebootReq = Test-AimRebootRequired -MountSucceeded:$true
        Invoke-PostDriverUninstallProvisionerCleanup -ProvisionerInstallDir $ProvisionerInstallDir -TestOnlyTrustSource:$TestOnlyTrustSource

        if ($rebootReq) {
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
