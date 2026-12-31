#Requires -Version 5.1
<#
.SYNOPSIS
    Master non-elevated programmatic test runner for Antigravity-CachedRAMBuild.
    Orchestrates all 36 focused sub-suites via shared/test/TestRunnerCore.ps1 with CRB drive-quota leasing.
#>
[CmdletBinding(PositionalBinding = $false)]
param(
    [Parameter(Mandatory = $false)]
    [string[]]$Only = @(),

    [Parameter(Mandatory = $false)]
    [switch]$SkipCrossPlugin,

    [Parameter(Mandatory = $false)]
    [Alias('MaxParallel')]
    [int]$MaxWorkers = 0,

    [Parameter(Mandatory = $false)]
    [Alias('Serial')]
    [switch]$Sequential,

    [Parameter(Mandatory = $false)]
    [string]$JsonReport = "",

    [Parameter(Mandatory = $false)]
    [switch]$CiOnly,

    [Parameter(Mandatory = $false)]
    [switch]$QuietPass,

    [Parameter(Mandatory = $false)]
    [ValidateSet('shuffle', 'reverse', 'canonical')]
    [string]$Order = 'shuffle',

    [Parameter(Mandatory = $false)]
    [Nullable[int]]$OrderSeed = $null,

    [Parameter(Mandatory = $false)]
    [switch]$NoRamTemp,

    [Parameter(Mandatory = $false)]
    [switch]$FailFast,

    [Parameter(Mandatory = $false)]
    [switch]$AlwaysClean
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$testsDir = $PSScriptRoot

. (Join-Path $repoRoot 'shared\test\TestRunnerCore.ps1')
. (Join-Path $testsDir 'lib\TestRunspace.ps1')
. (Join-Path $testsDir 'lib\TestResolvers.ps1')

$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Warning "Run-ProgrammaticChecks.ps1 is designed to run non-elevated; running elevated is unnecessary."
}

$concurrencyLibPath = Join-Path $testsDir 'lib\TestConcurrency.ps1'
if (-not [System.IO.File]::Exists($concurrencyLibPath)) {
    throw "Required test concurrency helper not found: '$concurrencyLibPath'."
}

function New-CrbSuiteSpec {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $false)][string]$File = '',
        [Parameter(Mandatory = $false)][string]$Path = '',
        [Parameter(Mandatory = $false)][string]$Group = '',
        [Parameter(Mandatory = $false)][double]$Weight = 20,
        [Parameter(Mandatory = $false)][int]$DriveQuota = 0,
        [Parameter(Mandatory = $false)][bool]$CiSafe = $true,
        [Parameter(Mandatory = $false)][bool]$RequiresBrowser = $false,
        [Parameter(Mandatory = $false)][bool]$UsesNode = $false,
        [Parameter(Mandatory = $false)][string[]]$Arguments = @(),
        [Parameter(Mandatory = $false)][bool]$OmitNodeTestFlag = $false
    )

    $resolvedPath = if (-not [string]::IsNullOrWhiteSpace($Path)) {
        $Path
    }
    elseif (-not [string]::IsNullOrWhiteSpace($File)) {
        Join-Path $testsDir $File
    }
    else {
        throw "New-CrbSuiteSpec '$Name' requires -File or -Path."
    }

    $isMjs = $resolvedPath.EndsWith('.mjs', [System.StringComparison]::OrdinalIgnoreCase)
    return [pscustomobject]@{
        Name             = $Name
        Kind             = if ($isMjs) { 'mjs' } else { 'ps1' }
        Group            = $Group
        Path             = $resolvedPath
        Weight           = $Weight
        DriveQuota       = $DriveQuota
        CiSafe           = $CiSafe
        UseSidecarLoader = $isMjs
        OmitNodeTestFlag = $OmitNodeTestFlag
        Arguments        = $Arguments
        RequiresBrowser  = $RequiresBrowser
        UsesNode         = $UsesNode
    }
}

