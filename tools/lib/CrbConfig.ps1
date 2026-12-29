#Requires -Version 5.1
Set-StrictMode -Version Latest

# ==============================================================================
# Persistent Stores (config.json / projects.json) & RAMDisk Root Helpers
# ==============================================================================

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
            vmWarmupTriggerMB     = 1024
            vmWarmupTargetMB      = 2048
            lowSpaceWarnPct       = 10
            generateManualReadme  = $true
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
    $stateVal = Get-CrbJsonPropertyValue $RawConfig "state" $defaults.state
    $merged["state"] = if ([string]::IsNullOrWhiteSpace([string]$stateVal)) { $defaults.state } else { [string]$stateVal }

    $ownerVal = Get-CrbJsonPropertyValue $RawConfig "ownershipMode" $defaults.ownershipMode
    $merged["ownershipMode"] = if ([string]::IsNullOrWhiteSpace([string]$ownerVal)) { $defaults.ownershipMode } else { [string]$ownerVal }

    $rawPending = Get-CrbJsonPropertyValue $RawConfig "pendingJob" $null
    if ($null -ne $rawPending) {
        $pj = [ordered]@{
            requestId         = Get-CrbJsonPropertyValue $rawPending "requestId" $null
            action            = Get-CrbJsonPropertyValue $rawPending "action" $null
            startedAt         = Get-CrbJsonPropertyValue $rawPending "startedAt" $null
            targetDriveLetter = Get-CrbJsonPropertyValue $rawPending "targetDriveLetter" $null
        }
        $scopeVal = Get-CrbJsonPropertyValue $rawPending "scope" $null
        if (-not [string]::IsNullOrWhiteSpace([string]$scopeVal)) {
            $pj["scope"] = [string]$scopeVal
        }
        $targetKeyVal = Get-CrbJsonPropertyValue $rawPending "targetKey" $null
        if (-not [string]::IsNullOrWhiteSpace([string]$targetKeyVal)) {
            $pj["targetKey"] = [string]$targetKeyVal
        }
        $merged["pendingJob"] = $pj
    }
    else {
        $merged["pendingJob"] = $null
    }

    $rawPostReboot = Get-CrbJsonPropertyValue $RawConfig "pendingPostRebootMount" $null
    if ($null -ne $rawPostReboot) {
        $rawDriveLetter = Get-CrbJsonPropertyValue $rawPostReboot "driveLetter" $null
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
            $rawPrevDriveLetter = Get-CrbJsonPropertyValue $rawPostReboot "previousDriveLetter" $null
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
                sizeGB              = Get-CrbJsonPropertyValue $rawPostReboot "sizeGB" $defaults.volume.sizeGB
                dynamic             = [bool](Get-CrbJsonPropertyValue $rawPostReboot "dynamic" $defaults.volume.dynamic)
                blockSizeExp        = Get-CrbJsonPropertyValue $rawPostReboot "blockSizeExp" $defaults.volume.blockSizeExp
                label               = [string](Get-CrbJsonPropertyValue $rawPostReboot "label" $defaults.volume.label)
                defenderExclusion   = [bool](Get-CrbJsonPropertyValue $rawPostReboot "defenderExclusion" $defaults.volume.defenderExclusion)
                createdAt           = Get-CrbJsonPropertyValue $rawPostReboot "createdAt" $null
            }
            $merged["pendingPostRebootMount"] = $prm
        }
    }
    else {
        $merged["pendingPostRebootMount"] = $null
    }

    $rawVol = Get-CrbJsonPropertyValue $RawConfig "volume" $null
    $vol = [ordered]@{}
    foreach ($k in $defaults.volume.Keys) {
        $v = Get-CrbJsonPropertyValue $rawVol $k $defaults.volume[$k]
        if ($null -eq $v -and ($k -in @("sizeGB", "dynamic", "blockSizeExp", "fileSystem", "label", "defenderExclusion"))) {
            $v = $defaults.volume[$k]
        }
        $vol[$k] = $v
    }
    $merged["volume"] = $vol

    $rawBuild = Get-CrbJsonPropertyValue $RawConfig "build" $null
    $bld = [ordered]@{}
    foreach ($k in $defaults.build.Keys) {
        if ($k -eq "extraDefaultBuildDirs") {
            $rawExtras = Get-CrbJsonPropertyValue $rawBuild $k @()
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
            $rawPct = Get-CrbJsonPropertyValue $rawBuild $k $null
            $normPct = $defaults.build[$k]
            if ($null -ne $rawPct -and -not ($rawPct -is [bool]) -and -not ($rawPct -is [char])) {
                $rawStr = [string]$rawPct
                if (-not [string]::IsNullOrWhiteSpace($rawStr)) {
                    $parsedDbl = 0.0
                    if ([double]::TryParse($rawStr, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$parsedDbl)) {
                        if (-not [double]::IsNaN($parsedDbl) -and -not [double]::IsInfinity($parsedDbl) -and $parsedDbl -ge 5 -and $parsedDbl -le 20) {
                            $parsedInt = [int]$parsedDbl
                            if ([double]$parsedInt -eq $parsedDbl) {
                                $normPct = $parsedInt
                            }
                        }
                    }
                }
            }
            $bld[$k] = $normPct
        }
        else {
            $v = Get-CrbJsonPropertyValue $rawBuild $k $defaults.build[$k]
            if ($null -eq $v) {
                $v = $defaults.build[$k]
            }
            $bld[$k] = $v
        }
    }
    $merged["build"] = $bld

    return $merged
}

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

