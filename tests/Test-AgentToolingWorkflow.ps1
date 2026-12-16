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
$removeScript = Join-Path $agentToolingDir "Remove-RepoProject.ps1"
$protectScript = Join-Path $agentToolingDir "Set-GitHubRepoProtection.ps1"

$passed = 0
$failed = 0

function Assert-Test {
    param(
        [string]$Name,
        [scriptblock]$Body
    )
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
    if (-not $Condition) {
        throw $Message
    }
}

function Assert-Equal {
    param($Actual, $Expected, [string]$Message)
    if ($Actual -ne $Expected) {
        throw "$Message (expected='$Expected', actual='$Actual')"
    }
}

function Assert-Throws {
    param([scriptblock]$Body, [string]$ExpectedPattern, [string]$Message)
    $threw = $false
    $errMsg = ""
    try {
        & $Body | Out-Null
    }
    catch {
        $threw = $true
        $errMsg = $_.Exception.Message
    }
    if (-not $threw) {
        throw "$Message (did not throw)"
    }
    if ($ExpectedPattern -and ($errMsg -notmatch $ExpectedPattern)) {
        throw "$Message (error '$errMsg' did not match '$ExpectedPattern')"
    }
}

function Resolve-AnyPython {
    $candidates = @(
        $env:SERIAL_MONITOR_PYTHON,
        (Join-Path $env:USERPROFILE ".platformio\penv\Scripts\python.exe"),
        (Join-Path $env:APPDATA "uv\tools\platformio\Scripts\python.exe"),
        (Join-Path $env:USERPROFILE "scoop\persist\uv\tools\versions\platformio\Scripts\python.exe"),
        (Join-Path $env:USERPROFILE "scoop\persist\uv\tools\platformio\Scripts\python.exe"),
        (Join-Path $env:USERPROFILE "pipx\venvs\platformio\Scripts\python.exe")
    )
    foreach ($c in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($c) -and [System.IO.File]::Exists($c)) {
            return $c
        }
    }
    $uvPyRoot = Join-Path $env:USERPROFILE "scoop\persist\uv\python\versions"
    if ([System.IO.Directory]::Exists($uvPyRoot)) {
        $pyExe = Get-ChildItem -LiteralPath $uvPyRoot -Filter "python.exe" -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $pyExe) {
            return $pyExe.FullName
        }
    }
    foreach ($cmdName in @("python", "py")) {
        $cmd = Get-Command $cmdName -ErrorAction SilentlyContinue
        if ($null -ne $cmd -and [System.IO.File]::Exists($cmd.Source)) {
            return $cmd.Source
        }
    }
    throw "No Python executable found."
}

function Get-FreeTestDriveLetter {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class CrbAtwDosDevice {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern uint QueryDosDeviceW(string lpDeviceName, char[] lpTargetPath, uint ucchMax);
}
'@ -ErrorAction SilentlyContinue

    $used = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
        if ($d.Name -match '^([A-Za-z]):') { [void]$used.Add($Matches[1].ToUpperInvariant()) }
    }
    try {
        $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
        $aimKey = $baseKey.OpenSubKey("SOFTWARE\AIM-tk", $false)
        if ($null -ne $aimKey) {
            foreach ($vn in @($aimKey.GetValueNames())) {
                if ($vn -match '^([A-Za-z])_WantedDrive$') { [void]$used.Add($Matches[1].ToUpperInvariant()) }
                elseif ($vn -eq 'WantedDrive') {
                    $code = 0
                    if ([int]::TryParse([string]$aimKey.GetValue($vn, ''), [ref]$code) -and $code -ge 65 -and $code -le 90) {
                        [void]$used.Add(([char]$code).ToString().ToUpperInvariant())
                    }
                }
            }
            $aimKey.Close()
        }
        $baseKey.Close()
    }
    catch {}

    $buf = New-Object char[] 512
    foreach ($ltr in @('Q','P','O','N','M','Z','Y','X','W','V','U','T','S','R')) {
        if ($used.Contains($ltr)) { continue }
        if ([CrbAtwDosDevice]::QueryDosDeviceW("${ltr}:", $buf, [uint32]$buf.Length) -eq 0) {
            return $ltr
        }
    }
    throw "No free drive letter found in Q..M, Z..R."
}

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
$substDrive = $null
$substMapped = $false

