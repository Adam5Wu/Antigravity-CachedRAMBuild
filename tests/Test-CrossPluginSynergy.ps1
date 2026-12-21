#Requires -Version 5.1
<#
.SYNOPSIS
    Real end-to-end cross-plugin synergy tests running Antigravity-CachedRAMBuild and Antigravity-ESPRemoteSerial
    together in an isolated ANTIGRAVITY_APP_DATA_DIR and subst-mapped temp RAMDisk drive.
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

$passed = 0
$failed = 0

function Assert-Test {
    param(
        [string]$Name,
        [scriptblock]$Body
    )
    try {
        & $Body
        Write-Host "[PASS] $Name" -ForegroundColor Green
        $script:passed++
    }
    catch {
        Write-Host "[FAIL] ${Name}: $($_.Exception.Message)" -ForegroundColor Red
        $script:failed++
    }
}

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) {
        throw $Message
    }
}

function Assert-Equal {
    param($Actual, $Expected, [string]$Message)
    if ($Actual -ne $Expected) {
        throw "$Message (expected='$Expected', actual='$Actual')"
    }
}

function Resolve-EspRemoteSerialRoot {
    $candidates = @(
        $env:ESP_REMOTE_SERIAL_ROOT,
        (Join-Path (Split-Path -Parent $repoRoot) "Antigravity-ESPRemoteSerial"),
        (Join-Path $env:USERPROFILE "Documents\GitHub\Antigravity-ESPRemoteSerial"),
        (Join-Path $env:USERPROFILE ".gemini\config\plugins\serial-monitor")
    )
    foreach ($c in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($c) -and [System.IO.File]::Exists((Join-Path $c "tools\serial_monitor.py"))) {
            return $c
        }
    }
    return $null
}

function Resolve-PyserialPython {
    $candidates = @(
        $env:SERIAL_MONITOR_PYTHON,
        (Join-Path $env:USERPROFILE ".platformio\penv\Scripts\python.exe"),
        (Join-Path $env:APPDATA "uv\tools\platformio\Scripts\python.exe"),
        (Join-Path $env:USERPROFILE "scoop\persist\uv\tools\versions\platformio\Scripts\python.exe"),
        (Join-Path $env:USERPROFILE "scoop\persist\uv\tools\platformio\Scripts\python.exe"),
        (Join-Path $env:USERPROFILE "pipx\venvs\platformio\Scripts\python.exe"),
        "python",
        "py"
    )
    foreach ($c in $candidates) {
        if ([string]::IsNullOrWhiteSpace($c)) { continue }
        try {
            $exePath = $c
            if ($c -notin @("python", "py")) {
                if (-not [System.IO.File]::Exists($c)) { continue }
            }
            else {
                $cmd = Get-Command $c -ErrorAction SilentlyContinue
                if ($null -eq $cmd) { continue }
                $exePath = $cmd.Source
            }
            $prevEap = $ErrorActionPreference
            try {
                $ErrorActionPreference = "Continue"
                & $exePath -B -c "import serial" 2>$null
                if ($LASTEXITCODE -eq 0) { return $exePath }
            }
            finally {
                $ErrorActionPreference = $prevEap
            }
        }
        catch {}
    }
    return $null
}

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
    return $null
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
    return $null
}

