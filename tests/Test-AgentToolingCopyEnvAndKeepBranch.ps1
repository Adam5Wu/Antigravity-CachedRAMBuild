#Requires -Version 5.1
<#
.SYNOPSIS
    Tests AgentTooling New-RepoProject.ps1 -CopyEnv, Remove-RepoProject.ps1 -KeepBranch,
    and -CreateBaseBranch required central dev branch creation.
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
$newScript = Join-Path $agentToolingDir "New-RepoProject.ps1"
$removeScript = Join-Path $agentToolingDir "Remove-RepoProject.ps1"

. (Join-Path $PSScriptRoot "lib\TestAssertions.ps1")
. (Join-Path $PSScriptRoot "lib\TestGitFixtures.ps1")
Initialize-CrbTestCounters

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_atw_cpkeep_" + [Guid]::NewGuid().ToString("N"))
[System.IO.Directory]::CreateDirectory($testRoot) | Out-Null

try {
    foreach ($req in @($newScript, $removeScript)) {
        if (-not [System.IO.File]::Exists($req)) {
            Write-Host "[SKIP] Optional AgentTooling script not found ('$req'; set AGENT_TOOLING_DIR to enable); skipping AgentToolingCopyEnvAndKeepBranch." -ForegroundColor Yellow
            exit 0
        }
    }

    Assert-Test "1. New-RepoProject.ps1 -CopyEnv & Remove-RepoProject.ps1 -KeepBranch" {
        $nRoot = Join-Path $testRoot "cpkeep_suite"
        $originBare = Join-Path $nRoot "origin.git"
        $centralRoot = Join-Path $nRoot "central"
        $centralOrigin = Join-Path $centralRoot "origin"
        $wsRoot = Join-Path $nRoot "ws"
        [System.IO.Directory]::CreateDirectory($nRoot) | Out-Null
        [System.IO.Directory]::CreateDirectory($centralRoot) | Out-Null
        [System.IO.Directory]::CreateDirectory($wsRoot) | Out-Null

        Invoke-GitStrict @("init", $centralOrigin) | Out-Null
        Invoke-GitStrict @("-C", $centralOrigin, "checkout", "-b", "dev") | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $centralOrigin "README.md"), "dev`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $centralOrigin ".gitignore"), ".env.local`n", $utf8NoBom)
        Invoke-GitStrict @("-C", $centralOrigin, "add", "README.md", ".gitignore") | Out-Null
        Invoke-GitStrict @("-C", $centralOrigin, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-m", "init dev") | Out-Null
        Invoke-GitStrict @("clone", "--bare", $centralOrigin, $originBare) | Out-Null
        Invoke-GitStrict @("-C", $originBare, "symbolic-ref", "HEAD", "refs/heads/dev") | Out-Null
        Invoke-GitStrict @("-C", $centralOrigin, "remote", "add", "origin", $originBare) | Out-Null
        Invoke-GitStrict @("-C", $centralOrigin, "fetch", "origin") | Out-Null
        Invoke-GitStrict @("-C", $centralOrigin, "branch", "-u", "origin/dev", "dev") | Out-Null

        [System.IO.File]::WriteAllText((Join-Path $centralOrigin ".env.local"), "SECRET=1`n", $utf8NoBom)

        $wt1 = Join-Path $wsRoot "wt-keep"
        & $newScript -Repo $originBare -Project "wt-keep" -ProjectPath $wt1 -CentralRoot $centralRoot -CopyEnv -NoRamDisk | Out-Null
        Assert-True ([System.IO.File]::Exists((Join-Path $wt1 ".env.local"))) "-CopyEnv must copy .env.local into standard worktree"

        [System.IO.File]::WriteAllText((Join-Path $wt1 "kept.txt"), "keep`n", $utf8NoBom)
        Invoke-GitStrict @("-C", $wt1, "add", "kept.txt") | Out-Null
        Invoke-GitStrict @("-C", $wt1, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-m", "kept commit") | Out-Null

        & $removeScript -WorktreePath $wt1 -KeepBranch | Out-Null
        Assert-True (-not [System.IO.Directory]::Exists($wt1)) "Worktree directory should be removed"

        Invoke-GitStrict @("-C", $centralOrigin, "show-ref", "--verify", "--quiet", "refs/heads/proj/wt-keep") -AllowFailure | Out-Null
        Assert-Equal $LASTEXITCODE 0 "Kept branch proj/wt-keep must remain in central repo"
        Assert-Throws { & $newScript -Repo $originBare -Project "wt-keep" -ProjectPath $wt1 -CentralRoot $centralRoot -NoRamDisk } "already exists.*-UseExistingBranch" "Existing branch without -UseExistingBranch must fail"
    }

    Assert-Test "2. New-RepoProject.ps1: -CreateBaseBranch required & creates central dev" {
        $nRootNew = Join-Path $testRoot "new_suite"
        $originBareNew = Join-Path $nRootNew "origin.git"
        $seedCloneNew = Join-Path $nRootNew "seed"
        $centralRootNew = Join-Path $nRootNew "central"
        $wsRootNew = Join-Path $nRootNew "ws"
        [System.IO.Directory]::CreateDirectory($nRootNew) | Out-Null
        [System.IO.Directory]::CreateDirectory($centralRootNew) | Out-Null
        [System.IO.Directory]::CreateDirectory($wsRootNew) | Out-Null

        Invoke-GitStrict @("init", "--bare", $originBareNew) | Out-Null
        Invoke-GitStrict @("clone", $originBareNew, $seedCloneNew) | Out-Null
        Invoke-GitStrict @("-C", $seedCloneNew, "checkout", "-b", "main") | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $seedCloneNew "README.md"), "main`n", $utf8NoBom)
        Invoke-GitStrict @("-C", $seedCloneNew, "add", "README.md") | Out-Null
        Invoke-GitStrict @("-C", $seedCloneNew, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-m", "init main") | Out-Null
        Invoke-GitStrict @("-C", $seedCloneNew, "push", "-u", "origin", "main") | Out-Null
        Invoke-GitStrict @("-C", $originBareNew, "symbolic-ref", "HEAD", "refs/heads/main") | Out-Null

        $wtOne = Join-Path $wsRootNew "wt-one"
        Assert-Throws { & $newScript -Repo $originBareNew -Project "wt-one" -ProjectPath $wtOne -CentralRoot $centralRootNew -NoRamDisk } "Re-run with -CreateBaseBranch" "Missing dev without -CreateBaseBranch must throw"

        $resOne = & $newScript -Repo $originBareNew -Project "wt-one" -ProjectPath $wtOne -CentralRoot $centralRootNew -CreateBaseBranch -NoRamDisk
        Assert-Equal $resOne.Branch "proj/wt-one" "Expected proj/wt-one"

        & $removeScript -WorktreePath $wtOne | Out-Null
    }

    Invoke-RegisteredCrbTests -Salt 'AgentToolingCopyEnvAndKeepBranch'
}
finally {
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-CrbTestSuite -SuiteName "AgentTooling CopyEnvAndKeepBranch"
