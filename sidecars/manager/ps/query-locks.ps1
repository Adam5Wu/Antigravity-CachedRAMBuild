#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

. (Join-Path $PSScriptRoot '_ps-common.ps1')

$procLivenessPs = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\shared\ps\ProcessLiveness.ps1'))
if ((-not (Get-Command 'Get-AgyProcessLiveness' -ErrorAction SilentlyContinue)) -and [System.IO.File]::Exists($procLivenessPs)) {
    . $procLivenessPs
}

. (Join-Path $PSScriptRoot '_worker-handlers.ps1')

$argsObj = Get-CrbPsArgs -Optional
(Invoke-WorkerQueryLocks -ArgsObj $argsObj) | ConvertTo-Json -Depth 4 -Compress
exit 0
