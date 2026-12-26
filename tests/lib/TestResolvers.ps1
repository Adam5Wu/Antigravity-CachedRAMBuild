#Requires -Version 5.1
<#
.SYNOPSIS
    Shared executable and sidecar loader resolvers for CRB PowerShell test suites.
#>

Set-StrictMode -Version Latest

function Resolve-AnyPython {
    $candidates = @(
        $env:SERIAL_MONITOR_PYTHON,
        (Join-Path $env:USERPROFILE ".platformio\penv\Scripts\python.exe"),
        (Join-Path $env:APPDATA "uv\tools\platformio\Scripts\python.exe"),
        (Join-Path $env:USERPROFILE "scoop\persist\uv\tools\versions\platformio\Scripts\python.exe"),
        (Join-Path $env:USERPROFILE "scoop\persist\uv\tools\platformio\Scripts\python.exe"),
        (Join-Path $env:USERPROFILE "pipx\venvs\platformio\Scripts\python.exe")
    )
    foreach ($c in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($c) -and [System.IO.File]::Exists($c)) {
            return $c
        }
    }
    $uvPyRoot = Join-Path $env:USERPROFILE "scoop\persist\uv\python\versions"
    if ([System.IO.Directory]::Exists($uvPyRoot)) {
        $pyExe = Get-ChildItem -LiteralPath $uvPyRoot -Filter "python.exe" -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $pyExe) {
            return $pyExe.FullName
        }
    }
    foreach ($cmdName in @("python", "py")) {
        $cmd = Get-Command $cmdName -ErrorAction SilentlyContinue
        if ($null -ne $cmd -and (-not [string]::IsNullOrWhiteSpace($cmd.Source)) -and [System.IO.File]::Exists($cmd.Source)) {
            return $cmd.Source
        }
    }
    throw "No Python executable found."
}

function Resolve-AgyNodeCommand {
    param(
        [switch]$Optional
    )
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
    foreach ($nodeCmdName in @("node.exe", "node")) {
        $nodeCmd = Get-Command $nodeCmdName -ErrorAction SilentlyContinue
        if ($null -ne $nodeCmd -and (-not [string]::IsNullOrWhiteSpace($nodeCmd.Source)) -and [System.IO.File]::Exists($nodeCmd.Source)) {
            return $nodeCmd.Source
        }
    }
    if ($Optional) {
        return $null
    }
    throw "Neither agy-node.cmd nor node was found on PATH or at '$fallback' (set AGY_NODE_PATH to override)."
}

function Resolve-SidecarLoaderUri {
    param(
        [switch]$Optional
    )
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
    if ($Optional) {
        return $null
    }
    throw "sidecar_sdk register_loader.js was not found (checked SIDECAR_SDK_LOADER, ANTIGRAVITY_APP_DATA_DIR, and standard user path)."
}
