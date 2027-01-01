#Requires -Version 5.1
Set-StrictMode -Version Latest

$_crbTestScratchPath = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\..\shared\ps\TestRamScratch.ps1"))
if ((-not (Get-Command 'Resolve-AgyTestSafeRootSubfolder' -ErrorAction SilentlyContinue)) -and [System.IO.File]::Exists($_crbTestScratchPath)) {
    . $_crbTestScratchPath
}
Remove-Variable -Name _crbTestScratchPath -ErrorAction SilentlyContinue

# ==============================================================================
# Persistent Stores (config.json / projects.json) & RAMDisk Root Helpers
# ==============================================================================

# SYNC-INVARIANT [SYNC-CRB-CONFIG-PARITY]: Mirror of CRB/sidecars/manager/config.mjs:{createDefaultConfig,normalizeConfig}. Keep both implementations in sync.
function Get-DefaultCrbConfig {
    [CmdletBinding()]
    param()

    return [ordered]@{
        schemaVersion          = 1
        state                  = "dormant"
        ownershipMode          = "managed"
        pendingJob             = $null
        pendingPostRebootMount = $null
        volume                 = [ordered]@{
            driveLetter       = $null
            sizeGB            = 4
            dynamic           = $true
            blockSizeExp      = 17
            fileSystem        = "NTFS"
            label             = "RAMBUILD"
            defenderExclusion = $true
            aimVersion        = $null
        }
        build                  = [ordered]@{
            rootSubfolder         = ""
            ccacheEnabled         = $true
            ccacheMaxSizeMB       = 2048
            ccachePath            = ""
            vmWarmupEnabled       = $true
            vmWarmupMinMB         = 512
            vmWarmupTargetMB      = 2048
            lowSpaceWarnPct       = 10
            extraDefaultBuildDirs = [string[]]@()
        }
    }
}

