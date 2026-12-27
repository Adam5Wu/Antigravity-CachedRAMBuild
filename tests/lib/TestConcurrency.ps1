#Requires -Version 5.1
<#
.SYNOPSIS
    Shared cross-process concurrency, drive-letter probing, and subst helpers for CRB tests.
#>

Set-StrictMode -Version Latest

if (-not ('CrbTestDosDevice' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class CrbTestDosDevice {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern uint QueryDosDeviceW(string lpDeviceName, char[] lpTargetPath, uint ucchMax);
}
'@
}

function Invoke-WithTestFileLock {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [Parameter(Mandatory = $true)]
        [scriptblock]$ScriptBlock,
        [int]$TimeoutMs = 30000,
        [int]$StaleMs = 60000
    )

    $lockDir = if (-not [string]::IsNullOrWhiteSpace($env:AGY_TEST_FIXED_TEMP_DIR)) {
        $env:AGY_TEST_FIXED_TEMP_DIR.Trim()
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:CRB_TEST_FIXED_TEMP_DIR)) {
        $env:CRB_TEST_FIXED_TEMP_DIR.Trim()
    }
    else {
        [System.IO.Path]::GetTempPath()
    }
    if (-not [System.IO.Directory]::Exists($lockDir)) {
        [void][System.IO.Directory]::CreateDirectory($lockDir)
    }
    $lockPath = Join-Path $lockDir "$Name.lock"
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $acquired = $false
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

    while ($true) {
        try {
            $fs = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            try {
                $payload = "$PID`:$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())"
                $bytes = $utf8NoBom.GetBytes($payload)
                $fs.Write($bytes, 0, $bytes.Length)
                $fs.Flush()
            }
            finally {
                $fs.Dispose()
            }
            $acquired = $true
            break
        }
        catch [System.IO.IOException] {
            $reclaimed = $false
            try {
                $fi = [System.IO.FileInfo]::new($lockPath)
                $fi.Refresh()
                if ($fi.Exists -and $fi.LastWriteTimeUtc.Year -ge 2000) {
                    $ageMs = ([DateTime]::UtcNow - $fi.LastWriteTimeUtc).TotalMilliseconds
                    if ($ageMs -gt $StaleMs) {
                        try {
                            [System.IO.File]::Delete($lockPath)
                            $reclaimed = $true
                        }
                        catch {}
                    }
                }
            }
            catch {}

            if ($reclaimed) {
                continue
            }
            if ($sw.ElapsedMilliseconds -ge $TimeoutMs) {
                break
            }
            Start-Sleep -Milliseconds 25
        }
    }

    if (-not $acquired) {
        throw "Timed out after ${TimeoutMs}ms waiting for test file lock '$Name' ($lockPath)."
    }

    try {
        & $ScriptBlock
    }
    finally {
        try {
            if ([System.IO.File]::Exists($lockPath)) {
                [System.IO.File]::Delete($lockPath)
            }
        }
        catch {}
    }
}

function Get-FreeTestDriveLetters {
    [CmdletBinding()]
    param(
        [int]$Count = 1,
        [string[]]$ExcludeLetters = @(),
        [switch]$All
    )

    $used = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
        if ($d.Name -match '^([A-Za-z]):') {
            [void]$used.Add($Matches[1].ToUpperInvariant())
        }
    }
    try {
        if (Test-Path -LiteralPath "HKCU:\Network") {
            foreach ($nk in Get-ChildItem -LiteralPath "HKCU:\Network" -ErrorAction SilentlyContinue) {
                if ($nk.PSChildName -match '^[A-Za-z]$') {
                    [void]$used.Add($nk.PSChildName.ToUpperInvariant())
                }
            }
        }
    }
    catch {}
    try {
        $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
        $aimKey = $baseKey.OpenSubKey("SOFTWARE\AIM-tk", $false)
        if ($null -ne $aimKey) {
            foreach ($vn in @($aimKey.GetValueNames())) {
                if ($vn -match '^([A-Za-z])_(?:WantedDrive|DriveSize)$') {
                    [void]$used.Add($Matches[1].ToUpperInvariant())
                }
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

    $excl = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    if ($null -ne $ExcludeLetters) {
        foreach ($item in $ExcludeLetters) {
            if (-not [string]::IsNullOrWhiteSpace($item)) {
                if ($item -match '^\s*([A-Za-z])(?::\\?)?\s*$') {
                    [void]$excl.Add($Matches[1].ToUpperInvariant())
                }
            }
        }
    }

    $candidates = New-Object System.Collections.Generic.List[string]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    $poolRaw = $env:CRB_TEST_DRIVE_POOL
    if (-not [string]::IsNullOrWhiteSpace($poolRaw)) {
        foreach ($m in [regex]::Matches($poolRaw.ToUpperInvariant(), '[A-Z]')) {
            if ($seen.Add($m.Value)) {
                $candidates.Add($m.Value)
            }
        }
    }

    foreach ($ltr in @('Q','P','O','N','M','Z','Y','X','W','V','U','T','S','R')) {
        if ($seen.Add($ltr)) {
            $candidates.Add($ltr)
        }
    }

    $buf = New-Object char[] 512
    $picked = New-Object System.Collections.Generic.List[string]
    foreach ($ltr in $candidates) {
        if ($used.Contains($ltr) -or $excl.Contains($ltr)) {
            continue
        }
        $dosLen = [CrbTestDosDevice]::QueryDosDeviceW("${ltr}:", $buf, [uint32]$buf.Length)
        if ($dosLen -ne 0) {
            continue
        }
        $picked.Add($ltr)
        if (-not $All -and $picked.Count -ge $Count) {
            break
        }
    }

    if ($All) {
        if ($picked.Count -eq 0) {
            throw "Could not find any free drive letters."
        }
    }
    else {
        if ($picked.Count -lt $Count) {
            throw "Could not find $Count free drive letter(s) (found $($picked.Count))."
        }
    }

    return $picked.ToArray()
}

function New-TestSubstDrive {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$BackingPath,
        [string[]]$ExcludeLetters = @()
    )

    return Invoke-WithTestFileLock -Name 'crb_test_subst_alloc' -ScriptBlock {
        $candidates = @(Get-FreeTestDriveLetters -All -ExcludeLetters $ExcludeLetters)
        foreach ($cand in $candidates) {
            & subst "${cand}:" $BackingPath 2>$null | Out-Null
            $ec = $LASTEXITCODE
            $global:LASTEXITCODE = 0
            if ($ec -eq 0) {
                return [string]$cand
            }
        }
        throw "Failed to map subst drive for '$BackingPath' across candidates: $($candidates -join ', ')."
    }
}

function Remove-TestSubstDrive {
    [CmdletBinding()]
    param(
        [AllowEmptyString()]
        [AllowNull()]
        [string]$DriveLetter
    )

    if ([string]::IsNullOrWhiteSpace($DriveLetter)) {
        return
    }
    if ($DriveLetter -match '^\s*([A-Za-z])(?::\\?)?\s*$') {
        $ltr = $Matches[1].ToUpperInvariant()
        & subst "${ltr}:" /d 2>$null | Out-Null
        $global:LASTEXITCODE = 0
    }
}

function Invoke-WithProvisionerMutexTestLock {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [scriptblock]$ScriptBlock,
        [int]$TimeoutMs = 60000,
        [int]$StaleMs = 90000
    )

    return Invoke-WithTestFileLock -Name 'crb_test_prov_mutex' -TimeoutMs $TimeoutMs -StaleMs $StaleMs -ScriptBlock $ScriptBlock
}
