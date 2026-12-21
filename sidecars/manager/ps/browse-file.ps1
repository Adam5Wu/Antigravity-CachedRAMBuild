#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)

$rawB64 = $env:CRB_PS_ARGS_B64
$argsObj = if ([string]::IsNullOrWhiteSpace($rawB64)) {
    [pscustomobject]@{}
} else {
    [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($rawB64)) | ConvertFrom-Json
}

function Get-OptionalStringArg {
    param([object]$Obj, [string]$Name, [string]$DefaultValue = '')
    if ($null -eq $Obj) { return $DefaultValue }
    $prop = $Obj.PSObject.Properties[$Name]
    if ($null -eq $prop -or $null -eq $prop.Value) { return $DefaultValue }
    $str = [string]$prop.Value
    if ([string]::IsNullOrWhiteSpace($str)) { return $DefaultValue }
    return $str.Trim()
}

$title = Get-OptionalStringArg -Obj $argsObj -Name 'title' -DefaultValue 'Select AIM Toolkit Package'
$filter = Get-OptionalStringArg -Obj $argsObj -Name 'filter' -DefaultValue 'AIM Toolkit Package (*.zip;*.cab)|*.zip;*.cab|All files (*.*)|*.*'
$rawInitial = Get-OptionalStringArg -Obj $argsObj -Name 'initialDir' -DefaultValue ''

$resolvedInitialDir = ''
if (-not [string]::IsNullOrWhiteSpace($rawInitial)) {
    $cand = $rawInitial.Trim()
    # Reject UNC / device paths before any filesystem probe
    if (($cand -notmatch '^[/\\]{2}') -and ($cand -match '^[A-Za-z]:[\\/]')) {
        try {
            if ([System.IO.Directory]::Exists($cand)) {
                $resolvedInitialDir = $cand
            }
            elseif ([System.IO.File]::Exists($cand)) {
                $parentDir = [System.IO.Path]::GetDirectoryName($cand)
                if (-not [string]::IsNullOrWhiteSpace($parentDir) -and [System.IO.Directory]::Exists($parentDir)) {
                    $resolvedInitialDir = $parentDir
                }
            }
            else {
                $parentDir = [System.IO.Path]::GetDirectoryName($cand)
                if (-not [string]::IsNullOrWhiteSpace($parentDir) -and ($parentDir -notmatch '^[/\\]{2}') -and [System.IO.Directory]::Exists($parentDir)) {
                    $resolvedInitialDir = $parentDir
                }
            }
        }
        catch {
            $resolvedInitialDir = ''
        }
    }
}

if ([string]::IsNullOrWhiteSpace($resolvedInitialDir)) {
    $userProfile = $env:USERPROFILE
    if ([string]::IsNullOrWhiteSpace($userProfile)) {
        $userProfile = [Environment]::GetFolderPath('UserProfile')
    }
    if (-not [string]::IsNullOrWhiteSpace($userProfile)) {
        $downloadsDir = [System.IO.Path]::Combine($userProfile, 'Downloads')
        if ([System.IO.Directory]::Exists($downloadsDir)) {
            $resolvedInitialDir = $downloadsDir
        }
        elseif ([System.IO.Directory]::Exists($userProfile)) {
            $resolvedInitialDir = $userProfile
        }
    }
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$owner = $null
$dlg = $null
try {
    $owner = New-Object System.Windows.Forms.Form
    $owner.TopMost = $true
    $owner.ShowInTaskbar = $false
    $owner.Opacity = 0
    $owner.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    $owner.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterScreen
    $owner.Size = New-Object System.Drawing.Size(1, 1)

    $dlg = New-Object System.Windows.Forms.OpenFileDialog
    $dlg.Title = $title
    $dlg.Filter = $filter
    if (-not [string]::IsNullOrWhiteSpace($resolvedInitialDir)) {
        $dlg.InitialDirectory = $resolvedInitialDir
    }
    $dlg.CheckFileExists = $true
    $dlg.DereferenceLinks = $true
    $dlg.Multiselect = $false
    $dlg.RestoreDirectory = $true

    $owner.Show()
    $owner.Activate()
    $res = $dlg.ShowDialog($owner)
    if ($res -eq [System.Windows.Forms.DialogResult]::OK -and (-not [string]::IsNullOrWhiteSpace($dlg.FileName))) {
        [ordered]@{
            ok        = $true
            cancelled = $false
            path      = [string]$dlg.FileName
        } | ConvertTo-Json -Compress
    }
    else {
        [ordered]@{
            ok        = $true
            cancelled = $true
            path      = $null
        } | ConvertTo-Json -Compress
    }
}
finally {
    if ($null -ne $dlg) {
        try { $dlg.Dispose() } catch {}
    }
    if ($null -ne $owner) {
        try { $owner.Close() } catch {}
        try { $owner.Dispose() } catch {}
    }
}
exit 0
