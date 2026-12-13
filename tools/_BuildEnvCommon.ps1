#Requires -Version 5.1
Set-StrictMode -Version Latest

if (-not (Test-Path -LiteralPath "Variable:\script:CrbProjectsMutexName")) {
    . (Join-Path $PSScriptRoot "_RamBuildCommon.ps1")
}

# ==============================================================================
# External Command Helper & ccache Resolution
# ==============================================================================

function Invoke-CrbExternalCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$FilePath,

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$ArgumentList = @(),

        [Parameter(Mandatory = $false)]
        [switch]$AllowFailure
    )

    $safeArgs = @()
    if ($null -ne $ArgumentList) {
        $safeArgs = @($ArgumentList)
    }
    $prevEap = $ErrorActionPreference
    $output = @()
    $exitCode = -1
    try {
        $ErrorActionPreference = "Continue"
        $output = & $FilePath @safeArgs 2>&1
        $exitCode = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
    }
    catch {
        if (-not $AllowFailure) {
            throw
        }
        $msg = $_.Exception.Message
        return [pscustomobject]@{
            ExitCode = -1
            Lines    = @($msg)
            Text     = $msg
        }
    }
    finally {
        $ErrorActionPreference = $prevEap
    }

    $lines = @(
        foreach ($item in @($output)) {
            if ($null -ne $item) {
                $item.ToString()
            }
        }
    )
    $text = ($lines -join [Environment]::NewLine).Trim()

    if ((-not $AllowFailure) -and ($exitCode -ne 0)) {
        throw "Command failed (exit $exitCode): $FilePath $($safeArgs -join ' ')`n$text"
    }

    return [pscustomobject]@{
        ExitCode = $exitCode
        Lines    = $lines
        Text     = $text
    }
}

function Get-CrbCcachePath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$ConfiguredPath = ""
    )

    # 1. Explicit config.build.ccachePath
    if (-not [string]::IsNullOrWhiteSpace($ConfiguredPath)) {
        $trimmed = $ConfiguredPath.Trim()
        if ([System.IO.File]::Exists($trimmed)) {
            return [System.IO.Path]::GetFullPath($trimmed)
        }
    }

    # 2. Scoop direct binary (avoids shim overhead)
    $scoopDirect = Join-CrbPath $HOME "scoop\apps\ccache\current\ccache.exe"
    if ([System.IO.File]::Exists($scoopDirect)) {
        return $scoopDirect
    }

    # 3. Portable DATA_DIR\bin\ccache.exe
    $portableExe = Join-CrbPath (Get-CrbDataDir) "bin\ccache.exe"
    if ([System.IO.File]::Exists($portableExe)) {
        return $portableExe
    }

    # 4. PATH fallback
    $cmd = Get-Command "ccache" -ErrorAction SilentlyContinue
    if ($null -ne $cmd -and (-not [string]::IsNullOrWhiteSpace($cmd.Source)) -and [System.IO.File]::Exists($cmd.Source)) {
        return $cmd.Source
    }

    return $null
}

Set-Alias -Name Get-DirectCcachePath -Value Get-CrbCcachePath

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

