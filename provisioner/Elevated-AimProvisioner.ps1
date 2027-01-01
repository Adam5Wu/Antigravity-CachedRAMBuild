#Requires -Version 5.1
<#
.SYNOPSIS
    Modular High-IL provisioner front-end for AIM Toolkit RAMDisks & GitHub-origin self-update.

.DESCRIPTION
    Verifies the integrity, ACLs, reparse-point safety, alternate data streams,
    exact file inventory, and provisioner.json SHA-256 digests of $PSScriptRoot
    before dot-sourcing provisioner\lib\*.ps1 modules and dispatching actions.
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory = $false)]
    [ValidateSet(
        'Install', 'Mount', 'Rebuild',
        'ApplyInPlaceSettings', 'MoveDriveLetter', 'InitVolumeAcl', 'Unmount', 'UninstallAll',
        'SelfUpdate', 'InstallSelf', 'InspectAimTrust', 'InspectAimCab'
    )]
    [string]$Action = '',

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$DriveLetter = '',

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$OldDriveLetter = '',

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$Label = 'RAMBUILD',

    [Parameter(Mandatory = $false)]
    [ValidateRange(1, 128)]
    [int]$SizeGB = 4,

    [Parameter(Mandatory = $false)]
    [ValidateRange(0, 1)]
    [int]$Dynamic = 1,

    [Parameter(Mandatory = $false)]
    [ValidateRange(12, 30)]
    [int]$BlockSizeExp = 17,

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$UserSid = '',

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$InstallerPath = '',

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$ExpectedSha256 = '',

    [Parameter(Mandatory = $false)]
    [switch]$ForceDismount,

    [Parameter(Mandatory = $false)]
    [ValidateRange(5, 300)]
    [int]$WaitTimeoutSec = 30,

    [Parameter(Mandatory = $false)]
    [ValidateRange(0, 1)]
    [int]$SetDefenderExclusion = 1,

    [Parameter(Mandatory = $false)]
    [switch]$UninstallDriver,

    [Parameter(Mandatory = $false)]
    [switch]$UpdateOnly,

    [Parameter(Mandatory = $false)]
    [switch]$AllowUnpinnedInstaller,

    [Parameter(Mandatory = $false)]
    [switch]$RefreshTrustedAimHashes,

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$ExpectedInstalledDigest = '',

    [Parameter(Mandatory = $false)]
    [switch]$CleanReinstall,

    [Parameter(Mandatory = $false)]
    [ValidateSet('None', 'TempRamDisk', 'OnDisk')]
    [string]$MigrationMode = 'None',

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$StagingDir = '',

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$TempRelPath = '',

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$TempRelPathB64 = '',

    [Parameter(Mandatory = $false)]
    [switch]$RegisterBootHook,

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$NewTempRelPath = '',

    [Parameter(Mandatory = $false)]
    [ValidateRange(0, 128)]
    [int]$OldSizeGB = 0,

    [Parameter(Mandatory = $false)]
    [switch]$DismountOtherAimDisks,

    [Parameter(Mandatory = $false)]
    [ValidateRange(1, 2147483647)]
    [int]$MaxProtocol = 1,

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$TargetTag = '',

    [Parameter(Mandatory = $false)]
    [switch]$BestEffort,

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$InstallDir = '',

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$LocalSourcePath = '',

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$ReleaseTag = '',

    [Parameter(Mandatory = $false)]
    [switch]$AllowProtocolAlignment,

    [Parameter(Mandatory = $false)]
    [switch]$TestOnlyTrustSource,

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$CatalogPath = '',

    [Parameter(Mandatory = $false)]
    [Microsoft.Win32.RegistryHive]$RegistryHive = [Microsoft.Win32.RegistryHive]::LocalMachine,

    [Parameter(Mandatory = $false)]
    [string]$RegistrySubKey = 'SOFTWARE\CachedRamBuild\TrustedAimDigests',

    [Parameter(Mandatory = $false)]
    [AllowEmptyString()]
    [AllowNull()]
    [string]$CabPath = '',

    [Parameter(Mandatory = $false)]
    [switch]$AsJson
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ==============================================================================
# Self-Verification Prelude (Executed BEFORE dot-sourcing lib\*.ps1)
# ==============================================================================
# SYNC-INVARIANT [SYNC-CRB-PRELUDE]: Mirror of provisioner/lib/AimReadOnlyCommon.ps1 & shared/ps/SafeDelete.ps1. Keep both implementations in sync.

