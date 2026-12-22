#Requires -Version 5.1
Set-StrictMode -Version Latest

# ==============================================================================
# Pre-Build Hyper-V Dynamic Memory Warm-Up & Data-Driven Command Classifier
# ==============================================================================

$script:CrbLightDirectExes = @("echo")
$script:CrbNoDashVVersionExes = @("ctest")
$script:CrbPioLightSubcommands = @(
    "device", "pkg", "project", "boards", "system", "home",
    "settings", "account", "access", "org", "remote", "update", "upgrade"
)
$script:CrbPioAlwaysLightTargets = @("clean", "fullclean", "erase")
$script:CrbPioUploadFastPathTargets = @("clean", "fullclean", "erase", "upload", "uploadfs", "nobuild")

$script:CrbPreQueryValueFlagsByExe = @{
    "git"    = @("-C", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--config-env", "-c")
    "uv"     = @("-C", "--directory", "--project", "--config-file", "--cache-dir", "--color", "--python-preference", "--python-fetch")
    "pio"    = @("-d", "--project-dir", "-c", "--project-conf")
    "platformio" = @("-d", "--project-dir", "-c", "--project-conf")
    "python" = @("-W", "-X", "--check-hash-based-pycs")
    "py"     = @("-W", "-X", "--check-hash-based-pycs")
}

function Test-IsPrimaryInfoQuery {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ExeBase,

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$CmdArgs = @()
    )

    if ($null -eq $CmdArgs -or $CmdArgs.Count -eq 0) {
        return $false
    }

    $valueFlags = if ($script:CrbPreQueryValueFlagsByExe.ContainsKey($ExeBase)) {
        $script:CrbPreQueryValueFlagsByExe[$ExeBase]
    }
    elseif ($ExeBase -imatch '^python(?:\d+(?:\.\d+)*)?w?$') {
        $script:CrbPreQueryValueFlagsByExe["python"]
    }
    else {
        @()
    }

    $skipNext = $false
    foreach ($tok in $CmdArgs) {
        if ($skipNext) {
            $skipNext = $false
            continue
        }
        if ($tok -eq "--") {
            return $false
        }
        if (($tok -ieq "--version") -or ($tok -ieq "--help") -or ($tok -ceq "-h")) {
            return $true
        }
        if ($tok -ceq "-V") {
            if ($script:CrbNoDashVVersionExes -contains $ExeBase) {
                return $false
            }
            return $true
        }
        if ($tok.StartsWith("-")) {
            if (($tok -notmatch '=') -and ($valueFlags -contains $tok)) {
                $skipNext = $true
            }
            continue
        }
        # Reached a positional subcommand or target before any primary version/help flag
        return $false
    }

    return $false
}

function Test-PythonSerialHelperTokens {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$PyArgs = @()
    )

    $pyValueFlags = @("-W", "-X", "--check-hash-based-pycs")
    $skipNext = $false
    $afterDoubleDash = $false
    foreach ($tok in @($PyArgs)) {
        if ($skipNext) {
            $skipNext = $false
            continue
        }
        if (-not $afterDoubleDash) {
            if ($tok -eq "--") {
                $afterDoubleDash = $true
                continue
            }
            if ($tok -cmatch '^-[^-]*[cm]') {
                return $false
            }
            if ($tok.StartsWith("-")) {
                if (($pyValueFlags -ccontains $tok) -and ($tok -notmatch '=')) {
                    $skipNext = $true
                }
                continue
            }
        }
        return ($tok -imatch '(?:^|[\\/])pio_hub4com_rfc2217\.py$')
    }
    return $false
}

