#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
. (Join-Path $PSScriptRoot '_ps-common.ps1')

$argsObj = Get-CrbPsArgs -Optional

$toolsDir = [string](Get-AgyPropertyValue -Object $argsObj -Name 'toolsDir' -Default '' -TrimString)
if ([string]::IsNullOrWhiteSpace($toolsDir)) {
    $toolsDir = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\tools'))
}

$neededMB = 0
[void][int]::TryParse([string](Get-AgyPropertyValue -Object $argsObj -Name 'neededMB' -Default 0), [ref]$neededMB)
if ($neededMB -lt 0) { $neededMB = 0 }

$corePs = Join-Path $toolsDir 'lib\CrbCore.ps1'
if ([System.IO.File]::Exists($corePs)) {
    . $corePs
}

$configPs = Join-Path $toolsDir 'lib\CrbConfig.ps1'
if ([System.IO.File]::Exists($configPs)) {
    . $configPs
}

$warmupPs = Join-Path $toolsDir 'lib\CrbVmWarmup.ps1'
. $warmupPs

$minMB = 512
try {
    if (Get-Command 'Read-CrbConfig' -ErrorAction SilentlyContinue) {
        $cfg = Read-CrbConfig
        $buildCfg = Get-AgyPropertyValue -Object $cfg -Name 'build' -Default $null
        $rawMin = Get-AgyPropertyValue -Object $buildCfg -Name 'vmWarmupMinMB' -Default $null
        $parsedMin = 0
        if ($null -ne $rawMin -and -not ($rawMin -is [bool]) -and [int]::TryParse([string]$rawMin, [ref]$parsedMin) -and $parsedMin -ge 256 -and $parsedMin -le 65536) {
            $minMB = $parsedMin
        }
    }
}
catch {}

try {
    if ($neededMB -le 0) {
        $snap0 = Get-VmMemorySnapshot
        [ordered]@{
            ok                = $true
            finalFreeCommitMB = [int64]$snap0.FreeCommitMB
            hotAddedMB        = 0
            reason            = 'NoMemoryNeeded'
        } | ConvertTo-Json -Compress
        exit 0
    }

    $res = Invoke-CrbBuildVmWarmup `
        -MinMB $minMB `
        -TargetMB $neededMB `
        -Quiet

    $finalFree = $res.FinalFreeCommitMB
    if ($null -eq $finalFree) {
        $snapAfter = Get-VmMemorySnapshot
        $finalFree = [int64]$snapAfter.FreeCommitMB
    }

    [ordered]@{
        ok                = $true
        finalFreeCommitMB = [int64]$finalFree
        hotAddedMB        = [int64]$res.HotAddedMB
        reason            = [string]$res.Reason
    } | ConvertTo-Json -Compress
}
catch {
    $fallbackFree = 0L
    try {
        $snapErr = Get-VmMemorySnapshot
        $fallbackFree = [int64]$snapErr.FreeCommitMB
    }
    catch {}

    [ordered]@{
        ok                = $false
        finalFreeCommitMB = $fallbackFree
        hotAddedMB        = 0
        reason            = [string]$_.Exception.Message
    } | ConvertTo-Json -Compress
}
exit 0
