#Requires -Version 5.1
<#
.SYNOPSIS
    Tests Register-Plugin.ps1 safety guards, copy-mode mirroring/pruning, -LinkSource cleanup,
    and AgentTooling shim marker protection / LASTEXITCODE isolation.
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$registerScript = Join-Path $repoRoot "Register-Plugin.ps1"

. (Join-Path $PSScriptRoot "lib\TestRunspace.ps1")
. (Join-Path $PSScriptRoot "lib\TestAssertions.ps1")
Initialize-CrbTestCounters

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_reg_" + [Guid]::NewGuid().ToString("N"))
[System.IO.Directory]::CreateDirectory($testRoot) | Out-Null
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

try {
    Assert-Test "1. -PluginRoot safety guard blocks non-empty non-CRB dirs without -Force" {
        $foreignDir = Join-Path $testRoot "foreign_nonempty"
        [System.IO.Directory]::CreateDirectory($foreignDir) | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $foreignDir "keep_me.txt"), "important user data", $utf8NoBom)

        $threw = $false
        $errMsg = ""
        try {
            & $registerScript -PluginRoot $foreignDir 2>$null | Out-Null
        }
        catch {
            $threw = $true
            $errMsg = $_.Exception.Message
        }
        Assert-True $threw "Register-Plugin.ps1 must refuse overwriting non-empty non-CRB dir without -Force"
        Assert-True ($errMsg -match 'Pass -Force|non-CRB|plugin\.json') "Unexpected error message: $errMsg"
        Assert-True ([System.IO.File]::Exists((Join-Path $foreignDir "keep_me.txt"))) "Refused dir contents must remain intact"

        # Empty dir and non-existent dir are both allowed without -Force
        $emptyDir = Join-Path $testRoot "empty_plugin_dir"
        [System.IO.Directory]::CreateDirectory($emptyDir) | Out-Null
        & $registerScript -PluginRoot $emptyDir | Out-Null
        Assert-True ([System.IO.File]::Exists((Join-Path $emptyDir "plugin.json"))) "Empty PluginRoot must succeed"

        $newDir = Join-Path $testRoot "brand_new_plugin_dir"
        & $registerScript -PluginRoot $newDir | Out-Null
        Assert-True ([System.IO.File]::Exists((Join-Path $newDir "tools\Invoke-CachedBuild.ps1"))) "Non-existent PluginRoot must succeed"

        # Passing -Force explicitly overrides the non-empty non-CRB safety guard
        & $registerScript -PluginRoot $foreignDir -Force | Out-Null
        Assert-True ([System.IO.File]::Exists((Join-Path $foreignDir "plugin.json"))) "-Force must allow installing into non-empty non-CRB dir"
    }

    Assert-Test "2. Copy-mode recursive mirroring & stale-file pruning preserves runtime state" {
        $copyDir = Join-Path $testRoot "copy_mirror_target"
        & $registerScript -PluginRoot $copyDir | Out-Null

        # Seed stale files and preserved runtime files in tools/, tools/lib-readonly/, and sidecars/manager/
        $staleTopFile = Join-Path $copyDir "tools\stale_obsolete.ps1"
        $staleNestedDir = Join-Path $copyDir "tools\stale_subdir"
        $staleReadOnlyFile = Join-Path $copyDir "tools\lib-readonly\stale_readonly.ps1"
        [System.IO.Directory]::CreateDirectory($staleNestedDir) | Out-Null
        [System.IO.File]::WriteAllText($staleTopFile, "# stale", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $staleNestedDir "old.txt"), "old", $utf8NoBom)
        [System.IO.File]::WriteAllText($staleReadOnlyFile, "# stale readonly", $utf8NoBom)

        $mgrDir = Join-Path $copyDir "sidecars\manager"
        $runtimeJson = Join-Path $mgrDir "runtime.json"
        $logFile = Join-Path $mgrDir "sidecar.log"
        $staleMgrFile = Join-Path $mgrDir "stale_helper.mjs"
        $staleLegacyAppJs = Join-Path $mgrDir "app.js"
        [System.IO.File]::WriteAllText($runtimeJson, '{"port":1234}', $utf8NoBom)
        [System.IO.File]::WriteAllText($logFile, "log line 1", $utf8NoBom)
        [System.IO.File]::WriteAllText($staleMgrFile, "// stale", $utf8NoBom)
        [System.IO.File]::WriteAllText($staleLegacyAppJs, "// retired app.js", $utf8NoBom)

        & $registerScript -PluginRoot $copyDir | Out-Null

        Assert-True (-not [System.IO.File]::Exists($staleTopFile)) "Stale file in tools/ must be pruned"
        Assert-True (-not [System.IO.Directory]::Exists($staleNestedDir)) "Stale subdir in tools/ must be pruned"
        Assert-True (-not [System.IO.File]::Exists($staleReadOnlyFile)) "Stale file in tools/lib-readonly/ must be pruned"
        Assert-True (-not [System.IO.File]::Exists($staleMgrFile)) "Stale file in sidecars/manager/ must be pruned"
        Assert-True (-not [System.IO.File]::Exists($staleLegacyAppJs)) "Retired sidecars/manager/app.js must be pruned"
        Assert-True ([System.IO.File]::Exists($runtimeJson)) "runtime.json must be preserved across mirror sync"
        Assert-True ([System.IO.File]::Exists($logFile)) "*.log must be preserved across mirror sync"
        Assert-True ([System.IO.File]::Exists((Join-Path $mgrDir "sidecar.json"))) "sidecar.json must exist"
        Assert-True ([System.IO.File]::Exists((Join-Path $mgrDir "main.mjs"))) "Copy mode must mirror sidecar main.mjs"
        Assert-True ([System.IO.File]::Exists((Join-Path $mgrDir "provisionerCatalog.mjs"))) "Copy mode must mirror sidecar provisionerCatalog.mjs"
        foreach ($uiRel in @("ui\state.js", "ui\dock.js", "ui\modals.js", "ui\settings.js", "ui\render.js", "ui\events.js")) {
            Assert-True ([System.IO.File]::Exists((Join-Path $mgrDir $uiRel))) "Copy mode must mirror sidecar $uiRel"
        }

        $roDir = Join-Path $copyDir "tools\lib-readonly"
        $expectedRoFiles = @("AimDiscovery.ps1", "AimReadOnlyCommon.ps1", "AimTrust.ps1", "trusted-aim-releases.json")
        $actualRoFiles = @(Get-ChildItem -LiteralPath $roDir -File -Force | Sort-Object Name | ForEach-Object { $_.Name })
        Assert-Equal ($actualRoFiles -join ",") ($expectedRoFiles -join ",") "tools/lib-readonly/ must survive tools/ pruning with exact 4 files"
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
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $copyDir $excludedRel))) "Production bundle must exclude High-IL artifact '$excludedRel'"
        }

        $sidecarCfg = [System.IO.File]::ReadAllText((Join-Path $mgrDir "sidecar.json"), $utf8NoBom) | ConvertFrom-Json
        Assert-Equal ([string]$sidecarCfg.args[0]) "main.mjs" "Copy mode sidecar.json args[0] must be relative main.mjs"
    }

    Assert-Test "3. -LinkSource sidecar cleanup leaves only sidecar.json + runtime state & junctions tools" {
        $linkDir = Join-Path $testRoot "link_source_target"

        # First install in copy mode so sidecars/manager has full copied files
        & $registerScript -PluginRoot $linkDir | Out-Null
        $mgrDir = Join-Path $linkDir "sidecars\manager"
        Assert-True ([System.IO.File]::Exists((Join-Path $mgrDir "main.mjs"))) "Precondition: copy mode populated main.mjs"
        [System.IO.File]::WriteAllText((Join-Path $mgrDir "runtime.json"), '{"keep":true}', $utf8NoBom)

        # Switch to -LinkSource
        & $registerScript -PluginRoot $linkDir -LinkSource | Out-Null

        $remainingFiles = @(Get-ChildItem -LiteralPath $mgrDir -Force | Sort-Object Name)
        $remainingNames = @($remainingFiles | ForEach-Object { $_.Name })
        Assert-True ($remainingNames -contains "sidecar.json") "-LinkSource must keep sidecar.json"
        Assert-True ($remainingNames -contains "runtime.json") "-LinkSource must preserve runtime.json"
        Assert-Equal $remainingNames.Count 2 "-LinkSource must prune all copied sidecar files except sidecar.json & preserved runtime state (got: $($remainingNames -join ', '))"

        $sidecarCfg = [System.IO.File]::ReadAllText((Join-Path $mgrDir "sidecar.json"), $utf8NoBom) | ConvertFrom-Json
        $normRepoRoot = $repoRoot -replace '\\', '/'
        Assert-Equal ([string]$sidecarCfg.args[0]) "$normRepoRoot/sidecars/manager/main.mjs" "-LinkSource sidecar.json args[0] must point to repo main.mjs"
        Assert-Equal ([string]$sidecarCfg.env.CACHED_RAM_BUILD_TOOLS_DIR) "$normRepoRoot/tools" "-LinkSource must set CACHED_RAM_BUILD_TOOLS_DIR"

        $toolsItem = Get-Item -LiteralPath (Join-Path $linkDir "tools") -Force
        Assert-True (($toolsItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) "-LinkSource must turn tools into a junction"
    }

    Assert-Test "4. AgentTooling shims enforce Resolve-CrbShimPluginToolsDir marker & zero LASTEXITCODE leak" {
        $plugDir = Join-Path $testRoot "shim_plugin"
        $shimDir = Join-Path $testRoot "agent_tooling_shims"
        [System.IO.Directory]::CreateDirectory($shimDir) | Out-Null

        # Non-CRB script must block shim installation without -Force
        $foreignShim = Join-Path $shimDir "Invoke-ProjectBuild.ps1"
        [System.IO.File]::WriteAllText($foreignShim, "# custom user script`nWrite-Output 'custom'`n", $utf8NoBom)

        $threwShim = $false
        try {
            & $registerScript -PluginRoot $plugDir -InstallAgentToolingShims -AgentToolingDir $shimDir 2>$null | Out-Null
        }
        catch {
            $threwShim = $true
        }
        Assert-True $threwShim "Register-Plugin must refuse overwriting non-CRB shim without -Force"
        Assert-True (([System.IO.File]::ReadAllText($foreignShim)) -match 'custom user script') "Refused shim must not be modified"

        # Seed a legacy generated Manage-BuildRamDisk.ps1 shim with marker -> should be cleaned up on -Force
        $legacyShim = Join-Path $shimDir "Manage-BuildRamDisk.ps1"
        [System.IO.File]::WriteAllText($legacyShim, "# Resolve-CrbShimPluginToolsDir legacy stub`n", $utf8NoBom)

        & $registerScript -PluginRoot $plugDir -InstallAgentToolingShims -AgentToolingDir $shimDir -Force | Out-Null

        Assert-True (-not [System.IO.File]::Exists($legacyShim)) "Legacy CRB-marked Manage-BuildRamDisk.ps1 shim must be removed"
        $invokeShimText = [System.IO.File]::ReadAllText((Join-Path $shimDir "Invoke-ProjectBuild.ps1"))
        $enterShimText = [System.IO.File]::ReadAllText((Join-Path $shimDir "Enter-BuildEnv.ps1"))
        Assert-True ($invokeShimText -match 'Resolve-CrbShimPluginToolsDir') "Invoke-ProjectBuild.ps1 must contain marker"
        Assert-True ($enterShimText -match 'Resolve-CrbShimPluginToolsDir') "Enter-BuildEnv.ps1 must contain marker"
        Assert-True ($invokeShimText -match '\$global:LASTEXITCODE = 0') "Invoke-ProjectBuild.ps1 must clear LASTEXITCODE before dispatch"
        Assert-True ($enterShimText -match '\$global:LASTEXITCODE = 0') "Enter-BuildEnv.ps1 must clear LASTEXITCODE before dot-sourcing"

        # Runtime check in isolated child powershell: prior non-zero LASTEXITCODE (from cmd /c exit 9)
        # must NOT leak when generated shim invokes a mocked target script that omits LASTEXITCODE updates.
        $fakeHome = Join-Path $testRoot "fake_home"
        $fakeTools = Join-Path $fakeHome ".gemini\config\plugins\cached-ram-build\tools"
        [System.IO.Directory]::CreateDirectory($fakeTools) | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $fakeTools "Invoke-CachedBuild.ps1"), "param([string]`$ProjectPath)`nWrite-Output 'MOCK_OK'`n", $utf8NoBom)
        $fakeProj = Join-Path $testRoot "fake_proj"
        [System.IO.Directory]::CreateDirectory($fakeProj) | Out-Null

        # Verify in runspace with overridden USERPROFILE (which sets $HOME) that stale $LASTEXITCODE=9 does not leak as failure
        $shimPath = Join-Path $shimDir "Invoke-ProjectBuild.ps1"
        $childCmd = "cmd /c 'exit 9'; & '$shimPath' -WorktreePath '$fakeProj' -- noop; exit `$LASTEXITCODE"
        $res = Invoke-InProcessPowerShell -ScriptText $childCmd -EnvOverrides @{ USERPROFILE = $fakeHome }
        Assert-Equal $res.ExitCode 0 "Generated shim must not leak prior LASTEXITCODE=9 ($($res.Output))"
        Assert-True ($res.Output -match 'MOCK_OK') "Expected MOCK_OK from mocked target ($($res.Output))"
    }

    Assert-Test "5. -TestOnlyTrustSource guards, sidecar.json args wiring & cleanup on re-register" {
        # 5a. Fails without -LinkSource
        $noLinkDir = Join-Path $testRoot "test_only_nolink"
        $threwNoLink = $false
        try {
            & $registerScript -PluginRoot $noLinkDir -TestOnlyTrustSource 2>$null | Out-Null
        }
        catch {
            $threwNoLink = $true
        }
        Assert-True $threwNoLink "Register-Plugin.ps1 must fail when -TestOnlyTrustSource is passed without -LinkSource"

        # 5b. Fails when PluginRoot equals repo root ($sameLocation)
        $sameLocDir = Join-Path $testRoot "same_loc_repo"
        [System.IO.Directory]::CreateDirectory($sameLocDir) | Out-Null
        $sameLocScript = Join-Path $sameLocDir "Register-Plugin.ps1"
        [System.IO.File]::Copy($registerScript, $sameLocScript, $true)
        $threwSameLoc = $false
        try {
            & $sameLocScript -PluginRoot $sameLocDir -LinkSource -TestOnlyTrustSource 2>$null | Out-Null
        }
        catch {
            $threwSameLoc = $true
        }
        Assert-True $threwSameLoc "Register-Plugin.ps1 must fail when -TestOnlyTrustSource is passed with PluginRoot == repo root"
        Assert-True (-not [System.IO.File]::Exists((Join-Path $sameLocDir "sidecars\manager\sidecar.json"))) "Refused sameLocation -TestOnlyTrustSource must not write sidecar.json"

        # 5c. -LinkSource -TestOnlyTrustSource writes sidecar.json args with zero CRB_TEST_* in env
        $testOnlyDir = Join-Path $testRoot "link_test_only_target"
        & $registerScript -PluginRoot $testOnlyDir -LinkSource -TestOnlyTrustSource | Out-Null

        $mgrDir = Join-Path $testOnlyDir "sidecars\manager"
        $sidecarPath = Join-Path $mgrDir "sidecar.json"
        $sidecarCfg = [System.IO.File]::ReadAllText($sidecarPath, $utf8NoBom) | ConvertFrom-Json
        $normRepoRoot = $repoRoot -replace '\\', '/'
        $argsList = @($sidecarCfg.args | ForEach-Object { [string]$_ })
        Assert-Equal $argsList[0] "$normRepoRoot/sidecars/manager/main.mjs" "args[0] must point to repo main.mjs"

        $trustIdx = [Array]::IndexOf($argsList, "--test-trust-source-dir")
        Assert-True ($trustIdx -ge 1 -and ($trustIdx + 1) -lt $argsList.Count) "sidecar.json args must include --test-trust-source-dir <path>"
        $expectedTrustDir = [System.IO.Path]::GetFullPath((Join-Path $repoRoot "provisioner")).TrimEnd('\')
        $actualTrustDir = [System.IO.Path]::GetFullPath(($argsList[$trustIdx + 1] -replace '/', '\')).TrimEnd('\')
        Assert-Equal $actualTrustDir $expectedTrustDir "--test-trust-source-dir must point to repo provisioner/"

        $instIdx = [Array]::IndexOf($argsList, "--test-provisioner-install-dir")
        Assert-True ($instIdx -ge 1 -and ($instIdx + 1) -lt $argsList.Count) "sidecar.json args must include --test-provisioner-install-dir <path>"
        $expectedInstDir = [System.IO.Path]::GetFullPath((Join-Path $env:LOCALAPPDATA "CachedRamBuild-Test")).TrimEnd('\')
        $actualInstDir = [System.IO.Path]::GetFullPath(($argsList[$instIdx + 1] -replace '/', '\')).TrimEnd('\')
        Assert-Equal $actualInstDir $expectedInstDir "--test-provisioner-install-dir must point to expanded LOCALAPPDATA\CachedRamBuild-Test"

        $crbTestEnvKeys = @($sidecarCfg.env.PSObject.Properties | Where-Object { $_.Name -like 'CRB_TEST_*' })
        Assert-Equal $crbTestEnvKeys.Count 0 "sidecar.json env must contain zero CRB_TEST_* keys"

        # 5d. Re-register with -LinkSource (no -TestOnlyTrustSource) cleans args and deletes test-trust-source.json
        $fallbackJsonPath = Join-Path $mgrDir "test-trust-source.json"
        [System.IO.File]::WriteAllText($fallbackJsonPath, '{"testTrustSourceDir":"stale"}', $utf8NoBom)
        & $registerScript -PluginRoot $testOnlyDir -LinkSource | Out-Null

        Assert-True (-not [System.IO.File]::Exists($fallbackJsonPath)) "Re-registering in -LinkSource mode without -TestOnlyTrustSource must delete test-trust-source.json"
        $cfgAfterLink = [System.IO.File]::ReadAllText($sidecarPath, $utf8NoBom) | ConvertFrom-Json
        $argsAfterLink = @($cfgAfterLink.args | ForEach-Object { [string]$_ })
        Assert-Equal $argsAfterLink.Count 1 "Link re-register without -TestOnlyTrustSource must remove test args"
        Assert-Equal $argsAfterLink[0] "$normRepoRoot/sidecars/manager/main.mjs" "Link re-register args[0] must remain repo main.mjs"
        $crbTestEnvAfterLink = @($cfgAfterLink.env.PSObject.Properties | Where-Object { $_.Name -like 'CRB_TEST_*' })
        Assert-Equal $crbTestEnvAfterLink.Count 0 "Link re-register env must contain zero CRB_TEST_* keys"

        # 5e. Re-register in copy mode (no -LinkSource, no -TestOnlyTrustSource) cleans args and deletes test-trust-source.json
        & $registerScript -PluginRoot $testOnlyDir -LinkSource -TestOnlyTrustSource | Out-Null
        [System.IO.File]::WriteAllText($fallbackJsonPath, '{"testTrustSourceDir":"stale"}', $utf8NoBom)
        & $registerScript -PluginRoot $testOnlyDir | Out-Null

        Assert-True (-not [System.IO.File]::Exists($fallbackJsonPath)) "Re-registering in copy mode without -TestOnlyTrustSource must delete test-trust-source.json"
        $cfgAfterCopy = [System.IO.File]::ReadAllText($sidecarPath, $utf8NoBom) | ConvertFrom-Json
        $argsAfterCopy = @($cfgAfterCopy.args | ForEach-Object { [string]$_ })
        Assert-Equal $argsAfterCopy.Count 1 "Copy re-register without -TestOnlyTrustSource must remove test args"
        Assert-Equal $argsAfterCopy[0] "main.mjs" "Copy re-register args[0] must be main.mjs"
        $crbTestEnvAfterCopy = @($cfgAfterCopy.env.PSObject.Properties | Where-Object { $_.Name -like 'CRB_TEST_*' })
        Assert-Equal $crbTestEnvAfterCopy.Count 0 "Copy re-register env must contain zero CRB_TEST_* keys"
    }
}
finally {
    if (Test-Path -LiteralPath $testRoot) {
        # Ensure any tools junction inside link_source_target is removed before recursive delete
        Get-ChildItem -LiteralPath $testRoot -Recurse -Directory -Force -ErrorAction SilentlyContinue | ForEach-Object {
            if (($_.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                try { [System.IO.Directory]::Delete($_.FullName, $false) } catch {}
            }
        }
        Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Complete-CrbTestSuite -SuiteName "Registration"
