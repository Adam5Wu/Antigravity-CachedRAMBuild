#Requires -Version 5.1
<#
.SYNOPSIS
    [HIGH-IL] Locked-down GitHub HTTPS fetcher, SHA256SUMS.txt verifier,
    hardened child-process InstallSelf, and Remove-InstalledProvisionerDir.
#>

# ==============================================================================
# Version, Tag, Manifest & Path Helpers (Zero C# Type Compilation)
# ==============================================================================

function Test-IsProgramFilesSubpath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Path = ''
    )

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return $false
    }

    try {
        $full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    }
    catch {
        return $false
    }

    $pfCandidates = New-Object System.Collections.Generic.List[string]
    foreach ($p in @(
        $env:ProgramFiles,
        ${env:ProgramFiles(x86)},
        $env:ProgramW6432,
        [System.Environment]::GetFolderPath('ProgramFiles'),
        [System.Environment]::GetFolderPath('ProgramFilesX86')
    )) {
        if (-not [string]::IsNullOrWhiteSpace($p)) {
            try {
                $pfFull = [System.IO.Path]::GetFullPath($p).TrimEnd('\')
                if (-not ($pfCandidates -contains $pfFull)) {
                    $pfCandidates.Add($pfFull)
                }
            }
            catch {}
        }
    }

    foreach ($pf in $pfCandidates) {
        if ($full.Equals($pf, [System.StringComparison]::OrdinalIgnoreCase) -or
            $full.StartsWith($pf + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }
    }

    return $false
}

function Test-ValidReleaseTag {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Tag = '',

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource
    )

    if ([string]::IsNullOrWhiteSpace($Tag)) {
        return $false
    }
    $pattern = if ($TestOnlyTrustSource) {
        '\Av\d+\.\d+\.\d+(?:-rc\.\d+)?\z'
    }
    else {
        '\Av\d+\.\d+\.\d+\z'
    }
    return [regex]::IsMatch($Tag, $pattern)
}

function Assert-ValidReleaseTag {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Tag,

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource
    )

    if (-not (Test-ValidReleaseTag -Tag $Tag -TestOnlyTrustSource:$TestOnlyTrustSource)) {
        throw "Invalid release tag '${Tag}': expected vX.Y.Z" + $(if ($TestOnlyTrustSource) { ' (or vX.Y.Z-rc.N under -TestOnlyTrustSource).' } else { '.' })
    }
    return $Tag
}

function ConvertFrom-SemVerString {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Version
    )

    $m = [regex]::Match($Version.Trim(), '\Av?(\d+)\.(\d+)\.(\d+)(?:-rc\.(\d+))?\z')
    if (-not $m.Success) {
        throw "Invalid semantic version '${Version}'."
    }

    $isPre = $m.Groups[4].Success
    $rcNum = if ($isPre) { [int]$m.Groups[4].Value } else { 0 }
    return [pscustomobject]@{
        Major        = [int]$m.Groups[1].Value
        Minor        = [int]$m.Groups[2].Value
        Patch        = [int]$m.Groups[3].Value
        IsPrerelease = $isPre
        RcNum        = $rcNum
    }
}

function Compare-SemVerStrings {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Left,

        [Parameter(Mandatory = $true)]
        [string]$Right
    )

    $a = ConvertFrom-SemVerString -Version $Left
    $b = ConvertFrom-SemVerString -Version $Right

    foreach ($field in @('Major', 'Minor', 'Patch')) {
        if ($a.$field -lt $b.$field) { return -1 }
        if ($a.$field -gt $b.$field) { return 1 }
    }
    if ($a.IsPrerelease -and (-not $b.IsPrerelease)) { return -1 }
    if ((-not $a.IsPrerelease) -and $b.IsPrerelease) { return 1 }
    if ($a.IsPrerelease -and $b.IsPrerelease) {
        if ($a.RcNum -lt $b.RcNum) { return -1 }
        if ($a.RcNum -gt $b.RcNum) { return 1 }
    }
    return 0
}

function Read-ProvisionerManifestMeta {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$MetaPath,

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource
    )

    Assert-PathNotReparsePoint -Path $MetaPath -Context 'manifest-meta.json'
    $raw = [System.IO.File]::ReadAllText($MetaPath, [System.Text.Encoding]::UTF8)
    $parsed = $raw | ConvertFrom-Json
    if ($null -eq $parsed) {
        throw "Failed parsing manifest-meta.json at '${MetaPath}'."
    }

    $proto = 0
    if ($null -eq $parsed.PSObject.Properties['protocol'] -or (-not [int]::TryParse([string]$parsed.protocol, [ref]$proto)) -or $proto -lt 1) {
        throw "Invalid manifest-meta.json protocol '$($parsed.protocol)'."
    }

    $ver = if ($null -ne $parsed.PSObject.Properties['version']) { ([string]$parsed.version).Trim() } else { '' }
    $null = ConvertFrom-SemVerString -Version $ver

    $tag = if ($null -ne $parsed.PSObject.Properties['releaseTag']) { ([string]$parsed.releaseTag).Trim() } else { '' }
    $null = Assert-ValidReleaseTag -Tag $tag -TestOnlyTrustSource:$TestOnlyTrustSource

    $verCore = ($ver -split '-', 2)[0]
    if ($tag -ne "v$ver" -and $tag -ne "v$verCore") {
        throw "manifest-meta.json releaseTag '${tag}' does not match version '${ver}'."
    }

    return [pscustomobject]@{
        protocol   = $proto
        version    = $ver
        releaseTag = $tag
    }
}

