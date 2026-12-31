#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$null = . (Join-Path $PSScriptRoot '_ps-common.ps1')

$procLivenessPs = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\shared\ps\ProcessLiveness.ps1'))
if ((-not (Get-Command 'Get-AgyProcessLiveness' -ErrorAction SilentlyContinue)) -and [System.IO.File]::Exists($procLivenessPs)) {
    $null = . $procLivenessPs
}

function Read-CrbProjectsUnlocked {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Path
    )

    $empty = [ordered]@{
        schemaVersion = 1
        projects      = [ordered]@{}
    }

    if (-not [System.IO.File]::Exists($Path)) {
        return $empty
    }

    $utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
    $rawText = [System.IO.File]::ReadAllText($Path, $utf8Strict)
    if ([string]::IsNullOrWhiteSpace($rawText)) {
        return $empty
    }

    $parsed = $rawText | ConvertFrom-Json
    if ($null -eq $parsed) {
        return $empty
    }

    $resultProjects = [ordered]@{}
    $rawProjects = Get-CrbPsProp -Object $parsed -Name 'projects' -Default $null
    if ($null -ne $rawProjects) {
        if ($rawProjects -is [System.Collections.IDictionary]) {
            foreach ($key in $rawProjects.Keys) {
                $resultProjects[[string]$key] = $rawProjects[$key]
            }
        }
        elseif ($rawProjects -is [System.Array]) {
            foreach ($item in $rawProjects) {
                $pk = Get-CrbPsProp -Object $item -Name 'projectKey' -Default $null
                if (-not [string]::IsNullOrWhiteSpace([string]$pk)) {
                    $resultProjects[[string]$pk] = $item
                }
            }
        }
        else {
            foreach ($prop in $rawProjects.PSObject.Properties) {
                $resultProjects[$prop.Name] = $prop.Value
            }
        }
    }

    return [ordered]@{
        schemaVersion = 1
        projects      = $resultProjects
    }
}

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

    $configPath = [string](Get-CrbPsProp -Object $ArgsObj -Name 'configPath' -Default '')
    if ([string]::IsNullOrWhiteSpace($configPath)) {
        throw 'Missing configPath.'
    }

    $content = [string](Get-CrbPsProp -Object $ArgsObj -Name 'content' -Default '')

    $null = Invoke-WithCrbMutex -MutexName 'Local\Crb-ConfigJson' -ScriptBlock {
        Write-TextFileAtomicUtf8NoBom -Path $configPath -Content $content
    }

    return [ordered]@{ ok = $true }
}

function Invoke-WorkerProjectsRmw {
    param([object]$ArgsObj)

    $projectsPath = [string](Get-CrbPsProp -Object $ArgsObj -Name 'projectsPath' -Default '')
    if ([string]::IsNullOrWhiteSpace($projectsPath)) {
        throw 'Missing projectsPath.'
    }

    $mode = [string](Get-CrbPsProp -Object $ArgsObj -Name 'mode' -Default '')

    $null = Invoke-WithCrbMutex -MutexName 'Local\Crb-ProjectsJson' -ScriptBlock {
        if ($mode -eq 'write') {
            $content = [string](Get-CrbPsProp -Object $ArgsObj -Name 'content' -Default '')
            Write-TextFileAtomicUtf8NoBom -Path $projectsPath -Content $content
        }
        else {
            $store = Read-CrbProjectsUnlocked -Path $projectsPath
            $changed = $false

            $removeKeysRaw = @(Get-CrbPsProp -Object $ArgsObj -Name 'removeKeys' -Default @())
            foreach ($k in $removeKeysRaw) {
                $ks = [string]$k
                if (-not [string]::IsNullOrWhiteSpace($ks) -and $store.projects.Contains($ks)) {
                    $store.projects.Remove($ks)
                    $changed = $true
                }
            }

            $pruneMissingSources = [bool](Get-CrbPsProp -Object $ArgsObj -Name 'pruneMissingSources' -Default $false)
            if ($pruneMissingSources) {
                $toDrop = New-Object System.Collections.Generic.List[string]
                foreach ($k in @($store.projects.Keys)) {
                    $v = $store.projects[$k]
                    $sp = Get-CrbPsProp -Object $v -Name 'sourcePath' -Default ''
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
                Write-TextFileAtomicUtf8NoBom -Path $projectsPath -Content ($json + "`n")
            }
        }
    }

    return [ordered]@{ ok = $true }
}

function Invoke-WorkerQueryLocks {
    param([object]$ArgsObj)

    $out = [ordered]@{}
    $pidsRaw = Get-CrbPsProp -Object $ArgsObj -Name 'pids' -Default @()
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

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$reader = New-Object System.IO.StreamReader([Console]::OpenStandardInput(), $utf8NoBom)
$writer = New-Object System.IO.StreamWriter([Console]::OpenStandardOutput(), $utf8NoBom)
$writer.AutoFlush = $true

try {
    $writer.WriteLine('{"ready":true}')

    while ($null -ne ($line = $reader.ReadLine())) {
        if ($line.Length -gt 0 -and $line[0] -eq [char]0xFEFF) {
            $line = $line.Substring(1)
        }
        if ([string]::IsNullOrWhiteSpace($line)) {
            continue
        }

        $reqId = $null
        try {
            $ErrorActionPreference = 'Stop'
            $req = $line | ConvertFrom-Json
            if ($null -eq $req) {
                throw 'Empty worker request.'
            }
            $reqId = Get-CrbPsProp -Object $req -Name 'id' -Default $null
            $op = [string](Get-CrbPsProp -Object $req -Name 'op' -Default '')
            $argsObj = Get-CrbPsProp -Object $req -Name 'args' -Default ([pscustomobject]@{})

            $res = switch ($op) {
                'config-rmw' { Invoke-WorkerConfigRmw -ArgsObj $argsObj }
                'projects-rmw' { Invoke-WorkerProjectsRmw -ArgsObj $argsObj }
                'query-locks' { Invoke-WorkerQueryLocks -ArgsObj $argsObj }
                'probe-provisioner-mutex' { Invoke-WorkerProbeProvisionerMutex }
                default { throw "Unknown worker operation '$op'." }
            }

            $respJson = ([ordered]@{
                id     = $reqId
                ok     = $true
                result = $res
            }) | ConvertTo-Json -Depth 10 -Compress
            $writer.WriteLine($respJson)
        }
        catch {
            $errMsg = if ($null -ne $_.Exception -and (-not [string]::IsNullOrWhiteSpace($_.Exception.Message))) {
                [string]$_.Exception.Message
            }
            else {
                [string]$_
            }
            $errJson = ([ordered]@{
                id    = $reqId
                ok    = $false
                error = $errMsg
            }) | ConvertTo-Json -Depth 4 -Compress
            $writer.WriteLine($errJson)
        }
    }
}
finally {
    try { $writer.Dispose() } catch {}
    try { $reader.Dispose() } catch {}
}

exit 0
