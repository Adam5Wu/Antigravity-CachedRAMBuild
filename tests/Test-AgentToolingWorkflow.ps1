#Requires -Version 5.1
<#
.SYNOPSIS
    Tests AgentTooling GitWorkflow scripts (Sync-RepoProject.ps1, New-RepoProject.ps1 switches,
    and Set-GitHubRepoProtection.ps1) in isolated temporary repositories.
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
$completeScript = Join-Path $agentToolingDir "Complete-RepoProject.ps1"
$removeScript = Join-Path $agentToolingDir "Remove-RepoProject.ps1"
$protectScript = Join-Path $agentToolingDir "Set-GitHubRepoProtection.ps1"
$installShimsScript = Join-Path $agentToolingDir "Install-BuildAgentShims.ps1"

. (Join-Path $PSScriptRoot "lib\TestConcurrency.ps1")
. (Join-Path $PSScriptRoot "lib\TestRunspace.ps1")
. (Join-Path $PSScriptRoot "lib\TestAssertions.ps1")
. (Join-Path $PSScriptRoot "lib\TestResolvers.ps1")
Initialize-CrbTestCounters

function Invoke-GitStrict {
    param([string[]]$GitArgs)
    $prevEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        $out = (& git @GitArgs 2>&1 | Out-String)
        $ec = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $prevEap
    }
    if ($ec -ne 0) {
        throw "git $($GitArgs -join ' ') failed (exit $ec): $out"
    }
    return $out.Trim()
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_atw_" + [Guid]::NewGuid().ToString("N"))
[System.IO.Directory]::CreateDirectory($testRoot) | Out-Null

$savedAppData = $env:ANTIGRAVITY_APP_DATA_DIR

