#Requires -Version 5.1
<#
.SYNOPSIS
    Shared executable and sidecar loader resolvers for CRB PowerShell test suites.
#>

Set-StrictMode -Version Latest

$_crbTestCliResolversPath = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'shared\test\TestCliResolvers.ps1'
if (-not [System.IO.File]::Exists($_crbTestCliResolversPath)) {
    throw "Required shared TestCliResolvers helper not found: '$_crbTestCliResolversPath'."
}
. $_crbTestCliResolversPath
Remove-Variable -Name _crbTestCliResolversPath -ErrorAction SilentlyContinue

function Resolve-AnyPython {
    return (Resolve-PythonToolCommand)
}

function Resolve-SidecarLoaderUri {
    param(
        [switch]$Optional
    )
    return (Resolve-SidecarSdkLoaderUri -Optional:$Optional)
}

function Resolve-EspRemoteSerialRoot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$RepoRoot = (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    )

    $candidates = @(
        $env:ESP_REMOTE_SERIAL_ROOT,
        (Join-Path (Split-Path -Parent $RepoRoot) 'Antigravity-ESPRemoteSerial'),
        (Join-Path $env:USERPROFILE 'Documents\GitHub\Antigravity-ESPRemoteSerial'),
        (Join-Path $env:USERPROFILE '.gemini\config\plugins\serial-monitor')
    )
    foreach ($c in $candidates) {
        if ([string]::IsNullOrWhiteSpace($c)) { continue }
        if (-not [System.IO.File]::Exists((Join-Path $c 'tools\serial_monitor.py'))) { continue }
        $uiApiPath = Join-Path $c 'sidecars\monitor\uiApi.mjs'
        if ([System.IO.File]::Exists($uiApiPath)) {
            $uiApiText = [System.IO.File]::ReadAllText($uiApiPath)
            if ($uiApiText -match 'sidecarBootstrap\.mjs') {
                $bootPath = Join-Path $c 'shared\js\sidecarBootstrap.mjs'
                if (-not [System.IO.File]::Exists($bootPath)) { continue }
                if ($uiApiText -match '\breadSidecarVersion\b') {
                    $bootText = [System.IO.File]::ReadAllText($bootPath)
                    if ($bootText -notmatch '\breadSidecarVersion\b') { continue }
                }
            }
            if ($uiApiText -match 'classicUiBundle\.mjs') {
                $bundlePath = Join-Path $c 'shared\js\classicUiBundle.mjs'
                if (-not [System.IO.File]::Exists($bundlePath)) { continue }
            }
        }
        return $c
    }
    return $null
}

function Resolve-PyserialPython {
    [CmdletBinding()]
    param()

    if (-not [string]::IsNullOrWhiteSpace($env:SERIAL_MONITOR_PYTHON) -and [System.IO.File]::Exists($env:SERIAL_MONITOR_PYTHON)) {
        return $env:SERIAL_MONITOR_PYTHON
    }

    $candidates = @(
        (Join-Path $env:USERPROFILE '.platformio\penv\Scripts\python.exe'),
        (Join-Path $env:APPDATA 'uv\tools\platformio\Scripts\python.exe'),
        (Join-Path $env:USERPROFILE 'scoop\persist\uv\tools\versions\platformio\Scripts\python.exe'),
        (Join-Path $env:USERPROFILE 'scoop\persist\uv\tools\platformio\Scripts\python.exe'),
        (Join-Path $env:USERPROFILE 'pipx\venvs\platformio\Scripts\python.exe'),
        'python',
        'py'
    )
    foreach ($c in $candidates) {
        if ([string]::IsNullOrWhiteSpace($c)) { continue }
        try {
            $exePath = $c
            if ($c -notin @('python', 'py')) {
                if (-not [System.IO.File]::Exists($c)) { continue }
            }
            else {
                $cmd = Get-Command $c -ErrorAction SilentlyContinue
                if ($null -eq $cmd) { continue }
                $exePath = $cmd.Source
            }
            $prevEap = $ErrorActionPreference
            try {
                $ErrorActionPreference = 'Continue'
                & $exePath -B -c 'import serial' 2>$null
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

$script:CrbArgProbeSource = @'
using System;
public static class CSharpArgProbe {
    public static int Main(string[] args) {
        Console.WriteLine("ARGC=" + args.Length);
        for (int i = 0; i < args.Length; i++) {
            Console.WriteLine("ARG" + i + "=" + args[i]);
        }
        return 0;
    }
}
'@

function Export-CrbTestArgProbeExe {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$OutputPath
    )

    $dir = Split-Path -Parent $OutputPath
    if (-not [string]::IsNullOrWhiteSpace($dir) -and (-not [System.IO.Directory]::Exists($dir))) {
        [System.IO.Directory]::CreateDirectory($dir) | Out-Null
    }
    if (-not [System.IO.File]::Exists($OutputPath)) {
        Add-Type -TypeDefinition $script:CrbArgProbeSource -OutputAssembly $OutputPath -OutputType ConsoleApplication
    }
    return $OutputPath
}

function Resolve-CrbTestArgProbeExe {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$DestinationDir = ([System.IO.Path]::GetTempPath())
    )

    if (-not [string]::IsNullOrWhiteSpace($env:CRB_TEST_ARG_PROBE_EXE) -and [System.IO.File]::Exists($env:CRB_TEST_ARG_PROBE_EXE)) {
        return [pscustomobject]@{
            Path      = $env:CRB_TEST_ARG_PROBE_EXE
            OwnedTemp = $false
        }
    }
    $localExe = Join-Path $DestinationDir ('CSharpArgProbe_' + [Guid]::NewGuid().ToString('N').Substring(0, 8) + '.exe')
    [void](Export-CrbTestArgProbeExe -OutputPath $localExe)
    return [pscustomobject]@{
        Path      = $localExe
        OwnedTemp = $true
    }
}
