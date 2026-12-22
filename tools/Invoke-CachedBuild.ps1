#Requires -Version 5.1
<#
.SYNOPSIS
    Runs any project build command inside a RAMDisk-backed, ccache-accelerated, subprocess-scoped build environment.

.DESCRIPTION
    - Policy-agnostic: works on linked Git worktrees, standard Git repositories, and non-Git project folders.
    - Dormant mode: passes through cleanly to SSD builds (skipping VM memory warm-up) with a 1-line notice and dangling-junction warning if any exist.
    - Active mode: acquires per-project build serialization mutex and a per-process hard lock under <RamRoot>\builds\<projectKey>\.build-locks\, verifies config state against TOCTOU races, repairs RAMDisk layout & junctions, pools PlatformIO lib_deps, scopes TEMP/TMP/ccache/sccache/GOCACHE, upserts projects.json, and sends loopback /ipc/notify events.
    - Active-unavailable / intermediate state: fails fast unless -AllowSsdFallback is explicitly specified.
    - Streams stdout/stderr live with TTY color intact and preserves the exact child exit code.

.EXAMPLE
    & "...\Invoke-CachedBuild.ps1" -ProjectPath ".\my-feature" -- pio run

.EXAMPLE
    & "...\Invoke-CachedBuild.ps1" -- cmake --build build

.EXAMPLE
    & "...\Invoke-CachedBuild.ps1" -NoCache -- pio run
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory = $false)]
    [Alias('WorktreePath')]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$ProjectPath = "",

    [Parameter(Mandatory = $false)]
    [AllowEmptyCollection()]
    [AllowEmptyString()]
    [AllowNull()]
    [string[]]$BuildDirs = @(),

    [Parameter(Mandatory = $false)]
    [switch]$AllowSsdFallback,

    [Parameter(Mandatory = $false)]
    [switch]$NoCache,

    [Parameter(Mandatory = $false)]
    [switch]$RefreshDeps,

    [Parameter(Mandatory = $false)]
    [switch]$IsolatedDeps,

    [Parameter(Mandatory = $false)]
    [switch]$Stats,

    [Parameter(Mandatory = $false)]
    [switch]$SkipMemWarmup,

    [Parameter(Mandatory = $false)]
    [Nullable[int]]$MemWarmupTriggerMB = $null,

    [Parameter(Mandatory = $false)]
    [Nullable[int]]$MemWarmupTargetMB = $null,

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$RamDiskRoot = "",

    [Parameter(Mandatory = $false)]
    [int]$BuildLockTimeoutSec = 600,

    [Parameter(Mandatory = $false, ValueFromRemainingArguments = $true)]
    [AllowEmptyCollection()]
    [AllowEmptyString()]
    [AllowNull()]
    [string[]]$Command = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "_BuildEnvCommon.ps1")

# Strip leading "--" separator if present (PS 5.1 preserves it in ValueFromRemainingArguments)
$cmdTokens = @()
if ($null -ne $Command) {
    $cmdTokens = @($Command)
}
if ($cmdTokens.Count -gt 0 -and $cmdTokens[0] -eq "--") {
    if ($cmdTokens.Count -eq 1) {
        throw "No build command provided after '--'. Example: Invoke-CachedBuild.ps1 -- pio run"
    }
    $cmdTokens = @($cmdTokens[1..($cmdTokens.Count - 1)])
}
if ($cmdTokens.Count -eq 0 -or [string]::IsNullOrWhiteSpace([string]$cmdTokens[0])) {
    throw "No build command provided. Example: Invoke-CachedBuild.ps1 -- pio run"
}

$exe = $cmdTokens[0]
[string[]]$cmdArgs = @()
if ($cmdTokens.Count -gt 1) {
    $cmdArgs = [string[]]@($cmdTokens[1..($cmdTokens.Count - 1)])
}

$cmdSummary = ($cmdTokens -join " ")
if ($cmdSummary.Length -gt 512) {
    $cmdSummary = $cmdSummary.Substring(0, 512)
}

$shouldWarmup = (-not $SkipMemWarmup) -and (-not (Test-LightweightBuildCommand -CommandTokens $cmdTokens))

$resolvedProjectPath = Resolve-CrbCallerPath -Path $ProjectPath -ExplicitlyBound:($PSBoundParameters.ContainsKey('ProjectPath')) -ParameterName "ProjectPath"
$ramCfg = Resolve-ActiveRamConfig -RamDiskRoot $RamDiskRoot
$ctxRamArg = if (-not [string]::IsNullOrWhiteSpace([string]$ramCfg.RamRoot)) { [string]$ramCfg.RamRoot } else { "" }
$ctx = Get-ProjectRamContext -Path $resolvedProjectPath -RamDiskRoot $ctxRamArg
$stackInfo = Get-ProjectPrimaryBuildStack -ProjectRoot $ctx.ProjectRoot
$gitCfgDirs = Get-ProjectGitConfigBuildDirs -ProjectContext $ctx
Assert-SafeBuildDirs -BuildDirs $BuildDirs -ExtraDefaultBuildDirs @($ramCfg.ExtraDefaultBuildDirs) -ProjectContext $ctx -GitConfigBuildDirs $gitCfgDirs

