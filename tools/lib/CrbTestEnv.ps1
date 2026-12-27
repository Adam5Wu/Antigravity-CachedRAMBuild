#Requires -Version 5.1
Set-StrictMode -Version Latest

# ==============================================================================
# CRB <RamRoot>\tests\ Ephemeral Test Scratch & Lock Lifecycle Helpers
# ==============================================================================

function Get-CrbUserTestsDir {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Username = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$UserSid = ''
    )

    $normRam = Resolve-NormalizedPath -Path $RamDiskRoot
    $keyParams = @{}
    if ($PSBoundParameters.ContainsKey('Username')) { $keyParams['Username'] = $Username }
    if ($PSBoundParameters.ContainsKey('UserSid')) { $keyParams['UserSid'] = $UserSid }
    $userKey = Get-SanitizedCrbUserKey @keyParams
    return (Join-CrbPath (Join-CrbPath $normRam "tests") $userKey)
}

function Get-CrbTestLocksDir {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot
    )

    $normRam = Resolve-NormalizedPath -Path $RamDiskRoot
    return (Join-CrbPath (Join-CrbPath $normRam "tests") ".locks")
}

function Get-SafeCrbTestProjectName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$ProjectName = ""
    )

    $raw = if ([string]::IsNullOrWhiteSpace($ProjectName)) {
        $loc = Get-Location
        $locPath = if (($null -ne $loc) -and (-not [string]::IsNullOrWhiteSpace($loc.ProviderPath))) {
            $loc.ProviderPath
        }
        elseif ($null -ne $loc) {
            $loc.Path
        }
        else {
            ""
        }
        if ([string]::IsNullOrWhiteSpace($locPath)) { "" } else { Split-Path -Leaf $locPath }
    }
    else {
        $ProjectName
    }

    if ([string]::IsNullOrWhiteSpace($raw)) {
        return "test"
    }

    $clean = [regex]::Replace($raw.Trim(), '[^A-Za-z0-9._-]+', '_')
    $clean = [regex]::Replace($clean, '^[._]+|[._]+$', '')
    if ($clean.Length -gt 64) {
        $clean = $clean.Substring(0, 64)
        $clean = [regex]::Replace($clean, '^[._]+|[._]+$', '')
    }

    if ([string]::IsNullOrWhiteSpace($clean) -or $clean -eq "." -or $clean -eq ".." -or ($clean -match '^\.+$')) {
        return "test"
    }

    $stem = ($clean.Split('.', 2))[0]
    if ($stem -imatch '^(?:con|prn|aux|nul|com[1-9]|lpt[1-9])$') {
        return "test"
    }

    return $clean
}

function Test-CrbTestDirectoryNonReparse {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $false)]
        [switch]$RequireExists
    )

    if (-not [System.IO.Directory]::Exists($Path)) {
        return (-not $RequireExists)
    }

    try {
        $attrs = [System.IO.File]::GetAttributes($Path)
        if (($attrs -band [System.IO.FileAttributes]::Directory) -eq 0) {
            return $false
        }
        if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            return $false
        }
        return $true
    }
    catch {
        return $false
    }
}

