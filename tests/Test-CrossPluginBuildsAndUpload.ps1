#Requires -Version 5.1
<#
.SYNOPSIS
    Cross-plugin synergy tests for Antigravity-CachedRAMBuild and Antigravity-ESPRemoteSerial:
    Clear Caches preservation, check-after-publish pendingJob race guard, and %TEMP% / UploadPortLease synergy.
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$toolsDir = Join-Path $repoRoot "tools"
$commonScript = Join-Path $toolsDir "_RamBuildCommon.ps1"
$buildEnvScript = Join-Path $toolsDir "_BuildEnvCommon.ps1"
$invokeScript = Join-Path $toolsDir "Invoke-CachedBuild.ps1"
$enterScript = Join-Path $toolsDir "Enter-BuildEnv.ps1"

. (Join-Path $PSScriptRoot "lib\TestConcurrency.ps1")
. (Join-Path $PSScriptRoot "lib\TestRunspace.ps1")
. (Join-Path $PSScriptRoot "lib\TestAssertions.ps1")
. (Join-Path $PSScriptRoot "lib\TestResolvers.ps1")
. (Join-Path $PSScriptRoot "lib\TestGitFixtures.ps1")
Initialize-CrbTestCounters

$script:sharedRunspaceSession = $null

function Invoke-CrbApi {
    param(
        [int]$Port,
        [string]$Path,
        [hashtable]$Body = @{}
    )
    $url = "http://127.0.0.1:${Port}${Path}"
    $jsonBody = $Body | ConvertTo-Json -Depth 8
    $req = [System.Net.HttpWebRequest]::Create($url)
    $req.Method = "POST"
    $req.ContentType = "application/json; charset=utf-8"
    $req.Headers["x-sidecar-token"] = "synergy-tok"
    $req.Proxy = $null
    $req.KeepAlive = $false
    $req.Timeout = 45000
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($jsonBody)
    $req.ContentLength = $bytes.Length
    $s = $req.GetRequestStream()
    $s.Write($bytes, 0, $bytes.Length)
    $s.Close()
    try {
        $resp = [System.Net.HttpWebResponse]$req.GetResponse()
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream())
        $txt = $sr.ReadToEnd()
        $sr.Close()
        $code = [int]$resp.StatusCode
        $resp.Close()
        return [pscustomobject]@{ Status = $code; Json = ($txt | ConvertFrom-Json); Text = $txt }
    }
    catch [System.Net.WebException] {
        $wResp = [System.Net.HttpWebResponse]$_.Exception.Response
        if ($null -eq $wResp) { throw }
        $sr = New-Object System.IO.StreamReader($wResp.GetResponseStream())
        $txt = $sr.ReadToEnd()
        $sr.Close()
        $code = [int]$wResp.StatusCode
        $wResp.Close()
        return [pscustomobject]@{ Status = $code; Json = ($txt | ConvertFrom-Json); Text = $txt }
    }
}

function Invoke-PsEncoded {
    param(
        [string]$ScriptText,
        [int]$TimeoutMs = 90000
    )
    $null = $TimeoutMs
    if ($null -eq $script:sharedRunspaceSession) {
        $script:sharedRunspaceSession = New-TestRunspaceSession
    }
    return Invoke-InRunspaceSession -Session $script:sharedRunspaceSession -ScriptText $ScriptText
}

