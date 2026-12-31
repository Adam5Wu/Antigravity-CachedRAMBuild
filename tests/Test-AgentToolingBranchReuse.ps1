#Requires -Version 5.1
<#
.SYNOPSIS
    Tests AgentTooling New-RepoProject.ps1 (-UseExistingBranch),
    Set-GitHubRepoProtection.ps1, and Install-BuildAgentShims.ps1.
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
    if (-not [string]::IsNullOrWhiteSpace($cand) -and [System.IO.File]::Exists((Join-Path $cand "New-RepoProject.ps1"))) {
        $agentToolingDir = $cand
        break
    }
}
if ([string]::IsNullOrWhiteSpace($agentToolingDir)) {
    $agentToolingDir = Join-Path $env:USERPROFILE "Documents\AgentTooling"
}
$newScript = Join-Path $agentToolingDir "New-RepoProject.ps1"
$removeScript = Join-Path $agentToolingDir "Remove-RepoProject.ps1"
$protectScript = Join-Path $agentToolingDir "Set-GitHubRepoProtection.ps1"
$installShimsScript = Join-Path $agentToolingDir "Install-BuildAgentShims.ps1"

. (Join-Path $PSScriptRoot "lib\TestRunspace.ps1")
. (Join-Path $PSScriptRoot "lib\TestAssertions.ps1")
. (Join-Path $PSScriptRoot "lib\TestGitFixtures.ps1")
Initialize-CrbTestCounters

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_atw_reuse_" + [Guid]::NewGuid().ToString("N"))
[System.IO.Directory]::CreateDirectory($testRoot) | Out-Null

