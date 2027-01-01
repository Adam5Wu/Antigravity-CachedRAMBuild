#Requires -Version 5.1
Set-StrictMode -Version Latest

$_crbPsPrimitivesPath = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\..\shared\ps\PsPrimitives.ps1"))
if ((-not (Get-Command 'Get-AgyPropertyValue' -ErrorAction SilentlyContinue)) -and [System.IO.File]::Exists($_crbPsPrimitivesPath)) {
    . $_crbPsPrimitivesPath
}
$_crbFileAtomicPath = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\..\shared\ps\FileAtomic.ps1"))
if ((-not (Get-Command 'Write-FileAtomicUtf8' -ErrorAction SilentlyContinue)) -and [System.IO.File]::Exists($_crbFileAtomicPath)) {
    . $_crbFileAtomicPath
}
$_crbTestScratchPath = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\..\shared\ps\TestRamScratch.ps1"))
if ((-not (Get-Command 'Get-AgyTestSanitizedUserKey' -ErrorAction SilentlyContinue)) -and [System.IO.File]::Exists($_crbTestScratchPath)) {
    . $_crbTestScratchPath
}
Remove-Variable -Name _crbPsPrimitivesPath, _crbFileAtomicPath, _crbTestScratchPath -ErrorAction SilentlyContinue

$script:CrbProjectsMutexName = "Local\Crb-ProjectsJson"
$script:CrbConfigMutexName = "Local\Crb-ConfigJson"
$script:CrbBuildMutexPrefix = "Local\Antigravity-CRB-Build-"
$script:CrbPioDepsMutexPrefix = "Local\Crb-PioDeps-"
$script:ManualBuildGuideName = "Manual-Build-Guide.md"

# ==============================================================================
# Internal Helpers (Process Runner & Line Splitter)
# ==============================================================================

function Split-CrbTextLines {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Text = ""
    )

    $list = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrEmpty($Text)) {
        $sr = New-Object System.IO.StringReader($Text)
        try {
            while ($null -ne ($ln = $sr.ReadLine())) {
                $list.Add($ln)
            }
        }
        finally {
            $sr.Dispose()
        }
    }
    return $list.ToArray()
}

