#Requires -Version 5.1
<#
.SYNOPSIS
    Shared Git, config.json, and workspace fixture helpers for CRB PowerShell test suites.
#>

Set-StrictMode -Version Latest

function Write-TestConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ConfigPath,

        [Parameter(Mandatory = $true)]
        [string]$State,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [AllowNull()]
        [string]$DriveLetter = '',

        [Parameter(Mandatory = $false)]
        [string]$RootSubfolder = '',

        [Parameter(Mandatory = $false)]
        [object]$PendingJob = $null,

        [Parameter(Mandatory = $false)]
        [object]$PendingPostRebootMount = $null,

        [Parameter(Mandatory = $false)]
        [bool]$CcacheEnabled = $false,

        [Parameter(Mandatory = $false)]
        [int]$CcacheMaxSizeMB = 1024,

        [Parameter(Mandatory = $false)]
        [string]$CcachePath = '',

        [Parameter(Mandatory = $false)]
        [bool]$VmWarmupEnabled = $false,

        [Parameter(Mandatory = $false)]
        [int]$VmWarmupMinMB = 512,

        [Parameter(Mandatory = $false)]
        [int]$VmWarmupTargetMB = 2048,

        [Parameter(Mandatory = $false)]
        [ValidateRange(5, 20)]
        [int]$LowSpaceWarnPct = 10,

        [Parameter(Mandatory = $false)]
        [string[]]$ExtraDefaultBuildDirs = @(),

        [Parameter(Mandatory = $false)]
        [string]$Label = 'TESTRAM',

        [Parameter(Mandatory = $false)]
        [string]$AimVersion = '1.0.0',

        [Parameter(Mandatory = $false)]
        [Nullable[bool]]$PioLibDepsPoolEnabled = $null
    )

    $buildObj = [ordered]@{
        rootSubfolder         = $RootSubfolder
        ccacheEnabled         = $CcacheEnabled
        ccacheMaxSizeMB       = $CcacheMaxSizeMB
        ccachePath            = $CcachePath
        vmWarmupEnabled       = $VmWarmupEnabled
        vmWarmupMinMB         = $VmWarmupMinMB
        vmWarmupTargetMB      = $VmWarmupTargetMB
        lowSpaceWarnPct       = $LowSpaceWarnPct
        extraDefaultBuildDirs = @($ExtraDefaultBuildDirs)
    }
    if ($null -ne $PioLibDepsPoolEnabled) {
        $buildObj['pioLibDepsPoolEnabled'] = [bool]$PioLibDepsPoolEnabled
    }

    $obj = [ordered]@{
        schemaVersion = 1
        state         = $State
        ownershipMode = 'managed'
        pendingJob    = $PendingJob
        volume        = [ordered]@{
            driveLetter       = $DriveLetter
            sizeGB            = 4
            dynamic           = $true
            blockSizeExp      = 17
            fileSystem        = 'NTFS'
            label             = $Label
            defenderExclusion = $false
            aimVersion        = $AimVersion
        }
        build         = $buildObj
    }
    if ($null -ne $PendingPostRebootMount) {
        $obj['pendingPostRebootMount'] = $PendingPostRebootMount
    }

    $dir = Split-Path -Parent $ConfigPath
    if (-not [System.IO.Directory]::Exists($dir)) {
        [System.IO.Directory]::CreateDirectory($dir) | Out-Null
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($ConfigPath, (($obj | ConvertTo-Json -Depth 6) + "`n"), $utf8NoBom)
}

function Invoke-GitStrict {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string[]]$GitArgs,

        [Parameter(Mandatory = $false)]
        [switch]$AllowFailure
    )

    $prevEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        $out = (& git @GitArgs 2>&1 | Out-String)
        $ec = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $prevEap
    }
    $global:LASTEXITCODE = $ec
    if ((-not $AllowFailure) -and ($ec -ne 0)) {
        throw "git $($GitArgs -join ' ') failed (exit $ec): $out"
    }
    return $out.Trim()
}

if (-not (Get-Command 'Test-IsSubPath' -ErrorAction SilentlyContinue)) {
    function Test-IsSubPath {
        [CmdletBinding()]
        param(
            [Parameter(Mandatory = $true)]
            [string]$ParentPath,

            [Parameter(Mandatory = $true)]
            [string]$ChildPath
        )

        $normParent = [System.IO.Path]::GetFullPath($ParentPath)
        if ($normParent.Length -gt 3) { $normParent = $normParent.TrimEnd('\', '/') }
        $normChild = [System.IO.Path]::GetFullPath($ChildPath)
        if ($normChild.Length -gt 3) { $normChild = $normChild.TrimEnd('\', '/') }

        if ($normChild.Equals($normParent, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $true
        }

        $prefix = $normParent.TrimEnd('\') + '\'
        return $normChild.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)
    }
}

function Reset-CrbTestCaseState {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$RamDrive,

        [Parameter(Mandatory = $false)]
        [string]$ConfigPath = '',

        [Parameter(Mandatory = $false)]
        [string]$ProjectsPath = '',

        [Parameter(Mandatory = $false)]
        [string[]]$ProjectPaths = @(),

        [Parameter(Mandatory = $false)]
        [string[]]$CleanupFileNames = @(),

        [Parameter(Mandatory = $false)]
        [string[]]$RamSubdirs = @('builds', 'cache', 'plugins', 'temp', 'tests')
    )

    if ([string]::IsNullOrWhiteSpace($ConfigPath) -and (Get-Command 'Get-CrbDataDir' -ErrorAction SilentlyContinue)) {
        $ConfigPath = Join-Path (Get-CrbDataDir) 'config.json'
    }
    if ([string]::IsNullOrWhiteSpace($ProjectsPath) -and (Get-Command 'Get-CrbProjectsPath' -ErrorAction SilentlyContinue)) {
        $ProjectsPath = Get-CrbProjectsPath
    }
    foreach ($p in @($ConfigPath, $ProjectsPath)) {
        if (-not [string]::IsNullOrWhiteSpace($p) -and [System.IO.File]::Exists($p)) {
            [System.IO.File]::Delete($p)
        }
    }
    foreach ($projPath in @($ProjectPaths)) {
        if (-not [string]::IsNullOrWhiteSpace($projPath) -and [System.IO.Directory]::Exists($projPath)) {
            $di = New-Object System.IO.DirectoryInfo($projPath)
            foreach ($sub in $di.GetDirectories()) {
                if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    [System.IO.Directory]::Delete($sub.FullName, $false)
                }
            }
            foreach ($fn in @($CleanupFileNames)) {
                if (-not [string]::IsNullOrWhiteSpace($fn)) {
                    $fp = Join-Path $projPath $fn
                    if ([System.IO.File]::Exists($fp)) {
                        [System.IO.File]::Delete($fp)
                    }
                }
            }
        }
    }
    foreach ($top in @($RamSubdirs)) {
        if (-not [string]::IsNullOrWhiteSpace($top)) {
            $ramSub = "${RamDrive}:\$top"
            if (Test-PathEntryExists -Path $ramSub) {
                Remove-DirectoryTreeSafe -Path $ramSub
            }
        }
    }
}