function Read-ProvisionerJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProvisionerJsonPath,

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource
    )

    if (-not [System.IO.File]::Exists($ProvisionerJsonPath)) {
        return $null
    }
    Assert-PathNotReparsePoint -Path $ProvisionerJsonPath -Context 'provisioner.json'
    $raw = [System.IO.File]::ReadAllText($ProvisionerJsonPath, [System.Text.Encoding]::UTF8)
    if ([string]::IsNullOrWhiteSpace($raw)) {
        return $null
    }
    $parsed = $raw | ConvertFrom-Json
    if ($null -eq $parsed) {
        return $null
    }

    $proto = 0
    if ($null -eq $parsed.PSObject.Properties['protocol'] -or (-not [int]::TryParse([string]$parsed.protocol, [ref]$proto)) -or $proto -lt 1) {
        return $null
    }
    $catVer = 0
    if ($null -eq $parsed.PSObject.Properties['catalogVersion'] -or (-not [int]::TryParse([string]$parsed.catalogVersion, [ref]$catVer)) -or $catVer -lt 1) {
        return $null
    }
    $ver = if ($null -ne $parsed.PSObject.Properties['version']) { ([string]$parsed.version).Trim() } else { '' }
    try { $null = ConvertFrom-SemVerString -Version $ver } catch { return $null }
    $tag = if ($null -ne $parsed.PSObject.Properties['releaseTag']) { ([string]$parsed.releaseTag).Trim() } else { '' }
    if (-not (Test-ValidReleaseTag -Tag $tag -TestOnlyTrustSource:$TestOnlyTrustSource)) {
        return $null
    }

    $filesMap = @{}
    if ($null -ne $parsed.PSObject.Properties['files'] -and $null -ne $parsed.files) {
        foreach ($fp in $parsed.files.PSObject.Properties) {
            $filesMap[([string]$fp.Name).Replace('\', '/')] = ([string]$fp.Value).Trim().ToUpperInvariant()
        }
    }

    return [pscustomobject]@{
        protocol       = $proto
        version        = $ver
        releaseTag     = $tag
        catalogVersion = $catVer
        installedAtUtc = if ($null -ne $parsed.PSObject.Properties['installedAtUtc']) { [string]$parsed.installedAtUtc } else { '' }
        files          = $filesMap
    }
}

function Write-ProvisionerJsonFile {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$InstallDir,

        [Parameter(Mandatory = $true)]
        [pscustomobject]$Meta,

        [Parameter(Mandatory = $true)]
        [int]$CatalogVersion,

        [Parameter(Mandatory = $false)]
        [string]$OutputPath = ''
    )

    $targetPath = if ([string]::IsNullOrWhiteSpace($OutputPath)) {
        [System.IO.Path]::Combine($InstallDir, 'provisioner.json')
    }
    else {
        $OutputPath
    }

    $filesOrdered = [ordered]@{}
    $sortedRelPaths = @($script:ProvisionerExpectedFiles | Sort-Object)
    foreach ($rel in $sortedRelPaths) {
        $diskPath = [System.IO.Path]::Combine($InstallDir, ($rel -replace '/', '\'))
        $filesOrdered[$rel] = Get-FileSha256Hex -FilePath $diskPath
    }

    $payload = [ordered]@{
        protocol       = [int]$Meta.protocol
        version        = [string]$Meta.version
        releaseTag     = [string]$Meta.releaseTag
        catalogVersion = [int]$CatalogVersion
        installedAtUtc = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
        files          = $filesOrdered
    }

    $jsonText = ($payload | ConvertTo-Json -Depth 4) + "`n"
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($targetPath, $jsonText, $utf8NoBom)
}

function Move-CwdOutOfDirectory {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$TargetDir
    )

    try {
        $fullTarget = [System.IO.Path]::GetFullPath($TargetDir).TrimEnd('\')
        $parentDir = [System.IO.Path]::GetDirectoryName($fullTarget)
        if ([string]::IsNullOrWhiteSpace($parentDir) -or (-not [System.IO.Directory]::Exists($parentDir))) {
            $parentDir = [System.Environment]::SystemDirectory
        }

        $psLoc = $ExecutionContext.SessionState.Path.CurrentFileSystemLocation.ProviderPath.TrimEnd('\')
        if ($psLoc.Equals($fullTarget, [System.StringComparison]::OrdinalIgnoreCase) -or
            $psLoc.StartsWith($fullTarget + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
            Set-Location -LiteralPath $parentDir
        }

        $envCwd = ([System.Environment]::CurrentDirectory).TrimEnd('\')
        if ($envCwd.Equals($fullTarget, [System.StringComparison]::OrdinalIgnoreCase) -or
            $envCwd.StartsWith($fullTarget + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
            [System.Environment]::CurrentDirectory = $parentDir
        }
    }
    catch {}
}

# ==============================================================================
# Locked-Down GitHub HTTPS Transport & SHA256SUMS.txt Verification
# ==============================================================================

function Test-IsNetworkException {
    param([Parameter(Mandatory = $true)][System.Exception]$Exception)

    $cur = $Exception
    while ($null -ne $cur) {
        if ($cur -is [System.Net.WebException] -or
            $cur -is [System.TimeoutException] -or
            $cur -is [System.Net.Sockets.SocketException]) {
            return $true
        }
        if ($cur.Message -match '(?i)timed out|timeout|network|offline|could not be resolved|unable to connect|connection was closed|name resolution') {
            return $true
        }
        $cur = $cur.InnerException
    }
    return $false
}

function Assert-AllowedDownloadUri {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [System.Uri]$Uri,

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource
    )

    $hostName = $Uri.Host.ToLowerInvariant()
    if ($TestOnlyTrustSource -and ($hostName -in @('127.0.0.1', 'localhost', '::1')) -and ($Uri.Scheme -in @('http', 'https'))) {
        return
    }

    if ($Uri.Scheme -ne 'https') {
        throw "Disallowed URL scheme '$($Uri.Scheme)' for '${Uri}': HTTPS is required."
    }
    if (-not $Uri.IsDefaultPort) {
        throw "Disallowed non-default port $($Uri.Port) for '${Uri}': HTTPS default port 443 is required."
    }
    if ($script:TrustedGitHubHosts -notcontains $hostName) {
        throw "Disallowed download host '$($Uri.Host)' for '${Uri}': host is not in GitHub allowlist."
    }
}

function Invoke-LockedGitHubDownload {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RelativePath,

        [Parameter(Mandatory = $false)]
        [ValidateSet('GET', 'HEAD')]
        [string]$Method = 'GET',

        [Parameter(Mandatory = $false)]
        [int]$MaxBytes = 262144,

        [Parameter(Mandatory = $false)]
        [int]$TimeoutMs = 30000,

        [Parameter(Mandatory = $false)]
        [switch]$StopAtRedirect,

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$MockGitHubBaseUrl = ''
    )

    $secProto = [System.Net.SecurityProtocolType]::Tls12
    if ([Enum]::IsDefined([System.Net.SecurityProtocolType], 'Tls13')) {
        $secProto = $secProto -bor [System.Net.SecurityProtocolType]::Tls13
    }
    [System.Net.ServicePointManager]::SecurityProtocol = $secProto

    $effectiveBase = "https://github.com/$($script:TrustedGitHubRepo)"
    $rawMock = if (-not [string]::IsNullOrWhiteSpace($MockGitHubBaseUrl)) {
        $MockGitHubBaseUrl
    }
    elseif ($TestOnlyTrustSource -and (-not [string]::IsNullOrWhiteSpace($env:CRB_TEST_GITHUB_BASE_URL))) {
        $env:CRB_TEST_GITHUB_BASE_URL
    }
    else {
        ''
    }

    if (-not [string]::IsNullOrWhiteSpace($rawMock)) {
        if (-not $TestOnlyTrustSource) {
            throw 'Mock GitHub base URL is strictly forbidden without -TestOnlyTrustSource.'
        }
        $mockUri = [System.Uri]$rawMock
        Assert-AllowedDownloadUri -Uri $mockUri -TestOnlyTrustSource:$TestOnlyTrustSource
        $effectiveBase = $rawMock.TrimEnd('/')
    }

    $rel = $RelativePath.TrimStart('/')
    $curUri = [System.Uri]::new("${effectiveBase}/${rel}")
    Assert-AllowedDownloadUri -Uri $curUri -TestOnlyTrustSource:$TestOnlyTrustSource

    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
    $maxHops = 5

    for ($hop = 0; $hop -le $maxHops; $hop++) {
        $remMs = [int][math]::Ceiling(($deadline - [DateTime]::UtcNow).TotalMilliseconds)
        if ($remMs -le 0) {
            throw [System.TimeoutException]::new("Download timed out after ${TimeoutMs} ms for '${curUri}'.")
        }

        $req = [System.Net.HttpWebRequest]([System.Net.WebRequest]::Create($curUri))
        $req.Method = $Method
        $req.AllowAutoRedirect = $false
        $req.UserAgent = 'CRB-Provisioner/3.0'
        $req.Timeout = $remMs
        $req.ReadWriteTimeout = $remMs

        $resp = $null
        try {
            try {
                $resp = [System.Net.HttpWebResponse]$req.GetResponse()
            }
            catch [System.Net.WebException] {
                if ($null -ne $_.Exception.Response) {
                    $resp = [System.Net.HttpWebResponse]$_.Exception.Response
                }
                else {
                    throw
                }
            }

            $statusCode = [int]$resp.StatusCode
            if ($statusCode -in @(301, 302, 303, 307, 308)) {
                $loc = $resp.Headers['Location']
                if ([string]::IsNullOrWhiteSpace($loc)) {
                    throw "Redirect response (${statusCode}) from '${curUri}' is missing Location header."
                }
                $nextUri = [System.Uri]::new($curUri, $loc)
                Assert-AllowedDownloadUri -Uri $nextUri -TestOnlyTrustSource:$TestOnlyTrustSource

                if ($StopAtRedirect) {
                    return [pscustomobject]@{
                        StatusCode  = $statusCode
                        Location    = $nextUri.AbsoluteUri
                        FinalUri    = $curUri.AbsoluteUri
                        Bytes       = [byte[]]@()
                    }
                }

                $curUri = $nextUri
                if ($statusCode -eq 303 -and $Method -ne 'GET') {
                    $Method = 'GET'
                }
                continue
            }

            if ($statusCode -lt 200 -or $statusCode -ge 300) {
                return [pscustomobject]@{
                    StatusCode  = $statusCode
                    Location    = $null
                    FinalUri    = $curUri.AbsoluteUri
                    Bytes       = [byte[]]@()
                }
            }

            if ($Method -eq 'HEAD') {
                return [pscustomobject]@{
                    StatusCode  = $statusCode
                    Location    = $null
                    FinalUri    = $curUri.AbsoluteUri
                    Bytes       = [byte[]]@()
                }
            }

            if ($resp.ContentLength -gt $MaxBytes) {
                throw "Response from '${curUri}' exceeds size cap (${MaxBytes} bytes; Content-Length=$($resp.ContentLength))."
            }

            $respStream = $resp.GetResponseStream()
            $ms = New-Object System.IO.MemoryStream
            try {
                $buf = New-Object byte[] 16384
                [int64]$total = 0
                while ($true) {
                    $remReadMs = [int][math]::Ceiling(($deadline - [DateTime]::UtcNow).TotalMilliseconds)
                    if ($remReadMs -le 0) {
                        throw [System.TimeoutException]::new("Download read timed out after ${TimeoutMs} ms for '${curUri}'.")
                    }
                    $readCount = $respStream.Read($buf, 0, $buf.Length)
                    if ($readCount -le 0) { break }
                    $total += $readCount
                    if ($total -gt $MaxBytes) {
                        throw "Response body from '${curUri}' exceeded maximum allowed size (${MaxBytes} bytes)."
                    }
                    $ms.Write($buf, 0, $readCount)
                }
                return [pscustomobject]@{
                    StatusCode = $statusCode
                    Location   = $null
                    FinalUri   = $curUri.AbsoluteUri
                    Bytes      = $ms.ToArray()
                }
            }
            finally {
                $ms.Dispose()
                if ($null -ne $respStream) { $respStream.Dispose() }
            }
        }
        finally {
            if ($null -ne $resp) { $resp.Dispose() }
        }
    }

    throw "Exceeded maximum redirect hops (${maxHops}) downloading '${RelativePath}'."
}

function Resolve-LatestGitHubReleaseTag {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [int]$TimeoutMs = 30000,

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$MockGitHubBaseUrl = ''
    )

    $res = Invoke-LockedGitHubDownload `
        -RelativePath 'releases/latest' `
        -Method 'HEAD' `
        -TimeoutMs $TimeoutMs `
        -StopAtRedirect `
        -TestOnlyTrustSource:$TestOnlyTrustSource `
        -MockGitHubBaseUrl $MockGitHubBaseUrl

    if ($res.StatusCode -eq 404 -or $res.StatusCode -eq 410) {
        return $null
    }

    if ($res.StatusCode -in @(301, 302, 303, 307, 308)) {
        $loc = [string]$res.Location
        $locUri = [System.Uri]$loc
        $absPath = $locUri.AbsolutePath.TrimEnd('/')
        # Cleanly treat .../releases (no /tag/<tag> segment before first release) as $null
        if ($absPath -match '/releases$') {
            return $null
        }
        if ($absPath -match '/releases/tag/([^/]+)$') {
            $tag = [System.Uri]::UnescapeDataString($Matches[1])
            return (Assert-ValidReleaseTag -Tag $tag -TestOnlyTrustSource:$TestOnlyTrustSource)
        }
        throw "Unexpected /releases/latest redirect location '${loc}'."
    }

    if ($res.StatusCode -ge 200 -and $res.StatusCode -lt 300) {
        $finalUri = [System.Uri]$res.FinalUri
        $finalPath = $finalUri.AbsolutePath.TrimEnd('/')
        if ($finalPath -match '/releases/tag/([^/]+)$') {
            $tag = [System.Uri]::UnescapeDataString($Matches[1])
            return (Assert-ValidReleaseTag -Tag $tag -TestOnlyTrustSource:$TestOnlyTrustSource)
        }
        return $null
    }

    throw "Unexpected HTTP status $($res.StatusCode) querying /releases/latest."
}

function Read-VerifiedSha256Sums {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [byte[]]$SumsBytes
    )

    $text = ([System.Text.UTF8Encoding]::new($false, $true)).GetString($SumsBytes)
    if ([string]::IsNullOrWhiteSpace($text)) {
        throw 'SHA256SUMS.txt is empty.'
    }

    $map = @{}
    foreach ($rawLine in ($text -split "\r?\n")) {
        $line = $rawLine.Trim()
        if ([string]::IsNullOrEmpty($line)) { continue }
        if ($line -notmatch '\A([0-9a-fA-F]{64})\s+\*?([^\s/\\]+)\z') {
            throw "Malformed line in SHA256SUMS.txt: '${rawLine}'."
        }
        $hash = $Matches[1].ToUpperInvariant()
        $fileName = $Matches[2]
        $map[$fileName] = $hash
    }

    foreach ($reqAsset in @('CRB-Provisioner.zip', 'trusted-aim-releases.json')) {
        if (-not $map.ContainsKey($reqAsset)) {
            throw "SHA256SUMS.txt is missing required entry '${reqAsset}'."
        }
    }
    return $map
}

function Get-BytesSha256Hex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [byte[]]$Bytes
    )

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hashBytes = $sha.ComputeHash($Bytes)
        return ([System.BitConverter]::ToString($hashBytes) -replace '-', '').ToUpperInvariant()
    }
    finally {
        $sha.Dispose()
    }
}

