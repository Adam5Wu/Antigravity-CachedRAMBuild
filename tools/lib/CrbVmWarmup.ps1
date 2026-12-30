#Requires -Version 5.1
Set-StrictMode -Version Latest

# ==============================================================================
# Pre-Build Hyper-V Dynamic Memory Warm-Up & Data-Driven Command Classifier
# ==============================================================================

$script:CrbSharedWarmupPath = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\..\shared\ps\VmMemoryWarmup.ps1"))
if ((-not (Test-Path -LiteralPath "Function:\local:Invoke-VmMemoryWarmup")) -and [System.IO.File]::Exists($script:CrbSharedWarmupPath)) {
    . $script:CrbSharedWarmupPath
}

$script:CrbLightDirectExes = @("echo")
$script:CrbNoDashVVersionExes = @("ctest")
$script:CrbPioLightSubcommands = @(
    "device", "pkg", "project", "boards", "system", "home",
    "settings", "account", "access", "org", "remote", "update", "upgrade"
)
$script:CrbPioAlwaysLightTargets = @("clean", "fullclean", "erase")
$script:CrbPioUploadFastPathTargets = @("clean", "fullclean", "erase", "upload", "uploadfs", "nobuild")

$script:CrbPreQueryValueFlagsByExe = @{
    "git"    = @("-C", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--config-env", "-c")
    "uv"     = @("-C", "--directory", "--project", "--config-file", "--cache-dir", "--color", "--python-preference", "--python-fetch")
    "pio"    = @("-d", "--project-dir", "-c", "--project-conf")
    "platformio" = @("-d", "--project-dir", "-c", "--project-conf")
    "python" = @("-W", "-X", "--check-hash-based-pycs")
    "py"     = @("-W", "-X", "--check-hash-based-pycs")
}

function Test-IsPrimaryInfoQuery {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ExeBase,

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$CmdArgs = @()
    )

    if ($null -eq $CmdArgs -or $CmdArgs.Count -eq 0) {
        return $false
    }

    $valueFlags = if ($script:CrbPreQueryValueFlagsByExe.ContainsKey($ExeBase)) {
        $script:CrbPreQueryValueFlagsByExe[$ExeBase]
    }
    elseif ($ExeBase -imatch '^python(?:\d+(?:\.\d+)*)?w?$') {
        $script:CrbPreQueryValueFlagsByExe["python"]
    }
    else {
        @()
    }

    $skipNext = $false
    foreach ($tok in $CmdArgs) {
        if ($skipNext) {
            $skipNext = $false
            continue
        }
        if ($tok -eq "--") {
            return $false
        }
        if (($tok -ieq "--version") -or ($tok -ieq "--help") -or ($tok -ceq "-h")) {
            return $true
        }
        if ($tok -ceq "-V") {
            if ($script:CrbNoDashVVersionExes -contains $ExeBase) {
                return $false
            }
            return $true
        }
        if ($tok.StartsWith("-")) {
            if (($tok -notmatch '=') -and ($valueFlags -contains $tok)) {
                $skipNext = $true
            }
            continue
        }
        # Reached a positional subcommand or target before any primary version/help flag
        return $false
    }

    return $false
}

function Test-PythonSerialHelperTokens {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$PyArgs = @()
    )

    $pyValueFlags = @("-W", "-X", "--check-hash-based-pycs")
    $skipNext = $false
    $afterDoubleDash = $false
    foreach ($tok in @($PyArgs)) {
        if ($skipNext) {
            $skipNext = $false
            continue
        }
        if (-not $afterDoubleDash) {
            if ($tok -eq "--") {
                $afterDoubleDash = $true
                continue
            }
            if ($tok -cmatch '^-[^-]*[cm]') {
                return $false
            }
            if ($tok.StartsWith("-")) {
                if (($pyValueFlags -ccontains $tok) -and ($tok -notmatch '=')) {
                    $skipNext = $true
                }
                continue
            }
        }
        return ($tok -imatch '(?:^|[\\/])pio_hub4com_rfc2217\.py$')
    }
    return $false
}