function Resolve-CrbTestConfigTarget {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$RamDiskRoot = ""
    )

    if (-not [string]::IsNullOrWhiteSpace($RamDiskRoot)) {
        $ramCfg = Resolve-ActiveRamConfig -RamDiskRoot $RamDiskRoot
        if (-not $ramCfg.IsActive) {
            return [pscustomobject]@{
                Available      = $false
                IsOverride     = $true
                RamRoot        = $ramCfg.RamRoot
                DriveRoot      = $ramCfg.DriveRoot
                BlockingReason = $ramCfg.BlockingReason
            }
        }
        return [pscustomobject]@{
            Available      = $true
            IsOverride     = $true
            RamRoot        = $ramCfg.RamRoot
            DriveRoot      = $ramCfg.DriveRoot
            BlockingReason = $null
        }
    }

    $configPath = Get-CrbConfigPath
    if (-not [System.IO.File]::Exists($configPath)) {
        return [pscustomobject]@{
            Available      = $false
            IsOverride     = $false
            RamRoot        = $null
            DriveRoot      = $null
            BlockingReason = "crb-config-missing"
        }
    }

    $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
    $raw = [System.IO.File]::ReadAllText($configPath, $utf8Strict)
    if ([string]::IsNullOrWhiteSpace($raw)) {
        return [pscustomobject]@{
            Available      = $false
            IsOverride     = $false
            RamRoot        = $null
            DriveRoot      = $null
            BlockingReason = "crb-config-empty"
        }
    }

    $cfg = $raw | ConvertFrom-Json
    if ($null -eq $cfg) {
        return [pscustomobject]@{
            Available      = $false
            IsOverride     = $false
            RamRoot        = $null
            DriveRoot      = $null
            BlockingReason = "crb-config-null"
        }
    }

    $schemaVer = Get-CrbJsonPropertyValue $cfg "schemaVersion" $null
    if ($null -eq $schemaVer -or ([int]$schemaVer -ne 1)) {
        return [pscustomobject]@{
            Available      = $false
            IsOverride     = $false
            RamRoot        = $null
            DriveRoot      = $null
            BlockingReason = "crb-config-unsupported-schema"
        }
    }

    $state = [string](Get-CrbJsonPropertyValue $cfg "state" "")
    if ($state -ne "active") {
        return [pscustomobject]@{
            Available      = $false
            IsOverride     = $false
            RamRoot        = $null
            DriveRoot      = $null
            BlockingReason = "crb-state-$state"
        }
    }

    $pending = Get-CrbJsonPropertyValue $cfg "pendingJob" $null
    if ($null -ne $pending) {
        return [pscustomobject]@{
            Available      = $false
            IsOverride     = $false
            RamRoot        = $null
            DriveRoot      = $null
            BlockingReason = "crb-pending-job"
        }
    }

    $vol = Get-CrbJsonPropertyValue $cfg "volume" $null
    $driveLetter = [string](Get-CrbJsonPropertyValue $vol "driveLetter" "")
    if ([string]::IsNullOrWhiteSpace($driveLetter) -or ($driveLetter.Trim() -notmatch '^[A-Za-z]$')) {
        return [pscustomobject]@{
            Available      = $false
            IsOverride     = $false
            RamRoot        = $null
            DriveRoot      = $null
            BlockingReason = "crb-invalid-drive-letter"
        }
    }

    $driveUpper = $driveLetter.Trim().ToUpperInvariant()
    if ($driveUpper -eq "C") {
        return [pscustomobject]@{
            Available      = $false
            IsOverride     = $false
            RamRoot        = $null
            DriveRoot      = $null
            BlockingReason = "crb-drive-c-forbidden"
        }
    }

    $bld = Get-CrbJsonPropertyValue $cfg "build" $null
    $rawSub = Get-CrbJsonPropertyValue $bld "rootSubfolder" ""
    if (($null -ne $rawSub) -and (-not ($rawSub -is [string]))) {
        return [pscustomobject]@{
            Available      = $false
            IsOverride     = $false
            RamRoot        = $null
            DriveRoot      = $null
            BlockingReason = "crb-invalid-root-subfolder"
        }
    }

    $sub = Resolve-SafeRootSubfolder -RootSubfolder ([string]$rawSub)
    $driveRoot = "${driveUpper}:\"
    $ramRoot = if ([string]::IsNullOrEmpty($sub)) { $driveRoot } else { Join-CrbPath $driveRoot $sub }

    return [pscustomobject]@{
        Available      = $true
        IsOverride     = $false
        RamRoot        = $ramRoot
        DriveRoot      = $driveRoot
        BlockingReason = $null
    }
}

