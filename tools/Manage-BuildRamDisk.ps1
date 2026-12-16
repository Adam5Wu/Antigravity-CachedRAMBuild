#Requires -Version 5.1
<#
.SYNOPSIS
    Maintenance CLI for the Cached RAM Build layout: inspect status (default, read-only), attach/migrate junctions, prune orphaned build trees, or cleanly detach junctions.

.DESCRIPTION
    Resolves RamDiskRoot dynamically from config.json (respecting Dormant mode unless -RamDiskRoot is passed)
    and unions tracked projects from projects.json with discovered Git worktrees and mounted <RamRoot>\builds\.

    Default (no action switches — strictly read-only):
      - Reports RAMDisk state, mount status, free/total space, builds/cache/plugins/temp usage,
        project junction health (live vs. dangling), live .build-locks\ count, and any orphaned build trees.

    -Attach (optionally with -Migrate):
      - Attaches missing build-directory junctions (and heals dangling targets) on active projects,
        writes .rambuild-meta.json, upserts projects.json, and writes/refreshes "!! Manual Build Readme !!.md".
      - Pass -Migrate to move non-empty SSD build dirs onto the active RAMDisk.

    -Prune:
      - Deletes orphaned <RamRoot>\builds\<lvl1>\<lvl2> directories that no longer match any existing project
        and have no live .build-locks\ (preserves cache\ and plugins\).

    -Detach:
      - Cleanly unlinks all RAMDisk-targeted junctions and removes "!! Manual Build Readme !!.md" across
        existing projects without touching source files (works in Dormant or unmounted states; blocked by live locks).

.EXAMPLE
    & "...\Manage-BuildRamDisk.ps1"

.EXAMPLE
    & "...\Manage-BuildRamDisk.ps1" -Prune

.EXAMPLE
    & "...\Manage-BuildRamDisk.ps1" -Attach -Migrate

.EXAMPLE
    & "...\Manage-BuildRamDisk.ps1" -Detach -ProjectPath "."
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory = $false)]
    [switch]$Attach,

    [Parameter(Mandatory = $false)]
    [switch]$Migrate,

    [Parameter(Mandatory = $false)]
    [switch]$Prune,

    [Parameter(Mandatory = $false)]
    [switch]$Detach,

    [Parameter(Mandatory = $false)]
    [Alias('WorktreePath')]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$ProjectPath = "",

    [Parameter(Mandatory = $false)]
    [AllowEmptyCollection()]
    [AllowEmptyString()]
    [AllowNull()]
    [string[]]$BuildDirs = @(),

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$RamDiskRoot = "",

    [Parameter(Mandatory = $false)]
    [Alias('CentralRoot')]
    [AllowEmptyCollection()]
    [AllowEmptyString()]
    [AllowNull()]
    [string[]]$SearchRoots = @(),

    [Parameter(Mandatory = $false)]
    [switch]$PassThru
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if ($Migrate -and (-not $Attach)) {
    throw "-Migrate can only be used together with -Attach."
}
if ($Detach -and ($Attach -or $Prune -or $Migrate)) {
    throw "-Detach cannot be combined with -Attach, -Migrate, or -Prune."
}

. (Join-Path $PSScriptRoot "_RamBuildCommon.ps1")

if (-not [string]::IsNullOrWhiteSpace($ProjectPath)) {
    $ProjectPath = Resolve-CrbCallerPath -Path $ProjectPath -ExplicitlyBound:$true -ParameterName "ProjectPath"
}
else {
    $ProjectPath = ""
}

$resolvedSearchRootsList = New-Object System.Collections.Generic.List[string]
if ($null -ne $SearchRoots) {
    foreach ($sr in @($SearchRoots)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$sr)) {
            $resolvedSearchRootsList.Add((Resolve-CrbCallerPath -Path ([string]$sr) -ExplicitlyBound:$true -ParameterName "SearchRoots"))
        }
    }
}
[string[]]$SearchRoots = [string[]]$resolvedSearchRootsList.ToArray()

$ramCfg = Resolve-ActiveRamConfig -RamDiskRoot $RamDiskRoot
$targetRamRoot = $ramCfg.RamRoot
$extraDefaultDirs = @($ramCfg.ExtraDefaultBuildDirs)
Assert-SafeBuildDirs -BuildDirs $BuildDirs -ExtraDefaultBuildDirs $extraDefaultDirs
$candidateDirs = @($BuildDirs) + $extraDefaultDirs

