#Requires -Version 5.1
<#
.SYNOPSIS
    Shared assertion and test suite summary helpers for CRB PowerShell test suites.
#>

Set-StrictMode -Version Latest

function Initialize-CrbTestCounters {
    $script:passed = 0
    $script:failed = 0
}

function Assert-Test {
    param(
        [string]$Name,
        [scriptblock]$Body
    )
    try {
        & $Body
        Write-Host "[PASS] $Name" -ForegroundColor Green
        $script:passed++
    }
    catch {
        Write-Host "[FAIL] ${Name}: $($_.Exception.Message)" -ForegroundColor Red
        $script:failed++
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
    Write-Host ""
    Write-Host ("${SuiteName} Summary: {0} passed, {1} failed." -f $script:passed, $script:failed) -ForegroundColor Cyan
    if ($script:failed -gt 0) {
        exit 1
    }
    exit 0
}

Initialize-CrbTestCounters
