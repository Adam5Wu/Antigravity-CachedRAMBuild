#Requires -Version 5.1
<#
.SYNOPSIS
    Dual-mode AIM Toolkit multi-version catalog loader/validators, Authenticode &
    canonical manifest trust verification, HKLM TrustedAimDigests R/W, non-throwing
    trust inspection, and isolated CAB inspection.
    Depends ONLY on AimReadOnlyCommon.ps1. Zero High-IL dependencies.
#>

# ==============================================================================
# Multi-Version Trusted AIM Release Catalog (Single Source of Truth)
# ==============================================================================

$script:LoadedTrustedAimCatalog = $null

function Resolve-TrustedAimCatalogPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$CatalogPath = ''
    )

    if (-not [string]::IsNullOrWhiteSpace($CatalogPath)) {
        return $CatalogPath
    }

    # Tier 2 (tools/lib-readonly/trusted-aim-releases.json) or Tier 1/3 (provisioner/trusted-aim-releases.json)
    $sameDirCandidate = [System.IO.Path]::Combine($PSScriptRoot, 'trusted-aim-releases.json')
    if ([System.IO.File]::Exists($sameDirCandidate)) {
        return $sameDirCandidate
    }
    $parentDirCandidate = [System.IO.Path]::Combine((Split-Path -Parent $PSScriptRoot), 'trusted-aim-releases.json')
    return $parentDirCandidate
}

function ConvertTo-NormalizedTrustedAimCatalog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [object]$RawCatalog
    )

    if ($null -eq $RawCatalog) {
        throw 'Trusted AIM release catalog must not be null.'
    }

    $schemaRaw = if ($RawCatalog -is [System.Collections.IDictionary]) { $RawCatalog['schemaVersion'] } else { $RawCatalog.PSObject.Properties['schemaVersion'].Value }
    $schemaVer = 0
    if ($null -eq $schemaRaw -or (-not [int]::TryParse([string]$schemaRaw, [ref]$schemaVer)) -or $schemaVer -ne 1) {
        throw "Unsupported trusted-aim-releases.json schemaVersion '${schemaRaw}': expected 1."
    }

    $catVerRaw = if ($RawCatalog -is [System.Collections.IDictionary]) { $RawCatalog['catalogVersion'] } else { $RawCatalog.PSObject.Properties['catalogVersion'].Value }
    $catVer = 0
    if ($null -eq $catVerRaw -or (-not [int]::TryParse([string]$catVerRaw, [ref]$catVer)) -or $catVer -lt 1) {
        throw "Invalid trusted-aim-releases.json catalogVersion '${catVerRaw}': must be a positive integer."
    }

    $defaultVerRaw = if ($RawCatalog -is [System.Collections.IDictionary]) { $RawCatalog['defaultVersion'] } else { $RawCatalog.PSObject.Properties['defaultVersion'].Value }
    $defaultVer = if ($null -eq $defaultVerRaw) { '' } else { ([string]$defaultVerRaw).Trim() }
    if ($defaultVer -notmatch '\A\d{8}\z') {
        throw "Invalid trusted-aim-releases.json defaultVersion '${defaultVer}': must match ^\d{8}$."
    }

    $releasesRaw = if ($RawCatalog -is [System.Collections.IDictionary]) { $RawCatalog['releases'] } else { $RawCatalog.PSObject.Properties['releases'].Value }
    if ($null -eq $releasesRaw) {
        throw 'trusted-aim-releases.json is missing releases map.'
    }

    $requiredFiles = @(
        'aim_ll.exe',
        'aim_cli.exe',
        'aimapi.dll',
        'config.exe',
        'ramdiskui.exe',
        'ramdyn.exe',
        'driver:phdskmnt.sys'
    )

    $normReleases = @{}
    $releaseEntries = @()
    if ($releasesRaw -is [System.Collections.IDictionary]) {
        foreach ($rk in $releasesRaw.Keys) {
            $releaseEntries += [pscustomobject]@{ Key = [string]$rk; Value = $releasesRaw[$rk] }
        }
    }
    else {
        foreach ($rp in $releasesRaw.PSObject.Properties) {
            $releaseEntries += [pscustomobject]@{ Key = [string]$rp.Name; Value = $rp.Value }
        }
    }

    foreach ($entry in $releaseEntries) {
        $verKey = $entry.Key.Trim()
        if ($verKey -notmatch '\A\d{8}\z') {
            throw "Invalid release version key '${verKey}' in trusted-aim-releases.json: must match ^\d{8}$."
        }
        $rel = $entry.Value
        if ($null -eq $rel) {
            throw "Release '${verKey}' in trusted-aim-releases.json must not be null."
        }

        $urlRaw = if ($rel -is [System.Collections.IDictionary]) { $rel['url'] } else { $rel.PSObject.Properties['url'].Value }
        $urlStr = if ($null -eq $urlRaw) { '' } else { ([string]$urlRaw).Trim() }
        if ($urlStr -notmatch '\Ahttps://downloads\.sourceforge\.net/.+') {
            throw "Release '${verKey}' has invalid url '${urlStr}': must start with https://downloads.sourceforge.net/."
        }

        $bytesRaw = if ($rel -is [System.Collections.IDictionary]) { $rel['bytes'] } else { $rel.PSObject.Properties['bytes'].Value }
        [int64]$bytesVal = 0
        if ($null -eq $bytesRaw -or (-not [int64]::TryParse([string]$bytesRaw, [ref]$bytesVal)) -or $bytesVal -le 0) {
            throw "Release '${verKey}' has invalid bytes '${bytesRaw}': must be a positive integer."
        }

        $shaRaw = if ($rel -is [System.Collections.IDictionary]) { $rel['archiveSha256'] } else { $rel.PSObject.Properties['archiveSha256'].Value }
        $shaStr = if ($null -eq $shaRaw) { '' } else { ([string]$shaRaw).Trim() }
        if ($shaStr -notmatch '\A[0-9a-fA-F]{64}\z') {
            throw "Release '${verKey}' has invalid archiveSha256 '${shaStr}': must be 64-hex."
        }
        $shaUpper = $shaStr.ToUpperInvariant()

        $instRaw = if ($rel -is [System.Collections.IDictionary]) { $rel['installedFiles'] } else { $rel.PSObject.Properties['installedFiles'].Value }
        if ($null -eq $instRaw) {
            throw "Release '${verKey}' is missing installedFiles."
        }

        $normFiles = @{}
        if ($instRaw -is [System.Collections.IDictionary]) {
            foreach ($fk in $instRaw.Keys) {
                $fKeyNorm = ([string]$fk).Trim().ToLowerInvariant()
                $fValStr = if ($null -eq $instRaw[$fk]) { '' } else { ([string]$instRaw[$fk]).Trim() }
                if ([string]::IsNullOrEmpty($fKeyNorm) -or $fValStr -notmatch '\A[0-9a-fA-F]{64}\z') {
                    throw "Release '${verKey}' has invalid installedFiles entry '${fk}'='${fValStr}'."
                }
                $normFiles[$fKeyNorm] = $fValStr.ToUpperInvariant()
            }
        }
        else {
            foreach ($fp in $instRaw.PSObject.Properties) {
                $fKeyNorm = ([string]$fp.Name).Trim().ToLowerInvariant()
                $fValStr = if ($null -eq $fp.Value) { '' } else { ([string]$fp.Value).Trim() }
                if ([string]::IsNullOrEmpty($fKeyNorm) -or $fValStr -notmatch '\A[0-9a-fA-F]{64}\z') {
                    throw "Release '${verKey}' has invalid installedFiles entry '$($fp.Name)'='${fValStr}'."
                }
                $normFiles[$fKeyNorm] = $fValStr.ToUpperInvariant()
            }
        }

        if ($normFiles.Count -eq 0) {
            throw "Release '${verKey}' must have non-empty installedFiles."
        }
        foreach ($req in $requiredFiles) {
            if (-not $normFiles.ContainsKey($req)) {
                throw "Release '${verKey}' installedFiles is missing required entry '${req}'."
            }
        }

        $manifestSha = Get-CanonicalAimManifestSha256 -Files $normFiles
        $normReleases[$verKey] = [pscustomobject]@{
            version        = $verKey
            url            = $urlStr
            bytes          = $bytesVal
            archiveSha256  = $shaUpper
            installedFiles = $normFiles
            manifestSha256 = $manifestSha
        }
    }

    if (-not $normReleases.ContainsKey($defaultVer)) {
        throw "trusted-aim-releases.json defaultVersion '${defaultVer}' is not present in releases."
    }

    return [pscustomobject]@{
        schemaVersion  = $schemaVer
        catalogVersion = $catVer
        defaultVersion = $defaultVer
        releases       = $normReleases
    }
}

