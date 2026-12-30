#Requires -Version 5.1
<#
.SYNOPSIS
    Shared assertion and test suite summary helpers for CRB PowerShell test suites.
#>

Set-StrictMode -Version Latest

$_crbSharedAssertionsPath = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'shared\test\TestAssertions.ps1'
if (-not [System.IO.File]::Exists($_crbSharedAssertionsPath)) {
    throw "Required shared TestAssertions helper not found: '$_crbSharedAssertionsPath'."
}
. $_crbSharedAssertionsPath
Remove-Variable -Name _crbSharedAssertionsPath -ErrorAction SilentlyContinue

function Initialize-CrbTestCounters {
    [CmdletBinding()]
    param()

    Initialize-TestSuiteState
}

function Assert-Test {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $true)][scriptblock]$Body
    )

    Register-TestCase -Name $Name -Body $Body
}

function Invoke-RegisteredCrbTests {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$Salt = '',

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [ValidateSet('', 'shuffle', 'reverse', 'canonical')]
        [string]$Mode = '',

        [Parameter(Mandatory = $false)]
        [Nullable[int]]$Seed = $null
    )

    Invoke-RegisteredTestCases -Salt $Salt -Mode $Mode -Seed $Seed
}

function Complete-CrbTestSuite {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [string]$SuiteName = 'TestSuite'
    )

    Complete-TestSuite -SuiteName $SuiteName
}

Initialize-CrbTestCounters
