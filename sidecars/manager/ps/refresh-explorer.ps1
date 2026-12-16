#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'SilentlyContinue'
$ProgressPreference = 'SilentlyContinue'

$rawB64 = $env:CRB_PS_ARGS_B64
$argsObj = if ([string]::IsNullOrWhiteSpace($rawB64)) {
    [pscustomobject]@{ newDriveLetter = ''; oldDriveLetter = '' }
} else {
    [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($rawB64)) | ConvertFrom-Json
}

$cs = @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class CrbShellRefresh {
  [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
  public static extern bool GetVolumeNameForVolumeMountPointW(string lpszVolumeMountPoint, StringBuilder lpszVolumeName, uint cchBufferLength);
  [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
  public static extern void SHChangeNotify(int wEventId, uint uFlags, string dwItem1, IntPtr dwItem2);
  [DllImport("shell32.dll")]
  public static extern void SHChangeNotify(int wEventId, uint uFlags, IntPtr dwItem1, IntPtr dwItem2);
  [DllImport("shell32.dll")]
  public static extern int SHGetSpecialFolderLocation(IntPtr hwndOwner, int nFolder, out IntPtr ppidl);
  [DllImport("ole32.dll")]
  public static extern void CoTaskMemFree(IntPtr pv);
}
'@

if (-not ('CrbShellRefresh' -as [type])) {
    Add-Type -TypeDefinition $cs -Language CSharp | Out-Null
}

$flags = [uint32]0x1005
$newLtr = [string]$argsObj.newDriveLetter
$oldLtr = [string]$argsObj.oldDriveLetter

if ($newLtr -match '^[A-Za-z]$') {
    $drive = $newLtr.ToUpperInvariant() + ':\'
    $sb = New-Object System.Text.StringBuilder 64
    if ([CrbShellRefresh]::GetVolumeNameForVolumeMountPointW($drive, $sb, 64) -and $sb.ToString() -match '(\{[0-9a-fA-F-]+\})') {
        $guid = $Matches[1]
        try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree("Software\Microsoft\Windows\CurrentVersion\Explorer\MountPoints2\CPC\Volume\$guid", $false) } catch {}
        try {
            $mpKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("Software\Microsoft\Windows\CurrentVersion\Explorer\MountPoints2\$guid", $true)
            if ($mpKey) { $mpKey.DeleteValue('_LabelFromReg', $false); $mpKey.Close() }
        } catch {}
    }
    foreach ($ev in @(0x00000080, 0x00000040, 0x00000100, 0x00000020, 0x00002000)) {
        [CrbShellRefresh]::SHChangeNotify($ev, $flags, $drive, [IntPtr]::Zero)
    }
}

if (($oldLtr -match '^[A-Za-z]$') -and ($oldLtr.ToUpperInvariant() -ne $newLtr.ToUpperInvariant())) {
    $oldDrive = $oldLtr.ToUpperInvariant() + ':\'
    [CrbShellRefresh]::SHChangeNotify(0x00000080, $flags, $oldDrive, [IntPtr]::Zero)
}

$pidl = [IntPtr]::Zero
if ([CrbShellRefresh]::SHGetSpecialFolderLocation([IntPtr]::Zero, 0x0011, [ref]$pidl) -eq 0 -and $pidl -ne [IntPtr]::Zero) {
    try { [CrbShellRefresh]::SHChangeNotify(0x00001000, [uint32]0x1000, $pidl, [IntPtr]::Zero) } finally { [CrbShellRefresh]::CoTaskMemFree($pidl) }
}

[ordered]@{ ok = $true } | ConvertTo-Json -Compress
exit 0
