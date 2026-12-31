#Requires -Version 5.1
<#
.SYNOPSIS
    Configures the current interactive PowerShell session for RAMDisk-backed, ccache-accelerated builds inside a project.

.DESCRIPTION
    Dot-source this script to activate the build environment in your current shell:
      . "...\Enter-BuildEnv.ps1" -ProjectPath ".\my-feature"

    Defines Exit-BuildEnv to cleanly restore every modified environment variable, release the shell lock,
    and restore the original prompt function.
    Updates the prompt with [RAM:<displayId>] (or [DISK:<displayId>]) and displays [OUTSIDE-PROJECT!] if PWD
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
    [Alias('AllowSsdFallback')]
    [switch]$AllowDiskFallback,

    [Parameter(Mandatory = $false)]
    [switch]$NoCache,

    [Parameter(Mandatory = $false)]
    [switch]$RefreshDeps,

    [Parameter(Mandatory = $false)]
    [switch]$IsolatedDeps,

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$RamDiskRoot = "",

    [Parameter(Mandatory = $false)]
    [int]$BuildLockTimeoutSec = 600
)

if ($MyInvocation.InvocationName -ne '.') {
    throw "Enter-BuildEnv.ps1 must be dot-sourced: . '$PSCommandPath' [-ProjectPath ...]"
}

