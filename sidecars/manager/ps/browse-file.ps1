#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
. (Join-Path $PSScriptRoot '_ps-common.ps1')

$argsObj = Get-CrbPsArgs -Optional

$title = [string](Get-AgyPropertyValue -Object $argsObj -Name 'title' -Default 'Select AIM Toolkit Package' -TrimString)
$filter = [string](Get-AgyPropertyValue -Object $argsObj -Name 'filter' -Default 'AIM Toolkit Package (*.zip;*.cab)|*.zip;*.cab|All files (*.*)|*.*' -TrimString)
$rawInitial = [string](Get-AgyPropertyValue -Object $argsObj -Name 'initialDir' -Default '' -TrimString)

$resolvedInitialDir = ''
if (-not [string]::IsNullOrWhiteSpace($rawInitial)) {
    $cand = $rawInitial.Trim()
    # Reject UNC / device paths before any filesystem probe
    if (($cand -notmatch '^[/\\]{2}') -and ($cand -match '^[A-Za-z]:[\\/]')) {
        try {
            if ([System.IO.Directory]::Exists($cand)) {
                $resolvedInitialDir = $cand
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
