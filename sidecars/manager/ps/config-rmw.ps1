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
    throw "Missing _RamBuildCommon.ps1 at '$commonPs'."
}
. $commonPs

$configPath = [string]$argsObj.configPath
$content = [string]$argsObj.content

Invoke-WithCrbMutex -MutexName 'Local\Crb-ConfigJson' -ScriptBlock {
    Write-TextFileAtomicUtf8NoBom -Path $configPath -Content $content
} | Out-Null

[ordered]@{ ok = $true } | ConvertTo-Json -Compress
exit 0
