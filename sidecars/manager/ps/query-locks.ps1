#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$rawB64 = $env:CRB_PS_ARGS_B64
$argsObj = if ([string]::IsNullOrWhiteSpace($rawB64)) {
    [pscustomobject]@{ pids = @() }
} else {
    [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($rawB64)) | ConvertFrom-Json
}

$cs = @'
using System;
using System.Runtime.InteropServices;
using FILETIME = System.Runtime.InteropServices.ComTypes.FILETIME;

public static class CrbProcLiveness {
    private const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
    private const uint STILL_ACTIVE = 259;
    private const int ERROR_ACCESS_DENIED = 5;

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, int dwProcessId);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetExitCodeProcess(IntPtr hProcess, out uint lpExitCode);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool GetProcessTimes(
        IntPtr hProcess,
        out FILETIME lpCreationTime,
        out FILETIME lpExitTime,
        out FILETIME lpKernelTime,
        out FILETIME lpUserTime);

    public sealed class Info {
        public bool Alive;
        public bool Unverified;
        public string StartFileTimeUtc;
    }

    public static Info Query(int pid) {
        var res = new Info { Alive = false, Unverified = false, StartFileTimeUtc = null };
        if (pid <= 0) return res;

        IntPtr h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (h == IntPtr.Zero) {
            int err = Marshal.GetLastWin32Error();
            if (err == ERROR_ACCESS_DENIED) {
                res.Alive = true;
                res.Unverified = true;
            }
            return res;
        }

        try {
            uint exitCode = 0;
            if (!GetExitCodeProcess(h, out exitCode)) {
                int err = Marshal.GetLastWin32Error();
                if (err == ERROR_ACCESS_DENIED) {
                    res.Alive = true;
                    res.Unverified = true;
                }
                return res;
            }

            if (exitCode != STILL_ACTIVE) {
                res.Alive = false;
                return res;
            }

            res.Alive = true;
            FILETIME ct, et, kt, ut;
            if (GetProcessTimes(h, out ct, out et, out kt, out ut)) {
                ulong ft = ((ulong)(uint)ct.dwHighDateTime << 32) | (uint)ct.dwLowDateTime;
                res.StartFileTimeUtc = ft.ToString(System.Globalization.CultureInfo.InvariantCulture);
            } else {
                res.Unverified = true;
            }
            return res;
        } finally {
            CloseHandle(h);
        }
    }
}
'@

if (-not ('CrbProcLiveness' -as [type])) {
    Add-Type -TypeDefinition $cs -Language CSharp | Out-Null
}

$out = @{}
foreach ($pRaw in @($argsObj.pids)) {
    $pidVal = 0
    if ([int]::TryParse([string]$pRaw, [ref]$pidVal) -and $pidVal -gt 0) {
        $info = [CrbProcLiveness]::Query($pidVal)
        $out[[string]$pidVal] = [ordered]@{
            alive            = [bool]$info.Alive
            unverified       = [bool]$info.Unverified
            startFileTimeUtc = $info.StartFileTimeUtc
        }
    }
}

$out | ConvertTo-Json -Depth 4 -Compress
exit 0
