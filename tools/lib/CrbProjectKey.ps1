#Requires -Version 5.1
Set-StrictMode -Version Latest

# ==============================================================================
# Unified Stack-Marker Table
# ==============================================================================

# Strict precedence: PlatformIO > Cargo > Meson > CMake > PythonUv > Generic
$script:CrbStackDefinitions = @(
    [pscustomobject]@{
        Stack       = "PlatformIO"
        DisplayName = "PlatformIO"
        Markers     = @("platformio.ini")
        DefaultDir  = ".pio"
    },
    [pscustomobject]@{
        Stack       = "Cargo"
        DisplayName = "Cargo / Rust"
        Markers     = @("Cargo.toml")
        DefaultDir  = "target"
    },
    [pscustomobject]@{
        Stack       = "Meson"
        DisplayName = "Meson"
        Markers     = @("meson.build")
        DefaultDir  = "builddir"
    },
    [pscustomobject]@{
        Stack       = "CMake"
        DisplayName = "CMake"
        Markers     = @("CMakeLists.txt")
        DefaultDir  = "build"
    },
    [pscustomobject]@{
        Stack       = "PythonUv"
        DisplayName = "Python / uv"
        Markers     = @("pyproject.toml", "uv.lock", "requirements.txt")
        DefaultDir  = ".venv"
    }
)

function Get-ProjectPrimaryBuildStack {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectRoot
    )

    $normRoot = Resolve-NormalizedPath -Path $ProjectRoot

    foreach ($def in $script:CrbStackDefinitions) {
        $matched = $false
        foreach ($marker in $def.Markers) {
            if ([System.IO.File]::Exists((Join-CrbPath $normRoot $marker))) {
                $matched = $true
                break
            }
        }
        if (-not $matched) {
            continue
        }

        if ($def.Stack -eq "PlatformIO") {
            $pioIni = Join-CrbPath $normRoot "platformio.ini"
            $hasFs = [System.IO.Directory]::Exists((Join-CrbPath $normRoot "data"))
            if (-not $hasFs) {
                try {
                    $iniContent = [System.IO.File]::ReadAllText($pioIni)
                    if ($iniContent -match '(?m)^\s*board_build\.filesystem\s*=') {
                        $hasFs = $true
                    }
                }
                catch {}
            }
            return [pscustomobject]@{
                Stack              = "PlatformIO"
                DisplayName        = $def.DisplayName
                HasFilesystem      = $hasFs
                HasPyprojectOrLock = $false
            }
        }

        if ($def.Stack -eq "PythonUv") {
            $hasPyprojectOrLock = [System.IO.File]::Exists((Join-CrbPath $normRoot "pyproject.toml")) -or
                                  [System.IO.File]::Exists((Join-CrbPath $normRoot "uv.lock"))
            return [pscustomobject]@{
                Stack              = "PythonUv"
                DisplayName        = $def.DisplayName
                HasFilesystem      = $false
                HasPyprojectOrLock = $hasPyprojectOrLock
            }
        }

        return [pscustomobject]@{
            Stack              = $def.Stack
            DisplayName        = $def.DisplayName
            HasFilesystem      = $false
            HasPyprojectOrLock = $false
        }
    }

    return [pscustomobject]@{
        Stack              = "Generic"
        DisplayName        = "Custom / Generic"
        HasFilesystem      = $false
        HasPyprojectOrLock = $false
    }
}

function Get-StackDefaultBuildDirs {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectRoot
    )

    $normRoot = Resolve-NormalizedPath -Path $ProjectRoot
    $dirs = New-Object System.Collections.Generic.List[string]
    foreach ($def in $script:CrbStackDefinitions) {
        if ([string]::IsNullOrWhiteSpace([string]$def.DefaultDir)) {
            continue
        }
        foreach ($marker in $def.Markers) {
            if ([System.IO.File]::Exists((Join-CrbPath $normRoot $marker))) {
                $dirs.Add($def.DefaultDir)
                break
            }
        }
    }
    return [string[]]$dirs.ToArray()
}

# ==============================================================================
# Uniform Depth-2 Project Keying & Worktree Collision Disambiguation
# ==============================================================================

