#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

. (Join-Path $PSScriptRoot '_ps-common.ps1')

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

$argsObj = Get-CrbPsArgs

# $argsObj.toolsDir is tolerated/ignored if passed by callers.
$projectsPath = [string](Get-CrbPsProp -Object $argsObj -Name 'projectsPath' -Default '')
if ([string]::IsNullOrWhiteSpace($projectsPath)) {
    throw 'Missing projectsPath.'
}

$mode = [string](Get-CrbPsProp -Object $argsObj -Name 'mode' -Default '')

Invoke-WithCrbMutex -MutexName 'Local\Crb-ProjectsJson' -ScriptBlock {
    if ($mode -eq 'write') {
        $content = [string](Get-CrbPsProp -Object $argsObj -Name 'content' -Default '')
        Write-TextFileAtomicUtf8NoBom -Path $projectsPath -Content $content
    }
    else {
        $store = Read-CrbProjectsUnlocked -Path $projectsPath
        $changed = $false

        $removeKeysRaw = @(Get-CrbPsProp -Object $argsObj -Name 'removeKeys' -Default @())
        foreach ($k in $removeKeysRaw) {
            $ks = [string]$k
            if (-not [string]::IsNullOrWhiteSpace($ks) -and $store.projects.Contains($ks)) {
                $store.projects.Remove($ks)
                $changed = $true
            }
        }

        $pruneMissingSources = [bool](Get-CrbPsProp -Object $argsObj -Name 'pruneMissingSources' -Default $false)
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
} | Out-Null

[ordered]@{ ok = $true } | ConvertTo-Json -Compress
exit 0
