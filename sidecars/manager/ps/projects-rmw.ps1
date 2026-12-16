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

$projectsPath = [string]$argsObj.projectsPath
$mode = [string]$argsObj.mode

Invoke-WithCrbMutex -MutexName 'Local\Crb-ProjectsJson' -ScriptBlock {
    if ($mode -eq 'write') {
        $content = [string]$argsObj.content
        Write-TextFileAtomicUtf8NoBom -Path $projectsPath -Content $content
    }
    else {
        $store = Read-CrbProjectsUnlocked
        $changed = $false
        foreach ($k in @($argsObj.removeKeys)) {
            $ks = [string]$k
            if (-not [string]::IsNullOrWhiteSpace($ks) -and $store.projects.Contains($ks)) {
                $store.projects.Remove($ks)
                $changed = $true
            }
        }
        if ([bool]$argsObj.pruneMissingSources) {
            $toDrop = New-Object System.Collections.Generic.List[string]
            foreach ($k in @($store.projects.Keys)) {
                $v = $store.projects[$k]
                $sp = Get-CrbJsonPropertyValue $v 'sourcePath' ''
                if ([string]::IsNullOrWhiteSpace([string]$sp) -or (-not [System.IO.Directory]::Exists([string]$sp))) {
                    $toDrop.Add([string]$k)
                }
            }
            foreach ($dk in $toDrop) {
                $store.projects.Remove($dk)
                $changed = $true
            }
        }
        if ($changed -or (-not [System.IO.File]::Exists($projectsPath))) {
            $json = $store | ConvertTo-Json -Depth 10
            Write-TextFileAtomicUtf8NoBom -Path $projectsPath -Content ($json + "`n")
        }
    }
} | Out-Null

[ordered]@{ ok = $true } | ConvertTo-Json -Compress
exit 0
