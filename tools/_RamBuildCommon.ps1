#Requires -Version 5.1
Set-StrictMode -Version Latest

$script:CrbProjectsMutexName = "Local\Crb-ProjectsJson"
$script:CrbConfigMutexName = "Local\Crb-ConfigJson"
$script:ManualBuildReadmeName = "!! Manual Build Readme !!.md"
$script:ManualBuildReadmeExcludePattern = "/!! Manual Build Readme !!.md"

# ==============================================================================
# Internal Helpers (StrictMode-Safe JSON, Path & Git Invocation)
# ==============================================================================

function Get-CrbJsonPropertyValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [object]$Object,

        [Parameter(Mandatory = $true)]
        [string]$Name,

        [Parameter(Mandatory = $false)]
        [object]$Default = $null
    )

    if ($null -eq $Object) {
        return $Default
    }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) {
            return $Object[$Name]
        }
        return $Default
    }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -ne $prop) {
        return $prop.Value
    }
    return $Default
}

function Format-CrbNativeArgument {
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

function Format-CrbNativeArguments {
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
        $quoted.Add((Format-CrbNativeArgument -Argument $safeArg))
    }
    return ($quoted.ToArray() -join ' ')
}

function Invoke-CrbGit {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RepoPath,

        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$GitArgs,

        [Parameter(Mandatory = $false)]
        [switch]$AllowFailure
    )

    $gitExe = Get-GitCommandPath
    if ([string]::IsNullOrWhiteSpace($gitExe)) {
        if ($AllowFailure) {
            return [pscustomobject]@{
                ExitCode = -1
                Lines    = @()
                Text     = ""
            }
        }
        throw "Git executable was not found on PATH."
    }

    $safeGitArgs = if ($null -eq $GitArgs) { @() } else { @($GitArgs) }
    $fullArgs = @("-c", "core.quotepath=false", "-C", $RepoPath) + $safeGitArgs
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $gitExe
    $psi.Arguments = Format-CrbNativeArguments -Arguments $fullArgs
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $utf8NoBom
    $psi.StandardErrorEncoding = $utf8NoBom

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi

    $stdOut = ""
    $stdErr = ""
    $exitCode = -1
    try {
        if (-not $proc.Start()) {
            throw "Failed to start git executable '$gitExe'."
        }
        try {
            $proc.StandardInput.Close()
        }
        catch {}

        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        $proc.WaitForExit()

        $stdOut = $stdoutTask.GetAwaiter().GetResult()
        $stdErr = $stderrTask.GetAwaiter().GetResult()
        $exitCode = [int]$proc.ExitCode
    }
    finally {
        $proc.Dispose()
    }

    $outList = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrEmpty($stdOut)) {
        $srOut = New-Object System.IO.StringReader($stdOut)
        try {
            while ($null -ne ($ln = $srOut.ReadLine())) {
                $outList.Add($ln)
            }
        }
        finally {
            $srOut.Dispose()
        }
    }
    $outLines = @($outList.ToArray())
    $outText = ($outLines -join [Environment]::NewLine).Trim()

    $errList = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrEmpty($stdErr)) {
        $srErr = New-Object System.IO.StringReader($stdErr)
        try {
            while ($null -ne ($ln = $srErr.ReadLine())) {
                $errList.Add($ln)
            }
        }
        finally {
            $srErr.Dispose()
        }
    }
    $errLines = @($errList.ToArray())
    $errText = ($errLines -join [Environment]::NewLine).Trim()

    $lines = $outLines
    $text = $outText
    if ([string]::IsNullOrWhiteSpace($outText) -and (-not [string]::IsNullOrWhiteSpace($errText))) {
        $lines = $errLines
        $text = $errText
    }

    if ((-not $AllowFailure) -and ($exitCode -ne 0)) {
        $detail = $text
        if ((-not [string]::IsNullOrWhiteSpace($outText)) -and (-not [string]::IsNullOrWhiteSpace($errText))) {
            $detail = "$outText$([Environment]::NewLine)$errText"
        }
        throw "git command failed (exit $exitCode): $gitExe $($fullArgs -join ' ')`n$detail"
    }

    return [pscustomobject]@{
        ExitCode = $exitCode
        Lines    = $lines
        Text     = $text
    }
}

# ==============================================================================
# Path Normalization & Independent DATA_DIR Isolation
# ==============================================================================

function Join-CrbPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$BasePath,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$ChildPath = ""
    )

    if ([string]::IsNullOrWhiteSpace($BasePath)) {
        throw "BasePath cannot be empty or whitespace."
    }

    $b = $BasePath -replace '/', '\'
    if ($b -match '^([A-Za-z]):$') {
        $b = $Matches[1] + ':\'
    }

    if ($null -eq $ChildPath -or $ChildPath -eq "") {
        return $b
    }

    $c = ($ChildPath -replace '/', '\').TrimStart('\')
    if ($c -eq "") {
        return $b
    }

    return [System.IO.Path]::Combine($b, $c)
}

function Resolve-NormalizedPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if ([string]::IsNullOrWhiteSpace($Path)) {
        throw "Path cannot be empty or whitespace."
    }

    $trimmed = $Path.Trim()
    if (-not [System.IO.Path]::IsPathRooted($trimmed)) {
        $loc = Get-Location
        if (($null -ne $loc) -and ($null -ne $loc.Provider) -and ($loc.Provider.Name -eq "FileSystem")) {
            $fsPwd = if (-not [string]::IsNullOrWhiteSpace($loc.ProviderPath)) { $loc.ProviderPath } else { $loc.Path }
            if (-not [string]::IsNullOrWhiteSpace($fsPwd)) {
                $trimmed = [System.IO.Path]::Combine($fsPwd, $trimmed)
            }
        }
    }

    $full = [System.IO.Path]::GetFullPath($trimmed)
    $root = [System.IO.Path]::GetPathRoot($full)
    if (-not [string]::IsNullOrWhiteSpace($root)) {
        $fullTrim = $full.TrimEnd('\', '/')
        $rootTrim = $root.TrimEnd('\', '/')
        if ($fullTrim.Equals($rootTrim, [System.StringComparison]::OrdinalIgnoreCase)) {
            if ($root -match '^[A-Za-z]:\\?$') {
                return ($root.Substring(0, 1).ToUpperInvariant() + ":\")
            }
            return $root
        }
    }
    return $full.TrimEnd('\', '/')
}

function Resolve-CrbCallerPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Path = "",

        [Parameter(Mandatory = $false)]
        [bool]$ExplicitlyBound = $false,

        [Parameter(Mandatory = $false)]
        [string]$ParameterName = "ProjectPath"
    )

    if ($ExplicitlyBound -and [string]::IsNullOrWhiteSpace($Path)) {
        throw "-$ParameterName cannot be empty or whitespace."
    }

    if ([string]::IsNullOrWhiteSpace($Path)) {
        $loc = Get-Location
        if (($null -eq $loc) -or ($null -eq $loc.Provider) -or ($loc.Provider.Name -ne "FileSystem")) {
            $locDesc = if ($null -ne $loc) { $loc.Path } else { "<unknown>" }
            $provDesc = if (($null -ne $loc) -and ($null -ne $loc.Provider)) { $loc.Provider.Name } else { "<unknown>" }
            throw "Current location '$locDesc' (provider '$provDesc') is not a FileSystem directory. Pass -$ParameterName explicitly or change to a FileSystem directory."
        }
        $fsPwd = if (-not [string]::IsNullOrWhiteSpace($loc.ProviderPath)) { $loc.ProviderPath } else { $loc.Path }
        return (Resolve-NormalizedPath -Path $fsPwd)
    }

    $trimmed = $Path.Trim()
    if ($trimmed -match '^(?:[A-Za-z]:[\\/]|\\\\)') {
        return (Resolve-NormalizedPath -Path $trimmed)
    }

    if ($trimmed -match '^[A-Za-z0-9_.-]+:') {
        $prov = $null
        $drive = $null
        $resolvedPs = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($trimmed, [ref]$prov, [ref]$drive)
        if (($null -eq $prov) -or ($prov.Name -ne "FileSystem")) {
            $provName = if ($null -ne $prov) { $prov.Name } else { "<unknown>" }
            throw "-$ParameterName '$trimmed' resolves to non-FileSystem provider '$provName'."
        }
        return (Resolve-NormalizedPath -Path $resolvedPs)
    }

    $loc = Get-Location
    if (($null -eq $loc) -or ($null -eq $loc.Provider) -or ($loc.Provider.Name -ne "FileSystem")) {
        $locDesc = if ($null -ne $loc) { $loc.Path } else { "<unknown>" }
        $provDesc = if (($null -ne $loc) -and ($null -ne $loc.Provider)) { $loc.Provider.Name } else { "<unknown>" }
        throw "Cannot resolve relative -$ParameterName '$trimmed' from non-FileSystem location '$locDesc' (provider '$provDesc'). Pass a full FileSystem path or change to a FileSystem directory."
    }
    $fsPwd = if (-not [string]::IsNullOrWhiteSpace($loc.ProviderPath)) { $loc.ProviderPath } else { $loc.Path }
    $combined = if ($trimmed.StartsWith("\") -or $trimmed.StartsWith("/")) {
        $root = [System.IO.Path]::GetPathRoot($fsPwd)
        [System.IO.Path]::Combine($root, $trimmed.TrimStart('\', '/'))
    }
    else {
        [System.IO.Path]::Combine($fsPwd, $trimmed)
    }
    return (Resolve-NormalizedPath -Path $combined)
}

function Test-IsSubPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ParentPath,

        [Parameter(Mandatory = $true)]
        [string]$ChildPath
    )

    $normParent = Resolve-NormalizedPath -Path $ParentPath
    $normChild = Resolve-NormalizedPath -Path $ChildPath

    if ($normChild.Equals($normParent, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $true
    }

    $prefix = $normParent.TrimEnd('\') + "\"
    return $normChild.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)
}

function Get-CrbAppDataDir {
    [CmdletBinding()]
    param()

    # Dynamic evaluation on every call; NEVER reads ANTIGRAVITY_EXECUTABLE_DATA_DIR.
    $appDataEnv = [Environment]::GetEnvironmentVariable("ANTIGRAVITY_APP_DATA_DIR")
    if (-not [string]::IsNullOrWhiteSpace($appDataEnv)) {
        return Resolve-NormalizedPath -Path $appDataEnv
    }

    $geminiDir = Join-CrbPath $HOME ".gemini"
    return (Join-CrbPath $geminiDir "antigravity")
}

function Get-CrbDataDir {
    [CmdletBinding()]
    param()

    # Priority: CACHED_RAM_BUILD_DATA_DIR -> ANTIGRAVITY_APP_DATA_DIR -> $HOME\.gemini\antigravity
    # NEVER reads ANTIGRAVITY_EXECUTABLE_DATA_DIR to prevent sibling sidecar env leakage.
    $overrideDir = [Environment]::GetEnvironmentVariable("CACHED_RAM_BUILD_DATA_DIR")
    if (-not [string]::IsNullOrWhiteSpace($overrideDir)) {
        return Resolve-NormalizedPath -Path $overrideDir
    }

    $appDataDir = Get-CrbAppDataDir
    $sidecarData = Join-CrbPath $appDataDir "sidecar_data"
    $pluginDir = Join-CrbPath $sidecarData "cached-ram-build"
    $managerDir = Join-CrbPath $pluginDir "manager"
    return (Join-CrbPath $managerDir "data")
}

Set-Alias -Name Get-CachedRamBuildDataDir -Value Get-CrbDataDir

function Get-CrbConfigPath {
    [CmdletBinding()]
    param()

    return (Join-CrbPath (Get-CrbDataDir) "config.json")
}

function Get-CrbProjectsPath {
    [CmdletBinding()]
    param()

    return (Join-CrbPath (Get-CrbDataDir) "projects.json")
}

function Get-CrbRuntimePath {
    [CmdletBinding()]
    param()

    return (Join-CrbPath (Get-CrbDataDir) "runtime.json")
}

# ==============================================================================
# Atomic File I/O, Named Mutex & Persistent Stores (config.json / projects.json)
# ==============================================================================

function Write-TextFileAtomicUtf8NoBom {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Content
    )

    $fullPath = [System.IO.Path]::GetFullPath($Path)
    $parentDir = [System.IO.Path]::GetDirectoryName($fullPath)
    if (-not [string]::IsNullOrWhiteSpace($parentDir) -and (-not [System.IO.Directory]::Exists($parentDir))) {
        [System.IO.Directory]::CreateDirectory($parentDir) | Out-Null
    }

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $tmpPath = "$fullPath.tmp.$PID.$([Guid]::NewGuid().ToString('N'))"

    try {
        [System.IO.File]::WriteAllText($tmpPath, $Content, $utf8NoBom)

        $maxAttempts = 8
        $lastErr = $null
        for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
            try {
                if ([System.IO.File]::Exists($fullPath)) {
                    [System.IO.File]::Replace($tmpPath, $fullPath, [NullString]::Value)
                }
                else {
                    [System.IO.File]::Move($tmpPath, $fullPath)
                }
                $lastErr = $null
                break
            }
            catch {
                $lastErr = $_
                if ($attempt -lt $maxAttempts) {
                    Start-Sleep -Milliseconds (25 * $attempt)
                }
            }
        }

        if ($null -ne $lastErr) {
            throw $lastErr
        }
    }
    finally {
        if ([System.IO.File]::Exists($tmpPath)) {
            try {
                [System.IO.File]::Delete($tmpPath)
            }
            catch {}
        }
    }
}

function Invoke-WithCrbMutex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$MutexName = $script:CrbProjectsMutexName,

        [Parameter(Mandatory = $false)]
        [int]$TimeoutMs = 15000,

        [Parameter(Mandatory = $true)]
        [scriptblock]$ScriptBlock
    )

    $mutex = $null
    $acquired = $false
    try {
        $mutex = New-Object System.Threading.Mutex($false, $MutexName)
        try {
            $acquired = $mutex.WaitOne($TimeoutMs)
        }
        catch [System.Threading.AbandonedMutexException] {
            $acquired = $true
        }

        if (-not $acquired) {
            throw "Timed out after $TimeoutMs ms waiting for mutex '$MutexName'."
        }

        return (& $ScriptBlock)
    }
    finally {
        if ($acquired -and ($null -ne $mutex)) {
            try {
                $mutex.ReleaseMutex()
            }
            catch {}
        }
        if ($null -ne $mutex) {
            try {
                $mutex.Dispose()
            }
            catch {}
        }
    }
}

