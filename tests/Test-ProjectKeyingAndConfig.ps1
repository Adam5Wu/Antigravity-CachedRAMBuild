#Requires -Version 5.1
<#
.SYNOPSIS
    Tests _RamBuildCommon.ps1 DATA_DIR isolation, zero-git fallback, depth-2 project keying,
    worktree collision disambiguation, config normalization, and cross-language helper parity.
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

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_pkj_key_" + [Guid]::NewGuid().ToString("N"))
$appData = Join-Path $testRoot "appData"
$ramBacking = Join-Path $testRoot "ramBacking"
$workRoot = Join-Path $testRoot "workRoot"
[System.IO.Directory]::CreateDirectory($appData) | Out-Null
[System.IO.Directory]::CreateDirectory($ramBacking) | Out-Null
[System.IO.Directory]::CreateDirectory($workRoot) | Out-Null

$ramDrive = $null
$substMapped = $false
$sessPkj = $null

try {
    $ramDrive = New-TestSubstDrive -BackingPath $ramBacking
    $substMapped = $true
    $sessPkj = New-TestRunspaceSession
    $invokeViaPsPkj = {
        param([string]$Cmd)
        return Invoke-InRunspaceSession -Session $sessPkj -ScriptText $Cmd
    }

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
                foreach ($legacyName in @("!! Manual Build Readme !!.md", "Manual-Build-Guide.md")) {
                    $legacyP = Join-Path $projPath $legacyName
                    if ([System.IO.File]::Exists($legacyP)) {
                        [System.IO.File]::Delete($legacyP)
                    }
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
                Invoke-GitStrict @("-C", $r, "init") | Out-Null
                Invoke-GitStrict @("-C", $r, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "init") | Out-Null
            }
            Invoke-GitStrict @("-C", $repoA, "worktree", "add", $wtA, "-b", "feat/x") | Out-Null
            Invoke-GitStrict @("-C", $repoB, "worktree", "add", $wtB, "-b", "feat/x") | Out-Null

            $ctxA = Get-ProjectRamContext -Path $wtA -RamDiskRoot "${ramDrive}:\"
            Assert-Equal $ctxA.ProjectKey "SameApp\feat-x" "First worktree gets canonical key"
            $ramBuildA = Get-ProjectRamBuildRoot -ProjectKey $ctxA.ProjectKey -RamDiskRoot "${ramDrive}:\"
            Write-ProjectRamMeta -ProjectContext $ctxA -RamBuildRoot $ramBuildA -Stack "Generic" | Out-Null
            Upsert-CrbProjectEntry -ProjectContext $ctxA -RamRoot "${ramDrive}:\" -JunctionedDirs @() -Stack "Generic" | Out-Null

            $ctxB = Get-ProjectRamContext -Path $wtB -RamDiskRoot "${ramDrive}:\"
            Assert-True ($ctxB.ProjectKey -match '^SameApp\\feat-x-[0-9a-f]{8}$') "Colliding worktree must disambiguate with -hash8: $($ctxB.ProjectKey)"
            Assert-True ($ctxB.SafePoolProject -match '^SameApp-[0-9a-f]{8}$') "Colliding pool project must disambiguate: $($ctxB.SafePoolProject)"
            Upsert-CrbProjectEntry -ProjectContext $ctxB -RamRoot "${ramDrive}:\" -JunctionedDirs @() -Stack "Generic" | Out-Null

            Remove-CrbProjectEntry -ProjectKey $ctxA.ProjectKey | Out-Null
            Remove-DirectoryTreeSafe -Path $ramBuildA
            $ctxBSticky = Get-ProjectRamContext -Path $wtB -RamDiskRoot "${ramDrive}:\"
            Assert-Equal $ctxBSticky.ProjectKey $ctxB.ProjectKey "Disambiguated key must stay sticky after colliding worktree removal"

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

    Assert-Test "4. Junction creation, unlinking, relinking (incl. .pio\libdeps) & eager RAMDisk Manual-Build-Guide.md" {
        $subA = "${ramDrive}:\sub_a"
        try {
            Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $ramDrive -RootSubfolder ""
            $wtCtx = Get-ProjectRamContext -Path $wtDir
            $cloneCtx = Get-ProjectRamContext -Path $cloneRepo
            $folderCtx = Get-ProjectRamContext -Path $nonGitDir

            $jRes = Ensure-ProjectBuildJunctions -ProjectContext $wtCtx -RamDiskRoot "${ramDrive}:\" -Quiet
            $pioLink = Join-Path $wtDir ".pio"
            Assert-True (Test-IsDirectoryJunction -Path $pioLink) ".pio should be a junction"
            Assert-Equal (Get-JunctionTarget -Path $pioLink) "${ramDrive}:\builds\My-Repo\feat-1\.pio" ".pio target mismatch"

            $wtExcludeBefore = if ([System.IO.File]::Exists((Join-Path $wtCtx.GitCommonDir "info\exclude"))) { [System.IO.File]::ReadAllText((Join-Path $wtCtx.GitCommonDir "info\exclude")) } else { "" }
            $cloneExcludeBefore = if ([System.IO.File]::Exists((Join-Path $cloneCtx.GitCommonDir "info\exclude"))) { [System.IO.File]::ReadAllText((Join-Path $cloneCtx.GitCommonDir "info\exclude")) } else { "" }

            $wtGuideOk = Write-ProjectManualBuildGuide -ProjectContext $wtCtx -RedirectedDirs @($jRes.JunctionedDirs) -RamDiskRoot "${ramDrive}:\" -PluginToolsDir $toolsDir
            Assert-True $wtGuideOk "Worktree Manual-Build-Guide.md should return true"
            $ramBuildRoot = "${ramDrive}:\builds\My-Repo\feat-1"
            $wtGuidePath = Join-Path $ramBuildRoot "Manual-Build-Guide.md"
            Assert-True ([System.IO.File]::Exists($wtGuidePath)) "Worktree Manual-Build-Guide.md missing in RamBuildRoot"
            Assert-True (-not [System.IO.File]::Exists((Join-Path $wtDir "!! Manual Build Readme !!.md"))) "Worktree ProjectRoot must not receive !! Manual Build Readme !!.md"
            Assert-True (-not [System.IO.File]::Exists((Join-Path $wtDir "Manual-Build-Guide.md"))) "Worktree ProjectRoot must not receive Manual-Build-Guide.md"
            $wtGuideText = [System.IO.File]::ReadAllText($wtGuidePath)
            Assert-True ($wtGuideText -match 'Invoke-CachedBuild\.ps1') "Guide missing Invoke-CachedBuild.ps1"
            Assert-True ($wtGuideText -match 'Source on Disk, builds on RAMDisk') "Guide must use generic Disk wording"
            Assert-True ($wtGuideText -match '-AllowDiskFallback') "Guide must document -AllowDiskFallback"
            Assert-True ($wtGuideText -notmatch '\bSSD\b') "Guide must not hardcode SSD assumptions"
            $wtEscapedRoot = [regex]::Escape(($wtCtx.ProjectRoot).Replace("'", "''"))
            $setLocMatches = [regex]::Matches($wtGuideText, "Set-Location -LiteralPath '$wtEscapedRoot'")
            Assert-Equal $setLocMatches.Count 3 "All 3 PowerShell code blocks in Manual-Build-Guide.md must begin with Set-Location -LiteralPath '...'"
            Assert-True ($wtGuideText -notmatch 'git/info/exclude|\.git\\info\\exclude|!! Manual Build Readme !!') "Guide must not mention legacy readme or .git/info/exclude"
            $wtExcludeAfter = if ([System.IO.File]::Exists((Join-Path $wtCtx.GitCommonDir "info\exclude"))) { [System.IO.File]::ReadAllText((Join-Path $wtCtx.GitCommonDir "info\exclude")) } else { "" }
            Assert-Equal $wtExcludeAfter $wtExcludeBefore "Worktree .git/info/exclude must never be modified"

            $cloneRamRoot = Get-ProjectRamBuildRoot -ProjectKey $cloneCtx.ProjectKey -RamDiskRoot "${ramDrive}:\"
            [System.IO.Directory]::CreateDirectory($cloneRamRoot) | Out-Null
            $cloneGuideOk = Write-ProjectManualBuildGuide -ProjectContext $cloneCtx -RedirectedDirs @("target") -RamDiskRoot "${ramDrive}:\" -PluginToolsDir $toolsDir
            Assert-True $cloneGuideOk "Clone Manual-Build-Guide.md should return true"
            Assert-True ([System.IO.File]::Exists((Join-Path $cloneRamRoot "Manual-Build-Guide.md"))) "Clone Manual-Build-Guide.md missing in RamBuildRoot"
            Assert-True (-not [System.IO.File]::Exists((Join-Path $cloneRepo "!! Manual Build Readme !!.md"))) "Clone ProjectRoot must stay clean"
            $cloneExcludeAfter = if ([System.IO.File]::Exists((Join-Path $cloneCtx.GitCommonDir "info\exclude"))) { [System.IO.File]::ReadAllText((Join-Path $cloneCtx.GitCommonDir "info\exclude")) } else { "" }
            Assert-Equal $cloneExcludeAfter $cloneExcludeBefore "Clone .git/info/exclude must never be modified"

            $folderRamRoot = Get-ProjectRamBuildRoot -ProjectKey $folderCtx.ProjectKey -RamDiskRoot "${ramDrive}:\"
            [System.IO.Directory]::CreateDirectory($folderRamRoot) | Out-Null
            $folderGuideOk = Write-ProjectManualBuildGuide -ProjectContext $folderCtx -RedirectedDirs @("build") -RamDiskRoot "${ramDrive}:\" -PluginToolsDir $toolsDir
            Assert-True $folderGuideOk "Non-git folder Manual-Build-Guide.md must return true in RamBuildRoot"
            $folderGuidePath = Join-Path $folderRamRoot "Manual-Build-Guide.md"
            Assert-True ([System.IO.File]::Exists($folderGuidePath)) "Non-git folder Manual-Build-Guide.md missing in RamBuildRoot"
            Assert-True (-not [System.IO.File]::Exists((Join-Path $nonGitDir "!! Manual Build Readme !!.md"))) "Non-git ProjectRoot must stay clean"
            Assert-True (-not [System.IO.File]::Exists((Join-Path $nonGitDir "Manual-Build-Guide.md"))) "Non-git ProjectRoot must not get Manual-Build-Guide.md"
            $folderGuideText = [System.IO.File]::ReadAllText($folderGuidePath)
            $folderEscapedRoot = [regex]::Escape(($folderCtx.ProjectRoot).Replace("'", "''"))
            Assert-Equal ([regex]::Matches($folderGuideText, "Set-Location -LiteralPath '$folderEscapedRoot'")).Count 3 "Non-git Manual-Build-Guide.md must include 3 Set-Location -LiteralPath blocks"

            # Symlink / directory-junction reparse refusal on Manual-Build-Guide.md
            $symTargetDir = Join-Path $testRoot "guide_sym_target_dir"
            [System.IO.Directory]::CreateDirectory($symTargetDir) | Out-Null
            [System.IO.File]::Delete($folderGuidePath)
            New-DirectoryJunction -Path $folderGuidePath -Target $symTargetDir
            $juncWarns = @()
            $juncRes = Write-ProjectManualBuildGuide -ProjectContext $folderCtx -RedirectedDirs @("build") -RamDiskRoot "${ramDrive}:\" -PluginToolsDir $toolsDir -WarningVariable juncWarns 3>$null
            Assert-Equal $juncRes $false "Write-ProjectManualBuildGuide must refuse overwriting a reparse point/directory"
            Assert-True (@($juncWarns).Count -ge 1) "Refused reparse overwrite must emit warning"
            Remove-DirectoryJunction -Path $folderGuidePath | Out-Null
            Remove-DirectoryTreeSafe -Path $symTargetDir

            $symTarget = Join-Path $testRoot "guide_sym_target.md"
            [System.IO.File]::WriteAllText($symTarget, "DO_NOT_OVERWRITE")
            $prevSymEap = $ErrorActionPreference
            $mkSymExit = 1
            try {
                $ErrorActionPreference = "Continue"
                $null = & cmd /c mklink "`"$folderGuidePath`"" "`"$symTarget`"" 2>&1
                $mkSymExit = $LASTEXITCODE
            }
            finally {
                $ErrorActionPreference = $prevSymEap
                $global:LASTEXITCODE = 0
            }
            if ($mkSymExit -eq 0) {
                $symWarns = @()
                $symRes = Write-ProjectManualBuildGuide -ProjectContext $folderCtx -RedirectedDirs @("build") -RamDiskRoot "${ramDrive}:\" -PluginToolsDir $toolsDir -WarningVariable symWarns 3>$null
                Assert-Equal $symRes $false "Write-ProjectManualBuildGuide must refuse overwriting a file symlink"
                Assert-Equal ([System.IO.File]::ReadAllText($symTarget)) "DO_NOT_OVERWRITE" "Symlink target must remain unmodified"
                Assert-True (@($symWarns).Count -ge 1) "Refused symlink overwrite must emit warning"
                [System.IO.File]::Delete($folderGuidePath)
            }
            Remove-Item -LiteralPath $symTarget -Force -ErrorAction SilentlyContinue

            $poolLibTarget = "${ramDrive}:\cache\deps\pio-libdeps\My-Repo\abc123\esp01\MyLib"
            [System.IO.Directory]::CreateDirectory($poolLibTarget) | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $poolLibTarget "lib.h"), "#pragma once`n")
            $wtLibEnv = Join-Path $ramBuildRoot ".pio\libdeps\esp01"
            [System.IO.Directory]::CreateDirectory($wtLibEnv) | Out-Null
            New-DirectoryJunction -Path (Join-Path $wtLibEnv "MyLib") -Target $poolLibTarget
            $missingTarget = "${ramDrive}:\cache\deps\pio-libdeps\missing"
            New-DirectoryJunction -Path (Join-Path $wtLibEnv "BrokenLib") -Target $missingTarget
            [System.IO.Directory]::Delete($missingTarget, $false)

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

            $relinkedGuidePath = "${ramDrive}:\sub_a\builds\My-Repo\feat-1\Manual-Build-Guide.md"
            $relinkPs = Join-Path $repoRoot "sidecars\manager\ps\relink-junctions.ps1"
            $relinkArgsObj = [ordered]@{
                toolsDir   = $toolsDir
                oldRamRoot = "${ramDrive}:\"
                newRamRoot = $subA
                entries    = @(
                    [ordered]@{
                        sourcePath     = $wtDir
                        ramRoot        = "${ramDrive}:\"
                        junctionedDirs = @(".pio")
                        stack          = "PlatformIO"
                    }
                )
            }
            $relinkB64 = [Convert]::ToBase64String(([System.Text.Encoding]::UTF8.GetBytes(($relinkArgsObj | ConvertTo-Json -Depth 6 -Compress))))
            $relinkRun = Invoke-InProcessPowerShell -ScriptText "& '$relinkPs'" -EnvOverrides @{ CRB_PS_ARGS_B64 = $relinkB64; ANTIGRAVITY_APP_DATA_DIR = $appData }
            Assert-Equal $relinkRun.ExitCode 0 "relink-junctions.ps1 failed: $($relinkRun.Output)"
            Assert-True ([System.IO.File]::Exists($relinkedGuidePath)) "relink-junctions.ps1 must refresh Manual-Build-Guide.md"
            Assert-True (([System.IO.File]::ReadAllText($relinkedGuidePath)) -match [regex]::Escape("${ramDrive}:\sub_a")) "Refreshed Manual-Build-Guide.md must reference new RAMRoot sub_a"

            $removed = Remove-ProjectBuildJunctions -ProjectRoot $wtDir -RamDiskRoot $subA
            Assert-True ($removed -contains ".pio") "Expected .pio in removed junctions"
            Assert-True (-not (Test-PathEntryExists -Path $pioLink)) ".pio junction should be unlinked"
            Assert-True ([System.IO.File]::Exists("${ramDrive}:\sub_a\cache\deps\pio-libdeps\My-Repo\abc123\esp01\MyLib\lib.h")) "RAM files must stay intact"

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

        $prevMklinkEap = $ErrorActionPreference
        try {
            $ErrorActionPreference = "Continue"
            $null = & cmd /c mklink /J "`"$wsBaseJunction`"" "`"$ramWtTarget`"" 2>&1
            if ($LASTEXITCODE -ne 0) { throw "mklink /J for base junction failed." }
        }
        finally {
            $ErrorActionPreference = $prevMklinkEap
        }

        $invokeToolPath = Join-Path $fakePluginRoot "tools\Invoke-CachedBuild.ps1"
        $enterToolPath = Join-Path $fakePluginRoot "tools\Enter-BuildEnv.ps1"
        $manageToolPath = Join-Path $fakePluginRoot "tools\Manage-BuildRamDisk.ps1"

        $sessReg = New-TestRunspaceSession
        try {
            $regRes = Invoke-InRunspaceSession -Session $sessReg -ScriptText "& '$regScript' -PluginRoot '$fakePluginRoot'"
        }
        finally {
            Close-TestRunspaceSession -Session $sessReg
        }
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
`$invOut = (& '$invokeToolPath' -ProjectPath '$wsBaseJunction' -- cmd /c 'echo TEMP=%TEMP%' 2>&1 | Out-String)
if (`$LASTEXITCODE -ne 0 -or `$invOut -notmatch [regex]::Escape('${ramDrive}:\temp\')) { throw "Registered Invoke-CachedBuild did not scope TEMP on base junction: `$invOut" }

Push-Location -LiteralPath '$wsBaseJunction'
. '$enterToolPath'
if (`$env:TEMP -notlike '${ramDrive}:\temp\*') { throw "Registered Enter-BuildEnv did not scope TEMP (got `$env:TEMP)" }
`$p = prompt
if (`$p -notmatch '\[RAM:') { throw "Registered Enter-BuildEnv prompt did not show [RAM:...]: `$p" }
if (`$p -match '\[OUTSIDE-PROJECT!\]') { throw "Registered Enter-BuildEnv prompt falsely showed [OUTSIDE-PROJECT!]: `$p" }
Exit-BuildEnv
Pop-Location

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

    Assert-Test "9c. Dormant git config .git rejection & stale projects.json tolerance" {
        $cloneCtx = Get-ProjectRamContext -Path $cloneRepo
        $wtCtx = Get-ProjectRamContext -Path $wtDir
        $cloneHeadPath = Join-Path $cloneRepo ".git\HEAD"
        $cloneHeadBefore = [System.IO.File]::ReadAllText($cloneHeadPath)
        $wtGitFile = Join-Path $wtDir ".git"

        try {
            Invoke-GitStrict @("-C", $cloneRepo, "config", "rambuild.buildDir", ".git") | Out-Null
            Invoke-GitStrict @("-C", $centralRepo, "config", "worktree.buildDir", ".git/hooks") | Out-Null

            Write-TestConfig -ConfigPath $configPath -State "dormant" -DriveLetter "" -RootSubfolder ""
            $resCfgDormantInv = & $invokeViaPsPkj "& '$invokeScript' -ProjectPath '$cloneRepo' -- cmd /c 'echo SHOULD_FAIL'"
            Assert-True ($resCfgDormantInv.ExitCode -ne 0) "Dormant Invoke-CachedBuild with rambuild.buildDir=.git must fail: $($resCfgDormantInv.Output)"
            Assert-True ($resCfgDormantInv.Output -notmatch 'SHOULD_FAIL') "Dormant command ran despite rambuild.buildDir=.git: $($resCfgDormantInv.Output)"

            $resCfgDormantWtInv = & $invokeViaPsPkj "& '$invokeScript' -ProjectPath '$wtDir' -- cmd /c 'echo SHOULD_FAIL'"
            Assert-True ($resCfgDormantWtInv.ExitCode -ne 0) "Dormant Invoke-CachedBuild with worktree.buildDir=.git/hooks must fail: $($resCfgDormantWtInv.Output)"
            Assert-True ($resCfgDormantWtInv.Output -notmatch 'SHOULD_FAIL') "Dormant worktree command ran despite worktree.buildDir=.git/hooks: $($resCfgDormantWtInv.Output)"

            $resCfgDormantEnter = & $invokeViaPsPkj ". '$enterScript' -ProjectPath '$cloneRepo'"
            Assert-True ($resCfgDormantEnter.ExitCode -ne 0) "Dormant Enter-BuildEnv with rambuild.buildDir=.git must fail: $($resCfgDormantEnter.Output)"
            Assert-True ($resCfgDormantEnter.Output -match '\.git' -and $resCfgDormantEnter.Output -notmatch 'entered .* build env') "Dormant Enter-BuildEnv did not reject rambuild.buildDir=.git cleanly: $($resCfgDormantEnter.Output)"

            $resCfgDormantWtEnter = & $invokeViaPsPkj ". '$enterScript' -ProjectPath '$wtDir'"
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
                $resCfgM = & $invokeViaPsPkj "& '$manageScript' $($mArgs.Args)"
                Assert-True ($resCfgM.ExitCode -ne 0) "$($mArgs.Label) Manage-BuildRamDisk with git config .git must fail: $($resCfgM.Output)"
                Assert-True ($resCfgM.Output -match '\.git') "$($mArgs.Label) Manage-BuildRamDisk missing .git error: $($resCfgM.Output)"
            }

            Invoke-GitStrict @("-C", $cloneRepo, "config", "--unset-all", "rambuild.buildDir") -AllowFailure | Out-Null
            Invoke-GitStrict @("-C", $centralRepo, "config", "--unset-all", "worktree.buildDir") -AllowFailure | Out-Null
            $global:LASTEXITCODE = 0
            $staleProjDir = Join-Path $testRoot "stale_deleted_proj"
            [System.IO.Directory]::CreateDirectory($staleProjDir) | Out-Null
            $staleCtx = Get-ProjectRamContext -Path $staleProjDir
            Upsert-CrbProjectEntry -ProjectContext $staleCtx -RamRoot "${ramDrive}:\" -JunctionedDirs @("build") -Stack "Generic" | Out-Null
            Remove-Item -LiteralPath $staleProjDir -Recurse -Force
            Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $ramDrive -RootSubfolder ""
            $resStaleStatus = & $invokeViaPsPkj "Set-Location '$nonGitDir'; & '$manageScript'"
            Assert-Equal $resStaleStatus.ExitCode 0 "Manage-BuildRamDisk Status from non-repo dir with stale projects.json entry must not crash: $($resStaleStatus.Output)"
            Remove-CrbProjectEntry -ProjectKey $staleCtx.ProjectKey | Out-Null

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

    Invoke-RegisteredCrbTests -Salt 'ProjectKeyingAndConfig'
}
finally {
    if ($null -ne $sessPkj) { Close-TestRunspaceSession -Session $sessPkj }
    if ($substMapped) {
        Remove-TestSubstDrive -DriveLetter $ramDrive
    }
    if ($null -eq $savedAppData) { Remove-Item Env:\ANTIGRAVITY_APP_DATA_DIR -ErrorAction SilentlyContinue } else { $env:ANTIGRAVITY_APP_DATA_DIR = $savedAppData }
    if ($null -eq $savedCrbData) { Remove-Item Env:\CACHED_RAM_BUILD_DATA_DIR -ErrorAction SilentlyContinue } else { $env:CACHED_RAM_BUILD_DATA_DIR = $savedCrbData }
    if ($null -eq $savedExecData) { Remove-Item Env:\ANTIGRAVITY_EXECUTABLE_DATA_DIR -ErrorAction SilentlyContinue } else { $env:ANTIGRAVITY_EXECUTABLE_DATA_DIR = $savedExecData }
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-CrbTestSuite -SuiteName "ProjectKeying & Config"
