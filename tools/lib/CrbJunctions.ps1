#Requires -Version 5.1
Set-StrictMode -Version Latest

# ==============================================================================
# Reparse-Safe NTFS Junction & Directory Tree Primitives
# ==============================================================================

function Test-PathEntryExists {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    try {
        [void][System.IO.File]::GetAttributes($Path)
        return $true
    }
    catch {
        return $false
    }
}

function Test-IsDirectoryJunction {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    try {
        $attrs = [System.IO.File]::GetAttributes($Path)
        $isDir = ($attrs -band [System.IO.FileAttributes]::Directory) -ne 0
        $isReparse = ($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0
        return ($isDir -and $isReparse)
    }
    catch {
        return $false
    }
}

function Get-JunctionTarget {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if (-not (Test-IsDirectoryJunction -Path $Path)) {
        return $null
    }

    try {
        $fullPath = Resolve-NormalizedPath -Path $Path
        $item = Get-Item -LiteralPath ("Microsoft.PowerShell.Core\FileSystem::$fullPath") -Force -ErrorAction Stop
        $rawTarget = $item.Target
        if ($rawTarget -is [System.Array]) {
            $rawTarget = if ($rawTarget.Count -gt 0) { [string]$rawTarget[0] } else { $null }
        }
        else {
            $rawTarget = [string]$rawTarget
        }
        if ([string]::IsNullOrWhiteSpace($rawTarget)) {
            return $null
        }
        $clean = $rawTarget -replace '^(\\\\\?\\|\\\?\?\\)', ''
        return Resolve-NormalizedPath -Path $clean
    }
    catch {
        return $null
    }
}

function New-DirectoryJunction {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [string]$Target
    )

    $fullLinkPath = Resolve-NormalizedPath -Path $Path
    $normTarget = Resolve-NormalizedPath -Path $Target
    $parentDir = [System.IO.Path]::GetDirectoryName($fullLinkPath)
    if (-not [string]::IsNullOrWhiteSpace($parentDir) -and (-not [System.IO.Directory]::Exists($parentDir))) {
        [System.IO.Directory]::CreateDirectory($parentDir) | Out-Null
    }
    if (-not [System.IO.Directory]::Exists($normTarget)) {
        [System.IO.Directory]::CreateDirectory($normTarget) | Out-Null
    }

    New-Item -ItemType Junction -Path ("Microsoft.PowerShell.Core\FileSystem::$fullLinkPath") -Target $normTarget | Out-Null
}

function Remove-DirectoryJunction {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if (-not (Test-PathEntryExists -Path $Path)) {
        return $false
    }
    if (-not (Test-IsDirectoryJunction -Path $Path)) {
        throw "Refusing to unlink '$Path': path is not a directory junction/reparse point."
    }

    # Always use .NET Directory.Delete($path, $false) -- PS 5.1 Remove-Item hangs on live non-empty junctions
    [System.IO.Directory]::Delete($Path, $false)
    return $true
}

