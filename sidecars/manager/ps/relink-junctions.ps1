#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

. (Join-Path $PSScriptRoot '_ps-common.ps1')

$argsObj = Get-CrbPsArgs

$toolsDir = [string](Get-CrbPsProp -Object $argsObj -Name 'toolsDir' -Default '')
if ([string]::IsNullOrWhiteSpace($toolsDir)) {
    [ordered]@{ ok = $true; skipped = $true } | ConvertTo-Json -Compress
    exit 0
}
$commonPs = Join-Path $toolsDir '_RamBuildCommon.ps1'
if (-not [System.IO.File]::Exists($commonPs)) {
    [ordered]@{ ok = $true; skipped = $true } | ConvertTo-Json -Compress
    exit 0
}
. $commonPs

$oldRam = [string](Get-CrbPsProp -Object $argsObj -Name 'oldRamRoot' -Default '')
$newRam = [string](Get-CrbPsProp -Object $argsObj -Name 'newRamRoot' -Default '')
$genReadme = [bool](Get-CrbPsProp -Object $argsObj -Name 'generateManualReadme' -Default $false)
$warnings = New-Object System.Collections.Generic.List[string]

$entriesRaw = Get-CrbPsProp -Object $argsObj -Name 'entries' -Default @()
foreach ($ent in @($entriesRaw)) {
    if ($null -eq $ent) { continue }
    $src = [string](Get-CrbPsProp -Object $ent -Name 'sourcePath' -Default '')
    if ([string]::IsNullOrWhiteSpace($src) -or (-not [System.IO.Directory]::Exists($src))) { continue }
    try {
        $entryOldRam = if (-not [string]::IsNullOrWhiteSpace($oldRam)) { $oldRam } else { [string](Get-CrbPsProp -Object $ent -Name 'ramRoot' -Default '') }
        if ([string]::IsNullOrWhiteSpace($entryOldRam)) { continue }
        $ctx = Get-ProjectRamContext -Path $src
        $known = @(Get-CrbPsProp -Object $ent -Name 'junctionedDirs' -Default @())
        $res = Reset-ProjectJunctions -ProjectContext $ctx -OldRamRoot $entryOldRam -NewRamRoot $newRam -KnownDirs $known
        $dirs = @($res.RelinkedDirs)
        $stackVal = [string](Get-CrbPsProp -Object $ent -Name 'stack' -Default '')
        Set-CrbProjectEntry -ProjectContext $ctx -RamRoot $newRam -JunctionedDirs $dirs -Stack $stackVal | Out-Null
        if ($genReadme -and $ctx.IsGit -and @($dirs).Count -gt 0) {
            Write-ProjectManualBuildReadme -ProjectContext $ctx -RedirectedDirs $dirs -RamDiskRoot $newRam -RamDiskAvailable $true -PluginToolsDir $toolsDir | Out-Null
        }
        else {
            Remove-ProjectManualBuildReadme -ProjectRoot $ctx.ProjectRoot | Out-Null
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
