#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
. (Join-Path $PSScriptRoot '_ps-common.ps1')

$argsObj = Get-CrbPsArgs -Optional
$readOnlyLibDir = [string](Get-AgyPropertyValue -Object $argsObj -Name 'readOnlyLibDir' -Default '' -TrimString)
$authCatPath = [string](Get-AgyPropertyValue -Object $argsObj -Name 'authoritativeCatalogPath' -Default '' -TrimString)
$tempRelPath = [string](Get-AgyPropertyValue -Object $argsObj -Name 'tempRelPath' -Default '' -TrimString)
$activeDriveLetter = [string](Get-AgyPropertyValue -Object $argsObj -Name 'activeDriveLetter' -Default '' -TrimString)
$resolved = Resolve-CrbReadOnlyProvisionerPaths -ReadOnlyLibDir $readOnlyLibDir -AuthoritativeCatalogPath $authCatPath

$psPrimitivesPs = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\shared\ps\PsPrimitives.ps1'))
if ((-not (Get-Command 'Get-AgySha256Hex' -ErrorAction SilentlyContinue)) -and [System.IO.File]::Exists($psPrimitivesPs)) {
    . $psPrimitivesPs
}
. (Join-Path $resolved.ReadOnlyLibDir 'AimReadOnlyCommon.ps1')
. (Join-Path $resolved.ReadOnlyLibDir 'AimDiscovery.ps1')
. (Join-Path $resolved.ReadOnlyLibDir 'AimTrust.ps1')

$ErrorActionPreference = 'SilentlyContinue'
$envDisc = Get-CrbEnvironmentDiscovery -TempRelPath $tempRelPath -ActiveDriveLetter $activeDriveLetter
$aimTrust = Get-AimTrustInspection -CatalogPath $resolved.AuthoritativeCatalogPath

$ErrorActionPreference = 'Stop'
[ordered]@{
    aimToolkit = [ordered]@{
        installed      = [bool]$envDisc.aimInstalled
        version        = $envDisc.aimVersion
        phdskmntStatus = [string]$envDisc.phdskmntStatus
        rebootPending  = [bool]$envDisc.rebootPending
        trust          = $aimTrust
    }
    aimDisks               = @($envDisc.aimDisks)
    defenderAvailable      = [bool]$envDisc.defenderAvailable
    freeDriveLetters       = @($envDisc.freeDriveLetters)
    recommendedDriveLetter = [string]$envDisc.recommendedDriveLetter
    recommendedSizeGB      = [int]$envDisc.recommendedSizeGB
    maxStaticSizeGB        = [int]$envDisc.maxStaticSizeGB
    totalVisibleMemoryGB   = [double]$envDisc.totalVisibleMemoryGB
} | ConvertTo-Json -Depth 8 -Compress
exit 0