function Remove-DirectoryTreeSafe {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if (-not (Test-PathEntryExists -Path $Path)) {
        return
    }

    if (Test-IsDirectoryJunction -Path $Path) {
        [System.IO.Directory]::Delete($Path, $false)
        return
    }

    $attrs = [System.IO.File]::GetAttributes($Path)
    if (($attrs -band [System.IO.FileAttributes]::Directory) -eq 0) {
        if (($attrs -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {
            [System.IO.File]::SetAttributes($Path, [System.IO.FileAttributes]::Normal)
        }
        [System.IO.File]::Delete($Path)
        return
    }

    $dirInfo = New-Object System.IO.DirectoryInfo($Path)

    foreach ($subDir in $dirInfo.GetDirectories()) {
        if (($subDir.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            [System.IO.Directory]::Delete($subDir.FullName, $false)
        }
        else {
            Remove-DirectoryTreeSafe -Path $subDir.FullName
        }
    }

    foreach ($file in $dirInfo.GetFiles()) {
        if (($file.Attributes -band ([System.IO.FileAttributes]::ReadOnly -bor [System.IO.FileAttributes]::Hidden -bor [System.IO.FileAttributes]::System)) -ne 0) {
            $file.Attributes = [System.IO.FileAttributes]::Normal
        }
        $file.Delete()
    }

    if (($dirInfo.Attributes -band [System.IO.FileAttributes]::ReadOnly) -ne 0) {
        $dirInfo.Attributes = [System.IO.FileAttributes]::Directory
    }
    [System.IO.Directory]::Delete($Path, $false)
}

function Get-DirectoryTreeBytesSafe {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    if (-not [System.IO.Directory]::Exists($Path)) {
        return [int64]0
    }
    if (Test-IsDirectoryJunction -Path $Path) {
        return [int64]0
    }

    [int64]$total = 0
    $stack = New-Object 'System.Collections.Generic.Stack[System.IO.DirectoryInfo]'
    $stack.Push((New-Object System.IO.DirectoryInfo($Path)))

    while ($stack.Count -gt 0) {
        $current = $stack.Pop()
        try {
            foreach ($f in $current.GetFiles()) {
                $total += $f.Length
            }
            foreach ($sub in $current.GetDirectories()) {
                if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
                    $stack.Push($sub)
                }
            }
        }
        catch {
            # Ignore transient/inaccessible files during live builds
        }
    }

    return $total
}

function Copy-DirectoryContentsRecursive {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$SourceDir,

        [Parameter(Mandatory = $true)]
        [string]$DestDir
    )

    if (-not [System.IO.Directory]::Exists($DestDir)) {
        [System.IO.Directory]::CreateDirectory($DestDir) | Out-Null
    }

    $srcInfo = New-Object System.IO.DirectoryInfo($SourceDir)
    foreach ($f in $srcInfo.GetFiles()) {
        $destFile = Join-CrbPath $DestDir $f.Name
        $f.CopyTo($destFile, $true) | Out-Null
    }
    foreach ($sub in $srcInfo.GetDirectories()) {
        if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            continue
        }
        Copy-DirectoryContentsRecursive -SourceDir $sub.FullName -DestDir (Join-CrbPath $DestDir $sub.Name)
    }
}

# ==============================================================================
# Project Junction Management & Dangling Healing
# ==============================================================================

function Heal-ProjectDanglingJunctions {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$ProjectContext,

        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot,

        [Parameter(Mandatory = $false)]
        [string[]]$CandidateRelDirs = @(),

        [Parameter(Mandatory = $false)]
        [string[]]$InitialJunctionedDirs = @()
    )

    $normProject = Resolve-NormalizedPath -Path $ProjectContext.ProjectRoot
    $normRam = Normalize-RamDiskRoot -RamDiskRoot $RamDiskRoot

    $junctionedList = New-Object System.Collections.Generic.List[string]
    $junctionedSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($jd in @($InitialJunctionedDirs)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$jd) -and $junctionedSet.Add([string]$jd)) {
            $junctionedList.Add([string]$jd)
        }
    }

    $existingRamJunctions = @(Find-ProjectRamJunctions `
        -ProjectRoot $normProject `
        -RamDiskRoot $normRam `
        -CandidateRelDirs $CandidateRelDirs `
        -ProjectContext $ProjectContext)

    foreach ($j in $existingRamJunctions) {
        if (-not $j.IsLive) {
            [System.IO.Directory]::CreateDirectory($j.Target) | Out-Null
        }
        if ($junctionedSet.Add($j.RelativePath)) {
            $junctionedList.Add($j.RelativePath)
        }
    }

    return [string[]]$junctionedList.ToArray()
}