function Assert-NotSameProtocolDowngrade {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [pscustomobject]$ExistingMeta = $null,

        [Parameter(Mandatory = $true)]
        [pscustomobject]$TargetMeta,

        [Parameter(Mandatory = $false)]
        [int]$ExistingCatalogVersion = 0,

        [Parameter(Mandatory = $false)]
        [int]$TargetCatalogVersion = 0,

        [Parameter(Mandatory = $false)]
        [switch]$AllowProtocolAlignment
    )

    if ($null -eq $ExistingMeta) {
        return
    }

    if ([int]$TargetMeta.protocol -lt [int]$ExistingMeta.protocol) {
        if (-not $AllowProtocolAlignment) {
            throw "Refusing protocol downgrade from protocol $($ExistingMeta.protocol) to $($TargetMeta.protocol) without -AllowProtocolAlignment."
        }
        return
    }

    if ([int]$TargetMeta.protocol -eq [int]$ExistingMeta.protocol) {
        $cmp = Compare-SemVerStrings -Left $TargetMeta.version -Right $ExistingMeta.version
        if ($cmp -lt 0) {
            throw "Refusing same-protocol version downgrade from $($ExistingMeta.version) to $($TargetMeta.version)."
        }
        if ($cmp -eq 0 -and $ExistingCatalogVersion -gt 0 -and $TargetCatalogVersion -gt 0 -and $TargetCatalogVersion -lt $ExistingCatalogVersion) {
            throw "Refusing same-protocol catalog downgrade from catalogVersion ${ExistingCatalogVersion} to ${TargetCatalogVersion}."
        }
    }
}

# ==============================================================================
# Release Zip Inspection & Staging (Zero C# Type Compilation)
# ==============================================================================

function Expand-ProvisionerZipBytesToTemp {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [byte[]]$ZipBytes,

        [Parameter(Mandatory = $true)]
        [string]$DestinationRoot,

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource
    )

    [void][System.Reflection.Assembly]::LoadWithPartialName('System.IO.Compression')
    [void][System.Reflection.Assembly]::LoadWithPartialName('System.IO.Compression.FileSystem')

    if (-not [System.IO.Directory]::Exists($DestinationRoot)) {
        [void][System.IO.Directory]::CreateDirectory($DestinationRoot)
    }

    $ms = New-Object System.IO.MemoryStream(, $ZipBytes)
    $zip = $null
    $seenFiles = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    try {
        $zip = New-Object System.IO.Compression.ZipArchive($ms, [System.IO.Compression.ZipArchiveMode]::Read, $false)
        foreach ($entry in $zip.Entries) {
            if ([string]::IsNullOrEmpty($entry.Name) -and ($entry.FullName.EndsWith('/') -or $entry.FullName.EndsWith('\'))) {
                continue
            }
            $normEntry = ($entry.FullName -replace '\\', '/').TrimStart('/')
            $destPath = Test-ZipEntrySafePath -EntryFullName $normEntry -DestinationRoot $DestinationRoot
            if ($script:ProvisionerExpectedFiles -notcontains $normEntry) {
                throw "CRB-Provisioner.zip contains unexpected entry '${normEntry}'."
            }
            if (-not $seenFiles.Add($normEntry)) {
                throw "CRB-Provisioner.zip contains duplicate entry '${normEntry}'."
            }

            $parent = [System.IO.Path]::GetDirectoryName($destPath)
            if (-not [System.IO.Directory]::Exists($parent)) {
                [void][System.IO.Directory]::CreateDirectory($parent)
            }

            $entryStream = $entry.Open()
            $entryMs = New-Object System.IO.MemoryStream
            try {
                $entryStream.CopyTo($entryMs)
                [System.IO.File]::WriteAllBytes($destPath, $entryMs.ToArray())
            }
            finally {
                $entryMs.Dispose()
                $entryStream.Dispose()
            }
        }
    }
    finally {
        if ($null -ne $zip) { $zip.Dispose() }
        $ms.Dispose()
    }

    foreach ($req in $script:ProvisionerExpectedFiles) {
        if (-not $seenFiles.Contains($req)) {
            throw "CRB-Provisioner.zip is missing required file '${req}'."
        }
    }

    $meta = Read-ProvisionerManifestMeta -MetaPath ([System.IO.Path]::Combine($DestinationRoot, 'manifest-meta.json')) -TestOnlyTrustSource:$TestOnlyTrustSource
    $cat = Read-TrustedAimCatalog -CatalogPath ([System.IO.Path]::Combine($DestinationRoot, 'trusted-aim-releases.json'))
    return [pscustomobject]@{
        Meta    = $meta
        Catalog = $cat
    }
}

function Invoke-SmartCatalogOnlyUpdate {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$InstallDir,

        [Parameter(Mandatory = $true)]
        [byte[]]$CatalogBytes,

        [Parameter(Mandatory = $true)]
        [pscustomobject]$InstalledMeta,

        [Parameter(Mandatory = $true)]
        [int]$NewCatalogVersion
    )

    $catPath = [System.IO.Path]::Combine($InstallDir, 'trusted-aim-releases.json')
    $provJsonPath = [System.IO.Path]::Combine($InstallDir, 'provisioner.json')
    $guid = [guid]::NewGuid().ToString('N')
    $catTmp = "${catPath}.tmp.${guid}"
    $provTmp = "${provJsonPath}.tmp.${guid}"
    $catBackup = "${catPath}.bak.${guid}"

    $catSwapped = $false
    try {
        [System.IO.File]::WriteAllBytes($catTmp, $CatalogBytes)

        $newCatSha = Get-FileSha256Hex -FilePath $catTmp
        $rawProv = [System.IO.File]::ReadAllText($provJsonPath, [System.Text.Encoding]::UTF8)
        $provObj = $rawProv | ConvertFrom-Json
        $filesHash = [ordered]@{}
        foreach ($fp in $provObj.files.PSObject.Properties) {
            $filesHash[[string]$fp.Name] = [string]$fp.Value
        }
        $filesHash['trusted-aim-releases.json'] = $newCatSha
        $newProvObj = [ordered]@{
            protocol       = [int]$provObj.protocol
            version        = [string]$provObj.version
            releaseTag     = [string]$provObj.releaseTag
            catalogVersion = [int]$NewCatalogVersion
            installedAtUtc = [string]$provObj.installedAtUtc
            files          = $filesHash
        }
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($provTmp, (($newProvObj | ConvertTo-Json -Depth 4) + "`n"), $utf8NoBom)

        $swapWithRetry = {
            param([string]$Src, [string]$Dst, [string]$Bak)
            $bakArg = if ([string]::IsNullOrEmpty($Bak)) { [NullString]::Value } else { $Bak }
            for ($attempt = 1; $attempt -le 8; $attempt++) {
                try {
                    if ([System.IO.File]::Exists($Dst)) {
                        [System.IO.File]::Replace($Src, $Dst, $bakArg)
                    }
                    else {
                        [System.IO.File]::Move($Src, $Dst)
                    }
                    return
                }
                catch {
                    if ($attempt -ge 8) { throw }
                    Start-Sleep -Milliseconds (50 * $attempt)
                }
            }
        }

        & $swapWithRetry $catTmp $catPath $catBackup
        $catSwapped = $true
        & $swapWithRetry $provTmp $provJsonPath $null
    }
    catch {
        if ($catSwapped -and [System.IO.File]::Exists($catBackup)) {
            try {
                if ([System.IO.File]::Exists($catPath)) {
                    [System.IO.File]::Replace($catBackup, $catPath, [NullString]::Value)
                }
                else {
                    [System.IO.File]::Move($catBackup, $catPath)
                }
            }
            catch {}
        }
        throw
    }
    finally {
        foreach ($tmp in @($catTmp, $provTmp, $catBackup)) {
            if ([System.IO.File]::Exists($tmp)) {
                try { [System.IO.File]::Delete($tmp) } catch {}
            }
        }
    }
}