function Get-DefaultCrbConfig {
    [CmdletBinding()]
    param()

    return [ordered]@{
        schemaVersion = 1
        state         = "dormant"
        ownershipMode = "managed"
        pendingJob    = $null
        volume        = [ordered]@{
            driveLetter       = $null
            sizeGB            = 4
            dynamic           = $true
            blockSizeExp      = 17
            fileSystem        = "NTFS"
            label             = "RAMBUILD"
            defenderExclusion = $true
            aimVersion        = $null
        }
        build         = [ordered]@{
            rootSubfolder         = ""
            ccacheEnabled         = $true
            ccacheMaxSizeMB       = 2048
            ccachePath            = ""
            vmWarmupEnabled       = $true
            vmWarmupTriggerMB     = 1024
            vmWarmupTargetMB      = 2048
            lowSpaceWarnMB        = 1024
            generateManualReadme  = $true
            extraDefaultBuildDirs = [string[]]@()
        }
    }
}

function ConvertTo-NormalizedCrbConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$RawConfig
    )

    $defaults = Get-DefaultCrbConfig
    $merged = [ordered]@{}

    $merged["schemaVersion"] = 1
    $stateVal = Get-CrbJsonPropertyValue $RawConfig "state" $defaults.state
    $merged["state"] = if ([string]::IsNullOrWhiteSpace([string]$stateVal)) { $defaults.state } else { [string]$stateVal }

    $ownerVal = Get-CrbJsonPropertyValue $RawConfig "ownershipMode" $defaults.ownershipMode
    $merged["ownershipMode"] = if ([string]::IsNullOrWhiteSpace([string]$ownerVal)) { $defaults.ownershipMode } else { [string]$ownerVal }

    $rawPending = Get-CrbJsonPropertyValue $RawConfig "pendingJob" $null
    if ($null -ne $rawPending) {
        $merged["pendingJob"] = [ordered]@{
            requestId         = Get-CrbJsonPropertyValue $rawPending "requestId" $null
            action            = Get-CrbJsonPropertyValue $rawPending "action" $null
            startedAt         = Get-CrbJsonPropertyValue $rawPending "startedAt" $null
            targetDriveLetter = Get-CrbJsonPropertyValue $rawPending "targetDriveLetter" $null
        }
    }
    else {
        $merged["pendingJob"] = $null
    }

    $rawVol = Get-CrbJsonPropertyValue $RawConfig "volume" $null
    $vol = [ordered]@{}
    foreach ($k in $defaults.volume.Keys) {
        $v = Get-CrbJsonPropertyValue $rawVol $k $defaults.volume[$k]
        if ($null -eq $v -and ($k -in @("sizeGB", "dynamic", "blockSizeExp", "fileSystem", "label", "defenderExclusion"))) {
            $v = $defaults.volume[$k]
        }
        $vol[$k] = $v
    }
    $merged["volume"] = $vol

    $rawBuild = Get-CrbJsonPropertyValue $RawConfig "build" $null
    $bld = [ordered]@{}
    foreach ($k in $defaults.build.Keys) {
        if ($k -eq "extraDefaultBuildDirs") {
            $rawExtras = Get-CrbJsonPropertyValue $rawBuild $k @()
            $arr = @(
                foreach ($item in @($rawExtras)) {
                    if ($null -ne $item -and (-not [string]::IsNullOrWhiteSpace([string]$item))) {
                        [string]$item
                    }
                }
            )
            $bld[$k] = [string[]]$arr
        }
        else {
            $v = Get-CrbJsonPropertyValue $rawBuild $k $defaults.build[$k]
            if ($null -eq $v) {
                $v = $defaults.build[$k]
            }
            $bld[$k] = $v
        }
    }
    $merged["build"] = $bld

    return $merged
}

function Read-CrbConfig {
    [CmdletBinding()]
    param()

    $configPath = Get-CrbConfigPath
    if (-not [System.IO.File]::Exists($configPath)) {
        return Get-DefaultCrbConfig
    }

    $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
    $rawText = [System.IO.File]::ReadAllText($configPath, $utf8Strict)
    if ([string]::IsNullOrWhiteSpace($rawText)) {
        throw "Configuration file '$configPath' is empty."
    }

    try {
        $parsed = $rawText | ConvertFrom-Json
    }
    catch {
        throw "Failed to parse configuration file '$configPath': $($_.Exception.Message)"
    }

    if ($null -eq $parsed) {
        throw "Configuration file '$configPath' parsed to null."
    }

    return (ConvertTo-NormalizedCrbConfig -RawConfig $parsed)
}

function Write-CrbConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$Config
    )

    $normalized = ConvertTo-NormalizedCrbConfig -RawConfig $Config
    $configPath = Get-CrbConfigPath
    Invoke-WithCrbMutex -MutexName $script:CrbConfigMutexName -ScriptBlock {
        $json = $normalized | ConvertTo-Json -Depth 10
        Write-TextFileAtomicUtf8NoBom -Path $configPath -Content ($json + "`n")
    } | Out-Null

    return $normalized
}

function Read-CrbProjectsUnlocked {
    [CmdletBinding()]
    param()

    $projectsPath = Get-CrbProjectsPath
    $empty = [ordered]@{
        schemaVersion = 1
        projects      = [ordered]@{}
    }

    if (-not [System.IO.File]::Exists($projectsPath)) {
        return $empty
    }

    $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
    $rawText = [System.IO.File]::ReadAllText($projectsPath, $utf8Strict)
    if ([string]::IsNullOrWhiteSpace($rawText)) {
        return $empty
    }

    $parsed = $rawText | ConvertFrom-Json
    if ($null -eq $parsed) {
        return $empty
    }

    $resultProjects = [ordered]@{}
    $rawProjects = Get-CrbJsonPropertyValue $parsed "projects" $null
    if ($null -ne $rawProjects) {
        if ($rawProjects -is [System.Collections.IDictionary]) {
            foreach ($key in $rawProjects.Keys) {
                $resultProjects[[string]$key] = $rawProjects[$key]
            }
        }
        elseif ($rawProjects -is [System.Array]) {
            foreach ($item in $rawProjects) {
                $pk = Get-CrbJsonPropertyValue $item "projectKey" $null
                if (-not [string]::IsNullOrWhiteSpace([string]$pk)) {
                    $resultProjects[[string]$pk] = $item
                }
            }
        }
        else {
            foreach ($prop in $rawProjects.PSObject.Properties) {
                $resultProjects[$prop.Name] = $prop.Value
            }
        }
    }

    return [ordered]@{
        schemaVersion = 1
        projects      = $resultProjects
    }
}

function Read-CrbProjects {
    [CmdletBinding()]
    param()

    return Invoke-WithCrbMutex -MutexName $script:CrbProjectsMutexName -ScriptBlock {
        return (Read-CrbProjectsUnlocked)
    }
}

function Get-CrbProjectEntry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectKey
    )

    return Invoke-WithCrbMutex -MutexName $script:CrbProjectsMutexName -ScriptBlock {
        $store = Read-CrbProjectsUnlocked
        if ($store.projects.Contains($ProjectKey)) {
            return $store.projects[$ProjectKey]
        }
        return $null
    }
}

function Upsert-CrbProjectEntry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$ProjectContext,

        [Parameter(Mandatory = $true)]
        [string]$RamRoot,

        [Parameter(Mandatory = $false)]
        [string[]]$JunctionedDirs = @(),

        [Parameter(Mandatory = $false)]
        [string]$Stack = ""
    )

    $normRam = Normalize-RamDiskRoot -RamDiskRoot $RamRoot
    $cleanDirs = [string[]]@(
        foreach ($d in @($JunctionedDirs)) {
            if (-not [string]::IsNullOrWhiteSpace([string]$d)) {
                [string]$d
            }
        }
    )

    return Invoke-WithCrbMutex -MutexName $script:CrbProjectsMutexName -ScriptBlock {
        $store = Read-CrbProjectsUnlocked
        $projects = $store.projects
        $key = [string]$ProjectContext.ProjectKey

        $histRoots = New-Object System.Collections.Generic.List[string]
        $seenRoots = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        [void]$seenRoots.Add($normRam)

        if ($projects.Contains($key)) {
            $existing = $projects[$key]
            $prevRam = Get-CrbJsonPropertyValue $existing "ramRoot" $null
            if (-not [string]::IsNullOrWhiteSpace([string]$prevRam)) {
                try {
                    $prevNorm = Normalize-RamDiskRoot -RamDiskRoot ([string]$prevRam)
                    if ($seenRoots.Add($prevNorm)) {
                        $histRoots.Add($prevNorm)
                    }
                }
                catch {}
            }
            $prevHist = Get-CrbJsonPropertyValue $existing "historicalRamRoots" @()
            foreach ($hr in @($prevHist)) {
                if (-not [string]::IsNullOrWhiteSpace([string]$hr)) {
                    try {
                        $hrNorm = Normalize-RamDiskRoot -RamDiskRoot ([string]$hr)
                        if ($seenRoots.Add($hrNorm)) {
                            $histRoots.Add($hrNorm)
                        }
                    }
                    catch {}
                }
            }
            if ([string]::IsNullOrWhiteSpace($Stack)) {
                $prevStack = Get-CrbJsonPropertyValue $existing "stack" ""
                if (-not [string]::IsNullOrWhiteSpace([string]$prevStack)) {
                    $Stack = [string]$prevStack
                }
            }
        }

        $entry = [ordered]@{
            projectKey         = $key
            kind               = [string]$ProjectContext.Kind
            name               = [string]$ProjectContext.Name
            worktreeId         = $ProjectContext.WorktreeId
            sourcePath         = [string]$ProjectContext.ProjectRoot
            ramRoot            = $normRam
            historicalRamRoots = [string[]]$histRoots.ToArray()
            junctionedDirs     = [string[]]$cleanDirs
            stack              = if ([string]::IsNullOrWhiteSpace($Stack)) { "Generic" } else { $Stack }
            lastSeenAt         = [DateTime]::UtcNow.ToString("o", [System.Globalization.CultureInfo]::InvariantCulture)
        }

        $projects[$key] = $entry
        $projectsPath = Get-CrbProjectsPath
        $json = $store | ConvertTo-Json -Depth 10
        Write-TextFileAtomicUtf8NoBom -Path $projectsPath -Content ($json + "`n")
        return $entry
    }
}

function Remove-CrbProjectEntry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectKey
    )

    return Invoke-WithCrbMutex -MutexName $script:CrbProjectsMutexName -ScriptBlock {
        $store = Read-CrbProjectsUnlocked
        if (-not $store.projects.Contains($ProjectKey)) {
            return $false
        }
        $store.projects.Remove($ProjectKey)
        $projectsPath = Get-CrbProjectsPath
        $json = $store | ConvertTo-Json -Depth 10
        Write-TextFileAtomicUtf8NoBom -Path $projectsPath -Content ($json + "`n")
        return $true
    }
}

# ==============================================================================
# RAMDisk Root Resolution, Subfolder Validation & Base Layout
# ==============================================================================

