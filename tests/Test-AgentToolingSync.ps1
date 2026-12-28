#Requires -Version 5.1
<#
.SYNOPSIS
    Tests AgentTooling Sync-RepoProject.ps1 (rebase, dirty refusal, detached-HEAD refusal, conflict pause)
    in isolated temporary repositories.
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
    if (-not [string]::IsNullOrWhiteSpace($cand) -and [System.IO.File]::Exists((Join-Path $cand "Sync-RepoProject.ps1"))) {
        $agentToolingDir = $cand
        break
    }
}
if ([string]::IsNullOrWhiteSpace($agentToolingDir)) {
    $agentToolingDir = Join-Path $env:USERPROFILE "Documents\AgentTooling"
}
$syncScript = Join-Path $agentToolingDir "Sync-RepoProject.ps1"
$newScript = Join-Path $agentToolingDir "New-RepoProject.ps1"
$removeScript = Join-Path $agentToolingDir "Remove-RepoProject.ps1"

. (Join-Path $PSScriptRoot "lib\TestAssertions.ps1")
. (Join-Path $PSScriptRoot "lib\TestGitFixtures.ps1")
Initialize-CrbTestCounters

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_atw_sync_" + [Guid]::NewGuid().ToString("N"))
[System.IO.Directory]::CreateDirectory($testRoot) | Out-Null

