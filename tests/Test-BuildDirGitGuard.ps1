#Requires -Version 5.1
<#
.SYNOPSIS
    Tests .git segment rejection in Resolve-SafeRelativeBuildDir, config extraDefaultBuildDirs,
    git config rambuild.buildDir / worktree.buildDir, and all CLI entrypoints across Active, Dormant, and Disk-Fallback.
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$toolsDir = Join-Path $repoRoot "tools"
$commonScript = Join-Path $toolsDir "_RamBuildCommon.ps1"
$invokeScript = Join-Path $toolsDir "Invoke-CachedBuild.ps1"
$enterScript = Join-Path $toolsDir "Enter-BuildEnv.ps1"
$manageScript = Join-Path $toolsDir "Manage-BuildRamDisk.ps1"

. (Join-Path $PSScriptRoot "lib\TestConcurrency.ps1")
. (Join-Path $PSScriptRoot "lib\TestRunspace.ps1")
. (Join-Path $PSScriptRoot "lib\TestAssertions.ps1")
. (Join-Path $PSScriptRoot "lib\TestGitFixtures.ps1")
Initialize-CrbTestCounters

$savedAppData = $env:ANTIGRAVITY_APP_DATA_DIR
$savedCrbData = $env:CACHED_RAM_BUILD_DATA_DIR
$savedExecData = $env:ANTIGRAVITY_EXECUTABLE_DATA_DIR

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_pkj_git_" + [Guid]::NewGuid().ToString("N"))
$appData = Join-Path $testRoot "appData"
$ramBacking = Join-Path $testRoot "ramBacking"
$workRoot = Join-Path $testRoot "workRoot"
[System.IO.Directory]::CreateDirectory($appData) | Out-Null
[System.IO.Directory]::CreateDirectory($ramBacking) | Out-Null
[System.IO.Directory]::CreateDirectory($workRoot) | Out-Null

$ramDrive = $null
$substMapped = $false
$sess9 = $null