function Get-ManagedProjectTargets {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$FilterProjectPath = "",

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$TargetRamRoot = "",

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$SearchRootPaths = @(),

        [Parameter(Mandatory = $true)]
        [System.Collections.IDictionary]$ProjectsMap
    )

    $byKey = New-Object 'System.Collections.Generic.Dictionary[string, object]' ([System.StringComparer]::OrdinalIgnoreCase)

    $addResolvedProject = {
        param(
            [string]$PathToResolve,
            [bool]$FromSearchOrMount = $false
        )
        if ([string]::IsNullOrWhiteSpace($PathToResolve) -or (-not [System.IO.Directory]::Exists($PathToResolve))) {
            return
        }
        try {
            $ramArg = if (-not [string]::IsNullOrWhiteSpace($TargetRamRoot)) { $TargetRamRoot } else { "" }
            $ctx = Get-ProjectRamContext -Path $PathToResolve -RamDiskRoot $ramArg
            if ($byKey.ContainsKey($ctx.ProjectKey)) {
                return
            }
            $stackInfo = Get-ProjectPrimaryBuildStack -ProjectRoot $ctx.ProjectRoot
            $inJson = $ProjectsMap.Contains($ctx.ProjectKey)
            $entryRam = $null
            $entryHist = [string[]]@()
            if ($inJson) {
                $je = $ProjectsMap[$ctx.ProjectKey]
                $entryRam = Get-CrbJsonPropertyValue $je "ramRoot" $null
                $entryHist = [string[]]@(
                    foreach ($hr in @(Get-CrbJsonPropertyValue $je "historicalRamRoots" @())) {
                        if (-not [string]::IsNullOrWhiteSpace([string]$hr)) { [string]$hr }
                    }
                )
            }

            $byKey[$ctx.ProjectKey] = [pscustomobject]@{
                ProjectKey         = $ctx.ProjectKey
                ProjectRoot        = $ctx.ProjectRoot
                Kind               = $ctx.Kind
                Name               = $ctx.Name
                WorktreeId         = $ctx.WorktreeId
                Exists             = $true
                Context            = $ctx
                Stack              = $stackInfo.Stack
                InProjectsJson     = $inJson
                RamRoot            = if ($null -ne $entryRam) { [string]$entryRam } else { $null }
                HistoricalRamRoots = $entryHist
            }
        }
        catch {}
    }

    if (-not [string]::IsNullOrWhiteSpace($FilterProjectPath)) {
        & $addResolvedProject $FilterProjectPath $false
        return [object[]]@($byKey.Values)
    }

    $gitExe = Get-GitCommandPath
    $discoverWorktreesFromGit = {
        param([string]$RepoPath)
        if ([string]::IsNullOrWhiteSpace($gitExe) -or [string]::IsNullOrWhiteSpace($RepoPath) -or (-not [System.IO.Directory]::Exists($RepoPath))) {
            return
        }
        $porc = Invoke-CrbGit -RepoPath $RepoPath -GitArgs @("worktree", "list", "--porcelain") -AllowFailure
        if ($porc.ExitCode -ne 0) {
            return
        }
        foreach ($line in @($porc.Lines)) {
            if ($line.StartsWith("worktree ")) {
                $wtPathRaw = ($line.Substring(9).Trim()) -replace '/', '\'
                if (-not [string]::IsNullOrWhiteSpace($wtPathRaw) -and [System.IO.Directory]::Exists($wtPathRaw)) {
                    try {
                        $wtCtx = Get-ProjectRamContext -Path $wtPathRaw -RamDiskRoot ($(if (-not [string]::IsNullOrWhiteSpace($TargetRamRoot)) { $TargetRamRoot } else { "" }))
                        if ($wtCtx.Kind -eq "git-worktree") {
                            & $addResolvedProject $wtCtx.ProjectRoot $true
                        }
                    }
                    catch {}
                }
            }
        }
    }

    # 1. All entries from projects.json
    foreach ($pk in $ProjectsMap.Keys) {
        $je = $ProjectsMap[$pk]
        $src = [string](Get-CrbJsonPropertyValue $je "sourcePath" "")
        $kind = [string](Get-CrbJsonPropertyValue $je "kind" "folder")
        $entryRam = Get-CrbJsonPropertyValue $je "ramRoot" $null
        $entryHist = [string[]]@(
            foreach ($hr in @(Get-CrbJsonPropertyValue $je "historicalRamRoots" @())) {
                if (-not [string]::IsNullOrWhiteSpace([string]$hr)) { [string]$hr }
            }
        )

        if ((-not [string]::IsNullOrWhiteSpace($src)) -and [System.IO.Directory]::Exists($src)) {
            & $addResolvedProject $src $false
            if ($kind -in @("git-worktree", "git-repo")) {
                & $discoverWorktreesFromGit $src
            }
        }
        else {
            if (-not $byKey.ContainsKey([string]$pk)) {
                $byKey[[string]$pk] = [pscustomobject]@{
                    ProjectKey         = [string]$pk
                    ProjectRoot        = $src
                    Kind               = $kind
                    Name               = [string](Get-CrbJsonPropertyValue $je "name" "")
                    WorktreeId         = Get-CrbJsonPropertyValue $je "worktreeId" $null
                    Exists             = $false
                    Context            = $null
                    Stack              = [string](Get-CrbJsonPropertyValue $je "stack" "Generic")
                    InProjectsJson     = $true
                    RamRoot            = if ($null -ne $entryRam) { [string]$entryRam } else { $null }
                    HistoricalRamRoots = $entryHist
                }
            }
        }
    }

    # 2. Optional -SearchRoots / -CentralRoot
    foreach ($sRoot in @($SearchRootPaths)) {
        if ([string]::IsNullOrWhiteSpace([string]$sRoot)) { continue }
        $normSearch = $null
        try { $normSearch = Resolve-NormalizedPath -Path ([string]$sRoot) } catch { continue }
        if (-not [System.IO.Directory]::Exists($normSearch)) { continue }

        $rootInfo = New-Object System.IO.DirectoryInfo($normSearch)
        foreach ($child in $rootInfo.GetDirectories()) {
            # Linked worktrees registered inside central repos
            $wtMetaRoot = Join-CrbPath $child.FullName ".git\worktrees"
            if ([System.IO.Directory]::Exists($wtMetaRoot)) {
                $wtMetaInfo = New-Object System.IO.DirectoryInfo($wtMetaRoot)
                foreach ($wtEntry in $wtMetaInfo.GetDirectories()) {
                    $gitdirFile = Join-CrbPath $wtEntry.FullName "gitdir"
                    if (-not [System.IO.File]::Exists($gitdirFile)) { continue }
                    $rawGitFile = ([System.IO.File]::ReadAllText($gitdirFile)).Trim() -replace '/', '\'
                    if ([string]::IsNullOrWhiteSpace($rawGitFile)) { continue }
                    $wtDir = [System.IO.Path]::GetDirectoryName($rawGitFile)
                    if (-not [string]::IsNullOrWhiteSpace($wtDir) -and [System.IO.Directory]::Exists($wtDir)) {
                        & $addResolvedProject $wtDir $true
                    }
                }
            }
            # Linked worktree directly inside a workspace search root (has a .git file)
            $dotGitPath = Join-CrbPath $child.FullName ".git"
            if ([System.IO.File]::Exists($dotGitPath)) {
                & $addResolvedProject $child.FullName $true
            }
        }
    }

    # 3. Current PWD if inside a Git repo (discover linked worktrees; also include current repo if it's a git repo)
    if (-not [string]::IsNullOrWhiteSpace($gitExe)) {
        $loc = Get-Location
        if (($null -ne $loc) -and ($null -ne $loc.Provider) -and ($loc.Provider.Name -eq "FileSystem")) {
            $pwdPath = if (-not [string]::IsNullOrWhiteSpace($loc.ProviderPath)) { $loc.ProviderPath } else { $loc.Path }
            if ((-not [string]::IsNullOrWhiteSpace($pwdPath)) -and [System.IO.Directory]::Exists($pwdPath)) {
                $insideRes = Invoke-CrbGit -RepoPath $pwdPath -GitArgs @("rev-parse", "--is-inside-work-tree") -AllowFailure
                if ($insideRes.ExitCode -eq 0 -and $insideRes.Text -eq "true") {
                    & $discoverWorktreesFromGit $pwdPath
                    $topRes = Invoke-CrbGit -RepoPath $pwdPath -GitArgs @("rev-parse", "--show-toplevel") -AllowFailure
                    if ($topRes.ExitCode -eq 0 -and (-not [string]::IsNullOrWhiteSpace($topRes.Text))) {
                        $topWin = ($topRes.Text -replace '/', '\')
                        if ([System.IO.Directory]::Exists($topWin)) {
                            & $addResolvedProject $topWin $true
                        }
                    }
                }
            }
        }
    }

    # 4. Mounted <RamRoot>\builds\ scan (.rambuild-meta.json)
    if ((-not [string]::IsNullOrWhiteSpace($TargetRamRoot)) -and (Test-RamDiskAvailable -RamDiskRoot $TargetRamRoot -CheckWritable $false)) {
        $buildsRoot = Join-CrbPath $TargetRamRoot "builds"
        if ([System.IO.Directory]::Exists($buildsRoot)) {
            $buildsInfo = New-Object System.IO.DirectoryInfo($buildsRoot)
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            foreach ($lvl1 in $buildsInfo.GetDirectories()) {
                if ($lvl1.Name -match '\.tmp\.') { continue }
                foreach ($lvl2 in $lvl1.GetDirectories()) {
                    if ($lvl2.Name -match '\.tmp\.') { continue }
                    $metaFile = Join-CrbPath $lvl2.FullName ".rambuild-meta.json"
                    if ([System.IO.File]::Exists($metaFile)) {
                        try {
                            $metaObj = [System.IO.File]::ReadAllText($metaFile, $utf8NoBom) | ConvertFrom-Json
                            $src = [string](Get-CrbJsonPropertyValue $metaObj "sourcePath" "")
                            if ((-not [string]::IsNullOrWhiteSpace($src)) -and [System.IO.Directory]::Exists($src)) {
                                & $addResolvedProject $src $true
                            }
                        }
                        catch {}
                    }
                }
            }
        }
    }

    return [object[]]@($byKey.Values)
}

