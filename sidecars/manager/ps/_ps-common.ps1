#Requires -Version 5.1
Set-StrictMode -Version Latest
# Note: NEVER set $ErrorActionPreference in _ps-common.ps1; callers control their own policy.

$script:PsPrimitivesLibPath = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\shared\ps\PsPrimitives.ps1'))
if ((-not (Get-Command 'Get-AgyPropertyValue' -ErrorAction SilentlyContinue)) -and [System.IO.File]::Exists($script:PsPrimitivesLibPath)) {
    . $script:PsPrimitivesLibPath
}

$script:CrbCoreLibPath = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\tools\lib\CrbCore.ps1'))
if (-not [System.IO.File]::Exists($script:CrbCoreLibPath)) {
    throw "Required shared PowerShell library not found: '$($script:CrbCoreLibPath)'."
}
. $script:CrbCoreLibPath

function Get-CrbPsArgs {
    param(
        [Parameter(Mandatory = $false)]
        [switch]$Optional
    )

    $rawB64 = $env:CRB_PS_ARGS_B64
    if ([string]::IsNullOrWhiteSpace($rawB64)) {
        if ($Optional) {
            return [pscustomobject]@{}
        }
        throw 'Missing CRB_PS_ARGS_B64.'
    }

    $jsonText = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($rawB64))
    if ([string]::IsNullOrWhiteSpace($jsonText)) {
        return [pscustomobject]@{}
    }

    $parsed = $jsonText | ConvertFrom-Json
    if ($null -eq $parsed) {
        return [pscustomobject]@{}
    }
    return $parsed
}