function Resolve-SafeRootSubfolder {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$RootSubfolder = ""
    )

    if ($null -eq $RootSubfolder -or $RootSubfolder -eq "") {
        return ""
    }

    if ($RootSubfolder -match '\s') {
        throw "Invalid rootSubfolder '$RootSubfolder': whitespace is not allowed."
    }

    $norm = ($RootSubfolder -replace '/', '\').Trim('\')
    if ($norm -eq "") {
        throw "Invalid rootSubfolder '$RootSubfolder': cannot consist solely of path separators."
    }

    $segments = $norm.Split('\')
    foreach ($seg in $segments) {
        if ($seg -eq "") {
            throw "Invalid rootSubfolder '$RootSubfolder': empty path segments are not allowed."
        }
        if ($seg -eq "." -or $seg -eq "..") {
            throw "Invalid rootSubfolder '$RootSubfolder': '.' and '..' segments are not allowed."
        }
        if ($seg -match '[\x00-\x1F]') {
            throw "Invalid rootSubfolder '$RootSubfolder': control characters are not allowed."
        }
        if ($seg -match '[<>:"|?*]') {
            throw "Invalid rootSubfolder '$RootSubfolder': invalid Windows filename characters are not allowed."
        }
        if ($seg.EndsWith(".")) {
            throw "Invalid rootSubfolder '$RootSubfolder': trailing '.' in segment '$seg' is not allowed."
        }
        $baseName = ($seg.Split('.', 2))[0]
        if ($baseName -imatch '^(con|prn|aux|nul|com[1-9]|lpt[1-9])$') {
            throw "Invalid rootSubfolder '$RootSubfolder': Windows reserved device name '$seg' is not allowed."
        }
    }

    return ($segments -join '\')
}

function Normalize-RamDiskRoot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot
    )

    if ([string]::IsNullOrWhiteSpace($RamDiskRoot)) {
        throw "RamDiskRoot cannot be empty. Configure a RAMDisk or pass -RamDiskRoot explicitly."
    }

    $trimmed = $RamDiskRoot.Trim()
    if ($trimmed -match '^([A-Za-z]):\\?$') {
        return ($Matches[1].ToUpperInvariant() + ":\")
    }

    $full = [System.IO.Path]::GetFullPath($trimmed)
    $root = [System.IO.Path]::GetPathRoot($full)
    if (-not [string]::IsNullOrWhiteSpace($root)) {
        if ($full.TrimEnd('\', '/').Equals($root.TrimEnd('\', '/'), [System.StringComparison]::OrdinalIgnoreCase)) {
            if ($root -match '^([A-Za-z]):\\?$') {
                return ($Matches[1].ToUpperInvariant() + ":\")
            }
            return $root
        }
    }
    return $full.TrimEnd('\', '/')
}

function Resolve-ActiveRamConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$RamDiskRoot = ""
    )

    $cfg = Read-CrbConfig
    $bld = $cfg.build
    $vol = $cfg.volume

    if (-not [string]::IsNullOrWhiteSpace($RamDiskRoot)) {
        $normRam = Normalize-RamDiskRoot -RamDiskRoot $RamDiskRoot
        $driveRoot = [System.IO.Path]::GetPathRoot($normRam)
        $isMounted = [System.IO.Directory]::Exists($normRam)
        $isWritable = if ($isMounted) { Test-RamDiskAvailable -RamDiskRoot $normRam -CheckWritable $true } else { $false }
        $blockingReason = if (-not $isMounted) {
            "RAMDisk root '$normRam' does not exist or is not mounted."
        }
        elseif (-not $isWritable) {
            "RAMDisk root '$normRam' is not writable."
        }
        else {
            $null
        }

        return [pscustomobject]@{
            Config                = $cfg
            State                 = $cfg.state
            OwnershipMode         = $cfg.ownershipMode
            PendingJob            = $cfg.pendingJob
            IsOverride            = $true
            IsDormant             = $false
            IsActive              = ($null -eq $blockingReason)
            IsMounted             = $isMounted
            IsWritable            = $isWritable
            BlockingReason        = $blockingReason
            RamRoot               = $normRam
            DriveRoot             = $driveRoot
            CcacheEnabled         = [bool]$bld.ccacheEnabled
            CcacheMaxSizeMB       = [int]$bld.ccacheMaxSizeMB
            CcachePath            = [string]$bld.ccachePath
            LowSpaceWarnMB        = [int]$bld.lowSpaceWarnMB
            VmWarmupEnabled       = [bool]$bld.vmWarmupEnabled
            VmWarmupTriggerMB     = [int]$bld.vmWarmupTriggerMB
            VmWarmupTargetMB      = [int]$bld.vmWarmupTargetMB
            GenerateManualReadme  = [bool]$bld.generateManualReadme
            ExtraDefaultBuildDirs = [string[]]@($bld.extraDefaultBuildDirs)
        }
    }

    $state = [string]$cfg.state
    $pending = $cfg.pendingJob
    $isDormant = $false
    $isActive = $false
    $isMounted = $false
    $isWritable = $false
    $blockingReason = $null
    $ramRoot = $null
    $driveRoot = $null

    if ($null -ne $pending) {
        $actionName = Get-CrbJsonPropertyValue $pending "action" "unknown"
        $blockingReason = "RAMDisk job '$actionName' is currently in progress."
    }
    elseif ($state -eq "dormant") {
        $isDormant = $true
    }
    elseif ($state -in @("reboot_required", "provisioning", "rebuilding", "unmounted")) {
        $blockingReason = "RAMDisk state is '$state'."
    }
    elseif ($state -eq "active") {
        $letter = [string]$vol.driveLetter
        if ([string]::IsNullOrWhiteSpace($letter) -or ($letter -notmatch '^[A-Za-z]$') -or ($letter.ToUpperInvariant() -eq "C")) {
            $blockingReason = "Configured RAMDisk driveLetter '$letter' is invalid."
        }
        else {
            $driveUpper = $letter.ToUpperInvariant()
            $driveRoot = "${driveUpper}:\"
            try {
                $sub = Resolve-SafeRootSubfolder -RootSubfolder ([string]$bld.rootSubfolder)
                $ramRoot = if ([string]::IsNullOrEmpty($sub)) { $driveRoot } else { Join-CrbPath $driveRoot $sub }
                $isMounted = [System.IO.Directory]::Exists($driveRoot)
                if (-not $isMounted) {
                    $blockingReason = "Configured RAMDisk '$driveRoot' is not mounted."
                }
                else {
                    $probeTarget = if ([System.IO.Directory]::Exists($ramRoot)) { $ramRoot } else { $driveRoot }
                    $isWritable = Test-RamDiskAvailable -RamDiskRoot $probeTarget -CheckWritable $true
                    if (-not $isWritable) {
                        $blockingReason = "Configured RAMDisk '$ramRoot' is not writable."
                    }
                    else {
                        $isActive = $true
                    }
                }
            }
            catch {
                $blockingReason = "Configured rootSubfolder is invalid: $($_.Exception.Message)"
            }
        }
    }
    else {
        $blockingReason = "Unknown RAMDisk state '$state'."
    }

    return [pscustomobject]@{
        Config                = $cfg
        State                 = $state
        OwnershipMode         = $cfg.ownershipMode
        PendingJob            = $pending
        IsOverride            = $false
        IsDormant             = $isDormant
        IsActive              = $isActive
        IsMounted             = $isMounted
        IsWritable            = $isWritable
        BlockingReason        = $blockingReason
        RamRoot               = $ramRoot
        DriveRoot             = $driveRoot
        CcacheEnabled         = [bool]$bld.ccacheEnabled
        CcacheMaxSizeMB       = [int]$bld.ccacheMaxSizeMB
        CcachePath            = [string]$bld.ccachePath
        LowSpaceWarnMB        = [int]$bld.lowSpaceWarnMB
        VmWarmupEnabled       = [bool]$bld.vmWarmupEnabled
        VmWarmupTriggerMB     = [int]$bld.vmWarmupTriggerMB
        VmWarmupTargetMB      = [int]$bld.vmWarmupTargetMB
        GenerateManualReadme  = [bool]$bld.generateManualReadme
        ExtraDefaultBuildDirs = [string[]]@($bld.extraDefaultBuildDirs)
    }
}

function Test-RamDiskAvailable {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot,

        [Parameter(Mandatory = $false)]
        [bool]$CheckWritable = $true
    )

    try {
        $normRoot = Normalize-RamDiskRoot -RamDiskRoot $RamDiskRoot
        if (-not [System.IO.Directory]::Exists($normRoot)) {
            return $false
        }
        if (-not $CheckWritable) {
            return $true
        }

        $probePath = Join-CrbPath $normRoot (".crb-probe-" + [Guid]::NewGuid().ToString("N"))
        [System.IO.File]::WriteAllBytes($probePath, [byte[]]@())
        [System.IO.File]::Delete($probePath)
        return $true
    }
    catch {
        return $false
    }
}

function Get-RamDiskFreeBytes {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot
    )

    try {
        $normRoot = Normalize-RamDiskRoot -RamDiskRoot $RamDiskRoot
        if (-not [System.IO.Directory]::Exists($normRoot)) {
            return $null
        }
        $pathRoot = [System.IO.Path]::GetPathRoot($normRoot)
        if ([string]::IsNullOrWhiteSpace($pathRoot)) {
            return $null
        }
        $drive = New-Object System.IO.DriveInfo($pathRoot)
        if (-not $drive.IsReady) {
            return $null
        }
        return [int64]$drive.AvailableFreeSpace
    }
    catch {
        return $null
    }
}

function Sync-CcacheConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot,

        [Parameter(Mandatory = $false)]
        [int]$CcacheMaxSizeMB = 2048
    )

    if ($CcacheMaxSizeMB -le 0) {
        $CcacheMaxSizeMB = 2048
    }

    $normRoot = Normalize-RamDiskRoot -RamDiskRoot $RamDiskRoot
    $cacheDir = Join-CrbPath $normRoot "cache"
    $ccacheDir = Join-CrbPath $cacheDir "ccache"
    if (-not [System.IO.Directory]::Exists($ccacheDir)) {
        [System.IO.Directory]::CreateDirectory($ccacheDir) | Out-Null
    }

    $confPath = Join-CrbPath $ccacheDir "ccache.conf"
    $targetLine = "max_size = ${CcacheMaxSizeMB}Mi"
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

    if ([System.IO.File]::Exists($confPath)) {
        $existing = [System.IO.File]::ReadAllText($confPath, $utf8NoBom)
        $lines = @($existing -split '\r?\n')
        $updated = New-Object System.Collections.Generic.List[string]
        $replaced = $false
        foreach ($line in $lines) {
            if ($line -match '^\s*max_size\s*=') {
                if (-not $replaced) {
                    $updated.Add($targetLine)
                    $replaced = $true
                }
            }
            elseif ($line -ne "" -or ($updated.Count -gt 0)) {
                $updated.Add($line)
            }
        }
        while ($updated.Count -gt 0 -and $updated[$updated.Count - 1] -eq "") {
            $updated.RemoveAt($updated.Count - 1)
        }
        if (-not $replaced) {
            $updated.Add($targetLine)
        }
        $newContent = ($updated -join "`n") + "`n"
        [System.IO.File]::WriteAllText($confPath, $newContent, $utf8NoBom)
    }
    else {
        [System.IO.File]::WriteAllText($confPath, ($targetLine + "`n"), $utf8NoBom)
    }

    return $confPath
}

function Ensure-RamDiskBaseLayout {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot,

        [Parameter(Mandatory = $false)]
        [int]$CcacheMaxSizeMB = 2048
    )

    $normRoot = Normalize-RamDiskRoot -RamDiskRoot $RamDiskRoot
    $driveRoot = [System.IO.Path]::GetPathRoot($normRoot)

    if (-not [System.IO.Directory]::Exists($normRoot)) {
        # Allow auto-creating rootSubfolder when a dedicated non-C: RAMDisk drive root is mounted and writable.
        if ((-not [string]::IsNullOrWhiteSpace($driveRoot)) -and
            (-not $driveRoot.Equals("C:\", [System.StringComparison]::OrdinalIgnoreCase)) -and
            (-not $normRoot.Equals($driveRoot, [System.StringComparison]::OrdinalIgnoreCase)) -and
            (Test-RamDiskAvailable -RamDiskRoot $driveRoot -CheckWritable $true)) {
            [System.IO.Directory]::CreateDirectory($normRoot) | Out-Null
        }
        else {
            throw "RAMDisk root '$normRoot' is not mounted or not writable."
        }
    }

    if (-not (Test-RamDiskAvailable -RamDiskRoot $normRoot -CheckWritable $true)) {
        throw "RAMDisk root '$normRoot' is not mounted or not writable."
    }

    $dirs = @(
        (Join-CrbPath $normRoot "builds"),
        (Join-CrbPath $normRoot "cache"),
        (Join-CrbPath $normRoot "cache\ccache"),
        (Join-CrbPath $normRoot "cache\sccache"),
        (Join-CrbPath $normRoot "cache\go-build"),
        (Join-CrbPath $normRoot "cache\deps"),
        (Join-CrbPath $normRoot "cache\deps\pio-libdeps"),
        (Join-CrbPath $normRoot "plugins"),
        (Join-CrbPath $normRoot "temp"),
        (Join-CrbPath $normRoot "temp\ccache")
    )

    foreach ($d in $dirs) {
        if (-not [System.IO.Directory]::Exists($d)) {
            [System.IO.Directory]::CreateDirectory($d) | Out-Null
        }
    }

    Sync-CcacheConfig -RamDiskRoot $normRoot -CcacheMaxSizeMB $CcacheMaxSizeMB | Out-Null
    return $normRoot
}

# ==============================================================================
# Sanitization, Optional Git Detection & Uniform Depth-2 Project Keying
# ==============================================================================

function ConvertTo-SafeRamSegment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Name,

        [Parameter(Mandatory = $false)]
        [int]$MaxLength = 64,

        [Parameter(Mandatory = $false)]
        [string]$Fallback = "project"
    )

    $s = ($Name.Trim() -replace '[^A-Za-z0-9._-]+', '-').Trim('.-')
    if ($s.Length -gt $MaxLength) {
        $s = $s.Substring(0, $MaxLength).TrimEnd('.-')
    }
    if ([string]::IsNullOrWhiteSpace($s) -or $s -eq "." -or $s -eq "..") {
        $s = $Fallback
    }
    $base = ($s.Split('.', 2))[0]
    if ($base -imatch '^(con|prn|aux|nul|com[1-9]|lpt[1-9])$') {
        $s = "$s-dir"
    }
    return $s
}