function Test-UvSerialHelperCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$CmdArgs = @()
    )

    $uvGlobalValueFlags = @(
        "--directory", "--project", "--config-file", "--cache-dir",
        "--color", "--python-preference", "--python-fetch", "--allow-insecure-host",
        "--index-url", "--default-index", "--extra-index-url", "--find-links",
        "--index", "--exclude-newer"
    )
    $uvRunValueFlags = @(
        "--python", "--with", "--with-editable", "--with-requirements",
        "--group", "--only-group", "--no-group", "--extra", "--package",
        "--directory", "--project", "--env-file", "--color", "--cache-dir",
        "--config-file", "--index-url", "--default-index", "--extra-index-url",
        "--find-links", "--index", "--exclude-newer", "--python-preference",
        "--python-fetch", "--allow-insecure-host", "--refresh-package",
        "--reinstall-package"
    )

    $runArgsIdx = -1
    $skipNext = $false
    for ($i = 0; $i -lt $CmdArgs.Count; $i++) {
        $tok = $CmdArgs[$i]
        if ($skipNext) {
            $skipNext = $false
            continue
        }
        if ($tok.StartsWith("-")) {
            if (($tok -ceq "-C") -or (($tok -notmatch '=') -and ($uvGlobalValueFlags -contains $tok))) {
                $skipNext = $true
            }
            continue
        }
        if ($tok -ieq "run") {
            $runArgsIdx = $i + 1
        }
        break
    }

    if ($runArgsIdx -lt 0 -or $runArgsIdx -ge $CmdArgs.Count) {
        return $false
    }

    $skipNext = $false
    $afterDoubleDash = $false
    for ($j = $runArgsIdx; $j -lt $CmdArgs.Count; $j++) {
        $tok = $CmdArgs[$j]
        if ($skipNext) {
            $skipNext = $false
            continue
        }
        if (-not $afterDoubleDash) {
            if ($tok -eq "--") {
                $afterDoubleDash = $true
                continue
            }
            if (($tok -ceq "-m") -or ($tok -ieq "--module") -or ($tok -imatch '^--module=')) {
                return $false
            }
            if (($tok -ceq "-s") -or ($tok -ieq "--script") -or ($tok -ieq "--gui-script")) {
                if (($j + 1) -lt $CmdArgs.Count) {
                    return ($CmdArgs[$j + 1] -imatch '(?:^|[\\/])pio_hub4com_rfc2217\.py$')
                }
                return $false
            }
            if ($tok -imatch '^--(?:gui-)?script=(.+)$') {
                return ($Matches[1] -imatch '(?:^|[\\/])pio_hub4com_rfc2217\.py$')
            }
            if ($tok.StartsWith("-")) {
                if (($tok -ceq "-p") -or ($tok -ceq "-C") -or (($tok -notmatch '=') -and ($uvRunValueFlags -contains $tok))) {
                    $skipNext = $true
                }
                continue
            }
        }

        if ($tok -imatch '(?:^|[\\/])pio_hub4com_rfc2217\.py$') {
            return $true
        }
        $uvTargetBase = ([System.IO.Path]::GetFileNameWithoutExtension($tok)).ToLowerInvariant()
        if ($uvTargetBase -imatch '^(?:python(?:\d+(?:\.\d+)*)?w?|py)$') {
            [string[]]$pySubArgs = [string[]]@(if (($j + 1) -lt $CmdArgs.Count) {
                $CmdArgs[($j + 1)..($CmdArgs.Count - 1)]
            })
            return (Test-PythonSerialHelperTokens -PyArgs $pySubArgs)
        }
        return $false
    }

    return $false
}

