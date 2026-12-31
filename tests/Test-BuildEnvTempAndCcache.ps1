#Requires -Version 5.1
<#
.SYNOPSIS
    Tests PlatformIO libdeps pooling & lazy GC, CrbTestEnv RAM scratch lifecycle (incl. publish-then-check
    via Write-FileAtomicUtf8), TOCTOU-safe orphan GC with fail-closed invalid/corrupt lock handling,
    Invoke-CachedBuild omitted Command / -NoCache parity (incl. RUSTC_WRAPPER), and Dormant/Active exit codes.
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$toolsDir = Join-Path $repoRoot "tools"
$buildEnvScript = Join-Path $toolsDir "_BuildEnvCommon.ps1"

. (Join-Path $PSScriptRoot "lib\TestConcurrency.ps1")
. (Join-Path $PSScriptRoot "lib\TestRunspace.ps1")
. (Join-Path $PSScriptRoot "lib\TestAssertions.ps1")
. (Join-Path $PSScriptRoot "lib\TestResolvers.ps1")
Initialize-CrbTestCounters

$savedAppData = $env:ANTIGRAVITY_APP_DATA_DIR
$savedCrbData = $env:CACHED_RAM_BUILD_DATA_DIR
$savedExecData = $env:ANTIGRAVITY_EXECUTABLE_DATA_DIR
$savedTemp = $env:TEMP
$savedTmp = $env:TMP
$savedAgyFixedTemp = $env:AGY_TEST_FIXED_TEMP_DIR
$savedCrbFixedTemp = $env:CRB_TEST_FIXED_TEMP_DIR
$savedAgyScratchActive = $env:AGY_TEST_RAM_SCRATCH_ACTIVE

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_bew_tc_" + [Guid]::NewGuid().ToString("N"))
$appData = Join-Path $testRoot "appData"
$ramBacking = Join-Path $testRoot "ramBacking"
$projRoot = Join-Path $testRoot "Sample Pio Project"
[System.IO.Directory]::CreateDirectory($appData) | Out-Null
[System.IO.Directory]::CreateDirectory($ramBacking) | Out-Null
[System.IO.Directory]::CreateDirectory($projRoot) | Out-Null

$ramDrive = $null
$substMapped = $false
$spawnedBewProcs = New-Object System.Collections.Generic.List[System.Diagnostics.Process]

try {
    $ramDrive = New-TestSubstDrive -BackingPath $ramBacking
    $substMapped = $true

    $env:ANTIGRAVITY_APP_DATA_DIR = $appData
    Remove-Item Env:\CACHED_RAM_BUILD_DATA_DIR -ErrorAction SilentlyContinue
    Remove-Item Env:\ANTIGRAVITY_EXECUTABLE_DATA_DIR -ErrorAction SilentlyContinue

    . $buildEnvScript

    function Reset-BewCaseState {
        $dataDirLocal = Get-CrbDataDir
        $cfgLocal = Join-Path $dataDirLocal "config.json"
        $projJsonLocal = Get-CrbProjectsPath
        foreach ($p in @($cfgLocal, $projJsonLocal)) {
            if ([System.IO.File]::Exists($p)) {
                [System.IO.File]::Delete($p)
            }
        }
        if ([System.IO.Directory]::Exists($projRoot)) {
            $di = New-Object System.IO.DirectoryInfo($projRoot)
            foreach ($sub in $di.GetDirectories()) {
                if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    [System.IO.Directory]::Delete($sub.FullName, $false)
                }
            }
            foreach ($subName in @("platformio.ini")) {
                $sp = Join-Path $projRoot $subName
                if ([System.IO.File]::Exists($sp)) {
                    [System.IO.File]::Delete($sp)
                }
            }
        }
        foreach ($top in @("builds", "cache", "plugins", "temp", "tests")) {
            $ramSub = "${ramDrive}:\$top"
            if (Test-PathEntryExists -Path $ramSub) {
                Remove-DirectoryTreeSafe -Path $ramSub
            }
        }
    }

    Assert-Test "4. PlatformIO libdeps pool & dangling-junction healing (offline via .depshash-cache.json)" {
        try {
            $ramRoot = "${ramDrive}:\"
            $pioIni = Join-Path $projRoot "platformio.ini"
            [System.IO.File]::WriteAllText($pioIni, "[env:esp01]`nboard = esp01_1m`n")
            $iniFi = New-Object System.IO.FileInfo($pioIni)
            $ctx = Get-ProjectRamContext -Path $projRoot
            $ramBuildRoot = Get-ProjectRamBuildRoot -ProjectKey $ctx.ProjectKey -RamDiskRoot $ramRoot
            [System.IO.Directory]::CreateDirectory($ramBuildRoot) | Out-Null

            $depsHash = "deadbeef12345678"
            $cacheObj = [ordered]@{
                depsHash = $depsHash
                hasDeps  = $true
                envNames = @("esp01")
                files    = @(
                    [ordered]@{
                        path          = (Resolve-NormalizedPath -Path $pioIni)
                        mtimeUtcTicks = $iniFi.LastWriteTimeUtc.Ticks
                        length        = $iniFi.Length
                    }
                )
            }
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText((Join-Path $ramBuildRoot ".depshash-cache.json"), ($cacheObj | ConvertTo-Json -Depth 6), $utf8NoBom)

            $poolEnvDir = Join-Path $ramRoot "cache\deps\pio-libdeps\$($ctx.SafePoolProject)\$depsHash\esp01"
            $realLibDir = Join-Path $poolEnvDir "RealLib"
            [System.IO.Directory]::CreateDirectory($realLibDir) | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $realLibDir "RealLib.h"), "#pragma once`n")
            [System.IO.File]::WriteAllText((Join-Path $poolEnvDir "integrity.dat"), "integrity-v1")
            [System.IO.File]::WriteAllText((Join-Path (Split-Path -Parent $poolEnvDir) ".ready"), "ready")

            $wtLibEnv = Join-Path $ramBuildRoot ".pio\libdeps\esp01"
            [System.IO.Directory]::CreateDirectory($wtLibEnv) | Out-Null
            $deadLink = Join-Path $wtLibEnv "DeadLib"
            $missingDeadTarget = Join-Path $ramRoot "cache\deps\pio-libdeps\missing\DeadLib"
            New-DirectoryJunction -Path $deadLink -Target $missingDeadTarget
            [System.IO.Directory]::Delete($missingDeadTarget, $false)

            $poolRes = Sync-PioLibDepsPool -ProjectRoot $projRoot -PoolProject $ctx.SafePoolProject -RamBuildRoot $ramBuildRoot -RamDiskRoot $ramRoot
            Assert-True ([bool]$poolRes.Pooled) "Expected Pooled = true"
            Assert-True (-not (Test-PathEntryExists -Path $deadLink)) "DeadLib dangling junction must be removed"
            $realLink = Join-Path $wtLibEnv "RealLib"
            Assert-True (Test-IsDirectoryJunction -Path $realLink) "RealLib junction must be created"
            Assert-Equal (Get-JunctionTarget -Path $realLink) $realLibDir "RealLib junction target mismatch"
            Assert-Equal ([System.IO.File]::ReadAllText((Join-Path $wtLibEnv "integrity.dat"))) "integrity-v1" "integrity.dat must be copied"

            New-DirectoryJunction -Path $deadLink -Target $missingDeadTarget
            [System.IO.Directory]::Delete($missingDeadTarget, $false)
            $isoRes = Sync-PioLibDepsPool -ProjectRoot $projRoot -PoolProject $ctx.SafePoolProject -RamBuildRoot $ramBuildRoot -RamDiskRoot $ramRoot -IsolatedDeps
            Assert-Equal $isoRes.Pooled $false "IsolatedDeps Pooled must be false"
            Assert-Equal $isoRes.Reason "IsolatedDeps" "IsolatedDeps Reason mismatch"
            Assert-True (-not (Test-PathEntryExists -Path $deadLink)) "IsolatedDeps must still heal dangling junctions"
        }
        finally {
            Reset-BewCaseState
        }
    }

    Assert-Test "8. Versioned pio-libdeps -RefreshDeps pool swap, lazy GC & -IsolatedDeps unlink" {
        $ramRoot = "${ramDrive}:\"
        $poolProj = "shared-pio-pool-proj"
        $wt1Root = Join-Path $testRoot "pool_wt1"
        $wt2Root = Join-Path $testRoot "pool_wt2"
        foreach ($d in @($wt1Root, $wt2Root)) {
            [System.IO.Directory]::CreateDirectory($d) | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $d "platformio.ini"), "[env:esp01]`nlib_deps = FakeLib`n")
        }

        $ctx1 = Get-ProjectRamContext -Path $wt1Root
        $ctx2 = Get-ProjectRamContext -Path $wt2Root
        $rb1 = Get-ProjectRamBuildRoot -ProjectKey $ctx1.ProjectKey -RamDiskRoot $ramRoot
        $rb2 = Get-ProjectRamBuildRoot -ProjectKey $ctx2.ProjectKey -RamDiskRoot $ramRoot
        [System.IO.Directory]::CreateDirectory($rb1) | Out-Null
        [System.IO.Directory]::CreateDirectory($rb2) | Out-Null

        $depsHash = "cafebabe00112233"
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        foreach ($pair in @(@($wt1Root, $rb1), @($wt2Root, $rb2))) {
            $iniP = Join-Path $pair[0] "platformio.ini"
            $iniF = New-Object System.IO.FileInfo($iniP)
            $cObj = [ordered]@{
                depsHash = $depsHash
                hasDeps  = $true
                envNames = @("esp01")
                files    = @([ordered]@{ path = (Resolve-NormalizedPath -Path $iniP); mtimeUtcTicks = $iniF.LastWriteTimeUtc.Ticks; length = $iniF.Length })
            }
            [System.IO.File]::WriteAllText((Join-Path $pair[1] ".depshash-cache.json"), ($cObj | ConvertTo-Json -Depth 6), $utf8NoBom)
        }

        $shimDir = Join-Path $testRoot "pio_shim_refresh"
        [System.IO.Directory]::CreateDirectory($shimDir) | Out-Null
        $markerFile = Join-Path $shimDir "gen_seq.txt"
        [System.IO.File]::WriteAllText($markerFile, "v1", $utf8NoBom)
        $pioCmd = Join-Path $shimDir "pio.cmd"
        $pioBat = @"
