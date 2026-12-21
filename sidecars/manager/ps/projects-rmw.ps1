#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Get-CrbJsonPropertyValue {
    param(
        [Parameter(Mandatory = $false)]
        [object]$Object,

        [Parameter(Mandatory = $true)]
        [string]$Name,

        [Parameter(Mandatory = $false)]
        [object]$Default = $null
    )

    if ($null -eq $Object) {
        return $Default
    }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) {
            return $Object[$Name]
        }
        return $Default
    }
    $prop = $Object.PSObject.Properties[$Name]
    if ($null -ne $prop) {
        return $prop.Value
    }
    return $Default
}

function Invoke-WithCrbMutex {
    param(
        [Parameter(Mandatory = $true)]
        [string]$MutexName,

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
    $rawProjects = Get-CrbJsonPropertyValue $parsed 'projects' $null
    if ($null -ne $rawProjects) {
        if ($rawProjects -is [System.Collections.IDictionary]) {
            foreach ($key in $rawProjects.Keys) {
                $resultProjects[[string]$key] = $rawProjects[$key]
            }
        }
        elseif ($rawProjects -is [System.Array]) {
            foreach ($item in $rawProjects) {
                $pk = Get-CrbJsonPropertyValue $item 'projectKey' $null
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

$rawB64 = $env:CRB_PS_ARGS_B64
if ([string]::IsNullOrWhiteSpace($rawB64)) {
    throw 'Missing CRB_PS_ARGS_B64.'
}
$argsObj = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($rawB64)) | ConvertFrom-Json

# $argsObj.toolsDir is tolerated/ignored if passed by callers.
$projectsPathProp = $argsObj.PSObject.Properties['projectsPath']
$projectsPath = if ($null -ne $projectsPathProp -and $null -ne $projectsPathProp.Value) { [string]$projectsPathProp.Value } else { '' }
if ([string]::IsNullOrWhiteSpace($projectsPath)) {
    throw 'Missing projectsPath.'
}

$modeProp = $argsObj.PSObject.Properties['mode']
$mode = if ($null -ne $modeProp -and $null -ne $modeProp.Value) { [string]$modeProp.Value } else { '' }

Invoke-WithCrbMutex -MutexName 'Local\Crb-ProjectsJson' -ScriptBlock {
    if ($mode -eq 'write') {
        $contentProp = $argsObj.PSObject.Properties['content']
        $content = if ($null -ne $contentProp -and $null -ne $contentProp.Value) { [string]$contentProp.Value } else { '' }
        Write-TextFileAtomicUtf8NoBom -Path $projectsPath -Content $content
    }
    else {
        $store = Read-CrbProjectsUnlocked -Path $projectsPath
        $changed = $false

        $removeKeysProp = $argsObj.PSObject.Properties['removeKeys']
        $removeKeysRaw = if ($null -ne $removeKeysProp -and $null -ne $removeKeysProp.Value) { @($removeKeysProp.Value) } else { @() }
        foreach ($k in $removeKeysRaw) {
            $ks = [string]$k
            if (-not [string]::IsNullOrWhiteSpace($ks) -and $store.projects.Contains($ks)) {
                $store.projects.Remove($ks)
                $changed = $true
            }
        }

        $pruneProp = $argsObj.PSObject.Properties['pruneMissingSources']
        $pruneMissingSources = if ($null -ne $pruneProp -and $null -ne $pruneProp.Value) { [bool]$pruneProp.Value } else { $false }
        if ($pruneMissingSources) {
            $toDrop = New-Object System.Collections.Generic.List[string]
            foreach ($k in @($store.projects.Keys)) {
                $v = $store.projects[$k]
                $sp = Get-CrbJsonPropertyValue $v 'sourcePath' ''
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
} | Out-Null

[ordered]@{ ok = $true } | ConvertTo-Json -Compress
exit 0
