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

function Test-PioDepsFingerprintCache {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$CacheFile,

        [Parameter(Mandatory = $true)]
        [string[]]$CurrentManifestFiles
    )

    if (-not [System.IO.File]::Exists($CacheFile)) {
        return $null
    }

    try {
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $cached = [System.IO.File]::ReadAllText($CacheFile, $utf8NoBom) | ConvertFrom-Json
        $cDepsHash = Get-CrbJsonPropertyValue $cached "depsHash" $null
        $cFiles = @(Get-CrbJsonPropertyValue $cached "files" @())
        if ([string]::IsNullOrWhiteSpace([string]$cDepsHash) -or ($cFiles.Count -eq 0)) {
            return $null
        }

        $cachedPaths = @($cFiles | ForEach-Object { [string](Get-CrbJsonPropertyValue $_ "path" "") })
        foreach ($p in $CurrentManifestFiles) {
            $found = $false
            foreach ($cp in $cachedPaths) {
                if ($cp.Equals($p, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $found = $true
                    break
                }
            }
            if (-not $found) { return $null }
        }

        foreach ($entry in $cFiles) {
            $ep = [string](Get-CrbJsonPropertyValue $entry "path" "")
            if ([string]::IsNullOrWhiteSpace($ep) -or (-not [System.IO.File]::Exists($ep))) {
                return $null
            }
            $fi = New-Object System.IO.FileInfo($ep)
            $expTicks = [int64](Get-CrbJsonPropertyValue $entry "mtimeUtcTicks" -1)
            $expLen = [int64](Get-CrbJsonPropertyValue $entry "length" -1)
            if (($fi.LastWriteTimeUtc.Ticks -ne $expTicks) -or ($fi.Length -ne $expLen)) {
                return $null
            }
        }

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
    catch {
        return $null
    }
}

function Get-PioProjectParsedConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectRoot,

        [Parameter(Mandatory = $false)]
        [string]$RamTempDir = ""
    )

    if ($null -eq (Get-Command "pio" -ErrorAction SilentlyContinue)) {
        return $null
    }

    $envOverrides = $null
    if ((-not [string]::IsNullOrWhiteSpace($RamTempDir)) -and [System.IO.Directory]::Exists($RamTempDir)) {
        $envOverrides = @{
            "TEMP" = $RamTempDir
            "TMP"  = $RamTempDir
        }
    }

    $cfgRes = Invoke-CrbExternalCommand `
        -FilePath "pio" `
        -ArgumentList @("project", "config", "-d", $ProjectRoot, "--json-output") `
        -EnvironmentOverrides $envOverrides `
        -AllowFailure `
        -SeparateStreams

    if ($null -eq $cfgRes -or $cfgRes.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($cfgRes.StdOutText)) {
        $ec = if ($null -ne $cfgRes) { $cfgRes.ExitCode } else { -1 }
        Write-Warning "Failed to resolve PlatformIO config for deps pooling (`pio project config --json-output` exited $ec); skipping libdeps pool."
        return $null
    }

    try {
        $parsed = $cfgRes.StdOutText | ConvertFrom-Json
        if ($null -eq $parsed) {
            Write-Warning "PlatformIO config JSON for deps pooling parsed to null; skipping libdeps pool."
            return $null
        }
        return ,$parsed
    }
    catch {
        Write-Warning "Failed to parse PlatformIO config JSON for deps pooling ($($_.Exception.Message)); skipping libdeps pool."
        return $null
    }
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

    $cachedHit = Test-PioDepsFingerprintCache -CacheFile $cacheFile -CurrentManifestFiles @($currentManifestFiles.ToArray())
    if ($null -ne $cachedHit) {
        return $cachedHit
    }

    $parsed = Get-PioProjectParsedConfig -ProjectRoot $normRoot -RamTempDir $RamTempDir
    if ($null -eq $parsed) {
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
                if ([string]$kv[0] -eq "extra_configs") {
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
            $envNames.Add($secName.Substring(4))
            $secMap = [ordered]@{}
            foreach ($kv in @($pairs)) {
                $k = [string]$kv[0]
                $v = $kv[1]
                if ($depRelevantKeys -contains $k) {
                    $secMap[$k] = $v
                    if ($k -eq "lib_deps" -and ($null -ne $v) -and (@($v | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }).Count -gt 0)) {
                        $hasDeps = $true
                    }
                }
            }
            $fingerprintSections.Add([ordered]@{ section = $secName; options = $secMap })
        }
    }

    $allFilesSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $allFiles = New-Object System.Collections.Generic.List[string]
    foreach ($p in (@($currentManifestFiles.ToArray()) + @($extraConfigPaths.ToArray()))) {
        if ($allFilesSet.Add($p) -and [System.IO.File]::Exists($p)) {
            $allFiles.Add($p)
        }
    }

    $libManifestHashes = New-Object System.Collections.Generic.List[object]
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        foreach ($p in ($allFiles | Sort-Object)) {
            if ($p.Equals($iniPath, [System.StringComparison]::OrdinalIgnoreCase)) { continue }
            $bytes = [System.IO.File]::ReadAllBytes($p)
            $hHex = ([BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant()
            $rel = if ($p.StartsWith($normRoot, [System.StringComparison]::OrdinalIgnoreCase)) { $p.Substring($normRoot.Length).TrimStart('\') } else { $p }
            $libManifestHashes.Add([ordered]@{ file = $rel; sha256 = $hHex })
        }
        $payloadJson = ([ordered]@{ v = 1; sections = $fingerprintSections; extra = $libManifestHashes }) | ConvertTo-Json -Depth 10 -Compress
        $hashBytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($payloadJson))
        $depsHash = ([BitConverter]::ToString($hashBytes) -replace '-', '').ToLowerInvariant().Substring(0, 16)
    }
    finally {
        $sha.Dispose()
    }

    $fileMeta = @($allFiles | ForEach-Object {
        $fi = New-Object System.IO.FileInfo($_)
        [ordered]@{ path = $_; mtimeUtcTicks = $fi.LastWriteTimeUtc.Ticks; length = $fi.Length }
    })
    $cachePayload = [ordered]@{ depsHash = $depsHash; hasDeps = $hasDeps; envNames = $envNames.ToArray(); files = $fileMeta }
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

    $normRam = Resolve-RamDiskRoot -RamDiskRoot $RamDiskRoot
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

function Get-ReferencedPioPoolGenerations {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$NormRam,

        [Parameter(Mandatory = $true)]
        [string]$NormPoolBase
    )

    $poolPrefix = $NormPoolBase.TrimEnd('\') + "\"
    $referencedGens = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $poolBaseInfo = New-Object System.IO.DirectoryInfo($NormPoolBase)

    foreach ($projDir in $poolBaseInfo.GetDirectories()) {
        $hashesWithActivePtr = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($af in @($projDir.GetFiles("*.active.json"))) {
            try {
                $raw = [System.IO.File]::ReadAllText($af.FullName, $utf8NoBom)
                if ([string]::IsNullOrWhiteSpace($raw)) { continue }
                $ptr = $raw | ConvertFrom-Json
                $genDirName = [string](Get-CrbJsonPropertyValue $ptr "generationDir" "")
                $ptrHash = [string](Get-CrbJsonPropertyValue $ptr "depsHash" "")
                if (-not [string]::IsNullOrWhiteSpace($ptrHash)) { [void]$hashesWithActivePtr.Add($ptrHash) }
                if ((-not [string]::IsNullOrWhiteSpace($genDirName)) -and ($genDirName -notmatch '[\\/]')) {
                    $genPath = Join-CrbPath $projDir.FullName $genDirName
                    if ([System.IO.Directory]::Exists($genPath)) { [void]$referencedGens.Add((Resolve-NormalizedPath -Path $genPath)) }
                }
            }
            catch {}
        }
        foreach ($sub in $projDir.GetDirectories()) {
            if (($sub.Name -match '^[0-9a-f]{16}$') -and (-not $hashesWithActivePtr.Contains($sub.Name)) -and [System.IO.File]::Exists((Join-CrbPath $sub.FullName ".ready"))) {
                [void]$referencedGens.Add((Resolve-NormalizedPath -Path $sub.FullName))
            }
        }
    }

    $buildRootsToScan = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $buildsRoot = Join-CrbPath $NormRam "builds"
    if ([System.IO.Directory]::Exists($buildsRoot)) {
        foreach ($lvl1 in (New-Object System.IO.DirectoryInfo($buildsRoot)).GetDirectories()) {
            if ($lvl1.Name -match '\.tmp\.') { continue }
            foreach ($lvl2 in $lvl1.GetDirectories()) {
                if ($lvl2.Name -notmatch '\.tmp\.') { [void]$buildRootsToScan.Add((Resolve-NormalizedPath -Path $lvl2.FullName)) }
            }
        }
    }
    try {
        $store = Read-CrbProjects
        if ($null -ne $store) {
            foreach ($pk in $store.projects.Keys) {
                $entRam = [string](Get-CrbJsonPropertyValue $store.projects[$pk] "ramRoot" "")
                if (-not [string]::IsNullOrWhiteSpace($entRam)) {
                    try {
                        if ((Resolve-RamDiskRoot -RamDiskRoot $entRam).Equals($NormRam, [System.StringComparison]::OrdinalIgnoreCase)) {
                            $br = Get-ProjectRamBuildRoot -ProjectKey ([string]$pk) -RamDiskRoot $NormRam
                            if ([System.IO.Directory]::Exists($br)) { [void]$buildRootsToScan.Add((Resolve-NormalizedPath -Path $br)) }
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
            foreach ($envSub in (New-Object System.IO.DirectoryInfo($libdepsDir)).GetDirectories()) {
                if (($envSub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                foreach ($libSub in $envSub.GetDirectories()) {
                    if (($libSub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) { continue }
                    $target = Get-JunctionTarget -Path $libSub.FullName
                    if (-not [string]::IsNullOrWhiteSpace($target) -and $target.StartsWith($poolPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                        $parts = $target.Substring($poolPrefix.Length).Split('\')
                        if ($parts.Count -ge 2) {
                            [void]$referencedGens.Add((Resolve-NormalizedPath -Path (Join-CrbPath (Join-CrbPath $NormPoolBase $parts[0]) $parts[1])))
                        }
                    }
                }
            }
        }
        if (@(Get-RamBuildLocks -RamBuildRoot $br).Count -gt 0) {
            $depsCacheFile = Join-CrbPath $br ".depshash-cache.json"
            if ([System.IO.File]::Exists($depsCacheFile)) {
                try {
                    $dHash = [string](Get-CrbJsonPropertyValue ([System.IO.File]::ReadAllText($depsCacheFile, $utf8NoBom) | ConvertFrom-Json) "depsHash" "")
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

    return $referencedGens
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

    $normRam = Resolve-RamDiskRoot -RamDiskRoot $RamDiskRoot
    $pioPoolBase = Join-CrbPath $normRam "cache\deps\pio-libdeps"
    if (-not [System.IO.Directory]::Exists($pioPoolBase)) {
        return 0
    }

    $normPoolBase = Resolve-NormalizedPath -Path $pioPoolBase
    $referencedGens = Get-ReferencedPioPoolGenerations -NormRam $normRam -NormPoolBase $normPoolBase
    $poolBaseInfo = New-Object System.IO.DirectoryInfo($normPoolBase)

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

function Invoke-PioLibDepsPopulate {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$NormProject,

        [Parameter(Mandatory = $true)]
        [string]$SafeProject,

        [Parameter(Mandatory = $true)]
        [string]$ProjectPoolBase,

        [Parameter(Mandatory = $true)]
        [string]$DepsHash,

        [Parameter(Mandatory = $true)]
        [string]$RamTemp,

        [Parameter(Mandatory = $false)]
        [switch]$RefreshDeps
    )

    $safeMutexSeg = $SafeProject -replace '[^A-Za-z0-9._-]', '_'
    $mutexName = "${script:CrbPioDepsMutexPrefix}${safeMutexSeg}-${DepsHash}"
    $popState = [ordered]@{ PoolRoot = $null; PopulatedNow = $false; PopulateSeconds = 0.0 }

    Invoke-WithCrbMutex -MutexName $mutexName -TimeoutMs 300000 -ScriptBlock {
        $currentActive = Resolve-ActivePioPoolGenerationDir -ProjectPoolBase $ProjectPoolBase -DepsHash $DepsHash
        if ((-not $RefreshDeps) -and ($null -ne $currentActive)) {
            $popState["PoolRoot"] = $currentActive
            return
        }

        $popSw = [System.Diagnostics.Stopwatch]::StartNew()
        Write-Host "==> Populating PlatformIO lib_deps pool [$SafeProject/$DepsHash]..." -ForegroundColor Cyan

        $genSuffix = [DateTime]::UtcNow.ToString("yyyyMMddHHmmss", [System.Globalization.CultureInfo]::InvariantCulture) + "-" + ([Guid]::NewGuid().ToString("N").Substring(0, 4))
        $genDirName = "$DepsHash-g$genSuffix"
        $newPoolRoot = Join-CrbPath $ProjectPoolBase $genDirName
        $readyFile = Join-CrbPath $newPoolRoot ".ready"
        $pointerFile = Join-CrbPath $ProjectPoolBase "$DepsHash.active.json"

        [System.IO.Directory]::CreateDirectory($newPoolRoot) | Out-Null
        if (-not [System.IO.Directory]::Exists($RamTemp)) {
            [System.IO.Directory]::CreateDirectory($RamTemp) | Out-Null
        }

        $savedLibDepsDir = $env:PLATFORMIO_LIBDEPS_DIR
        $savedTemp = $env:TEMP
        $savedTmp = $env:TMP
        try {
            $env:PLATFORMIO_LIBDEPS_DIR = $newPoolRoot
            $env:TEMP = $RamTemp
            $env:TMP = $RamTemp

            $prevEap = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            try {
                & pio pkg install --project-dir $NormProject | ForEach-Object { Write-Host ($_.ToString()) }
                $exitCode = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
            }
            catch {
                Remove-DirectoryTreeSafe -Path $newPoolRoot
                throw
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
            $pointerObj = [ordered]@{ generationDir = $genDirName; depsHash = $DepsHash; updatedAt = $nowIso }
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

    return [pscustomobject]$popState
}

function Sync-PioEnvLibraryLinks {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$PoolRoot,

        [Parameter(Mandatory = $true)]
        [string]$RamBuildRoot
    )

    $wtLibDepsRoot = Join-CrbPath $RamBuildRoot ".pio\libdeps"
    if (-not [System.IO.Directory]::Exists($wtLibDepsRoot)) {
        [System.IO.Directory]::CreateDirectory($wtLibDepsRoot) | Out-Null
    }

    $linkedLibs = New-Object System.Collections.Generic.List[string]
    foreach ($envSub in (New-Object System.IO.DirectoryInfo($PoolRoot)).GetDirectories()) {
        $wtEnvDir = Join-CrbPath $wtLibDepsRoot $envSub.Name
        if (Test-IsDirectoryJunction -Path $wtEnvDir) { Remove-DirectoryJunction -Path $wtEnvDir | Out-Null }
        if (-not [System.IO.Directory]::Exists($wtEnvDir)) { [System.IO.Directory]::CreateDirectory($wtEnvDir) | Out-Null }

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

        foreach ($existingSub in (New-Object System.IO.DirectoryInfo($wtEnvDir)).GetDirectories()) {
            if ((-not $expectedLibs.Contains($existingSub.Name)) -and (($existingSub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0)) {
                Remove-DirectoryJunction -Path $existingSub.FullName | Out-Null
            }
        }

        $poolIntegrity = Join-CrbPath $envSub.FullName "integrity.dat"
        $wtIntegrity = Join-CrbPath $wtEnvDir "integrity.dat"
        if ([System.IO.File]::Exists($poolIntegrity)) {
            $needsCopy = $true
            if ([System.IO.File]::Exists($wtIntegrity)) {
                $pInfo = New-Object System.IO.FileInfo($poolIntegrity)
                $wInfo = New-Object System.IO.FileInfo($wtIntegrity)
                if (($pInfo.Length -eq $wInfo.Length) -and ($pInfo.LastWriteTimeUtc -le $wInfo.LastWriteTimeUtc)) { $needsCopy = $false }
            }
            if ($needsCopy) { [System.IO.File]::Copy($poolIntegrity, $wtIntegrity, $true) }
        }
    }

    return [string[]]$linkedLibs.ToArray()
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
    if (-not [System.IO.File]::Exists((Join-CrbPath $normProject "platformio.ini"))) {
        return $null
    }

    $normRam = Resolve-RamDiskRoot -RamDiskRoot $RamDiskRoot
    Remove-DanglingPioLibDepsJunctions -RamBuildRoot $RamBuildRoot | Out-Null

    if ($IsolatedDeps) {
        Remove-PooledPioLibDepsJunctions -RamBuildRoot $RamBuildRoot -RamDiskRoot $normRam | Out-Null
        return [pscustomobject]@{ Pooled = $false; Reason = "IsolatedDeps" }
    }

    $ramTemp = Get-CrbUserTempDir -RamDiskRoot $normRam
    if (-not [System.IO.Directory]::Exists($ramTemp)) {
        [System.IO.Directory]::CreateDirectory($ramTemp) | Out-Null
    }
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
    $populatedNow = $false
    $populateSeconds = 0.0
    if ($RefreshDeps -or ($null -eq $poolRoot)) {
        $popRes = Invoke-PioLibDepsPopulate -NormProject $normProject -SafeProject $safeProject -ProjectPoolBase $projectPoolBase -DepsHash $depsHash -RamTemp $ramTemp -RefreshDeps:$RefreshDeps
        $poolRoot = $popRes.PoolRoot
        $populatedNow = [bool]$popRes.PopulatedNow
        $populateSeconds = [double]$popRes.PopulateSeconds
    }

    $linkedLibs = Sync-PioEnvLibraryLinks -PoolRoot $poolRoot -RamBuildRoot $RamBuildRoot
    Remove-DanglingPioLibDepsJunctions -RamBuildRoot $RamBuildRoot | Out-Null
    try { Invoke-PioLibDepsPoolGc -RamDiskRoot $normRam -PoolProject $safeProject | Out-Null } catch {}

    return [pscustomobject]@{
        Pooled          = $true
        DepsHash        = $depsHash
        PoolRoot        = $poolRoot
        LinkedLibs      = $linkedLibs
        PopulatedNow    = $populatedNow
        PopulateSeconds = $populateSeconds
    }
}