function Read-CrbProjectsUnlocked {
    [CmdletBinding()]
    param()

    $projectsPath = Get-CrbProjectsPath
    $empty = [ordered]@{
        schemaVersion = 1
        projects      = [ordered]@{}
    }

    if (-not [System.IO.File]::Exists($projectsPath)) {
        return $empty
    }

    $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
    $rawText = [System.IO.File]::ReadAllText($projectsPath, $utf8Strict)
    if ([string]::IsNullOrWhiteSpace($rawText)) {
        return $empty
    }

    $parsed = $rawText | ConvertFrom-Json
    if ($null -eq $parsed) {
        return $empty
    }

    $resultProjects = [ordered]@{}
    $rawProjects = Get-CrbJsonPropertyValue $parsed "projects" $null
    if ($null -ne $rawProjects) {
        if ($rawProjects -is [System.Collections.IDictionary]) {
            foreach ($key in $rawProjects.Keys) {
                $resultProjects[[string]$key] = $rawProjects[$key]
            }
        }
        elseif ($rawProjects -is [System.Array]) {
            foreach ($item in $rawProjects) {
                $pk = Get-CrbJsonPropertyValue $item "projectKey" $null
                if (-not [string]::IsNullOrWhiteSpace([string]$pk)) {
                    $resultProjects[[string]$pk] = $item
                }
            }
        }
        else {
            foreach ($prop in $rawProjects.PSObject.Properties) {
                $resultProjects[$prop.Name] = $prop.Value
            }
        }
    }

    return [ordered]@{
        schemaVersion = 1
        projects      = $resultProjects
    }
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
            $prevRam = Get-CrbJsonPropertyValue $existing "ramRoot" $null
            if (-not [string]::IsNullOrWhiteSpace([string]$prevRam)) {
                try {
                    $prevNorm = Resolve-RamDiskRoot -RamDiskRoot ([string]$prevRam)
                    if ($seenRoots.Add($prevNorm)) {
                        $histRoots.Add($prevNorm)
                    }
                }
                catch {}
            }
            $prevHist = Get-CrbJsonPropertyValue $existing "historicalRamRoots" @()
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
                $prevStack = Get-CrbJsonPropertyValue $existing "stack" ""
                if (-not [string]::IsNullOrWhiteSpace([string]$prevStack)) {
                    $Stack = [string]$prevStack
                }
            }
            if ($null -eq $gitCommonDirVal) {
                $prevCommon = Get-CrbJsonPropertyValue $existing "gitCommonDir" $null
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
        Write-TextFileAtomicUtf8NoBom -Path $projectsPath -Content ($json + "`n")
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
        Write-TextFileAtomicUtf8NoBom -Path $projectsPath -Content ($json + "`n")
        return $true
    }
}