function Test-PlatformIoLightweightCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$CmdArgs = @()
    )

    $subcmd = $null
    $subIdx = -1
    for ($i = 0; $i -lt $CmdArgs.Count; $i++) {
        if (-not $CmdArgs[$i].StartsWith("-")) {
            $subcmd = $CmdArgs[$i].ToLowerInvariant()
            $subIdx = $i
            break
        }
    }

    if ($null -eq $subcmd) {
        return $true
    }

    if ($script:CrbPioLightSubcommands -contains $subcmd) {
        return $true
    }

    if ($subcmd -ne "run") {
        return $false
    }

    $targets = New-Object System.Collections.Generic.List[string]
    $hasDisableAutoClean = $false
    for ($i = $subIdx + 1; $i -lt $CmdArgs.Count; $i++) {
        $tok = $CmdArgs[$i]
        if ($tok -ieq "--disable-auto-clean") {
            $hasDisableAutoClean = $true
        }
        elseif (($tok -ceq "-t" -or $tok -ieq "--target") -and (($i + 1) -lt $CmdArgs.Count)) {
            $i++
            foreach ($part in $CmdArgs[$i].Split(',')) {
                $tp = $part.Trim().ToLowerInvariant()
                if (-not [string]::IsNullOrWhiteSpace($tp)) {
                    $targets.Add($tp)
                }
            }
        }
        elseif ($tok -imatch '^--target=(.+)$') {
            foreach ($part in $Matches[1].Split(',')) {
                $tp = $part.Trim().ToLowerInvariant()
                if (-not [string]::IsNullOrWhiteSpace($tp)) {
                    $targets.Add($tp)
                }
            }
        }
    }

    if ($targets.Count -eq 0) {
        return $false
    }

    $allAlwaysLight = $true
    foreach ($t in $targets) {
        if ($script:CrbPioAlwaysLightTargets -notcontains $t) {
            $allAlwaysLight = $false
            break
        }
    }
    if ($allAlwaysLight) {
        return $true
    }

    $allUploadOrLight = $true
    $hasNoBuild = $false
    foreach ($t in $targets) {
        if ($t -eq "nobuild") { $hasNoBuild = $true }
        if ($script:CrbPioUploadFastPathTargets -notcontains $t) {
            $allUploadOrLight = $false
            break
        }
    }
    return ($allUploadOrLight -and ($hasNoBuild -or $hasDisableAutoClean))
}

function Test-LightweightBuildCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$CommandTokens
    )

    if ($null -eq $CommandTokens -or $CommandTokens.Count -eq 0) {
        return $true
    }

    $exeRaw = $CommandTokens[0]
    if ([string]::IsNullOrWhiteSpace([string]$exeRaw)) {
        return $false
    }
    $exeBase = ([System.IO.Path]::GetFileNameWithoutExtension($exeRaw)).ToLowerInvariant()
    [string[]]$cmdArgs = @()
    if ($CommandTokens.Count -gt 1) {
        $cmdArgs = [string[]]@($CommandTokens[1..($CommandTokens.Count - 1)])
    }

    # Primary tool query (--version / --help / -h / -V before any positional subcommand; never ctest -V)
    if (Test-IsPrimaryInfoQuery -ExeBase $exeBase -CmdArgs $cmdArgs) {
        return $true
    }

    # Direct or Python/uv-launched serial-monitor flash helper (pio_hub4com_rfc2217.py)
    if ($exeRaw -imatch '(?:^|[\\/])pio_hub4com_rfc2217\.py$') {
        return $true
    }

    if ($exeBase -imatch '^(?:python(?:\d+(?:\.\d+)*)?w?|py)$') {
        if (Test-PythonSerialHelperTokens -PyArgs $cmdArgs) {
            return $true
        }
    }
    elseif ($exeBase -eq "uv") {
        if (Test-UvSerialHelperCommand -CmdArgs $cmdArgs) {
            return $true
        }
    }

    # Trivial shell echo commands (e.g. cmd /c echo ...)
    if ($script:CrbLightDirectExes -contains $exeBase) {
        return $true
    }
    if ($exeBase -eq "cmd") {
        for ($i = 0; $i -lt $cmdArgs.Count; $i++) {
            if (($cmdArgs[$i] -ieq "/c" -or $cmdArgs[$i] -ieq "/k") -and (($i + 1) -lt $cmdArgs.Count)) {
                $nextTok = $cmdArgs[$i + 1].Trim()
                if ($nextTok -imatch '^echo(\s|$)') {
                    return $true
                }
            }
        }
    }

    # Cargo clean
    if ($exeBase -eq "cargo") {
        foreach ($tok in $cmdArgs) {
            if (-not $tok.StartsWith("-")) {
                return ($tok -ieq "clean")
            }
        }
        return $false
    }

    # PlatformIO non-compiling subcommands & clean/upload fast-path targets
    if ($exeBase -in @("pio", "platformio")) {
        return (Test-PlatformIoLightweightCommand -CmdArgs $cmdArgs)
    }

    return $false
}

