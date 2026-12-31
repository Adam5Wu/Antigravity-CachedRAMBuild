#Requires -Version 5.1
Set-StrictMode -Version Latest

# ==============================================================================
# Manual Build Guide & Unified Build Environment Preparation
# ==============================================================================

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

function Get-ManualBuildStackSnippets {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$StackInfo,

        [Parameter(Mandatory = $true)]
        [string]$NormRam,

        [Parameter(Mandatory = $true)]
        [string]$InvokeScript,

        [Parameter(Mandatory = $true)]
        [string[]]$RedirectedDirs
    )

    $escapedInvoke = $InvokeScript.Replace("'", "''")

    $rawToolName = switch ($StackInfo.Stack) {
        "PlatformIO" { "``pio``" }
        "Cargo"      { "``cargo``" }
        "Meson"      { "``meson``" }
        "CMake"      { "``cmake``" }
        "PythonUv"   { "``uv``" }
        default      { "raw build tools" }
    }

    $interactiveExamples = switch ($StackInfo.Stack) {
        "PlatformIO" {
            if ($StackInfo.HasFilesystem) { "``pio run``, ``pio run -t buildfs``, etc." } else { "``pio run``, ``pio run -t clean``, etc." }
        }
        "Cargo"    { "``cargo build``, ``cargo test``, etc." }
        "Meson"    { "``meson compile -C builddir``, ``meson test -C builddir``, etc." }
        "CMake"    { "``cmake --build build``, ``ctest --test-dir build``, etc." }
        "PythonUv" {
            if ($StackInfo.HasPyprojectOrLock) { "``uv sync``, ``uv run pytest``, etc." } else { "``uv venv``, ``uv pip install -r requirements.txt``, etc." }
        }
        default    { "your build commands" }
    }

    $cmdLines = New-Object System.Collections.Generic.List[string]
    $extraStackNote = $null

    switch ($StackInfo.Stack) {
        "PlatformIO" {
            $cmdLines.Add("# Build firmware (heals $NormRam junctions, pools lib_deps, enables ccache)")
            $cmdLines.Add("& '$escapedInvoke' -- pio run")
            if ($StackInfo.HasFilesystem) {
                $cmdLines.Add("")
                $cmdLines.Add("# Build LittleFS filesystem image")
                $cmdLines.Add("& '$escapedInvoke' -- pio run -t buildfs")
            }
            $cmdLines.Add("")
            $cmdLines.Add("# Clean build outputs (fullclean safely preserves ${NormRam}\cache\deps\)")
            $cmdLines.Add("& '$escapedInvoke' -- pio run -t clean")
            $cmdLines.Add("& '$escapedInvoke' -- pio run -t fullclean")
            $cmdLines.Add("")
            $cmdLines.Add("# Refresh floating-branch lib_deps pool / bypass ccache for one run")
            $cmdLines.Add("& '$escapedInvoke' -RefreshDeps -- pio run")
            $cmdLines.Add("& '$escapedInvoke' -NoCache -- pio run")
            $extraStackNote = '*(When flashing via `upload` / `uploadfs`, pass `--disable-auto-clean` so PlatformIO does not wipe `.pio\build\` before flashing.)*'
        }
        "Cargo" {
            $cmdLines.Add("# Build, test, and clean (heals $NormRam junctions and uses sccache if installed)")
            $cmdLines.Add("& '$escapedInvoke' -- cargo build")
            $cmdLines.Add("& '$escapedInvoke' -- cargo test")
            $cmdLines.Add("& '$escapedInvoke' -- cargo clean")
        }
        "Meson" {
            $cmdLines.Add("# Configure, compile, and test (heals $NormRam junctions and enables ccache)")
            $cmdLines.Add("& '$escapedInvoke' -- meson setup builddir")
            $cmdLines.Add("& '$escapedInvoke' -- meson compile -C builddir")
            $cmdLines.Add("& '$escapedInvoke' -- meson test -C builddir")
        }
        "CMake" {
            $cmdLines.Add("# Configure, build, and test (heals $NormRam junctions and enables ccache)")
            $cmdLines.Add("& '$escapedInvoke' -- cmake -B build")
            $cmdLines.Add("& '$escapedInvoke' -- cmake --build build")
            $cmdLines.Add("& '$escapedInvoke' -- ctest --test-dir build")
        }
        "PythonUv" {
            if ($StackInfo.HasPyprojectOrLock) {
                $cmdLines.Add("# Sync virtualenv onto $NormRam and run tests")
                $cmdLines.Add("& '$escapedInvoke' -- uv sync")
                $cmdLines.Add("& '$escapedInvoke' -- uv run pytest")
            }
            else {
                $cmdLines.Add("# Create virtualenv on $NormRam and install requirements")
                $cmdLines.Add("& '$escapedInvoke' -- uv venv")
                $cmdLines.Add("& '$escapedInvoke' -- uv pip install -r requirements.txt")
            }
        }
        default {
            $cmdLines.Add("# Run your project build inside the RAMDisk-backed build environment (redirected: $($RedirectedDirs -join ', '))")
            $cmdLines.Add("& '$escapedInvoke' -- <build-command>")
        }
    }

    return [pscustomobject]@{
        RawToolName         = $rawToolName
        InteractiveExamples = $interactiveExamples
        CommandLines        = @($cmdLines.ToArray())
        ExtraStackNote      = $extraStackNote
    }
}

