#Requires -Version 5.1
<#
.SYNOPSIS
    Installs or updates cached-ram-build in Antigravity's global plugins directory.

.DESCRIPTION
    By default, copies a complete, self-contained plugin bundle (manifest, README,
    LICENSE, CHANGELOG, docs, assets, tools, shared runtime helpers, skill, and
    sidecar manager/UI) into `$HOME\.gemini\config\plugins\cached-ram-build`, prunes
    stale bundle files, and writes `sidecars\manager\sidecar.json` (UTF-8 without BOM)
    with `CACHED_RAM_BUILD_SYNCED_AT`.

    Pass `-LinkSource` during active development in a worktree to point `sidecar.json`
    directly at this checkout's `sidecars/manager/main.mjs`, prune stale copied sidecar
    files, and create NTFS directory junctions for `tools/` and `shared/` so edits
    take effect immediately.
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory = $false)]
    [string]$PluginRoot = (Join-Path $HOME '.gemini\config\plugins\cached-ram-build'),

    [Parameter(Mandatory = $false)]
    [switch]$LinkSource,

    [Parameter(Mandatory = $false)]
    [switch]$TestOnlyTrustSource,

    [Parameter(Mandatory = $false)]
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$srcRoot = (Resolve-Path -LiteralPath (Split-Path -Parent $MyInvocation.MyCommand.Path)).Path
$regDir = [System.IO.Path]::GetFullPath($PSCmdlet.GetUnresolvedProviderPathFromPSPath($PluginRoot))
$sameLocation = $srcRoot.TrimEnd('\', '/').Equals($regDir.TrimEnd('\', '/'), [System.StringComparison]::OrdinalIgnoreCase)

if ($TestOnlyTrustSource) {
    if (-not $LinkSource) {
        throw '-TestOnlyTrustSource requires -LinkSource.'
    }
    if ($sameLocation) {
        throw "-TestOnlyTrustSource cannot be used when PluginRoot '$regDir' is the same location as the source repository '$srcRoot'."
    }
}

$mirrorHelperPath = Join-Path $srcRoot 'shared\ps\Mirror-PluginFiles.ps1'
if (-not [System.IO.File]::Exists($mirrorHelperPath)) {
    throw "Required shared helper not found: $mirrorHelperPath (run 'git submodule update --init' or unpack a release archive with shared/)."
}
. $mirrorHelperPath

if (-not $sameLocation) {
    $requiredSourceRelPaths = New-Object 'System.Collections.Generic.List[string]'
    foreach ($reqTop in @(
        'skills\cached-ram-build\SKILL.md',
        'tools\_RamBuildCommon.ps1',
        'tools\_BuildEnvCommon.ps1',
        'tools\Invoke-CachedBuild.ps1',
        'tools\Invoke-CachedTest.ps1',
        'tools\Enter-BuildEnv.ps1',
        'tools\Manage-BuildRamDisk.ps1',
        'tools\pio_build_cache.py',
        'tools\lib\CrbCore.ps1',
        'tools\lib\CrbPioDeps.ps1',
        'provisioner\trusted-aim-releases.json',
        'provisioner\lib\AimReadOnlyCommon.ps1',
        'provisioner\lib\AimDiscovery.ps1',
        'provisioner\lib\AimTrust.ps1'
    )) {
        $requiredSourceRelPaths.Add($reqTop) | Out-Null
    }
    if ($TestOnlyTrustSource) {
        $requiredSourceRelPaths.Add('provisioner\Elevated-AimProvisioner.ps1') | Out-Null
        $requiredSourceRelPaths.Add('provisioner\manifest-meta.json') | Out-Null
        foreach ($provPrivLib in @('AimCommon.ps1', 'AimInstaller.ps1', 'AimVolume.ps1', 'AimSelfUpdate.ps1')) {
            $requiredSourceRelPaths.Add("provisioner\lib\$provPrivLib") | Out-Null
        }
    }
    if (-not $LinkSource) {
        foreach ($f in @(
            'package.json', 'main.mjs', 'provisionerCatalog.mjs', 'psWorker.mjs',
            'config.mjs', 'elevatedClient.mjs', 'fsSafe.mjs', 'installer.mjs', 'ipc.mjs', 'locks.mjs', 'scanner.mjs', 'uiApi.mjs',
            'actions\adopt.mjs', 'actions\cleanup.mjs', 'actions\helpers.mjs', 'actions\index.mjs',
            'actions\install.mjs', 'actions\settings.mjs', 'actions\trustPreflight.mjs', 'actions\uninstall.mjs',
            'ps\sidecar-worker.ps1', 'ps\_worker-handlers.ps1',
            'index.html', 'styles.css', 'app.js',
            'ui\state.js', 'ui\dock.js', 'ui\modals.js', 'ui\settings.js', 'ui\render.js', 'ui\events.js'
        )) {
            $requiredSourceRelPaths.Add("sidecars\manager\$f") | Out-Null
        }
    }
    foreach ($rel in $requiredSourceRelPaths) {
        $fullSrc = Join-Path $srcRoot $rel
        if (-not [System.IO.File]::Exists($fullSrc)) {
            throw "Required plugin source file not found: $fullSrc"
        }
    }
}

$normSrcRoot = $srcRoot -replace '\\', '/'
$extraSidecarArgs = @()
$sidecarSetEnv = @{}
$sidecarRemoveEnvKeys = @()
if ($LinkSource) {
    $sidecarSetEnv = @{
        CACHED_RAM_BUILD_TOOLS_DIR = "$normSrcRoot/tools"
    }
    if ($TestOnlyTrustSource) {
        $localAppData = if (-not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
            $env:LOCALAPPDATA
        }
        else {
            [System.Environment]::GetFolderPath([System.Environment+SpecialFolder]::LocalApplicationData)
        }
        if ([string]::IsNullOrWhiteSpace($localAppData)) {
            throw 'Cannot resolve LOCALAPPDATA directory for -TestOnlyTrustSource.'
        }
        $testTrustSourceDir = Join-Path $srcRoot 'provisioner'
        $testInstallDir = Join-Path $localAppData 'CachedRamBuild-Test'
        $extraSidecarArgs = @('--test-trust-source-dir', $testTrustSourceDir, '--test-provisioner-install-dir', $testInstallDir)
    }
}
else {
    $sidecarRemoveEnvKeys = @('CACHED_RAM_BUILD_TOOLS_DIR')
}

$pruneDestRelPaths = if ($TestOnlyTrustSource) {
    @('provisioner')
}
else {
    @('provisioner', 'sidecars\manager\test-trust-source.json')
}

$afterSync = {
    param($ctx)
    if (-not $ctx.LinkSource) {
        $destLibReadOnlyDir = Join-Path $ctx.PluginRoot 'tools\lib-readonly'
        if (Test-Path -LiteralPath $destLibReadOnlyDir) {
            $roItem = Get-Item -LiteralPath $destLibReadOnlyDir -Force
            if ((($roItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) -or (-not $roItem.PSIsContainer)) {
                Remove-DirectoryReparseSafe -Path $destLibReadOnlyDir
            }
        }
        if (-not (Test-Path -LiteralPath $destLibReadOnlyDir -PathType Container)) {
            [void][System.IO.Directory]::CreateDirectory($destLibReadOnlyDir)
        }
        $srcProvDir = Join-Path $ctx.SourceRoot 'provisioner'
        $readOnlyMap = [ordered]@{
            'AimReadOnlyCommon.ps1'     = Join-Path $srcProvDir 'lib\AimReadOnlyCommon.ps1'
            'AimDiscovery.ps1'          = Join-Path $srcProvDir 'lib\AimDiscovery.ps1'
            'AimTrust.ps1'              = Join-Path $srcProvDir 'lib\AimTrust.ps1'
            'trusted-aim-releases.json' = Join-Path $srcProvDir 'trusted-aim-releases.json'
        }
        $expectedReadOnly = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($roEntry in $readOnlyMap.GetEnumerator()) {
            $destRoFile = Join-Path $destLibReadOnlyDir $roEntry.Key
            [System.IO.File]::Copy($roEntry.Value, $destRoFile, $true)
            [void]$expectedReadOnly.Add($roEntry.Key)
        }
        $null = Remove-StaleMirrorEntries -DestDir $destLibReadOnlyDir -ExpectedRelPaths $expectedReadOnly
    }
}

$commonRequiredRelPaths = @(
    'plugin.json',
    'LICENSE',
    'assets\logo.svg',
    'skills\cached-ram-build\SKILL.md',
    'tools\Invoke-CachedBuild.ps1',
    'tools\Invoke-CachedTest.ps1',
    'tools\lib\CrbCore.ps1',
    'shared\ps\SafeDelete.ps1',
    'shared\ps\FileAtomic.ps1',
    'shared\ps\ProcessLiveness.ps1',
    'shared\ps\VmMemoryWarmup.ps1',
    'shared\ps\TestRamScratch.ps1',
    'shared\ps\PsPrimitives.ps1',
    'shared\js\sidecarBootstrap.mjs',
    'shared\js\dataDir.mjs',
    'shared\js\elevatedClient.mjs',
    'shared\js\fsAtomic.mjs',
    'shared\js\fsSafeDelete.mjs',
    'shared\js\classicUiBundle.mjs',
    'shared\ui\sidecarClient.js',
    'shared\ui\themeTokens.css',
    'shared\ui\themeSync.js',
    'shared\ui\twoClickArm.js',
    'shared\ui\toast.js',
    'shared\ui\components.css',
    'sidecars\manager\sidecar.json'
)

Invoke-AgyPluginRegistration `
    -SourceRoot $srcRoot `
    -PluginRoot $regDir `
    -PluginId 'cached-ram-build' `
    -SidecarManifestRelPath 'sidecars\manager\sidecar.json' `
    -SidecarEntryRelPath 'sidecars\manager\main.mjs' `
    -MirrorDirs @('skills\cached-ram-build') `
    -HasToolsDir $true `
    -LinkToolsDir $true `
    -LinkSharedDir $true `
    -ExtraSharedJs @('elevatedClient.mjs', 'fsSafeDelete.mjs') `
    -ExtraSharedPs @('SafeDelete.ps1', 'FileAtomic.ps1', 'ProcessLiveness.ps1', 'VmMemoryWarmup.ps1', 'TestRamScratch.ps1', 'PsPrimitives.ps1') `
    -IncludeSharedLicense `
    -PreserveSidecarPatterns @('runtime.json', '*.log') `
    -PruneDestRelPaths $pruneDestRelPaths `
    -ExtraSidecarArgs $extraSidecarArgs `
    -SetEnv $sidecarSetEnv `
    -RemoveEnvKeys $sidecarRemoveEnvKeys `
    -RemoveEnvPrefixes @('CRB_TEST_') `
    -SyncTimestampEnvVar 'CACHED_RAM_BUILD_SYNCED_AT' `
    -JsonDepth 6 `
    -ExcludeToolsNames @('runtime.json', 'lib-readonly') `
    -ExcludeToolsRelPaths @('Elevated-AimProvisioner.ps1') `
    -ExcludeSidecarRelPaths @('test-trust-source.json') `
    -RequiredRelPaths ($commonRequiredRelPaths + @(
        'tools\lib-readonly\AimReadOnlyCommon.ps1',
        'tools\lib-readonly\AimDiscovery.ps1',
        'tools\lib-readonly\AimTrust.ps1',
        'tools\lib-readonly\trusted-aim-releases.json',
        'sidecars\manager\app.js',
        'sidecars\manager\main.mjs',
        'sidecars\manager\psWorker.mjs',
        'sidecars\manager\ps\sidecar-worker.ps1',
        'sidecars\manager\ps\_worker-handlers.ps1'
    )) `
    -LinkRequiredRelPaths $commonRequiredRelPaths `
    -ForbiddenRelPaths @(
        'provisioner',
        'scripts',
        'assets\panel-dark.png',
        'assets\panel-light.png',
        'shared\test',
        'shared\ps\Mirror-PluginFiles.ps1',
        'tools\Elevated-AimProvisioner.ps1',
        'tools\lib-readonly\Elevated-AimProvisioner.ps1',
        'tools\lib-readonly\AimCommon.ps1',
        'tools\lib-readonly\AimInstaller.ps1',
        'tools\lib-readonly\AimVolume.ps1',
        'tools\lib-readonly\AimSelfUpdate.ps1',
        'tools\lib-readonly\manifest-meta.json'
    ) `
    -LinkForbiddenRelPaths @(
        'provisioner',
        'scripts',
        'assets\panel-dark.png',
        'assets\panel-light.png',
        'sidecars\manager\main.mjs',
        'sidecars\manager\app.js',
        'tools\Elevated-AimProvisioner.ps1',
        'tools\lib-readonly'
    ) `
    -AfterSync $afterSync `
    -LinkSource:$LinkSource `
    -Force:$Force
