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
    [switch]$SkipCrossPlugin,

    [Parameter(Mandatory = $false)]
    [int]$MaxParallel = 0,

    [Parameter(Mandatory = $false)]
    [Alias('Sequential')]
    [switch]$Serial,

    [Parameter(Mandatory = $false)]
    [string]$JsonReport = "",

    [Parameter(Mandatory = $false)]
    [switch]$CiOnly,

    [Parameter(Mandatory = $false)]
    [switch]$QuietPass,

    [Parameter(Mandatory = $false)]
    [ValidateSet('shuffle', 'reverse', 'canonical')]
    [string]$Order = 'shuffle',

    [Parameter(Mandatory = $false)]
    [Nullable[int]]$OrderSeed = $null,

    [Parameter(Mandatory = $false)]
    [switch]$NoRamTemp,

    [Parameter(Mandatory = $false)]
    [switch]$FailFast
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. (Join-Path (Split-Path -Parent $PSScriptRoot) "shared\ps\TestEnvResolvers.ps1")
. (Join-Path $PSScriptRoot "lib\TestResolvers.ps1")

function Write-UnitSummaryLine {
    param(
        [string]$Name,
        [string]$Status,
        [double]$DurationSeconds,
        [int]$ExitCode
    )

    if ($Status -eq "PASS") {
        Write-Host ("==> {0}: PASS ({1:N2}s)" -f $Name, $DurationSeconds) -ForegroundColor Green
    }
    elseif ($Status -eq "SKIP") {
        Write-Host ("==> {0}: SKIP ({1:N2}s)" -f $Name, $DurationSeconds) -ForegroundColor Yellow
    }
    else {
        Write-Host ("==> {0}: FAIL (exit {1}, {2:N2}s)" -f $Name, $ExitCode, $DurationSeconds) -ForegroundColor Red
    }
}

$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Warning "Run-ProgrammaticChecks.ps1 is designed to run non-elevated; running elevated is unnecessary."
}

$testsDir = $PSScriptRoot
$psExe = Join-Path $PSHOME "powershell.exe"
$concurrencyLibPath = Join-Path $testsDir "lib\TestConcurrency.ps1"
if (-not [System.IO.File]::Exists($concurrencyLibPath)) {
    throw "Required test concurrency helper not found: '$concurrencyLibPath'."
}

