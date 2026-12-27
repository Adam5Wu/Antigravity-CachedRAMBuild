#Requires -Version 5.1
<#
.SYNOPSIS
    Runs any test command inside an isolated CRB <RamRoot>\tests\ RAMDisk scratch environment.

.DESCRIPTION
    - Policy-agnostic and safe in canonical clones, Git worktrees, and non-Git directories (creates zero junctions).
    - Acquires a per-process test lock under <RamRoot>\tests\.locks\ and scopes TEMP/TMP to a private
      per-run directory under <RamRoot>\tests\<userKey>\ when CRB is active (or -RamDiskRoot is passed)
      with sufficient free space (>= -MinFreeMB, default 1024 MiB).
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
    [ValidateRange(1, 1048576)]
    [int]$MinFreeMB = 1024,

    [Parameter(Mandatory = $false)]
    [switch]$NoRamTemp,

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$RamDiskRoot = "",

    [Parameter(Mandatory = $false, ValueFromRemainingArguments = $true)]
    [AllowEmptyCollection()]
    [AllowEmptyString()]
    [AllowNull()]
    [string[]]$Command = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "_RamBuildCommon.ps1")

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

function Invoke-CrbTestTargetCommand {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Executable,

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$Arguments = @(),

        [Parameter(Mandatory = $true)]
        [ref]$ExitCodeRef
    )

    $safeArgs = @()
    if ($null -ne $Arguments) {
        $safeArgs = @($Arguments)
    }
    $cmdExit = 0
    $prevEap = $ErrorActionPreference
    $workingDir = ""
    $loc = Get-Location
    if (($null -ne $loc) -and ($null -ne $loc.Provider) -and ($loc.Provider.Name -eq "FileSystem")) {
        $workingDir = if (-not [string]::IsNullOrWhiteSpace($loc.ProviderPath)) { $loc.ProviderPath } else { $loc.Path }
    }

    try {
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
                    if (-not [string]::IsNullOrWhiteSpace($workingDir)) {
                        $psi.WorkingDirectory = $workingDir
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
    }

    $ExitCodeRef.Value = $cmdExit
}

$scratchHandle = $null
$exitCode = 1
try {
    $scratchHandle = Enter-CrbTestRamScratch `
        -ProjectName $ProjectName `
        -MinFreeMB $MinFreeMB `
        -NoRamTemp:$NoRamTemp `
        -RamDiskRoot $RamDiskRoot

    Invoke-CrbTestTargetCommand -Executable $exe -Arguments $cmdArgs -ExitCodeRef ([ref]$exitCode)
}
finally {
    Exit-CrbTestRamScratch -Handle $scratchHandle
}

$global:LASTEXITCODE = $exitCode
exit $exitCode
