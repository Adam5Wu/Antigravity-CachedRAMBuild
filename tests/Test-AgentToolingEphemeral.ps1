#Requires -Version 5.1
<#
.SYNOPSIS
    Tests AgentTooling ephemeral RAMDisk worktrees (New-RepoProject.ps1 -Ephemeral, -CopyEnv,
    -Detached, Sync-RepoProject, Complete-RepoProject detached refusal & Remove-RepoProject cleanup).
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$agentToolingDir = $null
foreach ($cand in @(
    $env:AGENT_TOOLING_DIR,
    (Join-Path (Split-Path -Parent $repoRoot) "AgentTooling"),
    (Join-Path $env:USERPROFILE "Documents\AgentTooling")
)) {
    if (-not [string]::IsNullOrWhiteSpace($cand) -and [System.IO.File]::Exists((Join-Path $cand "New-RepoProject.ps1"))) {
        $agentToolingDir = $cand
        break
    }
}
if ([string]::IsNullOrWhiteSpace($agentToolingDir)) {
    $agentToolingDir = Join-Path $env:USERPROFILE "Documents\AgentTooling"
}
$syncScript = Join-Path $agentToolingDir "Sync-RepoProject.ps1"
$newScript = Join-Path $agentToolingDir "New-RepoProject.ps1"
$completeScript = Join-Path $agentToolingDir "Complete-RepoProject.ps1"
$removeScript = Join-Path $agentToolingDir "Remove-RepoProject.ps1"

. (Join-Path $PSScriptRoot "lib\TestConcurrency.ps1")
. (Join-Path $PSScriptRoot "lib\TestAssertions.ps1")
. (Join-Path $PSScriptRoot "lib\TestGitFixtures.ps1")
Initialize-CrbTestCounters

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_atw_eph_" + [Guid]::NewGuid().ToString("N"))
[System.IO.Directory]::CreateDirectory($testRoot) | Out-Null

$savedAppData = $env:ANTIGRAVITY_APP_DATA_DIR
$sharedSubstDrive = $null
$sharedSubstMapped = $false