function Invoke-CrbProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$ArgumentList = @(),

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$WorkingDirectory = "",

        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [System.Collections.IDictionary]$EnvironmentOverrides = $null,

        [Parameter(Mandatory = $false)]
        [switch]$AllowFailure,

        [Parameter(Mandatory = $false)]
        [switch]$MergeStderrIntoLines
    )

    $safeArgs = if ($null -eq $ArgumentList) { @() } else { @($ArgumentList) }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = Join-NativeCommandArgs -Arguments $safeArgs
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $utf8NoBom
    $psi.StandardErrorEncoding = $utf8NoBom

    if (-not [string]::IsNullOrWhiteSpace($WorkingDirectory)) {
        $psi.WorkingDirectory = $WorkingDirectory
    }

    if ($null -ne $EnvironmentOverrides) {
        foreach ($kv in $EnvironmentOverrides.GetEnumerator()) {
            $k = [string]$kv.Key
            if ($null -eq $kv.Value) {
                if ($psi.EnvironmentVariables.ContainsKey($k)) {
                    $psi.EnvironmentVariables.Remove($k)
                }
            }
            else {
                $psi.EnvironmentVariables[$k] = [string]$kv.Value
            }
        }
    }

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi

    $stdOut = ""
    $stdErr = ""
    $exitCode = -1
    try {
        if (-not $proc.Start()) {
            throw "Failed to start executable '$FilePath'."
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
    catch {
        if (-not $AllowFailure) {
            throw
        }
        $errMsg = $_.Exception.Message
        $errArr = @($errMsg)
        return [pscustomobject]@{
            ExitCode    = -1
            StdOutLines = @()
            StdOutText  = ""
            StdErrLines = $errArr
            StdErrText  = $errMsg
            Lines       = $errArr
            Text        = $errMsg
        }
    }
    finally {
        $proc.Dispose()
    }

    $outLines = [string[]]@(Split-CrbTextLines -Text $stdOut)
    $outText = ($outLines -join [Environment]::NewLine).Trim()

    $errLines = [string[]]@(Split-CrbTextLines -Text $stdErr)
    $errText = ($errLines -join [Environment]::NewLine).Trim()

    $lines = $outLines
    $text = $outText
    if ($MergeStderrIntoLines) {
        $mergedList = New-Object System.Collections.Generic.List[string]
        foreach ($ln in $outLines) { $mergedList.Add($ln) }
        foreach ($ln in $errLines) { $mergedList.Add($ln) }
        $lines = [string[]]@($mergedList.ToArray())
        $text = ($lines -join [Environment]::NewLine).Trim()
    }
    elseif ([string]::IsNullOrWhiteSpace($outText) -and (-not [string]::IsNullOrWhiteSpace($errText))) {
        $lines = $errLines
        $text = $errText
    }

    if ((-not $AllowFailure) -and ($exitCode -ne 0)) {
        $detail = $text
        if ((-not [string]::IsNullOrWhiteSpace($outText)) -and (-not [string]::IsNullOrWhiteSpace($errText))) {
            $detail = "$outText$([Environment]::NewLine)$errText"
        }
        throw "Command failed (exit $exitCode): $FilePath $($safeArgs -join ' ')`n$detail"
    }

    return [pscustomobject]@{
        ExitCode    = $exitCode
        StdOutLines = [string[]]@($outLines)
        StdOutText  = $outText
        StdErrLines = [string[]]@($errLines)
        StdErrText  = $errText
        Lines       = [string[]]@($lines)
        Text        = $text
    }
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
                ExitCode    = -1
                StdOutLines = @()
                StdOutText  = ""
                StdErrLines = @()
                StdErrText  = ""
                Lines       = @()
                Text        = ""
            }
        }
        throw "Git executable was not found on PATH."
    }

    $safeGitArgs = if ($null -eq $GitArgs) { @() } else { @($GitArgs) }
    $fullArgs = @("-c", "core.quotepath=false", "-C", $RepoPath) + $safeGitArgs

    return Invoke-CrbProcess `
        -FilePath $gitExe `
        -ArgumentList $fullArgs `
        -AllowFailure:$AllowFailure
}

function Invoke-CrbExternalCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$ArgumentList = @(),

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$WorkingDirectory = "",

        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [System.Collections.IDictionary]$EnvironmentOverrides = $null,

        [Parameter(Mandatory = $false)]
        [switch]$AllowFailure,

        [Parameter(Mandatory = $false)]
        [switch]$SeparateStreams
    )

    $safeArgs = if ($null -eq $ArgumentList) { @() } else { @($ArgumentList) }

    $resolvedCmd = Get-Command -Name $FilePath -ErrorAction SilentlyContinue | Select-Object -First 1
    while ($null -ne $resolvedCmd -and $resolvedCmd.CommandType -eq [System.Management.Automation.CommandTypes]::Alias -and $null -ne $resolvedCmd.ResolvedCommand) {
        $resolvedCmd = $resolvedCmd.ResolvedCommand
    }

    if ($null -ne $resolvedCmd -and $resolvedCmd.CommandType -eq [System.Management.Automation.CommandTypes]::Application) {
        $targetExe = $resolvedCmd.Source
        $ext = [System.IO.Path]::GetExtension($targetExe)
        if ($ext -notin @(".cmd", ".bat")) {
            return Invoke-CrbProcess `
                -FilePath $targetExe `
                -ArgumentList $safeArgs `
                -WorkingDirectory $WorkingDirectory `
                -EnvironmentOverrides $EnvironmentOverrides `
                -AllowFailure:$AllowFailure `
                -MergeStderrIntoLines:(-not $SeparateStreams)
        }
    }

    # Fallback for cmd/bat wrappers, PS scripts, or mocked PS functions
    $prevEap = $ErrorActionPreference
    $pushed = $false
    $savedEnv = @{}
    $output = @()
    $exitCode = -1
    try {
        if (-not [string]::IsNullOrWhiteSpace($WorkingDirectory)) {
            Push-Location -LiteralPath $WorkingDirectory
            $pushed = $true
        }
        if ($null -ne $EnvironmentOverrides) {
            foreach ($kv in $EnvironmentOverrides.GetEnumerator()) {
                $k = [string]$kv.Key
                if (Test-Path -LiteralPath "Env:\$k") {
                    $savedEnv[$k] = (Get-Item -LiteralPath "Env:\$k").Value
                }
                else {
                    $savedEnv[$k] = $null
                }
                if ($null -eq $kv.Value) {
                    Remove-Item -LiteralPath "Env:\$k" -ErrorAction SilentlyContinue
                }
                else {
                    Set-Item -LiteralPath "Env:\$k" -Value ([string]$kv.Value)
                }
            }
        }
        $ErrorActionPreference = "Continue"
        if ($SeparateStreams) {
            $output = & $FilePath @safeArgs 2>$null
            $exitCode = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
        }
        else {
            $output = & $FilePath @safeArgs 2>&1
            $exitCode = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
        }
    }
    catch {
        if (-not $AllowFailure) {
            throw
        }
        $msg = $_.Exception.Message
        return [pscustomobject]@{
            ExitCode    = -1
            StdOutLines = @()
            StdOutText  = ""
            StdErrLines = @($msg)
            StdErrText  = $msg
            Lines       = @($msg)
            Text        = $msg
        }
    }
    finally {
        $ErrorActionPreference = $prevEap
        foreach ($kv in $savedEnv.GetEnumerator()) {
            if ($null -eq $kv.Value) {
                Remove-Item -LiteralPath "Env:\$($kv.Key)" -ErrorAction SilentlyContinue
            }
            else {
                Set-Item -LiteralPath "Env:\$($kv.Key)" -Value $kv.Value
            }
        }
        if ($pushed) {
            Pop-Location
        }
    }

    $lines = [string[]]@(
        foreach ($item in @($output)) {
            if ($null -ne $item) {
                $item.ToString()
            }
        }
    )
    $text = ($lines -join [Environment]::NewLine).Trim()

    if ((-not $AllowFailure) -and ($exitCode -ne 0)) {
        throw "Command failed (exit $exitCode): $FilePath $($safeArgs -join ' ')`n$text"
    }

    return [pscustomobject]@{
        ExitCode    = $exitCode
        StdOutLines = $lines
        StdOutText  = $text
        StdErrLines = @()
        StdErrText  = ""
        Lines       = $lines
        Text        = $text
    }
}

