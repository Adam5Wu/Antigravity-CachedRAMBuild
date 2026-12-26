#Requires -Version 5.1
Set-StrictMode -Version Latest

# ==============================================================================
# PlatformIO Extra Scripts, Fingerprinting & Atomic Versioned lib_deps Pooling
# ==============================================================================

function Get-MergedPlatformIoExtraScripts {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$ExistingValue = "",

        [Parameter(Mandatory = $true)]
        [string]$PreScriptEntry
    )

    $entries = New-Object System.Collections.Generic.List[string]
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    if (-not [string]::IsNullOrWhiteSpace($ExistingValue)) {
        $lines = $ExistingValue -split '\r?\n'
        foreach ($line in $lines) {
            $parts = $line -split ',\s+'
            foreach ($p in $parts) {
                $t = $p.Trim()
                if (-not [string]::IsNullOrWhiteSpace($t) -and $seen.Add($t)) {
                    $entries.Add($t)
                }
            }
        }
    }

    if ($seen.Add($PreScriptEntry)) {
        $entries.Add($PreScriptEntry)
    }

    return ($entries -join "`n")
}

function Get-PioDepsFingerprint {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [Alias('WorktreeRoot')]
        [string]$ProjectRoot,

        [Parameter(Mandatory = $true)]
        [string]$RamBuildRoot,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$RamTempDir = ""
    )

    $normRoot = Resolve-NormalizedPath -Path $ProjectRoot
    $iniPath = Join-CrbPath $normRoot "platformio.ini"
    if (-not [System.IO.File]::Exists($iniPath)) {
        return $null
    }

    $cacheFile = Join-CrbPath $RamBuildRoot ".depshash-cache.json"

    # Collect current manifest files (platformio.ini + lib/*/library.json + lib/*/library.properties)
    $currentManifestFiles = New-Object System.Collections.Generic.List[string]
    $currentManifestFiles.Add($iniPath)

    $libRoot = Join-CrbPath $normRoot "lib"
    if ([System.IO.Directory]::Exists($libRoot)) {
        $libRootInfo = New-Object System.IO.DirectoryInfo($libRoot)
        foreach ($sub in ($libRootInfo.GetDirectories() | Sort-Object Name)) {
            foreach ($mf in @("library.json", "library.properties")) {
                $mfPath = Join-CrbPath $sub.FullName $mf
                if ([System.IO.File]::Exists($mfPath)) {
                    $currentManifestFiles.Add($mfPath)
                }
            }
        }
    }

    # Fast path: check mtime cache (< 5 ms, avoids ~1s pio project config startup)
    if ([System.IO.File]::Exists($cacheFile)) {
        try {
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            $cached = [System.IO.File]::ReadAllText($cacheFile, $utf8NoBom) | ConvertFrom-Json
            $cDepsHash = Get-CrbJsonPropertyValue $cached "depsHash" $null
            $cFiles = @(Get-CrbJsonPropertyValue $cached "files" @())
            if ((-not [string]::IsNullOrWhiteSpace([string]$cDepsHash)) -and ($cFiles.Count -gt 0)) {
                $cachedPaths = @($cFiles | ForEach-Object { [string](Get-CrbJsonPropertyValue $_ "path" "") })
                $allValid = $true

                foreach ($p in $currentManifestFiles) {
                    $found = $false
                    foreach ($cp in $cachedPaths) {
                        if ($cp.Equals($p, [System.StringComparison]::OrdinalIgnoreCase)) {
                            $found = $true
                            break
                        }
                    }
                    if (-not $found) {
                        $allValid = $false
                        break
                    }
                }

                if ($allValid) {
                    foreach ($entry in $cFiles) {
                        $ep = [string](Get-CrbJsonPropertyValue $entry "path" "")
                        if ([string]::IsNullOrWhiteSpace($ep) -or (-not [System.IO.File]::Exists($ep))) {
                            $allValid = $false
                            break
                        }
                        $fi = New-Object System.IO.FileInfo($ep)
                        $expTicks = [int64](Get-CrbJsonPropertyValue $entry "mtimeUtcTicks" -1)
                        $expLen = [int64](Get-CrbJsonPropertyValue $entry "length" -1)
                        if (($fi.LastWriteTimeUtc.Ticks -ne $expTicks) -or ($fi.Length -ne $expLen)) {
                            $allValid = $false
                            break
                        }
                    }
                }

                if ($allValid) {
                    $cHasDeps = [bool](Get-CrbJsonPropertyValue $cached "hasDeps" $false)
                    $cEnvNames = [string[]]@(
                        foreach ($en in @(Get-CrbJsonPropertyValue $cached "envNames" @())) {
                            if ($null -ne $en) { [string]$en }
                        }
                    )
                    return [pscustomobject]@{
                        DepsHash  = [string]$cDepsHash
                        HasDeps   = $cHasDeps
                        EnvNames  = $cEnvNames
                        FromCache = $true
                    }
                }
            }
        }
        catch {
            # Cache corrupt or incompatible -- recompute
        }
    }

    # Slow path: resolve expanded PlatformIO project config via `pio project config --json-output`
    $pioCmd = Get-Command "pio" -ErrorAction SilentlyContinue
    if ($null -eq $pioCmd) {
        return $null
    }

    $envOverrides = $null
    if ((-not [string]::IsNullOrWhiteSpace($RamTempDir)) -and [System.IO.Directory]::Exists($RamTempDir)) {
        $envOverrides = @{
            "TEMP" = $RamTempDir
            "TMP"  = $RamTempDir
        }
    }

    # Capture stdout & stderr separately so PlatformIO stderr warnings never corrupt JSON
    $cfgRes = Invoke-CrbExternalCommand `
        -FilePath "pio" `
        -ArgumentList @("project", "config", "-d", $normRoot, "--json-output") `
        -EnvironmentOverrides $envOverrides `
        -AllowFailure `
        -SeparateStreams

    if ($null -eq $cfgRes -or $cfgRes.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($cfgRes.StdOutText)) {
        $ec = if ($null -ne $cfgRes) { $cfgRes.ExitCode } else { -1 }
        Write-Warning "Failed to resolve PlatformIO config for deps pooling (`pio project config --json-output` exited $ec); skipping libdeps pool."
        return $null
    }

    $parsed = $null
    try {
        $parsed = $cfgRes.StdOutText | ConvertFrom-Json
    }
    catch {
        Write-Warning "Failed to parse PlatformIO config JSON for deps pooling ($($_.Exception.Message)); skipping libdeps pool."
        return $null
    }

    if ($null -eq $parsed) {
        Write-Warning "PlatformIO config JSON for deps pooling parsed to null; skipping libdeps pool."
        return $null
    }

    $depRelevantKeys = @(
        "board", "platform", "framework", "platform_packages",
        "lib_deps", "lib_extra_dirs", "lib_ignore", "lib_compat_mode",
        "lib_ldf_mode", "test_framework"
    )

    $fingerprintSections = New-Object System.Collections.Generic.List[object]
    $envNames = New-Object System.Collections.Generic.List[string]
    $hasDeps = $false
    $extraConfigPaths = New-Object System.Collections.Generic.List[string]

    foreach ($sec in @($parsed)) {
        $secName = [string]$sec[0]
        $pairs = $sec[1]

        if ($secName -eq "platformio") {
            foreach ($kv in @($pairs)) {
                $k = [string]$kv[0]
                if ($k -eq "extra_configs") {
                    foreach ($pat in @($kv[1])) {
                        if ([string]::IsNullOrWhiteSpace([string]$pat)) { continue }
                        $patStr = [string]$pat
                        $resolvedPat = if ($patStr -match '^(?:[A-Za-z]:[\\/]|\\\\)') { $patStr } else { Join-CrbPath $normRoot $patStr }
                        foreach ($matched in @(Get-ChildItem -Path ("Microsoft.PowerShell.Core\FileSystem::$resolvedPat") -File -ErrorAction SilentlyContinue)) {
                            $extraConfigPaths.Add($matched.FullName)
                        }
                    }
                }
            }
        }
        elseif ($secName.StartsWith("env:")) {
            $envName = $secName.Substring(4)
            $envNames.Add($envName)
            $secMap = [ordered]@{}
            foreach ($kv in @($pairs)) {
                $k = [string]$kv[0]
                $v = $kv[1]
                if ($depRelevantKeys -contains $k) {
                    $secMap[$k] = $v
                    if ($k -eq "lib_deps" -and ($null -ne $v)) {
                        $nonEmptyDeps = @($v | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
                        if ($nonEmptyDeps.Count -gt 0) {
                            $hasDeps = $true
                        }
                    }
                }
            }
            $fingerprintSections.Add([ordered]@{
                section = $secName
                options = $secMap
            })
        }
    }

    # Combine all tracked manifest files (deduplicated)
    $allFilesSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $allFiles = New-Object System.Collections.Generic.List[string]
    foreach ($p in (@($currentManifestFiles.ToArray()) + @($extraConfigPaths.ToArray()))) {
        if ($allFilesSet.Add($p) -and [System.IO.File]::Exists($p)) {
            $allFiles.Add($p)
        }
    }

    # Hash private lib/*/library.json contents too
    $libManifestHashes = New-Object System.Collections.Generic.List[object]
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        foreach ($p in ($allFiles | Sort-Object)) {
            if ($p.Equals($iniPath, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
            $bytes = [System.IO.File]::ReadAllBytes($p)
            $hHex = ([BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant()
            $rel = if ($p.StartsWith($normRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
                $p.Substring($normRoot.Length).TrimStart('\')
            }
            else {
                $p
            }
            $libManifestHashes.Add([ordered]@{ file = $rel; sha256 = $hHex })
        }

        $payloadObj = [ordered]@{
            v        = 1
            sections = $fingerprintSections
            extra    = $libManifestHashes
        }
        $payloadJson = $payloadObj | ConvertTo-Json -Depth 10 -Compress
        $hashBytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($payloadJson))
        $depsHash = ([BitConverter]::ToString($hashBytes) -replace '-', '').ToLowerInvariant().Substring(0, 16)
    }
    finally {
        $sha.Dispose()
    }

    # Save mtime cache
    $fileMeta = New-Object System.Collections.Generic.List[object]
    foreach ($p in $allFiles) {
        $fi = New-Object System.IO.FileInfo($p)
        $fileMeta.Add([ordered]@{
            path          = $p
            mtimeUtcTicks = $fi.LastWriteTimeUtc.Ticks
            length        = $fi.Length
        })
    }

    $cachePayload = [ordered]@{
        depsHash = $depsHash
        hasDeps  = $hasDeps
        envNames = $envNames.ToArray()
        files    = $fileMeta.ToArray()
    }
    if (-not [System.IO.Directory]::Exists($RamBuildRoot)) {
        [System.IO.Directory]::CreateDirectory($RamBuildRoot) | Out-Null
    }
    Write-TextFileAtomicUtf8NoBom -Path $cacheFile -Content ($cachePayload | ConvertTo-Json -Depth 6)

    return [pscustomobject]@{
        DepsHash  = $depsHash
        HasDeps   = $hasDeps
        EnvNames  = [string[]]$envNames.ToArray()
        FromCache = $false
    }
}

function Remove-PooledPioLibDepsJunctions {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamBuildRoot,

        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot
    )

    $pioLibDepsDir = Join-CrbPath $RamBuildRoot ".pio\libdeps"
    if (-not [System.IO.Directory]::Exists($pioLibDepsDir)) {
        return 0
    }

    $normRam = Normalize-RamDiskRoot -RamDiskRoot $RamDiskRoot
    $poolPrefix = (Join-CrbPath $normRam "cache\deps\pio-libdeps").TrimEnd('\') + "\"

    $unlinkedCount = 0
    $libdepsInfo = New-Object System.IO.DirectoryInfo($pioLibDepsDir)
    foreach ($envDir in $libdepsInfo.GetDirectories()) {
        if (($envDir.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            continue
        }
        foreach ($libDir in $envDir.GetDirectories()) {
            if (($libDir.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
                continue
            }
            $t = Get-JunctionTarget -Path $libDir.FullName
            if ([string]::IsNullOrWhiteSpace($t) -or $t.StartsWith($poolPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                if (Remove-DirectoryJunction -Path $libDir.FullName) {
                    $unlinkedCount++
                }
            }
        }
    }

    return $unlinkedCount
}

function Resolve-ActivePioPoolGenerationDir {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectPoolBase,

        [Parameter(Mandatory = $true)]
        [string]$DepsHash
    )

    $pointerPath = Join-CrbPath $ProjectPoolBase "$DepsHash.active.json"
    if ([System.IO.File]::Exists($pointerPath)) {
        try {
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            $raw = [System.IO.File]::ReadAllText($pointerPath, $utf8NoBom)
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                $ptr = $raw | ConvertFrom-Json
                $genDirName = [string](Get-CrbJsonPropertyValue $ptr "generationDir" "")
                if ((-not [string]::IsNullOrWhiteSpace($genDirName)) -and
                    ($genDirName -notmatch '[\\/]') -and
                    ($genDirName -ne ".") -and ($genDirName -ne "..")) {
                    $candidate = Join-CrbPath $ProjectPoolBase $genDirName
                    $readyPath = Join-CrbPath $candidate ".ready"
                    if ([System.IO.Directory]::Exists($candidate) -and [System.IO.File]::Exists($readyPath)) {
                        return (Resolve-NormalizedPath -Path $candidate)
                    }
                }
            }
        }
        catch {}
    }

    # Legacy compatibility: <depsHash>\.ready without <depsHash>.active.json
    $legacyDir = Join-CrbPath $ProjectPoolBase $DepsHash
    $legacyReady = Join-CrbPath $legacyDir ".ready"
    if ([System.IO.Directory]::Exists($legacyDir) -and [System.IO.File]::Exists($legacyReady)) {
        return (Resolve-NormalizedPath -Path $legacyDir)
    }

    return $null
}

function Invoke-PioLibDepsPoolGc {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$PoolProject = ""
    )

    $normRam = Normalize-RamDiskRoot -RamDiskRoot $RamDiskRoot
    $pioPoolBase = Join-CrbPath $normRam "cache\deps\pio-libdeps"
    if (-not [System.IO.Directory]::Exists($pioPoolBase)) {
        return 0
    }

    $normPoolBase = Resolve-NormalizedPath -Path $pioPoolBase
    $poolPrefix = $normPoolBase.TrimEnd('\') + "\"
    $referencedGens = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

    # 1. Active generation pointers & legacy active fallbacks across pool projects
    $poolBaseInfo = New-Object System.IO.DirectoryInfo($normPoolBase)
    foreach ($projDir in $poolBaseInfo.GetDirectories()) {
        $activeFiles = @($projDir.GetFiles("*.active.json"))
        $hashesWithActivePtr = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

        foreach ($af in $activeFiles) {
            try {
                $raw = [System.IO.File]::ReadAllText($af.FullName, $utf8NoBom)
                if ([string]::IsNullOrWhiteSpace($raw)) { continue }
                $ptr = $raw | ConvertFrom-Json
                $genDirName = [string](Get-CrbJsonPropertyValue $ptr "generationDir" "")
                $ptrHash = [string](Get-CrbJsonPropertyValue $ptr "depsHash" "")
                if (-not [string]::IsNullOrWhiteSpace($ptrHash)) {
                    [void]$hashesWithActivePtr.Add($ptrHash)
                }
                if ((-not [string]::IsNullOrWhiteSpace($genDirName)) -and ($genDirName -notmatch '[\\/]')) {
                    $genPath = Join-CrbPath $projDir.FullName $genDirName
                    if ([System.IO.Directory]::Exists($genPath)) {
                        [void]$referencedGens.Add((Resolve-NormalizedPath -Path $genPath))
                    }
                }
            }
            catch {}
        }

        # Preserve legacy <depsHash>\.ready when no <depsHash>.active.json exists
        foreach ($sub in $projDir.GetDirectories()) {
            if (($sub.Name -match '^[0-9a-f]{16}$') -and (-not $hashesWithActivePtr.Contains($sub.Name))) {
                if ([System.IO.File]::Exists((Join-CrbPath $sub.FullName ".ready"))) {
                    [void]$referencedGens.Add((Resolve-NormalizedPath -Path $sub.FullName))
                }
            }
        }
    }

    # 2. Live .pio\libdeps junction targets & active .build-locks across <RamRoot>\builds\ and projects.json
    $buildRootsToScan = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $buildsRoot = Join-CrbPath $normRam "builds"
    if ([System.IO.Directory]::Exists($buildsRoot)) {
        $buildsInfo = New-Object System.IO.DirectoryInfo($buildsRoot)
        foreach ($lvl1 in $buildsInfo.GetDirectories()) {
            if ($lvl1.Name -match '\.tmp\.') { continue }
            foreach ($lvl2 in $lvl1.GetDirectories()) {
                if ($lvl2.Name -match '\.tmp\.') { continue }
                [void]$buildRootsToScan.Add((Resolve-NormalizedPath -Path $lvl2.FullName))
            }
        }
    }

    try {
        $store = Read-CrbProjects
        if ($null -ne $store) {
            foreach ($pk in $store.projects.Keys) {
                $ent = $store.projects[$pk]
                $entRam = [string](Get-CrbJsonPropertyValue $ent "ramRoot" "")
                if (-not [string]::IsNullOrWhiteSpace($entRam)) {
                    try {
                        $entNormRam = Normalize-RamDiskRoot -RamDiskRoot $entRam
                        if ($entNormRam.Equals($normRam, [System.StringComparison]::OrdinalIgnoreCase)) {
                            $br = Get-ProjectRamBuildRoot -ProjectKey ([string]$pk) -RamDiskRoot $normRam
                            if ([System.IO.Directory]::Exists($br)) {
                                [void]$buildRootsToScan.Add((Resolve-NormalizedPath -Path $br))
                            }
                        }
                    }
                    catch {}
                }
            }
        }
    }
    catch {}

    foreach ($br in $buildRootsToScan) {
        $libdepsDir = Join-CrbPath $br ".pio\libdeps"
        if ([System.IO.Directory]::Exists($libdepsDir)) {
            $ldInfo = New-Object System.IO.DirectoryInfo($libdepsDir)
            foreach ($envSub in $ldInfo.GetDirectories()) {
                if (($envSub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                foreach ($libSub in $envSub.GetDirectories()) {
                    if (($libSub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) { continue }
                    $target = Get-JunctionTarget -Path $libSub.FullName
                    if (-not [string]::IsNullOrWhiteSpace($target) -and $target.StartsWith($poolPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                        $rel = $target.Substring($poolPrefix.Length)
                        $parts = $rel.Split('\')
                        if ($parts.Count -ge 2) {
                            $genRoot = Join-CrbPath (Join-CrbPath $normPoolBase $parts[0]) $parts[1]
                            [void]$referencedGens.Add((Resolve-NormalizedPath -Path $genRoot))
                        }
                    }
                }
            }
        }

        # Protect active builds with live locks even if their libdeps junctions are currently updating
        $liveLocks = @(Get-RamBuildLocks -RamBuildRoot $br)
        if ($liveLocks.Count -gt 0) {
            $depsCacheFile = Join-CrbPath $br ".depshash-cache.json"
            if ([System.IO.File]::Exists($depsCacheFile)) {
                try {
                    $dc = [System.IO.File]::ReadAllText($depsCacheFile, $utf8NoBom) | ConvertFrom-Json
                    $dHash = [string](Get-CrbJsonPropertyValue $dc "depsHash" "")
                    if (-not [string]::IsNullOrWhiteSpace($dHash)) {
                        foreach ($projDir in $poolBaseInfo.GetDirectories()) {
                            foreach ($sub in $projDir.GetDirectories()) {
                                if ($sub.Name -eq $dHash -or $sub.Name.StartsWith("$dHash-g", [System.StringComparison]::OrdinalIgnoreCase)) {
                                    [void]$referencedGens.Add((Resolve-NormalizedPath -Path $sub.FullName))
                                }
                            }
                        }
                    }
                }
                catch {}
            }
        }
    }

    # 3. Delete unreferenced old generation directories (skip fresh in-flight dirs without .ready < 5 min old)
    $removedCount = 0
    $targetProjDirs = if (-not [string]::IsNullOrWhiteSpace($PoolProject)) {
        $safeProj = ConvertTo-SafeRamSegment -Name $PoolProject -Fallback "project"
        $pPath = Join-CrbPath $normPoolBase $safeProj
        if ([System.IO.Directory]::Exists($pPath)) { @(New-Object System.IO.DirectoryInfo($pPath)) } else { @() }
    }
    else {
        @($poolBaseInfo.GetDirectories())
    }

    $nowUtc = [DateTime]::UtcNow
    foreach ($projDir in $targetProjDirs) {
        foreach ($sub in $projDir.GetDirectories()) {
            if ($sub.Name -notmatch '^[0-9a-f]{16}(?:-g\d{14}-[0-9a-f]{4})?$') {
                continue
            }
            $normSub = Resolve-NormalizedPath -Path $sub.FullName
            if ($referencedGens.Contains($normSub)) {
                continue
            }
            $readyMarker = Join-CrbPath $normSub ".ready"
            if ((-not [System.IO.File]::Exists($readyMarker)) -and (($nowUtc - $sub.CreationTimeUtc).TotalSeconds -lt 300)) {
                continue
            }
            try {
                Remove-DirectoryTreeSafe -Path $normSub
                $removedCount++
            }
            catch {}
        }
    }

    return $removedCount
}

function Sync-PioLibDepsPool {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [Alias('WorktreeRoot')]
        [string]$ProjectRoot,

        [Parameter(Mandatory = $true)]
        [Alias('RepoName', 'SafePoolProject')]
        [string]$PoolProject,

        [Parameter(Mandatory = $true)]
        [string]$RamBuildRoot,

        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot,

        [Parameter(Mandatory = $false)]
        [switch]$RefreshDeps,

        [Parameter(Mandatory = $false)]
        [switch]$IsolatedDeps
    )

    $normProject = Resolve-NormalizedPath -Path $ProjectRoot
    $iniPath = Join-CrbPath $normProject "platformio.ini"
    if (-not [System.IO.File]::Exists($iniPath)) {
        return $null
    }

    $normRam = Normalize-RamDiskRoot -RamDiskRoot $RamDiskRoot

    # Always heal any existing dangling .pio\libdeps\<env>\<lib> junctions (e.g. after Clear Pooled Deps)
    Remove-DanglingPioLibDepsJunctions -RamBuildRoot $RamBuildRoot | Out-Null

    if ($IsolatedDeps) {
        Remove-PooledPioLibDepsJunctions -RamBuildRoot $RamBuildRoot -RamDiskRoot $normRam | Out-Null
        return [pscustomobject]@{ Pooled = $false; Reason = "IsolatedDeps" }
    }

    $ramTemp = Join-CrbPath $normRam "temp"
    $fp = Get-PioDepsFingerprint -ProjectRoot $normProject -RamBuildRoot $RamBuildRoot -RamTempDir $ramTemp
    if ($null -eq $fp -or (-not $fp.HasDeps)) {
        Remove-PooledPioLibDepsJunctions -RamBuildRoot $RamBuildRoot -RamDiskRoot $normRam | Out-Null
        return [pscustomobject]@{ Pooled = $false; Reason = "NoLibDeps" }
    }

    $depsHash = $fp.DepsHash
    $safeProject = ConvertTo-SafeRamSegment -Name $PoolProject -Fallback "project"
    $projectPoolBase = Join-CrbPath (Join-CrbPath $normRam "cache\deps\pio-libdeps") $safeProject
    if (-not [System.IO.Directory]::Exists($projectPoolBase)) {
        [System.IO.Directory]::CreateDirectory($projectPoolBase) | Out-Null
    }

    $poolRoot = Resolve-ActivePioPoolGenerationDir -ProjectPoolBase $projectPoolBase -DepsHash $depsHash
    $needsPopulate = $RefreshDeps -or ($null -eq $poolRoot)
    $populatedNow = $false
    $populateSeconds = 0.0

    if ($needsPopulate) {
        $safeMutexSeg = $safeProject -replace '[^A-Za-z0-9._-]', '_'
        $mutexName = "Local\Crb-PioDeps-$safeMutexSeg-$depsHash"
        $popState = [ordered]@{
            PoolRoot        = $null
            PopulatedNow    = $false
            PopulateSeconds = 0.0
        }
        Invoke-WithCrbMutex -MutexName $mutexName -TimeoutMs 300000 -ScriptBlock {
            $currentActive = Resolve-ActivePioPoolGenerationDir -ProjectPoolBase $projectPoolBase -DepsHash $depsHash
            if ((-not $RefreshDeps) -and ($null -ne $currentActive)) {
                $popState["PoolRoot"] = $currentActive
                $popState["PopulatedNow"] = $false
                $popState["PopulateSeconds"] = 0.0
                return
            }

            $popSw = [System.Diagnostics.Stopwatch]::StartNew()
            Write-Host "==> Populating PlatformIO lib_deps pool [$safeProject/$depsHash]..." -ForegroundColor Cyan

            $genSuffix = [DateTime]::UtcNow.ToString("yyyyMMddHHmmss", [System.Globalization.CultureInfo]::InvariantCulture) + "-" + ([Guid]::NewGuid().ToString("N").Substring(0, 4))
            $genDirName = "$depsHash-g$genSuffix"
            $newPoolRoot = Join-CrbPath $projectPoolBase $genDirName
            $readyFile = Join-CrbPath $newPoolRoot ".ready"
            $pointerFile = Join-CrbPath $projectPoolBase "$depsHash.active.json"

            [System.IO.Directory]::CreateDirectory($newPoolRoot) | Out-Null
            if (-not [System.IO.Directory]::Exists($ramTemp)) {
                [System.IO.Directory]::CreateDirectory($ramTemp) | Out-Null
            }

            # Run `pio pkg install` targeting $newPoolRoot via PLATFORMIO_LIBDEPS_DIR
            $savedLibDepsDir = $env:PLATFORMIO_LIBDEPS_DIR
            $savedTemp = $env:TEMP
            $savedTmp = $env:TMP
            try {
                $env:PLATFORMIO_LIBDEPS_DIR = $newPoolRoot
                $env:TEMP = $ramTemp
                $env:TMP = $ramTemp

                $prevEap = $ErrorActionPreference
                $ErrorActionPreference = "Continue"
                try {
                    # Stream stdout via Write-Host so it never pollutes the mutex return pipeline
                    # (and remains safe under custom PSHost implementations where PSHost.UI is null).
                    & pio pkg install --project-dir $normProject | ForEach-Object {
                        Write-Host ($_.ToString())
                    }
                    $exitCode = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
                }
                finally {
                    $ErrorActionPreference = $prevEap
                }

                if ($exitCode -ne 0) {
                    Remove-DirectoryTreeSafe -Path $newPoolRoot
                    throw "PlatformIO dependency pool population failed (`pio pkg install` exited $exitCode)."
                }

                $nowIso = [DateTime]::UtcNow.ToString("o", [System.Globalization.CultureInfo]::InvariantCulture)
                Write-TextFileAtomicUtf8NoBom -Path $readyFile -Content $nowIso

                $pointerObj = [ordered]@{
                    generationDir = $genDirName
                    depsHash      = $depsHash
                    updatedAt     = $nowIso
                }
                Write-TextFileAtomicUtf8NoBom -Path $pointerFile -Content (($pointerObj | ConvertTo-Json -Depth 4) + "`n")

                $popSw.Stop()
                Write-Host "==> PlatformIO lib_deps pool ready: $newPoolRoot" -ForegroundColor Green
                $popState["PoolRoot"] = (Resolve-NormalizedPath -Path $newPoolRoot)
                $popState["PopulatedNow"] = $true
                $popState["PopulateSeconds"] = $popSw.Elapsed.TotalSeconds
            }
            finally {
                if ($null -eq $savedLibDepsDir) { Remove-Item Env:\PLATFORMIO_LIBDEPS_DIR -ErrorAction SilentlyContinue } else { $env:PLATFORMIO_LIBDEPS_DIR = $savedLibDepsDir }
                if ($null -eq $savedTemp) { Remove-Item Env:\TEMP -ErrorAction SilentlyContinue } else { $env:TEMP = $savedTemp }
                if ($null -eq $savedTmp) { Remove-Item Env:\TMP -ErrorAction SilentlyContinue } else { $env:TMP = $savedTmp }
            }
        } | Out-Null

        $poolRoot = $popState["PoolRoot"]
        $populatedNow = [bool]$popState["PopulatedNow"]
        $populateSeconds = [double]$popState["PopulateSeconds"]
    }

    # Link per-library junctions into the project's real .pio\libdeps\<env> directory
    $wtLibDepsRoot = Join-CrbPath $RamBuildRoot ".pio\libdeps"
    if (-not [System.IO.Directory]::Exists($wtLibDepsRoot)) {
        [System.IO.Directory]::CreateDirectory($wtLibDepsRoot) | Out-Null
    }

    $linkedLibs = New-Object System.Collections.Generic.List[string]
    $poolInfo = New-Object System.IO.DirectoryInfo($poolRoot)
    foreach ($envSub in $poolInfo.GetDirectories()) {
        $wtEnvDir = Join-CrbPath $wtLibDepsRoot $envSub.Name
        if (Test-IsDirectoryJunction -Path $wtEnvDir) {
            Remove-DirectoryJunction -Path $wtEnvDir | Out-Null
        }
        if (-not [System.IO.Directory]::Exists($wtEnvDir)) {
            [System.IO.Directory]::CreateDirectory($wtEnvDir) | Out-Null
        }

        $expectedLibs = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($libSub in $envSub.GetDirectories()) {
            $expectedLibs.Add($libSub.Name) | Out-Null
            $wtLibLink = Join-CrbPath $wtEnvDir $libSub.Name
            $targetLib = Resolve-NormalizedPath -Path $libSub.FullName

            if (Test-PathEntryExists -Path $wtLibLink) {
                if (Test-IsDirectoryJunction -Path $wtLibLink) {
                    $curTarget = Get-JunctionTarget -Path $wtLibLink
                    if ($curTarget -and $curTarget.Equals($targetLib, [System.StringComparison]::OrdinalIgnoreCase)) {
                        $linkedLibs.Add("$($envSub.Name)/$($libSub.Name)")
                        continue
                    }
                    Remove-DirectoryJunction -Path $wtLibLink | Out-Null
                }
                else {
                    Remove-DirectoryTreeSafe -Path $wtLibLink
                }
            }

            New-DirectoryJunction -Path $wtLibLink -Target $targetLib
            $linkedLibs.Add("$($envSub.Name)/$($libSub.Name)")
        }

        # Remove stale library junctions in this env that are no longer in the active pool generation
        $wtEnvInfo = New-Object System.IO.DirectoryInfo($wtEnvDir)
        foreach ($existingSub in $wtEnvInfo.GetDirectories()) {
            if ((-not $expectedLibs.Contains($existingSub.Name)) -and (($existingSub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
                Remove-DirectoryJunction -Path $existingSub.FullName | Out-Null
            }
        }

        # Sync integrity.dat into the per-project env directory (project owns its own copy & .lock)
        $poolIntegrity = Join-CrbPath $envSub.FullName "integrity.dat"
        $wtIntegrity = Join-CrbPath $wtEnvDir "integrity.dat"
        if ([System.IO.File]::Exists($poolIntegrity)) {
            $needsCopy = $true
            if ([System.IO.File]::Exists($wtIntegrity)) {
                $pInfo = New-Object System.IO.FileInfo($poolIntegrity)
                $wInfo = New-Object System.IO.FileInfo($wtIntegrity)
                if (($pInfo.Length -eq $wInfo.Length) -and ($pInfo.LastWriteTimeUtc -le $wInfo.LastWriteTimeUtc)) {
                    $needsCopy = $false
                }
            }
            if ($needsCopy) {
                [System.IO.File]::Copy($poolIntegrity, $wtIntegrity, $true)
            }
        }
    }

    # Prune any remaining dangling junctions (e.g. from dropped environments)
    Remove-DanglingPioLibDepsJunctions -RamBuildRoot $RamBuildRoot | Out-Null

    # Lazy GC of old unreferenced generation pools for this project
    try {
        Invoke-PioLibDepsPoolGc -RamDiskRoot $normRam -PoolProject $safeProject | Out-Null
    }
    catch {}

    return [pscustomobject]@{
        Pooled          = $true
        DepsHash        = $depsHash
        PoolRoot        = $poolRoot
        LinkedLibs      = [string[]]$linkedLibs.ToArray()
        PopulatedNow    = $populatedNow
        PopulateSeconds = $populateSeconds
    }
}
