#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Test-ProvisionerMutexName {
    param([string]$MutexName)

    $m = $null
    try {
        try {
            $m = [System.Threading.Mutex]::OpenExisting($MutexName)
        }
        catch [System.Threading.WaitHandleCannotBeOpenedException] {
            return [ordered]@{ found = $false; held = $false; abandoned = $false; unverified = $false }
        }
        catch [System.UnauthorizedAccessException] {
            return [ordered]@{ found = $true; held = $true; abandoned = $false; unverified = $true }
        }

        $acquired = $false
        try {
            $acquired = $m.WaitOne(0)
            if ($acquired) {
                return [ordered]@{ found = $true; held = $false; abandoned = $false; unverified = $false }
            }
            return [ordered]@{ found = $true; held = $true; abandoned = $false; unverified = $false }
        }
        catch [System.Threading.AbandonedMutexException] {
            $acquired = $true
            return [ordered]@{ found = $true; held = $false; abandoned = $true; unverified = $false }
        }
        finally {
            if ($acquired) {
                try { $m.ReleaseMutex() } catch {}
            }
        }
    }
    finally {
        if ($null -ne $m) {
            try { $m.Dispose() } catch {}
        }
    }
}

$anyAbandoned = $false
foreach ($mutexName in @(
    'Global\Antigravity-CRB-Provisioner-Active',
    'Local\Antigravity-CRB-Provisioner-Active',
    'Global\Antigravity-CRB-Provisioner-Install',
    'Local\Antigravity-CRB-Provisioner-Install'
)) {
    $res = Test-ProvisionerMutexName -MutexName $mutexName
    if ($res.abandoned) {
        $anyAbandoned = $true
    }
    if ($res.held) {
        $res | ConvertTo-Json -Compress
        exit 0
    }
}

[ordered]@{
    held       = $false
    abandoned  = $anyAbandoned
    unverified = $false
} | ConvertTo-Json -Compress
exit 0