function Write-ProjectManualBuildGuide {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$ProjectContext,

        [Parameter(Mandatory = $false)]
        [string[]]$RedirectedDirs = @(),

        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot,

        [Parameter(Mandatory = $false)]
        [string]$PluginToolsDir = (Split-Path -Parent $PSScriptRoot)
    )

    $normProject = Resolve-NormalizedPath -Path $ProjectContext.ProjectRoot
    $dirs = @($RedirectedDirs | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    if ($dirs.Count -eq 0) {
        return $false
    }

    $normRam = Resolve-RamDiskRoot -RamDiskRoot $RamDiskRoot
    $ramBuildRoot = Get-ProjectRamBuildRoot -ProjectKey $ProjectContext.ProjectKey -RamDiskRoot $normRam
    if (-not (Test-AgyTestDirectoryNonReparse -Path $ramBuildRoot -RequireExists)) {
        Write-Warning "Skipping manual build guide: RAMDisk build root '$ramBuildRoot' does not exist or is a reparse point."
        return $false
    }

    $guidePath = Join-CrbPath $ramBuildRoot $script:ManualBuildGuideName
    $guideBlocked = $false
    try {
        $guideAttrs = [System.IO.File]::GetAttributes($guidePath)
        if ((($guideAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) -or
            (($guideAttrs -band [System.IO.FileAttributes]::Directory) -ne 0)) {
            $guideBlocked = $true
        }
    }
    catch [System.IO.FileNotFoundException], [System.IO.DirectoryNotFoundException] {
        $guideBlocked = $false
    }
    catch {
        $guideBlocked = $true
    }
    if ($guideBlocked) {
        Write-Warning "Refusing to overwrite non-regular or reparse-point guide '$guidePath'."
        return $false
    }

    $stackInfo = Get-ProjectPrimaryBuildStack -ProjectRoot $normProject
    $dirListText = ($dirs | ForEach-Object { "``$_``" }) -join ", "

    $invokeScript = Join-CrbPath $PluginToolsDir "Invoke-CachedBuild.ps1"
    $enterScript = Join-CrbPath $PluginToolsDir "Enter-BuildEnv.ps1"
    $manageScript = Join-CrbPath $PluginToolsDir "Manage-BuildRamDisk.ps1"
    $escapedProjectRoot = $normProject.Replace("'", "''")
    $escapedEnterScript = $enterScript.Replace("'", "''")
    $escapedManageScript = $manageScript.Replace("'", "''")
    $snippets = Get-ManualBuildStackSnippets -StackInfo $stackInfo -NormRam $normRam -InvokeScript $invokeScript -RedirectedDirs $dirs

    $titleTarget = if (-not [string]::IsNullOrWhiteSpace([string]$ProjectContext.WorktreeId)) {
        "``$($ProjectContext.Name)`` / ``$($ProjectContext.WorktreeId)``"
    }
    else {
        "``$($ProjectContext.Name)``"
    }

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("# Manual Build Guide ($titleTarget)")
    [void]$sb.AppendLine("")
    if ($ProjectContext.IsGit) {
        [void]$sb.AppendLine("> Auto-generated inside RAMDisk build storage (``$ramBuildRoot``) for this Git project. No files are written to your source working tree.")
    }
    else {
        [void]$sb.AppendLine("> Auto-generated inside RAMDisk build storage (``$ramBuildRoot``) for this project folder. No files are written to your source directory.")
    }
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("## Key Nuances")
    [void]$sb.AppendLine("- **Source on Disk, builds on RAMDisk (``$normRam``)**: Redirected dir(s) ($dirListText) are NTFS junctions into ``$ramBuildRoot``. Uncommitted source edits stay durable on disk; build outputs clear on reboot and self-heal on demand when you build via the wrappers below.")
    $cleanupWarning = if ($ProjectContext.IsGit) {
        "never run raw ``git worktree remove`` or PowerShell 5.1 ``Remove-Item`` on junctions"
    }
    else {
        "never run raw PowerShell 5.1 ``Remove-Item`` on junctions"
    }
    [void]$sb.AppendLine("- **Always build via the wrappers (especially after reboot)**: Do not run raw $($snippets.RawToolName) directly after a reboot before the junction target is recreated, and $cleanupWarning.")
    [void]$sb.AppendLine("- **Missing ``$normRam`` guard**: Wrappers fail fast if ``$normRam`` is unmounted. Pass ``-AllowDiskFallback`` only if you intentionally want a disk build.")
    [void]$sb.AppendLine("- **VM Dynamic Memory warm-up**: ``Invoke-CachedBuild.ps1`` automatically warms up Hyper-V Dynamic Memory when enabled and free commit drops below threshold (auto-skipped for ``clean``/``upload``; pass ``-SkipMemWarmup`` to bypass).")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("## Idiomatic Commands ($($stackInfo.DisplayName))")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("This guide is stored under ``$ramBuildRoot``. Change to your project root (``$normProject``) and run in PowerShell:")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine('```powershell')
    [void]$sb.AppendLine("Set-Location -LiteralPath '$escapedProjectRoot'")
    foreach ($cl in $snippets.CommandLines) {
        [void]$sb.AppendLine($cl)
    }
    [void]$sb.AppendLine('```')
    if ($snippets.ExtraStackNote) {
        [void]$sb.AppendLine("")
        [void]$sb.AppendLine($snippets.ExtraStackNote)
    }
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("## Interactive Shell Session (Multiple Commands)")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine('```powershell')
    [void]$sb.AppendLine("Set-Location -LiteralPath '$escapedProjectRoot'")
    [void]$sb.AppendLine(". '$escapedEnterScript'")
    [void]$sb.AppendLine('# Optional: pre-warm Hyper-V Dynamic Memory if enabled')
    [void]$sb.AppendLine('Invoke-VmMemoryWarmup')
    [void]$sb.AppendLine("# Run $($snippets.InteractiveExamples) directly")
    [void]$sb.AppendLine('Exit-BuildEnv')
    [void]$sb.AppendLine('```')
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("## Manual Cleanup & Rollback")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine('```powershell')
    [void]$sb.AppendLine("Set-Location -LiteralPath '$escapedProjectRoot'")
    [void]$sb.AppendLine('# Detach RAMDisk junctions (rollback to local disk builds; preserves source files)')
    [void]$sb.AppendLine("& '$escapedManageScript' -Detach -ProjectPath '.'")
    [void]$sb.AppendLine('```')

    $content = $sb.ToString() -replace "`r`n", "`n"
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    if ([System.IO.File]::Exists($guidePath)) {
        try {
            $existing = [System.IO.File]::ReadAllText($guidePath, $utf8NoBom)
            if ($existing -ceq $content) {
                return $true
            }
        }
        catch {}
    }

    Write-TextFileAtomicUtf8NoBom -Path $guidePath -Content $content
    return $true
}

# ==============================================================================
# Shared Process Environment Snapshot / Override / Restore Helpers
# ==============================================================================

function Save-CrbEnvSnapshot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [System.Collections.IDictionary]$EnvOverrides = $null
    )

    $saved = @{}
    if ($null -eq $EnvOverrides) {
        return $saved
    }

    foreach ($key in $EnvOverrides.Keys) {
        $kStr = [string]$key
        if (Test-Path -LiteralPath "Env:\$kStr") {
            $saved[$kStr] = (Get-Item -LiteralPath "Env:\$kStr").Value
        }
        else {
            $saved[$kStr] = $null
        }
    }
    return $saved
}