function Write-SynergyConfig {
    param(
        [string]$ConfigPath,
        [string]$DriveLetter,
        [object]$PendingJob = $null
    )
    $obj = [ordered]@{
        schemaVersion = 1
        state         = "active"
        ownershipMode = "managed"
        pendingJob    = $PendingJob
        volume        = [ordered]@{
            driveLetter       = $DriveLetter
            sizeGB            = 4
            dynamic           = $true
            blockSizeExp      = 17
            fileSystem        = "NTFS"
            label             = "SYNERGY"
            defenderExclusion = $false
            aimVersion        = "20250101"
        }
        build         = [ordered]@{
            rootSubfolder         = ""
            ccacheEnabled         = $false
            ccacheMaxSizeMB       = 1024
            ccachePath            = ""
            vmWarmupEnabled       = $false
            vmWarmupTriggerMB     = 1024
            vmWarmupTargetMB      = 2048
            lowSpaceWarnMB        = 64
            generateManualReadme  = $false
            extraDefaultBuildDirs = @()
        }
    }
    $dir = Split-Path -Parent $ConfigPath
    if (-not [System.IO.Directory]::Exists($dir)) {
        [System.IO.Directory]::CreateDirectory($dir) | Out-Null
    }
    $utf8NoBomLocal = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($ConfigPath, (($obj | ConvertTo-Json -Depth 6) + "`n"), $utf8NoBomLocal)
}

$espRoot = Resolve-EspRemoteSerialRoot
$py = Resolve-PyserialPython
$agyNode = Resolve-AgyNodeCommand -Optional
$loaderUri = Resolve-SidecarLoaderUri -Optional

if ($null -eq $espRoot) {
    Write-Host "[SKIP] Antigravity-ESPRemoteSerial repository/plugin not found (set ESP_REMOTE_SERIAL_ROOT to enable); skipping CrossPluginBuildsAndUpload." -ForegroundColor Yellow
    exit 0
}
if ($null -eq $py) {
    Write-Host "[SKIP] Python with pyserial not found (set SERIAL_MONITOR_PYTHON to enable); skipping CrossPluginBuildsAndUpload." -ForegroundColor Yellow
    exit 0
}
if ($null -eq $agyNode -or $null -eq $loaderUri) {
    Write-Host "[SKIP] agy-node or sidecar_sdk register_loader.js not found; skipping CrossPluginBuildsAndUpload." -ForegroundColor Yellow
    exit 0
}

$serialMonitorPy = Join-Path $espRoot "tools\serial_monitor.py"
$pioHelperPy = Join-Path $espRoot "tools\pio_hub4com_rfc2217.py"

$savedAppData = $env:ANTIGRAVITY_APP_DATA_DIR
$savedCrbData = $env:CACHED_RAM_BUILD_DATA_DIR
$savedExecData = $env:ANTIGRAVITY_EXECUTABLE_DATA_DIR

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_syn_bu_" + [Guid]::NewGuid().ToString("N"))
$tempAppData = Join-Path $testRoot "appData"
$ramBacking = Join-Path $testRoot "ramBacking"
$pioProj = Join-Path $testRoot "PioSynergyProj"
[System.IO.Directory]::CreateDirectory($tempAppData) | Out-Null
[System.IO.Directory]::CreateDirectory($ramBacking) | Out-Null
[System.IO.Directory]::CreateDirectory($pioProj) | Out-Null

$ramDrive = $null
$script:substMapped = $false
$mgrProc = $null
$mgrInfo = $null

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
    Ensure-RamDiskBaseLayout -RamDiskRoot "${ramDrive}:\" -CcacheMaxSizeMB 1024 | Out-Null

    $mockServerScript = @'
