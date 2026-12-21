#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'SilentlyContinue'
$ProgressPreference = 'SilentlyContinue'

if (-not ('CrbDriveProbe' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class CrbDriveProbe {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern uint QueryDosDeviceW(string lpDeviceName, StringBuilder lpTargetPath, uint ucchMax);
}
'@ -ErrorAction SilentlyContinue | Out-Null
}

# 1. AIM Toolkit install detection & Model 5B trust inspection
$aimReg = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\AIM-tk' -ErrorAction SilentlyContinue
$aimDir = 'C:\Program Files\AIM Toolkit'
$aimBinsOk = (Test-Path (Join-Path $aimDir 'aim_ll.exe')) -and (Test-Path (Join-Path $aimDir 'RamDiskUI.exe')) -and (Test-Path (Join-Path $aimDir 'RamDyn.exe'))
$aimVersion = if ($aimReg -and $aimReg.DisplayVersion) { [string]$aimReg.DisplayVersion } else { $null }
$phdskSvc = Get-Service -Name 'phdskmnt' -ErrorAction SilentlyContinue
$pfro = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager' -Name PendingFileRenameOperations -ErrorAction SilentlyContinue).PendingFileRenameOperations
$rebootPending = $false
if ($null -ne $pfro) {
    $pfroArr = @($pfro)
    $pfroCount = $pfroArr.Count
    for ($i = 0; $i -lt $pfroCount; $i += 2) {
        $src = if ($null -ne $pfroArr[$i]) { [string]$pfroArr[$i] } else { '' }
        $hasDst = ($i + 1) -lt $pfroCount
        $dst = if ($hasDst -and $null -ne $pfroArr[$i + 1]) { [string]$pfroArr[$i + 1] } elseif ($hasDst) { '' } else { $null }

        if ($hasDst -and ($src -match '(?i)^\*?\d*\\\?\?\\.*\\AIM Toolkit\\[^\\]+\.old$') -and [string]::IsNullOrWhiteSpace($dst)) {
            continue
        }

        if (($src -match '(?i)(?:phdskmnt\.sys|phdskmnt|\\AIM Toolkit\\)') -or ($null -ne $dst -and ($dst -match '(?i)(?:phdskmnt\.sys|phdskmnt|\\AIM Toolkit\\)'))) {
            $rebootPending = $true
            break
        }
    }
}

$pinnedAimVersion = '20260420'
$pinnedAimInstalledFiles = @{
    'aim_cli.exe'         = '28986A8432CD4612A29F9EDDD01F41F364C9DDF658F38BDBB69FEA585058FA15'
    'aim_ll.exe'          = '667F63680654184998232D599E508D46EE16EBC4EA81580D0C3DEBB9882CE607'
    'aimapi.dll'          = '7DCA99ED272E1FFFCAD79D0A068A24E95057C28E2D3BA2EF5485617C5AF7B575'
    'aimtk-dlg.exe'       = '096293F2B09E3FAD98271506B534C9BF67AD4428083DBE776E46AB6DB329969D'
    'aimtk-svc.exe'       = 'F2E0F0D029A6C1DD551136F2E68FEA3CB4DA82026844235DE8443FCFD8827219'
    'config.exe'          = '75FA96818D6122FD2F6496D168ADD83637E4D62B8F8FE293A8C4D1B5950D802D'
    'driver:phdskmnt.sys' = '3C23DF3D22D2BD9ED34F4BBD12713EF9ADB131B6178F88C0CD3DBFCBDA9DF6F9'
    'mountimg.exe'        = '7169EA487B8F9787D615AE709C3D82B4EEE5D6850E113A07AF586D0C17AE44D9'
    'ramdiskui.exe'       = '294C6FEB7A7B5C4BD0A24BB855F05605D03540C47F40D0CA4761B8C7489A94C7'
    'ramdyn.exe'          = 'D3AD871D5FA825CA93E52EA133F8F66101267859D30F58BC3F7CA87E5AAAED8B'
}

$computeManifestSha256 = {
    param([hashtable]$FileMap)
    $sortedKeys = New-Object 'System.Collections.Generic.List[string]'
    foreach ($k in $FileMap.Keys) { $sortedKeys.Add([string]$k) }
    $sortedKeys.Sort([System.StringComparer]::Ordinal)

    $manifestLines = New-Object 'System.Collections.Generic.List[string]'
    foreach ($k in $sortedKeys) {
        $manifestLines.Add("${k}=$($FileMap[$k])")
    }
    $canonicalText = ($manifestLines.ToArray() -join "`n")
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $canonicalBytes = $utf8NoBom.GetBytes($canonicalText)
    $mSha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $mHashBytes = $mSha.ComputeHash($canonicalBytes)
        return ([System.BitConverter]::ToString($mHashBytes) -replace '-', '').ToUpperInvariant()
    }
    finally {
        $mSha.Dispose()
    }
}

