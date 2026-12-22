#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

. (Join-Path $PSScriptRoot '_ps-common.ps1')

$argsObj = Get-CrbPsArgs

# $argsObj.toolsDir is tolerated/ignored if passed by callers.
$configPath = [string](Get-CrbPsProp -Object $argsObj -Name 'configPath' -Default '')
if ([string]::IsNullOrWhiteSpace($configPath)) {
    throw 'Missing configPath.'
}

$content = [string](Get-CrbPsProp -Object $argsObj -Name 'content' -Default '')

Invoke-WithCrbMutex -MutexName 'Local\Crb-ConfigJson' -ScriptBlock {
    Write-TextFileAtomicUtf8NoBom -Path $configPath -Content $content
} | Out-Null

[ordered]@{ ok = $true } | ConvertTo-Json -Compress
exit 0
