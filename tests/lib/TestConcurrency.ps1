#Requires -Version 5.1
<#
.SYNOPSIS
    Shared cross-process concurrency, drive-letter probing, and subst helpers for CRB tests.
#>

Set-StrictMode -Version Latest

$_crbTestSubstPath = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'shared\test\TestSubstDrive.ps1'
if (-not [System.IO.File]::Exists($_crbTestSubstPath)) {
    throw "Required shared TestSubstDrive helper not found: '$_crbTestSubstPath'."
}
. $_crbTestSubstPath
Remove-Variable -Name _crbTestSubstPath -ErrorAction SilentlyContinue

function Get-CrbAimReservedDriveLetters {
    [CmdletBinding()]
    param()

    $reserved = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    try {
        $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
        $aimKey = $baseKey.OpenSubKey('SOFTWARE\AIM-tk', $false)
        if ($null -ne $aimKey) {
            foreach ($vn in @($aimKey.GetValueNames())) {
                if ($vn -match '^([A-Za-z])_(?:WantedDrive|DriveSize)$') {
                    [void]$reserved.Add($Matches[1].ToUpperInvariant())
                }
                elseif ($vn -eq 'WantedDrive') {
                    $code = 0
                    if ([int]::TryParse([string]$aimKey.GetValue($vn, ''), [ref]$code) -and $code -ge 65 -and $code -le 90) {
                        [void]$reserved.Add(([char]$code).ToString().ToUpperInvariant())
                    }
                }
            }
            $aimKey.Close()
        }
        $baseKey.Close()
    }
    catch {}
    return @($reserved)
}

function Get-FreeTestDriveLetters {
    [CmdletBinding()]
    param(
        [int]$Count = 1,
        [string[]]$ExcludeLetters = @(),
        [switch]$All
    )

    $effectiveExcludes = @($ExcludeLetters) + @(Get-CrbAimReservedDriveLetters)
    return @(Get-AgyFreeTestDriveLetters -Count $Count -ExcludeLetters $effectiveExcludes -All:$All -CheckDosDevice)
}

function New-TestSubstDrive {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$BackingPath,
        [string[]]$ExcludeLetters = @()
    )

    $effectiveExcludes = @($ExcludeLetters) + @(Get-CrbAimReservedDriveLetters)
    return (New-AgyTestSubstDrive -BackingPath $BackingPath -ExcludeLetters $effectiveExcludes -CheckDosDevice)
}

function Remove-TestSubstDrive {
    [CmdletBinding()]
    param(
        [AllowEmptyString()]
        [AllowNull()]
        [string]$DriveLetter
    )

    Remove-AgyTestSubstDrive -DriveLetter $DriveLetter
}

function Invoke-WithProvisionerMutexTestLock {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [scriptblock]$ScriptBlock,
        [int]$TimeoutMs = 60000,
        [int]$StaleMs = 90000
    )

    return Invoke-WithTestFileLock -Name 'crb_test_prov_mutex' -TimeoutMs $TimeoutMs -StaleMs $StaleMs -ScriptBlock $ScriptBlock
}