function Get-OrphanRamBuildTrees {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$TargetRamRoot,

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowNull()]
        [object[]]$Projects = @()
    )

    $orphans = New-Object System.Collections.Generic.List[object]
    $buildsRoot = Join-CrbPath $TargetRamRoot "builds"
    if (-not [System.IO.Directory]::Exists($buildsRoot)) {
        return @()
    }

    $activeKeySet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    if ($null -ne $Projects) {
        foreach ($p in @($Projects)) {
            if (($null -ne $p) -and $p.Exists) {
                [void]$activeKeySet.Add($p.ProjectKey)
            }
        }
    }

    $buildsInfo = New-Object System.IO.DirectoryInfo($buildsRoot)
    foreach ($lvl1 in $buildsInfo.GetDirectories()) {
        if ($lvl1.Name -match '\.tmp\.') { continue }
        foreach ($lvl2 in $lvl1.GetDirectories()) {
            if ($lvl2.Name -match '\.tmp\.') { continue }
            $key = [System.IO.Path]::Combine($lvl1.Name, $lvl2.Name)
            if (-not $activeKeySet.Contains($key)) {
                $orphans.Add([pscustomobject]@{
                    ProjectKey = $key
                    FullPath   = $lvl2.FullName
                    ParentPath = $lvl1.FullName
                    Bytes      = (Get-DirectoryTreeBytesSafe -Path $lvl2.FullName)
                })
            }
        }
    }

    return $orphans.ToArray()
}