import socket, sys, threading
class MockTcpSerialServer:
    def __init__(self):
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(8)
        self.host, self.port = self.sock.getsockname()
        self._stop = threading.Event()
        self._conns = []
        threading.Thread(target=self._accept_loop, daemon=True).start()
    def _serve(self, conn):
        IAC, DONT, DO, WONT, WILL, SB, SE = 255, 254, 253, 252, 251, 250, 240
        buf = bytearray()
        conn.settimeout(0.1)
        while not self._stop.is_set():
            try:
                data = conn.recv(4096)
                if not data: break
                buf.extend(data)
                while buf:
                    if buf[0] != IAC:
                        idx = buf.find(bytes([IAC]))
                        if idx == -1: buf.clear(); break
                        del buf[:idx]
                    if len(buf) < 2: break
                    cmd = buf[1]
                    if cmd in (WILL, WONT, DO, DONT):
                        if len(buf) < 3: break
                        opt = buf[2]; del buf[:3]
                        if cmd == WILL: conn.sendall(bytes([IAC, DO, opt]))
                        elif cmd == DO: conn.sendall(bytes([IAC, WILL, opt]))
                    elif cmd == SB:
                        se = buf.find(bytes([IAC, SE]), 2)
                        if se == -1: break
                        payload = bytes(buf[2:se]); del buf[:se+2]
                        if len(payload) >= 2 and payload[0] == 44 and 1 <= payload[1] <= 20:
                            conn.sendall(bytes([IAC, SB, 44, payload[1] + 100]) + payload[2:] + bytes([IAC, SE]))
                    else:
                        del buf[:2]
            except socket.timeout:
                continue
            except OSError:
                break
    def _accept_loop(self):
        self.sock.settimeout(0.1)
        while not self._stop.is_set():
            try:
                conn, _ = self.sock.accept()
                self._conns.append(conn)
                threading.Thread(target=self._serve, args=(conn,), daemon=True).start()
            except socket.timeout:
                continue
            except OSError:
                break
    def close(self):
        self._stop.set()
        try: self.sock.close()
        except OSError: pass
        for c in self._conns:
            try: c.close()
            except OSError: pass

srv = MockTcpSerialServer()
print(f"PORT_URL=rfc2217://{srv.host}:{srv.port}?ign_set_control", flush=True)
try:
    sys.stdin.readline()
finally:
    srv.close()
