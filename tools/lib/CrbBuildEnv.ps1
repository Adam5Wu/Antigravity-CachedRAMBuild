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

function Ensure-GitExcludePattern {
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

    # Always skip non-Git folders so user folders stay clean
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
        Ensure-GitExcludePattern -GitCommonDir $ProjectContext.GitCommonDir -Pattern $script:ManualBuildReadmeExcludePattern | Out-Null
    }

    $normRam = Normalize-RamDiskRoot -RamDiskRoot $RamDiskRoot
    $ramBuildRoot = Get-ProjectRamBuildRoot -ProjectKey $ProjectContext.ProjectKey -RamDiskRoot $normRam
    $stackInfo = Get-ProjectPrimaryBuildStack -ProjectRoot $normProject
    $dirListText = ($dirs | ForEach-Object { "``$_``" }) -join ", "

    $invokeScript = Join-CrbPath $PluginToolsDir "Invoke-CachedBuild.ps1"
    $enterScript = Join-CrbPath $PluginToolsDir "Enter-BuildEnv.ps1"
    $manageScript = Join-CrbPath $PluginToolsDir "Manage-BuildRamDisk.ps1"

    $rawToolName = switch ($stackInfo.Stack) {
        "PlatformIO" { "``pio``" }
        "Cargo"      { "``cargo``" }
        "Meson"      { "``meson``" }
        "CMake"      { "``cmake``" }
        "PythonUv"   { "``uv``" }
        default      { "raw build tools" }
    }

    $interactiveExamples = switch ($stackInfo.Stack) {
        "PlatformIO" {
            if ($stackInfo.HasFilesystem) { "``pio run``, ``pio run -t buildfs``, etc." } else { "``pio run``, ``pio run -t clean``, etc." }
        }
        "Cargo"    { "``cargo build``, ``cargo test``, etc." }
        "Meson"    { "``meson compile -C builddir``, ``meson test -C builddir``, etc." }
        "CMake"    { "``cmake --build build``, ``ctest --test-dir build``, etc." }
        "PythonUv" {
            if ($stackInfo.HasPyprojectOrLock) { "``uv sync``, ``uv run pytest``, etc." } else { "``uv venv``, ``uv pip install -r requirements.txt``, etc." }
        }
        default    { "your build commands" }
    }

    $cmdLines = New-Object System.Collections.Generic.List[string]
    $extraStackNote = $null

    switch ($stackInfo.Stack) {
        "PlatformIO" {
            $cmdLines.Add("# Build firmware (heals $normRam junctions, pools lib_deps, enables ccache)")
            $cmdLines.Add("& `"$invokeScript`" -- pio run")
            if ($stackInfo.HasFilesystem) {
                $cmdLines.Add("")
                $cmdLines.Add("# Build LittleFS filesystem image")
                $cmdLines.Add("& `"$invokeScript`" -- pio run -t buildfs")
            }
            $cmdLines.Add("")
            $cmdLines.Add("# Clean build outputs (fullclean safely preserves ${normRam}\cache\deps\)")
            $cmdLines.Add("& `"$invokeScript`" -- pio run -t clean")
            $cmdLines.Add("& `"$invokeScript`" -- pio run -t fullclean")
            $cmdLines.Add("")
            $cmdLines.Add("# Refresh floating-branch lib_deps pool / bypass ccache for one run")
            $cmdLines.Add("& `"$invokeScript`" -RefreshDeps -- pio run")
            $cmdLines.Add("& `"$invokeScript`" -NoCache -- pio run")
            $extraStackNote = '*(When flashing via `upload` / `uploadfs`, pass `--disable-auto-clean` so PlatformIO does not wipe `.pio\build\` before flashing.)*'
        }
        "Cargo" {
            $cmdLines.Add("# Build, test, and clean (heals $normRam junctions and uses sccache if installed)")
            $cmdLines.Add("& `"$invokeScript`" -- cargo build")
            $cmdLines.Add("& `"$invokeScript`" -- cargo test")
            $cmdLines.Add("& `"$invokeScript`" -- cargo clean")
        }
        "Meson" {
            $cmdLines.Add("# Configure, compile, and test (heals $normRam junctions and enables ccache)")
            $cmdLines.Add("& `"$invokeScript`" -- meson setup builddir")
            $cmdLines.Add("& `"$invokeScript`" -- meson compile -C builddir")
            $cmdLines.Add("& `"$invokeScript`" -- meson test -C builddir")
        }
        "CMake" {
            $cmdLines.Add("# Configure, build, and test (heals $normRam junctions and enables ccache)")
            $cmdLines.Add("& `"$invokeScript`" -- cmake -B build")
            $cmdLines.Add("& `"$invokeScript`" -- cmake --build build")
            $cmdLines.Add("& `"$invokeScript`" -- ctest --test-dir build")
        }
        "PythonUv" {
            if ($stackInfo.HasPyprojectOrLock) {
                $cmdLines.Add("# Sync virtualenv onto $normRam and run tests")
                $cmdLines.Add("& `"$invokeScript`" -- uv sync")
                $cmdLines.Add("& `"$invokeScript`" -- uv run pytest")
            }
            else {
                $cmdLines.Add("# Create virtualenv on $normRam and install requirements")
                $cmdLines.Add("& `"$invokeScript`" -- uv venv")
                $cmdLines.Add("& `"$invokeScript`" -- uv pip install -r requirements.txt")
            }
        }
        default {
            $cmdLines.Add("# Run your project build inside the RAMDisk-backed build environment (redirected: $($dirs -join ', '))")
            $cmdLines.Add("& `"$invokeScript`" -- <build-command>")
        }
    }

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
    [void]$sb.AppendLine("- **Always build via the wrappers (especially after reboot)**: Do not run raw $rawToolName directly after a reboot before the junction target is recreated, and never run raw ``git worktree remove`` or PowerShell 5.1 ``Remove-Item`` on junctions.")
    [void]$sb.AppendLine("- **Missing ``$normRam`` guard**: Wrappers fail fast if ``$normRam`` is unmounted. Pass ``-AllowSsdFallback`` only if you intentionally want an SSD build.")
    [void]$sb.AppendLine("- **VM Dynamic Memory warm-up**: ``Invoke-CachedBuild.ps1`` automatically warms up Hyper-V Dynamic Memory when enabled and free commit drops below threshold (auto-skipped for ``clean``/``upload``; pass ``-SkipMemWarmup`` to bypass).")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("## Idiomatic Commands ($($stackInfo.DisplayName))")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("Run from this project root in PowerShell:")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine('```powershell')
    foreach ($cl in $cmdLines) {
        [void]$sb.AppendLine($cl)
    }
    [void]$sb.AppendLine('```')
    if ($extraStackNote) {
        [void]$sb.AppendLine("")
        [void]$sb.AppendLine($extraStackNote)
    }
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine("## Interactive Shell Session (Multiple Commands)")
    [void]$sb.AppendLine("")
    [void]$sb.AppendLine('```powershell')
    [void]$sb.AppendLine(". `"$enterScript`"")
    [void]$sb.AppendLine('# Optional: pre-warm Hyper-V Dynamic Memory if enabled')
    [void]$sb.AppendLine('Invoke-VmMemoryWarmup')
    [void]$sb.AppendLine("# Run $interactiveExamples directly")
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

function Apply-CrbEnvOverrides {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [System.Collections.IDictionary]$EnvOverrides = $null
    )

    if ($null -eq $EnvOverrides) {
        return
    }

    foreach ($kv in $EnvOverrides.GetEnumerator()) {
        $kStr = [string]$kv.Key
        if ($null -eq $kv.Value) {
            Remove-Item -LiteralPath "Env:\$kStr" -ErrorAction SilentlyContinue
        }
        else {
            Set-Item -LiteralPath "Env:\$kStr" -Value ([string]$kv.Value)
        }
    }
}

function Restore-CrbEnvSnapshot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [System.Collections.IDictionary]$SavedEnv = $null
    )

    if ($null -eq $SavedEnv) {
        return
    }

    foreach ($kv in $SavedEnv.GetEnumerator()) {
        $kStr = [string]$kv.Key
        if ($null -eq $kv.Value) {
            Remove-Item -LiteralPath "Env:\$kStr" -ErrorAction SilentlyContinue
        }
        else {
            Set-Item -LiteralPath "Env:\$kStr" -Value ([string]$kv.Value)
        }
    }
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

    # Ensure sibling build-env libraries are available even if caller only loaded _RamBuildCommon.ps1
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
    $effectiveLowSpaceWarnMB = if ($ramCfg.LowSpaceWarnMB -gt 0) { [int]$ramCfg.LowSpaceWarnMB } else { 0 }
    $effectiveNoCache = [bool]$NoCache -or (-not [bool]$ramCfg.CcacheEnabled)
    $extraDefaults = @($ramCfg.ExtraDefaultBuildDirs)
    Assert-SafeBuildDirs -BuildDirs $BuildDirs -ExtraDefaultBuildDirs $extraDefaults -ProjectContext $ctx
    $candidateDirs = @($BuildDirs) + $extraDefaults

    $toolsDir = Split-Path -Parent $PSScriptRoot

    # 1. Dormant mode: clean SSD pass-through, skip VM warm-up, warn if dangling RAMDisk junctions exist
    if ($ramCfg.IsDormant) {
        $dangling = @(Get-ProjectDanglingRamJunctions -ProjectContext $ctx -CandidateRelDirs $candidateDirs)
        if ($dangling.Count -gt 0) {
            $relList = ($dangling | ForEach-Object { $_.RelativePath }) -join ", "
            Write-Warning "Detected dangling RAMDisk junction(s) in '$($ctx.ProjectRoot)' ($relList) while plugin is Dormant. Run 'Manage-BuildRamDisk.ps1 -Detach -ProjectPath `"$($ctx.ProjectRoot)`"' to unlink them."
        }

        $dormantOverrides = if ($effectiveNoCache) { Get-NoCacheEnvOverrides } else { @{} }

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
            EnvOverrides    = $dormantOverrides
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

        $fallbackOverrides = if ($effectiveNoCache) { Get-NoCacheEnvOverrides } else { @{} }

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
            EnvOverrides    = $fallbackOverrides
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

    # Heal any dangling ad-hoc junctions matching ExtraDefaultBuildDirs as well
    [string[]]$finalJunctionedDirs = Heal-ProjectDanglingJunctions `
        -ProjectContext $ctx `
        -RamDiskRoot $normRam `
        -CandidateRelDirs $candidateDirs `
        -InitialJunctionedDirs @($jRes.JunctionedDirs)
    [string[]]$finalSkippedDirs = [string[]]@($jRes.SkippedDirs)

    if ($ramCfg.GenerateManualReadme) {
        Write-ProjectManualBuildReadme `
            -ProjectContext $ctx `
            -RedirectedDirs $finalJunctionedDirs `
            -RamDiskRoot $normRam `
            -RamDiskAvailable $true `
            -PluginToolsDir $toolsDir | Out-Null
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
        "GOCACHE"                     = $goCacheDir
    }

    $ccacheExe = $null
    if ($effectiveNoCache) {
        $envOverrides["CCACHE_DISABLE"] = "1"
        $envOverrides["RUSTC_WRAPPER"] = $null
        $envOverrides["SCCACHE_DIR"] = $null
    }
    else {
        $envOverrides["CCACHE_DISABLE"] = $null
        $envOverrides["SCCACHE_DIR"] = $sccacheDir
        $ccacheExe = Get-CrbCcachePath -ConfiguredPath $ramCfg.CcachePath
        if ($ccacheExe) {
            $envOverrides["CRB_CCACHE_EXE"]              = $ccacheExe
            $envOverrides["WIN11DEV_CCACHE_EXE"]         = $ccacheExe
            $envOverrides["CMAKE_C_COMPILER_LAUNCHER"]   = $ccacheExe
            $envOverrides["CMAKE_CXX_COMPILER_LAUNCHER"] = $ccacheExe
            $envOverrides["IDF_CCACHE_ENABLE"]           = "1"
        }
        if (Get-Command "sccache" -ErrorAction SilentlyContinue) {
            $envOverrides["RUSTC_WRAPPER"] = "sccache"
        }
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
            $adapterPath = Join-CrbPath $toolsDir "pio_build_cache.py"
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