function ConvertTo-NormalizedCrbConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$RawConfig
    )

    $defaults = Get-DefaultCrbConfig
    $merged = [ordered]@{}

    $merged["schemaVersion"] = 1
    $stateVal = Get-AgyPropertyValue $RawConfig "state" $defaults.state
    $merged["state"] = if ([string]::IsNullOrWhiteSpace([string]$stateVal)) { $defaults.state } else { [string]$stateVal }

    $ownerVal = Get-AgyPropertyValue $RawConfig "ownershipMode" $defaults.ownershipMode
    $merged["ownershipMode"] = if ([string]::IsNullOrWhiteSpace([string]$ownerVal)) { $defaults.ownershipMode } else { [string]$ownerVal }

    $rawPending = Get-AgyPropertyValue $RawConfig "pendingJob" $null
    if ($null -ne $rawPending) {
        $pj = [ordered]@{
            requestId         = Get-AgyPropertyValue $rawPending "requestId" $null
            action            = Get-AgyPropertyValue $rawPending "action" $null
            startedAt         = Get-AgyPropertyValue $rawPending "startedAt" $null
            targetDriveLetter = Get-AgyPropertyValue $rawPending "targetDriveLetter" $null
        }
        $scopeVal = Get-AgyPropertyValue $rawPending "scope" $null
        if (-not [string]::IsNullOrWhiteSpace([string]$scopeVal)) {
            $pj["scope"] = [string]$scopeVal
        }
        $targetKeyVal = Get-AgyPropertyValue $rawPending "targetKey" $null
        if (-not [string]::IsNullOrWhiteSpace([string]$targetKeyVal)) {
            $pj["targetKey"] = [string]$targetKeyVal
        }
        $merged["pendingJob"] = $pj
    }
    else {
        $merged["pendingJob"] = $null
    }

    $rawPostReboot = Get-AgyPropertyValue $RawConfig "pendingPostRebootMount" $null
    if ($null -ne $rawPostReboot) {
        $rawDriveLetter = Get-AgyPropertyValue $rawPostReboot "driveLetter" $null
        $normDriveLetter = $null
        if ($null -ne $rawDriveLetter) {
            $dlTrim = ([string]$rawDriveLetter).Trim()
            if ($dlTrim -match '^[A-Za-z]$') {
                $dlUpper = $dlTrim.ToUpperInvariant()
                if ($dlUpper -ne "C") {
                    $normDriveLetter = $dlUpper
                }
            }
        }

        if ($null -eq $normDriveLetter) {
            $merged["pendingPostRebootMount"] = $null
        }
        else {
            $rawPrevDriveLetter = Get-AgyPropertyValue $rawPostReboot "previousDriveLetter" $null
            $normPrevDriveLetter = $null
            if ($null -ne $rawPrevDriveLetter) {
                $prevTrim = ([string]$rawPrevDriveLetter).Trim()
                if ($prevTrim -match '^[A-Za-z]$') {
                    $prevUpper = $prevTrim.ToUpperInvariant()
                    if ($prevUpper -ne "C") {
                        $normPrevDriveLetter = $prevUpper
                    }
                }
            }

            $prm = [ordered]@{
                driveLetter         = $normDriveLetter
                previousDriveLetter = $normPrevDriveLetter
                sizeGB              = Get-AgyPropertyValue $rawPostReboot "sizeGB" $defaults.volume.sizeGB
                dynamic             = [bool](Get-AgyPropertyValue $rawPostReboot "dynamic" $defaults.volume.dynamic)
                blockSizeExp        = Get-AgyPropertyValue $rawPostReboot "blockSizeExp" $defaults.volume.blockSizeExp
                label               = [string](Get-AgyPropertyValue $rawPostReboot "label" $defaults.volume.label)
                defenderExclusion   = [bool](Get-AgyPropertyValue $rawPostReboot "defenderExclusion" $defaults.volume.defenderExclusion)
                createdAt           = Get-AgyPropertyValue $rawPostReboot "createdAt" $null
            }
            $merged["pendingPostRebootMount"] = $prm
        }
    }
    else {
        $merged["pendingPostRebootMount"] = $null
    }

    $rawVol = Get-AgyPropertyValue $RawConfig "volume" $null
    $vol = [ordered]@{}
    foreach ($k in $defaults.volume.Keys) {
        $v = Get-AgyPropertyValue $rawVol $k $defaults.volume[$k]
        if ($null -eq $v -and ($k -in @("sizeGB", "dynamic", "blockSizeExp", "fileSystem", "label", "defenderExclusion"))) {
            $v = $defaults.volume[$k]
        }
        $vol[$k] = $v
    }
    $merged["volume"] = $vol

    $rawBuild = Get-AgyPropertyValue $RawConfig "build" $null
    $parseIntInRange = {
        param([object]$RawVal, [int]$MinVal, [int]$MaxVal)
        if ($null -ne $RawVal -and -not ($RawVal -is [bool]) -and -not ($RawVal -is [char])) {
            $rawStr = [string]$RawVal
            if (-not [string]::IsNullOrWhiteSpace($rawStr)) {
                $parsedDbl = 0.0
                if ([double]::TryParse($rawStr, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsedDbl)) {
                    if (-not [double]::IsNaN($parsedDbl) -and -not [double]::IsInfinity($parsedDbl) -and $parsedDbl -ge $MinVal -and $parsedDbl -le $MaxVal) {
                        $parsedInt = [int]$parsedDbl
                        if ([double]$parsedInt -eq $parsedDbl) {
                            return [Nullable[int]]$parsedInt
                        }
                    }
                }
            }
        }
        return [Nullable[int]]$null
    }
    $bld = [ordered]@{}
    foreach ($k in $defaults.build.Keys) {
        if ($k -eq "extraDefaultBuildDirs") {
            $rawExtras = Get-AgyPropertyValue $rawBuild $k @()
            $arr = @(
                foreach ($item in @($rawExtras)) {
                    if ($null -ne $item -and (-not [string]::IsNullOrWhiteSpace([string]$item))) {
                        [string]$item
                    }
                }
            )
            $bld[$k] = [string[]]$arr
        }
        elseif ($k -eq "lowSpaceWarnPct") {
            $rawPct = Get-AgyPropertyValue $rawBuild $k $null
            $parsedPct = & $parseIntInRange $rawPct 5 20
            $bld[$k] = if ($null -ne $parsedPct) { [int]$parsedPct } else { [int]$defaults.build[$k] }
        }
        elseif ($k -eq "vmWarmupTargetMB") {
            $rawTarget = Get-AgyPropertyValue $rawBuild $k $null
            $parsedTarget = & $parseIntInRange $rawTarget 256 65536
            $bld[$k] = if ($null -ne $parsedTarget) { [int]$parsedTarget } else { [int]$defaults.build[$k] }
        }
        elseif ($k -eq "vmWarmupMinMB") {
            $rawMin = Get-AgyPropertyValue $rawBuild $k $null
            $parsedMin = & $parseIntInRange $rawMin 256 65536
            $bld[$k] = if ($null -ne $parsedMin) { [int]$parsedMin } else { [int]$defaults.build[$k] }
        }
        else {
            $v = Get-AgyPropertyValue $rawBuild $k $defaults.build[$k]
            if ($null -eq $v) {
                $v = $defaults.build[$k]
            }
            $bld[$k] = $v
        }
    }
    if ([int]$bld["vmWarmupMinMB"] -gt [int]$bld["vmWarmupTargetMB"]) {
        $bld["vmWarmupMinMB"] = [int]$bld["vmWarmupTargetMB"]
    }
    $merged["build"] = $bld

    return $merged
}
# END SYNC-INVARIANT [SYNC-CRB-CONFIG-PARITY]