$pinnedAimManifestSha256 = & $computeManifestSha256 $pinnedAimInstalledFiles

$aimTrust = [ordered]@{
    status                 = 'not_installed'
    installedVersion       = $aimVersion
    recordedVersion        = $null
    recordedAtUtc          = $null
    trustSource            = $null
    manifestSha256         = $null
    recordedManifestSha256 = $null
    signatureErrors        = @()
    changedFiles           = @()
    installedFiles         = [ordered]@{}
    pinnedMatch            = $false
    pinnedVersionMismatch  = $false
    needsHklmSeed          = $false
}

if ($aimBinsOk) {
    $trustStatus = 'signature_invalid'
    $recordedVersion = $null
    $recordedAtUtc = $null
    $trustSource = $null
    $manifestSha256 = $null
    $recordedManifestSha256 = $null
    $installedFilesOrdered = [ordered]@{}
    $pinnedMatch = $false
    $pinnedVersionMismatch = $false
    $needsHklmSeed = $false
    $signatureErrors = New-Object System.Collections.Generic.List[string]
    $changedFiles = New-Object System.Collections.Generic.List[object]

    try {
        $driversDir = [System.IO.Path]::Combine([System.Environment]::SystemDirectory, 'drivers')
        $driverPath = [System.IO.Path]::Combine($driversDir, 'phdskmnt.sys')

        $aimDirSafe = $false
        if (-not [System.IO.Directory]::Exists($aimDir)) {
            $signatureErrors.Add("AIM Toolkit directory missing: '${aimDir}'.")
        }
        elseif (([System.IO.File]::GetAttributes($aimDir) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            $signatureErrors.Add("ReparsePoint detected on AIM Toolkit directory '${aimDir}'.")
        }
        else {
            $aimDirSafe = $true
        }

        $driversDirSafe = $false
        if (-not [System.IO.Directory]::Exists($driversDir)) {
            $signatureErrors.Add("System32 drivers directory missing: '${driversDir}'.")
        }
        elseif (([System.IO.File]::GetAttributes($driversDir) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            $signatureErrors.Add("ReparsePoint detected on drivers directory '${driversDir}'.")
        }
        else {
            $driversDirSafe = $true
        }

        $driverFileSafe = $false
        if ($driversDirSafe) {
            if (-not [System.IO.File]::Exists($driverPath)) {
                $signatureErrors.Add("Required signed driver missing: '${driverPath}'.")
            }
            elseif (([System.IO.File]::GetAttributes($driverPath) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                $signatureErrors.Add("ReparsePoint detected on driver '${driverPath}'.")
            }
            else {
                $driverFileSafe = $true
            }
        }

        if ($null -eq $phdskSvc) {
            $signatureErrors.Add('AIM Toolkit driver service "phdskmnt" is not registered.')
        }

        $nonReparseAimFiles = New-Object System.Collections.Generic.List[System.IO.FileInfo]
        $reparseAimFileNames = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

        if ($aimDirSafe) {
            $configExePath = [System.IO.Path]::Combine($aimDir, 'config.exe')
            if (-not [System.IO.File]::Exists($configExePath)) {
                $signatureErrors.Add("Required AIM Toolkit binary missing: '${configExePath}'.")
            }

            $dirInfo = New-Object System.IO.DirectoryInfo($aimDir)
            $topFiles = $dirInfo.GetFiles('*', [System.IO.SearchOption]::TopDirectoryOnly)
            foreach ($fi in $topFiles) {
                $ext = $fi.Extension.ToLowerInvariant()
                if ($ext -ne '.exe' -and $ext -ne '.dll') { continue }
                if (($fi.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    $signatureErrors.Add("ReparsePoint detected on AIM binary '$($fi.FullName)'.")
                    [void]$reparseAimFileNames.Add($fi.Name)
                    continue
                }
                $nonReparseAimFiles.Add($fi)
            }
        }

        $verifySig = {
            param([string]$FilePath, [string]$ExpectedCn)
            $sig = Get-AuthenticodeSignature -LiteralPath $FilePath -ErrorAction Stop
            if ($null -eq $sig -or $sig.Status -ne [System.Management.Automation.SignatureStatus]::Valid) {
                $stStr = if ($null -ne $sig) { [string]$sig.Status } else { 'Null' }
                $signatureErrors.Add("Authenticode signature invalid for '${FilePath}' (Status=${stStr}).")
                return
            }
            if ($null -eq $sig.SignerCertificate -or [string]::IsNullOrWhiteSpace($sig.SignerCertificate.Subject)) {
                $signatureErrors.Add("Authenticode signature for '${FilePath}' is missing SignerCertificate Subject.")
                return
            }
            $escapedCn = [regex]::Escape($ExpectedCn)
            $subj = [string]$sig.SignerCertificate.Subject
            if ($subj -notmatch "(?i)(?:^|,\s*)CN=`"?${escapedCn}`"?(?:,|$)") {
                $signatureErrors.Add("Authenticode signer mismatch for '${FilePath}': expected CN='${ExpectedCn}', got '${subj}'.")
            }
        }

        if ($aimDirSafe) {
            foreach ($arsenalName in @('aim_ll.exe', 'aim_cli.exe', 'aimapi.dll')) {
                if ($reparseAimFileNames.Contains($arsenalName)) { continue }
                $p = [System.IO.Path]::Combine($aimDir, $arsenalName)
                if (-not [System.IO.File]::Exists($p)) {
                    $signatureErrors.Add("Required signed binary missing: '${p}'.")
                }
                elseif (([System.IO.File]::GetAttributes($p) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                    $signatureErrors.Add("ReparsePoint detected on signed binary '${p}'.")
                }
                else {
                    & $verifySig $p 'Arsenal Consulting, Inc.'
                }
            }
        }

        if ($driverFileSafe) {
            & $verifySig $driverPath 'Microsoft Windows Hardware Compatibility Publisher'
        }

        $computeFileSha256 = {
            param([string]$FilePath)
            $sha = [System.Security.Cryptography.SHA256]::Create()
            $fs = $null
            try {
                $fs = [System.IO.File]::Open($FilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
                $hashBytes = $sha.ComputeHash($fs)
                return ([System.BitConverter]::ToString($hashBytes) -replace '-', '').ToUpperInvariant()
            }
            finally {
                if ($null -ne $fs) { $fs.Dispose() }
                $sha.Dispose()
            }
        }

        $actualFiles = @{}
        foreach ($fi in $nonReparseAimFiles) {
            $key = $fi.Name.ToLowerInvariant()
            $actualFiles[$key] = & $computeFileSha256 $fi.FullName
        }
        if ($driverFileSafe) {
            $actualFiles['driver:phdskmnt.sys'] = & $computeFileSha256 $driverPath
        }

        if ($actualFiles.Count -gt 0) {
            $sortedActualKeys = New-Object 'System.Collections.Generic.List[string]'
            foreach ($k in $actualFiles.Keys) { $sortedActualKeys.Add([string]$k) }
            $sortedActualKeys.Sort([System.StringComparer]::Ordinal)
            foreach ($k in $sortedActualKeys) {
                $installedFilesOrdered[$k] = $actualFiles[$k]
            }
            $manifestSha256 = & $computeManifestSha256 $actualFiles
        }

        $diffFileMaps = {
            param([hashtable]$ExpectedMap, [hashtable]$ActualMap)
            $diffList = New-Object System.Collections.Generic.List[object]
            $unionSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
            foreach ($k in $ExpectedMap.Keys) { [void]$unionSet.Add([string]$k) }
            foreach ($k in $ActualMap.Keys) { [void]$unionSet.Add([string]$k) }
            $unionSorted = New-Object 'System.Collections.Generic.List[string]'
            foreach ($k in $unionSet) { $unionSorted.Add($k) }
            $unionSorted.Sort([System.StringComparer]::Ordinal)

            foreach ($k in $unionSorted) {
                $inExp = $ExpectedMap.ContainsKey($k)
                $inAct = $ActualMap.ContainsKey($k)
                if ($inAct -and (-not $inExp)) {
                    $diffList.Add([ordered]@{
                        name           = $k
                        kind           = 'added'
                        recordedSha256 = $null
                        actualSha256   = $ActualMap[$k]
                    })
                }
                elseif ($inExp -and (-not $inAct)) {
                    $diffList.Add([ordered]@{
                        name           = $k
                        kind           = 'removed'
                        recordedSha256 = $ExpectedMap[$k]
                        actualSha256   = $null
                    })
                }
                elseif ($ExpectedMap[$k] -ne $ActualMap[$k]) {
                    $diffList.Add([ordered]@{
                        name           = $k
                        kind           = 'modified'
                        recordedSha256 = $ExpectedMap[$k]
                        actualSha256   = $ActualMap[$k]
                    })
                }
            }
            return ,$diffList
        }

        $recordValid = $false
        $recordedFiles = @{}
        $baseKey = $null
        $trustKey = $null
        $filesKey = $null
        try {
            $baseKey = [Microsoft.Win32.RegistryKey]::OpenBaseKey([Microsoft.Win32.RegistryHive]::LocalMachine, [Microsoft.Win32.RegistryView]::Registry64)
            $trustKey = $baseKey.OpenSubKey('SOFTWARE\CachedRamBuild\TrustedAimDigests', $false)
            if ($null -ne $trustKey) {
                $schemaRaw = $trustKey.GetValue('SchemaVersion', $null)
                $recManRaw = $trustKey.GetValue('ManifestSha256', $null)
                $schemaInt = 0
                $schemaOk = ($null -ne $schemaRaw) -and [int]::TryParse([string]$schemaRaw, [ref]$schemaInt) -and ($schemaInt -eq 1)
                $manOk = ($null -ne $recManRaw) -and (([string]$recManRaw).Trim() -match '\A[0-9a-fA-F]{64}\z')
                $filesKey = $trustKey.OpenSubKey('Files', $false)
                if ($schemaOk -and $manOk -and ($null -ne $filesKey)) {
                    $fileValNames = @($filesKey.GetValueNames())
                    if ($fileValNames.Count -gt 0) {
                        foreach ($vn in $fileValNames) {
                            if ([string]::IsNullOrEmpty($vn)) { continue }
                            $fv = $filesKey.GetValue($vn, $null)
                            $fvStr = if ($null -ne $fv) { ([string]$fv).Trim().ToUpperInvariant() } else { '' }
                            $recordedFiles[$vn.ToLowerInvariant()] = $fvStr
                        }
                        if ($recordedFiles.Count -gt 0) {
                            $recordValid = $true
                            $recordedManifestSha256 = ([string]$recManRaw).Trim().ToUpperInvariant()
                            $dvRaw = $trustKey.GetValue('DisplayVersion', $null)
                            if ($null -ne $dvRaw -and -not [string]::IsNullOrWhiteSpace([string]$dvRaw)) {
                                $recordedVersion = [string]$dvRaw
                            }
                            $atRaw = $trustKey.GetValue('RecordedAtUtc', $null)
                            if ($null -ne $atRaw -and -not [string]::IsNullOrWhiteSpace([string]$atRaw)) {
                                $recordedAtUtc = [string]$atRaw
                            }
                            $srcRaw = $trustKey.GetValue('TrustSource', $null)
                            if ($null -ne $srcRaw -and -not [string]::IsNullOrWhiteSpace([string]$srcRaw)) {
                                $trustSource = [string]$srcRaw
                            }
                        }
                    }
                }
            }
        }
        finally {
            if ($null -ne $filesKey) { $filesKey.Close() }
            if ($null -ne $trustKey) { $trustKey.Close() }
            if ($null -ne $baseKey) { $baseKey.Close() }
        }

        $pinnedDiff = if ($actualFiles.Count -gt 0) { & $diffFileMaps $pinnedAimInstalledFiles $actualFiles } else { New-Object System.Collections.Generic.List[object] }
        $isExactPinnedMatch = ($actualFiles.Count -gt 0) -and ($manifestSha256 -eq $pinnedAimManifestSha256) -and ($pinnedDiff.Count -eq 0)

        if ($recordValid) {
            $changedFiles = & $diffFileMaps $recordedFiles $actualFiles
        }

        if ($signatureErrors.Count -gt 0) {
            $trustStatus = 'signature_invalid'
            $pinnedMatch = $false
            $pinnedVersionMismatch = ($aimVersion -eq $pinnedAimVersion)
            $needsHklmSeed = $false
        }
        elseif (-not $recordValid) {
            if ($isExactPinnedMatch) {
                $trustStatus = 'verified'
                $trustSource = 'pinned-unrecorded'
                $pinnedMatch = $true
                $pinnedVersionMismatch = $false
                $needsHklmSeed = $true
                $changedFiles = New-Object System.Collections.Generic.List[object]
            }
            else {
                $trustStatus = 'unrecorded'
                $pinnedMatch = $false
                $needsHklmSeed = $false
                if ($aimVersion -eq $pinnedAimVersion) {
                    $pinnedVersionMismatch = $true
                    $changedFiles = $pinnedDiff
                }
                else {
                    $pinnedVersionMismatch = $false
                    $changedFiles = New-Object System.Collections.Generic.List[object]
                }
            }
        }
        elseif ($changedFiles.Count -gt 0 -or $manifestSha256 -ne $recordedManifestSha256) {
            $trustStatus = 'drifted'
            $pinnedMatch = $isExactPinnedMatch
            $pinnedVersionMismatch = ($aimVersion -eq $pinnedAimVersion) -and (-not $isExactPinnedMatch)
            $needsHklmSeed = $false
        }
        else {
            $trustStatus = 'verified'
            $pinnedMatch = $isExactPinnedMatch
            $pinnedVersionMismatch = $false
            $needsHklmSeed = $false
        }
    }
    catch {
        $trustStatus = 'signature_invalid'
        $pinnedMatch = $false
        $pinnedVersionMismatch = ($aimVersion -eq $pinnedAimVersion)
        $needsHklmSeed = $false
        $signatureErrors.Add($_.Exception.Message)
    }

    $aimTrust = [ordered]@{
        status                 = $trustStatus
        installedVersion       = $aimVersion
        recordedVersion        = $recordedVersion
        recordedAtUtc          = $recordedAtUtc
        trustSource            = $trustSource
        manifestSha256         = $manifestSha256
        recordedManifestSha256 = $recordedManifestSha256
        signatureErrors        = @($signatureErrors.ToArray())
        changedFiles           = @($changedFiles.ToArray())
        installedFiles         = $installedFilesOrdered
        pinnedMatch            = $pinnedMatch
        pinnedVersionMismatch  = $pinnedVersionMismatch
        needsHklmSeed          = $needsHklmSeed
    }
}

# 2. HKLM:\SOFTWARE\AIM-tk unprefixed + <Letter>_* registry inspection
$aimTkKey = Get-Item 'HKLM:\SOFTWARE\AIM-tk' -ErrorAction SilentlyContinue
$aimTkProps = if ($aimTkKey) { Get-ItemProperty 'HKLM:\SOFTWARE\AIM-tk' -ErrorAction SilentlyContinue } else { $null }
$regDisks = @{}
$usedAimLetters = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

if ($aimTkProps) {
    $unprefLetter = $null
    $wantedProp = $aimTkProps.PSObject.Properties['WantedDrive']
    if ($null -ne $wantedProp -and $null -ne $wantedProp.Value) {
        try {
            $wd = [int]$wantedProp.Value
            if ($wd -ge 65 -and $wd -le 90) { $unprefLetter = [string][char]$wd }
        } catch {}
    }
    $rdMpProp = $aimTkProps.PSObject.Properties['RDMountPoint']
    if (-not $unprefLetter -and $null -ne $rdMpProp -and $rdMpProp.Value) {
        if ([string]$rdMpProp.Value -match '^([A-Za-z]):') { $unprefLetter = $Matches[1].ToUpperInvariant() }
    }
    if ($unprefLetter) {
        [void]$usedAimLetters.Add($unprefLetter)
        $getUnpref = { param($name, $def) $p = $aimTkProps.PSObject.Properties[$name]; if ($null -ne $p -and $null -ne $p.Value) { $p.Value } else { $def } }
        $rawSize = [int64](& $getUnpref 'DriveSize' 4)
        $unit = [int](& $getUnpref 'Unit' 2)
        $sizeGB = switch ($unit) { 0 { [math]::Max(1, [int][math]::Round($rawSize / 1GB)) } 1 { [math]::Max(1, [int][math]::Round($rawSize / 1024)) } 2 { [int]$rawSize } default { 4 } }
        $regDisks[$unprefLetter] = @{
            driveLetter  = $unprefLetter
            sizeGB       = $sizeGB
            dynamic      = ([int](& $getUnpref 'Dynamic' 1)) -ne 0
            blockSizeExp = [int](& $getUnpref 'BlockSize' 17)
            label        = [string](& $getUnpref 'Label' 'RAMBUILD')
            mountedFlag  = ([int](& $getUnpref 'RDMountCurrent' 0)) -ne 0
            source       = 'unprefixed'
        }
    }

    foreach ($prop in $aimTkProps.PSObject.Properties) {
        if ($prop.Name -match '^([A-Za-z])_DriveSize$') {
            $ltr = $Matches[1].ToUpperInvariant()
            [void]$usedAimLetters.Add($ltr)
            $getP = { param($suffix, $def) $n = ($ltr + '_' + $suffix); $p = $aimTkProps.PSObject.Properties[$n]; if ($null -ne $p -and $null -ne $p.Value) { $p.Value } else { $def } }
            $rawSize = [int64](& $getP 'DriveSize' 4)
            $unit = [int](& $getP 'Unit' 2)
            $sizeGB = switch ($unit) { 0 { [math]::Max(1, [int][math]::Round($rawSize / 1GB)) } 1 { [math]::Max(1, [int][math]::Round($rawSize / 1024)) } 2 { [int]$rawSize } default { 4 } }
            $regDisks[$ltr] = @{
                driveLetter  = $ltr
                sizeGB       = $sizeGB
                dynamic      = ([int](& $getP 'Dynamic' 1)) -ne 0
                blockSizeExp = [int](& $getP 'BlockSize' 17)
                label        = [string](& $getP 'Label' 'RAMBUILD')
                mountedFlag  = $true
                source       = 'prefixed'
            }
        }
    }
}

# 3. CIM Win32_DiskDrive *VEN_ARSENAL*PROD_VIRTUAL* -> Partition -> LogicalDisk
$mountedByLetter = @{}
$cimDisks = @(Get-CimInstance -ClassName Win32_DiskDrive -ErrorAction SilentlyContinue | Where-Object { $_.PNPDeviceID -like '*VEN_ARSENAL*PROD_VIRTUAL*' })
foreach ($dd in $cimDisks) {
    $parts = @(Get-CimAssociatedInstance -InputObject $dd -ResultClassName Win32_DiskPartition -ErrorAction SilentlyContinue)
    foreach ($pt in $parts) {
        $lds = @(Get-CimAssociatedInstance -InputObject $pt -ResultClassName Win32_LogicalDisk -ErrorAction SilentlyContinue)
        foreach ($ld in $lds) {
            if ($ld.DeviceID -match '^([A-Za-z]):$') {
                $ltr = $Matches[1].ToUpperInvariant()
                [void]$usedAimLetters.Add($ltr)
                $mountedByLetter[$ltr] = @{
                    driveLetter   = $ltr
                    volumeName    = [string]$ld.VolumeName
                    totalBytes    = [int64]$ld.Size
                    freeBytes     = [int64]$ld.FreeSpace
                    fileSystem    = [string]$ld.FileSystem
                    diskSizeBytes = [int64]$dd.Size
                    model         = [string]$dd.Model
                }
            }
        }
    }
}

$allLetters = @($regDisks.Keys) + @($mountedByLetter.Keys) | Select-Object -Unique
$aimDisks = @()
foreach ($ltr in $allLetters) {
    $regInfo = $regDisks[$ltr]
    $mntInfo = $mountedByLetter[$ltr]
    $totalBytes = if ($mntInfo) { [int64]$mntInfo.totalBytes } elseif ($regInfo) { [int64]$regInfo.sizeGB * 1GB } else { 0 }
    $freeBytes = if ($mntInfo) { [int64]$mntInfo.freeBytes } else { 0 }
    $label = if ($mntInfo -and $mntInfo.volumeName) { $mntInfo.volumeName } elseif ($regInfo) { $regInfo.label } else { 'RAMBUILD' }
    $aimDisks += [ordered]@{
        driveLetter    = $ltr
        mounted        = ($null -ne $mntInfo)
        totalBytes     = $totalBytes
        freeBytes      = $freeBytes
        sizeGB         = if ($regInfo) { [int]$regInfo.sizeGB } elseif ($totalBytes -gt 0) { [math]::Max(1, [int][math]::Round($totalBytes / 1GB)) } else { 4 }
        dynamic        = if ($regInfo) { [bool]$regInfo.dynamic } else { $true }
        blockSizeExp   = if ($regInfo) { [int]$regInfo.blockSizeExp } else { 17 }
        label          = $label
        fileSystem     = if ($mntInfo -and $mntInfo.fileSystem) { $mntInfo.fileSystem } else { 'NTFS' }
        registrySource = if ($regInfo) { $regInfo.source } else { 'cim-only' }
    }
}

# 4. Free drive letters (R..Z, M..Q)
$occupied = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
foreach ($ld in [System.Environment]::GetLogicalDrives()) {
    if ($ld -match '^([A-Za-z]):') { [void]$occupied.Add($Matches[1].ToUpperInvariant()) }
}
foreach ($ltr in $usedAimLetters) { [void]$occupied.Add($ltr) }
$netKey = Get-ChildItem 'HKCU:\Network' -ErrorAction SilentlyContinue
foreach ($nk in @($netKey)) {
    $nName = [string]$nk.PSChildName
    if ($nName -match '^([A-Za-z])$') { [void]$occupied.Add($Matches[1].ToUpperInvariant()) }
}
$sb = New-Object System.Text.StringBuilder 512
foreach ($ch in ([char[]]'ABCDEFGHIJKLMNOPQRSTUVWXYZ')) {
    $dev = ($ch + ':')
    if ([CrbDriveProbe]::QueryDosDeviceW($dev, $sb, 512) -gt 0) {
        [void]$occupied.Add([string]$ch)
    }
}
$freeLetters = @()
foreach ($cand in @('R','S','T','U','V','W','X','Y','Z','M','N','O','P','Q')) {
    if (-not $occupied.Contains($cand)) { $freeLetters += $cand }
}

# 5. Defender & Memory sizing
$winDef = Get-Service -Name 'WinDefend' -ErrorAction SilentlyContinue
$mpCmd = Get-Command 'Add-MpPreference' -ErrorAction SilentlyContinue
$defenderAvailable = ($null -ne $winDef) -and ($null -ne $mpCmd)

$osCim = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue
$freeVirtGB = if ($osCim -and $osCim.FreeVirtualMemory) { [math]::Floor(([int64]$osCim.FreeVirtualMemory * 1024) / 1GB) } else { 8 }
$totalVisGB = if ($osCim -and $osCim.TotalVisibleMemorySize) { [math]::Round(([int64]$osCim.TotalVisibleMemorySize * 1024) / 1GB, 1) } else { 8 }
$recDynamicGB = [math]::Min(8, [math]::Max(4, [int][math]::Floor($totalVisGB / 2)))
$maxStaticGB = [math]::Max(1, [int][math]::Floor($freeVirtGB * 0.75))

[ordered]@{
    aimToolkit = [ordered]@{
        installed      = $aimBinsOk
        version        = $aimVersion
        phdskmntStatus = if ($phdskSvc) { [string]$phdskSvc.Status } else { 'Missing' }
        rebootPending  = $rebootPending
        trust          = $aimTrust
    }
    aimDisks               = @($aimDisks)
    defenderAvailable      = $defenderAvailable
    freeDriveLetters       = @($freeLetters)
    recommendedDriveLetter = if ($freeLetters.Count -gt 0) { $freeLetters[0] } else { 'R' }
    recommendedSizeGB      = $recDynamicGB
    maxStaticSizeGB        = $maxStaticGB
    totalVisibleMemoryGB   = $totalVisGB
} | ConvertTo-Json -Depth 8 -Compress
exit 0