function Read-TrustedAimCatalog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$CatalogPath
    )

    Assert-PathNotReparsePoint -Path $CatalogPath -Context 'Trusted AIM catalog'
    $rawText = [System.IO.File]::ReadAllText($CatalogPath, [System.Text.Encoding]::UTF8)
    if ([string]::IsNullOrWhiteSpace($rawText)) {
        throw "Trusted AIM catalog '${CatalogPath}' is empty."
    }
    $parsed = $rawText | ConvertFrom-Json
    return (ConvertTo-NormalizedTrustedAimCatalog -RawCatalog $parsed)
}

function Get-TrustedAimCatalog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$CatalogPath = '',

        [Parameter(Mandatory = $false)]
        [object]$Catalog = $null,

        [Parameter(Mandatory = $false)]
        [switch]$ForceReload
    )

    if ($null -ne $Catalog) {
        return $Catalog
    }

    if ([string]::IsNullOrWhiteSpace($CatalogPath) -and (-not $ForceReload) -and ($null -ne $script:LoadedTrustedAimCatalog)) {
        return $script:LoadedTrustedAimCatalog
    }

    $resolved = Resolve-TrustedAimCatalogPath -CatalogPath $CatalogPath
    $loaded = Read-TrustedAimCatalog -CatalogPath $resolved
    if ([string]::IsNullOrWhiteSpace($CatalogPath)) {
        $script:LoadedTrustedAimCatalog = $loaded
    }
    return $loaded
}

function Get-DefaultTrustedAimRelease {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [object]$Catalog = $null,

        [Parameter(Mandatory = $false)]
        [string]$CatalogPath = ''
    )

    $cat = Get-TrustedAimCatalog -Catalog $Catalog -CatalogPath $CatalogPath
    return $cat.releases[$cat.defaultVersion]
}

function Find-TrustedAimReleaseByArchiveSha256 {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ArchiveSha256,

        [Parameter(Mandatory = $false)]
        [object]$Catalog = $null,

        [Parameter(Mandatory = $false)]
        [string]$CatalogPath = ''
    )

    if ([string]::IsNullOrWhiteSpace($ArchiveSha256)) {
        return $null
    }
    $targetUpper = $ArchiveSha256.Trim().ToUpperInvariant()
    if ($targetUpper -notmatch '\A[0-9A-F]{64}\z') {
        return $null
    }

    $cat = Get-TrustedAimCatalog -Catalog $Catalog -CatalogPath $CatalogPath
    $sortedVers = @($cat.releases.Keys | Sort-Object -Descending)
    foreach ($ver in $sortedVers) {
        $rel = $cat.releases[$ver]
        if ($null -ne $rel -and ([string]$rel.archiveSha256).ToUpperInvariant() -eq $targetUpper) {
            return $rel
        }
    }
    return $null
}

function Test-SnapshotMatchesTrustedRelease {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Snapshot,

        [Parameter(Mandatory = $true)]
        [pscustomobject]$Release
    )

    if ($null -eq $Snapshot -or $null -eq $Snapshot.Files -or [string]::IsNullOrWhiteSpace([string]$Snapshot.ManifestSha256)) {
        return $false
    }
    if ($null -eq $Release -or $null -eq $Release.installedFiles) {
        return $false
    }

    $expectedManifest = if (-not [string]::IsNullOrWhiteSpace([string]$Release.manifestSha256)) {
        ([string]$Release.manifestSha256).Trim().ToUpperInvariant()
    }
    else {
        Get-CanonicalAimManifestSha256 -Files $Release.installedFiles
    }

    if (([string]$Snapshot.ManifestSha256).Trim().ToUpperInvariant() -ne $expectedManifest) {
        return $false
    }

    $changes = @(Get-AimChangedFiles -RecordedFiles $Release.installedFiles -ActualFiles $Snapshot.Files)
    return ($changes.Count -eq 0)
}

function Find-TrustedAimReleaseByManifest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [pscustomobject]$Snapshot = $null,

        [Parameter(Mandatory = $false)]
        [System.Collections.IDictionary]$Files = $null,

        [Parameter(Mandatory = $false)]
        [string]$ManifestSha256 = '',

        [Parameter(Mandatory = $false)]
        [object]$Catalog = $null,

        [Parameter(Mandatory = $false)]
        [string]$CatalogPath = ''
    )

    if ($null -eq $Snapshot) {
        if ($null -eq $Files -or $Files.Count -eq 0) {
            return $null
        }
        $manHex = if (-not [string]::IsNullOrWhiteSpace($ManifestSha256)) {
            $ManifestSha256.Trim().ToUpperInvariant()
        }
        else {
            Get-CanonicalAimManifestSha256 -Files $Files
        }
        $Snapshot = [pscustomobject]@{
            Files          = $Files
            ManifestSha256 = $manHex
        }
    }

    $cat = Get-TrustedAimCatalog -Catalog $Catalog -CatalogPath $CatalogPath
    $sortedVers = @($cat.releases.Keys | Sort-Object -Descending)
    foreach ($ver in $sortedVers) {
        $rel = $cat.releases[$ver]
        if (Test-SnapshotMatchesTrustedRelease -Snapshot $Snapshot -Release $rel) {
            return $rel
        }
    }
    return $null
}

# ==============================================================================
# Authenticode, Snapshot & HKLM TrustedAimDigests Verification
# ==============================================================================