& {
    param([hashtable]$Opts)

    $ErrorActionPreference = "Stop"
    $null = New-Module -Name "CrbBuildEnvPrivate" -AsCustomObject -ErrorAction Stop -ArgumentList @(,$Opts) -ScriptBlock {
        param([hashtable]$P)

        Set-StrictMode -Version Latest
        $ErrorActionPreference = "Stop"

        . (Join-Path $P.ToolsDir "_BuildEnvCommon.ps1")

        # If already inside an active build env, cleanly exit first so snapshot restores original baseline
        $existingSnapVar = Get-Variable -Name "__CrbBuildEnvSnapshot" -Scope Global -ErrorAction SilentlyContinue
        if ((Test-Path -LiteralPath "Function:\Exit-BuildEnv") -and ($null -ne $existingSnapVar) -and ($null -ne $existingSnapVar.Value)) {
            Exit-BuildEnv
        }

        $resolvedProjectPath = Resolve-CrbCallerPath -Path $P.ProjectPath -ExplicitlyBound:$P.HasProjectPath -ParameterName "ProjectPath"
        $ramCfg = Resolve-ActiveRamConfig -RamDiskRoot $P.RamDiskRoot
        $ctxRamArg = if (-not [string]::IsNullOrWhiteSpace([string]$ramCfg.RamRoot)) { [string]$ramCfg.RamRoot } else { "" }
        $ctx = Get-ProjectRamContext -Path $resolvedProjectPath -RamDiskRoot $ctxRamArg
        $stackInfo = Get-ProjectPrimaryBuildStack -ProjectRoot $ctx.ProjectRoot
        $gitCfgDirs = Get-ProjectGitConfigBuildDirs -ProjectContext $ctx
        Assert-SafeBuildDirs -BuildDirs $P.BuildDirs -ExtraDefaultBuildDirs @($ramCfg.ExtraDefaultBuildDirs) -ProjectContext $ctx -GitConfigBuildDirs $gitCfgDirs

        $prep = $null
        $lockHandle = $null

        if ($ramCfg.IsDormant -or (-not $ramCfg.IsActive)) {
            $prep = Initialize-ProjectBuildEnv `
                -ProjectPath $ctx.ProjectRoot `
                -BuildDirs $P.BuildDirs `
                -AllowDiskFallback:$P.AllowDiskFallback `
                -NoCache:$P.NoCache `
                -WarmupVmMemory:$false `
                -RamDiskRoot $P.RamDiskRoot `
                -ProjectContext $ctx `
                -RamConfig $ramCfg `
                -StackInfo $stackInfo
        }
        else {
            $ramBuildRoot = Get-ProjectRamBuildRoot -ProjectKey $ctx.ProjectKey -RamDiskRoot $ramCfg.RamRoot
            $expectedRam = if ($ramCfg.IsOverride) { "" } else { [string]$ramCfg.RamRoot }

            $setupRes = Invoke-WithProjectBuildMutex -ProjectKey $ctx.ProjectKey -DisplayId $ctx.DisplayId -TimeoutSec $P.BuildLockTimeoutSec -ScriptBlock {
                $lh = Lock-RamBuildState `
                    -RamBuildRoot $ramBuildRoot `
                    -Kind "shell" `
                    -Command "Enter-BuildEnv" `
                    -CheckConfigActive:(-not $ramCfg.IsOverride) `
                    -ExpectedRamRoot $expectedRam

                try {
                    $prepRes = Initialize-ProjectBuildEnv `
                        -ProjectPath $ctx.ProjectRoot `
                        -BuildDirs $P.BuildDirs `
                        -AllowDiskFallback:$P.AllowDiskFallback `
                        -NoCache:$P.NoCache `
                        -RefreshDeps:$P.RefreshDeps `
                        -IsolatedDeps:$P.IsolatedDeps `
                        -WarmupVmMemory:$false `
                        -RamDiskRoot $ramCfg.RamRoot `
                        -ProjectContext $ctx `
                        -RamConfig $ramCfg `
                        -StackInfo $stackInfo

                    Write-ProjectRamMeta -ProjectContext $ctx -RamBuildRoot $ramBuildRoot -Stack $stackInfo.Stack | Out-Null
                    Set-CrbProjectEntry -ProjectContext $ctx -RamRoot $ramCfg.RamRoot -JunctionedDirs @($prepRes.JunctionedDirs) -Stack $stackInfo.Stack | Out-Null

                    return [pscustomobject]@{
                        Prep       = $prepRes
                        LockHandle = $lh
                    }
                }
                catch {
                    Unlock-RamBuildState -LockHandle $lh | Out-Null
                    throw
                }
            }

            $prep = $setupRes.Prep
            $lockHandle = $setupRes.LockHandle
        }

        try {
            $savedEnv = Save-CrbEnvSnapshot -EnvOverrides $prep.EnvOverrides

            $originalPrompt = if (Test-Path -LiteralPath "Function:\prompt") {
                (Get-Item -LiteralPath "Function:\prompt").ScriptBlock
            }
            else {
                $null
            }

            $snapObj = [pscustomobject]@{
                SavedEnv       = $savedEnv
                OriginalPrompt = $originalPrompt
                ProjectRoot    = $ctx.ProjectRoot
                ProjectKey     = $ctx.ProjectKey
                DisplayId      = $ctx.DisplayId
                UsingRamDisk   = [bool]$prep.UsingRamDisk
                RamDiskRoot    = $prep.RamDiskRoot
                LockHandle     = $lockHandle
            }
            Set-Variable -Name "__CrbBuildEnvSnapshot" -Scope Global -Value $snapObj

            Set-CrbEnvOverrides -EnvOverrides $prep.EnvOverrides

            # Export Invoke-VmMemoryWarmup globally (bound to this private module's SessionState)
            # and remove the module-local copy so Exit-BuildEnv removes the global function cleanly.
            $vmWarmupCmd = Get-Command -Name "Invoke-VmMemoryWarmup" -CommandType Function -ErrorAction Stop
            $vmWarmupSb = $vmWarmupCmd.ScriptBlock
            Remove-Item -LiteralPath "Function:\Invoke-VmMemoryWarmup" -ErrorAction SilentlyContinue
            Set-Item -Path "Function:\global:Invoke-VmMemoryWarmup" -Value $vmWarmupSb

            function global:prompt {
                $snapVar = Get-Variable -Name "__CrbBuildEnvSnapshot" -Scope Global -ErrorAction SilentlyContinue
                $snap = if ($null -ne $snapVar) { $snapVar.Value } else { $null }
                $prefix = ""
                if ($null -ne $snap) {
                    $tag = if ($snap.UsingRamDisk) { "[RAM:$($snap.DisplayId)]" } else { "[DISK:$($snap.DisplayId)]" }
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

                Restore-CrbEnvSnapshot -SavedEnv $snap.SavedEnv

                if ($null -ne $snap.OriginalPrompt) {
                    Set-Item -Path "Function:\global:prompt" -Value $snap.OriginalPrompt
                }
                else {
                    Remove-Item -LiteralPath "Function:\prompt" -ErrorAction SilentlyContinue
                }

                if ($null -ne $snap.LockHandle) {
                    Unlock-RamBuildState -LockHandle $snap.LockHandle | Out-Null
                    Send-CrbIpcNotify -EventName "shell-end" -Payload @{
                        projectKey = $snap.ProjectKey
                        pid        = $PID
                    } | Out-Null
                }

                Remove-Variable -Name "__CrbBuildEnvSnapshot" -Scope Global -ErrorAction SilentlyContinue
                Remove-Item -LiteralPath "Function:\Invoke-VmMemoryWarmup" -ErrorAction SilentlyContinue
                Remove-Item -LiteralPath "Function:\Exit-BuildEnv" -ErrorAction SilentlyContinue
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
                Write-Host "[cached-ram-build] Dormant mode — entered disk build env for '$($ctx.DisplayId)' (run 'Exit-BuildEnv' when done)." -ForegroundColor DarkGray
            }
            else {
                Write-Host "==> Entered disk-fallback build env for '$($ctx.DisplayId)' (run 'Exit-BuildEnv' when done)." -ForegroundColor Yellow
            }
        }
        catch {
            if ($null -ne $lockHandle) {
                Unlock-RamBuildState -LockHandle $lockHandle | Out-Null
            }
            throw
        }

        Export-ModuleMember -Function @()
    }
} @{
    ToolsDir            = $PSScriptRoot
    ProjectPath         = $ProjectPath
    HasProjectPath      = $PSBoundParameters.ContainsKey('ProjectPath')
    BuildDirs           = $BuildDirs
    AllowDiskFallback   = [bool]$AllowDiskFallback
    NoCache             = [bool]$NoCache
    RefreshDeps         = [bool]$RefreshDeps
    IsolatedDeps        = [bool]$IsolatedDeps
    RamDiskRoot         = $RamDiskRoot
    BuildLockTimeoutSec = $BuildLockTimeoutSec
}