function Initialize-CrbNativeMemType {
    if ($null -ne ([System.Management.Automation.PSTypeName]'CrbNativeMem').Type) {
        return
    }

    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class CrbNativeMem {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Auto)]
    public struct MEMORYSTATUSEX {
        public uint dwLength;
        public uint dwMemoryLoad;
        public ulong ullTotalPhys;
        public ulong ullAvailPhys;
        public ulong ullTotalPageFile;
        public ulong ullAvailPageFile;
        public ulong ullTotalVirtual;
        public ulong ullAvailVirtual;
        public ulong ullAvailExtendedVirtual;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool GlobalMemoryStatusEx(ref MEMORYSTATUSEX lpBuffer);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern IntPtr VirtualAlloc(IntPtr lpAddress, UIntPtr dwSize, uint flAllocationType, uint flProtect);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    public static extern bool VirtualFree(IntPtr lpAddress, UIntPtr dwSize, uint dwFreeType);

    public static MEMORYSTATUSEX GetMemStatus() {
        var ms = new MEMORYSTATUSEX();
        ms.dwLength = (uint)Marshal.SizeOf(typeof(MEMORYSTATUSEX));
        if (!GlobalMemoryStatusEx(ref ms)) {
            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        }
        return ms;
    }
}
'@
}

function Get-VmDynamicMemoryEnabled {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [Nullable[bool]]$OverrideDynamicMemoryEnabled = $null
    )

    if ($null -ne $OverrideDynamicMemoryEnabled) {
        return [bool]$OverrideDynamicMemoryEnabled
    }
    try {
        $regVal = [Microsoft.Win32.Registry]::GetValue(
            "HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Virtual Machine\Guest\Parameters",
            "VirtualMachineDynamicMemoryBalancingEnabled",
            $null
        )
        return ($null -ne $regVal -and ([int]$regVal -eq 1))
    }
    catch {
        return $false
    }
}

function Get-VmMemorySnapshot {
    [CmdletBinding()]
    param()

    $os = [wmi]"Win32_OperatingSystem=@"
    [int64]$freeCommitMB = [math]::Floor([double]$os.FreeVirtualMemory / 1024.0)
    [int64]$freePhysMB = [math]::Floor([double]$os.FreePhysicalMemory / 1024.0)
    [int64]$totalPhysMB = [math]::Floor([double]$os.TotalVisibleMemorySize / 1024.0)
    return [pscustomobject]@{
        FreeCommitMB    = $freeCommitMB
        FreePhysMB      = $freePhysMB
        TotalPhysMB     = $totalPhysMB
        EffectiveFreeMB = [math]::Min($freeCommitMB, $freePhysMB)
    }
}

