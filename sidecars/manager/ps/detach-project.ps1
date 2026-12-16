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

$src = [string]$argsObj.sourcePath
if ([string]::IsNullOrWhiteSpace($src) -or (-not [System.IO.Directory]::Exists($src))) {
    [ordered]@{ ok = $true; skipped = $true } | ConvertTo-Json -Compress
    exit 0
}

$ram = [string]$argsObj.ramRoot
$hist = @($argsObj.historicalRamRoots | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
$dirs = @($argsObj.junctionedDirs | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })

$ctx = Get-ProjectRamContext -Path $src
Remove-ProjectBuildJunctions -ProjectRoot $src -RamDiskRoot $ram -AdditionalRamRoots $hist -CandidateRelDirs $dirs -ProjectContext $ctx | Out-Null
Remove-ProjectManualBuildReadme -ProjectRoot $src | Out-Null

[ordered]@{ ok = $true } | ConvertTo-Json -Compress
exit 0
