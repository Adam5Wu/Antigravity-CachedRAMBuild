#Requires -Version 5.1
<#
.SYNOPSIS
    Delegates repo-wide encoding, syntax, manifest parity, and DOCS_STYLE.md checks to shared Invoke-RepoEncodingAndDocsCheck.ps1
    and verifies CRB-specific manifest contracts.
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)

. (Join-Path $PSScriptRoot "lib\TestAssertions.ps1")
Initialize-CrbTestCounters

Assert-Test "Repo-wide encoding, syntax, manifest parity, and DOCS_STYLE compliance via shared Invoke-RepoEncodingAndDocsCheck" {
    $docsGate = Join-Path $repoRoot "shared\test\Invoke-RepoEncodingAndDocsCheck.ps1"
    if (-not [System.IO.File]::Exists($docsGate)) {
        throw "Required shared helper not found: '$docsGate'."
    }
    $global:LASTEXITCODE = 0
    & $docsGate `
        -RepoRoot $repoRoot `
        -ExpectedPluginId "cached-ram-build" `
        -RequirePluginManifest `
        -RequireReadmeSkeleton
    $gateExit = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
    $global:LASTEXITCODE = 0
    if ($gateExit -ne 0) {
        throw "Invoke-RepoEncodingAndDocsCheck.ps1 failed with exit code $gateExit."
    }
}

Assert-Test "CRB-specific manifest contracts (plugin name, sidecar entrypoint, private package, provisioner protocol)" {
    $pluginJson = ([System.IO.File]::ReadAllText((Join-Path $repoRoot "plugin.json"), $strictUtf8)) | ConvertFrom-Json
    if ($pluginJson.name -ne "cached-ram-build") {
        throw "plugin.json.name expected 'cached-ram-build', got '$($pluginJson.name)'."
    }

    $sidecarJson = ([System.IO.File]::ReadAllText((Join-Path $repoRoot "sidecars\manager\sidecar.json"), $strictUtf8)) | ConvertFrom-Json
    $entrypoint = $sidecarJson.ui_config.views[0].entrypoint
    if ($entrypoint -ne "SIDECAR_UI_ENTRYPOINT_AUX_PANE") {
        throw "sidecar.json entrypoint expected 'SIDECAR_UI_ENTRYPOINT_AUX_PANE', got '$entrypoint'."
    }

    $pkgJson = ([System.IO.File]::ReadAllText((Join-Path $repoRoot "sidecars\manager\package.json"), $strictUtf8)) | ConvertFrom-Json
    if (-not $pkgJson.PSObject.Properties['private'] -or $pkgJson.private -ne $true) {
        throw "sidecars/manager/package.json.private must be true."
    }

    $pluginVer = [string]$pluginJson.version
    if ([string]::IsNullOrWhiteSpace($pluginVer)) {
        throw "plugin.json.version must be non-empty."
    }

    $metaPath = Join-Path $repoRoot "provisioner\manifest-meta.json"
    if (-not [System.IO.File]::Exists($metaPath)) {
        throw "Required manifest file not found: '$metaPath'."
    }
    $metaJson = ([System.IO.File]::ReadAllText($metaPath, $strictUtf8)) | ConvertFrom-Json
    if ($null -eq $metaJson.protocol -or [int]$metaJson.protocol -lt 1) {
        throw "provisioner/manifest-meta.json.protocol must be a positive integer."
    }
    $metaVer = [string]$metaJson.version
    if ([string]::IsNullOrWhiteSpace($metaVer)) {
        throw "provisioner/manifest-meta.json.version must be non-empty."
    }
    if ($metaVer -cne $pluginVer) {
        throw "provisioner/manifest-meta.json.version ('$metaVer') must match plugin.json.version ('$pluginVer')."
    }
    $metaTag = [string]$metaJson.releaseTag
    if ([string]::IsNullOrWhiteSpace($metaTag)) {
        throw "provisioner/manifest-meta.json.releaseTag must be non-empty."
    }
    if ($metaTag -cne "v$metaVer") {
        throw "provisioner/manifest-meta.json.releaseTag ('$metaTag') must match 'v$metaVer'."
    }
}

Invoke-RegisteredCrbTests -Salt 'EncodingAndSyntax'
Complete-CrbTestSuite -SuiteName "Encoding & Syntax"
