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
    [ordered]@{ ok = $true; skipped = $true } | ConvertTo-Json -Compress
    exit 0
}
. $commonPs

$oldRam = [string]$argsObj.oldRamRoot
$newRam = [string]$argsObj.newRamRoot
$genReadme = [bool]$argsObj.generateManualReadme
$toolsDir = [string]$argsObj.toolsDir
$warnings = New-Object System.Collections.Generic.List[string]

foreach ($ent in @($argsObj.entries)) {
    if ($null -eq $ent) { continue }
    $src = [string]$ent.sourcePath
    if ([string]::IsNullOrWhiteSpace($src) -or (-not [System.IO.Directory]::Exists($src))) { continue }
    try {
        $entryOldRam = if (-not [string]::IsNullOrWhiteSpace($oldRam)) { $oldRam } else { [string]$ent.ramRoot }
        if ([string]::IsNullOrWhiteSpace($entryOldRam)) { continue }
        $ctx = Get-ProjectRamContext -Path $src
        $known = @($ent.junctionedDirs)
        $res = Relink-ProjectJunctions -ProjectContext $ctx -OldRamRoot $entryOldRam -NewRamRoot $newRam -KnownDirs $known
        $dirs = if (@($res.RelinkedDirs).Count -gt 0) { @($res.RelinkedDirs) } else { $known }
        Upsert-CrbProjectEntry -ProjectContext $ctx -RamRoot $newRam -JunctionedDirs $dirs -Stack ([string]$ent.stack) | Out-Null
        if ($genReadme -and $ctx.IsGit -and @($dirs).Count -gt 0) {
            Write-ProjectManualBuildReadme -ProjectContext $ctx -RedirectedDirs $dirs -RamDiskRoot $newRam -RamDiskAvailable $true -PluginToolsDir $toolsDir | Out-Null
        }
    }
    catch {
        $warnings.Add("[relink-all] Warning: failed relinking '$src': $($_.Exception.Message)")
    }
}

[ordered]@{
    ok       = $true
    warnings = @($warnings.ToArray())
} | ConvertTo-Json -Depth 4 -Compress
exit 0
