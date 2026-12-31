#Requires -Version 5.1
<#
.SYNOPSIS
    Tests dormant pass-through, active/unmounted/intermediate fail-fast, Enter-BuildEnv
    prompt/lock/scope isolation/Exit-BuildEnv cleanup, and Manage-BuildRamDisk -Attach/-Prune/-Detach.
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

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_pkj_env_" + [Guid]::NewGuid().ToString("N"))
$appData = Join-Path $testRoot "appData"
$ramBacking = Join-Path $testRoot "ramBacking"
$workRoot = Join-Path $testRoot "workRoot"
[System.IO.Directory]::CreateDirectory($appData) | Out-Null
[System.IO.Directory]::CreateDirectory($ramBacking) | Out-Null
[System.IO.Directory]::CreateDirectory($workRoot) | Out-Null

$ramDrive = $null
$substMapped = $false
$sessShared = $null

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
    $nonGitDir = Join-Path $workRoot "Plain Folder (v2)"

    function Reset-PkjCaseState {
        $projectsPath = Get-CrbProjectsPath
        foreach ($p in @($configPath, $projectsPath)) {
            if ([System.IO.File]::Exists($p)) {
                [System.IO.File]::Delete($p)
            }
        }
        foreach ($projPath in @($wtDir, $nonGitDir)) {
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
    [System.IO.Directory]::CreateDirectory($nonGitDir) | Out-Null

    Invoke-GitStrict @("-C", $centralRepo, "init") | Out-Null
    Invoke-GitStrict @("-C", $centralRepo, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-m", "init") | Out-Null
    Invoke-GitStrict @("-C", $centralRepo, "worktree", "add", $wtDir, "-b", "feat/1") | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $wtDir "platformio.ini"), "[env:esp01]`nboard = esp01_1m`n")
    [System.IO.File]::WriteAllText((Join-Path $wtDir ".gitignore"), ".pio/`n")

    [System.IO.File]::WriteAllText((Join-Path $nonGitDir "CMakeLists.txt"), "cmake_minimum_required(VERSION 3.16)`n")

    $sessShared = New-TestRunspaceSession

    Assert-Test "6a. Dormant pass-through, dangling junction warning & active-unmounted/intermediate fail-fast + AllowDiskFallback" {
        $danglingBacking = Join-Path $testRoot ("dangling_backing_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
        $danglingPath = Join-Path $nonGitDir "dangling_build"
        try {
            $invokeViaPs = {
                param([string]$CmdLine)
                $wrapped = "& { $CmdLine } 3>&1`nif (`$LASTEXITCODE -and `$LASTEXITCODE -ne 0) { exit `$LASTEXITCODE }"
                $res = Invoke-InRunspaceSession -Session $sessShared -ScriptText $wrapped
                return [pscustomobject]@{ ExitCode = $res.ExitCode; Output = $res.Output.Trim() }
            }

            Write-TestConfig -ConfigPath $configPath -State "dormant" -DriveLetter "" -RootSubfolder ""
            $prevTemp = $env:TEMP
            $dormantRes = & $invokeViaPs "& '$invokeScript' -ProjectPath '$nonGitDir' -- cmd /c 'echo DORMANT_OK'"
            Assert-Equal $dormantRes.ExitCode 0 "Dormant Invoke-CachedBuild failed: $($dormantRes.Output)"
            Assert-True ($dormantRes.Output -match 'Dormant mode') "Expected Dormant mode notice: $($dormantRes.Output)"
            Assert-True ($dormantRes.Output -match 'DORMANT_OK') "Expected DORMANT_OK output: $($dormantRes.Output)"
            Assert-True (-not (Test-IsDirectoryJunction -Path (Join-Path $nonGitDir "build"))) "Dormant must not create junctions"
            Assert-Equal $env:TEMP $prevTemp "Dormant must leave TEMP unchanged"

            [System.IO.Directory]::CreateDirectory((Join-Path $danglingBacking "builds\dangling_test\build")) | Out-Null
            $danglingDrive = New-TestSubstDrive -BackingPath $danglingBacking -ExcludeLetters @($ramDrive)
            $danglingTarget = "${danglingDrive}:\builds\dangling_test\build"
            try { New-DirectoryJunction -Path $danglingPath -Target $danglingTarget }
            finally { Remove-TestSubstDrive -DriveLetter $danglingDrive }
            $danglingRes = & $invokeViaPs "& '$invokeScript' -ProjectPath '$nonGitDir' -BuildDirs @('dangling_build') -- cmd /c 'echo WARN_OK'"
            Assert-Equal $danglingRes.ExitCode 0 "Dormant with dangling junction must still exit 0: $($danglingRes.Output)"
            Assert-True ($danglingRes.Output -match 'Manage-BuildRamDisk\.ps1 -Detach') "Expected -Detach warning for dangling junction: $($danglingRes.Output)"
            Remove-DirectoryJunction -Path $danglingPath | Out-Null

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
            $fbRes = & $invokeViaPs "& '$invokeScript' -ProjectPath '$nonGitDir' -AllowDiskFallback -- cmd /c 'echo FALLBACK_OK'"
            Assert-Equal $fbRes.ExitCode 0 "AllowDiskFallback failed: $($fbRes.Output)"
            Assert-True ($fbRes.Output -match 'FALLBACK_OK') "Expected FALLBACK_OK output"

            $fbAliasRes = & $invokeViaPs "& '$invokeScript' -ProjectPath '$nonGitDir' -AllowSsdFallback -- cmd /c 'echo ALIAS_FALLBACK_OK'"
            Assert-Equal $fbAliasRes.ExitCode 0 "Legacy AllowSsdFallback alias failed: $($fbAliasRes.Output)"
            Assert-True ($fbAliasRes.Output -match 'ALIAS_FALLBACK_OK') "Expected ALIAS_FALLBACK_OK output"

            Write-TestConfig -ConfigPath $configPath -State "dormant" -DriveLetter "" -RootSubfolder ""
            $dormantShellScript = @"
function prompt { 'ORIG> ' }
. '$enterScript' -ProjectPath '$nonGitDir'
`$p = prompt
Exit-BuildEnv
Write-Output ("PROMPT=`$p")
"@
            $dormantPromptRes = Invoke-InRunspaceSession -Session $sessShared -WorkingDirectory $nonGitDir -ScriptText $dormantShellScript
            Assert-Equal $dormantPromptRes.ExitCode 0 "Dormant Enter-BuildEnv failed: $($dormantPromptRes.Output)"
            Assert-True ($dormantPromptRes.Output -match 'PROMPT=\[DISK:') "Expected [DISK: prompt in Dormant mode: $($dormantPromptRes.Output)"
            Assert-True ($dormantPromptRes.Output -notmatch '\[SSD:') "Dormant prompt must not use [SSD: tag: $($dormantPromptRes.Output)"
        }
        finally {
            if (Test-IsDirectoryJunction -Path $danglingPath) { Remove-DirectoryJunction -Path $danglingPath | Out-Null }
            Remove-DirectoryTreeSafe -Path $danglingBacking
            Reset-PkjCaseState
        }
    }

    Assert-Test "6b. Enter-BuildEnv prompt/lock/cleanup & Manage-BuildRamDisk -Attach" {
        try {
            Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $ramDrive -RootSubfolder ""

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
            $shellRes = Invoke-InRunspaceSession -Session $sessShared -WorkingDirectory $nonGitDir -ScriptText $shellScript
            Assert-Equal $shellRes.ExitCode 0 "Enter-BuildEnv test failed: $($shellRes.Output)"
            Assert-True ($shellRes.Output -match 'SHELL_OK') "Expected SHELL_OK: $($shellRes.Output)"

            $attachRes = Invoke-InRunspaceSession -Session $sessShared -WorkingDirectory $wtDir -ScriptText "& '$manageScript' -Attach -ProjectPath '$wtDir'"
            Assert-Equal $attachRes.ExitCode 0 "Manage-BuildRamDisk -Attach failed: $($attachRes.Output)"
            Assert-True (Test-IsDirectoryJunction -Path (Join-Path $wtDir ".pio")) "Attach should ensure .pio junction"
        }
        finally {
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

            $envRes = Invoke-InRunspaceSession -Session $sessShared -ScriptText "Push-Location 'Env:\'`ntry { & '$invokeScript' -ProjectPath '$wtDir' -- cmd /c 'echo ENV_OK' } finally { Pop-Location }"
            Assert-Equal $envRes.ExitCode 0 "Explicit -ProjectPath from Env:\ failed: $($envRes.Output)"
            Assert-True ($envRes.Output -match 'ENV_OK') "Expected ENV_OK output"
        }
        finally {
            Pop-Location
            Reset-PkjCaseState
        }
    }

    Assert-Test "11. Enter-BuildEnv non-dot-source throw, zero global scope leakage & Exit-BuildEnv cleanup" {
        $sess11 = New-TestRunspaceSession
        try {
            Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $ramDrive -RootSubfolder ""

            $isoScript = @"
`$ErrorActionPreference = 'Continue'
function prompt { 'BASE> ' }

. '$enterScript' -ProjectPath '$wtDir'

if (`$ErrorActionPreference -ne 'Continue') {
    throw "Enter-BuildEnv leaked ErrorActionPreference='`$ErrorActionPreference'"
}
`$strictCheck = `$crb_nonexistent_var_probe_xyz
if (`$null -ne `$strictCheck) { throw 'Unexpected probe value' }

foreach (`$helper in @('Get-ProjectRamContext', 'Acquire-RamBuildLock', 'Prepare-ProjectBuildEnv', 'Save-CrbEnvSnapshot', 'Invoke-WithProjectBuildMutex')) {
    if (Test-Path -LiteralPath "Function:\`$helper") {
        throw "Enter-BuildEnv leaked helper function '`$helper' into caller scope!"
    }
}
`$retainedAliases = @(
    'Apply-CrbEnvOverrides', 'Prepare-ProjectBuildEnv', 'Normalize-RamDiskRoot',
    'Upsert-CrbProjectEntry', 'Ensure-RamDiskBaseLayout', 'Get-CrbPsProp',
    'Ensure-ProjectBuildJunctions', 'Relink-ProjectJunctions',
    'Acquire-RamBuildLock', 'Release-RamBuildLock'
)
`$deadAliases = @('Ensure-GitExcludePattern', 'Heal-ProjectDanglingJunctions')
foreach (`$al in (`$retainedAliases + `$deadAliases)) {
    if (Test-Path -LiteralPath "Alias:\`$al") {
        throw "Enter-BuildEnv leaked alias '`$al' into caller Alias:\ scope!"
    }
}
# Verify inside an isolated child scriptblock that dot-sourcing _RamBuildCommon.ps1 defines all 10 retained aliases and omits the 2 dead aliases
& {
    param(`$commonPs, `$ret, `$dead)
    . `$commonPs
    foreach (`$a in `$ret) {
        if (-not (Test-Path -LiteralPath "Alias:\`$a")) { throw "Expected retained alias '`$a' in _RamBuildCommon.ps1 scope" }
    }
    foreach (`$d in `$dead) {
        if (Test-Path -LiteralPath "Alias:\`$d") { throw "Dead alias '`$d' must be removed from _RamBuildCommon.ps1 scope" }
    }
} '$commonScript' `$retainedAliases `$deadAliases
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

            $nonDotRes = Invoke-InRunspaceSession -Session $sess11 -WorkingDirectory $nonGitDir -ScriptText "& '$enterScript' -ProjectPath '$wtDir'"
            Assert-True ($nonDotRes.ExitCode -ne 0) "Invoking Enter-BuildEnv without dot-sourcing must exit non-zero"
            Assert-True ($nonDotRes.Output -match 'must be dot-sourced') "Expected 'must be dot-sourced' error: $($nonDotRes.Output)"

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

    Assert-Test "6. Manage-BuildRamDisk -Attach / -Prune (lock protection) / -Detach (active fail, dormant succeed)" {
        $lockSleeper = $null
        try {
            $invokeViaPs = {
                param([string]$CmdLine)
                $wrapped = "`$ErrorActionPreference = 'Stop'`n& { $CmdLine } 3>&1`nif (`$LASTEXITCODE -and `$LASTEXITCODE -ne 0) { exit `$LASTEXITCODE }"
                $res = Invoke-InRunspaceSession -Session $sessShared -WorkingDirectory $nonGitDir -ScriptText $wrapped
                return [pscustomobject]@{ ExitCode = $res.ExitCode; Output = $res.Output.Trim() }
            }

            Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $ramDrive -RootSubfolder ""
            $ramWtRoot = "${ramDrive}:\builds\My-Repo\feat-1"

            $attachRes = Invoke-InRunspaceSession -Session $sessShared -WorkingDirectory $wtDir -ScriptText "& '$manageScript' -Attach -ProjectPath '$wtDir'"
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
            $lFt = $lockSleeper.StartTime.ToFileTimeUtc().ToString([System.Globalization.CultureInfo]::InvariantCulture)
            $orphanLockDir = Join-Path $lockedOrphanDir ".build-locks"
            [System.IO.Directory]::CreateDirectory($orphanLockDir) | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $orphanLockDir "$($lockSleeper.Id)-$lFt.json"), "{`"pid`":$($lockSleeper.Id),`"startFileTimeUtc`":`"$lFt`",`"kind`":`"build`"}")

            $pruneRes = Invoke-InRunspaceSession -Session $sessShared -WorkingDirectory $wtDir -ScriptText "& '$manageScript' -Prune"
            Assert-Equal $pruneRes.ExitCode 0 "Manage-BuildRamDisk -Prune failed: $($pruneRes.Output)"
            Assert-True (-not [System.IO.Directory]::Exists($orphanDir)) "Unlocked orphan should be pruned"
            Assert-True ([System.IO.Directory]::Exists($lockedOrphanDir)) "Locked orphan must NOT be pruned"
            Assert-True ([System.IO.File]::Exists($pluginsKeep)) "plugins\ must be preserved by -Prune"
            Assert-True ([System.IO.File]::Exists($cacheKeep)) "cache\ must be preserved by -Prune"

            $wtLockDir = Join-Path $ramWtRoot ".build-locks"
            [System.IO.Directory]::CreateDirectory($wtLockDir) | Out-Null
            $wtLockFile = Join-Path $wtLockDir "$($lockSleeper.Id)-$lFt.json"
            [System.IO.File]::WriteAllText($wtLockFile, "{`"pid`":$($lockSleeper.Id),`"startFileTimeUtc`":`"$lFt`",`"kind`":`"build`"}")
            $detachRes = & $invokeViaPs "& '$manageScript' -Detach -ProjectPath '$wtDir'"
            Assert-True ($detachRes.ExitCode -ne 0) "Manage-BuildRamDisk -Detach -ProjectPath must fail when locked: $($detachRes.Output)"
            Remove-Item -LiteralPath $wtLockFile -Force
            if (-not $lockSleeper.HasExited) { $lockSleeper.Kill(); $lockSleeper.WaitForExit(3000) | Out-Null }

            Write-TestConfig -ConfigPath $configPath -State "dormant" -DriveLetter ""
            $detachDormantRes = Invoke-InRunspaceSession -Session $sessShared -WorkingDirectory $wtDir -ScriptText "& '$manageScript' -Detach -ProjectPath '$wtDir'"
            Assert-Equal $detachDormantRes.ExitCode 0 "Manage-BuildRamDisk -Detach in Dormant failed: $($detachDormantRes.Output)"
            Assert-True (-not (Test-PathEntryExists -Path (Join-Path $wtDir ".pio"))) "Detach must unlink .pio junction in Dormant"

            # Active-lock refusal for Manage-BuildRamDisk -Attach [-Migrate]
            Write-TestConfig -ConfigPath $configPath -State "active" -DriveLetter $ramDrive -RootSubfolder ""
            $diskPioDir = Join-Path $wtDir ".pio"
            [System.IO.Directory]::CreateDirectory($diskPioDir) | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $diskPioDir "disk_marker.txt"), "disk-data")
            [System.IO.Directory]::CreateDirectory($wtLockDir) | Out-Null
            $lockSleeper2 = Start-Process -FilePath (Join-Path $env:SystemRoot "System32\ping.exe") -ArgumentList @("-n", "61", "127.0.0.1") -WindowStyle Hidden -PassThru
            $lFt2 = $lockSleeper2.StartTime.ToFileTimeUtc().ToString([System.Globalization.CultureInfo]::InvariantCulture)
            $wtLockFile2 = Join-Path $wtLockDir "$($lockSleeper2.Id)-$lFt2.json"
            [System.IO.File]::WriteAllText($wtLockFile2, "{`"pid`":$($lockSleeper2.Id),`"startFileTimeUtc`":`"$lFt2`",`"kind`":`"build`"}")
            try {
                $attachLocked = & $invokeViaPs "& '$manageScript' -Attach -Migrate -ProjectPath '$wtDir'"
                Assert-True ($attachLocked.ExitCode -ne 0) "Manage-BuildRamDisk -Attach -Migrate -ProjectPath must fail closed when active lock is held: $($attachLocked.Output)"
                Assert-True ($attachLocked.Output -match 'Cannot -Attach.*active RAMDisk lock') "Expected active-lock refusal message on -Attach -Migrate -ProjectPath: $($attachLocked.Output)"
                Assert-True (-not (Test-IsDirectoryJunction -Path $diskPioDir)) "-Attach -Migrate must NOT replace .pio with junction while active lock is held"
                Assert-True ([System.IO.File]::Exists((Join-Path $diskPioDir "disk_marker.txt"))) "Disk .pio data must remain untouched when -Attach -Migrate refuses active lock"

                $attachOmitted = & $invokeViaPs "& '$manageScript' -Attach -Migrate"
                Assert-Equal $attachOmitted.ExitCode 0 "Manage-BuildRamDisk -Attach -Migrate without -ProjectPath must warn and skip cleanly: $($attachOmitted.Output)"
                Assert-True ($attachOmitted.Output -match 'Skipping -Attach.*active RAMDisk lock') "Expected Skipping -Attach warning without -ProjectPath: $($attachOmitted.Output)"
                Assert-True (-not (Test-IsDirectoryJunction -Path $diskPioDir)) "Omitted -ProjectPath -Attach -Migrate must NOT replace .pio with junction while active lock is held"
                Assert-True ([System.IO.File]::Exists((Join-Path $diskPioDir "disk_marker.txt"))) "Disk .pio data must remain untouched when omitted -ProjectPath -Attach -Migrate skips active lock"
            }
            finally {
                Remove-Item -LiteralPath $wtLockFile2 -Force -ErrorAction SilentlyContinue
                if (-not $lockSleeper2.HasExited) { try { $lockSleeper2.Kill(); $lockSleeper2.WaitForExit(3000) | Out-Null } catch {} }
                Remove-DirectoryTreeSafe -Path $diskPioDir
            }
        }
        finally {
            if ($null -ne $lockSleeper -and (-not $lockSleeper.HasExited)) {
                try { $lockSleeper.Kill(); $lockSleeper.WaitForExit(3000) | Out-Null } catch {}
            }
            Reset-PkjCaseState
        }
    }

    Invoke-RegisteredCrbTests -Salt 'BuildEnvLifecycle'
}
finally {
    if ($null -ne $sessShared) { Close-TestRunspaceSession -Session $sessShared }
    if ($substMapped) {
        Remove-TestSubstDrive -DriveLetter $ramDrive
    }
    if ($null -eq $savedAppData) { Remove-Item Env:\ANTIGRAVITY_APP_DATA_DIR -ErrorAction SilentlyContinue } else { $env:ANTIGRAVITY_APP_DATA_DIR = $savedAppData }
    if ($null -eq $savedCrbData) { Remove-Item Env:\CACHED_RAM_BUILD_DATA_DIR -ErrorAction SilentlyContinue } else { $env:CACHED_RAM_BUILD_DATA_DIR = $savedCrbData }
    if ($null -eq $savedExecData) { Remove-Item Env:\ANTIGRAVITY_EXECUTABLE_DATA_DIR -ErrorAction SilentlyContinue } else { $env:ANTIGRAVITY_EXECUTABLE_DATA_DIR = $savedExecData }
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-CrbTestSuite -SuiteName "BuildEnv Lifecycle"