$allUnits = @(
    # ManagerSidecar (10 .mjs suites, all CiSafe = $true)
    (New-CrbSuiteSpec -Name 'SidecarStateAndLocks' -File 'Test-SidecarStateAndLocks.mjs' -Group 'ManagerSidecar' -Weight 22 -DriveQuota 2 -CiSafe $true),
    (New-CrbSuiteSpec -Name 'SidecarBootAndAclDrift' -File 'Test-SidecarBootAndAclDrift.mjs' -Group 'ManagerSidecar' -Weight 24 -DriveQuota 2 -CiSafe $true),
    (New-CrbSuiteSpec -Name 'SidecarActionsCore' -File 'Test-SidecarActionsCore.mjs' -Group 'ManagerSidecar' -Weight 30 -DriveQuota 2 -CiSafe $true),
    (New-CrbSuiteSpec -Name 'SidecarMigrationAndTrust' -File 'Test-SidecarMigrationAndTrust.mjs' -Group 'ManagerSidecar' -Weight 30 -DriveQuota 2 -CiSafe $true),
    (New-CrbSuiteSpec -Name 'SidecarActionsCleanup' -File 'Test-SidecarActionsCleanup.mjs' -Group 'ManagerSidecar' -Weight 25 -DriveQuota 1 -CiSafe $true),
    (New-CrbSuiteSpec -Name 'SidecarSecurity' -File 'Test-SidecarSecurity.mjs' -Group 'ManagerSidecar' -Weight 23 -DriveQuota 1 -CiSafe $true),
    (New-CrbSuiteSpec -Name 'BrowserUi' -File 'Test-BrowserUi.mjs' -Group 'ManagerSidecar' -Weight 12 -DriveQuota 1 -CiSafe $true -RequiresBrowser $true),
    (New-CrbSuiteSpec -Name 'ScreenshotCheck' -Path (Join-Path $repoRoot 'scripts\screenshots\capture-screenshots.mjs') -Group 'ManagerSidecar' -Weight 12 -DriveQuota 0 -CiSafe $true -RequiresBrowser $true -OmitNodeTestFlag $true -Arguments @('--check')),
    (New-CrbSuiteSpec -Name 'SidecarInstaller' -File 'Test-SidecarInstaller.mjs' -Group 'ManagerSidecar' -Weight 12 -DriveQuota 1 -CiSafe $true),
    (New-CrbSuiteSpec -Name 'SidecarUi' -File 'Test-SidecarUi.mjs' -Group 'ManagerSidecar' -Weight 11 -DriveQuota 0 -CiSafe $true),

    # Registration / Release / Encoding (3 .ps1 suites, CiSafe = $true)
    (New-CrbSuiteSpec -Name 'Registration' -File 'Test-Registration.ps1' -Weight 19 -DriveQuota 0 -CiSafe $true -UsesNode $true),
    (New-CrbSuiteSpec -Name 'EncodingAndSyntax' -File 'Test-EncodingAndSyntax.ps1' -Weight 10 -DriveQuota 0 -CiSafe $true -UsesNode $true),
    (New-CrbSuiteSpec -Name 'BuildProvisionerRelease' -File 'Test-BuildProvisionerRelease.ps1' -Weight 9 -DriveQuota 0 -CiSafe $true),

    # ProvisionerContract (7 .ps1 suites, CiSafe = $true)
    (New-CrbSuiteSpec -Name 'ProvisionerSelfUpdateAlign' -File 'Test-ProvisionerSelfUpdateAlign.ps1' -Group 'ProvisionerContract' -Weight 35 -DriveQuota 0 -CiSafe $true),
    (New-CrbSuiteSpec -Name 'ProvisionerSelfUpdate' -File 'Test-ProvisionerSelfUpdate.ps1' -Group 'ProvisionerContract' -Weight 34 -DriveQuota 0 -CiSafe $true),
    (New-CrbSuiteSpec -Name 'ProvisionerSelfCheck' -File 'Test-ProvisionerSelfCheck.ps1' -Group 'ProvisionerContract' -Weight 29 -DriveQuota 0 -CiSafe $true),
    (New-CrbSuiteSpec -Name 'ProvisionerSelfUpdateEdge' -File 'Test-ProvisionerSelfUpdateEdge.ps1' -Group 'ProvisionerContract' -Weight 26 -DriveQuota 0 -CiSafe $true),
    (New-CrbSuiteSpec -Name 'ProvisionerMigration' -File 'Test-ProvisionerMigration.ps1' -Group 'ProvisionerContract' -Weight 21 -DriveQuota 2 -CiSafe $true),
    (New-CrbSuiteSpec -Name 'ProvisionerTrustAndCatalog' -File 'Test-ProvisionerTrustAndCatalog.ps1' -Group 'ProvisionerContract' -Weight 19 -DriveQuota 2 -CiSafe $true),
    (New-CrbSuiteSpec -Name 'ProvisionerVolumeAndAcl' -File 'Test-ProvisionerVolumeAndAcl.ps1' -Group 'ProvisionerContract' -Weight 19 -DriveQuota 2 -CiSafe $true),

    # ProjectKeyingAndJunctions (5 .ps1 suites, CiSafe = $true)
    (New-CrbSuiteSpec -Name 'BuildEnvLifecycle' -File 'Test-BuildEnvLifecycle.ps1' -Group 'ProjectKeyingAndJunctions' -Weight 41 -DriveQuota 2 -CiSafe $true),
    (New-CrbSuiteSpec -Name 'ProjectKeyingAndConfig' -File 'Test-ProjectKeyingAndConfig.ps1' -Group 'ProjectKeyingAndJunctions' -Weight 39 -DriveQuota 1 -CiSafe $true),
    (New-CrbSuiteSpec -Name 'EncodingAndBuildMutex' -File 'Test-EncodingAndBuildMutex.ps1' -Group 'ProjectKeyingAndJunctions' -Weight 35 -DriveQuota 1 -CiSafe $true),
    (New-CrbSuiteSpec -Name 'BuildLocksAndLiveness' -File 'Test-BuildLocksAndLiveness.ps1' -Group 'ProjectKeyingAndJunctions' -Weight 34 -DriveQuota 1 -CiSafe $true),
    (New-CrbSuiteSpec -Name 'BuildDirGitGuard' -File 'Test-BuildDirGitGuard.ps1' -Group 'ProjectKeyingAndJunctions' -Weight 33 -DriveQuota 2 -CiSafe $true),

    # BuildEnvAndWarmup (3 .ps1 suites, CiSafe = $true)
    (New-CrbSuiteSpec -Name 'CachedBuildAndTestCli' -File 'Test-CachedBuildAndTestCli.ps1' -Group 'BuildEnvAndWarmup' -Weight 30 -DriveQuota 1 -CiSafe $true),
    (New-CrbSuiteSpec -Name 'BuildEnvTempAndCcache' -File 'Test-BuildEnvTempAndCcache.ps1' -Group 'BuildEnvAndWarmup' -Weight 28 -DriveQuota 2 -CiSafe $true),
    (New-CrbSuiteSpec -Name 'BuildEnvConfig' -File 'Test-BuildEnvConfig.ps1' -Group 'BuildEnvAndWarmup' -Weight 21 -DriveQuota 1 -CiSafe $true),

    # AgentToolingWorkflow (5 .ps1 suites, CiSafe = $false)
    (New-CrbSuiteSpec -Name 'AgentToolingSync' -File 'Test-AgentToolingSync.ps1' -Group 'AgentToolingWorkflow' -Weight 38 -DriveQuota 0 -CiSafe $false),
    (New-CrbSuiteSpec -Name 'AgentToolingCopyEnvAndKeepBranch' -File 'Test-AgentToolingCopyEnvAndKeepBranch.ps1' -Group 'AgentToolingWorkflow' -Weight 34 -DriveQuota 0 -CiSafe $false),
    (New-CrbSuiteSpec -Name 'AgentToolingEphemeral' -File 'Test-AgentToolingEphemeral.ps1' -Group 'AgentToolingWorkflow' -Weight 32 -DriveQuota 1 -CiSafe $false),
    (New-CrbSuiteSpec -Name 'AgentToolingEphemeralComplete' -File 'Test-AgentToolingEphemeralComplete.ps1' -Group 'AgentToolingWorkflow' -Weight 26 -DriveQuota 1 -CiSafe $false),
    (New-CrbSuiteSpec -Name 'AgentToolingBranchReuse' -File 'Test-AgentToolingBranchReuse.ps1' -Group 'AgentToolingWorkflow' -Weight 21 -DriveQuota 0 -CiSafe $false),

    # CrossPluginSynergy (3 .ps1 suites, CiSafe = $false)
    (New-CrbSuiteSpec -Name 'CrossPluginHardLocks' -File 'Test-CrossPluginHardLocks.ps1' -Group 'CrossPluginSynergy' -Weight 37 -DriveQuota 2 -CiSafe $false -UsesNode $true),
    (New-CrbSuiteSpec -Name 'CrossPluginBuildsAndUpload' -File 'Test-CrossPluginBuildsAndUpload.ps1' -Group 'CrossPluginSynergy' -Weight 34 -DriveQuota 1 -CiSafe $false -UsesNode $true),
    (New-CrbSuiteSpec -Name 'CrossPluginLogsAndIpc' -File 'Test-CrossPluginLogsAndIpc.ps1' -Group 'CrossPluginSynergy' -Weight 28 -DriveQuota 1 -CiSafe $false -UsesNode $true)
)