function Test-UvSerialHelperCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$CmdArgs = @()
    )

    $uvGlobalValueFlags = @(
        "--directory", "--project", "--config-file", "--cache-dir",
        "--color", "--python-preference", "--python-fetch", "--allow-insecure-host",
        "--index-url", "--default-index", "--extra-index-url", "--find-links",
        "--index", "--exclude-newer"
    )
    $uvRunValueFlags = @(
        "--python", "--with", "--with-editable", "--with-requirements",
        "--group", "--only-group", "--no-group", "--extra", "--package",
        "--directory", "--project", "--env-file", "--color", "--cache-dir",
        "--config-file", "--index-url", "--default-index", "--extra-index-url",
        "--find-links", "--index", "--exclude-newer", "--python-preference",
        "--python-fetch", "--allow-insecure-host", "--refresh-package",
        "--reinstall-package"
    )

    $runArgsIdx = -1
    $skipNext = $false
    for ($i = 0; $i -lt $CmdArgs.Count; $i++) {
        $tok = $CmdArgs[$i]
        if ($skipNext) {
            $skipNext = $false
            continue
        }
        if ($tok.StartsWith("-")) {
            if (($tok -ceq "-C") -or (($tok -notmatch '=') -and ($uvGlobalValueFlags -contains $tok))) {
                $skipNext = $true
            }
            continue
        }
        if ($tok -ieq "run") {
            $runArgsIdx = $i + 1
        }
        break
    }

    if ($runArgsIdx -lt 0 -or $runArgsIdx -ge $CmdArgs.Count) {
        return $false
    }

    $skipNext = $false
    $afterDoubleDash = $false
    for ($j = $runArgsIdx; $j -lt $CmdArgs.Count; $j++) {
        $tok = $CmdArgs[$j]
        if ($skipNext) {
            $skipNext = $false
            continue
        }
        if (-not $afterDoubleDash) {
            if ($tok -eq "--") {
                $afterDoubleDash = $true
                continue
            }
            if (($tok -ceq "-m") -or ($tok -ieq "--module") -or ($tok -imatch '^--module=')) {
                return $false
            }
            if (($tok -ceq "-s") -or ($tok -ieq "--script") -or ($tok -ieq "--gui-script")) {
                if (($j + 1) -lt $CmdArgs.Count) {
                    return ($CmdArgs[$j + 1] -imatch '(?:^|[\\/])pio_hub4com_rfc2217\.py$')
                }
                return $false
            }
            if ($tok -imatch '^--(?:gui-)?script=(.+)$') {
                return ($Matches[1] -imatch '(?:^|[\\/])pio_hub4com_rfc2217\.py$')
            }
            if ($tok.StartsWith("-")) {
                if (($tok -ceq "-p") -or ($tok -ceq "-C") -or (($tok -notmatch '=') -and ($uvRunValueFlags -contains $tok))) {
                    $skipNext = $true
                }
                continue
            }
        }

        if ($tok -imatch '(?:^|[\\/])pio_hub4com_rfc2217\.py$') {
            return $true
        }
        $uvTargetBase = ([System.IO.Path]::GetFileNameWithoutExtension($tok)).ToLowerInvariant()
        if ($uvTargetBase -imatch '^(?:python(?:\d+(?:\.\d+)*)?w?|py)$') {
            [string[]]$pySubArgs = [string[]]@(if (($j + 1) -lt $CmdArgs.Count) {
                $CmdArgs[($j + 1)..($CmdArgs.Count - 1)]
            })
            return (Test-PythonSerialHelperTokens -PyArgs $pySubArgs)
        }
        return $false
    }

    return $false
}

