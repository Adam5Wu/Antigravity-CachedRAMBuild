#Requires -Version 5.1
Set-StrictMode -Version Latest

# ==============================================================================
# Win32 GetProcessTimes Process Identity & Fail-Closed Lock Liveness
# ==============================================================================

function Initialize-CrbNativeProcType {
    [CmdletBinding()]
    param()

    if ($null -ne ([System.Management.Automation.PSTypeName]'CrbNativeProc').Type) {
        return
    }

    Add-Type -TypeDefinition @'
using System;
using System.Globalization;
using System.Runtime.InteropServices;

public static class CrbNativeProc {
    public const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
    public const uint STILL_ACTIVE = 259;
    public const int ERROR_ACCESS_DENIED = 5;

    [StructLayout(LayoutKind.Sequential)]
    public struct FILETIME {
        public uint dwLowDateTime;
        public uint dwHighDateTime;
    }

    public sealed class ProcessLivenessResult {
        public bool Exists { get; set; }
        public bool Alive { get; set; }
        public bool Unverified { get; set; }
        public string StartFileTimeUtc { get; set; }
        public int Win32Error { get; set; }
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern IntPtr OpenProcess(uint dwDesiredAccess, [MarshalAs(UnmanagedType.Bool)] bool bInheritHandle, uint dwProcessId);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool CloseHandle(IntPtr hObject);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool GetExitCodeProcess(IntPtr hProcess, out uint lpExitCode);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool GetProcessTimes(
        IntPtr hProcess,
        out FILETIME lpCreationTime,
        out FILETIME lpExitTime,
        out FILETIME lpKernelTime,
        out FILETIME lpUserTime);

    public static ProcessLivenessResult QueryProcess(int pid) {
        if (pid <= 0) {
            return new ProcessLivenessResult {
                Exists = false,
                Alive = false,
                Unverified = false,
                StartFileTimeUtc = null,
                Win32Error = 87
            };
        }

        IntPtr handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, (uint)pid);
        if (handle == IntPtr.Zero) {
            int err = Marshal.GetLastWin32Error();
            if (err == ERROR_ACCESS_DENIED) {
                return new ProcessLivenessResult {
                    Exists = true,
                    Alive = true,
                    Unverified = true,
                    StartFileTimeUtc = null,
                    Win32Error = err
                };
            }
            return new ProcessLivenessResult {
                Exists = false,
                Alive = false,
                Unverified = false,
                StartFileTimeUtc = null,
                Win32Error = err
            };
        }

        try {
            uint exitCode;
            if (GetExitCodeProcess(handle, out exitCode) && exitCode != STILL_ACTIVE) {
                return new ProcessLivenessResult {
                    Exists = false,
                    Alive = false,
                    Unverified = false,
                    StartFileTimeUtc = null,
                    Win32Error = 0
                };
            }

            FILETIME cTime, eTime, kTime, uTime;
            if (GetProcessTimes(handle, out cTime, out eTime, out kTime, out uTime)) {
                ulong ft = ((ulong)cTime.dwHighDateTime << 32) | (uint)cTime.dwLowDateTime;
                if (ft == 0UL) {
                    return new ProcessLivenessResult {
                        Exists = true,
                        Alive = true,
                        Unverified = true,
                        StartFileTimeUtc = null,
                        Win32Error = 0
                    };
                }
                return new ProcessLivenessResult {
                    Exists = true,
                    Alive = true,
                    Unverified = false,
                    StartFileTimeUtc = ft.ToString(CultureInfo.InvariantCulture),
                    Win32Error = 0
                };
            }

            int ptErr = Marshal.GetLastWin32Error();
            return new ProcessLivenessResult {
                Exists = true,
                Alive = true,
                Unverified = true,
                StartFileTimeUtc = null,
                Win32Error = ptErr
            };
        }
        finally {
            CloseHandle(handle);
        }
    }
}
'@
}

function Get-ProcessLivenessInfo {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [Nullable[int]]$ProcessId = $null
    )

    $targetPid = if ($null -eq $ProcessId) { [int]$PID } else { [int]$ProcessId }
    Initialize-CrbNativeProcType
    $res = [CrbNativeProc]::QueryProcess($targetPid)
    return [pscustomobject]@{
        ProcessId        = $targetPid
        Exists           = [bool]$res.Exists
        Alive            = [bool]$res.Alive
        Unverified       = [bool]$res.Unverified
        StartFileTimeUtc = $res.StartFileTimeUtc
        Win32Error       = [int]$res.Win32Error
    }
}