$aliasMap = @{
    'SidecarActions'                      = @('SidecarActionsCore', 'SidecarActionsCleanup')
    'Test-SidecarActions'                 = @('SidecarActionsCore', 'SidecarActionsCleanup')
    'Test-SidecarActions.mjs'             = @('SidecarActionsCore', 'SidecarActionsCleanup')
    'SidecarActionsSettings'              = @('SidecarActionsCore')
    'Test-SidecarActionsSettings'         = @('SidecarActionsCore')
    'Test-SidecarActionsSettings.mjs'     = @('SidecarActionsCore')
    'SidecarLocksAndDrift'                = @('SidecarStateAndLocks', 'SidecarBootAndAclDrift')
    'Test-SidecarLocksAndDrift'           = @('SidecarStateAndLocks', 'SidecarBootAndAclDrift')
    'Test-SidecarLocksAndDrift.mjs'       = @('SidecarStateAndLocks', 'SidecarBootAndAclDrift')
    'SidecarTrustPreflight'               = @('SidecarMigrationAndTrust')
    'Test-SidecarTrustPreflight'          = @('SidecarMigrationAndTrust')
    'Test-SidecarTrustPreflight.mjs'      = @('SidecarMigrationAndTrust')
    'SidecarMigration'                    = @('SidecarMigrationAndTrust')
    'Test-SidecarMigration'               = @('SidecarMigrationAndTrust')
    'Test-SidecarMigration.mjs'           = @('SidecarMigrationAndTrust')
    'CachedBuildCli'                      = @('CachedBuildAndTestCli')
    'Test-CachedBuildCli'                 = @('CachedBuildAndTestCli')
    'Test-CachedBuildCli.ps1'             = @('CachedBuildAndTestCli')
    'CachedTestCli'                       = @('CachedBuildAndTestCli')
    'Test-CachedTestCli'                  = @('CachedBuildAndTestCli')
    'Test-CachedTestCli.ps1'              = @('CachedBuildAndTestCli')
    'CachedBuildAndStatusCli'             = @('CachedBuildAndTestCli')
    'Test-CachedBuildAndStatusCli'        = @('CachedBuildAndTestCli')
    'CachedTestNativeArgs'                = @('CachedBuildAndTestCli')
    'Test-CachedTestNativeArgs'           = @('CachedBuildAndTestCli')
    'CachedTestIsolation'                 = @('CachedBuildAndTestCli')
    'Test-CachedTestIsolation'            = @('CachedBuildAndTestCli')
    'BuildDirGitGuardFallback'            = @('BuildDirGitGuard')
    'Test-BuildDirGitGuardFallback'       = @('BuildDirGitGuard')
    'BuildDirGitGuardConfig'              = @('BuildDirGitGuard')
    'Test-BuildDirGitGuardConfig'         = @('BuildDirGitGuard')
    'BuildDirGitGuardDormant'             = @('BuildDirGitGuard')
    'Test-BuildDirGitGuardDormant'        = @('BuildDirGitGuard')
    'BuildEnvPruneAndDetach'              = @('BuildEnvLifecycle')
    'Test-BuildEnvPruneAndDetach'         = @('BuildEnvLifecycle')
    'EnterBuildEnvScope'                  = @('BuildEnvLifecycle')
    'Test-EnterBuildEnvScope'             = @('BuildEnvLifecycle')
    'JunctionsAndBundle'                  = @('BuildEnvLifecycle')
    'Test-JunctionsAndBundle'             = @('BuildEnvLifecycle')
    'EncodingDetachAttach'                = @('EncodingAndBuildMutex')
    'Test-EncodingDetachAttach'           = @('EncodingAndBuildMutex')
    'EncodingStatus'                      = @('EncodingAndBuildMutex')
    'Test-EncodingStatus'                 = @('EncodingAndBuildMutex')
    'ProjectEncodingCheck'                = @('EncodingAndBuildMutex')
    'Test-ProjectEncodingCheck'           = @('EncodingAndBuildMutex')
    'BuildMutexConcurrency'               = @('BuildLocksAndLiveness')
    'Test-BuildMutexConcurrency'          = @('BuildLocksAndLiveness')
    'ProvisionerInputAndReparse'          = @('ProvisionerSelfCheck')
    'Test-ProvisionerInputAndReparse'     = @('ProvisionerSelfCheck')
    'ProvisionerSubfolderRelocate'        = @('ProvisionerMigration')
    'Test-ProvisionerSubfolderRelocate'   = @('ProvisionerMigration')
    'ProvisionerSelfUpdateState'          = @('ProvisionerSelfUpdate')
    'Test-ProvisionerSelfUpdateState'     = @('ProvisionerSelfUpdate')
    'ProvisionerSelfUpdateFloor'          = @('ProvisionerSelfUpdate')
    'Test-ProvisionerSelfUpdateFloor'     = @('ProvisionerSelfUpdate')
    'ProvisionerSelfUpdateUpToDate'       = @('ProvisionerSelfUpdate')
    'Test-ProvisionerSelfUpdateUpToDate'  = @('ProvisionerSelfUpdate')
    'AgentToolingEphemeralDetached'       = @('AgentToolingEphemeral')
    'Test-AgentToolingEphemeralDetached'  = @('AgentToolingEphemeral')
    'AgentToolingSyncConflict'            = @('AgentToolingSync')
    'Test-AgentToolingSyncConflict'       = @('AgentToolingSync')
    'AgentToolingNewProject'              = @('AgentToolingSync')
    'Test-AgentToolingNewProject'         = @('AgentToolingSync')
    'AgentToolingCopyEnv'                 = @('AgentToolingCopyEnvAndKeepBranch')
    'Test-AgentToolingCopyEnv'            = @('AgentToolingCopyEnvAndKeepBranch')
    'AgentToolingKeepBranch'              = @('AgentToolingCopyEnvAndKeepBranch')
    'Test-AgentToolingKeepBranch'         = @('AgentToolingCopyEnvAndKeepBranch')
    'AgentToolingProtection'              = @('AgentToolingCopyEnvAndKeepBranch')
    'Test-AgentToolingProtection'         = @('AgentToolingCopyEnvAndKeepBranch')
    'AgentToolingShims'                   = @('AgentToolingBranchReuse')
    'Test-AgentToolingShims'              = @('AgentToolingBranchReuse')
    'CrossPluginHardLocksRebuild'         = @('CrossPluginHardLocks')
    'Test-CrossPluginHardLocksRebuild'    = @('CrossPluginHardLocks')
    'CrossPluginHardLocksUninstall'       = @('CrossPluginHardLocks')
    'Test-CrossPluginHardLocksUninstall'  = @('CrossPluginHardLocks')
    'CrossPluginLogsAndLocks'             = @('CrossPluginLogsAndIpc')
    'Test-CrossPluginLogsAndLocks'        = @('CrossPluginLogsAndIpc')
    'CrossPluginCleanupAndFailover'       = @('CrossPluginBuildsAndUpload')
    'Test-CrossPluginCleanupAndFailover'  = @('CrossPluginBuildsAndUpload')
    'CrossPluginUploadPortLease'          = @('CrossPluginBuildsAndUpload')
    'Test-CrossPluginUploadPortLease'     = @('CrossPluginBuildsAndUpload')
    'Test-AgentToolingWorkflow'           = @('AgentToolingWorkflow')
    'Test-AgentToolingWorkflow.ps1'       = @('AgentToolingWorkflow')
    'Test-CrossPluginSynergy'             = @('CrossPluginSynergy')
    'Test-CrossPluginSynergy.ps1'         = @('CrossPluginSynergy')
    'Test-BuildEnvAndWarmup'              = @('BuildEnvAndWarmup')
    'Test-BuildEnvAndWarmup.ps1'          = @('BuildEnvAndWarmup')
    'Test-ProjectKeyingAndJunctions'      = @('ProjectKeyingAndJunctions')
    'Test-ProjectKeyingAndJunctions.ps1'  = @('ProjectKeyingAndJunctions')
    'Test-ProvisionerContract'            = @('ProvisionerContract')
    'Test-ProvisionerContract.ps1'        = @('ProvisionerContract')
}