# ==============================================================================
# RAMDisk Root Resolution, Subfolder Validation & Base Layout
# ==============================================================================

function Resolve-SafeRootSubfolder {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$RootSubfolder = ""
    )

    if ($null -eq $RootSubfolder -or $RootSubfolder -eq "") {
        return ""
    }

    if ($RootSubfolder -match '\s') {
        throw "Invalid rootSubfolder '$RootSubfolder': whitespace is not allowed."
    }
    if ($RootSubfolder.Contains(':')) {
        throw "Invalid rootSubfolder '$RootSubfolder': drive letters and colons are not allowed."
    }
    if ($RootSubfolder.StartsWith('\') -or $RootSubfolder.StartsWith('/') -or $RootSubfolder.EndsWith('\') -or $RootSubfolder.EndsWith('/')) {
        throw "Invalid rootSubfolder '$RootSubfolder': leading/trailing slashes and UNC paths are not allowed."
    }

    $norm = $RootSubfolder.Replace('/', '\')
    if ($norm.Contains('\\')) {
        throw "Invalid rootSubfolder '$RootSubfolder': empty path segments are not allowed."
    }

    $segments = $norm.Split('\')
    if ($segments[0] -imatch '^(?:builds|cache|temp|plugins|tests)$') {
        throw "Invalid rootSubfolder '$RootSubfolder': '$($segments[0])' is a reserved top-level RAMDisk folder name."
    }

    foreach ($seg in $segments) {
        if ([string]::IsNullOrEmpty($seg) -or $seg -match '^\.+$') {
            throw "Invalid rootSubfolder '$RootSubfolder': empty, '.', '..', or dot-only segments are not allowed."
        }
        if ($seg -match '[\x00-\x1F<>:"|?*]' -or $seg.EndsWith('.')) {
            throw "Invalid rootSubfolder '$RootSubfolder': invalid Windows filename characters are not allowed."
        }
        $baseName = ($seg.Split('.', 2))[0]
        if ($baseName -imatch '^(?:con|prn|aux|nul|com[1-9]|lpt[1-9])$') {
            throw "Invalid rootSubfolder '$RootSubfolder': Windows reserved device name '$seg' is not allowed."
        }
    }

    return ($segments -join '\')
}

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
New-Alias -Name Normalize-RamDiskRoot -Value Resolve-RamDiskRoot -Scope Global -Force
New-Alias -Name Upsert-CrbProjectEntry -Value Set-CrbProjectEntry -Scope Global -Force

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
            VmWarmupTriggerMB     = [int]$bld.vmWarmupTriggerMB
            VmWarmupTargetMB      = [int]$bld.vmWarmupTargetMB
            GenerateManualReadme  = [bool]$bld.generateManualReadme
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
        $actionName = Get-CrbJsonPropertyValue $pending "action" "unknown"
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
                $sub = Resolve-SafeRootSubfolder -RootSubfolder ([string]$bld.rootSubfolder)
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
        VmWarmupTriggerMB     = [int]$bld.vmWarmupTriggerMB
        VmWarmupTargetMB      = [int]$bld.vmWarmupTargetMB
        GenerateManualReadme  = [bool]$bld.generateManualReadme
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

    if (-not (Test-Path -LiteralPath "Function:\Get-CrbUserTestsDir")) {
        $testEnvLib = Join-CrbPath $PSScriptRoot "CrbTestEnv.ps1"
        if ([System.IO.File]::Exists($testEnvLib)) {
            . $testEnvLib
        }
    }

    $userTempDir = Get-CrbUserTempDir -RamDiskRoot $normRoot
    $userTestsDir = if (Test-Path -LiteralPath "Function:\Get-CrbUserTestsDir") {
        Get-CrbUserTestsDir -RamDiskRoot $normRoot
    }
    else {
        Join-CrbPath (Join-CrbPath $normRoot "tests") (Get-SanitizedCrbUserKey)
    }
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
New-Alias -Name Ensure-RamDiskBaseLayout -Value Initialize-RamDiskBaseLayout -Scope Global -Force
