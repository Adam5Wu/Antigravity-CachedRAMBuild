#Requires -Version 5.1
Set-StrictMode -Version Latest
# Note: NEVER set $ErrorActionPreference in _ps-common.ps1; callers control their own policy.

function Get-CrbPsArgs {
    param(
        [Parameter(Mandatory = $false)]
        [switch]$Optional
    )

    $rawB64 = $env:CRB_PS_ARGS_B64
    if ([string]::IsNullOrWhiteSpace($rawB64)) {
        if ($Optional) {
            return [pscustomobject]@{}
        }
        throw 'Missing CRB_PS_ARGS_B64.'
    }

    $jsonText = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($rawB64))
    if ([string]::IsNullOrWhiteSpace($jsonText)) {
        if ($Optional) {
            return [pscustomobject]@{}
        }
        return [pscustomobject]@{}
    }

    $parsed = $jsonText | ConvertFrom-Json
    if ($null -eq $parsed) {
        return [pscustomobject]@{}
    }
    return $parsed
}

function Get-CrbPsProp {
    param(
        [Parameter(Mandatory = $false, Position = 0)]
        [object]$Object,

        [Parameter(Mandatory = $true, Position = 1)]
        [string]$Name,

        [Parameter(Mandatory = $false, Position = 2)]
        [object]$Default = $null,

        [Parameter(Mandatory = $false)]
        [switch]$TrimString
    )

    $val = $Default
    if ($null -ne $Object) {
        if ($Object -is [System.Collections.IDictionary]) {
            if ($Object.Contains($Name)) {
                $raw = $Object[$Name]
                if ($null -ne $raw) {
                    $val = $raw
                }
            }
        }
        else {
            $prop = $Object.PSObject.Properties[$Name]
            if ($null -ne $prop -and $null -ne $prop.Value) {
                $val = $prop.Value
            }
        }
    }

    if ($TrimString) {
        if ($null -eq $val) {
            return $Default
        }
        $str = [string]$val
        if ([string]::IsNullOrWhiteSpace($str)) {
            return $Default
        }
        return $str.Trim()
    }

    return $val
}

function Invoke-WithCrbMutex {
    param(
        [Parameter(Mandatory = $false)]
        [string]$MutexName = 'Local\Crb-ProjectsJson',

        [Parameter(Mandatory = $false)]
        [int]$TimeoutMs = 15000,

        [Parameter(Mandatory = $true)]
        [scriptblock]$ScriptBlock
    )

    $mutex = $null
    $acquired = $false
    try {
        $mutex = New-Object System.Threading.Mutex($false, $MutexName)
        try {
            $acquired = $mutex.WaitOne($TimeoutMs)
        }
        catch [System.Threading.AbandonedMutexException] {
            $acquired = $true
        }

        if (-not $acquired) {
            throw "Timed out after $TimeoutMs ms waiting for mutex '$MutexName'."
        }

        return (& $ScriptBlock)
    }
    finally {
        if ($acquired -and ($null -ne $mutex)) {
            try {
                $mutex.ReleaseMutex()
            }
            catch {}
        }
        if ($null -ne $mutex) {
            try {
                $mutex.Dispose()
            }
            catch {}
        }
    }
}

function Write-TextFileAtomicUtf8NoBom {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Content
    )

    $fullPath = [System.IO.Path]::GetFullPath($Path)
    $parentDir = [System.IO.Path]::GetDirectoryName($fullPath)
    if (-not [string]::IsNullOrWhiteSpace($parentDir) -and (-not [System.IO.Directory]::Exists($parentDir))) {
        [System.IO.Directory]::CreateDirectory($parentDir) | Out-Null
    }

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $tmpPath = "$fullPath.tmp.$PID.$([Guid]::NewGuid().ToString('N'))"

    try {
        [System.IO.File]::WriteAllText($tmpPath, $Content, $utf8NoBom)

        $maxAttempts = 8
        $lastErr = $null
        for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
            try {
                if ([System.IO.File]::Exists($fullPath)) {
                    [System.IO.File]::Replace($tmpPath, $fullPath, [NullString]::Value)
                }
                else {
                    [System.IO.File]::Move($tmpPath, $fullPath)
                }
                $lastErr = $null
                break
            }
            catch {
                $lastErr = $_
                if ($attempt -lt $maxAttempts) {
                    Start-Sleep -Milliseconds (25 * $attempt)
                }
            }
        }

        if ($null -ne $lastErr) {
            throw $lastErr
        }
    }
    finally {
        if ([System.IO.File]::Exists($tmpPath)) {
            try {
                [System.IO.File]::Delete($tmpPath)
            }
            catch {}
        }
    }
}

function Test-CrbAuthenticodeSigner {
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [string]$FilePath,

        [Parameter(Mandatory = $true, Position = 1)]
        [string]$ExpectedCn
    )

    $sig = Get-AuthenticodeSignature -LiteralPath $FilePath -ErrorAction Stop
    if ($null -eq $sig -or $sig.Status -ne [System.Management.Automation.SignatureStatus]::Valid) {
        $stStr = if ($null -ne $sig) { [string]$sig.Status } else { 'Null' }
        return "Authenticode signature invalid for '${FilePath}' (Status=${stStr})."
    }
    if ($null -eq $sig.SignerCertificate -or [string]::IsNullOrWhiteSpace($sig.SignerCertificate.Subject)) {
        return "Authenticode signature for '${FilePath}' is missing SignerCertificate Subject."
    }
    $escapedCn = [regex]::Escape($ExpectedCn)
    $subj = [string]$sig.SignerCertificate.Subject
    if ($subj -notmatch "(?i)(?:^|,\s*)CN=`"?${escapedCn}`"?(?:,|$)") {
        return "Authenticode signer mismatch for '${FilePath}': expected CN='${ExpectedCn}', got '${subj}'."
    }
    return $null
}

function Get-CrbFileSha256Hex {
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [string]$FilePath
    )

    $sha = [System.Security.Cryptography.SHA256]::Create()
    $fs = $null
    try {
        $fs = [System.IO.File]::Open($FilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
        $hashBytes = $sha.ComputeHash($fs)
        return ([System.BitConverter]::ToString($hashBytes) -replace '-', '').ToUpperInvariant()
    }
    finally {
        if ($null -ne $fs) { $fs.Dispose() }
        $sha.Dispose()
    }
}

function Get-CrbManifestSha256Hex {
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [System.Collections.IDictionary]$FileMap
    )

    $sortedKeys = New-Object 'System.Collections.Generic.List[string]'
    foreach ($k in $FileMap.Keys) { $sortedKeys.Add([string]$k) }
    $sortedKeys.Sort([System.StringComparer]::Ordinal)

    $manifestLines = New-Object 'System.Collections.Generic.List[string]'
    foreach ($k in $sortedKeys) {
        $manifestLines.Add("${k}=$($FileMap[$k])")
    }
    $canonicalText = ($manifestLines.ToArray() -join "`n")
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $canonicalBytes = $utf8NoBom.GetBytes($canonicalText)
    $mSha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $mHashBytes = $mSha.ComputeHash($canonicalBytes)
        return ([System.BitConverter]::ToString($mHashBytes) -replace '-', '').ToUpperInvariant()
    }
    finally {
        $mSha.Dispose()
    }
}
