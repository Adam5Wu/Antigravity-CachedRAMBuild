#Requires -Version 5.1
Set-StrictMode -Version Latest

$script:CrbProjectsMutexName = "Local\Crb-ProjectsJson"
$script:CrbConfigMutexName = "Local\Crb-ConfigJson"
$script:CrbBuildMutexPrefix = "Local\Antigravity-CRB-Build-"
$script:CrbPioDepsMutexPrefix = "Local\Crb-PioDeps-"
$script:CrbVmWarmupMutexName = "Local\Crb-VmWarmup"
$script:ManualBuildReadmeName = "!! Manual Build Readme !!.md"
$script:ManualBuildReadmeExcludePattern = "/!! Manual Build Readme !!.md"

# ==============================================================================
# Internal Helpers (StrictMode-Safe JSON, Native Argument Quoting & Process Runner)
# ==============================================================================

function Get-CrbJsonPropertyValue {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false, Position = 0)]
        [object]$Object,

        [Parameter(Mandatory = $true, Position = 1)]
        [string]$Name,

        [Parameter(Mandatory = $false, Position = 2)]
        [object]$Default = $null,

        [Parameter(Mandatory = $false)]
        [switch]$TrimString
    )

    $val = $Default
    if ($null -ne $Object) {
        if ($Object -is [System.Collections.IDictionary]) {
            if ($Object.Contains($Name)) {
                $raw = $Object[$Name]
                if ($null -ne $raw) {
                    $val = $raw
                }
            }
        }
        else {
            $prop = $Object.PSObject.Properties[$Name]
            if ($null -ne $prop -and $null -ne $prop.Value) {
                $val = $prop.Value
            }
        }
    }

    if ($TrimString) {
        if ($null -eq $val) {
            return $Default
        }
        $str = [string]$val
        if ([string]::IsNullOrWhiteSpace($str)) {
            return $Default
        }
        return $str.Trim()
    }

    return $val
}
New-Alias -Name Get-CrbPsProp -Value Get-CrbJsonPropertyValue -Scope Global -Force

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
        [AllowEmptyString()]
        [AllowNull()]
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
    $psi.Arguments = Format-CrbNativeArguments -Arguments $safeArgs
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
                    $psi.Arguments = Format-CrbNativeArguments -Arguments $safeArgs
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
# Atomic File I/O, Named Mutex, Hashing & Sanitization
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

function Get-Sha256HexPrefix {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Text,

        [Parameter(Mandatory = $true)]
        [ValidateRange(1, 64)]
        [int]$HexLength
    )

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
        $hash = $sha.ComputeHash($bytes)
        $byteCount = [int][math]::Ceiling($HexLength / 2.0)
        $sb = New-Object System.Text.StringBuilder
        for ($i = 0; $i -lt $byteCount; $i++) {
            [void]$sb.Append($hash[$i].ToString("x2", [System.Globalization.CultureInfo]::InvariantCulture))
        }
        $hex = $sb.ToString()
        if ($hex.Length -gt $HexLength) {
            return $hex.Substring(0, $HexLength)
        }
        return $hex
    }
    finally {
        $sha.Dispose()
    }
}

function Get-Sha256Hex8 {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Text
    )

    return (Get-Sha256HexPrefix -Text $Text -HexLength 8)
}

function Get-Sha256Hex16 {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Text
    )

    return (Get-Sha256HexPrefix -Text $Text -HexLength 16)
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

function Get-SanitizedCrbUserKey {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Username = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$UserSid = ''
    )

    $effectiveUser = $Username
    if ([string]::IsNullOrWhiteSpace($effectiveUser)) {
        $effectiveUser = [Environment]::UserName
    }
    $rawUser = if ($null -eq $effectiveUser) { '' } else { $effectiveUser.Trim().ToLowerInvariant() }
    $safeUser = [regex]::Replace($rawUser, '[^a-z0-9._-]+', '_')
    $safeUser = [regex]::Replace($safeUser, '^[._]+|[._]+$', '')
    if ([string]::IsNullOrWhiteSpace($safeUser) -or ($safeUser -match '^\.+$')) {
        $safeUser = 'user'
    }
    $userStem = ($safeUser.Split('.', 2))[0]
    if ($userStem -imatch '^(?:con|prn|aux|nul|com[1-9]|lpt[1-9])$') {
        $safeUser = "u_$safeUser"
    }

    $effectiveSid = $UserSid
    if (-not $PSBoundParameters.ContainsKey('UserSid')) {
        try {
            $effectiveSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        }
        catch {
            $effectiveSid = ''
        }
    }
    $sidStr = if ($null -eq $effectiveSid) { '' } else { $effectiveSid.Trim() }
    $rid = if ($sidStr -match '-(\d+)$') { $Matches[1] } else { '0' }

    return "${safeUser}_${rid}"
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
    $userKey = Get-SanitizedCrbUserKey @keyParams
    return (Join-CrbPath (Join-CrbPath $normRam "temp") $userKey)
}