# ==============================================================================
# PlatformIO Dependency Fingerprinting & RAMDisk Library Pooling
# ==============================================================================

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

    $cfgRes = $null
    $savedTemp = $env:TEMP
    $savedTmp = $env:TMP
    try {
        if ((-not [string]::IsNullOrWhiteSpace($RamTempDir)) -and [System.IO.Directory]::Exists($RamTempDir)) {
            $env:TEMP = $RamTempDir
            $env:TMP = $RamTempDir
        }
        $cfgRes = Invoke-CrbExternalCommand -FilePath "pio" -ArgumentList @("project", "config", "-d", $normRoot, "--json-output") -AllowFailure
    }
    finally {
        if ($null -eq $savedTemp) { Remove-Item Env:\TEMP -ErrorAction SilentlyContinue } else { $env:TEMP = $savedTemp }
        if ($null -eq $savedTmp) { Remove-Item Env:\TMP -ErrorAction SilentlyContinue } else { $env:TMP = $savedTmp }
    }

    if ($null -eq $cfgRes -or $cfgRes.ExitCode -ne 0 -or [string]::IsNullOrWhiteSpace($cfgRes.Text)) {
        $ec = if ($null -ne $cfgRes) { $cfgRes.ExitCode } else { -1 }
        Write-Warning "Failed to resolve PlatformIO config for deps pooling (`pio project config --json-output` exited $ec); skipping libdeps pool."
        return $null
    }

    $parsed = $cfgRes.Text | ConvertFrom-Json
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

    # Always heal any existing dangling .pio\libdeps\<env>\<lib> junctions (e.g. after Clear Pooled Deps)
    Remove-DanglingPioLibDepsJunctions -RamBuildRoot $RamBuildRoot | Out-Null

    if ($IsolatedDeps) {
        return [pscustomobject]@{ Pooled = $false; Reason = "IsolatedDeps" }
    }

    $normRam = Normalize-RamDiskRoot -RamDiskRoot $RamDiskRoot
    $ramTemp = Join-CrbPath $normRam "temp"
    $fp = Get-PioDepsFingerprint -ProjectRoot $normProject -RamBuildRoot $RamBuildRoot -RamTempDir $ramTemp
    if ($null -eq $fp -or (-not $fp.HasDeps)) {
        return [pscustomobject]@{ Pooled = $false; Reason = "NoLibDeps" }
    }

    $depsHash = $fp.DepsHash
    $safeProject = ConvertTo-SafeRamSegment -Name $PoolProject -Fallback "project"
    $poolRoot = Join-CrbPath (Join-CrbPath (Join-CrbPath $normRam "cache\deps\pio-libdeps") $safeProject) $depsHash
    $readyFile = Join-CrbPath $poolRoot ".ready"

    $needsPopulate = $RefreshDeps -or (-not [System.IO.File]::Exists($readyFile))
    $populatedNow = $false
    $populateSeconds = 0.0
    if ($needsPopulate) {
        $safeMutexSeg = $safeProject -replace '[^A-Za-z0-9._-]', '_'
        $mutexName = "Local\Crb-PioDeps-$safeMutexSeg-$depsHash"
        $mutex = New-Object System.Threading.Mutex($false, $mutexName)
        $acquired = $false
        try {
            try {
                $acquired = $mutex.WaitOne(300000)
            }
            catch [System.Threading.AbandonedMutexException] {
                $acquired = $true
            }

            if (-not $acquired) {
                throw "Timed out after 300s waiting for PlatformIO dependency pool mutex '$mutexName'."
            }

            # Re-check .ready after acquiring mutex (another concurrent build may have just populated it)
            if ($RefreshDeps -or (-not [System.IO.File]::Exists($readyFile))) {
                $popSw = [System.Diagnostics.Stopwatch]::StartNew()
                Write-Host "==> Populating PlatformIO lib_deps pool [$safeProject/$depsHash]..." -ForegroundColor Cyan
                if ([System.IO.Directory]::Exists($poolRoot)) {
                    Remove-DirectoryTreeSafe -Path $poolRoot
                }
                [System.IO.Directory]::CreateDirectory($poolRoot) | Out-Null
                if (-not [System.IO.Directory]::Exists($ramTemp)) {
                    [System.IO.Directory]::CreateDirectory($ramTemp) | Out-Null
                }

                # Run `pio pkg install` targeting $poolRoot via PLATFORMIO_LIBDEPS_DIR
                $savedLibDepsDir = $env:PLATFORMIO_LIBDEPS_DIR
                $savedTemp = $env:TEMP
                $savedTmp = $env:TMP
                try {
                    $env:PLATFORMIO_LIBDEPS_DIR = $poolRoot
                    $env:TEMP = $ramTemp
                    $env:TMP = $ramTemp

                    $prevEap = $ErrorActionPreference
                    $ErrorActionPreference = "Continue"
                    try {
                        & pio pkg install --project-dir $normProject
                        $exitCode = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }
                    }
                    finally {
                        $ErrorActionPreference = $prevEap
                    }

                    if ($exitCode -ne 0) {
                        Remove-DirectoryTreeSafe -Path $poolRoot
                        throw "PlatformIO dependency pool population failed (`pio pkg install` exited $exitCode)."
                    }

                    Write-TextFileAtomicUtf8NoBom -Path $readyFile -Content ([DateTime]::UtcNow.ToString("o", [System.Globalization.CultureInfo]::InvariantCulture))
                    $popSw.Stop()
                    $populatedNow = $true
                    $populateSeconds = $popSw.Elapsed.TotalSeconds
                    Write-Host "==> PlatformIO lib_deps pool ready: $poolRoot" -ForegroundColor Green
                }
                finally {
                    if ($null -eq $savedLibDepsDir) { Remove-Item Env:\PLATFORMIO_LIBDEPS_DIR -ErrorAction SilentlyContinue } else { $env:PLATFORMIO_LIBDEPS_DIR = $savedLibDepsDir }
                    if ($null -eq $savedTemp) { Remove-Item Env:\TEMP -ErrorAction SilentlyContinue } else { $env:TEMP = $savedTemp }
                    if ($null -eq $savedTmp) { Remove-Item Env:\TMP -ErrorAction SilentlyContinue } else { $env:TMP = $savedTmp }
                }
            }
        }
        finally {
            if ($acquired) {
                try { $mutex.ReleaseMutex() } catch {}
            }
            $mutex.Dispose()
        }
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

        # Remove stale library junctions in this env that are no longer in the active pool hash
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

    return [pscustomobject]@{
        Pooled          = $true
        DepsHash        = $depsHash
        PoolRoot        = $poolRoot
        LinkedLibs      = [string[]]$linkedLibs.ToArray()
        PopulatedNow    = $populatedNow
        PopulateSeconds = $populateSeconds
    }
}

