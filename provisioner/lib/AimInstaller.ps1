#Requires -Version 5.1
<#
.SYNOPSIS
    [HIGH-IL] Admin-only staging, verified AIM package extraction & installation,
    reparse-safe teardown, pnputil OEM INF cleanup, and driver-upgrade orchestration.
#>

function Assert-AdminOnlyStagingBase {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$CandidatePath = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$FallbackPath = '',

        [Parameter(Mandatory = $false)]
        [switch]$NoFallback
    )

    $candidate = if ([string]::IsNullOrWhiteSpace($CandidatePath)) {
        [System.IO.Path]::GetTempPath()
    }
    else {
        $CandidatePath
    }

    if (Test-AdminOnlyDirectoryAcl -Path $candidate) {
        $fullCandidate = [System.IO.Path]::GetFullPath($candidate)
        if ($fullCandidate.Length -gt 3) {
            $fullCandidate = $fullCandidate.TrimEnd('\')
        }
        return $fullCandidate
    }

    if ($NoFallback) {
        throw "Staging directory '${candidate}' is not admin-only (failed owner/ACL verification)."
    }

    $fb = if (-not [string]::IsNullOrWhiteSpace($FallbackPath)) {
        $FallbackPath
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:ProgramData)) {
        [System.IO.Path]::Combine($env:ProgramData, 'CachedRamBuild', 'stage')
    }
    else {
        [System.IO.Path]::Combine([System.Environment]::GetFolderPath('CommonApplicationData'), 'CachedRamBuild', 'stage')
    }

    $fbFull = [System.IO.Path]::GetFullPath($fb)
    if ($fbFull.Length -gt 3) {
        $fbFull = $fbFull.TrimEnd('\')
    }

    $fbParent = [System.IO.Path]::GetDirectoryName($fbFull)
    $fbGrandParent = if (-not [string]::IsNullOrWhiteSpace($fbParent)) { [System.IO.Path]::GetDirectoryName($fbParent) } else { '' }
    if (-not [string]::IsNullOrWhiteSpace($fbGrandParent) -and [System.IO.Directory]::Exists($fbGrandParent)) {
        if (-not (Test-PathHierarchyNoReparsePoint -Path $fbGrandParent)) {
            throw "Unsafe fallback staging ancestor '${fbGrandParent}': ReparsePoint detected."
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($fbParent)) {
        if ([System.IO.File]::Exists($fbParent)) {
            throw "Unsafe fallback staging parent '${fbParent}': regular file exists at parent path."
        }
        if ([System.IO.Directory]::Exists($fbParent)) {
            $parentAttrs = [System.IO.File]::GetAttributes($fbParent)
            if (($parentAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Unsafe fallback staging parent '${fbParent}': ReparsePoint detected."
            }
        }
        else {
            [void][System.IO.Directory]::CreateDirectory($fbParent)
        }
    }

    if ([System.IO.File]::Exists($fbFull)) {
        throw "Unsafe fallback staging directory '${fbFull}': regular file exists at path."
    }
    if ([System.IO.Directory]::Exists($fbFull)) {
        $fbAttrs = [System.IO.File]::GetAttributes($fbFull)
        if (($fbAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Unsafe fallback staging directory '${fbFull}': ReparsePoint detected."
        }
    }
    else {
        [void][System.IO.Directory]::CreateDirectory($fbFull)
    }

    # Harden parent (e.g., C:\ProgramData\CachedRamBuild with Traverse/ReadAttributes boundary)
    # and child (stage\ strictly admin-only).
    if (-not [string]::IsNullOrWhiteSpace($fbParent)) {
        Set-CrbProgramDataRootAcl -Path $fbParent
        if (-not (Test-AdminOnlyDirectoryAcl -Path $fbParent -RequireDirectProtection)) {
            throw "Fallback staging parent directory '${fbParent}' failed admin-only ACL verification."
        }
    }

    Set-CrbDirectoryAdminOnlyAcl -Path $fbFull
    if (-not (Test-AdminOnlyDirectoryAcl -Path $fbFull -RequireDirectProtection)) {
        throw "Fallback staging directory '${fbFull}' failed admin-only ACL verification."
    }

    return $fbFull
}

function Assert-SafeExtractedTree {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ExtractRoot
    )

    if ([string]::IsNullOrWhiteSpace($ExtractRoot) -or (-not [System.IO.Directory]::Exists($ExtractRoot))) {
        throw "Extracted directory '${ExtractRoot}' does not exist."
    }

    $rootFull = [System.IO.Path]::GetFullPath($ExtractRoot).TrimEnd('\')
    $rootWithSep = $rootFull + '\'
    if (([System.IO.File]::GetAttributes($rootFull) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Unsafe extraction root '${rootFull}': ReparsePoint detected."
    }

    $dirInfo = New-Object System.IO.DirectoryInfo($rootFull)
    $items = $dirInfo.GetFileSystemInfos('*', [System.IO.SearchOption]::AllDirectories)
    foreach ($item in $items) {
        if ($null -eq $item) { continue }
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Unsafe extracted CAB entry '$($item.FullName)': ReparsePoint is forbidden."
        }

        $itemFull = [System.IO.Path]::GetFullPath($item.FullName)
        if (-not $itemFull.StartsWith($rootWithSep, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Unsafe extracted CAB entry '$($item.FullName)': resolved path escapes extraction root."
        }

        if (($item -is [System.IO.FileInfo]) -and $item.Name.Equals('config.exe', [System.StringComparison]::OrdinalIgnoreCase)) {
            $streams = @(Get-Item -LiteralPath $item.FullName -Stream * -ErrorAction Stop)
            $unexpectedStreams = @($streams | Where-Object { $_.Stream -ne ':$DATA' })
            if ($unexpectedStreams.Count -gt 0) {
                $names = ($unexpectedStreams | ForEach-Object { $_.Stream }) -join ', '
                throw "Unsafe extracted 'config.exe': unexpected alternate data stream(s) detected: ${names}."
            }
        }
    }
}

function Remove-StagingDirsSafe {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [pscustomobject]$StagedPackage = $null,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$StageDir = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$ExtractDir = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowNull()]
        [string[]]$Paths = @()
    )

    $targets = New-Object System.Collections.Generic.List[string]
    foreach ($p in @($Paths)) {
        if (-not [string]::IsNullOrWhiteSpace($p)) {
            $targets.Add($p)
        }
    }

    $eDir = $ExtractDir
    $sDir = $StageDir
    if ($null -ne $StagedPackage) {
        if ([string]::IsNullOrWhiteSpace($eDir) -and $null -ne $StagedPackage.PSObject.Properties['ExtractDir']) {
            $eDir = [string]$StagedPackage.ExtractDir
        }
        if ([string]::IsNullOrWhiteSpace($sDir) -and $null -ne $StagedPackage.PSObject.Properties['StageDir']) {
            $sDir = [string]$StagedPackage.StageDir
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($eDir)) { $targets.Add($eDir) }
    if (-not [string]::IsNullOrWhiteSpace($sDir)) { $targets.Add($sDir) }

    $cleanupErrors = New-Object System.Collections.Generic.List[string]
    foreach ($dirToRemove in $targets) {
        if ([string]::IsNullOrWhiteSpace($dirToRemove)) { continue }
        if (-not [System.IO.Directory]::Exists($dirToRemove)) { continue }
        try {
            Remove-DirectoryReparseSafe -Path $dirToRemove
        }
        catch {
            $errMsg = $_.Exception.Message
            [Console]::Error.WriteLine("[cached-ram-build] ERROR: SAFE_DELETE_FAILED path='${dirToRemove}' message=${errMsg}")
            $cleanupErrors.Add("Reparse-safe cleanup failed for '${dirToRemove}': ${errMsg}")
        }
    }
    if ($cleanupErrors.Count -gt 0) {
        throw ($cleanupErrors -join '; ')
    }
}

function Expand-VerifiedAimPackage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$InstallerPath,

        [Parameter(Mandatory = $true)]
        [string]$ExpectedSha256,

        [Parameter(Mandatory = $false)]
        [switch]$AllowUnpinnedInstaller,

        [Parameter(Mandatory = $false)]
        [object]$Catalog = $null,

        [Parameter(Mandatory = $false)]
        [string]$CatalogPath = ''
    )

    $safeInstaller = Assert-SafeLocalPathChain -Path $InstallerPath -AllowedExtensions @('.zip', '.cab')
    $expectedHashLower = Assert-ValidSha256 -Sha256 $ExpectedSha256
    $loadedCatalog = Get-TrustedAimCatalog -Catalog $Catalog -CatalogPath $CatalogPath

    $stagingBase = Assert-AdminOnlyStagingBase
    $runId = [guid]::NewGuid().ToString('N')
    $stageDir = [System.IO.Path]::Combine($stagingBase, "aim-stage-${runId}")
    $extractDir = [System.IO.Path]::Combine($stagingBase, "aim-extract-${runId}")

    $succeeded = $false
    try {
        [void][System.IO.Directory]::CreateDirectory($stageDir)
        [void][System.IO.Directory]::CreateDirectory($extractDir)

        $ext = [System.IO.Path]::GetExtension($safeInstaller).ToLowerInvariant()
        $stagedArchive = [System.IO.Path]::Combine($stageDir, "installer${ext}")

        # Copy once with FileShare.Read into admin-only staging, then hash ONLY $stagedArchive (closes TOCTOU)
        $srcStream = $null
        $dstStream = $null
        try {
            $srcStream = [System.IO.File]::Open($safeInstaller, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
            $dstStream = [System.IO.File]::Open($stagedArchive, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            $srcStream.CopyTo($dstStream)
        }
        finally {
            if ($null -ne $dstStream) { $dstStream.Dispose() }
            if ($null -ne $srcStream) { $srcStream.Dispose() }
        }

        # Strip Mark-of-the-Web (:Zone.Identifier ADS) if present
        Remove-Item -LiteralPath $stagedArchive -Stream 'Zone.Identifier' -ErrorAction SilentlyContinue

        $actualHash = (Get-FileSha256Hex -FilePath $stagedArchive).ToLowerInvariant()
        if ($actualHash -ne $expectedHashLower) {
            throw "SHA-256 mismatch for '${safeInstaller}': expected '${expectedHashLower}', got '${actualHash}'."
        }

        $matchedRelease = Find-TrustedAimReleaseByArchiveSha256 -ArchiveSha256 $actualHash -Catalog $loadedCatalog
        if ($null -eq $matchedRelease) {
            if (-not $AllowUnpinnedInstaller) {
                throw "AIM_UNPINNED_INSTALLER: archive sha256=${actualHash} is not in trusted AIM Toolkit release catalog (default: $($loadedCatalog.defaultVersion))."
            }
            Write-Warning "ALLOW_UNPINNED_INSTALLER: archive sha256=${actualHash} is not in trusted AIM Toolkit release catalog (default: $($loadedCatalog.defaultVersion))."
        }

        $cabPath = ''
        if ($ext -eq '.zip') {
            Add-Type -AssemblyName System.IO.Compression
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            $zip = [System.IO.Compression.ZipFile]::OpenRead($stagedArchive)
            try {
                $cabEntry = $null
                foreach ($entry in $zip.Entries) {
                    $resolvedEntry = Test-ZipEntrySafePath -EntryFullName $entry.FullName -DestinationRoot $stageDir
                    $entryLeaf = [System.IO.Path]::GetFileName($resolvedEntry)
                    if (-not [string]::IsNullOrEmpty($entryLeaf) -and $entryLeaf.Equals('files.cab', [System.StringComparison]::OrdinalIgnoreCase)) {
                        if ($null -eq $cabEntry -or $entry.FullName.Equals('files.cab', [System.StringComparison]::OrdinalIgnoreCase)) {
                            $cabEntry = $entry
                        }
                    }
                }
                if ($null -eq $cabEntry) {
                    throw "ZIP archive '${safeInstaller}' does not contain files.cab."
                }

                $cabPath = [System.IO.Path]::Combine($stageDir, 'files.cab')
                $entryStream = $cabEntry.Open()
                $outStream = [System.IO.File]::Create($cabPath)
                try {
                    $entryStream.CopyTo($outStream)
                }
                finally {
                    $outStream.Dispose()
                    $entryStream.Dispose()
                }
            }
            finally {
                $zip.Dispose()
            }
        }
        else {
            $cabPath = $stagedArchive
        }

        # Synchronous CUI extraction via expand.exe -F:* (preserves directory tree)
        $expandExe = Get-System32ToolPath -ToolName 'expand.exe'
        $expandRes = Invoke-NativeProcess -FilePath $expandExe -Arguments @($cabPath, '-F:*', $extractDir) -TimeoutMs 120000
        if ($expandRes.ExitCode -ne 0) {
            throw "expand.exe failed extracting '${cabPath}' (exit $($expandRes.ExitCode)): $($expandRes.StdOut) $($expandRes.StdErr)"
        }

        # Verify extracted tree has no reparse points, root escapes, or config.exe ADS
        Assert-SafeExtractedTree -ExtractRoot $extractDir

        $extractedConfigExe = [System.IO.Path]::Combine($extractDir, 'config.exe')
        $extractedSys = [System.IO.Path]::Combine($extractDir, 'driver\Win10\x64\phdskmnt.sys')
        if (-not [System.IO.File]::Exists($extractedConfigExe)) {
            throw "Extracted AIM package missing 'config.exe' at '${extractedConfigExe}'."
        }
        if (-not [System.IO.File]::Exists($extractedSys)) {
            throw "Extracted AIM package missing driver at '${extractedSys}'."
        }

        # Unconditionally verify Authenticode on extracted signed binaries & driver
        foreach ($arsenalBin in @('aim_ll.exe', 'aim_cli.exe', 'aimapi.dll')) {
            $matches = @(Get-ChildItem -LiteralPath $extractDir -Filter $arsenalBin -File -Recurse)
            if ($matches.Count -eq 0) {
                throw "Extracted AIM package missing signed binary '${arsenalBin}'."
            }
            foreach ($m in $matches) {
                Test-AimAuthenticodeSubject -FilePath $m.FullName -ExpectedCommonName 'Arsenal Consulting, Inc.'
            }
        }
        Test-AimAuthenticodeSubject -FilePath $extractedSys -ExpectedCommonName 'Microsoft Windows Hardware Compatibility Publisher'

        $succeeded = $true
        return [pscustomobject]@{
            StageDir       = $stageDir
            ExtractDir     = $extractDir
            ConfigExe      = $extractedConfigExe
            ArchiveSha256  = $actualHash.ToUpperInvariant()
            MatchedRelease = $matchedRelease
            IsPinned       = ($null -ne $matchedRelease)
        }
    }
    finally {
        if (-not $succeeded) {
            Remove-StagingDirsSafe -StageDir $stageDir -ExtractDir $extractDir
        }
    }
}

function Invoke-VerifiedAimInstaller {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [pscustomobject]$StagedPackage,

        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$TrustedRegistrySubKey = $script:TrustedAimRegSubKey,

        [Parameter(Mandatory = $false)]
        [string]$UninstallSubKey = $script:AimUninstallSubKey,

        [Parameter(Mandatory = $false)]
        [object]$Catalog = $null,

        [Parameter(Mandatory = $false)]
        [string]$CatalogPath = ''
    )

    $extractDir = [string]$StagedPackage.ExtractDir
    $stageDir = [string]$StagedPackage.StageDir
    $extractedConfigExe = [string]$StagedPackage.ConfigExe
    $archiveSha256 = if ($null -ne $StagedPackage.PSObject.Properties['ArchiveSha256']) {
        ([string]$StagedPackage.ArchiveSha256).Trim().ToUpperInvariant()
    }
    else {
        ''
    }

    $matchedRelease = if ($null -ne $StagedPackage.PSObject.Properties['MatchedRelease']) {
        $StagedPackage.MatchedRelease
    }
    elseif (-not [string]::IsNullOrWhiteSpace($archiveSha256)) {
        try { Find-TrustedAimReleaseByArchiveSha256 -ArchiveSha256 $archiveSha256 -Catalog $Catalog -CatalogPath $CatalogPath } catch { $null }
    }
    else {
        $null
    }

    try {
        # Invoke config.exe via [System.Diagnostics.Process] with /UAC <configExe> /fullsilent
        # Explicitly enable /ramdiskui:1 and /mountimg:1 so all 10 AIM Toolkit binaries are installed
        # even when repairing or reinstalling over a partial/empty installation directory.
        $cfgRes = Invoke-NativeProcess -FilePath $extractedConfigExe -Arguments @(
            '/UAC',
            $extractedConfigExe,
            '/fullsilent',
            '/ramdiskui:1',
            '/mountimg:1',
            '/shortcuts_desktop:0',
            '/menu_entries:0'
        ) -WorkingDirectory $extractDir -TimeoutMs 180000
        if ($cfgRes.ExitCode -ne 0) {
            throw "AIM config.exe installer failed (exit $($cfgRes.ExitCode)): $($cfgRes.StdOut) $($cfgRes.StdErr)"
        }

        $dispVer = Get-InstalledAimDisplayVersion -RegistryHive $RegistryHive -UninstallSubKey $UninstallSubKey -Required
        [Console]::Out.WriteLine("[cached-ram-build] AIM_INSTALLED VERSION=${dispVer}")

        # Independently verify installed signed binaries + driver Authenticode and record canonical manifest
        Test-InstalledAimAuthenticode
        $snapshot = Get-InstalledAimBinarySnapshot

        $isPinnedArchive = ($null -ne $matchedRelease)
        if ($isPinnedArchive -and (-not (Test-SnapshotMatchesTrustedRelease -Snapshot $snapshot -Release $matchedRelease))) {
            $postChanged = @(Get-AimChangedFiles -RecordedFiles $matchedRelease.installedFiles -ActualFiles $snapshot.Files)
            $postDesc = if ($postChanged.Count -gt 0) {
                ($postChanged | ForEach-Object { "$($_.kind):$($_.name)" }) -join ', '
            }
            else {
                'manifest_mismatch'
            }
            throw "AIM_PINNED_POST_INSTALL_MISMATCH: installed binaries after pinned $($matchedRelease.version) install do not match expected manifest (changed: ${postDesc})."
        }

        $trustSource = if ($isPinnedArchive) {
            'pinned-install'
        }
        else {
            'unpinned-install'
        }

        Write-TrustedAimDigests `
            -Snapshot $snapshot `
            -DisplayVersion $dispVer `
            -TrustSource $trustSource `
            -InstallerSha256 $archiveSha256 `
            -RegistryHive $RegistryHive `
            -RegistrySubKey $TrustedRegistrySubKey

        Initialize-AimTkRdService
    }
    finally {
        Remove-StagingDirsSafe -StageDir $stageDir -ExtractDir $extractDir
    }
}

function Install-AimToolkitFromPackage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$InstallerPath,

        [Parameter(Mandatory = $true)]
        [string]$ExpectedSha256,

        [Parameter(Mandatory = $false)]
        [switch]$AllowUnpinnedInstaller,

        [Parameter(Mandatory = $false)]
        [object]$Catalog = $null,

        [Parameter(Mandatory = $false)]
        [string]$CatalogPath = ''
    )

    $staged = Expand-VerifiedAimPackage `
        -InstallerPath $InstallerPath `
        -ExpectedSha256 $ExpectedSha256 `
        -AllowUnpinnedInstaller:$AllowUnpinnedInstaller `
        -Catalog $Catalog `
        -CatalogPath $CatalogPath
    try {
        Invoke-VerifiedAimInstaller -StagedPackage $staged -Catalog $Catalog -CatalogPath $CatalogPath
    }
    finally {
        Remove-StagingDirsSafe -StagedPackage $staged
    }
}

function Stop-AndRemoveNamedService {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ScExe,

        [Parameter(Mandatory = $true)]
        [string]$ServiceName
    )

    $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if ($null -ne $svc) {
        if ($svc.Status -ne [System.ServiceProcess.ServiceControllerStatus]::Stopped) {
            Stop-Service -Name $ServiceName -Force -ErrorAction SilentlyContinue
        }
        $delSvc = Invoke-NativeProcess -FilePath $ScExe -Arguments @('delete', $ServiceName) -TimeoutMs 15000
        if ($delSvc.ExitCode -ne 0) {
            Write-Warning "sc.exe delete ${ServiceName} returned exit $($delSvc.ExitCode): $($delSvc.StdErr)"
        }
    }
}

function Get-PhdskmntOemInfNames {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$PnputilOutput = ''
    )

    if ([string]::IsNullOrWhiteSpace($PnputilOutput)) {
        return @()
    }

    $results = New-Object System.Collections.Generic.List[string]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    $coarseBlocks = $PnputilOutput -split '\r?\n\s*\r?\n'
    foreach ($coarse in $coarseBlocks) {
        if ([string]::IsNullOrWhiteSpace($coarse)) { continue }
        $subBlocks = $coarse -split '(?m)(?=^[^\r\n]*\boem\d+\.inf\b)'
        foreach ($blk in $subBlocks) {
            if ([string]::IsNullOrWhiteSpace($blk)) { continue }
            if ($blk -match '(?i)\bphdskmnt\.inf\b') {
                $oemMatch = [regex]::Match($blk, '(?i)\b(oem\d+\.inf)\b')
                if ($oemMatch.Success) {
                    $oemName = $oemMatch.Groups[1].Value.ToLowerInvariant()
                    if ($seen.Add($oemName)) {
                        $results.Add($oemName)
                    }
                }
            }
        }
    }

    return @($results.ToArray())
}

function Stop-AimServicesAndProcesses {
    [CmdletBinding()]
    param()

    foreach ($svcName in @('AIMtkRD', 'AIMtk-svc')) {
        $svc = Get-Service -Name $svcName -ErrorAction SilentlyContinue
        if ($null -ne $svc -and $svc.Status -ne [System.ServiceProcess.ServiceControllerStatus]::Stopped) {
            Stop-Service -Name $svcName -Force -ErrorAction SilentlyContinue
        }
    }
    $taskkillExe = Get-System32ToolPath -ToolName 'taskkill.exe'
    if ([System.IO.File]::Exists($taskkillExe)) {
        foreach ($img in @('AIMtk-svc.exe', 'RamDyn.exe')) {
            Invoke-NativeProcess -FilePath $taskkillExe -Arguments @('/F', '/IM', $img) -TimeoutMs 10000 | Out-Null
        }
    }
}

function Get-AimLlUnitIdList {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$AimLlPath
    )

    if ([string]::IsNullOrWhiteSpace($AimLlPath) -or (-not [System.IO.File]::Exists($AimLlPath))) {
        return @()
    }

    $res = Invoke-NativeProcess -FilePath $AimLlPath -Arguments @('-l') -TimeoutMs 15000
    $summary = ($res.StdOut + "`n" + $res.StdErr).Trim()
    if ([string]::IsNullOrWhiteSpace($summary)) {
        return @()
    }

    $ids = New-Object System.Collections.Generic.List[string]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($m in [regex]::Matches($summary, '(?im)^\s*(?:Device\s+number\s+([0-9a-f]{1,8})|Unit\s+(\d+))\b')) {
        $uid = if ($m.Groups[1].Success) { $m.Groups[1].Value } else { $m.Groups[2].Value }
        if ($seen.Add($uid)) {
            $ids.Add($uid)
        }
    }
    return @($ids.ToArray())
}

