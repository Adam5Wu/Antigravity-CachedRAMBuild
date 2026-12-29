#Requires -Version 5.1
<#
.SYNOPSIS
    Dual-mode read-only common constants, System32/Registry64/NativeProcess,
    SHA-256, canonical manifest hashing, reparse-point, and ACL helpers.
    Depends on NOTHING. Zero High-IL dependencies.
#>

# ==============================================================================
# Shared Constants (Single Source of Truth across High-IL & Medium-IL)
# ==============================================================================

$script:AimRegSubKey = 'SOFTWARE\AIM-tk'
$script:AimUninstallSubKey = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\AIM-tk'
$script:TrustedAimRegSubKey = 'SOFTWARE\CachedRamBuild\TrustedAimDigests'
$script:SessionManagerSubKey = 'SYSTEM\CurrentControlSet\Control\Session Manager'
$script:FileSystemSubKey = 'SYSTEM\CurrentControlSet\Control\FileSystem'
$script:ShellHwServiceSubKey = 'SYSTEM\CurrentControlSet\Services\ShellHWDetection'
$script:CrbOrigShellHwValueName = 'CrbOrigShellHWStart'
$script:ProvisionerActiveMutexName = 'Antigravity-CRB-Provisioner-Active'
$script:ProvisionerInstallMutexName = 'Antigravity-CRB-Provisioner-Install'
$script:DefaultAimInstallDir = [System.IO.Path]::Combine([System.Environment]::GetFolderPath('ProgramFiles'), 'AIM Toolkit')
$script:DefaultProvisionerInstallDir = [System.IO.Path]::Combine([System.Environment]::GetFolderPath('ProgramFiles'), 'CachedRamBuild')
$script:AimCoreBinaries = @('aim_ll.exe', 'aimapi.dll', 'RamDiskUI.exe', 'RamDyn.exe', 'config.exe')
$script:TrustedGitHubRepo = 'Adam5Wu/Antigravity-CachedRAMBuild'
$script:TrustedGitHubHosts = @('github.com', 'objects.githubusercontent.com', 'release-assets.githubusercontent.com')
$script:ProvisionerExpectedLibFiles = @(
    'AimReadOnlyCommon.ps1',
    'AimDiscovery.ps1',
    'AimTrust.ps1',
    'AimCommon.ps1',
    'AimInstaller.ps1',
    'AimVolume.ps1',
    'AimSelfUpdate.ps1',
    'SafeDelete.ps1'
)
$script:ProvisionerExpectedFiles = @(
    'Elevated-AimProvisioner.ps1',
    'manifest-meta.json',
    'trusted-aim-releases.json',
    'lib/AimReadOnlyCommon.ps1',
    'lib/AimDiscovery.ps1',
    'lib/AimTrust.ps1',
    'lib/AimCommon.ps1',
    'lib/AimInstaller.ps1',
    'lib/AimVolume.ps1',
    'lib/AimSelfUpdate.ps1',
    'lib/SafeDelete.ps1'
)

# ==============================================================================
# System Binary & Registry64 Helpers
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

function Invoke-WithRegistry64Key {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$SubKey = '',

        [Parameter(Mandatory = $false)]
        [switch]$Writable,

        [Parameter(Mandatory = $false)]
        [switch]$Create,

        [Parameter(Mandatory = $true)]
        [scriptblock]$Callback
    )

    $baseKey = $null
    $sub = $null
    try {
        $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey($RegistryHive, [Microsoft.Win32.RegistryView]::Registry64)
        if ([string]::IsNullOrEmpty($SubKey)) {
            return (& $Callback $baseKey $null)
        }
        $sub = if ($Create) {
            $baseKey.CreateSubKey($SubKey, $true)
        }
        else {
            $baseKey.OpenSubKey($SubKey, [bool]$Writable)
        }
        return (& $Callback $baseKey $sub)
    }
    finally {
        if ($null -ne $sub) { $sub.Close() }
        if ($null -ne $baseKey) { $baseKey.Close() }
    }
}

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
# Hashing, Reparse-Point, Authenticode & ACL Verification Helpers
# ==============================================================================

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