$allUnits = @(
    [pscustomobject]@{
        Name       = "ProjectKeyingAndJunctions"
        Kind       = "ps1"
        Group      = ""
        Path       = Join-Path $testsDir "Test-ProjectKeyingAndJunctions.ps1"
        Weight     = 125
        DriveQuota = 2
        CiSafe     = $true
    },
    [pscustomobject]@{
        Name       = "AgentToolingWorkflow"
        Kind       = "ps1"
        Group      = ""
        Path       = Join-Path $testsDir "Test-AgentToolingWorkflow.ps1"
        Weight     = 95
        DriveQuota = 1
        CiSafe     = $false
    },
    [pscustomobject]@{
        Name       = "CrossPluginSynergy"
        Kind       = "ps1"
        Group      = ""
        Path       = Join-Path $testsDir "Test-CrossPluginSynergy.ps1"
        Weight     = 80
        DriveQuota = 2
        CiSafe     = $false
    },
    [pscustomobject]@{
        Name       = "BuildEnvAndWarmup"
        Kind       = "ps1"
        Group      = ""
        Path       = Join-Path $testsDir "Test-BuildEnvAndWarmup.ps1"
        Weight     = 65
        DriveQuota = 2
        CiSafe     = $true
    },
    [pscustomobject]@{
        Name       = "ProvisionerContract"
        Kind       = "ps1"
        Group      = ""
        Path       = Join-Path $testsDir "Test-ProvisionerContract.ps1"
        Weight     = 55
        DriveQuota = 2
        CiSafe     = $true
    },
    [pscustomobject]@{
        Name       = "SidecarActionsCore"
        Kind       = "mjs"
        Group      = "ManagerSidecar"
        Path       = Join-Path $testsDir "Test-SidecarActionsCore.mjs"
        Weight     = 45
        DriveQuota = 2
        CiSafe     = $false
    },
    [pscustomobject]@{
        Name       = "SidecarMigrationAndTrust"
        Kind       = "mjs"
        Group      = "ManagerSidecar"
        Path       = Join-Path $testsDir "Test-SidecarMigrationAndTrust.mjs"
        Weight     = 45
        DriveQuota = 2
        CiSafe     = $false
    },
    [pscustomobject]@{
        Name       = "SidecarStateAndLocks"
        Kind       = "mjs"
        Group      = "ManagerSidecar"
        Path       = Join-Path $testsDir "Test-SidecarStateAndLocks.mjs"
        Weight     = 40
        DriveQuota = 1
        CiSafe     = $false
    },
    [pscustomobject]@{
        Name       = "SidecarUi"
        Kind       = "mjs"
        Group      = "ManagerSidecar"
        Path       = Join-Path $testsDir "Test-SidecarUi.mjs"
        Weight     = 40
        DriveQuota = 0
        CiSafe     = $false
    },
    [pscustomobject]@{
        Name       = "BrowserUi"
        Kind       = "mjs"
        Group      = "ManagerSidecar"
        Path       = Join-Path $testsDir "Test-BrowserUi.mjs"
        Weight     = 30
        DriveQuota = 1
        CiSafe     = $true
    },
    [pscustomobject]@{
        Name       = "SidecarSecurity"
        Kind       = "mjs"
        Group      = "ManagerSidecar"
        Path       = Join-Path $testsDir "Test-SidecarSecurity.mjs"
        Weight     = 25
        DriveQuota = 1
        CiSafe     = $false
    },
    [pscustomobject]@{
        Name       = "SidecarInstaller"
        Kind       = "mjs"
        Group      = "ManagerSidecar"
        Path       = Join-Path $testsDir "Test-SidecarInstaller.mjs"
        Weight     = 20
        DriveQuota = 2
        CiSafe     = $false
    },
    [pscustomobject]@{
        Name       = "Registration"
        Kind       = "ps1"
        Group      = ""
        Path       = Join-Path $testsDir "Test-Registration.ps1"
        Weight     = 12
        DriveQuota = 0
        CiSafe     = $true
    },
    [pscustomobject]@{
        Name       = "BuildProvisionerRelease"
        Kind       = "ps1"
        Group      = ""
        Path       = Join-Path $testsDir "Test-BuildProvisionerRelease.ps1"
        Weight     = 10
        DriveQuota = 0
        CiSafe     = $true
    },
    [pscustomobject]@{
        Name       = "EncodingAndSyntax"
        Kind       = "ps1"
        Group      = ""
        Path       = Join-Path $testsDir "Test-EncodingAndSyntax.ps1"
        Weight     = 8
        DriveQuota = 0
        CiSafe     = $true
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

$selectedUnits = New-Object 'System.Collections.Generic.List[object]'
foreach ($u in $allUnits) {
    if ($CiOnly -and (-not $u.CiSafe)) {
        continue
    }
    if ($SkipCrossPlugin -and $u.Name -eq "CrossPluginSynergy") {
        continue
    }
    if ($onlySet.Count -gt 0) {
        $stem = [System.IO.Path]::GetFileNameWithoutExtension($u.Path)
        $matched = $onlySet.Contains($u.Name) -or
            ((-not [string]::IsNullOrWhiteSpace($u.Group)) -and $onlySet.Contains($u.Group)) -or
            $onlySet.Contains($stem)
        if (-not $matched) {
            continue
        }
    }
    $selectedUnits.Add($u)
}

if ($selectedUnits.Count -eq 0) {
    throw "No test suites matched -Only filter ($($Only -join ', '))."
}

$savedPsModuleCache = [Environment]::GetEnvironmentVariable("PSModuleAnalysisCachePath", "Process")
$savedDrivePool = [Environment]::GetEnvironmentVariable("CRB_TEST_DRIVE_POOL", "Process")
$savedTestOrder = [Environment]::GetEnvironmentVariable("AGY_TEST_ORDER", "Process")
$savedTestSeed = [Environment]::GetEnvironmentVariable("AGY_TEST_SEED", "Process")
$savedTestBrowser = [Environment]::GetEnvironmentVariable("ANTIGRAVITY_TEST_BROWSER", "Process")

$results = New-Object 'System.Collections.Generic.List[object]'
$runnableUnits = New-Object 'System.Collections.Generic.List[object]'
$anyFailed = $false
$missingStop = $false
$orderCfg = $null
$ramScratchHandle = $null
$tempLogPaths = New-Object 'System.Collections.Generic.List[string]'
$slotCachePaths = New-Object 'System.Collections.Generic.List[string]'
$runningWorkers = New-Object 'System.Collections.Generic.List[object]'
$overallSw = [System.Diagnostics.Stopwatch]::StartNew()

try {
    $orderCfg = Resolve-TestOrderConfig `
        -Order $Order `
        -OrderExplicit:($PSBoundParameters.ContainsKey('Order')) `
        -OrderSeed $OrderSeed `
        -SeedExplicit:($PSBoundParameters.ContainsKey('OrderSeed')) `
        -Quiet:$QuietPass

    $ramScratchHandle = Enter-TestRamScratch `
        -ProjectName 'Antigravity-CachedRAMBuild' `
        -NoRamTemp:($NoRamTemp -or $CiOnly) `
        -Quiet:$QuietPass

    $orderedSelected = if ($Serial) {
        @(Get-OrderedTestItems -Items ($selectedUnits.ToArray()) -Mode $orderCfg.Mode -Seed $orderCfg.Seed -Salt 'crb-outer')
    }
    else {
        @($selectedUnits | Sort-Object -Property Weight -Descending)
    }

    foreach ($u in $orderedSelected) {
        if (-not [System.IO.File]::Exists($u.Path)) {
            Write-Host ("[FAIL] Missing test file: {0}" -f $u.Path) -ForegroundColor Red
            $results.Add([pscustomobject]@{
                Name        = $u.Name
                Status      = "MISSING"
                Duration    = "0.00s"
                DurationSec = 0.0
                ExitCode    = 1
                Weight      = $u.Weight
            })
            $anyFailed = $true
            if ($FailFast) {
                $missingStop = $true
                break
            }
            continue
        }
        $runnableUnits.Add($u)
    }

    $agyNode = $null
    $loaderUri = $null
    $browserExe = $null
    $repoRoot = Split-Path -Parent $PSScriptRoot
    if ((-not $missingStop) -and (@($runnableUnits | Where-Object { $_.Kind -eq "mjs" })).Count -gt 0) {
        $agyNode = Resolve-AgyNodeCommand -AllowSystemNodeFallback
        $loaderUri = Resolve-SidecarSdkLoaderOrMockUri -RepoRoot $repoRoot -ForceMock:$CiOnly
    }
    if ((-not $missingStop) -and (@($runnableUnits | Where-Object { $_.Name -eq "BrowserUi" })).Count -gt 0) {
        $browserExe = Resolve-ChromiumCommand -Optional
        if ([string]::IsNullOrWhiteSpace($browserExe)) {
            if ($CiOnly -or $env:CI -eq 'true' -or $env:GITHUB_ACTIONS -eq 'true') {
                throw "No Chromium/Chrome/Edge executable found for BrowserUi in CI."
            }
            Write-Host "[SKIP] BrowserUi: no local Chromium/Chrome/Edge executable found." -ForegroundColor Yellow
            $results.Add([pscustomobject]@{
                Name        = "BrowserUi"
                Status      = "SKIP"
                Duration    = "0.00s"
                DurationSec = 0.0
                ExitCode    = 0
                Weight      = 30
            })
            $runnableUnits = New-Object 'System.Collections.Generic.List[object]' ([object[]]@($runnableUnits | Where-Object { $_.Name -ne "BrowserUi" }))
        }
        else {
            [Environment]::SetEnvironmentVariable("ANTIGRAVITY_TEST_BROWSER", $browserExe, "Process")
        }
    }

    # Clear inherited CRB_TEST_DRIVE_POOL before dot-sourcing/probing upfront drive letters.
    [Environment]::SetEnvironmentVariable("CRB_TEST_DRIVE_POOL", $null, "Process")
    . $concurrencyLibPath

    if ((-not $missingStop) -and $runnableUnits.Count -gt 0) {
        $needsDrives = (@($runnableUnits | Where-Object { $_.DriveQuota -gt 0 })).Count -gt 0
        $maxUnitDriveQuota = 0
        foreach ($u in $runnableUnits) {
            if ($u.DriveQuota -gt $maxUnitDriveQuota) {
                $maxUnitDriveQuota = $u.DriveQuota
            }
        }

        $freeDrivePool = New-Object 'System.Collections.Generic.List[string]'
        if ($needsDrives) {
            foreach ($ltr in @(Get-FreeTestDriveLetters -All)) {
                $freeDrivePool.Add([string]$ltr)
            }
            if ($freeDrivePool.Count -eq 0) {
                throw "No free drive letters available for selected suites requiring DriveQuota > 0."
            }
            if ($freeDrivePool.Count -lt $maxUnitDriveQuota) {
                throw ("Insufficient free drive letters ({0} available: {1}) for maximum required DriveQuota ({2})." -f $freeDrivePool.Count, ($freeDrivePool -join ", "), $maxUnitDriveQuota)
            }
        }

        $runId = [Guid]::NewGuid().ToString("N").Substring(0, 8)
        $tempRoot = [System.IO.Path]::GetTempPath()

        if ($Serial) {
            $effectiveMaxParallel = 1
            $serialCachePath = Join-Path $tempRoot ("crb_ps_module_cache_{0}_slot_0" -f $runId)
            $slotCachePaths.Add($serialCachePath)
            [Environment]::SetEnvironmentVariable("PSModuleAnalysisCachePath", $serialCachePath, "Process")

            foreach ($unit in $runnableUnits) {
                Write-Host ""
                Write-Host "========================================================================" -ForegroundColor Cyan
                Write-Host ("  Running Suite: {0}" -f $unit.Name) -ForegroundColor Cyan
                Write-Host "========================================================================" -ForegroundColor Cyan

                if ($unit.DriveQuota -gt 0 -and $freeDrivePool.Count -lt $unit.DriveQuota) {
                    throw ("Insufficient free drive letters ({0} available) for '{1}' (DriveQuota {2})." -f $freeDrivePool.Count, $unit.Name, $unit.DriveQuota)
                }

                $leasedDrives = @()
                if ($unit.DriveQuota -gt 0) {
                    $leasedDrives = [string[]]@($freeDrivePool.GetRange(0, $unit.DriveQuota))
                    $freeDrivePool.RemoveRange(0, $unit.DriveQuota)
                    [Environment]::SetEnvironmentVariable("CRB_TEST_DRIVE_POOL", ($leasedDrives -join ","), "Process")
                }
                else {
                    [Environment]::SetEnvironmentVariable("CRB_TEST_DRIVE_POOL", $null, "Process")
                }

                $sw = [System.Diagnostics.Stopwatch]::StartNew()
                $exitCode = 1
                $scanState = @{ Skip = $false; PassOrFail = $false }
                $prevEap = $ErrorActionPreference
                try {
                    $ErrorActionPreference = "Continue"
                    if ($unit.Kind -eq "ps1") {
                        & $psExe -NoProfile -ExecutionPolicy Bypass -File $unit.Path 2>&1 | ForEach-Object {
                            $line = $_.ToString()
                            if ($line -match '^\[SKIP\]') { $scanState.Skip = $true }
                            if ($line -match '^\[(PASS|FAIL)\]') { $scanState.PassOrFail = $true }
                            Write-Host $line
                        }
                        $exitCode = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
                    }
                    else {
                        & $agyNode "--import=$loaderUri" --test $unit.Path 2>&1 | ForEach-Object {
                            Write-Host $_.ToString()
                        }
                        $exitCode = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
                    }
                }
                finally {
                    $ErrorActionPreference = $prevEap
                    $sw.Stop()
                    [Environment]::SetEnvironmentVariable("CRB_TEST_DRIVE_POOL", $null, "Process")
                    foreach ($d in $leasedDrives) {
                        $freeDrivePool.Add($d)
                    }
                }

                $status = if ($exitCode -ne 0) {
                    "FAIL"
                }
                elseif ($unit.Kind -eq "ps1" -and $scanState.Skip -and (-not $scanState.PassOrFail)) {
                    "SKIP"
                }
                else {
                    "PASS"
                }
                if ($status -eq "FAIL") {
                    $anyFailed = $true
                }

                $durationSec = $sw.Elapsed.TotalSeconds
                $results.Add([pscustomobject]@{
                    Name        = $unit.Name
                    Status      = $status
                    Duration    = ("{0:N2}s" -f $durationSec)
                    DurationSec = $durationSec
                    ExitCode    = $exitCode
                    Weight      = $unit.Weight
                })

                Write-UnitSummaryLine -Name $unit.Name -Status $status -DurationSeconds $durationSec -ExitCode $exitCode
                if ($FailFast -and $status -eq "FAIL") {
                    break
                }
            }
        }
        else {
            $effectiveMaxParallel = if ($MaxParallel -gt 0) {
                $MaxParallel
            }
            else {
                [Math]::Min([Environment]::ProcessorCount, 6)
            }
            if ($effectiveMaxParallel -lt 1) {
                $effectiveMaxParallel = 1
            }
            if ($MaxParallel -le 0 -and $needsDrives) {
                $effectiveMaxParallel = [Math]::Min($effectiveMaxParallel, [Math]::Max(1, $freeDrivePool.Count))
            }

            $availableSlots = New-Object 'System.Collections.Generic.List[int]'
            for ($slotIdx = 0; $slotIdx -lt $effectiveMaxParallel; $slotIdx++) {
                $availableSlots.Add($slotIdx)
                $slotCachePaths.Add((Join-Path $tempRoot ("crb_ps_module_cache_{0}_slot_{1}" -f $runId, $slotIdx)))
            }

            $pendingUnits = New-Object 'System.Collections.Generic.List[object]'
            foreach ($u in $runnableUnits) {
                $pendingUnits.Add($u)
            }

            $utf8Read = New-Object System.Text.UTF8Encoding($false)
            $stopScheduling = $false

            Write-Host ("Parallel mode: MaxParallel={0}, Units={1}, FreeDrives={2}" -f $effectiveMaxParallel, $pendingUnits.Count, ($(if ($needsDrives) { $freeDrivePool -join "," } else { "n/a" }))) -ForegroundColor Cyan

            while ($runningWorkers.Count -gt 0 -or ((-not $stopScheduling) -and $pendingUnits.Count -gt 0)) {
                while ((-not $stopScheduling) -and $availableSlots.Count -gt 0 -and $pendingUnits.Count -gt 0) {
                    $pickedIndex = -1
                    for ($i = 0; $i -lt $pendingUnits.Count; $i++) {
                        if ($pendingUnits[$i].DriveQuota -le $freeDrivePool.Count) {
                            $pickedIndex = $i
                            break
                        }
                    }

                    if ($pickedIndex -lt 0) {
                        if ($runningWorkers.Count -eq 0) {
                            throw ("Insufficient free drive letters ({0} available: {1}) to launch remaining unit '{2}' (DriveQuota {3})." -f $freeDrivePool.Count, ($freeDrivePool -join ", "), $pendingUnits[0].Name, $pendingUnits[0].DriveQuota)
                        }
                        break
                    }

                    $unit = $pendingUnits[$pickedIndex]
                    $pendingUnits.RemoveAt($pickedIndex)

                    $slotId = $availableSlots[0]
                    $availableSlots.RemoveAt(0)

                    $leasedDrives = @()
                    if ($unit.DriveQuota -gt 0) {
                        $leasedDrives = [string[]]@($freeDrivePool.GetRange(0, $unit.DriveQuota))
                        $freeDrivePool.RemoveRange(0, $unit.DriveQuota)
                    }

                    $logPath = Join-Path $tempRoot ("crb_test_worker_{0}_{1}_{2}.log" -f $runId, $slotId, $unit.Name)
                    $tempLogPaths.Add($logPath)

                    $innerCmd = if ($unit.Kind -eq "ps1") {
                        '"{0}" -NoProfile -ExecutionPolicy Bypass -File "{1}" < nul > "{2}" 2>&1' -f $psExe, $unit.Path, $logPath
                    }
                    else {
                        '"{0}" "--import={1}" --test "{2}" < nul > "{3}" 2>&1' -f $agyNode, $loaderUri, $unit.Path, $logPath
                    }

                    $psi = New-Object System.Diagnostics.ProcessStartInfo
                    $psi.FileName = "cmd.exe"
                    $psi.Arguments = '/d /s /c "{0}"' -f $innerCmd
                    $psi.UseShellExecute = $false
                    $psi.CreateNoWindow = $true
                    $psi.WorkingDirectory = $testsDir
                    $psi.EnvironmentVariables["PSModuleAnalysisCachePath"] = $slotCachePaths[$slotId]
                    $psi.EnvironmentVariables["AGY_TEST_ORDER"] = $orderCfg.Mode
                    $psi.EnvironmentVariables["AGY_TEST_SEED"] = [string]$orderCfg.Seed
                    if ($leasedDrives.Count -gt 0) {
                        $psi.EnvironmentVariables["CRB_TEST_DRIVE_POOL"] = ($leasedDrives -join ",")
                    }
                    elseif ($psi.EnvironmentVariables.ContainsKey("CRB_TEST_DRIVE_POOL")) {
                        $psi.EnvironmentVariables.Remove("CRB_TEST_DRIVE_POOL")
                    }

                    $proc = New-Object System.Diagnostics.Process
                    $proc.StartInfo = $psi
                    $started = $false
                    try {
                        $started = $proc.Start()
                    }
                    catch {
                        $proc.Dispose()
                        foreach ($d in $leasedDrives) { $freeDrivePool.Add($d) }
                        $availableSlots.Add($slotId)
                        throw
                    }
                    if (-not $started) {
                        $proc.Dispose()
                        foreach ($d in $leasedDrives) { $freeDrivePool.Add($d) }
                        $availableSlots.Add($slotId)
                        throw "Failed to start worker process for '$($unit.Name)'."
                    }

                    $driveLabel = if ($leasedDrives.Count -gt 0) { $leasedDrives -join "," } else { "none" }
                    Write-Host ("[START] {0} (drives: {1})" -f $unit.Name, $driveLabel) -ForegroundColor DarkCyan

                    $runningWorkers.Add([pscustomobject]@{
                        Unit         = $unit
                        Process      = $proc
                        SlotId       = $slotId
                        LeasedDrives = $leasedDrives
                        LogPath      = $logPath
                        Stopwatch    = [System.Diagnostics.Stopwatch]::StartNew()
                        Disposed     = $false
                    })
                }

                if ($runningWorkers.Count -gt 0) {
                    $completedList = New-Object 'System.Collections.Generic.List[object]'
                    foreach ($w in $runningWorkers) {
                        if ($w.Process.HasExited) {
                            $completedList.Add($w)
                        }
                    }

                    if ($completedList.Count -eq 0) {
                        Start-Sleep -Milliseconds 100
                        foreach ($w in $runningWorkers) {
                            if ($w.Process.HasExited) {
                                $completedList.Add($w)
                            }
                        }
                    }

                    foreach ($w in $completedList) {
                        $w.Stopwatch.Stop()
                        $w.Process.WaitForExit()
                        $exitCode = [int]$w.Process.ExitCode
                        $w.Process.Dispose()
                        $w.Disposed = $true
                        [void]$runningWorkers.Remove($w)

                        foreach ($d in $w.LeasedDrives) {
                            $freeDrivePool.Add($d)
                        }
                        $availableSlots.Add($w.SlotId)
                        $availableSlots.Sort()

                        $logText = ""
                        if ([System.IO.File]::Exists($w.LogPath)) {
                            $logText = [System.IO.File]::ReadAllText($w.LogPath, $utf8Read)
                            try {
                                [System.IO.File]::Delete($w.LogPath)
                            }
                            catch {}
                        }

                        $sawSkip = $false
                        $sawPassOrFail = $false
                        if ($w.Unit.Kind -eq "ps1" -and (-not [string]::IsNullOrEmpty($logText))) {
                            foreach ($line in ($logText -split "\r?\n")) {
                                if ($line -match '^\[SKIP\]') { $sawSkip = $true }
                                if ($line -match '^\[(PASS|FAIL)\]') { $sawPassOrFail = $true }
                            }
                        }

                        $status = if ($exitCode -ne 0) {
                            "FAIL"
                        }
                        elseif ($w.Unit.Kind -eq "ps1" -and $sawSkip -and (-not $sawPassOrFail)) {
                            "SKIP"
                        }
                        else {
                            "PASS"
                        }

                        if ($status -eq "FAIL") {
                            $anyFailed = $true
                            if ($FailFast) {
                                $stopScheduling = $true
                            }
                        }

                        $durationSec = $w.Stopwatch.Elapsed.TotalSeconds
                        $results.Add([pscustomobject]@{
                            Name        = $w.Unit.Name
                            Status      = $status
                            Duration    = ("{0:N2}s" -f $durationSec)
                            DurationSec = $durationSec
                            ExitCode    = $exitCode
                            Weight      = $w.Unit.Weight
                        })

                        if ((-not $QuietPass) -or ($status -eq "FAIL")) {
                            Write-Host ""
                            Write-Host "========================================================================" -ForegroundColor Cyan
                            Write-Host ("  Suite Output: {0}" -f $w.Unit.Name) -ForegroundColor Cyan
                            Write-Host "========================================================================" -ForegroundColor Cyan
                            if (-not [string]::IsNullOrEmpty($logText)) {
                                Write-Host ($logText.TrimEnd("`r", "`n"))
                            }
                        }
                        Write-UnitSummaryLine -Name $w.Unit.Name -Status $status -DurationSeconds $durationSec -ExitCode $exitCode
                    }
                }
            }
        }
    }
}
finally {
    $overallSw.Stop()

    foreach ($w in $runningWorkers) {
        if (-not $w.Disposed) {
            try {
                if (-not $w.Process.HasExited) {
                    $w.Process.WaitForExit()
                }
            }
            catch {}
            try {
                $w.Process.Dispose()
            }
            catch {}
            $w.Disposed = $true
        }
    }

    foreach ($lp in $tempLogPaths) {
        if ([System.IO.File]::Exists($lp)) {
            Remove-Item -LiteralPath $lp -Force -ErrorAction SilentlyContinue
        }
    }

    foreach ($cp in $slotCachePaths) {
        if ([System.IO.File]::Exists($cp)) {
            Remove-Item -LiteralPath $cp -Force -ErrorAction SilentlyContinue
        }
        elseif ([System.IO.Directory]::Exists($cp)) {
            Remove-Item -LiteralPath $cp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    [Environment]::SetEnvironmentVariable("PSModuleAnalysisCachePath", $savedPsModuleCache, "Process")
    [Environment]::SetEnvironmentVariable("CRB_TEST_DRIVE_POOL", $savedDrivePool, "Process")
    [Environment]::SetEnvironmentVariable("AGY_TEST_ORDER", $savedTestOrder, "Process")
    [Environment]::SetEnvironmentVariable("AGY_TEST_SEED", $savedTestSeed, "Process")
    [Environment]::SetEnvironmentVariable("ANTIGRAVITY_TEST_BROWSER", $savedTestBrowser, "Process")

    if ($null -ne $ramScratchHandle) {
        Exit-TestRamScratch -Handle $ramScratchHandle -Quiet:$QuietPass
    }
}

$wallSec = $overallSw.Elapsed.TotalSeconds
$sumSuiteSec = 0.0
foreach ($r in $results) {
    $sumSuiteSec += $r.DurationSec
}
$speedup = if ($wallSec -gt 0.0) { $sumSuiteSec / $wallSec } else { 1.0 }

Write-Host ""
Write-Host "========================================================================" -ForegroundColor Cyan
Write-Host ("  Programmatic Checks Summary (Wall: {0:N2}s, Sum: {1:N2}s, Speedup: {2:N2}x)" -f $wallSec, $sumSuiteSec, $speedup) -ForegroundColor Cyan
Write-Host "========================================================================" -ForegroundColor Cyan
if ($anyFailed -and $null -ne $orderCfg) {
    Write-Host ("[ORDER] Mode={0} Seed={1} (replay: {2})" -f $orderCfg.Mode, $orderCfg.Seed, $orderCfg.ReplayArgs) -ForegroundColor Cyan
}

$perfRows = @(
    foreach ($r in $results) {
        $isPass = ($r.Status -eq "PASS")
        $isSkip = ($r.Status -eq "SKIP")
        [pscustomobject]@{
            Name           = $r.Name
            Status         = $r.Status
            ElapsedSeconds = $r.DurationSec
            Details        = ("exit={0}" -f $r.ExitCode)
            Passed         = if ($isPass) { 1 } else { 0 }
            Failed         = if ((-not $isPass) -and (-not $isSkip)) { 1 } else { 0 }
            Skipped        = if ($isSkip) { 1 } else { 0 }
        }
    }
)
$effOrderMode = if ($null -ne $orderCfg) { $orderCfg.Mode } else { $Order.ToLowerInvariant() }
$effOrderSeed = if ($null -ne $orderCfg) { $orderCfg.Seed } else { $OrderSeed }
$null = Write-PerfBudgetSummary `
    -Results $perfRows `
    -TotalBudgetSeconds 180.0 `
    -SuiteBudgetSeconds 30.0 `
    -TotalElapsedSeconds $wallSec `
    -JsonReport $JsonReport `
    -OrderMode $effOrderMode `
    -OrderSeed $effOrderSeed `
    -QuietPass:$QuietPass

if ($anyFailed) {
    exit 1
}
exit 0
