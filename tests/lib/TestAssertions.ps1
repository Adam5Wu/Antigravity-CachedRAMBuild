#Requires -Version 5.1
<#
.SYNOPSIS
    Shared assertion and test suite summary helpers for CRB PowerShell test suites.
#>

Set-StrictMode -Version Latest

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

function Get-CrbOrderedTestCasesFallback {
    param(
        [object[]]$Items,
        [string]$Mode = '',
        [Nullable[int]]$Seed = $null,
        [string]$Salt = ''
    )

    $list = @($Items)
    if ($list.Count -le 1) {
        return ,$list
    }

    $effMode = if (-not [string]::IsNullOrWhiteSpace($Mode)) {
        $Mode.Trim().ToLowerInvariant()
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:AGY_TEST_ORDER)) {
        $envMode = $env:AGY_TEST_ORDER.Trim().ToLowerInvariant()
        if ($envMode -notin @('shuffle', 'reverse', 'canonical')) {
            throw "Invalid AGY_TEST_ORDER '$($env:AGY_TEST_ORDER)'."
        }
        $envMode
    }
    else {
        'shuffle'
    }

    if ($effMode -eq 'canonical') {
        return ,$list
    }

    if ($effMode -eq 'reverse') {
        $rev = @($list.Clone())
        [System.Array]::Reverse($rev)
        return ,$rev
    }

    $effSeed = if ($null -ne $Seed) {
        if ([int]$Seed -lt 1) { throw "Seed must be a positive Int32." }
        [int]$Seed
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:AGY_TEST_SEED)) {
        $parsed = 0
        if (-not [int]::TryParse($env:AGY_TEST_SEED.Trim(), [ref]$parsed) -or $parsed -lt 1) {
            throw "Invalid AGY_TEST_SEED '$($env:AGY_TEST_SEED)'."
        }
        $parsed
    }
    else {
        $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
        try {
            $bytes = New-Object byte[] 4
            $rng.GetBytes($bytes)
            $raw = [System.BitConverter]::ToUInt32($bytes, 0)
            [int](($raw % ([uint32]2147483647)) + ([uint32]1))
        }
        finally {
            $rng.Dispose()
        }
    }

    $arr = @($list.Clone())
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        for ($i = $arr.Length - 1; $i -gt 0; $i--) {
            $tokenBytes = [System.Text.Encoding]::UTF8.GetBytes("${effSeed}:${Salt}:${i}")
            $hashBytes = $sha.ComputeHash($tokenBytes)
            $randVal = [System.BitConverter]::ToUInt32($hashBytes, 0)
            $j = [int]($randVal % [uint32]($i + 1))
            $tmp = $arr[$i]
            $arr[$i] = $arr[$j]
            $arr[$j] = $tmp
        }
    }
    finally {
        $sha.Dispose()
    }

    return ,$arr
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

    $ordered = if (Get-Command 'Get-OrderedTestItems' -ErrorAction SilentlyContinue) {
        Get-OrderedTestItems -Items $pending -Mode $Mode -Seed $Seed -Salt $Salt
    }
    else {
        Get-CrbOrderedTestCasesFallback -Items $pending -Mode $Mode -Seed $Seed -Salt $Salt
    }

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
