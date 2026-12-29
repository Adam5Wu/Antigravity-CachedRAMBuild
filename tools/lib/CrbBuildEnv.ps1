#Requires -Version 5.1
Set-StrictMode -Version Latest

# ==============================================================================
# Git info/exclude, Manual Build Readme & Unified Build Environment Preparation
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

function Add-GitExcludePattern {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$GitCommonDir,

        [Parameter(Mandatory = $false)]
        [string]$Pattern = $script:ManualBuildReadmeExcludePattern
    )

    if ([string]::IsNullOrWhiteSpace($GitCommonDir) -or (-not [System.IO.Directory]::Exists($GitCommonDir))) {
        return $false
    }

    $infoDir = Join-CrbPath $GitCommonDir "info"
    if (-not [System.IO.Directory]::Exists($infoDir)) {
        [System.IO.Directory]::CreateDirectory($infoDir) | Out-Null
    }

    $excludePath = Join-CrbPath $infoDir "exclude"
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $existingText = ""
    if ([System.IO.File]::Exists($excludePath)) {
        $existingText = [System.IO.File]::ReadAllText($excludePath, $utf8NoBom)
        $lines = $existingText -split '\r?\n'
        foreach ($line in $lines) {
            if ($line.Trim() -ceq $Pattern) {
                return $false
            }
        }
    }

    $prefix = if (($existingText.Length -gt 0) -and (-not $existingText.EndsWith("`n"))) { "`n" } else { "" }
    $newText = $existingText + $prefix + $Pattern + "`n"
    if ($existingText -ceq $newText) {
        return $false
    }

    Write-TextFileAtomicUtf8NoBom -Path $excludePath -Content $newText
    return $true
}
New-Alias -Name Ensure-GitExcludePattern -Value Add-GitExcludePattern -Scope Global -Force