function Test-PlatformIoLightweightCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$CmdArgs = @()
    )

    $subcmd = $null
    $subIdx = -1
    for ($i = 0; $i -lt $CmdArgs.Count; $i++) {
        if (-not $CmdArgs[$i].StartsWith("-")) {
            $subcmd = $CmdArgs[$i].ToLowerInvariant()
            $subIdx = $i
            break
        }
    }

    if ($null -eq $subcmd) {
        return $true
    }

    if ($script:CrbPioLightSubcommands -contains $subcmd) {
        return $true
    }

    if ($subcmd -ne "run") {
        return $false
    }

    $targets = New-Object System.Collections.Generic.List[string]
    $hasDisableAutoClean = $false
    for ($i = $subIdx + 1; $i -lt $CmdArgs.Count; $i++) {
        $tok = $CmdArgs[$i]
        if ($tok -ieq "--disable-auto-clean") {
            $hasDisableAutoClean = $true
        }
        elseif (($tok -ceq "-t" -or $tok -ieq "--target") -and (($i + 1) -lt $CmdArgs.Count)) {
            $i++
            foreach ($part in $CmdArgs[$i].Split(',')) {
                $tp = $part.Trim().ToLowerInvariant()
                if (-not [string]::IsNullOrWhiteSpace($tp)) {
                    $targets.Add($tp)
                }
            }
        }
        elseif ($tok -imatch '^--target=(.+)$') {
            foreach ($part in $Matches[1].Split(',')) {
                $tp = $part.Trim().ToLowerInvariant()
                if (-not [string]::IsNullOrWhiteSpace($tp)) {
                    $targets.Add($tp)
                }
            }
        }
    }

    if ($targets.Count -eq 0) {
        return $false
    }

    $allAlwaysLight = $true
    foreach ($t in $targets) {
        if ($script:CrbPioAlwaysLightTargets -notcontains $t) {
            $allAlwaysLight = $false
            break
        }
    }
    if ($allAlwaysLight) {
        return $true
    }

    $allUploadOrLight = $true
    $hasNoBuild = $false
    foreach ($t in $targets) {
        if ($t -eq "nobuild") { $hasNoBuild = $true }
        if ($script:CrbPioUploadFastPathTargets -notcontains $t) {
            $allUploadOrLight = $false
            break
        }
    }
    return ($allUploadOrLight -and ($hasNoBuild -or $hasDisableAutoClean))
}

function Test-LightweightBuildCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$CommandTokens
    )

    if ($null -eq $CommandTokens -or $CommandTokens.Count -eq 0) {
        return $true
    }

    $exeRaw = $CommandTokens[0]
    if ([string]::IsNullOrWhiteSpace([string]$exeRaw)) {
        return $false
    }
    $exeBase = ([System.IO.Path]::GetFileNameWithoutExtension($exeRaw)).ToLowerInvariant()
    [string[]]$cmdArgs = @()
    if ($CommandTokens.Count -gt 1) {
        $cmdArgs = [string[]]@($CommandTokens[1..($CommandTokens.Count - 1)])
    }

    # Primary tool query (--version / --help / -h / -V before any positional subcommand; never ctest -V)
    if (Test-IsPrimaryInfoQuery -ExeBase $exeBase -CmdArgs $cmdArgs) {
        return $true
    }

    # Direct or Python/uv-launched serial-monitor flash helper (pio_hub4com_rfc2217.py)
    if ($exeRaw -imatch '(?:^|[\\/])pio_hub4com_rfc2217\.py$') {
        return $true
    }

    if ($exeBase -imatch '^(?:python(?:\d+(?:\.\d+)*)?w?|py)$') {
        if (Test-PythonSerialHelperTokens -PyArgs $cmdArgs) {
            return $true
        }
    }
    elseif ($exeBase -eq "uv") {
        if (Test-UvSerialHelperCommand -CmdArgs $cmdArgs) {
            return $true
        }
    }

    # Trivial shell echo commands (e.g. cmd /c echo ...)
    if ($script:CrbLightDirectExes -contains $exeBase) {
        return $true
    }
    if ($exeBase -eq "cmd") {
        for ($i = 0; $i -lt $cmdArgs.Count; $i++) {
            if (($cmdArgs[$i] -ieq "/c" -or $cmdArgs[$i] -ieq "/k") -and (($i + 1) -lt $cmdArgs.Count)) {
                $nextTok = $cmdArgs[$i + 1].Trim()
                if ($nextTok -imatch '^echo(\s|$)') {
                    return $true
                }
            }
        }
    }

    # Cargo clean
    if ($exeBase -eq "cargo") {
        foreach ($tok in $cmdArgs) {
            if (-not $tok.StartsWith("-")) {
                return ($tok -ieq "clean")
            }
        }
        return $false
    }

    # PlatformIO non-compiling subcommands & clean/upload fast-path targets
    if ($exeBase -in @("pio", "platformio")) {
        return (Test-PlatformIoLightweightCommand -CmdArgs $cmdArgs)
    }

    return $false
}