function Invoke-DismountAllAimUnits {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$AimLlPath,

        [Parameter(Mandatory = $false)]
        [switch]$Force,

        [Parameter(Mandatory = $false)]
        [switch]$CleanManagedDriveRegistry,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$PrimaryOldDriveLetter = '',

        [Parameter(Mandatory = $false)]
        [switch]$VerifyZeroUnitsAfter,

        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$RegistrySubKey = $script:AimRegSubKey,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$BootDir = ''
    )

    $mountedLetters = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $unitOnlyIds = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    $listText = Get-AimLlFullListOutput -AimLlPath $AimLlPath
    if (-not [string]::IsNullOrWhiteSpace($listText)) {
        foreach ($m in [regex]::Matches($listText, '(?im)Mounted at\s+([A-Za-z]):\\?')) {
            [void]$mountedLetters.Add($m.Groups[1].Value.ToUpperInvariant())
        }
        $blocks = $listText -split '(?im)(?=^\s*(?:Device\s+number\s+[0-9a-f]+|Unit\s+\d+))'
        foreach ($blk in $blocks) {
            $um = [regex]::Match($blk, '(?im)^\s*(?:Device\s+number\s+([0-9a-f]{1,8})|Unit\s+(\d+))')
            if ($um.Success -and ($blk -notmatch '(?im)Mounted at\s+[A-Za-z]:\\?')) {
                $uid = if ($um.Groups[1].Success) { $um.Groups[1].Value } else { $um.Groups[2].Value }
                [void]$unitOnlyIds.Add($uid)
            }
        }
    }

    foreach ($cf in @(Get-CimAimDisks -ExcludeDriveUpper '')) {
        if (-not [string]::IsNullOrWhiteSpace($cf.DriveLetter)) {
            [void]$mountedLetters.Add($cf.DriveLetter.ToUpperInvariant())
        }
    }
    foreach ($pf in @(Get-RamDynProcessDisks -ExcludeDriveUpper '')) {
        if (-not [string]::IsNullOrWhiteSpace($pf.DriveLetter)) {
            [void]$mountedLetters.Add($pf.DriveLetter.ToUpperInvariant())
        }
    }

    foreach ($ltr in @($mountedLetters)) {
        if ($ltr -eq 'C') { continue }
        $dismRes = Invoke-NativeProcess -FilePath $AimLlPath -Arguments @('-d', '-m', "${ltr}:") -TimeoutMs 30000
        if ($dismRes.ExitCode -ne 0) {
            if ($Force) {
                Write-Warning "Graceful dismount (-d) failed for ${ltr}: (exit $($dismRes.ExitCode)); retrying with forced dismount (-D)."
                $forceRes = Invoke-NativeProcess -FilePath $AimLlPath -Arguments @('-D', '-m', "${ltr}:") -TimeoutMs 30000
                if ($forceRes.ExitCode -ne 0) {
                    throw "Forced dismount (-D) failed for ${ltr}: (exit $($forceRes.ExitCode)): $($forceRes.StdOut) $($forceRes.StdErr)"
                }
            }
            else {
                throw "Failed to dismount ${ltr}: cleanly (exit $($dismRes.ExitCode)); open handles may be locking the volume. $($dismRes.StdErr)"
            }
        }
        if ($CleanManagedDriveRegistry -and (Test-ManagedAimDriveRegistry -DriveLetter $ltr -RegistryHive $RegistryHive -RegistrySubKey $RegistrySubKey)) {
            if ($RegistryHive -eq [Microsoft.Win32.RegistryHive]::LocalMachine) {
                Set-DefenderPathExclusion -DriveLetter $ltr -Enable:$false -NonFatal -AllowRegisteredAim | Out-Null
            }
            Remove-CrbVolumeBootHook -DriveLetter $ltr -RegistryHive $RegistryHive -RegistrySubKey $RegistrySubKey -BootDir $BootDir
            Remove-AimDriveRegistryKeys -DriveLetter $ltr -RegistryHive $RegistryHive -RegistrySubKey $RegistrySubKey | Out-Null
        }
    }

    foreach ($unitId in @($unitOnlyIds)) {
        $dismUnit = Invoke-NativeProcess -FilePath $AimLlPath -Arguments @('-d', '-u', $unitId) -TimeoutMs 30000
        if ($dismUnit.ExitCode -ne 0) {
            if ($Force) {
                Write-Warning "Graceful dismount (-d) failed for unit ${unitId} (exit $($dismUnit.ExitCode)); retrying with forced dismount (-D)."
                $forceUnit = Invoke-NativeProcess -FilePath $AimLlPath -Arguments @('-D', '-u', $unitId) -TimeoutMs 30000
                if ($forceUnit.ExitCode -ne 0) {
                    throw "Forced dismount (-D) failed for unit ${unitId} (exit $($forceUnit.ExitCode)): $($forceUnit.StdOut) $($forceUnit.StdErr)"
                }
            }
            else {
                throw "Failed to dismount AIM unit ${unitId} cleanly (exit $($dismUnit.ExitCode))."
            }
        }
    }

    if ($CleanManagedDriveRegistry -and (-not [string]::IsNullOrWhiteSpace($PrimaryOldDriveLetter))) {
        $oldClean = Assert-ValidDriveLetter -Letter $PrimaryOldDriveLetter -ParameterName 'OldDriveLetter'
        if (Test-ManagedAimDriveRegistry -DriveLetter $oldClean -RegistryHive $RegistryHive -RegistrySubKey $RegistrySubKey) {
            if ($RegistryHive -eq [Microsoft.Win32.RegistryHive]::LocalMachine) {
                Set-DefenderPathExclusion -DriveLetter $oldClean -Enable:$false -NonFatal -AllowRegisteredAim | Out-Null
            }
            Remove-CrbVolumeBootHook -DriveLetter $oldClean -RegistryHive $RegistryHive -RegistrySubKey $RegistrySubKey -BootDir $BootDir
            Remove-AimDriveRegistryKeys -DriveLetter $oldClean -RegistryHive $RegistryHive -RegistrySubKey $RegistrySubKey | Out-Null
        }
    }

    if ($VerifyZeroUnitsAfter -or $mountedLetters.Count -gt 0 -or $unitOnlyIds.Count -gt 0) {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $allExited = $false
        while ($sw.Elapsed.TotalSeconds -lt 15) {
            $stillMounted = $false
            foreach ($ltr in @($mountedLetters)) {
                if ($ltr -ne 'C' -and [System.IO.Directory]::Exists("${ltr}:\")) {
                    $stillMounted = $true
                    break
                }
            }
            if ($VerifyZeroUnitsAfter) {
                $remUnits = @(Get-AimLlUnitIdList -AimLlPath $AimLlPath)
                $remRamDyn = @(Get-RamDynProcessDisks -ExcludeDriveUpper '')
                if ((-not $stillMounted) -and ($remUnits.Count -eq 0) -and ($remRamDyn.Count -eq 0)) {
                    $allExited = $true
                    break
                }
            }
            else {
                $remRamDyn = @(Get-CimInstance -ClassName Win32_Process -Filter "Name='RamDyn.exe'" -ErrorAction SilentlyContinue)
                if ((-not $stillMounted) -and ($remRamDyn.Count -eq 0)) {
                    $allExited = $true
                    break
                }
            }
            Start-Sleep -Milliseconds 200
        }
        $sw.Stop()
        if (-not $allExited) {
            if ($VerifyZeroUnitsAfter) {
                $remUnitsAfter = @(Get-AimLlUnitIdList -AimLlPath $AimLlPath)
                $remRamDynAfter = @(Get-RamDynProcessDisks -ExcludeDriveUpper '')
                throw "Timed out waiting for 0 AIM units ($($remUnitsAfter -join ',')) and 0 RamDyn.exe processes ($($remRamDynAfter.Count)) before upgrade."
            }
            throw 'Timed out waiting for AIM virtual disk(s) and RamDyn.exe processes to exit during clean teardown.'
        }
    }
}

