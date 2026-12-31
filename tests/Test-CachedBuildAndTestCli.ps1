#Requires -Version 5.1
<#
.SYNOPSIS
    Tests Invoke-CachedBuild & Invoke-CachedTest MSVCRT native args (Python & C# probes),
    RAM TEMP redirection, LASTEXITCODE propagation, -NoRamTemp bypass, and re-entrancy.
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
. (Join-Path $PSScriptRoot "lib\TestGitFixtures.ps1")
Initialize-CrbTestCounters

$savedAppData = $env:ANTIGRAVITY_APP_DATA_DIR
$savedCrbData = $env:CACHED_RAM_BUILD_DATA_DIR
$savedExecData = $env:ANTIGRAVITY_EXECUTABLE_DATA_DIR
$savedTemp = $env:TEMP
$savedTmp = $env:TMP
$savedAgyFixedTemp = $env:AGY_TEST_FIXED_TEMP_DIR
$savedCrbFixedTemp = $env:CRB_TEST_FIXED_TEMP_DIR
$savedAgyScratchActive = $env:AGY_TEST_RAM_SCRATCH_ACTIVE
$savedPyNoBytecode = $env:PYTHONDONTWRITEBYTECODE

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_bew_cbtc_" + [Guid]::NewGuid().ToString("N"))
$appData = Join-Path $testRoot "appData"
$ramBacking = Join-Path $testRoot "ramBacking"
$projRoot = Join-Path $testRoot "Sample Pio Project"
[System.IO.Directory]::CreateDirectory($appData) | Out-Null
[System.IO.Directory]::CreateDirectory($ramBacking) | Out-Null
[System.IO.Directory]::CreateDirectory($projRoot) | Out-Null

$ramDrive = $null
$substMapped = $false
$probeInfo = $null

try {
    $ramDrive = New-TestSubstDrive -BackingPath $ramBacking
    $substMapped = $true

    $env:ANTIGRAVITY_APP_DATA_DIR = $appData
    Remove-Item Env:\CACHED_RAM_BUILD_DATA_DIR -ErrorAction SilentlyContinue
    Remove-Item Env:\ANTIGRAVITY_EXECUTABLE_DATA_DIR -ErrorAction SilentlyContinue

    . $buildEnvScript

    $pyExe = Resolve-PythonToolCommand
    $probeInfo = Resolve-CrbTestArgProbeExe -DestinationDir $testRoot
    $csProbeExe = $probeInfo.Path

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

    Assert-Test "10. Invoke-CachedBuild & Invoke-CachedTest MSVCRT args, Python/C# probes, TEMP redirection & LASTEXITCODE" {
        $buildProbePy = Join-Path $testRoot "argv_probe_10.py"
        $testProbePy = Join-Path $testRoot "ct_probe_14a.py"
        $fakeOrigTemp = Join-Path $testRoot "orig_temp_14a"
        $invokeScript = Join-Path $toolsDir "Invoke-CachedBuild.ps1"
        $invokeTestScript = Join-Path $toolsDir "Invoke-CachedTest.ps1"
        try {
            [System.IO.Directory]::CreateDirectory($fakeOrigTemp) | Out-Null
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText($buildProbePy, "import json, sys`nprint(json.dumps(sys.argv[1:]))`n", $utf8NoBom)
            [System.IO.File]::WriteAllText($testProbePy, "import json, os, sys`nprint(json.dumps({'args': sys.argv[1:], 'TEMP': os.environ.get('TEMP'), 'TMP': os.environ.get('TMP'), 'CRB_FIXED': os.environ.get('CRB_TEST_FIXED_TEMP_DIR'), 'AGY_FIXED': os.environ.get('AGY_TEST_FIXED_TEMP_DIR'), 'ACTIVE': os.environ.get('AGY_TEST_RAM_SCRATCH_ACTIVE')}))`n", $utf8NoBom)

            $dataDir = Get-CrbDataDir
            $cfgPath = Join-Path $dataDir "config.json"
            Write-TestConfig -ConfigPath $cfgPath -State "active" -DriveLetter $ramDrive -PioLibDepsPoolEnabled $false
            $locksDir = "${ramDrive}:\tests\.locks"
            $userKey = Get-SanitizedCrbUserKey
            $userTestsDir = "${ramDrive}:\tests\$userKey"
            [System.IO.Directory]::CreateDirectory($locksDir) | Out-Null

            $combinedChildScript = @"
[Console]::Out.WriteLine('---CRB_T10C_BEGIN---'); [Console]::Out.Flush()
& '$invokeScript' -ProjectPath '$projRoot' -SkipMemWarmup -- '$pyExe' '$buildProbePy' '' 'a"b' 'space val'
`$ec10c = `$LASTEXITCODE
[Console]::Out.WriteLine("T10C_EXIT=`$ec10c"); [Console]::Out.WriteLine('---CRB_T10C_END---')

[Console]::Out.WriteLine('---CRB_T10D_BEGIN---'); [Console]::Out.Flush()
& '$invokeScript' -ProjectPath '$projRoot' -SkipMemWarmup -- '$csProbeExe' 'C:\a b\' '' 'x"y'
`$ec10d = `$LASTEXITCODE
[Console]::Out.WriteLine("T10D_EXIT=`$ec10d"); [Console]::Out.WriteLine('---CRB_T10D_END---')

[Console]::Out.WriteLine('---CRB_T14PY_BEGIN---'); [Console]::Out.Flush()
& '$invokeTestScript' -ProjectName 'CtDemo' -MinFreeMB 1 -SkipMemWarmup -- '$pyExe' '$testProbePy' '' 'a"b' 'space val'
`$ecPy = `$LASTEXITCODE
[Console]::Out.WriteLine("T14PY_EXIT=`$ecPy"); [Console]::Out.WriteLine('---CRB_T14PY_END---')

[Console]::Out.WriteLine('---CRB_T14CS_BEGIN---'); [Console]::Out.Flush()
& '$invokeTestScript' -ProjectName 'CtCs' -MinFreeMB 1 -SkipMemWarmup -- '$csProbeExe' 'C:\a b\' '' 'x"y'
`$ecCs = `$LASTEXITCODE
[Console]::Out.WriteLine("T14CS_EXIT=`$ecCs"); [Console]::Out.WriteLine('---CRB_T14CS_END---')

[Console]::Out.WriteLine('---CRB_T14EX_BEGIN---'); [Console]::Out.Flush()
& '$invokeTestScript' -ProjectName 'CtExit42' -MinFreeMB 1 -SkipMemWarmup -AlwaysClean -- cmd /c 'exit 42'
`$ecEx = `$LASTEXITCODE
[Console]::Out.WriteLine("T14EX_EXIT=`$ecEx"); [Console]::Out.WriteLine('---CRB_T14EX_END---')
[Console]::Out.Flush()

if (`$ec10c -ne 0) { exit `$ec10c }
if (`$ec10d -ne 0) { exit `$ec10d }
if (`$ecPy -ne 0) { exit `$ecPy }
if (`$ecCs -ne 0) { exit `$ecCs }
exit 0
"@
            $psExeLocal = Join-Path $PSHOME "powershell.exe"
            $enc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($combinedChildScript))
            $psiCt = New-Object System.Diagnostics.ProcessStartInfo
            $psiCt.FileName = $psExeLocal
            $psiCt.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $enc"
            $psiCt.UseShellExecute = $false
            $psiCt.RedirectStandardOutput = $true
            $psiCt.RedirectStandardError = $true
            $psiCt.CreateNoWindow = $true
            $psiCt.EnvironmentVariables["ANTIGRAVITY_APP_DATA_DIR"] = $appData
            $psiCt.EnvironmentVariables["TEMP"] = $fakeOrigTemp
            $psiCt.EnvironmentVariables["TMP"] = $fakeOrigTemp
            foreach ($rmVar in @("CI", "GITHUB_ACTIONS", "AGY_TEST_RAM_SCRATCH_ACTIVE", "AGY_TEST_FIXED_TEMP_DIR", "CRB_TEST_FIXED_TEMP_DIR")) {
                if ($psiCt.EnvironmentVariables.ContainsKey($rmVar)) { $psiCt.EnvironmentVariables.Remove($rmVar) }
            }
            $procCt = [System.Diagnostics.Process]::Start($psiCt)
            try {
                $outTask = $procCt.StandardOutput.ReadToEndAsync()
                $errTask = $procCt.StandardError.ReadToEndAsync()
                $procCt.WaitForExit()
                $combOut = ($outTask.GetAwaiter().GetResult() + "`n" + $errTask.GetAwaiter().GetResult()).Trim()
                $combExit = [int]$procCt.ExitCode
            }
            finally { $procCt.Dispose() }

            Assert-Equal $combExit 0 "Combined 10+14a child failed: $combOut"

            Assert-True ($combOut -match '(?s)---CRB_T10C_BEGIN---\r?\n(.*?)\r?\n---CRB_T10C_END---') "Missing 10c block: $combOut"
            $t10cBlock = $Matches[1]
            Assert-True ($t10cBlock -match '(?m)^T10C_EXIT=0\r?$') "10c failed: $t10cBlock"
            $argvJson = ($t10cBlock -split "`r?`n" | Where-Object { $_.Trim() -match '^\[.*\]$' } | Select-Object -Last 1)
            $gotArgs = ConvertFrom-Json -InputObject $argvJson
            Assert-Equal $gotArgs.Count 3 "Expected 3 preserved native args"
            Assert-Equal $gotArgs[0] "" "Empty arg mismatch"
            Assert-Equal $gotArgs[1] 'a"b' "Embedded quote arg mismatch"
            Assert-Equal $gotArgs[2] "space val" "Spaced arg mismatch"

            Assert-True ($combOut -match '(?s)---CRB_T10D_BEGIN---\r?\n(.*?)\r?\n---CRB_T10D_END---') "Missing 10d block: $combOut"
            $t10dBlock = $Matches[1]
            Assert-True ($t10dBlock -match '(?m)^T10D_EXIT=0\r?$') "10d failed: $t10dBlock"
            $cs10Lines = @($t10dBlock -split "`r?`n" | ForEach-Object { $_.TrimEnd("`r") } | Where-Object { $_ -ne "" })
            Assert-True ($cs10Lines -contains "ARGC=3" -and $cs10Lines -contains "ARG0=C:\a b\" -and $cs10Lines -contains "ARG1=" -and $cs10Lines -contains 'ARG2=x"y') "10d C# probe mismatch: $t10dBlock"

            Assert-True ($combOut -match '(?s)---CRB_T14PY_BEGIN---\r?\n(.*?)\r?\n---CRB_T14PY_END---') "Missing 14a py block: $combOut"
            $pyBlock = $Matches[1]
            Assert-True ($pyBlock -match '(?m)^T14PY_EXIT=0\r?$') "14a py probe failed: $pyBlock"
            $jsonLine = ($pyBlock -split "`r?`n" | Where-Object { $_.Trim() -match '^\{.*\}$' } | Select-Object -Last 1)
            $parsed = $jsonLine | ConvertFrom-Json
            Assert-Equal $parsed.args.Count 3 "Expected 3 MSVCRT forwarded args"
            Assert-Equal $parsed.args[0] "" "14a empty arg mismatch"
            Assert-Equal $parsed.args[1] 'a"b' "14a embedded quote arg mismatch"
            Assert-Equal $parsed.args[2] "space val" "14a space arg mismatch"
            Assert-True ($parsed.TEMP.StartsWith("${userTestsDir}\CtDemo-", [System.StringComparison]::OrdinalIgnoreCase)) "TEMP not redirected: $($parsed.TEMP)"
            Assert-Equal $parsed.TMP $parsed.TEMP "TMP != TEMP"
            Assert-Equal $parsed.CRB_FIXED $fakeOrigTemp "CRB_TEST_FIXED_TEMP_DIR mismatch"
            Assert-Equal $parsed.AGY_FIXED $fakeOrigTemp "AGY_TEST_FIXED_TEMP_DIR mismatch"
            Assert-Equal $parsed.ACTIVE "1" "AGY_TEST_RAM_SCRATCH_ACTIVE must be 1"

            Assert-True ($combOut -match '(?s)---CRB_T14CS_BEGIN---\r?\n(.*?)\r?\n---CRB_T14CS_END---') "Missing 14a C# block: $combOut"
            $csBlock = $Matches[1]
            Assert-True ($csBlock -match '(?m)^T14CS_EXIT=0\r?$') "14a C# probe failed: $csBlock"
            $cs14Lines = @($csBlock -split "`r?`n" | ForEach-Object { $_.TrimEnd("`r") } | Where-Object { $_ -ne "" })
            Assert-True ($cs14Lines -contains "ARGC=3" -and $cs14Lines -contains "ARG0=C:\a b\" -and $cs14Lines -contains "ARG1=" -and $cs14Lines -contains 'ARG2=x"y') "14a C# probe mismatch: $csBlock"

            Assert-True ($combOut -match '(?s)---CRB_T14EX_BEGIN---\r?\n(.*?)\r?\n---CRB_T14EX_END---') "Missing exit 42 block: $combOut"
            $exBlock = $Matches[1]
            Assert-True ($exBlock -match '(?m)^T14EX_EXIT=42\r?$') "Invoke-CachedTest must propagate exit code 42: $exBlock"
            Assert-Equal (@(Get-ChildItem -LiteralPath $locksDir -Filter "*.json" -ErrorAction SilentlyContinue)).Count 0 "Invoke-CachedTest -AlwaysClean must clean lock after non-zero exit"
            Assert-Equal (@(Get-ChildItem -LiteralPath $userTestsDir -Directory -ErrorAction SilentlyContinue)).Count 0 "Invoke-CachedTest -AlwaysClean must clean runDir after non-zero exit"
        }
        finally {
            Remove-Item -LiteralPath $buildProbePy -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $testProbePy -Force -ErrorAction SilentlyContinue
            Remove-DirectoryTreeSafe -Path $fakeOrigTemp
            Reset-BewCaseState
        }
    }

    Assert-Test "14b. Invoke-CachedTest.ps1 -NoRamTemp & re-entrancy" {
        $case14Root = Join-Path $testRoot ("cached_test_14b_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
        $fakeOrigTemp = Join-Path $case14Root "orig_temp"
        $probePy = Join-Path $case14Root "probe_ct.py"
        $invokeTestScript = Join-Path $toolsDir "Invoke-CachedTest.ps1"
        try {
            [System.IO.Directory]::CreateDirectory($fakeOrigTemp) | Out-Null
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText($probePy, "import json, os, sys`nprint(json.dumps({'args': sys.argv[1:], 'TEMP': os.environ.get('TEMP'), 'TMP': os.environ.get('TMP'), 'CRB_FIXED': os.environ.get('CRB_TEST_FIXED_TEMP_DIR'), 'AGY_FIXED': os.environ.get('AGY_TEST_FIXED_TEMP_DIR'), 'ACTIVE': os.environ.get('AGY_TEST_RAM_SCRATCH_ACTIVE')}))`n", $utf8NoBom)

            $dataDir = Get-CrbDataDir
            $cfgPath = Join-Path $dataDir "config.json"
            Write-TestConfig -ConfigPath $cfgPath -State "active" -DriveLetter $ramDrive -LowSpaceWarnPct 5
            $locksDir = "${ramDrive}:\tests\.locks"
            [System.IO.Directory]::CreateDirectory($locksDir) | Out-Null

            $child14bScript = @"
[Console]::Out.WriteLine('---CRB_T14B1_BEGIN---'); [Console]::Out.Flush()
& '$invokeTestScript' -ProjectName 'CtNoRam' -NoRamTemp -SkipMemWarmup -- '$pyExe' '$probePy' 'ok'
`$ec1 = `$LASTEXITCODE
[Console]::Out.WriteLine("T14B1_EXIT=`$ec1"); [Console]::Out.WriteLine('---CRB_T14B1_END---')

[Console]::Out.WriteLine('---CRB_T14B3_BEGIN---'); [Console]::Out.Flush()
& '$invokeTestScript' -ProjectName 'CtPctDefault' -SkipMemWarmup -- '$pyExe' '$probePy' 'pct'
`$ec3 = `$LASTEXITCODE
[Console]::Out.WriteLine("T14B3_EXIT=`$ec3"); [Console]::Out.WriteLine('---CRB_T14B3_END---')

`$env:AGY_TEST_RAM_SCRATCH_ACTIVE = '1'
`$env:AGY_TEST_FIXED_TEMP_DIR = 'C:\pre_fixed'
`$env:CRB_TEST_FIXED_TEMP_DIR = 'C:\pre_fixed'

[Console]::Out.WriteLine('---CRB_T14B2_BEGIN---'); [Console]::Out.Flush()
& '$invokeTestScript' -ProjectName 'CtReentrant' -MinFreeMB 1 -SkipMemWarmup -- '$pyExe' '$probePy'
`$ec2 = `$LASTEXITCODE
[Console]::Out.WriteLine("T14B2_EXIT=`$ec2"); [Console]::Out.WriteLine('---CRB_T14B2_END---')

Remove-Item Env:\AGY_TEST_RAM_SCRATCH_ACTIVE -ErrorAction SilentlyContinue
Remove-Item Env:\AGY_TEST_FIXED_TEMP_DIR -ErrorAction SilentlyContinue
Remove-Item Env:\CRB_TEST_FIXED_TEMP_DIR -ErrorAction SilentlyContinue

[Console]::Out.WriteLine('---CRB_T14B4_BEGIN---'); [Console]::Out.Flush()
& '$invokeTestScript' -ProjectName 'CtEstFlags' -MinFreeMB 1 -EstimatedRamDiskMB 64 -AdditionalRamTargetMB 256 -AdditionalRamMinMB 128 -SkipMemWarmup -- '$pyExe' '$probePy' 'est'
`$ec4 = `$LASTEXITCODE
[Console]::Out.WriteLine("T14B4_EXIT=`$ec4"); [Console]::Out.WriteLine('---CRB_T14B4_END---')
[Console]::Out.Flush()

if (`$ec1 -ne 0) { exit `$ec1 }
if (`$ec3 -ne 0) { exit `$ec3 }
if (`$ec2 -ne 0) { exit `$ec2 }
if (`$ec4 -ne 0) { exit `$ec4 }
exit 0
"@
            $psExeLocal = Join-Path $PSHOME "powershell.exe"
            $enc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($child14bScript))
            $psiCt = New-Object System.Diagnostics.ProcessStartInfo
            $psiCt.FileName = $psExeLocal
            $psiCt.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $enc"
            $psiCt.UseShellExecute = $false
            $psiCt.RedirectStandardOutput = $true
            $psiCt.RedirectStandardError = $true
            $psiCt.CreateNoWindow = $true
            $psiCt.EnvironmentVariables["ANTIGRAVITY_APP_DATA_DIR"] = $appData
            $psiCt.EnvironmentVariables["TEMP"] = $fakeOrigTemp
            $psiCt.EnvironmentVariables["TMP"] = $fakeOrigTemp
            foreach ($rmVar in @("CI", "GITHUB_ACTIONS", "AGY_TEST_RAM_SCRATCH_ACTIVE", "AGY_TEST_FIXED_TEMP_DIR", "CRB_TEST_FIXED_TEMP_DIR")) {
                if ($psiCt.EnvironmentVariables.ContainsKey($rmVar)) { $psiCt.EnvironmentVariables.Remove($rmVar) }
            }
            $procCt = [System.Diagnostics.Process]::Start($psiCt)
            try {
                $outTask = $procCt.StandardOutput.ReadToEndAsync()
                $errTask = $procCt.StandardError.ReadToEndAsync()
                $procCt.WaitForExit()
                $resOut = ($outTask.GetAwaiter().GetResult() + "`n" + $errTask.GetAwaiter().GetResult()).Trim()
                $resExit = [int]$procCt.ExitCode
            }
            finally { $procCt.Dispose() }

            Assert-Equal $resExit 0 "Invoke-CachedTest 14b failed: $resOut"

            Assert-True ($resOut -match '(?s)---CRB_T14B1_BEGIN---\r?\n(.*?)\r?\n---CRB_T14B1_END---') "Missing T14B1 block: $resOut"
            $b1 = $Matches[1]
            $noRamJson = ($b1 -split "`r?`n" | Where-Object { $_.Trim() -match '^\{.*\}$' } | Select-Object -Last 1) | ConvertFrom-Json
            Assert-Equal $noRamJson.TEMP $fakeOrigTemp "-NoRamTemp must keep original TEMP"

            Assert-True ($resOut -match '(?s)---CRB_T14B3_BEGIN---\r?\n(.*?)\r?\n---CRB_T14B3_END---') "Missing T14B3 block: $resOut"
            $b3 = $Matches[1]
            Assert-True ($b3 -match '(?m)^T14B3_EXIT=0\r?$') "Omitted -MinFreeMB Invoke-CachedTest failed: $b3"
            $pctJson = ($b3 -split "`r?`n" | Where-Object { $_.Trim() -match '^\{.*\}$' } | Select-Object -Last 1) | ConvertFrom-Json
            $diPct = New-Object System.IO.DriveInfo("${ramDrive}:\")
            $freePct = if ($diPct.TotalSize -gt 0) { (100.0 * [double]$diPct.AvailableFreeSpace) / [double]$diPct.TotalSize } else { 0.0 }
            $userTestsDirPct = Join-Path "${ramDrive}:\tests" (Get-SanitizedCrbUserKey)
            if ($freePct -ge 5.0) {
                Assert-True ($pctJson.TEMP.StartsWith("${userTestsDirPct}\CtPctDefault-", [System.StringComparison]::OrdinalIgnoreCase)) "Omitted -MinFreeMB must activate RAM scratch when freePct ($freePct) >= 5%: $($pctJson.TEMP)"
            } else {
                Assert-Equal $pctJson.TEMP $fakeOrigTemp "Omitted -MinFreeMB must fall back to orig TEMP when freePct ($freePct) < 5%"
            }

            Assert-True ($resOut -match '(?s)---CRB_T14B2_BEGIN---\r?\n(.*?)\r?\n---CRB_T14B2_END---') "Missing T14B2 block: $resOut"
            $b2 = $Matches[1]
            $reJson = ($b2 -split "`r?`n" | Where-Object { $_.Trim() -match '^\{.*\}$' } | Select-Object -Last 1) | ConvertFrom-Json
            Assert-Equal $reJson.TEMP $fakeOrigTemp "Re-entrant Invoke-CachedTest must keep outer TEMP"
            Assert-Equal $reJson.CRB_FIXED "C:\pre_fixed" "Re-entrant Invoke-CachedTest must preserve CRB_TEST_FIXED_TEMP_DIR"

            Assert-True ($resOut -match '(?s)---CRB_T14B4_BEGIN---\r?\n(.*?)\r?\n---CRB_T14B4_END---') "Missing T14B4 block: $resOut"
            $b4 = $Matches[1]
            Assert-True ($b4 -match '(?m)^T14B4_EXIT=0\r?$') "EstimatedRamDiskMB Invoke-CachedTest failed: $b4"
            $estJson = ($b4 -split "`r?`n" | Where-Object { $_.Trim() -match '^\{.*\}$' } | Select-Object -Last 1) | ConvertFrom-Json
            Assert-Equal $estJson.args[0] "est" "EstimatedRamDiskMB probe arg mismatch"
            Assert-True ($estJson.TEMP.StartsWith("${userTestsDirPct}\CtEstFlags-", [System.StringComparison]::OrdinalIgnoreCase)) "EstimatedRamDiskMB must redirect TEMP to RAM scratch: $($estJson.TEMP)"
            Assert-Equal (@(Get-ChildItem -LiteralPath $locksDir -Filter "*.json" -ErrorAction SilentlyContinue)).Count 0 "-NoRamTemp/re-entrant Invoke-CachedTest must create zero locks"
        }
        finally {
            Remove-DirectoryTreeSafe -Path $case14Root
            Reset-BewCaseState
        }
    }

    Assert-Test "14c. CLI parameter contracts (-MemWarmupMinMB / -MemWarmupTriggerMB alias & Invoke-CachedTest estimation flags)" {
        $invokeScript = Join-Path $toolsDir "Invoke-CachedBuild.ps1"
        $invokeTestScript = Join-Path $toolsDir "Invoke-CachedTest.ps1"

        $buildCmd = Get-Command $invokeScript
        Assert-True ($buildCmd.Parameters.ContainsKey('MemWarmupMinMB')) "Invoke-CachedBuild.ps1 must expose -MemWarmupMinMB"
        Assert-True (-not $buildCmd.Parameters.ContainsKey('MemWarmupTriggerMB')) "Invoke-CachedBuild.ps1 must not expose -MemWarmupTriggerMB as a separate parameter"
        Assert-True ($buildCmd.Parameters['MemWarmupMinMB'].Aliases -contains 'MemWarmupTriggerMB') "Invoke-CachedBuild.ps1 -MemWarmupMinMB must keep MemWarmupTriggerMB alias"

        $initCmd = Get-Command 'Initialize-ProjectBuildEnv'
        Assert-True ($initCmd.Parameters.ContainsKey('MemWarmupMinMB')) "Initialize-ProjectBuildEnv must expose -MemWarmupMinMB"
        Assert-True ($initCmd.Parameters['MemWarmupMinMB'].Aliases -contains 'MemWarmupTriggerMB') "Initialize-ProjectBuildEnv -MemWarmupMinMB must keep MemWarmupTriggerMB alias"

        $testCmd = Get-Command $invokeTestScript
        foreach ($pName in @('EstimatedRamDiskMB', 'AdditionalRamTargetMB', 'AdditionalRamMinMB', 'SkipMemWarmup', 'AlwaysClean')) {
            Assert-True ($testCmd.Parameters.ContainsKey($pName)) "Invoke-CachedTest.ps1 must expose -$pName"
        }

        $dataDir = Get-CrbDataDir
        $cfgPath = Join-Path $dataDir "config.json"
        Write-TestConfig -ConfigPath $cfgPath -State "active" -DriveLetter $ramDrive -PioLibDepsPoolEnabled $false
        $probePy = Join-Path $testRoot "cli_alias_probe.py"
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($probePy, "import sys; print('ALIAS_PROBE_' + '_'.join(sys.argv[1:]))`n", $utf8NoBom)

        try {
            $aliasRes = Invoke-InProcessPowerShell -ScriptText @"
`$ErrorActionPreference = 'Stop'
& '$invokeScript' -ProjectPath '$projRoot' -MemWarmupMinMB 512 -SkipMemWarmup -- '$pyExe' '$probePy' 'min'
if (`$LASTEXITCODE -ne 0) { exit `$LASTEXITCODE }
& '$invokeScript' -ProjectPath '$projRoot' -MemWarmupTriggerMB 512 -SkipMemWarmup -- '$pyExe' '$probePy' 'trig'
exit `$LASTEXITCODE
"@
            Assert-Equal $aliasRes.ExitCode 0 "Invoke-CachedBuild -MemWarmupMinMB / -MemWarmupTriggerMB alias invocation failed: $($aliasRes.Output)"
            Assert-True ($aliasRes.Output -match 'ALIAS_PROBE_min') "Missing ALIAS_PROBE_min output: $($aliasRes.Output)"
            Assert-True ($aliasRes.Output -match 'ALIAS_PROBE_trig') "Missing ALIAS_PROBE_trig output: $($aliasRes.Output)"
        }
        finally {
            Remove-Item -LiteralPath $probePy -Force -ErrorAction SilentlyContinue
            Reset-BewCaseState
        }
    }

    Assert-Test "14d. Invoke-CachedTest.ps1 default keep-on-failure retention vs AGY_TEST_ALWAYS_CLEAN=1" {
        $invokeTestScript = Join-Path $toolsDir "Invoke-CachedTest.ps1"
        $dataDir = Get-CrbDataDir
        $cfgPath = Join-Path $dataDir "config.json"
        $locksDir = "${ramDrive}:\tests\.locks"
        $userKey = Get-SanitizedCrbUserKey
        $userTestsDir = "${ramDrive}:\tests\$userKey"
        $fakeOrigTemp = Join-Path $testRoot "orig_temp_14d"
        [System.IO.Directory]::CreateDirectory($fakeOrigTemp) | Out-Null
        [System.IO.Directory]::CreateDirectory($locksDir) | Out-Null
        Write-TestConfig -ConfigPath $cfgPath -State "active" -DriveLetter $ramDrive -PioLibDepsPoolEnabled $false

        try {
            $failRetainScript = @"
& '$invokeTestScript' -ProjectName 'CtFailRetain' -MinFreeMB 1 -SkipMemWarmup -- cmd /c 'exit 42'
exit `$LASTEXITCODE
"@
            $psExeLocal = Join-Path $PSHOME "powershell.exe"
            $encRet = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($failRetainScript))
            $psiRet = New-Object System.Diagnostics.ProcessStartInfo
            $psiRet.FileName = $psExeLocal
            $psiRet.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encRet"
            $psiRet.UseShellExecute = $false
            $psiRet.RedirectStandardOutput = $true
            $psiRet.RedirectStandardError = $true
            $psiRet.CreateNoWindow = $true
            $psiRet.EnvironmentVariables["ANTIGRAVITY_APP_DATA_DIR"] = $appData
            $psiRet.EnvironmentVariables["TEMP"] = $fakeOrigTemp
            $psiRet.EnvironmentVariables["TMP"] = $fakeOrigTemp
            foreach ($rmVar in @("CI", "GITHUB_ACTIONS", "AGY_TEST_RAM_SCRATCH_ACTIVE", "AGY_TEST_FIXED_TEMP_DIR", "CRB_TEST_FIXED_TEMP_DIR", "AGY_TEST_ALWAYS_CLEAN")) {
                if ($psiRet.EnvironmentVariables.ContainsKey($rmVar)) { $psiRet.EnvironmentVariables.Remove($rmVar) }
            }
            $procRet = [System.Diagnostics.Process]::Start($psiRet)
            try {
                $retOut = ($procRet.StandardOutput.ReadToEndAsync().GetAwaiter().GetResult() + "`n" + $procRet.StandardError.ReadToEndAsync().GetAwaiter().GetResult()).Trim()
                $retExit = [int]$procRet.ExitCode
            }
            finally { $procRet.Dispose() }

            Assert-Equal $retExit 42 "Default keep-on-failure must preserve exit code 42: $retOut"
            Assert-True ($retOut -match 'Retained failed test scratch' -or $retOut -match '\.crb-retained' -or $retOut -match '10 min|10-minute|Pin') "Expected retention notice on failed run: $retOut"
            Assert-Equal (@(Get-ChildItem -LiteralPath $locksDir -Filter "*.json" -ErrorAction SilentlyContinue)).Count 0 "Default keep-on-failure must still remove PID lock file"

            $retainedDirs = @(Get-ChildItem -LiteralPath $userTestsDir -Directory -ErrorAction SilentlyContinue)
            Assert-Equal $retainedDirs.Count 1 "Default keep-on-failure must retain 1 failed runDir"
            $metaPath = Join-Path $retainedDirs[0].FullName ".crb-retained.json"
            Assert-True ([System.IO.File]::Exists($metaPath)) "Retained failed runDir must contain .crb-retained.json"
            $metaObj = ([System.IO.File]::ReadAllText($metaPath)) | ConvertFrom-Json
            Assert-Equal ([int]$metaObj.schemaVersion) 1 ".crb-retained.json schemaVersion must be 1"
            Assert-Equal ([string]$metaObj.status) "failed" ".crb-retained.json status must be failed"
            Assert-Equal ([string]$metaObj.project) "CtFailRetain" ".crb-retained.json project mismatch"
            Assert-Equal ([int]$metaObj.exitCode) 42 ".crb-retained.json exitCode must be 42"
            $finDt = [DateTimeOffset]::Parse([string]$metaObj.finishedAtUtc)
            $expDt = [DateTimeOffset]::Parse([string]$metaObj.expiresAtUtc)
            $ttlSec = ($expDt - $finDt).TotalSeconds
            Assert-True ($ttlSec -ge 595 -and $ttlSec -le 605) "Expected ~600s retention TTL, got $ttlSec"

            Remove-DirectoryTreeSafe -Path $retainedDirs[0].FullName

            $psiEnvClean = New-Object System.Diagnostics.ProcessStartInfo
            $psiEnvClean.FileName = $psExeLocal
            $psiEnvClean.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand $encRet"
            $psiEnvClean.UseShellExecute = $false
            $psiEnvClean.RedirectStandardOutput = $true
            $psiEnvClean.RedirectStandardError = $true
            $psiEnvClean.CreateNoWindow = $true
            $psiEnvClean.EnvironmentVariables["ANTIGRAVITY_APP_DATA_DIR"] = $appData
            $psiEnvClean.EnvironmentVariables["TEMP"] = $fakeOrigTemp
            $psiEnvClean.EnvironmentVariables["TMP"] = $fakeOrigTemp
            $psiEnvClean.EnvironmentVariables["AGY_TEST_ALWAYS_CLEAN"] = "1"
            foreach ($rmVar in @("CI", "GITHUB_ACTIONS", "AGY_TEST_RAM_SCRATCH_ACTIVE", "AGY_TEST_FIXED_TEMP_DIR", "CRB_TEST_FIXED_TEMP_DIR")) {
                if ($psiEnvClean.EnvironmentVariables.ContainsKey($rmVar)) { $psiEnvClean.EnvironmentVariables.Remove($rmVar) }
            }
            $procEnvClean = [System.Diagnostics.Process]::Start($psiEnvClean)
            try {
                $envCleanOut = ($procEnvClean.StandardOutput.ReadToEndAsync().GetAwaiter().GetResult() + "`n" + $procEnvClean.StandardError.ReadToEndAsync().GetAwaiter().GetResult()).Trim()
                $envCleanExit = [int]$procEnvClean.ExitCode
            }
            finally { $procEnvClean.Dispose() }

            Assert-Equal $envCleanExit 42 "AGY_TEST_ALWAYS_CLEAN=1 must preserve exit code 42: $envCleanOut"
            Assert-Equal (@(Get-ChildItem -LiteralPath $locksDir -Filter "*.json" -ErrorAction SilentlyContinue)).Count 0 "AGY_TEST_ALWAYS_CLEAN=1 must clean lock"
            Assert-Equal (@(Get-ChildItem -LiteralPath $userTestsDir -Directory -ErrorAction SilentlyContinue)).Count 0 "AGY_TEST_ALWAYS_CLEAN=1 must immediately wipe runDir"
        }
        finally {
            Remove-DirectoryTreeSafe -Path $fakeOrigTemp
            Reset-BewCaseState
        }
    }

    Invoke-RegisteredCrbTests -Salt 'CachedBuildAndTestCli'
}
finally {
    if ($substMapped) {
        Remove-TestSubstDrive -DriveLetter $ramDrive
    }
    if ($null -ne $probeInfo -and $probeInfo.OwnedTemp -and [System.IO.File]::Exists($probeInfo.Path)) {
        Remove-Item -LiteralPath $probeInfo.Path -Force -ErrorAction SilentlyContinue
    }
    if ($null -eq $savedAppData) { Remove-Item Env:\ANTIGRAVITY_APP_DATA_DIR -ErrorAction SilentlyContinue } else { $env:ANTIGRAVITY_APP_DATA_DIR = $savedAppData }
    if ($null -eq $savedCrbData) { Remove-Item Env:\CACHED_RAM_BUILD_DATA_DIR -ErrorAction SilentlyContinue } else { $env:CACHED_RAM_BUILD_DATA_DIR = $savedCrbData }
    if ($null -eq $savedExecData) { Remove-Item Env:\ANTIGRAVITY_EXECUTABLE_DATA_DIR -ErrorAction SilentlyContinue } else { $env:ANTIGRAVITY_EXECUTABLE_DATA_DIR = $savedExecData }
    if ($null -eq $savedTemp) { Remove-Item Env:\TEMP -ErrorAction SilentlyContinue } else { $env:TEMP = $savedTemp }
    if ($null -eq $savedTmp) { Remove-Item Env:\TMP -ErrorAction SilentlyContinue } else { $env:TMP = $savedTmp }
    if ($null -eq $savedAgyFixedTemp) { Remove-Item Env:\AGY_TEST_FIXED_TEMP_DIR -ErrorAction SilentlyContinue } else { $env:AGY_TEST_FIXED_TEMP_DIR = $savedAgyFixedTemp }
    if ($null -eq $savedCrbFixedTemp) { Remove-Item Env:\CRB_TEST_FIXED_TEMP_DIR -ErrorAction SilentlyContinue } else { $env:CRB_TEST_FIXED_TEMP_DIR = $savedCrbFixedTemp }
    if ($null -eq $savedAgyScratchActive) { Remove-Item Env:\AGY_TEST_RAM_SCRATCH_ACTIVE -ErrorAction SilentlyContinue } else { $env:AGY_TEST_RAM_SCRATCH_ACTIVE = $savedAgyScratchActive }
    if ($null -eq $savedPyNoBytecode) { Remove-Item Env:\PYTHONDONTWRITEBYTECODE -ErrorAction SilentlyContinue } else { $env:PYTHONDONTWRITEBYTECODE = $savedPyNoBytecode }
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-CrbTestSuite -SuiteName "CachedBuild & CachedTest CLI"