function Read-CrbConfig {
    [CmdletBinding()]
    param()

    $configPath = Get-CrbConfigPath
    if (-not [System.IO.File]::Exists($configPath)) {
        return Get-DefaultCrbConfig
    }

    $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
    $rawText = [System.IO.File]::ReadAllText($configPath, $utf8Strict)
    if ([string]::IsNullOrWhiteSpace($rawText)) {
        throw "Configuration file '$configPath' is empty."
    }

    try {
        $parsed = $rawText | ConvertFrom-Json
    }
    catch {
        throw "Failed to parse configuration file '$configPath': $($_.Exception.Message)"
    }

    if ($null -eq $parsed) {
        throw "Configuration file '$configPath' parsed to null."
    }

    return (ConvertTo-NormalizedCrbConfig -RawConfig $parsed)
}

function Read-CrbProjects {
    [CmdletBinding()]
    param()

    return Invoke-WithCrbMutex -MutexName $script:CrbProjectsMutexName -ScriptBlock {
        return (Read-CrbProjectsUnlocked)
    }
}

function Get-CrbProjectEntry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectKey
    )

    return Invoke-WithCrbMutex -MutexName $script:CrbProjectsMutexName -ScriptBlock {
        $store = Read-CrbProjectsUnlocked
        if ($store.projects.Contains($ProjectKey)) {
            return $store.projects[$ProjectKey]
        }
        return $null
    }
}

function Set-CrbProjectEntry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$ProjectContext,

        [Parameter(Mandatory = $true)]
        [string]$RamRoot,

        [Parameter(Mandatory = $false)]
        [string[]]$JunctionedDirs = @(),

        [Parameter(Mandatory = $false)]
        [string]$Stack = ""
    )

    $normRam = Resolve-RamDiskRoot -RamDiskRoot $RamRoot
    $cleanDirs = [string[]]@(
        foreach ($d in @($JunctionedDirs)) {
            if (-not [string]::IsNullOrWhiteSpace([string]$d)) {
                [string]$d
            }
        }
    )

    $gitCommonDirProp = $ProjectContext.PSObject.Properties["GitCommonDir"]
    $gitCommonDirVal = if (($null -ne $gitCommonDirProp) -and (-not [string]::IsNullOrWhiteSpace([string]$gitCommonDirProp.Value))) {
        [string]$gitCommonDirProp.Value
    }
    else {
        $null
    }

    return Invoke-WithCrbMutex -MutexName $script:CrbProjectsMutexName -ScriptBlock {
        $store = Read-CrbProjectsUnlocked
        $projects = $store.projects
        $key = [string]$ProjectContext.ProjectKey

        $histRoots = New-Object System.Collections.Generic.List[string]
        $seenRoots = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        [void]$seenRoots.Add($normRam)

        if ($projects.Contains($key)) {
            $existing = $projects[$key]
            $prevRam = Get-AgyPropertyValue $existing "ramRoot" $null
            if (-not [string]::IsNullOrWhiteSpace([string]$prevRam)) {
                try {
                    $prevNorm = Resolve-RamDiskRoot -RamDiskRoot ([string]$prevRam)
                    if ($seenRoots.Add($prevNorm)) {
                        $histRoots.Add($prevNorm)
                    }
                }
                catch {}
            }
            $prevHist = Get-AgyPropertyValue $existing "historicalRamRoots" @()
            foreach ($hr in @($prevHist)) {
                if (-not [string]::IsNullOrWhiteSpace([string]$hr)) {
                    try {
                        $hrNorm = Resolve-RamDiskRoot -RamDiskRoot ([string]$hr)
                        if ($seenRoots.Add($hrNorm)) {
                            $histRoots.Add($hrNorm)
                        }
                    }
                    catch {}
                }
            }
            if ([string]::IsNullOrWhiteSpace($Stack)) {
                $prevStack = Get-AgyPropertyValue $existing "stack" ""
                if (-not [string]::IsNullOrWhiteSpace([string]$prevStack)) {
                    $Stack = [string]$prevStack
                }
            }
            if ($null -eq $gitCommonDirVal) {
                $prevCommon = Get-AgyPropertyValue $existing "gitCommonDir" $null
                if (-not [string]::IsNullOrWhiteSpace([string]$prevCommon)) {
                    $gitCommonDirVal = [string]$prevCommon
                }
            }
        }

        $entry = [ordered]@{
            projectKey         = $key
            kind               = [string]$ProjectContext.Kind
            name               = [string]$ProjectContext.Name
            worktreeId         = $ProjectContext.WorktreeId
            sourcePath         = [string]$ProjectContext.ProjectRoot
            gitCommonDir       = $gitCommonDirVal
            ramRoot            = $normRam
            historicalRamRoots = [string[]]$histRoots.ToArray()
            junctionedDirs     = [string[]]$cleanDirs
            stack              = if ([string]::IsNullOrWhiteSpace($Stack)) { "Generic" } else { $Stack }
            lastSeenAt         = [DateTime]::UtcNow.ToString("o", [System.Globalization.CultureInfo]::InvariantCulture)
        }

        $projects[$key] = $entry
        $projectsPath = Get-CrbProjectsPath
        $json = $store | ConvertTo-Json -Depth 10
        Write-FileAtomicUtf8 -Path $projectsPath -Content ($json + "`n") -EnsureParentDir
        return $entry
    }
}

