#Requires -Version 5.1
<#
.SYNOPSIS
    Tests Register-Plugin.ps1 safety guards, copy-mode mirroring/pruning, shared/ bundling,
    PNG screenshot bundling, -LinkSource cleanup, and -TestOnlyTrustSource wiring.
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$registerScript = Join-Path $repoRoot "Register-Plugin.ps1"
$docsCheckScript = Join-Path $repoRoot "shared\test\Invoke-RepoEncodingAndDocsCheck.ps1"

. (Join-Path $repoRoot "shared\ps\SafeDelete.ps1")
. (Join-Path $repoRoot "shared\test\ReleaseSmokeCheck.ps1")
. (Join-Path $repoRoot "shared\test\TestAssertions.ps1")
Initialize-TestSuiteState

function Test-BundleRelativeLinks {
    param(
        [Parameter(Mandatory = $true)][string]$BundleDir,
        [Parameter(Mandatory = $true)][string]$Label
    )

    Assert-True ([System.IO.File]::Exists($docsCheckScript)) "Missing Invoke-RepoEncodingAndDocsCheck.ps1 at '$docsCheckScript'"
    $global:LASTEXITCODE = 0
    & $docsCheckScript -RepoRoot $BundleDir -CheckRelativeLinksOnly -Quiet
    $gateExit = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
    $global:LASTEXITCODE = 0
    Assert-Equal $gateExit 0 "Invoke-RepoEncodingAndDocsCheck -CheckRelativeLinksOnly failed for $Label ('$BundleDir')"
}

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_reg_" + [Guid]::NewGuid().ToString("N"))
[System.IO.Directory]::CreateDirectory($testRoot) | Out-Null
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

