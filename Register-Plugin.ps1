#Requires -Version 5.1
<#
.SYNOPSIS
    Installs or updates cached-ram-build in Antigravity's global plugins directory.

.DESCRIPTION
    By default, copies a complete, self-contained plugin bundle (manifest, README,
    docs, assets, tools, skill, and sidecar manager/UI) into
    `$HOME\.gemini\config\plugins\cached-ram-build`, prunes stale bundle files, and
    writes `sidecars\manager\sidecar.json` (UTF-8 without BOM) with
    `CACHED_RAM_BUILD_SYNCED_AT`.

    Pass `-LinkSource` during active development in a worktree to point `sidecar.json`
    directly at this checkout's `sidecars/manager/main.mjs`, prune stale copied sidecar
    files, and create an NTFS directory junction for `tools/` so edits take effect immediately.

    Pass `-InstallAgentToolingShims` to install thin WIN11DEV forwarding shims into
    `$AgentToolingDir` (`$HOME\Documents\AgentTooling`).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [Alias('PluginDir')]
    [string]$PluginRoot = (Join-Path $HOME '.gemini\config\plugins\cached-ram-build'),

    [Parameter(Mandatory = $false)]
    [switch]$LinkSource,

    [Parameter(Mandatory = $false)]
    [switch]$TestOnlyTrustSource,

    [Parameter(Mandatory = $false)]
    [switch]$InstallAgentToolingShims,

    [Parameter(Mandatory = $false)]
    [string]$AgentToolingDir = (Join-Path $HOME 'Documents\AgentTooling'),

    [Parameter(Mandatory = $false)]
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$srcRoot = (Resolve-Path -LiteralPath (Split-Path -Parent $MyInvocation.MyCommand.Path)).Path
$regDir = [System.IO.Path]::GetFullPath($PSCmdlet.GetUnresolvedProviderPathFromPSPath($PluginRoot))
$sameLocation = $srcRoot.TrimEnd('\', '/').Equals($regDir.TrimEnd('\', '/'), [System.StringComparison]::OrdinalIgnoreCase)

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
$utf8Bom = New-Object System.Text.UTF8Encoding($true)

if ($TestOnlyTrustSource) {
    if (-not $LinkSource) {
        throw '-TestOnlyTrustSource requires -LinkSource.'
    }
    if ($sameLocation) {
        throw "-TestOnlyTrustSource cannot be used when PluginRoot '$regDir' is the same location as the source repository '$srcRoot'."
    }
}

function Remove-DirOrJunctionSafe {
    param([Parameter(Mandatory = $true)][string]$TargetPath)
    if (-not (Test-Path -LiteralPath $TargetPath)) {
        return
    }
    $item = Get-Item -LiteralPath $TargetPath -Force
    if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        [System.IO.Directory]::Delete($TargetPath, $false)
    }
    elseif ($item.PSIsContainer) {
        Remove-Item -LiteralPath $TargetPath -Recurse -Force
    }
    else {
        Remove-Item -LiteralPath $TargetPath -Force
    }
}