function Get-ProcessStartFileTimeUtc {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [Nullable[int]]$ProcessId = $null
    )

    try {
        $info = Get-ProcessLivenessInfo -ProcessId $ProcessId
        if (-not $info.Alive) {
            return $null
        }
        return $info.StartFileTimeUtc
    }
    catch {
        return $null
    }
}

function Test-VerifiedProcessAlive {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [int]$ProcessId,

        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$ExpectedStartFileTimeUtc
    )

    if ($ProcessId -le 0 -or [string]::IsNullOrWhiteSpace($ExpectedStartFileTimeUtc)) {
        return $false
    }
    if ($ExpectedStartFileTimeUtc -notmatch '^\d+$') {
        return $false
    }

    $info = Get-ProcessLivenessInfo -ProcessId $ProcessId
    if (-not $info.Alive) {
        return $false
    }
    if ($info.Unverified -or [string]::IsNullOrWhiteSpace($info.StartFileTimeUtc)) {
        # Fail-closed: protected/elevated/unreadable live processes must NEVER be pruned
        return $true
    }

    return ($info.StartFileTimeUtc -ceq $ExpectedStartFileTimeUtc)
}

# ==============================================================================
# Project Metadata & Nested Per-Process .build-locks\
# ==============================================================================

function Write-ProjectRamMeta {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$ProjectContext,

        [Parameter(Mandatory = $true)]
        [string]$RamBuildRoot,

        [Parameter(Mandatory = $false)]
        [string]$Stack = "Generic"
    )

    if (-not [System.IO.Directory]::Exists($RamBuildRoot)) {
        [System.IO.Directory]::CreateDirectory($RamBuildRoot) | Out-Null
    }

    $gitCommonDirProp = $ProjectContext.PSObject.Properties["GitCommonDir"]
    $gitCommonDirVal = if (($null -ne $gitCommonDirProp) -and (-not [string]::IsNullOrWhiteSpace([string]$gitCommonDirProp.Value))) {
        [string]$gitCommonDirProp.Value
    }
    else {
        $null
    }

    $meta = [ordered]@{
        projectKey   = [string]$ProjectContext.ProjectKey
        kind         = [string]$ProjectContext.Kind
        name         = [string]$ProjectContext.Name
        worktreeId   = $ProjectContext.WorktreeId
        sourcePath   = [string]$ProjectContext.ProjectRoot
        gitCommonDir = $gitCommonDirVal
        stack        = if ([string]::IsNullOrWhiteSpace($Stack)) { "Generic" } else { $Stack }
        lastBuildAt  = [DateTime]::UtcNow.ToString("o", [System.Globalization.CultureInfo]::InvariantCulture)
    }

    $metaPath = Join-CrbPath $RamBuildRoot ".rambuild-meta.json"
    $json = $meta | ConvertTo-Json -Depth 6
    Write-TextFileAtomicUtf8NoBom -Path $metaPath -Content ($json + "`n")
    return $metaPath
}

