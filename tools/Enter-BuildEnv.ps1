#Requires -Version 5.1
<#
.SYNOPSIS
    Configures the current interactive PowerShell session for RAMDisk-backed, ccache-accelerated builds inside a project.

.DESCRIPTION
    Dot-source this script to activate the build environment in your current shell:
      . "...\Enter-BuildEnv.ps1" -ProjectPath ".\my-feature"

    Defines Exit-BuildEnv to cleanly restore every modified environment variable, release the shell lock,
    and restore the original prompt function.
    Updates the prompt with [RAM:<displayId>] (or [SSD:<displayId>]) and displays [OUTSIDE-PROJECT!] if PWD
    leaves the configured project root.
    VM Dynamic Memory warm-up is off by default for interactive sessions; call Invoke-VmMemoryWarmup manually
    before heavy builds if desired.
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory = $false)]
    [Alias('WorktreePath')]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$ProjectPath = "",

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
    [AllowEmptyString()]
    [AllowNull()]
    [string]$RamDiskRoot = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

. (Join-Path $PSScriptRoot "_BuildEnvCommon.ps1")

# If already inside an active build env, cleanly exit first so snapshot restores original baseline
$existingSnapVar = Get-Variable -Name "__CrbBuildEnvSnapshot" -Scope Global -ErrorAction SilentlyContinue
if ((Test-Path -LiteralPath "Function:\Exit-BuildEnv") -and ($null -ne $existingSnapVar) -and ($null -ne $existingSnapVar.Value)) {
    Exit-BuildEnv
}