$projectsStore = Read-CrbProjects
$projectsMap = $projectsStore.projects
$allProjects = @(Get-ManagedProjectTargets -FilterProjectPath $ProjectPath -TargetRamRoot ([string]$targetRamRoot) -SearchRootPaths $SearchRoots -ProjectsMap $projectsMap)
$existingProjects = @($allProjects | Where-Object { $_.Exists })

foreach ($proj in $existingProjects) {
    if ($null -ne $proj.Context) {
        Assert-SafeBuildDirs -ProjectContext $proj.Context
    }
}

# ==============================================================================
# Mode 1: Read-Only Status (default)
# ==============================================================================
if ((-not $Attach) -and (-not $Prune) -and (-not $Detach)) {
    $mounted = if (-not [string]::IsNullOrWhiteSpace([string]$targetRamRoot)) {
        Test-RamDiskAvailable -RamDiskRoot $targetRamRoot -CheckWritable $false
    }
    else {
        $false
    }

    $totalMB = $null
    $freeMB = $null
    $buildsMB = 0.0
    $cacheMB = 0.0
    $pluginsMB = 0.0
    $tempMB = 0.0

    if ($mounted) {
        try {
            $pathRoot = [System.IO.Path]::GetPathRoot($targetRamRoot)
            if (-not [string]::IsNullOrWhiteSpace($pathRoot)) {
                $drive = New-Object System.IO.DriveInfo($pathRoot)
                if ($drive.IsReady) {
                    $totalMB = [math]::Round($drive.TotalSize / 1MB, 1)
                    $freeMB = [math]::Round($drive.AvailableFreeSpace / 1MB, 1)
                }
            }
        }
        catch {}

        $buildsMB = [math]::Round((Get-DirectoryTreeBytesSafe -Path (Join-CrbPath $targetRamRoot "builds")) / 1MB, 1)
        $cacheMB = [math]::Round((Get-DirectoryTreeBytesSafe -Path (Join-CrbPath $targetRamRoot "cache")) / 1MB, 1)
        $pluginsMB = [math]::Round((Get-DirectoryTreeBytesSafe -Path (Join-CrbPath $targetRamRoot "plugins")) / 1MB, 1)
        $tempMB = [math]::Round((Get-DirectoryTreeBytesSafe -Path (Join-CrbPath $targetRamRoot "temp")) / 1MB, 1)
    }

    $liveJunctions = 0
    $danglingJunctions = 0
    $liveLocksCount = 0

    foreach ($proj in $existingProjects) {
        $projExtraRoots = New-Object System.Collections.Generic.List[string]
        if (-not [string]::IsNullOrWhiteSpace([string]$proj.RamRoot)) {
            $projExtraRoots.Add([string]$proj.RamRoot)
        }
        foreach ($hr in @($proj.HistoricalRamRoots)) {
            if (-not [string]::IsNullOrWhiteSpace([string]$hr)) {
                $projExtraRoots.Add([string]$hr)
            }
        }

        $jList = @(Find-ProjectRamJunctions `
            -ProjectRoot $proj.ProjectRoot `
            -RamDiskRoot ([string]$targetRamRoot) `
            -AdditionalRamRoots $projExtraRoots.ToArray() `
            -CandidateRelDirs $candidateDirs `
            -ProjectContext $proj.Context)

        foreach ($j in $jList) {
            if ($j.IsLive) { $liveJunctions++ } else { $danglingJunctions++ }
        }

        if ($mounted) {
            $ramBuildRoot = Get-ProjectRamBuildRoot -ProjectKey $proj.ProjectKey -RamDiskRoot $targetRamRoot
            # Strictly read-only: NEVER pass -PruneDead during Status
            $locks = @(Get-RamBuildLocks -RamBuildRoot $ramBuildRoot)
            $liveLocksCount += $locks.Count
        }
    }

    $orphans = @(if ($mounted -and [string]::IsNullOrWhiteSpace($ProjectPath)) {
        Get-OrphanRamBuildTrees -TargetRamRoot $targetRamRoot -Projects $allProjects
    })
    [int64]$orphanBytes = 0
    foreach ($o in $orphans) {
        $orphanBytes += $o.Bytes
        if ($mounted) {
            $oLocks = @(Get-RamBuildLocks -RamBuildRoot $o.FullPath)
            $liveLocksCount += $oLocks.Count
        }
    }
    $orphanMB = [math]::Round($orphanBytes / 1MB, 1)

    if ($ramCfg.IsDormant -and (-not $ramCfg.IsOverride)) {
        Write-Host "==> Cached RAM Build status: DORMANT (no RAMDisk active; builds pass through to SSD)" -ForegroundColor DarkGray
    }
    elseif ($mounted) {
        $spaceStr = if (($null -ne $freeMB) -and ($null -ne $totalMB)) { "${freeMB} MB free / ${totalMB} MB total" } else { "mounted" }
        Write-Host "==> RAMDisk '$targetRamRoot' status ($spaceStr, state=$($ramCfg.State))" -ForegroundColor Cyan
        Write-Host "    Usage     : builds=${buildsMB} MB | cache=${cacheMB} MB | plugins=${pluginsMB} MB | temp=${tempMB} MB" -ForegroundColor DarkGray
    }
    else {
        $reason = if (-not [string]::IsNullOrWhiteSpace([string]$ramCfg.BlockingReason)) { $ramCfg.BlockingReason } else { "NOT MOUNTED" }
        Write-Host "==> RAMDisk '$targetRamRoot' status: $reason" -ForegroundColor Yellow
    }

    Write-Host "    Projects  : $($existingProjects.Count) active | junctions: $liveJunctions live, $danglingJunctions dangling | live locks: $liveLocksCount" -ForegroundColor DarkGray
    if ($orphans.Count -gt 0) {
        Write-Host "    Orphans   : $($orphans.Count) tree(s) (${orphanMB} MB) — run with -Prune to reclaim:" -ForegroundColor Yellow
        foreach ($o in $orphans) {
            $oMB = [math]::Round($o.Bytes / 1MB, 1)
            Write-Host "      - $($o.FullPath) (${oMB} MB)" -ForegroundColor Yellow
        }
    }
    else {
        Write-Host "    Orphans   : 0" -ForegroundColor DarkGray
    }
    Write-Host "    Actions   : -Attach [-Migrate] | -Prune | -Detach" -ForegroundColor DarkGray

    $global:LASTEXITCODE = 0
    if ($PassThru) {
        return [pscustomobject]@{
            Mode              = "Status"
            State             = $ramCfg.State
            IsDormant         = $ramCfg.IsDormant
            RamDiskRoot       = $targetRamRoot
            Available         = $mounted
            TotalMB           = $totalMB
            FreeMB            = $freeMB
            BuildsMB          = $buildsMB
            CacheMB           = $cacheMB
            PluginsMB         = $pluginsMB
            TempMB            = $tempMB
            ProjectsSeen      = $existingProjects.Count
            LiveJunctions     = $liveJunctions
            DanglingJunctions = $danglingJunctions
            LiveLocks         = $liveLocksCount
            OrphanCount       = $orphans.Count
            OrphanMB          = $orphanMB
            OrphanPaths       = @($orphans | ForEach-Object { $_.FullPath })
        }
    }
    return
}

# ==============================================================================
# Mode 2: -Detach (works even in Dormant or when RAMDisk is unmounted)
# ==============================================================================
if ($Detach) {
    if ((-not $ramCfg.IsOverride) -and ($null -ne $ramCfg.PendingJob)) {
        $jobAction = Get-CrbJsonPropertyValue $ramCfg.PendingJob "action" "unknown"
        throw "Cannot -Detach while RAMDisk job '$jobAction' is in progress."
    }

    $detachedCount = 0
    $skippedLockedCount = 0

    foreach ($proj in $existingProjects) {
        $candRootsList = New-Object System.Collections.Generic.List[string]
        $seenRoots = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($r in (@($targetRamRoot) + @($proj.RamRoot) + @($proj.HistoricalRamRoots))) {
            if (-not [string]::IsNullOrWhiteSpace([string]$r)) {
                try {
                    $nr = Normalize-RamDiskRoot -RamDiskRoot ([string]$r)
                    if ($seenRoots.Add($nr)) {
                        $candRootsList.Add($nr)
                    }
                }
                catch {}
            }
        }
        [string[]]$candRoots = [string[]]$candRootsList.ToArray()

        # Hard-lock guard across any mounted candidate RAM roots
        $lockedMsg = $null
        foreach ($cr in $candRoots) {
            if (-not (Test-RamDiskAvailable -RamDiskRoot $cr -CheckWritable $false)) {
                continue
            }
            $ramBuildRoot = Get-ProjectRamBuildRoot -ProjectKey $proj.ProjectKey -RamDiskRoot $cr
            if ([System.IO.Directory]::Exists($ramBuildRoot)) {
                $liveLocks = @(Get-RamBuildLocks -RamBuildRoot $ramBuildRoot -PruneDead)
                if ($liveLocks.Count -gt 0) {
                    $lockDesc = ($liveLocks | ForEach-Object { "$($_.Kind) PID $($_.Pid)" }) -join ", "
                    $lockedMsg = "active RAMDisk lock(s) held ($lockDesc)"
                    break
                }
            }
        }

        if ($null -ne $lockedMsg) {
            if (-not [string]::IsNullOrWhiteSpace($ProjectPath)) {
                throw "Cannot -Detach '$($proj.ProjectRoot)': $lockedMsg."
            }
            Write-Warning "Skipping -Detach for '$($proj.ProjectRoot)': $lockedMsg."
            $skippedLockedCount++
            continue
        }

        $primaryRoot = if ($candRoots.Count -gt 0) { $candRoots[0] } else { "" }
        $junctions = @(Find-ProjectRamJunctions `
            -ProjectRoot $proj.ProjectRoot `
            -RamDiskRoot $primaryRoot `
            -AdditionalRamRoots $candRoots `
            -CandidateRelDirs $candidateDirs `
            -ProjectContext $proj.Context)

        $projDetached = 0
        foreach ($j in $junctions) {
            if (Remove-DirectoryJunction -Path $j.FullPath) {
                $detachedCount++
                $projDetached++
                Write-Host "    Detached junction '$($j.FullPath)' (was -> '$($j.Target)')" -ForegroundColor Yellow
            }
        }

        Remove-ProjectManualBuildReadme -ProjectRoot $proj.ProjectRoot | Out-Null

        if ($proj.InProjectsJson -and ($projDetached -gt 0) -and (-not [string]::IsNullOrWhiteSpace([string]$proj.RamRoot))) {
            Upsert-CrbProjectEntry -ProjectContext $proj.Context -RamRoot ([string]$proj.RamRoot) -JunctionedDirs @() -Stack $proj.Stack | Out-Null
        }
    }

    if ($detachedCount -gt 0) {
        Send-CrbIpcNotify -EventName "projects-change" | Out-Null
    }

    Write-Host "==> Detached $detachedCount RAMDisk junction(s) across $($existingProjects.Count) project(s) (skipped locked: $skippedLockedCount). Source files untouched." -ForegroundColor Green
    $global:LASTEXITCODE = 0
    if ($PassThru) {
        return [pscustomobject]@{
            Mode               = "Detach"
            RamDiskRoot        = $targetRamRoot
            ProjectsSeen       = $existingProjects.Count
            DetachedCount      = $detachedCount
            SkippedLockedCount = $skippedLockedCount
        }
    }
    return
}