function Test-AimCoreBinariesSigned {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$AimInstallDir = $script:DefaultAimInstallDir,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$DriverPath = '',

        [Parameter(Mandatory = $true)]
        [string[]]$ArsenalBinaries,

        [Parameter(Mandatory = $false)]
        [switch]$VerifyDriverBinary,

        [Parameter(Mandatory = $false)]
        [switch]$SkipServiceCheck
    )

    $resolvedDriver = Resolve-AimDriverPath -DriverPath $DriverPath
    $driverParent = [System.IO.Path]::GetDirectoryName($resolvedDriver)

    Assert-PathNotReparsePoint -Path $AimInstallDir -ExpectDirectory -Context 'AIM Toolkit install directory'
    Assert-PathNotReparsePoint -Path $driverParent -ExpectDirectory -Context 'AIM driver parent directory'
    if ($VerifyDriverBinary) {
        Assert-PathNotReparsePoint -Path $resolvedDriver -Context 'AIM driver binary'
    }
    elseif ([System.IO.File]::Exists($resolvedDriver) -or [System.IO.Directory]::Exists($resolvedDriver)) {
        Assert-PathNotReparsePoint -Path $resolvedDriver -Context 'AIM driver binary'
    }

    foreach ($arsenalBin in $ArsenalBinaries) {
        $binPath = [System.IO.Path]::Combine($AimInstallDir, $arsenalBin)
        Assert-PathNotReparsePoint -Path $binPath -Context "AIM signed binary '${arsenalBin}'"
        Test-AimAuthenticodeSubject -FilePath $binPath -ExpectedCommonName 'Arsenal Consulting, Inc.'
    }

    if ($VerifyDriverBinary) {
        Test-AimAuthenticodeSubject -FilePath $resolvedDriver -ExpectedCommonName 'Microsoft Windows Hardware Compatibility Publisher'
    }

    if (-not $SkipServiceCheck) {
        $drv = Get-Service -Name 'phdskmnt' -ErrorAction SilentlyContinue
        if ($null -eq $drv) {
            throw 'AIM Toolkit driver service "phdskmnt" is not registered.'
        }
    }
}