function Get-Sha256Hex8 {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Text
    )

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        $hash = $sha.ComputeHash($bytes)
        $sb = New-Object System.Text.StringBuilder
        for ($i = 0; $i -lt 4; $i++) {
            [void]$sb.Append($hash[$i].ToString("x2", [System.Globalization.CultureInfo]::InvariantCulture))
        }
        return $sb.ToString()
    }
    finally {
        $sha.Dispose()
    }
}

function Get-GitCommandPath {
    [CmdletBinding()]
    param()

    $cmd = Get-Command "git" -ErrorAction SilentlyContinue
    if ($null -ne $cmd -and (-not [string]::IsNullOrWhiteSpace($cmd.Source)) -and [System.IO.File]::Exists($cmd.Source)) {
        return $cmd.Source
    }

    $scoopGit = Join-CrbPath $HOME "scoop\shims\git.exe"
    if ([System.IO.File]::Exists($scoopGit)) {
        return $scoopGit
    }

    return $null
}

function Get-ProjectRamBuildRoot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectKey,

        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot
    )

    $normRoot = Normalize-RamDiskRoot -RamDiskRoot $RamDiskRoot
    $buildsDir = Join-CrbPath $normRoot "builds"
    return (Join-CrbPath $buildsDir $ProjectKey)
}

function Get-ProjectRamContext {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $false)]
        [string]$RamDiskRoot = ""
    )

    $resolvedInput = Resolve-NormalizedPath -Path $Path
    if (-not [System.IO.Directory]::Exists($resolvedInput)) {
        throw "Project path '$resolvedInput' does not exist or is not a directory."
    }

    $kind = "folder"
    $isGit = $false
    $isCentral = $false
    $projectRoot = $resolvedInput
    $centralPath = $null
    $gitCommonDir = $null
    $repoName = $null
    $worktreeId = $null
    $safeRepo = $null
    $safeWorktreeId = $null
    $safePoolProject = $null
    $projectKey = $null
    $displayId = $null

    $gitExe = Get-GitCommandPath
    if (-not [string]::IsNullOrWhiteSpace($gitExe)) {
        $insideRes = Invoke-CrbGit -RepoPath $resolvedInput -GitArgs @("rev-parse", "--is-inside-work-tree") -AllowFailure
        if ($insideRes.ExitCode -eq 0 -and $insideRes.Text -eq "true") {
            $topRes = Invoke-CrbGit -RepoPath $resolvedInput -GitArgs @("rev-parse", "--show-toplevel") -AllowFailure
            $gitDirRes = Invoke-CrbGit -RepoPath $resolvedInput -GitArgs @("rev-parse", "--git-dir") -AllowFailure
            $commonRes = Invoke-CrbGit -RepoPath $resolvedInput -GitArgs @("rev-parse", "--git-common-dir") -AllowFailure

            if (($topRes.ExitCode -eq 0) -and (-not [string]::IsNullOrWhiteSpace($topRes.Text)) -and
                ($gitDirRes.ExitCode -eq 0) -and (-not [string]::IsNullOrWhiteSpace($gitDirRes.Text)) -and
                ($commonRes.ExitCode -eq 0) -and (-not [string]::IsNullOrWhiteSpace($commonRes.Text))) {

                $isGit = $true
                $projectRoot = Resolve-NormalizedPath -Path ($topRes.Text -replace '/', '\')

                $rawGitDir = $gitDirRes.Text -replace '/', '\'
                $gitDirFull = if ([System.IO.Path]::IsPathRooted($rawGitDir)) {
                    Resolve-NormalizedPath -Path $rawGitDir
                }
                else {
                    Resolve-NormalizedPath -Path (Join-CrbPath $resolvedInput $rawGitDir)
                }

                $rawCommonDir = $commonRes.Text -replace '/', '\'
                $gitCommonDir = if ([System.IO.Path]::IsPathRooted($rawCommonDir)) {
                    Resolve-NormalizedPath -Path $rawCommonDir
                }
                else {
                    Resolve-NormalizedPath -Path (Join-CrbPath $resolvedInput $rawCommonDir)
                }

                $isLinkedWt = (-not $gitDirFull.Equals($gitCommonDir, [System.StringComparison]::OrdinalIgnoreCase)) -and
                              ($gitDirFull -match '(?:^|\\)worktrees\\([^\\]+)$')

                if ($isLinkedWt) {
                    $wtIdLeaf = $Matches[1]
                    $porcRes = Invoke-CrbGit -RepoPath $projectRoot -GitArgs @("worktree", "list", "--porcelain") -AllowFailure
                    $mainWtPath = $null
                    if ($porcRes.ExitCode -eq 0) {
                        foreach ($line in $porcRes.Lines) {
                            if ($line.StartsWith("worktree ")) {
                                $mainWtPath = Resolve-NormalizedPath -Path ($line.Substring(9).Trim() -replace '/', '\')
                                break
                            }
                        }
                    }
                    if ([string]::IsNullOrWhiteSpace($mainWtPath)) {
                        $commonLeaf = [System.IO.Path]::GetFileName($gitCommonDir)
                        if ($commonLeaf -eq ".git") {
                            $mainWtPath = Resolve-NormalizedPath -Path ([System.IO.Path]::GetDirectoryName($gitCommonDir))
                        }
                        else {
                            $mainWtPath = $gitCommonDir
                        }
                    }

                    $kind = "git-worktree"
                    $isCentral = $false
                    $centralPath = $mainWtPath
                    $repoName = [System.IO.Path]::GetFileName($centralPath)
                    if ([string]::IsNullOrWhiteSpace($repoName)) {
                        $repoName = "repo"
                    }
                    $worktreeId = $wtIdLeaf
                    $safeRepo = ConvertTo-SafeRamSegment -Name $repoName -Fallback "repo"
                    $safeWorktreeId = ConvertTo-SafeRamSegment -Name $worktreeId -Fallback "worktree"
                    $projectKey = [System.IO.Path]::Combine($safeRepo, $safeWorktreeId)
                    $safePoolProject = $safeRepo
                    $displayId = $safeWorktreeId
                }
                else {
                    $kind = "git-repo"
                    $isCentral = $true
                    $centralPath = $projectRoot
                    $repoName = [System.IO.Path]::GetFileName($projectRoot)
                    if ([string]::IsNullOrWhiteSpace($repoName)) {
                        $repoName = "repo"
                    }
                    $safeRepo = ConvertTo-SafeRamSegment -Name $repoName -Fallback "repo"
                    $hash8 = Get-Sha256Hex8 -Text ($projectRoot.ToLowerInvariant())
                    $projectKey = [System.IO.Path]::Combine("_projects", ("$safeRepo-$hash8"))
                    $safePoolProject = "$safeRepo-$hash8"
                    $displayId = $safeRepo
                }
            }
        }
    }

    if (-not $isGit) {
        $kind = "folder"
        $isCentral = $false
        $projectRoot = $resolvedInput
        $folderLeaf = [System.IO.Path]::GetFileName($resolvedInput)
        if ([string]::IsNullOrWhiteSpace($folderLeaf)) {
            $folderLeaf = ($resolvedInput.TrimEnd(':', '\', '/') + "-root")
        }
        $repoName = $folderLeaf
        $safeName = ConvertTo-SafeRamSegment -Name $folderLeaf -Fallback "project"
        $safeRepo = $safeName
        $hash8 = Get-Sha256Hex8 -Text ($resolvedInput.ToLowerInvariant())
        $projectKey = [System.IO.Path]::Combine("_projects", ("$safeName-$hash8"))
        $safePoolProject = "$safeName-$hash8"
        $displayId = $safeName
    }

    $ramBuildRoot = if (-not [string]::IsNullOrWhiteSpace($RamDiskRoot)) {
        Get-ProjectRamBuildRoot -ProjectKey $projectKey -RamDiskRoot $RamDiskRoot
    }
    else {
        $null
    }

    return [pscustomobject]@{
        Kind            = $kind
        IsGit           = $isGit
        IsCentral       = $isCentral
        ProjectRoot     = $projectRoot
        WorktreeRoot    = $projectRoot
        CentralPath     = $centralPath
        GitCommonDir    = $gitCommonDir
        Name            = $repoName
        RepoName        = $repoName
        WorktreeId      = $worktreeId
        SafeRepo        = $safeRepo
        SafeWorktreeId  = $safeWorktreeId
        SafePoolProject = $safePoolProject
        ProjectKey      = $projectKey
        DisplayId       = $displayId
        RamBuildRoot    = $ramBuildRoot
    }
}

# ==============================================================================
# Stack Detection, Build Directories & Safe NTFS Junction Primitives
# ==============================================================================

function Get-ProjectPrimaryBuildStack {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectRoot
    )

    $normRoot = Resolve-NormalizedPath -Path $ProjectRoot

    # Strict precedence: PlatformIO > Cargo > Meson > CMake > PythonUv > Generic
    $pioIni = Join-CrbPath $normRoot "platformio.ini"
    if ([System.IO.File]::Exists($pioIni)) {
        $hasFs = [System.IO.Directory]::Exists((Join-CrbPath $normRoot "data"))
        if (-not $hasFs) {
            try {
                $iniContent = [System.IO.File]::ReadAllText($pioIni)
                if ($iniContent -match '(?m)^\s*board_build\.filesystem\s*=') {
                    $hasFs = $true
                }
            }
            catch {}
        }
        return [pscustomobject]@{
            Stack              = "PlatformIO"
            DisplayName        = "PlatformIO"
            HasFilesystem      = $hasFs
            HasPyprojectOrLock = $false
        }
    }

    if ([System.IO.File]::Exists((Join-CrbPath $normRoot "Cargo.toml"))) {
        return [pscustomobject]@{
            Stack              = "Cargo"
            DisplayName        = "Cargo / Rust"
            HasFilesystem      = $false
            HasPyprojectOrLock = $false
        }
    }

    if ([System.IO.File]::Exists((Join-CrbPath $normRoot "meson.build"))) {
        return [pscustomobject]@{
            Stack              = "Meson"
            DisplayName        = "Meson"
            HasFilesystem      = $false
            HasPyprojectOrLock = $false
        }
    }

    if ([System.IO.File]::Exists((Join-CrbPath $normRoot "CMakeLists.txt"))) {
        return [pscustomobject]@{
            Stack              = "CMake"
            DisplayName        = "CMake"
            HasFilesystem      = $false
            HasPyprojectOrLock = $false
        }
    }

    $hasPyprojectOrLock = [System.IO.File]::Exists((Join-CrbPath $normRoot "pyproject.toml")) -or
                          [System.IO.File]::Exists((Join-CrbPath $normRoot "uv.lock"))
    $hasReqTxt = [System.IO.File]::Exists((Join-CrbPath $normRoot "requirements.txt"))
    if ($hasPyprojectOrLock -or $hasReqTxt) {
        return [pscustomobject]@{
            Stack              = "PythonUv"
            DisplayName        = "Python / uv"
            HasFilesystem      = $false
            HasPyprojectOrLock = $hasPyprojectOrLock
        }
    }

    return [pscustomobject]@{
        Stack              = "Generic"
        DisplayName        = "Custom / Generic"
        HasFilesystem      = $false
        HasPyprojectOrLock = $false
    }
}

function Resolve-SafeRelativeBuildDir {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RelativePath
    )

    $raw = $RelativePath.Trim()
    if ([string]::IsNullOrWhiteSpace($raw)) {
        throw "Build directory path cannot be empty."
    }

    $norm = $raw -replace '/', '\'
    while ($norm.StartsWith(".\")) {
        $norm = $norm.Substring(2)
    }
    $norm = $norm.TrimEnd('\')

    if ([string]::IsNullOrWhiteSpace($norm) -or $norm -eq ".") {
        throw "Invalid build directory '$RelativePath': cannot refer to project root."
    }
    if ($norm.Contains(':') -or [System.IO.Path]::IsPathRooted($norm) -or $norm.StartsWith("\")) {
        throw "Invalid build directory '$RelativePath': must be a relative path inside the project."
    }

    $segments = $norm.Split('\')
    $normSegments = New-Object System.Collections.Generic.List[string]
    foreach ($seg in $segments) {
        $segTrim = $seg.Trim()
        if ([string]::IsNullOrWhiteSpace($segTrim) -or $segTrim -eq "." -or $segTrim -eq "..") {
            throw "Invalid build directory '$RelativePath': path traversal or empty segments are not allowed."
        }
        if ($segTrim -ieq ".git" -or ($segTrim.TrimEnd('.', ' ') -ieq ".git")) {
            throw "Invalid build directory '$RelativePath': '.git' directory segments are not allowed."
        }
        $normSegments.Add($segTrim)
    }

    return ($normSegments -join '\')
}

function Get-ProjectGitConfigBuildDirs {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$ProjectContext
    )

    if (-not [bool]$ProjectContext.IsGit) {
        return [string[]]@()
    }

    $gitExe = Get-GitCommandPath
    if ([string]::IsNullOrWhiteSpace($gitExe)) {
        return [string[]]@()
    }

    $rawDirs = New-Object System.Collections.Generic.List[string]
    $normRoot = if (-not [string]::IsNullOrWhiteSpace([string]$ProjectContext.ProjectRoot)) {
        Resolve-NormalizedPath -Path $ProjectContext.ProjectRoot
    }
    else {
        ""
    }

    $configPathsToCheck = New-Object System.Collections.Generic.List[string]
    if ((-not [string]::IsNullOrWhiteSpace($normRoot)) -and [System.IO.Directory]::Exists($normRoot)) {
        $configPathsToCheck.Add($normRoot)
    }
    if ($ProjectContext.CentralPath -and
        (-not [string]::IsNullOrWhiteSpace([string]$ProjectContext.CentralPath)) -and
        (-not $ProjectContext.CentralPath.Equals($normRoot, [System.StringComparison]::OrdinalIgnoreCase)) -and
        [System.IO.Directory]::Exists($ProjectContext.CentralPath)) {
        $configPathsToCheck.Add($ProjectContext.CentralPath)
    }

    foreach ($cfgRepo in $configPathsToCheck) {
        foreach ($cfgKey in @("rambuild.buildDir", "worktree.buildDir")) {
            $cfgRes = Invoke-CrbGit -RepoPath $cfgRepo -GitArgs @("config", "--get-all", $cfgKey) -AllowFailure
            if ($cfgRes.ExitCode -eq 0) {
                foreach ($line in $cfgRes.Lines) {
                    if (-not [string]::IsNullOrWhiteSpace($line)) {
                        $rawDirs.Add($line.Trim())
                    }
                }
            }
        }
    }

    return [string[]]$rawDirs.ToArray()
}

function Assert-SafeBuildDirs {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$BuildDirs = @(),

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$ExtraDefaultBuildDirs = @(),

        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [psobject]$ProjectContext = $null
    )

    foreach ($d in @($BuildDirs)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$d)) {
            Resolve-SafeRelativeBuildDir -RelativePath ([string]$d) | Out-Null
        }
    }
    foreach ($ed in @($ExtraDefaultBuildDirs)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$ed)) {
            Resolve-SafeRelativeBuildDir -RelativePath ([string]$ed) | Out-Null
        }
    }
    if ($null -ne $ProjectContext) {
        foreach ($cfgDir in @(Get-ProjectGitConfigBuildDirs -ProjectContext $ProjectContext)) {
            if (-not [string]::IsNullOrWhiteSpace([string]$cfgDir)) {
                Resolve-SafeRelativeBuildDir -RelativePath ([string]$cfgDir) | Out-Null
            }
        }
    }
}