function Get-ProjectRamBuildRoot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectKey,

        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot
    )

    $normRoot = Resolve-RamDiskRoot -RamDiskRoot $RamDiskRoot
    $buildsDir = Join-CrbPath $normRoot "builds"
    return (Join-CrbPath $buildsDir $ProjectKey)
}

function Test-WorktreeEntryCollides {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$StoredSourcePath = "",

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$StoredGitCommonDir = "",

        [Parameter(Mandatory = $true)]
        [string]$CurrentProjectRoot,

        [Parameter(Mandatory = $true)]
        [string]$CurrentGitCommonDir
    )

    $normStoredSrc = ""
    if (-not [string]::IsNullOrWhiteSpace($StoredSourcePath)) {
        try { $normStoredSrc = Resolve-NormalizedPath -Path $StoredSourcePath } catch { $normStoredSrc = $StoredSourcePath.Trim() }
    }

    $normStoredCommon = ""
    if (-not [string]::IsNullOrWhiteSpace($StoredGitCommonDir)) {
        try { $normStoredCommon = Resolve-NormalizedPath -Path $StoredGitCommonDir } catch { $normStoredCommon = $StoredGitCommonDir.Trim() }
    }

    if (-not [string]::IsNullOrWhiteSpace($normStoredCommon)) {
        if (-not $normStoredCommon.Equals($CurrentGitCommonDir, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
        if ((-not [string]::IsNullOrWhiteSpace($normStoredSrc)) -and
            (-not $normStoredSrc.Equals($CurrentProjectRoot, [System.StringComparison]::OrdinalIgnoreCase))) {
            return $true
        }
        return $false
    }

    # Legacy pre-v1.2.0 entries lacking gitCommonDir: fall back to sourcePath-only matching
    if (-not [string]::IsNullOrWhiteSpace($normStoredSrc)) {
        return (-not $normStoredSrc.Equals($CurrentProjectRoot, [System.StringComparison]::OrdinalIgnoreCase))
    }

    return $false
}

function Resolve-WorktreeProjectKey {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$SafeRepo,

        [Parameter(Mandatory = $true)]
        [string]$SafeWorktreeId,

        [Parameter(Mandatory = $true)]
        [string]$ProjectRoot,

        [Parameter(Mandatory = $true)]
        [string]$GitCommonDir,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$RamDiskRoot = ""
    )

    $baseKey = [System.IO.Path]::Combine($SafeRepo, $SafeWorktreeId)
    $disambigPrefix = "$baseKey-"
    $disambigHash = Get-Sha256Hex8 -Text ("$GitCommonDir|$ProjectRoot".ToLowerInvariant())
    $disambigKey = [System.IO.Path]::Combine($SafeRepo, "$SafeWorktreeId-$disambigHash")

    $effectiveRamRoot = ""
    if (-not [string]::IsNullOrWhiteSpace($RamDiskRoot)) {
        try {
            $effectiveRamRoot = Resolve-RamDiskRoot -RamDiskRoot $RamDiskRoot
        }
        catch {
            $effectiveRamRoot = ""
        }
    }
    else {
        try {
            $ramCfg = Resolve-ActiveRamConfig
            if (($null -ne $ramCfg) -and $ramCfg.IsActive -and (-not [string]::IsNullOrWhiteSpace([string]$ramCfg.RamRoot))) {
                $effectiveRamRoot = [string]$ramCfg.RamRoot
            }
        }
        catch {
            $effectiveRamRoot = ""
        }
    }

    $projectsMap = $null
    try {
        $store = Read-CrbProjects
        if ($null -ne $store) {
            $projectsMap = $store.projects
        }
    }
    catch {
        $projectsMap = $null
    }

    # 1. Sticky check: if this exact worktree already has a disambiguated entry (<safeRepo>\<safeWtId>-*)
    # in projects.json, keep that key even if the original colliding worktree was later removed.
    if ($null -ne $projectsMap) {
        foreach ($pk in $projectsMap.Keys) {
            $pkStr = [string]$pk
            if (-not $pkStr.StartsWith($disambigPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                continue
            }
            $entry = $projectsMap[$pkStr]
            $eSrc = [string](Get-CrbJsonPropertyValue $entry "sourcePath" "")
            $eCommon = [string](Get-CrbJsonPropertyValue $entry "gitCommonDir" "")
            if ([string]::IsNullOrWhiteSpace($eSrc)) {
                continue
            }
            $normESrc = try { Resolve-NormalizedPath -Path $eSrc } catch { $eSrc.Trim() }
            if (-not $normESrc.Equals($ProjectRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
                continue
            }
            if (-not [string]::IsNullOrWhiteSpace($eCommon)) {
                $normECommon = try { Resolve-NormalizedPath -Path $eCommon } catch { $eCommon.Trim() }
                if (-not $normECommon.Equals($GitCommonDir, [System.StringComparison]::OrdinalIgnoreCase)) {
                    continue
                }
            }
            return [pscustomobject]@{
                ProjectKey     = $pkStr
                Disambiguated  = $true
                DisplaySuffix  = $pkStr.Substring($baseKey.Length)
                CollidingWith  = $null
            }
        }
    }

    # 2. Collision check against projects.json canonical key (<safeRepo>\<safeWtId>)
    $collidingSource = $null
    if (($null -ne $projectsMap) -and $projectsMap.Contains($baseKey)) {
        $baseEntry = $projectsMap[$baseKey]
        $bSrc = [string](Get-CrbJsonPropertyValue $baseEntry "sourcePath" "")
        $bCommon = [string](Get-CrbJsonPropertyValue $baseEntry "gitCommonDir" "")
        if (Test-WorktreeEntryCollides -StoredSourcePath $bSrc -StoredGitCommonDir $bCommon -CurrentProjectRoot $ProjectRoot -CurrentGitCommonDir $GitCommonDir) {
            $collidingSource = if (-not [string]::IsNullOrWhiteSpace($bSrc)) { $bSrc } else { $bCommon }
        }
    }

    # 3. Collision check against mounted <RamRoot>\builds\<safeRepo>\<safeWtId>\.rambuild-meta.json
    if (($null -eq $collidingSource) -and (-not [string]::IsNullOrWhiteSpace($effectiveRamRoot))) {
        try {
            $baseBuildRoot = Get-ProjectRamBuildRoot -ProjectKey $baseKey -RamDiskRoot $effectiveRamRoot
            $metaPath = Join-CrbPath $baseBuildRoot ".rambuild-meta.json"
            if ([System.IO.File]::Exists($metaPath)) {
                $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
                $metaRaw = [System.IO.File]::ReadAllText($metaPath, $utf8NoBom)
                if (-not [string]::IsNullOrWhiteSpace($metaRaw)) {
                    $metaObj = $metaRaw | ConvertFrom-Json
                    if ($null -ne $metaObj) {
                        $mSrc = [string](Get-CrbJsonPropertyValue $metaObj "sourcePath" "")
                        $mCommon = [string](Get-CrbJsonPropertyValue $metaObj "gitCommonDir" "")
                        if (Test-WorktreeEntryCollides -StoredSourcePath $mSrc -StoredGitCommonDir $mCommon -CurrentProjectRoot $ProjectRoot -CurrentGitCommonDir $GitCommonDir) {
                            $collidingSource = if (-not [string]::IsNullOrWhiteSpace($mSrc)) { $mSrc } else { $mCommon }
                        }
                    }
                }
            }
        }
        catch {}
    }

    if ($null -ne $collidingSource) {
        [Console]::Error.WriteLine("[cached-ram-build] Worktree key '$baseKey' collides with '$collidingSource'; disambiguating as '$disambigKey'.")
        return [pscustomobject]@{
            ProjectKey     = $disambigKey
            Disambiguated  = $true
            DisplaySuffix  = "-$disambigHash"
            CollidingWith  = $collidingSource
        }
    }

    return [pscustomobject]@{
        ProjectKey     = $baseKey
        Disambiguated  = $false
        DisplaySuffix  = ""
        CollidingWith  = $null
    }
}

function Resolve-GitProjectContext {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ResolvedInput,

        [Parameter(Mandatory = $false)]
        [string]$RamDiskRoot = ""
    )

    $gitExe = Get-GitCommandPath
    if ([string]::IsNullOrWhiteSpace($gitExe)) {
        return $null
    }

    $rpRes = Invoke-CrbGit -RepoPath $ResolvedInput -GitArgs @("rev-parse", "--is-inside-work-tree", "--show-toplevel", "--git-dir", "--git-common-dir") -AllowFailure
    $rpLines = @($rpRes.Lines | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" })
    if ($rpRes.ExitCode -ne 0 -or $rpLines.Count -ne 4 -or $rpLines[0] -ne "true") {
        return $null
    }

    $projectRoot = Resolve-NormalizedPath -Path ($rpLines[1] -replace '/', '\')
    $rawGitDir = $rpLines[2] -replace '/', '\'
    $gitDirFull = if ([System.IO.Path]::IsPathRooted($rawGitDir)) {
        Resolve-NormalizedPath -Path $rawGitDir
    }
    else {
        Resolve-NormalizedPath -Path (Join-CrbPath $ResolvedInput $rawGitDir)
    }

    $rawCommonDir = $rpLines[3] -replace '/', '\'
    $gitCommonDir = if ([System.IO.Path]::IsPathRooted($rawCommonDir)) {
        Resolve-NormalizedPath -Path $rawCommonDir
    }
    else {
        Resolve-NormalizedPath -Path (Join-CrbPath $ResolvedInput $rawCommonDir)
    }

    $isLinkedWt = (-not $gitDirFull.Equals($gitCommonDir, [System.StringComparison]::OrdinalIgnoreCase)) -and
                  ($gitDirFull -match '(?:^|\\)worktrees\\([^\\]+)$')

    if ($isLinkedWt) {
        $wtIdLeaf = $Matches[1]
        $porcRes = Invoke-CrbGit -RepoPath $projectRoot -GitArgs @("worktree", "list", "--porcelain") -AllowFailure
        $mainWtPath = $null
        if ($porcRes.ExitCode -eq 0) {
            foreach ($line in $porcRes.Lines) {
                if ($line.StartsWith("worktree ")) {
                    $mainWtPath = Resolve-NormalizedPath -Path ($line.Substring(9).Trim() -replace '/', '\')
                    break
                }
            }
        }
        if ([string]::IsNullOrWhiteSpace($mainWtPath)) {
            $commonLeaf = [System.IO.Path]::GetFileName($gitCommonDir)
            $mainWtPath = if ($commonLeaf -eq ".git") {
                Resolve-NormalizedPath -Path ([System.IO.Path]::GetDirectoryName($gitCommonDir))
            }
            else {
                $gitCommonDir
            }
        }

        $repoName = [System.IO.Path]::GetFileName($mainWtPath)
        if ([string]::IsNullOrWhiteSpace($repoName)) { $repoName = "repo" }
        $safeRepo = ConvertTo-SafeRamSegment -Name $repoName -Fallback "repo"
        $safeWorktreeId = ConvertTo-SafeRamSegment -Name $wtIdLeaf -Fallback "worktree"

        $wtKeyRes = Resolve-WorktreeProjectKey `
            -SafeRepo $safeRepo `
            -SafeWorktreeId $safeWorktreeId `
            -ProjectRoot $projectRoot `
            -GitCommonDir $gitCommonDir `
            -RamDiskRoot $RamDiskRoot

        return [pscustomobject]@{
            Kind            = "git-worktree"
            IsCentral       = $false
            ProjectRoot     = $projectRoot
            CentralPath     = $mainWtPath
            GitCommonDir    = $gitCommonDir
            RepoName        = $repoName
            WorktreeId      = $wtIdLeaf
            SafeRepo        = $safeRepo
            SafeWorktreeId  = $safeWorktreeId
            SafePoolProject = if ($wtKeyRes.Disambiguated) { "$safeRepo-" + (Get-Sha256Hex8 -Text ($gitCommonDir.ToLowerInvariant())) } else { $safeRepo }
            ProjectKey      = $wtKeyRes.ProjectKey
            DisplayId       = if ($wtKeyRes.Disambiguated) { "$safeWorktreeId$($wtKeyRes.DisplaySuffix)" } else { $safeWorktreeId }
        }
    }

    $repoName = [System.IO.Path]::GetFileName($projectRoot)
    if ([string]::IsNullOrWhiteSpace($repoName)) { $repoName = "repo" }
    $safeRepo = ConvertTo-SafeRamSegment -Name $repoName -Fallback "repo"
    $hash8 = Get-Sha256Hex8 -Text ($projectRoot.ToLowerInvariant())
    return [pscustomobject]@{
        Kind            = "git-repo"
        IsCentral       = $true
        ProjectRoot     = $projectRoot
        CentralPath     = $projectRoot
        GitCommonDir    = $gitCommonDir
        RepoName        = $repoName
        WorktreeId      = $null
        SafeRepo        = $safeRepo
        SafeWorktreeId  = $null
        SafePoolProject = "$safeRepo-$hash8"
        ProjectKey      = ([System.IO.Path]::Combine("_projects", ("$safeRepo-$hash8")))
        DisplayId       = $safeRepo
    }
}

function Get-ProjectRamContext {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $false)]
        [string]$RamDiskRoot = ""
    )

    $resolvedInput = Resolve-NormalizedPath -Path $Path
    if (-not [System.IO.Directory]::Exists($resolvedInput)) {
        throw "Project path '$resolvedInput' does not exist or is not a directory."
    }

    $gitInfo = Resolve-GitProjectContext -ResolvedInput $resolvedInput -RamDiskRoot $RamDiskRoot
    $isGit = ($null -ne $gitInfo)
    if ($isGit) {
        $kind = $gitInfo.Kind
        $isCentral = $gitInfo.IsCentral
        $projectRoot = $gitInfo.ProjectRoot
        $centralPath = $gitInfo.CentralPath
        $gitCommonDir = $gitInfo.GitCommonDir
        $repoName = $gitInfo.RepoName
        $worktreeId = $gitInfo.WorktreeId
        $safeRepo = $gitInfo.SafeRepo
        $safeWorktreeId = $gitInfo.SafeWorktreeId
        $safePoolProject = $gitInfo.SafePoolProject
        $projectKey = $gitInfo.ProjectKey
        $displayId = $gitInfo.DisplayId
    }
    else {
        $kind = "folder"
        $isCentral = $false
        $projectRoot = $resolvedInput
        $centralPath = $null
        $gitCommonDir = $null
        $folderLeaf = [System.IO.Path]::GetFileName($resolvedInput)
        if ([string]::IsNullOrWhiteSpace($folderLeaf)) {
            $folderLeaf = ($resolvedInput.TrimEnd(':', '\', '/') + "-root")
        }
        $repoName = $folderLeaf
        $safeName = ConvertTo-SafeRamSegment -Name $folderLeaf -Fallback "project"
        $safeRepo = $safeName
        $worktreeId = $null
        $safeWorktreeId = $null
        $hash8 = Get-Sha256Hex8 -Text ($resolvedInput.ToLowerInvariant())
        $projectKey = [System.IO.Path]::Combine("_projects", ("$safeName-$hash8"))
        $safePoolProject = "$safeName-$hash8"
        $displayId = $safeName
    }

    $ramBuildRoot = if (-not [string]::IsNullOrWhiteSpace($RamDiskRoot)) {
        Get-ProjectRamBuildRoot -ProjectKey $projectKey -RamDiskRoot $RamDiskRoot
    }
    else {
        $null
    }

    return [pscustomobject]@{
        Kind               = $kind
        IsGit              = $isGit
        IsCentral          = $isCentral
        ProjectRoot        = $projectRoot
        WorktreeRoot       = $projectRoot
        CentralPath        = $centralPath
        GitCommonDir       = $gitCommonDir
        Name               = $repoName
        RepoName           = $repoName
        WorktreeId         = $worktreeId
        SafeRepo           = $safeRepo
        SafeWorktreeId     = $safeWorktreeId
        SafePoolProject    = $safePoolProject
        ProjectKey         = $projectKey
        DisplayId          = $displayId
        RamBuildRoot       = $ramBuildRoot
        GitConfigBuildDirs = $null
        CachedBuildDirs    = $null
        CachedBuildDirsMap = @{}
    }
}

# ==============================================================================
# Build Directory Validation & Cached Git Discovery
# ==============================================================================

function Resolve-SafeRelativeBuildDir {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RelativePath
    )

    $raw = $RelativePath.Trim()
    if ([string]::IsNullOrWhiteSpace($raw)) {
        throw "Build directory path cannot be empty."
    }

    $norm = $raw -replace '/', '\'
    while ($norm.StartsWith(".\")) {
        $norm = $norm.Substring(2)
    }
    $norm = $norm.TrimEnd('\')

    if ([string]::IsNullOrWhiteSpace($norm) -or $norm -eq ".") {
        throw "Invalid build directory '$RelativePath': cannot refer to project root."
    }
    if ($norm.Contains(':') -or [System.IO.Path]::IsPathRooted($norm) -or $norm.StartsWith("\")) {
        throw "Invalid build directory '$RelativePath': must be a relative path inside the project."
    }

    $segments = $norm.Split('\')
    $normSegments = New-Object System.Collections.Generic.List[string]
    foreach ($seg in $segments) {
        $segTrim = $seg.Trim()
        if ([string]::IsNullOrWhiteSpace($segTrim) -or $segTrim -eq "." -or $segTrim -eq "..") {
            throw "Invalid build directory '$RelativePath': path traversal or empty segments are not allowed."
        }
        if ($segTrim -ieq ".git" -or ($segTrim.TrimEnd('.', ' ') -ieq ".git")) {
            throw "Invalid build directory '$RelativePath': '.git' directory segments are not allowed."
        }
        $normSegments.Add($segTrim)
    }

    return ($normSegments -join '\')
}

function Get-ProjectGitConfigBuildDirs {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$ProjectContext,

        [Parameter(Mandatory = $false)]
        [switch]$ForceRefresh
    )

    if (-not [bool]$ProjectContext.IsGit) {
        return [string[]]@()
    }

    $cacheProp = $ProjectContext.PSObject.Properties["GitConfigBuildDirs"]
    if ((-not $ForceRefresh) -and ($null -ne $cacheProp) -and ($null -ne $cacheProp.Value)) {
        return [string[]]@($cacheProp.Value)
    }

    $gitExe = Get-GitCommandPath
    if ([string]::IsNullOrWhiteSpace($gitExe)) {
        return [string[]]@()
    }

    $rawDirs = New-Object System.Collections.Generic.List[string]
    $normRoot = if (-not [string]::IsNullOrWhiteSpace([string]$ProjectContext.ProjectRoot)) {
        Resolve-NormalizedPath -Path $ProjectContext.ProjectRoot
    }
    else {
        ""
    }

    $configPathsToCheck = New-Object System.Collections.Generic.List[string]
    if ((-not [string]::IsNullOrWhiteSpace($normRoot)) -and [System.IO.Directory]::Exists($normRoot)) {
        $configPathsToCheck.Add($normRoot)
    }
    if ($ProjectContext.CentralPath -and
        (-not [string]::IsNullOrWhiteSpace([string]$ProjectContext.CentralPath)) -and
        (-not $ProjectContext.CentralPath.Equals($normRoot, [System.StringComparison]::OrdinalIgnoreCase)) -and
        [System.IO.Directory]::Exists($ProjectContext.CentralPath)) {
        $configPathsToCheck.Add($ProjectContext.CentralPath)
    }

    $hasWorktreeConfig = $false
    foreach ($cfgRepo in $configPathsToCheck) {
        $cfgRes = Invoke-CrbGit -RepoPath $cfgRepo -GitArgs @("config", "--get-regexp", "^(rambuild\.builddir|worktree\.builddir|extensions\.worktreeconfig)$") -AllowFailure
        if ($cfgRes.ExitCode -eq 0) {
            foreach ($line in $cfgRes.Lines) {
                if ($line -match '^(\S+)\s+(.+)$') {
                    $key = $Matches[1].ToLowerInvariant()
                    $val = $Matches[2].Trim()
                    if ($key -eq 'extensions.worktreeconfig') {
                        if ($val -ieq 'true') { $hasWorktreeConfig = $true }
                    }
                    elseif (-not [string]::IsNullOrWhiteSpace($val)) {
                        $rawDirs.Add($val)
                    }
                }
            }
        }
        if ($cfgRepo.Equals($normRoot, [System.StringComparison]::OrdinalIgnoreCase) -and
            ([string]$ProjectContext.Kind -eq 'git-worktree') -and
            (-not $hasWorktreeConfig) -and
            (-not [string]::IsNullOrWhiteSpace([string]$ProjectContext.GitCommonDir))) {
            break
        }
    }

    $resultArr = [string[]]$rawDirs.ToArray()
    if ($null -ne $cacheProp) {
        $cacheProp.Value = $resultArr
    }
    else {
        $ProjectContext | Add-Member -NotePropertyName "GitConfigBuildDirs" -NotePropertyValue $resultArr -Force
    }
    return $resultArr
}

function Assert-SafeBuildDirs {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$BuildDirs = @(),

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$ExtraDefaultBuildDirs = @(),

        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [psobject]$ProjectContext = $null,

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$GitConfigBuildDirs = $null
    )

    foreach ($d in @($BuildDirs)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$d)) {
            Resolve-SafeRelativeBuildDir -RelativePath ([string]$d) | Out-Null
        }
    }
    foreach ($ed in @($ExtraDefaultBuildDirs)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$ed)) {
            Resolve-SafeRelativeBuildDir -RelativePath ([string]$ed) | Out-Null
        }
    }

    $cfgDirs = $null
    if ($PSBoundParameters.ContainsKey('GitConfigBuildDirs') -and ($null -ne $GitConfigBuildDirs)) {
        $cfgDirs = $GitConfigBuildDirs
    }
    elseif ($null -ne $ProjectContext) {
        $cfgDirs = Get-ProjectGitConfigBuildDirs -ProjectContext $ProjectContext
    }

    if ($null -ne $cfgDirs) {
        foreach ($cfgDir in @($cfgDirs)) {
            if (-not [string]::IsNullOrWhiteSpace([string]$cfgDir)) {
                Resolve-SafeRelativeBuildDir -RelativePath ([string]$cfgDir) | Out-Null
            }
        }
    }
}

function Test-PathHasTrackedGitFiles {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectRoot,

        [Parameter(Mandatory = $true)]
        [string]$RelativePath
    )

    $gitExe = Get-GitCommandPath
    if ([string]::IsNullOrWhiteSpace($gitExe)) {
        return $false
    }

    $gitRel = $RelativePath -replace '\\', '/'
    $res = Invoke-CrbGit -RepoPath $ProjectRoot -GitArgs @("ls-files", "--", $gitRel) -AllowFailure
    return ($res.ExitCode -eq 0 -and (-not [string]::IsNullOrWhiteSpace($res.Text)))
}

function Get-ProjectBuildDirs {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$ProjectContext,

        [Parameter(Mandatory = $false)]
        [string[]]$ExtraBuildDirs = @(),

        [Parameter(Mandatory = $false)]
        [string[]]$ExtraDefaultBuildDirs = @(),

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$GitConfigBuildDirs = $null,

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$CachedBuildDirs = $null,

        [Parameter(Mandatory = $false)]
        [switch]$ForceRefresh
    )

    if ($PSBoundParameters.ContainsKey('CachedBuildDirs') -and ($null -ne $CachedBuildDirs) -and (-not $ForceRefresh)) {
        return [string[]]@($CachedBuildDirs)
    }

    $cacheKey = ((@($ExtraBuildDirs) | ForEach-Object { [string]$_ }) -join "`0") + "`1" +
                ((@($ExtraDefaultBuildDirs) | ForEach-Object { [string]$_ }) -join "`0")

    $mapProp = $ProjectContext.PSObject.Properties["CachedBuildDirsMap"]
    if ((-not $ForceRefresh) -and ($null -ne $mapProp) -and ($mapProp.Value -is [System.Collections.IDictionary]) -and $mapProp.Value.Contains($cacheKey)) {
        return [string[]]@($mapProp.Value[$cacheKey])
    }

    $normRoot = Resolve-NormalizedPath -Path $ProjectContext.ProjectRoot
    $isGit = [bool]$ProjectContext.IsGit
    $gitExe = if ($isGit) { Get-GitCommandPath } else { $null }

    $candidates = New-Object System.Collections.Generic.List[object]

    # 1. Explicit CLI build dirs
    foreach ($dir in @($ExtraBuildDirs)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$dir)) {
            $candidates.Add([pscustomobject]@{ Raw = [string]$dir; Source = "cli" })
        }
    }

    # 2. Local git config (rambuild.buildDir + worktree.buildDir)
    $resolvedGitCfgDirs = if ($PSBoundParameters.ContainsKey('GitConfigBuildDirs') -and ($null -ne $GitConfigBuildDirs)) {
        $GitConfigBuildDirs
    }
    else {
        Get-ProjectGitConfigBuildDirs -ProjectContext $ProjectContext -ForceRefresh:$ForceRefresh
    }
    foreach ($cfgDir in @($resolvedGitCfgDirs)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$cfgDir)) {
            $candidates.Add([pscustomobject]@{ Raw = [string]$cfgDir; Source = "config" })
        }
    }

    # 3. Unified stack-marker auto-detection + ExtraDefaultBuildDirs
    $autoCandidates = New-Object System.Collections.Generic.List[string]
    foreach ($stackDir in @(Get-StackDefaultBuildDirs -ProjectRoot $normRoot)) {
        $autoCandidates.Add($stackDir)
    }
    foreach ($ed in @($ExtraDefaultBuildDirs)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$ed)) {
            $autoCandidates.Add(([string]$ed).Trim())
        }
    }

    foreach ($autoDir in $autoCandidates) {
        $safeAuto = Resolve-SafeRelativeBuildDir -RelativePath $autoDir
        if ($isGit -and (-not [string]::IsNullOrWhiteSpace($gitExe))) {
            $gitDirCheck = ($safeAuto -replace '\\', '/') + "/"
            $ignRes = Invoke-CrbGit -RepoPath $normRoot -GitArgs @("check-ignore", "-q", $gitDirCheck) -AllowFailure
            if ($ignRes.ExitCode -eq 0) {
                $candidates.Add([pscustomobject]@{ Raw = $safeAuto; Source = "auto" })
            }
        }
        else {
            $candidates.Add([pscustomobject]@{ Raw = $safeAuto; Source = "auto" })
        }
    }

    # Validate & deduplicate
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $validated = New-Object System.Collections.Generic.List[string]

    foreach ($c in $candidates) {
        $safeRel = Resolve-SafeRelativeBuildDir -RelativePath $c.Raw
        if ($seen.Contains($safeRel)) {
            continue
        }

        if ($isGit -and (Test-PathHasTrackedGitFiles -ProjectRoot $normRoot -RelativePath $safeRel)) {
            if ($c.Source -eq "auto") {
                continue
            }
            throw "Refusing to redirect build directory '$safeRel' (from $($c.Source)): path contains tracked Git files."
        }

        [void]$seen.Add($safeRel)
        $validated.Add($safeRel)
    }

    # Drop nested duplicates if a parent dir is already redirected
    $finalDirs = New-Object System.Collections.Generic.List[string]
    foreach ($dir in $validated) {
        $hasParent = $false
        foreach ($other in $validated) {
            if ($dir.Equals($other, [System.StringComparison]::OrdinalIgnoreCase)) {
                continue
            }
            if ($dir.StartsWith(($other + "\"), [System.StringComparison]::OrdinalIgnoreCase)) {
                $hasParent = $true
                break
            }
        }
        if (-not $hasParent) {
            $finalDirs.Add($dir)
        }
    }

    $resultArr = [string[]]$finalDirs.ToArray()
    if ($null -ne $mapProp -and ($mapProp.Value -is [System.Collections.IDictionary])) {
        $mapProp.Value[$cacheKey] = $resultArr
    }
    else {
        $newMap = @{ $cacheKey = $resultArr }
        $ProjectContext | Add-Member -NotePropertyName "CachedBuildDirsMap" -NotePropertyValue $newMap -Force
    }

    $cachedProp = $ProjectContext.PSObject.Properties["CachedBuildDirs"]
    if ($null -ne $cachedProp) {
        $cachedProp.Value = $resultArr
    }
    else {
        $ProjectContext | Add-Member -NotePropertyName "CachedBuildDirs" -NotePropertyValue $resultArr -Force
    }

    return $resultArr
}
