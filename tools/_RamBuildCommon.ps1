#Requires -Version 5.1
Set-StrictMode -Version Latest

# Thin backward-compatible facade loading tools\lib\ modules in deterministic order.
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
Remove-Variable -Name _crbLibDir, _crbMod -ErrorAction SilentlyContinue