function Set-CrbEnvDictionary {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [System.Collections.IDictionary]$Values = $null
    )

    if ($null -eq $Values) {
        return
    }

    foreach ($kv in $Values.GetEnumerator()) {
        $kStr = [string]$kv.Key
        if ($null -eq $kv.Value) {
            Remove-Item -LiteralPath "Env:\$kStr" -ErrorAction SilentlyContinue
        }
        else {
            Set-Item -LiteralPath "Env:\$kStr" -Value ([string]$kv.Value)
        }
    }
}

function Set-CrbEnvOverrides {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [System.Collections.IDictionary]$EnvOverrides = $null
    )

    Set-CrbEnvDictionary -Values $EnvOverrides
}
New-Alias -Name Apply-CrbEnvOverrides -Value Set-CrbEnvOverrides -Force

function Restore-CrbEnvSnapshot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [System.Collections.IDictionary]$SavedEnv = $null
    )

    Set-CrbEnvDictionary -Values $SavedEnv
}

function Get-NoCacheEnvOverrides {
    [CmdletBinding()]
    param()

    return [ordered]@{
        "CCACHE_DISABLE" = "1"
        "RUSTC_WRAPPER"  = $null
        "SCCACHE_DIR"    = $null
    }
}

function New-CrbBuildEnvResult {
    [CmdletBinding()]
    param(
        [psobject]$Context,
        [psobject]$StackInfo,
        [psobject]$RamConfig,
        [bool]$IsDormant,
        [bool]$UsingRamDisk,
        [string]$RamDiskRoot,
        [string]$RamBuildRoot,
        [string[]]$JunctionedDirs = @(),
        [string[]]$SkippedDirs = @(),
        [System.Collections.IDictionary]$EnvOverrides = @{},
        [string]$CcacheExe = $null,
        [bool]$CcacheEnabled = $false,
        [int]$CcacheMaxSizeMB = 2048,
        [object]$DepsPool = $null,
        [object]$MemWarmup = $null,
        [bool]$SlowDepsFetch = $false
    )

    return [pscustomobject]@{
        Context         = $Context
        StackInfo       = $StackInfo
        Stack           = $StackInfo.Stack
        RamConfig       = $RamConfig
        IsDormant       = $IsDormant
        IsOverride      = $RamConfig.IsOverride
        State           = $RamConfig.State
        BlockingReason  = if ($IsDormant) { $null } else { $RamConfig.BlockingReason }
        UsingRamDisk    = $UsingRamDisk
        RamDiskRoot     = $RamDiskRoot
        RamBuildRoot    = $RamBuildRoot
        JunctionedDirs  = $JunctionedDirs
        SkippedDirs     = $SkippedDirs
        EnvOverrides    = $EnvOverrides
        CcacheExe       = $CcacheExe
        CcacheEnabled   = $CcacheEnabled
        CcacheMaxSizeMB = $CcacheMaxSizeMB
        DepsPool        = $DepsPool
        MemWarmup       = $MemWarmup
        VmWarmupEnabled = if ($IsDormant) { $false } else { [bool]$RamConfig.VmWarmupEnabled }
        SlowDepsFetch   = $SlowDepsFetch
    }
}