function Assert-SafePluginRoot {
    param(
        [Parameter(Mandatory = $true)][string]$TargetDir,
        [Parameter(Mandatory = $false)][switch]$AllowForce
    )

    if ($AllowForce) {
        return
    }

    $defaultPluginsRoot = [System.IO.Path]::GetFullPath((Join-Path $HOME '.gemini\config\plugins')).TrimEnd('\', '/')
    $normTarget = $TargetDir.TrimEnd('\', '/')
    if ($normTarget.StartsWith(($defaultPluginsRoot + '\'), [System.StringComparison]::OrdinalIgnoreCase)) {
        return
    }

    if (-not (Test-Path -LiteralPath $TargetDir)) {
        return
    }

    if (-not (Test-Path -LiteralPath $TargetDir -PathType Container)) {
        throw "Refusing to modify non-directory PluginRoot '$TargetDir' outside '$defaultPluginsRoot'. Pass -Force to override."
    }

    $entries = @([System.IO.Directory]::GetFileSystemEntries($TargetDir))
    if ($entries.Count -eq 0) {
        return
    }

    $existingManifest = Join-Path $TargetDir 'plugin.json'
    if (Test-Path -LiteralPath $existingManifest -PathType Leaf) {
        try {
            $parsedManifest = ([System.IO.File]::ReadAllText($existingManifest, $utf8Strict)) | ConvertFrom-Json
            if ($null -ne $parsedManifest -and $parsedManifest.PSObject.Properties['name'] -and ([string]$parsedManifest.name -eq 'cached-ram-build')) {
                return
            }
        }
        catch {}
    }

    throw "Refusing to modify or prune non-empty directory '$TargetDir' outside '$defaultPluginsRoot' without a 'cached-ram-build' plugin.json. Pass -Force to override."
}

function Test-ExcludedMirrorEntry {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $false)][string[]]$ExcludeNames = @(),
        [Parameter(Mandatory = $false)][string[]]$ExcludePatterns = @()
    )

    foreach ($ex in $ExcludeNames) {
        if ($Name.Equals($ex, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }
    foreach ($pat in $ExcludePatterns) {
        if ($Name -ilike $pat) {
            return $true
        }
    }
    return $false
}

function Remove-EmptySubdirectoriesBottomUp {
    param(
        [Parameter(Mandatory = $true)][string]$RootDir,
        [Parameter(Mandatory = $false)][string[]]$ExcludeNames = @()
    )

    if (-not (Test-Path -LiteralPath $RootDir -PathType Container)) {
        return
    }
    $rootItem = Get-Item -LiteralPath $RootDir -Force
    if (($rootItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        return
    }

    $dirInfo = New-Object System.IO.DirectoryInfo($RootDir)
    foreach ($sub in $dirInfo.GetDirectories()) {
        if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            continue
        }
        if (Test-ExcludedMirrorEntry -Name $sub.Name -ExcludeNames $ExcludeNames) {
            continue
        }
        Remove-EmptySubdirectoriesBottomUp -RootDir $sub.FullName -ExcludeNames $ExcludeNames
        try {
            $remaining = @([System.IO.Directory]::GetFileSystemEntries($sub.FullName))
            if ($remaining.Count -eq 0) {
                [System.IO.Directory]::Delete($sub.FullName, $false)
            }
        }
        catch {}
    }
}

function Prune-StaleMirrorEntries {
    param(
        [Parameter(Mandatory = $true)][string]$DestDir,
        [Parameter(Mandatory = $true)][System.Collections.Generic.HashSet[string]]$ExpectedRelPaths,
        [Parameter(Mandatory = $false)][string[]]$ExcludeNames = @('node_modules', '__pycache__', '.git', 'runtime.json'),
        [Parameter(Mandatory = $false)][string[]]$ExcludePatterns = @('*.log')
    )

    if (-not (Test-Path -LiteralPath $DestDir -PathType Container)) {
        return
    }
    $destItem = Get-Item -LiteralPath $DestDir -Force
    if (($destItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        return
    }

    $normDest = [System.IO.Path]::GetFullPath($DestDir).TrimEnd('\', '/')
    $stack = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
    $stack.Push((New-Object System.IO.DirectoryInfo($normDest)))

    while ($stack.Count -gt 0) {
        $cur = $stack.Pop()
        foreach ($sub in $cur.GetDirectories()) {
            if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                continue
            }
            if (Test-ExcludedMirrorEntry -Name $sub.Name -ExcludeNames $ExcludeNames) {
                continue
            }
            $stack.Push($sub)
        }
        foreach ($file in $cur.GetFiles()) {
            if (Test-ExcludedMirrorEntry -Name $file.Name -ExcludeNames $ExcludeNames -ExcludePatterns $ExcludePatterns) {
                continue
            }
            $rel = $file.FullName.Substring($normDest.Length).TrimStart('\')
            if (-not $ExpectedRelPaths.Contains($rel)) {
                [System.IO.File]::Delete($file.FullName)
            }
        }
    }

    Remove-EmptySubdirectoriesBottomUp -RootDir $normDest -ExcludeNames $ExcludeNames
}

function Sync-DirectoryMirror {
    param(
        [Parameter(Mandatory = $true)][string]$SourceDir,
        [Parameter(Mandatory = $true)][string]$DestDir,
        [Parameter(Mandatory = $false)][string[]]$ExcludeNames = @('node_modules', '__pycache__', '.git', 'runtime.json'),
        [Parameter(Mandatory = $false)][string[]]$ExcludePatterns = @('*.log'),
        [Parameter(Mandatory = $false)][string[]]$ExcludeSourceRelPaths = @(),
        [Parameter(Mandatory = $false)][string[]]$PreserveDestRelPaths = @()
    )

    $normSrc = [System.IO.Path]::GetFullPath($SourceDir).TrimEnd('\', '/')
    $normDest = [System.IO.Path]::GetFullPath($DestDir).TrimEnd('\', '/')

    if (Test-Path -LiteralPath $normDest) {
        $destItem = Get-Item -LiteralPath $normDest -Force
        if (($destItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            [System.IO.Directory]::Delete($normDest, $false)
        }
        elseif (-not $destItem.PSIsContainer) {
            Remove-Item -LiteralPath $normDest -Force
        }
    }
    if (-not (Test-Path -LiteralPath $normDest -PathType Container)) {
        New-Item -ItemType Directory -Path $normDest -Force | Out-Null
    }

    $skipSrcSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($sr in $ExcludeSourceRelPaths) {
        if (-not [string]::IsNullOrWhiteSpace($sr)) {
            [void]$skipSrcSet.Add(($sr -replace '/', '\').TrimStart('\'))
        }
    }

    $expectedRelPaths = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($pr in $PreserveDestRelPaths) {
        if (-not [string]::IsNullOrWhiteSpace($pr)) {
            [void]$expectedRelPaths.Add(($pr -replace '/', '\').TrimStart('\'))
        }
    }

    $stack = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
    $stack.Push((New-Object System.IO.DirectoryInfo($normSrc)))

    while ($stack.Count -gt 0) {
        $cur = $stack.Pop()
        foreach ($sub in $cur.GetDirectories()) {
            if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                continue
            }
            if (Test-ExcludedMirrorEntry -Name $sub.Name -ExcludeNames $ExcludeNames) {
                continue
            }
            $stack.Push($sub)
        }
        foreach ($file in $cur.GetFiles()) {
            if (Test-ExcludedMirrorEntry -Name $file.Name -ExcludeNames $ExcludeNames -ExcludePatterns $ExcludePatterns) {
                continue
            }
            $rel = $file.FullName.Substring($normSrc.Length).TrimStart('\')
            if ($skipSrcSet.Contains($rel)) {
                continue
            }
            $destFile = Join-Path $normDest $rel
            $destParent = Split-Path -Parent $destFile
            if (-not [System.IO.Directory]::Exists($destParent)) {
                [System.IO.Directory]::CreateDirectory($destParent) | Out-Null
            }
            [System.IO.File]::Copy($file.FullName, $destFile, $true)
            [void]$expectedRelPaths.Add($rel)
        }
    }

    Prune-StaleMirrorEntries -DestDir $normDest -ExpectedRelPaths $expectedRelPaths -ExcludeNames $ExcludeNames -ExcludePatterns $ExcludePatterns
}

if (-not $sameLocation) {
    $requiredSourceRelPaths = New-Object 'System.Collections.Generic.List[string]'
    $requiredSourceRelPaths.Add('plugin.json') | Out-Null
    $requiredSourceRelPaths.Add('assets\logo.svg') | Out-Null
    $requiredSourceRelPaths.Add('skills\cached-ram-build\SKILL.md') | Out-Null
    $requiredSourceRelPaths.Add('tools\_RamBuildCommon.ps1') | Out-Null
    $requiredSourceRelPaths.Add('tools\_BuildEnvCommon.ps1') | Out-Null
    $requiredSourceRelPaths.Add('tools\Invoke-CachedBuild.ps1') | Out-Null
    $requiredSourceRelPaths.Add('tools\Enter-BuildEnv.ps1') | Out-Null
    $requiredSourceRelPaths.Add('tools\Manage-BuildRamDisk.ps1') | Out-Null
    $requiredSourceRelPaths.Add('tools\pio_build_cache.py') | Out-Null
    $requiredSourceRelPaths.Add('tools\lib\CrbCore.ps1') | Out-Null
    $requiredSourceRelPaths.Add('tools\lib\CrbPioDeps.ps1') | Out-Null
    $requiredSourceRelPaths.Add('provisioner\Elevated-AimProvisioner.ps1') | Out-Null
    $requiredSourceRelPaths.Add('provisioner\manifest-meta.json') | Out-Null
    $requiredSourceRelPaths.Add('provisioner\trusted-aim-releases.json') | Out-Null
    foreach ($provLib in @(
        'AimReadOnlyCommon.ps1',
        'AimDiscovery.ps1',
        'AimTrust.ps1',
        'AimCommon.ps1',
        'AimInstaller.ps1',
        'AimVolume.ps1',
        'AimSelfUpdate.ps1'
    )) {
        $requiredSourceRelPaths.Add("provisioner\lib\$provLib") | Out-Null
    }

    if ($LinkSource) {
        $requiredSourceRelPaths.Add('sidecars\manager\main.mjs') | Out-Null
    }
    else {
        foreach ($f in @(
            'package.json', 'main.mjs', 'provisionerCatalog.mjs',
            'config.mjs', 'elevatedClient.mjs', 'fsSafe.mjs', 'installer.mjs', 'ipc.mjs', 'locks.mjs', 'scanner.mjs', 'uiApi.mjs',
            'index.html', 'styles.css',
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

    Assert-SafePluginRoot -TargetDir $regDir -AllowForce:$Force

    foreach ($d in @($regDir, (Join-Path $regDir 'sidecars\manager'))) {
        if (-not (Test-Path -LiteralPath $d -PathType Container)) {
            New-Item -ItemType Directory -Path $d -Force | Out-Null
        }
    }

    Copy-Item -LiteralPath (Join-Path $srcRoot 'plugin.json') -Destination (Join-Path $regDir 'plugin.json') -Force
    foreach ($optTop in @('README.md', 'LICENSE', 'CHANGELOG.md')) {
        $srcTop = Join-Path $srcRoot $optTop
        $dstTop = Join-Path $regDir $optTop
        if (Test-Path -LiteralPath $srcTop -PathType Leaf) {
            Copy-Item -LiteralPath $srcTop -Destination $dstTop -Force
        }
        elseif (Test-Path -LiteralPath $dstTop -PathType Leaf) {
            Remove-Item -LiteralPath $dstTop -Force
        }
    }

    Sync-DirectoryMirror -SourceDir (Join-Path $srcRoot 'assets') -DestDir (Join-Path $regDir 'assets')
    Sync-DirectoryMirror -SourceDir (Join-Path $srcRoot 'skills\cached-ram-build') -DestDir (Join-Path $regDir 'skills\cached-ram-build')

    $srcDocsDir = Join-Path $srcRoot 'docs'
    $destDocsDir = Join-Path $regDir 'docs'
    if (Test-Path -LiteralPath $srcDocsDir -PathType Container) {
        Sync-DirectoryMirror -SourceDir $srcDocsDir -DestDir $destDocsDir
    }
    elseif (Test-Path -LiteralPath $destDocsDir) {
        Remove-DirOrJunctionSafe -TargetPath $destDocsDir
    }

    $srcToolsDir = Join-Path $srcRoot 'tools'
    $destToolsDir = Join-Path $regDir 'tools'
    $srcSidecarDir = Join-Path $srcRoot 'sidecars\manager'
    $destSidecarDir = Join-Path $regDir 'sidecars\manager'

    # Ensure no High-IL provisioner directory lingers inside the registered plugin bundle
    $destProvDir = Join-Path $regDir 'provisioner'
    if (Test-Path -LiteralPath $destProvDir) {
        Remove-DirOrJunctionSafe -TargetPath $destProvDir
    }

    if ($LinkSource) {
        Remove-DirOrJunctionSafe -TargetPath $destToolsDir
        New-Item -ItemType Junction -Path $destToolsDir -Target $srcToolsDir | Out-Null

        # Prune any previously copied sidecar files/subdirs (including stale test-trust-source.json) so only sidecar.json remains
        $keepSidecar = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        [void]$keepSidecar.Add('sidecar.json')
        Prune-StaleMirrorEntries -DestDir $destSidecarDir -ExpectedRelPaths $keepSidecar

        $normSrcRoot = $srcRoot -replace '\\', '/'
        $sidecarArgs = @("$normSrcRoot/sidecars/manager/main.mjs")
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
        Sync-DirectoryMirror `
            -SourceDir $srcToolsDir `
            -DestDir $destToolsDir `
            -ExcludeNames @('node_modules', '__pycache__', '.git', 'runtime.json', 'lib-readonly') `
            -ExcludeSourceRelPaths @('Elevated-AimProvisioner.ps1')

        # Sync tools\lib-readonly\ separately with ONLY the 4 read-only files (excluding all High-IL scripts/manifest-meta)
        $destLibReadOnlyDir = Join-Path $destToolsDir 'lib-readonly'
        if (Test-Path -LiteralPath $destLibReadOnlyDir) {
            $roItem = Get-Item -LiteralPath $destLibReadOnlyDir -Force
            if ((($roItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) -or (-not $roItem.PSIsContainer)) {
                Remove-DirOrJunctionSafe -TargetPath $destLibReadOnlyDir
            }
        }
        if (-not (Test-Path -LiteralPath $destLibReadOnlyDir -PathType Container)) {
            New-Item -ItemType Directory -Path $destLibReadOnlyDir -Force | Out-Null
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
        Prune-StaleMirrorEntries -DestDir $destLibReadOnlyDir -ExpectedRelPaths $expectedReadOnly

        Sync-DirectoryMirror `
            -SourceDir $srcSidecarDir `
            -DestDir $destSidecarDir `
            -ExcludeSourceRelPaths @('sidecar.json', 'test-trust-source.json') `
            -PreserveDestRelPaths @('sidecar.json')

        $sidecarArgs = @('main.mjs')
        $targetDesc = (Join-Path $regDir 'sidecars\manager\main.mjs') + ' (self-contained)'
    }

    $regTestTrustPath = Join-Path $destSidecarDir 'test-trust-source.json'
    if (-not $TestOnlyTrustSource -and (Test-Path -LiteralPath $regTestTrustPath)) {
        Remove-DirOrJunctionSafe -TargetPath $regTestTrustPath
    }

    $srcSidecarPath = Join-Path $srcRoot 'sidecars\manager\sidecar.json'
    $sidecarEnv = [ordered]@{}
    $displayName = 'Cached RAM Build'
    $description = 'Manage dynamic AIM NTFS RAMDisk, pooled ccache/libdeps caches, project build junctions, and external plugin RAMDisk consumers.'
    $viewTitle = 'Cached RAM Build'
    $viewPath = '/'
    $viewEntrypoint = 'SIDECAR_UI_ENTRYPOINT_AUX_PANE'

    if (Test-Path -LiteralPath $srcSidecarPath -PathType Leaf) {
        $srcSidecarJson = [System.IO.File]::ReadAllText($srcSidecarPath, $utf8Strict)
        $parsedSidecar = $srcSidecarJson | ConvertFrom-Json
        if ($parsedSidecar) {
            if ($parsedSidecar.PSObject.Properties['display_name'] -and $parsedSidecar.display_name) {
                $displayName = [string]$parsedSidecar.display_name
            }
            if ($parsedSidecar.PSObject.Properties['description'] -and $parsedSidecar.description) {
                $description = [string]$parsedSidecar.description
            }
            if ($parsedSidecar.PSObject.Properties['env'] -and $parsedSidecar.env) {
                foreach ($prop in $parsedSidecar.env.PSObject.Properties) {
                    $sidecarEnv[$prop.Name] = [string]$prop.Value
                }
            }
            if ($parsedSidecar.PSObject.Properties['ui_config'] -and $parsedSidecar.ui_config -and $parsedSidecar.ui_config.PSObject.Properties['views'] -and $null -ne $parsedSidecar.ui_config.views) {
                $viewsArr = @($parsedSidecar.ui_config.views)
                if ($viewsArr.Count -gt 0) {
                    $firstView = $viewsArr[0]
                    if ($firstView) {
                        if ($firstView.PSObject.Properties['path'] -and $firstView.path) { $viewPath = [string]$firstView.path }
                        if ($firstView.PSObject.Properties['entrypoint'] -and $firstView.entrypoint) { $viewEntrypoint = [string]$firstView.entrypoint }
                        if ($firstView.PSObject.Properties['title'] -and $firstView.title) { $viewTitle = [string]$firstView.title }
                    }
                }
            }
        }
    }

    if ($LinkSource) {
        $normSrcRoot = $srcRoot -replace '\\', '/'
        $sidecarEnv['CACHED_RAM_BUILD_TOOLS_DIR'] = "$normSrcRoot/tools"
    }
    elseif ($sidecarEnv.Contains('CACHED_RAM_BUILD_TOOLS_DIR')) {
        $sidecarEnv.Remove('CACHED_RAM_BUILD_TOOLS_DIR')
    }
    foreach ($staleTestKey in @($sidecarEnv.Keys | Where-Object { $_ -like 'CRB_TEST_*' })) {
        $sidecarEnv.Remove($staleTestKey)
    }
    $sidecarEnv['CACHED_RAM_BUILD_SYNCED_AT'] = [DateTime]::UtcNow.ToString('o')

    $sidecarObj = [ordered]@{
        command        = 'node'
        args           = @($sidecarArgs)
        restart_policy = 'always'
        env            = $sidecarEnv
        display_name   = $displayName
        description    = $description
        has_web_ui     = $true
        ui_config      = [ordered]@{
            display_name = $displayName
            views        = @(
                [ordered]@{
                    path       = $viewPath
                    entrypoint = $viewEntrypoint
                    title      = $viewTitle
                }
            )
        }
    }

    $regSidecarPath = Join-Path $regDir 'sidecars\manager\sidecar.json'
    $tmpSidecarPath = "$regSidecarPath.tmp.$PID.$([Guid]::NewGuid().ToString('N'))"
    try {
        [System.IO.File]::WriteAllText($tmpSidecarPath, ($sidecarObj | ConvertTo-Json -Depth 6) + "`n", $utf8NoBom)
        if ([System.IO.File]::Exists($regSidecarPath)) {
            [System.IO.File]::Replace($tmpSidecarPath, $regSidecarPath, [NullString]::Value)
        }
        else {
            [System.IO.File]::Move($tmpSidecarPath, $regSidecarPath)
        }
    }
    finally {
        if ([System.IO.File]::Exists($tmpSidecarPath)) {
            try { [System.IO.File]::Delete($tmpSidecarPath) } catch {}
        }
    }
    Write-Host "Registered plugin 'cached-ram-build' -> $targetDesc" -ForegroundColor Green
}
else {
    Write-Host "Repository is already located at '$regDir'; skipping bundle copy." -ForegroundColor Green
}

if ($InstallAgentToolingShims) {
    $resolvedShimDir = [System.IO.Path]::GetFullPath($AgentToolingDir)
    if (-not (Test-Path -LiteralPath $resolvedShimDir -PathType Container)) {
        New-Item -ItemType Directory -Path $resolvedShimDir -Force | Out-Null
    }

    $invokeShimPath = Join-Path $resolvedShimDir 'Invoke-ProjectBuild.ps1'
    $enterShimPath = Join-Path $resolvedShimDir 'Enter-BuildEnv.ps1'

    if (-not $Force) {
        foreach ($shimCheckPath in @($invokeShimPath, $enterShimPath)) {
            if (Test-Path -LiteralPath $shimCheckPath -PathType Leaf) {
                $existingShim = [System.IO.File]::ReadAllText($shimCheckPath)
                if ($existingShim -notmatch 'Resolve-CrbShimPluginToolsDir') {
                    throw "Refusing to overwrite existing non-CRB script '$shimCheckPath' (missing 'Resolve-CrbShimPluginToolsDir' marker). Pass -Force to override."
                }
            }
        }
    }

    $helperHeader = @'
function Resolve-CrbShimPluginToolsDir {
    $cand = Join-Path $HOME '.gemini\config\plugins\cached-ram-build\tools'
    if (Test-Path -LiteralPath $cand -PathType Container) {
        return $cand
    }
    throw "Registered 'cached-ram-build' tools directory not found under '$cand'."
}

function Resolve-CrbShimProjectPath {
    param([string]$InputPath)

    if ([string]::IsNullOrWhiteSpace($InputPath)) {
        $loc = Get-Location
        if (($null -eq $loc) -or ($null -eq $loc.Provider) -or ($loc.Provider.Name -ne 'FileSystem')) {
            $locDesc = if ($null -ne $loc) { $loc.Path } else { '<unknown>' }
            $provDesc = if (($null -ne $loc) -and ($null -ne $loc.Provider)) { $loc.Provider.Name } else { '<unknown>' }
            throw "Current location '$locDesc' (provider '$provDesc') is not a FileSystem directory. Pass -WorktreePath explicitly or change to a FileSystem directory."
        }
        $raw = if (-not [string]::IsNullOrWhiteSpace($loc.ProviderPath)) { $loc.ProviderPath } else { $loc.Path }
    }
    else {
        $raw = $InputPath.Trim()
        if ($raw -match '^[A-Za-z0-9_.-]+:' -and $raw -notmatch '^[A-Za-z]:(?:[\\/]|$)') {
            $prov = $null
            $drive = $null
            $resolvedPs = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($raw, [ref]$prov, [ref]$drive)
            if (($null -eq $prov) -or ($prov.Name -ne 'FileSystem')) {
                $provName = if ($null -ne $prov) { $prov.Name } else { '<unknown>' }
                throw "-WorktreePath '$raw' resolves to non-FileSystem provider '$provName'. Pass a FileSystem directory path."
            }
            $raw = $resolvedPs
        }
        elseif (-not [System.IO.Path]::IsPathRooted($raw)) {
            $loc = Get-Location
            if (($null -eq $loc) -or ($null -eq $loc.Provider) -or ($loc.Provider.Name -ne 'FileSystem')) {
                $locDesc = if ($null -ne $loc) { $loc.Path } else { '<unknown>' }
                $provDesc = if (($null -ne $loc) -and ($null -ne $loc.Provider)) { $loc.Provider.Name } else { '<unknown>' }
                throw "Cannot resolve relative -WorktreePath '$raw' from non-FileSystem location '$locDesc' (provider '$provDesc'). Pass a full FileSystem path or change to a FileSystem directory."
            }
            $fsPwd = if (-not [string]::IsNullOrWhiteSpace($loc.ProviderPath)) { $loc.ProviderPath } else { $loc.Path }
            $raw = [System.IO.Path]::Combine($fsPwd, $raw)
        }
    }

    $full = [System.IO.Path]::GetFullPath($raw).TrimEnd('\', '/')
    if ($full -match '^[A-Za-z]:$') { $full += '\' }

    # Resolve NTFS base junction targeting <Drive>:\worktrees\... to its space-free RAMDisk target
    try {
        $probe = $full
        while (-not [string]::IsNullOrWhiteSpace($probe)) {
            if (Test-Path -LiteralPath $probe) {
                $item = Get-Item -LiteralPath ("Microsoft.PowerShell.Core\FileSystem::$probe") -Force -ErrorAction Stop
                if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0 -and $item.Target) {
                    $rawTarget = if ($item.Target -is [System.Array]) { [string]$item.Target[0] } else { [string]$item.Target }
                    $cleanTarget = ($rawTarget -replace '^(\\\\\?\\|\\\?\?\\)', '').TrimEnd('\', '/')
                    if ($cleanTarget -match '^[A-Za-z]:\\worktrees(?:\\|$)') {
                        $suffix = if ($full.Length -gt $probe.Length) { $full.Substring($probe.Length) } else { '' }
                        return ($cleanTarget + $suffix)
                    }
                }
            }
            $parent = [System.IO.Path]::GetDirectoryName($probe)
            if ([string]::IsNullOrWhiteSpace($parent) -or $parent -eq $probe) { break }
            $probe = $parent
        }
    }
    catch {}

    return $full
}

function Assert-CrbShimNotCanonicalRepo {
    param([string]$ResolvedPath)

    $centralRoot = [System.IO.Path]::GetFullPath((Join-Path $HOME 'Documents\GitHub')).TrimEnd('\', '/')
    $norm = [System.IO.Path]::GetFullPath($ResolvedPath).TrimEnd('\', '/')
    if ($norm.Equals($centralRoot, [System.StringComparison]::OrdinalIgnoreCase) -or
        $norm.StartsWith(($centralRoot + '\'), [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Refusing to build inside canonical central repository '$norm'. Create an isolated git worktree first (New-RepoProject.ps1)."
    }

    # Also verify git toplevel in case a relative junction or cwd points into Documents\GitHub\<repo>
    $gitCmd = Get-Command 'git' -ErrorAction SilentlyContinue
    if ($gitCmd) {
        try {
            $top = (& $gitCmd.Source -C $norm rev-parse --show-toplevel 2>$null)
            if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($top)) {
                $topNorm = [System.IO.Path]::GetFullPath(($top -replace '/', '\')).TrimEnd('\', '/')
                if ($topNorm.StartsWith(($centralRoot + '\'), [System.StringComparison]::OrdinalIgnoreCase)) {
                    throw "Refusing to build inside canonical central repository '$topNorm'. Create an isolated git worktree first (New-RepoProject.ps1)."
                }
            }
        }
        catch {
            if ($_.Exception.Message -like 'Refusing to build inside canonical central repository*') { throw }
        }
    }
}
'@

    $invokeShim = @"
#Requires -Version 5.1
[CmdletBinding(PositionalBinding = `$false)]
param(
    [Parameter(Mandatory = `$false)]
    [Alias('ProjectPath')]
    [string]`$WorktreePath = "",

    [Parameter(Mandatory = `$false)]
    [string[]]`$BuildDirs = @(),

    [Parameter(Mandatory = `$false)]
    [switch]`$AllowSsdFallback,

    [Parameter(Mandatory = `$false)]
    [switch]`$NoCache,

    [Parameter(Mandatory = `$false)]
    [switch]`$RefreshDeps,

    [Parameter(Mandatory = `$false)]
    [switch]`$IsolatedDeps,

    [Parameter(Mandatory = `$false)]
    [switch]`$Stats,

    [Parameter(Mandatory = `$false)]
    [switch]`$SkipMemWarmup,

    [Parameter(Mandatory = `$false)]
    [Nullable[int]]`$MemWarmupTriggerMB = `$null,

    [Parameter(Mandatory = `$false)]
    [Nullable[int]]`$MemWarmupTargetMB = `$null,

    [Parameter(Mandatory = `$false)]
    [string]`$RamDiskRoot = "",

    [Parameter(Mandatory = `$false)]
    [int]`$BuildLockTimeoutSec = 600,

    [Parameter(Mandatory = `$false, ValueFromRemainingArguments = `$true)]
    [string[]]`$Command = @()
)

Set-StrictMode -Version Latest
`$ErrorActionPreference = "Stop"

$helperHeader

`$resolvedTarget = Resolve-CrbShimProjectPath -InputPath `$WorktreePath
Assert-CrbShimNotCanonicalRepo -ResolvedPath `$resolvedTarget

`$toolsDir = Resolve-CrbShimPluginToolsDir
`$targetScript = Join-Path `$toolsDir 'Invoke-CachedBuild.ps1'

`$forward = @{}
`$forward['ProjectPath'] = `$resolvedTarget
if (`$PSBoundParameters.ContainsKey('BuildDirs')) { `$forward['BuildDirs'] = `$BuildDirs }
if (`$AllowSsdFallback) { `$forward['AllowSsdFallback'] = `$true }
if (`$NoCache) { `$forward['NoCache'] = `$true }
if (`$RefreshDeps) { `$forward['RefreshDeps'] = `$true }
if (`$IsolatedDeps) { `$forward['IsolatedDeps'] = `$true }
if (`$Stats) { `$forward['Stats'] = `$true }
if (`$SkipMemWarmup) { `$forward['SkipMemWarmup'] = `$true }
if (`$PSBoundParameters.ContainsKey('MemWarmupTriggerMB') -and `$null -ne `$MemWarmupTriggerMB) { `$forward['MemWarmupTriggerMB'] = `$MemWarmupTriggerMB }
if (`$PSBoundParameters.ContainsKey('MemWarmupTargetMB') -and `$null -ne `$MemWarmupTargetMB) { `$forward['MemWarmupTargetMB'] = `$MemWarmupTargetMB }
if (`$PSBoundParameters.ContainsKey('RamDiskRoot')) { `$forward['RamDiskRoot'] = `$RamDiskRoot }
if (`$PSBoundParameters.ContainsKey('BuildLockTimeoutSec')) { `$forward['BuildLockTimeoutSec'] = `$BuildLockTimeoutSec }

`$cmdArgs = @(`$Command)
if (`$cmdArgs.Count -gt 0 -and `$cmdArgs[0] -ne '--') {
    `$cmdArgs = @('--') + `$cmdArgs
}

`$global:LASTEXITCODE = 0
& `$targetScript @forward @cmdArgs
`$ec = if (`$null -ne `$LASTEXITCODE) { [int]`$LASTEXITCODE } else { 0 }
exit `$ec
"@

    $enterShim = @"
#Requires -Version 5.1
[CmdletBinding(PositionalBinding = `$false)]
param(
    [Parameter(Mandatory = `$false)]
    [Alias('ProjectPath')]
    [string]`$WorktreePath = "",

    [Parameter(Mandatory = `$false)]
    [string[]]`$BuildDirs = @(),

    [Parameter(Mandatory = `$false)]
    [switch]`$AllowSsdFallback,

    [Parameter(Mandatory = `$false)]
    [switch]`$NoCache,

    [Parameter(Mandatory = `$false)]
    [switch]`$RefreshDeps,

    [Parameter(Mandatory = `$false)]
    [switch]`$IsolatedDeps,

    [Parameter(Mandatory = `$false)]
    [string]`$RamDiskRoot = "",

    [Parameter(Mandatory = `$false)]
    [int]`$BuildLockTimeoutSec = 600
)

Set-StrictMode -Version Latest
`$ErrorActionPreference = "Stop"