function Get-RamBuildLocks {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamBuildRoot,

        [Parameter(Mandatory = $false)]
        [switch]$PruneDead
    )

    $locksDir = Join-CrbPath $RamBuildRoot ".build-locks"
    if (-not [System.IO.Directory]::Exists($locksDir)) {
        return @()
    }

    $liveLocks = New-Object System.Collections.Generic.List[object]
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $dirInfo = New-Object System.IO.DirectoryInfo($locksDir)

    foreach ($file in $dirInfo.GetFiles("*.json")) {
        if ($file.Name -match '\.tmp\.') {
            continue
        }

        $lockPid = 0
        $lockStartFt = $null
        $lockKind = "build"
        $lockNonce = $null
        $lockStartedAt = $null
        $lockCommand = ""
        $parsedOk = $false

        try {
            $raw = [System.IO.File]::ReadAllText($file.FullName, $utf8NoBom)
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                $obj = $raw | ConvertFrom-Json
                if ($null -ne $obj) {
                    $pVal = Get-CrbJsonPropertyValue $obj "pid" $null
                    $ftVal = Get-CrbJsonPropertyValue $obj "startFileTimeUtc" $null
                    if (($null -ne $pVal) -and (-not [string]::IsNullOrWhiteSpace([string]$ftVal))) {
                        $lockPid = [int]$pVal
                        $lockStartFt = [string]$ftVal
                        $kVal = Get-CrbJsonPropertyValue $obj "kind" "build"
                        if (-not [string]::IsNullOrWhiteSpace([string]$kVal)) {
                            $lockKind = [string]$kVal
                        }
                        $nVal = Get-CrbJsonPropertyValue $obj "nonce" $null
                        if (-not [string]::IsNullOrWhiteSpace([string]$nVal)) {
                            $lockNonce = [string]$nVal
                        }
                        $lockStartedAt = Get-CrbJsonPropertyValue $obj "startedAt" $null
                        $cVal = Get-CrbJsonPropertyValue $obj "command" ""
                        if ($null -ne $cVal) {
                            $lockCommand = [string]$cVal
                        }
                        $parsedOk = $true
                    }
                }
            }
        }
        catch {
            $parsedOk = $false
        }

        # Fallback to filename (<pid>-<startFt>-<kind>-<nonce8>.json or legacy <pid>-<startFt>.json)
        if (-not $parsedOk) {
            if ($file.Name -match '^(\d+)-(\d+)-(build|shell)-([0-9a-f]{8})\.json$') {
                try {
                    $lockPid = [int]$Matches[1]
                    $lockStartFt = [string]$Matches[2]
                    $lockKind = [string]$Matches[3]
                    $lockNonce = [string]$Matches[4]
                }
                catch {
                    continue
                }
            }
            elseif ($file.Name -match '^(\d+)-(\d+)\.json$') {
                try {
                    $lockPid = [int]$Matches[1]
                    $lockStartFt = [string]$Matches[2]
                }
                catch {
                    continue
                }
            }
            else {
                # Unparseable filename and unparseable JSON: never auto-prune blindly
                continue
            }
        }

        if (Test-VerifiedProcessAlive -ProcessId $lockPid -ExpectedStartFileTimeUtc $lockStartFt) {
            $liveLocks.Add([pscustomobject]@{
                LockPath         = $file.FullName
                Pid              = $lockPid
                StartFileTimeUtc = $lockStartFt
                Kind             = $lockKind
                Nonce            = $lockNonce
                StartedAt        = $lockStartedAt
                Command          = $lockCommand
            })
        }
        elseif ($PruneDead) {
            try {
                [System.IO.File]::Delete($file.FullName)
            }
            catch {}
        }
    }

    return $liveLocks.ToArray()
}

function Lock-RamBuildState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamBuildRoot,

        [Parameter(Mandatory = $true)]
        [ValidateSet("build", "shell")]
        [string]$Kind,

        [Parameter(Mandatory = $false)]
        [string]$Command = "",

        [Parameter(Mandatory = $false)]
        [switch]$CheckConfigActive,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$ExpectedRamRoot = ""
    )

    $locksDir = Join-CrbPath $RamBuildRoot ".build-locks"
    if (-not [System.IO.Directory]::Exists($locksDir)) {
        [System.IO.Directory]::CreateDirectory($locksDir) | Out-Null
    }

    Get-RamBuildLocks -RamBuildRoot $RamBuildRoot -PruneDead | Out-Null

    $procPid = [int]$PID
    $startFt = Get-ProcessStartFileTimeUtc
    if ([string]::IsNullOrWhiteSpace($startFt)) {
        throw "Failed to read current process StartTime FILETIME."
    }

    $nonce = [Guid]::NewGuid().ToString("N").Substring(0, 8)
    $lockPath = Join-CrbPath $locksDir ("$procPid-$startFt-$Kind-$nonce.json")
    $payload = [ordered]@{
        pid              = $procPid
        startFileTimeUtc = $startFt
        kind             = $Kind
        nonce            = $nonce
        startedAt        = [DateTime]::UtcNow.ToString("o", [System.Globalization.CultureInfo]::InvariantCulture)
        command          = $Command
    }

    $json = $payload | ConvertTo-Json -Depth 4
    Write-TextFileAtomicUtf8NoBom -Path $lockPath -Content ($json + "`n")

    if ($CheckConfigActive -or (-not [string]::IsNullOrWhiteSpace($ExpectedRamRoot))) {
        try {
            $postCfg = Read-CrbConfig
            if (($postCfg.state -ne "active") -or ($null -ne $postCfg.pendingJob)) {
                $action = if ($null -ne $postCfg.pendingJob) { Get-CrbJsonPropertyValue $postCfg.pendingJob "action" "job" } else { $postCfg.state }
                throw "RAMDisk job '$action' in progress or RAMDisk no longer active (state: '$($postCfg.state)')."
            }

            if (-not [string]::IsNullOrWhiteSpace($ExpectedRamRoot)) {
                $normExpected = Resolve-RamDiskRoot -RamDiskRoot $ExpectedRamRoot
                $postLetter = [string](Get-CrbJsonPropertyValue $postCfg.volume "driveLetter" "")
                if ([string]::IsNullOrWhiteSpace($postLetter) -or ($postLetter -notmatch '^[A-Za-z]$') -or ($postLetter.ToUpperInvariant() -eq "C")) {
                    throw "RAMDisk driveLetter '$postLetter' became invalid during $Kind lock acquisition."
                }
                $postSub = Resolve-SafeRootSubfolder -RootSubfolder ([string](Get-CrbJsonPropertyValue $postCfg.build "rootSubfolder" ""))
                $postDrive = $postLetter.ToUpperInvariant() + ":\"
                $postRamRoot = if ([string]::IsNullOrEmpty($postSub)) { $postDrive } else { Join-CrbPath $postDrive $postSub }
                if (-not $postRamRoot.Equals($normExpected, [System.StringComparison]::OrdinalIgnoreCase)) {
                    throw "RAMDisk target changed from '$normExpected' to '$postRamRoot' during $Kind lock acquisition."
                }
            }
        }
        catch {
            try {
                if ([System.IO.File]::Exists($lockPath)) {
                    [System.IO.File]::Delete($lockPath)
                }
            }
            catch {}
            throw
        }
    }

    return [pscustomobject]@{
        LockPath         = $lockPath
        Pid              = $procPid
        StartFileTimeUtc = $startFt
        Kind             = $Kind
        Nonce            = $nonce
    }
}
New-Alias -Name Acquire-RamBuildLock -Value Lock-RamBuildState -Scope Global -Force

