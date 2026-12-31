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
    [Alias('PluginDir')]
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
    $requiredSourceRelPaths.Add('plugin.json') | Out-Null
    $requiredSourceRelPaths.Add('LICENSE') | Out-Null
    $requiredSourceRelPaths.Add('assets\logo.svg') | Out-Null
    $requiredSourceRelPaths.Add('skills\cached-ram-build\SKILL.md') | Out-Null
    $requiredSourceRelPaths.Add('tools\_RamBuildCommon.ps1') | Out-Null
    $requiredSourceRelPaths.Add('tools\_BuildEnvCommon.ps1') | Out-Null
    $requiredSourceRelPaths.Add('tools\Invoke-CachedBuild.ps1') | Out-Null
    $requiredSourceRelPaths.Add('tools\Invoke-CachedTest.ps1') | Out-Null
    $requiredSourceRelPaths.Add('tools\Enter-BuildEnv.ps1') | Out-Null
    $requiredSourceRelPaths.Add('tools\Manage-BuildRamDisk.ps1') | Out-Null
    $requiredSourceRelPaths.Add('tools\pio_build_cache.py') | Out-Null
    $requiredSourceRelPaths.Add('tools\lib\CrbCore.ps1') | Out-Null
    $requiredSourceRelPaths.Add('tools\lib\CrbPioDeps.ps1') | Out-Null
    $requiredSourceRelPaths.Add('tools\lib\CrbTestEnv.ps1') | Out-Null
    $requiredSourceRelPaths.Add('shared\ps\SafeDelete.ps1') | Out-Null
    $requiredSourceRelPaths.Add('shared\ps\FileAtomic.ps1') | Out-Null
    $requiredSourceRelPaths.Add('shared\ps\ProcessLiveness.ps1') | Out-Null
    $requiredSourceRelPaths.Add('shared\ps\VmMemoryWarmup.ps1') | Out-Null
    $requiredSourceRelPaths.Add('shared\ps\TestRamScratch.ps1') | Out-Null
    $requiredSourceRelPaths.Add('shared\js\sidecarBootstrap.mjs') | Out-Null
    $requiredSourceRelPaths.Add('shared\js\dataDir.mjs') | Out-Null
    $requiredSourceRelPaths.Add('shared\js\elevatedClient.mjs') | Out-Null
    $requiredSourceRelPaths.Add('shared\js\fsAtomic.mjs') | Out-Null
    $requiredSourceRelPaths.Add('shared\js\fsSafeDelete.mjs') | Out-Null
    $requiredSourceRelPaths.Add('shared\js\classicUiBundle.mjs') | Out-Null
    $requiredSourceRelPaths.Add('shared\ui\sidecarClient.js') | Out-Null
    $requiredSourceRelPaths.Add('shared\ui\themeTokens.css') | Out-Null
    $requiredSourceRelPaths.Add('shared\ui\themeSync.js') | Out-Null
    $requiredSourceRelPaths.Add('shared\ui\twoClickArm.js') | Out-Null
    $requiredSourceRelPaths.Add('sidecars\manager\sidecar.json') | Out-Null
    $requiredSourceRelPaths.Add('provisioner\trusted-aim-releases.json') | Out-Null
    foreach ($provRoLib in @(
        'AimReadOnlyCommon.ps1',
        'AimDiscovery.ps1',
        'AimTrust.ps1'
    )) {
        $requiredSourceRelPaths.Add("provisioner\lib\$provRoLib") | Out-Null
    }
    if ($TestOnlyTrustSource) {
        $requiredSourceRelPaths.Add('provisioner\Elevated-AimProvisioner.ps1') | Out-Null
        $requiredSourceRelPaths.Add('provisioner\manifest-meta.json') | Out-Null
        foreach ($provPrivLib in @('AimCommon.ps1', 'AimInstaller.ps1', 'AimVolume.ps1', 'AimSelfUpdate.ps1')) {
            $requiredSourceRelPaths.Add("provisioner\lib\$provPrivLib") | Out-Null
        }
    }

    if ($LinkSource) {
        $requiredSourceRelPaths.Add('sidecars\manager\main.mjs') | Out-Null
    }
    else {
        foreach ($f in @(
            'package.json', 'main.mjs', 'provisionerCatalog.mjs', 'psWorker.mjs',
            'config.mjs', 'elevatedClient.mjs', 'fsSafe.mjs', 'installer.mjs', 'ipc.mjs', 'locks.mjs', 'scanner.mjs', 'uiApi.mjs',
            'actions\adopt.mjs', 'actions\cleanup.mjs', 'actions\helpers.mjs', 'actions\index.mjs',
            'actions\install.mjs', 'actions\settings.mjs', 'actions\trustPreflight.mjs', 'actions\uninstall.mjs',
            'ps\sidecar-worker.ps1',
            'index.html', 'styles.css', 'app.js',
            'ui\state.js', 'ui\dock.js', 'ui\modals.js', 'ui\settings.js', 'ui\render.js', 'ui\events.js'
        )) {
            $requiredSourceRelPaths.Add("sidecars\manager\$f") | Out-Null
        }
    }

    foreach ($rel in $requiredSourceRelPaths) {
        $fullSrc = Join-Path $srcRoot $rel
        if (-not (Test-Path -LiteralPath $fullSrc -PathType Leaf)) {
            throw "Required plugin source file not found: $fullSrc"
        }
    }

    Assert-SafePluginRoot -PluginRoot $regDir -ExpectedPluginId 'cached-ram-build' -AllowForce:$Force

    foreach ($d in @($regDir, (Join-Path $regDir 'sidecars\manager'))) {
        if (-not (Test-Path -LiteralPath $d -PathType Container)) {
            [void][System.IO.Directory]::CreateDirectory($d)
        }
    }

    Copy-Item -LiteralPath (Join-Path $srcRoot 'plugin.json') -Destination (Join-Path $regDir 'plugin.json') -Force
    Copy-Item -LiteralPath (Join-Path $srcRoot 'LICENSE') -Destination (Join-Path $regDir 'LICENSE') -Force
    foreach ($optTop in @('README.md', 'CHANGELOG.md')) {
        $srcTop = Join-Path $srcRoot $optTop
        $dstTop = Join-Path $regDir $optTop
        if (Test-Path -LiteralPath $srcTop -PathType Leaf) {
            Copy-Item -LiteralPath $srcTop -Destination $dstTop -Force
        }
        elseif (Test-Path -LiteralPath $dstTop -PathType Leaf) {
            Remove-Item -LiteralPath $dstTop -Force
        }
    }

    $null = Sync-PluginMirror `
        -SourceDir (Join-Path $srcRoot 'assets') `
        -DestDir (Join-Path $regDir 'assets') `
        -ExcludePatterns @('*.pyc', '*.pyo', '*.png') `
        -Prune
    $null = Sync-PluginMirror `
        -SourceDir (Join-Path $srcRoot 'skills\cached-ram-build') `
        -DestDir (Join-Path $regDir 'skills\cached-ram-build') `
        -ExcludePatterns @('*.pyc', '*.pyo', '*.png') `
        -Prune

    $srcDocsDir = Join-Path $srcRoot 'docs'
    $destDocsDir = Join-Path $regDir 'docs'
    if (Test-Path -LiteralPath $srcDocsDir -PathType Container) {
        $null = Sync-PluginMirror `
            -SourceDir $srcDocsDir `
            -DestDir $destDocsDir `
            -ExcludePatterns @('*.pyc', '*.pyo', '*.png') `
            -Prune
    }
    elseif (Test-Path -LiteralPath $destDocsDir) {
        Remove-DirectoryReparseSafe -Path $destDocsDir
    }

    $srcToolsDir = Join-Path $srcRoot 'tools'
    $destToolsDir = Join-Path $regDir 'tools'
    $srcSharedDir = Join-Path $srcRoot 'shared'
    $destSharedDir = Join-Path $regDir 'shared'
    $srcSidecarDir = Join-Path $srcRoot 'sidecars\manager'
    $destSidecarDir = Join-Path $regDir 'sidecars\manager'

    # Ensure no High-IL provisioner directory lingers inside the registered plugin bundle
    $destProvDir = Join-Path $regDir 'provisioner'
    if (Test-Path -LiteralPath $destProvDir) {
        Remove-DirectoryReparseSafe -Path $destProvDir
    }

    if ($LinkSource) {
        Remove-DirectoryReparseSafe -Path $destToolsDir
        New-Item -ItemType Junction -Path $destToolsDir -Target $srcToolsDir | Out-Null

        Remove-DirectoryReparseSafe -Path $destSharedDir
        New-Item -ItemType Junction -Path $destSharedDir -Target $srcSharedDir | Out-Null

        # Prune any previously copied sidecar files/subdirs (including stale test-trust-source.json) so only sidecar.json remains
        $keepSidecar = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        [void]$keepSidecar.Add('sidecar.json')
        $null = Remove-StaleMirrorEntries -DestDir $destSidecarDir -ExpectedRelPaths $keepSidecar

        $normSrcRoot = $srcRoot -replace '\\', '/'
        $sidecarArgs = @("$normSrcRoot/sidecars/manager/main.mjs")
        $sidecarSetEnv = @{
            CACHED_RAM_BUILD_TOOLS_DIR = "$normSrcRoot/tools"
        }
        $sidecarRemoveEnvKeys = @()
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
            $sidecarArgs += @('--test-trust-source-dir', $testTrustSourceDir, '--test-provisioner-install-dir', $testInstallDir)
            $targetDesc = "$normSrcRoot/sidecars/manager/main.mjs (linked, test-only-trust-source)"
        }
        else {
            $targetDesc = "$normSrcRoot/sidecars/manager/main.mjs (linked)"
        }
    }
    else {
        # Remove shared/ junction if switching back from -LinkSource before copying runtime files
        if (Test-Path -LiteralPath $destSharedDir) {
            $sharedItem = Get-Item -LiteralPath $destSharedDir -Force
            if ((($sharedItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) -or (-not $sharedItem.PSIsContainer)) {
                Remove-DirectoryReparseSafe -Path $destSharedDir
            }
        }
        $null = Sync-PluginBundleFiles `
            -SourceRoot $srcRoot `
            -DestRoot $regDir `
            -BundleFiles @(
                'shared\ps\SafeDelete.ps1',
                'shared\ps\FileAtomic.ps1',
                'shared\ps\ProcessLiveness.ps1',
                'shared\ps\VmMemoryWarmup.ps1',
                'shared\ps\TestRamScratch.ps1'
            ) `
            -OptionalFiles @('shared\LICENSE') `
            -MirrorDirs @('shared\js', 'shared\ui') `
            -PruneDirs @('shared')

        $null = Sync-PluginMirror `
            -SourceDir $srcToolsDir `
            -DestDir $destToolsDir `
            -ExcludeNames @('node_modules', '__pycache__', '.pytest_cache', '.ruff_cache', '.git', 'runtime.json', 'lib-readonly') `
            -ExcludeSourceRelPaths @('Elevated-AimProvisioner.ps1') `
            -Prune

        # Sync tools\lib-readonly\ separately with ONLY the 4 read-only files (excluding all High-IL scripts/manifest-meta)
        $destLibReadOnlyDir = Join-Path $destToolsDir 'lib-readonly'
        if (Test-Path -LiteralPath $destLibReadOnlyDir) {
            $roItem = Get-Item -LiteralPath $destLibReadOnlyDir -Force
            if ((($roItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) -or (-not $roItem.PSIsContainer)) {
                Remove-DirectoryReparseSafe -Path $destLibReadOnlyDir
            }
        }
        if (-not (Test-Path -LiteralPath $destLibReadOnlyDir -PathType Container)) {
            [void][System.IO.Directory]::CreateDirectory($destLibReadOnlyDir)
        }
        $srcProvDir = Join-Path $srcRoot 'provisioner'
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

        $null = Sync-PluginMirror `
            -SourceDir $srcSidecarDir `
            -DestDir $destSidecarDir `
            -ExcludeSourceRelPaths @('sidecar.json', 'test-trust-source.json') `
            -PreserveDestRelPaths @('sidecar.json') `
            -Prune

        $sidecarArgs = @('main.mjs')
        $sidecarSetEnv = @{}
        $sidecarRemoveEnvKeys = @('CACHED_RAM_BUILD_TOOLS_DIR')
        $targetDesc = (Join-Path $regDir 'sidecars\manager\main.mjs') + ' (self-contained)'
    }

    $regTestTrustPath = Join-Path $destSidecarDir 'test-trust-source.json'
    if (-not $TestOnlyTrustSource -and (Test-Path -LiteralPath $regTestTrustPath)) {
        Remove-DirectoryReparseSafe -Path $regTestTrustPath
    }

    $srcSidecarPath = Join-Path $srcRoot 'sidecars\manager\sidecar.json'
    $regSidecarPath = Join-Path $regDir 'sidecars\manager\sidecar.json'
    $null = Write-RegisteredSidecarManifest `
        -SourcePath $srcSidecarPath `
        -DestPath $regSidecarPath `
        -CommandArgs $sidecarArgs `
        -SetEnv $sidecarSetEnv `
        -RemoveEnvKeys $sidecarRemoveEnvKeys `
        -RemoveEnvPrefixes @('CRB_TEST_') `
        -SyncTimestampEnvVar 'CACHED_RAM_BUILD_SYNCED_AT' `
        -JsonDepth 6

    $commonRequiredRelPaths = @(
        'plugin.json',
        'LICENSE',
        'assets\logo.svg',
        'skills\cached-ram-build\SKILL.md',
        'tools\Invoke-CachedBuild.ps1',
        'tools\Invoke-CachedTest.ps1',
        'tools\lib\CrbCore.ps1',
        'tools\lib\CrbTestEnv.ps1',
        'shared\ps\SafeDelete.ps1',
        'shared\ps\FileAtomic.ps1',
        'shared\ps\ProcessLiveness.ps1',
        'shared\ps\VmMemoryWarmup.ps1',
        'shared\ps\TestRamScratch.ps1',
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
        'sidecars\manager\sidecar.json'
    )
    if ($LinkSource) {
        # Note: -LinkSource junctions shared/ to $srcRoot\shared, so shared\test is intentionally present via the source tree.
        $null = Test-PluginRegisteredLayout `
            -PluginRoot $regDir `
            -RequiredRelPaths $commonRequiredRelPaths `
            -ForbiddenRelPaths @(
                'provisioner',
                'scripts',
                'assets\panel-dark.png',
                'assets\panel-light.png',
                'sidecars\manager\main.mjs',
                'sidecars\manager\app.js',
                'tools\Elevated-AimProvisioner.ps1',
                'tools\lib-readonly'
            ) `
            -ThrowOnFailure
    }
    else {
        $null = Test-PluginRegisteredLayout `
            -PluginRoot $regDir `
            -RequiredRelPaths ($commonRequiredRelPaths + @(
                'tools\lib-readonly\AimReadOnlyCommon.ps1',
                'tools\lib-readonly\AimDiscovery.ps1',
                'tools\lib-readonly\AimTrust.ps1',
                'tools\lib-readonly\trusted-aim-releases.json',
                'sidecars\manager\app.js',
                'sidecars\manager\main.mjs',
                'sidecars\manager\psWorker.mjs',
                'sidecars\manager\ps\sidecar-worker.ps1'
            )) `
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
            -ThrowOnFailure
    }

    Write-Host "Registered plugin 'cached-ram-build' -> $targetDesc" -ForegroundColor Green
}
else {
    Write-Host "Repository is already located at '$regDir'; skipping bundle copy." -ForegroundColor Green
}