$excludeNames = @()
if ($SkipCrossPlugin) {
    $excludeNames = @($allUnits | Where-Object { $_.Name -eq 'CrossPluginSynergy' -or $_.Group -eq 'CrossPluginSynergy' } | ForEach-Object { $_.Name })
}

$savedEnv = @{}
foreach ($envName in @(
    'AGY_TEST_DRIVE_POOL',
    'CRB_TEST_RUNSPACE_DLL',
    'CRB_TEST_ARG_PROBE_EXE',
    'ESP_REMOTE_SERIAL_ROOT',
    'SERIAL_MONITOR_PYTHON'
)) {
    $savedEnv[$envName] = [Environment]::GetEnvironmentVariable($envName, 'Process')
}
$script:precompileDir = $null

try {
    # Clear inherited AGY_TEST_DRIVE_POOL before dot-sourcing/probing upfront drive letters.
    [Environment]::SetEnvironmentVariable('AGY_TEST_DRIVE_POOL', $null, 'Process')
    . $concurrencyLibPath

    $resolveDrivePool = {
        param($selectedSuites)
        $needsDrives = (@($selectedSuites | Where-Object { $_.DriveQuota -gt 0 })).Count -gt 0
        if (-not $needsDrives) {
            return @()
        }
        $maxUnitDriveQuota = 0
        foreach ($u in $selectedSuites) {
            if ($u.DriveQuota -gt $maxUnitDriveQuota) {
                $maxUnitDriveQuota = $u.DriveQuota
            }
        }
        $pool = @(Get-FreeTestDriveLetters -All)
        if ($pool.Count -lt $maxUnitDriveQuota) {
            throw ("Insufficient free drive letters ({0} available: {1}) for maximum required DriveQuota ({2})." -f $pool.Count, ($pool -join ', '), $maxUnitDriveQuota)
        }
        return $pool
    }

    $onBeforeRun = {
        param($ctx)

        $baseTemp = if ($null -ne $ctx.RamScratch -and -not [string]::IsNullOrWhiteSpace([string]$ctx.RamScratch.TempDir)) {
            [string]$ctx.RamScratch.TempDir
        }
        else {
            [System.IO.Path]::GetTempPath()
        }
        $script:precompileDir = Join-Path $baseTemp ('crb_precompile_' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
        [void][System.IO.Directory]::CreateDirectory($script:precompileDir)

        $env:CRB_TEST_RUNSPACE_DLL = Export-CrbTestRunspaceDll -OutputPath (Join-Path $script:precompileDir 'CrbTestRunspaceHost.dll')
        $env:CRB_TEST_ARG_PROBE_EXE = Export-CrbTestArgProbeExe -OutputPath (Join-Path $script:precompileDir 'CSharpArgProbe.exe')

        $espRoot = Resolve-EspRemoteSerialRoot -RepoRoot $repoRoot
        if (-not [string]::IsNullOrWhiteSpace($espRoot)) {
            $env:ESP_REMOTE_SERIAL_ROOT = $espRoot
        }
        try {
            $pySerial = Resolve-PyserialPython
            if (-not [string]::IsNullOrWhiteSpace($pySerial)) {
                $env:SERIAL_MONITOR_PYTHON = $pySerial
            }
        }
        catch {}
    }

    $matrix = Invoke-AgyTestSuiteMatrix `
        -Suites $allUnits `
        -ProjectName 'Antigravity-CachedRAMBuild' `
        -RepoRoot $repoRoot `
        -Only $Only `
        -AliasMap $aliasMap `
        -ExcludeNames $excludeNames `
        -Sequential:$Sequential `
        -Order $Order `
        -OrderExplicit:($PSBoundParameters.ContainsKey('Order')) `
        -OrderSeed $OrderSeed `
        -SeedExplicit:($PSBoundParameters.ContainsKey('OrderSeed')) `
        -NoRamTemp:$NoRamTemp `
        -AlwaysClean:$AlwaysClean `
        -JsonReport $JsonReport `
        -QuietPass:$QuietPass `
        -CiOnly:$CiOnly `
        -MaxWorkers $MaxWorkers `
        -OrderSalt 'crb-outer' `
        -SuiteBudgetSeconds 60.0 `
        -TotalBudgetSeconds 180.0 `
        -FailFast:$FailFast `
        -ResolveDrivePool $resolveDrivePool `
        -DrivePoolEnvVar 'AGY_TEST_DRIVE_POOL' `
        -OnBeforeRun $onBeforeRun

    $failedRows = @($matrix.Results | Where-Object { $_.Status -eq 'FAIL' })
    if ($failedRows.Count -gt 0) {
        exit 1
    }
    exit 0
}
finally {
    foreach ($envName in $savedEnv.Keys) {
        [Environment]::SetEnvironmentVariable($envName, $savedEnv[$envName], 'Process')
    }
    if (-not [string]::IsNullOrWhiteSpace($script:precompileDir) -and [System.IO.Directory]::Exists($script:precompileDir)) {
        try { [System.IO.Directory]::Delete($script:precompileDir, $true) } catch {}
    }
}
