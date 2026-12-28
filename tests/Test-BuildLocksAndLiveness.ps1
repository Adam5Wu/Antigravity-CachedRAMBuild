#Requires -Version 5.1
<#
.SYNOPSIS
    Tests per-process .build-locks decimal-string startFileTimeUtc, PID-reuse guard,
    nested build-in-shell lock isolation, Win32 GetProcessTimes, fail-closed AccessDenied liveness,
    and build mutex serialization.
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$toolsDir = Join-Path $repoRoot "tools"
$commonScript = Join-Path $toolsDir "_RamBuildCommon.ps1"
$invokeScript = Join-Path $toolsDir "Invoke-CachedBuild.ps1"
$enterScript = Join-Path $toolsDir "Enter-BuildEnv.ps1"

. (Join-Path $PSScriptRoot "lib\TestConcurrency.ps1")
. (Join-Path $PSScriptRoot "lib\TestRunspace.ps1")
. (Join-Path $PSScriptRoot "lib\TestAssertions.ps1")
. (Join-Path $PSScriptRoot "lib\TestGitFixtures.ps1")
Initialize-CrbTestCounters

$savedAppData = $env:ANTIGRAVITY_APP_DATA_DIR
$savedCrbData = $env:CACHED_RAM_BUILD_DATA_DIR
$savedExecData = $env:ANTIGRAVITY_EXECUTABLE_DATA_DIR

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_pkj_locks_" + [Guid]::NewGuid().ToString("N"))
$appData = Join-Path $testRoot "appData"
$ramBacking = Join-Path $testRoot "ramBacking"
$workRoot = Join-Path $testRoot "workRoot"
[System.IO.Directory]::CreateDirectory($appData) | Out-Null
[System.IO.Directory]::CreateDirectory($ramBacking) | Out-Null
[System.IO.Directory]::CreateDirectory($workRoot) | Out-Null

$ramDrive = $null
$substMapped = $false
$sharedSess = $null
$spawnedProcs = New-Object System.Collections.Generic.List[System.Diagnostics.Process]