function Get-FreeTestDriveLetter {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class CrbSynergyDosDevice {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern uint QueryDosDeviceW(string lpDeviceName, char[] lpTargetPath, uint ucchMax);
}
'@ -ErrorAction SilentlyContinue

    $used = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
        if ($d.Name -match '^([A-Za-z]):') { [void]$used.Add($Matches[1].ToUpperInvariant()) }
    }
    try {
        if (Test-Path -LiteralPath "HKCU:\Network") {
            foreach ($nk in Get-ChildItem -LiteralPath "HKCU:\Network" -ErrorAction SilentlyContinue) {
                if ($nk.PSChildName -match '^[A-Za-z]$') { [void]$used.Add($nk.PSChildName.ToUpperInvariant()) }
            }
        }
    }
    catch {}
    try {
        $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
        $aimKey = $baseKey.OpenSubKey("SOFTWARE\AIM-tk", $false)
        if ($null -ne $aimKey) {
            foreach ($vn in @($aimKey.GetValueNames())) {
                if ($vn -match '^([A-Za-z])_WantedDrive$') { [void]$used.Add($Matches[1].ToUpperInvariant()) }
                elseif ($vn -eq 'WantedDrive') {
                    $code = 0
                    if ([int]::TryParse([string]$aimKey.GetValue($vn, ''), [ref]$code) -and $code -ge 65 -and $code -le 90) {
                        [void]$used.Add(([char]$code).ToString().ToUpperInvariant())
                    }
                }
            }
            $aimKey.Close()
        }
        $baseKey.Close()
    }
    catch {}

    $buf = New-Object char[] 512
    foreach ($ltr in @('Q','P','O','N','M','Z','Y','X','W','V','U','T','S','R')) {
        if ($used.Contains($ltr)) { continue }
        if ([CrbSynergyDosDevice]::QueryDosDeviceW("${ltr}:", $buf, [uint32]$buf.Length) -eq 0) {
            return $ltr
        }
    }
    throw "No free drive letter found in Z..M."
}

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
    $req.Timeout = 30000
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
        [int]$TimeoutMs = 30000
    )
    $enc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($ScriptText))
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = (Join-Path $PSHOME "powershell.exe")
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -OutputFormat Text -EncodedCommand $enc"
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($TimeoutMs)) {
        try { $p.Kill() } catch {}
        throw "Child powershell timed out after ${TimeoutMs}ms."
    }
    $p.WaitForExit()
    $combined = ($outTask.GetAwaiter().GetResult() + "`n" + $errTask.GetAwaiter().GetResult()).Trim()
    return [pscustomobject]@{
        ExitCode = $p.ExitCode
        Output   = $combined
    }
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
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($ConfigPath, (($obj | ConvertTo-Json -Depth 6) + "`n"), $utf8NoBom)
}

$espRoot = Resolve-EspRemoteSerialRoot
$py = Resolve-PyserialPython
$agyNode = Resolve-AgyNodeCommand
$loaderUri = Resolve-SidecarLoaderUri

if ($null -eq $espRoot) {
    Write-Host "[SKIP] Antigravity-ESPRemoteSerial repository/plugin not found (set ESP_REMOTE_SERIAL_ROOT to enable); skipping CrossPluginSynergy." -ForegroundColor Yellow
    exit 0
}
if ($null -eq $py) {
    Write-Host "[SKIP] Python with pyserial not found (set SERIAL_MONITOR_PYTHON to enable); skipping CrossPluginSynergy." -ForegroundColor Yellow
    exit 0
}
if ($null -eq $agyNode -or $null -eq $loaderUri) {
    Write-Host "[SKIP] agy-node or sidecar_sdk register_loader.js not found; skipping CrossPluginSynergy." -ForegroundColor Yellow
    exit 0
}

$serialMonitorPy = Join-Path $espRoot "tools\serial_monitor.py"
$pioHelperPy = Join-Path $espRoot "tools\pio_hub4com_rfc2217.py"
$brokerClientMjs = Join-Path $espRoot "sidecars\monitor\broker_client.mjs"
$serialMainMjs = Join-Path $espRoot "sidecars\monitor\main.mjs"

$savedAppData = $env:ANTIGRAVITY_APP_DATA_DIR
$savedCrbData = $env:CACHED_RAM_BUILD_DATA_DIR
$savedExecData = $env:ANTIGRAVITY_EXECUTABLE_DATA_DIR
$savedHttpProxy = $env:HTTP_PROXY
$savedHttpsProxy = $env:HTTPS_PROXY

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_synergy_" + [Guid]::NewGuid().ToString("N"))
$tempAppData = Join-Path $testRoot "appData"
$ramBacking = Join-Path $testRoot "ramBacking"
$pioProj = Join-Path $testRoot "PioSynergyProj"
[System.IO.Directory]::CreateDirectory($tempAppData) | Out-Null
[System.IO.Directory]::CreateDirectory($ramBacking) | Out-Null
[System.IO.Directory]::CreateDirectory($pioProj) | Out-Null

$ramDrive = Get-FreeTestDriveLetter
$substMapped = $false
$mockSerialProc = $null
$mgrProc = $null
$portUrl = $null

