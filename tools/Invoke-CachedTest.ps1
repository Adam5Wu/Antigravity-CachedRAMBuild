#Requires -Version 5.1
<#
.SYNOPSIS
    Runs any test command inside an isolated CRB <RamRoot>\tests\ RAMDisk scratch environment.

.DESCRIPTION
    - Policy-agnostic and safe in canonical clones, Git worktrees, and non-Git directories (creates zero junctions).
    - Acquires a per-process test lock under <RamRoot>\tests\.locks\ and scopes TEMP/TMP to a private
      per-run directory under <RamRoot>\tests\<userKey>\ when CRB is active (or -RamDiskRoot is passed)
      with sufficient free space (default 10%, configurable 5-20% via config.json build.lowSpaceWarnPct,
      or explicit -MinFreeMB override).
    - Preserves pre-existing CRB_TEST_FIXED_TEMP_DIR / AGY_TEST_FIXED_TEMP_DIR (or populates them with
      the original fixed-disk TEMP directory) and skips double-acquisition when re-entrant.
    - Falls back cleanly to system %TEMP% when dormant, unmounted, low on space, or -NoRamTemp is passed.
    - Streams stdout/stderr live with TTY color intact, forwards MSVCRT-quoted native arguments,
      preserves the exact child exit code, and cleans up the run directory and lock in finally.

.EXAMPLE
    & "...\Invoke-CachedTest.ps1" -- pytest

.EXAMPLE
    & "...\Invoke-CachedTest.ps1" -ProjectName "my-app" -MinFreeMB 512 -- node --test
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$ProjectName = "",

    [Parameter(Mandatory = $false)]
    [ValidateRange(0, 1048576)]
    [int]$MinFreeMB = 0,

    [Parameter(Mandatory = $false)]
    [switch]$NoRamTemp,

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$RamDiskRoot = "",

    [Parameter(Mandatory = $false)]
    [ValidateRange(0, 65536)]
    [int]$EstimatedRamDiskMB = 256,

    [Parameter(Mandatory = $false)]
    [ValidateRange(0, 65536)]
    [int]$AdditionalRamTargetMB = 128,

    [Parameter(Mandatory = $false)]
    [ValidateRange(0, 65536)]
    [int]$AdditionalRamMinMB = 128,

    [Parameter(Mandatory = $false)]
    [switch]$SkipMemWarmup,

    [Parameter(Mandatory = $false)]
    [switch]$AlwaysClean,

    [Parameter(Mandatory = $false, ValueFromRemainingArguments = $true)]
    [AllowEmptyCollection()]
    [AllowEmptyString()]
    [AllowNull()]
    [string[]]$Command = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "_RamBuildCommon.ps1")

if (-not (Test-Path -LiteralPath "Function:\local:Test-LightweightTestCommand")) {
    $vmLib = Join-Path $PSScriptRoot "lib\CrbVmWarmup.ps1"
    if ([System.IO.File]::Exists($vmLib)) {
        . $vmLib
    }
}

# Strip leading "--" separator if present (PS 5.1 preserves it in ValueFromRemainingArguments)
$cmdTokens = @()
if ($null -ne $Command) {
    $cmdTokens = @($Command)
}
if ($cmdTokens.Count -gt 0 -and $cmdTokens[0] -eq "--") {
    if ($cmdTokens.Count -eq 1) {
        throw "No test command provided after '--'. Example: Invoke-CachedTest.ps1 -- pytest"
    }
    $cmdTokens = @($cmdTokens[1..($cmdTokens.Count - 1)])
}
if ($cmdTokens.Count -eq 0 -or [string]::IsNullOrWhiteSpace([string]$cmdTokens[0])) {
    throw "No test command provided. Example: Invoke-CachedTest.ps1 -- pytest"
}

$exe = [string]$cmdTokens[0]
[string[]]$cmdArgs = @()
if ($cmdTokens.Count -gt 1) {
    $cmdArgs = [string[]]@($cmdTokens[1..($cmdTokens.Count - 1)])
}

$effectiveSkipWarmup = [bool]$SkipMemWarmup -or (Test-LightweightTestCommand -CommandTokens $cmdTokens)

$scratchHandle = $null
$exitCode = 1
try {
    $scratchHandle = Enter-CrbTestRamScratch `
        -ProjectName $ProjectName `
        -MinFreeMB $MinFreeMB `
        -NoRamTemp:$NoRamTemp `
        -RamDiskRoot $RamDiskRoot `
        -EstimatedRamDiskMB $EstimatedRamDiskMB `
        -AdditionalRamTargetMB $AdditionalRamTargetMB `
        -AdditionalRamMinMB $AdditionalRamMinMB `
        -SkipMemWarmup:$effectiveSkipWarmup

    Invoke-CrbTargetCommand -Executable $exe -Arguments $cmdArgs -ExitCodeRef ([ref]$exitCode) -NoPushLocation
}
finally {
    Exit-CrbTestRamScratch `
        -Handle $scratchHandle `
        -Failed:($exitCode -ne 0) `
        -ExitCode $exitCode `
        -AlwaysClean:$AlwaysClean
}

$global:LASTEXITCODE = $exitCode
exit $exitCode
