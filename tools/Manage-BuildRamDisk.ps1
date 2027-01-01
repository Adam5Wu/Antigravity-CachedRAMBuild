#Requires -Version 5.1
<#
.SYNOPSIS
    Maintenance CLI for the Cached RAM Build layout: inspect status (default, read-only), attach/migrate junctions, prune orphaned build trees, or cleanly detach junctions.

.DESCRIPTION
    Resolves RamDiskRoot dynamically from config.json (respecting Dormant mode unless -RamDiskRoot is passed)
    and unions tracked projects from projects.json with discovered Git worktrees and mounted <RamRoot>\builds\.

    Default (no action switches or -Status — strictly read-only):
      - Reports RAMDisk state, mount status, free/total space, builds/cache/plugins/temp/tests usage,
        project junction health (live vs. dangling), live .build-locks\ count, active tests\.locks\ count,
        and any orphaned build trees.

    -Attach (optionally with -Migrate):
      - Attaches missing build-directory junctions (and heals dangling targets) on active projects,
        writes .rambuild-meta.json, upserts projects.json, and writes/refreshes <RamBuildRoot>\Manual-Build-Guide.md.
      - Pass -Migrate to move non-empty disk build dirs onto the active RAMDisk.

    -Prune:
      - Deletes orphaned <RamRoot>\builds\<lvl1>\<lvl2> directories that no longer match any existing project
        and have no live .build-locks\ (preserves cache\ and plugins\).

    -Detach:
      - Cleanly unlinks all RAMDisk-targeted junctions across existing projects without touching source files
        (works in Dormant or unmounted states; blocked by live locks).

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
    [switch]$Status,

    [Parameter(Mandatory = $false)]
    [switch]$Attach,

    [Parameter(Mandatory = $false)]
    [switch]$Migrate,

    [Parameter(Mandatory = $false)]
    [switch]$Prune,

    [Parameter(Mandatory = $false)]
    [switch]$Detach,

    [Parameter(Mandatory = $false)]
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
    [AllowEmptyCollection()]
    [AllowEmptyString()]
    [AllowNull()]
    [string[]]$SearchRoots = @(),

    [Parameter(Mandatory = $false)]
    [switch]$PassThru
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if ($Status -and ($Attach -or $Prune -or $Detach -or $Migrate)) {
    throw "-Status cannot be combined with -Attach, -Migrate, -Prune, or -Detach."
}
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

function Add-GitWorktreeDiscoveryTargets {
    [CmdletBinding()]
    param(
        [string]$RepoPath,
        [string]$GitExe,
        [string]$TargetRamRoot,
        [scriptblock]$AddResolvedProject
    )

    if ([string]::IsNullOrWhiteSpace($GitExe) -or [string]::IsNullOrWhiteSpace($RepoPath) -or (-not [System.IO.Directory]::Exists($RepoPath))) {
        return
    }
    $porc = Invoke-CrbGit -RepoPath $RepoPath -GitArgs @("worktree", "list", "--porcelain") -AllowFailure
    if ($porc.ExitCode -ne 0) {
        return
    }
    $ramArg = if (-not [string]::IsNullOrWhiteSpace($TargetRamRoot)) { $TargetRamRoot } else { "" }
    foreach ($line in @($porc.Lines)) {
        if ($line.StartsWith("worktree ")) {
            $wtPathRaw = ($line.Substring(9).Trim()) -replace '/', '\'
            if (-not [string]::IsNullOrWhiteSpace($wtPathRaw) -and [System.IO.Directory]::Exists($wtPathRaw)) {
                try {
                    $wtCtx = Get-ProjectRamContext -Path $wtPathRaw -RamDiskRoot $ramArg
                    if ($wtCtx.Kind -eq "git-worktree") {
                        & $AddResolvedProject $wtCtx.ProjectRoot $true
                    }
                }
                catch {}
            }
        }
    }
}

