#Requires -Version 5.1
Set-StrictMode -Version Latest

# Thin backward-compatible facade loading shared + tools\lib\ modules in deterministic order.
$_crbSharedPsDir = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\shared\ps"))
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
    "CrbBuildEnv.ps1",
    "CrbTestEnv.ps1"
)) {
    . (Join-Path $_crbLibDir $_crbMod)
}
$script:CrbRamCommonLoaded = $true
Remove-Variable -Name _crbSharedPsDir, _crbSharedMod, _crbSharedPath, _crbLibDir, _crbMod -ErrorAction SilentlyContinue