# ==============================================================================
# Remove-InstalledProvisionerDir (Uninstall / Teardown Cleanup)
# ==============================================================================

function Remove-InstalledProvisionerDir {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$InstallDir = '',

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource
    )

    $targetDir = if (-not [string]::IsNullOrWhiteSpace($InstallDir)) {
        $InstallDir
    }
    elseif ($TestOnlyTrustSource) {
        ''
    }
    else {
        $script:DefaultProvisionerInstallDir
    }

    if ([string]::IsNullOrWhiteSpace($targetDir)) {
        return
    }
    if ($TestOnlyTrustSource -and (Test-IsProgramFilesSubpath -Path $targetDir)) {
        throw "Refusing Remove-InstalledProvisionerDir on Program Files path '${targetDir}' under -TestOnlyTrustSource."
    }
    if (-not [System.IO.Directory]::Exists($targetDir)) {
        return
    }

    Move-CwdOutOfDirectory -TargetDir $targetDir

    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try {
            $attrs = [System.IO.File]::GetAttributes($targetDir)
            if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                [System.IO.Directory]::Delete($targetDir, $false)
                return
            }
            Clear-DirectoryContentsReparseSafe -Path $targetDir
            if (([System.IO.Directory]::GetFileSystemEntries($targetDir)).Count -eq 0) {
                [System.IO.Directory]::Delete($targetDir, $false)
            }
            return
        }
        catch {
            if ($attempt -ge 5) {
                Write-Warning "Failed removing installed provisioner directory '${targetDir}': $($_.Exception.Message)"
                return
            }
            Start-Sleep -Milliseconds (100 * $attempt)
        }
    }
}

# ==============================================================================
# InstallSelf Mutex, Staging & Atomic Swap
# ==============================================================================

function Enter-ProvisionerInstallMutex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource
    )

    $mutexName = if ($TestOnlyTrustSource) {
        "Local\$($script:ProvisionerInstallMutexName)-Test"
    }
    else {
        "Global\$($script:ProvisionerInstallMutexName)"
    }

    $created = $false
    $mutex = $null
    if ((-not $TestOnlyTrustSource) -and $mutexName.StartsWith('Global\')) {
        try {
            $sec = New-Object System.Security.AccessControl.MutexSecurity
            $sysSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
            $admSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
            $sec.AddAccessRule((New-Object System.Security.AccessControl.MutexAccessRule($sysSid, [System.Security.AccessControl.MutexRights]::FullControl, [System.Security.AccessControl.AccessControlType]::Allow)))
            $sec.AddAccessRule((New-Object System.Security.AccessControl.MutexAccessRule($admSid, [System.Security.AccessControl.MutexRights]::FullControl, [System.Security.AccessControl.AccessControlType]::Allow)))
            $mutex = New-Object System.Threading.Mutex($false, $mutexName, [ref]$created, $sec)
        }
        catch {
            $mutex = New-Object System.Threading.Mutex($false, $mutexName, [ref]$created)
        }
    }
    else {
        $mutex = New-Object System.Threading.Mutex($false, $mutexName, [ref]$created)
    }

    $acquired = $false
    try {
        try {
            $acquired = $mutex.WaitOne(15000)
        }
        catch [System.Threading.AbandonedMutexException] {
            $acquired = $true
        }
        if (-not $acquired) {
            throw "Timed out waiting for provisioner install mutex '${mutexName}'."
        }
        return [pscustomobject]@{
            Mutex = $mutex
            Owned = $true
            Name  = $mutexName
        }
    }
    catch {
        if ($null -ne $mutex) {
            try { $mutex.Dispose() } catch {}
        }
        throw
    }
}

function Exit-ProvisionerInstallMutex {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [pscustomobject]$Handle = $null
    )

    Exit-ProvisionerActiveMutex -Handle $Handle
}