function New-CrbRamDiskEnvOverrides {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$NormRam,

        [Parameter(Mandatory = $true)]
        [string]$ProjectRoot,

        [Parameter(Mandatory = $true)]
        [int]$CcacheMaxSizeMB,

        [Parameter(Mandatory = $true)]
        [bool]$NoCache,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$ConfiguredCcachePath = "",

        [Parameter(Mandatory = $true)]
        [string]$ToolsDir
    )

    $ramTemp = Get-CrbUserTempDir -RamDiskRoot $NormRam
    $ccacheDir = Join-CrbPath $NormRam "cache\ccache"
    $ccacheTemp = Join-CrbPath $ramTemp "ccache"
    foreach ($td in @($ramTemp, $ccacheTemp)) {
        if (-not [System.IO.Directory]::Exists($td)) {
            [System.IO.Directory]::CreateDirectory($td) | Out-Null
        }
    }
    $sccacheDir = Join-CrbPath $NormRam "cache\sccache"
    $goCacheDir = Join-CrbPath $NormRam "cache\go-build"

    $envOverrides = [ordered]@{
        "TEMP"                        = $ramTemp
        "TMP"                         = $ramTemp
        "CCACHE_DIR"                  = $ccacheDir
        "CCACHE_TEMPDIR"              = $ccacheTemp
        "CCACHE_MAXSIZE"              = "${CcacheMaxSizeMB}Mi"
        "CCACHE_BASEDIR"              = $ProjectRoot
        "CCACHE_NOHASHDIR"            = "1"
        "CCACHE_RESPONSE_FILE_FORMAT" = "posix"
        "CCACHE_SLOPPINESS"           = "pch_defines,include_file_mtime,include_file_ctime"
        "UV_LINK_MODE"                = "copy"
        "GOCACHE"                     = $goCacheDir
    }

    $ccacheExe = $null
    if ($NoCache) {
        $envOverrides["CCACHE_DISABLE"] = "1"
        $envOverrides["RUSTC_WRAPPER"] = $null
        $envOverrides["SCCACHE_DIR"] = $null
    }
    else {
        $envOverrides["CCACHE_DISABLE"] = $null
        $envOverrides["SCCACHE_DIR"] = $sccacheDir
        $ccacheExe = Get-CrbCcachePath -ConfiguredPath $ConfiguredCcachePath
        if ($ccacheExe) {
            $envOverrides["CRB_CCACHE_EXE"]              = $ccacheExe
            $envOverrides["CMAKE_C_COMPILER_LAUNCHER"]   = $ccacheExe
            $envOverrides["CMAKE_CXX_COMPILER_LAUNCHER"] = $ccacheExe
            $envOverrides["IDF_CCACHE_ENABLE"]           = "1"
        }
        if (Get-Command "sccache" -ErrorAction SilentlyContinue) {
            $envOverrides["RUSTC_WRAPPER"] = "sccache"
        }
    }

    $pioIni = Join-CrbPath $ProjectRoot "platformio.ini"
    if ([System.IO.File]::Exists($pioIni) -and (-not $NoCache) -and $ccacheExe) {
        $adapterPath = Join-CrbPath $ToolsDir "pio_build_cache.py"
        if ([System.IO.File]::Exists($adapterPath)) {
            $preEntry = "pre:$adapterPath"
            $existingScripts = [Environment]::GetEnvironmentVariable("PLATFORMIO_EXTRA_SCRIPTS")
            $envOverrides["PLATFORMIO_EXTRA_SCRIPTS"] = Get-MergedPlatformIoExtraScripts `
                -ExistingValue $existingScripts `
                -PreScriptEntry $preEntry
        }
    }

    return [pscustomobject]@{
        EnvOverrides = $envOverrides
        CcacheExe    = $ccacheExe
    }
}

