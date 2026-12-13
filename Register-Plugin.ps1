#Requires -Version 5.1
<#
.SYNOPSIS
    Installs or updates cached-ram-build in Antigravity's global plugins directory.

.DESCRIPTION
    By default, copies a complete, self-contained plugin bundle (manifest, README,
    assets, tools, skill, and sidecar manager/UI) into
    `$HOME\.gemini\config\plugins\cached-ram-build` and stamps
    `sidecars\manager\sidecar.json` (UTF-8 without BOM) with
    `CACHED_RAM_BUILD_SYNCED_AT`.

    Pass `-LinkSource` during active development in a worktree to point `sidecar.json`
    directly at this checkout's `sidecars/manager/main.mjs` and create an NTFS
    directory junction for `tools/` so edits take effect immediately.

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
    [switch]$InstallAgentToolingShims,

    [Parameter(Mandatory = $false)]
    [string]$AgentToolingDir = (Join-Path $HOME 'Documents\AgentTooling')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$srcRoot = (Resolve-Path -LiteralPath (Split-Path -Parent $MyInvocation.MyCommand.Path)).Path
$regDir = [System.IO.Path]::GetFullPath($PluginRoot)
$sameLocation = $srcRoot.TrimEnd('\', '/').Equals($regDir.TrimEnd('\', '/'), [System.StringComparison]::OrdinalIgnoreCase)

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$utf8Bom = New-Object System.Text.UTF8Encoding($true)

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

if (-not $sameLocation) {
    $sidecarFiles = @('package.json', 'main.mjs', 'index.html', 'styles.css', 'app.js')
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
    $requiredSourceRelPaths.Add('tools\Elevated-AimProvisioner.ps1') | Out-Null

    if ($LinkSource) {
        $requiredSourceRelPaths.Add('sidecars\manager\main.mjs') | Out-Null
    }
    else {
        foreach ($f in $sidecarFiles) {
            $requiredSourceRelPaths.Add("sidecars\manager\$f") | Out-Null
        }
    }

    foreach ($rel in $requiredSourceRelPaths) {
        $fullSrc = Join-Path $srcRoot $rel
        if (-not (Test-Path -LiteralPath $fullSrc -PathType Leaf)) {
            throw "Required plugin source file not found: $fullSrc"
        }
    }

    $dirsToEnsure = @(
        $regDir,
        (Join-Path $regDir 'assets'),
        (Join-Path $regDir 'skills\cached-ram-build'),
        (Join-Path $regDir 'sidecars\manager')
    )
    foreach ($d in $dirsToEnsure) {
        if (-not (Test-Path -LiteralPath $d -PathType Container)) {
            New-Item -ItemType Directory -Path $d -Force | Out-Null
        }
    }

    Copy-Item -LiteralPath (Join-Path $srcRoot 'plugin.json') -Destination (Join-Path $regDir 'plugin.json') -Force
    if (Test-Path -LiteralPath (Join-Path $srcRoot 'README.md') -PathType Leaf) {
        Copy-Item -LiteralPath (Join-Path $srcRoot 'README.md') -Destination (Join-Path $regDir 'README.md') -Force
    }

    $srcAssetsDir = Join-Path $srcRoot 'assets'
    if (Test-Path -LiteralPath $srcAssetsDir -PathType Container) {
        $destAssetsDir = Join-Path $regDir 'assets'
        Get-ChildItem -LiteralPath $srcAssetsDir -File | ForEach-Object {
            Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $destAssetsDir $_.Name) -Force
        }
    }

    Copy-Item -LiteralPath (Join-Path $srcRoot 'skills\cached-ram-build\SKILL.md') -Destination (Join-Path $regDir 'skills\cached-ram-build\SKILL.md') -Force

    $srcToolsDir = Join-Path $srcRoot 'tools'
    $destToolsDir = Join-Path $regDir 'tools'

    if ($LinkSource) {
        Remove-DirOrJunctionSafe -TargetPath $destToolsDir
        New-Item -ItemType Junction -Path $destToolsDir -Target $srcToolsDir | Out-Null

        $normSrcRoot = $srcRoot -replace '\\', '/'
        $sidecarArgs = @("$normSrcRoot/sidecars/manager/main.mjs")
        $targetDesc = "$normSrcRoot/sidecars/manager/main.mjs (linked)"
    }
    else {
        if (Test-Path -LiteralPath $destToolsDir) {
            $destToolsItem = Get-Item -LiteralPath $destToolsDir -Force
            if (($destToolsItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                [System.IO.Directory]::Delete($destToolsDir, $false)
            }
        }
        if (-not (Test-Path -LiteralPath $destToolsDir -PathType Container)) {
            New-Item -ItemType Directory -Path $destToolsDir -Force | Out-Null
        }
        Get-ChildItem -LiteralPath $srcToolsDir -File | ForEach-Object {
            Copy-Item -LiteralPath $_.FullName -Destination (Join-Path $destToolsDir $_.Name) -Force
        }

        foreach ($f in $sidecarFiles) {
            Copy-Item -LiteralPath (Join-Path $srcRoot "sidecars\manager\$f") -Destination (Join-Path $regDir "sidecars\manager\$f") -Force
        }
        $sidecarArgs = @('main.mjs')
        $targetDesc = (Join-Path $regDir 'sidecars\manager\main.mjs') + ' (self-contained)'
    }

    $srcSidecarPath = Join-Path $srcRoot 'sidecars\manager\sidecar.json'
    $sidecarEnv = [ordered]@{}
    $displayName = 'Cached RAM Build'
    $description = 'Manage dynamic AIM NTFS RAMDisk, pooled ccache/libdeps caches, project build junctions, and external plugin RAMDisk consumers.'
    $viewTitle = 'Cached RAM Build'
    $viewPath = '/'
    $viewEntrypoint = 'SIDECAR_UI_ENTRYPOINT_AUX_PANE'

    if (Test-Path -LiteralPath $srcSidecarPath -PathType Leaf) {
        $srcSidecarJson = [System.IO.File]::ReadAllText($srcSidecarPath, (New-Object System.Text.UTF8Encoding($false, $true)))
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
    [System.IO.File]::WriteAllText($regSidecarPath, ($sidecarObj | ConvertTo-Json -Depth 6) + "`n", $utf8NoBom)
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

    $helperHeader = @'
function Resolve-CrbShimPluginToolsDir {
    $candidates = @(
        (Join-Path $HOME '.gemini\config\plugins\cached-ram-build\tools')
    )
    foreach ($cand in $candidates) {
        if (Test-Path -LiteralPath $cand -PathType Container) {
            return $cand
        }
    }
    throw "Registered 'cached-ram-build' tools directory not found under '$HOME\.gemini\config\plugins\cached-ram-build\tools'."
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

    [Parameter(Mandatory = `$true, ValueFromRemainingArguments = `$true)]
    [string[]]`$Command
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

`$cmdArgs = @(`$Command)
if (`$cmdArgs.Count -eq 0 -or `$cmdArgs[0] -ne '--') {
    `$cmdArgs = @('--') + `$cmdArgs
}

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
    [string]`$RamDiskRoot = ""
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

. `$targetScript @forward
"@

    $manageShim = @"
#Requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory = `$false)]
    [switch]`$Attach,

    [Parameter(Mandatory = `$false)]
    [switch]`$Migrate,

    [Parameter(Mandatory = `$false)]
    [switch]`$Prune,

    [Parameter(Mandatory = `$false)]
    [switch]`$Detach,

    [Parameter(Mandatory = `$false)]
    [Alias('ProjectPath')]
    [string]`$WorktreePath = "",

    [Parameter(Mandatory = `$false)]
    [string[]]`$BuildDirs = @(),

    [Parameter(Mandatory = `$false)]
    [string]`$RamDiskRoot = "",

    [Parameter(Mandatory = `$false)]
    [Alias('SearchRoots')]
    [string[]]`$CentralRoot = @()
)

Set-StrictMode -Version Latest
`$ErrorActionPreference = "Stop"