function Ensure-ProjectBuildJunctions {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$ProjectContext,

        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot,

        [Parameter(Mandatory = $false)]
        [string[]]$BuildDirs = @(),

        [Parameter(Mandatory = $false)]
        [string[]]$ExtraDefaultBuildDirs = @(),

        [Parameter(Mandatory = $false)]
        [AllowEmptyCollection()]
        [AllowEmptyString()]
        [AllowNull()]
        [string[]]$CachedBuildDirs = $null,

        [Parameter(Mandatory = $false)]
        [switch]$Migrate,

        [Parameter(Mandatory = $false)]
        [switch]$Quiet
    )

    $normProject = Resolve-NormalizedPath -Path $ProjectContext.ProjectRoot
    $normRam = Normalize-RamDiskRoot -RamDiskRoot $RamDiskRoot
    $ramBuildRoot = Get-ProjectRamBuildRoot -ProjectKey $ProjectContext.ProjectKey -RamDiskRoot $normRam

    $resolvedDirs = if ($PSBoundParameters.ContainsKey('CachedBuildDirs') -and ($null -ne $CachedBuildDirs)) {
        @($CachedBuildDirs)
    }
    else {
        @(Get-ProjectBuildDirs -ProjectContext $ProjectContext -ExtraBuildDirs $BuildDirs -ExtraDefaultBuildDirs $ExtraDefaultBuildDirs)
    }

    $junctioned = New-Object System.Collections.Generic.List[string]
    $skipped = New-Object System.Collections.Generic.List[string]

    foreach ($rel in $resolvedDirs) {
        $linkPath = Join-CrbPath $normProject $rel
        $targetPath = Join-CrbPath $ramBuildRoot $rel
        $normTarget = Resolve-NormalizedPath -Path $targetPath

        if (-not [System.IO.Directory]::Exists($normTarget)) {
            [System.IO.Directory]::CreateDirectory($normTarget) | Out-Null
        }

        $linkParent = [System.IO.Path]::GetDirectoryName($linkPath)
        if ($linkParent -and (-not [System.IO.Directory]::Exists($linkParent))) {
            [System.IO.Directory]::CreateDirectory($linkParent) | Out-Null
        }

        if (Test-PathEntryExists -Path $linkPath) {
            if (Test-IsDirectoryJunction -Path $linkPath) {
                $existingTarget = Get-JunctionTarget -Path $linkPath
                if ($existingTarget -and $existingTarget.Equals($normTarget, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $junctioned.Add($rel)
                    continue
                }

                if (-not $Quiet) {
                    Write-Warning "Relinking stale junction '$linkPath' (was -> '$existingTarget', now -> '$normTarget')."
                }
                Remove-DirectoryJunction -Path $linkPath | Out-Null
                New-DirectoryJunction -Path $linkPath -Target $normTarget
                $junctioned.Add($rel)
                continue
            }

            $attrs = [System.IO.File]::GetAttributes($linkPath)
            if (($attrs -band [System.IO.FileAttributes]::Directory) -eq 0) {
                Write-Warning "Skipping '$linkPath': a regular file exists at this path."
                $skipped.Add($rel)
                continue
            }

            $entries = @([System.IO.Directory]::GetFileSystemEntries($linkPath))
            if ($entries.Count -eq 0) {
                [System.IO.Directory]::Delete($linkPath, $false)
                New-DirectoryJunction -Path $linkPath -Target $normTarget
                $junctioned.Add($rel)
                continue
            }

            if ($Migrate) {
                if ($ProjectContext.IsGit -and (Test-PathHasTrackedGitFiles -ProjectRoot $normProject -RelativePath $rel)) {
                    Write-Warning "Refusing to migrate '$linkPath': contains tracked Git files."
                    $skipped.Add($rel)
                    continue
                }
                if (-not $Quiet) {
                    Write-Host "    Migrating existing SSD build dir '$rel' -> '$normTarget'..." -ForegroundColor DarkCyan
                }
                Copy-DirectoryContentsRecursive -SourceDir $linkPath -DestDir $normTarget
                Remove-DirectoryTreeSafe -Path $linkPath
                New-DirectoryJunction -Path $linkPath -Target $normTarget
                $junctioned.Add($rel)
            }
            else {
                Write-Warning "Skipping '$linkPath': non-empty directory already exists on SSD. Clean it or re-run with -Migrate to move contents onto '$normRam'."
                $skipped.Add($rel)
            }
        }
        else {
            New-DirectoryJunction -Path $linkPath -Target $normTarget
            $junctioned.Add($rel)
        }
    }

    [string[]]$healedDirs = Heal-ProjectDanglingJunctions `
        -ProjectContext $ProjectContext `
        -RamDiskRoot $normRam `
        -CandidateRelDirs $BuildDirs `
        -InitialJunctionedDirs $junctioned.ToArray()

    return [pscustomobject]@{
        ProjectKey     = $ProjectContext.ProjectKey
        RamBuildRoot   = $ramBuildRoot
        JunctionedDirs = $healedDirs
        SkippedDirs    = [string[]]$skipped.ToArray()
    }
}