function Remove-CrbProjectEntry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectKey
    )

    return Invoke-WithCrbMutex -MutexName $script:CrbProjectsMutexName -ScriptBlock {
        $store = Read-CrbProjectsUnlocked
        if (-not $store.projects.Contains($ProjectKey)) {
            return $false
        }
        $store.projects.Remove($ProjectKey)
        $projectsPath = Get-CrbProjectsPath
        $json = $store | ConvertTo-Json -Depth 10
        Write-FileAtomicUtf8 -Path $projectsPath -Content ($json + "`n") -EnsureParentDir
        return $true
    }
}

# ==============================================================================
# RAMDisk Root Resolution & Base Layout
# ==============================================================================

function Resolve-RamDiskRoot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot
    )

    if ([string]::IsNullOrWhiteSpace($RamDiskRoot)) {
        throw "RamDiskRoot cannot be empty. Configure a RAMDisk or pass -RamDiskRoot explicitly."
    }

    return (Resolve-NormalizedPath -Path $RamDiskRoot)
}

function Resolve-ActiveRamConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$RamDiskRoot = ""
    )

    $cfg = Read-CrbConfig
    $bld = $cfg.build
    $vol = $cfg.volume

    if (-not [string]::IsNullOrWhiteSpace($RamDiskRoot)) {
        $normRam = Resolve-RamDiskRoot -RamDiskRoot $RamDiskRoot
        $driveRoot = [System.IO.Path]::GetPathRoot($normRam)
        $isMounted = [System.IO.Directory]::Exists($normRam)
        $isWritable = if ($isMounted) { Test-RamDiskAvailable -RamDiskRoot $normRam -CheckWritable $true } else { $false }
        $blockingReason = if (-not $isMounted) {
            "RAMDisk root '$normRam' does not exist or is not mounted."
        }
        elseif (-not $isWritable) {
            "RAMDisk root '$normRam' is not writable."
        }
        else {
            $null
        }

        return [pscustomobject]@{
            Config                = $cfg
            State                 = $cfg.state
            OwnershipMode         = $cfg.ownershipMode
            PendingJob            = $cfg.pendingJob
            IsOverride            = $true
            IsDormant             = $false
            IsActive              = ($null -eq $blockingReason)
            IsMounted             = $isMounted
            IsWritable            = $isWritable
            BlockingReason        = $blockingReason
            RamRoot               = $normRam
            DriveRoot             = $driveRoot
            CcacheEnabled         = [bool]$bld.ccacheEnabled
            CcacheMaxSizeMB       = [int]$bld.ccacheMaxSizeMB
            CcachePath            = [string]$bld.ccachePath
            LowSpaceWarnPct       = [int]$bld.lowSpaceWarnPct
            VmWarmupEnabled       = [bool]$bld.vmWarmupEnabled
            VmWarmupMinMB         = [int]$bld.vmWarmupMinMB
            VmWarmupTargetMB      = [int]$bld.vmWarmupTargetMB
            ExtraDefaultBuildDirs = [string[]]@($bld.extraDefaultBuildDirs)
        }
    }

    $state = [string]$cfg.state
    $pending = $cfg.pendingJob
    $isDormant = $false
    $isActive = $false
    $isMounted = $false
    $isWritable = $false
    $blockingReason = $null
    $ramRoot = $null
    $driveRoot = $null

    if ($null -ne $pending) {
        $actionName = Get-AgyPropertyValue $pending "action" "unknown"
        $blockingReason = "RAMDisk job '$actionName' is currently in progress."
    }
    elseif ($state -eq "dormant") {
        $isDormant = $true
    }
    elseif ($state -in @("reboot_required", "provisioning", "rebuilding", "unmounted")) {
        $blockingReason = "RAMDisk state is '$state'."
    }
    elseif ($state -eq "active") {
        $letter = [string]$vol.driveLetter
        if ([string]::IsNullOrWhiteSpace($letter) -or ($letter -notmatch '^[A-Za-z]$') -or ($letter.ToUpperInvariant() -eq "C")) {
            $blockingReason = "Configured RAMDisk driveLetter '$letter' is invalid."
        }
        else {
            $driveUpper = $letter.ToUpperInvariant()
            $driveRoot = "${driveUpper}:\"
            try {
                $sub = Resolve-AgyTestSafeRootSubfolder -RootSubfolder ([string]$bld.rootSubfolder)
                $ramRoot = if ([string]::IsNullOrEmpty($sub)) { $driveRoot } else { Join-CrbPath $driveRoot $sub }
                $isMounted = [System.IO.Directory]::Exists($driveRoot)
                if (-not $isMounted) {
                    $blockingReason = "Configured RAMDisk '$driveRoot' is not mounted."
                }
                else {
                    $probeTarget = if ([System.IO.Directory]::Exists($ramRoot)) { $ramRoot } else { $driveRoot }
                    $isWritable = Test-RamDiskAvailable -RamDiskRoot $probeTarget -CheckWritable $true
                    if (-not $isWritable) {
                        $blockingReason = "Configured RAMDisk '$ramRoot' is not writable."
                    }
                    else {
                        $isActive = $true
                    }
                }
            }
            catch {
                $blockingReason = "Configured rootSubfolder is invalid: $($_.Exception.Message)"
            }
        }
    }
    else {
        $blockingReason = "Unknown RAMDisk state '$state'."
    }

    return [pscustomobject]@{
        Config                = $cfg
        State                 = $state
        OwnershipMode         = $cfg.ownershipMode
        PendingJob            = $pending
        IsOverride            = $false
        IsDormant             = $isDormant
        IsActive              = $isActive
        IsMounted             = $isMounted
        IsWritable            = $isWritable
        BlockingReason        = $blockingReason
        RamRoot               = $ramRoot
        DriveRoot             = $driveRoot
        CcacheEnabled         = [bool]$bld.ccacheEnabled
        CcacheMaxSizeMB       = [int]$bld.ccacheMaxSizeMB
        CcachePath            = [string]$bld.ccachePath
        LowSpaceWarnPct       = [int]$bld.lowSpaceWarnPct
        VmWarmupEnabled       = [bool]$bld.vmWarmupEnabled
        VmWarmupMinMB         = [int]$bld.vmWarmupMinMB
        VmWarmupTargetMB      = [int]$bld.vmWarmupTargetMB
        ExtraDefaultBuildDirs = [string[]]@($bld.extraDefaultBuildDirs)
    }
}