# ==============================================================================
# Mode 3: Mutating RAMDisk Modes (-Attach / -Prune)
# ==============================================================================
$modeName = if ($Prune -and $Attach) { "Attach+Prune" } elseif ($Prune) { "Prune" } else { "Attach" }

if (-not $ramCfg.IsActive) {
    if ($ramCfg.IsDormant) {
        Write-Warning "RAMDisk is currently in Dormant mode (no active RAMDisk configured). Configure or adopt a RAMDisk in the Cached RAM Build panel, or pass -RamDiskRoot explicitly. Skipping maintenance action."
    }
    else {
        Write-Warning "$($ramCfg.BlockingReason) Skipping maintenance action."
    }
    $global:LASTEXITCODE = 0
    if ($PassThru) {
        return [pscustomobject]@{
            Mode               = $modeName
            RamDiskRoot        = $targetRamRoot
            Available          = $false
            ProjectsSeen       = $existingProjects.Count
            AttachedCount      = 0
            PrunedCount        = 0
            PrunedMB           = 0.0
            SkippedLockedCount = 0
        }
    }
    return
}

Ensure-RamDiskBaseLayout -RamDiskRoot $targetRamRoot -CcacheMaxSizeMB $ramCfg.CcacheMaxSizeMB | Out-Null

$attachedCount = 0
$prunedCount = 0
$skippedLockedCount = 0
[int64]$prunedBytes = 0