try {
    foreach ($req in @($syncScript, $newScript, $completeScript, $removeScript, $protectScript, $installShimsScript)) {
        if (-not [System.IO.File]::Exists($req)) {
            Write-Host "[SKIP] Optional AgentTooling script not found ('$req'; set AGENT_TOOLING_DIR to enable); skipping AgentToolingWorkflow." -ForegroundColor Yellow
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

        # Detached HEAD refusal
        Invoke-GitStrict @("-C", $wtPath, "checkout", "--detach") | Out-Null
        Assert-Throws { & $syncScript -WorktreePath $wtPath } "detached HEAD state" "Detached HEAD must fail"
        Invoke-GitStrict @("-C", $wtPath, "checkout", "proj/wt-sync") | Out-Null

        # Rebase conflict pause
        [System.IO.File]::WriteAllText((Join-Path $wtPath "base.txt"), "feature-change`n", $utf8NoBom)
        Invoke-GitStrict @("-C", $wtPath, "add", "base.txt") | Out-Null
        Invoke-GitStrict @("-C", $wtPath, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-m", "feature edits base") | Out-Null

        [System.IO.File]::WriteAllText((Join-Path $seedClone "base.txt"), "upstream-change`n", $utf8NoBom)
        Invoke-GitStrict @("-C", $seedClone, "add", "base.txt") | Out-Null
        Invoke-GitStrict @("-C", $seedClone, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-m", "upstream edits base") | Out-Null
        Invoke-GitStrict @("-C", $seedClone, "push", "origin", "dev") | Out-Null

        Assert-Throws { & $syncScript -WorktreePath $wtPath } "Rebase paused due to conflicts" "Conflicting rebase must pause and throw"
        Invoke-GitStrict @("-C", $wtPath, "rebase", "--abort") | Out-Null

        & $removeScript -WorktreePath $wtPath | Out-Null
    }

    Assert-Test "2. New-RepoProject.ps1: -CreateBaseBranch, -CopyEnv, -UseExistingBranch & -Ephemeral -CopyEnv" {
        $nRoot = Join-Path $testRoot "new_suite"
        $originBare = Join-Path $nRoot "origin.git"
        $seedClone = Join-Path $nRoot "seed"
        $centralRoot = Join-Path $nRoot "central"
        $wsRoot = Join-Path $nRoot "ws"
        [System.IO.Directory]::CreateDirectory($nRoot) | Out-Null
        [System.IO.Directory]::CreateDirectory($centralRoot) | Out-Null
        [System.IO.Directory]::CreateDirectory($wsRoot) | Out-Null

        # Seed bare origin with ONLY 'main' (no 'dev')
        Invoke-GitStrict @("init", "--bare", $originBare) | Out-Null
        Invoke-GitStrict @("clone", $originBare, $seedClone) | Out-Null
        Invoke-GitStrict @("-C", $seedClone, "checkout", "-b", "main") | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $seedClone "README.md"), "main`n", $utf8NoBom)
        Invoke-GitStrict @("-C", $seedClone, "add", "README.md") | Out-Null
        Invoke-GitStrict @("-C", $seedClone, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-m", "init main") | Out-Null
        Invoke-GitStrict @("-C", $seedClone, "push", "-u", "origin", "main") | Out-Null
        Invoke-GitStrict @("-C", $originBare, "symbolic-ref", "HEAD", "refs/heads/main") | Out-Null

        # Without -CreateBaseBranch must fail with helpful hint
        $wt1 = Join-Path $wsRoot "wt-one"
        Assert-Throws { & $newScript -Repo $originBare -Project "wt-one" -ProjectPath $wt1 -CentralRoot $centralRoot -NoRamDisk } "Re-run with -CreateBaseBranch" "Missing dev without -CreateBaseBranch must throw"

        # With -CreateBaseBranch succeeds and creates central 'dev'
        $res1 = & $newScript -Repo $originBare -Project "wt-one" -ProjectPath $wt1 -CentralRoot $centralRoot -CreateBaseBranch -NoRamDisk
        Assert-Equal $res1.Branch "proj/wt-one" "Expected proj/wt-one"
        $centralPath = $res1.CentralPath

        # Seed .env.local in central repo and test -CopyEnv on second worktree
        [System.IO.File]::WriteAllText((Join-Path $centralPath ".env.local"), "SECRET=1`n", $utf8NoBom)
        $wt2 = Join-Path $wsRoot "wt-env"
        & $newScript -Repo $originBare -Project "wt-env" -ProjectPath $wt2 -CentralRoot $centralRoot -CopyEnv -NoRamDisk | Out-Null
        Assert-True ([System.IO.File]::Exists((Join-Path $wt2 ".env.local"))) "-CopyEnv must copy .env.local into standard worktree"

        # Test -UseExistingBranch after Remove-RepoProject -KeepBranch
        [System.IO.File]::WriteAllText((Join-Path $wt1 "kept.txt"), "keep`n", $utf8NoBom)
        Invoke-GitStrict @("-C", $wt1, "add", "kept.txt") | Out-Null
        Invoke-GitStrict @("-C", $wt1, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-m", "kept commit") | Out-Null
        & $removeScript -WorktreePath $wt1 -KeepBranch | Out-Null
        Assert-True (-not [System.IO.Directory]::Exists($wt1)) "Worktree directory should be removed"

        # Without -UseExistingBranch must refuse existing branch
        Assert-Throws { & $newScript -Repo $originBare -Project "wt-one" -ProjectPath $wt1 -CentralRoot $centralRoot -NoRamDisk } "already exists.*-UseExistingBranch" "Existing branch without -UseExistingBranch must fail"
        & $newScript -Repo $originBare -Project "wt-one" -ProjectPath $wt1 -CentralRoot $centralRoot -UseExistingBranch -NoRamDisk | Out-Null
        Assert-True ([System.IO.File]::Exists((Join-Path $wt1 "kept.txt"))) "-UseExistingBranch must preserve kept.txt commit"

        # Test -Ephemeral -CopyEnv with isolated subst RAMDisk
        $caseSavedAppData = $env:ANTIGRAVITY_APP_DATA_DIR
        $caseSubstDrive = $null
        $caseSubstMapped = $false
        try {
            $ramBacking = Join-Path $nRoot "ramBacking"
            $isoAppData = Join-Path $nRoot "appData"
            [System.IO.Directory]::CreateDirectory($ramBacking) | Out-Null
            $crbDataDir = Join-Path $isoAppData "sidecar_data\cached-ram-build\manager\data"
            [System.IO.Directory]::CreateDirectory($crbDataDir) | Out-Null

            $caseSubstDrive = New-TestSubstDrive -BackingPath $ramBacking
            $caseSubstMapped = $true

            $cfgObj = [ordered]@{
                schemaVersion = 1
                state         = "active"
                ownershipMode = "managed"
                pendingJob    = $null
                volume        = [ordered]@{ driveLetter = $caseSubstDrive }
                build         = [ordered]@{
                    rootSubfolder        = ""
                    ccacheEnabled        = $false
                    vmWarmupEnabled      = $false
                    generateManualReadme = $false
                }
            }
            [System.IO.File]::WriteAllText((Join-Path $crbDataDir "config.json"), (($cfgObj | ConvertTo-Json -Depth 6) + "`n"), $utf8NoBom)

            $env:ANTIGRAVITY_APP_DATA_DIR = $isoAppData
            $wtEph = Join-Path $wsRoot "wt-eph"
            $resEph = & $newScript -Repo $originBare -Project "wt-eph" -ProjectPath $wtEph -CentralRoot $centralRoot -Ephemeral -CopyEnv
            Assert-True ([bool]$resEph.Ephemeral) "Expected Ephemeral = true"
            Assert-Equal ([bool]$resEph.Detached) $false "Expected branched -Ephemeral to have Detached = false"
            Assert-Equal $resEph.Branch "proj/wt-eph" "Expected branched -Ephemeral on proj/wt-eph"
            Assert-True ([System.IO.File]::Exists((Join-Path $wtEph ".env.local"))) "-Ephemeral -CopyEnv must copy .env.local into ephemeral worktree"
            Remove-Item -LiteralPath (Join-Path $wtEph ".env.local") -Force
            Remove-Item -LiteralPath (Join-Path $centralPath ".env.local") -Force

            # Single-conversation edit -> sync -> complete lifecycle on branched -Ephemeral
            [System.IO.File]::WriteAllText((Join-Path $wtEph "ephem_fix.txt"), "fix`n", $utf8NoBom)
            Invoke-GitStrict @("-C", $wtEph, "add", "ephem_fix.txt") | Out-Null
            Invoke-GitStrict @("-C", $wtEph, "commit", "-m", "ephem fix") | Out-Null
            & $syncScript -WorktreePath $wtEph | Out-Null
            $completeOut = & $completeScript -WorktreePath $wtEph -Message "feat: ephemeral branch fix"
            Assert-True ([bool]$completeOut.Pushed) "Expected branched -Ephemeral completion to push"
            Assert-True ([bool]$completeOut.CleanedUp) "Expected branched -Ephemeral completion to clean up"
            Assert-True ($null -eq (Get-Item -LiteralPath $wtEph -Force -ErrorAction SilentlyContinue)) "Workspace junction must be removed after completing -Ephemeral worktree"
            Assert-True (-not [System.IO.Directory]::Exists($resEph.RamWorktreePath)) "RAMDisk worktree must be removed after completing -Ephemeral worktree"
            & git -C $centralPath show-ref --verify --quiet "refs/heads/proj/wt-eph"
            $hasProjRef = ($LASTEXITCODE -eq 0)
            Assert-True (-not $hasProjRef) "Local proj/wt-eph branch must be deleted after completion"
            Assert-True ([System.IO.File]::Exists((Join-Path $centralPath "ephem_fix.txt"))) "ephem_fix.txt must be present on central dev after completion"

            # Detached -Ephemeral must be refused by Complete-RepoProject.ps1 and cleaned up via Remove-RepoProject.ps1
            $wtDet = Join-Path $wsRoot "wt-det"
            $resDet = & $newScript -Repo $originBare -Project "wt-det" -ProjectPath $wtDet -CentralRoot $centralRoot -Ephemeral -Detached
            Assert-True ([bool]$resDet.Ephemeral) "Expected Ephemeral = true for -Ephemeral -Detached"
            Assert-True ([bool]$resDet.Detached) "Expected Detached = true for -Ephemeral -Detached"
            Assert-Equal $resDet.Branch "(detached)" "Expected Branch = (detached) for -Ephemeral -Detached"
            Assert-Throws { & $completeScript -WorktreePath $wtDet -Message "nope" } "Refusing to complete detached-HEAD worktree" "Complete-RepoProject must refuse detached-HEAD worktree"

            & $removeScript -WorktreePath $wtDet | Out-Null
            Assert-True ($null -eq (Get-Item -LiteralPath $wtDet -Force -ErrorAction SilentlyContinue)) "Detached -Ephemeral workspace junction must be removed"
        }
        finally {
            if ($caseSubstMapped) {
                Remove-TestSubstDrive -DriveLetter $caseSubstDrive
            }
            if ($null -eq $caseSavedAppData) {
                Remove-Item Env:\ANTIGRAVITY_APP_DATA_DIR -ErrorAction SilentlyContinue
            }
            else {
                $env:ANTIGRAVITY_APP_DATA_DIR = $caseSavedAppData
            }
        }
        & $removeScript -WorktreePath $wt2 | Out-Null
        & $removeScript -WorktreePath $wt1 | Out-Null
    }

    Assert-Test "3. Set-GitHubRepoProtection.ps1: non-GitHub rejection, mocked-gh -CheckOnly, -WhatIf & UTF-8 no-BOM Apply" {
        $pRoot = Join-Path $testRoot "protect_suite"
        $localBare = Join-Path $pRoot "local.git"
        [System.IO.Directory]::CreateDirectory($pRoot) | Out-Null

        Invoke-GitStrict @("init", "--bare", $localBare) | Out-Null
        Assert-Throws { & $protectScript -Repo $localBare -CentralRoot $pRoot -CheckOnly } "does not resolve to a GitHub" "Non-GitHub repo must fail fast"

        $mockState = @{
            repo = [ordered]@{
                default_branch              = "main"
                allow_squash_merge          = $false
                allow_merge_commit          = $true
                allow_rebase_merge          = $true
                squash_merge_commit_title   = "COMMIT_OR_PR_TITLE"
                squash_merge_commit_message = "COMMIT_MESSAGES"
            }
            rulesets       = (New-Object System.Collections.Generic.List[object])
            ruleset_detail = $null
            calls          = (New-Object System.Collections.Generic.List[object])
            bodiesBytes    = (New-Object System.Collections.Generic.List[byte[]])
        }

        $ghMockDef = @'
function global:gh {
    $ghArgs = @($args)
    if ($ghArgs.Count -eq 0 -or [string]$ghArgs[0] -ne 'api') {
        [Console]::Error.WriteLine("Unsupported gh args: $($ghArgs -join ' ')")
        $global:LASTEXITCODE = 2
        return
    }
    $method = 'GET'
    $inputPath = $null
    $endpoint = $null
    for ($i = 1; $i -lt $ghArgs.Count; $i++) {
        $a = [string]$ghArgs[$i]
        if ($a -eq '-X' -and ($i + 1) -lt $ghArgs.Count) {
            $method = ([string]$ghArgs[$i + 1]).ToUpperInvariant()
            $i++
        }
        elseif ($a -eq '--input' -and ($i + 1) -lt $ghArgs.Count) {
            $inputPath = [string]$ghArgs[$i + 1]
            $i++
        }
        elseif (-not $a.StartsWith('-')) {
            $endpoint = $a
        }
    }
    $CRB_MockGh.calls.Add([pscustomobject]@{ method = $method; endpoint = $endpoint })
    $payload = $null
    if ($null -ne $inputPath) {
        $rawBytes = [System.IO.File]::ReadAllBytes($inputPath)
        $CRB_MockGh.bodiesBytes.Add([byte[]]$rawBytes)
        $payload = ([System.Text.Encoding]::UTF8.GetString($rawBytes)) | ConvertFrom-Json
    }
    if ($method -eq 'GET' -and $endpoint -eq 'repos/Adam5Wu/mock-repo') {
        $global:LASTEXITCODE = 0
        Write-Output (ConvertTo-Json -InputObject $CRB_MockGh.repo -Depth 10 -Compress)
        return
    }
    if ($method -eq 'GET' -and ($endpoint -eq 'repos/Adam5Wu/mock-repo/branches/main' -or $endpoint -eq 'repos/Adam5Wu/mock-repo/branches/dev')) {
        $bName = $endpoint.Substring($endpoint.LastIndexOf('/') + 1)
        $global:LASTEXITCODE = 0
        Write-Output (ConvertTo-Json -InputObject ([ordered]@{ name = $bName }) -Depth 10 -Compress)
        return
    }
    if ($method -eq 'GET' -and $endpoint -eq 'repos/Adam5Wu/mock-repo/rulesets') {
        $global:LASTEXITCODE = 0
        Write-Output (ConvertTo-Json -InputObject ([object[]]$CRB_MockGh.rulesets.ToArray()) -Depth 10 -Compress)
        return
    }
    if ($method -eq 'GET' -and $endpoint -eq 'repos/Adam5Wu/mock-repo/rules/branches/dev') {
        $global:LASTEXITCODE = 0
        Write-Output '[]'
        return
    }
    if ($method -eq 'PATCH' -and $endpoint -eq 'repos/Adam5Wu/mock-repo') {
        foreach ($prop in $payload.PSObject.Properties) {
            $CRB_MockGh.repo[$prop.Name] = $prop.Value
        }
        $global:LASTEXITCODE = 0
        Write-Output (ConvertTo-Json -InputObject $CRB_MockGh.repo -Depth 10 -Compress)
        return
    }
    if ($method -eq 'POST' -and $endpoint -eq 'repos/Adam5Wu/mock-repo/rulesets') {
        $payload | Add-Member -NotePropertyName 'id' -NotePropertyValue 42 -Force
        $CRB_MockGh.rulesets.Add([ordered]@{ id = 42; name = $payload.name })
        $CRB_MockGh.ruleset_detail = $payload
        $global:LASTEXITCODE = 0
        Write-Output (ConvertTo-Json -InputObject $payload -Depth 10 -Compress)
        return
    }
    if ($method -eq 'GET' -and $endpoint -eq 'repos/Adam5Wu/mock-repo/rulesets/42') {
        $global:LASTEXITCODE = 0
        Write-Output (ConvertTo-Json -InputObject $CRB_MockGh.ruleset_detail -Depth 10 -Compress)
        return
    }
    [Console]::Error.WriteLine("Unhandled mock endpoint: $method $endpoint")
    $global:LASTEXITCODE = 1
}
'@

        $escapedProtect = $protectScript.Replace("'", "''")
        $escapedPRoot = $pRoot.Replace("'", "''")

        # 1. -CheckOnly on non-compliant repo must exit 1 with zero writes
        $res1 = Invoke-InProcessPowerShell -Variables @{ CRB_MockGh = $mockState } -ScriptText @"
`$ErrorActionPreference = 'Stop'
$ghMockDef
& '$escapedProtect' -Repo 'Adam5Wu/mock-repo' -CentralRoot '$escapedPRoot' -CheckOnly | Out-Null
"@
        Assert-Equal $res1.ExitCode 1 "Expected -CheckOnly exit 1 on non-compliant repo, got $($res1.ExitCode): $($res1.Output)"
        Assert-Equal @($mockState.calls | Where-Object { $_.method -in @('PATCH', 'POST', 'PUT') }).Count 0 "CheckOnly must perform zero writes!"

        # 2. -WhatIf (0 writes), Apply (-Confirm:$false), and post-Apply -CheckOnly (exit 0)
        $res2 = Invoke-InProcessPowerShell -Variables @{ CRB_MockGh = $mockState } -ScriptText @"
`$ErrorActionPreference = 'Stop'
$ghMockDef

`$whatRes = & '$escapedProtect' -Repo 'Adam5Wu/mock-repo' -CentralRoot '$escapedPRoot' -WhatIf
if (`$whatRes.Compliant -ne `$false -or `$whatRes.Mode -ne 'WhatIf') { throw 'Unexpected -WhatIf result' }
if (@(`$CRB_MockGh.calls | Where-Object { `$_.method -in @('PATCH','POST','PUT') }).Count -ne 0) {
    throw 'CheckOnly/WhatIf must perform zero writes!'
}

`$applyRes = & '$escapedProtect' -Repo 'Adam5Wu/mock-repo' -CentralRoot '$escapedPRoot' -Confirm:`$false
if (`$applyRes.Mode -ne 'Apply') { throw 'Expected Mode=Apply' }

& '$escapedProtect' -Repo 'Adam5Wu/mock-repo' -CentralRoot '$escapedPRoot' -CheckOnly | Out-Null
if (`$LASTEXITCODE -ne 0) { throw "Expected -CheckOnly exit 0 after Apply, got `$LASTEXITCODE" }
Write-Output 'PROTECT_MOCK_OK'
"@
        Assert-Equal $res2.ExitCode 0 "Set-GitHubRepoProtection failed: $($res2.Output)"
        Assert-True ($res2.Output -match 'PROTECT_MOCK_OK') "Expected PROTECT_MOCK_OK: $($res2.Output)"

        Assert-Equal $mockState.bodiesBytes.Count 2 "Expected 2 JSON request bodies (PATCH repo + POST ruleset)"
        foreach ($bytes in $mockState.bodiesBytes) {
            Assert-True (-not ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)) "gh --input body must NOT have UTF-8 BOM"
        }
        $rulesetJson = ($utf8NoBom.GetString($mockState.bodiesBytes[1])) | ConvertFrom-Json
        Assert-Equal $rulesetJson.name "Protected Default Branch" "Ruleset name mismatch"
        Assert-True (@($rulesetJson.rules | ForEach-Object { $_.type }) -contains "required_signatures") "Missing required_signatures rule"
    }

    Assert-Test "4. Install-BuildAgentShims.ps1: isolated -AgentToolingDir generates Invoke-ProjectTest.ps1 skipping Assert-CrbShimNotCanonicalRepo" {
        $shimRoot = Join-Path $testRoot "shim_suite"
        $isoShimDir = Join-Path $shimRoot "agent_tooling"
        [System.IO.Directory]::CreateDirectory($isoShimDir) | Out-Null

        & $installShimsScript -AgentToolingDir $isoShimDir | Out-Null

        $buildShimPath = Join-Path $isoShimDir "Invoke-ProjectBuild.ps1"
        $testShimPath = Join-Path $isoShimDir "Invoke-ProjectTest.ps1"
        $enterShimPath = Join-Path $isoShimDir "Enter-BuildEnv.ps1"
        foreach ($shimPath in @($buildShimPath, $testShimPath, $enterShimPath)) {
            Assert-True ([System.IO.File]::Exists($shimPath)) "Missing generated shim '$shimPath'"
            $bytes = [System.IO.File]::ReadAllBytes($shimPath)
            Assert-True ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) "Generated shim '$shimPath' must have UTF-8 BOM"
            $tokens = $null
            $parseErrors = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($shimPath, [ref]$tokens, [ref]$parseErrors)
            Assert-True ($null -eq $parseErrors -or $parseErrors.Count -eq 0) "PS 5.1 AST parse error in generated shim '$shimPath'"
        }

        $buildShimText = [System.IO.File]::ReadAllText($buildShimPath)
        $testShimText = [System.IO.File]::ReadAllText($testShimPath)
        Assert-True ($buildShimText -match 'Assert-CrbShimNotCanonicalRepo') "Invoke-ProjectBuild.ps1 must enforce Assert-CrbShimNotCanonicalRepo"
        Assert-True ($testShimText -notmatch 'Assert-CrbShimNotCanonicalRepo') "Invoke-ProjectTest.ps1 must skip Assert-CrbShimNotCanonicalRepo"
        Assert-True ($testShimText -match 'Invoke-CachedTest\.ps1') "Invoke-ProjectTest.ps1 must forward to Invoke-CachedTest.ps1"
        Assert-True ($testShimText -match 'Resolve-CrbShimPluginToolsDir') "Invoke-ProjectTest.ps1 must include Resolve-CrbShimPluginToolsDir marker"
        foreach ($paramName in @('ProjectName', 'MinFreeMB', 'NoRamTemp', 'RamDiskRoot')) {
            Assert-True ($testShimText -match "\`$PSBoundParameters\.ContainsKey\('$paramName'\)|\`$$paramName") "Invoke-ProjectTest.ps1 must forward -$paramName"
        }

        # Overwrite guard refuses non-CRB script without -Force and succeeds with -Force
        [System.IO.File]::WriteAllText($testShimPath, "# custom script`n", $utf8NoBom)
        Assert-Throws { & $installShimsScript -AgentToolingDir $isoShimDir | Out-Null } "Refusing to overwrite existing non-CRB script" "Install-BuildAgentShims.ps1 must refuse overwriting foreign Invoke-ProjectTest.ps1 without -Force"
        & $installShimsScript -AgentToolingDir $isoShimDir -Force | Out-Null

        # Functional forwarding check inside a canonical central repo path (verifying no canonical-repo refusal and full arg forwarding)
        $fakeHome = Join-Path $shimRoot "fake_home"
        $fakeTools = Join-Path $fakeHome ".gemini\config\plugins\cached-ram-build\tools"
        $fakeCanonicalDir = Join-Path $fakeHome "Documents\GitHub\FakeCanonicalRepo"
        [System.IO.Directory]::CreateDirectory($fakeTools) | Out-Null
        [System.IO.Directory]::CreateDirectory($fakeCanonicalDir) | Out-Null

        $mockCachedTest = @'
param(
    [string]$ProjectName = "",
    [int]$MinFreeMB = 1024,
    [switch]$NoRamTemp,
    [string]$RamDiskRoot = "",
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$Command = @()
)
Write-Output "MOCK_TEST_OUT:ProjectName=$ProjectName;MinFreeMB=$MinFreeMB;NoRamTemp=$([bool]$NoRamTemp);RamDiskRoot=$RamDiskRoot;Command=$($Command -join '|')"
exit 42
'@
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        [System.IO.File]::WriteAllText((Join-Path $fakeTools "Invoke-CachedTest.ps1"), $mockCachedTest, $utf8Bom)

        $escapedShim = $testShimPath.Replace("'", "''")
        $fwdRes = Invoke-InProcessPowerShell -EnvOverrides @{ USERPROFILE = $fakeHome } -WorkingDirectory $fakeCanonicalDir -ScriptText @"
`$ErrorActionPreference = 'Stop'
& '$escapedShim' -ProjectName 'demo-proj' -MinFreeMB 512 -NoRamTemp -RamDiskRoot 'Q:\' -- pytest -q
"@
        Assert-Equal $fwdRes.ExitCode 42 "Invoke-ProjectTest.ps1 must preserve child exit code 42 (output: $($fwdRes.Output))"
        Assert-True ($fwdRes.Output -match 'MOCK_TEST_OUT:ProjectName=demo-proj;MinFreeMB=512;NoRamTemp=True;RamDiskRoot=Q:\\;Command=--\|pytest\|-q') "Invoke-ProjectTest.ps1 failed to forward args cleanly: $($fwdRes.Output)"
    }

    Invoke-RegisteredCrbTests -Salt 'AgentToolingWorkflow'
}
finally {
    if ($null -eq $savedAppData) {
        Remove-Item Env:\ANTIGRAVITY_APP_DATA_DIR -ErrorAction SilentlyContinue
    }
    else {
        $env:ANTIGRAVITY_APP_DATA_DIR = $savedAppData
    }
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-CrbTestSuite -SuiteName "AgentTooling Workflow"