function Test-InstalledAimAuthenticode {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$AimInstallDir = $script:DefaultAimInstallDir,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$DriverPath = '',

        [Parameter(Mandatory = $false)]
        [switch]$SkipServiceCheck
    )

    Test-AimCoreBinariesSigned `
        -AimInstallDir $AimInstallDir `
        -DriverPath $DriverPath `
        -ArsenalBinaries @('aim_ll.exe', 'aim_cli.exe', 'aimapi.dll') `
        -VerifyDriverBinary `
        -SkipServiceCheck:$SkipServiceCheck
}

function Test-AimLlSigned {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$AimInstallDir = $script:DefaultAimInstallDir,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$DriverPath = '',

        [Parameter(Mandatory = $false)]
        [switch]$SkipServiceCheck
    )

    Test-AimCoreBinariesSigned `
        -AimInstallDir $AimInstallDir `
        -DriverPath $DriverPath `
        -ArsenalBinaries @('aim_ll.exe', 'aimapi.dll') `
        -SkipServiceCheck:$SkipServiceCheck
}

function Get-InstalledAimBinarySnapshot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$AimInstallDir = $script:DefaultAimInstallDir,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$DriverPath = ''
    )

    $resolvedDriver = Resolve-AimDriverPath -DriverPath $DriverPath
    $driverParent = [System.IO.Path]::GetDirectoryName($resolvedDriver)

    Assert-PathNotReparsePoint -Path $AimInstallDir -ExpectDirectory -Context 'AIM Toolkit install directory'
    Assert-PathNotReparsePoint -Path $driverParent -ExpectDirectory -Context 'AIM driver parent directory'
    Assert-PathNotReparsePoint -Path $resolvedDriver -Context 'AIM driver binary'

    foreach ($coreBin in $script:AimCoreBinaries) {
        $corePath = [System.IO.Path]::Combine($AimInstallDir, $coreBin)
        Assert-PathNotReparsePoint -Path $corePath -Context "AIM core binary '${coreBin}'"
    }

    $files = @{}
    $dirInfo = New-Object System.IO.DirectoryInfo($AimInstallDir)
    foreach ($fi in @($dirInfo.GetFiles('*', [System.IO.SearchOption]::TopDirectoryOnly))) {
        if ($null -eq $fi) { continue }
        $ext = $fi.Extension.ToLowerInvariant()
        if ($ext -ne '.exe' -and $ext -ne '.dll') {
            continue
        }
        if (($fi.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Unsafe installed AIM binary '$($fi.FullName)': ReparsePoint detected."
        }
        $key = $fi.Name.ToLowerInvariant()
        $files[$key] = Get-FileSha256Hex -FilePath $fi.FullName
    }

    $files['driver:phdskmnt.sys'] = Get-FileSha256Hex -FilePath $resolvedDriver

    $manifestSha256 = Get-CanonicalAimManifestSha256 -Files $files

    return [pscustomobject]@{
        Files          = $files
        ManifestSha256 = $manifestSha256
    }
}

function Read-TrustedAimDigests {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$RegistrySubKey = $script:TrustedAimRegSubKey
    )

    return (Invoke-WithRegistry64Key -RegistryHive $RegistryHive -SubKey $RegistrySubKey -Callback {
        param($baseKey, $rootKey)
        if ($null -eq $rootKey) {
            return $null
        }

        $rawSchema = $rootKey.GetValue('SchemaVersion', $null)
        $schemaVer = 0
        if ($null -eq $rawSchema -or (-not [int]::TryParse([string]$rawSchema, [ref]$schemaVer)) -or $schemaVer -ne 1) {
            return $null
        }

        $manifestSha = [string]$rootKey.GetValue('ManifestSha256', '')
        if ([string]::IsNullOrWhiteSpace($manifestSha) -or (-not [regex]::IsMatch($manifestSha, '\A[0-9a-fA-F]{64}\z'))) {
            return $null
        }

        $trustSource = [string]$rootKey.GetValue('TrustSource', '')
        if ($trustSource -notin @('pinned-install', 'unpinned-install', 'refreshed')) {
            return $null
        }

        $filesKey = $null
        try {
            $filesKey = $rootKey.OpenSubKey('Files', $false)
            if ($null -eq $filesKey) {
                return $null
            }

            $files = @{}
            foreach ($vn in @($filesKey.GetValueNames())) {
                if ([string]::IsNullOrWhiteSpace($vn)) { continue }
                $val = [string]$filesKey.GetValue($vn, '')
                if (-not [regex]::IsMatch($val, '\A[0-9a-fA-F]{64}\z')) {
                    return $null
                }
                $files[$vn.ToLowerInvariant()] = $val.ToUpperInvariant()
            }
            if ($files.Count -eq 0) {
                return $null
            }
        }
        finally {
            if ($null -ne $filesKey) { $filesKey.Close() }
        }

        return [pscustomobject]@{
            SchemaVersion   = $schemaVer
            DisplayVersion  = [string]$rootKey.GetValue('DisplayVersion', '')
            RecordedAtUtc   = [string]$rootKey.GetValue('RecordedAtUtc', '')
            TrustSource     = $trustSource
            InstallerSha256 = ([string]$rootKey.GetValue('InstallerSha256', '')).ToUpperInvariant()
            ManifestSha256  = $manifestSha.ToUpperInvariant()
            Files           = $files
        }
    })
}

function Write-TrustedAimDigests {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Snapshot,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$DisplayVersion = '',

        [Parameter(Mandatory = $true)]
        [ValidateSet('pinned-install', 'unpinned-install', 'refreshed')]
        [string]$TrustSource,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$InstallerSha256 = '',

        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$RegistrySubKey = $script:TrustedAimRegSubKey
    )

    if ($null -eq $Snapshot -or $null -eq $Snapshot.Files -or [string]::IsNullOrWhiteSpace([string]$Snapshot.ManifestSha256)) {
        throw 'Write-TrustedAimDigests requires a valid Snapshot with Files and ManifestSha256.'
    }

    $manifestUpper = ([string]$Snapshot.ManifestSha256).Trim().ToUpperInvariant()
    if (-not [regex]::IsMatch($manifestUpper, '\A[0-9A-F]{64}\z')) {
        throw "Invalid Snapshot ManifestSha256 '$($Snapshot.ManifestSha256)'."
    }

    $normInstallerSha = ''
    if ($TrustSource -ne 'refreshed' -and (-not [string]::IsNullOrWhiteSpace($InstallerSha256))) {
        $trimmedSha = $InstallerSha256.Trim()
        if (-not [regex]::IsMatch($trimmedSha, '\A[0-9a-fA-F]{64}\z')) {
            throw "Invalid InstallerSha256 '${InstallerSha256}': must be a 64-character hexadecimal SHA-256 digest."
        }
        $normInstallerSha = $trimmedSha.ToUpperInvariant()
    }

    $normDisplayVer = if ($null -eq $DisplayVersion) { '' } else { [string]$DisplayVersion }
    $recordedAtUtc = [DateTime]::UtcNow.ToString('o', [System.Globalization.CultureInfo]::InvariantCulture)

    Invoke-WithRegistry64Key -RegistryHive $RegistryHive -SubKey $RegistrySubKey -Create -Callback {
        param($baseKey, $rootKey)
        if ($null -eq $rootKey) {
            throw "Failed to open or create registry key '${RegistryHive}:\${RegistrySubKey}'."
        }

        # Clear SchemaVersion & ManifestSha256 until Files subkey is completely rebuilt
        $rootKey.DeleteValue('SchemaVersion', $false)
        $rootKey.DeleteValue('ManifestSha256', $false)

        $rootKey.DeleteSubKeyTree('Files', $false)
        $filesKey = $null
        try {
            $filesKey = $rootKey.CreateSubKey('Files', $true)
            if ($null -eq $filesKey) {
                throw "Failed to create registry subkey '${RegistryHive}:\${RegistrySubKey}\Files'."
            }

            foreach ($entryKey in $Snapshot.Files.Keys) {
                $entryHash = ([string]$Snapshot.Files[$entryKey]).Trim().ToUpperInvariant()
                $filesKey.SetValue([string]$entryKey, $entryHash, [Microsoft.Win32.RegistryValueKind]::String)
            }
        }
        finally {
            if ($null -ne $filesKey) { $filesKey.Close() }
        }

        $rootKey.SetValue('DisplayVersion', $normDisplayVer, [Microsoft.Win32.RegistryValueKind]::String)
        $rootKey.SetValue('RecordedAtUtc', $recordedAtUtc, [Microsoft.Win32.RegistryValueKind]::String)
        $rootKey.SetValue('TrustSource', $TrustSource, [Microsoft.Win32.RegistryValueKind]::String)
        $rootKey.SetValue('InstallerSha256', $normInstallerSha, [Microsoft.Win32.RegistryValueKind]::String)

        $rootKey.SetValue('ManifestSha256', $manifestUpper, [Microsoft.Win32.RegistryValueKind]::String)
        $rootKey.SetValue('SchemaVersion', 1, [Microsoft.Win32.RegistryValueKind]::DWord)
    } | Out-Null
}

function Remove-TrustedAimDigests {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$RegistrySubKey = $script:TrustedAimRegSubKey
    )

    Invoke-WithRegistry64Key -RegistryHive $RegistryHive -Callback {
        param($baseKey, $sub)
        $baseKey.DeleteSubKeyTree($RegistrySubKey, $false)
    } | Out-Null
}

function Get-InstalledAimDisplayVersion {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$UninstallSubKey = $script:AimUninstallSubKey,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$DefaultVersion = '',

        [Parameter(Mandatory = $false)]
        [switch]$Required
    )

    return (Invoke-WithRegistry64Key -RegistryHive $RegistryHive -SubKey $UninstallSubKey -Callback {
        param($baseKey, $uninstKey)
        if ($null -eq $uninstKey) {
            if ($Required) {
                throw "AIM Toolkit Uninstall registry key '${RegistryHive}:\${UninstallSubKey}' missing after installation."
            }
            return $DefaultVersion
        }
        $rawDisp = $uninstKey.GetValue('DisplayVersion', '')
        $dispStr = if ($null -eq $rawDisp) { '' } else { [string]$rawDisp }
        if ([string]::IsNullOrWhiteSpace($dispStr)) {
            if ($Required) {
                throw "AIM Toolkit DisplayVersion missing in '${RegistryHive}:\${UninstallSubKey}' after installation."
            }
            if (-not [string]::IsNullOrWhiteSpace($DefaultVersion)) {
                return $DefaultVersion
            }
        }
        return $dispStr
    })
}

function Assert-InstalledAimTrusted {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [switch]$RefreshTrustedAimHashes,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$ExpectedInstalledDigest = '',

        [Parameter(Mandatory = $false)]
        [string]$AimInstallDir = $script:DefaultAimInstallDir,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$DriverPath = '',

        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$RegistrySubKey = $script:TrustedAimRegSubKey,

        [Parameter(Mandatory = $false)]
        [string]$UninstallSubKey = $script:AimUninstallSubKey,

        [Parameter(Mandatory = $false)]
        [switch]$SkipServiceCheck,

        [Parameter(Mandatory = $false)]
        [object]$Catalog = $null,

        [Parameter(Mandatory = $false)]
        [string]$CatalogPath = ''
    )

    # 1. Unconditional Authenticode verification on signed Arsenal/WHQL files (never bypassable)
    Test-InstalledAimAuthenticode -AimInstallDir $AimInstallDir -DriverPath $DriverPath -SkipServiceCheck:$SkipServiceCheck

    # 2. Compute current canonical snapshot & read recorded digests
    $snapshot = Get-InstalledAimBinarySnapshot -AimInstallDir $AimInstallDir -DriverPath $DriverPath
    $recorded = Read-TrustedAimDigests -RegistryHive $RegistryHive -RegistrySubKey $RegistrySubKey
    $changed = @()

    if ($null -ne $recorded) {
        $changed = @(Get-AimChangedFiles -RecordedFiles $recorded.Files -ActualFiles $snapshot.Files)
        if ($recorded.ManifestSha256 -eq $snapshot.ManifestSha256 -and $changed.Count -eq 0) {
            return
        }
    }
    else {
        $matchedRelease = Find-TrustedAimReleaseByManifest -Snapshot $snapshot -Catalog $Catalog -CatalogPath $CatalogPath
        if ($null -ne $matchedRelease) {
            $dispVerAuto = Get-InstalledAimDisplayVersion -RegistryHive $RegistryHive -UninstallSubKey $UninstallSubKey -DefaultVersion $matchedRelease.version

            Write-TrustedAimDigests `
                -Snapshot $snapshot `
                -DisplayVersion $dispVerAuto `
                -TrustSource 'pinned-install' `
                -InstallerSha256 $matchedRelease.archiveSha256 `
                -RegistryHive $RegistryHive `
                -RegistrySubKey $RegistrySubKey

            [Console]::Out.WriteLine("[cached-ram-build] TRUSTED_AIM_AUTO_SEEDED MANIFEST=$($snapshot.ManifestSha256)")
            return
        }
    }

    # 3. Missing (unrecorded) or mismatched (drifted)
    if (-not $RefreshTrustedAimHashes) {
        if ($null -eq $recorded) {
            throw "AIM_TRUST_UNRECORDED: AIM Toolkit installed binaries have no trusted digest record in ${RegistryHive}:\${RegistrySubKey} (ManifestSha256=$($snapshot.ManifestSha256))."
        }
        $changedDesc = if ($changed.Count -gt 0) {
            ($changed | ForEach-Object { "$($_.kind):$($_.name)" }) -join ', '
        }
        else {
            'manifest_mismatch'
        }
        throw "AIM_TRUST_DRIFTED: AIM Toolkit installed binaries do not match trusted digest record (ManifestSha256=$($snapshot.ManifestSha256); changed: ${changedDesc})."
    }

    # 4. Explicit refresh path: bind to Medium-IL observed ExpectedInstalledDigest
    if ([string]::IsNullOrWhiteSpace($ExpectedInstalledDigest) -or (-not [regex]::IsMatch($ExpectedInstalledDigest, '\A[0-9a-fA-F]{64}\z'))) {
        throw '-RefreshTrustedAimHashes requires a 64-character hexadecimal -ExpectedInstalledDigest.'
    }
    $expectedUpper = $ExpectedInstalledDigest.Trim().ToUpperInvariant()
    if ($snapshot.ManifestSha256 -ne $expectedUpper) {
        throw "AIM_TRUST_DIGEST_MISMATCH: expected installed ManifestSha256 '${expectedUpper}', actual on-disk ManifestSha256 is '$($snapshot.ManifestSha256)'."
    }

    $dispVer = Get-InstalledAimDisplayVersion -RegistryHive $RegistryHive -UninstallSubKey $UninstallSubKey

    Write-TrustedAimDigests `
        -Snapshot $snapshot `
        -DisplayVersion $dispVer `
        -TrustSource 'refreshed' `
        -InstallerSha256 '' `
        -RegistryHive $RegistryHive `
        -RegistrySubKey $RegistrySubKey

    [Console]::Out.WriteLine("[cached-ram-build] TRUSTED_AIM_REFRESHED MANIFEST=$($snapshot.ManifestSha256)")
}

# ==============================================================================
# Non-Throwing Trust & CAB Inspection (Shared by Medium-IL Wrappers & Actions)
# ==============================================================================

function Get-AimTrustInstalledScan {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$AimInstallDir,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$DriverPath = '',

        [Parameter(Mandatory = $false)]
        [switch]$SkipServiceCheck
    )

    $installedFilesOrdered = [ordered]@{}
    $signatureErrors = New-Object System.Collections.Generic.List[string]
    $manifestSha256 = $null

    try {
        $resolvedDriver = Resolve-AimDriverPath -DriverPath $DriverPath
        $driversDir = [System.IO.Path]::GetDirectoryName($resolvedDriver)

        $aimDirSafe = $false
        if (-not [System.IO.Directory]::Exists($AimInstallDir)) {
            $signatureErrors.Add("AIM Toolkit directory missing: '${AimInstallDir}'.")
        }
        elseif (([System.IO.File]::GetAttributes($AimInstallDir) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            $signatureErrors.Add("ReparsePoint detected on AIM Toolkit directory '${AimInstallDir}'.")
        }
        else {
            $aimDirSafe = $true
        }

        $driversDirSafe = $false
        if (-not [System.IO.Directory]::Exists($driversDir)) {
            $signatureErrors.Add("System32 drivers directory missing: '${driversDir}'.")
        }
        elseif (([System.IO.File]::GetAttributes($driversDir) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            $signatureErrors.Add("ReparsePoint detected on drivers directory '${driversDir}'.")
        }
        else {
            $driversDirSafe = $true
        }

        $driverFileSafe = $false
        if ($driversDirSafe) {
            if (-not [System.IO.File]::Exists($resolvedDriver)) {
                $signatureErrors.Add("Required signed driver missing: '${resolvedDriver}'.")
            }
            elseif (([System.IO.File]::GetAttributes($resolvedDriver) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                $signatureErrors.Add("ReparsePoint detected on driver '${resolvedDriver}'.")
            }
            else {
                $driverFileSafe = $true
            }
        }

        if (-not $SkipServiceCheck) {
            $phdskSvc = Get-Service -Name 'phdskmnt' -ErrorAction SilentlyContinue
            if ($null -eq $phdskSvc) {
                $signatureErrors.Add('AIM Toolkit driver service "phdskmnt" is not registered.')
            }
        }

        $nonReparseAimFiles = New-Object System.Collections.Generic.List[System.IO.FileInfo]
        $reparseAimFileNames = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

        if ($aimDirSafe) {
            $configExePath = [System.IO.Path]::Combine($AimInstallDir, 'config.exe')
            if (-not [System.IO.File]::Exists($configExePath)) {
                $signatureErrors.Add("Required AIM Toolkit binary missing: '${configExePath}'.")
            }

            $dirInfo = New-Object System.IO.DirectoryInfo($AimInstallDir)
            foreach ($fi in @($dirInfo.GetFiles('*', [System.IO.SearchOption]::TopDirectoryOnly))) {
                $ext = $fi.Extension.ToLowerInvariant()
                if ($ext -ne '.exe' -and $ext -ne '.dll') { continue }
                if (($fi.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    $signatureErrors.Add("ReparsePoint detected on AIM binary '$($fi.FullName)'.")
                    [void]$reparseAimFileNames.Add($fi.Name)
                    continue
                }
                $nonReparseAimFiles.Add($fi)
            }

            foreach ($arsenalName in @('aim_ll.exe', 'aim_cli.exe', 'aimapi.dll')) {
                if ($reparseAimFileNames.Contains($arsenalName)) { continue }
                $p = [System.IO.Path]::Combine($AimInstallDir, $arsenalName)
                if (-not [System.IO.File]::Exists($p)) {
                    $signatureErrors.Add("Required signed binary missing: '${p}'.")
                }
                elseif (([System.IO.File]::GetAttributes($p) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    $signatureErrors.Add("ReparsePoint detected on signed binary '${p}'.")
                }
                else {
                    $sigErr = Test-AimAuthenticodeSignerNonThrowing -FilePath $p -ExpectedCommonName 'Arsenal Consulting, Inc.'
                    if ($null -ne $sigErr) { $signatureErrors.Add($sigErr) }
                }
            }
        }

        if ($driverFileSafe) {
            $sigErr = Test-AimAuthenticodeSignerNonThrowing -FilePath $resolvedDriver -ExpectedCommonName 'Microsoft Windows Hardware Compatibility Publisher'
            if ($null -ne $sigErr) { $signatureErrors.Add($sigErr) }
        }

        $actualFiles = @{}
        foreach ($fi in $nonReparseAimFiles) {
            $actualFiles[$fi.Name.ToLowerInvariant()] = Get-FileSha256Hex -FilePath $fi.FullName
        }
        if ($driverFileSafe) {
            $actualFiles['driver:phdskmnt.sys'] = Get-FileSha256Hex -FilePath $resolvedDriver
        }

        if ($actualFiles.Count -gt 0) {
            $sortedActualKeys = New-Object 'System.Collections.Generic.List[string]'
            foreach ($k in $actualFiles.Keys) { $sortedActualKeys.Add([string]$k) }
            $sortedActualKeys.Sort([System.StringComparer]::Ordinal)
            foreach ($k in $sortedActualKeys) {
                $installedFilesOrdered[$k] = $actualFiles[$k]
            }
        }
    }
    catch {
        $signatureErrors.Add($_.Exception.Message)
    }

    if ($installedFilesOrdered.Count -gt 0) {
        $manifestSha256 = Get-CanonicalAimManifestSha256 -Files $installedFilesOrdered
    }

    return [pscustomobject]@{
        InstalledFiles  = $installedFilesOrdered
        ManifestSha256  = $manifestSha256
        SignatureErrors = $signatureErrors
    }
}

function Read-AimTrustInspectionRecord {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [Microsoft.Win32.RegistryHive]$RegistryHive,

        [Parameter(Mandatory = $true)]
        [string]$RegistrySubKey
    )

    return (Invoke-WithRegistry64Key -RegistryHive $RegistryHive -SubKey $RegistrySubKey -Callback {
        param($baseKey, $trustKey)
        if ($null -eq $trustKey) { return $null }
        $schemaRaw = $trustKey.GetValue('SchemaVersion', $null)
        $recManRaw = $trustKey.GetValue('ManifestSha256', $null)
        $schemaInt = 0
        $schemaOk = ($null -ne $schemaRaw) -and [int]::TryParse([string]$schemaRaw, [ref]$schemaInt) -and ($schemaInt -eq 1)
        $manOk = ($null -ne $recManRaw) -and (([string]$recManRaw).Trim() -match '\A[0-9a-fA-F]{64}\z')
        $filesKey = $null
        try {
            $filesKey = $trustKey.OpenSubKey('Files', $false)
            if ($schemaOk -and $manOk -and ($null -ne $filesKey)) {
                $fileValNames = @($filesKey.GetValueNames())
                if ($fileValNames.Count -gt 0) {
                    $recFilesLocal = @{}
                    foreach ($vn in $fileValNames) {
                        if ([string]::IsNullOrEmpty($vn)) { continue }
                        $fv = $filesKey.GetValue($vn, $null)
                        $fvStr = if ($null -ne $fv) { ([string]$fv).Trim().ToUpperInvariant() } else { '' }
                        $recFilesLocal[$vn.ToLowerInvariant()] = $fvStr
                    }
                    if ($recFilesLocal.Count -gt 0) {
                        $dvRaw = $trustKey.GetValue('DisplayVersion', $null)
                        $atRaw = $trustKey.GetValue('RecordedAtUtc', $null)
                        $srcRaw = $trustKey.GetValue('TrustSource', $null)
                        return [pscustomobject]@{
                            ManifestSha256 = ([string]$recManRaw).Trim().ToUpperInvariant()
                            DisplayVersion = if ($null -ne $dvRaw -and -not [string]::IsNullOrWhiteSpace([string]$dvRaw)) { [string]$dvRaw } else { $null }
                            RecordedAtUtc  = if ($null -ne $atRaw -and -not [string]::IsNullOrWhiteSpace([string]$atRaw)) { [string]$atRaw } else { $null }
                            TrustSource    = if ($null -ne $srcRaw -and -not [string]::IsNullOrWhiteSpace([string]$srcRaw)) { [string]$srcRaw } else { $null }
                            Files          = $recFilesLocal
                        }
                    }
                }
            }
        }
        finally {
            if ($null -ne $filesKey) { $filesKey.Close() }
        }
        return $null
    })
}

function ConvertTo-AimChangedFileEntries {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [System.Collections.IDictionary]$RecordedFiles,

        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [System.Collections.IDictionary]$ActualFiles
    )

    $list = New-Object System.Collections.Generic.List[object]
    foreach ($chg in @(Get-AimChangedFiles -RecordedFiles $RecordedFiles -ActualFiles $ActualFiles)) {
        $list.Add([ordered]@{
            name           = $chg.name
            kind           = $chg.kind
            recordedSha256 = $chg.recordedSha256
            actualSha256   = $chg.actualSha256
        })
    }
    return ,$list
}

function Resolve-AimTrustInspectionStatus {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [int]$SignatureErrorCount,

        [Parameter(Mandatory = $true)]
        [bool]$RecordValid,

        [Parameter(Mandatory = $true)]
        [bool]$IsExactCatalogMatch,

        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [object]$TargetCompareRelease,

        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [AllowEmptyString()]
        [string]$AimVersion,

        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [System.Collections.IDictionary]$InstalledFilesOrdered,

        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [AllowEmptyString()]
        [string]$ManifestSha256,

        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [AllowEmptyString()]
        [string]$RecordedManifestSha256,

        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [AllowEmptyString()]
        [string]$InitialTrustSource,

        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [System.Collections.Generic.List[object]]$ChangedFiles
    )

    $trustSource = $InitialTrustSource
    $needsHklmSeed = $false
    $pinnedMatch = $false
    $pinnedVersionMismatch = $false

    if ($SignatureErrorCount -gt 0) {
        $trustStatus = 'signature_invalid'
        $pinnedVersionMismatch = ($null -ne $TargetCompareRelease) -and ($AimVersion -eq $TargetCompareRelease.version)
    }
    elseif (-not $RecordValid) {
        if ($IsExactCatalogMatch) {
            $trustStatus = 'verified'
            $trustSource = 'pinned-unrecorded'
            $pinnedMatch = $true
            $needsHklmSeed = $true
            $ChangedFiles.Clear()
        }
        else {
            $trustStatus = 'unrecorded'
            if (($null -ne $TargetCompareRelease) -and ($AimVersion -eq $TargetCompareRelease.version) -and ($InstalledFilesOrdered.Count -gt 0)) {
                $pinnedVersionMismatch = $true
                foreach ($entry in @(ConvertTo-AimChangedFileEntries -RecordedFiles $TargetCompareRelease.installedFiles -ActualFiles $InstalledFilesOrdered)) {
                    $ChangedFiles.Add($entry)
                }
            }
            else {
                $ChangedFiles.Clear()
            }
        }
    }
    elseif ($ChangedFiles.Count -gt 0 -or $ManifestSha256 -ne $RecordedManifestSha256) {
        $trustStatus = 'drifted'
        $pinnedMatch = $IsExactCatalogMatch
        $pinnedVersionMismatch = ($null -ne $TargetCompareRelease) -and ($AimVersion -eq $TargetCompareRelease.version) -and (-not $IsExactCatalogMatch)
    }
    else {
        $trustStatus = 'verified'
        $pinnedMatch = $IsExactCatalogMatch
    }

    return [pscustomobject]@{
        Status                = $trustStatus
        TrustSource           = $trustSource
        PinnedMatch           = $pinnedMatch
        PinnedVersionMismatch = $pinnedVersionMismatch
        NeedsHklmSeed         = $needsHklmSeed
    }
}

function Get-AimTrustInspection {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$AimInstallDir = $script:DefaultAimInstallDir,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$DriverPath = '',

        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$RegistrySubKey = $script:TrustedAimRegSubKey,

        [Parameter(Mandatory = $false)]
        [string]$UninstallSubKey = $script:AimUninstallSubKey,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$CatalogPath = '',

        [Parameter(Mandatory = $false)]
        [object]$Catalog = $null,

        [Parameter(Mandatory = $false)]
        [switch]$SkipServiceCheck
    )

    $aimBinsOk = ([System.IO.File]::Exists([System.IO.Path]::Combine($AimInstallDir, 'aim_ll.exe'))) -and
                 ([System.IO.File]::Exists([System.IO.Path]::Combine($AimInstallDir, 'RamDiskUI.exe'))) -and
                 ([System.IO.File]::Exists([System.IO.Path]::Combine($AimInstallDir, 'RamDyn.exe')))

    $aimVersion = Invoke-WithRegistry64Key -RegistryHive $RegistryHive -SubKey $UninstallSubKey -Callback {
        param($baseKey, $uninstKey)
        if ($null -eq $uninstKey) { return $null }
        $dv = $uninstKey.GetValue('DisplayVersion', $null)
        if ($null -ne $dv -and -not [string]::IsNullOrWhiteSpace([string]$dv)) {
            return [string]$dv
        }
        return $null
    }

    if (-not $aimBinsOk) {
        return [ordered]@{
            status                 = 'not_installed'
            installedVersion       = $aimVersion
            recordedVersion        = $null
            recordedAtUtc          = $null
            trustSource            = $null
            manifestSha256         = $null
            recordedManifestSha256 = $null
            signatureErrors        = @()
            changedFiles           = @()
            installedFiles         = [ordered]@{}
            pinnedMatch            = $false
            pinnedVersionMismatch  = $false
            needsHklmSeed          = $false
        }
    }

    $loadedCatalog = $null
    try {
        $loadedCatalog = Get-TrustedAimCatalog -Catalog $Catalog -CatalogPath $CatalogPath
    }
    catch {
        $loadedCatalog = $null
    }
    $defaultRelease = if ($null -ne $loadedCatalog) { $loadedCatalog.releases[$loadedCatalog.defaultVersion] } else { $null }
    $targetCompareRelease = if ($null -ne $loadedCatalog -and (-not [string]::IsNullOrWhiteSpace($aimVersion)) -and $loadedCatalog.releases.ContainsKey($aimVersion)) {
        $loadedCatalog.releases[$aimVersion]
    }
    else {
        $defaultRelease
    }

    $scan = Get-AimTrustInstalledScan -AimInstallDir $AimInstallDir -DriverPath $DriverPath -SkipServiceCheck:$SkipServiceCheck
    $installedFilesOrdered = $scan.InstalledFiles
    $manifestSha256 = $scan.ManifestSha256
    $signatureErrors = $scan.SignatureErrors

    $recProbe = Read-AimTrustInspectionRecord -RegistryHive $RegistryHive -RegistrySubKey $RegistrySubKey
    $recordValid = ($null -ne $recProbe)
    $recordedManifestSha256 = if ($recordValid) { $recProbe.ManifestSha256 } else { $null }
    $recordedVersion = if ($recordValid) { $recProbe.DisplayVersion } else { $null }
    $recordedAtUtc = if ($recordValid) { $recProbe.RecordedAtUtc } else { $null }
    $trustSource = if ($recordValid) { $recProbe.TrustSource } else { $null }
    $recordedFiles = if ($recordValid) { $recProbe.Files } else { @{} }

    $matchedCatalogRelease = $null
    if ($null -ne $loadedCatalog -and $installedFilesOrdered.Count -gt 0 -and (-not [string]::IsNullOrWhiteSpace($manifestSha256))) {
        $matchedCatalogRelease = Find-TrustedAimReleaseByManifest -Files $installedFilesOrdered -ManifestSha256 $manifestSha256 -Catalog $loadedCatalog
    }
    $isExactCatalogMatch = ($null -ne $matchedCatalogRelease)

    $changedFiles = if ($recordValid) {
        ConvertTo-AimChangedFileEntries -RecordedFiles $recordedFiles -ActualFiles $installedFilesOrdered
    }
    else {
        New-Object System.Collections.Generic.List[object]
    }

    $statusInfo = Resolve-AimTrustInspectionStatus `
        -SignatureErrorCount $signatureErrors.Count `
        -RecordValid $recordValid `
        -IsExactCatalogMatch $isExactCatalogMatch `
        -TargetCompareRelease $targetCompareRelease `
        -AimVersion $aimVersion `
        -InstalledFilesOrdered $installedFilesOrdered `
        -ManifestSha256 $manifestSha256 `
        -RecordedManifestSha256 $recordedManifestSha256 `
        -InitialTrustSource $trustSource `
        -ChangedFiles $changedFiles

    return [ordered]@{
        status                 = $statusInfo.Status
        installedVersion       = $aimVersion
        recordedVersion        = $recordedVersion
        recordedAtUtc          = $recordedAtUtc
        trustSource            = $statusInfo.TrustSource
        manifestSha256         = $manifestSha256
        recordedManifestSha256 = $recordedManifestSha256
        signatureErrors        = @($signatureErrors.ToArray())
        changedFiles           = @($changedFiles.ToArray())
        installedFiles         = $installedFilesOrdered
        pinnedMatch            = $statusInfo.PinnedMatch
        pinnedVersionMismatch  = $statusInfo.PinnedVersionMismatch
        needsHklmSeed          = $statusInfo.NeedsHklmSeed
    }
}

function Invoke-InspectAimTrust {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$CatalogPath = '',

        [Parameter(Mandatory = $false)]
        [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

        [Parameter(Mandatory = $false)]
        [string]$RegistrySubKey = $script:TrustedAimRegSubKey,

        [Parameter(Mandatory = $false)]
        [switch]$AsJson
    )

    $result = Get-AimTrustInspection `
        -CatalogPath $CatalogPath `
        -RegistryHive $RegistryHive `
        -RegistrySubKey $RegistrySubKey

    if ($AsJson) {
        [Console]::Out.WriteLine(($result | ConvertTo-Json -Depth 8 -Compress))
    }
    return $result
}