try {
    $ramDrive = New-TestSubstDrive -BackingPath $ramBacking
    $substMapped = $true
    $sharedSess = New-TestRunspaceSession

    $env:ANTIGRAVITY_APP_DATA_DIR = $appData
    Remove-Item Env:\CACHED_RAM_BUILD_DATA_DIR -ErrorAction SilentlyContinue
    Remove-Item Env:\ANTIGRAVITY_EXECUTABLE_DATA_DIR -ErrorAction SilentlyContinue

    . $commonScript

    $dataDir = Get-CrbDataDir
    $configPath = Join-Path $dataDir "config.json"

    $centralRepo = Join-Path $workRoot "My Repo"
    $wtDir = Join-Path $workRoot "wt dir\feat 1"

    function Reset-PkjCaseState {
        $projectsPath = Get-CrbProjectsPath
        foreach ($p in @($configPath, $projectsPath)) {
            if ([System.IO.File]::Exists($p)) {
                [System.IO.File]::Delete($p)
            }
        }
        if ([System.IO.Directory]::Exists($wtDir)) {
            $di = New-Object System.IO.DirectoryInfo($wtDir)
            foreach ($sub in $di.GetDirectories()) {
                if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    [System.IO.Directory]::Delete($sub.FullName, $false)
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

    [System.IO.Directory]::CreateDirectory($centralRepo) | Out-Null
    [System.IO.Directory]::CreateDirectory((Split-Path -Parent $wtDir)) | Out-Null

    Invoke-GitStrict @("-C", $centralRepo, "init") | Out-Null
    Invoke-GitStrict @("-C", $centralRepo, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "init") | Out-Null
    Invoke-GitStrict @("-C", $centralRepo, "worktree", "add", $wtDir, "-b", "feat/1") | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $wtDir "platformio.ini"), "[env:esp01]`nboard = esp01_1m`n")
    [System.IO.File]::WriteAllText((Join-Path $wtDir ".gitignore"), ".pio/`n")

    Assert-Test "5. Per-process .build-locks decimal-string startFileTimeUtc & PID-reuse guard" {
        $bLock = $null
        $sleeper = $null
        try {
            Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $ramDrive -RootSubfolder ""
            $ramBuildRoot = "${ramDrive}:\builds\My-Repo\feat-1"

            $sleeper = Start-Process -FilePath (Join-Path $env:SystemRoot "System32\ping.exe") -ArgumentList @("-n", "61", "127.0.0.1") -WindowStyle Hidden -PassThru
            $spawnedProcs.Add($sleeper)
            $livePid = $sleeper.Id
            $liveFt = $sleeper.StartTime.ToFileTimeUtc().ToString([System.Globalization.CultureInfo]::InvariantCulture)

            $bLock = Acquire-RamBuildLock -RamBuildRoot $ramBuildRoot -Kind "build" -Command "pio run"
            $locksDir = Join-Path $ramBuildRoot ".build-locks"
            $sleeperLockPath = Join-Path $locksDir "${livePid}-${liveFt}.json"
            [System.IO.File]::WriteAllText($sleeperLockPath, "{`"pid`":$livePid,`"startFileTimeUtc`":`"$liveFt`",`"kind`":`"shell`",`"command`":`"Enter-BuildEnv`"}")
            $rawJson = [System.IO.File]::ReadAllText($bLock.LockPath)
            Assert-True ($rawJson -match '"startFileTimeUtc"\s*:\s*"\d+"') "startFileTimeUtc must be serialized as JSON string: $rawJson"
            $bLockFileName = [System.IO.Path]::GetFileName($bLock.LockPath)
            Assert-True ($bLockFileName -match "^$([regex]::Escape([string]$bLock.Pid))-$([regex]::Escape([string]$bLock.StartFileTimeUtc))-build-[0-9a-f]{8}\.json$") "Lock filename mismatch: $bLockFileName"
            Assert-True ([string]$bLock.Nonce -match '^[0-9a-f]{8}$') "Lock nonce mismatch: $($bLock.Nonce)"

            $locks = @(Get-RamBuildLocks -RamBuildRoot $ramBuildRoot)
            Assert-True ($locks.Count -ge 2) "Expected >= 2 live locks (new + legacy)"

            $reusedPath = Join-Path $locksDir "${livePid}-111111111111111111.json"
            $deadPath = Join-Path $locksDir "999999-222222222222222222.json"
            $deadNewPath = Join-Path $locksDir "999999-222222222222222222-shell-deadbeef.json"
            $badNamePath = Join-Path $locksDir "badname.json"

            [System.IO.File]::WriteAllText($reusedPath, "{`"pid`":$livePid,`"startFileTimeUtc`":`"111111111111111111`",`"kind`":`"build`"}")
            [System.IO.File]::WriteAllText($deadPath, "{`"pid`":999999,`"startFileTimeUtc`":`"222222222222222222`",`"kind`":`"build`"}")
            [System.IO.File]::WriteAllText($deadNewPath, "{corrupt")
            [System.IO.File]::WriteAllText($badNamePath, "{corrupt")
            [System.IO.File]::WriteAllText($sleeperLockPath, "{corrupt")

            $prunedRes = @(Get-RamBuildLocks -RamBuildRoot $ramBuildRoot -PruneDead)
            Assert-True (-not [System.IO.File]::Exists($reusedPath)) "PID-reused mismatch lock must be pruned"
            Assert-True (-not [System.IO.File]::Exists($deadPath)) "Dead PID legacy lock must be pruned"
            Assert-True (-not [System.IO.File]::Exists($deadNewPath)) "Dead PID new-format filename-fallback lock must be pruned"
            Assert-True ([System.IO.File]::Exists($badNamePath)) "Unparseable filename must be preserved"
            Assert-True ([System.IO.File]::Exists($sleeperLockPath)) "Corrupt JSON with live <pid>-<ft> filename must be preserved"
            $hasCorruptLive = @($prunedRes | Where-Object { $_.Pid -eq $livePid -and $_.StartFileTimeUtc -eq $liveFt })
            Assert-Equal $hasCorruptLive.Count 1 "Filename fallback must recognize live lock"

            Release-RamBuildLock -LockHandle $bLock | Out-Null
            $bLock = $null

            $nestedChild = @"
`$ErrorActionPreference = 'Stop'
. '$enterScript' -ProjectPath '$wtDir'
try {
    `$shellLocksBefore = @(Get-ChildItem -LiteralPath '$locksDir' -Filter "`$PID-*-shell-*.json")
    if (`$shellLocksBefore.Count -ne 1) { throw "Expected 1 shell lock before nested build, got `$(`$shellLocksBefore.Count)" }
    `$shellLockName = `$shellLocksBefore[0].Name
    & '$invokeScript' -ProjectPath '$wtDir' -SkipMemWarmup -- cmd /c 'echo NESTED_OK' | Out-Null
    if (`$LASTEXITCODE -ne 0) { throw "Nested Invoke-CachedBuild failed with exit `$LASTEXITCODE" }
    `$shellLocksAfter = @(Get-ChildItem -LiteralPath '$locksDir' -Filter "`$PID-*-shell-*.json")
    if (`$shellLocksAfter.Count -ne 1 -or `$shellLocksAfter[0].Name -ne `$shellLockName) {
        throw "Nested Invoke-CachedBuild clobbered or deleted shell lock!"
    }
    `$buildLocksLeft = @(Get-ChildItem -LiteralPath '$locksDir' -Filter "`$PID-*-build-*.json")
    if (`$buildLocksLeft.Count -ne 0) { throw "Nested build lock not cleaned up" }
}
finally {
    if (Get-Command Exit-BuildEnv -ErrorAction SilentlyContinue) { Exit-BuildEnv }
}
Write-Output 'NESTED_LOCK_OK'
"@
            $nestedRes = Invoke-InRunspaceSession -Session $sharedSess -ScriptText $nestedChild
            Assert-Equal $nestedRes.ExitCode 0 "Nested build-in-shell child failed: $($nestedRes.Output)"
            Assert-True ($nestedRes.Output -match 'NESTED_LOCK_OK') "Expected NESTED_LOCK_OK: $($nestedRes.Output)"

            Remove-Item -LiteralPath $badNamePath -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $sleeperLockPath -Force -ErrorAction SilentlyContinue

            Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $ramDrive -RootSubfolder "" -PendingJob @{ requestId = "r1"; action = "Rebuild" }
            $threw = $false
            try {
                Acquire-RamBuildLock -RamBuildRoot $ramBuildRoot -Kind "build" -CheckConfigActive | Out-Null
            }
            catch {
                $threw = $true
            }
            Assert-True $threw "Acquire-RamBuildLock -CheckConfigActive must throw when pendingJob != null"
            $remainingLocks = @(Get-ChildItem -LiteralPath (Join-Path $ramBuildRoot ".build-locks") -Filter "*.json" -ErrorAction SilentlyContinue)
            Assert-Equal $remainingLocks.Count 0 "Zero lock files should remain after pendingJob abort"
        }
        finally {
            if ($null -ne $bLock) { Release-RamBuildLock -LockHandle $bLock | Out-Null }
            if ($null -ne $sleeper -and (-not $sleeper.HasExited)) { $sleeper.Kill(); $sleeper.WaitForExit(3000) | Out-Null }
            Reset-PkjCaseState
        }
    }

    Assert-Test "12. Win32 GetProcessTimes & fail-closed AccessDenied lock liveness" {
        $selfInfo = Get-ProcessLivenessInfo -ProcessId $PID
        Assert-True $selfInfo.Exists "Current process must exist"
        Assert-True $selfInfo.Alive "Current process must be alive"
        Assert-Equal $selfInfo.Unverified $false "Current process must be verified"
        Assert-True ([string]$selfInfo.StartFileTimeUtc -match '^\d+$') "StartFileTimeUtc must be decimal FILETIME"
        Assert-True (Test-VerifiedProcessAlive -ProcessId $PID -ExpectedStartFileTimeUtc $selfInfo.StartFileTimeUtc) "Test-VerifiedProcessAlive must return true for self"
        Assert-Equal (Test-VerifiedProcessAlive -ProcessId $PID -ExpectedStartFileTimeUtc "111111111111111111") $false "Mismatched FILETIME must return false"

        $deadInfo = Get-ProcessLivenessInfo -ProcessId 999999
        Assert-Equal $deadInfo.Exists $false "Dead PID 999999 must not exist"
        Assert-Equal $deadInfo.Alive $false "Dead PID 999999 must not be alive"

        $sysInfo = Get-ProcessLivenessInfo -ProcessId 4
        if ($sysInfo.Win32Error -eq 5) {
            Assert-True ($sysInfo.Alive -and $sysInfo.Unverified) "AccessDenied PID 4 must fail closed (Alive=true, Unverified=true)"
        }

        $ramBuildRoot = "${ramDrive}:\builds\My-Repo\feat-1"
        $locksDir = Join-Path $ramBuildRoot ".build-locks"
        [System.IO.Directory]::CreateDirectory($locksDir) | Out-Null
        $accessDeniedLock = Join-Path $locksDir "4242-133789000000000000-build-a1b2c3d4.json"
        [System.IO.File]::WriteAllText($accessDeniedLock, '{"pid":4242,"startFileTimeUtc":"133789000000000000","kind":"build","nonce":"a1b2c3d4","command":"elevated"}')
        try {
            $failClosedChild = @"
`$ErrorActionPreference = 'Stop'
. '$commonScript'
function Get-ProcessLivenessInfo {
    param([Nullable[int]]`$ProcessId = `$null)
    return [pscustomobject]@{
        ProcessId        = [int]`$ProcessId
        Exists           = `$true
        Alive            = `$true
        Unverified       = `$true
        StartFileTimeUtc = `$null
        Win32Error       = 5
    }
}
`$found = @(Get-RamBuildLocks -RamBuildRoot '$ramBuildRoot' -PruneDead)
if (`$found.Count -ne 1 -or `$found[0].Pid -ne 4242) {
    throw "Expected 1 fail-closed lock for PID 4242, got `$(`$found.Count)"
}
if (-not [System.IO.File]::Exists('$accessDeniedLock')) {
    throw 'AccessDenied lock was erroneously pruned!'
}
Write-Output 'FAIL_CLOSED_OK'
"@
            $fcRes = Invoke-InProcessPowerShell -ScriptText $failClosedChild
            Assert-Equal $fcRes.ExitCode 0 "Fail-closed child failed: $($fcRes.Output)"
            Assert-True ($fcRes.Output -match 'FAIL_CLOSED_OK') "Expected FAIL_CLOSED_OK: $($fcRes.Output)"
        }
        finally {
            Remove-Item -LiteralPath $accessDeniedLock -Force -ErrorAction SilentlyContinue
            Reset-PkjCaseState
        }
    }

    Assert-Test "13. Per-project build mutex serialization (fast-fail timeout=0 & wait) + non-blocking Enter-BuildEnv" {
        Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $ramDrive -RootSubfolder ""
        $psExe = Join-Path $PSHOME "powershell.exe"
        $ctx13 = Get-ProjectRamContext -Path $wtDir
        $ramWtRoot = Get-ProjectRamBuildRoot -ProjectKey $ctx13.ProjectKey -RamDiskRoot "${ramDrive}:\"
        $locksDir = Join-Path $ramWtRoot ".build-locks"

        $holdSentinel = Join-Path $testRoot "bg_hold_13.flag"
        $bgHoldPs1 = Join-Path $testRoot "bg_hold_13.ps1"
        [System.IO.File]::WriteAllText($holdSentinel, "hold")
        $bgHoldCode = @'
param([string]$FlagPath)
$deadline = [DateTime]::UtcNow.AddSeconds(60)
while ([System.IO.File]::Exists($FlagPath) -and [DateTime]::UtcNow -lt $deadline) {
    Start-Sleep -Milliseconds 40
}
exit 0
'@
        [System.IO.File]::WriteAllText($bgHoldPs1, $bgHoldCode, (New-Object System.Text.UTF8Encoding($true)))
        $bgCmd = "& '$invokeScript' -ProjectPath '$wtDir' -SkipMemWarmup -- '$bgHoldPs1' '$holdSentinel'"
        $encBg = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($bgCmd))
        $psiBg = New-Object System.Diagnostics.ProcessStartInfo
        $psiBg.FileName = $psExe
        $psiBg.Arguments = "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $encBg"
        $psiBg.UseShellExecute = $false
        $psiBg.RedirectStandardOutput = $true
        $psiBg.RedirectStandardError = $true
        $psiBg.CreateNoWindow = $true
        $bgProc = [System.Diagnostics.Process]::Start($psiBg)
        $spawnedProcs.Add($bgProc)
        $bgOutTask = $bgProc.StandardOutput.ReadToEndAsync()
        $bgErrTask = $bgProc.StandardError.ReadToEndAsync()

        $origWaitEnv = @{}
        foreach ($entry in ([Environment]::GetEnvironmentVariables('Process')).GetEnumerator()) {
            $origWaitEnv[[string]$entry.Key] = [string]$entry.Value
        }
        $rsWait = $null
        $psWait = $null
        $waitAsync = $null
        try {
            $rsWaitHost = New-Object CrbTestRunspaceHost
            $issWait = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
            $rsWait = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace($rsWaitHost, $issWait)
            $rsWait.ThreadOptions = [System.Management.Automation.Runspaces.PSThreadOptions]::UseNewThread
            $rsWait.Open()
            $psWait = [powershell]::Create()
            $psWait.Runspace = $rsWait
            $waitScript = "& '$invokeScript' -ProjectPath '$wtDir' -SkipMemWarmup -BuildLockTimeoutSec 30 -- cmd /c 'echo SERIALIZED_OK'"
            [void]$psWait.AddScript($waitScript)

            $lockReady = $false
            for ($i = 0; $i -lt 150; $i++) {
                $curLocks = @(Get-ChildItem -LiteralPath $locksDir -Filter "*-build-*.json" -ErrorAction SilentlyContinue)
                if ($curLocks.Count -gt 0) {
                    $lockReady = $true
                    break
                }
                if ($bgProc.HasExited) {
                    $bOut = $bgOutTask.GetAwaiter().GetResult()
                    $bErr = $bgErrTask.GetAwaiter().GetResult()
                    throw "Background build exited early ($($bgProc.ExitCode)) before acquiring lock in '$locksDir'.`nOUT: $bOut`nERR: $bErr"
                }
                Start-Sleep -Milliseconds 100
            }
            Assert-True $lockReady "Background build did not acquire build lock within 15s (locksDir=$locksDir)"

            $waitAsync = $psWait.BeginInvoke()

            $fastFailScript = "& '$invokeScript' -ProjectPath '$wtDir' -SkipMemWarmup -BuildLockTimeoutSec 0 -- cmd /c 'echo SHOULD_NOT_RUN'"
            $fastRes = Invoke-InRunspaceSession -Session $sharedSess -ScriptText $fastFailScript
            Assert-True ($fastRes.ExitCode -ne 0) "BuildLockTimeoutSec=0 must fail fast while build mutex is held: $($fastRes.Output)"
            Assert-True ($fastRes.Output -match 'Another build is already active') "Expected mutex contention message: $($fastRes.Output)"
            Assert-True ($fastRes.Output -notmatch 'SHOULD_NOT_RUN') "Contended build should not have run"

            $infoMsgs = New-Object System.Collections.Generic.List[string]
            $warnMsgs = New-Object System.Collections.Generic.List[string]
            $errMsgs = New-Object System.Collections.Generic.List[string]
            $drainWaitStreams = {
                foreach ($item in $psWait.Streams.Information.ReadAll()) {
                    if ($null -ne $item) { $infoMsgs.Add($item.ToString()) }
                }
                foreach ($item in $psWait.Streams.Warning.ReadAll()) {
                    if ($null -ne $item) { $warnMsgs.Add("WARNING: $($item.Message)") }
                }
                foreach ($item in $psWait.Streams.Error.ReadAll()) {
                    if ($null -ne $item) { $errMsgs.Add($item.ToString()) }
                }
            }

            $sawWaiting = $false
            $waitStart = [DateTime]::UtcNow
            while (([DateTime]::UtcNow - $waitStart).TotalSeconds -lt 25) {
                & $drainWaitStreams
                if (($infoMsgs -join "`n") -match 'Waiting for active build') {
                    $sawWaiting = $true
                    break
                }
                if ($waitAsync.IsCompleted) { break }
                Start-Sleep -Milliseconds 50
            }

            Remove-Item -LiteralPath $holdSentinel -Force -ErrorAction SilentlyContinue
            $completed = $waitAsync.AsyncWaitHandle.WaitOne(15000)
            if (-not $completed) {
                throw "Serialized build runspace did not complete within 15s (sawWaiting=$sawWaiting)."
            }
            $resItems = $null
            try { $resItems = $psWait.EndInvoke($waitAsync) }
            catch { $errMsgs.Add($_.Exception.Message) }
            & $drainWaitStreams

            $allWaitMsgs = New-Object System.Collections.Generic.List[string]
            if ($null -ne $resItems) {
                foreach ($o in $resItems) { if ($null -ne $o) { $allWaitMsgs.Add($o.ToString()) } }
            }
            $allWaitMsgs.AddRange($infoMsgs)
            $allWaitMsgs.AddRange($warnMsgs)
            $allWaitMsgs.AddRange($errMsgs)
            $waitOut = ($allWaitMsgs -join "`n").Trim()

            $waitLec = $rsWait.SessionStateProxy.GetVariable('LASTEXITCODE')
            $waitEc = if ($null -ne $rsWaitHost.ExitCode) { [int]$rsWaitHost.ExitCode } elseif ($null -ne $waitLec) { [int]$waitLec } else { 0 }
            Assert-Equal $waitEc 0 "Serialized build failed (sawWaiting=$sawWaiting): $waitOut"
            Assert-True ($waitOut -match 'Waiting for active build') "Expected waiting log message: $waitOut"
            Assert-True ($waitOut -match 'SERIALIZED_OK') "Expected SERIALIZED_OK: $waitOut"
        }
        finally {
            Remove-Item -LiteralPath $holdSentinel -Force -ErrorAction SilentlyContinue
            if ($null -ne $psWait) {
                if ($null -ne $waitAsync -and (-not $waitAsync.IsCompleted)) {
                    try { $psWait.Stop() } catch {}
                }
                try { $psWait.Dispose() } catch {}
            }
            if ($null -ne $rsWait) {
                try { $rsWait.Close() } catch {}
                try { $rsWait.Dispose() } catch {}
            }
            if (-not $bgProc.WaitForExit(10000)) {
                try { $bgProc.Kill() } catch {}
            }
            $curWaitEnv = [Environment]::GetEnvironmentVariables('Process')
            $waitRemKeys = New-Object System.Collections.Generic.List[string]
            foreach ($entry in $curWaitEnv.GetEnumerator()) {
                $k = [string]$entry.Key
                if (-not $origWaitEnv.ContainsKey($k)) { $waitRemKeys.Add($k) }
            }
            foreach ($k in $waitRemKeys) { [Environment]::SetEnvironmentVariable($k, $null, 'Process') }
            foreach ($k in $origWaitEnv.Keys) {
                if ([Environment]::GetEnvironmentVariable($k, 'Process') -cne $origWaitEnv[$k]) {
                    [Environment]::SetEnvironmentVariable($k, $origWaitEnv[$k], 'Process')
                }
            }
            Remove-Item -LiteralPath $bgHoldPs1 -Force -ErrorAction SilentlyContinue
            Reset-PkjCaseState
        }
    }

    Invoke-RegisteredCrbTests -Salt 'BuildLocksAndLiveness'
}
finally {
    if ($null -ne $sharedSess) { Close-TestRunspaceSession -Session $sharedSess }
    foreach ($p in $spawnedProcs) {
        try { if (-not $p.HasExited) { $p.Kill(); $p.WaitForExit(2000) | Out-Null } } catch {}
    }
    if ($substMapped) {
        Remove-TestSubstDrive -DriveLetter $ramDrive
    }
    if ($null -eq $savedAppData) { Remove-Item Env:\ANTIGRAVITY_APP_DATA_DIR -ErrorAction SilentlyContinue } else { $env:ANTIGRAVITY_APP_DATA_DIR = $savedAppData }
    if ($null -eq $savedCrbData) { Remove-Item Env:\CACHED_RAM_BUILD_DATA_DIR -ErrorAction SilentlyContinue } else { $env:CACHED_RAM_BUILD_DATA_DIR = $savedCrbData }
    if ($null -eq $savedExecData) { Remove-Item Env:\ANTIGRAVITY_EXECUTABLE_DATA_DIR -ErrorAction SilentlyContinue } else { $env:ANTIGRAVITY_EXECUTABLE_DATA_DIR = $savedExecData }
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-CrbTestSuite -SuiteName "BuildLocks & Liveness"