try {
    Register-TestCase "1. -PluginRoot safety guard blocks non-empty non-CRB dirs without -Force" {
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

    Register-TestCase "2. Copy-mode recursive mirroring & stale-file pruning preserves runtime state" {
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
        [System.IO.File]::WriteAllText($runtimeJson, '{"port":1234}', $utf8NoBom)
        [System.IO.File]::WriteAllText($logFile, "log line 1", $utf8NoBom)
        [System.IO.File]::WriteAllText($staleMgrFile, "// stale", $utf8NoBom)

        & $registerScript -PluginRoot $copyDir | Out-Null

        Assert-True (-not [System.IO.File]::Exists($staleTopFile)) "Stale file in tools/ must be pruned"
        Assert-True (-not [System.IO.Directory]::Exists($staleNestedDir)) "Stale subdir in tools/ must be pruned"
        Assert-True (-not [System.IO.File]::Exists($staleReadOnlyFile)) "Stale file in tools/lib-readonly/ must be pruned"
        Assert-True (-not [System.IO.File]::Exists($staleMgrFile)) "Stale file in sidecars/manager/ must be pruned"
        Assert-True ([System.IO.File]::Exists((Join-Path $mgrDir "app.js"))) "Copy mode must mirror sidecars/manager/app.js"
        Assert-True ([System.IO.File]::Exists($runtimeJson)) "runtime.json must be preserved across mirror sync"
        Assert-True ([System.IO.File]::Exists($logFile)) "*.log must be preserved across mirror sync"
        Assert-True ([System.IO.File]::Exists((Join-Path $mgrDir "sidecar.json"))) "sidecar.json must exist"
        Assert-True ([System.IO.File]::Exists((Join-Path $mgrDir "main.mjs"))) "Copy mode must mirror sidecar main.mjs"
        Assert-True ([System.IO.File]::Exists((Join-Path $mgrDir "psWorker.mjs"))) "Copy mode must mirror sidecar psWorker.mjs"
        Assert-True ([System.IO.File]::Exists((Join-Path $mgrDir "ps\sidecar-worker.ps1"))) "Copy mode must mirror sidecar ps/sidecar-worker.ps1"
        Assert-True ([System.IO.File]::Exists((Join-Path $mgrDir "ps\_worker-handlers.ps1"))) "Copy mode must mirror sidecar ps/_worker-handlers.ps1"
        Assert-True ([System.IO.File]::Exists((Join-Path $mgrDir "provisionerCatalog.mjs"))) "Copy mode must mirror sidecar provisionerCatalog.mjs"
        Assert-True ([System.IO.File]::Exists((Join-Path $copyDir "tools\Invoke-CachedTest.ps1"))) "Copy mode must bundle tools/Invoke-CachedTest.ps1"
        Assert-True (-not [System.IO.File]::Exists((Join-Path $copyDir "tools\lib\CrbTestEnv.ps1"))) "Retired tools/lib/CrbTestEnv.ps1 must not exist in bundle"
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $copyDir "shared\test"))) "Copy mode must exclude dev-only shared/test"
        foreach ($uiRel in @("ui\state.js", "ui\dock.js", "ui\modals.js", "ui\settings.js", "ui\render.js", "ui\events.js")) {
            Assert-True ([System.IO.File]::Exists((Join-Path $mgrDir $uiRel))) "Copy mode must mirror sidecar $uiRel"
        }

        $roDir = Join-Path $copyDir "tools\lib-readonly"
        $expectedRoFiles = @("AimDiscovery.ps1", "AimReadOnlyCommon.ps1", "AimTrust.ps1", "trusted-aim-releases.json")
        $actualRoFiles = @(Get-ChildItem -LiteralPath $roDir -File -Force | Sort-Object Name | ForEach-Object { $_.Name })
        Assert-Equal ($actualRoFiles -join ",") ($expectedRoFiles -join ",") "tools/lib-readonly/ must survive tools/ pruning with exact 4 files"
        Assert-True ([System.IO.File]::Exists((Join-Path $copyDir "LICENSE"))) "Copy mode must copy LICENSE"
        Assert-True ([System.IO.File]::Exists((Join-Path $copyDir "assets\panel-dark.png"))) "Copy mode must include assets/panel-dark.png"
        Assert-True ([System.IO.File]::Exists((Join-Path $copyDir "assets\panel-light.png"))) "Copy mode must include assets/panel-light.png"
        Assert-True ([System.IO.File]::Exists((Join-Path $copyDir "shared\ps\SafeDelete.ps1"))) "Copy mode must mirror shared/ps/SafeDelete.ps1"
        Assert-True ([System.IO.File]::Exists((Join-Path $copyDir "shared\ps\PsPrimitives.ps1"))) "Copy mode must mirror shared/ps/PsPrimitives.ps1"
        Assert-True ([System.IO.File]::Exists((Join-Path $copyDir "shared\ps\FileAtomic.ps1"))) "Copy mode must mirror shared/ps/FileAtomic.ps1"
        Assert-True ([System.IO.File]::Exists((Join-Path $copyDir "shared\ps\ProcessLiveness.ps1"))) "Copy mode must mirror shared/ps/ProcessLiveness.ps1"
        Assert-True ([System.IO.File]::Exists((Join-Path $copyDir "shared\ps\TestRamScratch.ps1"))) "Copy mode must mirror shared/ps/TestRamScratch.ps1"
        Assert-True ([System.IO.File]::Exists((Join-Path $copyDir "shared\ps\VmMemoryWarmup.ps1"))) "Copy mode must mirror shared/ps/VmMemoryWarmup.ps1"
        Assert-True (-not [System.IO.File]::Exists((Join-Path $copyDir "shared\ps\Mirror-PluginFiles.ps1"))) "Copy mode must omit unused shared/ps/Mirror-PluginFiles.ps1"
        Assert-True ([System.IO.File]::Exists((Join-Path $copyDir "shared\js\sidecarBootstrap.mjs"))) "Copy mode must mirror shared/js runtime"
        Assert-True ([System.IO.File]::Exists((Join-Path $copyDir "shared\js\fsAtomic.mjs"))) "Copy mode must mirror shared/js/fsAtomic.mjs"
        Assert-True ([System.IO.File]::Exists((Join-Path $copyDir "shared\js\classicUiBundle.mjs"))) "Copy mode must mirror shared/js/classicUiBundle.mjs"
        foreach ($sharedUiRel in @("shared\ui\sidecarClient.js", "shared\ui\themeTokens.css", "shared\ui\components.css", "shared\ui\themeSync.js", "shared\ui\twoClickArm.js")) {
            Assert-True ([System.IO.File]::Exists((Join-Path $copyDir $sharedUiRel))) "Copy mode must mirror $sharedUiRel"
        }
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $copyDir "scripts"))) "Copy mode must exclude dev-only scripts"
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $copyDir "shared\lint"))) "Copy mode must exclude dev-only shared/lint"
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $copyDir "shared\.github"))) "Copy mode must exclude dev-only shared/.github"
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
        foreach ($excludedDocRel in @("DEVELOPMENT.md", "SLoC.md", "sloc.config.json")) {
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $copyDir $excludedDocRel))) "Copy mode must exclude '$excludedDocRel'"
        }

        $sidecarCfg = [System.IO.File]::ReadAllText((Join-Path $mgrDir "sidecar.json"), $utf8NoBom) | ConvertFrom-Json
        Assert-Equal ([string]$sidecarCfg.args[0]) "main.mjs" "Copy mode sidecar.json args[0] must be relative main.mjs"
        Test-BundleRelativeLinks -BundleDir $copyDir -Label "copy-mode bundle"
    }

    Register-TestCase "3. -LinkSource sidecar cleanup leaves only sidecar.json + runtime state & junctions tools" {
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
        $sharedItem = Get-Item -LiteralPath (Join-Path $linkDir "shared") -Force
        Assert-True (($sharedItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) "-LinkSource must turn shared into a junction"

        # Switching back to copy mode must replace junctions with physical copies
        & $registerScript -PluginRoot $linkDir | Out-Null
        $toolsCopyItem = Get-Item -LiteralPath (Join-Path $linkDir "tools") -Force
        $sharedCopyItem = Get-Item -LiteralPath (Join-Path $linkDir "shared") -Force
        Assert-Equal ($toolsCopyItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) 0 "Copy mode must replace tools junction"
        Assert-Equal ($sharedCopyItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) 0 "Copy mode must replace shared junction"
        Assert-True ([System.IO.File]::Exists((Join-Path $linkDir "shared\ps\SafeDelete.ps1"))) "Copy mode after -LinkSource must materialize shared/ps/SafeDelete.ps1"
    }

    Register-TestCase "4. -PluginRoot, PNG bundling, LICENSE copy & shim-free Register-Plugin.ps1" {
        $regSrcText = [System.IO.File]::ReadAllText($registerScript)
        Assert-True ($regSrcText -notmatch 'InstallAgentToolingShims|AgentToolingDir') "Register-Plugin.ps1 must no longer expose AgentTooling shim generator"
        Assert-True ($regSrcText -notmatch 'WIN11DEV') "Register-Plugin.ps1 must not contain WIN11DEV references"
        Assert-True ($regSrcText -notmatch "Alias\('PluginDir'\)") "Register-Plugin.ps1 must remove retired [Alias('PluginDir')]"
        Assert-True ($regSrcText -match 'Mirror-PluginFiles\.ps1') "Register-Plugin.ps1 must adopt shared/ps/Mirror-PluginFiles.ps1"
        Assert-True ($regSrcText -match 'Invoke-AgyPluginRegistration') "Register-Plugin.ps1 must use Invoke-AgyPluginRegistration"
        Assert-True ($regSrcText -match 'PositionalBinding\s*=\s*\$false') "Register-Plugin.ps1 must enforce PositionalBinding = `$false"

        $pngSrcRoot = Join-Path $testRoot "png_bundle_src"
        $pngDestRoot = Join-Path $testRoot "png_bundle_dest"
        [System.IO.Directory]::CreateDirectory((Join-Path $pngSrcRoot "assets")) | Out-Null
        [System.IO.Directory]::CreateDirectory((Join-Path $pngSrcRoot "skills\cached-ram-build")) | Out-Null
        foreach ($topFile in @("Register-Plugin.ps1", "plugin.json", "LICENSE")) {
            [System.IO.File]::Copy((Join-Path $repoRoot $topFile), (Join-Path $pngSrcRoot $topFile), $true)
        }
        foreach ($assetRel in @("assets\logo.svg", "assets\panel-dark.png", "assets\panel-light.png")) {
            [System.IO.File]::Copy((Join-Path $repoRoot $assetRel), (Join-Path $pngSrcRoot $assetRel), $true)
        }
        [System.IO.File]::WriteAllBytes((Join-Path $pngSrcRoot "assets\screenshot.png"), [byte[]]@(0x89, 0x50, 0x4E, 0x47))
        [System.IO.File]::Copy((Join-Path $repoRoot "skills\cached-ram-build\SKILL.md"), (Join-Path $pngSrcRoot "skills\cached-ram-build\SKILL.md"), $true)
        foreach ($mirrorDir in @("tools", "sidecars\manager", "provisioner")) {
            & robocopy (Join-Path $repoRoot $mirrorDir) (Join-Path $pngSrcRoot $mirrorDir) /E /XD node_modules __pycache__ .git /NFL /NDL /NJH /NJS /NP | Out-Null
        }
        & robocopy (Join-Path $repoRoot "shared") (Join-Path $pngSrcRoot "shared") /E /XD .git /NFL /NDL /NJH /NJS /NP | Out-Null

        & (Join-Path $pngSrcRoot "Register-Plugin.ps1") -PluginRoot $pngDestRoot | Out-Null
        Assert-True ([System.IO.File]::Exists((Join-Path $pngDestRoot "assets\logo.svg"))) "assets/logo.svg must be mirrored"
        Assert-True ([System.IO.File]::Exists((Join-Path $pngDestRoot "assets\screenshot.png"))) "assets/screenshot.png must be mirrored into registered bundle"
        Assert-True ([System.IO.File]::Exists((Join-Path $pngDestRoot "assets\panel-dark.png"))) "assets/panel-dark.png must be mirrored into registered bundle"
        Assert-True ([System.IO.File]::Exists((Join-Path $pngDestRoot "assets\panel-light.png"))) "assets/panel-light.png must be mirrored into registered bundle"
        Assert-True ([System.IO.File]::Exists((Join-Path $pngDestRoot "LICENSE"))) "LICENSE must be copied"
        Assert-True ([System.IO.File]::Exists((Join-Path $pngDestRoot "shared\ps\SafeDelete.ps1"))) "shared/ps/SafeDelete.ps1 must be copied"
        Assert-True ([System.IO.File]::Exists((Join-Path $pngDestRoot "shared\ps\PsPrimitives.ps1"))) "shared/ps/PsPrimitives.ps1 must be copied"
        Assert-True ([System.IO.File]::Exists((Join-Path $pngDestRoot "shared\ps\TestRamScratch.ps1"))) "shared/ps/TestRamScratch.ps1 must be copied"
        Assert-True ([System.IO.File]::Exists((Join-Path $pngDestRoot "shared\ps\VmMemoryWarmup.ps1"))) "shared/ps/VmMemoryWarmup.ps1 must be copied"
        Assert-True ([System.IO.File]::Exists((Join-Path $pngDestRoot "shared\ui\sidecarClient.js"))) "shared/ui/sidecarClient.js must be copied"
        Assert-True ([System.IO.File]::Exists((Join-Path $pngDestRoot "shared\ui\themeTokens.css"))) "shared/ui/themeTokens.css must be copied"
        Assert-True ([System.IO.File]::Exists((Join-Path $pngDestRoot "shared\ui\components.css"))) "shared/ui/components.css must be copied"
        Assert-True ([System.IO.File]::Exists((Join-Path $pngDestRoot "shared\ui\themeSync.js"))) "shared/ui/themeSync.js must be copied"
        Assert-True ([System.IO.File]::Exists((Join-Path $pngDestRoot "sidecars\manager\app.js"))) "sidecars/manager/app.js must be copied"
    }

    Register-TestCase "5. Build-PluginRelease with -SharedInclude ps/TestRamScratch.ps1,ps/VmMemoryWarmup.ps1 unpacks & registers standalone" {
        $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
        $pluginJson = ([System.IO.File]::ReadAllText((Join-Path $repoRoot "plugin.json"), $utf8Strict)) | ConvertFrom-Json
        $tagName = "v" + [string]$pluginJson.version
        $smokeWorkDir = Join-Path $testRoot "release_smoke"

        $null = Invoke-PluginReleaseSmokeCheck `
            -RepoRoot $repoRoot `
            -TagName $tagName `
            -WorkDir $smokeWorkDir `
            -SidecarRelDir "sidecars\manager" `
            -SidecarExportName "startManager" `
            -SharedInclude @("ps/TestRamScratch.ps1", "ps/VmMemoryWarmup.ps1") `
            -RequiredUnpackedRelPaths @(
                "plugin.json",
                "LICENSE",
                "Register-Plugin.ps1",
                "sidecars\manager\app.js",
                "sidecars\manager\psWorker.mjs",
                "sidecars\manager\ps\sidecar-worker.ps1",
                "sidecars\manager\ps\_worker-handlers.ps1",
                "shared\ps\SafeDelete.ps1",
                "shared\ps\PsPrimitives.ps1",
                "shared\ps\FileAtomic.ps1",
                "shared\ps\ProcessLiveness.ps1",
                "shared\ps\TestRamScratch.ps1",
                "shared\ps\VmMemoryWarmup.ps1",
                "shared\ps\Mirror-PluginFiles.ps1",
                "shared\js\fsAtomic.mjs",
                "shared\ui\sidecarClient.js",
                "shared\ui\themeTokens.css",
                "shared\ui\components.css",
                "shared\ui\themeSync.js",
                "shared\ui\twoClickArm.js"
            ) `
            -ForbiddenUnpackedRelPaths @("shared\py") `
            -RequiredInstalledRelPaths @(
                "plugin.json",
                "LICENSE",
                "assets\logo.svg",
                "tools\Invoke-CachedBuild.ps1",
                "tools\Invoke-CachedTest.ps1",
                "sidecars\manager\main.mjs",
                "sidecars\manager\psWorker.mjs",
                "sidecars\manager\ps\sidecar-worker.ps1",
                "sidecars\manager\ps\_worker-handlers.ps1",
                "sidecars\manager\app.js",
                "sidecars\manager\sidecar.json",
                "shared\ps\SafeDelete.ps1",
                "shared\ps\PsPrimitives.ps1",
                "shared\ps\FileAtomic.ps1",
                "shared\ps\ProcessLiveness.ps1",
                "shared\ps\TestRamScratch.ps1",
                "shared\ps\VmMemoryWarmup.ps1",
                "shared\js\sidecarBootstrap.mjs",
                "shared\js\fsAtomic.mjs",
                "shared\js\classicUiBundle.mjs",
                "shared\ui\sidecarClient.js",
                "shared\ui\themeTokens.css",
                "shared\ui\components.css",
                "shared\ui\themeSync.js",
                "shared\ui\twoClickArm.js"
            ) `
            -ForbiddenInstalledRelPaths @(
                "provisioner",
                "shared\ps\Mirror-PluginFiles.ps1",
                "tools\lib\CrbTestEnv.ps1"
            ) `
            -VerifySourceBundleParity `
            -ExtraChecks {
                param($ctx)
                Assert-True ([System.IO.File]::Exists((Join-Path $ctx.UnpackedDir "assets\panel-dark.png"))) "Release zip must include assets/panel-dark.png"
                Assert-True ([System.IO.File]::Exists((Join-Path $ctx.UnpackedDir "assets\panel-light.png"))) "Release zip must include assets/panel-light.png"
            }
    }

    Register-TestCase "6. -TestOnlyTrustSource guards, sidecar.json args wiring & cleanup on re-register" {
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

    Invoke-RegisteredTestCases -Salt 'Registration'
}
finally {
    if (Test-Path -LiteralPath $testRoot) {
        Remove-DirectoryReparseSafe -Path $testRoot
    }
}

Complete-TestSuite -SuiteName "Registration"