function Invoke-InspectAimCab {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$CabPath,

        [Parameter(Mandatory = $false)]
        [switch]$AsJson
    )

    $emitResult = {
        param([System.Collections.IDictionary]$Obj)
        if ($AsJson) {
            [Console]::Out.WriteLine(($Obj | ConvertTo-Json -Depth 6 -Compress))
        }
        return $Obj
    }

    if ([string]::IsNullOrWhiteSpace($CabPath) -or (-not [System.IO.File]::Exists($CabPath))) {
        return (& $emitResult ([ordered]@{
            ok              = $false
            signatureValid  = $false
            signatureErrors = @("CAB file missing: '${CabPath}'.")
            manifestSha256  = $null
            files           = [ordered]@{}
        }))
    }

    $tempExtractDir = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), 'crb_cab_inspect_' + [guid]::NewGuid().ToString('N'))
    [void][System.IO.Directory]::CreateDirectory($tempExtractDir)

    $signatureErrors = New-Object System.Collections.Generic.List[string]
    $filesOrdered = [ordered]@{}
    $manifestSha256 = $null

    try {
        Assert-PathNotReparsePoint -Path $CabPath -Context 'CAB archive'

        $expandExe = Get-System32ToolPath -ToolName 'expand.exe'
        $expandRes = Invoke-NativeProcess -FilePath $expandExe -Arguments @($CabPath, '-F:*', $tempExtractDir) -TimeoutMs 60000
        if ($expandRes.ExitCode -ne 0) {
            throw "expand.exe failed (exit $($expandRes.ExitCode)): $($expandRes.StdErr)"
        }

        $rootInfo = New-Object System.IO.DirectoryInfo($tempExtractDir)
        $rootFull = [System.IO.Path]::GetFullPath($tempExtractDir).TrimEnd('\') + '\'
        foreach ($item in $rootInfo.GetFileSystemInfos('*', [System.IO.SearchOption]::AllDirectories)) {
            if ($null -eq $item) { continue }
            if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "ReparsePoint detected inside extracted CAB: '$($item.FullName)'."
            }
            $full = [System.IO.Path]::GetFullPath($item.FullName)
            if (-not $full.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw "Extracted CAB path escapes temp directory: '$($item.FullName)'."
            }
        }

        $driverPath = [System.IO.Path]::Combine($tempExtractDir, 'driver\Win10\x64\phdskmnt.sys')
        foreach ($arsenalName in @('aim_ll.exe', 'aim_cli.exe', 'aimapi.dll')) {
            $p = [System.IO.Path]::Combine($tempExtractDir, $arsenalName)
            if (-not [System.IO.File]::Exists($p)) {
                $signatureErrors.Add("Required signed binary missing in CAB: '${arsenalName}'.")
            }
            else {
                $sigErr = Test-AimAuthenticodeSignerNonThrowing -FilePath $p -ExpectedCommonName 'Arsenal Consulting, Inc.'
                if ($null -ne $sigErr) { $signatureErrors.Add($sigErr) }
            }
        }
        if (-not [System.IO.File]::Exists($driverPath)) {
            $signatureErrors.Add("Required signed driver missing in CAB: 'driver\Win10\x64\phdskmnt.sys'.")
        }
        else {
            $sigErr = Test-AimAuthenticodeSignerNonThrowing -FilePath $driverPath -ExpectedCommonName 'Microsoft Windows Hardware Compatibility Publisher'
            if ($null -ne $sigErr) { $signatureErrors.Add($sigErr) }
        }

        $actualFiles = @{}
        foreach ($fi in $rootInfo.GetFiles('*', [System.IO.SearchOption]::TopDirectoryOnly)) {
            $ext = $fi.Extension.ToLowerInvariant()
            if ($ext -ne '.exe' -and $ext -ne '.dll') { continue }
            $actualFiles[$fi.Name.ToLowerInvariant()] = Get-FileSha256Hex -FilePath $fi.FullName
        }
        if ([System.IO.File]::Exists($driverPath)) {
            $actualFiles['driver:phdskmnt.sys'] = Get-FileSha256Hex -FilePath $driverPath
        }

        if ($actualFiles.Count -gt 0) {
            $sortedKeys = New-Object 'System.Collections.Generic.List[string]'
            foreach ($k in $actualFiles.Keys) { $sortedKeys.Add([string]$k) }
            $sortedKeys.Sort([System.StringComparer]::Ordinal)

            foreach ($k in $sortedKeys) {
                $filesOrdered[$k] = $actualFiles[$k]
            }
            $manifestSha256 = Get-CanonicalAimManifestSha256 -Files $actualFiles
        }

        return (& $emitResult ([ordered]@{
            ok              = $true
            signatureValid  = ($signatureErrors.Count -eq 0)
            signatureErrors = @($signatureErrors.ToArray())
            manifestSha256  = $manifestSha256
            files           = $filesOrdered
        }))
    }
    catch {
        return (& $emitResult ([ordered]@{
            ok              = $false
            signatureValid  = $false
            signatureErrors = @($_.Exception.Message)
            manifestSha256  = $null
            files           = [ordered]@{}
        }))
    }
    finally {
        if ([System.IO.Directory]::Exists($tempExtractDir)) {
            if (-not (Test-Path -LiteralPath 'Function:\Remove-DirectoryReparseSafe')) {
                $sdCandidates = @(
                    [System.IO.Path]::Combine($PSScriptRoot, 'SafeDelete.ps1'),
                    [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($PSScriptRoot, '..\..\shared\ps\SafeDelete.ps1'))
                )
                foreach ($sdCand in $sdCandidates) {
                    if ([System.IO.File]::Exists($sdCand)) {
                        . $sdCand
                        break
                    }
                }
            }
            if (-not (Test-Path -LiteralPath 'Function:\Remove-DirectoryReparseSafe')) {
                $missingMsg = "Required reparse-safe delete helper 'SafeDelete.ps1' was not found for cleaning '${tempExtractDir}'."
                [Console]::Error.WriteLine("[cached-ram-build] ERROR: SAFE_DELETE_UNAVAILABLE path='${tempExtractDir}' message=${missingMsg}")
                throw $missingMsg
            }
            try {
                Remove-DirectoryReparseSafe -Path $tempExtractDir
            }
            catch {
                $errMsg = $_.Exception.Message
                [Console]::Error.WriteLine("[cached-ram-build] ERROR: SAFE_DELETE_FAILED path='${tempExtractDir}' message=${errMsg}")
                throw "Reparse-safe cleanup failed for '${tempExtractDir}': ${errMsg}"
            }
        }
    }
}