if ($MyInvocation.InvocationName -ne '.') {
    Write-Warning "Enter-BuildEnv.ps1 should be dot-sourced ('. `"$PSCommandPath`"') so session helpers (e.g., Invoke-VmMemoryWarmup) enter your current shell scope."
}

$resolvedProjectPath = Resolve-CrbCallerPath -Path $ProjectPath -ExplicitlyBound:($PSBoundParameters.ContainsKey('ProjectPath')) -ParameterName "ProjectPath"
$ctx = Get-ProjectRamContext -Path $resolvedProjectPath
$stackInfo = Get-ProjectPrimaryBuildStack -ProjectRoot $ctx.ProjectRoot
$ramCfg = Resolve-ActiveRamConfig -RamDiskRoot $RamDiskRoot
Assert-SafeBuildDirs -BuildDirs $BuildDirs -ExtraDefaultBuildDirs @($ramCfg.ExtraDefaultBuildDirs) -ProjectContext $ctx

$prep = $null
$lockHandle = $null

if ($ramCfg.IsDormant -or (-not $ramCfg.IsActive)) {
    $prep = Prepare-ProjectBuildEnv `
        -ProjectPath $ctx.ProjectRoot `
        -BuildDirs $BuildDirs `
        -AllowSsdFallback:$AllowSsdFallback `
        -NoCache:$NoCache `
        -WarmupVmMemory:$false `
        -RamDiskRoot $RamDiskRoot `
        -ProjectContext $ctx `
        -RamConfig $ramCfg `
        -StackInfo $stackInfo
}
else {
    $ramBuildRoot = Get-ProjectRamBuildRoot -ProjectKey $ctx.ProjectKey -RamDiskRoot $ramCfg.RamRoot
    $lockHandle = Acquire-RamBuildLock `
        -RamBuildRoot $ramBuildRoot `
        -Kind "shell" `
        -Command "Enter-BuildEnv" `
        -CheckConfigActive:(-not $ramCfg.IsOverride)

    try {
        # Symmetrical check-after-publish TOCTOU guard
        if (-not $ramCfg.IsOverride) {
            $postCfg = Read-CrbConfig
            if (($postCfg.state -ne "active") -or ($null -ne $postCfg.pendingJob)) {
                $postAction = if ($null -ne $postCfg.pendingJob) { Get-CrbJsonPropertyValue $postCfg.pendingJob "action" "job" } else { $postCfg.state }
                throw "RAMDisk state changed during shell lock acquisition ('$postAction', state='$($postCfg.state)')."
            }
            $postLetter = [string](Get-CrbJsonPropertyValue $postCfg.volume "driveLetter" "")
            if ([string]::IsNullOrWhiteSpace($postLetter) -or ($postLetter -notmatch '^[A-Za-z]$') -or ($postLetter.ToUpperInvariant() -eq "C")) {
                throw "RAMDisk driveLetter '$postLetter' became invalid during shell lock acquisition."
            }
            $postSub = Resolve-SafeRootSubfolder -RootSubfolder ([string](Get-CrbJsonPropertyValue $postCfg.build "rootSubfolder" ""))
            $postDrive = $postLetter.ToUpperInvariant() + ":\"
            $postRamRoot = if ([string]::IsNullOrEmpty($postSub)) { $postDrive } else { [System.IO.Path]::Combine($postDrive, $postSub) }
            if (-not $postRamRoot.Equals($ramCfg.RamRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
                throw "RAMDisk target changed from '$($ramCfg.RamRoot)' to '$postRamRoot' during shell lock acquisition."
            }
        }

        $prep = Prepare-ProjectBuildEnv `
            -ProjectPath $ctx.ProjectRoot `
            -BuildDirs $BuildDirs `
            -AllowSsdFallback:$AllowSsdFallback `
            -NoCache:$NoCache `
            -RefreshDeps:$RefreshDeps `
            -IsolatedDeps:$IsolatedDeps `
            -WarmupVmMemory:$false `
            -RamDiskRoot $ramCfg.RamRoot `
            -ProjectContext $ctx `
            -RamConfig $ramCfg `
            -StackInfo $stackInfo

        Write-ProjectRamMeta -ProjectContext $ctx -RamBuildRoot $ramBuildRoot -Stack $stackInfo.Stack | Out-Null
        Upsert-CrbProjectEntry -ProjectContext $ctx -RamRoot $ramCfg.RamRoot -JunctionedDirs @($prep.JunctionedDirs) -Stack $stackInfo.Stack | Out-Null
    }
    catch {
        Release-RamBuildLock -LockHandle $lockHandle | Out-Null
        throw
    }
}

$savedEnv = @{}
foreach ($key in $prep.EnvOverrides.Keys) {
    if (Test-Path -LiteralPath "Env:\$key") {
        $savedEnv[$key] = (Get-Item -LiteralPath "Env:\$key").Value
    }
    else {
        $savedEnv[$key] = $null
    }
}

$originalPrompt = if (Test-Path -LiteralPath "Function:\prompt") {
    (Get-Item -LiteralPath "Function:\prompt").ScriptBlock
}
else {
    $null
}

$global:__CrbBuildEnvSnapshot = [pscustomobject]@{
    SavedEnv       = $savedEnv
    OriginalPrompt = $originalPrompt
    ProjectRoot    = $ctx.ProjectRoot
    ProjectKey     = $ctx.ProjectKey
    DisplayId      = $ctx.DisplayId
    UsingRamDisk   = [bool]$prep.UsingRamDisk
    RamDiskRoot    = $prep.RamDiskRoot
    LockHandle     = $lockHandle
}

foreach ($kv in $prep.EnvOverrides.GetEnumerator()) {
    if ($null -eq $kv.Value) {
        Remove-Item -LiteralPath "Env:\$($kv.Key)" -ErrorAction SilentlyContinue
    }
    else {
        Set-Item -LiteralPath "Env:\$($kv.Key)" -Value $kv.Value
    }
}

function global:prompt {
    $snapVar = Get-Variable -Name "__CrbBuildEnvSnapshot" -Scope Global -ErrorAction SilentlyContinue
    $snap = if ($null -ne $snapVar) { $snapVar.Value } else { $null }
    $prefix = ""
    if ($null -ne $snap) {
        $tag = if ($snap.UsingRamDisk) { "[RAM:$($snap.DisplayId)]" } else { "[SSD:$($snap.DisplayId)]" }
        $inside = $false
        $loc = Get-Location
        if (($null -ne $loc) -and ($null -ne $loc.Provider) -and ($loc.Provider.Name -eq "FileSystem")) {
            $fsPath = if (-not [string]::IsNullOrWhiteSpace($loc.ProviderPath)) { $loc.ProviderPath } else { $loc.Path }
            if (-not [string]::IsNullOrWhiteSpace($fsPath)) {
                try {
                    $normCur = [System.IO.Path]::GetFullPath($fsPath).TrimEnd('\', '/')
                    $normProj = $snap.ProjectRoot.TrimEnd('\', '/')
                    $inside = $normCur.Equals($normProj, [System.StringComparison]::OrdinalIgnoreCase) -or
                              $normCur.StartsWith(($normProj + "\"), [System.StringComparison]::OrdinalIgnoreCase)
                }
                catch {
                    $inside = $false
                }
            }
        }
        if ($inside) {
            $prefix = "$tag "
        }
        else {
            $prefix = "$tag[OUTSIDE-PROJECT!] "
        }
    }

    if ($null -ne $snap -and $null -ne $snap.OriginalPrompt) {
        return ($prefix + (& $snap.OriginalPrompt))
    }
    return ("${prefix}PS $($executionContext.SessionState.Path.CurrentLocation)$('>' * ($nestedPromptLevel + 1)) ")
}

function global:Exit-BuildEnv {
    $snapVar = Get-Variable -Name "__CrbBuildEnvSnapshot" -Scope Global -ErrorAction SilentlyContinue
    $snap = if ($null -ne $snapVar) { $snapVar.Value } else { $null }
    if ($null -eq $snap) {
        Write-Warning "No active cached-ram-build environment to exit."
        return
    }

    foreach ($kv in $snap.SavedEnv.GetEnumerator()) {
        if ($null -eq $kv.Value) {
            Remove-Item -LiteralPath "Env:\$($kv.Key)" -ErrorAction SilentlyContinue
        }
        else {
            Set-Item -LiteralPath "Env:\$($kv.Key)" -Value $kv.Value
        }
    }

    if ($null -ne $snap.OriginalPrompt) {
        $function:global:prompt = $snap.OriginalPrompt
    }
    else {
        Remove-Item -Path "Function:\prompt" -ErrorAction SilentlyContinue
    }

    if ($null -ne $snap.LockHandle) {
        Release-RamBuildLock -LockHandle $snap.LockHandle | Out-Null
        Send-CrbIpcNotify -EventName "shell-end" -Payload @{
            projectKey = $snap.ProjectKey
            pid        = $PID
        } | Out-Null
    }

    $global:__CrbBuildEnvSnapshot = $null
    Remove-Item -Path "Function:\Exit-BuildEnv" -ErrorAction SilentlyContinue
    Write-Host "==> Exited build environment (env vars and prompt restored)." -ForegroundColor Green
}

if ($prep.UsingRamDisk) {
    Send-CrbIpcNotify -EventName "shell-start" -Payload @{
        projectKey = $ctx.ProjectKey
        pid        = $PID
    } | Out-Null
    Write-Host "==> Entered RAMDisk build env for '$($ctx.DisplayId)' ($($ctx.ProjectKey)) — run 'Exit-BuildEnv' when done." -ForegroundColor Green
}
elseif ($ramCfg.IsDormant) {
    Write-Host "[cached-ram-build] Dormant mode — entered SSD build env for '$($ctx.DisplayId)' (run 'Exit-BuildEnv' when done)." -ForegroundColor DarkGray
}
else {
    Write-Host "==> Entered SSD-fallback build env for '$($ctx.DisplayId)' (run 'Exit-BuildEnv' when done)." -ForegroundColor Yellow
}