# ==============================================================================
# Pre-Build Hyper-V Dynamic Memory Warm-Up Helpers
# ==============================================================================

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

    # Version / help checks across any tool
    foreach ($tok in $cmdArgs) {
        if (($tok -ieq "--version") -or ($tok -ceq "-V") -or ($tok -ieq "--help") -or ($tok -ceq "-h")) {
            return $true
        }
    }

    # Direct or Python/uv-launched serial-monitor flash helper (pio_hub4com_rfc2217.py)
    if ($exeRaw -imatch '(?:^|[\\/])pio_hub4com_rfc2217\.py$') {
        return $true
    }

    $testPythonTokens = {
        param(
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

    if ($exeBase -imatch '^(?:python(?:\d+(?:\.\d+)*)?w?|py)$') {
        if (& $testPythonTokens $cmdArgs) {
            return $true
        }
    }
    elseif ($exeBase -eq "uv") {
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
        for ($i = 0; $i -lt $cmdArgs.Count; $i++) {
            $tok = $cmdArgs[$i]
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

        if ($runArgsIdx -ge 0 -and $runArgsIdx -lt $cmdArgs.Count) {
            $skipNext = $false
            $afterDoubleDash = $false
            for ($j = $runArgsIdx; $j -lt $cmdArgs.Count; $j++) {
                $tok = $cmdArgs[$j]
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
                        if (($j + 1) -lt $cmdArgs.Count) {
                            return ($cmdArgs[$j + 1] -imatch '(?:^|[\\/])pio_hub4com_rfc2217\.py$')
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
                    [string[]]$pySubArgs = [string[]]@(if (($j + 1) -lt $cmdArgs.Count) {
                        $cmdArgs[($j + 1)..($cmdArgs.Count - 1)]
                    })
                    return (& $testPythonTokens $pySubArgs)
                }
                return $false
            }
        }
    }

    # Trivial shell echo commands (e.g. cmd /c echo ...)
    if ($exeBase -eq "echo") {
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

    # PlatformIO non-compiling subcommands & clean/flash-only upload targets
    if ($exeBase -in @("pio", "platformio")) {
        $subcmd = $null
        $subIdx = -1
        for ($i = 0; $i -lt $cmdArgs.Count; $i++) {
            if (-not $cmdArgs[$i].StartsWith("-")) {
                $subcmd = $cmdArgs[$i].ToLowerInvariant()
                $subIdx = $i
                break
            }
        }

        if ($null -eq $subcmd) {
            return $true
        }

        if ($subcmd -in @("device", "pkg", "project", "boards", "system", "home", "settings", "account", "access", "org", "remote", "update", "upgrade")) {
            return $true
        }

        if ($subcmd -eq "run") {
            $targets = New-Object System.Collections.Generic.List[string]
            $hasDisableAutoClean = $false
            for ($i = $subIdx + 1; $i -lt $cmdArgs.Count; $i++) {
                $tok = $cmdArgs[$i]
                if ($tok -ieq "--disable-auto-clean") {
                    $hasDisableAutoClean = $true
                }
                elseif (($tok -ceq "-t" -or $tok -ieq "--target") -and (($i + 1) -lt $cmdArgs.Count)) {
                    $i++
                    foreach ($part in $cmdArgs[$i].Split(',')) {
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

            $alwaysLight = @("clean", "fullclean", "erase")
            $allAlwaysLight = $true
            foreach ($t in $targets) {
                if ($alwaysLight -notcontains $t) {
                    $allAlwaysLight = $false
                    break
                }
            }
            if ($allAlwaysLight) {
                return $true
            }

            $uploadAndLight = @("clean", "fullclean", "erase", "upload", "uploadfs", "nobuild")
            $allUploadOrLight = $true
            $hasNoBuild = $false
            foreach ($t in $targets) {
                if ($t -eq "nobuild") { $hasNoBuild = $true }
                if ($uploadAndLight -notcontains $t) {
                    $allUploadOrLight = $false
                    break
                }
            }
            if ($allUploadOrLight -and ($hasNoBuild -or $hasDisableAutoClean)) {
                return $true
            }
        }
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
    $dynEnabled = $false
    if ($null -ne $OverrideDynamicMemoryEnabled) {
        $dynEnabled = [bool]$OverrideDynamicMemoryEnabled
    }
    else {
        try {
            $regVal = [Microsoft.Win32.Registry]::GetValue(
                "HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Virtual Machine\Guest\Parameters",
                "VirtualMachineDynamicMemoryBalancingEnabled",
                $null
            )
            if ($null -ne $regVal -and ([int]$regVal -eq 1)) {
                $dynEnabled = $true
            }
        }
        catch {
            $dynEnabled = $false
        }
    }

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
    $os = [wmi]"Win32_OperatingSystem=@"
    [int64]$freeCommitMB = [math]::Floor([double]$os.FreeVirtualMemory / 1024.0)
    [int64]$freePhysMB   = [math]::Floor([double]$os.FreePhysicalMemory / 1024.0)
    [int64]$totalPhysMB  = [math]::Floor([double]$os.TotalVisibleMemorySize / 1024.0)
    [int64]$effectiveFreeMB = [math]::Min($freeCommitMB, $freePhysMB)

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
        # 5. Cross-process serialization via Local\Crb-MemWarmup
        $mutex = New-Object System.Threading.Mutex($false, "Local\Crb-MemWarmup")
        $acquired = $false
        try {
            try {
                $acquired = $mutex.WaitOne(20000)
            }
            catch [System.Threading.AbandonedMutexException] {
                $acquired = $true
            }

            if (-not $acquired) {
                Write-Warning "Timed out waiting for VM memory warm-up mutex; checking current free commit."
                $osRe = [wmi]"Win32_OperatingSystem=@"
                $finalFreeCommitMB = [int64][math]::Floor([double]$osRe.FreeVirtualMemory / 1024.0)
                $finalTotalPhysMB  = [int64][math]::Floor([double]$osRe.TotalVisibleMemorySize / 1024.0)
            }
            else {
                Initialize-CrbNativeMemType
                $ms0 = [CrbNativeMem]::GetMemStatus()
                $reFreeCommitMB = [int64][math]::Floor([double]$ms0.ullAvailPageFile / 1MB)
                $reFreePhysMB   = [int64][math]::Floor([double]$ms0.ullAvailPhys / 1MB)
                $reEffMB        = [math]::Min($reFreeCommitMB, $reFreePhysMB)
                $finalFreeCommitMB = $reFreeCommitMB
                $finalTotalPhysMB  = [int64][math]::Floor([double]$ms0.ullTotalPhys / 1MB)

                if ($reEffMB -lt $TriggerMB) {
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
                            $finalTotalPhysMB  = [int64][math]::Floor([double]$msW.ullTotalPhys / 1MB)
                            if ($finalFreeCommitMB -ge $TargetMB) { break }
                        }
                        $skipRampReason = "SiblingSurgeDetected"
                    }
                    else {
                        $ramped = $true
                        $initPhysBytes    = [int64]$ms1.ullTotalPhys
                        $initFreeMB       = [int64][math]::Floor([double]$ms1.ullAvailPageFile / 1MB)
                        $targetBytes      = [int64]$TargetMB * 1MB
                        $allocFloorBytes  = [int64]$AllocFloorMB * 1MB
                        $emergFloorBytes  = [int64]$EmergencyReleaseFloorMB * 1MB
                        $stepBytes        = [int64]$StepMB * 1MB
                        $maxInFlightBytes = [int64]$MaxInFlightMB * 1MB
                        $ceilingBytes     = ([int64]$maxMemMB - 256L) * 1MB

                        $chunks = New-Object 'System.Collections.Generic.List[object]'
                        [int64]$heldBytes = 0
                        $lastGrowthPhys = $initPhysBytes
                        $lastGrowthSec  = 0.0
                        $rampStopReason = "Warmed"
                        $sw = [System.Diagnostics.Stopwatch]::StartNew()

                        try {
                            while ($true) {
                                $ms = [CrbNativeMem]::GetMemStatus()
                                $freeCommit    = [int64]$ms.ullAvailPageFile
                                $totalPhys     = [int64]$ms.ullTotalPhys
                                $hotAdded      = [math]::Max(0L, $totalPhys - $initPhysBytes)
                                $projectedFree = $freeCommit + $heldBytes

                                if (($totalPhys - $lastGrowthPhys) -ge (32L * 1MB)) {
                                    $lastGrowthPhys = $totalPhys
                                    $lastGrowthSec  = $sw.Elapsed.TotalSeconds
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
                        $hotAddedMB        = [int64][math]::Max(0, [math]::Round(([int64]$msFinal.ullTotalPhys - $initPhysBytes) / 1MB, 0))
                        $finalFreeCommitMB = [int64][math]::Floor([double]$msFinal.ullAvailPageFile / 1MB)
                        $finalTotalPhysMB  = [int64][math]::Floor([double]$msFinal.ullTotalPhys / 1MB)

                        if (-not $Quiet) {
                            Write-Host ("[mem-warmup] +{0:N0} MiB hot-added in {1:N1}s (free commit: {2:N0} -> {3:N0} MiB)" -f $hotAddedMB, $elapsedSec, $initFreeMB, $finalFreeCommitMB) -ForegroundColor DarkCyan
                        }
                    }
                }
            }
        }
        finally {
            if ($acquired) {
                try { $mutex.ReleaseMutex() } catch {}
            }
            $mutex.Dispose()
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

# ==============================================================================
# ccache Stats & Unified Build Environment Preparation
# ==============================================================================

function Get-CcacheStatsMap {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$CcacheExe
    )

    $map = @{}
    $res = Invoke-CrbExternalCommand -FilePath $CcacheExe -ArgumentList @("--print-stats") -AllowFailure
    if ($res.ExitCode -ne 0) {
        return $null
    }
    foreach ($line in @($res.Lines)) {
        $parts = $line -split "`t", 2
        if ($parts.Count -eq 2) {
            $val = 0L
            if ([int64]::TryParse($parts[1].Trim(), [ref]$val)) {
                $map[$parts[0].Trim()] = $val
            }
        }
    }
    return $map
}

function Get-ProjectDanglingRamJunctions {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$ProjectContext,

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$CandidateRelDirs = @(),

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$RamDiskRoot = ""
    )

    $extraRoots = New-Object System.Collections.Generic.List[string]
    try {
        $entry = Get-CrbProjectEntry -ProjectKey $ProjectContext.ProjectKey
        if ($null -ne $entry) {
            $r = Get-CrbJsonPropertyValue $entry "ramRoot" $null
            if (-not [string]::IsNullOrWhiteSpace([string]$r)) {
                $extraRoots.Add([string]$r)
            }
            $hist = @(Get-CrbJsonPropertyValue $entry "historicalRamRoots" @())
            foreach ($hr in $hist) {
                if (-not [string]::IsNullOrWhiteSpace([string]$hr)) {
                    $extraRoots.Add([string]$hr)
                }
            }
        }
    }
    catch {}

    $existing = @(Find-ProjectRamJunctions `
        -ProjectRoot $ProjectContext.ProjectRoot `
        -RamDiskRoot $RamDiskRoot `
        -AdditionalRamRoots $extraRoots.ToArray() `
        -CandidateRelDirs $CandidateRelDirs `
        -ProjectContext $ProjectContext)

    return @($existing | Where-Object { -not $_.IsLive })
}

function Prepare-ProjectBuildEnv {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [Alias('WorktreePath')]
        [string]$ProjectPath,

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$BuildDirs = @(),

        [Parameter(Mandatory = $false)]
        [switch]$AllowSsdFallback,

        [Parameter(Mandatory = $false)]
        [switch]$NoCache,

        [Parameter(Mandatory = $false)]
        [switch]$RefreshDeps,

        [Parameter(Mandatory = $false)]
        [switch]$IsolatedDeps,

        [Parameter(Mandatory = $false)]
        [switch]$WarmupVmMemory,

        [Parameter(Mandatory = $false)]
        [Nullable[int]]$MemWarmupTriggerMB = $null,

        [Parameter(Mandatory = $false)]
        [Nullable[int]]$MemWarmupTargetMB = $null,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$RamDiskRoot = "",

        [Parameter(Mandatory = $false)]
        [psobject]$ProjectContext = $null,

        [Parameter(Mandatory = $false)]
        [psobject]$RamConfig = $null,

        [Parameter(Mandatory = $false)]
        [psobject]$StackInfo = $null
    )

    $ctx = if ($null -ne $ProjectContext) { $ProjectContext } else { Get-ProjectRamContext -Path $ProjectPath }
    $stackObj = if ($null -ne $StackInfo) { $StackInfo } else { Get-ProjectPrimaryBuildStack -ProjectRoot $ctx.ProjectRoot }
    $ramCfg = if ($null -ne $RamConfig) { $RamConfig } else { Resolve-ActiveRamConfig -RamDiskRoot $RamDiskRoot }

    $effectiveTriggerMB = if ($null -ne $MemWarmupTriggerMB) { [int]$MemWarmupTriggerMB } else { [int]$ramCfg.VmWarmupTriggerMB }
    $effectiveTargetMB = if ($null -ne $MemWarmupTargetMB) { [int]$MemWarmupTargetMB } else { [int]$ramCfg.VmWarmupTargetMB }
    $effectiveCcacheMaxSizeMB = if ($ramCfg.CcacheMaxSizeMB -gt 0) { [int]$ramCfg.CcacheMaxSizeMB } else { 2048 }
    $effectiveLowSpaceWarnMB = if ($ramCfg.LowSpaceWarnMB -gt 0) { [int]$ramCfg.LowSpaceWarnMB } else { 0 }
    $effectiveNoCache = [bool]$NoCache -or (-not [bool]$ramCfg.CcacheEnabled)
    $extraDefaults = @($ramCfg.ExtraDefaultBuildDirs)
    Assert-SafeBuildDirs -BuildDirs $BuildDirs -ExtraDefaultBuildDirs $extraDefaults -ProjectContext $ctx
    $candidateDirs = @($BuildDirs) + $extraDefaults

    # 1. Dormant mode: clean SSD pass-through, skip VM warm-up, warn if dangling RAMDisk junctions exist
    if ($ramCfg.IsDormant) {
        $dangling = @(Get-ProjectDanglingRamJunctions -ProjectContext $ctx -CandidateRelDirs $candidateDirs)
        if ($dangling.Count -gt 0) {
            $relList = ($dangling | ForEach-Object { $_.RelativePath }) -join ", "
            Write-Warning "Detected dangling RAMDisk junction(s) in '$($ctx.ProjectRoot)' ($relList) while plugin is Dormant. Run 'Manage-BuildRamDisk.ps1 -Detach -ProjectPath `"$($ctx.ProjectRoot)`"' to unlink them."
        }

        return [pscustomobject]@{
            Context         = $ctx
            StackInfo       = $stackObj
            Stack           = $stackObj.Stack
            RamConfig       = $ramCfg
            IsDormant       = $true
            IsOverride      = $ramCfg.IsOverride
            State           = $ramCfg.State
            BlockingReason  = $null
            UsingRamDisk    = $false
            RamDiskRoot     = $null
            RamBuildRoot    = $null
            JunctionedDirs  = [string[]]@()
            SkippedDirs     = [string[]]@()
            EnvOverrides    = @{}
            CcacheExe       = $null
            CcacheEnabled   = $false
            CcacheMaxSizeMB = $effectiveCcacheMaxSizeMB
            DepsPool        = $null
            MemWarmup       = $null
            VmWarmupEnabled = $false
            SlowDepsFetch   = $false
        }
    }

    # 2. Active-unavailable / intermediate state: fail fast unless -AllowSsdFallback is explicitly passed
    if (-not $ramCfg.IsActive) {
        if (-not $AllowSsdFallback) {
            throw "$($ramCfg.BlockingReason) Resolve via the Cached RAM Build side panel or pass -AllowSsdFallback explicitly to allow SSD build writes."
        }

        Write-Warning "$($ramCfg.BlockingReason) Proceeding on SSD (-AllowSsdFallback specified). RAMDisk redirection and pooled caching are disabled for this run."
        $dangling = @(Get-ProjectDanglingRamJunctions -ProjectContext $ctx -CandidateRelDirs $candidateDirs -RamDiskRoot ([string]$ramCfg.RamRoot))
        if ($dangling.Count -gt 0) {
            $relList = ($dangling | ForEach-Object { $_.RelativePath }) -join ", "
            Write-Warning "Detected dangling RAMDisk junction(s) in '$($ctx.ProjectRoot)' ($relList). Run 'Manage-BuildRamDisk.ps1 -Detach -ProjectPath `"$($ctx.ProjectRoot)`"' to unlink them before building on SSD."
        }

        $warmupResFallback = $null
        if ($WarmupVmMemory -and $ramCfg.VmWarmupEnabled) {
            $warmupResFallback = Invoke-VmMemoryWarmup -TriggerMB $effectiveTriggerMB -TargetMB $effectiveTargetMB
        }

        return [pscustomobject]@{
            Context         = $ctx
            StackInfo       = $stackObj
            Stack           = $stackObj.Stack
            RamConfig       = $ramCfg
            IsDormant       = $false
            IsOverride      = $ramCfg.IsOverride
            State           = $ramCfg.State
            BlockingReason  = $ramCfg.BlockingReason
            UsingRamDisk    = $false
            RamDiskRoot     = $ramCfg.RamRoot
            RamBuildRoot    = $null
            JunctionedDirs  = [string[]]@()
            SkippedDirs     = [string[]]@()
            EnvOverrides    = @{}
            CcacheExe       = $null
            CcacheEnabled   = $false
            CcacheMaxSizeMB = $effectiveCcacheMaxSizeMB
            DepsPool        = $null
            MemWarmup       = $warmupResFallback
            VmWarmupEnabled = [bool]$ramCfg.VmWarmupEnabled
            SlowDepsFetch   = $false
        }
    }

    # 3. Active RAMDisk path
    $normRam = $ramCfg.RamRoot

    $warmupRes = $null
    if ($WarmupVmMemory -and $ramCfg.VmWarmupEnabled) {
        $warmupRes = Invoke-VmMemoryWarmup -TriggerMB $effectiveTriggerMB -TargetMB $effectiveTargetMB
    }

    # Low free-space pre-flight guard
    $freeBytes = Get-RamDiskFreeBytes -RamDiskRoot $normRam
    if (($effectiveLowSpaceWarnMB -gt 0) -and ($null -ne $freeBytes) -and ($freeBytes -lt ([int64]$effectiveLowSpaceWarnMB * 1MB))) {
        $freeMB = [math]::Round($freeBytes / 1MB, 0)
        Write-Warning "RAMDisk '$normRam' has only ${freeMB} MB free (< ${effectiveLowSpaceWarnMB} MB threshold). Consider running 'Manage-BuildRamDisk.ps1 -Prune' or 'ccache -C' to reclaim space."
    }

    Ensure-RamDiskBaseLayout -RamDiskRoot $normRam -CcacheMaxSizeMB $effectiveCcacheMaxSizeMB | Out-Null

    $jRes = Ensure-ProjectBuildJunctions `
        -ProjectContext $ctx `
        -RamDiskRoot $normRam `
        -BuildDirs $BuildDirs `
        -ExtraDefaultBuildDirs $extraDefaults

    $junctionedList = New-Object System.Collections.Generic.List[string]
    $junctionedSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($jd in @($jRes.JunctionedDirs)) {
        if ($junctionedSet.Add($jd)) {
            $junctionedList.Add($jd)
        }
    }

    # Heal any dangling ad-hoc junctions matching ExtraDefaultBuildDirs as well
    $existingRamJunctions = @(Find-ProjectRamJunctions -ProjectRoot $ctx.ProjectRoot -RamDiskRoot $normRam -CandidateRelDirs $candidateDirs -ProjectContext $ctx)
    foreach ($j in $existingRamJunctions) {
        if (-not $j.IsLive) {
            [System.IO.Directory]::CreateDirectory($j.Target) | Out-Null
        }
        if ($junctionedSet.Add($j.RelativePath)) {
            $junctionedList.Add($j.RelativePath)
        }
    }
    [string[]]$finalJunctionedDirs = [string[]]$junctionedList.ToArray()
    [string[]]$finalSkippedDirs = [string[]]@($jRes.SkippedDirs)

    if ($ramCfg.GenerateManualReadme) {
        Write-ProjectManualBuildReadme `
            -ProjectContext $ctx `
            -RedirectedDirs $finalJunctionedDirs `
            -RamDiskRoot $normRam `
            -RamDiskAvailable $true `
            -PluginToolsDir $PSScriptRoot | Out-Null
    }
    else {
        Remove-ProjectManualBuildReadme -ProjectRoot $ctx.ProjectRoot | Out-Null
    }

    $ramTemp = Join-CrbPath $normRam "temp"
    $ccacheDir = Join-CrbPath $normRam "cache\ccache"
    $ccacheTemp = Join-CrbPath $normRam "temp\ccache"
    $sccacheDir = Join-CrbPath $normRam "cache\sccache"
    $goCacheDir = Join-CrbPath $normRam "cache\go-build"

    $envOverrides = [ordered]@{
        "TEMP"                        = $ramTemp
        "TMP"                         = $ramTemp
        "CCACHE_DIR"                  = $ccacheDir
        "CCACHE_TEMPDIR"              = $ccacheTemp
        "CCACHE_MAXSIZE"              = "${effectiveCcacheMaxSizeMB}Mi"
        "CCACHE_BASEDIR"              = $ctx.ProjectRoot
        "CCACHE_NOHASHDIR"            = "1"
        "CCACHE_RESPONSE_FILE_FORMAT" = "posix"
        "CCACHE_SLOPPINESS"           = "pch_defines,include_file_mtime,include_file_ctime"
        "UV_LINK_MODE"                = "copy"
        "SCCACHE_DIR"                 = $sccacheDir
        "GOCACHE"                     = $goCacheDir
    }

    $ccacheExe = $null
    if ($effectiveNoCache) {
        $envOverrides["CCACHE_DISABLE"] = "1"
    }
    else {
        $envOverrides["CCACHE_DISABLE"] = $null
        $ccacheExe = Get-CrbCcachePath -ConfiguredPath $ramCfg.CcachePath
        if ($ccacheExe) {
            $envOverrides["CRB_CCACHE_EXE"]              = $ccacheExe
            $envOverrides["WIN11DEV_CCACHE_EXE"]         = $ccacheExe
            $envOverrides["CMAKE_C_COMPILER_LAUNCHER"]   = $ccacheExe
            $envOverrides["CMAKE_CXX_COMPILER_LAUNCHER"] = $ccacheExe
            $envOverrides["IDF_CCACHE_ENABLE"]           = "1"
        }
    }

    if (Get-Command "sccache" -ErrorAction SilentlyContinue) {
        $envOverrides["RUSTC_WRAPPER"] = "sccache"
    }

    # Ecosystem adapter: PlatformIO (only if platformio.ini exists)
    $depsPool = $null
    $pioIni = Join-CrbPath $ctx.ProjectRoot "platformio.ini"
    if ([System.IO.File]::Exists($pioIni)) {
        $depsPool = Sync-PioLibDepsPool `
            -ProjectRoot $ctx.ProjectRoot `
            -PoolProject $ctx.SafePoolProject `
            -RamBuildRoot $jRes.RamBuildRoot `
            -RamDiskRoot $normRam `
            -RefreshDeps:$RefreshDeps `
            -IsolatedDeps:$IsolatedDeps

        if ((-not $effectiveNoCache) -and $ccacheExe) {
            $adapterPath = Join-CrbPath $PSScriptRoot "pio_build_cache.py"
            if ([System.IO.File]::Exists($adapterPath)) {
                $preEntry = "pre:$adapterPath"
                $existingScripts = [Environment]::GetEnvironmentVariable("PLATFORMIO_EXTRA_SCRIPTS")
                $envOverrides["PLATFORMIO_EXTRA_SCRIPTS"] = Get-MergedPlatformIoExtraScripts `
                    -ExistingValue $existingScripts `
                    -PreScriptEntry $preEntry
            }
        }
    }

    $slowDepsFetch = $false
    if (($null -ne $depsPool) -and ($null -ne $depsPool.PSObject.Properties["PopulatedNow"]) -and $depsPool.PopulatedNow -and ($depsPool.PopulateSeconds -gt 15.0)) {
        $slowDepsFetch = $true
    }

    return [pscustomobject]@{
        Context         = $ctx
        StackInfo       = $stackObj
        Stack           = $stackObj.Stack
        RamConfig       = $ramCfg
        IsDormant       = $false
        IsOverride      = $ramCfg.IsOverride
        State           = $ramCfg.State
        BlockingReason  = $null
        UsingRamDisk    = $true
        RamDiskRoot     = $normRam
        RamBuildRoot    = $jRes.RamBuildRoot
        JunctionedDirs  = $finalJunctionedDirs
        SkippedDirs     = $finalSkippedDirs
        EnvOverrides    = $envOverrides
        CcacheExe       = $ccacheExe
        CcacheEnabled   = (-not $effectiveNoCache)
        CcacheMaxSizeMB = $effectiveCcacheMaxSizeMB
        DepsPool        = $depsPool
        MemWarmup       = $warmupRes
        VmWarmupEnabled = [bool]$ramCfg.VmWarmupEnabled
        SlowDepsFetch   = $slowDepsFetch
    }
}
