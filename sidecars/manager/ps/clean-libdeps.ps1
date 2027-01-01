#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

. (Join-Path $PSScriptRoot '_ps-common.ps1')

$argsObj = Get-CrbPsArgs

$toolsDir = [string](Get-AgyPropertyValue -Object $argsObj -Name 'toolsDir' -Default '')
if ([string]::IsNullOrWhiteSpace($toolsDir)) {
    [ordered]@{ ok = $true; skipped = $true } | ConvertTo-Json -Compress
    exit 0
}
$commonPs = Join-Path $toolsDir '_RamBuildCommon.ps1'
if (-not [System.IO.File]::Exists($commonPs)) {
    [ordered]@{ ok = $true; skipped = $true } | ConvertTo-Json -Compress
    exit 0
}
. $commonPs

$ramRoot = [string](Get-AgyPropertyValue -Object $argsObj -Name 'ramRoot' -Default '')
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