function Test-RamDiskAvailable {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot,

        [Parameter(Mandatory = $false)]
        [bool]$CheckWritable = $true
    )

    try {
        $normRoot = Resolve-RamDiskRoot -RamDiskRoot $RamDiskRoot
        if (-not [System.IO.Directory]::Exists($normRoot)) {
            return $false
        }
        if (-not $CheckWritable) {
            return $true
        }

        $probePath = Join-CrbPath $normRoot (".crb-probe-" + [Guid]::NewGuid().ToString("N"))
        [void][System.IO.Directory]::CreateDirectory($probePath)
        [System.IO.Directory]::Delete($probePath, $false)
        return $true
    }
    catch {
        return $false
    }
}

function Get-RamDiskFreeBytes {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot
    )

    try {
        $normRoot = Resolve-RamDiskRoot -RamDiskRoot $RamDiskRoot
        if (-not [System.IO.Directory]::Exists($normRoot)) {
            return $null
        }
        $pathRoot = [System.IO.Path]::GetPathRoot($normRoot)
        if ([string]::IsNullOrWhiteSpace($pathRoot)) {
            return $null
        }
        $drive = New-Object System.IO.DriveInfo($pathRoot)
        if (-not $drive.IsReady) {
            return $null
        }
        return [int64]$drive.AvailableFreeSpace
    }
    catch {
        return $null
    }
}

