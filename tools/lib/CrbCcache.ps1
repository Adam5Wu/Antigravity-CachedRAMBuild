#Requires -Version 5.1
Set-StrictMode -Version Latest

# ==============================================================================
# ccache Resolution, Atomic Config Sync & Stats
# ==============================================================================

function Get-CrbCcachePath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$ConfiguredPath = ""
    )

    # 1. Explicit config.build.ccachePath
    if (-not [string]::IsNullOrWhiteSpace($ConfiguredPath)) {
        $trimmed = $ConfiguredPath.Trim()
        if ([System.IO.File]::Exists($trimmed)) {
            return [System.IO.Path]::GetFullPath($trimmed)
        }
    }

    # 2. Scoop direct binary (avoids shim overhead)
    $scoopDirect = Join-CrbPath $HOME "scoop\apps\ccache\current\ccache.exe"
    if ([System.IO.File]::Exists($scoopDirect)) {
        return $scoopDirect
    }

    # 3. Portable DATA_DIR\bin\ccache.exe
    $portableExe = Join-CrbPath (Get-CrbDataDir) "bin\ccache.exe"
    if ([System.IO.File]::Exists($portableExe)) {
        return $portableExe
    }

    # 4. PATH fallback
    $cmd = Get-Command "ccache" -ErrorAction SilentlyContinue
    if ($null -ne $cmd -and (-not [string]::IsNullOrWhiteSpace($cmd.Source)) -and [System.IO.File]::Exists($cmd.Source)) {
        return $cmd.Source
    }

    return $null
}

function Sync-CcacheConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamDiskRoot,

        [Parameter(Mandatory = $false)]
        [int]$CcacheMaxSizeMB = 2048
    )

    if ($CcacheMaxSizeMB -le 0) {
        $CcacheMaxSizeMB = 2048
    }

    $normRoot = Normalize-RamDiskRoot -RamDiskRoot $RamDiskRoot
    $cacheDir = Join-CrbPath $normRoot "cache"
    $ccacheDir = Join-CrbPath $cacheDir "ccache"
    if (-not [System.IO.Directory]::Exists($ccacheDir)) {
        [System.IO.Directory]::CreateDirectory($ccacheDir) | Out-Null
    }

    $confPath = Join-CrbPath $ccacheDir "ccache.conf"
    $targetLine = "max_size = ${CcacheMaxSizeMB}Mi"
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

    $existing = $null
    $newContent = $targetLine + "`n"
    if ([System.IO.File]::Exists($confPath)) {
        $existing = [System.IO.File]::ReadAllText($confPath, $utf8NoBom)
        $lines = @($existing -split '\r?\n')
        $updated = New-Object System.Collections.Generic.List[string]
        $replaced = $false
        foreach ($line in $lines) {
            if ($line -match '^\s*max_size\s*=') {
                if (-not $replaced) {
                    $updated.Add($targetLine)
                    $replaced = $true
                }
            }
            elseif ($line -ne "" -or ($updated.Count -gt 0)) {
                $updated.Add($line)
            }
        }
        while ($updated.Count -gt 0 -and $updated[$updated.Count - 1] -eq "") {
            $updated.RemoveAt($updated.Count - 1)
        }
        if (-not $replaced) {
            $updated.Add($targetLine)
        }
        $newContent = ($updated -join "`n") + "`n"

        if ($existing -ceq $newContent) {
            return $confPath
        }
    }

    Write-TextFileAtomicUtf8NoBom -Path $confPath -Content $newContent
    return $confPath
}

function Get-CcacheStatsMap {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$CcacheExe
    )

    $map = @{}
    $res = Invoke-CrbExternalCommand -FilePath $CcacheExe -ArgumentList @("--print-stats") -AllowFailure -SeparateStreams
    if ($res.ExitCode -ne 0) {
        return $null
    }
    foreach ($line in @($res.StdOutLines)) {
        $parts = $line -split "`t", 2
        if ($parts.Count -eq 2) {
            $val = 0L
            if ([int64]::TryParse($parts[1].Trim(), [ref]$val)) {
                $map[$parts[0].Trim()] = $val
            }
        }
    }
    return $map
}
