#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)

$rawB64 = $env:CRB_PS_ARGS_B64
$argsObj = if ([string]::IsNullOrWhiteSpace($rawB64)) {
    [pscustomobject]@{}
} else {
    [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($rawB64)) | ConvertFrom-Json
}

$toolsDir = ''
if ($null -ne $argsObj) {
    $tdProp = $argsObj.PSObject.Properties['toolsDir']
    if ($null -ne $tdProp -and $null -ne $tdProp.Value -and -not [string]::IsNullOrWhiteSpace([string]$tdProp.Value)) {
        $toolsDir = [string]$tdProp.Value
    }
}
if ([string]::IsNullOrWhiteSpace($toolsDir)) {
    $toolsDir = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\tools'))
}

$neededMB = 0
if ($null -ne $argsObj) {
    $nmProp = $argsObj.PSObject.Properties['neededMB']
    if ($null -ne $nmProp -and $null -ne $nmProp.Value) {
        [void][int]::TryParse([string]$nmProp.Value, [ref]$neededMB)
    }
}
if ($neededMB -lt 0) { $neededMB = 0 }

$corePs = Join-Path $toolsDir 'lib\CrbCore.ps1'
$warmupPs = Join-Path $toolsDir 'lib\CrbVmWarmup.ps1'
. $corePs
. $warmupPs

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

    $res = Invoke-VmMemoryWarmup `
        -TriggerMB $neededMB `
        -TargetMB $neededMB `
        -CriticalFloorMB 512 `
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