function Test-PathHasTrackedGitFiles {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectRoot,

        [Parameter(Mandatory = $true)]
        [string]$RelativePath
    )

    $gitExe = Get-GitCommandPath
    if ([string]::IsNullOrWhiteSpace($gitExe)) {
        return $false
    }

    $gitRel = $RelativePath -replace '\\', '/'
    $res = Invoke-CrbGit -RepoPath $ProjectRoot -GitArgs @("ls-files", "--", $gitRel) -AllowFailure
    return ($res.ExitCode -eq 0 -and (-not [string]::IsNullOrWhiteSpace($res.Text)))
}

function Get-ProjectBuildDirs {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$ProjectContext,

        [Parameter(Mandatory = $false)]
        [string[]]$ExtraBuildDirs = @(),

        [Parameter(Mandatory = $false)]
        [string[]]$ExtraDefaultBuildDirs = @()
    )

    $normRoot = Resolve-NormalizedPath -Path $ProjectContext.ProjectRoot
    $isGit = [bool]$ProjectContext.IsGit
    $gitExe = if ($isGit) { Get-GitCommandPath } else { $null }

    $candidates = New-Object System.Collections.Generic.List[object]

    # 1. Explicit CLI build dirs
    foreach ($dir in @($ExtraBuildDirs)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$dir)) {
            $candidates.Add([pscustomobject]@{ Raw = [string]$dir; Source = "cli" })
        }
    }

    # 2. Local git config (rambuild.buildDir + worktree.buildDir)
    foreach ($cfgDir in @(Get-ProjectGitConfigBuildDirs -ProjectContext $ProjectContext)) {
        $candidates.Add([pscustomobject]@{ Raw = $cfgDir; Source = "config" })
    }

    # 3. Project-marker auto-detection + ExtraDefaultBuildDirs
    $markerRules = @(
        @{ Markers = @("platformio.ini"); Dir = ".pio" },
        @{ Markers = @("CMakeLists.txt"); Dir = "build" },
        @{ Markers = @("Cargo.toml"); Dir = "target" },
        @{ Markers = @("pyproject.toml", "requirements.txt", "uv.lock"); Dir = ".venv" },
        @{ Markers = @("meson.build"); Dir = "builddir" }
    )

    $autoCandidates = New-Object System.Collections.Generic.List[string]
    foreach ($rule in $markerRules) {
        $hasMarker = $false
        foreach ($m in $rule.Markers) {
            if ([System.IO.File]::Exists((Join-CrbPath $normRoot $m))) {
                $hasMarker = $true
                break
            }
        }
        if ($hasMarker) {
            $autoCandidates.Add($rule.Dir)
        }
    }

    foreach ($ed in @($ExtraDefaultBuildDirs)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$ed)) {
            $autoCandidates.Add(([string]$ed).Trim())
        }
    }

    foreach ($autoDir in $autoCandidates) {
        $safeAuto = Resolve-SafeRelativeBuildDir -RelativePath $autoDir
        if ($isGit -and (-not [string]::IsNullOrWhiteSpace($gitExe))) {
            $gitDirCheck = ($safeAuto -replace '\\', '/') + "/"
            $ignRes = Invoke-CrbGit -RepoPath $normRoot -GitArgs @("check-ignore", "-q", $gitDirCheck) -AllowFailure
            if ($ignRes.ExitCode -eq 0) {
                $candidates.Add([pscustomobject]@{ Raw = $safeAuto; Source = "auto" })
            }
        }
        else {
            $candidates.Add([pscustomobject]@{ Raw = $safeAuto; Source = "auto" })
        }
    }

    # Validate & deduplicate
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $validated = New-Object System.Collections.Generic.List[string]

    foreach ($c in $candidates) {
        $safeRel = Resolve-SafeRelativeBuildDir -RelativePath $c.Raw
        if ($seen.Contains($safeRel)) {
            continue
        }

        if ($isGit -and (Test-PathHasTrackedGitFiles -ProjectRoot $normRoot -RelativePath $safeRel)) {
            if ($c.Source -eq "auto") {
                continue
            }
            throw "Refusing to redirect build directory '$safeRel' (from $($c.Source)): path contains tracked Git files."
        }

        [void]$seen.Add($safeRel)
        $validated.Add($safeRel)
    }

    # Drop nested duplicates if a parent dir is already redirected
    $finalDirs = New-Object System.Collections.Generic.List[string]
    foreach ($dir in $validated) {
        $hasParent = $false
        foreach ($other in $validated) {
            if ($dir.Equals($other, [System.StringComparison]::OrdinalIgnoreCase)) {
                continue
            }
            if ($dir.StartsWith(($other + "\"), [System.StringComparison]::OrdinalIgnoreCase)) {
                $hasParent = $true
                break
            }
        }
        if (-not $hasParent) {
            $finalDirs.Add($dir)
        }
    }

    return [string[]]$finalDirs.ToArray()
}

function Test-PathEntryExists {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    try {
        [void][System.IO.File]::GetAttributes($Path)
        return $true
    }
    catch {
        return $false
    }
}

function Test-IsDirectoryJunction {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    try {
        $attrs = [System.IO.File]::GetAttributes($Path)
        $isDir = ($attrs -band [System.IO.FileAttributes]::Directory) -ne 0
        $isReparse = ($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0
        return ($isDir -and $isReparse)
    }
    catch {
        return $false
    }
}

function Get-JunctionTarget {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if (-not (Test-IsDirectoryJunction -Path $Path)) {
        return $null
    }

    try {
        $fullPath = Resolve-NormalizedPath -Path $Path
        $item = Get-Item -LiteralPath ("Microsoft.PowerShell.Core\FileSystem::$fullPath") -Force -ErrorAction Stop
        $rawTarget = $item.Target
        if ($rawTarget -is [System.Array]) {
            $rawTarget = if ($rawTarget.Count -gt 0) { [string]$rawTarget[0] } else { $null }
        }
        else {
            $rawTarget = [string]$rawTarget
        }
        if ([string]::IsNullOrWhiteSpace($rawTarget)) {
            return $null
        }
        $clean = $rawTarget -replace '^(\\\\\?\\|\\\?\?\\)', ''
        return Resolve-NormalizedPath -Path $clean
    }
    catch {
        return $null
    }
}

function New-DirectoryJunction {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [string]$Target
    )

    $fullLinkPath = Resolve-NormalizedPath -Path $Path
    $normTarget = Resolve-NormalizedPath -Path $Target
    $parentDir = [System.IO.Path]::GetDirectoryName($fullLinkPath)
    if (-not [string]::IsNullOrWhiteSpace($parentDir) -and (-not [System.IO.Directory]::Exists($parentDir))) {
        [System.IO.Directory]::CreateDirectory($parentDir) | Out-Null
    }
    if (-not [System.IO.Directory]::Exists($normTarget)) {
        [System.IO.Directory]::CreateDirectory($normTarget) | Out-Null
    }

    New-Item -ItemType Junction -Path ("Microsoft.PowerShell.Core\FileSystem::$fullLinkPath") -Target $normTarget | Out-Null
}

function Remove-DirectoryJunction {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if (-not (Test-PathEntryExists -Path $Path)) {
        return $false
    }
    if (-not (Test-IsDirectoryJunction -Path $Path)) {
        throw "Refusing to unlink '$Path': path is not a directory junction/reparse point."
    }

    # Always use .NET Directory.Delete($path, $false) -- PS 5.1 Remove-Item hangs on live non-empty junctions
    [System.IO.Directory]::Delete($Path, $false)
    return $true
}

function Remove-DirectoryTreeSafe {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if (-not (Test-PathEntryExists -Path $Path)) {
        return
    }

    if (Test-IsDirectoryJunction -Path $Path) {
        [System.IO.Directory]::Delete($Path, $false)
        return
    }

    $attrs = [System.IO.File]::GetAttributes($Path)
    if (($attrs -band [System.IO.FileAttributes]::Directory) -eq 0) {
        if (($attrs -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {
            [System.IO.File]::SetAttributes($Path, [System.IO.FileAttributes]::Normal)
        }
        [System.IO.File]::Delete($Path)
        return
    }

    $dirInfo = New-Object System.IO.DirectoryInfo($Path)

    foreach ($subDir in $dirInfo.GetDirectories()) {
        if (($subDir.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            [System.IO.Directory]::Delete($subDir.FullName, $false)
        }
        else {
            Remove-DirectoryTreeSafe -Path $subDir.FullName
        }
    }

    foreach ($file in $dirInfo.GetFiles()) {
        if (($file.Attributes -band ([System.IO.FileAttributes]::ReadOnly -bor [System.IO.FileAttributes]::Hidden -bor [System.IO.FileAttributes]::System)) -ne 0) {
            $file.Attributes = [System.IO.FileAttributes]::Normal
        }
        $file.Delete()
    }

    if (($dirInfo.Attributes -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {
        $dirInfo.Attributes = [System.IO.FileAttributes]::Directory
    }
    [System.IO.Directory]::Delete($Path, $false)
}

function Get-DirectoryTreeBytesSafe {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if (-not [System.IO.Directory]::Exists($Path)) {
        return [int64]0
    }
    if (Test-IsDirectoryJunction -Path $Path) {
        return [int64]0
    }

    [int64]$total = 0
    $stack = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
    $stack.Push((New-Object System.IO.DirectoryInfo($Path)))

    while ($stack.Count -gt 0) {
        $current = $stack.Pop()
        try {
            foreach ($f in $current.GetFiles()) {
                $total += $f.Length
            }
            foreach ($sub in $current.GetDirectories()) {
                if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
                    $stack.Push($sub)
                }
            }
        }
        catch {
            # Ignore transient/inaccessible files during live builds
        }
    }

    return $total
}

function Copy-DirectoryContentsRecursive {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$SourceDir,

        [Parameter(Mandatory = $true)]
        [string]$DestDir
    )

    if (-not [System.IO.Directory]::Exists($DestDir)) {
        [System.IO.Directory]::CreateDirectory($DestDir) | Out-Null
    }

    $srcInfo = New-Object System.IO.DirectoryInfo($SourceDir)
    foreach ($f in $srcInfo.GetFiles()) {
        $destFile = Join-CrbPath $DestDir $f.Name
        $f.CopyTo($destFile, $true) | Out-Null
    }
    foreach ($sub in $srcInfo.GetDirectories()) {
        if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            continue
        }
        Copy-DirectoryContentsRecursive -SourceDir $sub.FullName -DestDir (Join-CrbPath $DestDir $sub.Name)
    }
}

function Ensure-ProjectBuildJunctions {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$ProjectContext,

        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot,

        [Parameter(Mandatory = $false)]
        [string[]]$BuildDirs = @(),

        [Parameter(Mandatory = $false)]
        [string[]]$ExtraDefaultBuildDirs = @(),

        [Parameter(Mandatory = $false)]
        [switch]$Migrate,

        [Parameter(Mandatory = $false)]
        [switch]$Quiet
    )

    $normProject = Resolve-NormalizedPath -Path $ProjectContext.ProjectRoot
    $normRam = Normalize-RamDiskRoot -RamDiskRoot $RamDiskRoot
    $ramBuildRoot = Get-ProjectRamBuildRoot -ProjectKey $ProjectContext.ProjectKey -RamDiskRoot $normRam
    $resolvedDirs = @(Get-ProjectBuildDirs -ProjectContext $ProjectContext -ExtraBuildDirs $BuildDirs -ExtraDefaultBuildDirs $ExtraDefaultBuildDirs)

    $junctioned = New-Object System.Collections.Generic.List[string]
    $skipped = New-Object System.Collections.Generic.List[string]

    foreach ($rel in $resolvedDirs) {
        $linkPath = Join-CrbPath $normProject $rel
        $targetPath = Join-CrbPath $ramBuildRoot $rel
        $normTarget = Resolve-NormalizedPath -Path $targetPath

        if (-not [System.IO.Directory]::Exists($normTarget)) {
            [System.IO.Directory]::CreateDirectory($normTarget) | Out-Null
        }

        $linkParent = [System.IO.Path]::GetDirectoryName($linkPath)
        if ($linkParent -and (-not [System.IO.Directory]::Exists($linkParent))) {
            [System.IO.Directory]::CreateDirectory($linkParent) | Out-Null
        }

        if (Test-PathEntryExists -Path $linkPath) {
            if (Test-IsDirectoryJunction -Path $linkPath) {
                $existingTarget = Get-JunctionTarget -Path $linkPath
                if ($existingTarget -and $existingTarget.Equals($normTarget, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $junctioned.Add($rel)
                    continue
                }

                if (-not $Quiet) {
                    Write-Warning "Relinking stale junction '$linkPath' (was -> '$existingTarget', now -> '$normTarget')."
                }
                Remove-DirectoryJunction -Path $linkPath | Out-Null
                New-DirectoryJunction -Path $linkPath -Target $normTarget
                $junctioned.Add($rel)
                continue
            }

            $attrs = [System.IO.File]::GetAttributes($linkPath)
            if (($attrs -band [System.IO.FileAttributes]::Directory) -eq 0) {
                Write-Warning "Skipping '$linkPath': a regular file exists at this path."
                $skipped.Add($rel)
                continue
            }

            $entries = @([System.IO.Directory]::GetFileSystemEntries($linkPath))
            if ($entries.Count -eq 0) {
                [System.IO.Directory]::Delete($linkPath, $false)
                New-DirectoryJunction -Path $linkPath -Target $normTarget
                $junctioned.Add($rel)
                continue
            }

            if ($Migrate) {
                if ($ProjectContext.IsGit -and (Test-PathHasTrackedGitFiles -ProjectRoot $normProject -RelativePath $rel)) {
                    Write-Warning "Refusing to migrate '$linkPath': contains tracked Git files."
                    $skipped.Add($rel)
                    continue
                }
                if (-not $Quiet) {
                    Write-Host "    Migrating existing SSD build dir '$rel' -> '$normTarget'..." -ForegroundColor DarkCyan
                }
                Copy-DirectoryContentsRecursive -SourceDir $linkPath -DestDir $normTarget
                Remove-DirectoryTreeSafe -Path $linkPath
                New-DirectoryJunction -Path $linkPath -Target $normTarget
                $junctioned.Add($rel)
            }
            else {
                Write-Warning "Skipping '$linkPath': non-empty directory already exists on SSD. Clean it or re-run with -Migrate to move contents onto '$normRam'."
                $skipped.Add($rel)
            }
        }
        else {
            New-DirectoryJunction -Path $linkPath -Target $normTarget
            $junctioned.Add($rel)
        }
    }

    # Heal any existing ad-hoc dangling junctions pointing into $normRam
    $junctionedSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($d in $junctioned) { [void]$junctionedSet.Add($d) }

    $existingRamJunctions = @(Find-ProjectRamJunctions -ProjectRoot $normProject -RamDiskRoot $normRam -CandidateRelDirs $BuildDirs -ProjectContext $ProjectContext)
    foreach ($j in $existingRamJunctions) {
        if (-not $j.IsLive) {
            [System.IO.Directory]::CreateDirectory($j.Target) | Out-Null
        }
        if ($junctionedSet.Add($j.RelativePath)) {
            $junctioned.Add($j.RelativePath)
        }
    }

    return [pscustomobject]@{
        ProjectKey     = $ProjectContext.ProjectKey
        RamBuildRoot   = $ramBuildRoot
        JunctionedDirs = [string[]]$junctioned.ToArray()
        SkippedDirs    = [string[]]$skipped.ToArray()
    }
}

function Find-ProjectRamJunctions {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectRoot,

        [Parameter(Mandatory = $false)]
        [string]$RamDiskRoot = "",

        [Parameter(Mandatory = $false)]
        [string[]]$AdditionalRamRoots = @(),

        [Parameter(Mandatory = $false)]
        [string[]]$CandidateRelDirs = @(),

        [Parameter(Mandatory = $false)]
        [psobject]$ProjectContext = $null
    )

    $normProject = Resolve-NormalizedPath -Path $ProjectRoot
    if (-not [System.IO.Directory]::Exists($normProject)) {
        return @()
    }

    $ramRoots = New-Object System.Collections.Generic.List[string]
    $seenRoots = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($r in (@($RamDiskRoot) + @($AdditionalRamRoots))) {
        if (-not [string]::IsNullOrWhiteSpace([string]$r)) {
            try {
                $nr = Normalize-RamDiskRoot -RamDiskRoot ([string]$r)
                if ($seenRoots.Add($nr)) {
                    $ramRoots.Add($nr)
                }
            }
            catch {}
        }
    }

    $candidatePaths = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    # 1. All root-level directory reparse points (catches live & dangling junctions)
    try {
        $rootInfo = New-Object System.IO.DirectoryInfo($normProject)
        foreach ($d in $rootInfo.GetDirectories()) {
            if (($d.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                [void]$candidatePaths.Add($d.FullName)
            }
        }
    }
    catch {}

    # 2. Explicit candidate relative dirs (catches nested ad-hoc dirs like compile\build)
    foreach ($rel in @($CandidateRelDirs)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$rel)) {
            try {
                $safeRel = Resolve-SafeRelativeBuildDir -RelativePath ([string]$rel)
                $full = Join-CrbPath $normProject $safeRel
                if (Test-IsDirectoryJunction -Path $full) {
                    [void]$candidatePaths.Add($full)
                }
            }
            catch {}
        }
    }

    # 3. Configured / auto-detected project build dirs
    try {
        $ctx = if ($null -ne $ProjectContext) { $ProjectContext } else { Get-ProjectRamContext -Path $normProject }
        $buildDirs = @(Get-ProjectBuildDirs -ProjectContext $ctx)
        foreach ($rel in $buildDirs) {
            $full = Join-CrbPath $normProject $rel
            if (Test-IsDirectoryJunction -Path $full) {
                [void]$candidatePaths.Add($full)
            }
        }
    }
    catch {}

    $found = New-Object System.Collections.Generic.List[object]
    foreach ($p in $candidatePaths) {
        $target = Get-JunctionTarget -Path $p
        if (-not $target) {
            continue
        }

        $matchesTarget = $false
        if ($ramRoots.Count -gt 0) {
            foreach ($nr in $ramRoots) {
                $trimR = $nr.TrimEnd('\')
                $prefixR = $trimR + "\"
                if ($target.Equals($trimR, [System.StringComparison]::OrdinalIgnoreCase) -or
                    $target.StartsWith($prefixR, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $matchesTarget = $true
                    break
                }
            }
        }
        else {
            if ($target -match '(?:^|\\)builds\\') {
                $matchesTarget = $true
            }
        }

        if ($matchesTarget) {
            $rel = $p.Substring($normProject.Length).TrimStart('\')
            $found.Add([pscustomobject]@{
                RelativePath = $rel
                FullPath     = $p
                Target       = $target
                IsLive       = [System.IO.Directory]::Exists($target)
            })
        }
    }

    return $found.ToArray()
}

function Remove-ProjectBuildJunctions {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectRoot,

        [Parameter(Mandatory = $false)]
        [string]$RamDiskRoot = "",

        [Parameter(Mandatory = $false)]
        [string[]]$AdditionalRamRoots = @(),

        [Parameter(Mandatory = $false)]
        [string[]]$CandidateRelDirs = @(),

        [Parameter(Mandatory = $false)]
        [psobject]$ProjectContext = $null
    )

    $junctions = @(Find-ProjectRamJunctions -ProjectRoot $ProjectRoot -RamDiskRoot $RamDiskRoot -AdditionalRamRoots $AdditionalRamRoots -CandidateRelDirs $CandidateRelDirs -ProjectContext $ProjectContext)
    $removed = New-Object System.Collections.Generic.List[string]
    foreach ($j in $junctions) {
        if (Remove-DirectoryJunction -Path $j.FullPath) {
            $removed.Add($j.RelativePath)
        }
    }
    return [string[]]$removed.ToArray()
}

function Relink-ProjectJunctions {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$ProjectContext,

        [Parameter(Mandatory = $true)]
        [string]$OldRamRoot,

        [Parameter(Mandatory = $true)]
        [string]$NewRamRoot,

        [Parameter(Mandatory = $false)]
        [string[]]$KnownDirs = @()
    )

    $normProject = Resolve-NormalizedPath -Path $ProjectContext.ProjectRoot
    $oldNorm = Normalize-RamDiskRoot -RamDiskRoot $OldRamRoot
    $newNorm = Normalize-RamDiskRoot -RamDiskRoot $NewRamRoot

    $oldBuildRoot = (Get-ProjectRamBuildRoot -ProjectKey $ProjectContext.ProjectKey -RamDiskRoot $oldNorm).TrimEnd('\')
    $oldBuildPrefix = $oldBuildRoot + "\"
    $newBuildRoot = Get-ProjectRamBuildRoot -ProjectKey $ProjectContext.ProjectKey -RamDiskRoot $newNorm

    $relinkedDirs = New-Object System.Collections.Generic.List[string]
    $relinkedLibDeps = 0
    $removedDanglingLibDeps = 0

    # 1. Top-level & configured project junctions
    $junctions = @(Find-ProjectRamJunctions -ProjectRoot $normProject -RamDiskRoot $oldNorm -CandidateRelDirs $KnownDirs -ProjectContext $ProjectContext)
    foreach ($j in $junctions) {
        $relTarget = $j.RelativePath
        if ($j.Target.StartsWith($oldBuildPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            $relTarget = $j.Target.Substring($oldBuildPrefix.Length)
        }
        $newTarget = Join-CrbPath $newBuildRoot $relTarget
        if (-not [System.IO.Directory]::Exists($newTarget)) {
            [System.IO.Directory]::CreateDirectory($newTarget) | Out-Null
        }
        Remove-DirectoryJunction -Path $j.FullPath | Out-Null
        New-DirectoryJunction -Path $j.FullPath -Target $newTarget
        $relinkedDirs.Add($j.RelativePath)
    }

    # 2. Nested .pio\libdeps\<env>\<lib> junctions inside <NewRamBuildRoot>\.pio\libdeps
    $pioDir = Join-CrbPath $newBuildRoot ".pio"
    $libdepsRoot = Join-CrbPath $pioDir "libdeps"
    if ([System.IO.Directory]::Exists($libdepsRoot)) {
        $oldPoolRoot = (Join-CrbPath $oldNorm "cache\deps\pio-libdeps").TrimEnd('\') + "\"
        $newPoolRoot = Join-CrbPath $newNorm "cache\deps\pio-libdeps"

        $libdepsInfo = New-Object System.IO.DirectoryInfo($libdepsRoot)
        foreach ($envDir in $libdepsInfo.GetDirectories()) {
            if (($envDir.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                continue
            }
            foreach ($libDir in $envDir.GetDirectories()) {
                if (($libDir.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
                    continue
                }
                $t = Get-JunctionTarget -Path $libDir.FullName
                if (-not [string]::IsNullOrWhiteSpace($t) -and $t.StartsWith($oldPoolRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $suffix = $t.Substring($oldPoolRoot.Length)
                    $newLibTarget = Join-CrbPath $newPoolRoot $suffix
                    Remove-DirectoryJunction -Path $libDir.FullName | Out-Null
                    if ([System.IO.Directory]::Exists($newLibTarget)) {
                        New-DirectoryJunction -Path $libDir.FullName -Target $newLibTarget
                        $relinkedLibDeps++
                    }
                    else {
                        $removedDanglingLibDeps++
                    }
                }
            }
        }
    }

    return [pscustomobject]@{
        ProjectKey             = $ProjectContext.ProjectKey
        OldRamRoot             = $oldNorm
        NewRamRoot             = $newNorm
        RelinkedDirs           = [string[]]$relinkedDirs.ToArray()
        RelinkedLibDeps        = $relinkedLibDeps
        RemovedDanglingLibDeps = $removedDanglingLibDeps
    }
}

function Remove-DanglingPioLibDepsJunctions {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamBuildRoot
    )

    $pioDir = Join-CrbPath $RamBuildRoot ".pio"
    $libdepsRoot = Join-CrbPath $pioDir "libdeps"
    if (-not [System.IO.Directory]::Exists($libdepsRoot)) {
        return 0
    }

    $removedCount = 0
    $libdepsInfo = New-Object System.IO.DirectoryInfo($libdepsRoot)
    foreach ($envDir in $libdepsInfo.GetDirectories()) {
        if (($envDir.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            continue
        }
        foreach ($libDir in $envDir.GetDirectories()) {
            if (($libDir.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
                continue
            }
            $t = Get-JunctionTarget -Path $libDir.FullName
            if ([string]::IsNullOrWhiteSpace($t) -or (-not [System.IO.Directory]::Exists($t))) {
                if (Remove-DirectoryJunction -Path $libDir.FullName) {
                    $removedCount++
                }
            }
        }
    }

    return $removedCount
}

function Test-HasDanglingRamJunctions {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectRoot,

        [Parameter(Mandatory = $false)]
        [string]$RamDiskRoot = "",

        [Parameter(Mandatory = $false)]
        [string[]]$AdditionalRamRoots = @(),

        [Parameter(Mandatory = $false)]
        [string[]]$CandidateRelDirs = @()
    )

    $junctions = @(Find-ProjectRamJunctions -ProjectRoot $ProjectRoot -RamDiskRoot $RamDiskRoot -AdditionalRamRoots $AdditionalRamRoots -CandidateRelDirs $CandidateRelDirs)
    foreach ($j in $junctions) {
        if (-not $j.IsLive) {
            return $true
        }
    }
    return $false
}

# ==============================================================================
# Win32 FILETIME Process Identity, Project Metadata & Per-Process .build-locks\
# ==============================================================================

function Get-ProcessStartFileTimeUtc {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [Nullable[int]]$ProcessId = $null
    )

    try {
        if ($null -eq $ProcessId) {
            $proc = [System.Diagnostics.Process]::GetCurrentProcess()
            return $proc.StartTime.ToFileTimeUtc().ToString([System.Globalization.CultureInfo]::InvariantCulture)
        }

        if ($ProcessId -le 0) {
            return $null
        }

        $proc = Get-Process -Id ([int]$ProcessId) -ErrorAction Stop
        if ($null -eq $proc -or $proc.HasExited) {
            return $null
        }
        return $proc.StartTime.ToFileTimeUtc().ToString([System.Globalization.CultureInfo]::InvariantCulture)
    }
    catch {
        return $null
    }
}

function Test-VerifiedProcessAlive {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [int]$ProcessId,

        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$ExpectedStartFileTimeUtc
    )

    if ($ProcessId -le 0 -or [string]::IsNullOrWhiteSpace($ExpectedStartFileTimeUtc)) {
        return $false
    }
    if ($ExpectedStartFileTimeUtc -notmatch '^\d+$') {
        return $false
    }

    $actual = Get-ProcessStartFileTimeUtc -ProcessId $ProcessId
    if ($null -eq $actual) {
        return $false
    }

    return ($actual -ceq $ExpectedStartFileTimeUtc)
}

function Write-ProjectRamMeta {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$ProjectContext,

        [Parameter(Mandatory = $true)]
        [string]$RamBuildRoot,

        [Parameter(Mandatory = $false)]
        [string]$Stack = "Generic"
    )

    if (-not [System.IO.Directory]::Exists($RamBuildRoot)) {
        [System.IO.Directory]::CreateDirectory($RamBuildRoot) | Out-Null
    }

    $meta = [ordered]@{
        projectKey  = [string]$ProjectContext.ProjectKey
        kind        = [string]$ProjectContext.Kind
        name        = [string]$ProjectContext.Name
        worktreeId  = $ProjectContext.WorktreeId
        sourcePath  = [string]$ProjectContext.ProjectRoot
        stack       = if ([string]::IsNullOrWhiteSpace($Stack)) { "Generic" } else { $Stack }
        lastBuildAt = [DateTime]::UtcNow.ToString("o", [System.Globalization.CultureInfo]::InvariantCulture)
    }

    $metaPath = Join-CrbPath $RamBuildRoot ".rambuild-meta.json"
    $json = $meta | ConvertTo-Json -Depth 6
    Write-TextFileAtomicUtf8NoBom -Path $metaPath -Content ($json + "`n")
    return $metaPath
}

function Get-RamBuildLocks {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamBuildRoot,

        [Parameter(Mandatory = $false)]
        [switch]$PruneDead
    )

    $locksDir = Join-CrbPath $RamBuildRoot ".build-locks"
    if (-not [System.IO.Directory]::Exists($locksDir)) {
        return @()
    }

    $liveLocks = New-Object System.Collections.Generic.List[object]
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $dirInfo = New-Object System.IO.DirectoryInfo($locksDir)

    foreach ($file in $dirInfo.GetFiles("*.json")) {
        if ($file.Name -match '\.tmp\.') {
            continue
        }

        $lockPid = 0
        $lockStartFt = $null
        $lockKind = "build"
        $lockStartedAt = $null
        $lockCommand = ""
        $parsedOk = $false

        try {
            $raw = [System.IO.File]::ReadAllText($file.FullName, $utf8NoBom)
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                $obj = $raw | ConvertFrom-Json
                if ($null -ne $obj) {
                    $pVal = Get-CrbJsonPropertyValue $obj "pid" $null
                    $ftVal = Get-CrbJsonPropertyValue $obj "startFileTimeUtc" $null
                    if (($null -ne $pVal) -and (-not [string]::IsNullOrWhiteSpace([string]$ftVal))) {
                        $lockPid = [int]$pVal
                        $lockStartFt = [string]$ftVal
                        $kVal = Get-CrbJsonPropertyValue $obj "kind" "build"
                        if (-not [string]::IsNullOrWhiteSpace([string]$kVal)) {
                            $lockKind = [string]$kVal
                        }
                        $lockStartedAt = Get-CrbJsonPropertyValue $obj "startedAt" $null
                        $cVal = Get-CrbJsonPropertyValue $obj "command" ""
                        if ($null -ne $cVal) {
                            $lockCommand = [string]$cVal
                        }
                        $parsedOk = $true
                    }
                }
            }
        }
        catch {
            $parsedOk = $false
        }

        # Fallback to filename <pid>-<startFileTime>.json on transient JSON read/parse error
        if (-not $parsedOk) {
            if ($file.Name -match '^(\d+)-(\d+)\.json$') {
                try {
                    $lockPid = [int]$Matches[1]
                    $lockStartFt = [string]$Matches[2]
                }
                catch {
                    continue
                }
            }
            else {
                # Unparseable filename and unparseable JSON: never auto-prune blindly
                continue
            }
        }

        if (Test-VerifiedProcessAlive -ProcessId $lockPid -ExpectedStartFileTimeUtc $lockStartFt) {
            $liveLocks.Add([pscustomobject]@{
                LockPath         = $file.FullName
                Pid              = $lockPid
                StartFileTimeUtc = $lockStartFt
                Kind             = $lockKind
                StartedAt        = $lockStartedAt
                Command          = $lockCommand
            })
        }
        elseif ($PruneDead) {
            try {
                [System.IO.File]::Delete($file.FullName)
            }
            catch {}
        }
    }

    return $liveLocks.ToArray()
}

function Acquire-RamBuildLock {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamBuildRoot,

        [Parameter(Mandatory = $true)]
        [ValidateSet("build", "shell")]
        [string]$Kind,

        [Parameter(Mandatory = $false)]
        [string]$Command = "",

        [Parameter(Mandatory = $false)]
        [switch]$CheckConfigActive
    )

    $locksDir = Join-CrbPath $RamBuildRoot ".build-locks"
    if (-not [System.IO.Directory]::Exists($locksDir)) {
        [System.IO.Directory]::CreateDirectory($locksDir) | Out-Null
    }

    Get-RamBuildLocks -RamBuildRoot $RamBuildRoot -PruneDead | Out-Null

    $procPid = [int]$PID
    $startFt = Get-ProcessStartFileTimeUtc
    if ([string]::IsNullOrWhiteSpace($startFt)) {
        throw "Failed to read current process StartTime FILETIME."
    }

    $lockPath = Join-CrbPath $locksDir ("$procPid-$startFt.json")
    $payload = [ordered]@{
        pid              = $procPid
        startFileTimeUtc = $startFt
        kind             = $Kind
        startedAt        = [DateTime]::UtcNow.ToString("o", [System.Globalization.CultureInfo]::InvariantCulture)
        command          = $Command
    }

    $json = $payload | ConvertTo-Json -Depth 4
    Write-TextFileAtomicUtf8NoBom -Path $lockPath -Content ($json + "`n")

    if ($CheckConfigActive) {
        try {
            $cfg = Read-CrbConfig
            if (($cfg.state -ne "active") -or ($null -ne $cfg.pendingJob)) {
                $action = if ($null -ne $cfg.pendingJob) { Get-CrbJsonPropertyValue $cfg.pendingJob "action" "job" } else { $cfg.state }
                try {
                    [System.IO.File]::Delete($lockPath)
                }
                catch {}
                throw "RAMDisk job '$action' in progress or RAMDisk no longer active (state: '$($cfg.state)')."
            }
        }
        catch {
            try {
                if ([System.IO.File]::Exists($lockPath)) {
                    [System.IO.File]::Delete($lockPath)
                }
            }
            catch {}
            throw
        }
    }

    return [pscustomobject]@{
        LockPath         = $lockPath
        Pid              = $procPid
        StartFileTimeUtc = $startFt
        Kind             = $Kind
    }
}

function Release-RamBuildLock {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [object]$LockHandle
    )

    if ($null -eq $LockHandle) {
        return $false
    }

    $lockPath = if ($LockHandle -is [string]) {
        $LockHandle
    }
    else {
        Get-CrbJsonPropertyValue $LockHandle "LockPath" $null
    }

    if ([string]::IsNullOrWhiteSpace([string]$lockPath)) {
        return $false
    }

    try {
        if ([System.IO.File]::Exists([string]$lockPath)) {
            [System.IO.File]::Delete([string]$lockPath)
            return $true
        }
    }
    catch {}
    return $false
}

# ==============================================================================
# Git info/exclude & Generalized !! Manual Build Readme !!.md
# ==============================================================================

function Ensure-GitExcludePattern {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$GitCommonDir,

        [Parameter(Mandatory = $false)]
        [string]$Pattern = $script:ManualBuildReadmeExcludePattern
    )

    if ([string]::IsNullOrWhiteSpace($GitCommonDir) -or (-not [System.IO.Directory]::Exists($GitCommonDir))) {
        return $false
    }

    $infoDir = Join-CrbPath $GitCommonDir "info"
    if (-not [System.IO.Directory]::Exists($infoDir)) {
        [System.IO.Directory]::CreateDirectory($infoDir) | Out-Null
    }

    $excludePath = Join-CrbPath $infoDir "exclude"
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $existingText = ""
    if ([System.IO.File]::Exists($excludePath)) {
        $existingText = [System.IO.File]::ReadAllText($excludePath, $utf8NoBom)
        $lines = $existingText -split '\r?\n'
        foreach ($line in $lines) {
            if ($line.Trim() -ceq $Pattern) {
                return $false
            }
        }
    }

    $prefix = if (($existingText.Length -gt 0) -and (-not $existingText.EndsWith("`n"))) { "`n" } else { "" }
    [System.IO.File]::WriteAllText($excludePath, ($existingText + $prefix + $Pattern + "`n"), $utf8NoBom)
    return $true
}