function Assert-ProvisionerSourceTreeSafe {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$SourceDir,

        [Parameter(Mandatory = $false)]
        [switch]$AllowProvisionerJson,

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource
    )

    if (-not (Test-PathHierarchyNoReparsePoint -Path $SourceDir)) {
        throw "Unsafe provisioner source directory '${SourceDir}': ReparsePoint detected in path chain."
    }

    $sourceFull = [System.IO.Path]::GetFullPath($SourceDir).TrimEnd('\')
    $libDir = [System.IO.Path]::Combine($sourceFull, 'lib')
    Assert-PathNotReparsePoint -Path $libDir -ExpectDirectory -Context 'Provisioner lib directory'

    # Reject unexpected .ps1/.json files anywhere under $SourceDir
    $allowedRelSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($rf in $script:ProvisionerExpectedFiles) {
        [void]$allowedRelSet.Add($rf)
    }
    if ($AllowProvisionerJson) {
        [void]$allowedRelSet.Add('provisioner.json')
    }

    $dirInfo = New-Object System.IO.DirectoryInfo($sourceFull)
    foreach ($subDir in @($dirInfo.GetDirectories('*', [System.IO.SearchOption]::AllDirectories))) {
        if (($subDir.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Unsafe subdirectory in provisioner source: '$($subDir.FullName)' (ReparsePoint)."
        }
        $subStreams = @(Get-Item -LiteralPath $subDir.FullName -Stream * -ErrorAction Stop | Where-Object { $_.Stream -notin @(':$DATA', 'Zone.Identifier') })
        if ($subStreams.Count -gt 0) {
            throw "Unexpected alternate data stream on directory '$($subDir.FullName)'."
        }
    }

    $actualFilesSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($fi in @($dirInfo.GetFiles('*', [System.IO.SearchOption]::AllDirectories))) {
        if (($fi.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Unsafe file in provisioner source: '$($fi.FullName)' (ReparsePoint)."
        }
        $rel = $fi.FullName.Substring($sourceFull.Length).TrimStart('\').Replace('\', '/')
        $ext = $fi.Extension.ToLowerInvariant()
        if ($ext -eq '.ps1' -or $ext -eq '.json') {
            if (-not $allowedRelSet.Contains($rel)) {
                throw "Unexpected script/JSON file in provisioner source: '${rel}'."
            }
        }
        [void]$actualFilesSet.Add($rel)

        # Reject any non-:Zone.Identifier ADS (InstallSelf strips :Zone.Identifier during $DATA-only copy)
        $badStreams = @(Get-Item -LiteralPath $fi.FullName -Stream * -ErrorAction Stop | Where-Object { $_.Stream -notin @(':$DATA', 'Zone.Identifier') })
        if ($badStreams.Count -gt 0) {
            $names = ($badStreams | ForEach-Object { $_.Stream }) -join ', '
            throw "Unexpected alternate data stream(s) on '${rel}': ${names}."
        }
    }

    foreach ($req in $script:ProvisionerExpectedFiles) {
        if (-not $actualFilesSet.Contains($req)) {
            if ($TestOnlyTrustSource -and (-not $AllowProvisionerJson) -and $req -eq 'lib/SafeDelete.ps1') {
                $repoParent = [System.IO.Path]::GetDirectoryName($sourceFull)
                $candSharedDir = if (-not [string]::IsNullOrWhiteSpace($repoParent)) { [System.IO.Path]::Combine($repoParent, 'shared') } else { '' }
                $candSharedPs = if (-not [string]::IsNullOrWhiteSpace($candSharedDir)) { [System.IO.Path]::Combine($candSharedDir, 'ps') } else { '' }
                $candSharedSd = if (-not [string]::IsNullOrWhiteSpace($candSharedPs)) { [System.IO.Path]::Combine($candSharedPs, 'SafeDelete.ps1') } else { '' }
                if ((-not [string]::IsNullOrWhiteSpace($candSharedSd)) -and [System.IO.File]::Exists($candSharedSd)) {
                    foreach ($sp in @($candSharedDir, $candSharedPs, $candSharedSd)) {
                        if (([System.IO.File]::GetAttributes($sp) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                            throw "Unsafe shared SafeDelete path in source '${sp}': ReparsePoint detected."
                        }
                    }
                    $sdStreams = @(Get-Item -LiteralPath $candSharedSd -Stream * -ErrorAction Stop | Where-Object { $_.Stream -notin @(':$DATA', 'Zone.Identifier') })
                    if ($sdStreams.Count -gt 0) {
                        $sdNames = ($sdStreams | ForEach-Object { $_.Stream }) -join ', '
                        throw "Unexpected alternate data stream(s) on 'shared/ps/SafeDelete.ps1': ${sdNames}."
                    }
                    continue
                }
            }
            throw "Required provisioner file missing from source '${sourceFull}': '${req}'."
        }
    }
}

function Remove-ProvisionerStagingDirsSafe {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowNull()]
        [string[]]$Paths = @()
    )

    $cleanupErrors = New-Object System.Collections.Generic.List[string]
    foreach ($dirPath in @($Paths)) {
        if ([string]::IsNullOrWhiteSpace($dirPath)) { continue }
        if (-not [System.IO.Directory]::Exists($dirPath)) { continue }
        try {
            Remove-DirectoryReparseSafe -Path $dirPath
        }
        catch {
            $errMsg = $_.Exception.Message
            [Console]::Error.WriteLine("[cached-ram-build] ERROR: SAFE_DELETE_FAILED path='${dirPath}' message=${errMsg}")
            $cleanupErrors.Add("Reparse-safe cleanup failed for '${dirPath}': ${errMsg}")
        }
    }
    if ($cleanupErrors.Count -gt 0) {
        throw ($cleanupErrors -join '; ')
    }
}

function Resolve-InstallSelfSourceTree {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$LocalSourcePath = '',

        [Parameter(Mandatory = $true)]
        [string]$DefaultSourceRoot,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$ReleaseTag = '',

        [Parameter(Mandatory = $true)]
        [string]$TargetFull,

        [Parameter(Mandatory = $false)]
        [switch]$AllowProtocolAlignment,

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource,

        [Parameter(Mandatory = $true)]
        [ref]$TempExtractDirRef
    )

    $effectiveSourceDir = ''
    if (-not [string]::IsNullOrWhiteSpace($LocalSourcePath)) {
        if ($LocalSourcePath.StartsWith('\\') -or $LocalSourcePath -match '\A[A-Za-z][A-Za-z0-9+.-]*://') {
            throw "Unsafe -LocalSourcePath '${LocalSourcePath}': UNC paths and URIs are forbidden."
        }
        $localFull = [System.IO.Path]::GetFullPath($LocalSourcePath)
        if ([System.IO.File]::Exists($localFull)) {
            $safeZipPath = Assert-SafeLocalPathChain -Path $localFull -AllowedExtensions @('.zip')
            $badZipStreams = @(Get-Item -LiteralPath $safeZipPath -Stream * -ErrorAction Stop | Where-Object { $_.Stream -notin @(':$DATA', 'Zone.Identifier') })
            if ($badZipStreams.Count -gt 0) {
                $names = ($badZipStreams | ForEach-Object { $_.Stream }) -join ', '
                throw "Unsafe -LocalSourcePath '${safeZipPath}': unexpected alternate data stream(s): ${names}."
            }
            $zipBytes = [System.IO.File]::ReadAllBytes($safeZipPath)
            $tempBase = if ($TestOnlyTrustSource) { [System.IO.Path]::GetTempPath() } else { Assert-AdminOnlyStagingBase }
            $tempDir = [System.IO.Path]::Combine($tempBase, 'crb_inst_zip_' + [guid]::NewGuid().ToString('N'))
            $TempExtractDirRef.Value = $tempDir
            $null = Expand-ProvisionerZipBytesToTemp -ZipBytes $zipBytes -DestinationRoot $tempDir -TestOnlyTrustSource:$TestOnlyTrustSource
            $effectiveSourceDir = $tempDir
        }
        elseif ([System.IO.Directory]::Exists($localFull)) {
            $effectiveSourceDir = Assert-SafeLocalPathChain -Path $localFull -RequireLeafDirectory
        }
        else {
            throw "-LocalSourcePath '${LocalSourcePath}' does not exist."
        }
    }
    else {
        $effectiveSourceDir = [System.IO.Path]::GetFullPath($DefaultSourceRoot).TrimEnd('\')
    }

    Assert-ProvisionerSourceTreeSafe -SourceDir $effectiveSourceDir -TestOnlyTrustSource:$TestOnlyTrustSource
    $targetMeta = Read-ProvisionerManifestMeta -MetaPath ([System.IO.Path]::Combine($effectiveSourceDir, 'manifest-meta.json')) -TestOnlyTrustSource:$TestOnlyTrustSource
    if (-not [string]::IsNullOrWhiteSpace($ReleaseTag)) {
        $null = Assert-ValidReleaseTag -Tag $ReleaseTag -TestOnlyTrustSource:$TestOnlyTrustSource
        if ($targetMeta.releaseTag -ne $ReleaseTag) {
            throw "ReleaseTag parity mismatch: manifest-meta.json releaseTag is '$($targetMeta.releaseTag)', expected '${ReleaseTag}'."
        }
    }
    $targetCatalog = Read-TrustedAimCatalog -CatalogPath ([System.IO.Path]::Combine($effectiveSourceDir, 'trusted-aim-releases.json'))

    $existingMeta = $null
    $existingCatalogVersion = 0
    if ([System.IO.Directory]::Exists($TargetFull)) {
        $existingMeta = Read-ProvisionerJson -ProvisionerJsonPath ([System.IO.Path]::Combine($TargetFull, 'provisioner.json')) -TestOnlyTrustSource:$TestOnlyTrustSource
        if ($null -ne $existingMeta) {
            $existingCatalogVersion = [int]$existingMeta.catalogVersion
        }
    }

    Assert-NotSameProtocolDowngrade `
        -ExistingMeta $existingMeta `
        -TargetMeta $targetMeta `
        -ExistingCatalogVersion $existingCatalogVersion `
        -TargetCatalogVersion ([int]$targetCatalog.catalogVersion) `
        -AllowProtocolAlignment:$AllowProtocolAlignment

    return [pscustomobject]@{
        SourceDir     = $effectiveSourceDir
        TargetMeta    = $targetMeta
        TargetCatalog = $targetCatalog
    }
}

function New-StagedProvisionerInstallDir {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$StageDir,

        [Parameter(Mandatory = $true)]
        [string]$SourceDir,

        [Parameter(Mandatory = $true)]
        [pscustomobject]$TargetMeta,

        [Parameter(Mandatory = $true)]
        [int]$CatalogVersion,

        [Parameter(Mandatory = $true)]
        [bool]$IsAdmin,

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource
    )

    [void][System.IO.Directory]::CreateDirectory($StageDir)
    [void][System.IO.Directory]::CreateDirectory([System.IO.Path]::Combine($StageDir, 'lib'))

    $dirSec = New-Object System.Security.AccessControl.DirectorySecurity
    $adminSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
    $systemSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
    $usersSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-545')
    $inheritFlags = ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)
    $propFlags = [System.Security.AccessControl.PropagationFlags]::None
    $allowType = [System.Security.AccessControl.AccessControlType]::Allow

    if ($IsAdmin) {
        $dirSec.SetOwner($adminSid)
    }
    $dirSec.SetAccessRuleProtection($true, $false)
    $dirSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($systemSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $inheritFlags, $propFlags, $allowType)))
    $dirSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($adminSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $inheritFlags, $propFlags, $allowType)))
    $dirSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($usersSid, [System.Security.AccessControl.FileSystemRights]::ReadAndExecute, $inheritFlags, $propFlags, $allowType)))
    if ((-not $IsAdmin) -and $TestOnlyTrustSource) {
        $curUserSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        $dirSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($curUserSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $inheritFlags, $propFlags, $allowType)))
    }
    [System.IO.Directory]::SetAccessControl($StageDir, $dirSec)

    # Copy ONLY $DATA stream bytes (strips :Zone.Identifier and any ADS)
    foreach ($rel in $script:ProvisionerExpectedFiles) {
        $srcFile = [System.IO.Path]::Combine($SourceDir, ($rel -replace '/', '\'))
        if ($TestOnlyTrustSource -and $rel -eq 'lib/SafeDelete.ps1' -and (-not [System.IO.File]::Exists($srcFile))) {
            $repoParent = [System.IO.Path]::GetDirectoryName($SourceDir)
            if (-not [string]::IsNullOrWhiteSpace($repoParent)) {
                $candSharedSd = [System.IO.Path]::Combine($repoParent, 'shared', 'ps', 'SafeDelete.ps1')
                if ([System.IO.File]::Exists($candSharedSd)) {
                    $srcFile = $candSharedSd
                }
            }
        }
        $dstFile = [System.IO.Path]::Combine($StageDir, ($rel -replace '/', '\'))
        $bytes = [System.IO.File]::ReadAllBytes($srcFile)
        [System.IO.File]::WriteAllBytes($dstFile, $bytes)
    }

    Write-ProvisionerJsonFile `
        -InstallDir $StageDir `
        -Meta $TargetMeta `
        -CatalogVersion $CatalogVersion
}

function Invoke-SwapProvisionerInstallDirs {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$NewStageDir,

        [Parameter(Mandatory = $true)]
        [string]$TargetFull,

        [Parameter(Mandatory = $true)]
        [string]$OldBackupDir
    )

    Move-CwdOutOfDirectory -TargetDir $TargetFull

    $movedExisting = $false
    $movedNew = $false
    $retryMoveDir = {
        param([string]$Src, [string]$Dst)
        for ($attempt = 1; $attempt -le 8; $attempt++) {
            try {
                [System.IO.Directory]::Move($Src, $Dst)
                return
            }
            catch {
                if ($attempt -ge 8) { throw }
                Start-Sleep -Milliseconds (50 * $attempt)
            }
        }
    }

    try {
        if ([System.IO.Directory]::Exists($TargetFull)) {
            $tAttrs = [System.IO.File]::GetAttributes($TargetFull)
            if (($tAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                [System.IO.Directory]::Delete($TargetFull, $false)
            }
            else {
                & $retryMoveDir $TargetFull $OldBackupDir
                $movedExisting = $true
            }
        }
        & $retryMoveDir $NewStageDir $TargetFull
        $movedNew = $true
    }
    catch {
        if ($movedExisting -and (-not $movedNew) -and [System.IO.Directory]::Exists($OldBackupDir) -and (-not [System.IO.Directory]::Exists($TargetFull))) {
            try { [System.IO.Directory]::Move($OldBackupDir, $TargetFull) } catch {}
        }
        throw
    }

    if ($movedExisting -and [System.IO.Directory]::Exists($OldBackupDir)) {
        for ($delAttempt = 1; $delAttempt -le 5; $delAttempt++) {
            try {
                Remove-DirectoryReparseSafe -Path $OldBackupDir
                break
            }
            catch {
                if ($delAttempt -lt 5) {
                    Start-Sleep -Milliseconds (50 * $delAttempt)
                }
            }
        }
    }
}

function Invoke-AimActionInstallSelf {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$InstallDir = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$LocalSourcePath = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$ReleaseTag = '',

        [Parameter(Mandatory = $false)]
        [switch]$AllowProtocolAlignment,

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource,

        [Parameter(Mandatory = $false)]
        [string]$ProvisionerSourceRoot = ''
    )

    $isAdmin = ([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if ((-not $TestOnlyTrustSource) -and (-not $isAdmin)) {
        throw 'InstallSelf requires Administrator privileges.'
    }

    $targetInstallDir = if (-not [string]::IsNullOrWhiteSpace($InstallDir)) {
        $InstallDir
    }
    else {
        $script:DefaultProvisionerInstallDir
    }

    if ($TestOnlyTrustSource -and (Test-IsProgramFilesSubpath -Path $targetInstallDir)) {
        throw "Refusing -InstallDir '${targetInstallDir}' under Program Files when -TestOnlyTrustSource is active."
    }

    $resolvedTarget = Resolve-ValidatedLocalPathSegments `
        -Path $targetInstallDir `
        -EmptyMessage 'InstallDir must not be empty.' `
        -ErrorPrefix 'Unsafe -InstallDir' `
        -AllowNonExistentTail
    $targetFull = $resolvedTarget.FullPath
    $targetParent = [System.IO.Path]::GetDirectoryName($targetFull)
    $targetLeaf = [System.IO.Path]::GetFileName($targetFull)
    if ([string]::IsNullOrWhiteSpace($targetParent) -or [string]::IsNullOrWhiteSpace($targetLeaf)) {
        throw "Invalid -InstallDir '${targetInstallDir}': must have a parent directory and folder name."
    }

    $defaultSourceRoot = if (-not [string]::IsNullOrWhiteSpace($ProvisionerSourceRoot)) {
        $ProvisionerSourceRoot
    }
    else {
        Split-Path -Parent $PSScriptRoot
    }

    $installMutex = Enter-ProvisionerInstallMutex -TestOnlyTrustSource:$TestOnlyTrustSource
    $tempExtractDir = ''
    $newStageDir = ''
    try {
        $srcInfo = Resolve-InstallSelfSourceTree `
            -LocalSourcePath $LocalSourcePath `
            -DefaultSourceRoot $defaultSourceRoot `
            -ReleaseTag $ReleaseTag `
            -TargetFull $targetFull `
            -AllowProtocolAlignment:$AllowProtocolAlignment `
            -TestOnlyTrustSource:$TestOnlyTrustSource `
            -TempExtractDirRef ([ref]$tempExtractDir)

        if (-not [System.IO.Directory]::Exists($targetParent)) {
            [void][System.IO.Directory]::CreateDirectory($targetParent)
        }
        Assert-PathNotReparsePoint -Path $targetParent -ExpectDirectory -Context 'Install parent directory'

        $guid = [guid]::NewGuid().ToString('N')
        $newStageDir = [System.IO.Path]::Combine($targetParent, "${targetLeaf}.new.${guid}")
        $oldBackupDir = [System.IO.Path]::Combine($targetParent, "${targetLeaf}.old.${guid}")

        New-StagedProvisionerInstallDir `
            -StageDir $newStageDir `
            -SourceDir $srcInfo.SourceDir `
            -TargetMeta $srcInfo.TargetMeta `
            -CatalogVersion ([int]$srcInfo.TargetCatalog.catalogVersion) `
            -IsAdmin $isAdmin `
            -TestOnlyTrustSource:$TestOnlyTrustSource

        Invoke-SwapProvisionerInstallDirs `
            -NewStageDir $newStageDir `
            -TargetFull $targetFull `
            -OldBackupDir $oldBackupDir

        [Console]::Out.WriteLine("[cached-ram-build] STATUS=INSTALL_SELF_OK DIR=${targetFull} VERSION=$($srcInfo.TargetMeta.version) PROTOCOL=$($srcInfo.TargetMeta.protocol)")
        return 0
    }
    finally {
        try {
            Remove-ProvisionerStagingDirsSafe -Paths @($tempExtractDir, $newStageDir)
        }
        finally {
            Exit-ProvisionerInstallMutex -Handle $installMutex
        }
    }
}

# ==============================================================================
# Unified Autonomous SelfUpdate (Zero C# Type Compilation)
# ==============================================================================

function Invoke-StageAndSpawnInstallSelf {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Tag,

        [Parameter(Mandatory = $true)]
        [string]$InstallDir,

        [Parameter(Mandatory = $true)]
        [byte[]]$ZipBytes,

        [Parameter(Mandatory = $false)]
        [switch]$AllowProtocolAlignment,

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource
    )

    $stageBase = if ($TestOnlyTrustSource) {
        [System.IO.Path]::GetTempPath()
    }
    else {
        Assert-AdminOnlyStagingBase
    }

    $stageDir = [System.IO.Path]::Combine($stageBase, 'crb_selfup_' + [guid]::NewGuid().ToString('N'))
    try {
        $null = Expand-ProvisionerZipBytesToTemp -ZipBytes $ZipBytes -DestinationRoot $stageDir -TestOnlyTrustSource:$TestOnlyTrustSource
        $stagedEntry = [System.IO.Path]::Combine($stageDir, 'Elevated-AimProvisioner.ps1')

        $psExe = Join-Path $PSHOME 'powershell.exe'
        $childArgs = New-Object System.Collections.Generic.List[string]
        $childArgs.Add('-NoProfile')
        $childArgs.Add('-ExecutionPolicy')
        $childArgs.Add('Bypass')
        $childArgs.Add('-File')
        $childArgs.Add($stagedEntry)
        $childArgs.Add('-Action')
        $childArgs.Add('InstallSelf')
        $childArgs.Add('-InstallDir')
        $childArgs.Add($InstallDir)
        $childArgs.Add('-ReleaseTag')
        $childArgs.Add($Tag)
        if ($AllowProtocolAlignment) {
            $childArgs.Add('-AllowProtocolAlignment')
        }
        if ($TestOnlyTrustSource) {
            $childArgs.Add('-TestOnlyTrustSource')
        }

        $res = Invoke-NativeProcess -FilePath $psExe -Arguments @($childArgs.ToArray()) -TimeoutMs 120000
        if (-not [string]::IsNullOrWhiteSpace($res.StdOut)) {
            [Console]::Out.Write($res.StdOut)
        }
        if (-not [string]::IsNullOrWhiteSpace($res.StdErr)) {
            [Console]::Error.Write($res.StdErr)
        }
        if ($res.ExitCode -ne 0) {
            throw "Child InstallSelf for '${Tag}' failed (exit $($res.ExitCode))."
        }
    }
    finally {
        Remove-ProvisionerStagingDirsSafe -Paths @($stageDir)
    }
}

function Get-VerifiedReleaseSumsAndBytes {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Tag,

        [Parameter(Mandatory = $true)]
        [ValidateSet('CRB-Provisioner.zip', 'trusted-aim-releases.json')]
        [string]$AssetName,

        [Parameter(Mandatory = $true)]
        [int]$TimeoutMs,

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$MockGitHubBaseUrl = ''
    )

    $sumsResp = Invoke-LockedGitHubDownload `
        -RelativePath "releases/download/${Tag}/SHA256SUMS.txt" `
        -Method 'GET' `
        -MaxBytes 65536 `
        -TimeoutMs $TimeoutMs `
        -TestOnlyTrustSource:$TestOnlyTrustSource `
        -MockGitHubBaseUrl $MockGitHubBaseUrl
    if ($sumsResp.StatusCode -lt 200 -or $sumsResp.StatusCode -ge 300) {
        throw "Failed downloading SHA256SUMS.txt for '${Tag}' (HTTP $($sumsResp.StatusCode))."
    }
    $sumsMap = Read-VerifiedSha256Sums -SumsBytes $sumsResp.Bytes

    $cap = if ($AssetName -eq 'CRB-Provisioner.zip') { 16777216 } else { 262144 }
    $assetResp = Invoke-LockedGitHubDownload `
        -RelativePath "releases/download/${Tag}/${AssetName}" `
        -Method 'GET' `
        -MaxBytes $cap `
        -TimeoutMs $TimeoutMs `
        -TestOnlyTrustSource:$TestOnlyTrustSource `
        -MockGitHubBaseUrl $MockGitHubBaseUrl
    if ($assetResp.StatusCode -lt 200 -or $assetResp.StatusCode -ge 300) {
        throw "Failed downloading '${AssetName}' for '${Tag}' (HTTP $($assetResp.StatusCode))."
    }

    $actualSha = Get-BytesSha256Hex -Bytes $assetResp.Bytes
    $expectedSha = $sumsMap[$AssetName]
    if ($actualSha -ne $expectedSha) {
        throw "SHA-256 mismatch for '${Tag}/${AssetName}': expected ${expectedSha}, got ${actualSha}."
    }

    return [pscustomobject]@{
        Bytes   = $assetResp.Bytes
        Sha256  = $actualSha
        SumsMap = $sumsMap
    }
}

function Read-LocalCatalogVersionInfo {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$CatalogPath
    )

    $valid = $false
    $version = 0
    if ([System.IO.File]::Exists($CatalogPath)) {
        try {
            $localCat = Read-TrustedAimCatalog -CatalogPath $CatalogPath
            $valid = $true
            $version = [int]$localCat.catalogVersion
        }
        catch {
            $valid = $false
            $version = 0
        }
    }
    return [pscustomobject]@{
        Valid   = $valid
        Version = $version
    }
}