function Add-SearchRootProjectTargets {
    [CmdletBinding()]
    param(
        [string[]]$SearchRootPaths,
        [scriptblock]$AddResolvedProject
    )

    foreach ($sRoot in @($SearchRootPaths)) {
        if ([string]::IsNullOrWhiteSpace([string]$sRoot)) { continue }
        $normSearch = $null
        try { $normSearch = Resolve-NormalizedPath -Path ([string]$sRoot) } catch { continue }
        if (-not [System.IO.Directory]::Exists($normSearch)) { continue }

        foreach ($child in (New-Object System.IO.DirectoryInfo($normSearch)).GetDirectories()) {
            $wtMetaRoot = Join-CrbPath $child.FullName ".git\worktrees"
            if ([System.IO.Directory]::Exists($wtMetaRoot)) {
                foreach ($wtEntry in (New-Object System.IO.DirectoryInfo($wtMetaRoot)).GetDirectories()) {
                    $gitdirFile = Join-CrbPath $wtEntry.FullName "gitdir"
                    if (-not [System.IO.File]::Exists($gitdirFile)) { continue }
                    $rawGitFile = ([System.IO.File]::ReadAllText($gitdirFile)).Trim() -replace '/', '\'
                    if ([string]::IsNullOrWhiteSpace($rawGitFile)) { continue }
                    $wtDir = [System.IO.Path]::GetDirectoryName($rawGitFile)
                    if (-not [string]::IsNullOrWhiteSpace($wtDir) -and [System.IO.Directory]::Exists($wtDir)) {
                        & $AddResolvedProject $wtDir $true
                    }
                }
            }
            if ([System.IO.File]::Exists((Join-CrbPath $child.FullName ".git"))) {
                & $AddResolvedProject $child.FullName $true
            }
        }
    }
}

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
        param([string]$PathToResolve, [bool]$FromSearchOrMount = $false)
        if ([string]::IsNullOrWhiteSpace($PathToResolve) -or (-not [System.IO.Directory]::Exists($PathToResolve))) { return }
        try {
            $ramArg = if (-not [string]::IsNullOrWhiteSpace($TargetRamRoot)) { $TargetRamRoot } else { "" }
            $ctx = Get-ProjectRamContext -Path $PathToResolve -RamDiskRoot $ramArg
            if ($byKey.ContainsKey($ctx.ProjectKey)) { return }
            $stackInfo = Get-ProjectPrimaryBuildStack -ProjectRoot $ctx.ProjectRoot
            $inJson = $ProjectsMap.Contains($ctx.ProjectKey)
            $entryRam = $null
            $entryHist = [string[]]@()
            if ($inJson) {
                $je = $ProjectsMap[$ctx.ProjectKey]
                $entryRam = Get-AgyPropertyValue $je "ramRoot" $null
                $entryHist = [string[]]@(foreach ($hr in @(Get-AgyPropertyValue $je "historicalRamRoots" @())) { if (-not [string]::IsNullOrWhiteSpace([string]$hr)) { [string]$hr } })
            }
            $byKey[$ctx.ProjectKey] = [pscustomobject]@{
                ProjectKey = $ctx.ProjectKey; ProjectRoot = $ctx.ProjectRoot; Kind = $ctx.Kind; Name = $ctx.Name
                WorktreeId = $ctx.WorktreeId; Exists = $true; Context = $ctx; Stack = $stackInfo.Stack
                InProjectsJson = $inJson; RamRoot = if ($null -ne $entryRam) { [string]$entryRam } else { $null }; HistoricalRamRoots = $entryHist
            }
        }
        catch {}
    }

    if (-not [string]::IsNullOrWhiteSpace($FilterProjectPath)) {
        & $addResolvedProject $FilterProjectPath $false
        return [object[]]@($byKey.Values)
    }

    $gitExe = Get-GitCommandPath
    foreach ($pk in $ProjectsMap.Keys) {
        $je = $ProjectsMap[$pk]
        $src = [string](Get-AgyPropertyValue $je "sourcePath" "")
        $kind = [string](Get-AgyPropertyValue $je "kind" "folder")
        $entryRam = Get-AgyPropertyValue $je "ramRoot" $null
        $entryHist = [string[]]@(foreach ($hr in @(Get-AgyPropertyValue $je "historicalRamRoots" @())) { if (-not [string]::IsNullOrWhiteSpace([string]$hr)) { [string]$hr } })
        if ((-not [string]::IsNullOrWhiteSpace($src)) -and [System.IO.Directory]::Exists($src)) {
            & $addResolvedProject $src $false
            if ($kind -in @("git-worktree", "git-repo")) {
                Add-GitWorktreeDiscoveryTargets -RepoPath $src -GitExe $gitExe -TargetRamRoot $TargetRamRoot -AddResolvedProject $addResolvedProject
            }
        }
        elseif (-not $byKey.ContainsKey([string]$pk)) {
            $byKey[[string]$pk] = [pscustomobject]@{
                ProjectKey = [string]$pk; ProjectRoot = $src; Kind = $kind; Name = [string](Get-AgyPropertyValue $je "name" "")
                WorktreeId = Get-AgyPropertyValue $je "worktreeId" $null; Exists = $false; Context = $null
                Stack = [string](Get-AgyPropertyValue $je "stack" "Generic"); InProjectsJson = $true
                RamRoot = if ($null -ne $entryRam) { [string]$entryRam } else { $null }; HistoricalRamRoots = $entryHist
            }
        }
    }

    Add-SearchRootProjectTargets -SearchRootPaths $SearchRootPaths -AddResolvedProject $addResolvedProject

    if (-not [string]::IsNullOrWhiteSpace($gitExe)) {
        $loc = Get-Location
        if (($null -ne $loc) -and ($null -ne $loc.Provider) -and ($loc.Provider.Name -eq "FileSystem")) {
            $pwdPath = if (-not [string]::IsNullOrWhiteSpace($loc.ProviderPath)) { $loc.ProviderPath } else { $loc.Path }
            if ((-not [string]::IsNullOrWhiteSpace($pwdPath)) -and [System.IO.Directory]::Exists($pwdPath)) {
                $insideRes = Invoke-CrbGit -RepoPath $pwdPath -GitArgs @("rev-parse", "--is-inside-work-tree") -AllowFailure
                if ($insideRes.ExitCode -eq 0 -and $insideRes.Text -eq "true") {
                    Add-GitWorktreeDiscoveryTargets -RepoPath $pwdPath -GitExe $gitExe -TargetRamRoot $TargetRamRoot -AddResolvedProject $addResolvedProject
                    $topRes = Invoke-CrbGit -RepoPath $pwdPath -GitArgs @("rev-parse", "--show-toplevel") -AllowFailure
                    if ($topRes.ExitCode -eq 0 -and (-not [string]::IsNullOrWhiteSpace($topRes.Text))) {
                        $topWin = ($topRes.Text -replace '/', '\')
                        if ([System.IO.Directory]::Exists($topWin)) { & $addResolvedProject $topWin $true }
                    }
                }
            }
        }
    }

    if ((-not [string]::IsNullOrWhiteSpace($TargetRamRoot)) -and (Test-RamDiskAvailable -RamDiskRoot $TargetRamRoot -CheckWritable $false)) {
        $buildsRoot = Join-CrbPath $TargetRamRoot "builds"
        if ([System.IO.Directory]::Exists($buildsRoot)) {
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            foreach ($lvl1 in (New-Object System.IO.DirectoryInfo($buildsRoot)).GetDirectories()) {
                if ($lvl1.Name -match '\.tmp\.') { continue }
                foreach ($lvl2 in $lvl1.GetDirectories()) {
                    if ($lvl2.Name -match '\.tmp\.') { continue }
                    $metaFile = Join-CrbPath $lvl2.FullName ".rambuild-meta.json"
                    if ([System.IO.File]::Exists($metaFile)) {
                        try {
                            $src = [string](Get-AgyPropertyValue ([System.IO.File]::ReadAllText($metaFile, $utf8NoBom) | ConvertFrom-Json) "sourcePath" "")
                            if ((-not [string]::IsNullOrWhiteSpace($src)) -and [System.IO.Directory]::Exists($src)) { & $addResolvedProject $src $true }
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
    $worktreesMB = 0.0
    $pluginsMB = 0.0
    $tempMB = 0.0
    $testsMB = 0.0
    $testLocksCount = 0
    $pinnedTestLocksCount = 0

    if ($mounted) {
        $pathRoot = $null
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
        if (-not [string]::IsNullOrWhiteSpace($pathRoot)) {
            $relSub = $targetRamRoot.Substring($pathRoot.Length).Trim('\', '/')
            $firstSubSeg = if (-not [string]::IsNullOrWhiteSpace($relSub)) { ($relSub -split '[\\/]')[0] } else { "" }
            if (-not $firstSubSeg.Equals("worktrees", [System.StringComparison]::OrdinalIgnoreCase)) {
                $worktreesPath = Join-CrbPath $pathRoot "worktrees"
                if ([System.IO.Directory]::Exists($worktreesPath) -and (-not (Test-IsDirectoryJunction -Path $worktreesPath))) {
                    $worktreesMB = [math]::Round((Get-DirectoryTreeBytesSafe -Path $worktreesPath) / 1MB, 1)
                }
            }
        }
        $pluginsMB = [math]::Round((Get-DirectoryTreeBytesSafe -Path (Join-CrbPath $targetRamRoot "plugins")) / 1MB, 1)
        $tempUserPath = Get-CrbUserTempDir -RamDiskRoot $targetRamRoot
        $tempMB = [math]::Round((Get-DirectoryTreeBytesSafe -Path $tempUserPath) / 1MB, 1)
        $testsUserPath = Get-AgyTestUserTestsDir -RamDiskRoot $targetRamRoot
        $testsMB = [math]::Round((Get-DirectoryTreeBytesSafe -Path $testsUserPath) / 1MB, 1)
        # Strictly read-only: NEVER prune during Status
        $testLocksSnap = Get-AgyTestLocksSnapshot -LocksDir (Get-AgyTestLocksDir -RamDiskRoot $targetRamRoot) -UserTestsDir $testsUserPath
        $testLocks = @($testLocksSnap.LiveLocks)
        $testLocksCount = $testLocks.Count
        $pinnedTestLocksCount = @($testLocks | Where-Object { $_.Pinned }).Count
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
        Write-Host "==> Cached RAM Build status: DORMANT (no RAMDisk active; builds pass through to disk)" -ForegroundColor DarkGray
    }
    elseif ($mounted) {
        $spaceStr = if (($null -ne $freeMB) -and ($null -ne $totalMB)) { "${freeMB} MB free / ${totalMB} MB total" } else { "mounted" }
        Write-Host "==> RAMDisk '$targetRamRoot' status ($spaceStr, state=$($ramCfg.State))" -ForegroundColor Cyan
        Write-Host "    Usage     : builds=${buildsMB} MB | cache=${cacheMB} MB | worktrees=${worktreesMB} MB | plugins=${pluginsMB} MB | temp=${tempMB} MB | tests=${testsMB} MB" -ForegroundColor DarkGray
    }
    else {
        $reason = if (-not [string]::IsNullOrWhiteSpace([string]$ramCfg.BlockingReason)) { $ramCfg.BlockingReason } else { "NOT MOUNTED" }
        Write-Host "==> RAMDisk '$targetRamRoot' status: $reason" -ForegroundColor Yellow
    }

    $testLocksDisplay = if ($pinnedTestLocksCount -gt 0) {
        "$testLocksCount ($pinnedTestLocksCount pinned)"
    }
    else {
        "$testLocksCount"
    }
    Write-Host "    Projects  : $($existingProjects.Count) active | junctions: $liveJunctions live, $danglingJunctions dangling | live locks: $liveLocksCount | test locks: $testLocksDisplay" -ForegroundColor DarkGray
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
            WorktreesMB       = $worktreesMB
            PluginsMB         = $pluginsMB
            TempMB            = $tempMB
            TestsMB           = $testsMB
            ProjectsSeen      = $existingProjects.Count
            LiveJunctions     = $liveJunctions
            DanglingJunctions = $danglingJunctions
            LiveLocks         = $liveLocksCount
            TestLocks         = $testLocksCount
            PinnedTestLocks   = $pinnedTestLocksCount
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
        $jobAction = Get-AgyPropertyValue $ramCfg.PendingJob "action" "unknown"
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
                    $nr = Resolve-RamDiskRoot -RamDiskRoot ([string]$r)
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

        if ($proj.InProjectsJson -and ($projDetached -gt 0) -and (-not [string]::IsNullOrWhiteSpace([string]$proj.RamRoot))) {
            Set-CrbProjectEntry -ProjectContext $proj.Context -RamRoot ([string]$proj.RamRoot) -JunctionedDirs @() -Stack $proj.Stack | Out-Null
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

Initialize-RamDiskBaseLayout -RamDiskRoot $targetRamRoot -CcacheMaxSizeMB $ramCfg.CcacheMaxSizeMB | Out-Null

$attachedCount = 0
$prunedCount = 0
$skippedLockedCount = 0
[int64]$prunedBytes = 0

if ($Attach) {
    foreach ($proj in $existingProjects) {
        $candRootsList = New-Object System.Collections.Generic.List[string]
        [void]$candRootsList.Add($targetRamRoot)
        if (-not [string]::IsNullOrWhiteSpace([string]$proj.RamRoot)) {
            try {
                $normProjRam = Resolve-NormalizedPath -Path ([string]$proj.RamRoot)
                if (-not ($candRootsList -contains $normProjRam)) {
                    [void]$candRootsList.Add($normProjRam)
                }
            }
            catch {}
        }
        [string[]]$candRoots = [string[]]$candRootsList.ToArray()

        $attachOutcome = Invoke-WithProjectBuildMutex -ProjectKey $proj.ProjectKey -DisplayId $proj.Context.DisplayId -ScriptBlock {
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
                return [pscustomobject]@{
                    Skipped   = $true
                    LockedMsg = $lockedMsg
                    Result    = $null
                }
            }

            $res = Initialize-ProjectBuildJunctions `
                -ProjectContext $proj.Context `
                -RamDiskRoot $targetRamRoot `
                -BuildDirs $BuildDirs `
                -ExtraDefaultBuildDirs $extraDefaultDirs `
                -Migrate:$Migrate

            $jDirs = @($res.JunctionedDirs)
            if ($jDirs.Count -gt 0) {
                Write-ProjectRamMeta -ProjectContext $proj.Context -RamBuildRoot $res.RamBuildRoot -Stack $proj.Stack | Out-Null
                Set-CrbProjectEntry -ProjectContext $proj.Context -RamRoot $targetRamRoot -JunctionedDirs $jDirs -Stack $proj.Stack | Out-Null
                Write-ProjectManualBuildGuide `
                    -ProjectContext $proj.Context `
                    -RedirectedDirs $jDirs `
                    -RamDiskRoot $targetRamRoot `
                    -PluginToolsDir $PSScriptRoot | Out-Null
            }

            return [pscustomobject]@{
                Skipped   = $false
                LockedMsg = $null
                Result    = $res
            }
        }

        if ($attachOutcome.Skipped) {
            if (-not [string]::IsNullOrWhiteSpace($ProjectPath)) {
                throw "Cannot -Attach '$($proj.ProjectRoot)': $($attachOutcome.LockedMsg)."
            }
            Write-Warning "Skipping -Attach for '$($proj.ProjectRoot)': $($attachOutcome.LockedMsg)."
            $skippedLockedCount++
            continue
        }

        $jDirs = @($attachOutcome.Result.JunctionedDirs)
        $attachedCount += $jDirs.Count
        if ($jDirs.Count -gt 0) {
            Write-Host ("    Attached [$($proj.ProjectKey)]: {0}" -f ($jDirs -join ", ")) -ForegroundColor Cyan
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
            $peSrc = [string](Get-AgyPropertyValue $pe "sourcePath" "")
            $peRam = [string](Get-AgyPropertyValue $pe "ramRoot" "")
            $srcMissing = [string]::IsNullOrWhiteSpace($peSrc) -or (-not [System.IO.Directory]::Exists($peSrc))
            $ramMatches = $false
            if (-not [string]::IsNullOrWhiteSpace($peRam)) {
                try {
                    $peRamNorm = Resolve-RamDiskRoot -RamDiskRoot $peRam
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
