#Requires -Version 5.1
<#
.SYNOPSIS
    Cross-plugin synergy tests for Antigravity-CachedRAMBuild and Antigravity-ESPRemoteSerial:
    Hard-lock blocking of rootSubfolder Move, Rebuild, and Uninstall (HTTP 409 + pendingJob rollback),
    plus runtime failover (RAM -> Disk) on RAMDisk dismount (subst /d) and buildMergedTargets parity.
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$toolsDir = Join-Path $repoRoot "tools"
$commonScript = Join-Path $toolsDir "_RamBuildCommon.ps1"
$buildEnvScript = Join-Path $toolsDir "_BuildEnvCommon.ps1"

. (Join-Path $PSScriptRoot "lib\TestConcurrency.ps1")
. (Join-Path $repoRoot "shared\test\TestAssertions.ps1")
. (Join-Path $PSScriptRoot "lib\TestResolvers.ps1")
. (Join-Path $PSScriptRoot "lib\TestSynergyHelpers.ps1")
Initialize-TestSuiteState

$espRoot = Resolve-EspRemoteSerialRoot
$py = Resolve-PyserialPython
$agyNode = Resolve-AgyNodeCommand -Optional
$loaderUri = Resolve-SidecarSdkLoaderUri -Optional

if ($null -eq $espRoot) {
    Write-Host "[SKIP] Antigravity-ESPRemoteSerial repository/plugin not found (set ESP_REMOTE_SERIAL_ROOT to enable); skipping CrossPluginHardLocks." -ForegroundColor Yellow
    exit 0
}
if ($null -eq $py) {
    Write-Host "[SKIP] Python with pyserial not found (set SERIAL_MONITOR_PYTHON to enable); skipping CrossPluginHardLocks." -ForegroundColor Yellow
    exit 0
}
if ($null -eq $agyNode -or $null -eq $loaderUri) {
    Write-Host "[SKIP] agy-node or sidecar_sdk register_loader.js not found; skipping CrossPluginHardLocks." -ForegroundColor Yellow
    exit 0
}

$serialMonitorPy = Join-Path $espRoot "tools\serial_monitor.py"
$espMonitorDir = Join-Path $espRoot "sidecars\monitor"
$uiApiMjs = Join-Path $espMonitorDir "uiApi.mjs"
$stateStoreMjs = Join-Path $espMonitorDir "stateStore.mjs"
$streamManagerMjs = Join-Path $espMonitorDir "streamManager.mjs"
$pathsMjs = Join-Path $espMonitorDir "paths.mjs"

$savedAppData = $env:ANTIGRAVITY_APP_DATA_DIR
$savedCrbData = $env:CACHED_RAM_BUILD_DATA_DIR
$savedExecData = $env:ANTIGRAVITY_EXECUTABLE_DATA_DIR

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_syn_hl_" + [Guid]::NewGuid().ToString("N"))
$tempAppData = Join-Path $testRoot "appData"
$ramBacking = Join-Path $testRoot "ramBacking"
[System.IO.Directory]::CreateDirectory($tempAppData) | Out-Null
[System.IO.Directory]::CreateDirectory($ramBacking) | Out-Null

$ramDrive = $null
$script:substMapped = $false
$mgrProc = $null
$mgrInfo = $null
$srv = $null
$casePortUrl = $null