function Invoke-ProbeProvisionerZipRelease {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Tag,

        [Parameter(Mandatory = $true)]
        [int]$TimeoutMs,

        [Parameter(Mandatory = $true)]
        [string]$ProbePrefix,

        [Parameter(Mandatory = $false)]
        [switch]$BestEffort,

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$MockGitHubBaseUrl = ''
    )

    $zipData = $null
    try {
        $zipData = Get-VerifiedReleaseSumsAndBytes `
            -Tag $Tag `
            -AssetName 'CRB-Provisioner.zip' `
            -TimeoutMs $TimeoutMs `
            -TestOnlyTrustSource:$TestOnlyTrustSource `
            -MockGitHubBaseUrl $MockGitHubBaseUrl
    }
    catch {
        if ($BestEffort -and (Test-IsNetworkException -Exception $_.Exception)) {
            return [pscustomobject]@{ Offline = $true; ZipData = $null; Info = $null }
        }
        throw
    }

    $probeBase = if ($TestOnlyTrustSource) {
        [System.IO.Path]::GetTempPath()
    }
    else {
        Assert-AdminOnlyStagingBase
    }
    $probeDir = [System.IO.Path]::Combine($probeBase, "${ProbePrefix}_" + [guid]::NewGuid().ToString('N'))
    $info = $null
    try {
        $info = Expand-ProvisionerZipBytesToTemp -ZipBytes $zipData.Bytes -DestinationRoot $probeDir -TestOnlyTrustSource:$TestOnlyTrustSource
    }
    finally {
        Remove-ProvisionerStagingDirsSafe -Paths @($probeDir)
    }

    return [pscustomobject]@{
        Offline = $false
        ZipData = $zipData
        Info    = $info
    }
}

function Invoke-SelfUpdateFastPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$LatestTag,

        [Parameter(Mandatory = $true)]
        [pscustomobject]$LatestZipData,

        [Parameter(Mandatory = $true)]
        [pscustomobject]$LatestInfo,

        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [pscustomobject]$InstalledMeta,

        [Parameter(Mandatory = $true)]
        [pscustomobject]$LocalCatalogInfo,

        [Parameter(Mandatory = $true)]
        [int]$MaxProtocol,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$TargetTag = '',

        [Parameter(Mandatory = $true)]
        [string]$TargetInstallDir,

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource
    )

    $needsZipInstall = $false
    if ($null -eq $InstalledMeta) {
        $needsZipInstall = $true
    }
    elseif ([int]$InstalledMeta.protocol -ne $MaxProtocol) {
        $meetsFloor = [string]::IsNullOrWhiteSpace($TargetTag) -or ((Compare-SemVerStrings -Left $LatestInfo.Meta.version -Right $TargetTag) -ge 0)
        if ($meetsFloor) {
            $needsZipInstall = $true
        }
    }
    else {
        $verCmp = Compare-SemVerStrings -Left $LatestInfo.Meta.version -Right $InstalledMeta.version
        if ($verCmp -gt 0) {
            $needsZipInstall = $true
        }
        elseif ($verCmp -eq 0 -and (([int]$LatestInfo.Catalog.catalogVersion -gt $LocalCatalogInfo.Version) -or (-not $LocalCatalogInfo.Valid))) {
            $needsZipInstall = $true
        }
        elseif ($verCmp -lt 0) {
            throw "Refusing same-protocol version downgrade from $($InstalledMeta.version) to $($LatestInfo.Meta.version)."
        }
    }

    if ($needsZipInstall) {
        $allowAlign = ($null -ne $InstalledMeta) -and ([int]$InstalledMeta.protocol -gt $MaxProtocol)
        Invoke-StageAndSpawnInstallSelf `
            -Tag $LatestTag `
            -InstallDir $TargetInstallDir `
            -ZipBytes $LatestZipData.Bytes `
            -AllowProtocolAlignment:$allowAlign `
            -TestOnlyTrustSource:$TestOnlyTrustSource
        [Console]::Out.WriteLine('[cached-ram-build] STATUS=SYNC_OK')
        return $true
    }

    $canReturnUpToDate = [string]::IsNullOrWhiteSpace($TargetTag) -or (
        ($null -ne $InstalledMeta) -and
        ([int]$InstalledMeta.protocol -eq $MaxProtocol) -and
        ((Compare-SemVerStrings -Left $InstalledMeta.version -Right $TargetTag) -ge 0)
    )
    if ($canReturnUpToDate) {
        [Console]::Out.WriteLine('[cached-ram-build] STATUS=SYNC_UP_TO_DATE')
        return $true
    }

    return $false
}

