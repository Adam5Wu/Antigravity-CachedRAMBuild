#Requires -Version 5.1
Set-StrictMode -Version Latest

# ==============================================================================
# CRB <RamRoot>\tests\ Ephemeral Test Scratch & Lock Lifecycle Helpers
# Thin consumer wrapper delegating core logic to shared\ps\TestRamScratch.ps1.
# ==============================================================================

$_crbTestScratchPath = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot "..\..\shared\ps\TestRamScratch.ps1"))
if (-not [System.IO.File]::Exists($_crbTestScratchPath)) {
    throw "Required shared TestRamScratch helper not found: '$_crbTestScratchPath'."
}
. $_crbTestScratchPath
Remove-Variable -Name _crbTestScratchPath -ErrorAction SilentlyContinue

function Get-CrbUserTestsDir {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$Username = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$UserSid = ''
    )

    $fwd = @{ RamDiskRoot = $RamDiskRoot }
    if ($PSBoundParameters.ContainsKey('Username')) { $fwd['Username'] = $Username }
    if ($PSBoundParameters.ContainsKey('UserSid')) { $fwd['UserSid'] = $UserSid }
    return (Get-AgyTestUserTestsDir @fwd)
}

function Get-CrbTestLocksDir {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot
    )

    return (Get-AgyTestLocksDir -RamDiskRoot $RamDiskRoot)
}

function Get-SafeCrbTestProjectName {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$ProjectName = ""
    )

    return (Get-AgyTestSanitizedProjectName -ProjectName $ProjectName)
}

function Test-CrbTestDirectoryNonReparse {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $false)]
        [switch]$RequireExists
    )

    return (Test-AgyTestDirectoryNonReparse -Path $Path -RequireExists:$RequireExists)
}

function Resolve-CrbTestConfigTarget {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$RamDiskRoot = ""
    )

    if (-not [string]::IsNullOrWhiteSpace($RamDiskRoot)) {
        $ramCfg = Resolve-ActiveRamConfig -RamDiskRoot $RamDiskRoot
        return [pscustomobject]@{
            Available      = [bool]$ramCfg.IsActive
            IsOverride     = $true
            RamRoot        = $ramCfg.RamRoot
            DriveRoot      = $ramCfg.DriveRoot
            BlockingReason = $ramCfg.BlockingReason
        }
    }

    $configPath = if (Test-Path -LiteralPath 'Function:\Get-CrbConfigPath') {
        Get-CrbConfigPath
    }
    else {
        Join-Path (Resolve-AgyTestCrbDataDir) 'config.json'
    }
    $resolved = Resolve-AgyTestActiveRamRootFromConfig -ConfigPath $configPath
    if ($null -eq $resolved) {
        return [pscustomobject]@{
            Available      = $false
            IsOverride     = $false
            RamRoot        = $null
            DriveRoot      = $null
            BlockingReason = 'crb-inactive-or-missing'
        }
    }

    return [pscustomobject]@{
        Available      = $true
        IsOverride     = $false
        RamRoot        = $resolved.RamRoot
        DriveRoot      = $resolved.DriveRoot
        BlockingReason = $null
    }
}

function Get-CrbTestLocksSnapshot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$LocksDir
    )

    return (Get-AgyTestLocksSnapshot -LocksDir $LocksDir)
}

function Get-CrbTestLocks {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot
    )

    $locksDir = Get-AgyTestLocksDir -RamDiskRoot $RamDiskRoot
    $snap = Get-AgyTestLocksSnapshot -LocksDir $locksDir
    return @($snap.LiveLocks)
}

function Invoke-PruneDeadCrbTestRuns {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$RamDiskRoot = "",

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$UserTestsDir = "",

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$LocksDir = ""
    )

    return (Invoke-AgyTestOrphanGc -RamDiskRoot $RamDiskRoot -UserTestsDir $UserTestsDir -LocksDir $LocksDir)
}

function Enter-CrbTestRamScratch {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$ProjectName = "",

        [Parameter(Mandatory = $false)]
        [ValidateRange(1, 1048576)]
        [int]$MinFreeMB = 1024,

        [Parameter(Mandatory = $false)]
        [switch]$NoRamTemp,

        [Parameter(Mandatory = $false)]
        [switch]$CiOnly,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$RamDiskRoot = "",

        [Parameter(Mandatory = $false)]
        [switch]$Quiet
    )

    return (Enter-TestRamScratch `
        -ProjectName $ProjectName `
        -MinFreeMB $MinFreeMB `
        -NoRamTemp:$NoRamTemp `
        -CiOnly:$CiOnly `
        -RamDiskRoot $RamDiskRoot `
        -Quiet:$Quiet)
}

function Exit-CrbTestRamScratch {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [object]$Handle = $null,

        [Parameter(Mandatory = $false)]
        [switch]$Quiet
    )

    Exit-TestRamScratch -Handle $Handle -Quiet:$Quiet
}