try {
    foreach ($req in @($syncScript, $newScript, $removeScript, $protectScript)) {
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
        Invoke-GitStrict @("-C", $seedClone, "config", "user.name", "Test") | Out-Null
        Invoke-GitStrict @("-C", $seedClone, "config", "user.email", "test@example.com") | Out-Null
        Invoke-GitStrict @("-C", $seedClone, "config", "commit.gpgsign", "false") | Out-Null
        Invoke-GitStrict @("-C", $seedClone, "checkout", "-b", "dev") | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $seedClone "base.txt"), "v1`n", $utf8NoBom)
        Invoke-GitStrict @("-C", $seedClone, "add", "base.txt") | Out-Null
        Invoke-GitStrict @("-C", $seedClone, "commit", "-m", "init dev") | Out-Null
        Invoke-GitStrict @("-C", $seedClone, "push", "-u", "origin", "dev") | Out-Null

        $wtPath = Join-Path $wsRoot "wt-sync"
        & $newScript -Repo $originBare -Project "wt-sync" -ProjectPath $wtPath -CentralRoot $centralRoot -NoRamDisk | Out-Null
        Invoke-GitStrict @("-C", $wtPath, "config", "user.name", "Test") | Out-Null
        Invoke-GitStrict @("-C", $wtPath, "config", "user.email", "test@example.com") | Out-Null
        Invoke-GitStrict @("-C", $wtPath, "config", "commit.gpgsign", "false") | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $wtPath "feature.txt"), "feat`n", $utf8NoBom)
        Invoke-GitStrict @("-C", $wtPath, "add", "feature.txt") | Out-Null
        Invoke-GitStrict @("-C", $wtPath, "commit", "-m", "feat commit") | Out-Null

        # Advance origin/dev on a non-conflicting file
        [System.IO.File]::WriteAllText((Join-Path $seedClone "upstream.txt"), "upstream`n", $utf8NoBom)
        Invoke-GitStrict @("-C", $seedClone, "add", "upstream.txt") | Out-Null
        Invoke-GitStrict @("-C", $seedClone, "commit", "-m", "upstream commit") | Out-Null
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
        Invoke-GitStrict @("-C", $wtPath, "commit", "-m", "feature edits base") | Out-Null

        [System.IO.File]::WriteAllText((Join-Path $seedClone "base.txt"), "upstream-change`n", $utf8NoBom)
        Invoke-GitStrict @("-C", $seedClone, "add", "base.txt") | Out-Null
        Invoke-GitStrict @("-C", $seedClone, "commit", "-m", "upstream edits base") | Out-Null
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
        Invoke-GitStrict @("-C", $seedClone, "config", "user.name", "Test") | Out-Null
        Invoke-GitStrict @("-C", $seedClone, "config", "user.email", "test@example.com") | Out-Null
        Invoke-GitStrict @("-C", $seedClone, "config", "commit.gpgsign", "false") | Out-Null
        Invoke-GitStrict @("-C", $seedClone, "checkout", "-b", "main") | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $seedClone "README.md"), "main`n", $utf8NoBom)
        Invoke-GitStrict @("-C", $seedClone, "add", "README.md") | Out-Null
        Invoke-GitStrict @("-C", $seedClone, "commit", "-m", "init main") | Out-Null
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
        Invoke-GitStrict @("-C", $wt1, "config", "user.name", "Test") | Out-Null
        Invoke-GitStrict @("-C", $wt1, "config", "user.email", "test@example.com") | Out-Null
        Invoke-GitStrict @("-C", $wt1, "config", "commit.gpgsign", "false") | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $wt1 "kept.txt"), "keep`n", $utf8NoBom)
        Invoke-GitStrict @("-C", $wt1, "add", "kept.txt") | Out-Null
        Invoke-GitStrict @("-C", $wt1, "commit", "-m", "kept commit") | Out-Null
        & $removeScript -WorktreePath $wt1 -KeepBranch | Out-Null
        Assert-True (-not [System.IO.Directory]::Exists($wt1)) "Worktree directory should be removed"

        # Without -UseExistingBranch must refuse existing branch
        Assert-Throws { & $newScript -Repo $originBare -Project "wt-one" -ProjectPath $wt1 -CentralRoot $centralRoot -NoRamDisk } "already exists.*-UseExistingBranch" "Existing branch without -UseExistingBranch must fail"
        & $newScript -Repo $originBare -Project "wt-one" -ProjectPath $wt1 -CentralRoot $centralRoot -UseExistingBranch -NoRamDisk | Out-Null
        Assert-True ([System.IO.File]::Exists((Join-Path $wt1 "kept.txt"))) "-UseExistingBranch must preserve kept.txt commit"

        # Test -Ephemeral -CopyEnv with isolated subst RAMDisk
        $ramBacking = Join-Path $nRoot "ramBacking"
        $isoAppData = Join-Path $nRoot "appData"
        [System.IO.Directory]::CreateDirectory($ramBacking) | Out-Null
        $crbDataDir = Join-Path $isoAppData "sidecar_data\cached-ram-build\manager\data"
        [System.IO.Directory]::CreateDirectory($crbDataDir) | Out-Null

        for ($attempt = 0; $attempt -lt 8; $attempt++) {
            $cand = Get-FreeTestDriveLetter
            $null = & subst "${cand}:" $ramBacking 2>$null
            if ($LASTEXITCODE -eq 0) {
                $script:substDrive = $cand
                $script:substMapped = $true
                break
            }
        }
        if (-not $script:substMapped) { throw "subst failed for ephemeral test" }

        $cfgObj = [ordered]@{
            schemaVersion = 1
            state         = "active"
            ownershipMode = "managed"
            pendingJob    = $null
            volume        = [ordered]@{ driveLetter = $script:substDrive }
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
        Assert-True ([System.IO.File]::Exists((Join-Path $wtEph ".env.local"))) "-Ephemeral -CopyEnv must copy .env.local into ephemeral worktree"

        & $removeScript -WorktreePath $wtEph | Out-Null
        & $removeScript -WorktreePath $wt2 | Out-Null
        & $removeScript -WorktreePath $wt1 | Out-Null
    }

    Assert-Test "3. Set-GitHubRepoProtection.ps1: non-GitHub rejection, mocked-gh -CheckOnly, -WhatIf & UTF-8 no-BOM Apply" {
        $pRoot = Join-Path $testRoot "protect_suite"
        $localBare = Join-Path $pRoot "local.git"
        $mockBin = Join-Path $pRoot "mockbin"
        $stateJson = Join-Path $pRoot "gh_state.json"
        $bodiesDir = Join-Path $pRoot "bodies"
        [System.IO.Directory]::CreateDirectory($mockBin) | Out-Null
        [System.IO.Directory]::CreateDirectory($bodiesDir) | Out-Null

        Invoke-GitStrict @("init", "--bare", $localBare) | Out-Null
        Assert-Throws { & $protectScript -Repo $localBare -CentralRoot $pRoot -CheckOnly } "does not resolve to a GitHub" "Non-GitHub repo must fail fast"

        $py = Resolve-AnyPython
        $mockPy = Join-Path $mockBin "mock_gh.py"
        $mockCmd = Join-Path $mockBin "gh.cmd"

        $mockPyCode = @'
import json, os, sys

state_path = os.environ["CRB_MOCK_GH_STATE"]
bodies_dir = os.environ["CRB_MOCK_GH_BODIES"]
with open(state_path, "r", encoding="utf-8") as fh:
    state = json.load(fh)

args = sys.argv[1:]
if not args or args[0] != "api":
    sys.stderr.write(f"Unsupported gh args: {args}\n")
    sys.exit(2)

method = "GET"
input_path = None
endpoint = None
i = 1
while i < len(args):
    a = args[i]
    if a == "-X" and i + 1 < len(args):
        method = args[i + 1].upper()
        i += 2
    elif a == "--input" and i + 1 < len(args):
        input_path = args[i + 1]
        i += 2
    elif not a.startswith("-"):
        endpoint = a
        i += 1
    else:
        i += 1

state["calls"].append({"method": method, "endpoint": endpoint})

if input_path:
    with open(input_path, "rb") as bf:
        raw_bytes = bf.read()
    idx = len(state["bodies"])
    out_file = os.path.join(bodies_dir, f"body_{idx}.json")
    with open(out_file, "wb") as of:
        of.write(raw_bytes)
    state["bodies"].append(out_file)
    payload = json.loads(raw_bytes.decode("utf-8"))
else:
    payload = None

if method == "GET" and endpoint == "repos/Adam5Wu/mock-repo":
    with open(state_path, "w", encoding="utf-8") as fh:
        json.dump(state, fh)
    print(json.dumps(state["repo"]))
    sys.exit(0)

if method == "GET" and endpoint in ("repos/Adam5Wu/mock-repo/branches/main", "repos/Adam5Wu/mock-repo/branches/dev"):
    with open(state_path, "w", encoding="utf-8") as fh:
        json.dump(state, fh)
    print(json.dumps({"name": endpoint.rsplit("/", 1)[-1]}))
    sys.exit(0)

if method == "GET" and endpoint == "repos/Adam5Wu/mock-repo/rulesets":
    with open(state_path, "w", encoding="utf-8") as fh:
        json.dump(state, fh)
    print(json.dumps(state["rulesets"]))
    sys.exit(0)

if method == "GET" and endpoint == "repos/Adam5Wu/mock-repo/rules/branches/dev":
    with open(state_path, "w", encoding="utf-8") as fh:
        json.dump(state, fh)
    print("[]")
    sys.exit(0)

if method == "PATCH" and endpoint == "repos/Adam5Wu/mock-repo":
    state["repo"].update(payload)
    with open(state_path, "w", encoding="utf-8") as fh:
        json.dump(state, fh)
    print(json.dumps(state["repo"]))
    sys.exit(0)

if method == "POST" and endpoint == "repos/Adam5Wu/mock-repo/rulesets":
    rs = dict(payload)
    rs["id"] = 42
    state["rulesets"].append({"id": 42, "name": rs["name"]})
    state["ruleset_detail"] = rs
    with open(state_path, "w", encoding="utf-8") as fh:
        json.dump(state, fh)
    print(json.dumps(rs))
    sys.exit(0)

if method == "GET" and endpoint == "repos/Adam5Wu/mock-repo/rulesets/42":
    with open(state_path, "w", encoding="utf-8") as fh:
        json.dump(state, fh)
    print(json.dumps(state["ruleset_detail"]))
    sys.exit(0)

sys.stderr.write(f"Unhandled mock endpoint: {method} {endpoint}\n")
sys.exit(1)
'@
        [System.IO.File]::WriteAllText($mockPy, $mockPyCode, $utf8NoBom)
        [System.IO.File]::WriteAllText($mockCmd, "@echo off`r`n`"$py`" -B `"$mockPy`" %*`r`n", $utf8NoBom)

        $initState = [ordered]@{
            repo = [ordered]@{
                default_branch              = "main"
                allow_squash_merge          = $false
                allow_merge_commit          = $true
                allow_rebase_merge          = $true
                squash_merge_commit_title   = "COMMIT_OR_PR_TITLE"
                squash_merge_commit_message = "COMMIT_MESSAGES"
            }
            rulesets       = @()
            ruleset_detail = $null
            calls          = @()
            bodies         = @()
        }
        [System.IO.File]::WriteAllText($stateJson, ($initState | ConvertTo-Json -Depth 8), $utf8NoBom)

        $psExe = Join-Path $PSHOME "powershell.exe"
        $childScript = @"
`$ErrorActionPreference = 'Stop'
`$env:PATH = '$mockBin;' + `$env:PATH
`$env:CRB_MOCK_GH_STATE = '$stateJson'
`$env:CRB_MOCK_GH_BODIES = '$bodiesDir'

# 1. -CheckOnly on non-compliant repo must exit 1 with zero writes
`$ErrorActionPreference = 'Continue'
& '$psExe' -NoProfile -ExecutionPolicy Bypass -File '$protectScript' -Repo 'Adam5Wu/mock-repo' -CentralRoot '$pRoot' -CheckOnly | Out-Null
if (`$LASTEXITCODE -ne 1) { throw "Expected -CheckOnly exit 1 on non-compliant repo, got `$LASTEXITCODE" }
`$ErrorActionPreference = 'Stop'

# 2. -WhatIf on non-compliant repo reports Compliant=false with zero writes
`$whatRes = & '$protectScript' -Repo 'Adam5Wu/mock-repo' -CentralRoot '$pRoot' -WhatIf
if (`$whatRes.Compliant -ne `$false -or `$whatRes.Mode -ne 'WhatIf') { throw 'Unexpected -WhatIf result' }

`$stMid = Get-Content -LiteralPath '$stateJson' -Raw | ConvertFrom-Json
if (@(`$stMid.calls | Where-Object { `$_.method -in @('PATCH','POST','PUT') }).Count -ne 0) {
    throw 'CheckOnly/WhatIf must perform zero writes!'
}

# 3. Apply protection settings & ruleset
`$applyRes = & '$protectScript' -Repo 'Adam5Wu/mock-repo' -CentralRoot '$pRoot' -Confirm:`$false
if (`$applyRes.Mode -ne 'Apply') { throw 'Expected Mode=Apply' }

# 4. -CheckOnly after Apply must succeed (exit 0)
`$ErrorActionPreference = 'Continue'
& '$psExe' -NoProfile -ExecutionPolicy Bypass -File '$protectScript' -Repo 'Adam5Wu/mock-repo' -CentralRoot '$pRoot' -CheckOnly | Out-Null
if (`$LASTEXITCODE -ne 0) { throw "Expected -CheckOnly exit 0 after Apply, got `$LASTEXITCODE" }
Write-Output 'PROTECT_MOCK_OK'
"@
        $encodedChild = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($childScript))
        $prevEap = $ErrorActionPreference
        try {
            $ErrorActionPreference = "Continue"
            $pOut = (& $psExe -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encodedChild 2>&1 | Out-String)
            $ec = $LASTEXITCODE
        }
        finally {
            $ErrorActionPreference = $prevEap
        }
        Assert-Equal $ec 0 "Set-GitHubRepoProtection child failed: $pOut"
        Assert-True ($pOut -match 'PROTECT_MOCK_OK') "Expected PROTECT_MOCK_OK: $pOut"

        $finalState = [System.IO.File]::ReadAllText($stateJson, $utf8NoBom) | ConvertFrom-Json
        Assert-Equal @($finalState.bodies).Count 2 "Expected 2 JSON request bodies (PATCH repo + POST ruleset)"
        foreach ($bf in @($finalState.bodies)) {
            $bytes = [System.IO.File]::ReadAllBytes($bf)
            Assert-True (-not ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)) "gh --input body '$bf' must NOT have UTF-8 BOM"
        }
        $rulesetJson = ([System.IO.File]::ReadAllText($finalState.bodies[1], $utf8NoBom)) | ConvertFrom-Json
        Assert-Equal $rulesetJson.name "Protected Default Branch" "Ruleset name mismatch"
        Assert-True (@($rulesetJson.rules | ForEach-Object { $_.type }) -contains "required_signatures") "Missing required_signatures rule"
    }
}
finally {
    if ($substMapped) {
        & subst "${substDrive}:" /d | Out-Null
    }
    if ($null -eq $savedAppData) {
        Remove-Item Env:\ANTIGRAVITY_APP_DATA_DIR -ErrorAction SilentlyContinue
    }
    else {
        $env:ANTIGRAVITY_APP_DATA_DIR = $savedAppData
    }
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ""
Write-Host ("AgentTooling Workflow Summary: {0} passed, {1} failed." -f $passed, $failed) -ForegroundColor Cyan
if ($failed -gt 0) {
    exit 1
}
exit 0