function Resolve-CrbNonActiveBuildEnv {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][psobject]$ProjectContext,
        [Parameter(Mandatory = $true)][psobject]$StackInfo,
        [Parameter(Mandatory = $true)][psobject]$RamConfig,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][AllowNull()][string[]]$CandidateDirs,
        [Parameter(Mandatory = $true)][Alias('AllowSsdFallback')][bool]$AllowDiskFallback,
        [Parameter(Mandatory = $true)][bool]$EffectiveNoCache,
        [Parameter(Mandatory = $true)][bool]$WarmupVmMemory,
        [Parameter(Mandatory = $true)][int]$MinMB,
        [Parameter(Mandatory = $true)][int]$TargetMB,
        [Parameter(Mandatory = $true)][int]$CcacheMaxSizeMB
    )

    $envOverrides = if ($EffectiveNoCache) { Get-NoCacheEnvOverrides } else { @{} }
    if ($RamConfig.IsDormant) {
        $dangling = @(Get-ProjectDanglingRamJunctions -ProjectContext $ProjectContext -CandidateRelDirs $CandidateDirs)
        if ($dangling.Count -gt 0) {
            $relList = ($dangling | ForEach-Object { $_.RelativePath }) -join ", "
            Write-Warning "Detected dangling RAMDisk junction(s) in '$($ProjectContext.ProjectRoot)' ($relList) while plugin is Dormant. Run 'Manage-BuildRamDisk.ps1 -Detach -ProjectPath `"$($ProjectContext.ProjectRoot)`"' to unlink them."
        }
        return (New-CrbBuildEnvResult -Context $ProjectContext -StackInfo $StackInfo -RamConfig $RamConfig -IsDormant $true -UsingRamDisk $false -RamDiskRoot $null -RamBuildRoot $null -EnvOverrides $envOverrides -CcacheMaxSizeMB $CcacheMaxSizeMB)
    }

    if (-not $AllowDiskFallback) {
        throw "$($RamConfig.BlockingReason) Resolve via the Cached RAM Build side panel or pass -AllowDiskFallback explicitly to allow disk build writes."
    }
    Write-Warning "$($RamConfig.BlockingReason) Proceeding on disk (-AllowDiskFallback specified). RAMDisk redirection and pooled caching are disabled for this run."
    $dangling = @(Get-ProjectDanglingRamJunctions -ProjectContext $ProjectContext -CandidateRelDirs $CandidateDirs -RamDiskRoot ([string]$RamConfig.RamRoot))
    if ($dangling.Count -gt 0) {
        $relList = ($dangling | ForEach-Object { $_.RelativePath }) -join ", "
        Write-Warning "Detected dangling RAMDisk junction(s) in '$($ProjectContext.ProjectRoot)' ($relList). Run 'Manage-BuildRamDisk.ps1 -Detach -ProjectPath `"$($ProjectContext.ProjectRoot)`"' to unlink them before building on disk."
    }
    $warmupResFallback = if ($WarmupVmMemory -and $RamConfig.VmWarmupEnabled) {
        Invoke-CrbBuildVmWarmup -MinMB $MinMB -TargetMB $TargetMB
    } else { $null }
    return (New-CrbBuildEnvResult -Context $ProjectContext -StackInfo $StackInfo -RamConfig $RamConfig -IsDormant $false -UsingRamDisk $false -RamDiskRoot $RamConfig.RamRoot -RamBuildRoot $null -EnvOverrides $envOverrides -CcacheMaxSizeMB $CcacheMaxSizeMB -MemWarmup $warmupResFallback)
}