function Invoke-SelfUpdateTargetAlignment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$TargetTag,

        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [pscustomobject]$InstalledMeta,

        [Parameter(Mandatory = $true)]
        [int]$MaxProtocol,

        [Parameter(Mandatory = $true)]
        [int]$NetTimeoutMs,

        [Parameter(Mandatory = $true)]
        [string]$TargetInstallDir,

        [Parameter(Mandatory = $true)]
        [string]$LocalCatPath,

        [Parameter(Mandatory = $false)]
        [switch]$BestEffort,

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$MockGitHubBaseUrl = ''
    )

    $needsTargetInstall = ($null -eq $InstalledMeta) -or
        ([int]$InstalledMeta.protocol -ne $MaxProtocol) -or
        ((Compare-SemVerStrings -Left $InstalledMeta.version -Right $TargetTag) -lt 0)
    if (-not $needsTargetInstall) {
        return [pscustomobject]@{
            Offline          = $false
            DidAlignment     = $false
            InstalledMeta    = $InstalledMeta
            LocalCatalogInfo = $null
        }
    }

    $probe = Invoke-ProbeProvisionerZipRelease `
        -Tag $TargetTag `
        -TimeoutMs $NetTimeoutMs `
        -ProbePrefix 'crb_tgt' `
        -BestEffort:$BestEffort `
        -TestOnlyTrustSource:$TestOnlyTrustSource `
        -MockGitHubBaseUrl $MockGitHubBaseUrl
    if ($probe.Offline) {
        return [pscustomobject]@{
            Offline          = $true
            DidAlignment     = $false
            InstalledMeta    = $InstalledMeta
            LocalCatalogInfo = $null
        }
    }

    $targetZipData = $probe.ZipData
    $targetInfo = $probe.Info
    if ($targetInfo.Meta.releaseTag -ne $TargetTag) {
        throw "Target release '${TargetTag}' manifest-meta.json releaseTag mismatch: '$($targetInfo.Meta.releaseTag)'."
    }
    if ([int]$targetInfo.Meta.protocol -gt $MaxProtocol) {
        throw "Target release '${TargetTag}' protocol $($targetInfo.Meta.protocol) exceeds -MaxProtocol ${MaxProtocol}."
    }

    $allowAlign = ($null -ne $InstalledMeta) -and ([int]$InstalledMeta.protocol -gt $MaxProtocol)
    Invoke-StageAndSpawnInstallSelf `
        -Tag $TargetTag `
        -InstallDir $TargetInstallDir `
        -ZipBytes $targetZipData.Bytes `
        -AllowProtocolAlignment:$allowAlign `
        -TestOnlyTrustSource:$TestOnlyTrustSource

    $newMeta = Read-ProvisionerJson -ProvisionerJsonPath ([System.IO.Path]::Combine($TargetInstallDir, 'provisioner.json')) -TestOnlyTrustSource:$TestOnlyTrustSource
    $newCatInfo = Read-LocalCatalogVersionInfo -CatalogPath $LocalCatPath
    return [pscustomobject]@{
        Offline          = $false
        DidAlignment     = $true
        InstalledMeta    = $newMeta
        LocalCatalogInfo = $newCatInfo
    }
}

function Invoke-SelfUpdateCatalogOnly {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$LatestTag,

        [Parameter(Mandatory = $true)]
        [int]$NetTimeoutMs,

        [Parameter(Mandatory = $true)]
        [string]$TargetInstallDir,

        [Parameter(Mandatory = $true)]
        [pscustomobject]$InstalledMeta,

        [Parameter(Mandatory = $true)]
        [pscustomobject]$LocalCatalogInfo,

        [Parameter(Mandatory = $true)]
        [bool]$DidAlignment,

        [Parameter(Mandatory = $false)]
        [switch]$BestEffort,

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$MockGitHubBaseUrl = ''
    )

    $catData = $null
    try {
        $catData = Get-VerifiedReleaseSumsAndBytes `
            -Tag $LatestTag `
            -AssetName 'trusted-aim-releases.json' `
            -TimeoutMs $NetTimeoutMs `
            -TestOnlyTrustSource:$TestOnlyTrustSource `
            -MockGitHubBaseUrl $MockGitHubBaseUrl
    }
    catch {
        if ($BestEffort -and (Test-IsNetworkException -Exception $_.Exception)) {
            $status = if ($DidAlignment) { 'SYNC_OK' } else { 'SYNC_SKIPPED_OFFLINE' }
            [Console]::Out.WriteLine("[cached-ram-build] STATUS=${status}")
            return $true
        }
        throw
    }

    $rawCatText = ([System.Text.UTF8Encoding]::new($false, $true)).GetString($catData.Bytes)
    $rawCatObj = $rawCatText | ConvertFrom-Json
    $remoteSchema = 0
    if ($null -eq $rawCatObj -or $null -eq $rawCatObj.PSObject.Properties['schemaVersion'] -or (-not [int]::TryParse([string]$rawCatObj.schemaVersion, [ref]$remoteSchema)) -or $remoteSchema -ne 1) {
        if ($DidAlignment) {
            $remoteSchemaStr = if ($null -ne $rawCatObj -and $null -ne $rawCatObj.PSObject.Properties['schemaVersion']) { [string]$rawCatObj.schemaVersion } else { 'unknown' }
            Write-Warning "Cross-major catalog sync skipped (remote schemaVersion '${remoteSchemaStr}' at '${LatestTag}' is incompatible), but provisioner alignment succeeded."
            [Console]::Out.WriteLine('[cached-ram-build] STATUS=SYNC_OK')
            return $true
        }
        [Console]::Out.WriteLine('[cached-ram-build] STATUS=SYNC_SKIPPED_INCOMPATIBLE_SCHEMA')
        if ($BestEffort) {
            return $true
        }
        throw "Remote trusted-aim-releases.json at '${LatestTag}' has unsupported schemaVersion '$($rawCatObj.schemaVersion)' (expected 1)."
    }

    $normRemoteCat = ConvertTo-NormalizedTrustedAimCatalog -RawCatalog $rawCatObj
    $shouldUpdateCatalog = (-not $LocalCatalogInfo.Valid) -or ([int]$normRemoteCat.catalogVersion -gt $LocalCatalogInfo.Version)
    if ($shouldUpdateCatalog) {
        Invoke-SmartCatalogOnlyUpdate `
            -InstallDir $TargetInstallDir `
            -CatalogBytes $catData.Bytes `
            -InstalledMeta $InstalledMeta `
            -NewCatalogVersion ([int]$normRemoteCat.catalogVersion)
        [Console]::Out.WriteLine('[cached-ram-build] STATUS=SYNC_CATALOG_ONLY_OK')
        return $true
    }

    return $false
}