function Get-CrbTestLocksSnapshot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$LocksDir
    )

    $liveLocks = New-Object System.Collections.Generic.List[object]
    $deadLockFiles = New-Object System.Collections.Generic.List[string]
    $hasUnresolvedTestLocks = $false

    if (-not (Test-CrbTestDirectoryNonReparse -Path $LocksDir -RequireExists)) {
        return [pscustomobject]@{
            LiveLocks              = @()
            DeadLockFiles          = @()
            HasUnresolvedTestLocks = $false
        }
    }

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $dirInfo = New-Object System.IO.DirectoryInfo($LocksDir)
    $files = @()
    try {
        $files = @($dirInfo.GetFiles("*.json"))
    }
    catch {
        return [pscustomobject]@{
            LiveLocks              = @()
            DeadLockFiles          = @()
            HasUnresolvedTestLocks = $true
        }
    }

    foreach ($file in $files) {
        if ($file.Name -match '\.tmp\.') {
            continue
        }

        $lockPid = 0
        $lockStartFt = $null
        $lockKind = "test"
        $lockNonce = $null
        $lockProject = $null
        $lockUserKey = $null
        $lockRunDir = $null
        $lockStartedAt = $null
        $parsedOk = $false

        try {
            $raw = [System.IO.File]::ReadAllText($file.FullName, $utf8NoBom)
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                $obj = $raw | ConvertFrom-Json
                if ($null -ne $obj) {
                    $pVal = Get-CrbJsonPropertyValue $obj "pid" $null
                    $ftVal = Get-CrbJsonPropertyValue $obj "startFileTimeUtc" $null
                    if (($null -ne $pVal) -and (-not [string]::IsNullOrWhiteSpace([string]$ftVal))) {
                        $lockPid = [int]$pVal
                        $lockStartFt = [string]$ftVal
                        $kVal = Get-CrbJsonPropertyValue $obj "kind" "test"
                        if (-not [string]::IsNullOrWhiteSpace([string]$kVal)) {
                            $lockKind = [string]$kVal
                        }
                        $nVal = Get-CrbJsonPropertyValue $obj "nonce" $null
                        if (-not [string]::IsNullOrWhiteSpace([string]$nVal)) {
                            $lockNonce = [string]$nVal
                        }
                        $projVal = Get-CrbJsonPropertyValue $obj "project" $null
                        if (-not [string]::IsNullOrWhiteSpace([string]$projVal)) {
                            $lockProject = [string]$projVal
                        }
                        $ukVal = Get-CrbJsonPropertyValue $obj "userKey" $null
                        if (-not [string]::IsNullOrWhiteSpace([string]$ukVal)) {
                            $lockUserKey = [string]$ukVal
                        }
                        $rdVal = Get-CrbJsonPropertyValue $obj "runDir" $null
                        if (-not [string]::IsNullOrWhiteSpace([string]$rdVal)) {
                            $lockRunDir = [string]$rdVal
                        }
                        $lockStartedAt = Get-CrbJsonPropertyValue $obj "startedAt" $null
                        $parsedOk = $true
                    }
                }
            }
        }
        catch {
            $parsedOk = $false
        }

        if (-not $parsedOk) {
            if ($file.Name -match '^(\d+)-(\d+)-(build|shell|test)-([0-9a-f]{8})\.json$') {
                try {
                    $lockPid = [int]$Matches[1]
                    $lockStartFt = [string]$Matches[2]
                    $lockKind = [string]$Matches[3]
                    $lockNonce = [string]$Matches[4]
                    $lockRunDir = $null
                }
                catch {
                    $hasUnresolvedTestLocks = $true
                    continue
                }
            }
            elseif ($file.Name -match '^(\d+)-(\d+)\.json$') {
                try {
                    $lockPid = [int]$Matches[1]
                    $lockStartFt = [string]$Matches[2]
                    $lockRunDir = $null
                }
                catch {
                    $hasUnresolvedTestLocks = $true
                    continue
                }
            }
            else {
                $hasUnresolvedTestLocks = $true
                continue
            }
        }

        if ($lockPid -le 0 -or [string]::IsNullOrWhiteSpace($lockStartFt) -or ($lockStartFt -notmatch '^\d+$')) {
            $deadLockFiles.Add($file.FullName)
            continue
        }

        $procInfo = Get-ProcessLivenessInfo -ProcessId $lockPid
        $isAlive = $false
        $isUnverified = $false
        if ($procInfo.Alive) {
            if ($procInfo.Unverified -or [string]::IsNullOrWhiteSpace($procInfo.StartFileTimeUtc)) {
                $isAlive = $true
                $isUnverified = $true
            }
            elseif ($procInfo.StartFileTimeUtc -ceq $lockStartFt) {
                $isAlive = $true
            }
        }

        if ($isAlive) {
            if ([string]::IsNullOrWhiteSpace($lockRunDir)) {
                $hasUnresolvedTestLocks = $true
            }
            $liveLocks.Add([pscustomobject]@{
                LockPath         = $file.FullName
                FileName         = $file.Name
                Pid              = $lockPid
                StartFileTimeUtc = $lockStartFt
                Kind             = $lockKind
                Nonce            = $lockNonce
                Project          = $lockProject
                UserKey          = $lockUserKey
                RunDir           = $lockRunDir
                StartedAt        = $lockStartedAt
                Unverified       = $isUnverified
            })
        }
        else {
            $deadLockFiles.Add($file.FullName)
        }
    }

    return [pscustomobject]@{
        LiveLocks              = $liveLocks.ToArray()
        DeadLockFiles          = $deadLockFiles.ToArray()
        HasUnresolvedTestLocks = $hasUnresolvedTestLocks
    }
}