function Test-PreludeProgramFilesPath {
    param([string]$Candidate)
    if ([string]::IsNullOrWhiteSpace($Candidate)) { return $false }
    try { $full = [System.IO.Path]::GetFullPath($Candidate).TrimEnd('\') } catch { return $false }
    foreach ($pf in @(
        $env:ProgramFiles,
        ${env:ProgramFiles(x86)},
        $env:ProgramW6432,
        [System.Environment]::GetFolderPath('ProgramFiles'),
        [System.Environment]::GetFolderPath('ProgramFilesX86')
    )) {
        if ([string]::IsNullOrWhiteSpace($pf)) { continue }
        try {
            $pfFull = [System.IO.Path]::GetFullPath($pf).TrimEnd('\')
            if ($full.Equals($pfFull, [System.StringComparison]::OrdinalIgnoreCase) -or
                $full.StartsWith($pfFull + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
                return $true
            }
        } catch {}
    }
    return $false
}

function Assert-PreludeAncestryAndLibSafe {
    param([string]$RootFull)

    $fsRoot = [System.IO.Path]::GetPathRoot($RootFull)
    $cur = $RootFull
    while (-not [string]::IsNullOrEmpty($cur)) {
        if ([System.IO.Directory]::Exists($cur) -or [System.IO.File]::Exists($cur)) {
            if (([System.IO.File]::GetAttributes($cur) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Unsafe provisioner path '${cur}': ReparsePoint detected in ancestry."
            }
        }
        if ($cur.Equals($fsRoot, [System.StringComparison]::OrdinalIgnoreCase) -or
            $cur.Equals($fsRoot.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase)) {
            break
        }
        $pObj = [System.IO.Directory]::GetParent($cur)
        if ($null -eq $pObj) { break }
        $cur = $pObj.FullName
    }

    $libDir = [System.IO.Path]::Combine($RootFull, 'lib')
    if (-not [System.IO.Directory]::Exists($libDir)) {
        throw "Provisioner lib directory missing: '${libDir}'."
    }
    if (([System.IO.File]::GetAttributes($libDir) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Unsafe provisioner lib directory '${libDir}': ReparsePoint detected."
    }
    return $libDir
}

function Assert-PreludePathStreams {
    param([string]$TargetPath, [string]$Label, [bool]$AllowZoneId)

    $streams = @(Get-Item -LiteralPath $TargetPath -Stream * -ErrorAction Stop)
    foreach ($st in $streams) {
        if ($st.Stream -eq ':$DATA') { continue }
        if ($AllowZoneId -and ($st.Stream -eq 'Zone.Identifier')) { continue }
        throw "Unexpected alternate data stream '$($st.Stream)' detected on '${Label}'."
    }
}

function Assert-PreludeAdminAcl {
    param([string]$TargetPath, [bool]$IsDir, [bool]$RequireProtected)

    $allowedAdminSids = @('S-1-5-32-544', 'S-1-5-18')
    $dangerousMask = [int64](0x2L -bor 0x4L -bor 0x10L -bor 0x40L -bor 0x100L -bor 0x10000L -bor 0x40000L -bor 0x80000L -bor 0x10000000L -bor 0x40000000L)
    $sec = if ($IsDir) {
        [System.IO.Directory]::GetAccessControl($TargetPath, ([System.Security.AccessControl.AccessControlSections]::Owner -bor [System.Security.AccessControl.AccessControlSections]::Access))
    }
    else {
        [System.IO.File]::GetAccessControl($TargetPath, ([System.Security.AccessControl.AccessControlSections]::Owner -bor [System.Security.AccessControl.AccessControlSections]::Access))
    }
    if ($RequireProtected -and (-not $sec.AreAccessRulesProtected)) {
        throw "Provisioner root '${TargetPath}' must have protected ACL (AreAccessRulesProtected=true)."
    }
    $owner = $sec.GetOwner([System.Security.Principal.SecurityIdentifier])
    if ($null -eq $owner -or ($allowedAdminSids -notcontains $owner.Value)) {
        throw "Provisioner path '${TargetPath}' is not owned by Administrators or SYSTEM."
    }
    foreach ($rule in $sec.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier])) {
        if ($null -eq $rule -or $rule.AccessControlType -ne [System.Security.AccessControl.AccessControlType]::Allow) { continue }
        if ($allowedAdminSids -contains $rule.IdentityReference.Value) { continue }
        if (((([int64][int]$rule.FileSystemRights) -band 0xFFFFFFFFL) -band $dangerousMask) -ne 0) {
            throw "Provisioner path '${TargetPath}' grants disallowed write access to '$($rule.IdentityReference.Value)'."
        }
    }
}

function Assert-PreludeManifestIntegrity {
    param(
        [string]$RootFull,
        [string[]]$ExpectedCoreFiles,
        [bool]$IsInstallSelf,
        [bool]$RequireProdAcl,
        [bool]$ProvJsonExists,
        [string]$ProvJsonPath
    )

    if ($IsInstallSelf) {
        $metaObj = ([System.IO.File]::ReadAllText([System.IO.Path]::Combine($RootFull, 'manifest-meta.json'), [System.Text.Encoding]::UTF8)) | ConvertFrom-Json
        if ($null -eq $metaObj -or [int]$metaObj.protocol -lt 1 -or [string]::IsNullOrWhiteSpace([string]$metaObj.version) -or [string]::IsNullOrWhiteSpace([string]$metaObj.releaseTag)) {
            throw 'Invalid manifest-meta.json in InstallSelf staging source.'
        }
        $catObj = ([System.IO.File]::ReadAllText([System.IO.Path]::Combine($RootFull, 'trusted-aim-releases.json'), [System.Text.Encoding]::UTF8)) | ConvertFrom-Json
        if ($null -eq $catObj -or [int]$catObj.schemaVersion -ne 1 -or $null -eq $catObj.releases) {
            throw 'Invalid trusted-aim-releases.json in InstallSelf staging source.'
        }
        return
    }

    if ($RequireProdAcl -and (-not $ProvJsonExists)) {
        throw "Missing integrity manifest 'provisioner.json' in '${RootFull}'."
    }

    if ($ProvJsonExists) {
        $pj = ([System.IO.File]::ReadAllText($ProvJsonPath, [System.Text.Encoding]::UTF8)) | ConvertFrom-Json
        if ($null -eq $pj -or $null -eq $pj.files) {
            throw "Invalid provisioner.json in '${RootFull}'."
        }
        $pjMap = @{}
        foreach ($prop in $pj.files.PSObject.Properties) {
            $pjMap[([string]$prop.Name).Replace('\', '/')] = ([string]$prop.Value).Trim().ToUpperInvariant()
        }
        if ($pjMap.Count -ne $ExpectedCoreFiles.Count) {
            throw "provisioner.json files count mismatch (expected $($ExpectedCoreFiles.Count), got $($pjMap.Count))."
        }
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try {
            foreach ($ef in $ExpectedCoreFiles) {
                if (-not $pjMap.ContainsKey($ef)) {
                    throw "provisioner.json is missing entry for '${ef}'."
                }
                $diskP = [System.IO.Path]::Combine($RootFull, ($ef -replace '/', '\'))
                $fs = [System.IO.File]::Open($diskP, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
                try {
                    $actualHex = ([System.BitConverter]::ToString($sha.ComputeHash($fs)) -replace '-', '').ToUpperInvariant()
                }
                finally {
                    $fs.Dispose()
                }
                if ($actualHex -ne $pjMap[$ef]) {
                    throw "Integrity check failed for '${ef}': provisioner.json SHA-256 mismatch."
                }
            }
        }
        finally {
            $sha.Dispose()
        }
    }
}

function Invoke-ProvisionerSelfCheckPrelude {
    param(
        [string]$RootDir,
        [string]$ActionName,
        [bool]$IsDotSourced,
        [bool]$IsTestOnly,
        [string]$TargetInstallDir,
        [string]$LocalSrcPath
    )

    if ($IsTestOnly) {
        if (Test-PreludeProgramFilesPath -Candidate $RootDir) {
            throw "Refusing Program Files provisioner root '${RootDir}' when -TestOnlyTrustSource is active."
        }
        if (Test-PreludeProgramFilesPath -Candidate $TargetInstallDir) {
            throw "Refusing Program Files -InstallDir '${TargetInstallDir}' when -TestOnlyTrustSource is active."
        }
    }

    if ($IsDotSourced -and $IsTestOnly) {
        return
    }

    $isInstallSelf = ($ActionName -eq 'InstallSelf')
    if ($isInstallSelf) {
        $isAdmin = ([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        if ((-not $IsTestOnly) -and (-not $isAdmin)) {
            throw 'InstallSelf requires Administrator privileges.'
        }
        if (-not [string]::IsNullOrWhiteSpace($LocalSrcPath) -and ($LocalSrcPath.StartsWith('\\') -or $LocalSrcPath -match '\A[A-Za-z][A-Za-z0-9+.-]*://')) {
            throw "Unsafe -LocalSourcePath '${LocalSrcPath}': UNC paths and URIs are forbidden."
        }
    }

    $rootFull = [System.IO.Path]::GetFullPath($RootDir).TrimEnd('\')
    $libDir = Assert-PreludeAncestryAndLibSafe -RootFull $rootFull

    # SYNC-INVARIANT [SYNC-CRB-PROVISIONER-FILES]: Mirror of provisioner/lib/AimReadOnlyCommon.ps1:$ProvisionerExpectedFiles, scripts/Build-ProvisionerRelease.ps1, sidecars/manager/provisionerCatalog.mjs:EXPECTED_PROVISIONER_FILES, and sidecars/manager/elevatedClient.mjs:$expectedFiles. Keep both implementations in sync.
    $expectedCoreFiles = @(
        'Elevated-AimProvisioner.ps1',
        'manifest-meta.json',
        'trusted-aim-releases.json',
        'lib/PsPrimitives.ps1',
        'lib/AimReadOnlyCommon.ps1',
        'lib/AimDiscovery.ps1',
        'lib/AimTrust.ps1',
        'lib/AimCommon.ps1',
        'lib/AimInstaller.ps1',
        'lib/AimVolume.ps1',
        'lib/AimSelfUpdate.ps1',
        'lib/SafeDelete.ps1'
    )
    # END SYNC-INVARIANT [SYNC-CRB-PROVISIONER-FILES]

    $sharedSafeDeletePath = ''
    $sharedPsPrimitivesPath = ''
    $libSafeDeletePath = [System.IO.Path]::Combine($libDir, 'SafeDelete.ps1')
    $libPsPrimitivesPath = [System.IO.Path]::Combine($libDir, 'PsPrimitives.ps1')
    $provJsonPath = [System.IO.Path]::Combine($rootFull, 'provisioner.json')
    $provJsonExists = [System.IO.File]::Exists($provJsonPath)
    if ($IsTestOnly -and (-not $provJsonExists)) {
        $repoParent = [System.IO.Path]::GetDirectoryName($rootFull)
        if (-not [string]::IsNullOrWhiteSpace($repoParent)) {
            $candSharedDir = [System.IO.Path]::Combine($repoParent, 'shared')
            $candSharedPs = [System.IO.Path]::Combine($candSharedDir, 'ps')
            if (-not [System.IO.File]::Exists($libSafeDeletePath)) {
                $candSharedSd = [System.IO.Path]::Combine($candSharedPs, 'SafeDelete.ps1')
                if ([System.IO.File]::Exists($candSharedSd)) {
                    foreach ($sp in @($candSharedDir, $candSharedPs, $candSharedSd)) {
                        if (([System.IO.File]::GetAttributes($sp) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                            throw "Unsafe shared SafeDelete path '${sp}': ReparsePoint detected."
                        }
                    }
                    $sharedSafeDeletePath = $candSharedSd
                }
            }
            if (-not [System.IO.File]::Exists($libPsPrimitivesPath)) {
                $candSharedPrim = [System.IO.Path]::Combine($candSharedPs, 'PsPrimitives.ps1')
                if ([System.IO.File]::Exists($candSharedPrim)) {
                    foreach ($sp in @($candSharedDir, $candSharedPs, $candSharedPrim)) {
                        if (([System.IO.File]::GetAttributes($sp) -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                            throw "Unsafe shared PsPrimitives path '${sp}': ReparsePoint detected."
                        }
                    }
                    $sharedPsPrimitivesPath = $candSharedPrim
                }
            }
        }
    }

    $allowedRelSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($ef in $expectedCoreFiles) { [void]$allowedRelSet.Add($ef) }
    if ((-not $isInstallSelf) -and ($provJsonExists -or (-not $IsTestOnly))) {
        [void]$allowedRelSet.Add('provisioner.json')
    }

    $allowZoneId = ($isInstallSelf -or $IsTestOnly)
    $requireProdAcl = (-not $isInstallSelf) -and (-not $IsTestOnly)
    if ($requireProdAcl) {
        Assert-PreludeAdminAcl -TargetPath $rootFull -IsDir $true -RequireProtected $true
        Assert-PreludeAdminAcl -TargetPath $libDir -IsDir $true -RequireProtected $false
    }
    Assert-PreludePathStreams -TargetPath $rootFull -Label '.' -AllowZoneId $allowZoneId
    Assert-PreludePathStreams -TargetPath $libDir -Label 'lib' -AllowZoneId $allowZoneId

    $dirInfo = New-Object System.IO.DirectoryInfo($rootFull)
    foreach ($sub in @($dirInfo.GetDirectories('*', [System.IO.SearchOption]::AllDirectories))) {
        if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Unsafe subdirectory in provisioner root: '$($sub.FullName)'."
        }
        $subRel = $sub.FullName.Substring($rootFull.Length).TrimStart('\').Replace('\', '/')
        if ($subRel -ne 'lib') {
            throw "Unexpected subdirectory in provisioner root: '${subRel}'."
        }
    }

    $seenRel = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($fi in @($dirInfo.GetFiles('*', [System.IO.SearchOption]::AllDirectories))) {
        if (($fi.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Unsafe reparse-point file in provisioner root: '$($fi.FullName)'."
        }
        $rel = $fi.FullName.Substring($rootFull.Length).TrimStart('\').Replace('\', '/')
        $ext = $fi.Extension.ToLowerInvariant()
        if ($ext -eq '.ps1' -or $ext -eq '.json') {
            if (-not $allowedRelSet.Contains($rel)) {
                throw "Unexpected script/JSON file in provisioner root: '${rel}'."
            }
        }
        [void]$seenRel.Add($rel)
        Assert-PreludePathStreams -TargetPath $fi.FullName -Label $rel -AllowZoneId $allowZoneId
        if ($requireProdAcl) {
            Assert-PreludeAdminAcl -TargetPath $fi.FullName -IsDir $false -RequireProtected $false
        }
    }

    if (-not [string]::IsNullOrEmpty($sharedSafeDeletePath)) {
        [void]$seenRel.Add('lib/SafeDelete.ps1')
        Assert-PreludePathStreams -TargetPath $sharedSafeDeletePath -Label 'shared/ps/SafeDelete.ps1' -AllowZoneId $allowZoneId
    }
    if (-not [string]::IsNullOrEmpty($sharedPsPrimitivesPath)) {
        [void]$seenRel.Add('lib/PsPrimitives.ps1')
        Assert-PreludePathStreams -TargetPath $sharedPsPrimitivesPath -Label 'shared/ps/PsPrimitives.ps1' -AllowZoneId $allowZoneId
    }

    foreach ($ef in $expectedCoreFiles) {
        if (-not $seenRel.Contains($ef)) {
            throw "Missing required provisioner file '${ef}' under '${rootFull}'."
        }
    }

    Assert-PreludeManifestIntegrity `
        -RootFull $rootFull `
        -ExpectedCoreFiles $expectedCoreFiles `
        -IsInstallSelf $isInstallSelf `
        -RequireProdAcl $requireProdAcl `
        -ProvJsonExists $provJsonExists `
        -ProvJsonPath $provJsonPath
}

$script:IsDotSourcedInvocation = ($MyInvocation.InvocationName -eq '.')
Invoke-ProvisionerSelfCheckPrelude `
    -RootDir $PSScriptRoot `
    -ActionName $Action `
    -IsDotSourced:$script:IsDotSourcedInvocation `
    -IsTestOnly:([bool]$TestOnlyTrustSource) `
    -TargetInstallDir $InstallDir `
    -LocalSrcPath $LocalSourcePath
# END SYNC-INVARIANT [SYNC-CRB-PRELUDE]

# ==============================================================================
# Dot-Source Verified Modules
# ==============================================================================

$script:ProvisionerLibDir = [System.IO.Path]::Combine($PSScriptRoot, 'lib')
$psPrimitivesModulePath = [System.IO.Path]::Combine($script:ProvisionerLibDir, 'PsPrimitives.ps1')
if ((-not [System.IO.File]::Exists($psPrimitivesModulePath)) -and $TestOnlyTrustSource) {
    $repoParent = [System.IO.Path]::GetDirectoryName($PSScriptRoot)
    if (-not [string]::IsNullOrWhiteSpace($repoParent)) {
        $candSharedPrim = [System.IO.Path]::Combine($repoParent, 'shared', 'ps', 'PsPrimitives.ps1')
        if ([System.IO.File]::Exists($candSharedPrim)) {
            $psPrimitivesModulePath = $candSharedPrim
        }
    }
}
. $psPrimitivesModulePath
. ([System.IO.Path]::Combine($script:ProvisionerLibDir, 'AimReadOnlyCommon.ps1'))
. ([System.IO.Path]::Combine($script:ProvisionerLibDir, 'AimDiscovery.ps1'))
. ([System.IO.Path]::Combine($script:ProvisionerLibDir, 'AimTrust.ps1'))

if ($script:IsDotSourcedInvocation -or ($Action -notin @('InspectAimTrust', 'InspectAimCab'))) {
    $safeDeleteModulePath = [System.IO.Path]::Combine($script:ProvisionerLibDir, 'SafeDelete.ps1')
    if ((-not [System.IO.File]::Exists($safeDeleteModulePath)) -and $TestOnlyTrustSource) {
        $repoParent = [System.IO.Path]::GetDirectoryName($PSScriptRoot)
        if (-not [string]::IsNullOrWhiteSpace($repoParent)) {
            $candSharedSd = [System.IO.Path]::Combine($repoParent, 'shared', 'ps', 'SafeDelete.ps1')
            if ([System.IO.File]::Exists($candSharedSd)) {
                $safeDeleteModulePath = $candSharedSd
            }
        }
    }
    . $safeDeleteModulePath
    . ([System.IO.Path]::Combine($script:ProvisionerLibDir, 'AimCommon.ps1'))
    . ([System.IO.Path]::Combine($script:ProvisionerLibDir, 'AimInstaller.ps1'))
    . ([System.IO.Path]::Combine($script:ProvisionerLibDir, 'AimVolume.ps1'))
    . ([System.IO.Path]::Combine($script:ProvisionerLibDir, 'AimSelfUpdate.ps1'))
}

# ==============================================================================
# Action Dispatch & Parameter Validation
# ==============================================================================

function Invoke-ProvisionerMain {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$BoundParams
    )

    if ([string]::IsNullOrWhiteSpace($Action)) {
        throw 'Missing required parameter -Action (expected: Install, Mount, Rebuild, ApplyInPlaceSettings, MoveDriveLetter, InitVolumeAcl, Unmount, UninstallAll, SelfUpdate, InstallSelf, InspectAimTrust, InspectAimCab).'
    }

    if ($Action -eq 'InspectAimTrust') {
        $null = Invoke-InspectAimTrust -CatalogPath $CatalogPath -RegistryHive $RegistryHive -RegistrySubKey $RegistrySubKey -AsJson
        return 0
    }
    if ($Action -eq 'InspectAimCab') {
        $null = Invoke-InspectAimCab -CabPath $CabPath -AsJson
        return 0
    }

    Initialize-HighIlHklmPath

    if ($Action -eq 'InstallSelf') {
        return [int](Invoke-AimActionInstallSelf `
            -InstallDir $InstallDir `
            -LocalSourcePath $LocalSourcePath `
            -ReleaseTag $ReleaseTag `
            -AllowProtocolAlignment:([bool]$AllowProtocolAlignment) `
            -TestOnlyTrustSource:([bool]$TestOnlyTrustSource) `
            -ProvisionerSourceRoot $PSScriptRoot)
    }

    if ($Action -eq 'SelfUpdate') {
        $selfMutex = Enter-ProvisionerActiveMutex -UserSid $UserSid -TestOnlyTrustSource:([bool]$TestOnlyTrustSource)
        try {
            return [int](Invoke-AimActionSelfUpdate `
                -MaxProtocol $MaxProtocol `
                -TargetTag $TargetTag `
                -BestEffort:([bool]$BestEffort) `
                -InstallDir $InstallDir `
                -TestOnlyTrustSource:([bool]$TestOnlyTrustSource))
        }
        finally {
            Exit-ProvisionerActiveMutex -Handle $selfMutex
        }
    }

    $isUninstallDriverFalse = ($Action -eq 'UninstallAll') -and $BoundParams.ContainsKey('UninstallDriver') -and (-not [bool]$UninstallDriver)

    if (-not [string]::IsNullOrWhiteSpace($ExpectedSha256) -and [string]::IsNullOrWhiteSpace($InstallerPath)) {
        throw '-ExpectedSha256 was provided without -InstallerPath.'
    }
    if ($CleanReinstall) {
        if (($Action -notin @('Install', 'Mount', 'Rebuild', 'UninstallAll')) -or $isUninstallDriverFalse) {
            throw "-CleanReinstall cannot be used with action '${Action}' without driver uninstall."
        }
        if ([string]::IsNullOrWhiteSpace($InstallerPath) -or [string]::IsNullOrWhiteSpace($ExpectedSha256)) {
            throw '-InstallerPath and -ExpectedSha256 are required when -CleanReinstall is specified.'
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($InstallerPath)) {
        $allowedWithInstaller = if ($CleanReinstall) { @('Install', 'Mount', 'Rebuild', 'UninstallAll') } else { @('Install', 'Rebuild') }
        if ($Action -notin $allowedWithInstaller) {
            throw "-InstallerPath can only be used with -Action Install or -Action Rebuild (or Mount/UninstallAll with -CleanReinstall; got '${Action}')."
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($InstallerPath) -and [string]::IsNullOrWhiteSpace($ExpectedSha256)) {
        throw '-ExpectedSha256 is required whenever -InstallerPath is provided.'
    }
    if ($UpdateOnly -and $Action -ne 'Install') {
        throw "-UpdateOnly can only be used with -Action Install (got '${Action}')."
    }
    if ($UpdateOnly -and [string]::IsNullOrWhiteSpace($InstallerPath)) {
        throw '-InstallerPath and -ExpectedSha256 are required when -UpdateOnly is specified.'
    }
    if ($AllowUnpinnedInstaller -and [string]::IsNullOrWhiteSpace($InstallerPath)) {
        throw '-AllowUnpinnedInstaller can only be used when -InstallerPath is provided.'
    }
    if ($RefreshTrustedAimHashes -and (-not [string]::IsNullOrWhiteSpace($InstallerPath))) {
        throw '-RefreshTrustedAimHashes cannot be used together with -InstallerPath.'
    }
    if ($RefreshTrustedAimHashes) {
        if (($Action -in @('Unmount', 'ApplyInPlaceSettings', 'InitVolumeAcl')) -or $isUninstallDriverFalse) {
            throw "-RefreshTrustedAimHashes cannot be used with action '${Action}' without driver uninstall."
        }
        if ([string]::IsNullOrWhiteSpace($ExpectedInstalledDigest) -or (-not [regex]::IsMatch($ExpectedInstalledDigest, '\A[0-9a-fA-F]{64}\z'))) {
            throw '-RefreshTrustedAimHashes requires a 64-character hexadecimal -ExpectedInstalledDigest.'
        }
    }
    elseif (-not [string]::IsNullOrEmpty($ExpectedInstalledDigest)) {
        throw '-ExpectedInstalledDigest was provided without -RefreshTrustedAimHashes.'
    }

    if ($Action -ne 'Rebuild') {
        if ($MigrationMode -ne 'None' -or (-not [string]::IsNullOrWhiteSpace($StagingDir)) -or $OldSizeGB -ne 0 -or $DismountOtherAimDisks) {
            throw "-MigrationMode, -StagingDir, -OldSizeGB, and -DismountOtherAimDisks can only be used with -Action Rebuild (got '${Action}')."
        }
    }
    else {
        Assert-ValidRebuildTempRamDiskArgs -MigrationModeValue $MigrationMode -InstallerPathValue $InstallerPath -IsCleanReinstall:$CleanReinstall
    }
    $tempRelActions = @('Install', 'Mount', 'Rebuild', 'MoveDriveLetter', 'ApplyInPlaceSettings', 'InitVolumeAcl')
    if ((-not [string]::IsNullOrWhiteSpace($TempRelPath)) -and ($Action -notin $tempRelActions)) {
        throw "-TempRelPath can only be used with -Action $($tempRelActions -join ', ') (got '${Action}')."
    }
    $decodedInitTempRel = $null
    if (-not [string]::IsNullOrWhiteSpace($TempRelPathB64)) {
        if ($Action -ne 'InitVolumeAcl') {
            throw "-TempRelPathB64 can only be used with -Action InitVolumeAcl (got '${Action}')."
        }
        if (-not [string]::IsNullOrWhiteSpace($TempRelPath)) {
            throw '-TempRelPath and -TempRelPathB64 are mutually exclusive.'
        }
        $decodedInitTempRel = ConvertFrom-TempRelPathBase64 -TempRelPathB64 $TempRelPathB64
    }
    if ($RegisterBootHook -and ($Action -ne 'InitVolumeAcl')) {
        throw "-RegisterBootHook can only be used with -Action InitVolumeAcl (got '${Action}')."
    }
    $newTempRelActions = @('Rebuild', 'MoveDriveLetter', 'ApplyInPlaceSettings')
    if ($BoundParams.ContainsKey('NewTempRelPath') -and ($Action -notin $newTempRelActions)) {
        throw "-NewTempRelPath can only be used with -Action $($newTempRelActions -join ', ') (got '${Action}')."
    }

    $provInstallDirForInit = if (-not $TestOnlyTrustSource) {
        $script:DefaultProvisionerInstallDir
    }
    elseif (-not [string]::IsNullOrWhiteSpace($InstallDir)) {
        $InstallDir
    }
    else {
        $PSScriptRoot
    }

    $provInstallDirForTeardown = if (-not $TestOnlyTrustSource) {
        $script:DefaultProvisionerInstallDir
    }
    elseif (-not [string]::IsNullOrWhiteSpace($InstallDir)) {
        $InstallDir
    }
    elseif ([System.IO.File]::Exists([System.IO.Path]::Combine($PSScriptRoot, 'provisioner.json'))) {
        $PSScriptRoot
    }
    else {
        ''
    }

    $scExe = Get-System32ToolPath -ToolName 'sc.exe'
    $mutexWaitMs = if ($Action -eq 'InitVolumeAcl') { 25000 } else { 0 }
    $provMutex = Enter-ProvisionerActiveMutex -UserSid $UserSid -WaitTimeoutMs $mutexWaitMs -TestOnlyTrustSource:([bool]$TestOnlyTrustSource)
    $hasExplicitNewTemp = $BoundParams.ContainsKey('NewTempRelPath')
    try {
        switch ($Action) {
            'Install'              {
                return (Invoke-AimActionInstall `
                    -ScExe $scExe `
                    -ProvisionerInstallDir $provInstallDirForInit `
                    -TestOnlyTrustSource:([bool]$TestOnlyTrustSource))
            }
            'Mount'                {
                return (Invoke-AimActionMount `
                    -ScExe $scExe `
                    -ProvisionerInstallDir $provInstallDirForInit `
                    -TestOnlyTrustSource:([bool]$TestOnlyTrustSource))
            }
            'Rebuild'              {
                if ($hasExplicitNewTemp) {
                    return (Invoke-AimActionRebuild `
                        -ScExe $scExe `
                        -TargetNewTempRelPath $NewTempRelPath `
                        -ProvisionerInstallDir $provInstallDirForInit `
                        -TestOnlyTrustSource:([bool]$TestOnlyTrustSource))
                }
                return (Invoke-AimActionRebuild `
                    -ScExe $scExe `
                    -ProvisionerInstallDir $provInstallDirForInit `
                    -TestOnlyTrustSource:([bool]$TestOnlyTrustSource))
            }
            'ApplyInPlaceSettings' {
                if ($hasExplicitNewTemp) {
                    return (Invoke-AimActionApplyInPlaceSettings `
                        -BoundParams $BoundParams `
                        -TargetNewTempRelPath $NewTempRelPath `
                        -ProvisionerInstallDir $provInstallDirForInit `
                        -TestOnlyTrustSource:([bool]$TestOnlyTrustSource))
                }
                return (Invoke-AimActionApplyInPlaceSettings `
                    -BoundParams $BoundParams `
                    -ProvisionerInstallDir $provInstallDirForInit `
                    -TestOnlyTrustSource:([bool]$TestOnlyTrustSource))
            }
            'MoveDriveLetter'      {
                if ($hasExplicitNewTemp) {
                    return (Invoke-AimActionMoveDriveLetter `
                        -TargetNewTempRelPath $NewTempRelPath `
                        -ProvisionerInstallDir $provInstallDirForInit `
                        -TestOnlyTrustSource:([bool]$TestOnlyTrustSource))
                }
                return (Invoke-AimActionMoveDriveLetter `
                    -ProvisionerInstallDir $provInstallDirForInit `
                    -TestOnlyTrustSource:([bool]$TestOnlyTrustSource))
            }
            'InitVolumeAcl'        {
                if ($null -ne $decodedInitTempRel) {
                    return (Invoke-AimActionInitVolumeAcl `
                        -ProvisionerInstallDir $provInstallDirForInit `
                        -TempRelPathOverride $decodedInitTempRel `
                        -TestOnlyTrustSource:([bool]$TestOnlyTrustSource))
                }
                return (Invoke-AimActionInitVolumeAcl `
                    -ProvisionerInstallDir $provInstallDirForInit `
                    -TestOnlyTrustSource:([bool]$TestOnlyTrustSource))
            }
            'Unmount'              { return (Invoke-AimActionUnmount -ScExe $scExe) }
            'UninstallAll'         {
                return (Invoke-AimActionUninstallAll `
                    -ScExe $scExe `
                    -BoundParams $BoundParams `
                    -ProvisionerInstallDir $provInstallDirForTeardown `
                    -TestOnlyTrustSource:([bool]$TestOnlyTrustSource))
            }
        }
        return 0
    }
    finally {
        Exit-ProvisionerActiveMutex -Handle $provMutex
    }
}

# ==============================================================================
# Dot-Source Guard & Entrypoint
# ==============================================================================

if (-not $script:IsDotSourcedInvocation) {
    $exitCode = 1
    try {
        $exitCode = [int](Invoke-ProvisionerMain -BoundParams $PSBoundParameters)
    }
    catch {
        [Console]::Error.WriteLine("[cached-ram-build] ERROR: $($_.Exception.Message)")
        $exitCode = 1
    }
    exit $exitCode
}