function Test-PathHierarchyNoReparsePoint {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return $false
    }

    try {
        $fullPath = [System.IO.Path]::GetFullPath($Path)
        if ($fullPath.Length -gt 3) {
            $fullPath = $fullPath.TrimEnd('\')
        }
        $root = [System.IO.Path]::GetPathRoot($fullPath)
        if ([string]::IsNullOrWhiteSpace($root)) {
            return $false
        }

        $cur = $fullPath
        while (-not [string]::IsNullOrEmpty($cur)) {
            if ([System.IO.Directory]::Exists($cur) -or [System.IO.File]::Exists($cur)) {
                $attrs = [System.IO.File]::GetAttributes($cur)
                if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    return $false
                }
            }
            if ($cur.Equals($root, [System.StringComparison]::OrdinalIgnoreCase) -or
                $cur.Equals($root.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) {
                break
            }
            $parentObj = [System.IO.Directory]::GetParent($cur)
            if ($null -eq $parentObj) {
                break
            }
            $cur = $parentObj.FullName
        }
        return $true
    }
    catch {
        return $false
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

function Get-CrbRamLayoutDescriptor {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootPath,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$TempRelPath = ''
    )

    $rootFull = [System.IO.Path]::GetFullPath($RootPath)
    if ($rootFull.Length -gt 3) {
        $rootFull = $rootFull.TrimEnd('\')
    }
    if (-not $rootFull.EndsWith('\')) {
        $rootFull = $rootFull + '\'
    }

    $cleanRel = if ([string]::IsNullOrWhiteSpace($TempRelPath)) {
        ''
    }
    else {
        $TempRelPath.Trim().Replace('/', '\').Trim('\')
    }

    $baseLayoutRoot = $rootFull
    $tempTarget = [System.IO.Path]::Combine($rootFull, 'temp')
    $parentSeg = ''
    $ancestorDirs = New-Object System.Collections.Generic.List[string]

    if (-not [string]::IsNullOrEmpty($cleanRel)) {
        $tempTarget = [System.IO.Path]::Combine($rootFull, $cleanRel)
        $parentSeg = [System.IO.Path]::GetDirectoryName($cleanRel)
        if (-not [string]::IsNullOrWhiteSpace($parentSeg)) {
            $acc = $rootFull.TrimEnd('\')
            foreach ($seg in @($parentSeg.Split([char[]]@('\'), [System.StringSplitOptions]::RemoveEmptyEntries))) {
                $acc = "$acc\$seg"
                $ancestorDirs.Add($acc)
            }
            $baseLayoutRoot = $acc
        }
    }

    return [pscustomobject]@{
        RootPath        = $rootFull
        CleanTempRel    = $cleanRel
        ParentSubfolder = if ($null -eq $parentSeg) { '' } else { $parentSeg }
        RamRoot         = $baseLayoutRoot
        TempDir         = $tempTarget
        AncestorDirs    = @($ancestorDirs.ToArray())
    }
}

function Get-CrbProgramDataRootPath {
    [CmdletBinding()]
    param()

    $progData = if (-not [string]::IsNullOrWhiteSpace($env:ProgramData)) {
        $env:ProgramData
    }
    else {
        [System.Environment]::GetFolderPath('CommonApplicationData')
    }
    return [System.IO.Path]::Combine($progData, 'CachedRamBuild')
}

function Get-CrbExpectedBootHookSpec {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DriveLetter,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$TempRelPath = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$BootDir = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$ProvisionerInstallDir = ''
    )

    $upper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'

    $canonicalTempRel = if ([string]::IsNullOrWhiteSpace($TempRelPath)) {
        'temp'
    }
    else {
        $trimmed = $TempRelPath.Trim().Replace('/', '\').Trim('\')
        if ([string]::IsNullOrWhiteSpace($trimmed)) { 'temp' } else { $trimmed }
    }

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $tempRelB64 = [System.Convert]::ToBase64String($utf8NoBom.GetBytes($canonicalTempRel))

    $resolvedBootDir = if (-not [string]::IsNullOrWhiteSpace($BootDir)) {
        [System.IO.Path]::GetFullPath($BootDir).TrimEnd('\')
    }
    else {
        [System.IO.Path]::Combine((Get-CrbProgramDataRootPath), 'boot')
    }

    $resolvedProvDir = if (-not [string]::IsNullOrWhiteSpace($ProvisionerInstallDir)) {
        [System.IO.Path]::GetFullPath($ProvisionerInstallDir).TrimEnd('\')
    }
    else {
        $script:DefaultProvisionerInstallDir
    }

    $bootCmdPath = [System.IO.Path]::Combine($resolvedBootDir, "boot-${upper}.cmd")
    $provScriptPath = [System.IO.Path]::Combine($resolvedProvDir, 'Elevated-AimProvisioner.ps1')

    $line1 = '@echo off'
    $line2 = 'setlocal DisableDelayedExpansion'
    $line3 = "`"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe`" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"${provScriptPath}`" -Action InitVolumeAcl -DriveLetter ${upper} -TempRelPathB64 `"${tempRelB64}`""
    $content = $line1 + "`r`n" + $line2 + "`r`n" + $line3 + "`r`n"

    return [pscustomobject]@{
        DriveLetter           = $upper
        CanonicalTempRelPath  = $canonicalTempRel
        TempRelPathB64        = $tempRelB64
        BootDir               = $resolvedBootDir
        BootCmdPath           = $bootCmdPath
        ProvisionerScriptPath = $provScriptPath
        Content               = $content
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

function Test-AimAuthenticodeSignerNonThrowing {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [Parameter(Mandatory = $true)]
        [string]$ExpectedCommonName
    )

    if (-not [System.IO.File]::Exists($FilePath)) {
        return "Required signed binary missing: '${FilePath}'."
    }

    $sig = Get-AuthenticodeSignature -LiteralPath $FilePath -ErrorAction Stop
    if ($null -eq $sig -or $sig.Status -ne [System.Management.Automation.SignatureStatus]::Valid) {
        $statusStr = if ($null -ne $sig) { [string]$sig.Status } else { 'Null' }
        return "Authenticode signature verification failed for '${FilePath}' (Status=${statusStr})."
    }
    if ($null -eq $sig.SignerCertificate -or [string]::IsNullOrWhiteSpace($sig.SignerCertificate.Subject)) {
        return "Authenticode signature for '${FilePath}' is missing SignerCertificate Subject."
    }

    $escapedCn = [regex]::Escape($ExpectedCommonName)
    $subject = [string]$sig.SignerCertificate.Subject
    if ($subject -notmatch "(?i)(?:^|,\s*)CN=`"?${escapedCn}`"?(?:,|$)") {
        return "Authenticode signer mismatch for '${FilePath}': expected CN='${ExpectedCommonName}', got '${subject}'."
    }

    return $null
}

function Test-AimAuthenticodeSubject {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [Parameter(Mandatory = $true)]
        [string]$ExpectedCommonName
    )

    $errMsg = Test-AimAuthenticodeSignerNonThrowing -FilePath $FilePath -ExpectedCommonName $ExpectedCommonName
    if ($null -ne $errMsg) {
        throw $errMsg
    }
}

function Get-CanonicalAimManifestSha256 {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Collections.IDictionary]$Files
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

function Get-AimChangedFiles {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [System.Collections.IDictionary]$RecordedFiles = @{},

        [Parameter(Mandatory = $false)]
        [System.Collections.IDictionary]$ActualFiles = @{}
    )

    $allKeysSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    if ($null -ne $RecordedFiles) {
        foreach ($k in $RecordedFiles.Keys) { [void]$allKeysSet.Add(([string]$k).ToLowerInvariant()) }
    }
    if ($null -ne $ActualFiles) {
        foreach ($k in $ActualFiles.Keys) { [void]$allKeysSet.Add(([string]$k).ToLowerInvariant()) }
    }

    $recNorm = @{}
    if ($null -ne $RecordedFiles) {
        foreach ($k in $RecordedFiles.Keys) {
            $recNorm[([string]$k).ToLowerInvariant()] = ([string]$RecordedFiles[$k]).Trim().ToUpperInvariant()
        }
    }
    $actNorm = @{}
    if ($null -ne $ActualFiles) {
        foreach ($k in $ActualFiles.Keys) {
            $actNorm[([string]$k).ToLowerInvariant()] = ([string]$ActualFiles[$k]).Trim().ToUpperInvariant()
        }
    }

    $sortedKeys = [string[]]@($allKeysSet)
    [System.Array]::Sort($sortedKeys, [System.StringComparer]::Ordinal)

    $changes = New-Object System.Collections.Generic.List[pscustomobject]
    foreach ($name in $sortedKeys) {
        $hasRec = $recNorm.ContainsKey($name)
        $hasAct = $actNorm.ContainsKey($name)
        $recSha = if ($hasRec) { $recNorm[$name] } else { $null }
        $actSha = if ($hasAct) { $actNorm[$name] } else { $null }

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

function Test-AdminOnlyDirectoryAcl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $false)]
        [switch]$RequireDirectProtection
    )

    if ([string]::IsNullOrWhiteSpace($Path) -or (-not [System.IO.Directory]::Exists($Path))) {
        return $false
    }

    if (-not (Test-PathHierarchyNoReparsePoint -Path $Path)) {
        return $false
    }

    $allowedAdminSids = @('S-1-5-32-544', 'S-1-5-18')
    # Reject any Allow ACE granting write, create, delete, modify, change-ACL, or take-ownership to any non-admin SID
    $dangerousMask = [int64](0x2L -bor 0x4L -bor 0x10L -bor 0x40L -bor 0x100L -bor 0x10000L -bor 0x40000L -bor 0x80000L -bor 0x10000000L -bor 0x40000000L)

    $testSingleDir = {
        param([string]$DirPath, [ref]$OutIsProtected)
        if (-not [System.IO.Directory]::Exists($DirPath)) {
            return $false
        }
        $attrs = [System.IO.File]::GetAttributes($DirPath)
        if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            return $false
        }
        $acl = [System.IO.Directory]::GetAccessControl(
            $DirPath,
            ([System.Security.AccessControl.AccessControlSections]::Owner -bor [System.Security.AccessControl.AccessControlSections]::Access)
        )
        if ($null -eq $acl) {
            return $false
        }
        $ownerSid = $acl.GetOwner([System.Security.Principal.SecurityIdentifier])
        if ($null -eq $ownerSid -or ($allowedAdminSids -notcontains $ownerSid.Value)) {
            return $false
        }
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
            $rightsMask = ([int64][int]$rule.FileSystemRights) -band 0xFFFFFFFFL
            if (($rightsMask -band $dangerousMask) -ne 0) {
                return $false
            }
        }
        $OutIsProtected.Value = [bool]$acl.AreAccessRulesProtected
        return $true
    }

    try {
        $fullPath = [System.IO.Path]::GetFullPath($Path)
        if ($fullPath.Length -gt 3) {
            $fullPath = $fullPath.TrimEnd('\')
        }
        $root = [System.IO.Path]::GetPathRoot($fullPath)

        $isProtected = $false
        if (-not (& $testSingleDir $fullPath ([ref]$isProtected))) {
            return $false
        }
        if ($isProtected) {
            return $true
        }
        if ($RequireDirectProtection) {
            return $false
        }

        # Walk up ancestors until finding one with AreAccessRulesProtected -eq $true
        # while ensuring every ancestor along the chain also passes admin-only owner/ACE checks.
        $cur = $fullPath
        while ($true) {
            if ($cur.Equals($root, [System.StringComparison]::OrdinalIgnoreCase) -or
                $cur.Equals($root.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) {
                break
            }
            $parentObj = [System.IO.Directory]::GetParent($cur)
            if ($null -eq $parentObj) {
                break
            }
            $cur = $parentObj.FullName
            $parentProtected = $false
            if (-not (& $testSingleDir $cur ([ref]$parentProtected))) {
                return $false
            }
            if ($parentProtected) {
                return $true
            }
        }

        return $false
    }
    catch {
        return $false
    }
}
