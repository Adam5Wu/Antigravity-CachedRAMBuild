#Requires -Version 5.1
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [string]$CabPath = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
. (Join-Path $PSScriptRoot '_ps-common.ps1')

$argsObj = Get-CrbPsArgs -Optional
if ([string]::IsNullOrWhiteSpace($CabPath)) {
    $CabPath = [string](Get-AgyPropertyValue -Object $argsObj -Name 'cabPath' -Default '')
}
$readOnlyLibDir = [string](Get-AgyPropertyValue -Object $argsObj -Name 'readOnlyLibDir' -Default '' -TrimString)
$resolved = Resolve-CrbReadOnlyProvisionerPaths -ReadOnlyLibDir $readOnlyLibDir

$psPrimitivesPs = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\shared\ps\PsPrimitives.ps1'))
if ((-not (Get-Command 'Get-AgySha256Hex' -ErrorAction SilentlyContinue)) -and [System.IO.File]::Exists($psPrimitivesPs)) {
    . $psPrimitivesPs
}
. (Join-Path $resolved.ReadOnlyLibDir 'AimReadOnlyCommon.ps1')
. (Join-Path $resolved.ReadOnlyLibDir 'AimTrust.ps1')

$null = Invoke-InspectAimCab -CabPath $CabPath -AsJson
exit 0
