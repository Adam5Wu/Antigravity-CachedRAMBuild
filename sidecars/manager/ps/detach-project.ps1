#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$rawB64 = $env:CRB_PS_ARGS_B64
if ([string]::IsNullOrWhiteSpace($rawB64)) {
    throw 'Missing CRB_PS_ARGS_B64.'
}
$argsObj = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($rawB64)) | ConvertFrom-Json

$toolsDirProp = $argsObj.PSObject.Properties['toolsDir']
$toolsDir = if ($null -ne $toolsDirProp -and $null -ne $toolsDirProp.Value) { [string]$toolsDirProp.Value } else { '' }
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

$defaultRamProp = $argsObj.PSObject.Properties['ramRoot']
$defaultRam = if ($null -ne $defaultRamProp -and $null -ne $defaultRamProp.Value) { [string]$defaultRamProp.Value } else { '' }

$entriesProp = $argsObj.PSObject.Properties['entries']
$hasEntries = ($null -ne $entriesProp) -and ($null -ne $entriesProp.Value)
if ($hasEntries) {
    $entries = @($entriesProp.Value)
}
else {
    $srcProp = $argsObj.PSObject.Properties['sourcePath']
    $singleSrc = if ($null -ne $srcProp -and $null -ne $srcProp.Value) { [string]$srcProp.Value } else { '' }
    if ([string]::IsNullOrWhiteSpace($singleSrc) -or (-not [System.IO.Directory]::Exists($singleSrc))) {
        [ordered]@{ ok = $true; skipped = $true; warnings = @() } | ConvertTo-Json -Depth 4 -Compress
        exit 0
    }
    $entries = @($argsObj)
}

$warnings = New-Object System.Collections.Generic.List[string]

foreach ($ent in $entries) {
    if ($null -eq $ent) { continue }
    $srcProp = $ent.PSObject.Properties['sourcePath']
    $src = if ($null -ne $srcProp -and $null -ne $srcProp.Value) { [string]$srcProp.Value } else { '' }
    if ([string]::IsNullOrWhiteSpace($src) -or (-not [System.IO.Directory]::Exists($src))) { continue }

    try {
        $ramProp = $ent.PSObject.Properties['ramRoot']
        $ram = if ($null -ne $ramProp -and $null -ne $ramProp.Value) { [string]$ramProp.Value } else { $defaultRam }
        if ([string]::IsNullOrWhiteSpace($ram)) { $ram = $defaultRam }

        $histProp = $ent.PSObject.Properties['historicalRamRoots']
        $histRaw = if ($null -ne $histProp -and $null -ne $histProp.Value) { @($histProp.Value) } else { @() }
        $hist = [string[]]@($histRaw | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })

        $dirsProp = $ent.PSObject.Properties['junctionedDirs']
        $dirsRaw = if ($null -ne $dirsProp -and $null -ne $dirsProp.Value) { @($dirsProp.Value) } else { @() }
        $dirs = [string[]]@($dirsRaw | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })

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