$helperHeader

`$resolvedTarget = Resolve-CrbShimProjectPath -InputPath `$WorktreePath
Assert-CrbShimNotCanonicalRepo -ResolvedPath `$resolvedTarget
`$rawComparePath = if ([string]::IsNullOrWhiteSpace(`$WorktreePath)) {
    `$loc = Get-Location
    if (-not [string]::IsNullOrWhiteSpace(`$loc.ProviderPath)) { `$loc.ProviderPath } else { `$loc.Path }
} else {
    `$trimmedWp = `$WorktreePath.Trim()
    if (`$trimmedWp -match '^[A-Za-z0-9_.-]+:' -and `$trimmedWp -notmatch '^[A-Za-z]:(?:[\\/]|$)') {
        `$ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(`$trimmedWp)
    }
    elseif (-not [System.IO.Path]::IsPathRooted(`$trimmedWp)) {
        `$loc = Get-Location
        `$fsPwd = if (-not [string]::IsNullOrWhiteSpace(`$loc.ProviderPath)) { `$loc.ProviderPath } else { `$loc.Path }
        [System.IO.Path]::Combine(`$fsPwd, `$trimmedWp)
    }
    else {
        `$trimmedWp
    }
}
`$rawInputFull = [System.IO.Path]::GetFullPath(`$rawComparePath).TrimEnd('\', '/')
if (`$rawInputFull -match '^[A-Za-z]:$') { `$rawInputFull += '\' }
if (-not `$resolvedTarget.Equals(`$rawInputFull, [System.StringComparison]::OrdinalIgnoreCase)) {
    Push-Location -LiteralPath `$resolvedTarget
}

`$toolsDir = Resolve-CrbShimPluginToolsDir
`$targetScript = Join-Path `$toolsDir 'Enter-BuildEnv.ps1'

`$forward = @{}
`$forward['ProjectPath'] = `$resolvedTarget
if (`$PSBoundParameters.ContainsKey('BuildDirs')) { `$forward['BuildDirs'] = `$BuildDirs }
if (`$AllowSsdFallback) { `$forward['AllowSsdFallback'] = `$true }
if (`$NoCache) { `$forward['NoCache'] = `$true }
if (`$RefreshDeps) { `$forward['RefreshDeps'] = `$true }
if (`$IsolatedDeps) { `$forward['IsolatedDeps'] = `$true }
if (`$PSBoundParameters.ContainsKey('RamDiskRoot')) { `$forward['RamDiskRoot'] = `$RamDiskRoot }
if (`$PSBoundParameters.ContainsKey('BuildLockTimeoutSec')) { `$forward['BuildLockTimeoutSec'] = `$BuildLockTimeoutSec }

`$global:LASTEXITCODE = 0
. `$targetScript @forward
"@

    [System.IO.File]::WriteAllText($invokeShimPath, ($invokeShim -replace "`r?`n", "`r`n"), $utf8Bom)
    [System.IO.File]::WriteAllText($enterShimPath, ($enterShim -replace "`r?`n", "`r`n"), $utf8Bom)

    # Remove legacy generated Manage-BuildRamDisk.ps1 shim if present (call the plugin's
    # tools\Manage-BuildRamDisk.ps1 directly instead); leave non-generated custom files untouched.
    $legacyManageShimPath = Join-Path $resolvedShimDir 'Manage-BuildRamDisk.ps1'
    if (Test-Path -LiteralPath $legacyManageShimPath -PathType Leaf) {
        $legacyManageContent = [System.IO.File]::ReadAllText($legacyManageShimPath)
        if ($legacyManageContent -match 'Resolve-CrbShimPluginToolsDir') {
            Remove-Item -LiteralPath $legacyManageShimPath -Force
            Write-Host "Removed legacy Manage-BuildRamDisk.ps1 shim from '$resolvedShimDir'." -ForegroundColor Yellow
        }
    }

    Write-Host "Installed AgentTooling forwarding shims in '$resolvedShimDir'." -ForegroundColor Green
}
