#Requires -Version 5.1
<#
.SYNOPSIS
    Tests CP936 redirected ProcessStartInfo with non-ASCII (alpha-beta + CJK) Git repo/worktree/files:
    Invoke-CrbGit helpers, Test-PathHasTrackedGitFiles, Manage-BuildRamDisk Status/-Attach/-Detach, & Invoke-CachedBuild.
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$toolsDir = Join-Path $repoRoot "tools"
$commonScript = Join-Path $toolsDir "_RamBuildCommon.ps1"
$invokeScript = Join-Path $toolsDir "Invoke-CachedBuild.ps1"
$manageScript = Join-Path $toolsDir "Manage-BuildRamDisk.ps1"

. (Join-Path $PSScriptRoot "lib\TestConcurrency.ps1")
. (Join-Path $PSScriptRoot "lib\TestAssertions.ps1")
. (Join-Path $PSScriptRoot "lib\TestGitFixtures.ps1")
Initialize-CrbTestCounters

$savedAppData = $env:ANTIGRAVITY_APP_DATA_DIR
$savedCrbData = $env:CACHED_RAM_BUILD_DATA_DIR
$savedExecData = $env:ANTIGRAVITY_EXECUTABLE_DATA_DIR

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_pkj_enc_" + [Guid]::NewGuid().ToString("N"))
$appData = Join-Path $testRoot "appData"
$ramBacking = Join-Path $testRoot "ramBacking"
$workRoot = Join-Path $testRoot "workRoot"
[System.IO.Directory]::CreateDirectory($appData) | Out-Null
[System.IO.Directory]::CreateDirectory($ramBacking) | Out-Null
[System.IO.Directory]::CreateDirectory($workRoot) | Out-Null

$ramDrive = $null
$substMapped = $false

