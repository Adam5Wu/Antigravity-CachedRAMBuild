#Requires -Version 5.1
<#
.SYNOPSIS
    Tests AgentTooling Complete-RepoProject.ps1 branched -Ephemeral squash-merge & full cleanup.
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
    if (-not [string]::IsNullOrWhiteSpace($cand) -and [System.IO.File]::Exists((Join-Path $cand "Complete-RepoProject.ps1"))) {
        $agentToolingDir = $cand
        break
    }
}
if ([string]::IsNullOrWhiteSpace($agentToolingDir)) {
    $agentToolingDir = Join-Path $env:USERPROFILE "Documents\AgentTooling"
}
$newScript = Join-Path $agentToolingDir "New-RepoProject.ps1"
$completeScript = Join-Path $agentToolingDir "Complete-RepoProject.ps1"

. (Join-Path $PSScriptRoot "lib\TestConcurrency.ps1")
. (Join-Path $PSScriptRoot "lib\TestAssertions.ps1")
. (Join-Path $PSScriptRoot "lib\TestGitFixtures.ps1")
Initialize-CrbTestCounters

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_atw_ephc_" + [Guid]::NewGuid().ToString("N"))
[System.IO.Directory]::CreateDirectory($testRoot) | Out-Null

$savedAppData = $env:ANTIGRAVITY_APP_DATA_DIR
$script:sharedSubstDrive = $null
$script:sharedSubstMapped = $false

try {
    foreach ($req in @($newScript, $completeScript)) {
        if (-not [System.IO.File]::Exists($req)) {
            Write-Host "[SKIP] Optional AgentTooling script not found ('$req'; set AGENT_TOOLING_DIR to enable); skipping AgentToolingEphemeralComplete." -ForegroundColor Yellow
            exit 0
        }
    }

    Assert-Test "1. Complete-RepoProject.ps1: branched -Ephemeral squash-merge & full cleanup" {
        $sharedRoot = Join-Path $testRoot "eph_complete"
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

        $script:sharedSubstDrive = New-TestSubstDrive -BackingPath $ramBacking
        $script:sharedSubstMapped = $true
        Write-TestConfig -ConfigPath (Join-Path $crbDataDir "config.json") -State "active" -DriveLetter $script:sharedSubstDrive
        $env:ANTIGRAVITY_APP_DATA_DIR = $isoAppData

        $wtComp = Join-Path $wsRoot "wt-ephc"
        $resComp = & $newScript -Repo $originBare -Project "wt-ephc" -ProjectPath $wtComp -CentralRoot $centralRoot -Ephemeral
        Assert-True ([bool]$resComp.Ephemeral) "Expected Ephemeral = true"

        [System.IO.File]::WriteAllText((Join-Path $wtComp "ephem_fix.txt"), "fix`n", $utf8NoBom)
        Invoke-GitStrict @("-C", $wtComp, "add", "ephem_fix.txt") | Out-Null
        Invoke-GitStrict @("-C", $wtComp, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-m", "ephem fix") | Out-Null

        $completeOut = & $completeScript -WorktreePath $wtComp -Message "feat: ephemeral branch fix"
        Assert-True ([bool]$completeOut.Pushed) "Expected branched -Ephemeral completion to push"
        Assert-True ([bool]$completeOut.CleanedUp) "Expected branched -Ephemeral completion to clean up"
        Assert-True ($null -eq (Get-Item -LiteralPath $wtComp -Force -ErrorAction SilentlyContinue)) "Workspace junction must be removed after completing -Ephemeral worktree"
        Assert-True (-not [System.IO.Directory]::Exists($resComp.RamWorktreePath)) "RAMDisk worktree must be removed after completing -Ephemeral worktree"
        Invoke-GitStrict @("-C", $centralOrigin, "show-ref", "--verify", "--quiet", "refs/heads/proj/wt-ephc") -AllowFailure | Out-Null
        $hasProjRef = ($LASTEXITCODE -eq 0)
        Assert-True (-not $hasProjRef) "Local proj/wt-ephc branch must be deleted after completion"
        Assert-True ([System.IO.File]::Exists((Join-Path $centralOrigin "ephem_fix.txt"))) "ephem_fix.txt must be present on central dev after completion"
    }

    Invoke-RegisteredCrbTests -Salt 'AgentToolingEphemeralComplete'
}
finally {
    if ($script:sharedSubstMapped) {
        Remove-TestSubstDrive -DriveLetter $script:sharedSubstDrive
    }
    if ($null -eq $savedAppData) {
        Remove-Item Env:\ANTIGRAVITY_APP_DATA_DIR -ErrorAction SilentlyContinue
    }
    else {
        $env:ANTIGRAVITY_APP_DATA_DIR = $savedAppData
    }
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-CrbTestSuite -SuiteName "AgentTooling Ephemeral Complete"
