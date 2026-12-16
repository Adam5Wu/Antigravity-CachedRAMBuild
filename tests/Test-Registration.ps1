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

$passed = 0
$failed = 0

function Assert-Test {
    param([string]$Name, [scriptblock]$Body)
    try {
        & $Body
        Write-Host "[PASS] $Name" -ForegroundColor Green
        $script:passed++
    }
    catch {
        Write-Host "[FAIL] ${Name}: $($_.Exception.Message)" -ForegroundColor Red
        $script:failed++
    }
}

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

function Assert-Equal {
    param($Actual, $Expected, [string]$Message)
    if ($Actual -ne $Expected) {
        throw "$Message (expected='$Expected', actual='$Actual')"
    }
}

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

        # Seed stale files and preserved runtime files in tools/ and sidecars/manager/
        $staleTopFile = Join-Path $copyDir "tools\stale_obsolete.ps1"
        $staleNestedDir = Join-Path $copyDir "tools\stale_subdir"
        [System.IO.Directory]::CreateDirectory($staleNestedDir) | Out-Null
        [System.IO.File]::WriteAllText($staleTopFile, "# stale", $utf8NoBom)
        [System.IO.File]::WriteAllText((Join-Path $staleNestedDir "old.txt"), "old", $utf8NoBom)

        $mgrDir = Join-Path $copyDir "sidecars\manager"
        $runtimeJson = Join-Path $mgrDir "runtime.json"
        $logFile = Join-Path $mgrDir "sidecar.log"
        $staleMgrFile = Join-Path $mgrDir "stale_helper.mjs"
        [System.IO.File]::WriteAllText($runtimeJson, '{"port":1234}', $utf8NoBom)
        [System.IO.File]::WriteAllText($logFile, "log line 1", $utf8NoBom)
        [System.IO.File]::WriteAllText($staleMgrFile, "// stale", $utf8NoBom)

        & $registerScript -PluginRoot $copyDir | Out-Null

        Assert-True (-not [System.IO.File]::Exists($staleTopFile)) "Stale file in tools/ must be pruned"
        Assert-True (-not [System.IO.Directory]::Exists($staleNestedDir)) "Stale subdir in tools/ must be pruned"
        Assert-True (-not [System.IO.File]::Exists($staleMgrFile)) "Stale file in sidecars/manager/ must be pruned"
        Assert-True ([System.IO.File]::Exists($runtimeJson)) "runtime.json must be preserved across mirror sync"
        Assert-True ([System.IO.File]::Exists($logFile)) "*.log must be preserved across mirror sync"
        Assert-True ([System.IO.File]::Exists((Join-Path $mgrDir "sidecar.json"))) "sidecar.json must exist"
        Assert-True ([System.IO.File]::Exists((Join-Path $mgrDir "main.mjs"))) "Copy mode must mirror sidecar main.mjs"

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

        # Verify in child PS with overridden USERPROFILE (which sets $HOME) that stale $LASTEXITCODE=9 does not leak as failure
        $psExe = Join-Path $PSHOME "powershell.exe"
        $shimPath = Join-Path $shimDir "Invoke-ProjectBuild.ps1"
        $childCmd = "cmd /c 'exit 9'; & '$shimPath' -WorktreePath '$fakeProj' -- noop; exit `$LASTEXITCODE"
        $enc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($childCmd))
        $savedUp = $env:USERPROFILE
        try {
            $env:USERPROFILE = $fakeHome
            $prevEap = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            $out = (& $psExe -NoProfile -ExecutionPolicy Bypass -EncodedCommand $enc 2>&1 | Out-String)
            $ec = $LASTEXITCODE
            $ErrorActionPreference = $prevEap
        }
        finally {
            $env:USERPROFILE = $savedUp
        }
        Assert-Equal $ec 0 "Generated shim must not leak prior LASTEXITCODE=9 ($out)"
        Assert-True ($out -match 'MOCK_OK') "Expected MOCK_OK from mocked target ($out)"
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

Write-Host ""
Write-Host ("Registration Summary: {0} passed, {1} failed." -f $passed, $failed) -ForegroundColor Cyan
if ($failed -gt 0) {
    exit 1
}
exit 0