function Unlock-RamBuildState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [object]$LockHandle
    )

    if ($null -eq $LockHandle) {
        return $false
    }

    $lockPath = if ($LockHandle -is [string]) {
        $LockHandle
    }
    else {
        Get-CrbJsonPropertyValue $LockHandle "LockPath" $null
    }

    if ([string]::IsNullOrWhiteSpace([string]$lockPath)) {
        return $false
    }

    try {
        if ([System.IO.File]::Exists([string]$lockPath)) {
            [System.IO.File]::Delete([string]$lockPath)
            return $true
        }
    }
    catch {}
    return $false
}
New-Alias -Name Release-RamBuildLock -Value Unlock-RamBuildState -Scope Global -Force

# ==============================================================================
# Per-Project Build Serialization Mutex
# ==============================================================================

function Get-ProjectBuildMutexName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectKey
    )

    $hash16 = Get-Sha256Hex16 -Text ($ProjectKey.ToLowerInvariant())
    return "${script:CrbBuildMutexPrefix}${hash16}"
}

function Enter-ProjectBuildMutex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectKey,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$DisplayId = "",

        [Parameter(Mandatory = $false)]
        [int]$TimeoutSec = 600
    )

    $mutexName = Get-ProjectBuildMutexName -ProjectKey $ProjectKey
    $label = if (-not [string]::IsNullOrWhiteSpace($DisplayId)) { $DisplayId } else { $ProjectKey }
    $mutex = $null
    $acquired = $false

    try {
        $mutex = New-Object System.Threading.Mutex($false, $mutexName)
        try {
            $acquired = $mutex.WaitOne(0)
        }
        catch [System.Threading.AbandonedMutexException] {
            $acquired = $true
        }

        if (-not $acquired) {
            if ($TimeoutSec -eq 0) {
                throw "Another build is already active on '$label' (BuildLockTimeoutSec=0)."
            }

            Write-Host "[cached-ram-build] Waiting for active build on '$label' to finish..." -ForegroundColor DarkGray
            $waitMs = if ($TimeoutSec -lt 0) {
                [System.Threading.Timeout]::Infinite
            }
            else {
                [int][math]::Min(([int64]$TimeoutSec * 1000L), [int64][int]::MaxValue)
            }

            try {
                $acquired = $mutex.WaitOne($waitMs)
            }
            catch [System.Threading.AbandonedMutexException] {
                $acquired = $true
            }

            if (-not $acquired) {
                throw "Timed out after ${TimeoutSec}s waiting for active build on '$label' to finish."
            }
        }

        return [pscustomobject]@{
            Mutex     = $mutex
            MutexName = $mutexName
            Acquired  = $true
        }
    }
    catch {
        if ($acquired -and ($null -ne $mutex)) {
            try { $mutex.ReleaseMutex() } catch {}
        }
        if ($null -ne $mutex) {
            try { $mutex.Dispose() } catch {}
        }
        throw
    }
}