if ($Attach) {
    foreach ($proj in $existingProjects) {
        $res = Ensure-ProjectBuildJunctions `
            -ProjectContext $proj.Context `
            -RamDiskRoot $targetRamRoot `
            -BuildDirs $BuildDirs `
            -ExtraDefaultBuildDirs $extraDefaultDirs `
            -Migrate:$Migrate

        $jDirs = @($res.JunctionedDirs)
        $attachedCount += $jDirs.Count
        if ($jDirs.Count -gt 0) {
            Write-Host ("    Attached [$($proj.ProjectKey)]: {0}" -f ($jDirs -join ", ")) -ForegroundColor Cyan
            Write-ProjectRamMeta -ProjectContext $proj.Context -RamBuildRoot $res.RamBuildRoot -Stack $proj.Stack | Out-Null
            Upsert-CrbProjectEntry -ProjectContext $proj.Context -RamRoot $targetRamRoot -JunctionedDirs $jDirs -Stack $proj.Stack | Out-Null
            if ($ramCfg.GenerateManualReadme) {
                Write-ProjectManualBuildReadme `
                    -ProjectContext $proj.Context `
                    -RedirectedDirs $jDirs `
                    -RamDiskRoot $targetRamRoot `
                    -RamDiskAvailable $true `
                    -PluginToolsDir $PSScriptRoot | Out-Null
            }
            else {
                Remove-ProjectManualBuildReadme -ProjectRoot $proj.ProjectRoot | Out-Null
            }
        }
        else {
            Remove-ProjectManualBuildReadme -ProjectRoot $proj.ProjectRoot | Out-Null
        }
    }
}