function Invoke-DismountAllAimUnitsWithAimLl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$AimLlPath,

        [Parameter(Mandatory = $false)]
        [switch]$Force,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$PrimaryOldDriveLetter = ''
    )

    if (-not [System.IO.File]::Exists($AimLlPath)) {
        throw "aim_ll.exe not found at '${AimLlPath}'."
    }

    Invoke-DismountAllAimUnits `
        -AimLlPath $AimLlPath `
        -Force:$Force `
        -CleanManagedDriveRegistry `
        -PrimaryOldDriveLetter $PrimaryOldDriveLetter `
        -VerifyZeroUnitsAfter
}

function Invoke-StagedCleanAimTeardown {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [pscustomobject]$StagedPackage,

        [Parameter(Mandatory = $true)]
        [string]$ScExe,

        [Parameter(Mandatory = $false)]
        [switch]$Force,

        [Parameter(Mandatory = $false)]
        [switch]$PreserveExternalAimConfig,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$CleanupDriveLetter = '',

        [Parameter(Mandatory = $false)]
        [string]$AimInstallDir = $script:DefaultAimInstallDir,

        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$TrustedRegistrySubKey = $script:TrustedAimRegSubKey,

        [Parameter(Mandatory = $false)]
        [string]$AimRegistrySubKey = $script:AimRegSubKey,

        [Parameter(Mandatory = $false)]
        [string]$UninstallSubKey = $script:AimUninstallSubKey,

        [Parameter(Mandatory = $false)]
        [ValidateRange(0, 10000)]
        [int]$DriverUnloadRetryDelayMs = 1000,

        [Parameter(Mandatory = $false)]
        [switch]$SkipDismount,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$BootDir = ''
    )

    $shouldTouchBootHook = ($RegistryHive -eq [Microsoft.Win32.RegistryHive]::LocalMachine) -or (-not [string]::IsNullOrWhiteSpace($BootDir))

    # SECURITY INVARIANT: Never execute any binary from $AimInstallDir.
    # Use ONLY the verified staged aim_ll.exe extracted from $StagedPackage.
    $stagedAimLl = [System.IO.Path]::Combine([string]$StagedPackage.ExtractDir, 'aim_ll.exe')
    if (-not [System.IO.File]::Exists($stagedAimLl)) {
        throw "Verified staged aim_ll.exe missing at '${stagedAimLl}'."
    }

    # Step 1: Dismount all active AIM virtual disks via verified staged aim_ll.exe
    if (-not $SkipDismount) {
        $dismountAllParams = @{
            AimLlPath = $stagedAimLl
            Force     = $Force
        }
        if (-not [string]::IsNullOrWhiteSpace($BootDir)) { $dismountAllParams['BootDir'] = $BootDir }
        if ($PSBoundParameters.ContainsKey('RegistryHive')) { $dismountAllParams['RegistryHive'] = $RegistryHive }
        if ($PSBoundParameters.ContainsKey('AimRegistrySubKey')) { $dismountAllParams['RegistrySubKey'] = $AimRegistrySubKey }
        Invoke-DismountAllAimUnits @dismountAllParams
    }

    # Step 2: Stop AIM services & terminate residual helper processes after dismount succeeded
    Stop-AimServicesAndProcesses

    # Step 3: Uninstall kernel driver using verified staged aim_ll.exe, then unconditionally clean DriverStore via pnputil.exe
    $phdskSvc = Get-Service -Name 'phdskmnt' -ErrorAction SilentlyContinue
    if ($null -ne $phdskSvc) {
        $unDrv = Invoke-NativeProcess -FilePath $stagedAimLl -Arguments @('--uninstall') -TimeoutMs 60000
        if ($unDrv.ExitCode -ne 0) {
            $swDrv = [System.Diagnostics.Stopwatch]::StartNew()
            while ($swDrv.Elapsed.TotalSeconds -lt 5) {
                $curDrv = Get-Service -Name 'phdskmnt' -ErrorAction SilentlyContinue
                if ($null -eq $curDrv -or $curDrv.Status -eq [System.ServiceProcess.ServiceControllerStatus]::Stopped) {
                    break
                }
                Start-Sleep -Milliseconds 200
            }
            $swDrv.Stop()
            if ($DriverUnloadRetryDelayMs -gt 0) {
                Start-Sleep -Milliseconds $DriverUnloadRetryDelayMs
            }
            $curDrvAfter = Get-Service -Name 'phdskmnt' -ErrorAction SilentlyContinue
            if ($null -ne $curDrvAfter) {
                $unDrvRetry = Invoke-NativeProcess -FilePath $stagedAimLl -Arguments @('--uninstall') -TimeoutMs 60000
                if ($unDrvRetry.ExitCode -ne 0) {
                    Write-Warning "Staged aim_ll.exe --uninstall returned exit $($unDrvRetry.ExitCode) after retry (initial exit $($unDrv.ExitCode)): $($unDrvRetry.StdOut) $($unDrvRetry.StdErr)"
                }
            }
        }
    }

    $pnputilExe = Get-System32ToolPath -ToolName 'pnputil.exe'
    $enumRes = Invoke-NativeProcess -FilePath $pnputilExe -Arguments @('/enum-drivers') -TimeoutMs 30000
    $enumText = ($enumRes.StdOut + "`n" + $enumRes.StdErr)
    if ($enumRes.ExitCode -eq 0 -and (-not [string]::IsNullOrWhiteSpace($enumText))) {
        foreach ($oemInf in @(Get-PhdskmntOemInfNames -PnputilOutput $enumText)) {
            $delDrv = Invoke-NativeProcess -FilePath $pnputilExe -Arguments @('/delete-driver', $oemInf, '/uninstall', '/force') -TimeoutMs 60000
            if ($delDrv.ExitCode -ne 0) {
                Write-Warning "pnputil.exe /delete-driver ${oemInf} /uninstall /force returned exit $($delDrv.ExitCode): $($delDrv.StdOut) $($delDrv.StdErr)"
            }
        }
    }

    # Step 4: Remove AIM services (including phdskmnt if still registered)
    foreach ($svcName in @('AIMtkRD', 'AIMtk-svc', 'phdskmnt')) {
        Stop-AndRemoveNamedService -ScExe $ScExe -ServiceName $svcName
    }

    # Step 5: Purge all files/subdirectories inside $AimInstallDir (reparse-safe)
    if ([System.IO.Directory]::Exists($AimInstallDir)) {
        Clear-DirectoryContentsReparseSafe -Path $AimInstallDir
        if ((-not $PreserveExternalAimConfig) -and (([System.IO.Directory]::GetFileSystemEntries($AimInstallDir)).Count -eq 0)) {
            [System.IO.Directory]::Delete($AimInstallDir, $false)
        }
    }

    # Step 6: Clear trusted digests store
    Remove-TrustedAimDigests -RegistryHive $RegistryHive -RegistrySubKey $TrustedRegistrySubKey

    # Step 7: Registry cleanup (preserve external configs vs full clean uninstall)
    $cleanupUpper = ''
    if (-not [string]::IsNullOrWhiteSpace($CleanupDriveLetter)) {
        $cleanupUpper = Assert-ValidDriveLetter -Letter $CleanupDriveLetter -ParameterName 'CleanupDriveLetter'
    }

    if ($PreserveExternalAimConfig) {
        if (-not [string]::IsNullOrEmpty($cleanupUpper)) {
            if (Test-ManagedAimDriveRegistry -DriveLetter $cleanupUpper -RegistryHive $RegistryHive -RegistrySubKey $AimRegistrySubKey) {
                if ($RegistryHive -eq [Microsoft.Win32.RegistryHive]::LocalMachine) {
                    Set-DefenderPathExclusion -DriveLetter $cleanupUpper -Enable:$false -NonFatal -AllowRegisteredAim | Out-Null
                }
                if ($shouldTouchBootHook) {
                    Remove-CrbVolumeBootHook -DriveLetter $cleanupUpper -RegistryHive $RegistryHive -RegistrySubKey $AimRegistrySubKey -BootDir $BootDir
                }
                Remove-AimDriveRegistryKeys -DriveLetter $cleanupUpper -RegistryHive $RegistryHive -RegistrySubKey $AimRegistrySubKey | Out-Null
            }
        }
        Invoke-WithRegistry64Key -RegistryHive $RegistryHive -Callback {
            param($baseKeyKeep, $sub)
            $baseKeyKeep.DeleteSubKeyTree($UninstallSubKey, $false)
            $aimRegKeep = $null
            try {
                $aimRegKeep = $baseKeyKeep.OpenSubKey($AimRegistrySubKey, $true)
                if ($null -ne $aimRegKeep) {
                    $aimRegKeep.DeleteValue('DriverVersion', $false)
                }
            }
            finally {
                if ($null -ne $aimRegKeep) { $aimRegKeep.Close() }
            }
        } | Out-Null
    }
    else {
        if ($shouldTouchBootHook) {
            $lettersToCleanHooks = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
            if (-not [string]::IsNullOrEmpty($cleanupUpper)) {
                [void]$lettersToCleanHooks.Add($cleanupUpper)
            }
            try {
                foreach ($regDisk in @(Get-AimRegistryDisks -RegistrySnapshot (Read-AimRegistrySnapshot -RegistryHive $RegistryHive -RegistrySubKey $AimRegistrySubKey))) {
                    if (-not [string]::IsNullOrWhiteSpace($regDisk.DriveLetter)) {
                        [void]$lettersToCleanHooks.Add($regDisk.DriveLetter)
                    }
                }
            }
            catch {}
            foreach ($hookLtr in @($lettersToCleanHooks)) {
                Remove-CrbVolumeBootHook -DriveLetter $hookLtr -RegistryHive $RegistryHive -RegistrySubKey $AimRegistrySubKey -BootDir $BootDir
            }
        }
        if (-not [string]::IsNullOrEmpty($cleanupUpper) -and $RegistryHive -eq [Microsoft.Win32.RegistryHive]::LocalMachine) {
            if (Test-ManagedAimDriveRegistry -DriveLetter $cleanupUpper -RegistryHive $RegistryHive -RegistrySubKey $AimRegistrySubKey) {
                Set-DefenderPathExclusion -DriveLetter $cleanupUpper -Enable:$false -NonFatal -AllowRegisteredAim | Out-Null
            }
        }
        $savedShwStart = Get-ShellHWDetectionOriginalStart -RegistryHive $RegistryHive -AimRegistrySubKey $AimRegistrySubKey
        Invoke-WithRegistry64Key -RegistryHive $RegistryHive -Callback {
            param($baseKey, $sub)
            $baseKey.DeleteSubKeyTree($AimRegistrySubKey, $false)
            $baseKey.DeleteSubKeyTree($UninstallSubKey, $false)
            if ($RegistryHive -eq [Microsoft.Win32.RegistryHive]::LocalMachine) {
                foreach ($ctxKey in @(
                    'SOFTWARE\Classes\*\shell\AIMtkMountFile',
                    'SOFTWARE\Classes\Drive\shell\AIMtkSaveImage',
                    'SOFTWARE\Classes\Drive\shell\AIMtkUnmount'
                )) {
                    $baseKey.DeleteSubKeyTree($ctxKey, $false)
                }
            }
        } | Out-Null
        Restore-ShellHWDetectionOriginalStart -ScExe $ScExe -SavedStartType $savedShwStart -RegistryHive $RegistryHive -AimRegistrySubKey $AimRegistrySubKey | Out-Null
    }
}

