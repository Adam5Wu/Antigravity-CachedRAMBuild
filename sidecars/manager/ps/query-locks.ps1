#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

. (Join-Path $PSScriptRoot '_ps-common.ps1')

$procLivenessPs = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\shared\ps\ProcessLiveness.ps1'))
if ((-not (Get-Command 'Get-AgyProcessLiveness' -ErrorAction SilentlyContinue)) -and [System.IO.File]::Exists($procLivenessPs)) {
    . $procLivenessPs
}

$argsObj = Get-CrbPsArgs -Optional

$out = @{}
$pidsRaw = Get-CrbPsProp -Object $argsObj -Name 'pids' -Default @()
foreach ($pRaw in @($pidsRaw)) {
    $pidVal = 0
    if ([int]::TryParse([string]$pRaw, [ref]$pidVal) -and $pidVal -gt 0) {
        $info = Get-AgyProcessLiveness -ProcessId $pidVal
        $out[[string]$pidVal] = [ordered]@{
            alive            = [bool]$info.Alive
            unverified       = [bool]$info.Unverified
            startFileTimeUtc = $info.StartFileTimeUtc
        }
    }
}

$out | ConvertTo-Json -Depth 4 -Compress
exit 0
