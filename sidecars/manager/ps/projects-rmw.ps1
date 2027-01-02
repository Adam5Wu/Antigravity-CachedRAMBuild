#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

. (Join-Path $PSScriptRoot '_ps-common.ps1')
. ([System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\tools\lib\CrbCore.ps1')))
. (Join-Path $PSScriptRoot '_worker-handlers.ps1')

$argsObj = Get-CrbPsArgs
(Invoke-WorkerProjectsRmw -ArgsObj $argsObj) | ConvertTo-Json -Compress
exit 0
