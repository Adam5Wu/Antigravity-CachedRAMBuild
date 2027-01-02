#Requires -Version 5.1
Set-StrictMode -Version Latest

# Thin backward-compatible facade loading shared + tools\lib\ modules in deterministic order.
$_crbSharedPsDir = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\shared\ps"))
$_crbPsPrimitivesPath = Join-Path $_crbSharedPsDir "PsPrimitives.ps1"
if (((-not (Get-Command 'Get-AgyPropertyValue' -ErrorAction SilentlyContinue)) -or (-not (Get-Command 'Get-AgyTestSanitizedUserKey' -ErrorAction SilentlyContinue))) -and [System.IO.File]::Exists($_crbPsPrimitivesPath)) {
    . $_crbPsPrimitivesPath
}
foreach ($_crbSharedMod in @(
    "FileAtomic.ps1",
    "ProcessLiveness.ps1",
    "VmMemoryWarmup.ps1",
    "TestRamScratch.ps1"
)) {
    $_crbSharedPath = Join-Path $_crbSharedPsDir $_crbSharedMod
    if ([System.IO.File]::Exists($_crbSharedPath)) {
        . $_crbSharedPath
    }
}

$_crbLibDir = Join-Path $PSScriptRoot "lib"
foreach ($_crbMod in @(
    "CrbCore.ps1",
    "CrbConfig.ps1",
    "CrbProjectKey.ps1",
    "CrbJunctions.ps1",
    "CrbLocks.ps1",
    "CrbCcache.ps1",
    "CrbBuildEnv.ps1"
)) {
    . (Join-Path $_crbLibDir $_crbMod)
}
$script:CrbRamCommonLoaded = $true
Remove-Variable -Name _crbSharedPsDir, _crbPsPrimitivesPath, _crbSharedMod, _crbSharedPath, _crbLibDir, _crbMod -ErrorAction SilentlyContinue