function Invoke-VmMemoryRampLoop {
    [CmdletBinding()]
    param(
        [int]$TriggerMB,
        [int]$TargetMB,
        [int]$AllocFloorMB,
        [int]$EmergencyReleaseFloorMB,
        [int]$StepMB,
        [int]$MaxInFlightMB,
        [int]$PollMs,
        [double]$StallTimeoutSec,
        [double]$MaxTotalSec,
        [int64]$MaxMemMB,
        [switch]$Quiet
    )

    Initialize-CrbNativeMemType
    $ms0 = [CrbNativeMem]::GetMemStatus()
    $reFreeCommitMB = [int64][math]::Floor([double]$ms0.ullAvailPageFile / 1MB)
    $reFreePhysMB = [int64][math]::Floor([double]$ms0.ullAvailPhys / 1MB)
    $reEffMB = [math]::Min($reFreeCommitMB, $reFreePhysMB)
    $finalFreeCommitMB = $reFreeCommitMB
    $finalTotalPhysMB = [int64][math]::Floor([double]$ms0.ullTotalPhys / 1MB)

    if ($reEffMB -ge $TriggerMB) {
        return [pscustomobject]@{
            Ramped            = $false
            SkipRampReason    = $null
            RampStopReason    = $null
            HotAddedMB        = 0
            ElapsedSec        = 0.0
            FinalFreeCommitMB = $finalFreeCommitMB
            FinalTotalPhysMB  = $finalTotalPhysMB
            EmergencyReleases = 0
        }
    }

    # Active sibling-surge detection (~200 ms sample)
    $used1 = [int64]$ms0.ullTotalPageFile - [int64]$ms0.ullAvailPageFile
    Start-Sleep -Milliseconds 200
    $ms1 = [CrbNativeMem]::GetMemStatus()
    $used2 = [int64]$ms1.ullTotalPageFile - [int64]$ms1.ullAvailPageFile

    if (($used2 - $used1) -ge (64L * 1MB)) {
        $waitSw = [System.Diagnostics.Stopwatch]::StartNew()
        while ($waitSw.Elapsed.TotalSeconds -lt 3.0) {
            Start-Sleep -Milliseconds $PollMs
            $msW = [CrbNativeMem]::GetMemStatus()
            $finalFreeCommitMB = [int64][math]::Floor([double]$msW.ullAvailPageFile / 1MB)
            $finalTotalPhysMB = [int64][math]::Floor([double]$msW.ullTotalPhys / 1MB)
            if ($finalFreeCommitMB -ge $TargetMB) { break }
        }
        return [pscustomobject]@{
            Ramped            = $false
            SkipRampReason    = "SiblingSurgeDetected"
            RampStopReason    = $null
            HotAddedMB        = 0
            ElapsedSec        = 0.0
            FinalFreeCommitMB = $finalFreeCommitMB
            FinalTotalPhysMB  = $finalTotalPhysMB
            EmergencyReleases = 0
        }
    }

    $initPhysBytes = [int64]$ms1.ullTotalPhys
    $initFreeMB = [int64][math]::Floor([double]$ms1.ullAvailPageFile / 1MB)
    $targetBytes = [int64]$TargetMB * 1MB
    $allocFloorBytes = [int64]$AllocFloorMB * 1MB
    $emergFloorBytes = [int64]$EmergencyReleaseFloorMB * 1MB
    $stepBytes = [int64]$StepMB * 1MB
    $maxInFlightBytes = [int64]$MaxInFlightMB * 1MB
    $ceilingBytes = ([int64]$MaxMemMB - 256L) * 1MB

    $chunks = New-Object 'System.Collections.Generic.List[object]'
    [int64]$heldBytes = 0
    $lastGrowthPhys = $initPhysBytes
    $lastGrowthSec = 0.0
    $rampStopReason = "Warmed"
    $emergencyReleases = 0
    $sw = [System.Diagnostics.Stopwatch]::StartNew()

    try {
        while ($true) {
            $ms = [CrbNativeMem]::GetMemStatus()
            $freeCommit = [int64]$ms.ullAvailPageFile
            $totalPhys = [int64]$ms.ullTotalPhys
            $hotAdded = [math]::Max(0L, $totalPhys - $initPhysBytes)
            $projectedFree = $freeCommit + $heldBytes

            if (($totalPhys - $lastGrowthPhys) -ge (32L * 1MB)) {
                $lastGrowthPhys = $totalPhys
                $lastGrowthSec = $sw.Elapsed.TotalSeconds
            }

            if ($projectedFree -ge $targetBytes) {
                $rampStopReason = "Warmed"
                break
            }
            if ($totalPhys -ge $ceilingBytes) {
                $rampStopReason = "AtVmCeiling"
                break
            }
            if ($sw.Elapsed.TotalSeconds -ge $MaxTotalSec) {
                $rampStopReason = "Timeout"
                break
            }
            if ((($heldBytes -gt $hotAdded) -or ($freeCommit -lt $allocFloorBytes)) -and (($sw.Elapsed.TotalSeconds - $lastGrowthSec) -ge $StallTimeoutSec)) {
                $rampStopReason = "Stalled"
                break
            }

            # Active emergency release (checked every PollMs)
            if (($freeCommit -lt $emergFloorBytes) -and ($chunks.Count -gt 0)) {
                $lastChunk = $chunks[$chunks.Count - 1]
                [void][CrbNativeMem]::VirtualFree($lastChunk.Ptr, [UIntPtr]::Zero, 0x8000)
                $heldBytes -= $lastChunk.Size
                $chunks.RemoveAt($chunks.Count - 1)
                $emergencyReleases++

                $msAfterEmerg = [CrbNativeMem]::GetMemStatus()
                if (([int64]$msAfterEmerg.ullAvailPageFile -lt $emergFloorBytes) -and ($chunks.Count -eq 0)) {
                    $rampStopReason = "EmergencyRelease"
                    break
                }
                Start-Sleep -Milliseconds $PollMs
                continue
            }

            $inFlight = $heldBytes - $hotAdded
            if (($freeCommit -ge ($allocFloorBytes + 64L * 1MB)) -and ($inFlight -lt $maxInFlightBytes)) {
                $maxSafe = $freeCommit - $allocFloorBytes
                $allocSz = [math]::Min($stepBytes, $maxSafe)
                if ($allocSz -ge (64L * 1MB)) {
                    $ptr = [CrbNativeMem]::VirtualAlloc([IntPtr]::Zero, [UIntPtr]::new([uint64]$allocSz), 0x3000, 0x04)
                    if ($ptr -eq [IntPtr]::Zero) {
                        break
                    }
                    $chunks.Add([pscustomobject]@{ Ptr = $ptr; Size = $allocSz })
                    $heldBytes += $allocSz
                }
            }

            Start-Sleep -Milliseconds $PollMs
        }
    }
    finally {
        foreach ($c in $chunks) {
            [void][CrbNativeMem]::VirtualFree($c.Ptr, [UIntPtr]::Zero, 0x8000)
        }
        $chunks.Clear()
    }

    $sw.Stop()
    $elapsedSec = $sw.Elapsed.TotalSeconds
    $msFinal = [CrbNativeMem]::GetMemStatus()
    $hotAddedMB = [int64][math]::Max(0, [math]::Round(([int64]$msFinal.ullTotalPhys - $initPhysBytes) / 1MB, 0))
    $finalFreeCommitMB = [int64][math]::Floor([double]$msFinal.ullAvailPageFile / 1MB)
    $finalTotalPhysMB = [int64][math]::Floor([double]$msFinal.ullTotalPhys / 1MB)

    if (-not $Quiet) {
        Write-Host ("[mem-warmup] +{0:N0} MiB hot-added in {1:N1}s (free commit: {2:N0} -> {3:N0} MiB)" -f $hotAddedMB, $elapsedSec, $initFreeMB, $finalFreeCommitMB) -ForegroundColor DarkCyan
    }

    return [pscustomobject]@{
        Ramped            = $true
        SkipRampReason    = $null
        RampStopReason    = $rampStopReason
        HotAddedMB        = $hotAddedMB
        ElapsedSec        = $elapsedSec
        FinalFreeCommitMB = $finalFreeCommitMB
        FinalTotalPhysMB  = $finalTotalPhysMB
        EmergencyReleases = $emergencyReleases
    }
}