# SYNC-INVARIANT [SYNC-CRB-CONFIG-PARITY]: Mirror of CRB/sidecars/manager/config.mjs:ensureRamRootLayout. Keep both implementations in sync.
function Initialize-RamDiskBaseLayout {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot,

        [Parameter(Mandatory = $false)]
        [int]$CcacheMaxSizeMB = 2048
    )

    $normRoot = Resolve-RamDiskRoot -RamDiskRoot $RamDiskRoot
    $driveRoot = [System.IO.Path]::GetPathRoot($normRoot)

    if (-not [System.IO.Directory]::Exists($normRoot)) {
        # Allow auto-creating rootSubfolder when a dedicated non-C: RAMDisk drive root is mounted and writable.
        if ((-not [string]::IsNullOrWhiteSpace($driveRoot)) -and
            (-not $driveRoot.Equals("C:\", [System.StringComparison]::OrdinalIgnoreCase)) -and
            (-not $normRoot.Equals($driveRoot, [System.StringComparison]::OrdinalIgnoreCase)) -and
            (Test-RamDiskAvailable -RamDiskRoot $driveRoot -CheckWritable $true)) {
            [System.IO.Directory]::CreateDirectory($normRoot) | Out-Null
        }
        else {
            throw "RAMDisk root '$normRoot' is not mounted or not writable."
        }
    }

    if (-not (Test-RamDiskAvailable -RamDiskRoot $normRoot -CheckWritable $true)) {
        throw "RAMDisk root '$normRoot' is not mounted or not writable."
    }

    $userTempDir = Get-CrbUserTempDir -RamDiskRoot $normRoot
    $userTestsDir = Get-AgyTestUserTestsDir -RamDiskRoot $normRoot
    $sharedTempDir = Join-CrbPath $normRoot "temp"
    $testsDir = Join-CrbPath $normRoot "tests"
    $testLocksDir = Join-CrbPath $testsDir ".locks"
    $hardenedSharedDirs = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    [void]$hardenedSharedDirs.Add($sharedTempDir)
    [void]$hardenedSharedDirs.Add($testsDir)
    [void]$hardenedSharedDirs.Add($testLocksDir)

    $dirs = @(
        (Join-CrbPath $normRoot "builds"),
        (Join-CrbPath $normRoot "cache"),
        (Join-CrbPath $normRoot "cache\ccache"),
        (Join-CrbPath $normRoot "cache\sccache"),
        (Join-CrbPath $normRoot "cache\go-build"),
        (Join-CrbPath $normRoot "cache\deps"),
        (Join-CrbPath $normRoot "cache\deps\pio-libdeps"),
        (Join-CrbPath $normRoot "plugins"),
        $sharedTempDir,
        $userTempDir,
        (Join-CrbPath $userTempDir "ccache"),
        $testsDir,
        $testLocksDir,
        $userTestsDir
    )

    foreach ($d in $dirs) {
        $isHardenedShared = $hardenedSharedDirs.Contains($d)
        try {
            if (-not [System.IO.Directory]::Exists($d)) {
                [System.IO.Directory]::CreateDirectory($d) | Out-Null
            }
        }
        catch [System.UnauthorizedAccessException] {
            if (-not $isHardenedShared) {
                throw
            }
        }
    }

    if (-not (Test-Path -LiteralPath "Function:\Sync-CcacheConfig")) {
        $ccacheLib = Join-CrbPath $PSScriptRoot "CrbCcache.ps1"
        if ([System.IO.File]::Exists($ccacheLib)) {
            . $ccacheLib
        }
    }
    Sync-CcacheConfig -RamDiskRoot $normRoot -CcacheMaxSizeMB $CcacheMaxSizeMB | Out-Null
    return $normRoot
}
# END SYNC-INVARIANT [SYNC-CRB-CONFIG-PARITY]