try {
    $ramDrive = New-TestSubstDrive -BackingPath $ramBacking
    $script:substMapped = $true

    $env:ANTIGRAVITY_APP_DATA_DIR = $tempAppData
    Remove-Item Env:\CACHED_RAM_BUILD_DATA_DIR -ErrorAction SilentlyContinue
    Remove-Item Env:\ANTIGRAVITY_EXECUTABLE_DATA_DIR -ErrorAction SilentlyContinue

    . $commonScript
    . $buildEnvScript

    $crbDataDir = Get-CrbDataDir
    $crbConfigPath = Join-Path $crbDataDir "config.json"
    Write-SynergyConfig -ConfigPath $crbConfigPath -DriveLetter $ramDrive
    Initialize-RamDiskBaseLayout -RamDiskRoot "${ramDrive}:\" -CcacheMaxSizeMB 1024 | Out-Null

    $mgrRunnerPath = Join-Path $testRoot "run_mgr.mjs"
    $mgrRunnerCode = @"
import { pathToFileURL } from 'node:url';
const { startManager } = await import(pathToFileURL(process.argv[2]).href);
const handle = await startManager({
  appDataDir: process.argv[3],
  webPort: 0,
  uiToken: 'synergy-tok',
  skipAclHardening: true,
  registerSignalHandlers: false,
  disableAutoScan: true,
  useInProcessMutexOnly: true,
  probeSystem: async () => ({
    aimToolkit: { installed: true, version: '20250101', rebootPending: false },
    aimDisks: [{ driveLetter: process.argv[4], mounted: true }],
    defenderAvailable: false,
    freeDriveLetters: [],
  }),
});
console.log('MGR_INFO=' + JSON.stringify({ pid: process.pid, webPort: handle.webPort, ipcPort: handle.ipcPort, ipcBearerToken: handle.ipcBearerToken }));
process.stdin.resume();
process.stdin.on('end', async () => {
  await handle.close();
  process.exit(0);
});
"@
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($mgrRunnerPath, $mgrRunnerCode, $utf8NoBom)
    $mgrEntry = Join-Path $repoRoot "sidecars\manager\main.mjs"

    $mgrStdOut = Join-Path $testRoot "mgr_stdout.log"
    $mgrStdErr = Join-Path $testRoot "mgr_stderr.log"
    $psiMgr = New-Object System.Diagnostics.ProcessStartInfo
    $psiMgr.FileName = "cmd.exe"
    $psiMgr.Arguments = "/c `"`"$agyNode`" `"--import=$loaderUri`" `"$mgrRunnerPath`" `"$mgrEntry`" `"$tempAppData`" `"$ramDrive`" > `"$mgrStdOut`" 2> `"$mgrStdErr`"`""
    $psiMgr.UseShellExecute = $false
    $psiMgr.RedirectStandardInput = $true
    $psiMgr.CreateNoWindow = $true
    $mgrProc = [System.Diagnostics.Process]::Start($psiMgr)

    $mgrInfo = $null
    for ($i = 0; $i -lt 100; $i++) {
        Start-Sleep -Milliseconds 150
        if ([System.IO.File]::Exists($mgrStdOut)) {
            $fsOut = [System.IO.File]::Open($mgrStdOut, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            $srOut = New-Object System.IO.StreamReader($fsOut)
            $allOut = $srOut.ReadToEnd()
            $srOut.Close()
            $fsOut.Close()
            if ($allOut -match '(?m)^MGR_INFO=(.+)$') {
                $mgrInfo = $Matches[1].Trim() | ConvertFrom-Json
                break
            }
        }
    }
    if ($null -eq $mgrInfo) {
        $errTxt = if ([System.IO.File]::Exists($mgrStdErr)) { [System.IO.File]::ReadAllText($mgrStdErr) } else { "" }
        throw "Manager sidecar failed to start: $errTxt"
    }
    $webPort = [int]$mgrInfo.webPort

    $srv = Start-MockRfc2217Server -PythonExe $py -WorkDir $testRoot
    $casePortUrl = $srv.PortUrl
    $monOut = (& $py -B $serialMonitorPy ensure --port $casePortUrl --idle-timeout 120 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0) { throw "serial_monitor.py ensure failed: $monOut" }

    Register-TestCase "1. Hard-lock blocking of rootSubfolder Move" {
        $rMove = Invoke-CrbApi -Port $webPort -Path "/api/action" -Body @{ action = "apply-settings"; build = @{ rootSubfolder = "sub1" } }
        Assert-Equal $rMove.Status 409 "rootSubfolder move must return 409 when locked: $($rMove.Text)"
        $cfg1 = [System.IO.File]::ReadAllText($crbConfigPath) | ConvertFrom-Json
        Assert-Equal $cfg1.pendingJob $null "pendingJob must be null after rootSubfolder 409 rollback"
    }

    Register-TestCase "2. Hard-lock blocking of Rebuild" {
        $rReb = Invoke-CrbApi -Port $webPort -Path "/api/action" -Body @{ action = "apply-settings"; volume = @{ sizeGB = 8; label = "NEWLBL" }; confirmRebuild = $true }
        Assert-Equal $rReb.Status 409 "Rebuild must return 409 when locked: $($rReb.Text)"
        $cfg2 = [System.IO.File]::ReadAllText($crbConfigPath) | ConvertFrom-Json
        Assert-Equal $cfg2.pendingJob $null "pendingJob must be null after Rebuild 409 rollback"
    }

    Register-TestCase "3. Hard-lock blocking of Uninstall" {
        $rUni = Invoke-CrbApi -Port $webPort -Path "/api/action" -Body @{ action = "uninstall" }
        Assert-Equal $rUni.Status 409 "Uninstall must return 409 when locked: $($rUni.Text)"
        $cfgU = [System.IO.File]::ReadAllText($crbConfigPath) | ConvertFrom-Json
        Assert-Equal $cfgU.pendingJob $null "pendingJob must be null after Uninstall 409 rollback"
    }

    Register-TestCase "4. Runtime failover (RAM -> Disk) on RAMDisk dismount (subst /d)" {
        $case7Root = Join-Path $testRoot ("case7_failover_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
        $c7AppData = Join-Path $case7Root "appData"
        $c7RamBacking = Join-Path $case7Root "ramBacking"
        [System.IO.Directory]::CreateDirectory($c7AppData) | Out-Null
        [System.IO.Directory]::CreateDirectory($c7RamBacking) | Out-Null

        $c7Drive = $null
        $c7SubstMapped = $false
        $c7Srv = $null
        $c7PortUrl = $null
        $prevAppDataCase7 = $env:ANTIGRAVITY_APP_DATA_DIR

        try {
            $c7Drive = New-TestSubstDrive -BackingPath $c7RamBacking
            $c7SubstMapped = $true
            $env:ANTIGRAVITY_APP_DATA_DIR = $c7AppData

            $c7ConfigPath = Join-Path (Get-CrbDataDir) "config.json"
            Write-SynergyConfig -ConfigPath $c7ConfigPath -DriveLetter $c7Drive
            Initialize-RamDiskBaseLayout -RamDiskRoot "${c7Drive}:\" -CcacheMaxSizeMB 1024 | Out-Null

            $c7Srv = Start-MockRfc2217Server -PythonExe $py -WorkDir $testRoot
            $c7PortUrl = $c7Srv.PortUrl
            $c7MonOut = (& $py -B $serialMonitorPy ensure --port $c7PortUrl --idle-timeout 120 2>&1 | Out-String)
            Assert-Equal $LASTEXITCODE 0 "Case 7 broker ensure failed: $c7MonOut"
            $c7Mon = $c7MonOut | ConvertFrom-Json
            Assert-Equal $c7Mon.log_storage "ramdisk" "Precondition: Case 7 broker must be on ramdisk"

            Remove-TestSubstDrive -DriveLetter $c7Drive
            $c7SubstMapped = $false

            $failedOver = $false
            $stObj = $null
            for ($i = 0; $i -lt 30; $i++) {
                Start-Sleep -Milliseconds 250
                $stOut = (& $py -B $serialMonitorPy status --port $c7PortUrl 2>&1 | Out-String)
                if ($LASTEXITCODE -eq 0) {
                    $stObj = $stOut | ConvertFrom-Json
                    if ($stObj.log_storage -eq "disk" -and $null -eq $stObj.ram_lock_file) {
                        $failedOver = $true
                        break
                    }
                }
            }
            Assert-True $failedOver "Broker did not fail over from ramdisk to disk within 7.5s"
            Assert-True ($stObj.log_file.StartsWith((Join-Path $c7AppData "sidecar_data\serial-monitor\monitor\data\logs\"), [System.StringComparison]::OrdinalIgnoreCase)) "Failover log_file path mismatch: $($stObj.log_file)"
            Assert-Equal $stObj.ram_lock_file $null "ram_lock_file must be null after failover"

            $fsLog = [System.IO.File]::Open($stObj.log_file, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            $srLog = New-Object System.IO.StreamReader($fsLog)
            $diskLogText = $srLog.ReadToEnd()
            $srLog.Close()
            $fsLog.Close()
            Assert-True ($diskLogText -match 'RAMDisk log unavailable; failed over to disk log') "Expected failover banner in disk log"

            $checkMergePath = Join-Path $case7Root "check_failover_merge.mjs"
            $checkMergeCode = @"
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';
const { buildMergedTargets } = await import(pathToFileURL(process.argv[2]).href);
const { createStateStore } = await import(pathToFileURL(process.argv[3]).href);
const { BrokerStreamManager } = await import(pathToFileURL(process.argv[4]).href);
const { resolveDataDir } = await import(pathToFileURL(process.argv[5]).href);
const stateStore = createStateStore(join(resolveDataDir(), 'state.json'));
const streamManager = new BrokerStreamManager();
try {
  const targets = await buildMergedTargets({ stateStore, streamManager });
  console.log(JSON.stringify(targets));
} finally {
  streamManager.closeAll();
}
process.exit(0);
"@
            [System.IO.File]::WriteAllText($checkMergePath, $checkMergeCode, $utf8NoBom)
            $mOut = (& $agyNode "--import=$loaderUri" $checkMergePath $uiApiMjs $stateStoreMjs $streamManagerMjs $pathsMjs 2>&1 | Out-String)
            Assert-Equal $LASTEXITCODE 0 "buildMergedTargets after failover failed: $mOut"
            $mTargets = $mOut | ConvertFrom-Json
            $tRow = @($mTargets | Where-Object { $_.broker -and ([int]$_.broker.pid -eq [int]$c7Mon.pid) })
            Assert-Equal $tRow.Count 1 "Expected failover broker in buildMergedTargets"
            Assert-Equal $tRow[0].broker.logStorage "disk" "buildMergedTargets must report logStorage=disk after failover"
        }
        finally {
            if (-not [string]::IsNullOrWhiteSpace($c7PortUrl)) {
                try { & $py -B $serialMonitorPy stop --port $c7PortUrl 2>$null | Out-Null } catch {}
            }
            Stop-MockRfc2217Server -Server $c7Srv
            if ($c7SubstMapped) {
                Remove-TestSubstDrive -DriveLetter $c7Drive
            }
            $env:ANTIGRAVITY_APP_DATA_DIR = $prevAppDataCase7
            Remove-DirectoryTreeSafe -Path $case7Root
        }
    }

    Invoke-RegisteredTestCases -Salt 'CrossPluginHardLocks'
}
finally {
    if (-not [string]::IsNullOrWhiteSpace($casePortUrl)) {
        try { & $py -B $serialMonitorPy stop --port $casePortUrl 2>$null | Out-Null } catch {}
    }
    if ($null -ne $srv) {
        Stop-MockRfc2217Server -Server $srv
    }
    if ($null -ne $mgrProc -and (-not $mgrProc.HasExited)) {
        try { $mgrProc.StandardInput.Close() } catch {}
        if (-not $mgrProc.WaitForExit(3000)) {
            try { $mgrProc.Kill(); [void]$mgrProc.WaitForExit(2000) } catch {}
        }
    }
    if ($null -ne $mgrInfo -and $null -ne $mgrInfo.PSObject.Properties["pid"] -and $mgrInfo.pid) {
        try {
            $mp = Get-Process -Id ([int]$mgrInfo.pid) -ErrorAction SilentlyContinue
            if ($null -ne $mp -and (-not $mp.HasExited)) { $mp.Kill(); [void]$mp.WaitForExit(2000) }
        } catch {}
    }
    if ($script:substMapped) {
        Remove-TestSubstDrive -DriveLetter $ramDrive
    }
    if ($null -eq $savedAppData) { Remove-Item Env:\ANTIGRAVITY_APP_DATA_DIR -ErrorAction SilentlyContinue } else { $env:ANTIGRAVITY_APP_DATA_DIR = $savedAppData }
    if ($null -eq $savedCrbData) { Remove-Item Env:\CACHED_RAM_BUILD_DATA_DIR -ErrorAction SilentlyContinue } else { $env:CACHED_RAM_BUILD_DATA_DIR = $savedCrbData }
    if ($null -eq $savedExecData) { Remove-Item Env:\ANTIGRAVITY_EXECUTABLE_DATA_DIR -ErrorAction SilentlyContinue } else { $env:ANTIGRAVITY_EXECUTABLE_DATA_DIR = $savedExecData }
    for ($rmAttempt = 0; $rmAttempt -lt 5; $rmAttempt++) {
        if (-not [System.IO.Directory]::Exists($testRoot)) { break }
        Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
        if ([System.IO.Directory]::Exists($testRoot)) {
            & cmd.exe /c rmdir /s /q "$testRoot" 2>$null | Out-Null
        }
        if ([System.IO.Directory]::Exists($testRoot) -and $rmAttempt -lt 4) {
            Start-Sleep -Milliseconds 150
        }
    }
}

Complete-TestSuite -SuiteName "Cross-Plugin Hard Locks & Failover"