try {
    $ramDrive = New-TestSubstDrive -BackingPath $ramBacking
    $substMapped = $true

    $env:ANTIGRAVITY_APP_DATA_DIR = $appData
    Remove-Item Env:\CACHED_RAM_BUILD_DATA_DIR -ErrorAction SilentlyContinue
    Remove-Item Env:\ANTIGRAVITY_EXECUTABLE_DATA_DIR -ErrorAction SilentlyContinue

    . $commonScript

    $dataDir = Get-CrbDataDir
    $configPath = Join-Path $dataDir "config.json"

    $centralRepo = Join-Path $workRoot "My Repo"
    $wtDir = Join-Path $workRoot "wt dir\feat 1"
    $cloneRepo = Join-Path $workRoot "Clone With Spaces"
    $nonGitDir = Join-Path $workRoot "Plain Folder (v2)"

    function Reset-PkjCaseState {
        $projectsPath = Get-CrbProjectsPath
        foreach ($p in @($configPath, $projectsPath)) {
            if ([System.IO.File]::Exists($p)) {
                [System.IO.File]::Delete($p)
            }
        }
        foreach ($projPath in @($wtDir, $cloneRepo, $nonGitDir)) {
            if (-not [string]::IsNullOrWhiteSpace($projPath) -and [System.IO.Directory]::Exists($projPath)) {
                $di = New-Object System.IO.DirectoryInfo($projPath)
                foreach ($sub in $di.GetDirectories()) {
                    if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                        [System.IO.Directory]::Delete($sub.FullName, $false)
                    }
                }
            }
        }
        foreach ($top in @("builds", "cache", "plugins", "temp", "tests")) {
            $ramSub = "${ramDrive}:\$top"
            if (Test-PathEntryExists -Path $ramSub) {
                Remove-DirectoryTreeSafe -Path $ramSub
            }
        }
    }

    [System.IO.Directory]::CreateDirectory($centralRepo) | Out-Null
    [System.IO.Directory]::CreateDirectory((Split-Path -Parent $wtDir)) | Out-Null
    [System.IO.Directory]::CreateDirectory($cloneRepo) | Out-Null
    [System.IO.Directory]::CreateDirectory($nonGitDir) | Out-Null

    Invoke-GitStrict @("-C", $centralRepo, "init") | Out-Null
    Invoke-GitStrict @("-C", $centralRepo, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "init") | Out-Null
    Invoke-GitStrict @("-C", $centralRepo, "worktree", "add", $wtDir, "-b", "feat/1") | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $wtDir "platformio.ini"), "[env:esp01]`nboard = esp01_1m`n")
    [System.IO.File]::WriteAllText((Join-Path $wtDir ".gitignore"), ".pio/`n")

    Invoke-GitStrict @("-C", $cloneRepo, "init") | Out-Null
    Invoke-GitStrict @("-C", $cloneRepo, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "init") | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $cloneRepo "Cargo.toml"), "[package]`nname = `"demo`"`n")

    [System.IO.File]::WriteAllText((Join-Path $nonGitDir "CMakeLists.txt"), "cmake_minimum_required(VERSION 3.16)`n")

    $sess9 = New-TestRunspaceSession
    $invokeViaPs9 = {
        param([string]$CmdLine)
        $wrapped = "`$ErrorActionPreference = 'Stop'`n& { $CmdLine } 3>&1`nif (`$LASTEXITCODE -and `$LASTEXITCODE -ne 0) { exit `$LASTEXITCODE }"
        $res = Invoke-InRunspaceSession -Session $sess9 -WorkingDirectory $nonGitDir -ScriptText $wrapped
        return [pscustomobject]@{ ExitCode = $res.ExitCode; Output = $res.Output.Trim() }
    }

    Assert-Test "9a. Direct Resolve-SafeRelativeBuildDir & -BuildDirs CLI .git segment rejection" {

        foreach ($badRel in @('.git', '.GIT', ' .git ', '.git/', '.git\', './.git', '.\.git', '.git\objects', '.git/hooks', 'sub/.git', 'sub\.git\foo', 'sub/ .git', '.git.')) {
            $threwBad = $false
            try {
                Resolve-SafeRelativeBuildDir -RelativePath $badRel | Out-Null
            }
            catch {
                $threwBad = $_.Exception.Message -match '\.git'
            }
            Assert-True $threwBad "Resolve-SafeRelativeBuildDir must reject '$badRel'"
        }

        foreach ($goodCase in @(
            @{ Input = '.gitignore'; Expected = '.gitignore' },
            @{ Input = '.github'; Expected = '.github' },
            @{ Input = '.gitattributes'; Expected = '.gitattributes' },
            @{ Input = '.gitmodules'; Expected = '.gitmodules' },
            @{ Input = 'my.git'; Expected = 'my.git' },
            @{ Input = 'sub\.gitignore_cache'; Expected = 'sub\.gitignore_cache' }
        )) {
            $resolvedGood = Resolve-SafeRelativeBuildDir -RelativePath $goodCase.Input
            Assert-Equal $resolvedGood $goodCase.Expected "Resolve-SafeRelativeBuildDir unexpectedly altered/rejected '$($goodCase.Input)'"
        }

        $cloneCtx = Get-ProjectRamContext -Path $cloneRepo
        $wtCtx = Get-ProjectRamContext -Path $wtDir
        $cloneGitDir = Join-Path $cloneRepo ".git"
        $cloneHeadPath = Join-Path $cloneGitDir "HEAD"
        $cloneHeadBefore = [System.IO.File]::ReadAllText($cloneHeadPath)
        $cloneGitSentinel = Join-Path $cloneGitDir "sentinel.txt"
        $cloneSubRoot = Join-Path $cloneRepo "sub"
        $cloneSubGitDir = Join-Path $cloneSubRoot ".git"
        $cloneSubGitSentinel = Join-Path $cloneSubGitDir "sentinel.txt"
        $wtGitFile = Join-Path $wtDir ".git"
        Assert-True ([System.IO.File]::Exists($wtGitFile)) "Linked worktree .git file must exist before test"

        [System.IO.File]::WriteAllText($cloneGitSentinel, "git-sentinel")
        [System.IO.Directory]::CreateDirectory($cloneSubGitDir) | Out-Null
        [System.IO.File]::WriteAllText($cloneSubGitSentinel, "subgit-sentinel")

        try {
            Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $ramDrive -RootSubfolder ""
            foreach ($badCliDir in @('.git', '.git\objects', 'sub\.git')) {
                $resInv = & $invokeViaPs9 "& '$invokeScript' -ProjectPath '$cloneRepo' -BuildDirs @('$badCliDir') -- cmd /c 'echo SHOULD_FAIL'"
                Assert-True ($resInv.ExitCode -ne 0) "Active Invoke-CachedBuild with -BuildDirs '$badCliDir' must fail: $($resInv.Output)"
                Assert-True ($resInv.Output -notmatch 'SHOULD_FAIL') "Command ran despite invalid -BuildDirs '$badCliDir': $($resInv.Output)"
            }

            $resWtInv = & $invokeViaPs9 "& '$invokeScript' -ProjectPath '$wtDir' -BuildDirs @('.git') -- cmd /c 'echo SHOULD_FAIL'"
            Assert-True ($resWtInv.ExitCode -ne 0) "Active Invoke-CachedBuild on worktree with -BuildDirs '.git' must fail: $($resWtInv.Output)"
            Assert-True ($resWtInv.Output -notmatch 'SHOULD_FAIL') "Worktree command ran despite -BuildDirs '.git': $($resWtInv.Output)"

            $resEnterActive = & $invokeViaPs9 ". '$enterScript' -ProjectPath '$cloneRepo' -BuildDirs @('.git')"
            Assert-True ($resEnterActive.ExitCode -ne 0) "Active Enter-BuildEnv with -BuildDirs '.git' must fail: $($resEnterActive.Output)"

            $resManageAttach = & $invokeViaPs9 "& '$manageScript' -Attach -Migrate -ProjectPath '$cloneRepo' -BuildDirs @('.git')"
            Assert-True ($resManageAttach.ExitCode -ne 0) "Active Manage-BuildRamDisk -Attach -Migrate with -BuildDirs '.git' must fail: $($resManageAttach.Output)"

            $resManageStatus = & $invokeViaPs9 "& '$manageScript' -BuildDirs @('.git')"
            Assert-True ($resManageStatus.ExitCode -ne 0) "Manage-BuildRamDisk status with -BuildDirs '.git' must fail: $($resManageStatus.Output)"

            $resManageDetach = & $invokeViaPs9 "& '$manageScript' -Detach -BuildDirs @('.git')"
            Assert-True ($resManageDetach.ExitCode -ne 0) "Manage-BuildRamDisk -Detach with -BuildDirs '.git' must fail: $($resManageDetach.Output)"

            $resManageZeroProj = & $invokeViaPs9 "& '$manageScript' -Attach -BuildDirs @('.git')"
            Assert-True ($resManageZeroProj.ExitCode -ne 0) "Manage-BuildRamDisk -Attach (no -ProjectPath) with -BuildDirs '.git' must fail: $($resManageZeroProj.Output)"

            Assert-True ([System.IO.Directory]::Exists($cloneGitDir)) "$cloneGitDir must remain a directory"
            Assert-True (-not (Test-IsDirectoryJunction -Path $cloneGitDir)) "$cloneGitDir must not become a junction"
            Assert-Equal ([System.IO.File]::ReadAllText($cloneGitSentinel)) "git-sentinel" "$cloneGitSentinel was modified"
            Assert-Equal ([System.IO.File]::ReadAllText($cloneHeadPath)) $cloneHeadBefore "$cloneHeadPath was modified"
            Assert-True ([System.IO.Directory]::Exists($cloneSubGitDir)) "$cloneSubGitDir must remain a directory"
            Assert-True (-not (Test-IsDirectoryJunction -Path $cloneSubGitDir)) "$cloneSubGitDir must not become a junction"
            Assert-Equal ([System.IO.File]::ReadAllText($cloneSubGitSentinel)) "subgit-sentinel" "$cloneSubGitSentinel was modified"
            Assert-True ([System.IO.File]::Exists($wtGitFile)) "$wtGitFile must remain a regular file"
            Assert-True (-not (Test-IsDirectoryJunction -Path $wtGitFile)) "$wtGitFile must not become a junction"
            Assert-True (-not (Test-PathEntryExists -Path "${ramDrive}:\builds\$($cloneCtx.ProjectKey)\.git")) "RAMDisk .git must not exist for clone"
            Assert-True (-not (Test-PathEntryExists -Path "${ramDrive}:\builds\$($cloneCtx.ProjectKey)\sub\.git")) "RAMDisk sub\.git must not exist for clone"
            Assert-True (-not (Test-PathEntryExists -Path "${ramDrive}:\builds\$($wtCtx.ProjectKey)\.git")) "RAMDisk .git must not exist for worktree"
            $strayCloneLocks = @(Get-ChildItem -LiteralPath "${ramDrive}:\builds\$($cloneCtx.ProjectKey)\.build-locks" -Filter "*.json" -ErrorAction SilentlyContinue)
            Assert-Equal $strayCloneLocks.Count 0 "No build locks should remain after rejected -BuildDirs"
        }
        finally {
            Remove-Item -LiteralPath $cloneGitSentinel -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $cloneSubRoot -Recurse -Force -ErrorAction SilentlyContinue
            Reset-PkjCaseState
        }
    }

    Assert-Test "9b. Git config rambuild.buildDir / worktree.buildDir .git rejection across Active CLI entrypoints" {
        $cloneCtx = Get-ProjectRamContext -Path $cloneRepo
        $wtCtx = Get-ProjectRamContext -Path $wtDir
        $cloneHeadPath = Join-Path $cloneRepo ".git\HEAD"
        $cloneHeadBefore = [System.IO.File]::ReadAllText($cloneHeadPath)
        $wtGitFile = Join-Path $wtDir ".git"

        try {
            Invoke-GitStrict @("-C", $cloneRepo, "config", "rambuild.buildDir", ".git") | Out-Null
            Invoke-GitStrict @("-C", $centralRepo, "config", "worktree.buildDir", ".git/hooks") | Out-Null

            Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $ramDrive -RootSubfolder ""
            $resCfgActiveInv = & $invokeViaPs9 "& '$invokeScript' -ProjectPath '$cloneRepo' -- cmd /c 'echo SHOULD_FAIL'"
            Assert-True ($resCfgActiveInv.ExitCode -ne 0) "Active Invoke-CachedBuild with rambuild.buildDir=.git must fail: $($resCfgActiveInv.Output)"
            Assert-True ($resCfgActiveInv.Output -notmatch 'SHOULD_FAIL') "Active command ran despite rambuild.buildDir=.git: $($resCfgActiveInv.Output)"

            $resCfgActiveWtInv = & $invokeViaPs9 "& '$invokeScript' -ProjectPath '$wtDir' -- cmd /c 'echo SHOULD_FAIL'"
            Assert-True ($resCfgActiveWtInv.ExitCode -ne 0) "Active Invoke-CachedBuild with worktree.buildDir=.git/hooks must fail: $($resCfgActiveWtInv.Output)"
            Assert-True ($resCfgActiveWtInv.Output -notmatch 'SHOULD_FAIL') "Active worktree command ran despite worktree.buildDir=.git/hooks: $($resCfgActiveWtInv.Output)"

            $resCfgActiveEnter = & $invokeViaPs9 ". '$enterScript' -ProjectPath '$cloneRepo'"
            Assert-True ($resCfgActiveEnter.ExitCode -ne 0) "Active Enter-BuildEnv with rambuild.buildDir=.git must fail: $($resCfgActiveEnter.Output)"
            Assert-True ($resCfgActiveEnter.Output -match '\.git' -and $resCfgActiveEnter.Output -notmatch 'entered .* build env') "Active Enter-BuildEnv did not reject rambuild.buildDir=.git cleanly: $($resCfgActiveEnter.Output)"

            $resCfgActiveWtEnter = & $invokeViaPs9 ". '$enterScript' -ProjectPath '$wtDir'"
            Assert-True ($resCfgActiveWtEnter.ExitCode -ne 0) "Active Enter-BuildEnv with worktree.buildDir=.git/hooks must fail: $($resCfgActiveWtEnter.Output)"
            Assert-True ($resCfgActiveWtEnter.Output -match '\.git' -and $resCfgActiveWtEnter.Output -notmatch 'entered .* build env') "Active Enter-BuildEnv did not reject worktree.buildDir=.git/hooks cleanly: $($resCfgActiveWtEnter.Output)"

            foreach ($mArgs in @(
                @{ Label = "Active Status"; Args = "-ProjectPath '$cloneRepo'" },
                @{ Label = "Active -Detach"; Args = "-Detach -ProjectPath '$cloneRepo'" },
                @{ Label = "Active -Attach -Migrate"; Args = "-Attach -Migrate -ProjectPath '$cloneRepo'" },
                @{ Label = "Active Worktree Status"; Args = "-ProjectPath '$wtDir'" },
                @{ Label = "Active Worktree -Detach"; Args = "-Detach -ProjectPath '$wtDir'" },
                @{ Label = "Active Worktree -Attach -Migrate"; Args = "-Attach -Migrate -ProjectPath '$wtDir'" }
            )) {
                $resCfgM = & $invokeViaPs9 "& '$manageScript' $($mArgs.Args)"
                Assert-True ($resCfgM.ExitCode -ne 0) "$($mArgs.Label) Manage-BuildRamDisk with git config .git must fail: $($resCfgM.Output)"
                Assert-True ($resCfgM.Output -match '\.git') "$($mArgs.Label) Manage-BuildRamDisk missing .git error: $($resCfgM.Output)"
            }

            Assert-Equal ([System.IO.File]::ReadAllText($cloneHeadPath)) $cloneHeadBefore "$cloneHeadPath was modified"
            Assert-True ([System.IO.File]::Exists($wtGitFile)) "$wtGitFile must remain a regular file"
            Assert-True (-not (Test-PathEntryExists -Path "${ramDrive}:\builds\$($cloneCtx.ProjectKey)\.git")) "RAMDisk .git must not exist for clone"
            Assert-True (-not (Test-PathEntryExists -Path "${ramDrive}:\builds\$($wtCtx.ProjectKey)\.git")) "RAMDisk .git must not exist for worktree"
        }
        finally {
            Invoke-GitStrict @("-C", $cloneRepo, "config", "--unset-all", "rambuild.buildDir") -AllowFailure | Out-Null
            Invoke-GitStrict @("-C", $centralRepo, "config", "--unset-all", "worktree.buildDir") -AllowFailure | Out-Null
            $global:LASTEXITCODE = 0
            Reset-PkjCaseState
        }
    }

    Assert-Test "9d. Config extraDefaultBuildDirs, Dormant CLI & AllowDiskFallback .git rejection" {
        try {
            Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $ramDrive -RootSubfolder "" -ExtraDefaultBuildDirs @('.git')
            $resExtraDef = & $invokeViaPs9 "& '$invokeScript' -ProjectPath '$cloneRepo' -- cmd /c 'echo SHOULD_FAIL'"
            Assert-True ($resExtraDef.ExitCode -ne 0) "Invoke-CachedBuild with config extraDefaultBuildDirs=['.git'] must fail: $($resExtraDef.Output)"
            Assert-True ($resExtraDef.Output -notmatch 'SHOULD_FAIL') "Command ran despite extraDefaultBuildDirs=['.git']: $($resExtraDef.Output)"

            Write-TestConfig -ConfigPath $configPath -State "dormant" -DriveLetter "" -RootSubfolder ""
            $resDormantInv = & $invokeViaPs9 "& '$invokeScript' -ProjectPath '$cloneRepo' -BuildDirs @('.git') -- cmd /c 'echo SHOULD_FAIL'"
            Assert-True ($resDormantInv.ExitCode -ne 0) "Dormant Invoke-CachedBuild with -BuildDirs '.git' must fail: $($resDormantInv.Output)"
            Assert-True ($resDormantInv.Output -notmatch 'SHOULD_FAIL') "Dormant command ran despite -BuildDirs '.git': $($resDormantInv.Output)"

            $resDormantEnter = & $invokeViaPs9 ". '$enterScript' -ProjectPath '$cloneRepo' -BuildDirs @('.git')"
            Assert-True ($resDormantEnter.ExitCode -ne 0) "Dormant Enter-BuildEnv with -BuildDirs '.git' must fail: $($resDormantEnter.Output)"

            $resDormantAttach = & $invokeViaPs9 "& '$manageScript' -Attach -Migrate -ProjectPath '$cloneRepo' -BuildDirs @('.git')"
            Assert-True ($resDormantAttach.ExitCode -ne 0) "Dormant Manage-BuildRamDisk -Attach -Migrate with -BuildDirs '.git' must fail: $($resDormantAttach.Output)"

            $freshUnmounted = @(Get-FreeTestDriveLetters -Count 1)[0]
            Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $freshUnmounted -RootSubfolder ""
            $resFallbackInv = & $invokeViaPs9 "& '$invokeScript' -ProjectPath '$cloneRepo' -AllowDiskFallback -BuildDirs @('.git') -- cmd /c 'echo SHOULD_FAIL'"
            Assert-True ($resFallbackInv.ExitCode -ne 0) "Unmounted -AllowDiskFallback Invoke-CachedBuild with -BuildDirs '.git' must fail: $($resFallbackInv.Output)"
            Assert-True ($resFallbackInv.Output -notmatch 'SHOULD_FAIL') "Fallback command ran despite -BuildDirs '.git': $($resFallbackInv.Output)"

            Invoke-GitStrict @("-C", $cloneRepo, "config", "rambuild.buildDir", ".git") | Out-Null
            Invoke-GitStrict @("-C", $centralRepo, "config", "worktree.buildDir", ".git/hooks") | Out-Null
            try {
                $resCfgFbInv = & $invokeViaPs9 "& '$invokeScript' -ProjectPath '$cloneRepo' -AllowDiskFallback -- cmd /c 'echo SHOULD_FAIL'"
                Assert-True ($resCfgFbInv.ExitCode -ne 0) "Unmounted -AllowDiskFallback Invoke-CachedBuild with rambuild.buildDir=.git must fail: $($resCfgFbInv.Output)"
                Assert-True ($resCfgFbInv.Output -notmatch 'SHOULD_FAIL') "Fallback command ran despite rambuild.buildDir=.git: $($resCfgFbInv.Output)"

                $resCfgFbWtInv = & $invokeViaPs9 "& '$invokeScript' -ProjectPath '$wtDir' -AllowDiskFallback -- cmd /c 'echo SHOULD_FAIL'"
                Assert-True ($resCfgFbWtInv.ExitCode -ne 0) "Unmounted -AllowDiskFallback Invoke-CachedBuild with worktree.buildDir=.git/hooks must fail: $($resCfgFbWtInv.Output)"
                Assert-True ($resCfgFbWtInv.Output -notmatch 'SHOULD_FAIL') "Fallback worktree command ran despite worktree.buildDir=.git/hooks: $($resCfgFbWtInv.Output)"

                $resCfgFbEnter = & $invokeViaPs9 ". '$enterScript' -ProjectPath '$cloneRepo' -AllowDiskFallback"
                Assert-True ($resCfgFbEnter.ExitCode -ne 0) "Unmounted -AllowDiskFallback Enter-BuildEnv with rambuild.buildDir=.git must fail: $($resCfgFbEnter.Output)"
                Assert-True ($resCfgFbEnter.Output -match '\.git' -and $resCfgFbEnter.Output -notmatch 'entered .* build env') "Fallback Enter-BuildEnv did not reject rambuild.buildDir=.git cleanly: $($resCfgFbEnter.Output)"

                $resCfgFbWtEnter = & $invokeViaPs9 ". '$enterScript' -ProjectPath '$wtDir' -AllowDiskFallback"
                Assert-True ($resCfgFbWtEnter.ExitCode -ne 0) "Unmounted -AllowDiskFallback Enter-BuildEnv with worktree.buildDir=.git/hooks must fail: $($resCfgFbWtEnter.Output)"
                Assert-True ($resCfgFbWtEnter.Output -match '\.git' -and $resCfgFbWtEnter.Output -notmatch 'entered .* build env') "Fallback Enter-BuildEnv did not reject worktree.buildDir=.git/hooks cleanly: $($resCfgFbWtEnter.Output)"
            }
            finally {
                Invoke-GitStrict @("-C", $cloneRepo, "config", "--unset-all", "rambuild.buildDir") -AllowFailure | Out-Null
                Invoke-GitStrict @("-C", $centralRepo, "config", "--unset-all", "worktree.buildDir") -AllowFailure | Out-Null
                $global:LASTEXITCODE = 0
            }
        }
        finally {
            Reset-PkjCaseState
        }
    }

    Invoke-RegisteredCrbTests -Salt 'BuildDirGitGuard'
}
finally {
    if ($null -ne $sess9) { Close-TestRunspaceSession -Session $sess9 }
    if ($substMapped) {
        Remove-TestSubstDrive -DriveLetter $ramDrive
    }
    if ($null -eq $savedAppData) { Remove-Item Env:\ANTIGRAVITY_APP_DATA_DIR -ErrorAction SilentlyContinue } else { $env:ANTIGRAVITY_APP_DATA_DIR = $savedAppData }
    if ($null -eq $savedCrbData) { Remove-Item Env:\CACHED_RAM_BUILD_DATA_DIR -ErrorAction SilentlyContinue } else { $env:CACHED_RAM_BUILD_DATA_DIR = $savedCrbData }
    if ($null -eq $savedExecData) { Remove-Item Env:\ANTIGRAVITY_EXECUTABLE_DATA_DIR -ErrorAction SilentlyContinue } else { $env:ANTIGRAVITY_EXECUTABLE_DATA_DIR = $savedExecData }
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-CrbTestSuite -SuiteName "BuildDir Git Guard"