'@
    $mockServerPy = Join-Path $testRoot "mock_rfc2217_server.py"
    [System.IO.File]::WriteAllText($mockServerPy, $mockServerScript)

    function Start-MockRfc2217Server {
        $psiMock = New-Object System.Diagnostics.ProcessStartInfo
        $psiMock.FileName = $py
        $psiMock.Arguments = "-B `"$mockServerPy`""
        $psiMock.UseShellExecute = $false
        $psiMock.RedirectStandardOutput = $true
        $psiMock.RedirectStandardInput = $true
        $psiMock.CreateNoWindow = $true
        $proc = [System.Diagnostics.Process]::Start($psiMock)
        $portLine = $proc.StandardOutput.ReadLine()
        if (-not $portLine -or $portLine -notmatch '^PORT_URL=(.+)$') {
            try { if (-not $proc.HasExited) { $proc.Kill() }; $proc.Dispose() } catch {}
            throw "MockTcpSerialServer failed to start: '$portLine'"
        }
        return [pscustomobject]@{
            Process = $proc
            PortUrl = $Matches[1].Trim()
        }
    }

    function Stop-MockRfc2217Server {
        param([object]$Server)
        if ($null -eq $Server -or $null -eq $Server.Process) {
            return
        }
        $proc = $Server.Process
        if (-not $proc.HasExited) {
            try { $proc.StandardInput.Close() } catch {}
            if (-not $proc.WaitForExit(2000)) {
                try {
                    $proc.Kill()
                    [void]$proc.WaitForExit(2000)
                }
                catch {}
            }
        }
        try { $proc.Dispose() } catch {}
    }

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

    function Invoke-WithSynergyBroker {
        param(
            [int]$IdleTimeout = 120,
            [Parameter(Mandatory = $true)]
            [scriptblock]$Body
        )
        $srv = $null
        $casePortUrl = $null
        $monObj = $null
        try {
            Write-SynergyConfig -ConfigPath $crbConfigPath -DriveLetter $ramDrive -PendingJob $null
            Ensure-RamDiskBaseLayout -RamDiskRoot "${ramDrive}:\" -CcacheMaxSizeMB 1024 | Out-Null

            $srv = Start-MockRfc2217Server
            $casePortUrl = $srv.PortUrl
            $monOut = (& $py -B $serialMonitorPy ensure --port $casePortUrl --idle-timeout $IdleTimeout 2>&1 | Out-String)
            Assert-Equal $LASTEXITCODE 0 "serial_monitor.py ensure failed in Invoke-WithSynergyBroker: $monOut"
            $monObj = $monOut | ConvertFrom-Json

            & $Body ([pscustomobject]@{
                PortUrl = $casePortUrl
                Monitor = $monObj
            })
        }
        finally {
            if (-not [string]::IsNullOrWhiteSpace($casePortUrl)) {
                try { & $py -B $serialMonitorPy stop --port $casePortUrl 2>$null | Out-Null } catch {}
            }
            Stop-MockRfc2217Server -Server $srv

            if ([System.IO.Directory]::Exists($pioProj)) {
                $di = New-Object System.IO.DirectoryInfo($pioProj)
                foreach ($sub in $di.GetDirectories()) {
                    if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                        [System.IO.Directory]::Delete($sub.FullName, $false)
                    }
                }
                Remove-DirectoryTreeSafe -Path $pioProj
            }
            [System.IO.Directory]::CreateDirectory($pioProj) | Out-Null

            $projectsJson = Get-CrbProjectsPath
            if ([System.IO.File]::Exists($projectsJson)) {
                [System.IO.File]::Delete($projectsJson)
            }
            foreach ($ramCleanupDir in @("${ramDrive}:\plugins\serial-monitor", "${ramDrive}:\builds")) {
                if (Test-PathEntryExists -Path $ramCleanupDir) {
                    Remove-DirectoryTreeSafe -Path $ramCleanupDir
                }
            }
            Write-SynergyConfig -ConfigPath $crbConfigPath -DriveLetter $ramDrive -PendingJob $null
            Ensure-RamDiskBaseLayout -RamDiskRoot "${ramDrive}:\" -CcacheMaxSizeMB 1024 | Out-Null
        }
    }

    Assert-Test "1. Clear Caches preservation of plugins\ and ccache.conf" {
        Invoke-WithSynergyBroker -Body {
            param($ctx)
            $mon = $ctx.Monitor
            . (Join-Path $toolsDir "lib\CrbCore.ps1")
            $userTempDir = Get-CrbUserTempDir -RamDiskRoot "${ramDrive}:\"
            [System.IO.Directory]::CreateDirectory($userTempDir) | Out-Null
            $junkTmp = Join-Path $userTempDir "junk.tmp"
            $otherUserTempDir = "${ramDrive}:\temp\other_user_9999"
            $otherUserTemp = Join-Path $otherUserTempDir "keep.tmp"
            [System.IO.Directory]::CreateDirectory($otherUserTempDir) | Out-Null
            $ccacheBucket = "${ramDrive}:\cache\ccache\0\0"
            [System.IO.Directory]::CreateDirectory($ccacheBucket) | Out-Null
            $dummyObj = Join-Path $ccacheBucket "dummy.o"
            $ccacheConf = "${ramDrive}:\cache\ccache\ccache.conf"
            [System.IO.File]::WriteAllText($junkTmp, "junk")
            [System.IO.File]::WriteAllText($otherUserTemp, "other")
            [System.IO.File]::WriteAllText($dummyObj, "obj")

            try {
                $rClear = Invoke-CrbApi -Port $webPort -Path "/api/action" -Body @{ action = "clear-caches" }
                Assert-Equal $rClear.Status 200 "clear-caches failed"
                Assert-True (-not [System.IO.File]::Exists($junkTmp)) "temp\<userKey>\junk.tmp must be deleted"
                Assert-True ([System.IO.File]::Exists($otherUserTemp)) "temp\other_user_9999\keep.tmp must be preserved"
                Assert-True (-not [System.IO.File]::Exists($dummyObj)) "cache\\ccache\\0\\0\\dummy.o must be deleted"
                Assert-True ([System.IO.File]::Exists($ccacheConf)) "ccache.conf must be preserved"
                Assert-True ([System.IO.File]::Exists($mon.log_file)) "plugins\\ log file must be preserved"
                Assert-True ([System.IO.File]::Exists($mon.ram_lock_file)) "plugins\\ lock file must be preserved"
            }
            finally {
                Remove-DirectoryTreeSafe -Path $otherUserTempDir
            }
        }
    }

    Assert-Test "2. Check-after-publish pendingJob vs .locks\ race protection (consumer side)" {
        Invoke-WithSynergyBroker -Body {
            param($ctx)
            $casePortUrl = $ctx.PortUrl
            $null = & $py -B $serialMonitorPy stop --port $casePortUrl
            Assert-Equal $LASTEXITCODE 0 "serial_monitor.py stop failed"

            $locksRemaining = @(Get-ChildItem -LiteralPath "${ramDrive}:\plugins\serial-monitor\.locks" -Filter "*.json" -ErrorAction SilentlyContinue)
            Assert-Equal $locksRemaining.Count 0 ".locks\ must be empty after broker stop"

            $rDelOk = Invoke-CrbApi -Port $webPort -Path "/api/action" -Body @{ action = "delete-plugin-data"; pluginName = "serial-monitor" }
            Assert-Equal $rDelOk.Status 200 "delete-plugin-data must succeed once unlocked"

            Write-SynergyConfig -ConfigPath $crbConfigPath -DriveLetter $ramDrive -PendingJob @{
                requestId         = "r1"
                action            = "Rebuild"
                startedAt         = [DateTime]::UtcNow.ToString("o")
                targetDriveLetter = $ramDrive
            }

            $diskMonOut = (& $py -B $serialMonitorPy ensure --port $casePortUrl --idle-timeout 30 2>&1 | Out-String)
            Assert-Equal $LASTEXITCODE 0 "serial_monitor.py ensure with pendingJob failed: $diskMonOut"
            $diskMon = $diskMonOut | ConvertFrom-Json
            Assert-Equal $diskMon.log_storage "disk" "Must fall back to disk when pendingJob != null"
            Assert-True ($diskMon.log_file.StartsWith((Join-Path $tempAppData "sidecar_data\serial-monitor\monitor\data\logs\"), [System.StringComparison]::OrdinalIgnoreCase)) "Disk log path mismatch: $($diskMon.log_file)"
            Assert-True (-not [System.IO.Directory]::Exists("${ramDrive}:\plugins\serial-monitor")) "Zero files may be created under plugins\serial-monitor when pendingJob != null"
        }
    }

    Assert-Test "3. Zero %TEMP% split-brain & flash-only VM warm-up skip under Invoke-CachedBuild / Enter-BuildEnv + UploadPortLease" {
        Invoke-WithSynergyBroker -IdleTimeout 120 -Body {
            param($ctx)
            $casePortUrl = $ctx.PortUrl
            $mon = $ctx.Monitor
            Assert-Equal $mon.log_storage "ramdisk" "Expected ramdisk broker"

            [System.IO.File]::WriteAllText((Join-Path $pioProj "platformio.ini"), "[env:esp01]`nboard = esp01_1m`n")
            [System.IO.File]::WriteAllText((Join-Path $pioProj ".gitignore"), ".pio/`n")
            Invoke-GitStrict @("-C", $pioProj, "init") | Out-Null

            $leaseCheckScript = Join-Path $testRoot "check_upload_lease.py"
            $leaseCode = @'
import os, sys
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import serial_monitor as sm
port_url = sys.argv[2]
temp_val = os.environ.get("TEMP", "")
lease = sm.UploadPortLease(port_url, reason="synergy-test")
lease.acquire()
try:
    assert lease.broker_active, "UploadPortLease did not see active broker under redirected TEMP!"
finally:
    lease.release()
print(f"LEASE_OK|TEMP={temp_val}")
'@
            [System.IO.File]::WriteAllText($leaseCheckScript, $leaseCode)

            $espToolsDir = Join-Path $espRoot "tools"
            $invokeLeaseScript = "& '$invokeScript' -ProjectPath '$pioProj' -- '$py' -B '$leaseCheckScript' '$espToolsDir' '$casePortUrl'"
            $leaseRes = Invoke-PsEncoded -ScriptText $invokeLeaseScript -TimeoutMs 90000
            $buildOut = $leaseRes.Output
            $ec = $leaseRes.ExitCode
            Assert-Equal $ec 0 "Invoke-CachedBuild UploadPortLease failed: $buildOut"
            Assert-True ($buildOut -match 'LEASE_OK\|TEMP=([A-Za-z]:\\temp\\[^\\\r\n]+)') "Expected per-user redirected TEMP and LEASE_OK: $buildOut"
            Assert-True ($Matches[1].ToUpperInvariant().StartsWith("${ramDrive}:\TEMP\")) "Redirected TEMP inside Invoke-CachedBuild"

            $shellVerifyCmd = @"
`$ErrorActionPreference = 'Stop'
. '$enterScript' -ProjectPath '$pioProj'
if (`$env:TEMP -notlike '${ramDrive}:\temp\*') { throw "Shell TEMP mismatch: `$env:TEMP" }
`$stOut = (& '$py' -B '$serialMonitorPy' status --port '$casePortUrl' 2>&1 | Out-String)
if (`$LASTEXITCODE -ne 0) { throw "status inside shell failed: `$stOut" }
`$stObj = `$stOut | ConvertFrom-Json
if ([int]`$stObj.pid -ne $($mon.pid)) { throw "Split-brain broker PID: `$(`$stObj.pid) vs $($mon.pid)" }
Exit-BuildEnv
Write-Output 'SHELL_SYNERGY_OK'
"@
            $shellRes = Invoke-PsEncoded -ScriptText $shellVerifyCmd -TimeoutMs 90000
            Assert-Equal $shellRes.ExitCode 0 "Enter-BuildEnv synergy check failed: $($shellRes.Output)"
            Assert-True ($shellRes.Output -match 'SHELL_SYNERGY_OK') "Expected SHELL_SYNERGY_OK"

            Assert-True (Test-LightweightBuildCommand -CommandTokens @($py, $pioHelperPy, "--chip", "esp8266", "--port", $casePortUrl, "flash_id")) "pio_hub4com_rfc2217.py must skip VM warmup"
            Assert-True (Test-LightweightBuildCommand -CommandTokens @("pio", "run", "--disable-auto-clean", "-t", "upload", "--upload-port", $casePortUrl)) "pio --disable-auto-clean -t upload must skip VM warmup"
            Assert-True (Test-LightweightBuildCommand -CommandTokens @("pio", "run", "-t", "nobuild")) "pio -t nobuild must skip VM warmup"
        }
    }

    Invoke-RegisteredCrbTests -Salt 'CrossPluginBuildsAndUpload'
}
finally {
    if ($null -ne $script:sharedRunspaceSession) {
        Close-TestRunspaceSession -Session $script:sharedRunspaceSession
        $script:sharedRunspaceSession = $null
    }
    if ($null -ne $mgrProc -and (-not $mgrProc.HasExited)) {
        try { $mgrProc.StandardInput.Close() } catch {}
        if (-not $mgrProc.WaitForExit(3000)) {
            try {
                $mgrProc.Kill()
                [void]$mgrProc.WaitForExit(2000)
            } catch {}
        }
    }
    if ($null -ne $mgrInfo -and $null -ne $mgrInfo.PSObject.Properties["pid"] -and $mgrInfo.pid) {
        try {
            $mp = Get-Process -Id ([int]$mgrInfo.pid) -ErrorAction SilentlyContinue
            if ($null -ne $mp -and (-not $mp.HasExited)) {
                $mp.Kill()
                [void]$mp.WaitForExit(2000)
            }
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

Complete-CrbTestSuite -SuiteName "Cross-Plugin Builds & Upload"
