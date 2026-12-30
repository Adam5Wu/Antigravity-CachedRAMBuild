#Requires -Version 5.1
<#
.SYNOPSIS
    Shared HTTP API and config fixture helpers for CRB cross-plugin synergy test suites.
#>

Set-StrictMode -Version Latest

function Invoke-CrbApi {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [int]$Port,

        [Parameter(Mandatory = $true)]
        [string]$Path,

        [Parameter(Mandatory = $false)]
        [hashtable]$Body = @{},

        [Parameter(Mandatory = $false)]
        [string]$Token = 'synergy-tok'
    )

    $url = "http://127.0.0.1:${Port}${Path}"
    $jsonBody = $Body | ConvertTo-Json -Depth 8
    $req = [System.Net.HttpWebRequest]::Create($url)
    $req.Method = 'POST'
    $req.ContentType = 'application/json; charset=utf-8'
    $req.Headers['x-sidecar-token'] = $Token
    $req.Proxy = $null
    $req.KeepAlive = $false
    $req.Timeout = 45000
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($jsonBody)
    $req.ContentLength = $bytes.Length
    $s = $req.GetRequestStream()
    $s.Write($bytes, 0, $bytes.Length)
    $s.Close()
    try {
        $resp = [System.Net.HttpWebResponse]$req.GetResponse()
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream())
        $txt = $sr.ReadToEnd()
        $sr.Close()
        $code = [int]$resp.StatusCode
        $resp.Close()
        return [pscustomobject]@{ Status = $code; Json = ($txt | ConvertFrom-Json); Text = $txt }
    }
    catch [System.Net.WebException] {
        $wResp = [System.Net.HttpWebResponse]$_.Exception.Response
        if ($null -eq $wResp) { throw }
        $sr = New-Object System.IO.StreamReader($wResp.GetResponseStream())
        $txt = $sr.ReadToEnd()
        $sr.Close()
        $code = [int]$wResp.StatusCode
        $wResp.Close()
        return [pscustomobject]@{ Status = $code; Json = ($txt | ConvertFrom-Json); Text = $txt }
    }
}

function Write-SynergyConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ConfigPath,

        [Parameter(Mandatory = $true)]
        [string]$DriveLetter,

        [Parameter(Mandatory = $false)]
        [object]$PendingJob = $null
    )

    $obj = [ordered]@{
        schemaVersion = 1
        state         = 'active'
        ownershipMode = 'managed'
        pendingJob    = $PendingJob
        volume        = [ordered]@{
            driveLetter       = $DriveLetter
            sizeGB            = 4
            dynamic           = $true
            blockSizeExp      = 17
            fileSystem        = 'NTFS'
            label             = 'SYNERGY'
            defenderExclusion = $false
            aimVersion        = '20250101'
        }
        build         = [ordered]@{
            rootSubfolder         = ''
            ccacheEnabled         = $false
            ccacheMaxSizeMB       = 1024
            ccachePath            = ''
            vmWarmupEnabled       = $false
            vmWarmupTriggerMB     = 1024
            vmWarmupTargetMB      = 2048
            lowSpaceWarnPct       = 10
            generateManualReadme  = $false
            extraDefaultBuildDirs = @()
        }
    }
    $dir = Split-Path -Parent $ConfigPath
    if (-not [System.IO.Directory]::Exists($dir)) {
        [System.IO.Directory]::CreateDirectory($dir) | Out-Null
    }
    $utf8NoBomLocal = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($ConfigPath, (($obj | ConvertTo-Json -Depth 6) + "`n"), $utf8NoBomLocal)
}