function Invoke-AimActionSelfUpdate {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [int]$MaxProtocol,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$TargetTag = '',

        [Parameter(Mandatory = $false)]
        [switch]$BestEffort,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$InstallDir = '',

        [Parameter(Mandatory = $false)]
        [switch]$TestOnlyTrustSource,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$MockGitHubBaseUrl = ''
    )

    if ($MaxProtocol -lt 1) {
        throw "Invalid -MaxProtocol ${MaxProtocol}: must be >= 1."
    }

    $targetInstallDir = if (-not [string]::IsNullOrWhiteSpace($InstallDir)) {
        $InstallDir
    }
    elseif ($TestOnlyTrustSource) {
        Split-Path -Parent $PSScriptRoot
    }
    else {
        $script:DefaultProvisionerInstallDir
    }

    if ($TestOnlyTrustSource -and (Test-IsProgramFilesSubpath -Path $targetInstallDir)) {
        throw "Refusing -InstallDir '${targetInstallDir}' under Program Files when -TestOnlyTrustSource is active."
    }

    if (-not [string]::IsNullOrWhiteSpace($TargetTag)) {
        $null = Assert-ValidReleaseTag -Tag $TargetTag -TestOnlyTrustSource:$TestOnlyTrustSource
    }

    $netTimeoutMs = if ($BestEffort) { 5000 } else { 30000 }
    $installedMeta = Read-ProvisionerJson -ProvisionerJsonPath ([System.IO.Path]::Combine($targetInstallDir, 'provisioner.json')) -TestOnlyTrustSource:$TestOnlyTrustSource
    $localCatPath = [System.IO.Path]::Combine($targetInstallDir, 'trusted-aim-releases.json')
    $localCatalogInfo = Read-LocalCatalogVersionInfo -CatalogPath $localCatPath

    $latestTag = $null
    try {
        $latestTag = Resolve-LatestGitHubReleaseTag -TimeoutMs $netTimeoutMs -TestOnlyTrustSource:$TestOnlyTrustSource -MockGitHubBaseUrl $MockGitHubBaseUrl
    }
    catch {
        if ($BestEffort -and (Test-IsNetworkException -Exception $_.Exception)) {
            [Console]::Out.WriteLine('[cached-ram-build] STATUS=SYNC_SKIPPED_OFFLINE')
            return 0
        }
        throw
    }

    $refMajor = if (-not [string]::IsNullOrWhiteSpace($TargetTag)) {
        (ConvertFrom-SemVerString -Version $TargetTag).Major
    }
    elseif ($null -ne $installedMeta) {
        (ConvertFrom-SemVerString -Version $installedMeta.version).Major
    }
    else {
        $null
    }

    $latestInfo = $null
    if (-not [string]::IsNullOrWhiteSpace($latestTag)) {
        $latestSem = ConvertFrom-SemVerString -Version $latestTag
        $sameMajor = ($null -eq $refMajor) -or ($latestSem.Major -eq $refMajor)
        if ($sameMajor) {
            $probe = Invoke-ProbeProvisionerZipRelease `
                -Tag $latestTag `
                -TimeoutMs $netTimeoutMs `
                -ProbePrefix 'crb_probe' `
                -BestEffort:$BestEffort `
                -TestOnlyTrustSource:$TestOnlyTrustSource `
                -MockGitHubBaseUrl $MockGitHubBaseUrl
            if ($probe.Offline) {
                [Console]::Out.WriteLine('[cached-ram-build] STATUS=SYNC_SKIPPED_OFFLINE')
                return 0
            }
            $latestInfo = $probe.Info
            if ($latestInfo.Meta.releaseTag -ne $latestTag) {
                throw "Latest release '${latestTag}' manifest-meta.json releaseTag mismatch: '$($latestInfo.Meta.releaseTag)'."
            }
            if ([int]$latestInfo.Meta.protocol -le $MaxProtocol) {
                $handled = Invoke-SelfUpdateFastPath `
                    -LatestTag $latestTag `
                    -LatestZipData $probe.ZipData `
                    -LatestInfo $latestInfo `
                    -InstalledMeta $installedMeta `
                    -LocalCatalogInfo $localCatalogInfo `
                    -MaxProtocol $MaxProtocol `
                    -TargetTag $TargetTag `
                    -TargetInstallDir $targetInstallDir `
                    -TestOnlyTrustSource:$TestOnlyTrustSource
                if ($handled) { return 0 }
            }
        }
    }

    $didAlignment = $false
    if (-not [string]::IsNullOrWhiteSpace($TargetTag)) {
        $alignRes = Invoke-SelfUpdateTargetAlignment `
            -TargetTag $TargetTag `
            -InstalledMeta $installedMeta `
            -MaxProtocol $MaxProtocol `
            -NetTimeoutMs $netTimeoutMs `
            -TargetInstallDir $targetInstallDir `
            -LocalCatPath $localCatPath `
            -BestEffort:$BestEffort `
            -TestOnlyTrustSource:$TestOnlyTrustSource `
            -MockGitHubBaseUrl $MockGitHubBaseUrl
        if ($alignRes.Offline) {
            [Console]::Out.WriteLine('[cached-ram-build] STATUS=SYNC_SKIPPED_OFFLINE')
            return 0
        }
        if ($alignRes.DidAlignment) {
            $didAlignment = $true
            $installedMeta = $alignRes.InstalledMeta
            $localCatalogInfo = $alignRes.LocalCatalogInfo
        }
    }

    $isCrossMajorOrHigherProto = (-not [string]::IsNullOrWhiteSpace($latestTag)) -and (
        (($null -ne $refMajor) -and ((ConvertFrom-SemVerString -Version $latestTag).Major -ne $refMajor)) -or
        (($null -ne $latestInfo) -and ([int]$latestInfo.Meta.protocol -gt $MaxProtocol))
    )
    if ($isCrossMajorOrHigherProto -and ($null -ne $installedMeta)) {
        $catHandled = Invoke-SelfUpdateCatalogOnly `
            -LatestTag $latestTag `
            -NetTimeoutMs $netTimeoutMs `
            -TargetInstallDir $targetInstallDir `
            -InstalledMeta $installedMeta `
            -LocalCatalogInfo $localCatalogInfo `
            -DidAlignment $didAlignment `
            -BestEffort:$BestEffort `
            -TestOnlyTrustSource:$TestOnlyTrustSource `
            -MockGitHubBaseUrl $MockGitHubBaseUrl
        if ($catHandled) { return 0 }
    }

    if ($didAlignment) {
        [Console]::Out.WriteLine('[cached-ram-build] STATUS=SYNC_OK')
    }
    else {
        [Console]::Out.WriteLine('[cached-ram-build] STATUS=SYNC_UP_TO_DATE')
    }
    return 0
}