function Find-ProjectRamJunctions {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectRoot,

        [Parameter(Mandatory = $false)]
        [string]$RamDiskRoot = "",

        [Parameter(Mandatory = $false)]
        [string[]]$AdditionalRamRoots = @(),

        [Parameter(Mandatory = $false)]
        [string[]]$CandidateRelDirs = @(),

        [Parameter(Mandatory = $false)]
        [psobject]$ProjectContext = $null
    )

    $normProject = Resolve-NormalizedPath -Path $ProjectRoot
    if (-not [System.IO.Directory]::Exists($normProject)) {
        return @()
    }

    $ramRoots = New-Object System.Collections.Generic.List[string]
    $seenRoots = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($r in (@($RamDiskRoot) + @($AdditionalRamRoots))) {
        if (-not [string]::IsNullOrWhiteSpace([string]$r)) {
            try {
                $nr = Normalize-RamDiskRoot -RamDiskRoot ([string]$r)
                if ($seenRoots.Add($nr)) {
                    $ramRoots.Add($nr)
                }
            }
            catch {}
        }
    }

    $candidatePaths = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

    # 1. All root-level directory reparse points (catches live & dangling junctions)
    try {
        $rootInfo = New-Object System.IO.DirectoryInfo($normProject)
        foreach ($d in $rootInfo.GetDirectories()) {
            if (($d.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                [void]$candidatePaths.Add($d.FullName)
            }
        }
    }
    catch {}

    # 2. Explicit candidate relative dirs (catches nested ad-hoc dirs like compile\build)
    foreach ($rel in @($CandidateRelDirs)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$rel)) {
            try {
                $safeRel = Resolve-SafeRelativeBuildDir -RelativePath ([string]$rel)
                $full = Join-CrbPath $normProject $safeRel
                if (Test-IsDirectoryJunction -Path $full) {
                    [void]$candidatePaths.Add($full)
                }
            }
            catch {}
        }
    }

    # 3. Configured / auto-detected project build dirs
    try {
        $ctx = if ($null -ne $ProjectContext) { $ProjectContext } else { Get-ProjectRamContext -Path $normProject }
        $buildDirs = @(Get-ProjectBuildDirs -ProjectContext $ctx)
        foreach ($rel in $buildDirs) {
            $full = Join-CrbPath $normProject $rel
            if (Test-IsDirectoryJunction -Path $full) {
                [void]$candidatePaths.Add($full)
            }
        }
    }
    catch {}

    $found = New-Object System.Collections.Generic.List[object]
    foreach ($p in $candidatePaths) {
        $target = Get-JunctionTarget -Path $p
        if (-not $target) {
            continue
        }

        $matchesTarget = $false
        if ($ramRoots.Count -gt 0) {
            foreach ($nr in $ramRoots) {
                $trimR = $nr.TrimEnd('\')
                $prefixR = $trimR + "\"
                if ($target.Equals($trimR, [System.StringComparison]::OrdinalIgnoreCase) -or
                    $target.StartsWith($prefixR, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $matchesTarget = $true
                    break
                }
            }
        }
        else {
            if ($target -match '(?:^|\\)builds\\') {
                $matchesTarget = $true
            }
        }

        if ($matchesTarget) {
            $rel = $p.Substring($normProject.Length).TrimStart('\')
            $found.Add([pscustomobject]@{
                RelativePath = $rel
                FullPath     = $p
                Target       = $target
                IsLive       = [System.IO.Directory]::Exists($target)
            })
        }
    }

    return $found.ToArray()
}

function Remove-ProjectBuildJunctions {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProjectRoot,

        [Parameter(Mandatory = $false)]
        [string]$RamDiskRoot = "",

        [Parameter(Mandatory = $false)]
        [string[]]$AdditionalRamRoots = @(),

        [Parameter(Mandatory = $false)]
        [string[]]$CandidateRelDirs = @(),

        [Parameter(Mandatory = $false)]
        [psobject]$ProjectContext = $null
    )

    $junctions = @(Find-ProjectRamJunctions -ProjectRoot $ProjectRoot -RamDiskRoot $RamDiskRoot -AdditionalRamRoots $AdditionalRamRoots -CandidateRelDirs $CandidateRelDirs -ProjectContext $ProjectContext)
    $removed = New-Object System.Collections.Generic.List[string]
    foreach ($j in $junctions) {
        if (Remove-DirectoryJunction -Path $j.FullPath) {
            $removed.Add($j.RelativePath)
        }
    }
    return [string[]]$removed.ToArray()
}

function Relink-ProjectJunctions {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [psobject]$ProjectContext,

        [Parameter(Mandatory = $true)]
        [string]$OldRamRoot,

        [Parameter(Mandatory = $true)]
        [string]$NewRamRoot,

        [Parameter(Mandatory = $false)]
        [string[]]$KnownDirs = @()
    )

    $normProject = Resolve-NormalizedPath -Path $ProjectContext.ProjectRoot
    $oldNorm = Normalize-RamDiskRoot -RamDiskRoot $OldRamRoot
    $newNorm = Normalize-RamDiskRoot -RamDiskRoot $NewRamRoot

    $oldBuildRoot = (Get-ProjectRamBuildRoot -ProjectKey $ProjectContext.ProjectKey -RamDiskRoot $oldNorm).TrimEnd('\')
    $oldBuildPrefix = $oldBuildRoot + "\"
    $newBuildRoot = Get-ProjectRamBuildRoot -ProjectKey $ProjectContext.ProjectKey -RamDiskRoot $newNorm

    $relinkedDirs = New-Object System.Collections.Generic.List[string]
    $relinkedLibDeps = 0
    $removedDanglingLibDeps = 0

    # 1. Top-level & configured project junctions
    $junctions = @(Find-ProjectRamJunctions -ProjectRoot $normProject -RamDiskRoot $oldNorm -CandidateRelDirs $KnownDirs -ProjectContext $ProjectContext)
    foreach ($j in $junctions) {
        $relTarget = $j.RelativePath
        if ($j.Target.StartsWith($oldBuildPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            $relTarget = $j.Target.Substring($oldBuildPrefix.Length)
        }
        $newTarget = Join-CrbPath $newBuildRoot $relTarget
        if (-not [System.IO.Directory]::Exists($newTarget)) {
            [System.IO.Directory]::CreateDirectory($newTarget) | Out-Null
        }
        Remove-DirectoryJunction -Path $j.FullPath | Out-Null
        New-DirectoryJunction -Path $j.FullPath -Target $newTarget
        $relinkedDirs.Add($j.RelativePath)
    }

    # 2. Nested .pio\libdeps\<env>\<lib> junctions inside <NewRamBuildRoot>\.pio\libdeps
    $pioDir = Join-CrbPath $newBuildRoot ".pio"
    $libdepsRoot = Join-CrbPath $pioDir "libdeps"
    if ([System.IO.Directory]::Exists($libdepsRoot)) {
        $oldPoolRoot = (Join-CrbPath $oldNorm "cache\deps\pio-libdeps").TrimEnd('\') + "\"
        $newPoolRoot = Join-CrbPath $newNorm "cache\deps\pio-libdeps"

        $libdepsInfo = New-Object System.IO.DirectoryInfo($libdepsRoot)
        foreach ($envDir in $libdepsInfo.GetDirectories()) {
            if (($envDir.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                continue
            }
            foreach ($libDir in $envDir.GetDirectories()) {
                if (($libDir.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
                    continue
                }
                $t = Get-JunctionTarget -Path $libDir.FullName
                if (-not [string]::IsNullOrWhiteSpace($t) -and $t.StartsWith($oldPoolRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
                    $suffix = $t.Substring($oldPoolRoot.Length)
                    $newLibTarget = Join-CrbPath $newPoolRoot $suffix
                    Remove-DirectoryJunction -Path $libDir.FullName | Out-Null
                    if ([System.IO.Directory]::Exists($newLibTarget)) {
                        New-DirectoryJunction -Path $libDir.FullName -Target $newLibTarget
                        $relinkedLibDeps++
                    }
                    else {
                        $removedDanglingLibDeps++
                    }
                }
            }
        }
    }

    return [pscustomobject]@{
        ProjectKey             = $ProjectContext.ProjectKey
        OldRamRoot             = $oldNorm
        NewRamRoot             = $newNorm
        RelinkedDirs           = [string[]]$relinkedDirs.ToArray()
        RelinkedLibDeps        = $relinkedLibDeps
        RemovedDanglingLibDeps = $removedDanglingLibDeps
    }
}

function Remove-DanglingPioLibDepsJunctions {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamBuildRoot
    )

    $pioDir = Join-CrbPath $RamBuildRoot ".pio"
    $libdepsRoot = Join-CrbPath $pioDir "libdeps"
    if (-not [System.IO.Directory]::Exists($libdepsRoot)) {
        return 0
    }

    $removedCount = 0
    $libdepsInfo = New-Object System.IO.DirectoryInfo($libdepsRoot)
    foreach ($envDir in $libdepsInfo.GetDirectories()) {
        if (($envDir.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            continue
        }
        foreach ($libDir in $envDir.GetDirectories()) {
            if (($libDir.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -eq 0) {
                continue
            }
            $t = Get-JunctionTarget -Path $libDir.FullName
            if ([string]::IsNullOrWhiteSpace($t) -or (-not [System.IO.Directory]::Exists($t))) {
                if (Remove-DirectoryJunction -Path $libDir.FullName) {
                    $removedCount++
                }
            }
        }
    }

    return $removedCount
}