try {
    foreach ($req in @($newScript, $removeScript, $protectScript, $installShimsScript)) {
        if (-not [System.IO.File]::Exists($req)) {
            Write-Host "[SKIP] Optional AgentTooling script not found ('$req'; set AGENT_TOOLING_DIR to enable); skipping AgentToolingBranchReuse." -ForegroundColor Yellow
            exit 0
        }
    }

    Assert-Test "1. New-RepoProject.ps1 -UseExistingBranch re-attaches existing branch" {
        $nRoot = Join-Path $testRoot "reuse_suite"
        $originBare = Join-Path $nRoot "origin.git"
        $centralRoot = Join-Path $nRoot "central"
        $centralOrigin = Join-Path $centralRoot "origin"
        $wsRoot = Join-Path $nRoot "ws"
        [System.IO.Directory]::CreateDirectory($nRoot) | Out-Null
        [System.IO.Directory]::CreateDirectory($centralRoot) | Out-Null
        [System.IO.Directory]::CreateDirectory($wsRoot) | Out-Null

        Invoke-GitStrict @("init", "--bare", $originBare) | Out-Null
        Invoke-GitStrict @("-C", $originBare, "symbolic-ref", "HEAD", "refs/heads/dev") | Out-Null
        Invoke-GitStrict @("-c", "init.defaultBranch=dev", "init", $centralOrigin) | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $centralOrigin "README.md"), "dev`n", $utf8NoBom)
        Invoke-GitStrict @("-C", $centralOrigin, "add", "README.md") | Out-Null
        Invoke-GitStrict @("-C", $centralOrigin, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-m", "init dev") | Out-Null
        Invoke-GitStrict @("-C", $centralOrigin, "remote", "add", "origin", $originBare) | Out-Null
        Invoke-GitStrict @("-C", $centralOrigin, "push", "-u", "origin", "dev") | Out-Null

        # Create a pre-existing kept branch containing kept.txt
        Invoke-GitStrict @("-C", $centralOrigin, "checkout", "-b", "proj/wt-one") | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $centralOrigin "kept.txt"), "keep`n", $utf8NoBom)
        Invoke-GitStrict @("-C", $centralOrigin, "add", "kept.txt") | Out-Null
        Invoke-GitStrict @("-C", $centralOrigin, "-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false", "commit", "-m", "kept commit") | Out-Null
        Invoke-GitStrict @("-C", $centralOrigin, "checkout", "dev") | Out-Null

        $wt1 = Join-Path $wsRoot "wt-one"
        & $newScript -Repo $originBare -Project "wt-one" -ProjectPath $wt1 -CentralRoot $centralRoot -UseExistingBranch -NoRamDisk | Out-Null
        Assert-True ([System.IO.File]::Exists((Join-Path $wt1 "kept.txt"))) "-UseExistingBranch must preserve kept.txt commit"

        & $removeScript -WorktreePath $wt1 | Out-Null
    }

    Assert-Test "2. Set-GitHubRepoProtection.ps1: non-GitHub rejection, mocked-gh -CheckOnly, -WhatIf & UTF-8 no-BOM Apply" {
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

        $global:CRB_MockGh = $mockState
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
            $global:CRB_MockGh.calls.Add([pscustomobject]@{ method = $method; endpoint = $endpoint })
            $payload = $null
            if ($null -ne $inputPath) {
                $rawBytes = [System.IO.File]::ReadAllBytes($inputPath)
                $global:CRB_MockGh.bodiesBytes.Add([byte[]]$rawBytes)
                $payload = ([System.Text.Encoding]::UTF8.GetString($rawBytes)) | ConvertFrom-Json
            }
            if ($method -eq 'GET' -and $endpoint -eq 'repos/Adam5Wu/mock-repo') {
                $global:LASTEXITCODE = 0
                Write-Output (ConvertTo-Json -InputObject $global:CRB_MockGh.repo -Depth 10 -Compress)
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
                Write-Output (ConvertTo-Json -InputObject ([object[]]$global:CRB_MockGh.rulesets.ToArray()) -Depth 10 -Compress)
                return
            }
            if ($method -eq 'GET' -and $endpoint -eq 'repos/Adam5Wu/mock-repo/rules/branches/dev') {
                $global:LASTEXITCODE = 0
                Write-Output '[]'
                return
            }
            if ($method -eq 'PATCH' -and $endpoint -eq 'repos/Adam5Wu/mock-repo') {
                foreach ($prop in $payload.PSObject.Properties) {
                    $global:CRB_MockGh.repo[$prop.Name] = $prop.Value
                }
                $global:LASTEXITCODE = 0
                Write-Output (ConvertTo-Json -InputObject $global:CRB_MockGh.repo -Depth 10 -Compress)
                return
            }
            if ($method -eq 'POST' -and $endpoint -eq 'repos/Adam5Wu/mock-repo/rulesets') {
                $payload | Add-Member -NotePropertyName 'id' -NotePropertyValue 42 -Force
                $global:CRB_MockGh.rulesets.Add([ordered]@{ id = 42; name = $payload.name })
                $global:CRB_MockGh.ruleset_detail = $payload
                $global:LASTEXITCODE = 0
                Write-Output (ConvertTo-Json -InputObject $payload -Depth 10 -Compress)
                return
            }
            if ($method -eq 'GET' -and $endpoint -eq 'repos/Adam5Wu/mock-repo/rulesets/42') {
                $global:LASTEXITCODE = 0
                Write-Output (ConvertTo-Json -InputObject $global:CRB_MockGh.ruleset_detail -Depth 10 -Compress)
                return
            }
            [Console]::Error.WriteLine("Unhandled mock endpoint: $method $endpoint")
            $global:LASTEXITCODE = 1
        }

        try {
            $null = & $protectScript -Repo 'Adam5Wu/mock-repo' -CentralRoot $pRoot -CheckOnly
            $ec1 = $LASTEXITCODE
            Assert-Equal $ec1 1 "Expected -CheckOnly exit 1 on non-compliant repo, got $ec1"
            Assert-Equal @($mockState.calls | Where-Object { $_.method -in @('PATCH', 'POST', 'PUT') }).Count 0 "CheckOnly must perform zero writes!"

            $whatRes = & $protectScript -Repo 'Adam5Wu/mock-repo' -CentralRoot $pRoot -WhatIf
            Assert-True ($whatRes.Compliant -eq $false -and $whatRes.Mode -eq 'WhatIf') "Unexpected -WhatIf result"
            Assert-Equal @($mockState.calls | Where-Object { $_.method -in @('PATCH', 'POST', 'PUT') }).Count 0 "CheckOnly/WhatIf must perform zero writes!"

            $applyRes = & $protectScript -Repo 'Adam5Wu/mock-repo' -CentralRoot $pRoot -Confirm:$false
            Assert-Equal $applyRes.Mode 'Apply' "Expected Mode=Apply"

            $null = & $protectScript -Repo 'Adam5Wu/mock-repo' -CentralRoot $pRoot -CheckOnly
            $ec2 = $LASTEXITCODE
            Assert-Equal $ec2 0 "Expected -CheckOnly exit 0 after Apply, got $ec2"
        }
        finally {
            Remove-Item Function:\global:gh -ErrorAction SilentlyContinue
            Remove-Variable -Name CRB_MockGh -Scope Global -ErrorAction SilentlyContinue
        }

        Assert-Equal $mockState.bodiesBytes.Count 2 "Expected 2 JSON request bodies (PATCH repo + POST ruleset)"
        foreach ($bytes in $mockState.bodiesBytes) {
            Assert-True (-not ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)) "gh --input body must NOT have UTF-8 BOM"
        }
        $rulesetJson = ($utf8NoBom.GetString($mockState.bodiesBytes[1])) | ConvertFrom-Json
        Assert-Equal $rulesetJson.name "Protected Default Branch" "Ruleset name mismatch"
        Assert-True (@($rulesetJson.rules | ForEach-Object { $_.type }) -contains "required_signatures") "Missing required_signatures rule"
    }

    Assert-Test "3. Install-BuildAgentShims.ps1: isolated -AgentToolingDir generates Invoke-ProjectTest.ps1 skipping Assert-CrbShimNotCanonicalRepo" {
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
        foreach ($paramName in @('ProjectName', 'MinFreeMB', 'NoRamTemp', 'RamDiskRoot', 'AlwaysClean')) {
            Assert-True ($testShimText -match "\`$PSBoundParameters\.ContainsKey\('$paramName'\)|\`$$paramName") "Invoke-ProjectTest.ps1 must forward -$paramName"
        }

        $testShimAst = [System.Management.Automation.Language.Parser]::ParseFile($testShimPath, [ref]$tokens, [ref]$parseErrors)
        $testShimParams = @($testShimAst.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        Assert-True ($testShimParams -contains 'AlwaysClean') "Invoke-ProjectTest.ps1 AST ParamBlock must declare -AlwaysClean"
        Assert-True ($testShimText -match "\`$forward\['AlwaysClean'\]\s*=\s*\`$true") "Invoke-ProjectTest.ps1 must forward AlwaysClean in `$forward hashtable"

        $buildShimAst = [System.Management.Automation.Language.Parser]::ParseFile($buildShimPath, [ref]$tokens, [ref]$parseErrors)
        $buildShimParams = @($buildShimAst.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
        Assert-True ($buildShimParams -notcontains 'AlwaysClean') "Invoke-ProjectBuild.ps1 AST ParamBlock must NOT declare -AlwaysClean"
        Assert-True ($buildShimText -notmatch '\$AlwaysClean') "Invoke-ProjectBuild.ps1 must NOT reference `$AlwaysClean"

        [System.IO.File]::WriteAllText($testShimPath, "# custom script`n", $utf8NoBom)
        Assert-Throws { & $installShimsScript -AgentToolingDir $isoShimDir | Out-Null } "Refusing to overwrite existing non-CRB script" "Install-BuildAgentShims.ps1 must refuse overwriting foreign Invoke-ProjectTest.ps1 without -Force"
        & $installShimsScript -AgentToolingDir $isoShimDir -Force | Out-Null

        $fakeHome = Join-Path $shimRoot "fake_home"
        $fakeTools = Join-Path $fakeHome ".gemini\config\plugins\cached-ram-build\tools"
        $fakeCanonicalDir = Join-Path $fakeHome "Documents\GitHub\FakeCanonicalRepo"
        $fakeWorkDir = Join-Path $shimRoot "fake_worktree"
        [System.IO.Directory]::CreateDirectory($fakeTools) | Out-Null
        [System.IO.Directory]::CreateDirectory($fakeCanonicalDir) | Out-Null
        [System.IO.Directory]::CreateDirectory($fakeWorkDir) | Out-Null

        $mockCachedTest = @'
[CmdletBinding(PositionalBinding = $false)]
param(
    [string]$ProjectName = "",
    [int]$MinFreeMB = 1024,
    [switch]$NoRamTemp,
    [string]$RamDiskRoot = "",
    [switch]$AlwaysClean,
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$Command = @()
)
Write-Output "MOCK_TEST_OUT:ProjectName=$ProjectName;MinFreeMB=$MinFreeMB;NoRamTemp=$([bool]$NoRamTemp);RamDiskRoot=$RamDiskRoot;AlwaysClean=$([bool]$AlwaysClean);Command=$($Command -join '|')"
exit 42
'@
        $mockCachedBuild = @'
[CmdletBinding(PositionalBinding = $false)]
param(
    [string]$ProjectPath = "",
    [string[]]$BuildDirs = @(),
    [Alias('AllowSsdFallback')]
    [switch]$AllowDiskFallback,
    [switch]$NoCache,
    [switch]$RefreshDeps,
    [switch]$IsolatedDeps,
    [switch]$Stats,
    [switch]$SkipMemWarmup,
    [Nullable[int]]$MemWarmupMinMB = $null,
    [Nullable[int]]$MemWarmupTargetMB = $null,
    [string]$RamDiskRoot = "",
    [int]$BuildLockTimeoutSec = 600,
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$Command = @()
)
Write-Output "MOCK_BUILD_OUT:ProjectPath=$ProjectPath;Command=$($Command -join '|')"
exit 0
'@
        $utf8Bom = New-Object System.Text.UTF8Encoding($true)
        [System.IO.File]::WriteAllText((Join-Path $fakeTools "Invoke-CachedTest.ps1"), $mockCachedTest, $utf8Bom)
        [System.IO.File]::WriteAllText((Join-Path $fakeTools "Invoke-CachedBuild.ps1"), $mockCachedBuild, $utf8Bom)

        $escapedBuildShim = $buildShimPath.Replace("'", "''")
        $buildFwdRes = Invoke-InProcessPowerShell -EnvOverrides @{ USERPROFILE = $fakeHome } -WorkingDirectory $fakeWorkDir -ScriptText @"
Set-StrictMode -Version Latest
`$ErrorActionPreference = 'Stop'
& '$escapedBuildShim' -- echo ok
"@
        Assert-Equal $buildFwdRes.ExitCode 0 "Invoke-ProjectBuild.ps1 must succeed with exit 0 under StrictMode (output: $($buildFwdRes.Output))"
        Assert-True ($buildFwdRes.Output -match 'MOCK_BUILD_OUT:ProjectPath=.*fake_worktree;Command=--\|echo\|ok') "Invoke-ProjectBuild.ps1 failed to forward args cleanly: $($buildFwdRes.Output)"
        Assert-True ($buildFwdRes.Output -notmatch 'VariableIsUndefined|AlwaysClean') "Invoke-ProjectBuild.ps1 must not hit VariableIsUndefined on AlwaysClean: $($buildFwdRes.Output)"

        $escapedShim = $testShimPath.Replace("'", "''")
        $fwdRes = Invoke-InProcessPowerShell -EnvOverrides @{ USERPROFILE = $fakeHome } -WorkingDirectory $fakeCanonicalDir -ScriptText @"
`$ErrorActionPreference = 'Stop'
& '$escapedShim' -ProjectName 'demo-proj' -MinFreeMB 512 -NoRamTemp -RamDiskRoot 'Q:\' -- pytest -q
"@
        Assert-Equal $fwdRes.ExitCode 42 "Invoke-ProjectTest.ps1 must preserve child exit code 42 (output: $($fwdRes.Output))"
        Assert-True ($fwdRes.Output -match 'MOCK_TEST_OUT:ProjectName=demo-proj;MinFreeMB=512;NoRamTemp=True;RamDiskRoot=Q:\\;AlwaysClean=False;Command=--\|pytest\|-q') "Invoke-ProjectTest.ps1 failed to forward args cleanly: $($fwdRes.Output)"

        $fwdAlwaysCleanRes = Invoke-InProcessPowerShell -EnvOverrides @{ USERPROFILE = $fakeHome } -WorkingDirectory $fakeCanonicalDir -ScriptText @"
`$ErrorActionPreference = 'Stop'
& '$escapedShim' -ProjectName 'demo-proj' -AlwaysClean -- pytest -k smoke
"@
        Assert-Equal $fwdAlwaysCleanRes.ExitCode 42 "Invoke-ProjectTest.ps1 -AlwaysClean must preserve child exit code 42 (output: $($fwdAlwaysCleanRes.Output))"
        Assert-True ($fwdAlwaysCleanRes.Output -match 'MOCK_TEST_OUT:ProjectName=demo-proj;MinFreeMB=1024;NoRamTemp=False;RamDiskRoot=;AlwaysClean=True;Command=--\|pytest\|-k\|smoke') "Invoke-ProjectTest.ps1 failed to forward -AlwaysClean at runtime: $($fwdAlwaysCleanRes.Output)"
    }

    Invoke-RegisteredCrbTests -Salt 'AgentToolingBranchReuse'
}
finally {
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-CrbTestSuite -SuiteName "AgentTooling BranchReuse"
