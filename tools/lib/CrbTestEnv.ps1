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
if (-not (Test-Path -LiteralPath 'Function:\local:Enter-TestRamScratch')) {
    . $_crbTestScratchPath
}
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

function Get-CrbTestLocks {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot
    )

    $locksDir = Get-AgyTestLocksDir -RamDiskRoot $RamDiskRoot
    $userTestsDir = Get-CrbUserTestsDir -RamDiskRoot $RamDiskRoot
    $snap = Get-AgyTestLocksSnapshot -LocksDir $locksDir -UserTestsDir $userTestsDir
    return @($snap.LiveLocks)
}

function Enter-CrbTestRamScratch {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$ProjectName = "",

        [Parameter(Mandatory = $false)]
        [ValidateRange(0, 1048576)]
        [int]$MinFreeMB = 0,

        [Parameter(Mandatory = $false)]
        [switch]$NoRamTemp,

        [Parameter(Mandatory = $false)]
        [switch]$CiOnly,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$RamDiskRoot = "",

        [Parameter(Mandatory = $false)]
        [switch]$Quiet,

        [Parameter(Mandatory = $true)]
        [ValidateRange(0, 65536)]
        [int]$EstimatedRamDiskMB,

        [Parameter(Mandatory = $false)]
        [ValidateRange(0, 65536)]
        [int]$AdditionalRamTargetMB = 128,

        [Parameter(Mandatory = $false)]
        [ValidateRange(0, 65536)]
        [int]$AdditionalRamMinMB = 128,

        [Parameter(Mandatory = $false)]
        [switch]$SkipMemWarmup
    )

    return (Enter-TestRamScratch `
        -ProjectName $ProjectName `
        -MinFreeMB $MinFreeMB `
        -NoRamTemp:$NoRamTemp `
        -CiOnly:$CiOnly `
        -RamDiskRoot $RamDiskRoot `
        -Quiet:$Quiet `
        -EstimatedRamDiskMB $EstimatedRamDiskMB `
        -AdditionalRamTargetMB $AdditionalRamTargetMB `
        -AdditionalRamMinMB $AdditionalRamMinMB `
        -SkipMemWarmup:$SkipMemWarmup)
}

function Exit-CrbTestRamScratch {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [object]$Handle = $null,

        [Parameter(Mandatory = $false)]
        [switch]$Quiet,

        [Parameter(Mandatory = $false)]
        [switch]$Failed,

        [Parameter(Mandatory = $false)]
        [Nullable[int]]$ExitCode = $null,

        [Parameter(Mandatory = $false)]
        [switch]$AlwaysClean,

        [Parameter(Mandatory = $false)]
        [int]$RetainSeconds = 600
    )

    Exit-TestRamScratch `
        -Handle $Handle `
        -Quiet:$Quiet `
        -Failed:$Failed `
        -ExitCode $ExitCode `
        -AlwaysClean:$AlwaysClean `
        -RetainSeconds $RetainSeconds
}