function Invoke-VmMemoryWarmup {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [int]$TriggerMB = 1024,

        [Parameter(Mandatory = $false)]
        [int]$TargetMB = 2048,

        [Parameter(Mandatory = $false)]
        [int]$CriticalFloorMB = 512,

        [Parameter(Mandatory = $false)]
        [int]$AllocFloorMB = 384,

        [Parameter(Mandatory = $false)]
        [int]$EmergencyReleaseFloorMB = 256,

        [Parameter(Mandatory = $false)]
        [int]$StepMB = 256,

        [Parameter(Mandatory = $false)]
        [int]$MaxInFlightMB = 768,

        [Parameter(Mandatory = $false)]
        [int]$PollMs = 150,

        [Parameter(Mandatory = $false)]
        [double]$StallTimeoutSec = 5.0,

        [Parameter(Mandatory = $false)]
        [double]$MaxTotalSec = 15.0,

        [Parameter(Mandatory = $false)]
        [switch]$Quiet,

        [Parameter(Mandatory = $false)]
        [Nullable[bool]]$OverrideDynamicMemoryEnabled = $null,

        [Parameter(Mandatory = $false)]
        [Nullable[int64]]$OverrideMaxMemMB = $null
    )

    # 1. 64-bit process guard
    if (-not [Environment]::Is64BitProcess) {
        if (-not $Quiet) {
            Write-Warning "Skipping VM memory warm-up: current PowerShell process is 32-bit."
        }
        return [pscustomobject]@{
            Triggered         = $false
            Reason            = "Not64Bit"
            HotAddedMB        = 0
            InitialFreeMB     = $null
            FinalFreeCommitMB = $null
            EmergencyReleases = 0
        }
    }

    # 2. Fast-path Hyper-V Dynamic Memory detection (~14 ms, zero CimCmdlets)
    $dynEnabled = Get-VmDynamicMemoryEnabled -OverrideDynamicMemoryEnabled $OverrideDynamicMemoryEnabled
    if (-not $dynEnabled) {
        return [pscustomobject]@{
            Triggered         = $false
            Reason            = "DynamicMemoryDisabled"
            HotAddedMB        = 0
            InitialFreeMB     = $null
            FinalFreeCommitMB = $null
            EmergencyReleases = 0
        }
    }

    # 3. Fast-path commit & physical memory snapshot (~135 ms via [wmi], zero CimCmdlets/csc.exe)
    $snap = Get-VmMemorySnapshot
    [int64]$freeCommitMB = $snap.FreeCommitMB
    [int64]$totalPhysMB = $snap.TotalPhysMB
    [int64]$effectiveFreeMB = $snap.EffectiveFreeMB

    if ($effectiveFreeMB -ge $TriggerMB) {
        return [pscustomobject]@{
            Triggered         = $false
            Reason            = "SufficientHeadroom"
            HotAddedMB        = 0
            InitialFreeMB     = $freeCommitMB
            FinalFreeCommitMB = $freeCommitMB
            EmergencyReleases = 0
        }
    }

    # 4. Slow-path dynamic ceiling query (lazy -- only invoked when EffectiveFreeMB < TriggerMB)
    [Nullable[int64]]$maxMemMB = $null
    if ($null -ne $OverrideMaxMemMB) {
        $maxMemMB = $OverrideMaxMemMB
    }
    else {
        try {
            $hvCounter = Get-CimInstance -ClassName "Win32_PerfRawData_Counters_HyperVDynamicMemoryIntegrationService" -ErrorAction SilentlyContinue
            if ($null -ne $hvCounter -and $null -ne $hvCounter.MaximumMemoryMbytes) {
                $maxMemMB = [int64]$hvCounter.MaximumMemoryMbytes
            }
        }
        catch {
            $maxMemMB = $null
        }
    }

    $skipRampReason = $null
    if ($null -eq $maxMemMB -or $maxMemMB -le 0) {
        if (-not $Quiet) {
            Write-Warning "Hyper-V Dynamic Memory MaximumMemoryMbytes counter unavailable; skipping VM memory warm-up ramp."
        }
        $skipRampReason = "MaxMemUnavailable"
    }
    elseif ($totalPhysMB -ge ($maxMemMB - 256)) {
        $skipRampReason = "AtVmCeiling"
    }

    $hotAddedMB = 0
    $finalFreeCommitMB = $freeCommitMB
    $finalTotalPhysMB = $totalPhysMB
    $emergencyReleases = 0
    $ramped = $false
    $elapsedSec = 0.0
    $rampStopReason = $null

    if ($null -eq $skipRampReason) {
        # 5. Cross-process serialization via Local\Crb-VmWarmup
        try {
            $loopRes = Invoke-WithCrbMutex -MutexName "Local\Crb-VmWarmup" -TimeoutMs 20000 -ScriptBlock {
                return (Invoke-VmMemoryRampLoop `
                    -TriggerMB $TriggerMB `
                    -TargetMB $TargetMB `
                    -AllocFloorMB $AllocFloorMB `
                    -EmergencyReleaseFloorMB $EmergencyReleaseFloorMB `
                    -StepMB $StepMB `
                    -MaxInFlightMB $MaxInFlightMB `
                    -PollMs $PollMs `
                    -StallTimeoutSec $StallTimeoutSec `
                    -MaxTotalSec $MaxTotalSec `
                    -MaxMemMB ([int64]$maxMemMB) `
                    -Quiet:$Quiet)
            }

            $ramped = [bool]$loopRes.Ramped
            $skipRampReason = $loopRes.SkipRampReason
            $rampStopReason = $loopRes.RampStopReason
            $hotAddedMB = $loopRes.HotAddedMB
            $elapsedSec = $loopRes.ElapsedSec
            $finalFreeCommitMB = $loopRes.FinalFreeCommitMB
            $finalTotalPhysMB = $loopRes.FinalTotalPhysMB
            $emergencyReleases = $loopRes.EmergencyReleases
        }
        catch {
            if ($_.Exception.Message -notlike 'Timed out after * waiting for mutex *') {
                throw
            }
            if (-not $Quiet) {
                Write-Warning "Timed out waiting for VM memory warm-up mutex; checking current free commit."
            }
            $reSnap = Get-VmMemorySnapshot
            $finalFreeCommitMB = $reSnap.FreeCommitMB
            $finalTotalPhysMB = $reSnap.TotalPhysMB
        }
    }

    # 6. Stall & Critical-Floor Failure Policy
    $maxDisplay = if ($null -ne $maxMemMB -and $maxMemMB -gt 0) { "$maxMemMB MiB" } else { "unknown" }
    if ($finalFreeCommitMB -lt $CriticalFloorMB) {
        throw "Critically low VM free commit after memory warm-up: $finalFreeCommitMB MiB free (< $CriticalFloorMB MiB critical floor; VM TotalPhys=$finalTotalPhysMB MiB, MaxMem=$maxDisplay). Close memory-heavy processes or increase host RAM headroom, or pass -SkipMemWarmup to bypass explicitly."
    }
    elseif ($finalFreeCommitMB -lt $TargetMB -and ($ramped -or $skipRampReason -in @("AtVmCeiling", "SiblingSurgeDetected"))) {
        if (-not $Quiet) {
            Write-Warning "VM memory warm-up achieved $finalFreeCommitMB MiB / $TargetMB MiB free commit (TotalPhys=$finalTotalPhysMB MiB, MaxMem=$maxDisplay); proceeding with build."
        }
    }

    return [pscustomobject]@{
        Triggered         = $true
        Ramped            = $ramped
        Reason            = if ($skipRampReason) { $skipRampReason } elseif ($rampStopReason) { $rampStopReason } else { "WarmedBySibling" }
        HotAddedMB        = $hotAddedMB
        ElapsedSec        = [math]::Round($elapsedSec, 2)
        InitialFreeMB     = $freeCommitMB
        FinalFreeCommitMB = $finalFreeCommitMB
        EmergencyReleases = $emergencyReleases
    }
}