function Exit-ProjectBuildMutex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [object]$Handle
    )

    if ($null -eq $Handle) {
        return
    }

    $mutex = Get-CrbJsonPropertyValue $Handle "Mutex" $null
    $acquired = [bool](Get-CrbJsonPropertyValue $Handle "Acquired" $false)
    if ($acquired -and ($null -ne $mutex)) {
        try { $mutex.ReleaseMutex() } catch {}
    }
    if ($null -ne $mutex) {
        try { $mutex.Dispose() } catch {}
    }
}

function Invoke-WithProjectBuildMutex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectKey,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$DisplayId = "",

        [Parameter(Mandatory = $false)]
        [int]$TimeoutSec = 600,

        [Parameter(Mandatory = $true)]
        [scriptblock]$ScriptBlock
    )

    $handle = Enter-ProjectBuildMutex -ProjectKey $ProjectKey -DisplayId $DisplayId -TimeoutSec $TimeoutSec
    try {
        return (& $ScriptBlock)
    }
    finally {
        Exit-ProjectBuildMutex -Handle $handle
    }
}

# ==============================================================================
# Non-Blocking 200ms Loopback /ipc/notify Client
# ==============================================================================

function Send-CrbIpcNotify {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidateSet("build-start", "build-end", "shell-start", "shell-end", "plugin-lock-change", "test-lock-change", "projects-change")]
        [string]$EventName,

        [Parameter(Mandatory = $false)]
        [hashtable]$Payload = @{},

        [Parameter(Mandatory = $false)]
        [int]$TimeoutMs = 200
    )

    if ($TimeoutMs -le 0) {
        $TimeoutMs = 200
    }

    try {
        $runtimePath = Get-CrbRuntimePath
        if (-not [System.IO.File]::Exists($runtimePath)) {
            return $false
        }

        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $rawText = [System.IO.File]::ReadAllText($runtimePath, $utf8NoBom)
        if ([string]::IsNullOrWhiteSpace($rawText)) {
            return $false
        }

        $rt = $rawText | ConvertFrom-Json
        if ($null -eq $rt) {
            return $false
        }

        $portVal = Get-CrbJsonPropertyValue $rt "port" 0
        $tokenVal = [string](Get-CrbJsonPropertyValue $rt "token" "")
        $pidVal = Get-CrbJsonPropertyValue $rt "pid" $null
        $port = 0
        if (-not [int]::TryParse([string]$portVal, [ref]$port)) {
            return $false
        }
        if ($port -lt 1 -or $port -gt 65535 -or [string]::IsNullOrWhiteSpace($tokenVal)) {
            return $false
        }
        if ($null -ne $pidVal) {
            $rtPid = 0
            if ([int]::TryParse([string]$pidVal, [ref]$rtPid) -and $rtPid -gt 0) {
                $rtProc = Get-Process -Id $rtPid -ErrorAction SilentlyContinue
                if ($null -eq $rtProc -or $rtProc.HasExited) {
                    return $false
                }
            }
        }

        $bodyMap = [ordered]@{ event = $EventName }
        if ($null -ne $Payload) {
            foreach ($k in $Payload.Keys) {
                $kStr = [string]$k
                if ($kStr -ne "event") {
                    $bodyMap[$kStr] = $Payload[$k]
                }
            }
        }

        $bodyJson = $bodyMap | ConvertTo-Json -Depth 6 -Compress
        $bodyBytes = $utf8NoBom.GetBytes($bodyJson)

        $uri = "http://127.0.0.1:$port/ipc/notify"
        $req = [System.Net.HttpWebRequest]([System.Net.WebRequest]::Create($uri))
        $req.Method = "POST"
        $req.Proxy = $null
        $req.ServicePoint.Expect100Continue = $false
        $req.Timeout = $TimeoutMs
        $req.ReadWriteTimeout = $TimeoutMs
        $req.ContentType = "application/json; charset=utf-8"
        $req.ContentLength = $bodyBytes.Length
        $req.Headers.Add("Authorization", "Bearer $($tokenVal.Trim())")

        $reqStream = $req.GetRequestStream()
        try {
            $reqStream.Write($bodyBytes, 0, $bodyBytes.Length)
        }
        finally {
            $reqStream.Dispose()
        }

        $resp = [System.Net.HttpWebResponse]$req.GetResponse()
        try {
            $statusCode = [int]$resp.StatusCode
            return ($statusCode -ge 200 -and $statusCode -lt 300)
        }
        finally {
            $resp.Close()
        }
    }
    catch {
        return $false
    }
}
