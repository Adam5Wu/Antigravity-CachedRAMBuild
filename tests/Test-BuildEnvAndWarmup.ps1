#Requires -Version 5.1
<#
.SYNOPSIS
    Tests _BuildEnvCommon.ps1, pio_build_cache.py, ccache priority & Mi units,
    PlatformIO libdeps pooling & dangling-junction healing, lightweight command skip, and Hyper-V VM warm-up policy.
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$toolsDir = Join-Path $repoRoot "tools"
$commonScript = Join-Path $toolsDir "_RamBuildCommon.ps1"
$buildEnvScript = Join-Path $toolsDir "_BuildEnvCommon.ps1"
$pioAdapterScript = Join-Path $toolsDir "pio_build_cache.py"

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
    param([string[]]$ExcludeLetters = @())

    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class CrbBuildEnvDosDevice {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern uint QueryDosDeviceW(string lpDeviceName, char[] lpTargetPath, uint ucchMax);
}
'@ -ErrorAction SilentlyContinue

    $used = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
        if ($d.Name -match '^([A-Za-z]):') {
            [void]$used.Add($Matches[1].ToUpperInvariant())
        }
    }
    try {
        if (Test-Path -LiteralPath "HKCU:\Network") {
            foreach ($nk in Get-ChildItem -LiteralPath "HKCU:\Network" -ErrorAction SilentlyContinue) {
                if ($nk.PSChildName -match '^[A-Za-z]$') { [void]$used.Add($nk.PSChildName.ToUpperInvariant()) }
            }
        }
    }
    catch {}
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
        if ($used.Contains($ltr) -or ($ExcludeLetters -contains $ltr)) { continue }
        if ([CrbBuildEnvDosDevice]::QueryDosDeviceW("${ltr}:", $buf, [uint32]$buf.Length) -eq 0) {
            return $ltr
        }
    }
    throw "No free drive letter found in Q..M, Z..R."
}

$savedAppData = $env:ANTIGRAVITY_APP_DATA_DIR
$savedCrbData = $env:CACHED_RAM_BUILD_DATA_DIR
$savedExecData = $env:ANTIGRAVITY_EXECUTABLE_DATA_DIR
$savedExtraScripts = $env:PLATFORMIO_EXTRA_SCRIPTS

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_bew_" + [Guid]::NewGuid().ToString("N"))
$appData = Join-Path $testRoot "appData"
$ramBacking = Join-Path $testRoot "ramBacking"
$projRoot = Join-Path $testRoot "Sample Pio Project"
[System.IO.Directory]::CreateDirectory($appData) | Out-Null
[System.IO.Directory]::CreateDirectory($ramBacking) | Out-Null
[System.IO.Directory]::CreateDirectory($projRoot) | Out-Null

$ramDrive = $null
$substMapped = $false
$triedDrives = New-Object System.Collections.Generic.List[string]