function Get-CrbTestLocks {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot
    )

    $locksDir = Get-CrbTestLocksDir -RamDiskRoot $RamDiskRoot
    $snap = Get-CrbTestLocksSnapshot -LocksDir $locksDir
    return @($snap.LiveLocks)
}

function Invoke-PruneDeadCrbTestRuns {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$RamDiskRoot = "",

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$UserTestsDir = "",

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$LocksDir = ""
    )

    $effUserTestsDir = $UserTestsDir
    $effLocksDir = $LocksDir
    if (-not [string]::IsNullOrWhiteSpace($RamDiskRoot)) {
        if ([string]::IsNullOrWhiteSpace($effUserTestsDir)) {
            $effUserTestsDir = Get-CrbUserTestsDir -RamDiskRoot $RamDiskRoot
        }
        if ([string]::IsNullOrWhiteSpace($effLocksDir)) {
            $effLocksDir = Get-CrbTestLocksDir -RamDiskRoot $RamDiskRoot
        }
    }

    if ([string]::IsNullOrWhiteSpace($effUserTestsDir) -or [string]::IsNullOrWhiteSpace($effLocksDir)) {
        return [pscustomobject]@{
            PrunedLocks            = 0
            PrunedDirs             = 0
            HasUnresolvedTestLocks = $false
        }
    }

    if (-not (Test-CrbTestDirectoryNonReparse -Path $effUserTestsDir -RequireExists)) {
        return [pscustomobject]@{
            PrunedLocks            = 0
            PrunedDirs             = 0
            HasUnresolvedTestLocks = $false
        }
    }
    if (-not (Test-CrbTestDirectoryNonReparse -Path $effLocksDir -RequireExists)) {
        return [pscustomobject]@{
            PrunedLocks            = 0
            PrunedDirs             = 0
            HasUnresolvedTestLocks = $false
        }
    }

    # Step A: Enumerate candidate run directories FIRST
    $candidates = New-Object System.Collections.Generic.List[object]
    $userDirInfo = New-Object System.IO.DirectoryInfo($effUserTestsDir)
    foreach ($sub in $userDirInfo.GetDirectories()) {
        $candidates.Add([pscustomobject]@{
            Name             = $sub.Name
            FullName         = $sub.FullName
            LastWriteTimeUtc = $sub.LastWriteTimeUtc
            IsReparse        = (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)
        })
    }

    # Step B: Read all lock files in tests\.locks\* and verify liveness
    $snap = Get-CrbTestLocksSnapshot -LocksDir $effLocksDir
    $liveRunDirs = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($lk in @($snap.LiveLocks)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$lk.RunDir)) {
            [void]$liveRunDirs.Add([string]$lk.RunDir)
        }
    }

    # Step C: Prune confirmed-dead lock files owned by current user
    $prunedLocks = 0
    foreach ($deadFile in @($snap.DeadLockFiles)) {
        try {
            if ([System.IO.File]::Exists($deadFile)) {
                [System.IO.File]::Delete($deadFile)
                $prunedLocks++
            }
        }
        catch [System.UnauthorizedAccessException] {}
        catch {}
    }

    # Step D: Fail-closed if any unresolved test locks exist
    if ($snap.HasUnresolvedTestLocks) {
        return [pscustomobject]@{
            PrunedLocks            = $prunedLocks
            PrunedDirs             = 0
            HasUnresolvedTestLocks = $true
        }
    }

    $prunedDirs = 0
    $cutoffUtc = [DateTime]::UtcNow.AddSeconds(-10)
    foreach ($cand in $candidates) {
        if ($cand.IsReparse) {
            continue
        }
        if ($liveRunDirs.Contains($cand.Name)) {
            continue
        }
        if ($cand.LastWriteTimeUtc -ge $cutoffUtc) {
            continue
        }
        try {
            Remove-DirectoryTreeSafe -Path $cand.FullName
            $prunedDirs++
        }
        catch {}
    }

    return [pscustomobject]@{
        PrunedLocks            = $prunedLocks
        PrunedDirs             = $prunedDirs
        HasUnresolvedTestLocks = $false
    }
}