function Invoke-CrbTargetCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$WorkingDir = "",

        [Parameter(Mandatory = $true)]
        [string]$Executable,

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$Arguments = @(),

        [Parameter(Mandatory = $true)]
        [ref]$ExitCodeRef,

        [Parameter(Mandatory = $false)]
        [switch]$NoPushLocation
    )

    $safeArgs = @()
    if ($null -ne $Arguments) {
        $safeArgs = @($Arguments)
    }
    $pushedLocal = $false
    $cmdExit = 0
    $prevEap = $ErrorActionPreference
    $effectiveWorkingDir = $WorkingDir
    if ([string]::IsNullOrWhiteSpace($effectiveWorkingDir)) {
        $loc = Get-Location
        if (($null -ne $loc) -and ($null -ne $loc.Provider) -and ($loc.Provider.Name -eq "FileSystem")) {
            $effectiveWorkingDir = if (-not [string]::IsNullOrWhiteSpace($loc.ProviderPath)) { $loc.ProviderPath } else { $loc.Path }
        }
    }

    try {
        if (-not $NoPushLocation) {
            Push-Location -LiteralPath $effectiveWorkingDir
            $pushedLocal = $true
        }
        $resolvedCmd = Get-Command -Name $Executable -ErrorAction SilentlyContinue | Select-Object -First 1
        while ($null -ne $resolvedCmd -and $resolvedCmd.CommandType -eq [System.Management.Automation.CommandTypes]::Alias -and $null -ne $resolvedCmd.ResolvedCommand) {
            $resolvedCmd = $resolvedCmd.ResolvedCommand
        }
        if ($null -eq $resolvedCmd) {
            [Console]::Error.WriteLine("[cached-ram-build] Command not found: '$Executable'.")
            $cmdExit = 1
        }
        else {
            $ErrorActionPreference = "Continue"
            $global:LASTEXITCODE = 0
            $cmdOk = $true
            $threwErr = $false
            $isNativeApp = ($resolvedCmd.CommandType -eq [System.Management.Automation.CommandTypes]::Application)

            $needsDirectNativeLaunch = $false
            if ($isNativeApp) {
                $ext = [System.IO.Path]::GetExtension($resolvedCmd.Source)
                if ($ext -notin @(".cmd", ".bat")) {
                    foreach ($argItem in $safeArgs) {
                        if (($null -eq $argItem) -or
                            ($argItem.Length -eq 0) -or
                            ($argItem.IndexOf('"') -ge 0) -or
                            (($argItem -match '\s') -and $argItem.EndsWith('\'))) {
                            $needsDirectNativeLaunch = $true
                            break
                        }
                    }
                }
            }

            if ($needsDirectNativeLaunch) {
                try {
                    $psi = New-Object System.Diagnostics.ProcessStartInfo
                    $psi.FileName = $resolvedCmd.Source
                    $psi.Arguments = Join-NativeCommandArgs -Arguments $safeArgs
                    $psi.UseShellExecute = $false
                    if (-not [string]::IsNullOrWhiteSpace($effectiveWorkingDir)) {
                        $psi.WorkingDirectory = $effectiveWorkingDir
                    }

                    $proc = [System.Diagnostics.Process]::Start($psi)
                    if ($null -eq $proc) {
                        throw "Failed to start '$($resolvedCmd.Source)'."
                    }
                    try {
                        $proc.WaitForExit()
                        $cmdExit = [int]$proc.ExitCode
                        $global:LASTEXITCODE = $cmdExit
                    }
                    finally {
                        $proc.Dispose()
                    }
                }
                catch {
                    [Console]::Error.WriteLine($_.Exception.Message)
                    $cmdExit = 1
                }
            }
            else {
                try {
                    & $Executable @safeArgs
                    $cmdOk = $?
                }
                catch {
                    [Console]::Error.WriteLine($_.Exception.Message)
                    $cmdOk = $false
                    $threwErr = $true
                }
                $cmdExit = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
                if ($threwErr -and ($cmdExit -eq 0)) {
                    $cmdExit = 1
                }
                elseif ((-not $isNativeApp) -and ($cmdExit -eq 0) -and (-not $cmdOk)) {
                    $cmdExit = 1
                }
            }
        }
    }
    finally {
        $ErrorActionPreference = $prevEap
        if ($pushedLocal) {
            Pop-Location
        }
    }

    $ExitCodeRef.Value = $cmdExit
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
    if ($trimmed -match '^([A-Za-z]):\\?$') {
        return ($Matches[1].ToUpperInvariant() + ":\")
    }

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

function Read-CrbProjectsUnlocked {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$Path = ""
    )

    $projectsPath = if ([string]::IsNullOrWhiteSpace($Path)) { Get-CrbProjectsPath } else { $Path }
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
    $rawProjects = Get-AgyPropertyValue $parsed "projects" $null
    if ($null -ne $rawProjects -and (-not ($rawProjects -is [System.Array]))) {
        if ($rawProjects -is [System.Collections.IDictionary]) {
            foreach ($key in $rawProjects.Keys) {
                $resultProjects[[string]$key] = $rawProjects[$key]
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

# ==============================================================================
# Named Mutex, Segment Sanitization & Git Command Discovery
# ==============================================================================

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

function Get-CrbUserTempDir {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Username = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$UserSid = ''
    )

    $normRam = Resolve-NormalizedPath -Path $RamDiskRoot
    $keyParams = @{}
    if ($PSBoundParameters.ContainsKey('Username')) { $keyParams['Username'] = $Username }
    if ($PSBoundParameters.ContainsKey('UserSid')) { $keyParams['UserSid'] = $UserSid }
    $userKey = Get-AgyTestSanitizedUserKey @keyParams
    return (Join-CrbPath (Join-CrbPath $normRam "temp") $userKey)
}