function Initialize-ProjectBuildEnv {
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
        [Alias('AllowSsdFallback')]
        [switch]$AllowDiskFallback,

        [Parameter(Mandatory = $false)]
        [switch]$NoCache,

        [Parameter(Mandatory = $false)]
        [switch]$RefreshDeps,

        [Parameter(Mandatory = $false)]
        [switch]$IsolatedDeps,

        [Parameter(Mandatory = $false)]
        [switch]$WarmupVmMemory,

        [Parameter(Mandatory = $false)]
        [Alias('MemWarmupTriggerMB')]
        [Nullable[int]]$MemWarmupMinMB = $null,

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

    if (-not (Test-Path -LiteralPath "Function:\Sync-PioLibDepsPool")) {
        $pioLib = Join-CrbPath $PSScriptRoot "CrbPioDeps.ps1"
        if ([System.IO.File]::Exists($pioLib)) { . $pioLib }
    }
    if (-not (Test-Path -LiteralPath "Function:\local:Invoke-CrbBuildVmWarmup")) {
        $vmLib = Join-CrbPath $PSScriptRoot "CrbVmWarmup.ps1"
        if ([System.IO.File]::Exists($vmLib)) { . $vmLib }
    }

    $ctx = if ($null -ne $ProjectContext) { $ProjectContext } else { Get-ProjectRamContext -Path $ProjectPath }
    $stackObj = if ($null -ne $StackInfo) { $StackInfo } else { Get-ProjectPrimaryBuildStack -ProjectRoot $ctx.ProjectRoot }
    $ramCfg = if ($null -ne $RamConfig) { $RamConfig } else { Resolve-ActiveRamConfig -RamDiskRoot $RamDiskRoot }

    $effectiveMinMB = if ($null -ne $MemWarmupMinMB) { [int]$MemWarmupMinMB } else { [int]$ramCfg.VmWarmupMinMB }
    $effectiveTargetMB = if ($null -ne $MemWarmupTargetMB) { [int]$MemWarmupTargetMB } else { [int]$ramCfg.VmWarmupTargetMB }
    $effectiveCcacheMaxSizeMB = if ($ramCfg.CcacheMaxSizeMB -gt 0) { [int]$ramCfg.CcacheMaxSizeMB } else { 2048 }
    $rawWarnPct = if ($null -ne $ramCfg.PSObject.Properties['LowSpaceWarnPct']) { [int]$ramCfg.LowSpaceWarnPct } else { 10 }
    $effectiveLowSpaceWarnPct = if ($rawWarnPct -ge 5 -and $rawWarnPct -le 20) { $rawWarnPct } else { 10 }
    $effectiveNoCache = [bool]$NoCache -or (-not [bool]$ramCfg.CcacheEnabled)
    $extraDefaults = @($ramCfg.ExtraDefaultBuildDirs)
    Assert-SafeBuildDirs -BuildDirs $BuildDirs -ExtraDefaultBuildDirs $extraDefaults -ProjectContext $ctx
    $candidateDirs = @($BuildDirs) + $extraDefaults
    $toolsDir = Split-Path -Parent $PSScriptRoot

    if ($ramCfg.IsDormant -or (-not $ramCfg.IsActive)) {
        return (Resolve-CrbNonActiveBuildEnv `
            -ProjectContext $ctx -StackInfo $stackObj -RamConfig $ramCfg -CandidateDirs $candidateDirs `
            -AllowDiskFallback:([bool]$AllowDiskFallback) -EffectiveNoCache $effectiveNoCache `
            -WarmupVmMemory:([bool]$WarmupVmMemory) -MinMB $effectiveMinMB -TargetMB $effectiveTargetMB `
            -CcacheMaxSizeMB $effectiveCcacheMaxSizeMB)
    }

    $normRam = $ramCfg.RamRoot
    $warmupRes = if ($WarmupVmMemory -and $ramCfg.VmWarmupEnabled) {
        Invoke-CrbBuildVmWarmup -MinMB $effectiveMinMB -TargetMB $effectiveTargetMB
    } else { $null }

    $freeBytes = Get-RamDiskFreeBytes -RamDiskRoot $normRam
    if ($null -ne $freeBytes) {
        $driveRootForWarn = if (-not [string]::IsNullOrWhiteSpace([string]$ramCfg.DriveRoot)) {
            [string]$ramCfg.DriveRoot
        }
        else {
            [System.IO.Path]::GetPathRoot($normRam)
        }
        if (-not [string]::IsNullOrWhiteSpace($driveRootForWarn)) {
            try {
                $driveInfoForWarn = New-Object System.IO.DriveInfo($driveRootForWarn)
                if ($driveInfoForWarn.IsReady -and ([int64]$driveInfoForWarn.TotalSize -gt 0)) {
                    $totalSizeBytes = [int64]$driveInfoForWarn.TotalSize
                    $minFreeBytes = [int64][math]::Ceiling([double]$totalSizeBytes * ($effectiveLowSpaceWarnPct / 100.0))
                    if ([int64]$freeBytes -lt $minFreeBytes) {
                        $freeMB = [math]::Round($freeBytes / 1MB, 0)
                        $freePct = [math]::Round(([double]$freeBytes / [double]$totalSizeBytes) * 100.0, 1)
                        Write-Warning "RAMDisk '$normRam' has only ${freeMB} MB free (${freePct}% free, < ${effectiveLowSpaceWarnPct}% threshold). Consider running 'Manage-BuildRamDisk.ps1 -Prune' or 'ccache -C' to reclaim space."
                    }
                }
            }
            catch {}
        }
    }

    Initialize-RamDiskBaseLayout -RamDiskRoot $normRam -CcacheMaxSizeMB $effectiveCcacheMaxSizeMB | Out-Null

    $jRes = Initialize-ProjectBuildJunctions `
        -ProjectContext $ctx `
        -RamDiskRoot $normRam `
        -BuildDirs $BuildDirs `
        -ExtraDefaultBuildDirs $extraDefaults

    [string[]]$finalJunctionedDirs = [string[]]@(Repair-ProjectDanglingJunctions `
        -ProjectContext $ctx `
        -RamDiskRoot $normRam `
        -CandidateRelDirs $candidateDirs `
        -InitialJunctionedDirs @($jRes.JunctionedDirs))
    [string[]]$finalSkippedDirs = [string[]]@($jRes.SkippedDirs)

    if ($finalJunctionedDirs.Count -gt 0) {
        Write-ProjectManualBuildGuide -ProjectContext $ctx -RedirectedDirs $finalJunctionedDirs -RamDiskRoot $normRam -PluginToolsDir $toolsDir | Out-Null
    }

    $envInfo = New-CrbRamDiskEnvOverrides -NormRam $normRam -ProjectRoot $ctx.ProjectRoot -CcacheMaxSizeMB $effectiveCcacheMaxSizeMB -NoCache $effectiveNoCache -ConfiguredCcachePath $ramCfg.CcachePath -ToolsDir $toolsDir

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
    }

    $slowDepsFetch = ($null -ne $depsPool) -and ($null -ne $depsPool.PSObject.Properties["PopulatedNow"]) -and $depsPool.PopulatedNow -and ($depsPool.PopulateSeconds -gt 15.0)
    return (New-CrbBuildEnvResult `
        -Context $ctx -StackInfo $stackObj -RamConfig $ramCfg -IsDormant $false -UsingRamDisk $true `
        -RamDiskRoot $normRam -RamBuildRoot $jRes.RamBuildRoot -JunctionedDirs $finalJunctionedDirs -SkippedDirs $finalSkippedDirs `
        -EnvOverrides $envInfo.EnvOverrides -CcacheExe $envInfo.CcacheExe -CcacheEnabled (-not $effectiveNoCache) `
        -CcacheMaxSizeMB $effectiveCcacheMaxSizeMB -DepsPool $depsPool -MemWarmup $warmupRes -SlowDepsFetch $slowDepsFetch)
}
New-Alias -Name Prepare-ProjectBuildEnv -Value Initialize-ProjectBuildEnv -Force
