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
    if (-not [string]::IsNullOrWhiteSpace($env:AGY_NODE_PATH) -and [System.IO.File]::Exists($env:AGY_NODE_PATH)) {
        return $env:AGY_NODE_PATH
    }
    $cmd = Get-Command "agy-node.cmd" -ErrorAction SilentlyContinue
    if ($null -ne $cmd -and (-not [string]::IsNullOrWhiteSpace($cmd.Source)) -and [System.IO.File]::Exists($cmd.Source)) {
        return $cmd.Source
    }
    $fallback = Join-Path $env:APPDATA "Antigravity\bin\agy-node.cmd"
    if ([System.IO.File]::Exists($fallback)) {
        return $fallback
    }
    throw "agy-node.cmd was not found on PATH or at '$fallback' (set AGY_NODE_PATH to override)."
}

function Resolve-SidecarLoaderUri {
    $candidates = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($env:SIDECAR_SDK_LOADER)) {
        $candidates.Add($env:SIDECAR_SDK_LOADER)
    }
    if (-not [string]::IsNullOrWhiteSpace($env:ANTIGRAVITY_APP_DATA_DIR)) {
        $candidates.Add((Join-Path $env:ANTIGRAVITY_APP_DATA_DIR "lib\node_modules\sidecar_sdk\register_loader.js"))
    }
    $candidates.Add((Join-Path $env:USERPROFILE ".gemini\antigravity\lib\node_modules\sidecar_sdk\register_loader.js"))
    foreach ($lp in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($lp) -and [System.IO.File]::Exists($lp)) {
            return ([System.Uri]$lp).AbsoluteUri
        }
    }
    throw "sidecar_sdk register_loader.js was not found (checked SIDECAR_SDK_LOADER, ANTIGRAVITY_APP_DATA_DIR, and standard user path)."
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
        Name = "Registration"
        Kind = "ps1"
        Path = Join-Path $testsDir "Test-Registration.ps1"
    },
    [pscustomobject]@{
        Name    = "ManagerSidecar"
        Kind    = "mjs-glob"
        Pattern = "Test-Sidecar*.mjs"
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
    foreach ($part in ([string]$item -split ',')) {
        if (-not [string]::IsNullOrWhiteSpace($part)) {
            [void]$onlySet.Add($part.Trim())
        }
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

$savedPsModuleCache = $env:PSModuleAnalysisCachePath
$addedPsModuleCache = $false
if ([string]::IsNullOrWhiteSpace($savedPsModuleCache)) {
    $env:PSModuleAnalysisCachePath = Join-Path ([System.IO.Path]::GetTempPath()) "crb_ps_module_analysis_cache"
    $addedPsModuleCache = $true
}

$results = New-Object System.Collections.Generic.List[object]
$overallSw = [System.Diagnostics.Stopwatch]::StartNew()
$anyFailed = $false

try {

foreach ($suite in $selectedSuites) {
    Write-Host ""
    Write-Host "========================================================================" -ForegroundColor Cyan
    Write-Host ("  Running Suite: {0}" -f $suite.Name) -ForegroundColor Cyan
    Write-Host "========================================================================" -ForegroundColor Cyan

    if ($suite.Kind -eq "mjs-glob") {
        $matchedFiles = @(Get-ChildItem -LiteralPath $testsDir -Filter $suite.Pattern -File -ErrorAction SilentlyContinue | Sort-Object Name)
        if ($matchedFiles.Count -eq 0) {
            Write-Host ("[FAIL] Missing test files matching: {0}" -f (Join-Path $testsDir $suite.Pattern)) -ForegroundColor Red
            $results.Add([pscustomobject]@{
                Name     = $suite.Name
                Status   = "MISSING"
                Duration = "0.00s"
                ExitCode = 1
            })
            $anyFailed = $true
            continue
        }
    }
    elseif (-not [System.IO.File]::Exists($suite.Path)) {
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
    $sawSkip = $false
    $sawPassOrFail = $false
    $prevEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        if ($suite.Kind -eq "ps1") {
            & $psExe -NoProfile -ExecutionPolicy Bypass -File $suite.Path 2>&1 | ForEach-Object {
                $line = $_.ToString()
                if ($line -match '^\[SKIP\]') { $sawSkip = $true }
                if ($line -match '^\[(PASS|FAIL)\]') { $sawPassOrFail = $true }
                Write-Host $line
            }
            $exitCode = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
        }
        elseif ($suite.Kind -eq "mjs-glob") {
            $exitCode = 0
            foreach ($mf in $matchedFiles) {
                Write-Host ("  -> {0}" -f $mf.Name) -ForegroundColor DarkCyan
                & $agyNode "--import=$loaderUri" --test $mf.FullName 2>&1 | ForEach-Object {
                    Write-Host $_.ToString()
                }
                $subExit = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
                if ($subExit -ne 0) {
                    $exitCode = $subExit
                }
            }
        }
        else {
            & $agyNode "--import=$loaderUri" --test $suite.Path 2>&1 | ForEach-Object {
                Write-Host $_.ToString()
            }
            $exitCode = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
        }
    }
    finally {
        $ErrorActionPreference = $prevEap
        $sw.Stop()
    }

    $status = if ($exitCode -ne 0) {
        "FAIL"
    }
    elseif ($sawSkip -and (-not $sawPassOrFail)) {
        "SKIP"
    }
    else {
        "PASS"
    }
    if ($exitCode -ne 0) {
        $anyFailed = $true
    }
    $results.Add([pscustomobject]@{
        Name     = $suite.Name
        Status   = $status
        Duration = ("{0:N2}s" -f $sw.Elapsed.TotalSeconds)
        ExitCode = $exitCode
    })

    if ($status -eq "PASS") {
        Write-Host ("==> {0}: PASS ({1:N2}s)" -f $suite.Name, $sw.Elapsed.TotalSeconds) -ForegroundColor Green
    }
    elseif ($status -eq "SKIP") {
        Write-Host ("==> {0}: SKIP ({1:N2}s)" -f $suite.Name, $sw.Elapsed.TotalSeconds) -ForegroundColor Yellow
    }
    else {
        Write-Host ("==> {0}: FAIL (exit {1}, {2:N2}s)" -f $suite.Name, $exitCode, $sw.Elapsed.TotalSeconds) -ForegroundColor Red
    }
}

$overallSw.Stop()
}
finally {
    if ($addedPsModuleCache) {
        Remove-Item Env:\PSModuleAnalysisCachePath -ErrorAction SilentlyContinue
    }
    elseif ($null -ne $savedPsModuleCache) {
        $env:PSModuleAnalysisCachePath = $savedPsModuleCache
    }
}
Write-Host ""
Write-Host "========================================================================" -ForegroundColor Cyan
Write-Host ("  Programmatic Checks Summary (Total: {0:N2}s)" -f $overallSw.Elapsed.TotalSeconds) -ForegroundColor Cyan
Write-Host "========================================================================" -ForegroundColor Cyan
$results | Format-Table -AutoSize Name, Status, Duration, ExitCode | Out-String | Write-Host

if ($anyFailed) {
    exit 1
}
exit 0
