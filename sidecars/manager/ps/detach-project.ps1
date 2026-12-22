#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

. (Join-Path $PSScriptRoot '_ps-common.ps1')

$argsObj = Get-CrbPsArgs

$toolsDir = [string](Get-CrbPsProp -Object $argsObj -Name 'toolsDir' -Default '')
if ([string]::IsNullOrWhiteSpace($toolsDir)) {
    [ordered]@{ ok = $true; skipped = $true; warnings = @() } | ConvertTo-Json -Depth 4 -Compress
    exit 0
}

$commonPs = Join-Path $toolsDir '_RamBuildCommon.ps1'
if (-not [System.IO.File]::Exists($commonPs)) {
    [ordered]@{ ok = $true; skipped = $true; warnings = @() } | ConvertTo-Json -Depth 4 -Compress
    exit 0
}
. $commonPs

$defaultRam = [string](Get-CrbPsProp -Object $argsObj -Name 'ramRoot' -Default '')

$rawEntries = Get-CrbPsProp -Object $argsObj -Name 'entries' -Default $null
if ($null -ne $rawEntries) {
    $entries = @($rawEntries)
}
else {
    $singleSrc = [string](Get-CrbPsProp -Object $argsObj -Name 'sourcePath' -Default '')
    if ([string]::IsNullOrWhiteSpace($singleSrc) -or (-not [System.IO.Directory]::Exists($singleSrc))) {
        [ordered]@{ ok = $true; skipped = $true; warnings = @() } | ConvertTo-Json -Depth 4 -Compress
        exit 0
    }
    $entries = @($argsObj)
}

$warnings = New-Object System.Collections.Generic.List[string]

foreach ($ent in $entries) {
    if ($null -eq $ent) { continue }
    $src = [string](Get-CrbPsProp -Object $ent -Name 'sourcePath' -Default '')
    if ([string]::IsNullOrWhiteSpace($src) -or (-not [System.IO.Directory]::Exists($src))) { continue }

    try {
        $ram = [string](Get-CrbPsProp -Object $ent -Name 'ramRoot' -Default $defaultRam)
        if ([string]::IsNullOrWhiteSpace($ram)) { $ram = $defaultRam }

        $histRaw = Get-CrbPsProp -Object $ent -Name 'historicalRamRoots' -Default @()
        $hist = [string[]]@(@($histRaw) | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })

        $dirsRaw = Get-CrbPsProp -Object $ent -Name 'junctionedDirs' -Default @()
        $dirs = [string[]]@(@($dirsRaw) | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })

        $ctx = Get-ProjectRamContext -Path $src
        Remove-ProjectBuildJunctions -ProjectRoot $src -RamDiskRoot $ram -AdditionalRamRoots $hist -CandidateRelDirs $dirs -ProjectContext $ctx | Out-Null
        Remove-ProjectManualBuildReadme -ProjectRoot $src | Out-Null
    }
    catch {
        $warnings.Add("[detach-project] Warning: failed detaching '$src': $($_.Exception.Message)")
    }
}

[ordered]@{
    ok       = $true
    warnings = @($warnings.ToArray())
} | ConvertTo-Json -Depth 4 -Compress
exit 0