try {
    foreach ($req in @($syncScript, $newScript, $removeScript)) {
        if (-not [System.IO.File]::Exists($req)) {
            Write-Host "[SKIP] Optional AgentTooling script not found ('$req'; set AGENT_TOOLING_DIR to enable); skipping AgentToolingSync." -ForegroundColor Yellow
            exit 0
        }
    }

    Assert-Test "1. Sync-RepoProject.ps1: happy-path rebase, dirty refusal, detached-HEAD refusal & conflict pause" {
        $sRoot = Join-Path $testRoot "sync_suite"
        $originBare = Join-Path $sRoot "origin.git"
        $seedClone = Join-Path $sRoot "seed"
        $centralRoot = Join-Path $sRoot "central"
        $wsRoot = Join-Path $sRoot "ws"
        [System.IO.Directory]::CreateDirectory($sRoot) | Out-Null
        [System.IO.Directory]::CreateDirectory($centralRoot) | Out-Null
        [System.IO.Directory]::CreateDirectory($wsRoot) | Out-Null

        Invoke-GitStrict @("init", "--bare", $originBare) | Out-Null
        Invoke-GitStrict @("clone", $originBare, $seedClone) | Out-Null
        Invoke-GitStrict @("-C", $seedClone, "checkout", "-b", "dev") | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $seedClone "base.txt"), "v1`n", $utf8NoBom)
        Invoke-GitStrict @("-C", $seedClone, "add", "base.txt") | Out-Null
        Invoke-GitStrict @("-C", $seedClone, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-m", "init dev") | Out-Null
        Invoke-GitStrict @("-C", $seedClone, "push", "-u", "origin", "dev") | Out-Null

        $wtPath = Join-Path $wsRoot "wt-sync"
        & $newScript -Repo $originBare -Project "wt-sync" -ProjectPath $wtPath -CentralRoot $centralRoot -NoRamDisk | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $wtPath "feature.txt"), "feat`n", $utf8NoBom)
        Invoke-GitStrict @("-C", $wtPath, "add", "feature.txt") | Out-Null
        Invoke-GitStrict @("-C", $wtPath, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-m", "feat commit") | Out-Null

        # Advance origin/dev on a non-conflicting file
        [System.IO.File]::WriteAllText((Join-Path $seedClone "upstream.txt"), "upstream`n", $utf8NoBom)
        Invoke-GitStrict @("-C", $seedClone, "add", "upstream.txt") | Out-Null
        Invoke-GitStrict @("-C", $seedClone, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-m", "upstream commit") | Out-Null
        Invoke-GitStrict @("-C", $seedClone, "push", "origin", "dev") | Out-Null

        $syncOut = & $syncScript -WorktreePath $wtPath
        Assert-Equal $syncOut.Branch "proj/wt-sync" "Sync returned wrong branch"
        Assert-True ([System.IO.File]::Exists((Join-Path $wtPath "upstream.txt"))) "upstream.txt missing after rebase"
        Assert-True ([System.IO.File]::Exists((Join-Path $wtPath "feature.txt"))) "feature.txt missing after rebase"

        # Dirty worktree refusal
        [System.IO.File]::WriteAllText((Join-Path $wtPath "dirty.txt"), "untracked", $utf8NoBom)
        Assert-Throws { & $syncScript -WorktreePath $wtPath } "uncommitted or untracked changes" "Dirty worktree must fail"
        Remove-Item -LiteralPath (Join-Path $wtPath "dirty.txt") -Force

        & $removeScript -WorktreePath $wtPath | Out-Null
    }

    Assert-Test "2. Sync-RepoProject.ps1: detached-HEAD refusal & conflict pause" {
        $sRootC = Join-Path $testRoot "sync_conflict_suite"
        $originBareC = Join-Path $sRootC "origin.git"
        $seedCloneC = Join-Path $sRootC "seed"
        $centralRootC = Join-Path $sRootC "central"
        $wsRootC = Join-Path $sRootC "ws"
        [System.IO.Directory]::CreateDirectory($sRootC) | Out-Null
        [System.IO.Directory]::CreateDirectory($centralRootC) | Out-Null
        [System.IO.Directory]::CreateDirectory($wsRootC) | Out-Null

        Invoke-GitStrict @("init", "--bare", $originBareC) | Out-Null
        Invoke-GitStrict @("clone", $originBareC, $seedCloneC) | Out-Null
        Invoke-GitStrict @("-C", $seedCloneC, "checkout", "-b", "dev") | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $seedCloneC "base.txt"), "v1`n", $utf8NoBom)
        Invoke-GitStrict @("-C", $seedCloneC, "add", "base.txt") | Out-Null
        Invoke-GitStrict @("-C", $seedCloneC, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-m", "init dev") | Out-Null
        Invoke-GitStrict @("-C", $seedCloneC, "push", "-u", "origin", "dev") | Out-Null

        $wtPathC = Join-Path $wsRootC "wt-sync-c"
        & $newScript -Repo $originBareC -Project "wt-sync-c" -ProjectPath $wtPathC -CentralRoot $centralRootC -NoRamDisk | Out-Null

        Invoke-GitStrict @("-C", $wtPathC, "checkout", "--detach") | Out-Null
        Assert-Throws { & $syncScript -WorktreePath $wtPathC } "detached HEAD state" "Detached HEAD must fail"
        Invoke-GitStrict @("-C", $wtPathC, "checkout", "proj/wt-sync-c") | Out-Null

        [System.IO.File]::WriteAllText((Join-Path $wtPathC "base.txt"), "feature-change`n", $utf8NoBom)
        Invoke-GitStrict @("-C", $wtPathC, "add", "base.txt") | Out-Null
        Invoke-GitStrict @("-C", $wtPathC, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-m", "feature edits base") | Out-Null

        [System.IO.File]::WriteAllText((Join-Path $seedCloneC "base.txt"), "upstream-change`n", $utf8NoBom)
        Invoke-GitStrict @("-C", $seedCloneC, "add", "base.txt") | Out-Null
        Invoke-GitStrict @("-C", $seedCloneC, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-m", "upstream edits base") | Out-Null
        Invoke-GitStrict @("-C", $seedCloneC, "push", "origin", "dev") | Out-Null

        Assert-Throws { & $syncScript -WorktreePath $wtPathC } "Rebase paused due to conflicts" "Conflicting rebase must pause and throw"
        Invoke-GitStrict @("-C", $wtPathC, "rebase", "--abort") | Out-Null

        & $removeScript -WorktreePath $wtPathC | Out-Null
    }

    Invoke-RegisteredCrbTests -Salt 'AgentToolingSync'
}
finally {
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-CrbTestSuite -SuiteName "AgentTooling Sync"