function Invoke-CrbTargetCommand {
    param(
        [string]$WorkingDir,
        [string]$Executable,
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$Arguments = @(),
        [ref]$ExitCodeRef,
        [switch]$NoPushLocation
    )

    $safeArgs = @()
    if ($null -ne $Arguments) {
        $safeArgs = @($Arguments)
    }
    $pushedLocal = $false
    $cmdExit = 0
    $prevEap = $ErrorActionPreference
    try {
        if (-not $NoPushLocation) {
            Push-Location -LiteralPath $WorkingDir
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
                    if (-not [string]::IsNullOrWhiteSpace($WorkingDir)) {
                        $psi.WorkingDirectory = $WorkingDir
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

# Branch 1: Dormant mode (clean SSD pass-through, skip VM warm-up)
if ($ramCfg.IsDormant) {
    $prep = Prepare-ProjectBuildEnv `
        -ProjectPath $ctx.ProjectRoot `
        -BuildDirs $BuildDirs `
        -NoCache:$NoCache `
        -WarmupVmMemory:$false `
        -ProjectContext $ctx `
        -RamConfig $ramCfg `
        -StackInfo $stackInfo

    Write-Host "[cached-ram-build] Dormant mode — running build on SSD ($($ctx.ProjectRoot))." -ForegroundColor DarkGray
    $savedEnv = Save-CrbEnvSnapshot -EnvOverrides $prep.EnvOverrides
    $exitCode = 0
    try {
        Apply-CrbEnvOverrides -EnvOverrides $prep.EnvOverrides
        Invoke-CrbTargetCommand -WorkingDir $ctx.ProjectRoot -Executable $exe -Arguments $cmdArgs -ExitCodeRef ([ref]$exitCode)
    }
    finally {
        Restore-CrbEnvSnapshot -SavedEnv $savedEnv
    }
    $global:LASTEXITCODE = $exitCode
    exit $exitCode
}

# Branch 2: Active-unavailable / intermediate state
if (-not $ramCfg.IsActive) {
    $prep = Prepare-ProjectBuildEnv `
        -ProjectPath $ctx.ProjectRoot `
        -BuildDirs $BuildDirs `
        -AllowSsdFallback:$AllowSsdFallback `
        -NoCache:$NoCache `
        -WarmupVmMemory:($shouldWarmup -and $ramCfg.VmWarmupEnabled) `
        -MemWarmupTriggerMB $MemWarmupTriggerMB `
        -MemWarmupTargetMB $MemWarmupTargetMB `
        -RamDiskRoot $RamDiskRoot `
        -ProjectContext $ctx `
        -RamConfig $ramCfg `
        -StackInfo $stackInfo

    $savedEnv = Save-CrbEnvSnapshot -EnvOverrides $prep.EnvOverrides
    $exitCode = 0
    try {
        Apply-CrbEnvOverrides -EnvOverrides $prep.EnvOverrides
        Invoke-CrbTargetCommand -WorkingDir $ctx.ProjectRoot -Executable $exe -Arguments $cmdArgs -ExitCodeRef ([ref]$exitCode)
    }
    finally {
        Restore-CrbEnvSnapshot -SavedEnv $savedEnv
    }
    $global:LASTEXITCODE = $exitCode
    exit $exitCode
}

# Branch 3: Active RAMDisk mode
$ramBuildRoot = Get-ProjectRamBuildRoot -ProjectKey $ctx.ProjectKey -RamDiskRoot $ramCfg.RamRoot
$expectedRam = if ($ramCfg.IsOverride) { "" } else { [string]$ramCfg.RamRoot }
$exitCodeBox = @{ Value = 1 }

Invoke-WithProjectBuildMutex -ProjectKey $ctx.ProjectKey -DisplayId $ctx.DisplayId -TimeoutSec $BuildLockTimeoutSec -ScriptBlock {
    $lockHandle = $null
    $savedEnv = @{}
    $pushed = $false
    $localExit = 1
    $beforeStats = $null
    $prep = $null

    try {
        # Acquire hard lock BEFORE Prepare-ProjectBuildEnv so junction/libdeps setup is protected
        $lockHandle = Acquire-RamBuildLock `
            -RamBuildRoot $ramBuildRoot `
            -Kind "build" `
            -Command $cmdSummary `
            -CheckConfigActive:(-not $ramCfg.IsOverride) `
            -ExpectedRamRoot $expectedRam

        $prep = Prepare-ProjectBuildEnv `
            -ProjectPath $ctx.ProjectRoot `
            -BuildDirs $BuildDirs `
            -AllowSsdFallback:$AllowSsdFallback `
            -NoCache:$NoCache `
            -RefreshDeps:$RefreshDeps `
            -IsolatedDeps:$IsolatedDeps `
            -WarmupVmMemory:($shouldWarmup -and $ramCfg.VmWarmupEnabled) `
            -MemWarmupTriggerMB $MemWarmupTriggerMB `
            -MemWarmupTargetMB $MemWarmupTargetMB `
            -RamDiskRoot $ramCfg.RamRoot `
            -ProjectContext $ctx `
            -RamConfig $ramCfg `
            -StackInfo $stackInfo

        # Fast re-check if a slow network lib_deps pool population (> 15s) allowed Hyper-V to reclaim headroom
        if ($shouldWarmup -and $ramCfg.VmWarmupEnabled -and $prep.SlowDepsFetch) {
            $trig = if ($null -ne $MemWarmupTriggerMB) { [int]$MemWarmupTriggerMB } else { [int]$ramCfg.VmWarmupTriggerMB }
            $targ = if ($null -ne $MemWarmupTargetMB) { [int]$MemWarmupTargetMB } else { [int]$ramCfg.VmWarmupTargetMB }
            Invoke-VmMemoryWarmup -TriggerMB $trig -TargetMB $targ | Out-Null
        }

        Write-ProjectRamMeta -ProjectContext $ctx -RamBuildRoot $ramBuildRoot -Stack $stackInfo.Stack | Out-Null
        Upsert-CrbProjectEntry -ProjectContext $ctx -RamRoot $ramCfg.RamRoot -JunctionedDirs @($prep.JunctionedDirs) -Stack $stackInfo.Stack | Out-Null
        Send-CrbIpcNotify -EventName "build-start" -Payload @{
            projectKey = $ctx.ProjectKey
            pid        = $PID
            command    = $cmdSummary
        } | Out-Null

        # Save existing env vars before applying subprocess-scoped overrides
        $savedEnv = Save-CrbEnvSnapshot -EnvOverrides $prep.EnvOverrides
        Apply-CrbEnvOverrides -EnvOverrides $prep.EnvOverrides

        if ($prep.UsingRamDisk -and $prep.CcacheEnabled -and $prep.CcacheExe) {
            $beforeStats = Get-CcacheStatsMap -CcacheExe $prep.CcacheExe
        }

        Push-Location -LiteralPath $ctx.ProjectRoot
        $pushed = $true

        $localExit = 0
        Invoke-CrbTargetCommand -WorkingDir $ctx.ProjectRoot -Executable $exe -Arguments $cmdArgs -ExitCodeRef ([ref]$localExit) -NoPushLocation
        $exitCodeBox.Value = $localExit

        if ($prep.UsingRamDisk -and $prep.CcacheEnabled -and $prep.CcacheExe -and $null -ne $beforeStats) {
            $afterStats = Get-CcacheStatsMap -CcacheExe $prep.CcacheExe
            if ($null -ne $afterStats) {
                $bDirect = if ($beforeStats.ContainsKey("direct_cache_hit")) { $beforeStats["direct_cache_hit"] } else { 0L }
                $aDirect = if ($afterStats.ContainsKey("direct_cache_hit")) { $afterStats["direct_cache_hit"] } else { 0L }
                $bPre    = if ($beforeStats.ContainsKey("preprocessed_cache_hit")) { $beforeStats["preprocessed_cache_hit"] } else { 0L }
                $aPre    = if ($afterStats.ContainsKey("preprocessed_cache_hit")) { $afterStats["preprocessed_cache_hit"] } else { 0L }
                $bMiss   = if ($beforeStats.ContainsKey("cache_miss")) { $beforeStats["cache_miss"] } else { 0L }
                $aMiss   = if ($afterStats.ContainsKey("cache_miss")) { $afterStats["cache_miss"] } else { 0L }

                $hits = ($aDirect - $bDirect) + ($aPre - $bPre)
                $misses = ($aMiss - $bMiss)
                $total = $hits + $misses

                if ($total -gt 0 -or $Stats) {
                    $pct = if ($total -gt 0) { [math]::Round((100.0 * $hits) / $total, 1) } else { 0.0 }
                    $cacheKiB = if ($afterStats.ContainsKey("cache_size_kibibyte")) { $afterStats["cache_size_kibibyte"] } else { 0L }
                    $cacheMB = [math]::Round($cacheKiB / 1024.0, 1)
                    $maxMB = $prep.CcacheMaxSizeMB
                    Write-Host ("[ccache] hits: {0}/{1} ({2}%) | misses: {3} | cache: {4} MB / {5} MB" -f $hits, $total, $pct, $misses, $cacheMB, $maxMB) -ForegroundColor DarkCyan
                }
            }
        }
    }
    finally {
        if ($pushed) {
            Pop-Location
        }
        Restore-CrbEnvSnapshot -SavedEnv $savedEnv
        if ($null -ne $lockHandle) {
            Release-RamBuildLock -LockHandle $lockHandle | Out-Null
            Send-CrbIpcNotify -EventName "build-end" -Payload @{
                projectKey = $ctx.ProjectKey
                pid        = $PID
                exitCode   = $exitCodeBox.Value
            } | Out-Null
        }
    }
}

$exitCode = [int]$exitCodeBox.Value
$global:LASTEXITCODE = $exitCode
exit $exitCode
