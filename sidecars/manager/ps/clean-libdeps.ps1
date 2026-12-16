#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$rawB64 = $env:CRB_PS_ARGS_B64
if ([string]::IsNullOrWhiteSpace($rawB64)) {
    throw 'Missing CRB_PS_ARGS_B64.'
}
$argsObj = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($rawB64)) | ConvertFrom-Json

$commonPs = Join-Path ([string]$argsObj.toolsDir) '_RamBuildCommon.ps1'
if (-not [System.IO.File]::Exists($commonPs)) {
    [ordered]@{ ok = $true; skipped = $true } | ConvertTo-Json -Compress
    exit 0
}
. $commonPs

$ramRoot = [string]$argsObj.ramRoot
$buildsDir = [System.IO.Path]::Combine($ramRoot, 'builds')
if ([System.IO.Directory]::Exists($buildsDir)) {
    foreach ($d1 in @(Get-ChildItem -LiteralPath $buildsDir -Directory -ErrorAction SilentlyContinue)) {
        foreach ($d2 in @(Get-ChildItem -LiteralPath $d1.FullName -Directory -ErrorAction SilentlyContinue)) {
            Remove-DanglingPioLibDepsJunctions -RamBuildRoot $d2.FullName | Out-Null
        }
    }
}

[ordered]@{ ok = $true } | ConvertTo-Json -Compress
exit 0
