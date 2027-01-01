#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

. (Join-Path $PSScriptRoot '_worker-handlers.ps1')

(Invoke-WorkerProbeProvisionerMutex) | ConvertTo-Json -Compress
exit 0