function Enter-CrbTestRamScratch {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$ProjectName = "",

        [Parameter(Mandatory = $false)]
        [ValidateRange(1, 1048576)]
        [int]$MinFreeMB = 1024,

        [Parameter(Mandatory = $false)]
        [switch]$NoRamTemp,

        [Parameter(Mandatory = $false)]
        [switch]$CiOnly,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$RamDiskRoot = "",

        [Parameter(Mandatory = $false)]
        [switch]$Quiet
    )

    if ($env:AGY_TEST_RAM_SCRATCH_ACTIVE -eq "1") {
        $reentrantFixed = if (-not [string]::IsNullOrWhiteSpace($env:CRB_TEST_FIXED_TEMP_DIR)) {
            $env:CRB_TEST_FIXED_TEMP_DIR
        }
        elseif (-not [string]::IsNullOrWhiteSpace($env:AGY_TEST_FIXED_TEMP_DIR)) {
            $env:AGY_TEST_FIXED_TEMP_DIR
        }
        else {
            $env:TEMP
        }
        return [pscustomobject]@{
            Active         = $false
            Reentrant      = $true
            TempDir        = $env:TEMP
            FixedTempDir   = $reentrantFixed
            RunDir         = $null
            LockPath       = $null
            RamRoot        = $null
            UserTestsDir   = $null
            LocksDir       = $null
            Project        = $null
            UserKey        = $null
            FallbackReason = "reentrant"
            SavedEnv       = $null
        }
    }

    $origTemp = if (-not [string]::IsNullOrWhiteSpace($env:TEMP)) {
        $env:TEMP
    }
    else {
        [System.IO.Path]::GetTempPath().TrimEnd('\')
    }
    $fixedCrbTemp = if (-not [string]::IsNullOrWhiteSpace($env:CRB_TEST_FIXED_TEMP_DIR)) {
        $env:CRB_TEST_FIXED_TEMP_DIR
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:AGY_TEST_FIXED_TEMP_DIR)) {
        $env:AGY_TEST_FIXED_TEMP_DIR
    }
    else {
        $origTemp
    }
    $fixedAgyTemp = if (-not [string]::IsNullOrWhiteSpace($env:AGY_TEST_FIXED_TEMP_DIR)) {
        $env:AGY_TEST_FIXED_TEMP_DIR
    }
    else {
        $fixedCrbTemp
    }

    $inactiveBase = {
        param([string]$Reason)
        [pscustomobject]@{
            Active         = $false
            Reentrant      = $false
            TempDir        = $origTemp
            FixedTempDir   = $fixedCrbTemp
            RunDir         = $null
            LockPath       = $null
            RamRoot        = $null
            UserTestsDir   = $null
            LocksDir       = $null
            Project        = $null
            UserKey        = $null
            FallbackReason = $Reason
            SavedEnv       = $null
        }
    }

    if ($NoRamTemp -or $CiOnly -or $env:CI -eq "true" -or $env:GITHUB_ACTIONS -eq "true") {
        return (& $inactiveBase "opted-out-or-ci")
    }

    $lockPath = $null
    $runDir = $null
    $createdRunDir = $false

    try {
        $resolvedCfg = Resolve-CrbTestConfigTarget -RamDiskRoot $RamDiskRoot
        if (-not $resolvedCfg.Available) {
            return (& $inactiveBase $resolvedCfg.BlockingReason)
        }

        $ramRoot = $resolvedCfg.RamRoot
        $driveRoot = $resolvedCfg.DriveRoot
        if ([string]::IsNullOrWhiteSpace($ramRoot) -or (-not [System.IO.Directory]::Exists($ramRoot))) {
            return (& $inactiveBase "ramroot-missing")
        }

        $driveInfo = New-Object System.IO.DriveInfo($driveRoot)
        if (-not $driveInfo.IsReady) {
            return (& $inactiveBase "drive-not-ready")
        }
        $minFreeBytes = [int64]$MinFreeMB * 1024L * 1024L
        if ([int64]$driveInfo.AvailableFreeSpace -lt $minFreeBytes) {
            return (& $inactiveBase "low-free-space")
        }

        $testsDir = Join-CrbPath $ramRoot "tests"
        if (-not (Test-CrbTestDirectoryNonReparse -Path $testsDir -RequireExists)) {
            return (& $inactiveBase "tests-dir-missing-or-reparse")
        }

        $locksDir = Join-CrbPath $testsDir ".locks"
        if (-not (Test-CrbTestDirectoryNonReparse -Path $locksDir -RequireExists)) {
            return (& $inactiveBase "locks-dir-missing-or-reparse")
        }

        $userKey = Get-SanitizedCrbUserKey
        $userTestsDir = Join-CrbPath $testsDir $userKey
        if ([System.IO.Directory]::Exists($userTestsDir)) {
            if (-not (Test-CrbTestDirectoryNonReparse -Path $userTestsDir -RequireExists)) {
                return (& $inactiveBase "user-tests-dir-reparse")
            }
        }
        else {
            [void][System.IO.Directory]::CreateDirectory($userTestsDir)
            if (-not (Test-CrbTestDirectoryNonReparse -Path $userTestsDir -RequireExists)) {
                return (& $inactiveBase "user-tests-dir-reparse")
            }
        }

        $procInfo = Get-ProcessLivenessInfo -ProcessId ([int]$PID)
        if ((-not $procInfo.Alive) -or $procInfo.Unverified -or [string]::IsNullOrWhiteSpace($procInfo.StartFileTimeUtc)) {
            return (& $inactiveBase "process-start-time-unavailable")
        }
        $startFt = [string]$procInfo.StartFileTimeUtc

        $safeProject = Get-SafeCrbTestProjectName -ProjectName $ProjectName
        $nonce8 = [Guid]::NewGuid().ToString("N").Substring(0, 8)
        $nonce6 = [Guid]::NewGuid().ToString("N").Substring(0, 6)
        $stamp = [DateTime]::UtcNow.ToString("yyyyMMdd-HHmmss", [System.Globalization.CultureInfo]::InvariantCulture)
        $runDirName = "$safeProject-$stamp-$nonce6"
        $runDir = Join-CrbPath $userTestsDir $runDirName
        $lockPath = Join-CrbPath $locksDir "$PID-$startFt-test-$nonce8.json"

        $lockPayload = ([ordered]@{
            pid              = [int]$PID
            startFileTimeUtc = $startFt
            kind             = "test"
            nonce            = $nonce8
            project          = $safeProject
            userKey          = $userKey
            runDir           = $runDirName
            startedAt        = [DateTime]::UtcNow.ToString("o", [System.Globalization.CultureInfo]::InvariantCulture)
        }) | ConvertTo-Json -Depth 4

        Write-TextFileAtomicUtf8NoBom -Path $lockPath -Content ($lockPayload + "`n")

        # Publish-then-check
        if ($resolvedCfg.IsOverride) {
            if ((-not (Test-CrbTestDirectoryNonReparse -Path $testsDir -RequireExists)) -or
                (-not (Test-CrbTestDirectoryNonReparse -Path $locksDir -RequireExists))) {
                if ([System.IO.File]::Exists($lockPath)) {
                    try { [System.IO.File]::Delete($lockPath) } catch {}
                }
                return (& $inactiveBase "ramroot-changed-after-lock")
            }
        }
        else {
            $postCfg = Resolve-CrbTestConfigTarget
            if ((-not $postCfg.Available) -or (-not $postCfg.RamRoot.Equals($ramRoot, [System.StringComparison]::OrdinalIgnoreCase))) {
                if ([System.IO.File]::Exists($lockPath)) {
                    try { [System.IO.File]::Delete($lockPath) } catch {}
                }
                return (& $inactiveBase "config-changed-after-lock")
            }
        }

        if (-not (Test-CrbTestDirectoryNonReparse -Path $userTestsDir -RequireExists)) {
            if ([System.IO.File]::Exists($lockPath)) {
                try { [System.IO.File]::Delete($lockPath) } catch {}
            }
            return (& $inactiveBase "user-tests-dir-became-reparse")
        }

        [void][System.IO.Directory]::CreateDirectory($runDir)
        $createdRunDir = $true
        if (-not (Test-CrbTestDirectoryNonReparse -Path $runDir -RequireExists)) {
            throw "Created test run directory '$runDir' is a reparse point."
        }

        Send-CrbIpcNotify -EventName "test-lock-change" -Payload @{
            project = $safeProject
            state   = "active"
        } | Out-Null

        $savedEnv = @{
            TEMP                        = [System.Environment]::GetEnvironmentVariable("TEMP", "Process")
            TMP                         = [System.Environment]::GetEnvironmentVariable("TMP", "Process")
            CRB_TEST_FIXED_TEMP_DIR     = [System.Environment]::GetEnvironmentVariable("CRB_TEST_FIXED_TEMP_DIR", "Process")
            AGY_TEST_FIXED_TEMP_DIR     = [System.Environment]::GetEnvironmentVariable("AGY_TEST_FIXED_TEMP_DIR", "Process")
            AGY_TEST_RAM_SCRATCH_ACTIVE = [System.Environment]::GetEnvironmentVariable("AGY_TEST_RAM_SCRATCH_ACTIVE", "Process")
            PYTHONDONTWRITEBYTECODE     = [System.Environment]::GetEnvironmentVariable("PYTHONDONTWRITEBYTECODE", "Process")
        }

        $env:TEMP = $runDir
        $env:TMP = $runDir
        $env:CRB_TEST_FIXED_TEMP_DIR = $fixedCrbTemp
        $env:AGY_TEST_FIXED_TEMP_DIR = $fixedAgyTemp
        $env:AGY_TEST_RAM_SCRATCH_ACTIVE = "1"
        $env:PYTHONDONTWRITEBYTECODE = "1"

        return [pscustomobject]@{
            Active         = $true
            Reentrant      = $false
            TempDir        = $runDir
            FixedTempDir   = $fixedCrbTemp
            RunDir         = $runDir
            LockPath       = $lockPath
            RamRoot        = $ramRoot
            UserTestsDir   = $userTestsDir
            LocksDir       = $locksDir
            Project        = $safeProject
            UserKey        = $userKey
            FallbackReason = $null
            SavedEnv       = $savedEnv
        }
    }
    catch {
        if ($createdRunDir -and (-not [string]::IsNullOrWhiteSpace($runDir))) {
            try { Remove-DirectoryTreeSafe -Path $runDir } catch {}
        }
        if (-not [string]::IsNullOrWhiteSpace($lockPath) -and [System.IO.File]::Exists($lockPath)) {
            try { [System.IO.File]::Delete($lockPath) } catch {}
        }
        if (-not $Quiet) {
            Write-Host "[cached-ram-build] Falling back to system TEMP: $($_.Exception.Message)" -ForegroundColor Yellow
        }
        return (& $inactiveBase ("error: " + $_.Exception.Message))
    }
}