function Test-LightweightTestCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$CommandTokens
    )

    if ($null -eq $CommandTokens -or $CommandTokens.Count -eq 0) {
        return $true
    }

    $exeRaw = $CommandTokens[0]
    if ([string]::IsNullOrWhiteSpace([string]$exeRaw)) {
        return $false
    }
    $exeBase = ([System.IO.Path]::GetFileNameWithoutExtension($exeRaw)).ToLowerInvariant()
    [string[]]$cmdArgs = @()
    if ($CommandTokens.Count -gt 1) {
        $cmdArgs = [string[]]@($CommandTokens[1..($CommandTokens.Count - 1)])
    }

    if (Test-IsPrimaryInfoQuery -ExeBase $exeBase -CmdArgs $cmdArgs) {
        return $true
    }

    if ($script:CrbLightDirectExes -contains $exeBase) {
        return $true
    }

    if ($exeBase -eq "cmd") {
        for ($i = 0; $i -lt $cmdArgs.Count; $i++) {
            if (($cmdArgs[$i] -ieq "/c" -or $cmdArgs[$i] -ieq "/k") -and (($i + 1) -lt $cmdArgs.Count)) {
                $nextTok = $cmdArgs[$i + 1].Trim()
                if ($nextTok -imatch '^(?:echo(?:\.|\s|$)|exit(?:\s|$)|ver(?:\s|$))') {
                    return $true
                }
            }
        }
    }

    return $false
}

function Invoke-CrbBuildVmWarmup {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [int]$MinMB = 512,

        [Parameter(Mandatory = $false)]
        [int]$TargetMB = 2048,

        [Parameter(Mandatory = $false)]
        [switch]$Quiet,

        [Parameter(Mandatory = $false)]
        [Nullable[bool]]$OverrideDynamicMemoryEnabled = $null,

        [Parameter(Mandatory = $false)]
        [Nullable[int64]]$OverrideMaxMemMB = $null
    )

    $res = Invoke-VmMemoryWarmup `
        -TargetMB $TargetMB `
        -Quiet:$Quiet `
        -OverrideDynamicMemoryEnabled $OverrideDynamicMemoryEnabled `
        -OverrideMaxMemMB $OverrideMaxMemMB

    $maxDisplay = if ($null -ne $res.MaxMemMB -and $res.MaxMemMB -gt 0) {
        "$($res.MaxMemMB) MiB"
    }
    else {
        "unknown"
    }

    if ($res.Triggered -and ($res.FinalFreeCommitMB -lt $MinMB)) {
        throw "Critically low VM free commit after memory warm-up: $($res.FinalFreeCommitMB) MiB free (< $MinMB MiB minimum floor; VM TotalPhys=$($res.FinalTotalPhysMB) MiB, MaxMem=$maxDisplay). Close memory-heavy processes or increase host RAM headroom, or pass -SkipMemWarmup to bypass explicitly."
    }
    elseif ($res.Triggered -and ($res.FinalFreeCommitMB -lt $TargetMB) -and ($res.Ramped -or $res.Reason -in @('AtVmCeiling', 'WarmedBySibling', 'Stalled', 'Timeout'))) {
        if (-not $Quiet) {
            Write-Warning "VM memory warm-up achieved $($res.FinalFreeCommitMB) MiB / $TargetMB MiB free commit (TotalPhys=$($res.FinalTotalPhysMB) MiB, MaxMem=$maxDisplay); proceeding with build."
        }
    }

    return $res
}
