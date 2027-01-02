#Requires -Version 5.1
# Note: NEVER dot-source _ps-common.ps1, CrbCore.ps1, CrbConfig.ps1, or ProcessLiveness.ps1 at top level here;
# probe-provisioner-mutex.ps1 dot-sources this file directly to preserve 0ms Add-Type overhead.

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

function Invoke-WorkerConfigRmw {
    param([object]$ArgsObj)

    $configPath = [string](Get-AgyPropertyValue -Object $ArgsObj -Name 'configPath' -Default '')
    if ([string]::IsNullOrWhiteSpace($configPath)) {
        throw 'Missing configPath.'
    }

    $content = [string](Get-AgyPropertyValue -Object $ArgsObj -Name 'content' -Default '')

    $null = Invoke-WithCrbMutex -MutexName 'Local\Crb-ConfigJson' -ScriptBlock {
        Write-FileAtomicUtf8 -Path $configPath -Content $content -EnsureParentDir
    }

    return [ordered]@{ ok = $true }
}

function Invoke-WorkerProjectsRmw {
    param([object]$ArgsObj)

    $projectsPath = [string](Get-AgyPropertyValue -Object $ArgsObj -Name 'projectsPath' -Default '')
    if ([string]::IsNullOrWhiteSpace($projectsPath)) {
        throw 'Missing projectsPath.'
    }

    $mode = [string](Get-AgyPropertyValue -Object $ArgsObj -Name 'mode' -Default '')

    $null = Invoke-WithCrbMutex -MutexName 'Local\Crb-ProjectsJson' -ScriptBlock {
        if ($mode -eq 'write') {
            $content = [string](Get-AgyPropertyValue -Object $ArgsObj -Name 'content' -Default '')
            Write-FileAtomicUtf8 -Path $projectsPath -Content $content -EnsureParentDir
        }
        else {
            $store = Read-CrbProjectsUnlocked -Path $projectsPath
            $changed = $false

            $removeKeysRaw = @(Get-AgyPropertyValue -Object $ArgsObj -Name 'removeKeys' -Default @())
            foreach ($k in $removeKeysRaw) {
                $ks = [string]$k
                if (-not [string]::IsNullOrWhiteSpace($ks) -and $store.projects.Contains($ks)) {
                    $store.projects.Remove($ks)
                    $changed = $true
                }
            }

            $pruneMissingSources = [bool](Get-AgyPropertyValue -Object $ArgsObj -Name 'pruneMissingSources' -Default $false)
            if ($pruneMissingSources) {
                $toDrop = New-Object System.Collections.Generic.List[string]
                foreach ($k in @($store.projects.Keys)) {
                    $v = $store.projects[$k]
                    $sp = Get-AgyPropertyValue -Object $v -Name 'sourcePath' -Default ''
                    if ([string]::IsNullOrWhiteSpace([string]$sp) -or (-not [System.IO.Directory]::Exists([string]$sp))) {
                        $toDrop.Add([string]$k)
                    }
                }
                foreach ($dk in $toDrop) {
                    $store.projects.Remove($dk)
                    $changed = $true
                }
            }

            if ($changed -or (-not [System.IO.File]::Exists($projectsPath))) {
                $json = $store | ConvertTo-Json -Depth 10
                Write-FileAtomicUtf8 -Path $projectsPath -Content ($json + "`n") -EnsureParentDir
            }
        }
    }

    return [ordered]@{ ok = $true }
}

function Invoke-WorkerQueryLocks {
    param([object]$ArgsObj)

    $out = [ordered]@{}
    $pidsRaw = Get-AgyPropertyValue -Object $ArgsObj -Name 'pids' -Default @()
    foreach ($pRaw in @($pidsRaw)) {
        $pidVal = 0
        if ([int]::TryParse([string]$pRaw, [ref]$pidVal) -and $pidVal -gt 0) {
            $info = Get-AgyProcessLiveness -ProcessId $pidVal
            $out[[string]$pidVal] = [ordered]@{
                alive            = [bool]$info.Alive
                unverified       = [bool]$info.Unverified
                startFileTimeUtc = $info.StartFileTimeUtc
            }
        }
    }

    return $out
}

function Invoke-WorkerDetectEnv {
    param(
        [object]$ArgsObj,
        [string]$AuthoritativeCatalogPath = ''
    )

    $tempRelPath = [string](Get-AgyPropertyValue -Object $ArgsObj -Name 'tempRelPath' -Default '' -TrimString)
    $activeDriveLetter = [string](Get-AgyPropertyValue -Object $ArgsObj -Name 'activeDriveLetter' -Default '' -TrimString)

    $ErrorActionPreference = 'SilentlyContinue'
    try {
        $envDisc = Get-CrbEnvironmentDiscovery -TempRelPath $tempRelPath -ActiveDriveLetter $activeDriveLetter
        $aimTrust = Get-AimTrustInspection -CatalogPath $AuthoritativeCatalogPath
    }
    finally {
        $ErrorActionPreference = 'Stop'
    }

    return [ordered]@{
        aimToolkit = [ordered]@{
            installed      = [bool]$envDisc.aimInstalled
            version        = $envDisc.aimVersion
            phdskmntStatus = [string]$envDisc.phdskmntStatus
            rebootPending  = [bool]$envDisc.rebootPending
            trust          = $aimTrust
        }
        aimDisks               = @($envDisc.aimDisks)
        defenderAvailable      = [bool]$envDisc.defenderAvailable
        freeDriveLetters       = @($envDisc.freeDriveLetters)
        recommendedDriveLetter = [string]$envDisc.recommendedDriveLetter
        recommendedSizeGB      = [int]$envDisc.recommendedSizeGB
        maxStaticSizeGB        = [int]$envDisc.maxStaticSizeGB
        totalVisibleMemoryGB   = [double]$envDisc.totalVisibleMemoryGB
    }
}

function Invoke-WorkerProbeProvisionerMutex {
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
            return $res
        }
    }

    return [ordered]@{
        held       = $false
        abandoned  = $anyAbandoned
        unverified = $false
    }
}