function Remove-ProjectManualBuildReadme {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectRoot
    )

    if ([string]::IsNullOrWhiteSpace($ProjectRoot)) {
        return $false
    }

    $readmePath = Join-CrbPath (Resolve-NormalizedPath -Path $ProjectRoot) $script:ManualBuildReadmeName
    if ([System.IO.File]::Exists($readmePath)) {
        [System.IO.File]::Delete($readmePath)
        return $true
    }
    return $false
}

function Write-ProjectManualBuildReadme {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$ProjectContext,

        [Parameter(Mandatory = $false)]
        [string[]]$RedirectedDirs = @(),

        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot,

        [Parameter(Mandatory = $false)]
        [bool]$RamDiskAvailable = $true,

        [Parameter(Mandatory = $false)]
        [string]$PluginToolsDir = $PSScriptRoot
    )

    # Always skip non-Git folders so user folders stay clean
    if (-not $ProjectContext.IsGit) {
        return $false
    }

    $normProject = Resolve-NormalizedPath -Path $ProjectContext.ProjectRoot
    $dirs = @($RedirectedDirs | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    if ($dirs.Count -eq 0) {
        Remove-ProjectManualBuildReadme -ProjectRoot $normProject | Out-Null
        return $false
    }

    if (-not [string]::IsNullOrWhiteSpace([string]$ProjectContext.GitCommonDir)) {
        Ensure-GitExcludePattern -GitCommonDir $ProjectContext.GitCommonDir -Pattern $script:ManualBuildReadmeExcludePattern | Out-Null
    }

    $normRam = Normalize-RamDiskRoot -RamDiskRoot $RamDiskRoot
    $ramBuildRoot = Get-ProjectRamBuildRoot -ProjectKey $ProjectContext.ProjectKey -RamDiskRoot $normRam
    $stackInfo = Get-ProjectPrimaryBuildStack -ProjectRoot $normProject
    $dirListText = ($dirs | ForEach-Object { "``$_``" }) -join ", "

    $invokeScript = Join-CrbPath $PluginToolsDir "Invoke-CachedBuild.ps1"
    $enterScript = Join-CrbPath $PluginToolsDir "Enter-BuildEnv.ps1"
    $manageScript = Join-CrbPath $PluginToolsDir "Manage-BuildRamDisk.ps1"

    $rawToolName = switch ($stackInfo.Stack) {
        "PlatformIO" { "``pio``" }
        "Cargo"      { "``cargo``" }
        "Meson"      { "``meson``" }
        "CMake"      { "``cmake``" }
        "PythonUv"   { "``uv``" }
        default      { "raw build tools" }
    }

    $interactiveExamples = switch ($stackInfo.Stack) {
        "PlatformIO" {
            if ($stackInfo.HasFilesystem) { "``pio run``, ``pio run -t buildfs``, etc." } else { "``pio run``, ``pio run -t clean``, etc." }
        }
        "Cargo"    { "``cargo build``, ``cargo test``, etc." }
        "Meson"    { "``meson compile -C builddir``, ``meson test -C builddir``, etc." }
        "CMake"    { "``cmake --build build``, ``ctest --test-dir build``, etc." }
        "PythonUv" {
            if ($stackInfo.HasPyprojectOrLock) { "``uv sync``, ``uv run pytest``, etc." } else { "``uv venv``, ``uv pip install -r requirements.txt``, etc." }
        }
        default    { "your build commands" }
    }

    $cmdLines = New-Object System.Collections.Generic.List[string]
    $extraStackNote = $null

    switch ($stackInfo.Stack) {
        "PlatformIO" {
            $cmdLines.Add("# Build firmware (heals $normRam junctions, pools lib_deps, enables ccache)")
            $cmdLines.Add("& `"$invokeScript`" -- pio run")
            if ($stackInfo.HasFilesystem) {
                $cmdLines.Add("")
                $cmdLines.Add("# Build LittleFS filesystem image")
                $cmdLines.Add("& `"$invokeScript`" -- pio run -t buildfs")
            }
            $cmdLines.Add("")
            $cmdLines.Add("# Clean build outputs (fullclean safely preserves ${normRam}\cache\deps\)")
            $cmdLines.Add("& `"$invokeScript`" -- pio run -t clean")
            $cmdLines.Add("& `"$invokeScript`" -- pio run -t fullclean")
            $cmdLines.Add("")
            $cmdLines.Add("# Refresh floating-branch lib_deps pool / bypass ccache for one run")
            $cmdLines.Add("& `"$invokeScript`" -RefreshDeps -- pio run")
            $cmdLines.Add("& `"$invokeScript`" -NoCache -- pio run")
            $extraStackNote = '*(When flashing via `upload` / `uploadfs`, pass `--disable-auto-clean` so PlatformIO does not wipe `.pio\build\` before flashing.)*'
        }
        "Cargo" {
            $cmdLines.Add("# Build, test, and clean (heals $normRam junctions and uses sccache if installed)")
            $cmdLines.Add("& `"$invokeScript`" -- cargo build")
            $cmdLines.Add("& `"$invokeScript`" -- cargo test")
            $cmdLines.Add("& `"$invokeScript`" -- cargo clean")
        }
        "Meson" {
            $cmdLines.Add("# Configure, compile, and test (heals $normRam junctions and enables ccache)")
            $cmdLines.Add("& `"$invokeScript`" -- meson setup builddir")
            $cmdLines.Add("& `"$invokeScript`" -- meson compile -C builddir")
            $cmdLines.Add("& `"$invokeScript`" -- meson test -C builddir")
        }
        "CMake" {
            $cmdLines.Add("# Configure, build, and test (heals $normRam junctions and enables ccache)")
            $cmdLines.Add("& `"$invokeScript`" -- cmake -B build")
            $cmdLines.Add("& `"$invokeScript`" -- cmake --build build")
            $cmdLines.Add("& `"$invokeScript`" -- ctest --test-dir build")
        }
        "PythonUv" {
            if ($stackInfo.HasPyprojectOrLock) {
                $cmdLines.Add("# Sync virtualenv onto $normRam and run tests")
                $cmdLines.Add("& `"$invokeScript`" -- uv sync")
                $cmdLines.Add("& `"$invokeScript`" -- uv run pytest")
            }
            else {
                $cmdLines.Add("# Create virtualenv on $normRam and install requirements")
                $cmdLines.Add("& `"$invokeScript`" -- uv venv")
                $cmdLines.Add("& `"$invokeScript`" -- uv pip install -r requirements.txt")
            }
        }
        default {
            $cmdLines.Add("# Run your project build inside the RAMDisk-backed build environment (redirected: $($dirs -join ', '))")
            $cmdLines.Add("& `"$invokeScript`" -- <build-command>")
        }
    }

    $titleTarget = if (-not [string]::IsNullOrWhiteSpace([string]$ProjectContext.WorktreeId)) {
        "``$($ProjectContext.Name)`` / ``$($ProjectContext.WorktreeId)``"
    }
    else {
        "``$($ProjectContext.Name)``"
    }

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("# Manual Build Guide ($titleTarget)")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("> Auto-generated for this RAMDisk-backed Git project (locally ignored via ``.git/info/exclude``; do not commit).")
    if (-not $RamDiskAvailable) {
        [void]$sb.AppendLine(">")
        [void]$sb.AppendLine("> **Note**: ``$normRam`` was not mounted when this guide was generated. Once ``$normRam`` is mounted, run ``& `"$manageScript`" -Attach -ProjectPath `".`"`` (or build via ``Invoke-CachedBuild.ps1``) to attach the build junctions.")
    }
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("## Key Nuances")
    [void]$sb.AppendLine("- **Source on SSD, builds on RAMDisk (``$normRam``)**: Redirected dir(s) ($dirListText) are NTFS junctions into ``$ramBuildRoot``. Uncommitted source edits stay durable on SSD; build outputs clear on reboot and self-heal on demand when you build via the wrappers below.")
    [void]$sb.AppendLine("- **Always build via the wrappers (especially after reboot)**: Do not run raw $rawToolName directly after a reboot before the junction target is recreated, and never run raw ``git worktree remove`` or PowerShell 5.1 ``Remove-Item`` on junctions.")
    [void]$sb.AppendLine("- **Missing ``$normRam`` guard**: Wrappers fail fast if ``$normRam`` is unmounted. Pass ``-AllowSsdFallback`` only if you intentionally want an SSD build.")
    [void]$sb.AppendLine("- **VM Dynamic Memory warm-up**: ``Invoke-CachedBuild.ps1`` automatically warms up Hyper-V Dynamic Memory when enabled and free commit drops below threshold (auto-skipped for ``clean``/``upload``; pass ``-SkipMemWarmup`` to bypass).")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("## Idiomatic Commands ($($stackInfo.DisplayName))")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("Run from this project root in PowerShell:")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine('```powershell')
    foreach ($cl in $cmdLines) {
        [void]$sb.AppendLine($cl)
    }
    [void]$sb.AppendLine('```')
    if ($extraStackNote) {
        [void]$sb.AppendLine("")
        [void]$sb.AppendLine($extraStackNote)
    }
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("## Interactive Shell Session (Multiple Commands)")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine('```powershell')
    [void]$sb.AppendLine(". `"$enterScript`"")
    [void]$sb.AppendLine('# Optional: pre-warm Hyper-V Dynamic Memory if enabled')
    [void]$sb.AppendLine('Invoke-VmMemoryWarmup')
    [void]$sb.AppendLine("# Run $interactiveExamples directly")
    [void]$sb.AppendLine('Exit-BuildEnv')
    [void]$sb.AppendLine('```')
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("## Manual Cleanup & Rollback")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine('```powershell')
    [void]$sb.AppendLine('# Detach RAMDisk junctions (rollback to local SSD builds; preserves source files)')
    [void]$sb.AppendLine("& `"$manageScript`" -Detach -ProjectPath `".`"")
    [void]$sb.AppendLine('```')

    $content = $sb.ToString() -replace "`r`n", "`n"
    $readmePath = Join-CrbPath $normProject $script:ManualBuildReadmeName
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($readmePath, $content, $utf8NoBom)
    return $true
}

# ==============================================================================
# Non-Blocking 200ms Loopback /ipc/notify Client
# ==============================================================================

function Send-CrbIpcNotify {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet("build-start", "build-end", "shell-start", "shell-end", "plugin-lock-change", "projects-change")]
        [string]$EventName,

        [Parameter(Mandatory = $false)]
        [hashtable]$Payload = @{},

        [Parameter(Mandatory = $false)]
        [int]$TimeoutMs = 200
    )

    if ($TimeoutMs -le 0) {
        $TimeoutMs = 200
    }

    try {
        $runtimePath = Get-CrbRuntimePath
        if (-not [System.IO.File]::Exists($runtimePath)) {
            return $false
        }

        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $rawText = [System.IO.File]::ReadAllText($runtimePath, $utf8NoBom)
        if ([string]::IsNullOrWhiteSpace($rawText)) {
            return $false
        }

        $rt = $rawText | ConvertFrom-Json
        if ($null -eq $rt) {
            return $false
        }

        $portVal = Get-CrbJsonPropertyValue $rt "port" 0
        $tokenVal = [string](Get-CrbJsonPropertyValue $rt "token" "")
        $pidVal = Get-CrbJsonPropertyValue $rt "pid" $null
        $port = 0
        if (-not [int]::TryParse([string]$portVal, [ref]$port)) {
            return $false
        }
        if ($port -lt 1 -or $port -gt 65535 -or [string]::IsNullOrWhiteSpace($tokenVal)) {
            return $false
        }
        if ($null -ne $pidVal) {
            $rtPid = 0
            if ([int]::TryParse([string]$pidVal, [ref]$rtPid) -and $rtPid -gt 0) {
                $rtProc = Get-Process -Id $rtPid -ErrorAction SilentlyContinue
                if ($null -eq $rtProc -or $rtProc.HasExited) {
                    return $false
                }
            }
        }

        $bodyMap = [ordered]@{ event = $EventName }
        if ($null -ne $Payload) {
            foreach ($k in $Payload.Keys) {
                $kStr = [string]$k
                if ($kStr -ne "event") {
                    $bodyMap[$kStr] = $Payload[$k]
                }
            }
        }

        $bodyJson = $bodyMap | ConvertTo-Json -Depth 6 -Compress
        $bodyBytes = $utf8NoBom.GetBytes($bodyJson)

        $uri = "http://127.0.0.1:$port/ipc/notify"
        $req = [System.Net.HttpWebRequest]([System.Net.WebRequest]::Create($uri))
        $req.Method = "POST"
        $req.Proxy = $null
        $req.ServicePoint.Expect100Continue = $false
        $req.Timeout = $TimeoutMs
        $req.ReadWriteTimeout = $TimeoutMs
        $req.ContentType = "application/json; charset=utf-8"
        $req.ContentLength = $bodyBytes.Length
        $req.Headers.Add("Authorization", "Bearer $($tokenVal.Trim())")

        $reqStream = $req.GetRequestStream()
        try {
            $reqStream.Write($bodyBytes, 0, $bodyBytes.Length)
        }
        finally {
            $reqStream.Dispose()
        }

        $resp = [System.Net.HttpWebResponse]$req.GetResponse()
        try {
            $statusCode = [int]$resp.StatusCode
            return ($statusCode -ge 200 -and $statusCode -lt 300)
        }
        finally {
            $resp.Close()
        }
    }
    catch {
        return $false
    }
}
