#Requires -Version 5.1
Set-StrictMode -Version Latest

# Thin backward-compatible facade loading _RamBuildCommon + build-env modules in deterministic order.
if ((-not (Test-Path -LiteralPath "Variable:\script:CrbRamCommonLoaded")) -or
    (-not (Test-Path -LiteralPath "Function:\Get-CrbJsonPropertyValue"))) {
    . (Join-Path $PSScriptRoot "_RamBuildCommon.ps1")
}

$_crbLibDir = Join-Path $PSScriptRoot "lib"
foreach ($_crbMod in @(
    "CrbCcache.ps1",
    "CrbPioDeps.ps1",
    "CrbVmWarmup.ps1",
    "CrbBuildEnv.ps1"
)) {
    . (Join-Path $_crbLibDir $_crbMod)
}
Remove-Variable -Name _crbLibDir, _crbMod -ErrorAction SilentlyContinue
