#Requires -Version 5.1
<#
.SYNOPSIS
    Shared HTTP API and config fixture helpers for CRB cross-plugin synergy test suites.
#>

Set-StrictMode -Version Latest

function Invoke-CrbApi {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [int]$Port,

        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $false)]
        [hashtable]$Body = @{},

        [Parameter(Mandatory = $false)]
        [string]$Token = 'synergy-tok'
    )

    $url = "http://127.0.0.1:${Port}${Path}"
    $jsonBody = $Body | ConvertTo-Json -Depth 8
    $req = [System.Net.HttpWebRequest]::Create($url)
    $req.Method = 'POST'
    $req.ContentType = 'application/json; charset=utf-8'
    $req.Headers['x-sidecar-token'] = $Token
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

function Write-SynergyConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ConfigPath,

        [Parameter(Mandatory = $true)]
        [string]$DriveLetter,

        [Parameter(Mandatory = $false)]
        [object]$PendingJob = $null
    )

    $obj = [ordered]@{
        schemaVersion = 1
        state         = 'active'
        ownershipMode = 'managed'
        pendingJob    = $PendingJob
        volume        = [ordered]@{
            driveLetter       = $DriveLetter
            sizeGB            = 4
            dynamic           = $true
            blockSizeExp      = 17
            fileSystem        = 'NTFS'
            label             = 'SYNERGY'
            defenderExclusion = $false
            aimVersion        = '20250101'
        }
        build         = [ordered]@{
            rootSubfolder         = ''
            ccacheEnabled         = $false
            ccacheMaxSizeMB       = 1024
            ccachePath            = ''
            vmWarmupEnabled       = $false
            vmWarmupMinMB         = 512
            vmWarmupTargetMB      = 2048
            lowSpaceWarnPct       = 10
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

$script:CrbMockRfc2217ServerPy = @'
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

function Start-MockRfc2217Server {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$PythonExe,

        [Parameter(Mandatory = $true)]
        [string]$WorkDir
    )

    $mockServerPy = Join-Path $WorkDir 'mock_rfc2217_server.py'
    if (-not [System.IO.File]::Exists($mockServerPy)) {
        [System.IO.File]::WriteAllText($mockServerPy, $script:CrbMockRfc2217ServerPy)
    }

    $psiMock = New-Object System.Diagnostics.ProcessStartInfo
    $psiMock.FileName = $PythonExe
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
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [object]$Server
    )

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