if ($Prune) {
    $pruneProjectsMap = if ($Attach) { (Read-CrbProjects).projects } else { $projectsMap }
    $orphanScopeProjects = @(if ([string]::IsNullOrWhiteSpace($ProjectPath)) {
        $allProjects
    }
    else {
        Get-ManagedProjectTargets -FilterProjectPath "" -TargetRamRoot ([string]$targetRamRoot) -SearchRootPaths $SearchRoots -ProjectsMap $pruneProjectsMap
    })
    $orphans = @(Get-OrphanRamBuildTrees -TargetRamRoot $targetRamRoot -Projects $orphanScopeProjects)
    $touchedParents = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($o in $orphans) {
        $liveLocks = @(Get-RamBuildLocks -RamBuildRoot $o.FullPath -PruneDead)
        if ($liveLocks.Count -gt 0) {
            $lockDesc = ($liveLocks | ForEach-Object { "$($_.Kind) PID $($_.Pid)" }) -join ", "
            Write-Warning "Skipping prune of orphan RAMDisk build tree '$($o.FullPath)': active RAMDisk lock(s) held ($lockDesc)."
            $skippedLockedCount++
            continue
        }

        Remove-DirectoryTreeSafe -Path $o.FullPath
        $prunedCount++
        $prunedBytes += $o.Bytes
        [void]$touchedParents.Add($o.ParentPath)
        $oMB = [math]::Round($o.Bytes / 1MB, 1)
        Write-Host "    Pruned orphan RAMDisk build tree '$($o.FullPath)' (${oMB} MB)." -ForegroundColor Yellow

        if ($pruneProjectsMap.Contains($o.ProjectKey)) {
            $pe = $pruneProjectsMap[$o.ProjectKey]
            $peSrc = [string](Get-CrbJsonPropertyValue $pe "sourcePath" "")
            $peRam = [string](Get-CrbJsonPropertyValue $pe "ramRoot" "")
            $srcMissing = [string]::IsNullOrWhiteSpace($peSrc) -or (-not [System.IO.Directory]::Exists($peSrc))
            $ramMatches = $false
            if (-not [string]::IsNullOrWhiteSpace($peRam)) {
                try {
                    $peRamNorm = Normalize-RamDiskRoot -RamDiskRoot $peRam
                    $ramMatches = $peRamNorm.Equals($targetRamRoot, [System.StringComparison]::OrdinalIgnoreCase)
                }
                catch {}
            }
            if ($srcMissing -and $ramMatches) {
                Remove-CrbProjectEntry -ProjectKey $o.ProjectKey | Out-Null
            }
        }
    }

    foreach ($parentPath in $touchedParents) {
        if ([System.IO.Directory]::Exists($parentPath)) {
            $rem = @()
            try { $rem = @([System.IO.Directory]::GetFileSystemEntries($parentPath)) } catch {}
            if ($rem.Count -eq 0) {
                try { [System.IO.Directory]::Delete($parentPath, $false) } catch {}
            }
        }
    }

    if ($prunedCount -eq 0 -and $skippedLockedCount -eq 0) {
        Write-Host "==> No orphaned RAMDisk build trees found under '$(Join-CrbPath $targetRamRoot "builds")'." -ForegroundColor Green
    }

    try {
        if (-not (Test-Path -LiteralPath "Function:\Invoke-PioLibDepsPoolGc")) {
            $pioDepsLib = Join-CrbPath $PSScriptRoot "lib\CrbPioDeps.ps1"
            if ([System.IO.File]::Exists($pioDepsLib)) {
                . $pioDepsLib
            }
        }
        if (Test-Path -LiteralPath "Function:\Invoke-PioLibDepsPoolGc") {
            $prunedPoolGens = Invoke-PioLibDepsPoolGc -RamDiskRoot $targetRamRoot
            if ($prunedPoolGens -gt 0) {
                Write-Host "    Pruned $prunedPoolGens unreferenced pio-libdeps pool generation(s)." -ForegroundColor Yellow
            }
        }
    }
    catch {}
}

if (($attachedCount -gt 0) -or ($prunedCount -gt 0)) {
    Send-CrbIpcNotify -EventName "projects-change" | Out-Null
}

$prunedMB = [math]::Round($prunedBytes / 1MB, 1)
$global:LASTEXITCODE = 0
if ($PassThru) {
    return [pscustomobject]@{
        Mode               = $modeName
        RamDiskRoot        = $targetRamRoot
        Available          = $true
        ProjectsSeen       = $existingProjects.Count
        AttachedCount      = $attachedCount
        PrunedCount        = $prunedCount
        PrunedMB           = $prunedMB
        SkippedLockedCount = $skippedLockedCount
    }
}