function Invoke-CleanReinstallAndMount {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ScExe,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$InstallerPath = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$ExpectedSha256 = '',

        [Parameter(Mandatory = $false)]
        [switch]$AllowUnpinnedInstaller,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$DriveLetter = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Label = 'RAMBUILD',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$UserSid = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$TempRelPath = '',

        [Parameter(Mandatory = $false)]
        [int]$SizeGB = 4,

        [Parameter(Mandatory = $false)]
        [int]$Dynamic = 1,

        [Parameter(Mandatory = $false)]
        [int]$BlockSizeExp = 17,

        [Parameter(Mandatory = $false)]
        [switch]$ForceDismount,

        [Parameter(Mandatory = $false)]
        [int]$WaitTimeoutSec = 30,

        [Parameter(Mandatory = $false)]
        [int]$SetDefenderExclusion = 1,

        [Parameter(Mandatory = $false)]
        [switch]$RequireDriveUnoccupiedBeforeTeardown,

        [Parameter(Mandatory = $false)]
        [switch]$IsUpdateOnly,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$ProvisionerInstallDir = '',

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource
    )

    $stagedPkg = Expand-VerifiedAimPackage `
        -InstallerPath $InstallerPath `
        -ExpectedSha256 $ExpectedSha256 `
        -AllowUnpinnedInstaller:$AllowUnpinnedInstaller
    try {
        $driveUpper = ''
        $validLabel = ''
        $validSid = ''
        $relTemp = ''
        if (-not $IsUpdateOnly) {
            $driveUpper = Assert-ValidDriveLetter -Letter $DriveLetter -ParameterName 'DriveLetter'
            $validLabel = Assert-ValidVolumeLabel -VolumeLabel $Label
            $validSid = Assert-ValidUserSid -Sid $UserSid
            $relTemp = Assert-SafeOptionalTempRelPath -TempRelPath $TempRelPath
            Assert-StaticCommitHeadroom -SizeGB $SizeGB -Dynamic $Dynamic
            if ($RequireDriveUnoccupiedBeforeTeardown) {
                Assert-DriveUnoccupied -DriveLetter $driveUpper -MessagePrefix 'Target drive'
            }
        }

        Invoke-StagedCleanAimTeardown `
            -StagedPackage $stagedPkg `
            -ScExe $ScExe `
            -Force:$ForceDismount `
            -PreserveExternalAimConfig `
            -CleanupDriveLetter $driveUpper

        Invoke-VerifiedAimInstaller -StagedPackage $stagedPkg

        if (Test-AimRebootRequired -MountSucceeded:$true) {
            [Console]::Out.WriteLine('[cached-ram-build] STATUS=REBOOT_REQUIRED')
            return 0
        }

        if ($IsUpdateOnly) {
            $extRegDisks = @(Get-AimRegistryDisks)
            if ($extRegDisks.Count -gt 0) {
                Initialize-AimTkRdService
                Start-Service -Name 'AIMtkRD' -ErrorAction SilentlyContinue
            }
            [Console]::Out.WriteLine('[cached-ram-build] STATUS=OK UPDATE_ONLY=1')
            return 0
        }

        if ($RequireDriveUnoccupiedBeforeTeardown) {
            Assert-DriveUnoccupied -DriveLetter $driveUpper -MessagePrefix 'Target drive'
        }
        return (Invoke-MountAimVolume `
            -DriveLetter $driveUpper `
            -SizeGB $SizeGB `
            -Dynamic $Dynamic `
            -BlockSizeExp $BlockSizeExp `
            -Label $validLabel `
            -UserSid $validSid `
            -WaitTimeoutSec $WaitTimeoutSec `
            -DefenderExclusionFlag $SetDefenderExclusion `
            -TempRelPath $relTemp `
            -ProvisionerInstallDir $ProvisionerInstallDir `
            -TestOnlyTrustSource:$TestOnlyTrustSource)
    }
    finally {
        Remove-StagingDirsSafe -StagedPackage $stagedPkg
    }
}

function Test-AimDriverBinaryChanged {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [pscustomobject]$StagedPackage,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$DriverPath = ''
    )

    $resolvedDriver = Resolve-AimDriverPath -DriverPath $DriverPath
    $extractedSys = [System.IO.Path]::Combine([string]$StagedPackage.ExtractDir, 'driver\Win10\x64\phdskmnt.sys')
    if (-not [System.IO.File]::Exists($extractedSys)) {
        throw "Extracted AIM driver missing at '${extractedSys}'."
    }
    if (-not [System.IO.File]::Exists($resolvedDriver)) {
        return $true
    }

    $installedHash = Get-FileSha256Hex -FilePath $resolvedDriver
    $extractedHash = Get-FileSha256Hex -FilePath $extractedSys
    return ($installedHash -ne $extractedHash)
}