@echo off
if "%1"=="pkg" (
  if "%2"=="install" (
    echo Resolving esp01 dependencies...
    echo Library Manager: Installing LibOne
    mkdir "%PLATFORMIO_LIBDEPS_DIR%\esp01\LibOne" 2>nul
    type "$markerFile">"%PLATFORMIO_LIBDEPS_DIR%\esp01\LibOne\ver.txt"
    echo int-ok>"%PLATFORMIO_LIBDEPS_DIR%\esp01\integrity.dat"
    exit /b 0
  )
)
echo Unexpected pio args: %* 1>&2
exit /b 1
"@
        [System.IO.File]::WriteAllText($pioCmd, $pioBat, [System.Text.Encoding]::ASCII)

        $savedPath = $env:PATH
        try {
            $env:PATH = "$shimDir;$savedPath"

            $res1 = Sync-PioLibDepsPool -ProjectRoot $wt1Root -PoolProject $poolProj -RamBuildRoot $rb1 -RamDiskRoot $ramRoot
            Assert-True (-not ($res1 -is [System.Array])) "Sync-PioLibDepsPool must return a single object, not an array (stdout leaked into mutex return pipeline)"
            Assert-True ([bool]$res1.Pooled) "Initial pool sync must succeed"
            Assert-True ([bool]$res1.PopulatedNow) "Initial pool sync must populate gen1"
            $gen1Root = $res1.PoolRoot
            Assert-True ((Split-Path -Leaf $gen1Root) -match "^${depsHash}-g\d{14}-[0-9a-f]{4}$") "Gen1 name must match <depsHash>-g*: $gen1Root"
            Assert-Equal ([System.IO.File]::ReadAllText((Join-Path $rb1 ".pio\libdeps\esp01\LibOne\ver.txt")).Trim()) "v1" "wt1 must see v1"

            $res2 = Sync-PioLibDepsPool -ProjectRoot $wt2Root -PoolProject $poolProj -RamBuildRoot $rb2 -RamDiskRoot $ramRoot
            Assert-Equal $res2.PoolRoot $gen1Root "wt2 must reuse gen1 before refresh"
            Assert-True (-not [bool]$res2.PopulatedNow) "wt2 must not repopulate gen1"

            $projPoolBase = Join-Path $ramRoot "cache\deps\pio-libdeps\$poolProj"
            $staleGen = Join-Path $projPoolBase "${depsHash}-g20200101000000-0000"
            [System.IO.Directory]::CreateDirectory($staleGen) | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $staleGen ".ready"), "old")

            [System.IO.File]::WriteAllText($markerFile, "v2", $utf8NoBom)
            $resRef = Sync-PioLibDepsPool -ProjectRoot $wt1Root -PoolProject $poolProj -RamBuildRoot $rb1 -RamDiskRoot $ramRoot -RefreshDeps
            Assert-True (-not ($resRef -is [System.Array])) "Sync-PioLibDepsPool -RefreshDeps must return a single object, not an array"
            Assert-True ([bool]$resRef.PopulatedNow) "RefreshDeps must populate gen2"
            $gen2Root = $resRef.PoolRoot
            Assert-True ($gen2Root -ne $gen1Root) "RefreshDeps must create a new generation directory"
            Assert-Equal ([System.IO.File]::ReadAllText((Join-Path $rb1 ".pio\libdeps\esp01\LibOne\ver.txt")).Trim()) "v2" "wt1 must now point to v2"
            Assert-True ([System.IO.Directory]::Exists($gen1Root)) "gen1 must survive while sibling wt2 holds live junction"
            Assert-Equal ([System.IO.File]::ReadAllText((Join-Path $rb2 ".pio\libdeps\esp01\LibOne\ver.txt")).Trim()) "v1" "wt2 must still read v1 intact"
            Assert-True (-not [System.IO.Directory]::Exists($staleGen)) "Unreferenced stale generation must be removed by lazy GC"

            $ptrRaw = [System.IO.File]::ReadAllText((Join-Path $projPoolBase "$depsHash.active.json"), $utf8NoBom) | ConvertFrom-Json
            Assert-Equal $ptrRaw.generationDir (Split-Path -Leaf $gen2Root) ".active.json must point to gen2"

            $isoWt2 = Sync-PioLibDepsPool -ProjectRoot $wt2Root -PoolProject $poolProj -RamBuildRoot $rb2 -RamDiskRoot $ramRoot -IsolatedDeps
            Assert-Equal $isoWt2.Pooled $false "IsolatedDeps Pooled must be false"
            Assert-Equal $isoWt2.Reason "IsolatedDeps" "IsolatedDeps Reason mismatch"
            Assert-True (-not (Test-PathEntryExists -Path (Join-Path $rb2 ".pio\libdeps\esp01\LibOne"))) "-IsolatedDeps must unlink live pooled junctions"

            $gcRemoved = Invoke-PioLibDepsPoolGc -RamDiskRoot $ramRoot -PoolProject $poolProj
            Assert-True ($gcRemoved -ge 1) "GC after unlinking wt2 must prune gen1"
            Assert-True (-not [System.IO.Directory]::Exists($gen1Root)) "gen1 must be deleted once no live junctions reference it"
            Assert-True ([System.IO.Directory]::Exists($gen2Root)) "gen2 (.active.json) must be preserved by GC"
        }
        finally {
            $env:PATH = $savedPath
            Remove-DirectoryTreeSafe -Path $wt1Root
            Remove-DirectoryTreeSafe -Path $wt2Root
            Remove-DirectoryTreeSafe -Path $shimDir
            Reset-BewCaseState
        }
    }

    Assert-Test "12. CrbTestEnv lifecycle, sanitization, ancestor reparse, publish-then-check, MinFreeMB, re-entrancy & FIXED_TEMP preservation" {
        $case12Root = Join-Path $testRoot ("crb_test_env_12_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
        $fakeOrigTemp = Join-Path $case12Root "orig_temp"
        $reparseTarget = Join-Path $case12Root "reparse_target"
        [System.IO.Directory]::CreateDirectory($fakeOrigTemp) | Out-Null
        [System.IO.Directory]::CreateDirectory($reparseTarget) | Out-Null

        try {
            Assert-Equal (Get-AgyTestSanitizedProjectName -ProjectName "  My App/v2:beta  ") "My_App_v2_beta" "Disallowed chars must normalize to _"
            Assert-Equal (Get-AgyTestSanitizedProjectName -ProjectName "__..demo..__") "demo" "Leading/trailing dots and underscores must strip"
            Assert-Equal (Get-AgyTestSanitizedProjectName -ProjectName "..") "test" ".. must fall back to test"
            foreach ($devName in @("CON", "prn", "AUX", "nul", "COM1", "com9", "LPT1", "lpt9", "nul.txt")) {
                Assert-Equal (Get-AgyTestSanitizedProjectName -ProjectName $devName) "test" "Reserved device '$devName' must fall back to test"
            }
            $longName = ("a" * 80)
            Assert-Equal (Get-AgyTestSanitizedProjectName -ProjectName $longName).Length 64 "ProjectName must cap at 64 chars"
            $longDot = ("a" * 63) + ".." + ("b" * 10)
            Assert-Equal (Get-AgyTestSanitizedProjectName -ProjectName $longDot) ("a" * 63) "Truncated trailing dots must strip"

            $dataDir = Get-CrbDataDir
            [System.IO.Directory]::CreateDirectory($dataDir) | Out-Null
            $cfgPath = Join-Path $dataDir "config.json"
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            $actCfg = [ordered]@{ schemaVersion = 1; state = "active"; ownershipMode = "managed"; pendingJob = $null; volume = [ordered]@{ driveLetter = $ramDrive }; build = [ordered]@{ rootSubfolder = "" } }
            [System.IO.File]::WriteAllText($cfgPath, (($actCfg | ConvertTo-Json -Depth 6) + "`n"), $utf8NoBom)

            $testsDir = "${ramDrive}:\tests"
            $locksDir = "${ramDrive}:\tests\.locks"
            $userKey = Get-SanitizedCrbUserKey
            $userTestsDir = "${ramDrive}:\tests\$userKey"
            [System.IO.Directory]::CreateDirectory($locksDir) | Out-Null

            $happyScript = @"
`$ErrorActionPreference = 'Stop'
. '$buildEnvScript'
`$h = Enter-CrbTestRamScratch -ProjectName 'My Test/Proj' -MinFreeMB 1 -EstimatedRamDiskMB 64 -SkipMemWarmup
if (-not `$h.Active) { throw "Expected Active=true, got FallbackReason=`$(`$h.FallbackReason)" }
if (`$h.Reentrant) { throw 'Expected Reentrant=false' }
if (-not [System.IO.File]::Exists(`$h.LockPath)) { throw "LockPath missing: `$(`$h.LockPath)" }
if (-not [System.IO.Directory]::Exists(`$h.RunDir)) { throw "RunDir missing: `$(`$h.RunDir)" }
`$lockName = [System.IO.Path]::GetFileName(`$h.LockPath)
if (`$lockName -notmatch '^\d+-\d+-test-[0-9a-f]{8}\.json`$') { throw "Unexpected lock filename: `$lockName" }
`$lockObj = [System.IO.File]::ReadAllText(`$h.LockPath) | ConvertFrom-Json
if (`$lockObj.kind -ne 'test' -or `$lockObj.project -ne 'My_Test_Proj' -or `$lockObj.userKey -ne '$userKey') { throw "Unexpected lock JSON: `$(`$lockObj | ConvertTo-Json -Compress)" }
if (`$lockObj.runDir -ne [System.IO.Path]::GetFileName(`$h.RunDir)) { throw 'runDir mismatch in lock JSON' }
if (`$env:TEMP -ne `$h.RunDir -or `$env:TMP -ne `$h.RunDir) { throw 'TEMP/TMP not redirected to RunDir' }
if (`$env:CRB_TEST_FIXED_TEMP_DIR -ne '$fakeOrigTemp' -or `$env:AGY_TEST_FIXED_TEMP_DIR -ne '$fakeOrigTemp') { throw 'FIXED_TEMP_DIR not set to origTemp' }
if (`$env:AGY_TEST_RAM_SCRATCH_ACTIVE -ne '1') { throw 'AGY_TEST_RAM_SCRATCH_ACTIVE not set to 1' }

`$hRe = Enter-CrbTestRamScratch -ProjectName 'NestedProj' -MinFreeMB 1 -EstimatedRamDiskMB 64 -SkipMemWarmup
if (`$hRe.Active -or (-not `$hRe.Reentrant)) { throw 'Expected Active=false, Reentrant=true on nested Enter-CrbTestRamScratch' }
if (`$hRe.TempDir -ne `$h.RunDir -or `$hRe.FixedTempDir -ne '$fakeOrigTemp') { throw 'Reentrant handle paths mismatch' }
Exit-CrbTestRamScratch -Handle `$hRe
if (-not [System.IO.File]::Exists(`$h.LockPath) -or -not [System.IO.Directory]::Exists(`$h.RunDir)) { throw 'Reentrant Exit-CrbTestRamScratch must be a no-op' }

Exit-CrbTestRamScratch -Handle `$h
if ([System.IO.File]::Exists(`$h.LockPath)) { throw 'LockPath not removed by Exit-CrbTestRamScratch' }
if ([System.IO.Directory]::Exists(`$h.RunDir)) { throw 'RunDir not removed by Exit-CrbTestRamScratch' }
if (`$env:TEMP -ne '$fakeOrigTemp' -or `$env:TMP -ne '$fakeOrigTemp') { throw 'TEMP/TMP not restored' }
if (`$null -ne `$env:AGY_TEST_RAM_SCRATCH_ACTIVE) { throw 'AGY_TEST_RAM_SCRATCH_ACTIVE not restored to null' }
if (`$null -ne `$env:CRB_TEST_FIXED_TEMP_DIR -or `$null -ne `$env:AGY_TEST_FIXED_TEMP_DIR) { throw 'FIXED_TEMP_DIR not restored to null' }
Write-Output 'CRB_TEST_ENV_HAPPY_OK'
"@
            $happyRes = Invoke-InProcessPowerShell -ScriptText $happyScript -EnvOverrides @{
                TEMP                        = $fakeOrigTemp
                TMP                         = $fakeOrigTemp
                CI                          = $null
                GITHUB_ACTIONS              = $null
                AGY_TEST_RAM_SCRATCH_ACTIVE = $null
                AGY_TEST_FIXED_TEMP_DIR     = $null
                CRB_TEST_FIXED_TEMP_DIR     = $null
            }
            Assert-Equal $happyRes.ExitCode 0 "CrbTestEnv happy path failed: $($happyRes.Output)"
            Assert-True ($happyRes.Output -match 'CRB_TEST_ENV_HAPPY_OK') "Missing CRB_TEST_ENV_HAPPY_OK: $($happyRes.Output)"

            $preAgyFixed = Join-Path $case12Root "pre_agy_fixed"
            $preCrbFixed = Join-Path $case12Root "pre_crb_fixed"
            $preserveScript = @"
`$ErrorActionPreference = 'Stop'
. '$buildEnvScript'
`$h = Enter-CrbTestRamScratch -ProjectName 'PreserveFixed' -MinFreeMB 1 -EstimatedRamDiskMB 64 -SkipMemWarmup
try {
    if (-not `$h.Active) { throw 'Expected Active=true' }
    if (`$env:AGY_TEST_FIXED_TEMP_DIR -ne '$preAgyFixed') { throw "AGY_TEST_FIXED_TEMP_DIR overwritten: `$env:AGY_TEST_FIXED_TEMP_DIR" }
    if (`$env:CRB_TEST_FIXED_TEMP_DIR -ne '$preCrbFixed') { throw "CRB_TEST_FIXED_TEMP_DIR overwritten: `$env:CRB_TEST_FIXED_TEMP_DIR" }
}
finally {
    Exit-CrbTestRamScratch -Handle `$h
}
if (`$env:AGY_TEST_FIXED_TEMP_DIR -ne '$preAgyFixed' -or `$env:CRB_TEST_FIXED_TEMP_DIR -ne '$preCrbFixed') { throw 'Pre-existing FIXED_TEMP_DIR altered on exit' }
Write-Output 'PRESERVE_FIXED_OK'
"@
            $presRes = Invoke-InProcessPowerShell -ScriptText $preserveScript -EnvOverrides @{
                TEMP                        = $fakeOrigTemp
                TMP                         = $fakeOrigTemp
                CI                          = $null
                GITHUB_ACTIONS              = $null
                AGY_TEST_RAM_SCRATCH_ACTIVE = $null
                AGY_TEST_FIXED_TEMP_DIR     = $preAgyFixed
                CRB_TEST_FIXED_TEMP_DIR     = $preCrbFixed
            }
            Assert-Equal $presRes.ExitCode 0 "FIXED_TEMP preservation failed: $($presRes.Output)"
            Assert-True ($presRes.Output -match 'PRESERVE_FIXED_OK') "Missing PRESERVE_FIXED_OK: $($presRes.Output)"

            $availMB = [int][math]::Floor((New-Object System.IO.DriveInfo("${ramDrive}:\")).AvailableFreeSpace / 1MB)
            if ($availMB -lt 1048000) {
                $lowSpaceReq = [math]::Max(1, $availMB + 100)
                $lowRes = Invoke-InProcessPowerShell -ScriptText ". '$buildEnvScript'; `$h = Enter-CrbTestRamScratch -ProjectName 'LowSpace' -MinFreeMB $lowSpaceReq -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet; Write-Output (`"ACTIVE=`$(`$h.Active)|REASON=`$(`$h.FallbackReason)`")" -EnvOverrides @{
                    TEMP                        = $fakeOrigTemp
                    TMP                         = $fakeOrigTemp
                    CI                          = $null
                    GITHUB_ACTIONS              = $null
                    AGY_TEST_RAM_SCRATCH_ACTIVE = $null
                }
                Assert-Equal $lowRes.ExitCode 0 "MinFreeMB check failed: $($lowRes.Output)"
                Assert-True ($lowRes.Output -match 'ACTIVE=False\|REASON=low-free-space') "Expected low-free-space fallback: $($lowRes.Output)"
            }

            # 12d-2. lowSpaceWarnPct normalization & omitted -MinFreeMB percentage gate
            $normDef = ConvertTo-NormalizedCrbConfig -RawConfig ([ordered]@{ schemaVersion = 1; state = 'active'; volume = [ordered]@{ driveLetter = $ramDrive }; build = [ordered]@{ lowSpaceWarnMB = 512 } })
            Assert-Equal $normDef.build.lowSpaceWarnPct 10 "Legacy lowSpaceWarnMB-only config must normalize lowSpaceWarnPct to 10"
            $normLow = ConvertTo-NormalizedCrbConfig -RawConfig ([ordered]@{ schemaVersion = 1; state = 'active'; volume = [ordered]@{ driveLetter = $ramDrive }; build = [ordered]@{ lowSpaceWarnPct = 4 } })
            Assert-Equal $normLow.build.lowSpaceWarnPct 10 "Out-of-range lowSpaceWarnPct < 5 must fall back to 10"
            $normHigh = ConvertTo-NormalizedCrbConfig -RawConfig ([ordered]@{ schemaVersion = 1; state = 'active'; volume = [ordered]@{ driveLetter = $ramDrive }; build = [ordered]@{ lowSpaceWarnPct = 21 } })
            Assert-Equal $normHigh.build.lowSpaceWarnPct 10 "Out-of-range lowSpaceWarnPct > 20 must fall back to 10"
            $normCustom = ConvertTo-NormalizedCrbConfig -RawConfig ([ordered]@{ schemaVersion = 1; state = 'active'; volume = [ordered]@{ driveLetter = $ramDrive }; build = [ordered]@{ lowSpaceWarnPct = 15 } })
            Assert-Equal $normCustom.build.lowSpaceWarnPct 15 "Valid lowSpaceWarnPct 15 must be preserved"

            $pctCfg = [ordered]@{ schemaVersion = 1; state = 'active'; ownershipMode = 'managed'; pendingJob = $null; volume = [ordered]@{ driveLetter = $ramDrive }; build = [ordered]@{ rootSubfolder = ''; lowSpaceWarnPct = 5 } }
            [System.IO.File]::WriteAllText($cfgPath, (($pctCfg | ConvertTo-Json -Depth 6) + "`n"), $utf8NoBom)
            $resolvedPctCfg = Resolve-ActiveRamConfig
            Assert-Equal $resolvedPctCfg.LowSpaceWarnPct 5 "Resolve-ActiveRamConfig must expose LowSpaceWarnPct=5"
            Assert-True (-not $resolvedPctCfg.PSObject.Properties['LowSpaceWarnMB']) "Resolve-ActiveRamConfig must not expose legacy LowSpaceWarnMB"

            $diPct = New-Object System.IO.DriveInfo("${ramDrive}:\")
            if ($diPct.TotalSize -gt 0) {
                $freePct = (100.0 * [double]$diPct.AvailableFreeSpace) / [double]$diPct.TotalSize
                $omittedScript = @"
`$ErrorActionPreference = 'Stop'
. '$buildEnvScript'
`$h = Enter-CrbTestRamScratch -ProjectName 'OmitMinFree' -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet
try {
    Write-Output ("ACTIVE=`$(`$h.Active)|REASON=`$(`$h.FallbackReason)")
}
finally {
    Exit-CrbTestRamScratch -Handle `$h
}
"@
                $omitRes = Invoke-InProcessPowerShell -ScriptText $omittedScript -EnvOverrides @{
                    TEMP                        = $fakeOrigTemp
                    TMP                         = $fakeOrigTemp
                    CI                          = $null
                    GITHUB_ACTIONS              = $null
                    AGY_TEST_RAM_SCRATCH_ACTIVE = $null
                }
                Assert-Equal $omitRes.ExitCode 0 "Omitted -MinFreeMB Enter-CrbTestRamScratch failed: $($omitRes.Output)"
                if ($freePct -ge 5.0) {
                    Assert-True ($omitRes.Output -match 'ACTIVE=True\|REASON=') "Omitted -MinFreeMB should succeed when freePct ($freePct) >= 5%: $($omitRes.Output)"
                } else {
                    Assert-True ($omitRes.Output -match 'ACTIVE=False\|REASON=low-free-space') "Omitted -MinFreeMB should report low-free-space when freePct ($freePct) < 5%: $($omitRes.Output)"
                }
            }
            [System.IO.File]::WriteAllText($cfgPath, (($actCfg | ConvertTo-Json -Depth 6) + "`n"), $utf8NoBom)

            # 12e. Publish-then-check rollback when config transitions to pendingJob != null after lock write (via Write-FileAtomicUtf8)
            $raceScript = @"
`$ErrorActionPreference = 'Stop'
. '$buildEnvScript'
function Write-FileAtomicUtf8 {
    param([string]`$Path, [AllowEmptyString()][string]`$Content, [switch]`$EnsureParentDir)
    [System.IO.File]::WriteAllText(`$Path, `$Content, (New-Object System.Text.UTF8Encoding(`$false)))
    `$cfg = [ordered]@{ schemaVersion = 1; state = 'active'; ownershipMode = 'managed'; pendingJob = @{ requestId = 'r-race'; action = 'Rebuild' }; volume = [ordered]@{ driveLetter = '$ramDrive' }; build = [ordered]@{ rootSubfolder = '' } }
    [System.IO.File]::WriteAllText('$cfgPath', ((`$cfg | ConvertTo-Json -Depth 6) + "`n"), (New-Object System.Text.UTF8Encoding(`$false)))
}
`$h = Enter-CrbTestRamScratch -ProjectName 'RaceProj' -MinFreeMB 1 -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet
Write-Output ("ACTIVE=`$(`$h.Active)|REASON=`$(`$h.FallbackReason)")
"@
            $raceRes = Invoke-InProcessPowerShell -ScriptText $raceScript -EnvOverrides @{
                TEMP                        = $fakeOrigTemp
                TMP                         = $fakeOrigTemp
                CI                          = $null
                GITHUB_ACTIONS              = $null
                AGY_TEST_RAM_SCRATCH_ACTIVE = $null
            }
            Assert-Equal $raceRes.ExitCode 0 "Publish-then-check race test failed: $($raceRes.Output)"
            Assert-True ($raceRes.Output -match 'ACTIVE=False\|REASON=config-changed-after-lock') "Expected config-changed-after-lock rollback: $($raceRes.Output)"
            Assert-Equal (@(Get-ChildItem -LiteralPath $locksDir -Filter "*.json" -ErrorAction SilentlyContinue)).Count 0 "Publish-then-check rollback must delete lock file"
            Assert-Equal (@(Get-ChildItem -LiteralPath $userTestsDir -Directory -ErrorAction SilentlyContinue)).Count 0 "Publish-then-check rollback must not create runDir"

            [System.IO.File]::WriteAllText($cfgPath, (($actCfg | ConvertTo-Json -Depth 6) + "`n"), $utf8NoBom)

            [System.IO.Directory]::CreateDirectory($userTestsDir) | Out-Null
            Remove-DirectoryTreeSafe -Path $userTestsDir
            New-DirectoryJunction -Path $userTestsDir -Target $reparseTarget
            $repUser = Invoke-InProcessPowerShell -ScriptText ". '$buildEnvScript'; `$h = Enter-CrbTestRamScratch -ProjectName 'RepUser' -MinFreeMB 1 -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet; Write-Output (`"ACTIVE=`$(`$h.Active)|REASON=`$(`$h.FallbackReason)`")" -EnvOverrides @{ CI = $null; GITHUB_ACTIONS = $null; AGY_TEST_RAM_SCRATCH_ACTIVE = $null }
            Assert-True ($repUser.Output -match 'ACTIVE=False\|REASON=user-tests-dir-reparse') "Expected user-tests-dir-reparse fallback: $($repUser.Output)"
            Remove-DirectoryJunction -Path $userTestsDir | Out-Null

            Remove-DirectoryTreeSafe -Path $locksDir
            New-DirectoryJunction -Path $locksDir -Target $reparseTarget
            $repLocks = Invoke-InProcessPowerShell -ScriptText ". '$buildEnvScript'; `$h = Enter-CrbTestRamScratch -ProjectName 'RepLocks' -MinFreeMB 1 -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet; Write-Output (`"ACTIVE=`$(`$h.Active)|REASON=`$(`$h.FallbackReason)`")" -EnvOverrides @{ CI = $null; GITHUB_ACTIONS = $null; AGY_TEST_RAM_SCRATCH_ACTIVE = $null }
            Assert-True ($repLocks.Output -match 'ACTIVE=False\|REASON=locks-dir-missing-or-reparse') "Expected locks-dir-missing-or-reparse fallback: $($repLocks.Output)"
            Remove-DirectoryJunction -Path $locksDir | Out-Null

            Remove-DirectoryTreeSafe -Path $testsDir
            New-DirectoryJunction -Path $testsDir -Target $reparseTarget
            $repTests = Invoke-InProcessPowerShell -ScriptText ". '$buildEnvScript'; `$h = Enter-CrbTestRamScratch -ProjectName 'RepTests' -MinFreeMB 1 -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet; Write-Output (`"ACTIVE=`$(`$h.Active)|REASON=`$(`$h.FallbackReason)`")" -EnvOverrides @{ CI = $null; GITHUB_ACTIONS = $null; AGY_TEST_RAM_SCRATCH_ACTIVE = $null }
            Assert-True ($repTests.Output -match 'ACTIVE=False\|REASON=tests-dir-missing-or-reparse') "Expected tests-dir-missing-or-reparse fallback: $($repTests.Output)"
            Remove-DirectoryJunction -Path $testsDir | Out-Null

            $ciSkipRes = Invoke-InProcessPowerShell -ScriptText ". '$buildEnvScript'; `$h = Enter-CrbTestRamScratch -ProjectName 'CiSkip' -MinFreeMB 1 -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet; Write-Output (`"ACTIVE=`$(`$h.Active)|REASON=`$(`$h.FallbackReason)`")" -EnvOverrides @{
                CI                          = 'true'
                GITHUB_ACTIONS              = $null
                AGY_TEST_RAM_SCRATCH_ACTIVE = $null
            }
            Assert-Equal $ciSkipRes.ExitCode 0 "CI=true Enter-CrbTestRamScratch probe failed: $($ciSkipRes.Output)"
            Assert-True ($ciSkipRes.Output -match 'ACTIVE=False\|REASON=opted-out-or-ci') "Expected opted-out-or-ci when CI=true: $($ciSkipRes.Output)"

            # 12g. low-vm-commit fallback & WarmupShortfall (non-throwing)
            [System.IO.Directory]::CreateDirectory($locksDir) | Out-Null
            $vmCfg = [ordered]@{ schemaVersion = 1; state = 'active'; ownershipMode = 'managed'; pendingJob = $null; volume = [ordered]@{ driveLetter = $ramDrive }; build = [ordered]@{ rootSubfolder = ''; vmWarmupEnabled = $true; vmWarmupMinMB = 512 } }
            [System.IO.File]::WriteAllText($cfgPath, (($vmCfg | ConvertTo-Json -Depth 6) + "`n"), $utf8NoBom)
            $lowVmScript = @"
`$ErrorActionPreference = 'Stop'
. '$buildEnvScript'
`$script:stubCommit = 300
function Invoke-VmMemoryWarmup {
    param([int]`$TargetMB, [switch]`$Quiet)
    return [pscustomobject]@{
        Triggered         = `$true
        Ramped            = `$false
        TargetMet         = (`$script:stubCommit -ge `$TargetMB)
        Reason            = 'AtVmCeiling'
        HotAddedMB        = [int64]0
        ElapsedSec        = 0.01
        InitialFreeMB     = [int64]`$script:stubCommit
        FinalFreeCommitMB = [int64]`$script:stubCommit
        FinalTotalPhysMB  = [int64]1024
        MaxMemMB          = [Nullable[int64]]1024
        EmergencyReleases = 0
    }
}
`$hLow = Enter-CrbTestRamScratch -ProjectName 'LowVmCommit' -MinFreeMB 1 -EstimatedRamDiskMB 64 -AdditionalRamTargetMB 256 -AdditionalRamMinMB 128 -Quiet
if (`$hLow.Active -or `$hLow.FallbackReason -ne 'low-vm-commit') { throw "Expected low-vm-commit fallback, got Active=`$(`$hLow.Active) Reason=`$(`$hLow.FallbackReason)" }
if (`$hLow.TempDir -ne '$fakeOrigTemp') { throw "low-vm-commit must preserve system TEMP, got `$(`$hLow.TempDir)" }
if (`$hLow.MinAcceptMB -ne 512 -or `$hLow.TargetCommitMB -ne 576) { throw "Unexpected commit thresholds: Min=`$(`$hLow.MinAcceptMB) Target=`$(`$hLow.TargetCommitMB)" }

`$script:stubCommit = 530
`$hShort = Enter-CrbTestRamScratch -ProjectName 'ShortfallOk' -MinFreeMB 1 -EstimatedRamDiskMB 64 -AdditionalRamTargetMB 256 -AdditionalRamMinMB 128 -Quiet
try {
    if (-not `$hShort.Active -or (-not `$hShort.WarmupShortfall)) { throw "Expected Active=true and WarmupShortfall=true, got Active=`$(`$hShort.Active) Shortfall=`$(`$hShort.WarmupShortfall)" }
}
finally {
    Exit-CrbTestRamScratch -Handle `$hShort -Quiet
}
Write-Output 'LOW_VM_COMMIT_OK'
"@
            $lowVmRes = Invoke-InProcessPowerShell -ScriptText $lowVmScript -EnvOverrides @{
                TEMP                        = $fakeOrigTemp
                TMP                         = $fakeOrigTemp
                CI                          = $null
                GITHUB_ACTIONS              = $null
                AGY_TEST_RAM_SCRATCH_ACTIVE = $null
            }
            Assert-Equal $lowVmRes.ExitCode 0 "low-vm-commit fallback test failed: $($lowVmRes.Output)"
            Assert-True ($lowVmRes.Output -match 'LOW_VM_COMMIT_OK') "Missing LOW_VM_COMMIT_OK: $($lowVmRes.Output)"
            Assert-Equal (@(Get-ChildItem -LiteralPath $locksDir -Filter "*.json" -ErrorAction SilentlyContinue)).Count 0 "low-vm-commit fallback must create zero locks"
        }
        finally {
            Remove-DirectoryTreeSafe -Path $case12Root
            Reset-BewCaseState
        }
    }

    Assert-Test "13. Exit-CrbTestRamScratch -Failed retention, kind=pin & fail-closed lock handling" {
        $case13Root = Join-Path $testRoot ("crb_test_env_13_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
        $fakeOrigTemp13 = Join-Path $case13Root "orig_temp_13"
        $sleeper = $null
        try {
            [System.IO.Directory]::CreateDirectory($fakeOrigTemp13) | Out-Null

            $dataDir = Get-CrbDataDir
            [System.IO.Directory]::CreateDirectory($dataDir) | Out-Null
            $cfgPath = Join-Path $dataDir "config.json"
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            $actCfg = [ordered]@{ schemaVersion = 1; state = "active"; ownershipMode = "managed"; pendingJob = $null; volume = [ordered]@{ driveLetter = $ramDrive }; build = [ordered]@{ rootSubfolder = "" } }
            [System.IO.File]::WriteAllText($cfgPath, (($actCfg | ConvertTo-Json -Depth 6) + "`n"), $utf8NoBom)

            $locksDir = "${ramDrive}:\tests\.locks"
            $userKey = Get-SanitizedCrbUserKey
            $userTestsDir = Get-CrbUserTestsDir -RamDiskRoot "${ramDrive}:\"
            [System.IO.Directory]::CreateDirectory($locksDir) | Out-Null
            [System.IO.Directory]::CreateDirectory($userTestsDir) | Out-Null

            # 13a. Exit-CrbTestRamScratch -Failed retains runDir + .crb-retained.json, removes lock, and -AlwaysClean deletes immediately
            $failScript = @"
`$ErrorActionPreference = 'Stop'
. '$buildEnvScript'
`$h = Enter-CrbTestRamScratch -ProjectName 'FailRetain' -MinFreeMB 1 -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet
if (-not `$h.Active) { throw 'Expected Active=true' }
`$runDir = `$h.RunDir
`$lockP = `$h.LockPath
[System.IO.File]::WriteAllText((Join-Path `$runDir 'artifact.log'), 'trace')
Exit-CrbTestRamScratch -Handle `$h -Failed -ExitCode 7 -RetainSeconds 600
if ([System.IO.File]::Exists(`$lockP)) { throw 'LockPath must be removed on Exit-CrbTestRamScratch -Failed' }
if (-not [System.IO.Directory]::Exists(`$runDir)) { throw 'RunDir must be retained on Exit-CrbTestRamScratch -Failed' }
`$metaP = Join-Path `$runDir '.crb-retained.json'
if (-not [System.IO.File]::Exists(`$metaP)) { throw '.crb-retained.json missing on Exit-CrbTestRamScratch -Failed' }
`$meta = [System.IO.File]::ReadAllText(`$metaP) | ConvertFrom-Json
if (`$meta.schemaVersion -ne 1 -or `$meta.status -ne 'failed' -or `$meta.exitCode -ne 7 -or `$meta.project -ne 'FailRetain') { throw 'Unexpected .crb-retained.json payload' }

`$hClean = Enter-CrbTestRamScratch -ProjectName 'FailAlwaysClean' -MinFreeMB 1 -EstimatedRamDiskMB 64 -SkipMemWarmup -Quiet
if (-not `$hClean.Active) { throw 'Expected Active=true for AlwaysClean' }
`$cleanRunDir = `$hClean.RunDir
`$cleanLockP = `$hClean.LockPath
Exit-CrbTestRamScratch -Handle `$hClean -Failed -ExitCode 9 -AlwaysClean -Quiet
if ([System.IO.File]::Exists(`$cleanLockP) -or [System.IO.Directory]::Exists(`$cleanRunDir)) { throw '-AlwaysClean must immediately remove lock and runDir' }
Write-Output 'EXIT_FAILED_OK'
"@
            $failRes = Invoke-InProcessPowerShell -ScriptText $failScript -EnvOverrides @{
                TEMP                        = $fakeOrigTemp13
                TMP                         = $fakeOrigTemp13
                CI                          = $null
                GITHUB_ACTIONS              = $null
                AGY_TEST_RAM_SCRATCH_ACTIVE = $null
                AGY_TEST_ALWAYS_CLEAN       = $null
            }
            Assert-Equal $failRes.ExitCode 0 "Exit-CrbTestRamScratch -Failed probe failed: $($failRes.Output)"
            Assert-True ($failRes.Output -match 'EXIT_FAILED_OK') "Missing EXIT_FAILED_OK: $($failRes.Output)"

            # 13b. Get-CrbTestLocks & Get-AgyTestLocksSnapshot: live PID lock, live pin lock, stale pin lock & fail-closed locks
            $liveDir = Join-Path $userTestsDir "live-run"
            $pinnedDir = Join-Path $userTestsDir "pinned-run-123"
            foreach ($d in @($liveDir, $pinnedDir)) {
                [System.IO.Directory]::CreateDirectory($d) | Out-Null
                [System.IO.File]::WriteAllText((Join-Path $d "data.txt"), "x")
            }

            $sleeper = Start-Process -FilePath (Join-Path $env:SystemRoot "System32\ping.exe") -ArgumentList @("-n", "61", "127.0.0.1") -WindowStyle Hidden -PassThru
            $spawnedBewProcs.Add($sleeper)
            $livePid = $sleeper.Id
            $liveFt = $sleeper.StartTime.ToFileTimeUtc().ToString([System.Globalization.CultureInfo]::InvariantCulture)

            $liveLockPath = Join-Path $locksDir "$livePid-$liveFt-test-cafe0001.json"
            [System.IO.File]::WriteAllText($liveLockPath, "{`"pid`":$livePid,`"startFileTimeUtc`":`"$liveFt`",`"kind`":`"test`",`"project`":`"LiveProj`",`"runDir`":`"live-run`"}")

            $sha = [System.Security.Cryptography.SHA256]::Create()
            try {
                $pinHash8 = ([BitConverter]::ToString($sha.ComputeHash($utf8NoBom.GetBytes("pinned-run-123")))).Replace("-", "").Substring(0, 8).ToLowerInvariant()
                $staleHash8 = ([BitConverter]::ToString($sha.ComputeHash($utf8NoBom.GetBytes("missing-pinned-dir")))).Replace("-", "").Substring(0, 8).ToLowerInvariant()
            }
            finally {
                $sha.Dispose()
            }
            $livePinPath = Join-Path $locksDir "pin-$userKey-$pinHash8.json"
            $stalePinPath = Join-Path $locksDir "pin-$userKey-$staleHash8.json"
            [System.IO.File]::WriteAllText($livePinPath, "{`"schemaVersion`":1,`"kind`":`"pin`",`"userKey`":`"$userKey`",`"runDir`":`"pinned-run-123`",`"project`":`"PinnedProj`",`"pinnedAt`":`"2026-12-31T00:00:00.000Z`"}", $utf8NoBom)
            [System.IO.File]::WriteAllText($stalePinPath, "{`"schemaVersion`":1,`"kind`":`"pin`",`"userKey`":`"$userKey`",`"runDir`":`"missing-pinned-dir`",`"project`":`"StaleProj`",`"pinnedAt`":`"2026-12-31T00:00:00.000Z`"}", $utf8NoBom)

            $snapFull = Get-AgyTestLocksSnapshot -LocksDir $locksDir -UserTestsDir $userTestsDir
            Assert-Equal $snapFull.HasUnresolvedTestLocks $false "Valid PID + pin locks must keep HasUnresolvedTestLocks=false"
            Assert-Equal $snapFull.LiveLocks.Count 2 "Expected 2 live locks (1 PID + 1 live pin)"
            $pidEntry = @($snapFull.LiveLocks | Where-Object { -not $_.Pinned })[0]
            $pinEntry = @($snapFull.LiveLocks | Where-Object { $_.Pinned })[0]
            Assert-Equal $pidEntry.Pinned $false "Regular PID lock must expose Pinned=false"
            Assert-Equal $pidEntry.Pid $livePid "Live PID mismatch"
            Assert-Equal $pinEntry.Pinned $true "Pin lock must expose Pinned=true"
            Assert-Equal $pinEntry.RunDir "pinned-run-123" "Pin lock RunDir mismatch"
            Assert-True ($snapFull.DeadLockFiles -contains $stalePinPath) "Stale current-user pin must be classified into DeadLockFiles"
            Assert-True ([System.IO.File]::Exists($stalePinPath)) "Get-AgyTestLocksSnapshot must remain read-only and NOT delete stale pin"

            $crbLocks = @(Get-CrbTestLocks -RamDiskRoot "${ramDrive}:\")
            Assert-Equal $crbLocks.Count 2 "Get-CrbTestLocks must return live PID + live pin and exclude stale current-user pin"

            # 13c. Unparseable junk .json triggers HasUnresolvedTestLocks = $true
            $junkLock = Join-Path $locksDir "bad-junk.json"
            [System.IO.File]::WriteAllText($junkLock, "{corrupt")
            $snapJunk = Get-AgyTestLocksSnapshot -LocksDir $locksDir -UserTestsDir $userTestsDir
            Assert-Equal $snapJunk.HasUnresolvedTestLocks $true "Unparseable junk must set HasUnresolvedTestLocks=true"
            Assert-True ([System.IO.File]::Exists($junkLock)) "Unparseable junk lock must not be deleted"
            Remove-Item -LiteralPath $junkLock -Force

            # 13d. Live filename-fallback lock with corrupt JSON (RunDir=$null) triggers HasUnresolvedTestLocks = $true
            [System.IO.File]::WriteAllText($liveLockPath, "{corrupt")
            $snapFallback = Get-AgyTestLocksSnapshot -LocksDir $locksDir -UserTestsDir $userTestsDir
            Assert-Equal $snapFallback.HasUnresolvedTestLocks $true "Corrupt live filename-fallback lock must set HasUnresolvedTestLocks=true"
            $snapLocks = @(Get-CrbTestLocks -RamDiskRoot "${ramDrive}:\")
            $fbPidLock = @($snapLocks | Where-Object { -not $_.Pinned })[0]
            Assert-Equal $fbPidLock.Pid $livePid "Live fallback PID mismatch"
            Assert-Equal $fbPidLock.RunDir $null "Live fallback RunDir should be null"

            # 13e. Fail-closed invalid/corrupt PID & pin locks never classify into DeadLockFiles
            [System.IO.File]::WriteAllText($liveLockPath, "{`"pid`":$livePid,`"startFileTimeUtc`":`"$liveFt`",`"kind`":`"test`",`"runDir`":`"live-run`"}")
            foreach ($badLockCase in @(
                @{ File = "0-133800000000000000-test-badpid00.json"; Content = '{"pid":0,"startFileTimeUtc":"133800000000000000","kind":"test","runDir":"old-orphan-run"}'; Label = "pid=0 JSON" },
                @{ File = "neg-133800000000000000-test-badpid01.json"; Content = '{"pid":-5,"startFileTimeUtc":"133800000000000000","kind":"test","runDir":"old-orphan-run"}'; Label = "pid=-5 JSON" },
                @{ File = "999999-notanumber-test-badft000.json"; Content = '{"pid":999999,"startFileTimeUtc":"notanumber","kind":"test","runDir":"old-orphan-run"}'; Label = "non-numeric startFileTimeUtc JSON" },
                @{ File = "0-133800000000000000-test-badfb000.json"; Content = '{corrupt'; Label = "pid=0 corrupt filename-fallback" },
                @{ File = "pin-$userKey-00000000.json"; Content = "{`"schemaVersion`":1,`"kind`":`"pin`",`"userKey`":`"$userKey`",`"runDir`":`"pinned-run-123`"}"; Label = "hash8-mismatched pin JSON" },
                @{ File = "pin-bad.json"; Content = "{`"schemaVersion`":1,`"kind`":`"pin`"}"; Label = "malformed pin filename" }
            )) {
                $badLockPath = Join-Path $locksDir $badLockCase.File
                [System.IO.File]::WriteAllText($badLockPath, $badLockCase.Content)
                try {
                    $snapBad = Get-AgyTestLocksSnapshot -LocksDir $locksDir -UserTestsDir $userTestsDir
                    Assert-Equal $snapBad.HasUnresolvedTestLocks $true "$($badLockCase.Label) must set HasUnresolvedTestLocks=true"
                    Assert-True (-not ($snapBad.DeadLockFiles -contains $badLockPath)) "$($badLockCase.Label) must NOT be classified into DeadLockFiles"
                    Assert-True ([System.IO.File]::Exists($badLockPath)) "$($badLockCase.Label) lock file must remain intact"
                }
                finally {
                    Remove-Item -LiteralPath $badLockPath -Force -ErrorAction SilentlyContinue
                }
            }
        }
        finally {
            if ($null -ne $sleeper -and (-not $sleeper.HasExited)) {
                try { $sleeper.Kill(); $sleeper.WaitForExit(3000) | Out-Null } catch {}
            }
            Remove-DirectoryTreeSafe -Path $case13Root
            Reset-BewCaseState
        }
    }

    Assert-Test "10ab. Invoke-CachedBuild omitted Command & -NoCache parity (incl. RUSTC_WRAPPER / SCCACHE_DIR)" {
        $invokeScript = Join-Path $toolsDir "Invoke-CachedBuild.ps1"
        $pyExe = Resolve-PythonToolCommand
        $dataDir = Get-CrbDataDir
        [System.IO.Directory]::CreateDirectory($dataDir) | Out-Null
        $cfgPath = Join-Path $dataDir "config.json"
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

        $sess10 = New-TestRunspaceSession
        try {
            $runInvoke = {
                param([string]$ScriptLine)
                return Invoke-InRunspaceSession -Session $sess10 -ScriptText $ScriptLine
            }

            $rNoCmd = & $runInvoke "& '$invokeScript' -ProjectPath '$projRoot'; exit `$LASTEXITCODE"
            Assert-True ($rNoCmd.ExitCode -ne 0) "Omitted Command must exit non-zero"
            Assert-True ($rNoCmd.Output -match 'No build command provided\.') "Omitted Command must print friendly message: $($rNoCmd.Output)"

            $envProbe = "import json, os; print(json.dumps({'CCACHE_DISABLE': os.environ.get('CCACHE_DISABLE'), 'RUSTC_WRAPPER': os.environ.get('RUSTC_WRAPPER'), 'SCCACHE_DIR': os.environ.get('SCCACHE_DIR')}))"
            $checkNoCacheMode = {
                param([string]$Label, [string]$ExtraFlag = "")
                $cmdLine = "`$env:RUSTC_WRAPPER = 'sccache'; `$env:SCCACHE_DIR = 'C:\fake-sccache'; & '$invokeScript' -ProjectPath '$projRoot' -NoCache $ExtraFlag -- '$pyExe' -c `"$envProbe`"; exit `$LASTEXITCODE"
                $res = & $runInvoke $cmdLine
                Assert-Equal $res.ExitCode 0 "$Label -NoCache python probe failed ($($res.ExitCode)): $($res.Output)"
                $jsonLine = ($res.Output -split "`r?`n" | Where-Object { $_.Trim() -match '^\{.*\}$' } | Select-Object -Last 1)
                Assert-True (-not [string]::IsNullOrWhiteSpace($jsonLine)) "$Label missing JSON line: $($res.Output)"
                $parsed = $jsonLine | ConvertFrom-Json
                Assert-Equal $parsed.CCACHE_DISABLE "1" "$Label -NoCache must set CCACHE_DISABLE=1"
                Assert-True ($null -eq $parsed.RUSTC_WRAPPER) "$Label -NoCache must clear RUSTC_WRAPPER (got '$($parsed.RUSTC_WRAPPER)')"
                Assert-True ($null -eq $parsed.SCCACHE_DIR) "$Label -NoCache must clear SCCACHE_DIR (got '$($parsed.SCCACHE_DIR)')"
            }

            $dormCfg = [ordered]@{ schemaVersion = 1; state = "dormant"; ownershipMode = "managed"; pendingJob = $null; volume = [ordered]@{ driveLetter = $null }; build = [ordered]@{ rootSubfolder = ""; ccacheEnabled = $true } }
            [System.IO.File]::WriteAllText($cfgPath, (($dormCfg | ConvertTo-Json -Depth 6) + "`n"), $utf8NoBom)
            & $checkNoCacheMode "Dormant"

            $missingDrive = @(Get-FreeTestDriveLetters -Count 1 -ExcludeLetters @($ramDrive))[0]
            $fallbackCfg = [ordered]@{ schemaVersion = 1; state = "active"; ownershipMode = "managed"; pendingJob = $null; volume = [ordered]@{ driveLetter = $missingDrive }; build = [ordered]@{ rootSubfolder = ""; ccacheEnabled = $true } }
            [System.IO.File]::WriteAllText($cfgPath, (($fallbackCfg | ConvertTo-Json -Depth 6) + "`n"), $utf8NoBom)
            & $checkNoCacheMode "Disk-Fallback" "-AllowDiskFallback -SkipMemWarmup"

            $actCfg = [ordered]@{ schemaVersion = 1; state = "active"; ownershipMode = "managed"; pendingJob = $null; volume = [ordered]@{ driveLetter = $ramDrive }; build = [ordered]@{ rootSubfolder = ""; ccacheEnabled = $true; pioLibDepsPoolEnabled = $false } }
            [System.IO.File]::WriteAllText($cfgPath, (($actCfg | ConvertTo-Json -Depth 6) + "`n"), $utf8NoBom)
            & $checkNoCacheMode "Active" "-SkipMemWarmup"
        }
        finally {
            Close-TestRunspaceSession -Session $sess10
            Reset-BewCaseState
        }
    }

    Assert-Test "7. Invoke-CachedBuild.ps1 exit-code & PS error handling (Dormant & Active)" {
        $invokeScript = Join-Path $toolsDir "Invoke-CachedBuild.ps1"
        $dataDir = Get-CrbDataDir
        [System.IO.Directory]::CreateDirectory($dataDir) | Out-Null
        $cfgPath = Join-Path $dataDir "config.json"
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $missingTarget = Join-Path $testRoot "nonexistent_target_xyz"

        $handledScript = Join-Path $testRoot "handled_ok.ps1"
        [System.IO.File]::WriteAllText($handledScript, "try { Get-Item '$missingTarget' -ErrorAction Stop | Out-Null } catch { Write-Output 'CAUGHT_OK' }`nexit 0`n", $utf8NoBom)

        $silentScript = Join-Path $testRoot "silently_ok.ps1"
        [System.IO.File]::WriteAllText($silentScript, "`$null = Get-Item '$missingTarget' -ErrorAction SilentlyContinue`nWrite-Output 'SILENT_OK'`nexit 0`n", $utf8NoBom)

        $sess7 = New-TestRunspaceSession
        try {
            $runInvoke = {
                param([string]$ScriptLine)
                return Invoke-InRunspaceSession -Session $sess7 -ScriptText $ScriptLine
            }

            $dormantCfg = [ordered]@{
                schemaVersion = 1
                state         = "dormant"
                ownershipMode = "managed"
                pendingJob    = $null
                volume        = [ordered]@{ driveLetter = $null }
                build         = [ordered]@{ rootSubfolder = ""; ccacheEnabled = $false }
            }
            [System.IO.File]::WriteAllText($cfgPath, (($dormantCfg | ConvertTo-Json -Depth 6) + "`n"), $utf8NoBom)

            $rD1 = & $runInvoke "& '$invokeScript' -ProjectPath '$projRoot' -- nonexistent_crb_cmd_99999 --arg1; exit `$LASTEXITCODE"
            Assert-True ($rD1.ExitCode -ne 0) "Dormant unresolvable command must exit non-zero (got $($rD1.ExitCode)): $($rD1.Output)"

            $rD2 = & $runInvoke "& '$invokeScript' -ProjectPath '$projRoot' -- Get-Item '$missingTarget'; exit `$LASTEXITCODE"
            Assert-True ($rD2.ExitCode -ne 0) "Dormant uncaught non-terminating PS cmdlet failure must exit non-zero (got $($rD2.ExitCode)): $($rD2.Output)"

            $rD3 = & $runInvoke "& '$invokeScript' -ProjectPath '$projRoot' -- '$handledScript'; exit `$LASTEXITCODE"
            Assert-Equal $rD3.ExitCode 0 "Dormant .ps1 with handled try/catch must exit 0 (got $($rD3.ExitCode)): $($rD3.Output)"
            Assert-True ($rD3.Output -match 'CAUGHT_OK') "Dormant handled script missing CAUGHT_OK: $($rD3.Output)"

            $rD4 = & $runInvoke "& '$invokeScript' -ProjectPath '$projRoot' -- '$silentScript'; exit `$LASTEXITCODE"
            Assert-Equal $rD4.ExitCode 0 "Dormant .ps1 with -ErrorAction SilentlyContinue must exit 0 (got $($rD4.ExitCode)): $($rD4.Output)"
            Assert-True ($rD4.Output -match 'SILENT_OK') "Dormant silent script missing SILENT_OK: $($rD4.Output)"

            $rD5 = & $runInvoke "& '$invokeScript' -ProjectPath '$projRoot' -- cmd /c 'exit 42'; exit `$LASTEXITCODE"
            Assert-Equal $rD5.ExitCode 42 "Dormant native exit 42 must preserve exit code 42: $($rD5.Output)"

            $rD6 = & $runInvoke "& '$invokeScript' -ProjectPath '$projRoot' -- cmd /c 'echo stderr_ok 1>&2 & exit 0'; exit `$LASTEXITCODE"
            Assert-Equal $rD6.ExitCode 0 "Dormant native exit 0 with stderr must still exit 0: $($rD6.Output)"

            $activeCfg = [ordered]@{
                schemaVersion = 1
                state         = "active"
                ownershipMode = "managed"
                pendingJob    = $null
                volume        = [ordered]@{ driveLetter = $ramDrive }
                build         = [ordered]@{
                    rootSubfolder        = ""
                    ccacheEnabled        = $false
                    vmWarmupEnabled      = $false
                }
            }
            [System.IO.File]::WriteAllText($cfgPath, (($activeCfg | ConvertTo-Json -Depth 6) + "`n"), $utf8NoBom)

            $rA1 = & $runInvoke "& '$invokeScript' -ProjectPath '$projRoot' -SkipMemWarmup -- nonexistent_crb_cmd_99999 --arg1; exit `$LASTEXITCODE"
            Assert-True ($rA1.ExitCode -ne 0) "Active unresolvable command must exit non-zero (got $($rA1.ExitCode)): $($rA1.Output)"

            $rA2 = & $runInvoke "& '$invokeScript' -ProjectPath '$projRoot' -SkipMemWarmup -- Get-Item '$missingTarget'; exit `$LASTEXITCODE"
            Assert-True ($rA2.ExitCode -ne 0) "Active uncaught non-terminating PS cmdlet failure must exit non-zero (got $($rA2.ExitCode)): $($rA2.Output)"

            $rA3 = & $runInvoke "& '$invokeScript' -ProjectPath '$projRoot' -SkipMemWarmup -- '$handledScript'; exit `$LASTEXITCODE"
            Assert-Equal $rA3.ExitCode 0 "Active .ps1 with handled try/catch must exit 0 (got $($rA3.ExitCode)): $($rA3.Output)"
            Assert-True ($rA3.Output -match 'CAUGHT_OK') "Active handled script missing CAUGHT_OK: $($rA3.Output)"

            $rA4 = & $runInvoke "& '$invokeScript' -ProjectPath '$projRoot' -SkipMemWarmup -- '$silentScript'; exit `$LASTEXITCODE"
            Assert-Equal $rA4.ExitCode 0 "Active .ps1 with -ErrorAction SilentlyContinue must exit 0 (got $($rA4.ExitCode)): $($rA4.Output)"
            Assert-True ($rA4.Output -match 'SILENT_OK') "Active silent script missing SILENT_OK: $($rA4.Output)"

            $rA5 = & $runInvoke "& '$invokeScript' -ProjectPath '$projRoot' -SkipMemWarmup -- cmd /c 'exit 42'; exit `$LASTEXITCODE"
            Assert-Equal $rA5.ExitCode 42 "Active native exit 42 must preserve exit code 42: $($rA5.Output)"

            $rA6 = & $runInvoke "& '$invokeScript' -ProjectPath '$projRoot' -SkipMemWarmup -- cmd /c 'echo stderr_ok 1>&2 & exit 0'; exit `$LASTEXITCODE"
            Assert-Equal $rA6.ExitCode 0 "Active native exit 0 with stderr must still exit 0: $($rA6.Output)"

            $ctxCheck = Get-ProjectRamContext -Path $projRoot
            $locksDirCheck = Join-Path (Get-ProjectRamBuildRoot -ProjectKey $ctxCheck.ProjectKey -RamDiskRoot "${ramDrive}:\") ".build-locks"
            $remainingLocks = @(Get-ChildItem -LiteralPath $locksDirCheck -Filter "*.json" -File -ErrorAction SilentlyContinue)
            Assert-Equal $remainingLocks.Count 0 "Active mode must release .build-locks after command failure"
        }
        finally {
            Close-TestRunspaceSession -Session $sess7
            Remove-Item -LiteralPath $handledScript -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $silentScript -Force -ErrorAction SilentlyContinue
            Reset-BewCaseState
        }
    }

    Invoke-RegisteredCrbTests -Salt 'BuildEnvTempAndCcache'
}
finally {
    foreach ($p in $spawnedBewProcs) {
        try { if (-not $p.HasExited) { $p.Kill(); $p.WaitForExit(2000) | Out-Null } } catch {}
    }
    if ($substMapped) {
        Remove-TestSubstDrive -DriveLetter $ramDrive
    }
    if ($null -eq $savedAppData) { Remove-Item Env:\ANTIGRAVITY_APP_DATA_DIR -ErrorAction SilentlyContinue } else { $env:ANTIGRAVITY_APP_DATA_DIR = $savedAppData }
    if ($null -eq $savedCrbData) { Remove-Item Env:\CACHED_RAM_BUILD_DATA_DIR -ErrorAction SilentlyContinue } else { $env:CACHED_RAM_BUILD_DATA_DIR = $savedCrbData }
    if ($null -eq $savedExecData) { Remove-Item Env:\ANTIGRAVITY_EXECUTABLE_DATA_DIR -ErrorAction SilentlyContinue } else { $env:ANTIGRAVITY_EXECUTABLE_DATA_DIR = $savedExecData }
    if ($null -eq $savedTemp) { Remove-Item Env:\TEMP -ErrorAction SilentlyContinue } else { $env:TEMP = $savedTemp }
    if ($null -eq $savedTmp) { Remove-Item Env:\TMP -ErrorAction SilentlyContinue } else { $env:TMP = $savedTmp }
    if ($null -eq $savedAgyFixedTemp) { Remove-Item Env:\AGY_TEST_FIXED_TEMP_DIR -ErrorAction SilentlyContinue } else { $env:AGY_TEST_FIXED_TEMP_DIR = $savedAgyFixedTemp }
    if ($null -eq $savedCrbFixedTemp) { Remove-Item Env:\CRB_TEST_FIXED_TEMP_DIR -ErrorAction SilentlyContinue } else { $env:CRB_TEST_FIXED_TEMP_DIR = $savedCrbFixedTemp }
    if ($null -eq $savedAgyScratchActive) { Remove-Item Env:\AGY_TEST_RAM_SCRATCH_ACTIVE -ErrorAction SilentlyContinue } else { $env:AGY_TEST_RAM_SCRATCH_ACTIVE = $savedAgyScratchActive }
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-CrbTestSuite -SuiteName "BuildEnv Temp & Ccache"
