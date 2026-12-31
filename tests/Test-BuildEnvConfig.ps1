#Requires -Version 5.1
<#
.SYNOPSIS
    Tests _BuildEnvCommon.ps1 ccache resolution priority, binary Mi units, PLATFORMIO_EXTRA_SCRIPTS,
    pio_build_cache.py SCons adapter, Get-PioDepsFingerprint resilience, lightweight skip detection,
    Hyper-V VM Dynamic Memory warm-up policy guards, and Manage-BuildRamDisk -Status/-PassThru.
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$toolsDir = Join-Path $repoRoot "tools"
$buildEnvScript = Join-Path $toolsDir "_BuildEnvCommon.ps1"
$pioAdapterScript = Join-Path $toolsDir "pio_build_cache.py"

. (Join-Path $PSScriptRoot "lib\TestConcurrency.ps1")
. (Join-Path $PSScriptRoot "lib\TestRunspace.ps1")
. (Join-Path $PSScriptRoot "lib\TestAssertions.ps1")
. (Join-Path $PSScriptRoot "lib\TestResolvers.ps1")
Initialize-CrbTestCounters

$savedAppData = $env:ANTIGRAVITY_APP_DATA_DIR
$savedCrbData = $env:CACHED_RAM_BUILD_DATA_DIR
$savedExecData = $env:ANTIGRAVITY_EXECUTABLE_DATA_DIR
$savedExtraScripts = $env:PLATFORMIO_EXTRA_SCRIPTS
$savedPyNoBytecode = $env:PYTHONDONTWRITEBYTECODE

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_bew_cfg_" + [Guid]::NewGuid().ToString("N"))
$appData = Join-Path $testRoot "appData"
$ramBacking = Join-Path $testRoot "ramBacking"
$projRoot = Join-Path $testRoot "Sample Pio Project"
[System.IO.Directory]::CreateDirectory($appData) | Out-Null
[System.IO.Directory]::CreateDirectory($ramBacking) | Out-Null
[System.IO.Directory]::CreateDirectory($projRoot) | Out-Null

$ramDrive = $null
$substMapped = $false
$spawnedBewProcs = New-Object System.Collections.Generic.List[System.Diagnostics.Process]

