#Requires -Version 5.1
<#
.SYNOPSIS
    Master non-elevated programmatic test runner for Antigravity-CachedRAMBuild.
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory = $false)]
    [string[]]$Only = @(),

    [Parameter(Mandatory = $false)]
    [switch]$SkipCrossPlugin
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Resolve-AgyNodeCommand {
    $cmd = Get-Command "agy-node.cmd" -ErrorAction SilentlyContinue
    if ($null -ne $cmd -and (-not [string]::IsNullOrWhiteSpace($cmd.Source)) -and [System.IO.File]::Exists($cmd.Source)) {
        return $cmd.Source
    }
    $fallback = Join-Path $env:APPDATA "Antigravity\bin\agy-node.cmd"
    if ([System.IO.File]::Exists($fallback)) {
        return $fallback
    }
    throw "agy-node.cmd was not found on PATH or at '$fallback'."
}

function Resolve-SidecarLoaderUri {
    $loaderPath = Join-Path $env:USERPROFILE ".gemini\antigravity\lib\node_modules\sidecar_sdk\register_loader.js"
    if (-not [System.IO.File]::Exists($loaderPath)) {
        throw "sidecar_sdk register_loader.js not found at '$loaderPath'."
    }
    return ([System.Uri]$loaderPath).AbsoluteUri
}

$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Warning "Run-ProgrammaticChecks.ps1 is designed to run non-elevated; running elevated is unnecessary."
}

$testsDir = $PSScriptRoot
$psExe = Join-Path $PSHOME "powershell.exe"
$agyNode = Resolve-AgyNodeCommand
$loaderUri = Resolve-SidecarLoaderUri

$allSuites = @(
    [pscustomobject]@{
        Name = "EncodingAndSyntax"
        Kind = "ps1"
        Path = Join-Path $testsDir "Test-EncodingAndSyntax.ps1"
    },
    [pscustomobject]@{
        Name = "ProjectKeyingAndJunctions"
        Kind = "ps1"
        Path = Join-Path $testsDir "Test-ProjectKeyingAndJunctions.ps1"
    },
    [pscustomobject]@{
        Name = "BuildEnvAndWarmup"
        Kind = "ps1"
        Path = Join-Path $testsDir "Test-BuildEnvAndWarmup.ps1"
    },
    [pscustomobject]@{
        Name = "ProvisionerContract"
        Kind = "ps1"
        Path = Join-Path $testsDir "Test-ProvisionerContract.ps1"
    },
    [pscustomobject]@{
        Name = "ManagerSidecar"
        Kind = "mjs"
        Path = Join-Path $testsDir "Test-ManagerSidecar.mjs"
    },
    [pscustomobject]@{
        Name = "CrossPluginSynergy"
        Kind = "ps1"
        Path = Join-Path $testsDir "Test-CrossPluginSynergy.ps1"
    },
    [pscustomobject]@{
        Name = "AgentToolingWorkflow"
        Kind = "ps1"
        Path = Join-Path $testsDir "Test-AgentToolingWorkflow.ps1"
    }
)

$onlySet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
foreach ($item in @($Only)) {
    if (-not [string]::IsNullOrWhiteSpace([string]$item)) {
        [void]$onlySet.Add(([string]$item).Trim())
    }
}

$selectedSuites = New-Object System.Collections.Generic.List[object]
foreach ($s in $allSuites) {
    if ($SkipCrossPlugin -and $s.Name -eq "CrossPluginSynergy") {
        continue
    }
    if ($onlySet.Count -gt 0 -and (-not $onlySet.Contains($s.Name))) {
        continue
    }
    $selectedSuites.Add($s)
}

if ($selectedSuites.Count -eq 0) {
    throw "No test suites matched -Only filter ($($Only -join ', '))."
}

$results = New-Object System.Collections.Generic.List[object]
$overallSw = [System.Diagnostics.Stopwatch]::StartNew()
$anyFailed = $false

foreach ($suite in $selectedSuites) {
    Write-Host ""
    Write-Host "========================================================================" -ForegroundColor Cyan
    Write-Host ("  Running Suite: {0}" -f $suite.Name) -ForegroundColor Cyan
    Write-Host "========================================================================" -ForegroundColor Cyan

    if (-not [System.IO.File]::Exists($suite.Path)) {
        Write-Host ("[FAIL] Missing test file: {0}" -f $suite.Path) -ForegroundColor Red
        $results.Add([pscustomobject]@{
            Name     = $suite.Name
            Status   = "MISSING"
            Duration = "0.00s"
            ExitCode = 1
        })
        $anyFailed = $true
        continue
    }

    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $exitCode = 1
    $prevEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        if ($suite.Kind -eq "ps1") {
            & $psExe -NoProfile -ExecutionPolicy Bypass -File $suite.Path
        }
        else {
            & $agyNode "--import=$loaderUri" --test $suite.Path
        }
        $exitCode = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
    }
    finally {
        $ErrorActionPreference = $prevEap
        $sw.Stop()
    }

    $status = if ($exitCode -eq 0) { "PASS" } else { "FAIL" }
    if ($exitCode -ne 0) {
        $anyFailed = $true
    }
    $results.Add([pscustomobject]@{
        Name     = $suite.Name
        Status   = $status
        Duration = ("{0:N2}s" -f $sw.Elapsed.TotalSeconds)
        ExitCode = $exitCode
    })

    if ($exitCode -eq 0) {
        Write-Host ("==> {0}: PASS ({1:N2}s)" -f $suite.Name, $sw.Elapsed.TotalSeconds) -ForegroundColor Green
    }
    else {
        Write-Host ("==> {0}: FAIL (exit {1}, {2:N2}s)" -f $suite.Name, $exitCode, $sw.Elapsed.TotalSeconds) -ForegroundColor Red
    }
}

$overallSw.Stop()
Write-Host ""
Write-Host "========================================================================" -ForegroundColor Cyan
Write-Host ("  Programmatic Checks Summary (Total: {0:N2}s)" -f $overallSw.Elapsed.TotalSeconds) -ForegroundColor Cyan
Write-Host "========================================================================" -ForegroundColor Cyan
$results | Format-Table -AutoSize Name, Status, Duration, ExitCode | Out-String | Write-Host

if ($anyFailed) {
    exit 1
}
exit 0