try {
    for ($attempt = 0; $attempt -lt 8; $attempt++) {
        $cand = Get-FreeTestDriveLetter -ExcludeLetters $triedDrives.ToArray()
        $triedDrives.Add($cand)
        $null = & subst "${cand}:" $ramBacking 2>$null
        if ($LASTEXITCODE -eq 0) {
            $ramDrive = $cand
            $substMapped = $true
            break
        }
    }
    if (-not $substMapped) { throw "subst failed on all candidate drive letters ($($triedDrives -join ', '))." }

    $env:ANTIGRAVITY_APP_DATA_DIR = $appData
    Remove-Item Env:\CACHED_RAM_BUILD_DATA_DIR -ErrorAction SilentlyContinue
    Remove-Item Env:\ANTIGRAVITY_EXECUTABLE_DATA_DIR -ErrorAction SilentlyContinue
    Remove-Item Env:\PLATFORMIO_EXTRA_SCRIPTS -ErrorAction SilentlyContinue

    . $buildEnvScript

    Assert-Test "1. ccache resolution priority & binary Mi units in Sync-CcacheConfig / Prepare-ProjectBuildEnv" {
        $isoRoot = Join-Path $testRoot "ccache_iso"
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

        $psExe = Join-Path $PSHOME "powershell.exe"
        $savedUserProfile = $env:USERPROFILE
        try {
            $env:USERPROFILE = $fakeHome
            $childCmd = @"
`$ErrorActionPreference = 'Stop'
`$env:CACHED_RAM_BUILD_DATA_DIR = '$fakeData'
`$env:PATH = '$fakePathDir;' + `$env:SystemRoot + '\System32'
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
            $encodedChild = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($childCmd))
            $pOut = (& $psExe -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encodedChild 2>&1 | Out-String)
            Assert-Equal $LASTEXITCODE 0 "ccache priority child failed: $pOut"
            Assert-True ($pOut -match 'PRIORITY_OK') "Expected PRIORITY_OK"
        }
        finally {
            $env:USERPROFILE = $savedUserProfile
        }

        # Sync-CcacheConfig preserves unrelated lines and writes Mi units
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

        # Prepare-ProjectBuildEnv sets Mi + env overrides and -NoCache disables injection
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
                generateManualReadme = $false
            }
        }
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($cfgPath, (($cfgObj | ConvertTo-Json -Depth 6) + "`n"), $utf8NoBom)

        $prep = Prepare-ProjectBuildEnv -ProjectPath $projRoot
        Assert-Equal $prep.EnvOverrides["CCACHE_MAXSIZE"] "1536Mi" "CCACHE_MAXSIZE unit mismatch"
        Assert-Equal $prep.EnvOverrides["CRB_CCACHE_EXE"] $explicitExe "CRB_CCACHE_EXE mismatch"
        Assert-Equal $prep.EnvOverrides["WIN11DEV_CCACHE_EXE"] $explicitExe "WIN11DEV_CCACHE_EXE mismatch"
        Assert-Equal $prep.EnvOverrides["CMAKE_C_COMPILER_LAUNCHER"] $explicitExe "CMAKE_C_COMPILER_LAUNCHER mismatch"
        Assert-Equal $prep.EnvOverrides["CMAKE_CXX_COMPILER_LAUNCHER"] $explicitExe "CMAKE_CXX_COMPILER_LAUNCHER mismatch"
        Assert-Equal $prep.EnvOverrides["IDF_CCACHE_ENABLE"] "1" "IDF_CCACHE_ENABLE mismatch"
        Assert-Equal $prep.EnvOverrides["TEMP"] "${ramDrive}:\temp" "TEMP mismatch"
        Assert-Equal $prep.EnvOverrides["TMP"] "${ramDrive}:\temp" "TMP mismatch"
        Assert-Equal $prep.EnvOverrides["CCACHE_TEMPDIR"] "${ramDrive}:\temp\ccache" "CCACHE_TEMPDIR mismatch"
        Assert-True ($prep.EnvOverrides["PLATFORMIO_EXTRA_SCRIPTS"] -match 'pre:.*pio_build_cache\.py$') "Missing PLATFORMIO_EXTRA_SCRIPTS"

        $prepNoCache = Prepare-ProjectBuildEnv -ProjectPath $projRoot -NoCache
        Assert-Equal $prepNoCache.EnvOverrides["CCACHE_DISABLE"] "1" "-NoCache must set CCACHE_DISABLE=1"
        Assert-True (-not $prepNoCache.EnvOverrides.Contains("PLATFORMIO_EXTRA_SCRIPTS")) "-NoCache must not inject PLATFORMIO_EXTRA_SCRIPTS"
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
        $py = Resolve-AnyPython
        $fakeDir = Join-Path $testRoot 'fake$ccache'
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
        $harnessPath = Join-Path $testRoot "test_pio_adapter.py"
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

    Assert-Test "4. PlatformIO libdeps pool & dangling-junction healing (offline via .depshash-cache.json)" {
        $ramRoot = "${ramDrive}:\"
        $pioIni = Join-Path $projRoot "platformio.ini"
        $iniFi = New-Object System.IO.FileInfo($pioIni)
        $ctx = Get-ProjectRamContext -Path $projRoot
        $ramBuildRoot = Get-ProjectRamBuildRoot -ProjectKey $ctx.ProjectKey -RamDiskRoot $ramRoot
        [System.IO.Directory]::CreateDirectory($ramBuildRoot) | Out-Null

        $depsHash = "deadbeef12345678"
        $cacheObj = [ordered]@{
            depsHash = $depsHash
            hasDeps  = $true
            envNames = @("esp01")
            files    = @(
                [ordered]@{
                    path          = (Resolve-NormalizedPath -Path $pioIni)
                    mtimeUtcTicks = $iniFi.LastWriteTimeUtc.Ticks
                    length        = $iniFi.Length
                }
            )
        }
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText((Join-Path $ramBuildRoot ".depshash-cache.json"), ($cacheObj | ConvertTo-Json -Depth 6), $utf8NoBom)

        $poolEnvDir = Join-Path $ramRoot "cache\deps\pio-libdeps\$($ctx.SafePoolProject)\$depsHash\esp01"
        $realLibDir = Join-Path $poolEnvDir "RealLib"
        [System.IO.Directory]::CreateDirectory($realLibDir) | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $realLibDir "RealLib.h"), "#pragma once`n")
        [System.IO.File]::WriteAllText((Join-Path $poolEnvDir "integrity.dat"), "integrity-v1")
        [System.IO.File]::WriteAllText((Join-Path (Split-Path -Parent $poolEnvDir) ".ready"), "ready")

        $wtLibEnv = Join-Path $ramBuildRoot ".pio\libdeps\esp01"
        [System.IO.Directory]::CreateDirectory($wtLibEnv) | Out-Null
        $deadLink = Join-Path $wtLibEnv "DeadLib"
        $missingDeadTarget = Join-Path $ramRoot "cache\deps\pio-libdeps\missing\DeadLib"
        New-DirectoryJunction -Path $deadLink -Target $missingDeadTarget
        [System.IO.Directory]::Delete($missingDeadTarget, $false)

        $poolRes = Sync-PioLibDepsPool -ProjectRoot $projRoot -PoolProject $ctx.SafePoolProject -RamBuildRoot $ramBuildRoot -RamDiskRoot $ramRoot
        Assert-True ([bool]$poolRes.Pooled) "Expected Pooled = true"
        Assert-True (-not (Test-PathEntryExists -Path $deadLink)) "DeadLib dangling junction must be removed"
        $realLink = Join-Path $wtLibEnv "RealLib"
        Assert-True (Test-IsDirectoryJunction -Path $realLink) "RealLib junction must be created"
        Assert-Equal (Get-JunctionTarget -Path $realLink) $realLibDir "RealLib junction target mismatch"
        Assert-Equal ([System.IO.File]::ReadAllText((Join-Path $wtLibEnv "integrity.dat"))) "integrity-v1" "integrity.dat must be copied"

        # IsolatedDeps heals dangling junctions and returns Pooled=false, Reason=IsolatedDeps
        New-DirectoryJunction -Path $deadLink -Target $missingDeadTarget
        [System.IO.Directory]::Delete($missingDeadTarget, $false)
        $isoRes = Sync-PioLibDepsPool -ProjectRoot $projRoot -PoolProject $ctx.SafePoolProject -RamBuildRoot $ramBuildRoot -RamDiskRoot $ramRoot -IsolatedDeps
        Assert-Equal $isoRes.Pooled $false "IsolatedDeps Pooled must be false"
        Assert-Equal $isoRes.Reason "IsolatedDeps" "IsolatedDeps Reason mismatch"
        Assert-True (-not (Test-PathEntryExists -Path $deadLink)) "IsolatedDeps must still heal dangling junctions"
    }

    Assert-Test "5. Lightweight command auto-skip (incl. flash-only & pio_hub4com_rfc2217.py)" {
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
            @("uv", "run", "--script", "pio_hub4com_rfc2217.py")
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
            @("uv", "run", "-m", "esptool")
        )
        foreach ($cmd in $shouldNotSkip) {
            Assert-True (-not (Test-LightweightBuildCommand -CommandTokens $cmd)) "Expected skip=false for: $($cmd -join ' ')"
        }
    }

    Assert-Test "6. Hyper-V VM Dynamic Memory warm-up policy guards" {
        $rOff = Invoke-VmMemoryWarmup -OverrideDynamicMemoryEnabled:$false -Quiet
        Assert-Equal $rOff.Triggered $false "DynamicMemoryDisabled Triggered"
        Assert-Equal $rOff.Reason "DynamicMemoryDisabled" "DynamicMemoryDisabled Reason"

        $rHead = Invoke-VmMemoryWarmup -OverrideDynamicMemoryEnabled:$true -TriggerMB 1 -Quiet
        Assert-Equal $rHead.Triggered $false "SufficientHeadroom Triggered"
        Assert-Equal $rHead.Reason "SufficientHeadroom" "SufficientHeadroom Reason"

        $rUnavail = Invoke-VmMemoryWarmup -OverrideDynamicMemoryEnabled:$true -TriggerMB 9999999 -OverrideMaxMemMB 0 -CriticalFloorMB 1 -Quiet
        Assert-Equal $rUnavail.Triggered $true "MaxMemUnavailable Triggered"
        Assert-Equal $rUnavail.Reason "MaxMemUnavailable" "MaxMemUnavailable Reason"

        $threwFloor = $false
        try {
            Invoke-VmMemoryWarmup -OverrideDynamicMemoryEnabled:$true -TriggerMB 9999999 -OverrideMaxMemMB 0 -CriticalFloorMB 9999999 -Quiet | Out-Null
        }
        catch {
            $threwFloor = $_.Exception.Message -match 'Critically low VM free commit'
        }
        Assert-True $threwFloor "CriticalFloorMB breach must throw"

        $rCeil = Invoke-VmMemoryWarmup -OverrideDynamicMemoryEnabled:$true -TriggerMB 9999999 -OverrideMaxMemMB 1024 -CriticalFloorMB 1 -Quiet
        Assert-Equal $rCeil.Triggered $true "AtVmCeiling Triggered"
        Assert-Equal $rCeil.Reason "AtVmCeiling" "AtVmCeiling Reason"
    }

    Assert-Test "7. Invoke-CachedBuild.ps1 exit-code & PS error handling (Dormant & Active)" {
        $psExe = Join-Path $PSHOME "powershell.exe"
        $invokeScript = Join-Path $toolsDir "Invoke-CachedBuild.ps1"
        $dataDir = Get-CrbDataDir
        [System.IO.Directory]::CreateDirectory($dataDir) | Out-Null
        $cfgPath = Join-Path $dataDir "config.json"
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $missingTarget = Join-Path $testRoot "nonexistent_target_xyz"

        # Valid .ps1 targets that cleanly handle or silence PowerShell errors and exit 0
        $handledScript = Join-Path $testRoot "handled_ok.ps1"
        [System.IO.File]::WriteAllText($handledScript, "try { Get-Item '$missingTarget' -ErrorAction Stop | Out-Null } catch { Write-Output 'CAUGHT_OK' }`nexit 0`n", $utf8NoBom)

        $silentScript = Join-Path $testRoot "silently_ok.ps1"
        [System.IO.File]::WriteAllText($silentScript, "`$null = Get-Item '$missingTarget' -ErrorAction SilentlyContinue`nWrite-Output 'SILENT_OK'`nexit 0`n", $utf8NoBom)

        $runInvoke = {
            param([string]$ScriptLine)
            $enc = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($ScriptLine))
            $prevLocalEap = $ErrorActionPreference
            try {
                $ErrorActionPreference = "Continue"
                $txt = (& $psExe -NoProfile -ExecutionPolicy Bypass -EncodedCommand $enc 2>&1 | Out-String)
                $ec = $LASTEXITCODE
            }
            finally {
                $ErrorActionPreference = $prevLocalEap
            }
            return [pscustomobject]@{ ExitCode = $ec; Output = $txt }
        }

        # 7a. Dormant mode
        $dormantCfg = [ordered]@{
            schemaVersion = 1
            state         = "dormant"
            ownershipMode = "managed"
            pendingJob    = $null
            volume        = [ordered]@{ driveLetter = $null }
            build         = [ordered]@{ rootSubfolder = ""; ccacheEnabled = $false }
        }
        [System.IO.File]::WriteAllText($cfgPath, (($dormantCfg | ConvertTo-Json -Depth 6) + "`n"), $utf8NoBom)

        $rD1 = & $runInvoke "& '$invokeScript' -ProjectPath '$projRoot' -- nonexistent_crb_cmd_99999 --arg1; exit `$LASTEXITCODE"
        Assert-True ($rD1.ExitCode -ne 0) "Dormant unresolvable command must exit non-zero (got $($rD1.ExitCode)): $($rD1.Output)"

        $rD2 = & $runInvoke "& '$invokeScript' -ProjectPath '$projRoot' -- Get-Item '$missingTarget'; exit `$LASTEXITCODE"
        Assert-True ($rD2.ExitCode -ne 0) "Dormant uncaught non-terminating PS cmdlet failure must exit non-zero (got $($rD2.ExitCode)): $($rD2.Output)"

        $rD3 = & $runInvoke "& '$invokeScript' -ProjectPath '$projRoot' -- '$handledScript'; exit `$LASTEXITCODE"
        Assert-Equal $rD3.ExitCode 0 "Dormant .ps1 with handled try/catch must exit 0 (got $($rD3.ExitCode)): $($rD3.Output)"
        Assert-True ($rD3.Output -match 'CAUGHT_OK') "Dormant handled script missing CAUGHT_OK: $($rD3.Output)"

        $rD4 = & $runInvoke "& '$invokeScript' -ProjectPath '$projRoot' -- '$silentScript'; exit `$LASTEXITCODE"
        Assert-Equal $rD4.ExitCode 0 "Dormant .ps1 with -ErrorAction SilentlyContinue must exit 0 (got $($rD4.ExitCode)): $($rD4.Output)"
        Assert-True ($rD4.Output -match 'SILENT_OK') "Dormant silent script missing SILENT_OK: $($rD4.Output)"

        $rD5 = & $runInvoke "& '$invokeScript' -ProjectPath '$projRoot' -- cmd /c 'exit 42'; exit `$LASTEXITCODE"
        Assert-Equal $rD5.ExitCode 42 "Dormant native exit 42 must preserve exit code 42: $($rD5.Output)"

        $rD6 = & $runInvoke "& '$invokeScript' -ProjectPath '$projRoot' -- cmd /c 'echo stderr_ok 1>&2 & exit 0'; exit `$LASTEXITCODE"
        Assert-Equal $rD6.ExitCode 0 "Dormant native exit 0 with stderr must still exit 0: $($rD6.Output)"

        # 7b. Active mode
        $activeCfg = [ordered]@{
            schemaVersion = 1
            state         = "active"
            ownershipMode = "managed"
            pendingJob    = $null
            volume        = [ordered]@{ driveLetter = $ramDrive }
            build         = [ordered]@{
                rootSubfolder        = ""
                ccacheEnabled        = $false
                vmWarmupEnabled      = $false
                generateManualReadme = $false
            }
        }
        [System.IO.File]::WriteAllText($cfgPath, (($activeCfg | ConvertTo-Json -Depth 6) + "`n"), $utf8NoBom)

        $rA1 = & $runInvoke "& '$invokeScript' -ProjectPath '$projRoot' -SkipMemWarmup -- nonexistent_crb_cmd_99999 --arg1; exit `$LASTEXITCODE"
        Assert-True ($rA1.ExitCode -ne 0) "Active unresolvable command must exit non-zero (got $($rA1.ExitCode)): $($rA1.Output)"

        $rA2 = & $runInvoke "& '$invokeScript' -ProjectPath '$projRoot' -SkipMemWarmup -- Get-Item '$missingTarget'; exit `$LASTEXITCODE"
        Assert-True ($rA2.ExitCode -ne 0) "Active uncaught non-terminating PS cmdlet failure must exit non-zero (got $($rA2.ExitCode)): $($rA2.Output)"

        $rA3 = & $runInvoke "& '$invokeScript' -ProjectPath '$projRoot' -SkipMemWarmup -- '$handledScript'; exit `$LASTEXITCODE"
        Assert-Equal $rA3.ExitCode 0 "Active .ps1 with handled try/catch must exit 0 (got $($rA3.ExitCode)): $($rA3.Output)"
        Assert-True ($rA3.Output -match 'CAUGHT_OK') "Active handled script missing CAUGHT_OK: $($rA3.Output)"

        $rA4 = & $runInvoke "& '$invokeScript' -ProjectPath '$projRoot' -SkipMemWarmup -- '$silentScript'; exit `$LASTEXITCODE"
        Assert-Equal $rA4.ExitCode 0 "Active .ps1 with -ErrorAction SilentlyContinue must exit 0 (got $($rA4.ExitCode)): $($rA4.Output)"
        Assert-True ($rA4.Output -match 'SILENT_OK') "Active silent script missing SILENT_OK: $($rA4.Output)"

        $rA5 = & $runInvoke "& '$invokeScript' -ProjectPath '$projRoot' -SkipMemWarmup -- cmd /c 'exit 42'; exit `$LASTEXITCODE"
        Assert-Equal $rA5.ExitCode 42 "Active native exit 42 must preserve exit code 42: $($rA5.Output)"

        $rA6 = & $runInvoke "& '$invokeScript' -ProjectPath '$projRoot' -SkipMemWarmup -- cmd /c 'echo stderr_ok 1>&2 & exit 0'; exit `$LASTEXITCODE"
        Assert-Equal $rA6.ExitCode 0 "Active native exit 0 with stderr must still exit 0: $($rA6.Output)"

        $ctxCheck = Get-ProjectRamContext -Path $projRoot
        $locksDirCheck = Join-Path (Get-ProjectRamBuildRoot -ProjectKey $ctxCheck.ProjectKey -RamDiskRoot "${ramDrive}:\") ".build-locks"
        $remainingLocks = @(Get-ChildItem -LiteralPath $locksDirCheck -Filter "*.json" -File -ErrorAction SilentlyContinue)
        Assert-Equal $remainingLocks.Count 0 "Active mode must release .build-locks after command failure"
    }
}
finally {
    if ($substMapped) {
        & subst "${ramDrive}:" /d | Out-Null
    }
    if ($null -eq $savedAppData) { Remove-Item Env:\ANTIGRAVITY_APP_DATA_DIR -ErrorAction SilentlyContinue } else { $env:ANTIGRAVITY_APP_DATA_DIR = $savedAppData }
    if ($null -eq $savedCrbData) { Remove-Item Env:\CACHED_RAM_BUILD_DATA_DIR -ErrorAction SilentlyContinue } else { $env:CACHED_RAM_BUILD_DATA_DIR = $savedCrbData }
    if ($null -eq $savedExecData) { Remove-Item Env:\ANTIGRAVITY_EXECUTABLE_DATA_DIR -ErrorAction SilentlyContinue } else { $env:ANTIGRAVITY_EXECUTABLE_DATA_DIR = $savedExecData }
    if ($null -eq $savedExtraScripts) { Remove-Item Env:\PLATFORMIO_EXTRA_SCRIPTS -ErrorAction SilentlyContinue } else { $env:PLATFORMIO_EXTRA_SCRIPTS = $savedExtraScripts }
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ""
Write-Host ("BuildEnv & Warmup Summary: {0} passed, {1} failed." -f $passed, $failed) -ForegroundColor Cyan
if ($failed -gt 0) {
    exit 1
}
exit 0