try {
    $ramDrive = New-TestSubstDrive -BackingPath $ramBacking
    $substMapped = $true

    $env:ANTIGRAVITY_APP_DATA_DIR = $appData
    Remove-Item Env:\CACHED_RAM_BUILD_DATA_DIR -ErrorAction SilentlyContinue
    Remove-Item Env:\ANTIGRAVITY_EXECUTABLE_DATA_DIR -ErrorAction SilentlyContinue
    Remove-Item Env:\PLATFORMIO_EXTRA_SCRIPTS -ErrorAction SilentlyContinue

    . $buildEnvScript

    function Reset-BewCaseState {
        $dataDirLocal = Get-CrbDataDir
        $cfgLocal = Join-Path $dataDirLocal "config.json"
        $projJsonLocal = Get-CrbProjectsPath
        foreach ($p in @($cfgLocal, $projJsonLocal)) {
            if ([System.IO.File]::Exists($p)) {
                [System.IO.File]::Delete($p)
            }
        }
        if ([System.IO.Directory]::Exists($projRoot)) {
            $di = New-Object System.IO.DirectoryInfo($projRoot)
            foreach ($sub in $di.GetDirectories()) {
                if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    [System.IO.Directory]::Delete($sub.FullName, $false)
                }
            }
            foreach ($subName in @("platformio.ini")) {
                $sp = Join-Path $projRoot $subName
                if ([System.IO.File]::Exists($sp)) {
                    [System.IO.File]::Delete($sp)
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

    Assert-Test "1. ccache resolution priority & binary Mi units in Sync-CcacheConfig / Prepare-ProjectBuildEnv" {
        $isoRoot = Join-Path $testRoot ("ccache_iso_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
        $adOnlyDir = Join-Path $testRoot ("steady_ad_rx_probe_" + [Guid]::NewGuid().ToString("N").Substring(0, 8))
        try {
            $fakeHome = Join-Path $isoRoot "home"
            $fakeData = Join-Path $isoRoot "data"
            $fakePathDir = Join-Path $isoRoot "pathbin"
            $explicitExe = Join-Path $isoRoot "explicit\ccache.exe"
            $scoopExe = Join-Path $fakeHome "scoop\apps\ccache\current\ccache.exe"
            $portableExe = Join-Path $fakeData "bin\ccache.exe"
            $pathExe = Join-Path $fakePathDir "ccache.exe"

            foreach ($f in @($explicitExe, $scoopExe, $portableExe, $pathExe)) {
                [System.IO.Directory]::CreateDirectory((Split-Path -Parent $f)) | Out-Null
                [System.IO.File]::WriteAllText($f, "stub")
            }

            $childCmd = @"
`$ErrorActionPreference = 'Stop'
if (`$HOME -ne '$fakeHome') { throw "Expected runspace HOME='$fakeHome', got '`$HOME'" }
. '$buildEnvScript'
`$r1 = Get-CrbCcachePath -ConfiguredPath '$explicitExe'
if (`$r1 -ne '$explicitExe') { throw "Priority 1 failed: `$r1" }
`$r2 = Get-CrbCcachePath
if (`$r2 -ne '$scoopExe') { throw "Priority 2 failed: `$r2" }
Remove-Item -LiteralPath '$scoopExe' -Force
`$r3 = Get-CrbCcachePath
if (`$r3 -ne '$portableExe') { throw "Priority 3 failed: `$r3" }
Remove-Item -LiteralPath '$portableExe' -Force
`$r4 = Get-CrbCcachePath
if (`$r4 -ne '$pathExe') { throw "Priority 4 failed: `$r4" }
Write-Output 'PRIORITY_OK'
"@
            $pRes = Invoke-InProcessPowerShell -ScriptText $childCmd -EnvOverrides @{
                USERPROFILE               = $fakeHome
                CACHED_RAM_BUILD_DATA_DIR = $fakeData
                PATH                      = "$fakePathDir;$($env:SystemRoot)\System32"
            }
            Assert-Equal $pRes.ExitCode 0 "ccache priority child failed: $($pRes.Output)"
            Assert-True ($pRes.Output -match 'PRIORITY_OK') "Expected PRIORITY_OK"

            $ramRoot = "${ramDrive}:\"
            $ccacheDir = Join-Path $ramRoot "cache\ccache"
            [System.IO.Directory]::CreateDirectory($ccacheDir) | Out-Null
            $confPath = Join-Path $ccacheDir "ccache.conf"
            [System.IO.File]::WriteAllText($confPath, "compression = true`nmax_size = 512M`nsloppiness = pch_defines`n")
            Sync-CcacheConfig -RamDiskRoot $ramRoot -CcacheMaxSizeMB 1536 | Out-Null
            $confText = [System.IO.File]::ReadAllText($confPath)
            Assert-True ($confText -match '(?m)^compression = true$') "ccache.conf lost compression line"
            Assert-True ($confText -match '(?m)^max_size = 1536Mi$') "ccache.conf missing max_size = 1536Mi: $confText"
            Assert-True ($confText -match '(?m)^sloppiness = pch_defines$') "ccache.conf lost sloppiness line"

            $confItem = Get-Item -LiteralPath $confPath
            $confItem.IsReadOnly = $true
            try {
                $syncSame = Sync-CcacheConfig -RamDiskRoot $ramRoot -CcacheMaxSizeMB 1536
                Assert-Equal $syncSame $confPath "Matching read-only ccache.conf should return confPath cleanly"
                $warnMsgs = @()
                $syncDiff = Sync-CcacheConfig -RamDiskRoot $ramRoot -CcacheMaxSizeMB 2048 -WarningVariable warnMsgs 3>$null
                Assert-Equal $syncDiff $confPath "Unwritable mismatched ccache.conf must degrade non-fatally"
                Assert-True (@($warnMsgs).Count -ge 1) "Expected non-fatal warning when updating read-only ccache.conf"
            }
            finally {
                $confItem.IsReadOnly = $false
            }

            [System.IO.Directory]::CreateDirectory($adOnlyDir) | Out-Null
            $curSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
            try {
                $adAcl = New-Object System.Security.AccessControl.DirectorySecurity
                $coSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-3-0')
                $coInh = ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)
                $adAcl.SetAccessRuleProtection($true, $false)
                $adAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($curSid, ([System.Security.AccessControl.FileSystemRights]::ReadAndExecute -bor [System.Security.AccessControl.FileSystemRights]::CreateDirectories), [System.Security.AccessControl.AccessControlType]::Allow)))
                $adAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($coSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $coInh, [System.Security.AccessControl.PropagationFlags]::InheritOnly, [System.Security.AccessControl.AccessControlType]::Allow)))
                [System.IO.Directory]::SetAccessControl($adOnlyDir, $adAcl)
                $fileWriteDenied = $false
                try {
                    [System.IO.File]::WriteAllBytes((Join-Path $adOnlyDir "should_fail.tmp"), [byte[]]@())
                }
                catch {
                    $fileWriteDenied = $true
                }
                Assert-True $fileWriteDenied "Expected file write to be denied under (RX,AD) without CreateFiles"
                Assert-Equal (Test-RamDiskAvailable -RamDiskRoot $adOnlyDir -CheckWritable $true) $true "Test-RamDiskAvailable must probe via directory creation under (RX,AD) steady-state ACL"
            }
            finally {
                try {
                    $restoreAcl = New-Object System.Security.AccessControl.DirectorySecurity
                    $restoreInh = ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)
                    $restoreAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($curSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $restoreInh, [System.Security.AccessControl.PropagationFlags]::None, [System.Security.AccessControl.AccessControlType]::Allow)))
                    [System.IO.Directory]::SetAccessControl($adOnlyDir, $restoreAcl)
                }
                catch {}
                Remove-Item -LiteralPath $adOnlyDir -Recurse -Force -ErrorAction SilentlyContinue
            }

            $dataDir = Get-CrbDataDir
            [System.IO.Directory]::CreateDirectory($dataDir) | Out-Null
            $cfgPath = Join-Path $dataDir "config.json"
            $pioIni = Join-Path $projRoot "platformio.ini"
            [System.IO.File]::WriteAllText($pioIni, "[env:esp01]`nboard = esp01_1m`n")

            $cfgObj = [ordered]@{
                schemaVersion = 1
                state         = "active"
                ownershipMode = "managed"
                pendingJob    = $null
                volume        = [ordered]@{ driveLetter = $ramDrive }
                build         = [ordered]@{
                    rootSubfolder        = ""
                    ccacheEnabled        = $true
                    ccacheMaxSizeMB      = 1536
                    ccachePath           = $explicitExe
                    vmWarmupEnabled      = $false
                }
            }
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText($cfgPath, (($cfgObj | ConvertTo-Json -Depth 6) + "`n"), $utf8NoBom)

            $userKey = Get-SanitizedCrbUserKey
            $expectedUserTemp = "${ramDrive}:\temp\${userKey}"
            $prep = Initialize-ProjectBuildEnv -ProjectPath $projRoot
            Assert-Equal $prep.EnvOverrides["CCACHE_MAXSIZE"] "1536Mi" "CCACHE_MAXSIZE unit mismatch"
            $ramBuildGuide = Join-Path (Get-ProjectRamBuildRoot -ProjectKey $prep.Context.ProjectKey -RamDiskRoot $ramRoot) "Manual-Build-Guide.md"
            Assert-True ([System.IO.File]::Exists($ramBuildGuide)) "Initialize-ProjectBuildEnv must eagerly write Manual-Build-Guide.md inside RamBuildRoot"
            Assert-True (-not [System.IO.File]::Exists((Join-Path $projRoot "!! Manual Build Readme !!.md"))) "ProjectRoot must never receive legacy !! Manual Build Readme !!.md"
            Assert-True (-not [System.IO.File]::Exists((Join-Path $projRoot "Manual-Build-Guide.md"))) "ProjectRoot must never receive Manual-Build-Guide.md"
            Assert-Equal $prep.EnvOverrides["CRB_CCACHE_EXE"] $explicitExe "CRB_CCACHE_EXE mismatch"
            Assert-True (-not $prep.EnvOverrides.Contains("WIN11DEV_CCACHE_EXE")) "WIN11DEV_CCACHE_EXE must be removed"
            Assert-Equal $prep.EnvOverrides["CMAKE_C_COMPILER_LAUNCHER"] $explicitExe "CMAKE_C_COMPILER_LAUNCHER mismatch"
            Assert-Equal $prep.EnvOverrides["CMAKE_CXX_COMPILER_LAUNCHER"] $explicitExe "CMAKE_CXX_COMPILER_LAUNCHER mismatch"
            Assert-Equal $prep.EnvOverrides["IDF_CCACHE_ENABLE"] "1" "IDF_CCACHE_ENABLE mismatch"
            Assert-Equal $prep.EnvOverrides["TEMP"] $expectedUserTemp "TEMP mismatch"
            Assert-Equal $prep.EnvOverrides["TMP"] $expectedUserTemp "TMP mismatch"
            Assert-Equal $prep.EnvOverrides["CCACHE_TEMPDIR"] "$expectedUserTemp\ccache" "CCACHE_TEMPDIR mismatch"
            Assert-True ($prep.EnvOverrides["PLATFORMIO_EXTRA_SCRIPTS"] -match 'pre:.*pio_build_cache\.py$') "Missing PLATFORMIO_EXTRA_SCRIPTS"

            Assert-Equal (Get-Command Prepare-ProjectBuildEnv -CommandType Alias).ResolvedCommand.Name "Initialize-ProjectBuildEnv" "Prepare-ProjectBuildEnv alias missing"
            Assert-Equal (Get-Command Apply-CrbEnvOverrides -CommandType Alias).ResolvedCommand.Name "Set-CrbEnvOverrides" "Apply-CrbEnvOverrides alias missing"
            Assert-Equal (Get-Command Acquire-RamBuildLock -CommandType Alias).ResolvedCommand.Name "Lock-RamBuildState" "Acquire-RamBuildLock alias missing"
            Assert-Equal (Get-Command Release-RamBuildLock -CommandType Alias).ResolvedCommand.Name "Unlock-RamBuildState" "Release-RamBuildLock alias missing"
            Assert-Equal (Get-Command Upsert-CrbProjectEntry -CommandType Alias).ResolvedCommand.Name "Set-CrbProjectEntry" "Upsert-CrbProjectEntry alias missing"
            Assert-Equal (Get-Command Ensure-ProjectBuildJunctions -CommandType Alias).ResolvedCommand.Name "Initialize-ProjectBuildJunctions" "Ensure-ProjectBuildJunctions alias missing"
            Assert-Equal (Get-Command Normalize-RamDiskRoot -CommandType Alias).ResolvedCommand.Name "Resolve-RamDiskRoot" "Normalize-RamDiskRoot alias missing"

            $prepNoCache = Prepare-ProjectBuildEnv -ProjectPath $projRoot -NoCache
            Assert-Equal $prepNoCache.EnvOverrides["CCACHE_DISABLE"] "1" "-NoCache must set CCACHE_DISABLE=1"
            Assert-True (-not $prepNoCache.EnvOverrides.Contains("PLATFORMIO_EXTRA_SCRIPTS")) "-NoCache must not inject PLATFORMIO_EXTRA_SCRIPTS"
        }
        finally {
            Remove-DirectoryTreeSafe -Path $isoRoot
            Reset-BewCaseState
        }
    }

    Assert-Test "2. PLATFORMIO_EXTRA_SCRIPTS newline merging & deduplication" {
        $pre = "pre:C:\Plugin\tools\pio_build_cache.py"
        Assert-Equal (Get-MergedPlatformIoExtraScripts -ExistingValue "" -PreScriptEntry $pre) $pre "Empty merge"
        $merged = Get-MergedPlatformIoExtraScripts -ExistingValue "post:a.py, post:b.py" -PreScriptEntry $pre
        Assert-Equal $merged "post:a.py`npost:b.py`n$pre" "Comma-to-newline merge mismatch"
        $dedup = Get-MergedPlatformIoExtraScripts -ExistingValue ("post:a.py`nPRE:C:\Plugin\tools\pio_build_cache.py") -PreScriptEntry $pre
        $lines = @($dedup -split "`n")
        Assert-Equal $lines.Count 2 "Case-insensitive duplicate should not be added twice"
    }

    Assert-Test "3. pio_build_cache.py SCons adapter (prefixing, $ escaping, CCACHE_DISABLE, IsIntegrationDump, idempotency)" {
        $fakeDir = Join-Path $testRoot 'fake$ccache'
        $harnessPath = Join-Path $testRoot "test_pio_adapter.py"
        try {
            $py = Resolve-PythonToolCommand
            [System.IO.Directory]::CreateDirectory($fakeDir) | Out-Null
            $fakeCcache = Join-Path $fakeDir "ccache.exe"
            [System.IO.File]::WriteAllText($fakeCcache, "stub")

            $harness = @'
import os, sys, types

sys.dont_write_bytecode = True

class FakeEnv:
    def __init__(self, integration_dump=False, cccom="gcc -c $SOURCE"):
        self._dump = integration_dump
        self._vars = {
            "CC": "gcc",
            "CXX": "g++",
            "AS": "as",
            "CCCOM": cccom,
            "CXXCOM": "g++ -c $SOURCE",
            "ASPPCOM": "gcc -x assembler-with-cpp -c $SOURCE",
        }
    def IsIntegrationDump(self):
        return self._dump
    def get(self, k):
        return self._vars.get(k)
    def Replace(self, **kw):
        self._vars.update(kw)

def run_adapter(env_obj):
    scons_pkg = types.ModuleType("SCons")
    scons_script = types.ModuleType("SCons.Script")
    ns = {"__file__": sys.argv[1]}
    scons_script.Import = lambda name: ns.__setitem__(name, env_obj)
    ns["Import"] = scons_script.Import
    sys.modules["SCons"] = scons_pkg
    sys.modules["SCons.Script"] = scons_script
    with open(sys.argv[1], "r", encoding="utf-8") as f:
        exec(compile(f.read(), sys.argv[1], "exec"), ns)

ccache_exe = sys.argv[2]
expected_prefix = '"{}" '.format(ccache_exe.replace("$", "$$"))

# Case 1: Normal prefixing + $ escaping + CC/CXX/AS untouched
os.environ["CRB_CCACHE_EXE"] = ccache_exe
os.environ.pop("CCACHE_DISABLE", None)
e1 = FakeEnv(False)
run_adapter(e1)
for k in ("CCCOM", "CXXCOM", "ASPPCOM"):
    assert e1._vars[k].startswith(expected_prefix), f"{k} not prefixed: {e1._vars[k]}"
assert e1._vars["CC"] == "gcc" and e1._vars["CXX"] == "g++" and e1._vars["AS"] == "as"

# Case 2: Idempotency
run_adapter(e1)
assert e1._vars["CCCOM"].count("ccache.exe") == 1, f"Double prefixed: {e1._vars['CCCOM']}"

# Case 3: CCACHE_DISABLE=1
os.environ["CCACHE_DISABLE"] = "1"
e2 = FakeEnv(False)
run_adapter(e2)
assert e2._vars["CCCOM"] == "gcc -c $SOURCE"

# Case 4: IsIntegrationDump() -> True
os.environ.pop("CCACHE_DISABLE", None)
e3 = FakeEnv(True)
run_adapter(e3)
assert e3._vars["CCCOM"] == "gcc -c $SOURCE"

print("PY_ADAPTER_OK")
'@
            [System.IO.File]::WriteAllText($harnessPath, $harness)
            $prevEap = $ErrorActionPreference
            try {
                $ErrorActionPreference = "Continue"
                $pyOut = (& $py -B $harnessPath $pioAdapterScript $fakeCcache 2>&1 | Out-String)
                $ec = $LASTEXITCODE
            }
            finally {
                $ErrorActionPreference = $prevEap
            }
            Assert-Equal $ec 0 "Python pio_build_cache.py test failed: $pyOut"
            Assert-True ($pyOut -match 'PY_ADAPTER_OK') "Expected PY_ADAPTER_OK: $pyOut"
        }
        finally {
            Remove-DirectoryTreeSafe -Path $fakeDir
            Remove-Item -LiteralPath $harnessPath -Force -ErrorAction SilentlyContinue
            Reset-BewCaseState
        }
    }

    Assert-Test "9. Get-PioDepsFingerprint stderr noise resilience & corrupt JSON warning" {
        $fpProj = Join-Path $testRoot "fp_stderr_proj"
        $fpRamBuild = Join-Path $testRoot "fp_ram_build"
        $fpRamTemp = Join-Path $testRoot "fp_ram_temp"
        [System.IO.Directory]::CreateDirectory($fpProj) | Out-Null
        [System.IO.Directory]::CreateDirectory($fpRamBuild) | Out-Null
        [System.IO.Directory]::CreateDirectory($fpRamTemp) | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $fpProj "platformio.ini"), "[env:esp01]`nlib_deps = AlphaLib`n")

        $shimNoise = Join-Path $testRoot "pio_shim_noise"
        [System.IO.Directory]::CreateDirectory($shimNoise) | Out-Null
        $jsonOut = '[["platformio", []], ["env:esp01", [["board", "esp01_1m"], ["lib_deps", ["AlphaLib"]]]]]'
        $noiseCmd = Join-Path $shimNoise "pio.cmd"
        [System.IO.File]::WriteAllText($noiseCmd, "@echo off`r`necho Warning! Deprecated PlatformIO notice 1>&2`r`necho $jsonOut`r`nexit /b 0`r`n", [System.Text.Encoding]::ASCII)

        $savedPath = $env:PATH
        try {
            $env:PATH = "$shimNoise;$savedPath"
            $fpOk = Get-PioDepsFingerprint -ProjectRoot $fpProj -RamBuildRoot $fpRamBuild -RamTempDir $fpRamTemp
            Assert-True ($null -ne $fpOk) "Get-PioDepsFingerprint must succeed when pio emits stderr warnings alongside valid JSON"
            Assert-True ([bool]$fpOk.HasDeps) "HasDeps must be true"
            Assert-True ($fpOk.EnvNames -contains "esp01") "EnvNames must include esp01"

            $cacheP = Join-Path $fpRamBuild ".depshash-cache.json"
            Remove-Item -LiteralPath $cacheP -Force -ErrorAction SilentlyContinue
            [System.IO.File]::WriteAllText($noiseCmd, "@echo off`r`necho {not-json`r`nexit /b 0`r`n", [System.Text.Encoding]::ASCII)
            $warnings = @()
            $fpBad = Get-PioDepsFingerprint -ProjectRoot $fpProj -RamBuildRoot $fpRamBuild -RamTempDir $fpRamTemp -WarningVariable warnings 3>$null
            Assert-True ($null -eq $fpBad) "Corrupt pio JSON must return null"
            Assert-True (@($warnings).Count -ge 1) "Corrupt pio JSON must emit warning"
        }
        finally {
            $env:PATH = $savedPath
            Remove-DirectoryTreeSafe -Path $fpProj
            Remove-DirectoryTreeSafe -Path $fpRamBuild
            Remove-DirectoryTreeSafe -Path $fpRamTemp
            Remove-DirectoryTreeSafe -Path $shimNoise
            Reset-BewCaseState
        }
    }

    Assert-Test "5. Lightweight command auto-skip (incl. flash-only, ctest/cmake -V & pio_hub4com_rfc2217.py)" {
        $shouldSkip = @(
            @("pio", "--version"),
            @("cargo", "--help"),
            @("echo", "hi"),
            @("cmd", "/c", "echo hi"),
            @("cargo", "clean"),
            @("pio", "device", "list"),
            @("pio", "pkg", "list"),
            @("pio", "project", "config"),
            @("pio", "run", "-t", "clean"),
            @("pio", "run", "-t", "fullclean"),
            @("pio", "run", "-t", "erase"),
            @("pio", "run", "-t", "nobuild"),
            @("pio", "run", "-t", "nobuild", "-t", "upload"),
            @("pio", "run", "--disable-auto-clean", "-t", "upload"),
            @("pio", "run", "--disable-auto-clean", "-t", "uploadfs"),
            @("pio", "run", "--disable-auto-clean", "-t", "erase"),
            @("pio_hub4com_rfc2217.py", "--port", "rfc2217://127.0.0.1:3030"),
            @("C:\path\pio_hub4com_rfc2217.py", "flash_id"),
            @("python", "C:\tools\pio_hub4com_rfc2217.py", "flash_id"),
            @("python3.13", "--", "pio_hub4com_rfc2217.py"),
            @("uv", "run", "pio_hub4com_rfc2217.py", "flash_id"),
            @("uv", "run", "--script", "pio_hub4com_rfc2217.py"),
            @("ctest", "--version"),
            @("git", "-C", "repo", "--help")
        )
        foreach ($cmd in $shouldSkip) {
            Assert-True (Test-LightweightBuildCommand -CommandTokens $cmd) "Expected skip=true for: $($cmd -join ' ')"
        }

        $shouldNotSkip = @(
            @("pio", "run"),
            @("pio", "run", "-t", "upload"),
            @("pio", "run", "-t", "buildfs"),
            @("pio", "run", "--disable-auto-clean", "-t", "upload", "-t", "buildfs"),
            @("cargo", "build"),
            @("cmake", "--build", "build"),
            @("python", "-m", "pytest"),
            @("uv", "run", "-m", "esptool"),
            @("ctest", "-V"),
            @("cmake", "--build", "build", "-V")
        )
        foreach ($cmd in $shouldNotSkip) {
            Assert-True (-not (Test-LightweightBuildCommand -CommandTokens $cmd)) "Expected skip=false for: $($cmd -join ' ')"
        }

        $lightTests = @(
            @(),
            @("echo", "ok"),
            @("cmd", "/c", "echo ok"),
            @("cmd", "/c", "exit 0"),
            @("cmd", "/c", "ver"),
            @("pytest", "--version"),
            @("node", "--help"),
            @("python", "-h"),
            @("git", "-C", "repo", "--help")
        )
        foreach ($cmd in $lightTests) {
            Assert-True (Test-LightweightTestCommand -CommandTokens $cmd) "Expected test skip=true for: $($cmd -join ' ')"
        }

        $heavyTests = @(
            @("python", "-m", "pytest"),
            @("pytest", "-q"),
            @("ctest", "-V"),
            @("node", "--test", "tests/Test-SidecarUi.mjs"),
            @("pio", "test"),
            @("cargo", "test"),
            @("cmd", "/c", "pytest")
        )
        foreach ($cmd in $heavyTests) {
            Assert-True (-not (Test-LightweightTestCommand -CommandTokens $cmd)) "Expected test skip=false for: $($cmd -join ' ')"
        }
    }

    Assert-Test "6. Hyper-V VM Dynamic Memory warm-up policy guards" {
        $rOff = Invoke-VmMemoryWarmup -OverrideDynamicMemoryEnabled:$false -Quiet
        Assert-Equal $rOff.Triggered $false "DynamicMemoryDisabled Triggered"
        Assert-Equal $rOff.Reason "DynamicMemoryDisabled" "DynamicMemoryDisabled Reason"
        Assert-True ($null -ne $rOff.FinalFreeCommitMB -and $rOff.FinalFreeCommitMB -ge 0) "DynamicMemoryDisabled must populate FinalFreeCommitMB"

        $rHead = Invoke-VmMemoryWarmup -OverrideDynamicMemoryEnabled:$true -TargetMB 1 -Quiet
        Assert-Equal $rHead.Triggered $false "SufficientHeadroom Triggered"
        Assert-Equal $rHead.Reason "SufficientHeadroom" "SufficientHeadroom Reason"
        Assert-Equal $rHead.TargetMet $true "SufficientHeadroom TargetMet"

        $snap = Get-VmMemorySnapshot
        if ($snap.EffectiveFreeMB -lt 65536) {
            $rUnavail = Invoke-VmMemoryWarmup -OverrideDynamicMemoryEnabled:$true -TargetMB 65536 -OverrideMaxMemMB 0 -Quiet
            Assert-Equal $rUnavail.Triggered $true "MaxMemUnavailable Triggered"
            Assert-Equal $rUnavail.Reason "MaxMemUnavailable" "MaxMemUnavailable Reason"
            Assert-Equal $rUnavail.TargetMet $false "Invoke-VmMemoryWarmup must not throw on MaxMemUnavailable"

            $rCeil = Invoke-VmMemoryWarmup -OverrideDynamicMemoryEnabled:$true -TargetMB 65536 -OverrideMaxMemMB 1024 -Quiet
            Assert-Equal $rCeil.Triggered $true "AtVmCeiling Triggered"
            Assert-Equal $rCeil.Reason "AtVmCeiling" "AtVmCeiling Reason"

            $rBuildUnavail = Invoke-CrbBuildVmWarmup -MinMB 1 -TargetMB 65536 -OverrideDynamicMemoryEnabled:$true -OverrideMaxMemMB 0 -Quiet
            Assert-Equal $rBuildUnavail.Triggered $true "Invoke-CrbBuildVmWarmup Triggered"
            Assert-Equal $rBuildUnavail.Reason "MaxMemUnavailable" "Invoke-CrbBuildVmWarmup Reason"

            if ($snap.FreeCommitMB -lt 65536) {
                $threwFloor = $false
                try {
                    Invoke-CrbBuildVmWarmup -MinMB 65536 -TargetMB 65536 -OverrideDynamicMemoryEnabled:$true -OverrideMaxMemMB 0 -Quiet | Out-Null
                }
                catch {
                    $threwFloor = $_.Exception.Message -match 'Critically low VM free commit'
                }
                Assert-True $threwFloor "Invoke-CrbBuildVmWarmup -MinMB breach must throw"
            }
        }
    }

    Assert-Test "16. CrbConfig vmWarmupMinMB defaults, clamping & legacy vmWarmupTriggerMB migration" {
        try {
            $defCfg = Get-DefaultCrbConfig
            Assert-Equal $defCfg.build.vmWarmupMinMB 512 "Default vmWarmupMinMB must be 512"
            Assert-Equal $defCfg.build.vmWarmupTargetMB 2048 "Default vmWarmupTargetMB must be 2048"
            Assert-True (-not $defCfg.build.Contains('vmWarmupTriggerMB')) "Default config must not emit legacy vmWarmupTriggerMB"

            $normValid = ConvertTo-NormalizedCrbConfig -RawConfig ([ordered]@{
                schemaVersion = 1; state = 'active'; volume = [ordered]@{ driveLetter = $ramDrive }
                build = [ordered]@{ vmWarmupMinMB = 1024; vmWarmupTargetMB = 4096 }
            })
            Assert-Equal $normValid.build.vmWarmupMinMB 1024 "Valid vmWarmupMinMB must be preserved"
            Assert-Equal $normValid.build.vmWarmupTargetMB 4096 "Valid vmWarmupTargetMB must be preserved"

            $normClampTarget = ConvertTo-NormalizedCrbConfig -RawConfig ([ordered]@{
                schemaVersion = 1; state = 'active'; volume = [ordered]@{ driveLetter = $ramDrive }
                build = [ordered]@{ vmWarmupMinMB = 4096; vmWarmupTargetMB = 1024 }
            })
            Assert-Equal $normClampTarget.build.vmWarmupMinMB 1024 "vmWarmupMinMB must clamp <= vmWarmupTargetMB"

            $normFallback = ConvertTo-NormalizedCrbConfig -RawConfig ([ordered]@{
                schemaVersion = 1; state = 'active'; volume = [ordered]@{ driveLetter = $ramDrive }
                build = [ordered]@{ vmWarmupMinMB = 100; vmWarmupTargetMB = 1.5 }
            })
            Assert-Equal $normFallback.build.vmWarmupMinMB 512 "Out-of-range vmWarmupMinMB must fall back to 512"
            Assert-Equal $normFallback.build.vmWarmupTargetMB 2048 "Non-integer vmWarmupTargetMB must fall back to 2048"

            $normMig = ConvertTo-NormalizedCrbConfig -RawConfig ([ordered]@{
                schemaVersion = 1; state = 'active'; volume = [ordered]@{ driveLetter = $ramDrive }
                build = [ordered]@{ vmWarmupTriggerMB = 1024; vmWarmupTargetMB = 2048 }
            })
            Assert-Equal $normMig.build.vmWarmupMinMB 1024 "Legacy vmWarmupTriggerMB=1024 must migrate to vmWarmupMinMB=1024"
            Assert-True (-not $normMig.build.Contains('vmWarmupTriggerMB')) "Migrated config must omit legacy vmWarmupTriggerMB"

            $normMigFloor = ConvertTo-NormalizedCrbConfig -RawConfig ([ordered]@{
                schemaVersion = 1; state = 'active'; volume = [ordered]@{ driveLetter = $ramDrive }
                build = [ordered]@{ vmWarmupTriggerMB = 0; vmWarmupTargetMB = 2048 }
            })
            Assert-Equal $normMigFloor.build.vmWarmupMinMB 256 "Legacy vmWarmupTriggerMB=0 must clamp up to 256"

            $normMigCeil = ConvertTo-NormalizedCrbConfig -RawConfig ([ordered]@{
                schemaVersion = 1; state = 'active'; volume = [ordered]@{ driveLetter = $ramDrive }
                build = [ordered]@{ vmWarmupTriggerMB = 3072; vmWarmupTargetMB = 2048 }
            })
            Assert-Equal $normMigCeil.build.vmWarmupMinMB 2048 "Legacy vmWarmupTriggerMB > target must clamp <= vmWarmupTargetMB"

            $dataDir = Get-CrbDataDir
            [System.IO.Directory]::CreateDirectory($dataDir) | Out-Null
            $cfgPath = Join-Path $dataDir "config.json"
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            $legacyActive = [ordered]@{
                schemaVersion = 1; state = 'active'; ownershipMode = 'managed'; pendingJob = $null
                volume = [ordered]@{ driveLetter = $ramDrive }
                build = [ordered]@{ rootSubfolder = ''; vmWarmupTriggerMB = 768; vmWarmupTargetMB = 2048 }
            }
            [System.IO.File]::WriteAllText($cfgPath, (($legacyActive | ConvertTo-Json -Depth 6) + "`n"), $utf8NoBom)
            $resolvedCfg = Resolve-ActiveRamConfig
            Assert-Equal $resolvedCfg.VmWarmupMinMB 768 "Resolve-ActiveRamConfig must expose migrated VmWarmupMinMB=768"
            Assert-Equal $resolvedCfg.VmWarmupTargetMB 2048 "Resolve-ActiveRamConfig must expose VmWarmupTargetMB=2048"
        }
        finally {
            Reset-BewCaseState
        }
    }

    Assert-Test "15. Manage-BuildRamDisk.ps1 -Status reports TestsMB & active test locks (read-only)" {
        $manageScript = Join-Path $toolsDir "Manage-BuildRamDisk.ps1"
        $sleeper = $null
        try {
            $dataDir = Get-CrbDataDir
            [System.IO.Directory]::CreateDirectory($dataDir) | Out-Null
            $cfgPath = Join-Path $dataDir "config.json"
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            $actCfg = [ordered]@{ schemaVersion = 1; state = "active"; ownershipMode = "managed"; pendingJob = $null; volume = [ordered]@{ driveLetter = $ramDrive }; build = [ordered]@{ rootSubfolder = "" } }
            [System.IO.File]::WriteAllText($cfgPath, (($actCfg | ConvertTo-Json -Depth 6) + "`n"), $utf8NoBom)

            $locksDir = "${ramDrive}:\tests\.locks"
            $userKey = Get-SanitizedCrbUserKey
            $userTestsDir = "${ramDrive}:\tests\$userKey"
            $demoRunDir = Join-Path $userTestsDir "demo-status-run"
            $pinnedRunDir = Join-Path $userTestsDir "demo-pinned-run"
            [System.IO.Directory]::CreateDirectory($locksDir) | Out-Null
            [System.IO.Directory]::CreateDirectory($demoRunDir) | Out-Null
            [System.IO.Directory]::CreateDirectory($pinnedRunDir) | Out-Null
            [System.IO.File]::WriteAllBytes((Join-Path $demoRunDir "blob.bin"), (New-Object byte[] 204800))
            $demoWtDir = "${ramDrive}:\worktrees\StatusDemoRepo\wt-main"
            [System.IO.Directory]::CreateDirectory($demoWtDir) | Out-Null
            [System.IO.File]::WriteAllBytes((Join-Path $demoWtDir "src.bin"), (New-Object byte[] 204800))

            $sleeper = Start-Process -FilePath (Join-Path $env:SystemRoot "System32\ping.exe") -ArgumentList @("-n", "61", "127.0.0.1") -WindowStyle Hidden -PassThru
            $spawnedBewProcs.Add($sleeper)
            $livePid = $sleeper.Id
            $liveFt = $sleeper.StartTime.ToFileTimeUtc().ToString([System.Globalization.CultureInfo]::InvariantCulture)

            $liveLock = Join-Path $locksDir "$livePid-$liveFt-test-live0002.json"
            $deadLock = Join-Path $locksDir "999997-111111111111111111-test-dead0001.json"
            $sha = [System.Security.Cryptography.SHA256]::Create()
            try {
                $pinHash8 = ([BitConverter]::ToString($sha.ComputeHash($utf8NoBom.GetBytes("demo-pinned-run")))).Replace("-", "").Substring(0, 8).ToLowerInvariant()
                $stalePinHash8 = ([BitConverter]::ToString($sha.ComputeHash($utf8NoBom.GetBytes("missing-pinned-run")))).Replace("-", "").Substring(0, 8).ToLowerInvariant()
            }
            finally {
                $sha.Dispose()
            }
            $livePinLock = Join-Path $locksDir "pin-$userKey-$pinHash8.json"
            $stalePinLock = Join-Path $locksDir "pin-$userKey-$stalePinHash8.json"
            $buildDeadLocksDir = "${ramDrive}:\builds\StatusDemoRepo\wt-main\.build-locks"
            [System.IO.Directory]::CreateDirectory($buildDeadLocksDir) | Out-Null
            $buildDeadLock = Join-Path $buildDeadLocksDir "999998-123456789012345678.json"
            [System.IO.File]::WriteAllText($liveLock, "{`"pid`":$livePid,`"startFileTimeUtc`":`"$liveFt`",`"kind`":`"test`",`"runDir`":`"demo-status-run`"}")
            [System.IO.File]::WriteAllText($livePinLock, "{`"schemaVersion`":1,`"kind`":`"pin`",`"userKey`":`"$userKey`",`"runDir`":`"demo-pinned-run`",`"project`":`"PinnedDemo`",`"pinnedAt`":`"2026-12-31T00:00:00.000Z`"}", $utf8NoBom)
            [System.IO.File]::WriteAllText($stalePinLock, "{`"schemaVersion`":1,`"kind`":`"pin`",`"userKey`":`"$userKey`",`"runDir`":`"missing-pinned-run`",`"project`":`"StalePinned`",`"pinnedAt`":`"2026-12-31T00:00:00.000Z`"}", $utf8NoBom)
            [System.IO.File]::WriteAllText($deadLock, '{"pid":999997,"startFileTimeUtc":"111111111111111111","kind":"test","runDir":"old-dead"}')
            [System.IO.File]::WriteAllText($buildDeadLock, '{"pid":999998,"startFileTimeUtc":"123456789012345678","kind":"build"}')

            $noPass = & $manageScript
            Assert-True ($null -eq $noPass) "Manage-BuildRamDisk without -PassThru must not emit pipeline objects"

            $infoLines = New-Object System.Collections.Generic.List[string]
            $passObj = (& $manageScript -Status -PassThru 6>&1 | ForEach-Object {
                if ($_ -is [System.Management.Automation.InformationRecord]) {
                    $infoLines.Add([string]$_.MessageData)
                }
                else {
                    $_
                }
            } | Select-Object -First 1)
            $statusOut = ($infoLines -join "`n")
            Assert-True ($null -ne $passObj) "Manage-BuildRamDisk -Status -PassThru returned null"
            Assert-Equal $passObj.Mode "Status" "PassThru Mode mismatch"
            Assert-Equal $passObj.Available $true "PassThru Available mismatch"
            Assert-True ($null -ne $passObj.ProjectsSeen) "PassThru must include ProjectsSeen"
            Assert-True ($null -ne $passObj.OrphanCount) "PassThru must include OrphanCount"
            Assert-True ($null -ne $passObj.LiveLocks) "PassThru must include LiveLocks"
            Assert-True ($passObj.TestsMB -ge 0.2) "PassThru TestsMB mismatch: $($passObj.TestsMB)"
            Assert-True ($passObj.WorktreesMB -ge 0.2) "PassThru WorktreesMB mismatch: $($passObj.WorktreesMB)"
            Assert-Equal $passObj.TestLocks 2 "PassThru TestLocks must include running + live pinned (excluding stale own pin)"
            Assert-Equal $passObj.PinnedTestLocks 1 "PassThru PinnedTestLocks mismatch"
            Assert-True ($statusOut -match 'worktrees=0\.2 MB') "Console output missing expected worktrees=0.2 MB: $statusOut"
            Assert-True ($statusOut -match 'tests=0\.2 MB') "Console output missing expected tests=0.2 MB: $statusOut"
            Assert-True ($statusOut -match 'test locks: 2 \(1 pinned\)') "Console output missing expected test locks: 2 (1 pinned): $statusOut"
            Assert-True ([System.IO.File]::Exists($deadLock)) "Manage-BuildRamDisk -Status must be read-only and NOT prune dead test locks"
            Assert-True ([System.IO.File]::Exists($stalePinLock)) "Manage-BuildRamDisk -Status must be read-only and NOT prune stale pin locks"
            Assert-True ([System.IO.File]::Exists($buildDeadLock)) "Manage-BuildRamDisk -Status must be read-only and NOT prune dead build locks"
            Assert-True ([System.IO.Directory]::Exists($demoRunDir)) "Manage-BuildRamDisk -Status must not delete test run dirs"

            # Verify -Attach eagerly writes Manual-Build-Guide.md inside RamBuildRoot and never touches ProjectRoot
            [System.IO.File]::WriteAllText((Join-Path $projRoot "platformio.ini"), "[env:esp01]`nboard = esp01_1m`n")
            $attachRes = & $manageScript -Attach -ProjectPath $projRoot -PassThru
            Assert-True ($attachRes.AttachedCount -ge 1) "Manage-BuildRamDisk -Attach must create junction(s)"
            $ctxAttach = Get-ProjectRamContext -Path $projRoot
            $attachGuide = Join-Path (Get-ProjectRamBuildRoot -ProjectKey $ctxAttach.ProjectKey -RamDiskRoot "${ramDrive}:\") "Manual-Build-Guide.md"
            Assert-True ([System.IO.File]::Exists($attachGuide)) "Manage-BuildRamDisk -Attach must eagerly write Manual-Build-Guide.md"
            Assert-True (-not [System.IO.File]::Exists((Join-Path $projRoot "!! Manual Build Readme !!.md"))) "Manage-BuildRamDisk -Attach must never write !! Manual Build Readme !!.md"
            Assert-True (-not [System.IO.File]::Exists((Join-Path $projRoot "Manual-Build-Guide.md"))) "Manage-BuildRamDisk -Attach must never write Manual-Build-Guide.md in ProjectRoot"
        }
        finally {
            if ($null -ne $sleeper -and (-not $sleeper.HasExited)) {
                try { $sleeper.Kill(); $sleeper.WaitForExit(3000) | Out-Null } catch {}
            }
            Reset-BewCaseState
        }
    }

    Invoke-RegisteredCrbTests -Salt 'BuildEnvConfig'
}
finally {
    foreach ($p in $spawnedBewProcs) {
        try { if (-not $p.HasExited) { $p.Kill(); $p.WaitForExit(2000) | Out-Null } } catch {}
    }
    if ($substMapped) {
        Remove-TestSubstDrive -DriveLetter $ramDrive
    }
    if ($null -eq $savedAppData) { Remove-Item Env:\ANTIGRAVITY_APP_DATA_DIR -ErrorAction SilentlyContinue } else { $env:ANTIGRAVITY_APP_DATA_DIR = $savedAppData }
    if ($null -eq $savedCrbData) { Remove-Item Env:\CACHED_RAM_BUILD_DATA_DIR -ErrorAction SilentlyContinue } else { $env:CACHED_RAM_BUILD_DATA_DIR = $savedCrbData }
    if ($null -eq $savedExecData) { Remove-Item Env:\ANTIGRAVITY_EXECUTABLE_DATA_DIR -ErrorAction SilentlyContinue } else { $env:ANTIGRAVITY_EXECUTABLE_DATA_DIR = $savedExecData }
    if ($null -eq $savedExtraScripts) { Remove-Item Env:\PLATFORMIO_EXTRA_SCRIPTS -ErrorAction SilentlyContinue } else { $env:PLATFORMIO_EXTRA_SCRIPTS = $savedExtraScripts }
    if ($null -eq $savedPyNoBytecode) { Remove-Item Env:\PYTHONDONTWRITEBYTECODE -ErrorAction SilentlyContinue } else { $env:PYTHONDONTWRITEBYTECODE = $savedPyNoBytecode }
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-CrbTestSuite -SuiteName "BuildEnv Config"