function Exit-CrbTestRamScratch {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [object]$Handle = $null,

        [Parameter(Mandatory = $false)]
        [switch]$Quiet
    )

    if ($null -eq $Handle) {
        return
    }

    $isReentrant = [bool](Get-CrbJsonPropertyValue $Handle "Reentrant" $false)
    $isActive = [bool](Get-CrbJsonPropertyValue $Handle "Active" $false)
    if ($isReentrant -or (-not $isActive)) {
        return
    }

    $savedEnv = Get-CrbJsonPropertyValue $Handle "SavedEnv" $null
    if ($savedEnv -is [System.Collections.IDictionary]) {
        foreach ($key in $savedEnv.Keys) {
            $prev = $savedEnv[$key]
            if ($null -eq $prev) {
                [System.Environment]::SetEnvironmentVariable([string]$key, $null, "Process")
            }
            else {
                [System.Environment]::SetEnvironmentVariable([string]$key, [string]$prev, "Process")
            }
        }
    }

    $runDir = [string](Get-CrbJsonPropertyValue $Handle "RunDir" "")
    $lockPath = [string](Get-CrbJsonPropertyValue $Handle "LockPath" "")
    $userTestsDir = [string](Get-CrbJsonPropertyValue $Handle "UserTestsDir" "")
    $locksDir = [string](Get-CrbJsonPropertyValue $Handle "LocksDir" "")
    $project = [string](Get-CrbJsonPropertyValue $Handle "Project" "test")

    try {
        if (-not [string]::IsNullOrWhiteSpace($runDir) -and (Test-PathEntryExists -Path $runDir)) {
            Remove-DirectoryTreeSafe -Path $runDir
        }
    }
    catch {
        if (-not $Quiet) {
            Write-Host "[cached-ram-build] Non-fatal error deleting test run dir '$runDir': $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }

    try {
        if (-not [string]::IsNullOrWhiteSpace($lockPath) -and [System.IO.File]::Exists($lockPath)) {
            [System.IO.File]::Delete($lockPath)
        }
    }
    catch {
        if (-not $Quiet) {
            Write-Host "[cached-ram-build] Non-fatal error removing test lock '$lockPath': $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }

    try {
        if ((-not [string]::IsNullOrWhiteSpace($userTestsDir)) -and (-not [string]::IsNullOrWhiteSpace($locksDir))) {
            Invoke-PruneDeadCrbTestRuns -UserTestsDir $userTestsDir -LocksDir $locksDir | Out-Null
        }
    }
    catch {
        if (-not $Quiet) {
            Write-Host "[cached-ram-build] Non-fatal error during test orphan GC: $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }

    Send-CrbIpcNotify -EventName "test-lock-change" -Payload @{
        project = $project
        state   = "idle"
    } | Out-Null
}