# SYNC-INVARIANT [SYNC-CRB-RO-RESOLVER]: Mirror of CRB/sidecars/manager/{fsSafe,provisionerCatalog}.mjs. Keep both implementations in sync.
function Test-CrbNoReparseChain {
    param([string]$TargetPath)
    if ([string]::IsNullOrWhiteSpace($TargetPath)) { return $false }
    try {
        $full = [System.IO.Path]::GetFullPath($TargetPath)
        if ($full.Length -gt 3) { $full = $full.TrimEnd('\') }
        $root = [System.IO.Path]::GetPathRoot($full)
        $cur = $full
        while (-not [string]::IsNullOrEmpty($cur)) {
            if ([System.IO.Directory]::Exists($cur) -or [System.IO.File]::Exists($cur)) {
                if (([System.IO.File]::GetAttributes($cur) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    return $false
                }
            }
            if ($cur.Equals($root, [System.StringComparison]::OrdinalIgnoreCase) -or
                $cur.Equals($root.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) {
                break
            }
            $p = [System.IO.Directory]::GetParent($cur)
            if ($null -eq $p) { break }
            $cur = $p.FullName
        }
        return $true
    }
    catch {
        return $false
    }
}

function Test-CrbCatalogSchemaV1 {
    param([string]$CatalogPath)
    if ([string]::IsNullOrWhiteSpace($CatalogPath) -or (-not [System.IO.File]::Exists($CatalogPath))) { return $false }
    if (-not (Test-CrbNoReparseChain -TargetPath $CatalogPath)) { return $false }
    try {
        $raw = [System.IO.File]::ReadAllText($CatalogPath, [System.Text.Encoding]::UTF8)
        $obj = $raw | ConvertFrom-Json
        if ($null -eq $obj) { return $false }
        $sv = 0
        return [int]::TryParse([string]$obj.schemaVersion, [ref]$sv) -and ($sv -eq 1)
    }
    catch {
        return $false
    }
}

function Resolve-CrbReadOnlyProvisionerPaths {
    param(
        [Parameter(Mandatory = $false)]
        [string]$ReadOnlyLibDir = '',

        [Parameter(Mandatory = $false)]
        [string]$AuthoritativeCatalogPath = ''
    )

    $reqMods = @('AimReadOnlyCommon.ps1', 'AimDiscovery.ps1', 'AimTrust.ps1')
    $testLibDir = {
        param([string]$Dir)
        if ([string]::IsNullOrWhiteSpace($Dir) -or (-not [System.IO.Directory]::Exists($Dir))) { return $false }
        if (-not (Test-CrbNoReparseChain -TargetPath $Dir)) { return $false }
        foreach ($m in $reqMods) {
            $mp = [System.IO.Path]::Combine($Dir, $m)
            if (-not [System.IO.File]::Exists($mp)) { return $false }
            if (([System.IO.File]::GetAttributes($mp) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { return $false }
        }
        return $true
    }

    $pluginRoot = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
    $tier1Root = [System.IO.Path]::Combine([System.Environment]::GetFolderPath('ProgramFiles'), 'CachedRamBuild')
    $tier1Lib = [System.IO.Path]::Combine($tier1Root, 'lib')
    $tier1Cat = [System.IO.Path]::Combine($tier1Root, 'trusted-aim-releases.json')
    $tier2Dir = [System.IO.Path]::Combine($pluginRoot, 'tools\lib-readonly')
    $tier2Cat = [System.IO.Path]::Combine($tier2Dir, 'trusted-aim-releases.json')
    $tier3Root = [System.IO.Path]::Combine($pluginRoot, 'provisioner')
    $tier3Lib = [System.IO.Path]::Combine($tier3Root, 'lib')
    $tier3Cat = [System.IO.Path]::Combine($tier3Root, 'trusted-aim-releases.json')

    $resolvedLib = ''
    $resolvedCat = ''

    if ((-not [string]::IsNullOrWhiteSpace($ReadOnlyLibDir)) -and (& $testLibDir $ReadOnlyLibDir)) {
        $resolvedLib = [System.IO.Path]::GetFullPath($ReadOnlyLibDir)
    }
    if ((-not [string]::IsNullOrWhiteSpace($AuthoritativeCatalogPath)) -and (Test-CrbCatalogSchemaV1 -CatalogPath $AuthoritativeCatalogPath)) {
        $resolvedCat = [System.IO.Path]::GetFullPath($AuthoritativeCatalogPath)
    }

    if ([string]::IsNullOrEmpty($resolvedLib) -or [string]::IsNullOrEmpty($resolvedCat)) {
        $tier1PsPrimitives = [System.IO.Path]::Combine($tier1Lib, 'PsPrimitives.ps1')
        $tier1Ok = (& $testLibDir $tier1Lib) -and
                   [System.IO.File]::Exists($tier1PsPrimitives) -and
                   (([System.IO.File]::GetAttributes($tier1PsPrimitives) -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) -and
                   (Test-CrbCatalogSchemaV1 -CatalogPath $tier1Cat)
        if ($tier1Ok) {
            if ([string]::IsNullOrEmpty($resolvedLib)) { $resolvedLib = $tier1Lib }
            if ([string]::IsNullOrEmpty($resolvedCat)) { $resolvedCat = $tier1Cat }
        }
        else {
            $tier2Ok = (& $testLibDir $tier2Dir) -and (Test-CrbCatalogSchemaV1 -CatalogPath $tier2Cat)
            if ($tier2Ok) {
                if ([string]::IsNullOrEmpty($resolvedLib)) { $resolvedLib = $tier2Dir }
                if ([string]::IsNullOrEmpty($resolvedCat)) { $resolvedCat = $tier2Cat }
            }
            else {
                if ([string]::IsNullOrEmpty($resolvedLib) -and (& $testLibDir $tier3Lib)) { $resolvedLib = $tier3Lib }
                if ([string]::IsNullOrEmpty($resolvedCat) -and (Test-CrbCatalogSchemaV1 -CatalogPath $tier3Cat)) { $resolvedCat = $tier3Cat }
            }
        }
    }

    if ([string]::IsNullOrEmpty($resolvedLib)) {
        throw 'Unable to locate dual-mode AIM read-only modules across Tier 1/2/3.'
    }

    return [pscustomobject]@{
        ReadOnlyLibDir           = $resolvedLib
        AuthoritativeCatalogPath = $resolvedCat
    }
}
# END SYNC-INVARIANT [SYNC-CRB-RO-RESOLVER]