$helperHeader

`$toolsDir = Resolve-CrbShimPluginToolsDir
`$targetScript = Join-Path `$toolsDir 'Manage-BuildRamDisk.ps1'

`$forward = @{}
if (`$Attach) { `$forward['Attach'] = `$true }
if (`$Migrate) { `$forward['Migrate'] = `$true }
if (`$Prune) { `$forward['Prune'] = `$true }
if (`$Detach) { `$forward['Detach'] = `$true }
if (`$PSBoundParameters.ContainsKey('WorktreePath') -and -not [string]::IsNullOrWhiteSpace(`$WorktreePath)) {
    `$forward['ProjectPath'] = Resolve-CrbShimProjectPath -InputPath `$WorktreePath
}
if (`$PSBoundParameters.ContainsKey('BuildDirs')) { `$forward['BuildDirs'] = `$BuildDirs }
if (`$PSBoundParameters.ContainsKey('RamDiskRoot')) { `$forward['RamDiskRoot'] = `$RamDiskRoot }
if (`$PSBoundParameters.ContainsKey('CentralRoot') -and @(`$CentralRoot).Count -gt 0) { `$forward['SearchRoots'] = `$CentralRoot }

& `$targetScript @forward
"@

    [System.IO.File]::WriteAllText((Join-Path $resolvedShimDir 'Invoke-ProjectBuild.ps1'), ($invokeShim -replace "`r?`n", "`r`n"), $utf8Bom)
    [System.IO.File]::WriteAllText((Join-Path $resolvedShimDir 'Enter-BuildEnv.ps1'), ($enterShim -replace "`r?`n", "`r`n"), $utf8Bom)
    [System.IO.File]::WriteAllText((Join-Path $resolvedShimDir 'Manage-BuildRamDisk.ps1'), ($manageShim -replace "`r?`n", "`r`n"), $utf8Bom)
    Write-Host "Installed AgentTooling forwarding shims in '$resolvedShimDir'." -ForegroundColor Green
}
