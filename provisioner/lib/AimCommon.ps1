#Requires -Version 5.1
<#
.SYNOPSIS
    [HIGH-IL] HKLM PATH lockdown, input validators, path-chain & zip-entry
    security validators, and provisioner active mutex helpers.
#>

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

function Resolve-ValidatedLocalPathSegments {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Path,

        [Parameter(Mandatory = $false)]
        [string]$EmptyMessage = 'Path must not be empty.',

        [Parameter(Mandatory = $false)]
        [string]$ErrorPrefix = 'Unsafe path',

        [Parameter(Mandatory = $false)]
        [switch]$AllowNonExistentTail,

        [Parameter(Mandatory = $false)]
        [switch]$RequireLeafDirectory
    )

    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw $EmptyMessage
    }
    if ($Path.StartsWith('\\') -or $Path -match '\A[A-Za-z][A-Za-z0-9+.-]*://') {
        throw "${ErrorPrefix} '${Path}': UNC paths, device paths, and URIs are forbidden."
    }
    if (-not [regex]::IsMatch($Path, '\A[A-Za-z]:\\') -or -not [System.IO.Path]::IsPathRooted($Path)) {
        throw "${ErrorPrefix} '${Path}': must be a rooted local drive path (e.g. C:\...)."
    }

    $rawParts = $Path.Split([char[]]@('\', '/'), [System.StringSplitOptions]::RemoveEmptyEntries)
    if ($rawParts -contains '..') {
        throw "${ErrorPrefix} '${Path}': parent traversal '..' segments are forbidden."
    }

    $fullPath = [System.IO.Path]::GetFullPath($Path)
    if ($fullPath.Length -gt 3) {
        $fullPath = $fullPath.TrimEnd('\')
    }

    $root = [System.IO.Path]::GetPathRoot($fullPath)
    if (-not [regex]::IsMatch($root, '\A[A-Za-z]:\\\z')) {
        throw "${ErrorPrefix} '${Path}': unsupported root '${root}'."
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

    $deepestExisting = $root
    if ($AllowNonExistentTail) {
        foreach ($seg in $segments) {
            if ([System.IO.File]::Exists($seg)) {
                throw "${ErrorPrefix} '${Path}': '${seg}' is a regular file, expected directory."
            }
            if ([System.IO.Directory]::Exists($seg)) {
                $attrs = [System.IO.File]::GetAttributes($seg)
                if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    throw "${ErrorPrefix} '${Path}': ReparsePoint detected at ancestor '${seg}'."
                }
                $deepestExisting = $seg
            }
            else {
                break
            }
        }
    }
    else {
        for ($i = 0; $i -lt $segments.Count; $i++) {
            $seg = $segments[$i]
            $isDir = [System.IO.Directory]::Exists($seg)
            $isFile = [System.IO.File]::Exists($seg)
            if (-not $isDir -and -not $isFile) {
                throw "Path does not exist at segment '${seg}'."
            }

            $attrs = [System.IO.File]::GetAttributes($seg)
            if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "${ErrorPrefix} '${Path}': ReparsePoint detected at '${seg}'."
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
            $deepestExisting = $seg
        }
    }

    return [pscustomobject]@{
        FullPath        = $fullPath
        Root            = $root
        DeepestExisting = $deepestExisting
    }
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

    $resolved = Resolve-ValidatedLocalPathSegments `
        -Path $Path `
        -EmptyMessage 'Installer path must not be empty.' `
        -ErrorPrefix 'Unsafe path' `
        -RequireLeafDirectory:$RequireLeafDirectory

    $driveInfo = New-Object System.IO.DriveInfo($resolved.Root)
    if ($driveInfo.DriveType -eq [System.IO.DriveType]::Network -or
        $driveInfo.DriveType -eq [System.IO.DriveType]::Unknown -or
        $driveInfo.DriveType -eq [System.IO.DriveType]::NoRootDirectory) {
        throw "Unsafe path '${Path}': disallowed drive type '$($driveInfo.DriveType)'."
    }

    $fullPath = $resolved.FullPath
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

# ==============================================================================
# Provisioner Active Mutex Helpers
# ==============================================================================

function Enter-ProvisionerActiveMutex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$UserSid = '',

        [Parameter(Mandatory = $false)]
        [ValidateRange(0, 120000)]
        [int]$WaitTimeoutMs = 0,

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource
    )

    if ($TestOnlyTrustSource) {
        $testMutexName = "Local\$($script:ProvisionerActiveMutexName)-Test"
        $createdTest = $false
        $testMutex = New-Object System.Threading.Mutex($false, $testMutexName, [ref]$createdTest)
        try {
            $acquiredTest = $false
            try {
                $acquiredTest = $testMutex.WaitOne($WaitTimeoutMs)
            }
            catch [System.Threading.AbandonedMutexException] {
                $acquiredTest = $true
            }
            if (-not $acquiredTest) {
                $testMutex.Dispose()
                throw "Another Elevated-AimProvisioner instance is already active (${testMutexName})."
            }
            return [pscustomobject]@{
                Mutex = $testMutex
                Owned = $true
                Name  = $testMutexName
            }
        }
        catch {
            if ($null -ne $testMutex) {
                try { $testMutex.Dispose() } catch {}
            }
            throw
        }
    }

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
                $acquired = $mutex.WaitOne($WaitTimeoutMs)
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

function Test-IsProgramFilesSubpath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [Alias('Candidate')]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Path = ''
    )

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return $false
    }

    try {
        $full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    }
    catch {
        return $false
    }

    $pfCandidates = New-Object System.Collections.Generic.List[string]
    foreach ($p in @(
        $env:ProgramFiles,
        ${env:ProgramFiles(x86)},
        $env:ProgramW6432,
        [System.Environment]::GetFolderPath('ProgramFiles'),
        [System.Environment]::GetFolderPath('ProgramFilesX86')
    )) {
        if (-not [string]::IsNullOrWhiteSpace($p)) {
            try {
                $pfFull = [System.IO.Path]::GetFullPath($p).TrimEnd('\')
                if (-not ($pfCandidates -contains $pfFull)) {
                    $pfCandidates.Add($pfFull)
                }
            }
            catch {}
        }
    }

    foreach ($pf in $pfCandidates) {
        if ($full.Equals($pf, [System.StringComparison]::OrdinalIgnoreCase) -or
            $full.StartsWith($pf + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }

    return $false
}

function ConvertFrom-TempRelPathBase64 {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$TempRelPathB64 = ''
    )

    if ([string]::IsNullOrWhiteSpace($TempRelPathB64)) {
        return $null
    }
    if ($TempRelPathB64.Length -gt 512) {
        throw '-TempRelPathB64 exceeds maximum length (512 characters).'
    }
    try {
        $b64Bytes = [System.Convert]::FromBase64String($TempRelPathB64)
        $b64Str = ([System.Text.UTF8Encoding]::new($false, $true)).GetString($b64Bytes)
    }
    catch {
        throw "Invalid -TempRelPathB64: $($_.Exception.Message)"
    }
    return (Assert-SafeOptionalTempRelPath -TempRelPath $b64Str)
}