try {
    & subst "${ramDrive}:" $ramBacking
    if ($LASTEXITCODE -ne 0) { throw "subst ${ramDrive}: failed." }
    $substMapped = $true

    $env:ANTIGRAVITY_APP_DATA_DIR = $tempAppData
    Remove-Item Env:\CACHED_RAM_BUILD_DATA_DIR -ErrorAction SilentlyContinue
    Remove-Item Env:\ANTIGRAVITY_EXECUTABLE_DATA_DIR -ErrorAction SilentlyContinue

    . $commonScript
    . $buildEnvScript

    $crbDataDir = Get-CrbDataDir
    $crbConfigPath = Join-Path $crbDataDir "config.json"
    Write-SynergyConfig -ConfigPath $crbConfigPath -DriveLetter $ramDrive
    Ensure-RamDiskBaseLayout -RamDiskRoot "${ramDrive}:\" -CcacheMaxSizeMB 1024 | Out-Null

    # 1. Start background Python MockTcpSerialServer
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
    $psiMock = New-Object System.Diagnostics.ProcessStartInfo
    $psiMock.FileName = $py
    $psiMock.Arguments = "-B `"$mockServerPy`""
    $psiMock.UseShellExecute = $false
    $psiMock.RedirectStandardOutput = $true
    $psiMock.RedirectStandardInput = $true
    $psiMock.CreateNoWindow = $true
    $mockSerialProc = [System.Diagnostics.Process]::Start($psiMock)
    $portLine = $mockSerialProc.StandardOutput.ReadLine()
    if (-not $portLine -or $portLine -notmatch '^PORT_URL=(.+)$') {
        throw "MockTcpSerialServer failed to start: '$portLine'"
    }
    $portUrl = $Matches[1].Trim()

    # 2. Start background cached-ram-build manager sidecar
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

    $mon = $null

    Assert-Test "1. Real RAMDisk log routing, proxy-free /ipc/notify & exact decimal-string .locks\ liveness" {
        # Prime seq before spawning broker, start /api/stream long-poll in background job
        $initSnap = Invoke-CrbApi -Port $webPort -Path "/api/state" -Body @{}
        $sinceSeq = [int]$initSnap.Json.seq

        $streamHelperPath = Join-Path $testRoot "wait_stream.mjs"
        $streamHelperCode = @"
const resp = await fetch('http://127.0.0.1:' + process.argv[2] + '/api/stream', {
  method: 'POST',
  headers: { 'Content-Type': 'application/json', 'x-sidecar-token': 'synergy-tok' },
  body: JSON.stringify({ sinceSeq: Number(process.argv[3]), waitMs: 8000 })
});
console.log(await resp.text());
"@
        [System.IO.File]::WriteAllText($streamHelperPath, $streamHelperCode, $utf8NoBom)
        $psiStream = New-Object System.Diagnostics.ProcessStartInfo
        $psiStream.FileName = $agyNode
        $psiStream.Arguments = "`"$streamHelperPath`" $webPort $sinceSeq"
        $psiStream.UseShellExecute = $false
        $psiStream.RedirectStandardOutput = $true
        $psiStream.CreateNoWindow = $true
        $streamProc = [System.Diagnostics.Process]::Start($psiStream)
        Start-Sleep -Milliseconds 150

        # Set broken HTTP_PROXY to prove proxy-free loopback /ipc/notify
        $env:HTTP_PROXY = "http://127.0.0.1:9"
        $env:HTTPS_PROXY = "http://127.0.0.1:9"
        try {
            $monOut = (& $py -B $serialMonitorPy ensure --port $portUrl --idle-timeout 300 2>&1 | Out-String)
            Assert-Equal $LASTEXITCODE 0 "serial_monitor.py ensure failed: $monOut"
            $script:mon = $monOut | ConvertFrom-Json
        }
        finally {
            if ($null -eq $savedHttpProxy) { Remove-Item Env:\HTTP_PROXY -ErrorAction SilentlyContinue } else { $env:HTTP_PROXY = $savedHttpProxy }
            if ($null -eq $savedHttpsProxy) { Remove-Item Env:\HTTPS_PROXY -ErrorAction SilentlyContinue } else { $env:HTTPS_PROXY = $savedHttpsProxy }
        }

        Assert-Equal $mon.log_storage "ramdisk" "Expected log_storage=ramdisk"
        Assert-True ($mon.log_file.StartsWith("${ramDrive}:\plugins\serial-monitor\logs\", [System.StringComparison]::OrdinalIgnoreCase)) "log_file path mismatch: $($mon.log_file)"
        $actualFt = Get-ProcessStartFileTimeUtc -ProcessId ([int]$mon.pid)
        Assert-Equal ([string]$mon.startFileTimeUtc) $actualFt "startFileTimeUtc must match Get-ProcessStartFileTimeUtc"

        $expectedLockFile = "${ramDrive}:\plugins\serial-monitor\.locks\$($mon.pid)-$($mon.startFileTimeUtc).json"
        Assert-True ([System.IO.File]::Exists($expectedLockFile)) "Expected lock file missing: $expectedLockFile"
        $rawLock = [System.IO.File]::ReadAllText($expectedLockFile)
        Assert-True ($rawLock -match '"startFileTimeUtc"\s*:\s*"\d+"') "Lock file startFileTimeUtc must be decimal string: $rawLock"

        # Stream waiter must wake promptly on plugin-lock-change
        Assert-True ($streamProc.WaitForExit(5000)) "/api/stream did not wake on plugin-lock-change"
        $streamJson = $streamProc.StandardOutput.ReadToEnd() | ConvertFrom-Json
        Assert-True $streamJson.changed "Expected /api/stream changed=true"
    }

    Assert-Test "2. Live dashboard Plugin Data segment, In Use badge & Antigravity-ESPRemoteSerial broker_client.mjs" {
        $s = Invoke-CrbApi -Port $webPort -Path "/api/state" -Body @{}
        Assert-Equal $s.Status 200 "/api/state status"
        Assert-True ($s.Json.state.scan.pluginsBytes -gt 0) "Expected pluginsBytes > 0"
        $smPlug = @($s.Json.state.scan.plugins | Where-Object { $_.pluginName -eq "serial-monitor" })
        Assert-Equal $smPlug.Count 1 "Expected serial-monitor in scan.plugins"
        Assert-Equal $smPlug[0].locked $true "Expected serial-monitor locked=true"
        Assert-Equal ([int]$smPlug[0].locks[0].pid) ([int]$mon.pid) "Plugin lock PID mismatch"
        Assert-Equal ([string]$smPlug[0].locks[0].startFileTimeUtc) ([string]$mon.startFileTimeUtc) "Plugin lock startFileTimeUtc mismatch"

        $inspectEspPath = Join-Path $testRoot "inspect_esp.mjs"
        $inspectEspCode = @"
import { pathToFileURL } from 'node:url';
const { listActiveBrokers } = await import(pathToFileURL(process.argv[2]).href);
const { buildMergedTargets } = await import(pathToFileURL(process.argv[3]).href);
const brokers = await listActiveBrokers();
const targets = await buildMergedTargets();
console.log(JSON.stringify({ brokers, targets }));
process.exit(0);
"@
        [System.IO.File]::WriteAllText($inspectEspPath, $inspectEspCode, $utf8NoBom)
        $espOut = (& $agyNode "--import=$loaderUri" $inspectEspPath $brokerClientMjs $serialMainMjs 2>&1 | Out-String)
        Assert-Equal $LASTEXITCODE 0 "inspect_esp.mjs failed: $espOut"
        $espRes = $espOut | ConvertFrom-Json
        Assert-True ($espRes.brokers.Count -ge 1) "listActiveBrokers returned 0 brokers"
        Assert-Equal $espRes.brokers[0].log_storage "ramdisk" "listActiveBrokers log_storage"
        $matchedTarget = @($espRes.targets | Where-Object { $_.broker -and $_.broker.pid -eq $mon.pid })
        Assert-Equal $matchedTarget.Count 1 "buildMergedTargets missing active broker"
        Assert-Equal $matchedTarget[0].broker.logStorage "ramdisk" "buildMergedTargets logStorage"
        Assert-Equal $matchedTarget[0].broker.logFile $mon.log_file "buildMergedTargets logFile"
    }

    Assert-Test "3. Hard-lock blocking of Delete / rootSubfolder Move / Rebuild / Uninstall" {
        $rDel = Invoke-CrbApi -Port $webPort -Path "/api/action" -Body @{ action = "delete-plugin-data"; pluginName = "serial-monitor" }
        Assert-Equal $rDel.Status 409 "delete-plugin-data must return 409 when locked: $($rDel.Text)"

        $rMove = Invoke-CrbApi -Port $webPort -Path "/api/action" -Body @{ action = "apply-settings"; build = @{ rootSubfolder = "sub1" } }
        Assert-Equal $rMove.Status 409 "rootSubfolder move must return 409 when locked: $($rMove.Text)"
        $cfg1 = [System.IO.File]::ReadAllText($crbConfigPath) | ConvertFrom-Json
        Assert-Equal $cfg1.pendingJob $null "pendingJob must be null after rootSubfolder 409 rollback"

        $rReb = Invoke-CrbApi -Port $webPort -Path "/api/action" -Body @{ action = "apply-settings"; volume = @{ sizeGB = 8; label = "NEWLBL" }; confirmRebuild = $true }
        Assert-Equal $rReb.Status 409 "Rebuild must return 409 when locked: $($rReb.Text)"
        $cfg2 = [System.IO.File]::ReadAllText($crbConfigPath) | ConvertFrom-Json
        Assert-Equal $cfg2.pendingJob $null "pendingJob must be null after Rebuild 409 rollback"

        $rUni = Invoke-CrbApi -Port $webPort -Path "/api/action" -Body @{ action = "uninstall" }
        Assert-Equal $rUni.Status 409 "Uninstall must return 409 when locked: $($rUni.Text)"
        $cfg3 = [System.IO.File]::ReadAllText($crbConfigPath) | ConvertFrom-Json
        Assert-Equal $cfg3.pendingJob $null "pendingJob must be null after Uninstall 409 rollback"
    }

    Assert-Test "4. Clear Caches preservation of plugins\ and ccache.conf" {
        [System.IO.Directory]::CreateDirectory("${ramDrive}:\temp") | Out-Null
        $junkTmp = "${ramDrive}:\temp\junk.tmp"
        $ccacheBucket = "${ramDrive}:\cache\ccache\0\0"
        [System.IO.Directory]::CreateDirectory($ccacheBucket) | Out-Null
        $dummyObj = Join-Path $ccacheBucket "dummy.o"
        $ccacheConf = "${ramDrive}:\cache\ccache\ccache.conf"
        [System.IO.File]::WriteAllText($junkTmp, "junk")
        [System.IO.File]::WriteAllText($dummyObj, "obj")

        $rClear = Invoke-CrbApi -Port $webPort -Path "/api/action" -Body @{ action = "clear-caches" }
        Assert-Equal $rClear.Status 200 "clear-caches failed"
        Assert-True (-not [System.IO.File]::Exists($junkTmp)) "temp\\junk.tmp must be deleted"
        Assert-True (-not [System.IO.File]::Exists($dummyObj)) "cache\\ccache\\0\\0\\dummy.o must be deleted"
        Assert-True ([System.IO.File]::Exists($ccacheConf)) "ccache.conf must be preserved"
        Assert-True ([System.IO.File]::Exists($mon.log_file)) "plugins\\ log file must be preserved"
        Assert-True ([System.IO.File]::Exists($mon.ram_lock_file)) "plugins\\ lock file must be preserved"
    }

    Assert-Test "5. Check-after-publish pendingJob vs .locks\ race protection (consumer side)" {
        $null = & $py -B $serialMonitorPy stop --port $portUrl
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

        $diskMonOut = (& $py -B $serialMonitorPy ensure --port $portUrl --idle-timeout 30 2>&1 | Out-String)
        Assert-Equal $LASTEXITCODE 0 "serial_monitor.py ensure with pendingJob failed: $diskMonOut"
        $diskMon = $diskMonOut | ConvertFrom-Json
        Assert-Equal $diskMon.log_storage "disk" "Must fall back to disk when pendingJob != null"
        Assert-True ($diskMon.log_file.StartsWith((Join-Path $tempAppData "sidecar_data\serial-monitor\monitor\data\logs\"), [System.StringComparison]::OrdinalIgnoreCase)) "Disk log path mismatch: $($diskMon.log_file)"
        Assert-True (-not [System.IO.Directory]::Exists("${ramDrive}:\plugins\serial-monitor")) "Zero files may be created under plugins\serial-monitor when pendingJob != null"

        $null = & $py -B $serialMonitorPy stop --port $portUrl
        Write-SynergyConfig -ConfigPath $crbConfigPath -DriveLetter $ramDrive -PendingJob $null
    }

    Assert-Test "6. Zero %TEMP% split-brain & flash-only VM warm-up skip under Invoke-CachedBuild / Enter-BuildEnv + UploadPortLease" {
        [System.IO.File]::WriteAllText((Join-Path $pioProj "platformio.ini"), "[env:esp01]`nboard = esp01_1m`n")
        [System.IO.File]::WriteAllText((Join-Path $pioProj ".gitignore"), ".pio/`n")
        $null = & git -C $pioProj init

        $ramMonOut = (& $py -B $serialMonitorPy ensure --port $portUrl --idle-timeout 120 2>&1 | Out-String)
        Assert-Equal $LASTEXITCODE 0 "Restart broker on RAMDisk failed: $ramMonOut"
        $script:mon = $ramMonOut | ConvertFrom-Json
        Assert-Equal $mon.log_storage "ramdisk" "Expected ramdisk broker"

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
        $invokeLeaseScript = "& '$invokeScript' -ProjectPath '$pioProj' -- '$py' -B '$leaseCheckScript' '$espToolsDir' '$portUrl'"
        $leaseRes = Invoke-PsEncoded -ScriptText $invokeLeaseScript -TimeoutMs 30000
        $buildOut = $leaseRes.Output
        $ec = $leaseRes.ExitCode
        Assert-Equal $ec 0 "Invoke-CachedBuild UploadPortLease failed: $buildOut"
        Assert-True ($buildOut -match 'LEASE_OK\|TEMP=([A-Za-z]:\\temp)') "Expected redirected TEMP and LEASE_OK: $buildOut"
        Assert-Equal $Matches[1].ToUpperInvariant() "${ramDrive}:\TEMP" "Redirected TEMP inside Invoke-CachedBuild"

        # Enter-BuildEnv sets TEMP=${ramDrive}:\temp and serial_monitor.py status sees exact same broker
        $shellVerifyCmd = @"
`$ErrorActionPreference = 'Stop'
. '$enterScript' -ProjectPath '$pioProj'
if (`$env:TEMP -ne '${ramDrive}:\temp') { throw "Shell TEMP mismatch: `$env:TEMP" }
`$stOut = (& '$py' -B '$serialMonitorPy' status --port '$portUrl' 2>&1 | Out-String)
if (`$LASTEXITCODE -ne 0) { throw "status inside shell failed: `$stOut" }
`$stObj = `$stOut | ConvertFrom-Json
if ([int]`$stObj.pid -ne $($mon.pid)) { throw "Split-brain broker PID: `$(`$stObj.pid) vs $($mon.pid)" }
Exit-BuildEnv
Write-Output 'SHELL_SYNERGY_OK'
"@
        $shellRes = Invoke-PsEncoded -ScriptText $shellVerifyCmd -TimeoutMs 30000
        Assert-Equal $shellRes.ExitCode 0 "Enter-BuildEnv synergy check failed: $($shellRes.Output)"
        Assert-True ($shellRes.Output -match 'SHELL_SYNERGY_OK') "Expected SHELL_SYNERGY_OK"

        # Flash-only lightweight commands skip VM warm-up
        Assert-True (Test-LightweightBuildCommand -CommandTokens @($py, $pioHelperPy, "--chip", "esp8266", "--port", $portUrl, "flash_id")) "pio_hub4com_rfc2217.py must skip VM warmup"
        Assert-True (Test-LightweightBuildCommand -CommandTokens @("pio", "run", "--disable-auto-clean", "-t", "upload", "--upload-port", $portUrl)) "pio --disable-auto-clean -t upload must skip VM warmup"
        Assert-True (Test-LightweightBuildCommand -CommandTokens @("pio", "run", "-t", "nobuild")) "pio -t nobuild must skip VM warmup"
    }

    Assert-Test "7. Runtime failover (RAM -> Disk) on RAMDisk dismount (subst /d)" {
        Assert-Equal $mon.log_storage "ramdisk" "Precondition: broker must be on ramdisk"
        & subst "${ramDrive}:" /d
        $substMapped = $false

        $failedOver = $false
        $stObj = $null
        for ($i = 0; $i -lt 30; $i++) {
            Start-Sleep -Milliseconds 250
            $stOut = (& $py -B $serialMonitorPy status --port $portUrl 2>&1 | Out-String)
            if ($LASTEXITCODE -eq 0) {
                $stObj = $stOut | ConvertFrom-Json
                if ($stObj.log_storage -eq "disk") {
                    $failedOver = $true
                    break
                }
            }
        }
        Assert-True $failedOver "Broker did not fail over from ramdisk to disk within 7.5s"
        Assert-True ($stObj.log_file.StartsWith((Join-Path $tempAppData "sidecar_data\serial-monitor\monitor\data\logs\"), [System.StringComparison]::OrdinalIgnoreCase)) "Failover log_file path mismatch: $($stObj.log_file)"
        Assert-Equal $stObj.ram_lock_file $null "ram_lock_file must be null after failover"

        $fsLog = [System.IO.File]::Open($stObj.log_file, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $srLog = New-Object System.IO.StreamReader($fsLog)
        $diskLogText = $srLog.ReadToEnd()
        $srLog.Close()
        $fsLog.Close()
        Assert-True ($diskLogText -match 'RAMDisk log unavailable; failed over to disk log') "Expected failover banner in disk log"

        $checkMergePath = Join-Path $testRoot "check_failover_merge.mjs"
        $checkMergeCode = @"
import { pathToFileURL } from 'node:url';
const { buildMergedTargets } = await import(pathToFileURL(process.argv[2]).href);
const targets = await buildMergedTargets();
console.log(JSON.stringify(targets));
process.exit(0);
"@
        [System.IO.File]::WriteAllText($checkMergePath, $checkMergeCode, $utf8NoBom)
        $mOut = (& $agyNode "--import=$loaderUri" $checkMergePath $serialMainMjs 2>&1 | Out-String)
        Assert-Equal $LASTEXITCODE 0 "buildMergedTargets after failover failed: $mOut"
        $mTargets = $mOut | ConvertFrom-Json
        $tRow = @($mTargets | Where-Object { $_.broker -and $_.broker.pid -eq $mon.pid })
        Assert-Equal $tRow.Count 1 "Expected failover broker in buildMergedTargets"
        Assert-Equal $tRow[0].broker.logStorage "disk" "buildMergedTargets must report logStorage=disk after failover"
    }
}
finally {
    if ($portUrl) {
        try { & $py -B $serialMonitorPy stop --port $portUrl 2>$null | Out-Null } catch {}
    }
    if ($null -ne $mgrProc -and (-not $mgrProc.HasExited)) {
        try { $mgrProc.StandardInput.Close() } catch {}
        if (-not $mgrProc.WaitForExit(3000)) { try { $mgrProc.Kill() } catch {} }
    }
    if ($null -ne $mgrInfo -and $null -ne $mgrInfo.PSObject.Properties["pid"] -and $mgrInfo.pid) {
        try {
            $mp = Get-Process -Id ([int]$mgrInfo.pid) -ErrorAction SilentlyContinue
            if ($null -ne $mp -and (-not $mp.HasExited)) { $mp.Kill() }
        } catch {}
    }
    if ($null -ne $mockSerialProc -and (-not $mockSerialProc.HasExited)) {
        try { $mockSerialProc.StandardInput.Close() } catch {}
        if (-not $mockSerialProc.WaitForExit(2000)) { try { $mockSerialProc.Kill() } catch {} }
    }
    if ($substMapped) {
        & subst "${ramDrive}:" /d | Out-Null
    }
    if ($null -eq $savedAppData) { Remove-Item Env:\ANTIGRAVITY_APP_DATA_DIR -ErrorAction SilentlyContinue } else { $env:ANTIGRAVITY_APP_DATA_DIR = $savedAppData }
    if ($null -eq $savedCrbData) { Remove-Item Env:\CACHED_RAM_BUILD_DATA_DIR -ErrorAction SilentlyContinue } else { $env:CACHED_RAM_BUILD_DATA_DIR = $savedCrbData }
    if ($null -eq $savedExecData) { Remove-Item Env:\ANTIGRAVITY_EXECUTABLE_DATA_DIR -ErrorAction SilentlyContinue } else { $env:ANTIGRAVITY_EXECUTABLE_DATA_DIR = $savedExecData }
    if ($null -eq $savedHttpProxy) { Remove-Item Env:\HTTP_PROXY -ErrorAction SilentlyContinue } else { $env:HTTP_PROXY = $savedHttpProxy }
    if ($null -eq $savedHttpsProxy) { Remove-Item Env:\HTTPS_PROXY -ErrorAction SilentlyContinue } else { $env:HTTPS_PROXY = $savedHttpsProxy }
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ""
Write-Host ("Cross-Plugin Synergy Summary: {0} passed, {1} failed." -f $passed, $failed) -ForegroundColor Cyan
if ($failed -gt 0) {
    exit 1
}
exit 0
