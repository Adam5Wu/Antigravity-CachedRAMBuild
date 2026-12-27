#Requires -Version 5.1
<#
.SYNOPSIS
    Tests _RamBuildCommon.ps1, Invoke-CachedBuild.ps1, Enter-BuildEnv.ps1, and Manage-BuildRamDisk.ps1
    using an isolated temp workspace, ANTIGRAVITY_APP_DATA_DIR, and subst-mapped temp RAMDisk drive.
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
Initialize-CrbTestCounters

function Write-TestConfig {
    param(
        [string]$ConfigPath,
        [string]$State,
        [string]$DriveLetter,
        [string]$RootSubfolder = "",
        [object]$PendingJob = $null,
        [bool]$GenerateManualReadme = $true,
        [string[]]$ExtraDefaultBuildDirs = @()
    )
    $obj = [ordered]@{
        schemaVersion = 1
        state         = $State
        ownershipMode = "managed"
        pendingJob    = $PendingJob
        volume        = [ordered]@{
            driveLetter       = $DriveLetter
            sizeGB            = 4
            dynamic           = $true
            blockSizeExp      = 17
            fileSystem        = "NTFS"
            label             = "TESTRAM"
            defenderExclusion = $false
            aimVersion        = "1.0.0"
        }
        build         = [ordered]@{
            rootSubfolder         = $RootSubfolder
            ccacheEnabled         = $false
            ccacheMaxSizeMB       = 1024
            ccachePath            = ""
            vmWarmupEnabled       = $false
            vmWarmupTriggerMB     = 1024
            vmWarmupTargetMB      = 2048
            lowSpaceWarnMB        = 64
            generateManualReadme  = $GenerateManualReadme
            extraDefaultBuildDirs = @($ExtraDefaultBuildDirs)
        }
    }
    $dir = Split-Path -Parent $ConfigPath
    if (-not [System.IO.Directory]::Exists($dir)) {
        [System.IO.Directory]::CreateDirectory($dir) | Out-Null
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($ConfigPath, (($obj | ConvertTo-Json -Depth 6) + "`n"), $utf8NoBom)
}

$savedAppData = $env:ANTIGRAVITY_APP_DATA_DIR
$savedCrbData = $env:CACHED_RAM_BUILD_DATA_DIR
$savedExecData = $env:ANTIGRAVITY_EXECUTABLE_DATA_DIR

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_pkj_" + [Guid]::NewGuid().ToString("N"))
$appData = Join-Path $testRoot "appData"
$ramBacking = Join-Path $testRoot "ramBacking"
$workRoot = Join-Path $testRoot "workRoot"
[System.IO.Directory]::CreateDirectory($appData) | Out-Null
[System.IO.Directory]::CreateDirectory($ramBacking) | Out-Null
[System.IO.Directory]::CreateDirectory($workRoot) | Out-Null

$ramDrive = $null
$substMapped = $false
$spawnedProcs = New-Object System.Collections.Generic.List[System.Diagnostics.Process]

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
        foreach ($projPath in @($wtDir, $cloneRepo, $nonGitDir)) {
            if (-not [string]::IsNullOrWhiteSpace($projPath) -and [System.IO.Directory]::Exists($projPath)) {
                $di = New-Object System.IO.DirectoryInfo($projPath)
                foreach ($sub in $di.GetDirectories()) {
                    if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                        [System.IO.Directory]::Delete($sub.FullName, $false)
                    }
                }
                $readmeP = Join-Path $projPath "!! Manual Build Readme !!.md"
                if ([System.IO.File]::Exists($readmeP)) {
                    [System.IO.File]::Delete($readmeP)
                }
            }
        }
        foreach ($top in @("builds", "cache", "plugins", "temp", "tests", "worktrees", "sub_a")) {
            $ramSub = "${ramDrive}:\$top"
            if (Test-PathEntryExists -Path $ramSub) {
                Remove-DirectoryTreeSafe -Path $ramSub
            }
        }
    }

    # Prepare Git central repo, linked worktree, standalone git repo, and non-git folder in suite preamble
    $centralRepo = Join-Path $workRoot "My Repo"
    $wtDir = Join-Path $workRoot "wt dir\feat 1"
    $cloneRepo = Join-Path $workRoot "Clone With Spaces"
    $nonGitDir = Join-Path $workRoot "Plain Folder (v2)"

    [System.IO.Directory]::CreateDirectory($centralRepo) | Out-Null
    [System.IO.Directory]::CreateDirectory((Split-Path -Parent $wtDir)) | Out-Null
    [System.IO.Directory]::CreateDirectory($cloneRepo) | Out-Null
    [System.IO.Directory]::CreateDirectory($nonGitDir) | Out-Null

    $null = & git -C $centralRepo init
    $null = & git -C $centralRepo -c user.name="Test" -c user.email="test@example.com" -c commit.gpgsign=false commit --allow-empty -m "init"
    $null = & git -C $centralRepo worktree add $wtDir -b "feat/1"
    if ($LASTEXITCODE -ne 0) { throw "git worktree add failed." }
    [System.IO.File]::WriteAllText((Join-Path $wtDir "platformio.ini"), "[env:esp01]`nboard = esp01_1m`n")
    [System.IO.File]::WriteAllText((Join-Path $wtDir ".gitignore"), ".pio/`n")

    $null = & git -C $cloneRepo init
    $null = & git -C $cloneRepo -c user.name="Test" -c user.email="test@example.com" -c commit.gpgsign=false commit --allow-empty -m "init"
    [System.IO.File]::WriteAllText((Join-Path $cloneRepo "Cargo.toml"), "[package]`nname = `"demo`"`n")

    [System.IO.File]::WriteAllText((Join-Path $nonGitDir "CMakeLists.txt"), "cmake_minimum_required(VERSION 3.16)`n")
    $nonGitBuildDir = Join-Path $nonGitDir "build"
    [System.IO.Directory]::CreateDirectory($nonGitBuildDir) | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $nonGitBuildDir "existing.txt"), "keep-me")

    Assert-Test "1. Independent DATA_DIR isolation ignores ANTIGRAVITY_EXECUTABLE_DATA_DIR" {
        $expected = Join-Path $appData "sidecar_data\cached-ram-build\manager\data"
        $env:ANTIGRAVITY_EXECUTABLE_DATA_DIR = Join-Path $testRoot "sibling_exec_data"
        try {
            Assert-Equal (Get-CrbDataDir) $expected "Get-CrbDataDir leaked ANTIGRAVITY_EXECUTABLE_DATA_DIR"
            $env:CACHED_RAM_BUILD_DATA_DIR = Join-Path $testRoot "crb_override"
            Assert-Equal (Get-CrbDataDir) (Join-Path $testRoot "crb_override") "Get-CrbDataDir did not honor CACHED_RAM_BUILD_DATA_DIR"
        }
        finally {
            Remove-Item Env:\CACHED_RAM_BUILD_DATA_DIR -ErrorAction SilentlyContinue
            Remove-Item Env:\ANTIGRAVITY_EXECUTABLE_DATA_DIR -ErrorAction SilentlyContinue
            Reset-PkjCaseState
        }
    }

    Assert-Test "2. Standalone zero-gh / zero-git execution fallback" {
        $nonGitSub = Join-Path $workRoot ("NoGit Tool Check_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
        try {
            $psScripts = Get-ChildItem -LiteralPath $toolsDir -Filter "*.ps1" -File
            foreach ($ps in $psScripts) {
                $content = [System.IO.File]::ReadAllText($ps.FullName)
                if ($content -match 'Initialize-WorkflowTooling') {
                    throw "$($ps.Name) references Initialize-WorkflowTooling."
                }
                if ($content -match '(?m)(?:^|\s|&|\()\s*gh(?:\.exe)?\s+') {
                    throw "$($ps.Name) invokes gh CLI."
                }
            }

            [System.IO.Directory]::CreateDirectory($nonGitSub) | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $nonGitSub "CMakeLists.txt"), "cmake_minimum_required(VERSION 3.16)`n")

            $childScript = @"
`$ErrorActionPreference = 'Stop'
. '$commonScript'
`$ctx = Get-ProjectRamContext -Path '$nonGitSub'
Write-Output ("KIND=" + `$ctx.Kind + "|ISGIT=" + `$ctx.IsGit + "|KEY=" + `$ctx.ProjectKey)
"@
            $childRes = Invoke-InProcessPowerShell -ScriptText $childScript -EnvOverrides @{
                PATH = "$($env:SystemRoot)\System32;$($env:SystemRoot)\System32\WindowsPowerShell\v1.0"
            }
            $out = $childRes.Output.Trim()
            Assert-Equal $childRes.ExitCode 0 "Zero-git child powershell failed: $out"
            Assert-True ($out -match 'KIND=folder\|ISGIT=False\|KEY=_projects\\[A-Za-z0-9._-]+-[0-9a-f]{8}') "Unexpected zero-git context output: $out"
        }
        finally {
            Remove-DirectoryTreeSafe -Path $nonGitSub
            Reset-PkjCaseState
        }
    }

    Assert-Test "3. Uniform depth-2 keying, space sanitization & non-Git directory safety" {
        try {
            $wtCtx = Get-ProjectRamContext -Path $wtDir
            Assert-Equal $wtCtx.Kind "git-worktree" "Linked worktree Kind"
            Assert-Equal $wtCtx.IsGit $true "Linked worktree IsGit"
            Assert-Equal $wtCtx.ProjectKey "My-Repo\feat-1" "Linked worktree ProjectKey"

            $cloneCtx = Get-ProjectRamContext -Path $cloneRepo
            Assert-Equal $cloneCtx.Kind "git-repo" "Clone Kind"
            Assert-Equal $cloneCtx.IsGit $true "Clone IsGit"
            Assert-True ($cloneCtx.ProjectKey -match '^_projects\\Clone-With-Spaces-[0-9a-f]{8}$') "Clone ProjectKey mismatch: $($cloneCtx.ProjectKey)"

            $folderCtx = Get-ProjectRamContext -Path $nonGitDir
            Assert-Equal $folderCtx.Kind "folder" "Folder Kind"
            Assert-Equal $folderCtx.IsGit $false "Folder IsGit"
            Assert-True ($folderCtx.ProjectKey -match '^_projects\\Plain-Folder-v2-[0-9a-f]{8}$') "Folder ProjectKey mismatch: $($folderCtx.ProjectKey)"

            Assert-Equal (ConvertTo-SafeRamSegment -Name "CON") "CON-dir" "Reserved name CON"
            Assert-Equal (ConvertTo-SafeRamSegment -Name "a b..c") "a-b..c" "Segment sanitization"

            # Non-Git existing non-empty build\ skipped without -Migrate, migrated with -Migrate
            $resNoMig = Ensure-ProjectBuildJunctions -ProjectContext $folderCtx -RamDiskRoot "${ramDrive}:\" -Quiet
            Assert-True ($resNoMig.SkippedDirs -contains "build") "Expected build in SkippedDirs without -Migrate"
            Assert-True (-not (Test-IsDirectoryJunction -Path $nonGitBuildDir)) "build should remain a regular dir without -Migrate"
            Assert-Equal ([System.IO.File]::ReadAllText((Join-Path $nonGitBuildDir "existing.txt"))) "keep-me" "existing.txt altered"

            $resMig = Ensure-ProjectBuildJunctions -ProjectContext $folderCtx -RamDiskRoot "${ramDrive}:\" -Migrate -Quiet
            Assert-True ($resMig.JunctionedDirs -contains "build") "Expected build in JunctionedDirs with -Migrate"
            Assert-True (Test-IsDirectoryJunction -Path $nonGitBuildDir) "build should become a junction with -Migrate"
            Assert-Equal ([System.IO.File]::ReadAllText("${ramDrive}:\builds\$($folderCtx.ProjectKey)\build\existing.txt")) "keep-me" "existing.txt not migrated to RAM"

            Remove-ProjectBuildJunctions -ProjectRoot $nonGitDir -RamDiskRoot "${ramDrive}:\" | Out-Null
        }
        finally {
            Reset-PkjCaseState
            if (-not [System.IO.Directory]::Exists($nonGitBuildDir)) {
                [System.IO.Directory]::CreateDirectory($nonGitBuildDir) | Out-Null
            }
            [System.IO.File]::WriteAllText((Join-Path $nonGitBuildDir "existing.txt"), "keep-me")
        }
    }

    Assert-Test "4. Junction creation, unlinking, relinking (incl. .pio\libdeps) & !! Manual Build Readme !!.md" {
        $subA = "${ramDrive}:\sub_a"
        try {
            Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $ramDrive -RootSubfolder "" -GenerateManualReadme $true
            $wtCtx = Get-ProjectRamContext -Path $wtDir
            $cloneCtx = Get-ProjectRamContext -Path $cloneRepo
            $folderCtx = Get-ProjectRamContext -Path $nonGitDir

            $jRes = Ensure-ProjectBuildJunctions -ProjectContext $wtCtx -RamDiskRoot "${ramDrive}:\" -Quiet
            $pioLink = Join-Path $wtDir ".pio"
            Assert-True (Test-IsDirectoryJunction -Path $pioLink) ".pio should be a junction"
            Assert-Equal (Get-JunctionTarget -Path $pioLink) "${ramDrive}:\builds\My-Repo\feat-1\.pio" ".pio target mismatch"

            $wtReadmeOk = Write-ProjectManualBuildReadme -ProjectContext $wtCtx -RedirectedDirs @($jRes.JunctionedDirs) -RamDiskRoot "${ramDrive}:\" -RamDiskAvailable $true -PluginToolsDir $toolsDir
            Assert-True $wtReadmeOk "Worktree readme should return true"
            $wtReadmePath = Join-Path $wtDir "!! Manual Build Readme !!.md"
            Assert-True ([System.IO.File]::Exists($wtReadmePath)) "Worktree readme missing"
            Assert-True (([System.IO.File]::ReadAllText($wtReadmePath)) -match 'Invoke-CachedBuild\.ps1') "Readme missing Invoke-CachedBuild.ps1"
            $wtExclude = [System.IO.File]::ReadAllText((Join-Path $wtCtx.GitCommonDir "info\exclude"))
            Assert-True ($wtExclude -match '/!! Manual Build Readme !!.md') "Worktree info/exclude missing readme pattern"

            $cloneReadmeOk = Write-ProjectManualBuildReadme -ProjectContext $cloneCtx -RedirectedDirs @("target") -RamDiskRoot "${ramDrive}:\" -RamDiskAvailable $true -PluginToolsDir $toolsDir
            Assert-True $cloneReadmeOk "Clone readme should return true"
            $cloneExclude = [System.IO.File]::ReadAllText((Join-Path $cloneCtx.GitCommonDir "info\exclude"))
            Assert-True ($cloneExclude -match '/!! Manual Build Readme !!.md') "Clone info/exclude missing readme pattern"

            $folderReadmeOk = Write-ProjectManualBuildReadme -ProjectContext $folderCtx -RedirectedDirs @("build") -RamDiskRoot "${ramDrive}:\" -RamDiskAvailable $true -PluginToolsDir $toolsDir
            Assert-True (-not $folderReadmeOk) "Non-git folder readme must return false"
            Assert-True (-not [System.IO.File]::Exists((Join-Path $nonGitDir "!! Manual Build Readme !!.md"))) "Non-git folder must not get readme"

            # Nested .pio\libdeps\esp01\MyLib + dangling BrokenLib
            $ramBuildRoot = "${ramDrive}:\builds\My-Repo\feat-1"
            $poolLibTarget = "${ramDrive}:\cache\deps\pio-libdeps\My-Repo\abc123\esp01\MyLib"
            [System.IO.Directory]::CreateDirectory($poolLibTarget) | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $poolLibTarget "lib.h"), "#pragma once`n")
            $wtLibEnv = Join-Path $ramBuildRoot ".pio\libdeps\esp01"
            [System.IO.Directory]::CreateDirectory($wtLibEnv) | Out-Null
            New-DirectoryJunction -Path (Join-Path $wtLibEnv "MyLib") -Target $poolLibTarget
            $missingTarget = "${ramDrive}:\cache\deps\pio-libdeps\missing"
            New-DirectoryJunction -Path (Join-Path $wtLibEnv "BrokenLib") -Target $missingTarget
            [System.IO.Directory]::Delete($missingTarget, $false)

            # Move folders on RAMDrive into sub_a and relink
            [System.IO.Directory]::CreateDirectory($subA) | Out-Null
            foreach ($top in @("builds", "cache")) {
                if ([System.IO.Directory]::Exists("${ramDrive}:\$top")) {
                    [System.IO.Directory]::Move("${ramDrive}:\$top", (Join-Path $subA $top))
                }
            }
            $relink = Relink-ProjectJunctions -ProjectContext $wtCtx -OldRamRoot "${ramDrive}:\" -NewRamRoot $subA
            Assert-Equal (Get-JunctionTarget -Path $pioLink) "${ramDrive}:\sub_a\builds\My-Repo\feat-1\.pio" "Relinked .pio target"
            Assert-Equal $relink.RelinkedLibDeps 1 "RelinkedLibDeps count"
            Assert-Equal $relink.RemovedDanglingLibDeps 1 "RemovedDanglingLibDeps count"
            Assert-Equal (Get-JunctionTarget -Path "${ramDrive}:\sub_a\builds\My-Repo\feat-1\.pio\libdeps\esp01\MyLib") "${ramDrive}:\sub_a\cache\deps\pio-libdeps\My-Repo\abc123\esp01\MyLib" "Relinked MyLib target"
            Assert-True (-not (Test-PathEntryExists -Path "${ramDrive}:\sub_a\builds\My-Repo\feat-1\.pio\libdeps\esp01\BrokenLib")) "BrokenLib should be removed"

            # Remove junctions cleanly preserves RAM build files
            $removed = Remove-ProjectBuildJunctions -ProjectRoot $wtDir -RamDiskRoot $subA
            Assert-True ($removed -contains ".pio") "Expected .pio in removed junctions"
            Assert-True (-not (Test-PathEntryExists -Path $pioLink)) ".pio junction should be unlinked"
            Assert-True ([System.IO.File]::Exists("${ramDrive}:\sub_a\cache\deps\pio-libdeps\My-Repo\abc123\esp01\MyLib\lib.h")) "RAM files must stay intact"

            # Move back to root for subsequent verification
            foreach ($top in @("builds", "cache")) {
                if ([System.IO.Directory]::Exists((Join-Path $subA $top))) {
                    [System.IO.Directory]::Move((Join-Path $subA $top), "${ramDrive}:\$top")
                }
            }
        }
        finally {
            Reset-PkjCaseState
        }
    }

    Assert-Test "5. Per-process .build-locks decimal-string startFileTimeUtc & PID-reuse guard" {
        $bLock = $null
        $sleeper = $null
        try {
            Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $ramDrive -RootSubfolder ""
            $ramBuildRoot = "${ramDrive}:\builds\My-Repo\feat-1"

            $sleeper = Start-Process -FilePath (Join-Path $env:SystemRoot "System32\ping.exe") -ArgumentList @("-n", "61", "127.0.0.1") -WindowStyle Hidden -PassThru
            $spawnedProcs.Add($sleeper)
            $livePid = $sleeper.Id
            $liveFt = $sleeper.StartTime.ToFileTimeUtc().ToString([System.Globalization.CultureInfo]::InvariantCulture)

            $bLock = Acquire-RamBuildLock -RamBuildRoot $ramBuildRoot -Kind "build" -Command "pio run"
            $locksDir = Join-Path $ramBuildRoot ".build-locks"
            $sleeperLockPath = Join-Path $locksDir "${livePid}-${liveFt}.json"
            [System.IO.File]::WriteAllText($sleeperLockPath, "{`"pid`":$livePid,`"startFileTimeUtc`":`"$liveFt`",`"kind`":`"shell`",`"command`":`"Enter-BuildEnv`"}")
            $rawJson = [System.IO.File]::ReadAllText($bLock.LockPath)
            Assert-True ($rawJson -match '"startFileTimeUtc"\s*:\s*"\d+"') "startFileTimeUtc must be serialized as JSON string: $rawJson"
            $bLockFileName = [System.IO.Path]::GetFileName($bLock.LockPath)
            Assert-True ($bLockFileName -match "^$([regex]::Escape([string]$bLock.Pid))-$([regex]::Escape([string]$bLock.StartFileTimeUtc))-build-[0-9a-f]{8}\.json$") "Lock filename mismatch: $bLockFileName"
            Assert-True ([string]$bLock.Nonce -match '^[0-9a-f]{8}$') "Lock nonce mismatch: $($bLock.Nonce)"

            # Legacy <pid>-<ft>.json + new nested <pid>-<ft>-<kind>-<nonce8>.json compatibility
            $locks = @(Get-RamBuildLocks -RamBuildRoot $ramBuildRoot)
            Assert-True ($locks.Count -ge 2) "Expected >= 2 live locks (new + legacy)"

            $reusedPath = Join-Path $locksDir "${livePid}-111111111111111111.json"
            $deadPath = Join-Path $locksDir "999999-222222222222222222.json"
            $deadNewPath = Join-Path $locksDir "999999-222222222222222222-shell-deadbeef.json"
            $badNamePath = Join-Path $locksDir "badname.json"

            [System.IO.File]::WriteAllText($reusedPath, "{`"pid`":$livePid,`"startFileTimeUtc`":`"111111111111111111`",`"kind`":`"build`"}")
            [System.IO.File]::WriteAllText($deadPath, "{`"pid`":999999,`"startFileTimeUtc`":`"222222222222222222`",`"kind`":`"build`"}")
            [System.IO.File]::WriteAllText($deadNewPath, "{corrupt")
            [System.IO.File]::WriteAllText($badNamePath, "{corrupt")
            [System.IO.File]::WriteAllText($sleeperLockPath, "{corrupt")

            $prunedRes = @(Get-RamBuildLocks -RamBuildRoot $ramBuildRoot -PruneDead)
            Assert-True (-not [System.IO.File]::Exists($reusedPath)) "PID-reused mismatch lock must be pruned"
            Assert-True (-not [System.IO.File]::Exists($deadPath)) "Dead PID legacy lock must be pruned"
            Assert-True (-not [System.IO.File]::Exists($deadNewPath)) "Dead PID new-format filename-fallback lock must be pruned"
            Assert-True ([System.IO.File]::Exists($badNamePath)) "Unparseable filename must be preserved"
            Assert-True ([System.IO.File]::Exists($sleeperLockPath)) "Corrupt JSON with live <pid>-<ft> filename must be preserved"
            $hasCorruptLive = @($prunedRes | Where-Object { $_.Pid -eq $livePid -and $_.StartFileTimeUtc -eq $liveFt })
            Assert-Equal $hasCorruptLive.Count 1 "Filename fallback must recognize live lock"

            # Release outer $bLock before in-process nested build-in-shell check (shares parent $PID)
            Release-RamBuildLock -LockHandle $bLock | Out-Null
            $bLock = $null

            # Nested build-in-shell lock isolation (same $PID): Enter-BuildEnv + Invoke-CachedBuild
            $nestedChild = @"
`$ErrorActionPreference = 'Stop'
. '$enterScript' -ProjectPath '$wtDir'
try {
    `$shellLocksBefore = @(Get-ChildItem -LiteralPath '$locksDir' -Filter "`$PID-*-shell-*.json")
    if (`$shellLocksBefore.Count -ne 1) { throw "Expected 1 shell lock before nested build, got `$(`$shellLocksBefore.Count)" }
    `$shellLockName = `$shellLocksBefore[0].Name
    & '$invokeScript' -ProjectPath '$wtDir' -SkipMemWarmup -- cmd /c 'echo NESTED_OK' | Out-Null
    if (`$LASTEXITCODE -ne 0) { throw "Nested Invoke-CachedBuild failed with exit `$LASTEXITCODE" }
    `$shellLocksAfter = @(Get-ChildItem -LiteralPath '$locksDir' -Filter "`$PID-*-shell-*.json")
    if (`$shellLocksAfter.Count -ne 1 -or `$shellLocksAfter[0].Name -ne `$shellLockName) {
        throw "Nested Invoke-CachedBuild clobbered or deleted shell lock!"
    }
    `$buildLocksLeft = @(Get-ChildItem -LiteralPath '$locksDir' -Filter "`$PID-*-build-*.json")
    if (`$buildLocksLeft.Count -ne 0) { throw "Nested build lock not cleaned up" }
}
finally {
    if (Get-Command Exit-BuildEnv -ErrorAction SilentlyContinue) { Exit-BuildEnv }
}
Write-Output 'NESTED_LOCK_OK'
"@
            $nestedRes = Invoke-InProcessPowerShell -ScriptText $nestedChild
            Assert-Equal $nestedRes.ExitCode 0 "Nested build-in-shell child failed: $($nestedRes.Output)"
            Assert-True ($nestedRes.Output -match 'NESTED_LOCK_OK') "Expected NESTED_LOCK_OK: $($nestedRes.Output)"

            Remove-Item -LiteralPath $badNamePath -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $sleeperLockPath -Force -ErrorAction SilentlyContinue

            # CheckConfigActive when pendingJob != null
            Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $ramDrive -RootSubfolder "" -PendingJob @{ requestId = "r1"; action = "Rebuild" }
            $threw = $false
            try {
                Acquire-RamBuildLock -RamBuildRoot $ramBuildRoot -Kind "build" -CheckConfigActive | Out-Null
            }
            catch {
                $threw = $true
            }
            Assert-True $threw "Acquire-RamBuildLock -CheckConfigActive must throw when pendingJob != null"
            $remainingLocks = @(Get-ChildItem -LiteralPath (Join-Path $ramBuildRoot ".build-locks") -Filter "*.json" -ErrorAction SilentlyContinue)
            Assert-Equal $remainingLocks.Count 0 "Zero lock files should remain after pendingJob abort"
        }
        finally {
            if ($null -ne $bLock) { Release-RamBuildLock -LockHandle $bLock | Out-Null }
            if ($null -ne $sleeper -and (-not $sleeper.HasExited)) { $sleeper.Kill(); $sleeper.WaitForExit(3000) | Out-Null }
            Reset-PkjCaseState
        }
    }

    Assert-Test "6. Dormant pass-through, active-unmounted/intermediate fail-fast, Enter-BuildEnv & Manage-BuildRamDisk" {
        $sess6 = New-TestRunspaceSession
        $lockSleeper = $null
        $danglingBacking = Join-Path $testRoot ("dangling_backing_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
        $danglingPath = Join-Path $nonGitDir "dangling_build"
        try {
            $invokeViaPs = {
                param([string]$CmdLine)
                $wrapped = "& { $CmdLine } 3>&1`nif (`$LASTEXITCODE -and `$LASTEXITCODE -ne 0) { exit `$LASTEXITCODE }"
                $res = Invoke-InRunspaceSession -Session $sess6 -ScriptText $wrapped
                return [pscustomobject]@{ ExitCode = $res.ExitCode; Output = $res.Output.Trim() }
            }
            # 6a. Dormant pass-through
            Write-TestConfig -ConfigPath $configPath -State "dormant" -DriveLetter "" -RootSubfolder ""
            $prevTemp = $env:TEMP
            $dormantRes = & $invokeViaPs "& '$invokeScript' -ProjectPath '$nonGitDir' -- cmd /c 'echo DORMANT_OK'"
            Assert-Equal $dormantRes.ExitCode 0 "Dormant Invoke-CachedBuild failed: $($dormantRes.Output)"
            Assert-True ($dormantRes.Output -match 'Dormant mode') "Expected Dormant mode notice: $($dormantRes.Output)"
            Assert-True ($dormantRes.Output -match 'DORMANT_OK') "Expected DORMANT_OK output: $($dormantRes.Output)"
            Assert-True (-not (Test-IsDirectoryJunction -Path (Join-Path $nonGitDir "build"))) "Dormant must not create junctions"
            Assert-Equal $env:TEMP $prevTemp "Dormant must leave TEMP unchanged"

            # 6b. Dormant + dangling junction warning
            [System.IO.Directory]::CreateDirectory((Join-Path $danglingBacking "builds\dangling_test\build")) | Out-Null
            $danglingDrive = New-TestSubstDrive -BackingPath $danglingBacking -ExcludeLetters @($ramDrive)
            $danglingTarget = "${danglingDrive}:\builds\dangling_test\build"
            try {
                New-DirectoryJunction -Path $danglingPath -Target $danglingTarget
            }
            finally {
                Remove-TestSubstDrive -DriveLetter $danglingDrive
            }
            $danglingRes = & $invokeViaPs "& '$invokeScript' -ProjectPath '$nonGitDir' -BuildDirs @('dangling_build') -- cmd /c 'echo WARN_OK'"
            Assert-Equal $danglingRes.ExitCode 0 "Dormant with dangling junction must still exit 0: $($danglingRes.Output)"
            Assert-True ($danglingRes.Output -match 'Manage-BuildRamDisk\.ps1 -Detach') "Expected -Detach warning for dangling junction: $($danglingRes.Output)"
            Remove-DirectoryJunction -Path $danglingPath | Out-Null

            # 6c. Intermediate & unmounted states fail-fast unless -AllowSsdFallback
            $freshUnmounted = @(Get-FreeTestDriveLetters -Count 1 -ExcludeLetters @($ramDrive))[0]
            foreach ($badCase in @(
                @{ State = "unmounted"; Drive = $ramDrive; Pending = $null },
                @{ State = "reboot_required"; Drive = $ramDrive; Pending = $null },
                @{ State = "provisioning"; Drive = $ramDrive; Pending = $null },
                @{ State = "rebuilding"; Drive = $ramDrive; Pending = $null },
                @{ State = "active"; Drive = $ramDrive; Pending = @{ requestId = "r2"; action = "Rebuild" } },
                @{ State = "active"; Drive = $freshUnmounted; Pending = $null }
            )) {
                Write-TestConfig -ConfigPath $configPath -State $badCase.State -DriveLetter $badCase.Drive -PendingJob $badCase.Pending
                $failRes = & $invokeViaPs "& '$invokeScript' -ProjectPath '$nonGitDir' -- cmd /c 'echo SHOULD_FAIL'"
                Assert-True ($failRes.ExitCode -ne 0) "Expected fail-fast for state=$($badCase.State) drive=$($badCase.Drive), got exit 0: $($failRes.Output)"
            }
            $fbRes = & $invokeViaPs "& '$invokeScript' -ProjectPath '$nonGitDir' -AllowSsdFallback -- cmd /c 'echo FALLBACK_OK'"
            Assert-Equal $fbRes.ExitCode 0 "AllowSsdFallback failed: $($fbRes.Output)"
            Assert-True ($fbRes.Output -match 'FALLBACK_OK') "Expected FALLBACK_OK output"

            Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $ramDrive -RootSubfolder ""

            # 6d. Enter-BuildEnv + prompt + lock + Exit-BuildEnv (reuses warm $sess6)
            $ramWtRoot = "${ramDrive}:\builds\My-Repo\feat-1"
            $shellScript = @"
function prompt { 'ORIG> ' }
. '$enterScript' -ProjectPath '$wtDir'
`$pInside = prompt
if (-not `$pInside.StartsWith('[RAM:')) { throw "Expected [RAM: prompt, got: `$pInside" }
`$locks = @(Get-ChildItem -LiteralPath '$ramWtRoot\.build-locks' -Filter '*.json')
if (`$locks.Count -ne 1) { throw "Expected 1 shell lock, got `$(`$locks.Count)" }
`$lockJson = Get-Content -LiteralPath `$locks[0].FullName -Raw | ConvertFrom-Json
if (`$lockJson.kind -ne 'shell') { throw "Expected kind=shell, got `$(`$lockJson.kind)" }
Push-Location '$workRoot'
`$pOutside = prompt
if (`$pOutside -notmatch '\[OUTSIDE-PROJECT!\]') { throw "Expected [OUTSIDE-PROJECT!] in `$pOutside" }
Pop-Location
Exit-BuildEnv
`$locksAfter = @(Get-ChildItem -LiteralPath '$ramWtRoot\.build-locks' -Filter '*.json' -ErrorAction SilentlyContinue)
if (`$locksAfter.Count -ne 0) { throw "Exit-BuildEnv did not remove lock" }
if ((prompt) -ne 'ORIG> ') { throw "Exit-BuildEnv did not restore prompt" }
Write-Output 'SHELL_OK'
"@
            $shellRes = Invoke-InRunspaceSession -Session $sess6 -WorkingDirectory $nonGitDir -ScriptText $shellScript
            Assert-Equal $shellRes.ExitCode 0 "Enter-BuildEnv test failed: $($shellRes.Output)"
            Assert-True ($shellRes.Output -match 'SHELL_OK') "Expected SHELL_OK: $($shellRes.Output)"

            # 6e. Manage-BuildRamDisk.ps1 (-Status read-only, -Attach, -Prune, -Detach)
            $deadLockPath = Join-Path $ramWtRoot ".build-locks\999998-123456789012345678.json"
            [System.IO.File]::WriteAllText($deadLockPath, '{"pid":999998,"startFileTimeUtc":"123456789012345678","kind":"build"}')
            $statusRes = Invoke-InRunspaceSession -Session $sess6 -WorkingDirectory $wtDir -ScriptText "& '$manageScript'"
            Assert-Equal $statusRes.ExitCode 0 "Manage-BuildRamDisk -Status failed: $($statusRes.Output)"
            Assert-True ([System.IO.File]::Exists($deadLockPath)) "Manage-BuildRamDisk -Status must be strictly read-only and NOT prune dead locks"
            Remove-Item -LiteralPath $deadLockPath -Force

            # Attach & Detach with live lock block
            $attachRes = Invoke-InRunspaceSession -Session $sess6 -WorkingDirectory $wtDir -ScriptText "& '$manageScript' -Attach -ProjectPath '$wtDir'"
            Assert-Equal $attachRes.ExitCode 0 "Manage-BuildRamDisk -Attach failed: $($attachRes.Output)"
            Assert-True (Test-IsDirectoryJunction -Path (Join-Path $wtDir ".pio")) "Attach should ensure .pio junction"

            $orphanDir = "${ramDrive}:\builds\OrphanRepo\orphan-wt"
            $lockedOrphanDir = "${ramDrive}:\builds\OrphanRepo\locked-orphan"
            $pluginsKeep = "${ramDrive}:\plugins\keep-me\data.txt"
            $cacheKeep = "${ramDrive}:\cache\ccache\keep.txt"
            [System.IO.Directory]::CreateDirectory($orphanDir) | Out-Null
            [System.IO.Directory]::CreateDirectory($lockedOrphanDir) | Out-Null
            [System.IO.Directory]::CreateDirectory((Split-Path -Parent $pluginsKeep)) | Out-Null
            [System.IO.Directory]::CreateDirectory((Split-Path -Parent $cacheKeep)) | Out-Null
            [System.IO.File]::WriteAllText($pluginsKeep, "p")
            [System.IO.File]::WriteAllText($cacheKeep, "c")

            $lockSleeper = Start-Process -FilePath (Join-Path $env:SystemRoot "System32\ping.exe") -ArgumentList @("-n", "61", "127.0.0.1") -WindowStyle Hidden -PassThru
            $spawnedProcs.Add($lockSleeper)
            $lFt = $lockSleeper.StartTime.ToFileTimeUtc().ToString([System.Globalization.CultureInfo]::InvariantCulture)
            $orphanLockDir = Join-Path $lockedOrphanDir ".build-locks"
            [System.IO.Directory]::CreateDirectory($orphanLockDir) | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $orphanLockDir "$($lockSleeper.Id)-$lFt.json"), "{`"pid`":$($lockSleeper.Id),`"startFileTimeUtc`":`"$lFt`",`"kind`":`"build`"}")

            $pruneRes = Invoke-InRunspaceSession -Session $sess6 -WorkingDirectory $wtDir -ScriptText "& '$manageScript' -Prune"
            Assert-Equal $pruneRes.ExitCode 0 "Manage-BuildRamDisk -Prune failed: $($pruneRes.Output)"
            Assert-True (-not [System.IO.Directory]::Exists($orphanDir)) "Unlocked orphan should be pruned"
            Assert-True ([System.IO.Directory]::Exists($lockedOrphanDir)) "Locked orphan must NOT be pruned"
            Assert-True ([System.IO.File]::Exists($pluginsKeep)) "plugins\ must be preserved by -Prune"
            Assert-True ([System.IO.File]::Exists($cacheKeep)) "cache\ must be preserved by -Prune"

            # Detach blocked by live lock on wtDir
            $wtLockDir = Join-Path $ramWtRoot ".build-locks"
            [System.IO.Directory]::CreateDirectory($wtLockDir) | Out-Null
            $wtLockFile = Join-Path $wtLockDir "$($lockSleeper.Id)-$lFt.json"
            [System.IO.File]::WriteAllText($wtLockFile, "{`"pid`":$($lockSleeper.Id),`"startFileTimeUtc`":`"$lFt`",`"kind`":`"build`"}")
            $detachRes = & $invokeViaPs "& '$manageScript' -Detach -ProjectPath '$wtDir'"
            Assert-True ($detachRes.ExitCode -ne 0) "Manage-BuildRamDisk -Detach -ProjectPath must fail when locked: $($detachRes.Output)"
            Remove-Item -LiteralPath $wtLockFile -Force
            if (-not $lockSleeper.HasExited) { $lockSleeper.Kill(); $lockSleeper.WaitForExit(3000) | Out-Null }

            # Detach works even in Dormant mode when unlocked
            Write-TestConfig -ConfigPath $configPath -State "dormant" -DriveLetter ""
            $detachDormantRes = Invoke-InRunspaceSession -Session $sess6 -WorkingDirectory $wtDir -ScriptText "& '$manageScript' -Detach -ProjectPath '$wtDir'"
            Assert-Equal $detachDormantRes.ExitCode 0 "Manage-BuildRamDisk -Detach in Dormant failed: $($detachDormantRes.Output)"
            Assert-True (-not (Test-PathEntryExists -Path (Join-Path $wtDir ".pio"))) "Detach must unlink .pio junction in Dormant"
        }
        finally {
            Close-TestRunspaceSession -Session $sess6
            if ($null -ne $lockSleeper -and (-not $lockSleeper.HasExited)) {
                try { $lockSleeper.Kill(); $lockSleeper.WaitForExit(3000) | Out-Null } catch {}
            }
            if (Test-IsDirectoryJunction -Path $danglingPath) {
                Remove-DirectoryJunction -Path $danglingPath | Out-Null
            }
            Remove-DirectoryTreeSafe -Path $danglingBacking
            Reset-PkjCaseState
        }
    }

    Assert-Test "7. Non-FileSystem PSDrive (Env:\) guard" {
        Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $ramDrive -RootSubfolder ""
        Push-Location "Env:\"
        try {
            $threwOmit = $false
            try { Resolve-CrbCallerPath | Out-Null } catch { $threwOmit = $_.Exception.Message -match 'not a FileSystem directory' }
            Assert-True $threwOmit "Omitted path from Env:\ must throw 'not a FileSystem directory'"

            $threwRel = $false
            try { Resolve-CrbCallerPath -Path "relative\dir" | Out-Null } catch { $threwRel = $_.Exception.Message -match 'non-FileSystem location' }
            Assert-True $threwRel "Relative path from Env:\ must throw 'non-FileSystem location'"

            $threwPs = $false
            try { Resolve-CrbCallerPath -Path "Env:\TEMP" | Out-Null } catch { $threwPs = $_.Exception.Message -match "non-FileSystem provider 'Environment'" }
            Assert-True $threwPs "Env:\TEMP must throw non-FileSystem provider 'Environment'"

            $envRes = Invoke-InProcessPowerShell -ScriptText "Push-Location 'Env:\'`ntry { & '$invokeScript' -ProjectPath '$wtDir' -- cmd /c 'echo ENV_OK' } finally { Pop-Location }"
            Assert-Equal $envRes.ExitCode 0 "Explicit -ProjectPath from Env:\ failed: $($envRes.Output)"
            Assert-True ($envRes.Output -match 'ENV_OK') "Expected ENV_OK output"
        }
        finally {
            Pop-Location
            Reset-PkjCaseState
        }
    }

    Assert-Test "8. Registered plugin bundle (lib-readonly, shared/, base-junction Push-Location, Env:\ guard, LASTEXITCODE)" {
        $regScript = Join-Path $repoRoot "Register-Plugin.ps1"
        $regSrc = [System.IO.File]::ReadAllText($regScript)
        Assert-True ($regSrc -notmatch "Add\(['""]tools\\Elevated-AimProvisioner\.ps1") "Register-Plugin.ps1 must not require removed tools\Elevated-AimProvisioner.ps1"
        Assert-True ($regSrc -notmatch "InstallAgentToolingShims") "Register-Plugin.ps1 must not define removed -InstallAgentToolingShims"
        Assert-True ($regSrc -match "lib-readonly") "Register-Plugin.ps1 must sync tools\lib-readonly"
        foreach ($roFile in @("AimReadOnlyCommon.ps1", "AimDiscovery.ps1", "AimTrust.ps1", "trusted-aim-releases.json")) {
            Assert-True ($regSrc -match [regex]::Escape($roFile)) "Register-Plugin.ps1 must reference read-only file '$roFile'"
        }

        $shimIsoRoot = Join-Path $testRoot "shim_iso"
        $fakeUserHome = Join-Path $shimIsoRoot "home"
        $fakePluginRoot = Join-Path $fakeUserHome ".gemini\config\plugins\cached-ram-build"
        $ramWtTarget = "${ramDrive}:\worktrees\DemoRepo\ephem-slug"
        $wsSpaceDir = Join-Path $shimIsoRoot "Workspace With Spaces"
        $wsBaseJunction = Join-Path $wsSpaceDir "ephem-slug"

        foreach ($d in @($ramWtTarget, $wsSpaceDir)) {
            [System.IO.Directory]::CreateDirectory($d) | Out-Null
        }

        $null = & cmd /c mklink /J "`"$wsBaseJunction`"" "`"$ramWtTarget`""
        if ($LASTEXITCODE -ne 0) { throw "mklink /J for base junction failed." }

        $invokeToolPath = Join-Path $fakePluginRoot "tools\Invoke-CachedBuild.ps1"
        $enterToolPath = Join-Path $fakePluginRoot "tools\Enter-BuildEnv.ps1"
        $manageToolPath = Join-Path $fakePluginRoot "tools\Manage-BuildRamDisk.ps1"

        $regRes = Invoke-InProcessPowerShell -ScriptText "& '$regScript' -PluginRoot '$fakePluginRoot'"
        Assert-Equal $regRes.ExitCode 0 "Register-Plugin.ps1 failed: $($regRes.Output)"

        Assert-True ([System.IO.File]::Exists($invokeToolPath)) "Registered tools\Invoke-CachedBuild.ps1 missing"
        Assert-True ([System.IO.File]::Exists($enterToolPath)) "Registered tools\Enter-BuildEnv.ps1 missing"
        Assert-True ([System.IO.File]::Exists($manageToolPath)) "Registered tools\Manage-BuildRamDisk.ps1 missing"
        Assert-True ([System.IO.File]::Exists((Join-Path $fakePluginRoot "shared\ps\SafeDelete.ps1"))) "Registered shared\ps\SafeDelete.ps1 missing"
        foreach ($roFile in @("AimReadOnlyCommon.ps1", "AimDiscovery.ps1", "AimTrust.ps1", "trusted-aim-releases.json")) {
            Assert-True ([System.IO.File]::Exists((Join-Path $fakePluginRoot "tools\lib-readonly\$roFile"))) "Registered tools\lib-readonly\$roFile missing"
        }
        foreach ($excludedRel in @(
            "tools\Elevated-AimProvisioner.ps1",
            "tools\lib-readonly\Elevated-AimProvisioner.ps1",
            "tools\lib-readonly\AimCommon.ps1",
            "tools\lib-readonly\AimInstaller.ps1",
            "tools\lib-readonly\AimVolume.ps1",
            "tools\lib-readonly\AimSelfUpdate.ps1",
            "tools\lib-readonly\manifest-meta.json",
            "provisioner"
        )) {
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $fakePluginRoot $excludedRel))) "Registered bundle must exclude High-IL artifact '$excludedRel'"
        }

        Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $ramDrive -RootSubfolder ""
        try {
            $bundleTestCmd = @"
`$ErrorActionPreference = 'Stop'
# 1. Registered Invoke-CachedBuild accepts space-containing base junction via -ProjectPath & scopes TEMP to RAMDisk
`$invOut = (& '$invokeToolPath' -ProjectPath '$wsBaseJunction' -- cmd /c 'echo TEMP=%TEMP%' 2>&1 | Out-String)
if (`$LASTEXITCODE -ne 0 -or `$invOut -notmatch [regex]::Escape('${ramDrive}:\temp\')) { throw "Registered Invoke-CachedBuild did not scope TEMP on base junction: `$invOut" }

# 2. Registered Enter-BuildEnv activates [RAM:...] prompt & per-user TEMP cleanly inside base junction
Push-Location -LiteralPath '$wsBaseJunction'
. '$enterToolPath'
if (`$env:TEMP -notlike '${ramDrive}:\temp\*') { throw "Registered Enter-BuildEnv did not scope TEMP (got `$env:TEMP)" }
`$p = prompt
if (`$p -notmatch '\[RAM:') { throw "Registered Enter-BuildEnv prompt did not show [RAM:...]: `$p" }
if (`$p -match '\[OUTSIDE-PROJECT!\]') { throw "Registered Enter-BuildEnv prompt falsely showed [OUTSIDE-PROJECT!]: `$p" }
Exit-BuildEnv
Pop-Location

# 3. Non-FileSystem PSDrive (Env:\) omitted -ProjectPath gives clean error, explicit -ProjectPath succeeds
Push-Location 'Env:\'
try {
    `$enterEnvErr = ''
    try { . '$enterToolPath' } catch { `$enterEnvErr = `$_.Exception.Message }
    if (`$enterEnvErr -notmatch 'not a FileSystem directory') { throw "Registered Enter-BuildEnv from Env:\ expected clean FileSystem error, got: `$enterEnvErr" }

    `$invokeEnvErr = ''
    try { & '$invokeToolPath' -- cmd /c 'echo NO' } catch { `$invokeEnvErr = `$_.Exception.Message }
    if (`$invokeEnvErr -notmatch 'not a FileSystem directory') { throw "Registered Invoke-CachedBuild from Env:\ expected clean FileSystem error, got: `$invokeEnvErr" }

    `$envExpOut = (& '$invokeToolPath' -ProjectPath '$wsBaseJunction' -- cmd /c 'echo ENV_PASS' 2>&1 | Out-String)
    if (`$LASTEXITCODE -ne 0 -or `$envExpOut -notmatch 'ENV_PASS') { throw "Registered Invoke-CachedBuild explicit -ProjectPath from Env:\ failed: `$envExpOut" }
} finally {
    Pop-Location
}

# 4. Registered Manage-BuildRamDisk.ps1 tool on non-Git folder leaves `$LASTEXITCODE = 0
`$null = & '$manageToolPath' -ProjectPath '$nonGitDir'
if (`$LASTEXITCODE -ne 0) { throw "Manage-BuildRamDisk.ps1 on non-Git folder leaked LASTEXITCODE=`$LASTEXITCODE" }
Write-Output 'BUNDLE_SYNERGY_OK'
"@
            $bundleRunRes = Invoke-InProcessPowerShell -ScriptText $bundleTestCmd -EnvOverrides @{ USERPROFILE = $fakeUserHome }
            Assert-Equal $bundleRunRes.ExitCode 0 "Registered bundle test failed: $($bundleRunRes.Output)"
            Assert-True ($bundleRunRes.Output -match 'BUNDLE_SYNERGY_OK') "Expected BUNDLE_SYNERGY_OK: $($bundleRunRes.Output)"
        }
        finally {
            Remove-DirectoryJunction -Path $wsBaseJunction | Out-Null
            Remove-DirectoryTreeSafe -Path $shimIsoRoot
            Reset-PkjCaseState
        }
    }

    Assert-Test "9. Reject .git segment in Resolve-SafeRelativeBuildDir and CLIs (T2-F2-02)" {
        $sess9 = $null
        $invokeViaPs9 = {
            param([string]$CmdLine)
            $wrapped = "`$ErrorActionPreference = 'Stop'`n& { $CmdLine } 3>&1`nif (`$LASTEXITCODE -and `$LASTEXITCODE -ne 0) { exit `$LASTEXITCODE }"
            $res = Invoke-InRunspaceSession -Session $sess9 -WorkingDirectory $nonGitDir -ScriptText $wrapped
            return [pscustomobject]@{ ExitCode = $res.ExitCode; Output = $res.Output.Trim() }
        }

        # 9a. Direct Resolve-SafeRelativeBuildDir rejections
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

        # 9b. Direct Resolve-SafeRelativeBuildDir acceptances (substring-only names remain allowed)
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

        # 9c. CLI subprocess rejection & on-disk .git preservation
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

        $sess9 = New-TestRunspaceSession
        try {
            # Active mode CLI failures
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

            # config.json extraDefaultBuildDirs = ['.git'] on Git repo (Active)
            Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $ramDrive -RootSubfolder "" -ExtraDefaultBuildDirs @('.git')
            $resExtraDef = & $invokeViaPs9 "& '$invokeScript' -ProjectPath '$cloneRepo' -- cmd /c 'echo SHOULD_FAIL'"
            Assert-True ($resExtraDef.ExitCode -ne 0) "Invoke-CachedBuild with config extraDefaultBuildDirs=['.git'] must fail: $($resExtraDef.Output)"
            Assert-True ($resExtraDef.Output -notmatch 'SHOULD_FAIL') "Command ran despite extraDefaultBuildDirs=['.git']: $($resExtraDef.Output)"

            # Dormant mode failures
            Write-TestConfig -ConfigPath $configPath -State "dormant" -DriveLetter "" -RootSubfolder ""
            $resDormantInv = & $invokeViaPs9 "& '$invokeScript' -ProjectPath '$cloneRepo' -BuildDirs @('.git') -- cmd /c 'echo SHOULD_FAIL'"
            Assert-True ($resDormantInv.ExitCode -ne 0) "Dormant Invoke-CachedBuild with -BuildDirs '.git' must fail: $($resDormantInv.Output)"
            Assert-True ($resDormantInv.Output -notmatch 'SHOULD_FAIL') "Dormant command ran despite -BuildDirs '.git': $($resDormantInv.Output)"

            $resDormantEnter = & $invokeViaPs9 ". '$enterScript' -ProjectPath '$cloneRepo' -BuildDirs @('.git')"
            Assert-True ($resDormantEnter.ExitCode -ne 0) "Dormant Enter-BuildEnv with -BuildDirs '.git' must fail: $($resDormantEnter.Output)"

            $resDormantAttach = & $invokeViaPs9 "& '$manageScript' -Attach -Migrate -ProjectPath '$cloneRepo' -BuildDirs @('.git')"
            Assert-True ($resDormantAttach.ExitCode -ne 0) "Dormant Manage-BuildRamDisk -Attach -Migrate with -BuildDirs '.git' must fail: $($resDormantAttach.Output)"

            # Unmounted + -AllowSsdFallback failure
            $freshUnmounted9 = @(Get-FreeTestDriveLetters -Count 1)[0]
            Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $freshUnmounted9 -RootSubfolder ""
            $resFallbackInv = & $invokeViaPs9 "& '$invokeScript' -ProjectPath '$cloneRepo' -AllowSsdFallback -BuildDirs @('.git') -- cmd /c 'echo SHOULD_FAIL'"
            Assert-True ($resFallbackInv.ExitCode -ne 0) "Unmounted -AllowSsdFallback Invoke-CachedBuild with -BuildDirs '.git' must fail: $($resFallbackInv.Output)"
            Assert-True ($resFallbackInv.Output -notmatch 'SHOULD_FAIL') "Fallback command ran despite -BuildDirs '.git': $($resFallbackInv.Output)"

            # 9d. Git config rambuild.buildDir / worktree.buildDir rejection across all modes & CLIs
            & git -C $cloneRepo config rambuild.buildDir ".git"
            if ($LASTEXITCODE -ne 0) { throw "Failed to set rambuild.buildDir on $cloneRepo" }
            & git -C $centralRepo config worktree.buildDir ".git/hooks"
            if ($LASTEXITCODE -ne 0) { throw "Failed to set worktree.buildDir on $centralRepo" }

            # Active mode with git config rambuild.buildDir=.git & worktree.buildDir=.git/hooks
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

            # Dormant mode with git config
            Write-TestConfig -ConfigPath $configPath -State "dormant" -DriveLetter "" -RootSubfolder ""
            $resCfgDormantInv = & $invokeViaPs9 "& '$invokeScript' -ProjectPath '$cloneRepo' -- cmd /c 'echo SHOULD_FAIL'"
            Assert-True ($resCfgDormantInv.ExitCode -ne 0) "Dormant Invoke-CachedBuild with rambuild.buildDir=.git must fail: $($resCfgDormantInv.Output)"
            Assert-True ($resCfgDormantInv.Output -notmatch 'SHOULD_FAIL') "Dormant command ran despite rambuild.buildDir=.git: $($resCfgDormantInv.Output)"

            $resCfgDormantWtInv = & $invokeViaPs9 "& '$invokeScript' -ProjectPath '$wtDir' -- cmd /c 'echo SHOULD_FAIL'"
            Assert-True ($resCfgDormantWtInv.ExitCode -ne 0) "Dormant Invoke-CachedBuild with worktree.buildDir=.git/hooks must fail: $($resCfgDormantWtInv.Output)"
            Assert-True ($resCfgDormantWtInv.Output -notmatch 'SHOULD_FAIL') "Dormant worktree command ran despite worktree.buildDir=.git/hooks: $($resCfgDormantWtInv.Output)"

            $resCfgDormantEnter = & $invokeViaPs9 ". '$enterScript' -ProjectPath '$cloneRepo'"
            Assert-True ($resCfgDormantEnter.ExitCode -ne 0) "Dormant Enter-BuildEnv with rambuild.buildDir=.git must fail: $($resCfgDormantEnter.Output)"
            Assert-True ($resCfgDormantEnter.Output -match '\.git' -and $resCfgDormantEnter.Output -notmatch 'entered .* build env') "Dormant Enter-BuildEnv did not reject rambuild.buildDir=.git cleanly: $($resCfgDormantEnter.Output)"

            $resCfgDormantWtEnter = & $invokeViaPs9 ". '$enterScript' -ProjectPath '$wtDir'"
            Assert-True ($resCfgDormantWtEnter.ExitCode -ne 0) "Dormant Enter-BuildEnv with worktree.buildDir=.git/hooks must fail: $($resCfgDormantWtEnter.Output)"
            Assert-True ($resCfgDormantWtEnter.Output -match '\.git' -and $resCfgDormantWtEnter.Output -notmatch 'entered .* build env') "Dormant Enter-BuildEnv did not reject worktree.buildDir=.git/hooks cleanly: $($resCfgDormantWtEnter.Output)"

            foreach ($mArgs in @(
                @{ Label = "Dormant Status"; Args = "-ProjectPath '$cloneRepo'" },
                @{ Label = "Dormant -Detach"; Args = "-Detach -ProjectPath '$cloneRepo'" },
                @{ Label = "Dormant -Attach -Migrate"; Args = "-Attach -Migrate -ProjectPath '$cloneRepo'" },
                @{ Label = "Dormant Worktree Status"; Args = "-ProjectPath '$wtDir'" },
                @{ Label = "Dormant Worktree -Detach"; Args = "-Detach -ProjectPath '$wtDir'" },
                @{ Label = "Dormant Worktree -Attach -Migrate"; Args = "-Attach -Migrate -ProjectPath '$wtDir'" }
            )) {
                $resCfgM = & $invokeViaPs9 "& '$manageScript' $($mArgs.Args)"
                Assert-True ($resCfgM.ExitCode -ne 0) "$($mArgs.Label) Manage-BuildRamDisk with git config .git must fail: $($resCfgM.Output)"
                Assert-True ($resCfgM.Output -match '\.git') "$($mArgs.Label) Manage-BuildRamDisk missing .git error: $($resCfgM.Output)"
            }

            # Unmounted + -AllowSsdFallback with git config
            Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $freshUnmounted9 -RootSubfolder ""
            $resCfgFbInv = & $invokeViaPs9 "& '$invokeScript' -ProjectPath '$cloneRepo' -AllowSsdFallback -- cmd /c 'echo SHOULD_FAIL'"
            Assert-True ($resCfgFbInv.ExitCode -ne 0) "Unmounted -AllowSsdFallback Invoke-CachedBuild with rambuild.buildDir=.git must fail: $($resCfgFbInv.Output)"
            Assert-True ($resCfgFbInv.Output -notmatch 'SHOULD_FAIL') "Fallback command ran despite rambuild.buildDir=.git: $($resCfgFbInv.Output)"

            $resCfgFbWtInv = & $invokeViaPs9 "& '$invokeScript' -ProjectPath '$wtDir' -AllowSsdFallback -- cmd /c 'echo SHOULD_FAIL'"
            Assert-True ($resCfgFbWtInv.ExitCode -ne 0) "Unmounted -AllowSsdFallback Invoke-CachedBuild with worktree.buildDir=.git/hooks must fail: $($resCfgFbWtInv.Output)"
            Assert-True ($resCfgFbWtInv.Output -notmatch 'SHOULD_FAIL') "Fallback worktree command ran despite worktree.buildDir=.git/hooks: $($resCfgFbWtInv.Output)"

            $resCfgFbEnter = & $invokeViaPs9 ". '$enterScript' -ProjectPath '$cloneRepo' -AllowSsdFallback"
            Assert-True ($resCfgFbEnter.ExitCode -ne 0) "Unmounted -AllowSsdFallback Enter-BuildEnv with rambuild.buildDir=.git must fail: $($resCfgFbEnter.Output)"
            Assert-True ($resCfgFbEnter.Output -match '\.git' -and $resCfgFbEnter.Output -notmatch 'entered .* build env') "Fallback Enter-BuildEnv did not reject rambuild.buildDir=.git cleanly: $($resCfgFbEnter.Output)"

            $resCfgFbWtEnter = & $invokeViaPs9 ". '$enterScript' -ProjectPath '$wtDir' -AllowSsdFallback"
            Assert-True ($resCfgFbWtEnter.ExitCode -ne 0) "Unmounted -AllowSsdFallback Enter-BuildEnv with worktree.buildDir=.git/hooks must fail: $($resCfgFbWtEnter.Output)"
            Assert-True ($resCfgFbWtEnter.Output -match '\.git' -and $resCfgFbWtEnter.Output -notmatch 'entered .* build env') "Fallback Enter-BuildEnv did not reject worktree.buildDir=.git/hooks cleanly: $($resCfgFbWtEnter.Output)"

            # Unset git configs and verify stale non-existent project entry in projects.json does not crash Status
            & git -C $cloneRepo config --unset-all rambuild.buildDir 2>$null | Out-Null
            & git -C $centralRepo config --unset-all worktree.buildDir 2>$null | Out-Null
            $global:LASTEXITCODE = 0
            $staleProjDir = Join-Path $testRoot "stale_deleted_proj"
            [System.IO.Directory]::CreateDirectory($staleProjDir) | Out-Null
            $staleCtx = Get-ProjectRamContext -Path $staleProjDir
            Upsert-CrbProjectEntry -ProjectContext $staleCtx -RamRoot "${ramDrive}:\" -JunctionedDirs @("build") -Stack "Generic" | Out-Null
            Remove-Item -LiteralPath $staleProjDir -Recurse -Force
            Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $ramDrive -RootSubfolder ""
            $resStaleStatus = & $invokeViaPs9 "Set-Location '$nonGitDir'; & '$manageScript'"
            Assert-Equal $resStaleStatus.ExitCode 0 "Manage-BuildRamDisk Status from non-repo dir with stale projects.json entry must not crash: $($resStaleStatus.Output)"
            Remove-CrbProjectEntry -ProjectKey $staleCtx.ProjectKey | Out-Null

            # Verify .git on disk and linked worktree .git file completely untouched and nothing created on RAMDisk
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
            Close-TestRunspaceSession -Session $sess9
            & git -C $cloneRepo config --unset-all rambuild.buildDir 2>$null | Out-Null
            & git -C $centralRepo config --unset-all worktree.buildDir 2>$null | Out-Null
            $global:LASTEXITCODE = 0
            Remove-Item -LiteralPath $cloneGitSentinel -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $cloneSubRoot -Recurse -Force -ErrorAction SilentlyContinue
            Reset-PkjCaseState
        }
    }

    Assert-Test "10. CP936 redirected ProcessStartInfo with non-ASCII (alpha-beta + CJK) Git repo/worktree/files" {
        $utf8Tag = ([char]0x03B1) + ([char]0x03B2) + " " + ([char]0x6D4B) + ([char]0x8BD5)
        $utf8Central = Join-Path $workRoot ("$utf8Tag Repo")
        $utf8WtParent = Join-Path $workRoot ("wt_$utf8Tag")
        $utf8Wt = Join-Path $utf8WtParent ("feat $utf8Tag")
        $utf8File = "$utf8Tag.txt"

        [System.IO.Directory]::CreateDirectory($utf8Central) | Out-Null
        [System.IO.Directory]::CreateDirectory($utf8WtParent) | Out-Null

        $null = & git -C $utf8Central init
        if ($LASTEXITCODE -ne 0) { throw "git init failed for non-ASCII central repo" }
        $null = & git -C $utf8Central -c user.name="Test" -c user.email="test@example.com" -c commit.gpgsign=false commit --allow-empty -m "init"
        if ($LASTEXITCODE -ne 0) { throw "git commit failed for non-ASCII central repo" }
        $null = & git -C $utf8Central worktree add $utf8Wt -b "feat/utf8"
        if ($LASTEXITCODE -ne 0) { throw "git worktree add failed for non-ASCII worktree" }

        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText((Join-Path $utf8Wt "CMakeLists.txt"), "cmake_minimum_required(VERSION 3.16)`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $utf8Wt ".gitignore"), "build/`n", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $utf8Wt $utf8File), "utf8-content`n", $utf8NoBom)
        $null = & git -C $utf8Wt add -- $utf8File "CMakeLists.txt" ".gitignore"
        if ($LASTEXITCODE -ne 0) { throw "git add failed in non-ASCII worktree" }
        $null = & git -C $utf8Wt -c user.name="Test" -c user.email="test@example.com" -c commit.gpgsign=false commit -m "add utf8 files"
        if ($LASTEXITCODE -ne 0) { throw "git commit failed in non-ASCII worktree" }

        Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $ramDrive -RootSubfolder ""

        $childPs1 = Join-Path $testRoot "cp936_utf8_child.ps1"
        $childBody = @'
$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

# Force CP936 console/output encoding inside redirected child process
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

# 1. Invoke-CrbGit rev-parse --show-toplevel
$topRes = Invoke-CrbGit -RepoPath $utf8Wt -GitArgs @("rev-parse", "--show-toplevel")
if ($topRes.ExitCode -ne 0) { throw "rev-parse failed: $($topRes.ExitCode)" }
$topWin = $topRes.Text -replace '/', '\'
if (-not $topWin.Equals($utf8Wt, [System.StringComparison]::OrdinalIgnoreCase)) {
    throw "rev-parse decoded path mismatch: expected '$utf8Wt', got '$topWin'"
}

# 2. Invoke-CrbGit worktree list --porcelain (multiline + non-ASCII)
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

# 3. Invoke-CrbGit ls-files & Test-PathHasTrackedGitFiles (verifies core.quotepath=false, no octal escapes)
$lsRes = Invoke-CrbGit -RepoPath $utf8Wt -GitArgs @("ls-files")
if ($lsRes.ExitCode -ne 0) { throw "ls-files failed: $($lsRes.ExitCode)" }
if (-not ($lsRes.Lines -contains $utf8File)) {
    throw "ls-files did not return unquoted UTF-8 filename '$utf8File': $($lsRes.Lines -join ', ')"
}
if (-not (Test-PathHasTrackedGitFiles -ProjectRoot $utf8Wt -RelativePath $utf8File)) {
    throw "Test-PathHasTrackedGitFiles failed to detect tracked non-ASCII file '$utf8File'"
}

# 4. Empty stdout edge case (must return 0 lines, empty Text)
$emptyRes = Invoke-CrbGit -RepoPath $utf8Wt -GitArgs @("ls-files", "--", "nonexistent_sentinel_file.txt")
if ($emptyRes.ExitCode -ne 0 -or $emptyRes.Lines.Count -ne 0 -or $emptyRes.Text -ne "") {
    throw "Empty stdout edge case failed: exit=$($emptyRes.ExitCode) count=$($emptyRes.Lines.Count) text='$($emptyRes.Text)'"
}

# 5. Non-existent RepoPath with -AllowFailure must return non-zero without throwing Win32Exception
$missRes = Invoke-CrbGit -RepoPath $missingDir -GitArgs @("rev-parse", "--git-dir") -AllowFailure
if ($missRes.ExitCode -eq 0 -or [string]::IsNullOrWhiteSpace($missRes.Text)) {
    throw "Expected non-zero ExitCode and stderr text for nonexistent RepoPath: exit=$($missRes.ExitCode) text='$($missRes.Text)'"
}

# 5b. Empty-string and $null elements inside -GitArgs (plus empty/@() and $null -GitArgs) must bind cleanly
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

# 6. Get-ProjectRamContext on non-ASCII worktree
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

# 7. Invoke-CachedBuild.ps1 on non-ASCII worktree under CP936 redirected console
$buildOut = (& $invokeScript -ProjectPath $utf8Wt -- cmd /c "echo UTF8_BUILD_OK" 2>&1 | Out-String)
if ($LASTEXITCODE -ne 0 -or $buildOut -notmatch 'UTF8_BUILD_OK') {
    throw "Invoke-CachedBuild failed on non-ASCII worktree (exit=$LASTEXITCODE): $buildOut"
}

# 8. Manage-BuildRamDisk.ps1 Status (from PWD inside non-ASCII worktree), -Detach, and -Attach
Push-Location -LiteralPath $utf8Wt
try {
    $statusOut = (& $manageScript 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0) {
        throw "Manage-BuildRamDisk Status failed inside non-ASCII worktree (exit=$LASTEXITCODE): $statusOut"
    }
}
finally {
    Pop-Location
}

$detachOut = (& $manageScript -Detach -ProjectPath $utf8Wt 2>&1 | Out-String)
if ($LASTEXITCODE -ne 0) {
    throw "Manage-BuildRamDisk -Detach failed on non-ASCII worktree (exit=$LASTEXITCODE): $detachOut"
}

$attachOut = (& $manageScript -Attach -ProjectPath $utf8Wt 2>&1 | Out-String)
if ($LASTEXITCODE -ne 0) {
    throw "Manage-BuildRamDisk -Attach failed on non-ASCII worktree (exit=$LASTEXITCODE): $attachOut"
}

Write-Output "CP936_UTF8_REGRESSION_OK"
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
            Assert-True ($childOut -match 'CP936_UTF8_REGRESSION_OK') "Expected CP936_UTF8_REGRESSION_OK:`n$childOut"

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

    Assert-Test "11. Enter-BuildEnv non-dot-source throw, zero global scope leakage & Exit-BuildEnv cleanup" {
        $sess11 = New-TestRunspaceSession
        try {
            Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $ramDrive -RootSubfolder ""

            # 11b first (cleanest global scope check before 11a/11c): Zero global leakage of StrictMode, ErrorActionPreference, vars, or internal helpers; Exit-BuildEnv removes both globals
            $isoScript = @"
`$ErrorActionPreference = 'Continue'
function prompt { 'BASE> ' }
`$preFuncs = @(Get-ChildItem Function:\ | ForEach-Object { `$_.Name })
`$preVars = @(Get-Variable -Scope Global | ForEach-Object { `$_.Name })

. '$enterScript' -ProjectPath '$wtDir'

if (`$ErrorActionPreference -ne 'Continue') {
    throw "Enter-BuildEnv leaked ErrorActionPreference='`$ErrorActionPreference'"
}
# StrictMode must NOT be enabled in caller scope (uninitialized variable evaluates to null without throwing)
`$strictCheck = `$crb_nonexistent_var_probe_xyz
if (`$null -ne `$strictCheck) { throw 'Unexpected probe value' }

foreach (`$helper in @('Get-ProjectRamContext', 'Acquire-RamBuildLock', 'Prepare-ProjectBuildEnv', 'Save-CrbEnvSnapshot', 'Invoke-WithProjectBuildMutex')) {
    if (Test-Path -LiteralPath "Function:\`$helper") {
        throw "Enter-BuildEnv leaked helper function '`$helper' into caller scope!"
    }
}
if (-not (Test-Path -LiteralPath 'Function:\global:Invoke-VmMemoryWarmup')) {
    throw 'Invoke-VmMemoryWarmup not exported globally'
}
if (-not (Test-Path -LiteralPath 'Function:\global:Exit-BuildEnv')) {
    throw 'Exit-BuildEnv not exported globally'
}

Exit-BuildEnv

if (Test-Path -LiteralPath 'Function:\global:Invoke-VmMemoryWarmup') {
    throw 'Exit-BuildEnv did not remove Function:\global:Invoke-VmMemoryWarmup'
}
if (Test-Path -LiteralPath 'Function:\global:Exit-BuildEnv') {
    throw 'Exit-BuildEnv did not remove Function:\global:Exit-BuildEnv'
}
if ((prompt) -ne 'BASE> ') {
    throw 'Exit-BuildEnv did not restore base prompt'
}
Write-Output 'SCOPE_ISOLATION_OK'
"@
            $isoRes = Invoke-InRunspaceSession -Session $sess11 -WorkingDirectory $nonGitDir -ScriptText $isoScript
            Assert-Equal $isoRes.ExitCode 0 "Enter-BuildEnv scope isolation failed: $($isoRes.Output)"
            Assert-True ($isoRes.Output -match 'SCOPE_ISOLATION_OK') "Expected SCOPE_ISOLATION_OK: $($isoRes.Output)"

            # 11a. Non-dot-sourced invocation fails fast immediately
            $nonDotRes = Invoke-InRunspaceSession -Session $sess11 -WorkingDirectory $nonGitDir -ScriptText "& '$enterScript' -ProjectPath '$wtDir'"
            Assert-True ($nonDotRes.ExitCode -ne 0) "Invoking Enter-BuildEnv without dot-sourcing must exit non-zero"
            Assert-True ($nonDotRes.Output -match 'must be dot-sourced') "Expected 'must be dot-sourced' error: $($nonDotRes.Output)"

            # 11c. Enter-BuildEnv throws a catchable terminating error under caller $ErrorActionPreference='Continue'
            # when pendingJob != null or volume unmounted, leaving caller $ErrorActionPreference unchanged.
            Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $ramDrive -RootSubfolder "" -PendingJob @{ requestId = "r-catch"; action = "Rebuild" }
            $catchScript = @"
`$ErrorActionPreference = 'Continue'
`$caughtMsg = ''
try {
    . '$enterScript' -ProjectPath '$wtDir'
    throw 'ENTER_SHOULD_HAVE_THROWN'
}
catch {
    `$caughtMsg = `$_.Exception.Message
}
if (`$ErrorActionPreference -ne 'Continue') {
    throw "Enter-BuildEnv catch leaked ErrorActionPreference='`$ErrorActionPreference'"
}
if (`$caughtMsg -notmatch 'Rebuild|in progress') {
    throw "Unexpected caught message: `$caughtMsg"
}
Write-Output 'CATCHABLE_THROW_OK'
"@
            $catchRes = Invoke-InRunspaceSession -Session $sess11 -WorkingDirectory $nonGitDir -ScriptText $catchScript
            Assert-Equal $catchRes.ExitCode 0 "Enter-BuildEnv catchable throw under Continue failed: $($catchRes.Output)"
            Assert-True ($catchRes.Output -match 'CATCHABLE_THROW_OK') "Expected CATCHABLE_THROW_OK: $($catchRes.Output)"
        }
        finally {
            Close-TestRunspaceSession -Session $sess11
            Reset-PkjCaseState
        }
    }

    Assert-Test "12. Win32 GetProcessTimes & fail-closed AccessDenied lock liveness" {
        $selfInfo = Get-ProcessLivenessInfo -ProcessId $PID
        Assert-True $selfInfo.Exists "Current process must exist"
        Assert-True $selfInfo.Alive "Current process must be alive"
        Assert-Equal $selfInfo.Unverified $false "Current process must be verified"
        Assert-True ([string]$selfInfo.StartFileTimeUtc -match '^\d+$') "StartFileTimeUtc must be decimal FILETIME"
        Assert-True (Test-VerifiedProcessAlive -ProcessId $PID -ExpectedStartFileTimeUtc $selfInfo.StartFileTimeUtc) "Test-VerifiedProcessAlive must return true for self"
        Assert-Equal (Test-VerifiedProcessAlive -ProcessId $PID -ExpectedStartFileTimeUtc "111111111111111111") $false "Mismatched FILETIME must return false"

        $deadInfo = Get-ProcessLivenessInfo -ProcessId 999999
        Assert-Equal $deadInfo.Exists $false "Dead PID 999999 must not exist"
        Assert-Equal $deadInfo.Alive $false "Dead PID 999999 must not be alive"

        # Probe protected System PID 4 if AccessDenied (Win32Error=5) -> fail-closed Alive=true, Unverified=true
        $sysInfo = Get-ProcessLivenessInfo -ProcessId 4
        if ($sysInfo.Win32Error -eq 5) {
            Assert-True ($sysInfo.Alive -and $sysInfo.Unverified) "AccessDenied PID 4 must fail closed (Alive=true, Unverified=true)"
        }

        # Mocked AccessDenied unverified process in Get-RamBuildLocks -PruneDead must NEVER prune lock
        $ramBuildRoot = "${ramDrive}:\builds\My-Repo\feat-1"
        $locksDir = Join-Path $ramBuildRoot ".build-locks"
        [System.IO.Directory]::CreateDirectory($locksDir) | Out-Null
        $accessDeniedLock = Join-Path $locksDir "4242-133789000000000000-build-a1b2c3d4.json"
        [System.IO.File]::WriteAllText($accessDeniedLock, '{"pid":4242,"startFileTimeUtc":"133789000000000000","kind":"build","nonce":"a1b2c3d4","command":"elevated"}')
        try {
            $failClosedChild = @"
`$ErrorActionPreference = 'Stop'
. '$commonScript'
function Get-ProcessLivenessInfo {
    param([Nullable[int]]`$ProcessId = `$null)
    return [pscustomobject]@{
        ProcessId        = [int]`$ProcessId
        Exists           = `$true
        Alive            = `$true
        Unverified       = `$true
        StartFileTimeUtc = `$null
        Win32Error       = 5
    }
}
`$found = @(Get-RamBuildLocks -RamBuildRoot '$ramBuildRoot' -PruneDead)
if (`$found.Count -ne 1 -or `$found[0].Pid -ne 4242) {
    throw "Expected 1 fail-closed lock for PID 4242, got `$(`$found.Count)"
}
if (-not [System.IO.File]::Exists('$accessDeniedLock')) {
    throw 'AccessDenied lock was erroneously pruned!'
}
Write-Output 'FAIL_CLOSED_OK'
"@
            $fcRes = Invoke-InProcessPowerShell -ScriptText $failClosedChild
            Assert-Equal $fcRes.ExitCode 0 "Fail-closed child failed: $($fcRes.Output)"
            Assert-True ($fcRes.Output -match 'FAIL_CLOSED_OK') "Expected FAIL_CLOSED_OK: $($fcRes.Output)"
        }
        finally {
            Remove-Item -LiteralPath $accessDeniedLock -Force -ErrorAction SilentlyContinue
            Reset-PkjCaseState
        }
    }

    Assert-Test "13. Per-project build mutex serialization (fast-fail timeout=0 & wait) + non-blocking Enter-BuildEnv" {
        Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $ramDrive -RootSubfolder ""
        $psExe = Join-Path $PSHOME "powershell.exe"
        $ctx13 = Get-ProjectRamContext -Path $wtDir
        $ramWtRoot = Get-ProjectRamBuildRoot -ProjectKey $ctx13.ProjectKey -RamDiskRoot "${ramDrive}:\"
        $locksDir = Join-Path $ramWtRoot ".build-locks"

        $holdSentinel = Join-Path $testRoot "bg_hold_13.flag"
        $bgHoldPs1 = Join-Path $testRoot "bg_hold_13.ps1"
        [System.IO.File]::WriteAllText($holdSentinel, "hold")
        $bgHoldCode = @'
param([string]$FlagPath)
$deadline = [DateTime]::UtcNow.AddSeconds(60)
while ([System.IO.File]::Exists($FlagPath) -and [DateTime]::UtcNow -lt $deadline) {
    Start-Sleep -Milliseconds 40
}
exit 0
'@
        [System.IO.File]::WriteAllText($bgHoldPs1, $bgHoldCode, (New-Object System.Text.UTF8Encoding($true)))
        $bgCmd = "& '$invokeScript' -ProjectPath '$wtDir' -SkipMemWarmup -- '$bgHoldPs1' '$holdSentinel'"
        $encBg = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($bgCmd))
        $psiBg = New-Object System.Diagnostics.ProcessStartInfo
        $psiBg.FileName = $psExe
        $psiBg.Arguments = "-NoProfile -ExecutionPolicy Bypass -EncodedCommand $encBg"
        $psiBg.UseShellExecute = $false
        $psiBg.RedirectStandardOutput = $true
        $psiBg.RedirectStandardError = $true
        $psiBg.CreateNoWindow = $true
        $bgProc = [System.Diagnostics.Process]::Start($psiBg)
        $spawnedProcs.Add($bgProc)
        $bgOutTask = $bgProc.StandardOutput.ReadToEndAsync()
        $bgErrTask = $bgProc.StandardError.ReadToEndAsync()

        $origWaitEnv = @{}
        foreach ($entry in ([Environment]::GetEnvironmentVariables('Process')).GetEnumerator()) {
            $origWaitEnv[[string]$entry.Key] = [string]$entry.Value
        }
        $rsWait = $null
        $psWait = $null
        $waitAsync = $null
        try {
            # Create & open $rsWait while $bgProc is booting & acquiring its build lock
            $rsWaitHost = New-Object CrbTestRunspaceHost
            $issWait = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
            $rsWait = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace($rsWaitHost, $issWait)
            $rsWait.ThreadOptions = [System.Management.Automation.Runspaces.PSThreadOptions]::UseNewThread
            $rsWait.Open()
            $psWait = [powershell]::Create()
            $psWait.Runspace = $rsWait
            $waitScript = "& '$invokeScript' -ProjectPath '$wtDir' -SkipMemWarmup -BuildLockTimeoutSec 30 -- cmd /c 'echo SERIALIZED_OK'"
            [void]$psWait.AddScript($waitScript)

            # Wait until background build acquires its build lock
            $lockReady = $false
            for ($i = 0; $i -lt 150; $i++) {
                $curLocks = @(Get-ChildItem -LiteralPath $locksDir -Filter "*-build-*.json" -ErrorAction SilentlyContinue)
                if ($curLocks.Count -gt 0) {
                    $lockReady = $true
                    break
                }
                if ($bgProc.HasExited) {
                    $bOut = $bgOutTask.GetAwaiter().GetResult()
                    $bErr = $bgErrTask.GetAwaiter().GetResult()
                    throw "Background build exited early ($($bgProc.ExitCode)) before acquiring lock in '$locksDir'.`nOUT: $bOut`nERR: $bErr"
                }
                Start-Sleep -Milliseconds 100
            }
            Assert-True $lockReady "Background build did not acquire build lock within 15s (locksDir=$locksDir)"

            # Start waiting build (timeout=30s) concurrently with fastFailScript while bgProc holds mutex
            $waitAsync = $psWait.BeginInvoke()

            # BuildLockTimeoutSec=0 must fail fast while active build holds mutex
            $fastFailScript = "& '$invokeScript' -ProjectPath '$wtDir' -SkipMemWarmup -BuildLockTimeoutSec 0 -- cmd /c 'echo SHOULD_NOT_RUN'"
            $fastRes = Invoke-InProcessPowerShell -ScriptText $fastFailScript
            Assert-True ($fastRes.ExitCode -ne 0) "BuildLockTimeoutSec=0 must fail fast while build mutex is held: $($fastRes.Output)"
            Assert-True ($fastRes.Output -match 'Another build is already active') "Expected mutex contention message: $($fastRes.Output)"
            Assert-True ($fastRes.Output -notmatch 'SHOULD_NOT_RUN') "Contended build should not have run"

            $infoMsgs = New-Object System.Collections.Generic.List[string]
            $warnMsgs = New-Object System.Collections.Generic.List[string]
            $errMsgs = New-Object System.Collections.Generic.List[string]
            $drainWaitStreams = {
                foreach ($item in $psWait.Streams.Information.ReadAll()) {
                    if ($null -ne $item) { $infoMsgs.Add($item.ToString()) }
                }
                foreach ($item in $psWait.Streams.Warning.ReadAll()) {
                    if ($null -ne $item) { $warnMsgs.Add("WARNING: $($item.Message)") }
                }
                foreach ($item in $psWait.Streams.Error.ReadAll()) {
                    if ($null -ne $item) { $errMsgs.Add($item.ToString()) }
                }
            }

            $sawWaiting = $false
            $waitStart = [DateTime]::UtcNow
            while (([DateTime]::UtcNow - $waitStart).TotalSeconds -lt 25) {
                & $drainWaitStreams
                if (($infoMsgs -join "`n") -match 'Waiting for active build') {
                    $sawWaiting = $true
                    break
                }
                if ($waitAsync.IsCompleted) { break }
                Start-Sleep -Milliseconds 50
            }

            # Release background holder so async waiting runspace finishes cleanly
            Remove-Item -LiteralPath $holdSentinel -Force -ErrorAction SilentlyContinue
            $completed = $waitAsync.AsyncWaitHandle.WaitOne(15000)
            if (-not $completed) {
                throw "Serialized build runspace did not complete within 15s (sawWaiting=$sawWaiting)."
            }
            $resItems = $null
            try {
                $resItems = $psWait.EndInvoke($waitAsync)
            }
            catch {
                $errMsgs.Add($_.Exception.Message)
            }
            & $drainWaitStreams

            $allWaitMsgs = New-Object System.Collections.Generic.List[string]
            if ($null -ne $resItems) {
                foreach ($o in $resItems) {
                    if ($null -ne $o) { $allWaitMsgs.Add($o.ToString()) }
                }
            }
            $allWaitMsgs.AddRange($infoMsgs)
            $allWaitMsgs.AddRange($warnMsgs)
            $allWaitMsgs.AddRange($errMsgs)
            $waitOut = ($allWaitMsgs -join "`n").Trim()

            $waitLec = $rsWait.SessionStateProxy.GetVariable('LASTEXITCODE')
            $waitEc = if ($null -ne $rsWaitHost.ExitCode) { [int]$rsWaitHost.ExitCode } elseif ($null -ne $waitLec) { [int]$waitLec } else { 0 }
            Assert-Equal $waitEc 0 "Serialized build failed (sawWaiting=$sawWaiting): $waitOut"
            Assert-True ($waitOut -match 'Waiting for active build') "Expected waiting log message: $waitOut"
            Assert-True ($waitOut -match 'SERIALIZED_OK') "Expected SERIALIZED_OK: $waitOut"
        }
        finally {
            Remove-Item -LiteralPath $holdSentinel -Force -ErrorAction SilentlyContinue
            if ($null -ne $psWait) {
                if ($null -ne $waitAsync -and (-not $waitAsync.IsCompleted)) {
                    try { $psWait.Stop() } catch {}
                }
                try { $psWait.Dispose() } catch {}
            }
            if ($null -ne $rsWait) {
                try { $rsWait.Close() } catch {}
                try { $rsWait.Dispose() } catch {}
            }
            if (-not $bgProc.WaitForExit(10000)) {
                try { $bgProc.Kill() } catch {}
            }
            $curWaitEnv = [Environment]::GetEnvironmentVariables('Process')
            $waitRemKeys = New-Object System.Collections.Generic.List[string]
            foreach ($entry in $curWaitEnv.GetEnumerator()) {
                $k = [string]$entry.Key
                if (-not $origWaitEnv.ContainsKey($k)) { $waitRemKeys.Add($k) }
            }
            foreach ($k in $waitRemKeys) { [Environment]::SetEnvironmentVariable($k, $null, 'Process') }
            foreach ($k in $origWaitEnv.Keys) {
                if ([Environment]::GetEnvironmentVariable($k, 'Process') -cne $origWaitEnv[$k]) {
                    [Environment]::SetEnvironmentVariable($k, $origWaitEnv[$k], 'Process')
                }
            }
            Remove-Item -LiteralPath $bgHoldPs1 -Force -ErrorAction SilentlyContinue
            Reset-PkjCaseState
        }
    }

    Assert-Test "14. Worktree key collision disambiguation (-hash8), legacy sourcePath fallback & sticky removal transition" {
        Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $ramDrive -RootSubfolder ""
        $colRoot = Join-Path $testRoot "collision_suite"
        $repoA = Join-Path $colRoot "dirA\SameApp"
        $repoB = Join-Path $colRoot "dirB\SameApp"
        $wtA = Join-Path $colRoot "wtA\feat-x"
        $wtB = Join-Path $colRoot "wtB\feat-x"

        foreach ($d in @($repoA, $repoB, (Split-Path -Parent $wtA), (Split-Path -Parent $wtB))) {
            [System.IO.Directory]::CreateDirectory($d) | Out-Null
        }

        try {
            foreach ($r in @($repoA, $repoB)) {
                $null = & git -C $r init
                $null = & git -C $r -c user.name="Test" -c user.email="test@example.com" -c commit.gpgsign=false commit --allow-empty -m "init"
            }
            $null = & git -C $repoA worktree add $wtA -b "feat/x"
            if ($LASTEXITCODE -ne 0) { throw "git worktree add wtA failed" }
            $null = & git -C $repoB worktree add $wtB -b "feat/x"
            if ($LASTEXITCODE -ne 0) { throw "git worktree add wtB failed" }

            $ctxA = Get-ProjectRamContext -Path $wtA -RamDiskRoot "${ramDrive}:\"
            Assert-Equal $ctxA.ProjectKey "SameApp\feat-x" "First worktree gets canonical key"
            $ramBuildA = Get-ProjectRamBuildRoot -ProjectKey $ctxA.ProjectKey -RamDiskRoot "${ramDrive}:\"
            Write-ProjectRamMeta -ProjectContext $ctxA -RamBuildRoot $ramBuildA -Stack "Generic" | Out-Null
            Upsert-CrbProjectEntry -ProjectContext $ctxA -RamRoot "${ramDrive}:\" -JunctionedDirs @() -Stack "Generic" | Out-Null

            # Second repo with identical <safeRepo>\<safeWtId> collides and disambiguates deterministically
            $ctxB = Get-ProjectRamContext -Path $wtB -RamDiskRoot "${ramDrive}:\"
            Assert-True ($ctxB.ProjectKey -match '^SameApp\\feat-x-[0-9a-f]{8}$') "Colliding worktree must disambiguate with -hash8: $($ctxB.ProjectKey)"
            Assert-True ($ctxB.SafePoolProject -match '^SameApp-[0-9a-f]{8}$') "Colliding pool project must disambiguate: $($ctxB.SafePoolProject)"
            Upsert-CrbProjectEntry -ProjectContext $ctxB -RamRoot "${ramDrive}:\" -JunctionedDirs @() -Stack "Generic" | Out-Null

            # Sticky removal transition: even after wtA is removed from projects.json & RAMDisk, wtB keeps its disambiguated key
            Remove-CrbProjectEntry -ProjectKey $ctxA.ProjectKey | Out-Null
            Remove-DirectoryTreeSafe -Path $ramBuildA
            $ctxBSticky = Get-ProjectRamContext -Path $wtB -RamDiskRoot "${ramDrive}:\"
            Assert-Equal $ctxBSticky.ProjectKey $ctxB.ProjectKey "Disambiguated key must stay sticky after colliding worktree removal"

            # Legacy pre-v1.2.0 entry (gitCommonDir omitted/$null) falls back to sourcePath-only collision check
            Remove-CrbProjectEntry -ProjectKey $ctxB.ProjectKey | Out-Null
            $projectsPath = Get-CrbProjectsPath
            $legacyStore = [ordered]@{
                schemaVersion = 1
                projects      = [ordered]@{
                    "SameApp\feat-x" = [ordered]@{
                        projectKey = "SameApp\feat-x"
                        kind       = "git-worktree"
                        name       = "SameApp"
                        worktreeId = "feat-x"
                        sourcePath = $wtA
                        ramRoot    = "${ramDrive}:\"
                    }
                }
            }
            Write-TextFileAtomicUtf8NoBom -Path $projectsPath -Content (($legacyStore | ConvertTo-Json -Depth 6) + "`n")
            $ctxBLegacyCol = Get-ProjectRamContext -Path $wtB -RamDiskRoot "${ramDrive}:\"
            Assert-Equal $ctxBLegacyCol.ProjectKey $ctxB.ProjectKey "Legacy sourcePath-only entry without gitCommonDir must still trigger disambiguation"
            Remove-CrbProjectEntry -ProjectKey "SameApp\feat-x" | Out-Null
        }
        finally {
            Remove-DirectoryTreeSafe -Path $colRoot
            Reset-PkjCaseState
        }
    }

    Assert-Test "15. ConvertTo-NormalizedCrbConfig pendingPostRebootMount round-trip & driveLetter validation" {
        try {
            # Valid lowercase driveLetter + previousDriveLetter -> uppercased and preserved across JSON round-trip
            $rawValid = [ordered]@{
                schemaVersion          = 1
                state                  = "dormant"
                ownershipMode          = "managed"
                pendingPostRebootMount = [ordered]@{
                    driveLetter         = "r"
                    previousDriveLetter = "q"
                    sizeGB              = 8
                    dynamic             = $true
                    blockSizeExp        = 17
                    label               = "RAMBUILD"
                    defenderExclusion   = $true
                    createdAt           = "2026-12-22T00:00:00.000Z"
                }
            }
            $normValid = ConvertTo-NormalizedCrbConfig -RawConfig $rawValid
            Assert-True ($null -ne $normValid.pendingPostRebootMount) "Valid pendingPostRebootMount must be preserved"
            Assert-Equal $normValid.pendingPostRebootMount.driveLetter "R" "driveLetter must be uppercased"
            Assert-True ($normValid.pendingPostRebootMount.Contains("previousDriveLetter")) "pendingPostRebootMount must include previousDriveLetter"
            Assert-Equal $normValid.pendingPostRebootMount.previousDriveLetter "Q" "previousDriveLetter must be uppercased"

            $roundTripObj = (($normValid | ConvertTo-Json -Depth 6) | ConvertFrom-Json)
            $normRoundTrip = ConvertTo-NormalizedCrbConfig -RawConfig $roundTripObj
            Assert-True ($null -ne $normRoundTrip.pendingPostRebootMount) "Round-trip pendingPostRebootMount must be preserved"
            Assert-Equal $normRoundTrip.pendingPostRebootMount.driveLetter "R" "Round-trip driveLetter mismatch"
            Assert-Equal $normRoundTrip.pendingPostRebootMount.previousDriveLetter "Q" "Round-trip previousDriveLetter mismatch"

            # Invalid or 'C' previousDriveLetter -> previousDriveLetter = $null while keeping valid pendingPostRebootMount
            foreach ($badPrev in @("C", "c", "bad", $null)) {
                $rawBadPrev = ([ordered]@{
                    schemaVersion          = 1
                    state                  = "dormant"
                    pendingPostRebootMount = [ordered]@{
                        driveLetter         = " r "
                        previousDriveLetter = $badPrev
                        sizeGB              = 4
                    }
                } | ConvertTo-Json -Depth 6 | ConvertFrom-Json)
                $normBadPrev = ConvertTo-NormalizedCrbConfig -RawConfig $rawBadPrev
                Assert-True ($null -ne $normBadPrev.pendingPostRebootMount) "Valid driveLetter with bad previousDriveLetter ('$badPrev') must keep pendingPostRebootMount"
                Assert-Equal $normBadPrev.pendingPostRebootMount.driveLetter "R" "Trimmed lowercase driveLetter must normalize to 'R'"
                Assert-True ($normBadPrev.pendingPostRebootMount.Contains("previousDriveLetter")) "Normalized pendingPostRebootMount must retain previousDriveLetter key"
                Assert-Equal $normBadPrev.pendingPostRebootMount.previousDriveLetter $null "Invalid/C previousDriveLetter ('$badPrev') must normalize to null"
            }

            # Invalid or 'C' driveLetter -> pendingPostRebootMount = $null
            foreach ($badDrive in @("C", "c", "12", $null)) {
                $rawBadDrive = ([ordered]@{
                    schemaVersion          = 1
                    state                  = "dormant"
                    pendingPostRebootMount = [ordered]@{
                        driveLetter         = $badDrive
                        previousDriveLetter = "q"
                        sizeGB              = 4
                    }
                } | ConvertTo-Json -Depth 6 | ConvertFrom-Json)
                $normBadDrive = ConvertTo-NormalizedCrbConfig -RawConfig $rawBadDrive
                Assert-Equal $normBadDrive.pendingPostRebootMount $null "Invalid/C driveLetter ('$badDrive') must clear pendingPostRebootMount to null"
            }
        }
        finally {
            Reset-PkjCaseState
        }
    }

    Assert-Test "16. Cross-language Resolve-SafeRootSubfolder & Get-SanitizedCrbUserKey parity" {
        try {
            Assert-Equal (Resolve-SafeRootSubfolder -RootSubfolder "") "" "Empty rootSubfolder must return empty"
            Assert-Equal (Resolve-SafeRootSubfolder -RootSubfolder "my/sub_dir") "my\sub_dir" "Forward slashes must normalize to backslash"

            foreach ($badSub in @(
                "builds", "CACHE", "Temp", "plugins", "builds\sub",
                "tests", "Tests", "tests\sub",
                "\leading", "/leading", "trailing\", "trailing/", "\\unc\share",
                "a\\b", "C:\sub", "with space", ".", "..", "sub\..\x", "a.", "con", "nul.txt", "sub\LPT1"
            )) {
                Assert-Throws { Resolve-SafeRootSubfolder -RootSubfolder $badSub } "Invalid rootSubfolder" "Resolve-SafeRootSubfolder must reject '$badSub'"
            }

            Assert-Equal (Get-SanitizedCrbUserKey -Username "Alice.Smith" -UserSid "S-1-5-21-1-2-3-1001") "alice.smith_1001" "Standard user key mismatch"
            Assert-Equal (Get-SanitizedCrbUserKey -Username "DOMAIN\alice" -UserSid "S-1-5-21-1-2-3-500") "domain_alice_500" "DOMAIN\\user must keep normalized domain prefix"
            Assert-Equal (Get-SanitizedCrbUserKey -Username "con" -UserSid "S-1-5-21-1-2-3-1002") "u_con_1002" "Reserved name con mismatch"
            Assert-Equal (Get-SanitizedCrbUserKey -Username "nul.txt" -UserSid "S-1-5-21-1-2-3-1001") "u_nul.txt_1001" "Reserved device stem nul.txt mismatch"
            Assert-Equal (Get-SanitizedCrbUserKey -Username "  ..  " -UserSid "") "user_0" "Blank/dot username fallback mismatch"
        }
        finally {
            Reset-PkjCaseState
        }
    }

    Invoke-RegisteredCrbTests -Salt 'ProjectKeyingAndJunctions'
}
finally {
    foreach ($p in $spawnedProcs) {
        try { if (-not $p.HasExited) { $p.Kill(); $p.WaitForExit(2000) | Out-Null } } catch {}
    }
    if ($substMapped) {
        Remove-TestSubstDrive -DriveLetter $ramDrive
    }
    if ($null -eq $savedAppData) { Remove-Item Env:\ANTIGRAVITY_APP_DATA_DIR -ErrorAction SilentlyContinue } else { $env:ANTIGRAVITY_APP_DATA_DIR = $savedAppData }
    if ($null -eq $savedCrbData) { Remove-Item Env:\CACHED_RAM_BUILD_DATA_DIR -ErrorAction SilentlyContinue } else { $env:CACHED_RAM_BUILD_DATA_DIR = $savedCrbData }
    if ($null -eq $savedExecData) { Remove-Item Env:\ANTIGRAVITY_EXECUTABLE_DATA_DIR -ErrorAction SilentlyContinue } else { $env:ANTIGRAVITY_EXECUTABLE_DATA_DIR = $savedExecData }
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-CrbTestSuite -SuiteName "ProjectKeying & Junctions"