function Remove-ProjectManualBuildReadme {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectRoot
    )

    if ([string]::IsNullOrWhiteSpace($ProjectRoot)) {
        return $false
    }

    $readmePath = Join-CrbPath (Resolve-NormalizedPath -Path $ProjectRoot) $script:ManualBuildReadmeName
    if ([System.IO.File]::Exists($readmePath)) {
        [System.IO.File]::Delete($readmePath)
        return $true
    }
    return $false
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
            $cmdLines.Add("& `"$InvokeScript`" -- pio run")
            if ($StackInfo.HasFilesystem) {
                $cmdLines.Add("")
                $cmdLines.Add("# Build LittleFS filesystem image")
                $cmdLines.Add("& `"$InvokeScript`" -- pio run -t buildfs")
            }
            $cmdLines.Add("")
            $cmdLines.Add("# Clean build outputs (fullclean safely preserves ${NormRam}\cache\deps\)")
            $cmdLines.Add("& `"$InvokeScript`" -- pio run -t clean")
            $cmdLines.Add("& `"$InvokeScript`" -- pio run -t fullclean")
            $cmdLines.Add("")
            $cmdLines.Add("# Refresh floating-branch lib_deps pool / bypass ccache for one run")
            $cmdLines.Add("& `"$InvokeScript`" -RefreshDeps -- pio run")
            $cmdLines.Add("& `"$InvokeScript`" -NoCache -- pio run")
            $extraStackNote = '*(When flashing via `upload` / `uploadfs`, pass `--disable-auto-clean` so PlatformIO does not wipe `.pio\build\` before flashing.)*'
        }
        "Cargo" {
            $cmdLines.Add("# Build, test, and clean (heals $NormRam junctions and uses sccache if installed)")
            $cmdLines.Add("& `"$InvokeScript`" -- cargo build")
            $cmdLines.Add("& `"$InvokeScript`" -- cargo test")
            $cmdLines.Add("& `"$InvokeScript`" -- cargo clean")
        }
        "Meson" {
            $cmdLines.Add("# Configure, compile, and test (heals $NormRam junctions and enables ccache)")
            $cmdLines.Add("& `"$InvokeScript`" -- meson setup builddir")
            $cmdLines.Add("& `"$InvokeScript`" -- meson compile -C builddir")
            $cmdLines.Add("& `"$InvokeScript`" -- meson test -C builddir")
        }
        "CMake" {
            $cmdLines.Add("# Configure, build, and test (heals $NormRam junctions and enables ccache)")
            $cmdLines.Add("& `"$InvokeScript`" -- cmake -B build")
            $cmdLines.Add("& `"$InvokeScript`" -- cmake --build build")
            $cmdLines.Add("& `"$InvokeScript`" -- ctest --test-dir build")
        }
        "PythonUv" {
            if ($StackInfo.HasPyprojectOrLock) {
                $cmdLines.Add("# Sync virtualenv onto $NormRam and run tests")
                $cmdLines.Add("& `"$InvokeScript`" -- uv sync")
                $cmdLines.Add("& `"$InvokeScript`" -- uv run pytest")
            }
            else {
                $cmdLines.Add("# Create virtualenv on $NormRam and install requirements")
                $cmdLines.Add("& `"$InvokeScript`" -- uv venv")
                $cmdLines.Add("& `"$InvokeScript`" -- uv pip install -r requirements.txt")
            }
        }
        default {
            $cmdLines.Add("# Run your project build inside the RAMDisk-backed build environment (redirected: $($RedirectedDirs -join ', '))")
            $cmdLines.Add("& `"$InvokeScript`" -- <build-command>")
        }
    }

    return [pscustomobject]@{
        RawToolName         = $rawToolName
        InteractiveExamples = $interactiveExamples
        CommandLines        = @($cmdLines.ToArray())
        ExtraStackNote      = $extraStackNote
    }
}

function Write-ProjectManualBuildReadme {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$ProjectContext,

        [Parameter(Mandatory = $false)]
        [string[]]$RedirectedDirs = @(),

        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot,

        [Parameter(Mandatory = $false)]
        [bool]$RamDiskAvailable = $true,

        [Parameter(Mandatory = $false)]
        [string]$PluginToolsDir = (Split-Path -Parent $PSScriptRoot)
    )

    if (-not $ProjectContext.IsGit) {
        return $false
    }

    $normProject = Resolve-NormalizedPath -Path $ProjectContext.ProjectRoot
    $dirs = @($RedirectedDirs | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    if ($dirs.Count -eq 0) {
        Remove-ProjectManualBuildReadme -ProjectRoot $normProject | Out-Null
        return $false
    }

    if (-not [string]::IsNullOrWhiteSpace([string]$ProjectContext.GitCommonDir)) {
        Add-GitExcludePattern -GitCommonDir $ProjectContext.GitCommonDir -Pattern $script:ManualBuildReadmeExcludePattern | Out-Null
    }

    $normRam = Resolve-RamDiskRoot -RamDiskRoot $RamDiskRoot
    $ramBuildRoot = Get-ProjectRamBuildRoot -ProjectKey $ProjectContext.ProjectKey -RamDiskRoot $normRam
    $stackInfo = Get-ProjectPrimaryBuildStack -ProjectRoot $normProject
    $dirListText = ($dirs | ForEach-Object { "``$_``" }) -join ", "

    $invokeScript = Join-CrbPath $PluginToolsDir "Invoke-CachedBuild.ps1"
    $enterScript = Join-CrbPath $PluginToolsDir "Enter-BuildEnv.ps1"
    $manageScript = Join-CrbPath $PluginToolsDir "Manage-BuildRamDisk.ps1"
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
    [void]$sb.AppendLine("> Auto-generated for this RAMDisk-backed Git project (locally ignored via ``.git/info/exclude``; do not commit).")
    if (-not $RamDiskAvailable) {
        [void]$sb.AppendLine(">")
        [void]$sb.AppendLine("> **Note**: ``$normRam`` was not mounted when this guide was generated. Once ``$normRam`` is mounted, run ``& `"$manageScript`" -Attach -ProjectPath `".`"`` (or build via ``Invoke-CachedBuild.ps1``) to attach the build junctions.")
    }
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("## Key Nuances")
    [void]$sb.AppendLine("- **Source on SSD, builds on RAMDisk (``$normRam``)**: Redirected dir(s) ($dirListText) are NTFS junctions into ``$ramBuildRoot``. Uncommitted source edits stay durable on SSD; build outputs clear on reboot and self-heal on demand when you build via the wrappers below.")
    [void]$sb.AppendLine("- **Always build via the wrappers (especially after reboot)**: Do not run raw $($snippets.RawToolName) directly after a reboot before the junction target is recreated, and never run raw ``git worktree remove`` or PowerShell 5.1 ``Remove-Item`` on junctions.")
    [void]$sb.AppendLine("- **Missing ``$normRam`` guard**: Wrappers fail fast if ``$normRam`` is unmounted. Pass ``-AllowSsdFallback`` only if you intentionally want an SSD build.")
    [void]$sb.AppendLine("- **VM Dynamic Memory warm-up**: ``Invoke-CachedBuild.ps1`` automatically warms up Hyper-V Dynamic Memory when enabled and free commit drops below threshold (auto-skipped for ``clean``/``upload``; pass ``-SkipMemWarmup`` to bypass).")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("## Idiomatic Commands ($($stackInfo.DisplayName))")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("Run from this project root in PowerShell:")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine('```powershell')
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
    [void]$sb.AppendLine(". `"$enterScript`"")
    [void]$sb.AppendLine('# Optional: pre-warm Hyper-V Dynamic Memory if enabled')
    [void]$sb.AppendLine('Invoke-VmMemoryWarmup')
    [void]$sb.AppendLine("# Run $($snippets.InteractiveExamples) directly")
    [void]$sb.AppendLine('Exit-BuildEnv')
    [void]$sb.AppendLine('```')
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("## Manual Cleanup & Rollback")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine('```powershell')
    [void]$sb.AppendLine('# Detach RAMDisk junctions (rollback to local SSD builds; preserves source files)')
    [void]$sb.AppendLine("& `"$manageScript`" -Detach -ProjectPath `".`"")
    [void]$sb.AppendLine('```')

    $content = $sb.ToString() -replace "`r`n", "`n"
    $readmePath = Join-CrbPath $normProject $script:ManualBuildReadmeName
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    if ([System.IO.File]::Exists($readmePath)) {
        try {
            $existing = [System.IO.File]::ReadAllText($readmePath, $utf8NoBom)
            if ($existing -ceq $content) {
                return $true
            }
        }
        catch {}
    }

    Write-TextFileAtomicUtf8NoBom -Path $readmePath -Content $content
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
New-Alias -Name Apply-CrbEnvOverrides -Value Set-CrbEnvOverrides -Scope Global -Force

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
        [Parameter(Mandatory = $true)][bool]$AllowSsdFallback,
        [Parameter(Mandatory = $true)][bool]$EffectiveNoCache,
        [Parameter(Mandatory = $true)][bool]$WarmupVmMemory,
        [Parameter(Mandatory = $true)][int]$TriggerMB,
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

    if (-not $AllowSsdFallback) {
        throw "$($RamConfig.BlockingReason) Resolve via the Cached RAM Build side panel or pass -AllowSsdFallback explicitly to allow SSD build writes."
    }
    Write-Warning "$($RamConfig.BlockingReason) Proceeding on SSD (-AllowSsdFallback specified). RAMDisk redirection and pooled caching are disabled for this run."
    $dangling = @(Get-ProjectDanglingRamJunctions -ProjectContext $ProjectContext -CandidateRelDirs $CandidateDirs -RamDiskRoot ([string]$RamConfig.RamRoot))
    if ($dangling.Count -gt 0) {
        $relList = ($dangling | ForEach-Object { $_.RelativePath }) -join ", "
        Write-Warning "Detected dangling RAMDisk junction(s) in '$($ProjectContext.ProjectRoot)' ($relList). Run 'Manage-BuildRamDisk.ps1 -Detach -ProjectPath `"$($ProjectContext.ProjectRoot)`"' to unlink them before building on SSD."
    }
    $warmupResFallback = if ($WarmupVmMemory -and $RamConfig.VmWarmupEnabled) {
        Invoke-VmMemoryWarmup -TriggerMB $TriggerMB -TargetMB $TargetMB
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

    if (-not (Test-Path -LiteralPath "Function:\Sync-PioLibDepsPool")) {
        $pioLib = Join-CrbPath $PSScriptRoot "CrbPioDeps.ps1"
        if ([System.IO.File]::Exists($pioLib)) { . $pioLib }
    }
    if (-not (Test-Path -LiteralPath "Function:\Invoke-VmMemoryWarmup")) {
        $vmLib = Join-CrbPath $PSScriptRoot "CrbVmWarmup.ps1"
        if ([System.IO.File]::Exists($vmLib)) { . $vmLib }
    }

    $ctx = if ($null -ne $ProjectContext) { $ProjectContext } else { Get-ProjectRamContext -Path $ProjectPath }
    $stackObj = if ($null -ne $StackInfo) { $StackInfo } else { Get-ProjectPrimaryBuildStack -ProjectRoot $ctx.ProjectRoot }
    $ramCfg = if ($null -ne $RamConfig) { $RamConfig } else { Resolve-ActiveRamConfig -RamDiskRoot $RamDiskRoot }

    $effectiveTriggerMB = if ($null -ne $MemWarmupTriggerMB) { [int]$MemWarmupTriggerMB } else { [int]$ramCfg.VmWarmupTriggerMB }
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
            -AllowSsdFallback:([bool]$AllowSsdFallback) -EffectiveNoCache $effectiveNoCache `
            -WarmupVmMemory:([bool]$WarmupVmMemory) -TriggerMB $effectiveTriggerMB -TargetMB $effectiveTargetMB `
            -CcacheMaxSizeMB $effectiveCcacheMaxSizeMB)
    }

    $normRam = $ramCfg.RamRoot
    $warmupRes = if ($WarmupVmMemory -and $ramCfg.VmWarmupEnabled) {
        Invoke-VmMemoryWarmup -TriggerMB $effectiveTriggerMB -TargetMB $effectiveTargetMB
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

    [string[]]$finalJunctionedDirs = Repair-ProjectDanglingJunctions `
        -ProjectContext $ctx `
        -RamDiskRoot $normRam `
        -CandidateRelDirs $candidateDirs `
        -InitialJunctionedDirs @($jRes.JunctionedDirs)
    [string[]]$finalSkippedDirs = [string[]]@($jRes.SkippedDirs)

    if ($ramCfg.GenerateManualReadme) {
        Write-ProjectManualBuildReadme -ProjectContext $ctx -RedirectedDirs $finalJunctionedDirs -RamDiskRoot $normRam -RamDiskAvailable $true -PluginToolsDir $toolsDir | Out-Null
    }
    else {
        Remove-ProjectManualBuildReadme -ProjectRoot $ctx.ProjectRoot | Out-Null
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
New-Alias -Name Prepare-ProjectBuildEnv -Value Initialize-ProjectBuildEnv -Scope Global -Force