try {
    $ramDrive = New-TestSubstDrive -BackingPath $ramBacking
    $substMapped = $true

    $env:ANTIGRAVITY_APP_DATA_DIR = $appData
    Remove-Item Env:\CACHED_RAM_BUILD_DATA_DIR -ErrorAction SilentlyContinue
    Remove-Item Env:\ANTIGRAVITY_EXECUTABLE_DATA_DIR -ErrorAction SilentlyContinue

    . $commonScript

    $dataDir = Get-CrbDataDir
    $configPath = Join-Path $dataDir "config.json"

    function Reset-PkjCaseState {
        $projectsPath = Get-CrbProjectsPath
        foreach ($p in @($configPath, $projectsPath)) {
            if ([System.IO.File]::Exists($p)) {
                [System.IO.File]::Delete($p)
            }
        }
        foreach ($top in @("builds", "cache", "plugins", "temp", "tests")) {
            $ramSub = "${ramDrive}:\$top"
            if (Test-PathEntryExists -Path $ramSub) {
                Remove-DirectoryTreeSafe -Path $ramSub
            }
        }
    }

    Assert-Test "10. CP936 redirected ProcessStartInfo with non-ASCII Git worktree: Manage-BuildRamDisk Status/-Attach/-Detach, Invoke-CrbGit helpers & Invoke-CachedBuild" {
        $utf8Tag = ([char]0x03B1) + ([char]0x03B2) + " " + ([char]0x6D4B) + ([char]0x8BD5)
        $utf8Central = Join-Path $workRoot ("$utf8Tag Repo")
        $utf8WtParent = Join-Path $workRoot ("wt_$utf8Tag")
        $utf8Wt = Join-Path $utf8WtParent ("feat $utf8Tag")
        $utf8File = "$utf8Tag.txt"

        [System.IO.Directory]::CreateDirectory($utf8Central) | Out-Null
        [System.IO.Directory]::CreateDirectory($utf8WtParent) | Out-Null

        Invoke-GitStrict @("-C", $utf8Central, "init") | Out-Null
        Invoke-GitStrict @("-C", $utf8Central, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "init") | Out-Null
        Invoke-GitStrict @("-C", $utf8Central, "worktree", "add", $utf8Wt, "-b", "feat/utf8") | Out-Null

        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText((Join-Path $utf8Wt "CMakeLists.txt"), "cmake_minimum_required(VERSION 3.16)`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $utf8Wt ".gitignore"), "build/`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $utf8Wt $utf8File), "utf8-content`n", $utf8NoBom)
        Invoke-GitStrict @("-C", $utf8Wt, "add", "--", $utf8File, "CMakeLists.txt", ".gitignore") | Out-Null
        Invoke-GitStrict @("-C", $utf8Wt, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-m", "add utf8 files") | Out-Null

        Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $ramDrive -RootSubfolder ""

        $childPs1 = Join-Path $testRoot "cp936_utf8_child.ps1"
        $childBody = @'
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

try {
    $cp936 = [System.Text.Encoding]::GetEncoding(936)
    [Console]::OutputEncoding = $cp936
    $OutputEncoding = $cp936
} catch {}

$commonScript = $env:CRB_TEST_COMMON
$invokeScript = $env:CRB_TEST_INVOKE
$manageScript = $env:CRB_TEST_MANAGE
$utf8Central  = $env:CRB_TEST_CENTRAL
$utf8Wt       = $env:CRB_TEST_WT
$utf8File     = $env:CRB_TEST_FILE
$missingDir   = $env:CRB_TEST_MISSING

. $commonScript

Push-Location -LiteralPath $utf8Wt
try {
    $statusOut = (& $manageScript 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0) {
        throw "Manage-BuildRamDisk Status failed inside non-ASCII worktree (exit=$LASTEXITCODE): $statusOut"
    }
}
finally { Pop-Location }
Write-Output "CP936_STATUS_OK"

$attachOut = (& $manageScript -Attach -ProjectPath $utf8Wt 2>&1 | Out-String)
if ($LASTEXITCODE -ne 0) {
    throw "Manage-BuildRamDisk -Attach failed on non-ASCII worktree (exit=$LASTEXITCODE): $attachOut"
}
if (-not (Test-IsDirectoryJunction -Path (Join-Path $utf8Wt "build"))) {
    throw "build junction missing after -Attach on non-ASCII worktree"
}
$detachOut = (& $manageScript -Detach -ProjectPath $utf8Wt 2>&1 | Out-String)
if ($LASTEXITCODE -ne 0) {
    throw "Manage-BuildRamDisk -Detach failed on non-ASCII worktree (exit=$LASTEXITCODE): $detachOut"
}
if (Test-IsDirectoryJunction -Path (Join-Path $utf8Wt "build")) {
    throw "build junction should be unlinked after -Detach on non-ASCII worktree"
}
Write-Output "CP936_ATTACH_DETACH_OK"

$buildOut = (& $invokeScript -ProjectPath $utf8Wt -- cmd /c "echo UTF8_BUILD_OK" 2>&1 | Out-String)
if ($LASTEXITCODE -ne 0 -or $buildOut -notmatch 'UTF8_BUILD_OK') {
    throw "Invoke-CachedBuild failed on non-ASCII worktree (exit=$LASTEXITCODE): $buildOut"
}
Write-Output "CP936_UTF8_REGRESSION_OK"

$topRes = Invoke-CrbGit -RepoPath $utf8Wt -GitArgs @("rev-parse", "--show-toplevel")
if ($topRes.ExitCode -ne 0) { throw "rev-parse failed: $($topRes.ExitCode)" }
$topWin = $topRes.Text -replace '/', '\'
if (-not $topWin.Equals($utf8Wt, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "rev-parse decoded path mismatch: expected '$utf8Wt', got '$topWin'"
}

$porcRes = Invoke-CrbGit -RepoPath $utf8Wt -GitArgs @("worktree", "list", "--porcelain")
if ($porcRes.ExitCode -ne 0) { throw "worktree list failed: $($porcRes.ExitCode)" }
$expectedCentralFwd = $utf8Central -replace '\\', '/'
$expectedWtFwd = $utf8Wt -replace '\\', '/'
$wtEntries = @($porcRes.Lines | Where-Object { $_.StartsWith("worktree ") } | ForEach-Object { $_.Substring(9).Trim() })
if (-not ($wtEntries | Where-Object { $_.Equals($expectedCentralFwd, [System.StringComparison]::OrdinalIgnoreCase) })) {
    throw "worktree list missing non-ASCII central repo '$expectedCentralFwd': $($wtEntries -join '; ')"
}
if (-not ($wtEntries | Where-Object { $_.Equals($expectedWtFwd, [System.StringComparison]::OrdinalIgnoreCase) })) {
    throw "worktree list missing non-ASCII worktree '$expectedWtFwd': $($wtEntries -join '; ')"
}

$lsRes = Invoke-CrbGit -RepoPath $utf8Wt -GitArgs @("ls-files")
if ($lsRes.ExitCode -ne 0) { throw "ls-files failed: $($lsRes.ExitCode)" }
if (-not ($lsRes.Lines -contains $utf8File)) {
    throw "ls-files did not return unquoted UTF-8 filename '$utf8File': $($lsRes.Lines -join ', ')"
}
if (-not (Test-PathHasTrackedGitFiles -ProjectRoot $utf8Wt -RelativePath $utf8File)) {
    throw "Test-PathHasTrackedGitFiles failed to detect tracked non-ASCII file '$utf8File'"
}

$emptyRes = Invoke-CrbGit -RepoPath $utf8Wt -GitArgs @("ls-files", "--", "nonexistent_sentinel_file.txt")
if ($emptyRes.ExitCode -ne 0 -or $emptyRes.Lines.Count -ne 0 -or $emptyRes.Text -ne "") {
    throw "Empty stdout edge case failed: exit=$($emptyRes.ExitCode) count=$($emptyRes.Lines.Count) text='$($emptyRes.Text)'"
}

$missRes = Invoke-CrbGit -RepoPath $missingDir -GitArgs @("rev-parse", "--git-dir") -AllowFailure
if ($missRes.ExitCode -eq 0 -or [string]::IsNullOrWhiteSpace($missRes.Text)) {
    throw "Expected non-zero ExitCode and stderr text for nonexistent RepoPath: exit=$($missRes.ExitCode) text='$($missRes.Text)'"
}

$emptyMsgCommit = Invoke-CrbGit -RepoPath $utf8Wt -GitArgs @("-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "--allow-empty", "--allow-empty-message", "-m", "")
if ($emptyMsgCommit.ExitCode -ne 0) {
    throw "Invoke-CrbGit commit with empty -m '' failed: exit=$($emptyMsgCommit.ExitCode) text='$($emptyMsgCommit.Text)'"
}

$nullCfgSet = Invoke-CrbGit -RepoPath $utf8Wt -GitArgs @("config", "--local", "crb.nullArgTest", $null)
if ($nullCfgSet.ExitCode -ne 0) {
    throw "Invoke-CrbGit config with `$null arg failed: exit=$($nullCfgSet.ExitCode) text='$($nullCfgSet.Text)'"
}
$nullCfgGet = Invoke-CrbGit -RepoPath $utf8Wt -GitArgs @("config", "--local", "--get", "crb.nullArgTest")
if ($nullCfgGet.ExitCode -ne 0 -or $nullCfgGet.Text -ne "") {
    throw "Invoke-CrbGit config --get crb.nullArgTest mismatch: exit=$($nullCfgGet.ExitCode) text='$($nullCfgGet.Text)'"
}

$nullElemRes = Invoke-CrbGit -RepoPath $utf8Wt -GitArgs @("rev-parse", $null, "--is-inside-work-tree") -AllowFailure
if ($nullElemRes.ExitCode -eq 0 -or ($nullElemRes.Text -notmatch "ambiguous argument ''")) {
    throw "Expected git rev-parse to receive '' for `$null element: exit=$($nullElemRes.ExitCode) text='$($nullElemRes.Text)'"
}

$emptyArrRes = Invoke-CrbGit -RepoPath $utf8Wt -GitArgs @() -AllowFailure
if ($emptyArrRes.ExitCode -ne 1) {
    throw "Expected Invoke-CrbGit -GitArgs @() -AllowFailure exit 1 (git usage), got $($emptyArrRes.ExitCode)"
}

$directNullRes = Invoke-CrbGit -RepoPath $utf8Wt -GitArgs $null -AllowFailure
if ($directNullRes.ExitCode -ne 1) {
    throw "Expected Invoke-CrbGit -GitArgs `$null -AllowFailure exit 1 (git usage), got $($directNullRes.ExitCode)"
}

$ctx = Get-ProjectRamContext -Path $utf8Wt
if ($ctx.Kind -ne "git-worktree" -or (-not $ctx.IsGit)) {
    throw "Get-ProjectRamContext failed to detect git-worktree: Kind=$($ctx.Kind) IsGit=$($ctx.IsGit)"
}
if (-not $ctx.ProjectRoot.Equals($utf8Wt, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "Get-ProjectRamContext ProjectRoot mismatch: '$($ctx.ProjectRoot)' vs '$utf8Wt'"
}
if (-not $ctx.CentralPath.Equals($utf8Central, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "Get-ProjectRamContext CentralPath mismatch: '$($ctx.CentralPath)' vs '$utf8Central'"
}

Write-Output "CP936_GIT_HELPERS_OK"
'@
        [System.IO.File]::WriteAllText($childPs1, $childBody, (New-Object System.Text.UTF8Encoding($true)))

        $psExe = Join-Path $PSHOME "powershell.exe"
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $psExe
        $psi.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$childPs1`""
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $psi.EnvironmentVariables["ANTIGRAVITY_APP_DATA_DIR"] = $appData
        $psi.EnvironmentVariables["CRB_TEST_COMMON"] = $commonScript
        $psi.EnvironmentVariables["CRB_TEST_INVOKE"] = $invokeScript
        $psi.EnvironmentVariables["CRB_TEST_MANAGE"] = $manageScript
        $psi.EnvironmentVariables["CRB_TEST_CENTRAL"] = $utf8Central
        $psi.EnvironmentVariables["CRB_TEST_WT"] = $utf8Wt
        $psi.EnvironmentVariables["CRB_TEST_FILE"] = $utf8File
        $psi.EnvironmentVariables["CRB_TEST_MISSING"] = (Join-Path $testRoot "nonexistent_git_dir")

        $p = [System.Diagnostics.Process]::Start($psi)
        try {
            $outTask = $p.StandardOutput.ReadToEndAsync()
            $errTask = $p.StandardError.ReadToEndAsync()
            $p.WaitForExit()
            $childOut = $outTask.GetAwaiter().GetResult()
            $childErr = $errTask.GetAwaiter().GetResult()
            $childExit = [int]$p.ExitCode
        }
        finally {
            $p.Dispose()
        }

        try {
            Assert-Equal $childExit 0 "CP936 redirected child failed:`nSTDOUT:`n$childOut`nSTDERR:`n$childErr"
            Assert-True ($childOut -match 'CP936_STATUS_OK') "Expected CP936_STATUS_OK:`n$childOut"
            Assert-True ($childOut -match 'CP936_ATTACH_DETACH_OK') "Expected CP936_ATTACH_DETACH_OK:`n$childOut"
            Assert-True ($childOut -match 'CP936_UTF8_REGRESSION_OK') "Expected CP936_UTF8_REGRESSION_OK:`n$childOut"
            Assert-True ($childOut -match 'CP936_GIT_HELPERS_OK') "Expected CP936_GIT_HELPERS_OK:`n$childOut"

            $utf8Ctx = Get-ProjectRamContext -Path $utf8Wt
            $buildLink = Join-Path $utf8Wt "build"
            Assert-True (Test-IsDirectoryJunction -Path $buildLink) "build junction missing on non-ASCII worktree"
            Assert-Equal (Get-JunctionTarget -Path $buildLink) "${ramDrive}:\builds\$($utf8Ctx.ProjectKey)\build" "Non-ASCII worktree build junction target mismatch"

            $storedEntry = Get-CrbProjectEntry -ProjectKey $utf8Ctx.ProjectKey
            Assert-True ($null -ne $storedEntry) "projects.json missing entry for $($utf8Ctx.ProjectKey)"
            Assert-True (([string]$storedEntry.sourcePath).Equals($utf8Wt, [System.StringComparison]::OrdinalIgnoreCase)) "projects.json sourcePath corrupted: '$($storedEntry.sourcePath)' vs '$utf8Wt'"
        }
        finally {
            try { Remove-ProjectBuildJunctions -ProjectRoot $utf8Wt -RamDiskRoot "${ramDrive}:\" | Out-Null } catch {}
            try {
                $uCtx = Get-ProjectRamContext -Path $utf8Wt
                Remove-CrbProjectEntry -ProjectKey $uCtx.ProjectKey | Out-Null
            } catch {}
            Remove-Item -LiteralPath $childPs1 -Force -ErrorAction SilentlyContinue
            Remove-DirectoryTreeSafe -Path $utf8WtParent
            Remove-DirectoryTreeSafe -Path $utf8Central
            Reset-PkjCaseState
        }
    }

    Invoke-RegisteredCrbTests -Salt 'EncodingAndBuildMutex'
}
finally {
    if ($substMapped) {
        Remove-TestSubstDrive -DriveLetter $ramDrive
    }
    if ($null -eq $savedAppData) { Remove-Item Env:\ANTIGRAVITY_APP_DATA_DIR -ErrorAction SilentlyContinue } else { $env:ANTIGRAVITY_APP_DATA_DIR = $savedAppData }
    if ($null -eq $savedCrbData) { Remove-Item Env:\CACHED_RAM_BUILD_DATA_DIR -ErrorAction SilentlyContinue } else { $env:CACHED_RAM_BUILD_DATA_DIR = $savedCrbData }
    if ($null -eq $savedExecData) { Remove-Item Env:\ANTIGRAVITY_EXECUTABLE_DATA_DIR -ErrorAction SilentlyContinue } else { $env:ANTIGRAVITY_EXECUTABLE_DATA_DIR = $savedExecData }
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-CrbTestSuite -SuiteName "Encoding & BuildMutex"
