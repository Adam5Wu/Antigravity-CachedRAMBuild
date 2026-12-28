#Requires -Version 5.1
<#
.SYNOPSIS
    Shared assertion and test suite summary helpers for CRB PowerShell test suites.
#>

Set-StrictMode -Version Latest

$_crbTestOrderPath = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'shared\test\TestOrder.ps1'
if (-not [System.IO.File]::Exists($_crbTestOrderPath)) {
    throw "Required shared TestOrder helper not found: '$_crbTestOrderPath'."
}
. $_crbTestOrderPath
Remove-Variable -Name _crbTestOrderPath -ErrorAction SilentlyContinue

function Initialize-CrbTestCounters {
    $script:passed = 0
    $script:failed = 0
    $script:registeredCrbTests = New-Object 'System.Collections.Generic.List[object]'
}

function Assert-Test {
    param(
        [string]$Name,
        [scriptblock]$Body
    )
    if ($null -eq $script:registeredCrbTests) {
        $script:registeredCrbTests = New-Object 'System.Collections.Generic.List[object]'
    }
    $script:registeredCrbTests.Add([pscustomobject]@{
        Name = $Name
        Body = $Body
    })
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

    if ($null -eq $script:registeredCrbTests -or $script:registeredCrbTests.Count -eq 0) {
        return
    }

    $pending = @($script:registeredCrbTests.ToArray())
    $script:registeredCrbTests.Clear()

    $ordered = Get-OrderedTestItems -Items $pending -Mode $Mode -Seed $Seed -Salt $Salt

    foreach ($tc in $ordered) {
        try {
            & $tc.Body
            Write-Host "[PASS] $($tc.Name)" -ForegroundColor Green
            $script:passed++
        }
        catch {
            Write-Host "[FAIL] $($tc.Name): $($_.Exception.Message)" -ForegroundColor Red
            $script:failed++
        }
    }
}

function Assert-True {
    param(
        [bool]$Condition,
        [string]$Message
    )
    if (-not $Condition) {
        throw $Message
    }
}

function Assert-Equal {
    param(
        $Actual,
        $Expected,
        [string]$Message
    )
    if ($Actual -ne $Expected) {
        throw "$Message (expected='$Expected', actual='$Actual')"
    }
}

function Assert-Throws {
    param(
        [scriptblock]$Body,
        [string]$ExpectedPattern = '',
        [string]$Message = 'Expected exception'
    )
    $threw = $false
    $errMsg = ""
    try {
        & $Body | Out-Null
    }
    catch {
        $threw = $true
        $errMsg = $_.Exception.Message
    }
    if (-not $threw) {
        throw "$Message (did not throw)"
    }
    if ($ExpectedPattern -and ($errMsg -notmatch $ExpectedPattern)) {
        throw "$Message (error '$errMsg' did not match '$ExpectedPattern')"
    }
}

function Complete-CrbTestSuite {
    param(
        [string]$SuiteName
    )
    $unexecutedCount = if ($null -ne $script:registeredCrbTests) { $script:registeredCrbTests.Count } else { 0 }
    if ($unexecutedCount -gt 0) {
        $unexecutedNames = @($script:registeredCrbTests | ForEach-Object { $_.Name }) -join '; '
        Write-Host "[FAIL] ${SuiteName}: $unexecutedCount registered test case(s) were never executed (missing Invoke-RegisteredCrbTests): $unexecutedNames" -ForegroundColor Red
    }
    Write-Host ""
    Write-Host ("${SuiteName} Summary: {0} passed, {1} failed." -f $script:passed, $script:failed) -ForegroundColor Cyan
    if ($script:failed -gt 0 -or $unexecutedCount -gt 0) {
        exit 1
    }
    exit 0
}

Initialize-CrbTestCounters