try {
    foreach ($req in @($syncScript, $newScript, $completeScript, $removeScript)) {
        if (-not [System.IO.File]::Exists($req)) {
            Write-Host "[SKIP] Optional AgentTooling script not found ('$req'; set AGENT_TOOLING_DIR to enable); skipping AgentToolingEphemeral." -ForegroundColor Yellow
            exit 0
        }
    }

    $sharedRoot = Join-Path $testRoot "eph_shared"
    $originBare = Join-Path $sharedRoot "origin.git"
    $seedClone = Join-Path $sharedRoot "seed"
    $centralRoot = Join-Path $sharedRoot "central"
    $centralOrigin = Join-Path $centralRoot "origin"
    $wsRoot = Join-Path $sharedRoot "ws"
    $ramBacking = Join-Path $sharedRoot "ramBacking"
    $isoAppData = Join-Path $sharedRoot "appData"
    $crbDataDir = Join-Path $isoAppData "sidecar_data\cached-ram-build\manager\data"
    foreach ($d in @($sharedRoot, $centralRoot, $wsRoot, $ramBacking, $crbDataDir)) {
        [System.IO.Directory]::CreateDirectory($d) | Out-Null
    }

    Invoke-GitStrict @("init", "--bare", $originBare) | Out-Null
    Invoke-GitStrict @("init", $seedClone) | Out-Null
    Invoke-GitStrict @("-C", $seedClone, "checkout", "-b", "dev") | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $seedClone "README.md"), "dev`n", $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $seedClone ".gitignore"), ".env.local`n", $utf8NoBom)
    Invoke-GitStrict @("-C", $seedClone, "add", "README.md", ".gitignore") | Out-Null
    Invoke-GitStrict @("-C", $seedClone, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-m", "init dev") | Out-Null
    Invoke-GitStrict @("-C", $seedClone, "remote", "add", "origin", $originBare) | Out-Null
    Invoke-GitStrict @("-C", $seedClone, "push", "-u", "origin", "dev") | Out-Null
    Invoke-GitStrict @("-C", $originBare, "symbolic-ref", "HEAD", "refs/heads/dev") | Out-Null
    Invoke-GitStrict @("clone", $originBare, $centralOrigin) | Out-Null

    $sharedSubstDrive = New-TestSubstDrive -BackingPath $ramBacking
    $sharedSubstMapped = $true
    Write-TestConfig -ConfigPath (Join-Path $crbDataDir "config.json") -State "active" -DriveLetter $sharedSubstDrive
    $env:ANTIGRAVITY_APP_DATA_DIR = $isoAppData

    Assert-Test "1. New-RepoProject.ps1: -Ephemeral -CopyEnv & Sync-RepoProject" {
        [System.IO.File]::WriteAllText((Join-Path $centralOrigin ".env.local"), "SECRET=1`n", $utf8NoBom)
        $wtEph = Join-Path $wsRoot "wt-eph"
        $resEph = & $newScript -Repo $originBare -Project "wt-eph" -ProjectPath $wtEph -CentralRoot $centralRoot -Ephemeral -CopyEnv
        Assert-True ([bool]$resEph.Ephemeral) "Expected Ephemeral = true"
        Assert-Equal ([bool]$resEph.Detached) $false "Expected branched -Ephemeral to have Detached = false"
        Assert-Equal $resEph.Branch "proj/wt-eph" "Expected branched -Ephemeral on proj/wt-eph"
        Assert-True ([System.IO.File]::Exists((Join-Path $wtEph ".env.local"))) "-Ephemeral -CopyEnv must copy .env.local into ephemeral worktree"
        Remove-Item -LiteralPath (Join-Path $wtEph ".env.local") -Force
        Remove-Item -LiteralPath (Join-Path $centralOrigin ".env.local") -Force

        [System.IO.File]::WriteAllText((Join-Path $wtEph "ephem_sync_fix.txt"), "fix`n", $utf8NoBom)
        Invoke-GitStrict @("-C", $wtEph, "add", "ephem_sync_fix.txt") | Out-Null
        Invoke-GitStrict @("-C", $wtEph, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-m", "ephem fix") | Out-Null
        $syncOut = & $syncScript -WorktreePath $wtEph
        Assert-True ([bool]$syncOut) "Sync-RepoProject must succeed on branched -Ephemeral worktree"
        & $removeScript -WorktreePath $wtEph | Out-Null
        Assert-True ($null -eq (Get-Item -LiteralPath $wtEph -Force -ErrorAction SilentlyContinue)) "Workspace junction must be removed after Remove-RepoProject on -Ephemeral worktree"
    }

    Assert-Test "2. New-RepoProject.ps1: -Ephemeral -Detached creation, refusal on Complete & cleanup" {
        $wtDet = Join-Path $wsRoot "wt-det"
        $resDet = & $newScript -Repo $originBare -Project "wt-det" -ProjectPath $wtDet -CentralRoot $centralRoot -Ephemeral -Detached
        Assert-True ([bool]$resDet.Ephemeral) "Expected Ephemeral = true for -Ephemeral -Detached"
        Assert-True ([bool]$resDet.Detached) "Expected Detached = true for -Ephemeral -Detached"
        Assert-Equal $resDet.Branch "(detached)" "Expected Branch = (detached) for -Ephemeral -Detached"
        Assert-Throws { & $completeScript -WorktreePath $wtDet -Message "nope" } "Refusing to complete detached-HEAD worktree" "Complete-RepoProject must refuse detached-HEAD worktree"

        & $removeScript -WorktreePath $wtDet | Out-Null
        Assert-True ($null -eq (Get-Item -LiteralPath $wtDet -Force -ErrorAction SilentlyContinue)) "Detached -Ephemeral workspace junction must be removed"
    }

    Assert-Test "3. New-RepoProject.ps1: eagerly creates <RamBuildRoot>\Manual-Build-Guide.md when junctions exist & never writes legacy readme or .git/info/exclude" {
        $excludePath = Join-Path $centralOrigin ".git\info\exclude"
        $excludeBefore = if ([System.IO.File]::Exists($excludePath)) { [System.IO.File]::ReadAllText($excludePath) } else { "" }

        $wtGuideStd = Join-Path $wsRoot "wt-guide-std"
        $resStd = & $newScript -Repo $originBare -Project "wt-guide-std" -ProjectPath $wtGuideStd -CentralRoot $centralRoot -BuildDirs @("build")
        Assert-True (@($resStd.JunctionedDirs) -contains "build") "Expected build junction on standard worktree when -BuildDirs @('build') is passed"
        Assert-True (-not [string]::IsNullOrWhiteSpace([string]$resStd.RamBuildRoot)) "Expected RamBuildRoot to be returned"
        $stdGuidePath = Join-Path ([string]$resStd.RamBuildRoot) "Manual-Build-Guide.md"
        Assert-True ([System.IO.File]::Exists($stdGuidePath)) "Expected eager Manual-Build-Guide.md at '$stdGuidePath' before any build runs"
        $stdGuideText = [System.IO.File]::ReadAllText($stdGuidePath)
        Assert-True ($stdGuideText -match 'Set-Location -LiteralPath ') "Manual-Build-Guide.md must use Set-Location -LiteralPath"
        Assert-True (-not [System.IO.File]::Exists((Join-Path $wtGuideStd "!! Manual Build Readme !!.md"))) "Standard worktree must never receive !! Manual Build Readme !!.md"
        & $removeScript -WorktreePath $wtGuideStd | Out-Null

        $wtGuideEph = Join-Path $wsRoot "wt-guide-eph"
        $resGuideEph = & $newScript -Repo $originBare -Project "wt-guide-eph" -ProjectPath $wtGuideEph -CentralRoot $centralRoot -Ephemeral -BuildDirs @("build")
        Assert-True (@($resGuideEph.JunctionedDirs) -contains "build") "Expected build junction on -Ephemeral worktree when -BuildDirs @('build') is passed"
        Assert-True (-not [string]::IsNullOrWhiteSpace([string]$resGuideEph.RamBuildRoot)) "Expected RamBuildRoot to be returned for -Ephemeral worktree"
        $ephGuidePath = Join-Path ([string]$resGuideEph.RamBuildRoot) "Manual-Build-Guide.md"
        Assert-True ([System.IO.File]::Exists($ephGuidePath)) "Expected eager Manual-Build-Guide.md at '$ephGuidePath' before any build runs"
        Assert-True (-not [System.IO.File]::Exists((Join-Path $wtGuideEph "!! Manual Build Readme !!.md"))) "Ephemeral workspace junction must never receive !! Manual Build Readme !!.md"
        Assert-True (-not [System.IO.File]::Exists((Join-Path ([string]$resGuideEph.RamWorktreePath) "!! Manual Build Readme !!.md"))) "Ephemeral RAM worktree must never receive !! Manual Build Readme !!.md"

        $excludeAfter = if ([System.IO.File]::Exists($excludePath)) { [System.IO.File]::ReadAllText($excludePath) } else { "" }
        Assert-Equal $excludeAfter $excludeBefore "New-RepoProject.ps1 must never modify .git/info/exclude"
        Assert-True ($excludeAfter -notmatch 'Manual Build Readme') ".git/info/exclude must not contain legacy Manual Build Readme pattern"

        & $removeScript -WorktreePath $wtGuideEph | Out-Null
    }

    Invoke-RegisteredCrbTests -Salt 'AgentToolingEphemeral'
}
finally {
    if ($sharedSubstMapped) {
        Remove-TestSubstDrive -DriveLetter $sharedSubstDrive
    }
    if ($null -eq $savedAppData) {
        Remove-Item Env:\ANTIGRAVITY_APP_DATA_DIR -ErrorAction SilentlyContinue
    }
    else {
        $env:ANTIGRAVITY_APP_DATA_DIR = $savedAppData
    }
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-CrbTestSuite -SuiteName "AgentTooling Ephemeral"
