#Requires -Version 5.1
<#
.SYNOPSIS
    Non-elevated contract & security test of provisioner/Elevated-AimProvisioner.ps1 and provisioner/lib/*.ps1,
    covering modular High-IL AST contract, self-verification prelude, -Switch=true @p wire format,
    strict input/path/ZipSlip/SHA-256 validation, multi-version trusted-aim-releases.json catalog,
    admin-only staging ACLs, CAB post-extract guards, Defender volume checks, ShellHWDetection
    start-type preservation, complete <Letter>_* registry schema, multi-disk guard, reboot detection,
    provisioner active mutex (-TestOnlyTrustSource), and AimSelfUpdate.ps1 (loopback HTTP mock,
    locked-down redirect allowlist, unified SelfUpdate, InstallSelf, Remove-InstalledProvisionerDir).
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$provDir = Join-Path $repoRoot "provisioner"
$provPath = Join-Path $provDir "Elevated-AimProvisioner.ps1"
$psExe = Join-Path $PSHOME "powershell.exe"

. (Join-Path $PSScriptRoot "lib\TestConcurrency.ps1")
. (Join-Path $PSScriptRoot "lib\TestRunspace.ps1")
. (Join-Path $PSScriptRoot "lib\TestAssertions.ps1")
Initialize-CrbTestCounters

$script:IsCurrentAdmin = ([Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

function Invoke-ProvisionerCli {
    param(
        [string[]]$CliArgs,
        [string]$TargetPath = $provPath,
        [switch]$NoTestOnlyTrustSource
    )
    $effectiveArgs = New-Object System.Collections.Generic.List[string]
    if (-not $NoTestOnlyTrustSource) {
        $effectiveArgs.Add('-TestOnlyTrustSource')
    }
    foreach ($a in @($CliArgs)) { $effectiveArgs.Add([string]$a) }
    $prevEap = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        $out = (& $psExe -NoProfile -ExecutionPolicy Bypass -File $TargetPath @($effectiveArgs.ToArray()) 2>&1 | Out-String -Width 4096)
        $ec = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $prevEap
    }
    return [pscustomobject]@{ ExitCode = $ec; Output = $out }
}

function Invoke-TestProvisionerCliInProcess {
    param(
        [string[]]$CliArgs,
        [string]$TargetPath = $provPath
    )
    $effectiveArgs = New-Object System.Collections.Generic.List[string]
    foreach ($a in @($CliArgs)) { $effectiveArgs.Add([string]$a) }
    $effectiveArgs.Add('-TestOnlyTrustSource')
    if ($null -eq $script:cliRunspaceSess) {
        return Invoke-ProvisionerCliInProcess -ProvisionerPath $TargetPath -CliArgs @($effectiveArgs.ToArray())
    }
    $paramMap = @{}
    $rawArgs = @($effectiveArgs.ToArray())
    for ($i = 0; $i -lt $rawArgs.Count; $i++) {
        $tok = [string]$rawArgs[$i]
        if ($tok -notmatch '^-([A-Za-z][A-Za-z0-9_]*)(?::(.*))?$') {
            throw "Unsupported CLI argument token '$tok' (expected -Name or -Name:Value)."
        }
        $name = $Matches[1]
        if ($Matches.ContainsKey(2)) {
            $rawVal = [string]$Matches[2]
            if ($rawVal -ieq 'true' -or $rawVal -ieq '$true') {
                $paramMap[$name] = $true
            }
            elseif ($rawVal -ieq 'false' -or $rawVal -ieq '$false') {
                $paramMap[$name] = $false
            }
            else {
                $paramMap[$name] = $rawVal
            }
        }
        elseif (($i + 1 -ge $rawArgs.Count) -or ([string]$rawArgs[$i + 1] -match '^-[A-Za-z]')) {
            $paramMap[$name] = $true
        }
        else {
            $paramMap[$name] = [string]$rawArgs[$i + 1]
            $i++
        }
    }
    $escapedPath = $TargetPath.Replace("'", "''")
    $cliScript = "& '$escapedPath' @CRB_CliParams`nif (-not `$?) { if (`$null -ne `$LASTEXITCODE -and `$LASTEXITCODE -ne 0) { exit `$LASTEXITCODE }; exit 1 }"
    return Invoke-InRunspaceSession -Session $script:cliRunspaceSess -CaptureConsoleStreams -Variables @{ CRB_CliParams = $paramMap } -ScriptText $cliScript
}

function Invoke-ProvisionerDotSourcedChild {
    param([string]$BodyScript)
    $fullScript = @"
`$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Add-Type -AssemblyName System.ServiceProcess
. '$($provPath.Replace("'", "''"))' -TestOnlyTrustSource
$BodyScript
"@
    return Invoke-InProcessPowerShell -CaptureConsoleStreams -ScriptText $fullScript
}

function New-SyntheticProvisionerDir {
    param(
        [Parameter(Mandatory = $true)][string]$DestinationDir,
        [Parameter(Mandatory = $false)][hashtable]$MetaOverride = $null,
        [Parameter(Mandatory = $false)][object]$CatalogOverride = $null,
        [Parameter(Mandatory = $false)][switch]$WriteProvisionerJson
    )

    if (-not [System.IO.Directory]::Exists($DestinationDir)) {
        [void][System.IO.Directory]::CreateDirectory($DestinationDir)
    }
    $libDst = Join-Path $DestinationDir "lib"
    if (-not [System.IO.Directory]::Exists($libDst)) {
        [void][System.IO.Directory]::CreateDirectory($libDst)
    }

    [System.IO.File]::WriteAllBytes((Join-Path $DestinationDir "Elevated-AimProvisioner.ps1"), [System.IO.File]::ReadAllBytes($provPath))
    foreach ($libFile in (Get-ChildItem -LiteralPath (Join-Path $provDir "lib") -Filter "*.ps1" -File)) {
        [System.IO.File]::WriteAllBytes((Join-Path $libDst $libFile.Name), [System.IO.File]::ReadAllBytes($libFile.FullName))
    }
    $sharedSafeDel = Join-Path $repoRoot "shared\ps\SafeDelete.ps1"
    [System.IO.File]::WriteAllBytes((Join-Path $libDst "SafeDelete.ps1"), [System.IO.File]::ReadAllBytes($sharedSafeDel))

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    if ($null -ne $MetaOverride) {
        $metaText = ($MetaOverride | ConvertTo-Json -Depth 4) + "`n"
        [System.IO.File]::WriteAllText((Join-Path $DestinationDir "manifest-meta.json"), $metaText, $utf8NoBom)
    }
    else {
        [System.IO.File]::WriteAllBytes((Join-Path $DestinationDir "manifest-meta.json"), [System.IO.File]::ReadAllBytes((Join-Path $provDir "manifest-meta.json")))
    }

    if ($null -ne $CatalogOverride) {
        $catText = if ($CatalogOverride -is [string]) { $CatalogOverride } else { ($CatalogOverride | ConvertTo-Json -Depth 8) + "`n" }
        [System.IO.File]::WriteAllText((Join-Path $DestinationDir "trusted-aim-releases.json"), $catText, $utf8NoBom)
    }
    else {
        [System.IO.File]::WriteAllBytes((Join-Path $DestinationDir "trusted-aim-releases.json"), [System.IO.File]::ReadAllBytes((Join-Path $provDir "trusted-aim-releases.json")))
    }

    if ($WriteProvisionerJson) {
        $metaObj = ([System.IO.File]::ReadAllText((Join-Path $DestinationDir "manifest-meta.json"), $utf8NoBom)) | ConvertFrom-Json
        $catObj = ([System.IO.File]::ReadAllText((Join-Path $DestinationDir "trusted-aim-releases.json"), $utf8NoBom)) | ConvertFrom-Json
        $catVer = if ($null -ne $catObj.PSObject.Properties['catalogVersion']) { [int]$catObj.catalogVersion } else { 1 }
        $relPaths = @(
            'Elevated-AimProvisioner.ps1',
            'lib/AimCommon.ps1',
            'lib/AimDiscovery.ps1',
            'lib/AimInstaller.ps1',
            'lib/AimReadOnlyCommon.ps1',
            'lib/AimSelfUpdate.ps1',
            'lib/AimTrust.ps1',
            'lib/AimVolume.ps1',
            'lib/SafeDelete.ps1',
            'manifest-meta.json',
            'trusted-aim-releases.json'
        ) | Sort-Object
        $filesMap = [ordered]@{}
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try {
            foreach ($rp in $relPaths) {
                $bytes = [System.IO.File]::ReadAllBytes((Join-Path $DestinationDir ($rp -replace '/', '\')))
                $filesMap[$rp] = ([System.BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToUpperInvariant()
            }
        }
        finally {
            $sha.Dispose()
        }
        $pj = [ordered]@{
            protocol       = [int]$metaObj.protocol
            version        = [string]$metaObj.version
            releaseTag     = [string]$metaObj.releaseTag
            catalogVersion = $catVer
            installedAtUtc = '2026-12-26T00:00:00Z'
            files          = $filesMap
        }
        [System.IO.File]::WriteAllText((Join-Path $DestinationDir "provisioner.json"), (($pj | ConvertTo-Json -Depth 4) + "`n"), $utf8NoBom)
    }
}

function New-SyntheticProvisionerZipBytes {
    param(
        [Parameter(Mandatory = $true)][hashtable]$Meta,
        [Parameter(Mandatory = $false)][object]$CatalogOverride = $null,
        [Parameter(Mandatory = $false)][string[]]$OmitFiles = @(),
        [Parameter(Mandatory = $false)][string]$ExtraEntryName = '',
        [Parameter(Mandatory = $false)][string]$ExtraEntryContent = 'extra'
    )

    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)

    $relPaths = @(
        'Elevated-AimProvisioner.ps1',
        'lib/AimCommon.ps1',
        'lib/AimDiscovery.ps1',
        'lib/AimInstaller.ps1',
        'lib/AimReadOnlyCommon.ps1',
        'lib/AimSelfUpdate.ps1',
        'lib/AimTrust.ps1',
        'lib/AimVolume.ps1',
        'lib/SafeDelete.ps1',
        'manifest-meta.json',
        'trusted-aim-releases.json'
    ) | Sort-Object

    $ms = New-Object System.IO.MemoryStream
    try {
        $arch = New-Object System.IO.Compression.ZipArchive($ms, [System.IO.Compression.ZipArchiveMode]::Create, $true)
        try {
            foreach ($rp in $relPaths) {
                if ($OmitFiles -contains $rp) { continue }
                $bytes = if ($rp -eq 'manifest-meta.json') {
                    $utf8NoBom.GetBytes((($Meta | ConvertTo-Json -Depth 4) + "`n"))
                }
                elseif ($rp -eq 'trusted-aim-releases.json' -and ($null -ne $CatalogOverride)) {
                    $txt = if ($CatalogOverride -is [string]) { $CatalogOverride } else { ($CatalogOverride | ConvertTo-Json -Depth 8) + "`n" }
                    $utf8NoBom.GetBytes($txt)
                }
                elseif ($rp -eq 'lib/SafeDelete.ps1') {
                    [System.IO.File]::ReadAllBytes((Join-Path $repoRoot 'shared\ps\SafeDelete.ps1'))
                }
                else {
                    [System.IO.File]::ReadAllBytes((Join-Path $provDir ($rp -replace '/', '\')))
                }
                $entry = $arch.CreateEntry($rp, [System.IO.Compression.CompressionLevel]::Optimal)
                $es = $entry.Open()
                try { $es.Write($bytes, 0, $bytes.Length) } finally { $es.Dispose() }
            }
            if (-not [string]::IsNullOrEmpty($ExtraEntryName)) {
                $eb = $utf8NoBom.GetBytes($ExtraEntryContent)
                $ee = $arch.CreateEntry($ExtraEntryName, [System.IO.Compression.CompressionLevel]::Optimal)
                $ees = $ee.Open()
                try { $ees.Write($eb, 0, $eb.Length) } finally { $ees.Dispose() }
            }
        }
        finally {
            $arch.Dispose()
        }
        return $ms.ToArray()
    }
    finally {
        $ms.Dispose()
    }
}

function Start-LoopbackMockGitHubServer {
    $tcp = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
    $tcp.Start()
    $port = $tcp.LocalEndpoint.Port
    $tcp.Stop()

    $prefix = "http://127.0.0.1:${port}/"
    $routes = [hashtable]::Synchronized(@{})
    $requests = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'
    $readyEvent = New-Object System.Threading.ManualResetEventSlim($false)
    $startupError = [hashtable]::Synchronized(@{ Error = $null })

    $rs = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
    $rs.ThreadOptions = [System.Management.Automation.Runspaces.PSThreadOptions]::UseNewThread
    $rs.Open()
    $rs.SessionStateProxy.SetVariable('MockPrefix', $prefix)
    $rs.SessionStateProxy.SetVariable('MockRoutes', $routes)
    $rs.SessionStateProxy.SetVariable('MockRequests', $requests)
    $rs.SessionStateProxy.SetVariable('MockReadyEvent', $readyEvent)
    $rs.SessionStateProxy.SetVariable('MockStartupError', $startupError)

    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript(@'
$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add($MockPrefix)
try {
    $listener.Start()
}
catch {
    $MockStartupError['Error'] = $_.Exception.Message
    $MockReadyEvent.Set()
    return
}
$MockRoutes['__Listener'] = $listener
$MockReadyEvent.Set()

try {
    while ($listener.IsListening) {
        $ctx = $null
        try {
            $ctx = $listener.GetContext()
        }
        catch {
            break
        }
        if ($null -eq $ctx) { break }
        try {
            $req = $ctx.Request
            $resp = $ctx.Response
            $key = "$($req.HttpMethod.ToUpperInvariant()) $($req.RawUrl)"
            $MockRequests.Enqueue($key)

            $handler = $null
            if ($MockRoutes.ContainsKey($key)) {
                $handler = $MockRoutes[$key]
            }
            elseif ($MockRoutes.ContainsKey($req.RawUrl)) {
                $handler = $MockRoutes[$req.RawUrl]
            }

            if ($null -eq $handler) {
                $resp.StatusCode = 404
                $resp.ContentLength64 = 0
                $resp.Close()
                continue
            }

            $resp.StatusCode = [int]$handler.StatusCode
            if ($null -ne $handler.Headers) {
                foreach ($hk in $handler.Headers.Keys) {
                    $resp.AddHeader([string]$hk, [string]$handler.Headers[$hk])
                }
            }
            $bodyBytes = if ($null -ne $handler.Body) { [byte[]]$handler.Body } else { [byte[]]@() }
            if ($req.HttpMethod.Equals('HEAD', [System.StringComparison]::OrdinalIgnoreCase)) {
                $resp.ContentLength64 = $bodyBytes.Length
                $resp.Close()
            }
            else {
                $resp.ContentLength64 = $bodyBytes.Length
                if ($bodyBytes.Length -gt 0) {
                    $resp.OutputStream.Write($bodyBytes, 0, $bodyBytes.Length)
                }
                $resp.Close()
            }
        }
        catch {
            try { $ctx.Response.Abort() } catch {}
        }
    }
}
finally {
    try { $listener.Close() } catch {}
}
'@)
    $asyncHandle = $ps.BeginInvoke()
    if (-not $readyEvent.Wait(10000)) {
        try { $ps.Stop() } catch {}
        try { $ps.Dispose() } catch {}
        try { $rs.Close(); $rs.Dispose() } catch {}
        throw "Timed out starting loopback mock HTTP server."
    }
    if ($null -ne $startupError['Error']) {
        try { $ps.Dispose() } catch {}
        try { $rs.Close(); $rs.Dispose() } catch {}
        throw "Failed starting loopback mock HTTP server: $($startupError['Error'])"
    }

    return [pscustomobject]@{
        BaseUrl      = "http://127.0.0.1:${port}/Adam5Wu/Antigravity-CachedRAMBuild"
        Origin       = "http://127.0.0.1:${port}"
        Port         = $port
        Routes       = $routes
        Requests     = $requests
        Runspace     = $rs
        PowerShell   = $ps
        AsyncHandle  = $asyncHandle
        ReadyEvent   = $readyEvent
    }
}

function Stop-LoopbackMockGitHubServer {
    param([pscustomobject]$Server)
    if ($null -eq $Server) { return }
    try {
        if ($Server.Routes.ContainsKey('__Listener') -and $null -ne $Server.Routes['__Listener']) {
            $Server.Routes['__Listener'].Stop()
            $Server.Routes['__Listener'].Close()
        }
    }
    catch {}
    try { $Server.PowerShell.EndInvoke($Server.AsyncHandle) | Out-Null } catch {}
    try { $Server.PowerShell.Dispose() } catch {}
    try { $Server.Runspace.Close(); $Server.Runspace.Dispose() } catch {}
    try { $Server.ReadyEvent.Dispose() } catch {}
}

function Set-MockReleaseRoutes {
    param(
        [pscustomobject]$Server,
        [string]$Tag,
        [byte[]]$ZipBytes,
        [byte[]]$CatalogBytes,
        [string]$ZipShaOverride = '',
        [string]$CatalogShaOverride = ''
    )

    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $zipSha = if (-not [string]::IsNullOrEmpty($ZipShaOverride)) {
            $ZipShaOverride
        }
        else {
            ([System.BitConverter]::ToString($sha.ComputeHash($ZipBytes)) -replace '-', '').ToLowerInvariant()
        }
        $catSha = if (-not [string]::IsNullOrEmpty($CatalogShaOverride)) {
            $CatalogShaOverride
        }
        else {
            ([System.BitConverter]::ToString($sha.ComputeHash($CatalogBytes)) -replace '-', '').ToLowerInvariant()
        }
    }
    finally {
        $sha.Dispose()
    }

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $sumsBytes = $utf8NoBom.GetBytes("${zipSha}  CRB-Provisioner.zip`n${catSha}  trusted-aim-releases.json`n")

    $dlBase = "/Adam5Wu/Antigravity-CachedRAMBuild/releases/download/${Tag}"
    $Server.Routes["GET ${dlBase}/SHA256SUMS.txt"] = [pscustomobject]@{ StatusCode = 200; Headers = @{ 'Content-Type' = 'text/plain' }; Body = $sumsBytes }
    $Server.Routes["GET ${dlBase}/CRB-Provisioner.zip"] = [pscustomobject]@{ StatusCode = 200; Headers = @{ 'Content-Type' = 'application/zip' }; Body = $ZipBytes }
    $Server.Routes["GET ${dlBase}/trusted-aim-releases.json"] = [pscustomobject]@{ StatusCode = 200; Headers = @{ 'Content-Type' = 'application/json' }; Body = $CatalogBytes }
}

function Reset-TestDirectoryAclTree {
    param(
        [Parameter(Mandatory = $true)]
        [string]$RootPath
    )
    if (-not [System.IO.Directory]::Exists($RootPath)) {
        return
    }
    $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
    $inh = ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)
    $meRule = New-Object System.Security.AccessControl.FileSystemAccessRule(
        $me,
        [System.Security.AccessControl.FileSystemRights]::FullControl,
        $inh,
        [System.Security.AccessControl.PropagationFlags]::None,
        [System.Security.AccessControl.AccessControlType]::Allow
    )
    $stack = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($RootPath)
    while ($stack.Count -gt 0) {
        $cur = $stack.Pop()
        try {
            $attrs = [System.IO.File]::GetAttributes($cur)
            if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                continue
            }
            $sec = [System.IO.Directory]::GetAccessControl($cur, [System.Security.AccessControl.AccessControlSections]::Access)
            $sec.SetAccessRuleProtection($false, $false)
            foreach ($r in @($sec.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]))) {
                [void]$sec.RemoveAccessRule($r)
            }
            $sec.AddAccessRule($meRule)
            [System.IO.Directory]::SetAccessControl($cur, $sec)
            foreach ($sub in [System.IO.Directory]::GetDirectories($cur)) {
                $stack.Push($sub)
            }
        }
        catch {}
    }
}

function Reset-TestSubstBackingDir {
    param(
        [Parameter(Mandatory = $true)]
        [string]$BackingPath
    )
    if ([System.IO.Directory]::Exists($BackingPath)) {
        $entries = [System.IO.Directory]::GetFileSystemEntries($BackingPath)
        $isProt = ([System.IO.Directory]::GetAccessControl($BackingPath, [System.Security.AccessControl.AccessControlSections]::Access)).AreAccessRulesProtected
        if ($entries.Count -eq 0 -and (-not $isProt)) {
            return
        }
        Reset-TestDirectoryAclTree -RootPath $BackingPath
        Get-ChildItem -LiteralPath $BackingPath -Force -ErrorAction SilentlyContinue | ForEach-Object {
            Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    else {
        [void][System.IO.Directory]::CreateDirectory($BackingPath)
    }
}

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_prov_" + [Guid]::NewGuid().ToString("N"))
$testStageBase = Join-Path $testRoot "test_stage_base"
$fixedTempBase = if (-not [string]::IsNullOrWhiteSpace($env:CRB_TEST_FIXED_TEMP_DIR)) {
    $env:CRB_TEST_FIXED_TEMP_DIR.Trim()
}
elseif (-not [string]::IsNullOrWhiteSpace($env:AGY_TEST_FIXED_TEMP_DIR)) {
    $env:AGY_TEST_FIXED_TEMP_DIR.Trim()
}
else {
    [System.IO.Path]::GetTempPath()
}
$fixedTempBase = [System.IO.Path]::GetFullPath($fixedTempBase)
$fixedTestRoot = Join-Path $fixedTempBase ("crb_test_prov_fixed_" + [Guid]::NewGuid().ToString("N"))
[System.IO.Directory]::CreateDirectory($testRoot) | Out-Null
[System.IO.Directory]::CreateDirectory($testStageBase) | Out-Null
[System.IO.Directory]::CreateDirectory($fixedTestRoot) | Out-Null
$script:substBacking = Join-Path $testRoot "subst_occ"
[System.IO.Directory]::CreateDirectory($script:substBacking) | Out-Null
$script:substDrive = ''
$script:substMapped = $false
$script:cliRunspaceSess = $null
$origPsLoc = (Get-Location).ProviderPath
$origEnvCwd = [System.Environment]::CurrentDirectory

# Dot-source Elevated-AimProvisioner.ps1 with -TestOnlyTrustSource in suite preamble
. $provPath -TestOnlyTrustSource
$origAssertAdminOnlyStagingBase = (Get-Item -LiteralPath "Function:\Assert-AdminOnlyStagingBase").ScriptBlock

try {
    $script:cliRunspaceSess = New-TestRunspaceSession
    $script:substDrive = New-TestSubstDrive -BackingPath $script:substBacking
    $script:substMapped = $true
    Assert-Test "1. Modular High-IL contract (zero [bool] params, -Switch=true @p splatting, zero Add-Type in SelfUpdate, zero -AllowDowngrade, expand.exe)" {
        $allProvPs1 = @($provPath) + @(Get-ChildItem -LiteralPath (Join-Path $provDir "lib") -Filter "*.ps1" -File | ForEach-Object { $_.FullName })
        Assert-Equal $allProvPs1.Count 8 "Expected Elevated-AimProvisioner.ps1 + 7 lib/*.ps1 files"

        $combinedSrc = New-Object System.Text.StringBuilder
        foreach ($ps1Path in $allProvPs1) {
            $tokens = $null
            $parseErrs = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($ps1Path, [ref]$tokens, [ref]$parseErrs)
            Assert-Equal $parseErrs.Count 0 "AST parse errors in '$ps1Path'"
            $text = [System.IO.File]::ReadAllText($ps1Path)
            [void]$combinedSrc.AppendLine($text)
            Assert-True ($text -notmatch 'extrac32') "Provisioner file '$ps1Path' must never use extrac32"
            Assert-True ($text -notmatch 'AllowDowngrade') "Provisioner file '$ps1Path' must never define or reference -AllowDowngrade"
        }

        $entrySrc = [System.IO.File]::ReadAllText($provPath)
        Assert-True ($entrySrc -match 'exit\s+\$exitCode') "Provisioner must terminate with explicit exit `$exitCode"
        $instSrc = [System.IO.File]::ReadAllText((Join-Path $provDir "lib\AimInstaller.ps1"))
        Assert-True ($instSrc -match "Get-System32ToolPath\s+-ToolName\s+'expand\.exe'") "AimInstaller.ps1 must use System32 expand.exe"
        $trustSrc = [System.IO.File]::ReadAllText((Join-Path $provDir "lib\AimTrust.ps1"))
        Assert-True ($trustSrc -match "Get-System32ToolPath\s+-ToolName\s+'expand\.exe'") "AimTrust.ps1 must use System32 expand.exe"

        # Zero Add-Type calls in AimSelfUpdate.ps1 (prevents AppDomain type leakage across major versions)
        $selfUpTokens = $null
        $selfUpErrs = $null
        $selfUpAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $provDir "lib\AimSelfUpdate.ps1"), [ref]$selfUpTokens, [ref]$selfUpErrs)
        $addTypeCmds = @($selfUpAst.FindAll({ param($node) ($node -is [System.Management.Automation.Language.CommandAst]) -and ($node.GetCommandName() -eq 'Add-Type') }, $true))
        Assert-Equal $addTypeCmds.Count 0 "AimSelfUpdate.ps1 must contain zero Add-Type calls"

        # Zero [bool] parameters on Elevated-AimProvisioner.ps1
        $entryTokens = $null
        $entryErrs = $null
        $entryAst = [System.Management.Automation.Language.Parser]::ParseFile($provPath, [ref]$entryTokens, [ref]$entryErrs)
        Assert-Equal $entryErrs.Count 0 "Entrypoint AST parse errors"
        foreach ($p in $entryAst.ParamBlock.Parameters) {
            $typeText = $p.StaticType.FullName
            Assert-True ($typeText -ne 'System.Boolean') "Parameter '$($p.Name.VariablePath.UserPath)' uses forbidden [bool] type"
        }

        # Verify -Switch=true @p trampoline binding + leading-'-' value pairs via powershell.exe -File
        $trampolineScript = Join-Path $testRoot "test_trampoline.ps1"
        $escapedEntry = $provPath.Replace("'", "''")
        $trampContent = @"
`$ErrorActionPreference = 'Stop'
`$global:LASTEXITCODE = 0
`$p = @{}
for (`$i = 0; `$i -lt `$args.Count; `$i++) {
    if (`$args[`$i] -match '^-([A-Za-z0-9]+)=(true|false)`$') {
        `$p[`$Matches[1]] = (`$Matches[2] -eq 'true')
    }
    elseif (`$args[`$i] -match '^-([A-Za-z0-9]+)`$' -and (`$i + 1) -lt `$args.Count) {
        `$p[`$Matches[1]] = `$args[++`$i]
    }
    else {
        throw "Invalid arg token: `$(`$args[`$i])"
    }
}
& '$escapedEntry' @p
exit `$LASTEXITCODE
"@
        [System.IO.File]::WriteAllText($trampolineScript, $trampContent, [System.Text.UTF8Encoding]::new($true))

        $prevEap = $ErrorActionPreference
        try {
            $ErrorActionPreference = "Continue"
            $trOut = (& $psExe -NoProfile -ExecutionPolicy Bypass -File $trampolineScript -Action InspectAimCab -CabPath (Join-Path $testRoot "missing.cab") -AsJson=true -TestOnlyTrustSource=true 2>&1 | Out-String)
            $trEc = $LASTEXITCODE
        }
        finally { $ErrorActionPreference = $prevEap }
        Assert-Equal $trEc 0 "-Switch=true @p trampoline InspectAimCab failed: $trOut"
        $trJson = $trOut.Trim() | ConvertFrom-Json
        Assert-Equal ([bool]$trJson.ok) $false "Expected InspectAimCab JSON with ok=false"

        # Leading-'-' string value (-Label "-Action") must NOT be misparsed as a switch
        $prevEap = $ErrorActionPreference
        try {
            $ErrorActionPreference = "Continue"
            $trLeadOut = (& $psExe -NoProfile -ExecutionPolicy Bypass -File $trampolineScript -Action SetVolumeLabel -DriveLetter C -Label "-Action" -TestOnlyTrustSource=true 2>&1 | Out-String)
            $trLeadEc = $LASTEXITCODE
        }
        finally { $ErrorActionPreference = $prevEap }
        Assert-Equal $trLeadEc 1 "Expected Drive C failure after binding -Label '-Action'"
        Assert-True ($trLeadOut -match 'system drive C: is strictly forbidden') "Expected C: error (not arg parse failure): $trLeadOut"
    }

    Assert-Test "1b. Self-verification prelude (admin-gated positive, negative ACL/ADS/tamper/extra/reparse/dot-source/%ProgramFiles%)" {
        # 1b-1. Positive real admin-owned directory passes self-check WITHOUT -TestOnlyTrustSource (gated on Administrator role)
        if ($script:IsCurrentAdmin) {
            $adminDir = Join-Path $testRoot "admin_selfcheck_ok"
            New-SyntheticProvisionerDir -DestinationDir $adminDir -WriteProvisionerJson
            $adminAcl = New-Object System.Security.AccessControl.DirectorySecurity
            $adminSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
            $sysSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
            $usersSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-545')
            $inh = ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)
            $prop = [System.Security.AccessControl.PropagationFlags]::None
            $adminAcl.SetOwner($adminSid)
            $adminAcl.SetAccessRuleProtection($true, $false)
            $adminAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sysSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $inh, $prop, [System.Security.AccessControl.AccessControlType]::Allow)))
            $adminAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($adminSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $inh, $prop, [System.Security.AccessControl.AccessControlType]::Allow)))
            $adminAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($usersSid, [System.Security.AccessControl.FileSystemRights]::ReadAndExecute, $inh, $prop, [System.Security.AccessControl.AccessControlType]::Allow)))
            [System.IO.Directory]::SetAccessControl($adminDir, $adminAcl)

            $adminProv = Join-Path $adminDir "Elevated-AimProvisioner.ps1"
            $rAdminPos = Invoke-ProvisionerCli -TargetPath $adminProv -NoTestOnlyTrustSource -CliArgs @("-Action", "InspectAimCab", "-CabPath", (Join-Path $testRoot "absent.cab"), "-AsJson")
            Assert-Equal $rAdminPos.ExitCode 0 "Elevated real admin-owned directory self-check failed: $($rAdminPos.Output)"
            $rAdminJson = $rAdminPos.Output.Trim() | ConvertFrom-Json
            Assert-Equal ([bool]$rAdminJson.ok) $false "Expected InspectAimCab JSON output on positive admin self-check"

            # On routine runs (non-InstallSelf, non-TestOnlyTrustSource), :Zone.Identifier ADS must be rejected
            $zFile = Join-Path $adminDir "lib\AimReadOnlyCommon.ps1"
            Set-Content -LiteralPath $zFile -Stream "Zone.Identifier" -Value "[ZoneTransfer]`r`nZoneId=3"
            $rZoneRoutine = Invoke-ProvisionerCli -TargetPath $adminProv -NoTestOnlyTrustSource -CliArgs @("-Action", "InspectAimCab", "-CabPath", (Join-Path $testRoot "absent.cab"), "-AsJson")
            Assert-Equal $rZoneRoutine.ExitCode 1 "Routine run with :Zone.Identifier ADS must fail self-check"
            Assert-True ($rZoneRoutine.Output -match "alternate data stream 'Zone\.Identifier'") "Expected Zone.Identifier rejection: $($rZoneRoutine.Output)"
            Remove-Item -LiteralPath $zFile -Stream "Zone.Identifier" -Force

            # Missing provisioner.json must fail routine self-check
            $pjBackup = [System.IO.File]::ReadAllBytes((Join-Path $adminDir "provisioner.json"))
            Remove-Item -LiteralPath (Join-Path $adminDir "provisioner.json") -Force
            $rMissingPj = Invoke-ProvisionerCli -TargetPath $adminProv -NoTestOnlyTrustSource -CliArgs @("-Action", "InspectAimCab", "-CabPath", (Join-Path $testRoot "absent.cab"), "-AsJson")
            Assert-Equal $rMissingPj.ExitCode 1 "Missing provisioner.json must fail routine self-check"
            Assert-True ($rMissingPj.Output -match "Missing integrity manifest 'provisioner\.json'") "Expected missing provisioner.json error: $($rMissingPj.Output)"
            [System.IO.File]::WriteAllBytes((Join-Path $adminDir "provisioner.json"), $pjBackup)
        }

        # 1b-2. Unconditional negative tests (unprotected root ACL, non-admin owner/write ACE, ADS, tampered/missing provisioner.json, modified lib, extra file, reparse, dot-source, %ProgramFiles%)
        $negDir = Join-Path $testRoot "neg_selfcheck"
        New-SyntheticProvisionerDir -DestinationDir $negDir -WriteProvisionerJson
        $negProv = Join-Path $negDir "Elevated-AimProvisioner.ps1"

        # Unprotected root ACL (AreAccessRulesProtected = $false) rejected without -TestOnlyTrustSource
        $rUnprot = Invoke-InProcessPowerShell -CaptureConsoleStreams -ScriptText "& '$($negProv.Replace("'", "''"))' -Action InspectAimCab -CabPath 'C:\missing.cab' -AsJson"
        Assert-Equal $rUnprot.ExitCode 1 "Unprotected root ACL must fail self-check"
        Assert-True ($rUnprot.Output -match 'AreAccessRulesProtected=true') "Expected protected ACL error: $($rUnprot.Output)"

        # Protected ACL with non-admin owner / non-admin write ACE rejected without -TestOnlyTrustSource
        $protUserDir = Join-Path $testRoot "neg_prot_nonadmin"
        New-SyntheticProvisionerDir -DestinationDir $protUserDir -WriteProvisionerJson
        $curIdentity = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        $nonAdminAcl = New-Object System.Security.AccessControl.DirectorySecurity
        $nonAdminAcl.SetAccessRuleProtection($true, $false)
        $nonAdminAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($curIdentity, [System.Security.AccessControl.FileSystemRights]::FullControl, ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit), [System.Security.AccessControl.PropagationFlags]::None, [System.Security.AccessControl.AccessControlType]::Allow)))
        [System.IO.Directory]::SetAccessControl($protUserDir, $nonAdminAcl)
        $protUserProv = Join-Path $protUserDir "Elevated-AimProvisioner.ps1"
        $rNonAdm = Invoke-InProcessPowerShell -CaptureConsoleStreams -ScriptText "& '$($protUserProv.Replace("'", "''"))' -Action InspectAimCab -CabPath 'C:\missing.cab' -AsJson"
        Assert-Equal $rNonAdm.ExitCode 1 "Protected non-admin directory must fail self-check"
        Assert-True ($rNonAdm.Output -match 'not owned by Administrators or SYSTEM|disallowed write access') "Expected non-admin owner/ACE error: $($rNonAdm.Output)"

        # Dot-source refusal without -TestOnlyTrustSource
        $rDotNoFlag = Invoke-InProcessPowerShell -CaptureConsoleStreams -ScriptText ". '$($negProv.Replace("'", "''"))'"
        Assert-Equal $rDotNoFlag.ExitCode 1 "Dot-source without -TestOnlyTrustSource must fail self-check"
        Assert-True ($rDotNoFlag.Output -match 'AreAccessRulesProtected=true') "Dot-source without -TestOnlyTrustSource must enforce ACL self-check: $($rDotNoFlag.Output)"

        # %ProgramFiles% refusal under -TestOnlyTrustSource (SelfUpdate, InstallSelf, Prelude RootDir, Remove-InstalledProvisionerDir)
        $pfSub = Join-Path $env:ProgramFiles "CachedRamBuild"
        $rPfSelfUp = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "SelfUpdate", "-MaxProtocol", "1", "-InstallDir", $pfSub)
        Assert-Equal $rPfSelfUp.ExitCode 1 "SelfUpdate targeting %ProgramFiles% under -TestOnlyTrustSource must fail"
        Assert-True ($rPfSelfUp.Output -match 'Refusing Program Files -InstallDir') "Unexpected ProgramFiles SelfUpdate msg: $($rPfSelfUp.Output)"

        $rPfInstSelf = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "InstallSelf", "-InstallDir", $pfSub)
        Assert-Equal $rPfInstSelf.ExitCode 1 "InstallSelf targeting %ProgramFiles% under -TestOnlyTrustSource must fail"
        Assert-True ($rPfInstSelf.Output -match 'Refusing Program Files -InstallDir') "Unexpected ProgramFiles InstallSelf msg: $($rPfInstSelf.Output)"

        $rPfRoot = Invoke-ProvisionerDotSourcedChild @"
`$threw = `$false
try {
    Invoke-ProvisionerSelfCheckPrelude -RootDir '$($pfSub.Replace("'", "''"))' -ActionName 'Mount' -IsDotSourced:`$false -IsTestOnly:`$true -TargetInstallDir '' -LocalSrcPath ''
} catch { `$threw = `$_.Exception.Message -match 'Refusing Program Files provisioner root' }
if (-not `$threw) { throw 'Expected ProgramFiles root refusal' }
`$threwRem = `$false
try {
    Remove-InstalledProvisionerDir -InstallDir '$($pfSub.Replace("'", "''"))' -TestOnlyTrustSource
} catch { `$threwRem = `$_.Exception.Message -match 'Refusing Remove-InstalledProvisionerDir on Program Files' }
if (-not `$threwRem) { throw 'Expected Remove-InstalledProvisionerDir ProgramFiles refusal' }
Write-Output 'PF_REFUSAL_OK'
"@
        Assert-Equal $rPfRoot.ExitCode 0 "ProgramFiles refusal child failed: $($rPfRoot.Output)"
        Assert-True ($rPfRoot.Output -match 'PF_REFUSAL_OK') "Expected PF_REFUSAL_OK"

        # Modified lib/*.ps1 SHA-256 mismatch caught by provisioner.json check
        $modDir = Join-Path $testRoot "neg_mod_lib"
        New-SyntheticProvisionerDir -DestinationDir $modDir -WriteProvisionerJson
        $modLib = Join-Path $modDir "lib\AimReadOnlyCommon.ps1"
        [System.IO.File]::AppendAllText($modLib, "`n# tampered`n")
        $rMod = Invoke-TestProvisionerCliInProcess -TargetPath (Join-Path $modDir "Elevated-AimProvisioner.ps1") -CliArgs @("-Action", "InspectAimCab", "-CabPath", "C:\missing.cab", "-AsJson")
        Assert-Equal $rMod.ExitCode 1 "Modified lib/*.ps1 must fail provisioner.json integrity check"
        Assert-True ($rMod.Output -match "Integrity check failed for 'lib/AimReadOnlyCommon\.ps1'") "Unexpected modified lib msg: $($rMod.Output)"

        # Tampered provisioner.json (missing entry / count mismatch)
        $tamperDir = Join-Path $testRoot "neg_tamper_pj"
        New-SyntheticProvisionerDir -DestinationDir $tamperDir -WriteProvisionerJson
        [System.IO.File]::WriteAllText((Join-Path $tamperDir "provisioner.json"), '{"protocol":1,"version":"3.0.0","releaseTag":"v3.0.0","catalogVersion":1,"files":{"Elevated-AimProvisioner.ps1":"AAAA"}}')
        $rTamper = Invoke-TestProvisionerCliInProcess -TargetPath (Join-Path $tamperDir "Elevated-AimProvisioner.ps1") -CliArgs @("-Action", "InspectAimCab", "-CabPath", "C:\missing.cab", "-AsJson")
        Assert-Equal $rTamper.ExitCode 1 "Tampered provisioner.json must fail self-check"
        Assert-True ($rTamper.Output -match 'provisioner\.json files count mismatch') "Unexpected tampered provisioner.json msg: $($rTamper.Output)"

        # Unexpected extra .ps1 / .json file rejected
        $extraDir = Join-Path $testRoot "neg_extra_file"
        New-SyntheticProvisionerDir -DestinationDir $extraDir -WriteProvisionerJson
        [System.IO.File]::WriteAllText((Join-Path $extraDir "lib\rogue.ps1"), "# evil")
        $rExtra = Invoke-TestProvisionerCliInProcess -TargetPath (Join-Path $extraDir "Elevated-AimProvisioner.ps1") -CliArgs @("-Action", "InspectAimCab", "-CabPath", "C:\missing.cab", "-AsJson")
        Assert-Equal $rExtra.ExitCode 1 "Unexpected extra .ps1 file must fail self-check"
        Assert-True ($rExtra.Output -match "Unexpected script/JSON file.*lib/rogue\.ps1") "Unexpected extra file msg: $($rExtra.Output)"
        Remove-Item -LiteralPath (Join-Path $extraDir "lib\rogue.ps1") -Force

        [System.IO.File]::WriteAllText((Join-Path $extraDir "rogue.json"), "{}")
        $rExtraJson = Invoke-TestProvisionerCliInProcess -TargetPath (Join-Path $extraDir "Elevated-AimProvisioner.ps1") -CliArgs @("-Action", "InspectAimCab", "-CabPath", "C:\missing.cab", "-AsJson")
        Assert-Equal $rExtraJson.ExitCode 1 "Unexpected extra .json file must fail self-check"
        Assert-True ($rExtraJson.Output -match "Unexpected script/JSON file.*rogue\.json") "Unexpected extra json msg: $($rExtraJson.Output)"

        # Non-:Zone.Identifier ADS detected via Get-Item -Stream * (and prove File.Exists(:Zone.Identifier) is false while Get-Item -Stream * detects it)
        $adsDir = Join-Path $testRoot "neg_ads"
        New-SyntheticProvisionerDir -DestinationDir $adsDir -WriteProvisionerJson
        $adsTarget = Join-Path $adsDir "lib\AimTrust.ps1"
        Set-Content -LiteralPath $adsTarget -Stream "Zone.Identifier" -Value "[ZoneTransfer]`r`nZoneId=3"
        Assert-Equal ([System.IO.File]::Exists($adsTarget + ':Zone.Identifier')) $false "mscorlib File.Exists(:Zone.Identifier) returns False (proving why Get-Item -Stream * is required)"
        Assert-True ((@(Get-Item -LiteralPath $adsTarget -Stream * | Where-Object { $_.Stream -eq 'Zone.Identifier' })).Count -eq 1) "Get-Item -Stream * must detect Zone.Identifier"
        Remove-Item -LiteralPath $adsTarget -Stream "Zone.Identifier" -Force

        Set-Content -LiteralPath $adsTarget -Stream "evilstream" -Value "payload"
        $rAds = Invoke-TestProvisionerCliInProcess -TargetPath (Join-Path $adsDir "Elevated-AimProvisioner.ps1") -CliArgs @("-Action", "InspectAimCab", "-CabPath", "C:\missing.cab", "-AsJson")
        Assert-Equal $rAds.ExitCode 1 "Non-Zone.Identifier ADS must fail self-check even under -TestOnlyTrustSource"
        Assert-True ($rAds.Output -match "Unexpected alternate data stream 'evilstream'") "Unexpected ADS msg: $($rAds.Output)"

        # Reparse point (junction for lib\ and ancestor junction) rejected
        $repDir = Join-Path $testRoot "neg_reparse"
        New-SyntheticProvisionerDir -DestinationDir $repDir -WriteProvisionerJson
        $repRealLib = Join-Path $testRoot "neg_reparse_real_lib"
        Move-Item -LiteralPath (Join-Path $repDir "lib") -Destination $repRealLib
        $null = & cmd /c mklink /J "`"$(Join-Path $repDir 'lib')`"" "`"$repRealLib`""
        Assert-Equal $LASTEXITCODE 0 "mklink /J failed"
        try {
            $rRepLib = Invoke-TestProvisionerCliInProcess -TargetPath (Join-Path $repDir "Elevated-AimProvisioner.ps1") -CliArgs @("-Action", "InspectAimCab", "-CabPath", "C:\missing.cab", "-AsJson")
            Assert-Equal $rRepLib.ExitCode 1 "Junction lib\ must fail self-check"
            Assert-True ($rRepLib.Output -match 'ReparsePoint detected') "Expected ReparsePoint detected: $($rRepLib.Output)"
        }
        finally {
            [System.IO.Directory]::Delete((Join-Path $repDir "lib"), $false)
        }
    }

    Assert-Test "2. PowerShell -File string argument binding & invalid arg rejection" {
        $r1 = Invoke-TestProvisionerCliInProcess @("-Action", "Install", "-DriveLetter", "C", "-UserSid", "S-1-5-21-1-2-3")
        Assert-Equal $r1.ExitCode 1 "Drive C must exit 1"
        Assert-True ($r1.Output -match 'system drive C: is strictly forbidden') "Unexpected C: error: $($r1.Output)"

        $r2 = Invoke-ProvisionerCli @("-Action", "Install", "-DriveLetter", "R", "-Label", 'bad"inject&calc', "-UserSid", "S-1-5-21-1-2-3")
        Assert-Equal $r2.ExitCode 1 "Injection label must exit 1"
        Assert-True ($r2.Output -match 'Invalid -Label') "Unexpected label error: $($r2.Output)"

        $r3 = Invoke-TestProvisionerCliInProcess @("-DriveLetter", "R", "-Dynamic", "1")
        Assert-Equal $r3.ExitCode 1 "Missing -Action must exit 1"
        Assert-True ($r3.Output -match 'Missing required parameter -Action') "Unexpected missing Action output: $($r3.Output)"

        $r4 = Invoke-TestProvisionerCliInProcess @("-Action", "Install", "-DriveLetter", "R", "-Dynamic", "2")
        Assert-True ($r4.ExitCode -ne 0) "Invalid -Dynamic 2 must fail"
    }

    Assert-Test "3. Strict input, security, NTFS reparse path chain, ZipSlip & SHA-256 validation" {
        Assert-Equal (Assert-ValidDriveLetter -Letter "r") "R" "Normalize drive letter"
        foreach ($badLtr in @("", "C", "c", "1", "AB")) {
            Assert-Throws { Assert-ValidDriveLetter -Letter $badLtr } "" "Drive '$badLtr' must throw"
        }

        Assert-Equal (Assert-ValidVolumeLabel -VolumeLabel "RAMBUILD") "RAMBUILD" "Valid label"
        Assert-Equal (Assert-ValidVolumeLabel -VolumeLabel "My RAM_1-2") "My RAM_1-2" "Valid label with space/underscore/dash"
        foreach ($badLbl in @("", "   ", 'RAM"calc', 'RAM\x', 'RAM%PATH%', ("A" * 33))) {
            Assert-Throws { Assert-ValidVolumeLabel -VolumeLabel $badLbl } "" "Label '$badLbl' must throw"
        }

        Assert-Equal (Assert-ValidUserSid -Sid "S-1-5-21-12345-67890-1001") "S-1-5-21-12345-67890-1001" "Valid user SID"
        Assert-Equal (Assert-ValidUserSid -Sid "S-1-12-1-123456789-987654321-111111111-222222222") "S-1-12-1-123456789-987654321-111111111-222222222" "Valid Entra ID user SID"
        foreach ($badSid in @("", "   ", "S-1-5-18", "bad", "S-1-5-21-abc", "S-1-12-1-abc", "S-1-12-2-123")) {
            Assert-Throws { Assert-ValidUserSid -Sid $badSid } "" "SID '$badSid' must throw"
        }
        $rEmptySid = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Install", "-DriveLetter", "W")
        Assert-Equal $rEmptySid.ExitCode 1 "Empty -UserSid CLI must exit 1"
        Assert-True ($rEmptySid.Output -match 'Invalid -UserSid') "Empty -UserSid CLI must report Invalid -UserSid: $($rEmptySid.Output)"

        $regularZip = Join-Path $testRoot "valid.zip"
        $regularCab = Join-Path $testRoot "valid.cab"
        [System.IO.File]::WriteAllText($regularZip, "dummy-zip")
        [System.IO.File]::WriteAllText($regularCab, "dummy-cab")
        Assert-Equal (Assert-SafeLocalPathChain -Path $regularZip -AllowedExtensions @('.zip', '.cab')) $regularZip "Regular zip accepted"
        Assert-Equal (Assert-SafeLocalPathChain -Path $regularCab -AllowedExtensions @('.zip', '.cab')) $regularCab "Regular cab accepted"

        foreach ($badPath in @("\\server\share\a.zip", "https://example.com/a.zip", "foo.zip", "C:\dir\..\foo.zip", (Join-Path $testRoot "bad.exe"))) {
            Assert-Throws { Assert-SafeLocalPathChain -Path $badPath -AllowedExtensions @('.zip', '.cab') } "" "Unsafe path '$badPath' must throw"
        }

        # ReparsePoint junction in path chain
        $realTarget = Join-Path $testRoot "real_pkg_dir"
        $junctionLink = Join-Path $testRoot "junction_pkg_dir"
        [System.IO.Directory]::CreateDirectory($realTarget) | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $realTarget "a.zip"), "zip")
        $cmdOut = & cmd /c mklink /J "`"$junctionLink`"" "`"$realTarget`"" 2>&1
        if ($LASTEXITCODE -ne 0) { throw "mklink /J failed: $cmdOut" }
        try {
            Assert-Throws { Assert-SafeLocalPathChain -Path (Join-Path $junctionLink "a.zip") -AllowedExtensions @('.zip', '.cab') } "ReparsePoint detected" "Junction segment must throw ReparsePoint detected"
        }
        finally {
            [System.IO.Directory]::Delete($junctionLink, $false)
        }

        # ZipSlip validation
        Assert-True (([string](Test-ZipEntrySafePath -EntryFullName "files.cab" -DestinationRoot $testRoot)) -ne "") "files.cab should pass"
        Assert-True (([string](Test-ZipEntrySafePath -EntryFullName "sub/files.cab" -DestinationRoot $testRoot)) -ne "") "sub/files.cab should pass"
        foreach ($evil in @("../evil", "..\evil", "/abs", "C:\abs", "a`0b", "")) {
            Assert-Throws { Test-ZipEntrySafePath -EntryFullName $evil -DestinationRoot $testRoot } "" "ZipSlip '$evil' must throw"
        }

        # Static commit headroom
        Assert-Throws { Assert-StaticCommitHeadroom -SizeGB 8 -Dynamic 0 -FreeVirtualMemoryKB (4L * 1048576L) } "" "Static commit headroom exceeded must throw"
        Assert-StaticCommitHeadroom -SizeGB 8 -Dynamic 1 -FreeVirtualMemoryKB (1L * 1048576L)

        # SHA-256 mismatch rejection (non-elevated scope overrides Assert-AdminOnlyStagingBase to $testStageBase)
        try {
            Set-Item -Path "Function:\Assert-AdminOnlyStagingBase" -Value ([scriptblock]::Create("return '$testStageBase'"))
            Assert-Throws { Install-AimToolkitFromPackage -InstallerPath $regularZip -ExpectedSha256 ("0" * 64) } "SHA-256 mismatch" "SHA-256 mismatch must throw"
        }
        finally {
            Set-Item -Path "Function:\Assert-AdminOnlyStagingBase" -Value $origAssertAdminOnlyStagingBase
        }
    }

    Assert-Test "4. Complete <Letter>_* registry schema (24 entries) & scoped cleanup names" {
        $spec = New-AimDriveRegistrySpec -DriveLetter 'r' -SizeGB 8 -Dynamic 1 -BlockSizeExp 17 -Label 'TEST_RAM'
        Assert-Equal $spec.DriveLetter 'R' "Spec DriveLetter"
        Assert-Equal $spec.Entries.Count 24 "Expected 24 R_* entries"

        $entryMap = @{}
        foreach ($e in $spec.Entries) {
            Assert-True ($e.Name.StartsWith('R_')) "Entry '$($e.Name)' must start with R_"
            $entryMap[$e.Name] = $e.Value
        }
        $expectedValues = @{
            'R_DriveSize'      = 8
            'R_Unit'           = 2
            'R_Dynamic'        = 1
            'R_FileSystem'     = 0
            'R_TempFolder'     = 0
            'R_Cluster'        = 0
            'R_Label'          = 'TEST_RAM'
            'R_QuickFormat'    = 1
            'R_Awealloc'       = 0
            'R_Removable'      = 0
            'R_SectorSize'     = 512
            'R_DynMethod'      = 0
            'R_CleanRatio'     = 10
            'R_CleanTimer'     = 10
            'R_MaxActivity'    = 10
            'R_BlockSize'      = 17
            'R_RDMountPoint'   = ''
            'R_RunObject'      = ''
            'R_ImageFile'      = ''
            'R_SyncFlags'      = 0
            'R_WantedDrive'    = 82
            'R_RDMountCurrent' = 1
            'R_WinBoot'        = 1
            'R_RDUseMP'        = 0
        }
        foreach ($k in $expectedValues.Keys) {
            Assert-True ($entryMap.ContainsKey($k)) "Missing entry $k"
            Assert-Equal $entryMap[$k] $expectedValues[$k] "Mismatch for $k"
        }
        $hasShellHw = @($spec.GlobalEntries | Where-Object { $_.Name -eq 'RunShellHWDetection' -and $_.Value -eq 1 })
        Assert-Equal $hasShellHw.Count 1 "GlobalEntries must include RunShellHWDetection=1"

        $existingNames = @('R_DriveSize', 'R_WantedDrive', 'S_DriveSize', 'S_WantedDrive', 'WantedDrive', 'DriveSize', 'RunShellHWDetection')
        $cleanR = @(Get-AimCleanupValueNames -DriveLetter 'R' -ExistingValueNames $existingNames -UnprefixedWantedDrive 82)
        Assert-True ($cleanR -contains 'R_DriveSize') "R cleanup includes R_DriveSize"
        Assert-True ($cleanR -contains 'WantedDrive') "R cleanup includes unprefixed WantedDrive when WantedDrive=82"
        Assert-True ($cleanR -contains 'DriveSize') "R cleanup includes unprefixed DriveSize when WantedDrive=82"
        Assert-True ($cleanR -notcontains 'S_DriveSize') "R cleanup must preserve S_DriveSize"
        Assert-True ($cleanR -notcontains 'RunShellHWDetection') "R cleanup must preserve RunShellHWDetection"

        $cleanS = @(Get-AimCleanupValueNames -DriveLetter 'S' -ExistingValueNames $existingNames -UnprefixedWantedDrive 82)
        Assert-True ($cleanS -contains 'S_DriveSize') "S cleanup includes S_DriveSize"
        Assert-True ($cleanS -notcontains 'R_DriveSize') "S cleanup must preserve R_DriveSize"
        Assert-True ($cleanS -notcontains 'WantedDrive') "S cleanup must preserve unprefixed WantedDrive=82"
        Assert-True ($cleanS -notcontains 'DriveSize') "S cleanup must preserve unprefixed DriveSize"
    }

    Assert-Test "5. Multi-disk guard (Get-OtherAimDisks), Test-CommandLineMatchesDrive & Test-AimRebootRequired" {
        $zeroDisks = @(Get-OtherAimDisks -ExcludeDriveLetter 'R' -RegistrySnapshot @{ R_WantedDrive = 82; WantedDrive = 82 } -AimListOutput "Mounted at R:\" -CimVirtualDisks @() -RamDynCommandLines @())
        Assert-Equal $zeroDisks.Count 0 "Exclude R with only R entries must yield 0 findings"

        $otherReg = @(Get-OtherAimDisks -ExcludeDriveLetter 'R' -RegistrySnapshot @{ R_WantedDrive = 82; S_WantedDrive = 83 } -AimListOutput "Mounted at R:\" -CimVirtualDisks @() -RamDynCommandLines @())
        Assert-True ((@($otherReg | Where-Object { $_.DriveLetter -eq 'S' })).Count -ge 1) "Expected S finding from S_WantedDrive"

        $otherAim = @(Get-OtherAimDisks -ExcludeDriveLetter 'R' -RegistrySnapshot @{} -AimListOutput "Mounted at S:\" -CimVirtualDisks @() -RamDynCommandLines @())
        Assert-True ((@($otherAim | Where-Object { $_.DriveLetter -eq 'S' })).Count -ge 1) "Expected S finding from aim_ll output"

        $otherCim = @(Get-OtherAimDisks -ExcludeDriveLetter 'R' -RegistrySnapshot @{} -AimListOutput "" -CimVirtualDisks @([pscustomobject]@{ DeviceID = '\\.\PHYSICALDRIVE2'; PNPDeviceID = 'VEN_ARSENAL&PROD_VIRTUAL'; DriveLetters = @('S') }) -RamDynCommandLines @())
        Assert-True ((@($otherCim | Where-Object { $_.DriveLetter -eq 'S' })).Count -ge 1) "Expected S finding from CIM"

        $otherProc = @(Get-OtherAimDisks -ExcludeDriveLetter 'R' -RegistrySnapshot @{} -AimListOutput "" -CimVirtualDisks @() -RamDynCommandLines @('"C:\Program Files\AIM Toolkit\RamDyn.exe" S:'))
        Assert-Equal $otherProc.Count 1 "Expected exact 1 finding (S, not C)"
        Assert-Equal $otherProc[0].DriveLetter 'S' "Expected S from RamDyn.exe command line"

        $backingSelf = @(Get-OtherAimDisks -ExcludeDriveLetter 'R' -RegistrySnapshot @{} -AimListOutput "" -CimVirtualDisks @() -RamDynCommandLines @('"D:\Program Files\AIM\RamDyn.exe" "C:\Temp\backing.img" R:'))
        Assert-Equal $backingSelf.Count 0 "Backing image path before R: must not yield false finding"

        $backingOther = @(Get-OtherAimDisks -ExcludeDriveLetter 'R' -RegistrySnapshot @{} -AimListOutput "" -CimVirtualDisks @() -RamDynCommandLines @('"D:\Program Files\AIM\RamDyn.exe" "C:\Temp\backing.img" S:'))
        Assert-Equal $backingOther.Count 1 "Backing image path before S: must report S finding"
        Assert-Equal $backingOther[0].DriveLetter 'S' "Expected S finding when backing image path precedes S:"

        Assert-True (Test-CommandLineMatchesDrive -CommandLine '"D:\Tools\RamDyn.exe" R:' -DriveLetter 'R') "Matches R:"

        $twoStepAimDir = Join-Path $testRoot "fake_aim_twostep"
        [System.IO.Directory]::CreateDirectory($twoStepAimDir) | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $twoStepAimDir 'aim_ll.exe'), 'MZ-fake')
        $twoStepChild = Invoke-ProvisionerDotSourcedChild @"
`$script:DefaultAimInstallDir = '$twoStepAimDir'
function Invoke-NativeProcess {
    param([string]`$FilePath, [string[]]`$Arguments, [string]`$WorkingDirectory='', [int]`$TimeoutMs=0)
    `$argStr = (`$Arguments -join ' ')
    if (`$argStr -eq '-l') {
        return [pscustomobject]@{ ExitCode = 0; StdOut = "Device number 000000`r`nDevice number 000001`r`n2 devices found.`r`n"; StdErr = '' }
    }
    if (`$argStr -eq '-l -u 000000') {
        return [pscustomobject]@{ ExitCode = 0; StdOut = "Device is \\.\PhysicalDrive1`r`n  Mounted at R:\`r`n"; StdErr = '' }
    }
    if (`$argStr -eq '-l -u 000001') {
        return [pscustomobject]@{ ExitCode = 0; StdOut = "No volumes attached. Disk could be offline or not partitioned.`r`n"; StdErr = '' }
    }
    return [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = "unexpected args: `$argStr" }
}
function Get-CimAimDisks {
    param([string]`$ExcludeDriveUpper='')
    return @([pscustomobject]@{ Source = 'CimDiskDrive'; DriveLetter = 'R'; Detail = 'Arsenal virtual disk \\.\PHYSICALDRIVE1 at R:' })
}
function Get-RamDynProcessDisks { param([string]`$ExcludeDriveUpper='') return @() }
function Get-AimRegistryDisks { param([string]`$ExcludeDriveUpper='', [hashtable]`$RegistrySnapshot=`$null) return @() }

`$fullOut = Get-AimLlFullListOutput -AimLlPath (Join-Path `$script:DefaultAimInstallDir 'aim_ll.exe')
`$dev0Matches = [regex]::Matches(`$fullOut, '(?im)^\s*Device\s+number\s+000000\b')
if (`$dev0Matches.Count -ne 1) { throw "Expected Device number 000000 exactly once, got `$(`$dev0Matches.Count): `$fullOut" }
`$listFindings = @(Get-AimListDisks -ExcludeDriveUpper '' -AimListOutput `$fullOut)
if ((@(`$listFindings | Where-Object { `$_.Source -eq 'AimLlMounted' -and `$_.DriveLetter -eq 'R' })).Count -ne 1) {
    throw 'Expected AimLlMounted finding for R'
}
`$otherListFindings = @(Get-AimListDisks -ExcludeDriveUpper 'R' -AimListOutput `$fullOut)
if ((@(`$otherListFindings | Where-Object { `$_.Source -eq 'AimLlDevice' })).Count -ne 1) {
    throw 'Expected AimLlDevice finding for drive-letterless unit 000001 when excluding R'
}
if (-not (Test-ActiveAimVolume -DriveLetter 'R')) {
    throw 'Test-ActiveAimVolume must return true for R when aim_ll -l -u and CIM both report R'
}
function Get-Service { param([string]`$Name='', [string]`$ErrorAction='') return [pscustomobject]@{ Status = 'Running' } }
if (Test-AimRebootRequired -MountSucceeded:`$false -PendingFileRenameOperations @() -PhdskmntPnpErrorCodes @()) {
    throw 'Test-AimRebootRequired must return false when mocked phdskmnt service is Running'
}
Write-Output 'TWO_STEP_AIMLL_OK'
"@
        Assert-Equal $twoStepChild.ExitCode 0 "Two-step aim_ll enumeration child failed: $($twoStepChild.Output)"
        Assert-True ($twoStepChild.Output -match 'TWO_STEP_AIMLL_OK') "Expected TWO_STEP_AIMLL_OK"
        Assert-True (-not (Test-CommandLineMatchesDrive -CommandLine '"D:\Tools\RamDyn.exe" R:' -DriveLetter 'D')) "Must NOT match executable D:"
        Assert-True (-not (Test-CommandLineMatchesDrive -CommandLine '"D:\Tools\RamDyn.exe" R:' -DriveLetter 'S')) "Must NOT match S:"
        Assert-True (Test-CommandLineMatchesDrive -CommandLine 'R:' -DriveLetter 'R') "Bare drive arg preserved"

        Assert-True (Test-AimRebootRequired -MountSucceeded:$true -PendingFileRenameOperations @('\??\C:\Windows\System32\drivers\phdskmnt.sys')) "phdskmnt rename triggers reboot"
        Assert-True (Test-AimRebootRequired -MountSucceeded:$true -PendingFileRenameOperations @('\??\C:\Program Files\AIM Toolkit\aim_ll.exe')) "AIM Toolkit rename triggers reboot"
        Assert-True (-not (Test-AimRebootRequired -MountSucceeded:$true -PendingFileRenameOperations @('\??\C:\Users\adam\AppData\Local\Temp\foo.dll'))) "Unrelated temp rename must not trigger reboot"
        Assert-True (Test-AimRebootRequired -MountSucceeded:$false -PendingFileRenameOperations @() -PhdskmntStatus 'Stopped' -PhdskmntPnpErrorCodes @()) "Stopped phdskmnt on failed mount triggers reboot"
        Assert-True (Test-AimRebootRequired -MountSucceeded:$false -PendingFileRenameOperations @() -PhdskmntStatus 'Running' -PhdskmntPnpErrorCodes @(14)) "PnP error 14 on failed mount triggers reboot"
    }

    Assert-Test "6. M5 reconciled provisioner guards (-UpdateOnly, Rebuild pre-dismount, UninstallAll)" {
        $substDrive = $script:substDrive
        Reset-TestSubstBackingDir -BackingPath $script:substBacking
        try {
            $dummyZip = Join-Path $testRoot "dummy_aim.zip"
            [System.IO.File]::WriteAllText($dummyZip, "not-a-real-aim-zip")

            Invoke-WithProvisionerMutexTestLock {
            # 6a. -UpdateOnly parameter validation & optional -DriveLetter
            $rNonInstall = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Mount", "-DriveLetter", $substDrive, "-UpdateOnly")
            Assert-Equal $rNonInstall.ExitCode 1 "-UpdateOnly with -Action Mount must fail"
            Assert-True ($rNonInstall.Output -match '-UpdateOnly can only be used with -Action Install') "Unexpected -UpdateOnly non-Install msg: $($rNonInstall.Output)"

            $rNoInstaller = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Install", "-DriveLetter", $substDrive, "-UpdateOnly")
            Assert-Equal $rNoInstaller.ExitCode 1 "-UpdateOnly without -InstallerPath must fail"
            Assert-True ($rNoInstaller.Output -match '-InstallerPath and -ExpectedSha256 are required when -UpdateOnly') "Unexpected -UpdateOnly missing installer msg: $($rNoInstaller.Output)"

            $rUpdateNoDrive = Invoke-ProvisionerDotSourcedChild @"
function Assert-AdminOnlyStagingBase { return '$testStageBase' }
`$Action = 'Install'
`$DriveLetter = ''
`$UpdateOnly = `$true
`$InstallerPath = '$dummyZip'
`$ExpectedSha256 = '$('0' * 64)'
try {
    Invoke-ProvisionerMain -BoundParams @{ UpdateOnly = `$true } | Out-Null
    throw 'Expected SHA-256 mismatch'
} catch {
    if (`$_.Exception.Message -notmatch 'SHA-256 mismatch') { throw "Unexpected error: `$(`$_.Exception.Message)" }
}
Write-Output 'UPDATE_NO_DRIVE_OK'
"@
            Assert-Equal $rUpdateNoDrive.ExitCode 0 "UpdateOnly without -DriveLetter failed: $($rUpdateNoDrive.Output)"
            Assert-True ($rUpdateNoDrive.Output -match 'UPDATE_NO_DRIVE_OK') "Expected UPDATE_NO_DRIVE_OK"

            # 6b. Fresh Install fails on occupied subst drive, whereas Install -UpdateOnly bypasses occupied-drive check
            $rFreshOcc = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Install", "-DriveLetter", $substDrive, "-UserSid", "S-1-5-21-1-2-3", "-InstallerPath", $dummyZip, "-ExpectedSha256", ("0" * 64))
            Assert-Equal $rFreshOcc.ExitCode 1 "Fresh Install on occupied drive must fail"
            Assert-True ($rFreshOcc.Output -match 'already occupied') "Fresh Install must report already occupied: $($rFreshOcc.Output)"

            $rUpdateOcc = Invoke-ProvisionerDotSourcedChild @"
function Assert-AdminOnlyStagingBase { return '$testStageBase' }
`$Action = 'Install'
`$DriveLetter = '$substDrive'
`$UpdateOnly = `$true
`$InstallerPath = '$dummyZip'
`$ExpectedSha256 = '$('0' * 64)'
try {
    Invoke-ProvisionerMain -BoundParams @{ UpdateOnly = `$true } | Out-Null
    throw 'Expected SHA-256 mismatch'
} catch {
    if (`$_.Exception.Message -notmatch 'SHA-256 mismatch') { throw "Unexpected error: `$(`$_.Exception.Message)" }
}
Write-Output 'UPDATE_OCC_OK'
"@
            Assert-Equal $rUpdateOcc.ExitCode 0 "Install -UpdateOnly on occupied drive failed: $($rUpdateOcc.Output)"
            Assert-True ($rUpdateOcc.Output -match 'UPDATE_OCC_OK') "Expected UPDATE_OCC_OK"

            # 6c. Rebuild validates inputs and package BEFORE calling Invoke-DismountAimVolume
            $rRebuildCli = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Rebuild", "-DriveLetter", $substDrive, "-OldDriveLetter", $substDrive, "-UserSid", "S-1-5-21-1-2-3", "-InstallerPath", $dummyZip, "-ExpectedSha256", ("0" * 64))
            Assert-Equal $rRebuildCli.ExitCode 1 "Rebuild non-elevated CLI must exit 1"
            Assert-True ($rRebuildCli.Output -notmatch 'STATUS=UNMOUNTED') "Rebuild must abort BEFORE dismounting old drive"

            $rbRes = Invoke-ProvisionerDotSourcedChild @"
function Assert-AdminOnlyStagingBase { return '$testStageBase' }
function Invoke-DismountAimVolume { param([string]`$DriveLetter, [switch]`$Force) throw 'DISMOUNT_SHOULD_NOT_BE_CALLED' }
`$Action = 'Rebuild'
`$DriveLetter = 'W'
`$OldDriveLetter = 'W'
`$Label = 'RAMBUILD'
`$SizeGB = 4
`$Dynamic = 1
`$BlockSizeExp = 17
`$UserSid = 'S-1-5-21-1-2-3'
`$InstallerPath = '$dummyZip'
`$ExpectedSha256 = '$('0' * 64)'
try {
    Invoke-ProvisionerMain -BoundParams @{} | Out-Null
    throw 'Expected failure'
}
catch {
    if (`$_.Exception.Message -match 'DISMOUNT_SHOULD_NOT_BE_CALLED') { throw 'Invoke-DismountAimVolume was called before validation!' }
    if (`$_.Exception.Message -notmatch 'SHA-256 mismatch') { throw "Unexpected error: `$(`$_.Exception.Message)" }
}
Write-Output 'REBUILD_ORDER_OK'
"@
            Assert-Equal $rbRes.ExitCode 0 "Rebuild order child failed: $($rbRes.Output)"
            Assert-True ($rbRes.Output -match 'REBUILD_ORDER_OK') "Expected REBUILD_ORDER_OK"

            # 6d. UninstallAll validates mismatched -DriveLetter/-OldDriveLetter and cleans up AIMtkRD on -UninstallDriver:$false with 0 disks
            $rUninstMismatch = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "UninstallAll", "-DriveLetter", "W", "-OldDriveLetter", "Z")
            Assert-Equal $rUninstMismatch.ExitCode 1 "UninstallAll mismatch must fail"
            Assert-True ($rUninstMismatch.Output -match 'Ambiguous UninstallAll target') "Expected Ambiguous UninstallAll target: $($rUninstMismatch.Output)"

            $unRes = Invoke-ProvisionerDotSourcedChild @"
`$script:cleanedUp = `$false
function Invoke-DismountAimVolume { param([string]`$DriveLetter, [switch]`$Force) }
function Get-OtherAimDisks { param([string]`$ExcludeDriveLetter) return @() }
function Invoke-CleanupEmptyAimServices { param([string]`$ScExe) `$script:cleanedUp = `$true }
`$Action = 'UninstallAll'
`$DriveLetter = 'W'
`$OldDriveLetter = ''
`$UninstallDriver = `$false
`$rc = Invoke-ProvisionerMain -BoundParams @{ UninstallDriver = `$false }
if (`$rc -ne 0 -or (-not `$script:cleanedUp)) { throw 'UninstallAll -UninstallDriver:false did not call Invoke-CleanupEmptyAimServices' }

function Assert-InstalledAimTrusted { param([switch]`$RefreshTrustedAimHashes, [string]`$ExpectedInstalledDigest = '') }
function Get-OtherAimDisks { param([string]`$ExcludeDriveLetter) return @([pscustomobject]@{ Source = 'RegistryPrefixed'; DriveLetter = 'S'; Detail = 'S_WantedDrive=83' }) }
`$UninstallDriver = `$true
`$refused = `$false
try {
    Invoke-ProvisionerMain -BoundParams @{ UninstallDriver = `$true } | Out-Null
}
catch {
    `$refused = `$_.Exception.Message -match 'Refusing driver uninstall'
}
if (-not `$refused) { throw 'UninstallAll did not refuse when Get-OtherAimDisks non-empty' }
Write-Output 'UNINSTALL_GUARD_OK'
"@
            Assert-Equal $unRes.ExitCode 0 "UninstallAll guard child failed: $($unRes.Output)"
            Assert-True ($unRes.Output -match 'UNINSTALL_GUARD_OK') "Expected UNINSTALL_GUARD_OK"
            }
        }
        finally {
            Reset-TestSubstBackingDir -BackingPath $script:substBacking
        }
    }

    Assert-Test "7. Trusted catalog 20260420 default contract, v1.3.0 parameter validation matrix & removal of legacy symbols" {
        $defRel = Get-DefaultTrustedAimRelease
        Assert-Equal $defRel.version '20260420' "Default catalog release must be 20260420"
        Assert-Equal $defRel.archiveSha256 '83B88E533DD10917EE38E6B2DE3181C7DABB830C9AFC76CEA366DDC662BBC400' "Default archiveSha256 mismatch"
        foreach ($oldVar in @('PinnedAimVersion', 'PinnedAimInstallerSha256', 'PinnedAimInstalledFiles', 'PinnedAimManifestSha256', 'PinnedAimBinaryHashes')) {
            Assert-True (-not (Test-Path "Variable:\$oldVar")) "Legacy variable '$oldVar' must be removed"
        }
        foreach ($oldFn in @('Assert-PinnedAimBinary', 'Assert-AimToolkitInstalled', 'Test-SnapshotMatchesPinnedAim')) {
            Assert-True (-not (Test-Path "Function:\$oldFn")) "Legacy function '$oldFn' must be removed"
        }

        $src = [System.IO.File]::ReadAllText($provPath)
        Assert-True ($src -notmatch 'AllowUnpinnedAimVersion') "v1.2.0 -AllowUnpinnedAimVersion parameter must be removed"

        $dummyPkg = Join-Path $testRoot "param_matrix_dummy.zip"
        [System.IO.File]::WriteAllText($dummyPkg, "dummy-pkg")
        $dummySha = (Get-FileSha256Hex -FilePath $dummyPkg).ToLowerInvariant()
        $otherDigest = ("a" * 64)

        $rUnpinNoPath = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-AllowUnpinnedInstaller")
        Assert-Equal $rUnpinNoPath.ExitCode 1 "-AllowUnpinnedInstaller without -InstallerPath must fail"
        Assert-True ($rUnpinNoPath.Output -match '-AllowUnpinnedInstaller can only be used when -InstallerPath is provided') "Unexpected error: $($rUnpinNoPath.Output)"

        $rRefWithPath = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Install", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-InstallerPath", $dummyPkg, "-ExpectedSha256", $dummySha, "-RefreshTrustedAimHashes", "-ExpectedInstalledDigest", $otherDigest)
        Assert-Equal $rRefWithPath.ExitCode 1 "-RefreshTrustedAimHashes with -InstallerPath must fail"
        Assert-True ($rRefWithPath.Output -match '-RefreshTrustedAimHashes cannot be used together with -InstallerPath') "Unexpected error: $($rRefWithPath.Output)"

        $rRefNoDig = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-RefreshTrustedAimHashes")
        Assert-Equal $rRefNoDig.ExitCode 1 "-RefreshTrustedAimHashes without -ExpectedInstalledDigest must fail"
        Assert-True ($rRefNoDig.Output -match '-RefreshTrustedAimHashes requires a 64-character hexadecimal -ExpectedInstalledDigest') "Unexpected error: $($rRefNoDig.Output)"

        $rRefBadDig = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-RefreshTrustedAimHashes", "-ExpectedInstalledDigest", "not-64-hex")
        Assert-Equal $rRefBadDig.ExitCode 1 "-RefreshTrustedAimHashes with malformed -ExpectedInstalledDigest must fail"
        Assert-True ($rRefBadDig.Output -match '-RefreshTrustedAimHashes requires a 64-character hexadecimal -ExpectedInstalledDigest') "Unexpected error: $($rRefBadDig.Output)"

        $rDigOnly = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-ExpectedInstalledDigest", $otherDigest)
        Assert-Equal $rDigOnly.ExitCode 1 "-ExpectedInstalledDigest without -RefreshTrustedAimHashes must fail"
        Assert-True ($rDigOnly.Output -match '-ExpectedInstalledDigest was provided without -RefreshTrustedAimHashes') "Unexpected error: $($rDigOnly.Output)"

        foreach ($badActArgs in @(
            @("-Action", "Unmount", "-DriveLetter", "W", "-RefreshTrustedAimHashes", "-ExpectedInstalledDigest", $otherDigest),
            @("-Action", "SetDefenderExclusion", "-DriveLetter", "W", "-SetDefenderExclusion", "1", "-RefreshTrustedAimHashes", "-ExpectedInstalledDigest", $otherDigest)
        )) {
            $rSignedOnly = Invoke-TestProvisionerCliInProcess -CliArgs $badActArgs
            Assert-Equal $rSignedOnly.ExitCode 1 "Signed-only action with -RefreshTrustedAimHashes must fail ($($badActArgs -join ' '))"
            Assert-True ($rSignedOnly.Output -match '-RefreshTrustedAimHashes cannot be used with action') "Unexpected signed-only error: $($rSignedOnly.Output)"
        }

        $rUninstFalseRef = Invoke-ProvisionerDotSourcedChild @"
`$Action = 'UninstallAll'
`$DriveLetter = 'W'
`$UninstallDriver = `$false
`$RefreshTrustedAimHashes = `$true
`$ExpectedInstalledDigest = '$otherDigest'
`$threwSignedOnly = `$false
try {
    Invoke-ProvisionerMain -BoundParams @{ UninstallDriver = `$false } | Out-Null
} catch {
    `$threwSignedOnly = `$_.Exception.Message -match '-RefreshTrustedAimHashes cannot be used with action'
}
if (-not `$threwSignedOnly) { throw 'Expected -RefreshTrustedAimHashes rejection on UninstallAll -UninstallDriver:false' }
Write-Output 'UNINSTALL_FALSE_REFRESH_REJECTED_OK'
"@
        Assert-Equal $rUninstFalseRef.ExitCode 0 "UninstallAll -UninstallDriver:false refresh rejection child failed: $($rUninstFalseRef.Output)"
        Assert-True ($rUninstFalseRef.Output -match 'UNINSTALL_FALSE_REFRESH_REJECTED_OK') "Expected UNINSTALL_FALSE_REFRESH_REJECTED_OK"
    }

    Assert-Test "8. Ancestor-aware Assert-AdminOnlyStagingBase, hash-after-stage TOCTOU, Assert-SafeExtractedTree & multi-version catalog zip->cab" {
        # 8a. Real Assert-AdminOnlyStagingBase rejects user-writable temp and reparse points
        $userTempDir = Join-Path $testRoot "user_writable_stage"
        [System.IO.Directory]::CreateDirectory($userTempDir) | Out-Null
        Assert-Equal (Test-AdminOnlyDirectoryAcl -Path $userTempDir) $false "User-writable temp must fail Test-AdminOnlyDirectoryAcl"
        Assert-Throws { Assert-AdminOnlyStagingBase -CandidatePath $userTempDir -NoFallback } "not admin-only" "Assert-AdminOnlyStagingBase -NoFallback must reject user-writable temp"

        # GenericRead (0x80000000 / -2147483648) ACE must never throw UInt32 overflow in Test-AdminOnlyDirectoryAcl
        $genReadDir = Join-Path $testRoot "generic_read_acl"
        [System.IO.Directory]::CreateDirectory($genReadDir) | Out-Null
        $icaclsExe = Join-Path $env:SystemRoot "System32\icacls.exe"
        $icOut = (& $icaclsExe $genReadDir /grant "*S-1-5-32-545:(OI)(CI)(GR)" /grant "*S-1-5-18:(OI)(CI)(GR)" 2>&1 | Out-String)
        Assert-Equal $LASTEXITCODE 0 "icacls (GR) grant failed: $icOut"
        $grRulesCheck = @([System.IO.Directory]::GetAccessControl($genReadDir).GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]) | Where-Object { ([int]$_.FileSystemRights) -eq -2147483648 })
        Assert-True ($grRulesCheck.Count -ge 1) "Expected GenericRead (-2147483648) ACE on '$genReadDir'"
        Assert-Equal (Test-AdminOnlyDirectoryAcl -Path $genReadDir) $false "GenericRead (0x80000000) on non-admin dir must return false without UInt32 overflow"
        if ($script:IsCurrentAdmin) {
            # Replace DACL wholesale first so any materialized CREATOR OWNER ACE from %TEMP% is stripped
            $admGrAcl = New-Object System.Security.AccessControl.DirectorySecurity
            $admGrSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
            $sysGrSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
            $grInh = ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)
            $admGrAcl.SetOwner($admGrSid)
            $admGrAcl.SetAccessRuleProtection($true, $false)
            $admGrAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sysGrSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $grInh, [System.Security.AccessControl.PropagationFlags]::None, [System.Security.AccessControl.AccessControlType]::Allow)))
            $admGrAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($admGrSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $grInh, [System.Security.AccessControl.PropagationFlags]::None, [System.Security.AccessControl.AccessControlType]::Allow)))
            [System.IO.Directory]::SetAccessControl($genReadDir, $admGrAcl)
            $icOutAdm = (& $icaclsExe $genReadDir /grant "*S-1-5-32-545:(OI)(CI)(GR)" 2>&1 | Out-String)
            Assert-Equal $LASTEXITCODE 0 "icacls admin+GR failed: $icOutAdm"
            $grDiagAcl = [System.IO.Directory]::GetAccessControl($genReadDir, ([System.Security.AccessControl.AccessControlSections]::Owner -bor [System.Security.AccessControl.AccessControlSections]::Access))
            $grDiagOwner = $grDiagAcl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
            $grDiagRules = (@($grDiagAcl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]) | ForEach-Object { "$($_.IdentityReference.Value):$($_.AccessControlType):0x$((([int64][int]$_.FileSystemRights) -band 0xFFFFFFFFL).ToString('X8'))" }) -join ',')
            $grAdmCheck = @($grDiagAcl.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]) | Where-Object { ([int]$_.FileSystemRights) -eq -2147483648 })
            Assert-True ($grAdmCheck.Count -ge 1) "Expected GenericRead (-2147483648) ACE after admin reset (rules=$grDiagRules)"
            Assert-Equal (Test-AdminOnlyDirectoryAcl -Path $genReadDir) $true "Admin-owned dir with Users GenericRead (0x80000000) ACE must pass without UInt32 overflow (owner=$grDiagOwner protected=$($grDiagAcl.AreAccessRulesProtected) noReparse=$(Test-PathHierarchyNoReparsePoint -Path $genReadDir) rules=$grDiagRules)"
        }

        $juncStageTarget = Join-Path $testRoot "stage_junc_target"
        $juncStageLink = Join-Path $testRoot "stage_junc_link"
        [System.IO.Directory]::CreateDirectory($juncStageTarget) | Out-Null
        $null = & cmd /c mklink /J "`"$juncStageLink`"" "`"$juncStageTarget`""
        try {
            Assert-Equal (Test-AdminOnlyDirectoryAcl -Path $juncStageLink) $false "ReparsePoint must fail Test-AdminOnlyDirectoryAcl"
            Assert-Throws { Assert-AdminOnlyStagingBase -CandidatePath $userTempDir -FallbackPath $juncStageLink } "ReparsePoint" "Fallback reparse point must throw"
        }
        finally {
            [System.IO.Directory]::Delete($juncStageLink, $false)
        }

        if ($script:IsCurrentAdmin) {
            # Verify ancestor-aware Test-AdminOnlyDirectoryAcl + hardened parent+child fallback
            $admBase = Join-Path $testRoot "adm_ancestor_parent"
            $admChild = Join-Path $admBase "child_run"
            [System.IO.Directory]::CreateDirectory($admChild) | Out-Null
            $admAcl = New-Object System.Security.AccessControl.DirectorySecurity
            $admSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
            $sysSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
            $inh = ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)
            $admAcl.SetOwner($admSid)
            $admAcl.SetAccessRuleProtection($true, $false)
            $admAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sysSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $inh, [System.Security.AccessControl.PropagationFlags]::None, [System.Security.AccessControl.AccessControlType]::Allow)))
            $admAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($admSid, [System.Security.AccessControl.FileSystemRights]::FullControl, $inh, [System.Security.AccessControl.PropagationFlags]::None, [System.Security.AccessControl.AccessControlType]::Allow)))
            [System.IO.Directory]::SetAccessControl($admBase, $admAcl)
            # Re-create child so it inherits from $admBase (AreAccessRulesProtected = $false on child)
            [System.IO.Directory]::Delete($admChild, $false)
            [System.IO.Directory]::CreateDirectory($admChild) | Out-Null
            Assert-Equal (Test-AdminOnlyDirectoryAcl -Path $admChild) $true "Inheriting child under protected admin-only parent must pass ancestor-aware Test-AdminOnlyDirectoryAcl"
            Assert-Equal (Test-AdminOnlyDirectoryAcl -Path $admChild -RequireDirectProtection) $false "-RequireDirectProtection must reject inheriting child"
            Assert-Equal (Assert-AdminOnlyStagingBase -CandidatePath $admChild -NoFallback) $admChild "Assert-AdminOnlyStagingBase must accept inheriting child under protected admin-only parent"

            $fbCustom = Join-Path $testRoot "adm_fb_parent\stage"
            $fbRes = Assert-AdminOnlyStagingBase -CandidatePath $userTempDir -FallbackPath $fbCustom
            Assert-Equal $fbRes $fbCustom "Hardened parent+child fallback returned unexpected path"
            Assert-Equal (Test-AdminOnlyDirectoryAcl -Path (Split-Path -Parent $fbCustom) -RequireDirectProtection) $true "Fallback parent must have direct protection"
            Assert-Equal (Test-AdminOnlyDirectoryAcl -Path $fbCustom -RequireDirectProtection) $true "Fallback child must have direct protection"
        }

        # 8b. Assert-SafeExtractedTree rejects ReparsePoint and unexpected ADS on config.exe
        $extractCheckDir = Join-Path $testRoot "extract_tree_check"
        [System.IO.Directory]::CreateDirectory($extractCheckDir) | Out-Null
        $cleanCfg = Join-Path $extractCheckDir "config.exe"
        [System.IO.File]::WriteAllText($cleanCfg, "MZ-clean")
        Assert-SafeExtractedTree -ExtractRoot $extractCheckDir

        Set-Content -LiteralPath $cleanCfg -Stream "evil" -Value "ads-payload"
        Assert-Throws { Assert-SafeExtractedTree -ExtractRoot $extractCheckDir } "alternate data stream" "config.exe with ADS must fail Assert-SafeExtractedTree"
        Remove-Item -LiteralPath $cleanCfg -Stream "evil"

        $evilSubTarget = Join-Path $testRoot "evil_sub_target"
        $evilSubJunc = Join-Path $extractCheckDir "sub_link"
        [System.IO.Directory]::CreateDirectory($evilSubTarget) | Out-Null
        $null = & cmd /c mklink /J "`"$evilSubJunc`"" "`"$evilSubTarget`""
        try {
            Assert-Throws { Assert-SafeExtractedTree -ExtractRoot $extractCheckDir } "ReparsePoint" "ReparsePoint inside extract root must fail"
        }
        finally {
            [System.IO.Directory]::Delete($evilSubJunc, $false)
        }

        # 8c. Positive-path synthetic zip -> files.cab extraction via makecab.exe + Expand-VerifiedAimPackage
        $cabSrc = Join-Path $testRoot "cab_src"
        $cabDrvDir = Join-Path $cabSrc "driver\Win10\x64"
        [System.IO.Directory]::CreateDirectory($cabDrvDir) | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $cabSrc "config.exe"), "MZ-synth-config")
        [System.IO.File]::WriteAllText((Join-Path $cabSrc "aim_ll.exe"), "MZ-synth-aimll")
        [System.IO.File]::WriteAllText((Join-Path $cabSrc "aim_cli.exe"), "MZ-synth-aimcli")
        [System.IO.File]::WriteAllText((Join-Path $cabSrc "aimapi.dll"), "MZ-synth-aimapi")
        [System.IO.File]::WriteAllText((Join-Path $cabDrvDir "phdskmnt.sys"), "MZ-synth-sys")

        $ddfPath = Join-Path $testRoot "make_synth.ddf"
        $cabOutDir = Join-Path $testRoot "cab_out"
        $infOut = Join-Path $testRoot "setup.inf"
        $rptOut = Join-Path $testRoot "setup.rpt"
        [System.IO.Directory]::CreateDirectory($cabOutDir) | Out-Null
        $ddfContent = @"
.OPTION EXPLICIT
.Set CabinetNameTemplate=files.cab
.Set DiskDirectory1=$cabOutDir
.Set InfFileName=$infOut
.Set RptFileName=$rptOut
.Set CompressionType=MSZIP
.Set Cabinet=ON
.Set Compress=ON
"$(Join-Path $cabSrc 'config.exe')" "config.exe"
"$(Join-Path $cabSrc 'aim_ll.exe')" "aim_ll.exe"
"$(Join-Path $cabSrc 'aim_cli.exe')" "aim_cli.exe"
"$(Join-Path $cabSrc 'aimapi.dll')" "aimapi.dll"
.Set DestinationDir=driver\Win10\x64
"$(Join-Path $cabDrvDir 'phdskmnt.sys')" "phdskmnt.sys"
"@
        [System.IO.File]::WriteAllText($ddfPath, $ddfContent)
        $makecabExe = Join-Path $env:SystemRoot "System32\makecab.exe"
        Push-Location -LiteralPath $testRoot
        try {
            $mcOut = (& $makecabExe /F $ddfPath 2>&1 | Out-String)
        }
        finally {
            Pop-Location
        }
        Assert-Equal $LASTEXITCODE 0 "makecab.exe failed: $mcOut"
        $synthCab = Join-Path $cabOutDir "files.cab"
        Assert-True ([System.IO.File]::Exists($synthCab)) "files.cab missing after makecab"

        $synthZip = Join-Path $testRoot "synth_aim.zip"
        Add-Type -AssemblyName System.IO.Compression
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zipArch = [System.IO.Compression.ZipFile]::Open($synthZip, [System.IO.Compression.ZipArchiveMode]::Create)
        try {
            [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zipArch, $synthCab, "files.cab") | Out-Null
        }
        finally {
            $zipArch.Dispose()
        }
        $synthSha = (Get-FileSha256Hex -FilePath $synthZip).ToLowerInvariant()

        $extractChild = Invoke-ProvisionerDotSourcedChild @"
function Assert-AdminOnlyStagingBase { return '$testStageBase' }
function Test-AimAuthenticodeSubject { param([string]`$FilePath, [string]`$ExpectedCommonName) }
`$script:hashedPaths = New-Object System.Collections.Generic.List[string]
`$origHashFn = (Get-Item Function:\Get-FileSha256Hex).ScriptBlock
function Get-FileSha256Hex {
    param([Parameter(Mandatory=`$true)][string]`$FilePath)
    `$script:hashedPaths.Add(`$FilePath)
    return (& `$origHashFn -FilePath `$FilePath)
}

# 1. Without -AllowUnpinnedInstaller, non-pinned archive fails with AIM_UNPINNED_INSTALLER & cleans up staging dirs
`$failedUnpinned = `$false
try {
    Expand-VerifiedAimPackage -InstallerPath '$synthZip' -ExpectedSha256 '$synthSha' | Out-Null
} catch {
    `$failedUnpinned = `$_.Exception.Message -match 'AIM_UNPINNED_INSTALLER'
}
if (-not `$failedUnpinned) { throw 'Expected AIM_UNPINNED_INSTALLER for non-pinned archive' }

`$zipHashes = @(`$script:hashedPaths | Where-Object { `$_.EndsWith('installer.zip') })
if (`$zipHashes.Count -ne 1 -or (-not `$zipHashes[0].StartsWith('$testStageBase', [System.StringComparison]::OrdinalIgnoreCase))) {
    throw "Expected single hash on staged installer.zip inside '$testStageBase', got: `$(`$script:hashedPaths -join '; ')"
}

# 2. With -AllowUnpinnedInstaller, positive-path extraction succeeds and emits ALLOW_UNPINNED_INSTALLER warning
`$unpWarnings = `$null
`$staged = Expand-VerifiedAimPackage -InstallerPath '$synthZip' -ExpectedSha256 '$synthSha' -AllowUnpinnedInstaller -WarningVariable unpWarnings 3>`$null
try {
    if (-not ((`$unpWarnings | Out-String) -match 'ALLOW_UNPINNED_INSTALLER')) { throw 'Expected ALLOW_UNPINNED_INSTALLER warning' }
    if (-not [System.IO.File]::Exists(`$staged.ConfigExe)) { throw 'Missing extracted ConfigExe' }
    `$sysPath = Join-Path `$staged.ExtractDir 'driver\Win10\x64\phdskmnt.sys'
    if (-not [System.IO.File]::Exists(`$sysPath)) { throw 'Missing extracted phdskmnt.sys' }
} finally {
    Remove-StagingDirsSafe -StagedPackage `$staged
}
if ([System.IO.Directory]::Exists(`$staged.StageDir) -or [System.IO.Directory]::Exists(`$staged.ExtractDir)) {
    throw 'Remove-StagingDirsSafe did not clean up staging dirs'
}

# 3. Synthetic multi-version catalog injection: non-default release 20260501 matches $synthSha without -AllowUnpinnedInstaller
`$baseDef = Get-DefaultTrustedAimRelease
`$synthFilesMap = @{}
foreach (`$k in `$baseDef.installedFiles.Keys) { `$synthFilesMap[`$k] = `$baseDef.installedFiles[`$k] }
`$synthCat = ConvertTo-NormalizedTrustedAimCatalog -RawCatalog @{
    schemaVersion  = 1
    catalogVersion = 2
    defaultVersion = '20260420'
    releases       = @{
        '20260420' = @{
            url            = `$baseDef.url
            bytes          = `$baseDef.bytes
            archiveSha256  = `$baseDef.archiveSha256
            installedFiles = `$synthFilesMap
        }
        '20260501' = @{
            url            = 'https://downloads.sourceforge.net/project/aim-toolkit/20260501/AIMtk.zip'
            bytes          = 123456
            archiveSha256  = '$synthSha'
            installedFiles = `$synthFilesMap
        }
    }
}
`$stagedPin = Expand-VerifiedAimPackage -InstallerPath '$synthZip' -ExpectedSha256 '$synthSha' -Catalog `$synthCat
try {
    if (`$stagedPin.ArchiveSha256 -ne '$synthSha'.ToUpperInvariant()) { throw 'ArchiveSha256 mismatch on pinned pass' }
    if (-not `$stagedPin.IsPinned -or `$stagedPin.MatchedRelease.version -ne '20260501') { throw 'Expected MatchedRelease 20260501' }
} finally {
    Remove-StagingDirsSafe -StagedPackage `$stagedPin
}
Write-Output 'SYNTH_EXTRACT_OK'
"@
        Assert-Equal $extractChild.ExitCode 0 "Synthetic extraction child failed: $($extractChild.Output)"
        Assert-True ($extractChild.Output -match 'SYNTH_EXTRACT_OK') "Expected SYNTH_EXTRACT_OK"
    }

    Assert-Test "9. Defender drive check, ShellHWDetection start-type preservation, Format-NativeProcessArgument, HKCU reg CRUD & Provisioner mutex" {
        $defChild = Invoke-ProvisionerDotSourcedChild @"
function Test-ActiveAimVolume { param([string]`$DriveLetter) return `$false }
function Test-ManagedAimDriveRegistry { param([string]`$DriveLetter) return `$false }
`$refused = `$false
try {
    Set-DefenderPathExclusion -DriveLetter 'Z' -Enable | Out-Null
} catch {
    `$refused = `$_.Exception.Message -match 'not an active AIM virtual volume'
}
if (-not `$refused) { throw 'Set-DefenderPathExclusion did not refuse non-AIM drive' }
Write-Output 'DEFENDER_GUARD_OK'
"@
        Assert-Equal $defChild.ExitCode 0 "Defender guard child failed: $($defChild.Output)"
        Assert-True ($defChild.Output -match 'DEFENDER_GUARD_OK') "Expected DEFENDER_GUARD_OK"

        Assert-Equal (Format-NativeProcessArgument -Argument "") '""' "Empty arg quoting"
        Assert-Equal (Format-NativeProcessArgument -Argument "plain") "plain" "Plain arg"
        Assert-Equal (Format-NativeProcessArgument -Argument "hello world") '"hello world"' "Space arg"
        Assert-Equal (Format-NativeProcessArgument -Argument 'a"b') '"a\"b"' "Embedded quote"
        Assert-Equal (Format-NativeProcessArgument -Argument 'C:\my dir\') '"C:\my dir\\"' "Trailing backslash with space"
        Assert-Equal (Format-NativeProcessArgument -Argument 'a\"b') '"a\\\"b"' "Backslash before quote"
        Assert-Equal (Format-NativeProcessArguments -Arguments @("p", "", "a b")) 'p "" "a b"' "Joined args"

        $hkcuBase = "Software\CachedRamBuildTest_" + [Guid]::NewGuid().ToString("N")
        $hkcuAimSub = "$hkcuBase\AIM-tk"
        $hkcuShwSub = "$hkcuBase\ShellHWDetection"
        try {
            $specW = Write-AimDriveRegistryKeys -DriveLetter 'R' -SizeGB 6 -Dynamic 1 -BlockSizeExp 17 -Label 'TESTHKCU' -RegistryHive CurrentUser -RegistrySubKey $hkcuAimSub
            Assert-Equal $specW.Entries.Count 24 "HKCU write 24 entries"
            Write-AimDriveRegistryKeys -DriveLetter 'S' -SizeGB 2 -Dynamic 0 -BlockSizeExp 16 -Label 'OTHER' -RegistryHive CurrentUser -RegistrySubKey $hkcuAimSub | Out-Null

            $deletedR = @(Remove-AimDriveRegistryKeys -DriveLetter 'R' -RegistryHive CurrentUser -RegistrySubKey $hkcuAimSub)
            Assert-True ($deletedR -contains 'R_DriveSize') "R_DriveSize must be deleted"
            $hkcuAimKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($hkcuAimSub, $false)
            try {
                Assert-Equal ($hkcuAimKey.GetValue('R_DriveSize', $null)) $null "R_DriveSize must be gone"
                Assert-Equal ([int]($hkcuAimKey.GetValue('S_DriveSize', 0))) 2 "S_DriveSize must remain"
            }
            finally {
                if ($null -ne $hkcuAimKey) { $hkcuAimKey.Close() }
            }

            $shwKey = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($hkcuShwSub, $true)
            $shwKey.SetValue('Start', 4, [Microsoft.Win32.RegistryValueKind]::DWord)
            $shwKey.Close()
            $savedDisabled = Save-ShellHWDetectionOriginalStart -RegistryHive CurrentUser -AimRegistrySubKey $hkcuAimSub -ShellHwServiceSubKey $hkcuShwSub
            Assert-Equal $savedDisabled 4 "Saved disabled start type"
            $shwKey2 = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($hkcuShwSub, $true)
            $shwKey2.SetValue('Start', 3, [Microsoft.Win32.RegistryValueKind]::DWord)
            $shwKey2.Close()
            Assert-Equal (Save-ShellHWDetectionOriginalStart -RegistryHive CurrentUser -AimRegistrySubKey $hkcuAimSub -ShellHwServiceSubKey $hkcuShwSub) 4 "Save must preserve first recorded start type"

            $restDis = Restore-ShellHWDetectionOriginalStart -RegistryHive CurrentUser -AimRegistrySubKey $hkcuAimSub -ShellHwServiceSubKey $hkcuShwSub
            Assert-Equal $restDis.RestoredStart 4 "RestoredStart=4"
            Assert-Equal $restDis.StartMode 'disabled' "StartMode=disabled"
            Assert-Equal $restDis.StartedService $false "Disabled must NOT start service"
            $shwCheckDis = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($hkcuShwSub, $false)
            Assert-Equal ([int]$shwCheckDis.GetValue('Start', -1)) 4 "HKCU Start must be restored to 4"
            $shwCheckDis.Close()

            $shwKey3 = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($hkcuShwSub, $true)
            $shwKey3.SetValue('Start', 2, [Microsoft.Win32.RegistryValueKind]::DWord)
            $shwKey3.Close()
            Assert-Equal (Save-ShellHWDetectionOriginalStart -RegistryHive CurrentUser -AimRegistrySubKey $hkcuAimSub -ShellHwServiceSubKey $hkcuShwSub) 2 "Saved auto start type"
            $restAuto = Restore-ShellHWDetectionOriginalStart -RegistryHive CurrentUser -AimRegistrySubKey $hkcuAimSub -ShellHwServiceSubKey $hkcuShwSub
            Assert-Equal $restAuto.StartMode 'auto' "StartMode=auto"
            Assert-Equal $restAuto.StartedService $true "Auto must indicate StartedService=true"
        }
        finally {
            try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($hkcuBase, $false) } catch {}
        }

        # 9d. Provisioner active mutex prevents concurrent execution, reports held via probe-provisioner-mutex.ps1, and releases cleanly
        $curSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $probeMutexScript = Join-Path $repoRoot "sidecars\manager\ps\probe-provisioner-mutex.ps1"
        Invoke-WithProvisionerMutexTestLock {
            $mHandle = Enter-ProvisionerActiveMutex -UserSid $curSid
            $localFallbackMutex = $null
            try {
                if ($mHandle.Name -like 'Global\*') {
                    $localCreated = $false
                    $localFallbackMutex = New-Object System.Threading.Mutex($true, "Local\$($script:ProvisionerActiveMutexName)", [ref]$localCreated)
                }
                $probeHeldRes = Invoke-InRunspaceSession -Session $script:cliRunspaceSess -CaptureConsoleStreams -ScriptText "& '$($probeMutexScript.Replace("'", "''"))'"
                Assert-Equal $probeHeldRes.ExitCode 0 "probe-provisioner-mutex.ps1 failed while held: $($probeHeldRes.Output)"
                $probeHeld = $probeHeldRes.Output | ConvertFrom-Json
                Assert-Equal ([bool]$probeHeld.held) $true "probe-provisioner-mutex.ps1 must see held=true while provisioner mutex is held"

                $secondRes = Invoke-ProvisionerDotSourcedChild @"
try {
    Enter-ProvisionerActiveMutex -UserSid '$curSid' | Out-Null
    throw 'SECOND_MUTEX_SHOULD_FAIL'
} catch {
    if (`$_.Exception.Message -notmatch 'already active') { throw "Unexpected error: `$(`$_.Exception.Message)" }
}
Write-Output 'MUTEX_BUSY_OK'
"@
                Assert-Equal $secondRes.ExitCode 0 "Concurrent provisioner mutex probe failed: $($secondRes.Output)"
                Assert-True ($secondRes.Output -match 'MUTEX_BUSY_OK') "Expected MUTEX_BUSY_OK"

                # Explicit -TestOnlyTrustSource mutex is isolated to Local\...-Test and never collides with production mutex
                $mTestHandle = Enter-ProvisionerActiveMutex -UserSid $curSid -TestOnlyTrustSource
                try {
                    Assert-Equal $mTestHandle.Name "Local\$($script:ProvisionerActiveMutexName)-Test" "Expected isolated -TestOnlyTrustSource mutex name"
                    $secondTestRes = Invoke-ProvisionerDotSourcedChild @"
try {
    Enter-ProvisionerActiveMutex -UserSid '$curSid' -TestOnlyTrustSource | Out-Null
    throw 'SECOND_TEST_MUTEX_SHOULD_FAIL'
} catch {
    if (`$_.Exception.Message -notmatch 'already active') { throw "Unexpected error: `$(`$_.Exception.Message)" }
}
Write-Output 'TEST_MUTEX_BUSY_OK'
"@
                    Assert-Equal $secondTestRes.ExitCode 0 "Concurrent -TestOnlyTrustSource mutex probe failed: $($secondTestRes.Output)"
                    Assert-True ($secondTestRes.Output -match 'TEST_MUTEX_BUSY_OK') "Expected TEST_MUTEX_BUSY_OK"
                }
                finally {
                    Exit-ProvisionerActiveMutex -Handle $mTestHandle
                }
            }
            finally {
                if ($null -ne $localFallbackMutex) {
                    try { $localFallbackMutex.ReleaseMutex() } catch {}
                    try { $localFallbackMutex.Dispose() } catch {}
                }
                Exit-ProvisionerActiveMutex -Handle $mHandle
            }

            $probeFreeRes = Invoke-InRunspaceSession -Session $script:cliRunspaceSess -CaptureConsoleStreams -ScriptText "& '$($probeMutexScript.Replace("'", "''"))'"
            Assert-Equal $probeFreeRes.ExitCode 0 "probe-provisioner-mutex.ps1 failed after release: $($probeFreeRes.Output)"
            $probeFree = $probeFreeRes.Output | ConvertFrom-Json
            Assert-Equal ([bool]$probeFree.held) $false "probe-provisioner-mutex.ps1 must report held=false after release"

            $mHandle2 = Enter-ProvisionerActiveMutex -UserSid $curSid
            Exit-ProvisionerActiveMutex -Handle $mHandle2
        }
    }

    Assert-Test "10. Canonical manifest digest & HKCU TrustedAimDigests CRUD (TrustSource enum, Files subkey, Remove)" {
        $aimFakeDir = Join-Path $testRoot "fake_aim_manifest"
        $drvDir = Join-Path $testRoot "fake_drivers_manifest"
        [System.IO.Directory]::CreateDirectory($aimFakeDir) | Out-Null
        [System.IO.Directory]::CreateDirectory($drvDir) | Out-Null
        $drvFile = Join-Path $drvDir "phdskmnt.sys"

        foreach ($fName in @('aim_ll.exe', 'aim_cli.exe', 'aimapi.dll', 'RamDiskUI.exe', 'RamDyn.exe', 'config.exe')) {
            [System.IO.File]::WriteAllText((Join-Path $aimFakeDir $fName), "payload-$fName")
        }
        [System.IO.File]::WriteAllText($drvFile, "payload-phdskmnt")

        $snap = Get-InstalledAimBinarySnapshot -AimInstallDir $aimFakeDir -DriverPath $drvFile
        Assert-Equal $snap.Files.Count 7 "Expected 6 AIM binaries + driver:phdskmnt.sys"
        Assert-True ($snap.Files.ContainsKey('ramdiskui.exe')) "Entry key must be lowercased"
        Assert-True ($snap.Files.ContainsKey('driver:phdskmnt.sys')) "Entry key must include driver:phdskmnt.sys"
        Assert-True ($snap.ManifestSha256 -match '^[0-9A-F]{64}$') "ManifestSha256 must be uppercase 64-hex"

        $keysSorted = [string[]]@($snap.Files.Keys)
        [System.Array]::Sort($keysSorted, [System.StringComparer]::Ordinal)
        $canonStr = (($keysSorted | ForEach-Object { "$_=$($snap.Files[$_])" }) -join "`n")
        $canonBytes = ([System.Text.UTF8Encoding]::new($false)).GetBytes($canonStr)
        $shaObj = [System.Security.Cryptography.SHA256]::Create()
        try {
            $expectedMan = ([System.BitConverter]::ToString($shaObj.ComputeHash($canonBytes)) -replace '-', '').ToUpperInvariant()
        }
        finally { $shaObj.Dispose() }
        Assert-Equal $snap.ManifestSha256 $expectedMan "Canonical ManifestSha256 must match exact LF-joined Ordinal SHA-256"

        $hkcuTrustBase = "Software\CachedRamBuildTest_" + [Guid]::NewGuid().ToString("N")
        $hkcuTrustSub = "$hkcuTrustBase\TrustedAimDigests"
        $lowerArchSha = "abcd" * 16
        try {
            Assert-Throws {
                Write-TrustedAimDigests -Snapshot $snap -DisplayVersion '20260420' -TrustSource 'local-install' -InstallerSha256 $lowerArchSha -RegistryHive CurrentUser -RegistrySubKey $hkcuTrustSub
            } "" "Invalid TrustSource outside 3-value enum must throw"

            Write-TrustedAimDigests -Snapshot $snap -DisplayVersion '20260420' -TrustSource 'pinned-install' -InstallerSha256 $lowerArchSha -RegistryHive CurrentUser -RegistrySubKey $hkcuTrustSub
            $rec1 = Read-TrustedAimDigests -RegistryHive CurrentUser -RegistrySubKey $hkcuTrustSub
            Assert-True ($null -ne $rec1) "Read-TrustedAimDigests returned null"
            Assert-Equal $rec1.SchemaVersion 1 "SchemaVersion must be 1"
            Assert-Equal $rec1.DisplayVersion '20260420' "DisplayVersion mismatch"
            Assert-Equal $rec1.TrustSource 'pinned-install' "TrustSource mismatch"
            Assert-Equal $rec1.InstallerSha256 $lowerArchSha.ToUpperInvariant() "InstallerSha256 must be normalized uppercase"
            Assert-Equal $rec1.ManifestSha256 $snap.ManifestSha256 "Recorded ManifestSha256 mismatch"
            Assert-Equal $rec1.Files.Count 7 "Files subkey count mismatch"

            $extraDll = Join-Path $aimFakeDir "extra_plugin.dll"
            [System.IO.File]::WriteAllText($extraDll, "extra")
            $snapExtra = Get-InstalledAimBinarySnapshot -AimInstallDir $aimFakeDir -DriverPath $drvFile
            Write-TrustedAimDigests -Snapshot $snapExtra -DisplayVersion '20260501' -TrustSource 'unpinned-install' -InstallerSha256 $lowerArchSha -RegistryHive CurrentUser -RegistrySubKey $hkcuTrustSub
            $rec2 = Read-TrustedAimDigests -RegistryHive CurrentUser -RegistrySubKey $hkcuTrustSub
            Assert-Equal $rec2.TrustSource 'unpinned-install' "TrustSource unpinned-install"
            Assert-True ($rec2.Files.ContainsKey('extra_plugin.dll')) "extra_plugin.dll must be recorded"

            Remove-Item -LiteralPath $extraDll -Force
            Write-TrustedAimDigests -Snapshot $snap -DisplayVersion '20260420' -TrustSource 'refreshed' -InstallerSha256 $lowerArchSha -RegistryHive CurrentUser -RegistrySubKey $hkcuTrustSub
            $rec3 = Read-TrustedAimDigests -RegistryHive CurrentUser -RegistrySubKey $hkcuTrustSub
            Assert-Equal $rec3.TrustSource 'refreshed' "TrustSource refreshed"
            Assert-Equal $rec3.InstallerSha256 '' "InstallerSha256 must be empty on refreshed"
            Assert-True (-not $rec3.Files.ContainsKey('extra_plugin.dll')) "Stale extra_plugin.dll must be purged on rewrite"

            Remove-TrustedAimDigests -RegistryHive CurrentUser -RegistrySubKey $hkcuTrustSub
            Assert-Equal (Read-TrustedAimDigests -RegistryHive CurrentUser -RegistrySubKey $hkcuTrustSub) $null "Remove-TrustedAimDigests must delete subkey tree"
        }
        finally {
            try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($hkcuTrustBase, $false) } catch {}
        }
    }

    Assert-Test "11. Assert-InstalledAimTrusted (verified, unrecorded, drifted add/mod/del, digest mismatch, refresh, unbypassable signature_invalid)" {
        $aimInstDir = Join-Path $testRoot "fake_aim_trust"
        $drvInstDir = Join-Path $testRoot "fake_drivers_trust"
        [System.IO.Directory]::CreateDirectory($aimInstDir) | Out-Null
        [System.IO.Directory]::CreateDirectory($drvInstDir) | Out-Null
        $drvInstFile = Join-Path $drvInstDir "phdskmnt.sys"

        foreach ($fName in @('aim_ll.exe', 'aim_cli.exe', 'aimapi.dll', 'RamDiskUI.exe', 'RamDyn.exe', 'config.exe')) {
            [System.IO.File]::WriteAllText((Join-Path $aimInstDir $fName), "signed-or-core-$fName")
        }
        [System.IO.File]::WriteAllText($drvInstFile, "signed-driver")

        Assert-Throws {
            Assert-InstalledAimTrusted -AimInstallDir $aimInstDir -DriverPath $drvInstFile -SkipServiceCheck -RefreshTrustedAimHashes -ExpectedInstalledDigest ("0" * 64)
        } "Authenticode" "Real Assert-InstalledAimTrusted must fail closed on unsigned signed-binaries even with -RefreshTrustedAimHashes"

        $hkcuTrust2 = "Software\CachedRamBuildTest_" + [Guid]::NewGuid().ToString("N")
        $hkcuTrustSub2 = "$hkcuTrust2\TrustedAimDigests"
        $hkcuUninstSub2 = "$hkcuTrust2\UninstallAim"
        try {
            $uninstKey = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($hkcuUninstSub2, $true)
            $uninstKey.SetValue('DisplayVersion', '20260420', [Microsoft.Win32.RegistryValueKind]::String)
            $uninstKey.Close()

            $trustRes = Invoke-ProvisionerDotSourcedChild @"
`$script:failSigFor = ''
function Test-AimAuthenticodeSubject {
    param([string]`$FilePath, [string]`$ExpectedCommonName)
    if (`$script:failSigFor -and `$FilePath -like "*`$script:failSigFor*") {
        throw "Authenticode signature verification failed for '`$FilePath' (Status=NotSigned)."
    }
}
`$aimDir = '$aimInstDir'
`$drvFile = '$drvInstFile'
`$hive = [Microsoft.Win32.RegistryHive]::CurrentUser
`$subKey = '$hkcuTrustSub2'
`$uninstKey = '$hkcuUninstSub2'

`$threwUnrec = `$false
try {
    Assert-InstalledAimTrusted -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$subKey -UninstallSubKey `$uninstKey -SkipServiceCheck
} catch { `$threwUnrec = `$_.Exception.Message -match 'AIM_TRUST_UNRECORDED' }
if (-not `$threwUnrec) { throw 'Expected AIM_TRUST_UNRECORDED' }

`$snap0 = Get-InstalledAimBinarySnapshot -AimInstallDir `$aimDir -DriverPath `$drvFile
`$threwMismatch = `$false
try {
    Assert-InstalledAimTrusted -RefreshTrustedAimHashes -ExpectedInstalledDigest ('F' * 64) -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$subKey -UninstallSubKey `$uninstKey -SkipServiceCheck
} catch { `$threwMismatch = `$_.Exception.Message -match 'AIM_TRUST_DIGEST_MISMATCH' }
if (-not `$threwMismatch) { throw 'Expected AIM_TRUST_DIGEST_MISMATCH' }

Assert-InstalledAimTrusted -RefreshTrustedAimHashes -ExpectedInstalledDigest `$snap0.ManifestSha256 -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$subKey -UninstallSubKey `$uninstKey -SkipServiceCheck
`$rec = Read-TrustedAimDigests -RegistryHive `$hive -RegistrySubKey `$subKey
if (`$null -eq `$rec -or `$rec.TrustSource -ne 'refreshed' -or `$rec.DisplayVersion -ne '20260420' -or `$rec.InstallerSha256 -ne '') {
    throw 'Refresh did not write expected HKCU TrustedAimDigests record'
}

Assert-InstalledAimTrusted -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$subKey -UninstallSubKey `$uninstKey -SkipServiceCheck

[System.IO.File]::WriteAllText((Join-Path `$aimDir 'RamDyn.exe'), 'modified-ramdyn')
`$threwMod = `$false
try {
    Assert-InstalledAimTrusted -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$subKey -UninstallSubKey `$uninstKey -SkipServiceCheck
} catch { `$threwMod = `$_.Exception.Message -match 'AIM_TRUST_DRIFTED.*modified:ramdyn\.exe' }
if (-not `$threwMod) { throw 'Expected AIM_TRUST_DRIFTED for modified RamDyn.exe' }

`$evilDll = Join-Path `$aimDir 'evil.dll'
[System.IO.File]::WriteAllText(`$evilDll, 'planted-dll')
`$threwAdd = `$false
try {
    Assert-InstalledAimTrusted -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$subKey -UninstallSubKey `$uninstKey -SkipServiceCheck
} catch { `$threwAdd = `$_.Exception.Message -match 'AIM_TRUST_DRIFTED.*added:evil\.dll' }
if (-not `$threwAdd) { throw 'Expected AIM_TRUST_DRIFTED for added evil.dll' }
Remove-Item -LiteralPath `$evilDll -Force

`$extraExe = Join-Path `$aimDir 'AIMtk-Dlg.exe'
[System.IO.File]::WriteAllText(`$extraExe, 'dlg')
`$snapWithExtra = Get-InstalledAimBinarySnapshot -AimInstallDir `$aimDir -DriverPath `$drvFile
Assert-InstalledAimTrusted -RefreshTrustedAimHashes -ExpectedInstalledDigest `$snapWithExtra.ManifestSha256 -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$subKey -UninstallSubKey `$uninstKey -SkipServiceCheck
Remove-Item -LiteralPath `$extraExe -Force
`$threwRem = `$false
try {
    Assert-InstalledAimTrusted -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$subKey -UninstallSubKey `$uninstKey -SkipServiceCheck
} catch { `$threwRem = `$_.Exception.Message -match 'AIM_TRUST_DRIFTED.*removed:aimtk-dlg\.exe' }
if (-not `$threwRem) { throw 'Expected AIM_TRUST_DRIFTED for removed aimtk-dlg.exe' }

`$snapNow = Get-InstalledAimBinarySnapshot -AimInstallDir `$aimDir -DriverPath `$drvFile
`$script:failSigFor = 'aim_ll.exe'
`$threwSig = `$false
try {
    Assert-InstalledAimTrusted -RefreshTrustedAimHashes -ExpectedInstalledDigest `$snapNow.ManifestSha256 -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$subKey -UninstallSubKey `$uninstKey -SkipServiceCheck
} catch { `$threwSig = `$_.Exception.Message -match 'Authenticode signature verification failed' }
if (-not `$threwSig) { throw 'signature_invalid must NEVER be bypassable with -RefreshTrustedAimHashes' }

Write-Output 'ASSERT_TRUST_MATRIX_OK'
"@
            Assert-Equal $trustRes.ExitCode 0 "Assert-InstalledAimTrusted child failed: $($trustRes.Output)"
            Assert-True ($trustRes.Output -match 'ASSERT_TRUST_MATRIX_OK') "Expected ASSERT_TRUST_MATRIX_OK"
        }
        finally {
            try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($hkcuTrust2, $false) } catch {}
        }
    }

    Assert-Test "12. Test-AimLlSigned signed-only escape hatch (Unmount / SetDefenderExclusion / UninstallDriver:false under unsigned drift)" {
        Reset-TestSubstBackingDir -BackingPath $script:substBacking
        try {
            $aimEscDir = Join-Path $testRoot "fake_aim_escape"
        $drvEscDir = Join-Path $testRoot "fake_drivers_escape"
        [System.IO.Directory]::CreateDirectory($aimEscDir) | Out-Null
        [System.IO.Directory]::CreateDirectory($drvEscDir) | Out-Null
        $drvEscFile = Join-Path $drvEscDir "phdskmnt.sys"

        foreach ($fName in @('aim_ll.exe', 'aim_cli.exe', 'aimapi.dll', 'RamDiskUI.exe', 'RamDyn.exe', 'config.exe')) {
            [System.IO.File]::WriteAllText((Join-Path $aimEscDir $fName), "orig-$fName")
        }
        [System.IO.File]::WriteAllText($drvEscFile, "orig-driver")

        $testEscDrive = @(Get-FreeTestDriveLetters -Count 1 -ExcludeLetters @($script:substDrive))[0]
        $escChild = Invoke-WithProvisionerMutexTestLock {
            Invoke-ProvisionerDotSourcedChild @"
`$script:failSigFor = ''
function Test-AimAuthenticodeSubject {
    param([string]`$FilePath, [string]`$ExpectedCommonName)
    if (`$script:failSigFor -and `$FilePath -like "*`$script:failSigFor*") {
        throw "Authenticode signature verification failed for '`$FilePath' (Status=NotSigned)."
    }
}
`$aimDir = '$aimEscDir'
`$drvFile = '$drvEscFile'
`$script:DefaultAimInstallDir = `$aimDir

[System.IO.File]::WriteAllText((Join-Path `$aimDir 'RamDyn.exe'), 'drifted-unsigned-ramdyn')
Test-AimLlSigned -AimInstallDir `$aimDir -DriverPath `$drvFile -SkipServiceCheck

`$origTestAimLlSigned = (Get-Item Function:\Test-AimLlSigned).ScriptBlock
`$script:signedCalls = 0
function Test-AimLlSigned { `$script:signedCalls++ }
function Assert-InstalledAimTrusted { throw 'TRUST_SHOULD_NOT_BE_CALLED_FOR_SIGNED_ONLY' }
function Invoke-NativeProcess { param([string]`$FilePath, [string[]]`$Arguments, [int]`$TimeoutMs) return [pscustomobject]@{ ExitCode = 1; StdOut = ''; StdErr = '' } }
function Test-ActiveAimVolume { param([string]`$DriveLetter) return `$true }
function Set-DefenderPathExclusion { param([string]`$DriveLetter, [switch]`$Enable, [switch]`$NonFatal, [switch]`$AllowRegisteredAim) return `$true }
function Get-OtherAimDisks { param([string]`$ExcludeDriveLetter) return @() }
function Invoke-CleanupEmptyAimServices { param([string]`$ScExe) }
function Get-TargetRamDynProcessIds { param([string]`$DriveLetter) return @() }
function Test-ManagedAimDriveRegistry { param([string]`$DriveLetter) return `$false }
function Remove-AimDriveRegistryKeys { param([string]`$DriveLetter) return @() }

`$Action = 'SetDefenderExclusion'
`$DriveLetter = '$testEscDrive'
`$SetDefenderExclusion = 1
if ((Invoke-ProvisionerMain -BoundParams @{}) -ne 0) { throw 'SetDefenderExclusion failed under unsigned drift' }

`$Action = 'Unmount'
`$OldDriveLetter = ''
if ((Invoke-ProvisionerMain -BoundParams @{}) -ne 0) { throw 'Unmount failed under unsigned drift' }

`$Action = 'UninstallAll'
`$DriveLetter = ''
`$OldDriveLetter = '$testEscDrive'
`$UninstallDriver = `$false
if ((Invoke-ProvisionerMain -BoundParams @{ UninstallDriver = `$false }) -ne 0) { throw 'UninstallAll -UninstallDriver:false failed under unsigned drift' }
if (`$script:signedCalls -lt 3) { throw "Expected Test-AimLlSigned to run on all 3 signed-only actions (got `$script:signedCalls)" }

Set-Item -Path Function:\Test-AimLlSigned -Value `$origTestAimLlSigned
`$script:failSigFor = 'aim_ll.exe'
`$threwAimLl = `$false
try {
    Test-AimLlSigned -AimInstallDir `$aimDir -DriverPath `$drvFile -SkipServiceCheck
} catch { `$threwAimLl = `$_.Exception.Message -match 'Authenticode signature verification failed' }
if (-not `$threwAimLl) { throw 'Test-AimLlSigned must fail closed when aim_ll.exe fails Authenticode' }

Write-Output 'SIGNED_ONLY_ESCAPE_OK'
"@
        }
        Assert-Equal $escChild.ExitCode 0 "Signed-only escape hatch child failed: $($escChild.Output)"
        Assert-True ($escChild.Output -match 'SIGNED_ONLY_ESCAPE_OK') "Expected SIGNED_ONLY_ESCAPE_OK"
        }
        finally {
            Reset-TestSubstBackingDir -BackingPath $script:substBacking
        }
    }

    Assert-Test "13. Multi-version catalog auto-seed (matched version/sha), post-install matched check, -CleanReinstall & staged teardown" {
        Reset-TestSubstBackingDir -BackingPath $script:substBacking
        try {
            $defCatRel = Get-DefaultTrustedAimRelease
        Assert-Equal $defCatRel.installedFiles.Count 10 "Default release installedFiles must have 10 entries"
        Assert-True ($defCatRel.manifestSha256 -match '^[0-9A-F]{64}$') "manifestSha256 must be uppercase 64-hex"
        Assert-Equal $defCatRel.manifestSha256 (Get-CanonicalAimManifestSha256 -Files $defCatRel.installedFiles) "manifestSha256 must match canonical digest"

        # Verify ConvertTo-NormalizedTrustedAimCatalog normalizes lowercase keys/uppercase values and rejects bad catalogs
        $normCat = ConvertTo-NormalizedTrustedAimCatalog -RawCatalog @{
            schemaVersion  = 1
            catalogVersion = 3
            defaultVersion = '20260420'
            releases       = @{
                '20260420' = @{
                    url            = 'https://downloads.sourceforge.net/project/aim-toolkit/20260420/AIMtk.zip'
                    bytes          = 100
                    archiveSha256  = ('ab' * 32)
                    installedFiles = @{
                        'AIM_LL.EXE'          = ('cd' * 32)
                        'aim_cli.exe'         = ('ef' * 32)
                        'aimapi.dll'          = ('11' * 32)
                        'config.exe'          = ('22' * 32)
                        'RamDiskUI.exe'       = ('33' * 32)
                        'RamDyn.exe'          = ('44' * 32)
                        'driver:phdskmnt.sys' = ('55' * 32)
                    }
                }
            }
        }
        Assert-Equal $normCat.releases['20260420'].archiveSha256 (('AB' * 32)) "archiveSha256 must normalize uppercase in AimTrust"
        Assert-True ($normCat.releases['20260420'].installedFiles.ContainsKey('aim_ll.exe')) "installedFiles keys must normalize lowercase"
        Assert-Equal $normCat.releases['20260420'].installedFiles['aim_ll.exe'] (('CD' * 32)) "installedFiles values must normalize uppercase"

        Assert-Throws { ConvertTo-NormalizedTrustedAimCatalog -RawCatalog @{ schemaVersion = 2; catalogVersion = 1; defaultVersion = '20260420'; releases = @{} } } "schemaVersion" "Must reject schemaVersion != 1"
        Assert-Throws { ConvertTo-NormalizedTrustedAimCatalog -RawCatalog @{ schemaVersion = 1; catalogVersion = 1; defaultVersion = '20260420'; releases = @{ '20260420' = @{ url = 'https://evil.com/x.zip'; bytes = 1; archiveSha256 = ('a'*64); installedFiles = @{} } } } } "sourceforge" "Must reject non-SourceForge URL"

        $dummyPkg = Join-Path $testRoot "clean_reinstall_dummy.zip"
        [System.IO.File]::WriteAllText($dummyPkg, "dummy-clean-pkg")
        $dummySha = (Get-FileSha256Hex -FilePath $dummyPkg).ToLowerInvariant()

        $rCrNoPath = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-CleanReinstall")
        Assert-Equal $rCrNoPath.ExitCode 1 "-CleanReinstall without -InstallerPath must fail"
        Assert-True ($rCrNoPath.Output -match '-InstallerPath and -ExpectedSha256 are required when -CleanReinstall') "Unexpected msg: $($rCrNoPath.Output)"

        $rCrUnmount = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Unmount", "-DriveLetter", "W", "-InstallerPath", $dummyPkg, "-ExpectedSha256", $dummySha, "-CleanReinstall")
        Assert-Equal $rCrUnmount.ExitCode 1 "-CleanReinstall on Unmount must fail"
        Assert-True ($rCrUnmount.Output -match '-CleanReinstall cannot be used with action') "Unexpected msg: $($rCrUnmount.Output)"

        $rCrDef = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "SetDefenderExclusion", "-DriveLetter", "W", "-SetDefenderExclusion", "1", "-InstallerPath", $dummyPkg, "-ExpectedSha256", $dummySha, "-CleanReinstall")
        Assert-Equal $rCrDef.ExitCode 1 "-CleanReinstall on SetDefenderExclusion must fail"

        $rMountInstNoClean = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-InstallerPath", $dummyPkg, "-ExpectedSha256", $dummySha)
        Assert-Equal $rMountInstNoClean.ExitCode 1 "-InstallerPath on Mount without -CleanReinstall must fail"
        Assert-True ($rMountInstNoClean.Output -match 'Mount/UninstallAll with -CleanReinstall') "Unexpected msg: $($rMountInstNoClean.Output)"

        $rCrWithRef = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-InstallerPath", $dummyPkg, "-ExpectedSha256", $dummySha, "-CleanReinstall", "-RefreshTrustedAimHashes", "-ExpectedInstalledDigest", ("a" * 64))
        Assert-Equal $rCrWithRef.ExitCode 1 "-CleanReinstall combined with -RefreshTrustedAimHashes must fail"

        $purgeRoot = Join-Path $testRoot "purge_root"
        $purgeSub = Join-Path $purgeRoot "sub"
        $outsideKeep = Join-Path $testRoot "outside_keep"
        [System.IO.Directory]::CreateDirectory($purgeSub) | Out-Null
        [System.IO.Directory]::CreateDirectory($outsideKeep) | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $purgeRoot "top.dll"), "evil-dll")
        $roF = Join-Path $purgeSub "ro.exe"
        [System.IO.File]::WriteAllText($roF, "ro")
        [System.IO.File]::SetAttributes($roF, [System.IO.FileAttributes]::ReadOnly)
        [System.IO.File]::WriteAllText((Join-Path $outsideKeep "sentinel.txt"), "keep")
        $childJunc = Join-Path $purgeRoot "junc_link"
        $null = & cmd /c mklink /J "`"$childJunc`"" "`"$outsideKeep`""
        Assert-Equal $LASTEXITCODE 0 "mklink /J failed"
        Clear-DirectoryContentsReparseSafe -Path $purgeRoot
        Assert-Equal ([System.IO.Directory]::GetFileSystemEntries($purgeRoot).Count) 0 "purge_root must be empty after Clear-DirectoryContentsReparseSafe"
        Assert-True ([System.IO.File]::Exists((Join-Path $outsideKeep "sentinel.txt"))) "Junction target sentinel must be preserved"

        $reparseRoot = Join-Path $testRoot "reparse_root"
        $null = & cmd /c mklink /J "`"$reparseRoot`"" "`"$outsideKeep`""
        try {
            Assert-Throws { Clear-DirectoryContentsReparseSafe -Path $reparseRoot } "ReparsePoint|reparse point" "Clear-DirectoryContentsReparseSafe must reject reparse-point root"
        }
        finally {
            [System.IO.Directory]::Delete($reparseRoot, $false)
        }

        $aimSeedDir = Join-Path $testRoot "fake_aim_autoseed"
        $drvSeedDir = Join-Path $testRoot "fake_drivers_autoseed"
        [System.IO.Directory]::CreateDirectory($aimSeedDir) | Out-Null
        [System.IO.Directory]::CreateDirectory($drvSeedDir) | Out-Null
        $drvSeedFile = Join-Path $drvSeedDir "phdskmnt.sys"
        foreach ($fName in @('aim_ll.exe', 'aim_cli.exe', 'aimapi.dll', 'RamDiskUI.exe', 'RamDyn.exe', 'config.exe')) {
            [System.IO.File]::WriteAllText((Join-Path $aimSeedDir $fName), "seed-$fName")
        }
        [System.IO.File]::WriteAllText($drvSeedFile, "seed-drv")

        $hkcuSeed = "Software\CachedRamBuildTest_" + [Guid]::NewGuid().ToString("N")
        try {
            $testFreeLtr = @(Get-FreeTestDriveLetters -Count 1 -ExcludeLetters @($script:substDrive))[0]
            $seedChild = Invoke-ProvisionerDotSourcedChild @"
function Test-AimAuthenticodeSubject { param([string]`$FilePath, [string]`$ExpectedCommonName) }
`$aimDir = '$aimSeedDir'
`$drvFile = '$drvSeedFile'
`$hive = [Microsoft.Win32.RegistryHive]::CurrentUser
`$trustSub = '$hkcuSeed\TrustedAimDigests'
`$uninstSub = '$hkcuSeed\Uninstall'
`$snap = Get-InstalledAimBinarySnapshot -AimInstallDir `$aimDir -DriverPath `$drvFile

# Build multi-version synthetic catalog where defaultVersion is 20260701 (different hashes) and historical 20260501 matches `$snap
`$otherFiles = @{}
foreach (`$k in `$snap.Files.Keys) { `$otherFiles[`$k] = ('1' * 64) }
`$synthMultiCat = ConvertTo-NormalizedTrustedAimCatalog -RawCatalog @{
    schemaVersion  = 1
    catalogVersion = 5
    defaultVersion = '20260701'
    releases       = @{
        '20260701' = @{
            url            = 'https://downloads.sourceforge.net/project/aim-toolkit/20260701/AIMtk.zip'
            bytes          = 999999
            archiveSha256  = ('A' * 64)
            installedFiles = `$otherFiles
        }
        '20260501' = @{
            url            = 'https://downloads.sourceforge.net/project/aim-toolkit/20260501/AIMtk.zip'
            bytes          = 888888
            archiveSha256  = ('B' * 64)
            installedFiles = `$snap.Files
        }
    }
}

# Unrecorded + exact match to non-default 20260501 (and no Uninstall DisplayVersion) -> auto-seeds with matchedRelease.version & archiveSha256
`$outLines = Assert-InstalledAimTrusted -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$trustSub -UninstallSubKey `$uninstSub -Catalog `$synthMultiCat -SkipServiceCheck
`$rec = Read-TrustedAimDigests -RegistryHive `$hive -RegistrySubKey `$trustSub
if (`$null -eq `$rec -or `$rec.TrustSource -ne 'pinned-install' -or `$rec.ManifestSha256 -ne `$snap.ManifestSha256) {
    throw 'Auto-seed did not populate pinned-install HKCU trust record'
}
if (`$rec.DisplayVersion -ne '20260501' -or `$rec.InstallerSha256 -ne ('B' * 64)) {
    throw "Auto-seed must record matchedRelease.version ('20260501') and archiveSha256 ('B'*64), got DisplayVersion='`$(`$rec.DisplayVersion)' InstallerSha256='`$(`$rec.InstallerSha256)'"
}

# Remove record, tamper one binary -> must throw AIM_TRUST_UNRECORDED (never auto-seed mismatch)
Remove-TrustedAimDigests -RegistryHive `$hive -RegistrySubKey `$trustSub
[System.IO.File]::WriteAllText((Join-Path `$aimDir 'RamDyn.exe'), 'tampered')
`$threwBad = `$false
try {
    Assert-InstalledAimTrusted -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$trustSub -UninstallSubKey `$uninstSub -Catalog `$synthMultiCat -SkipServiceCheck
} catch { `$threwBad = `$_.Exception.Message -match 'AIM_TRUST_UNRECORDED' }
if (-not `$threwBad) { throw 'Mismatched unrecorded install must throw AIM_TRUST_UNRECORDED' }

`$stageExt = Join-Path '$testRoot' 'staged_teardown_ext'
[System.IO.Directory]::CreateDirectory(`$stageExt) | Out-Null
[System.IO.File]::WriteAllText((Join-Path `$stageExt 'aim_ll.exe'), 'MZ-staged')
`$aimTkSub = '$hkcuSeed\AIM-tk'
Write-AimDriveRegistryKeys -DriveLetter 'R' -SizeGB 4 -Dynamic 1 -BlockSizeExp 17 -Label 'CRB' -RegistryHive `$hive -RegistrySubKey `$aimTkSub | Out-Null
Write-AimDriveRegistryKeys -DriveLetter 'S' -SizeGB 2 -Dynamic 1 -BlockSizeExp 17 -Label 'EXT' -RegistryHive `$hive -RegistrySubKey `$aimTkSub | Out-Null
`$akSeed = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$aimTkSub, `$true)
`$akSeed.SetValue('DriverVersion', '20251022', [Microsoft.Win32.RegistryValueKind]::String)
`$akSeed.Close()
`$fakePkg = [pscustomobject]@{ StageDir = `$stageExt; ExtractDir = `$stageExt }
if (-not (Get-Command Get-CimAimDisks).Parameters.ContainsKey('ExcludeDriveUpper')) { throw 'Get-CimAimDisks must declare -ExcludeDriveUpper' }
if (-not (Get-Command Get-RamDynProcessDisks).Parameters.ContainsKey('ExcludeDriveUpper')) { throw 'Get-RamDynProcessDisks must declare -ExcludeDriveUpper' }
`$script:nativeCalls = New-Object System.Collections.Generic.List[string]
function Invoke-NativeProcess {
    param([string]`$FilePath, [string[]]`$Arguments, [string]`$WorkingDirectory='', [int]`$TimeoutMs=0)
    `$script:nativeCalls.Add(`$FilePath)
    return [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
}
function Get-CimAimDisks { param([string]`$ExcludeDriveUpper='') return @() }
function Get-RamDynProcessDisks { param([string]`$ExcludeDriveUpper='') return @() }
function Get-Service { param([string]`$Name, [string]`$ErrorAction='') return `$null }

Invoke-StagedCleanAimTeardown -StagedPackage `$fakePkg -ScExe 'sc.exe' -PreserveExternalAimConfig -CleanupDriveLetter 'R' -AimInstallDir `$aimDir -RegistryHive `$hive -TrustedRegistrySubKey `$trustSub -AimRegistrySubKey `$aimTkSub -UninstallSubKey `$uninstSub -DriverUnloadRetryDelayMs 0
foreach (`$cp in `$script:nativeCalls) {
    if (`$cp.StartsWith(`$aimDir, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Invoke-StagedCleanAimTeardown executed on-disk binary: `$cp"
    }
}
if (([System.IO.Directory]::GetFileSystemEntries(`$aimDir)).Count -ne 0) { throw 'AimInstallDir was not purged by staged teardown' }
`$ak = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$aimTkSub, `$false)
if (`$null -eq `$ak -or `$null -ne `$ak.GetValue('R_DriveSize', `$null) -or `$null -eq `$ak.GetValue('S_DriveSize', `$null)) {
    throw 'PreserveExternalAimConfig did not preserve S_* while removing R_*'
}
if (`$null -ne `$ak.GetValue('DriverVersion', `$null)) {
    `$ak.Close()
    throw 'PreserveExternalAimConfig must remove AIM-tk\DriverVersion so config.exe performs a clean reinstall'
}
`$ak.Close()
`$ukCheck = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$uninstSub, `$false)
if (`$null -ne `$ukCheck) {
    `$ukCheck.Close()
    throw 'PreserveExternalAimConfig must delete Uninstall\AIM-tk so config.exe performs a clean reinstall'
}

Invoke-StagedCleanAimTeardown -StagedPackage `$fakePkg -ScExe 'sc.exe' -AimInstallDir `$aimDir -RegistryHive `$hive -TrustedRegistrySubKey `$trustSub -AimRegistrySubKey `$aimTkSub -UninstallSubKey `$uninstSub -DriverUnloadRetryDelayMs 0
`$ak2 = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$aimTkSub, `$false)
if (`$null -ne `$ak2) { `$ak2.Close(); throw 'Full clean teardown must remove AIM-tk key' }

`$testFreeLtr = '$testFreeLtr'
function Get-CimInstance { param([string]`$ClassName='', [string]`$Filter='', [string]`$ErrorAction='') return @() }
`$script:dismountArgs = New-Object System.Collections.Generic.List[string]
function Invoke-NativeProcess {
    param([string]`$FilePath, [string[]]`$Arguments, [string]`$WorkingDirectory='', [int]`$TimeoutMs=0)
    `$script:nativeCalls.Add(`$FilePath)
    `$argStr = (`$Arguments -join ' ')
    if (`$argStr -eq '-l') {
        return [pscustomobject]@{ ExitCode = 0; StdOut = "Device number 000000`r`nDevice number 000001`r`n2 devices found.`r`n"; StdErr = '' }
    }
    if (`$argStr -eq '-l -u 000000') {
        return [pscustomobject]@{ ExitCode = 0; StdOut = "  Mounted at `${testFreeLtr}:\`r`n"; StdErr = '' }
    }
    if (`$argStr -eq '-l -u 000001') {
        return [pscustomobject]@{ ExitCode = 0; StdOut = "No volumes attached.`r`n"; StdErr = '' }
    }
    if (`$argStr -like '-d *') {
        `$script:dismountArgs.Add(`$argStr)
    }
    return [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
}
Invoke-StagedCleanAimTeardown -StagedPackage `$fakePkg -ScExe 'sc.exe' -PreserveExternalAimConfig -AimInstallDir `$aimDir -RegistryHive `$hive -TrustedRegistrySubKey `$trustSub -AimRegistrySubKey `$aimTkSub -UninstallSubKey `$uninstSub
if (`$script:dismountArgs -notcontains "-d -m `${testFreeLtr}:") {
    throw ("Expected -d -m `${testFreeLtr}: in staged teardown dismount args, got: " + (`$script:dismountArgs -join ', '))
}
if (`$script:dismountArgs -notcontains '-d -u 000001') {
    throw ("Expected -d -u 000001 in staged teardown dismount args, got: " + (`$script:dismountArgs -join ', '))
}

`$script:callOrder = New-Object System.Collections.Generic.List[string]
`$script:sawStagedAimList = `$false
`$script:nativeCalls.Clear()
function Expand-VerifiedAimPackage {
    param([string]`$InstallerPath, [string]`$ExpectedSha256, [switch]`$AllowUnpinnedInstaller)
    `$script:callOrder.Add('Expand')
    return [pscustomobject]@{ StageDir = `$stageExt; ExtractDir = `$stageExt; ConfigExe = (Join-Path `$stageExt 'config.exe'); ArchiveSha256 = ('0' * 64) }
}
function Get-OtherAimDisks {
    param([string]`$ExcludeDriveLetter='', [string]`$AimListOutput=`$null)
    `$script:callOrder.Add('GetOther')
    if (`$null -ne `$AimListOutput) { `$script:sawStagedAimList = `$true }
    return @()
}
function Invoke-StagedCleanAimTeardown {
    param([pscustomobject]`$StagedPackage, [string]`$ScExe, [switch]`$Force, [bool]`$PreserveExternalAimConfig=`$false, [string]`$CleanupDriveLetter='')
    `$script:callOrder.Add('Teardown')
}
function Test-AimRebootRequired { param([bool]`$MountSucceeded=`$false) return `$false }
`$InstallerPath = `$stageExt
`$ExpectedSha256 = ('0' * 64)
`$AllowUnpinnedInstaller = `$false
`$CleanReinstall = `$true
`$ForceDismount = `$false
`$DriveLetter = ''
`$OldDriveLetter = 'R'
`$UninstallDriver = `$true
`$rcUninst = Invoke-AimActionUninstallAll -ScExe 'sc.exe' -BoundParams @{ UninstallDriver = `$true } -TestOnlyTrustSource
if (`$rcUninst -ne 0) { throw "Invoke-AimActionUninstallAll clean teardown returned `$rcUninst" }
if (`$script:callOrder.Count -lt 3 -or `$script:callOrder[0] -ne 'Expand' -or `$script:callOrder[1] -ne 'GetOther' -or `$script:callOrder[2] -ne 'Teardown') {
    throw ("Unexpected UninstallAll clean call order: " + (`$script:callOrder -join ' -> '))
}
if (-not `$script:sawStagedAimList) { throw 'Get-OtherAimDisks must receive -AimListOutput from staged aim_ll.exe' }
foreach (`$cp in `$script:nativeCalls) {
    if (`$cp.StartsWith(`$aimDir, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Invoke-AimActionUninstallAll clean teardown executed on-disk binary: `$cp"
    }
}
Write-Output 'CLEAN_REINSTALL_CONTRACT_OK'
"@
            Assert-Equal $seedChild.ExitCode 0 "Clean reinstall contract child failed: $($seedChild.Output)"
            Assert-True ($seedChild.Output -match 'CLEAN_REINSTALL_CONTRACT_OK') "Expected CLEAN_REINSTALL_CONTRACT_OK"

            $retryAndFlagsChild = Invoke-ProvisionerDotSourcedChild @"
`$hive = [Microsoft.Win32.RegistryHive]::CurrentUser
`$trustSub = '$hkcuSeed\TrustedAimDigests'
`$aimTkSub = '$hkcuSeed\AIM-tk'
`$uninstSub = '$hkcuSeed\Uninstall'
`$aimDir = '$aimSeedDir'
`$stageExt = Join-Path '$testRoot' 'staged_retry_ext'
[System.IO.Directory]::CreateDirectory(`$stageExt) | Out-Null
[System.IO.File]::WriteAllText((Join-Path `$stageExt 'aim_ll.exe'), 'MZ-staged-retry')
`$fakePkg = [pscustomobject]@{ StageDir = `$stageExt; ExtractDir = `$stageExt }
`$script:uninstCalls = 0
function Get-CimAimDisks { param([string]`$ExcludeDriveUpper='') return @() }
function Get-RamDynProcessDisks { param([string]`$ExcludeDriveUpper='') return @() }
function Get-Service {
    param([string]`$Name, [string]`$ErrorAction='')
    if (`$Name -eq 'phdskmnt') {
        return [pscustomobject]@{ Name = 'phdskmnt'; Status = [System.ServiceProcess.ServiceControllerStatus]::Stopped }
    }
    return `$null
}
function Invoke-NativeProcess {
    param([string]`$FilePath, [string[]]`$Arguments, [string]`$WorkingDirectory='', [int]`$TimeoutMs=0)
    if ((`$Arguments -join ' ') -eq '--uninstall') {
        `$script:uninstCalls++
        if (`$script:uninstCalls -eq 1) {
            return [pscustomobject]@{ ExitCode = 3; StdOut = '1 device(s) removed.'; StdErr = 'Access denied' }
        }
    }
    return [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
}
`$retryWarns = @()
Invoke-StagedCleanAimTeardown -StagedPackage `$fakePkg -ScExe 'sc.exe' -PreserveExternalAimConfig -AimInstallDir `$aimDir -RegistryHive `$hive -TrustedRegistrySubKey `$trustSub -AimRegistrySubKey `$aimTkSub -UninstallSubKey `$uninstSub -DriverUnloadRetryDelayMs 0 -WarningVariable retryWarns 3>`$null
if (`$script:uninstCalls -ne 2) { throw "Expected 2 --uninstall calls on exit-3 retry, got `$script:uninstCalls" }
if (`$retryWarns.Count -ne 0) { throw "Expected zero warnings when --uninstall retry succeeds, got: `$(`$retryWarns -join '; ')" }

`$script:capturedCfgArgs = @()
function Invoke-NativeProcess {
    param([string]`$FilePath, [string[]]`$Arguments, [string]`$WorkingDirectory='', [int]`$TimeoutMs=0)
    if (`$FilePath -like '*config.exe') {
        `$script:capturedCfgArgs = @(`$Arguments)
    }
    return [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
}
function Test-InstalledAimAuthenticode {}
function Initialize-AimTkRdService {}
function Get-InstalledAimBinarySnapshot { return [pscustomobject]@{ Files = @{}; ManifestSha256 = ('0' * 64) } }
function Write-TrustedAimDigests { param(`$Snapshot, [string]`$DisplayVersion, [string]`$TrustSource, [string]`$InstallerSha256, `$RegistryHive, [string]`$RegistrySubKey) }
`$ukRecreate = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey(`$uninstSub, `$true)
`$ukRecreate.SetValue('DisplayVersion', '20260420', [Microsoft.Win32.RegistryValueKind]::String)
`$ukRecreate.Close()
`$cfgPkgDir = Join-Path '$testRoot' 'cfg_args_stage'
[System.IO.Directory]::CreateDirectory(`$cfgPkgDir) | Out-Null
`$cfgPkg = [pscustomobject]@{ StageDir = `$cfgPkgDir; ExtractDir = `$cfgPkgDir; ConfigExe = (Join-Path `$cfgPkgDir 'config.exe'); ArchiveSha256 = ('1' * 64) }
Invoke-VerifiedAimInstaller -StagedPackage `$cfgPkg -RegistryHive `$hive -TrustedRegistrySubKey `$trustSub -UninstallSubKey `$uninstSub
foreach (`$reqFlag in @('/fullsilent', '/ramdiskui:1', '/mountimg:1', '/shortcuts_desktop:0', '/menu_entries:0')) {
    if (`$script:capturedCfgArgs -notcontains `$reqFlag) {
        throw "Invoke-VerifiedAimInstaller missing required config.exe flag '`$reqFlag' (got: `$(`$script:capturedCfgArgs -join ' '))"
    }
}

# Post-install mismatch against matched release fails closed with AIM_PINNED_POST_INSTALL_MISMATCH
`$matchedMockRel = [pscustomobject]@{
    version        = '20260501'
    archiveSha256  = ('C' * 64)
    installedFiles = @{ 'aim_ll.exe' = ('9' * 64) }
    manifestSha256 = ('8' * 64)
}
`$cfgPkgPinned = [pscustomobject]@{ StageDir = `$cfgPkgDir; ExtractDir = `$cfgPkgDir; ConfigExe = (Join-Path `$cfgPkgDir 'config.exe'); ArchiveSha256 = ('C' * 64); MatchedRelease = `$matchedMockRel }
[System.IO.Directory]::CreateDirectory(`$cfgPkgDir) | Out-Null
`$threwPostMis = `$false
try {
    Invoke-VerifiedAimInstaller -StagedPackage `$cfgPkgPinned -RegistryHive `$hive -TrustedRegistrySubKey `$trustSub -UninstallSubKey `$uninstSub
} catch { `$threwPostMis = `$_.Exception.Message -match 'AIM_PINNED_POST_INSTALL_MISMATCH' }
if (-not `$threwPostMis) { throw 'Expected AIM_PINNED_POST_INSTALL_MISMATCH when post-install snapshot mismatches matchedRelease' }
Write-Output 'RETRY_AND_FLAGS_OK'
"@
            Assert-Equal $retryAndFlagsChild.ExitCode 0 "Retry and component flags child failed: $($retryAndFlagsChild.Output)"
            Assert-True ($retryAndFlagsChild.Output -match 'RETRY_AND_FLAGS_OK') "Expected RETRY_AND_FLAGS_OK"
        }
        finally {
            try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($hkcuSeed, $false) } catch {}
        }
        }
        finally {
            Reset-TestSubstBackingDir -BackingPath $script:substBacking
        }
    }

    Assert-Test "14. R2 Clean Uninstall pnputil fallback (localized), sc delete phdskmnt, empty dir cleanup & *.old PFRO filter" {
        $zhPnputilOut = @"
Microsoft PnP 工具

发布名称:     oem12.inf
原始名称:     otherdrv.inf
驱动程序包提供程序:   Contoso

发布名称:     oem42.inf
原始名称:     phdskmnt.inf
驱动程序包提供程序:   Arsenal Consulting, Inc.
类:           SCSIAdapter

发布名称:     OEM42.INF
原始名称:     PHDSKMNT.INF

发布名称:     oem99.inf
原始名称:     unrelated.inf
"@
        $parsedOems = @(Get-PhdskmntOemInfNames -PnputilOutput $zhPnputilOut)
        Assert-Equal $parsedOems.Count 1 "Expected exactly 1 deduplicated oem#.inf, got $($parsedOems -join ', ')"
        Assert-Equal $parsedOems[0] 'oem42.inf' "Expected oem42.inf"
        Assert-Equal (@(Get-PhdskmntOemInfNames -PnputilOutput '')).Count 0 "Empty pnputil output yields empty array"

        Assert-Equal (Test-PfroHasAimRebootTrigger -PendingFileRenameOperations @('*1\??\C:\Program Files\AIM Toolkit\RamDyn.old', '')) $false "RamDyn.old + empty dst must be ignored"
        Assert-Equal (Test-PfroHasAimRebootTrigger -PendingFileRenameOperations @('\??\C:\Program Files\AIM Toolkit\RamDiskUI.old', '')) $false "Any *.old + empty dst in AIM Toolkit must be ignored"
        Assert-Equal (Test-PfroHasAimRebootTrigger -PendingFileRenameOperations @('\??\C:\Program Files\AIM Toolkit\RamDyn.old', '', '\??\C:\Temp\x.tmp', '')) $false "Multiple benign pairs must be ignored"
        Assert-Equal (Test-PfroHasAimRebootTrigger -PendingFileRenameOperations @('\??\C:\Program Files\AIM Toolkit\RamDyn.old', '\??\C:\Program Files\AIM Toolkit\RamDyn.exe')) $true "*.old with non-empty dst must trigger"
        Assert-Equal (Test-PfroHasAimRebootTrigger -PendingFileRenameOperations @('\??\C:\Temp\foo.old', '\??\C:\Program Files\AIM Toolkit\RamDyn.old')) $true "Non-empty dst targeting AIM Toolkit must trigger"
        Assert-Equal (Test-PfroHasAimRebootTrigger -PendingFileRenameOperations @('\??\C:\Program Files\AIM Toolkit\aim_ll.exe', '')) $true "aim_ll.exe PFRO must trigger"
        Assert-Equal (Test-PfroHasAimRebootTrigger -PendingFileRenameOperations @('\??\C:\Windows\System32\drivers\phdskmnt.sys', '')) $true "phdskmnt.sys PFRO must trigger"
        Assert-Equal (Test-PfroHasAimRebootTrigger -PendingFileRenameOperations @('\??\C:\Program Files\AIM Toolkit\RamDyn.old')) $true "Odd trailing element must trigger conservatively"
        Assert-Equal (Test-AimRebootRequired -MountSucceeded:$true -PendingFileRenameOperations @('*1\??\C:\Program Files\AIM Toolkit\RamDyn.old', '')) $false "Test-AimRebootRequired ignores RamDyn.old delete pair"

        $r2Hkcu = "Software\CachedRamBuildTest_" + [Guid]::NewGuid().ToString("N")
        try {
            $r2Child = Invoke-ProvisionerDotSourcedChild @"
`$hive = [Microsoft.Win32.RegistryHive]::CurrentUser
`$trustSub = '$r2Hkcu\TrustedAimDigests'
`$aimTkSub = '$r2Hkcu\AIM-tk'
`$uninstSub = '$r2Hkcu\Uninstall'
`$stageExt = Join-Path '$testRoot' 'r2_stage'
`$aimDirDelete = Join-Path '$testRoot' 'r2_aim_delete'
`$aimDirPreserve = Join-Path '$testRoot' 'r2_aim_preserve'
[System.IO.Directory]::CreateDirectory(`$stageExt) | Out-Null
[System.IO.Directory]::CreateDirectory(`$aimDirDelete) | Out-Null
[System.IO.Directory]::CreateDirectory(`$aimDirPreserve) | Out-Null
[System.IO.File]::WriteAllText((Join-Path `$stageExt 'aim_ll.exe'), 'MZ-staged')
[System.IO.File]::WriteAllText((Join-Path `$aimDirDelete 'phdskmnt.sys'), 'locked')
[System.IO.File]::WriteAllText((Join-Path `$aimDirPreserve 'phdskmnt.sys'), 'locked')
`$fakePkg = [pscustomobject]@{ StageDir = `$stageExt; ExtractDir = `$stageExt }

`$script:pnpDeletes = New-Object System.Collections.Generic.List[string]
`$script:scDeletes = New-Object System.Collections.Generic.List[string]
function Get-CimAimDisks { param([string]`$ExcludeDriveUpper='') return @() }
function Get-RamDynProcessDisks { param([string]`$ExcludeDriveUpper='') return @() }
function Get-Service {
    param([string]`$Name, [string]`$ErrorAction='')
    if (`$Name -eq 'phdskmnt') {
        return [pscustomobject]@{ Name = 'phdskmnt'; Status = [System.ServiceProcess.ServiceControllerStatus]::Stopped }
    }
    return `$null
}
function Invoke-NativeProcess {
    param([string]`$FilePath, [string[]]`$Arguments, [string]`$WorkingDirectory='', [int]`$TimeoutMs=0)
    `$argStr = (`$Arguments -join ' ')
    if (`$FilePath -like '*aim_ll.exe' -and `$argStr -eq '--uninstall') {
        return [pscustomobject]@{ ExitCode = 3; StdOut = '1 device(s) removed.'; StdErr = 'Access Denied' }
    }
    if (`$FilePath -like '*pnputil.exe' -and `$argStr -eq '/enum-drivers') {
        return [pscustomobject]@{ ExitCode = 0; StdOut = "发布名称: oem77.inf`r`n原始名称: phdskmnt.inf`r`n"; StdErr = '' }
    }
    if (`$FilePath -like '*pnputil.exe' -and `$Arguments[0] -eq '/delete-driver') {
        `$script:pnpDeletes.Add(`$argStr)
        return [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
    }
    if (`$FilePath -like '*sc.exe' -and `$Arguments[0] -eq 'delete') {
        `$script:scDeletes.Add(`$Arguments[1])
        return [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
    }
    return [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
}

`$w = @()
Invoke-StagedCleanAimTeardown -StagedPackage `$fakePkg -ScExe 'sc.exe' -PreserveExternalAimConfig:`$false -AimInstallDir `$aimDirDelete -RegistryHive `$hive -TrustedRegistrySubKey `$trustSub -AimRegistrySubKey `$aimTkSub -UninstallSubKey `$uninstSub -DriverUnloadRetryDelayMs 0 -WarningVariable w 3>`$null
if (`$script:pnpDeletes -notcontains '/delete-driver oem77.inf /uninstall /force') { throw "Missing pnputil /delete-driver fallback: `$(`$script:pnpDeletes -join '; ')" }
if (`$script:scDeletes -notcontains 'phdskmnt') { throw "Missing sc.exe delete phdskmnt: `$(`$script:scDeletes -join '; ')" }
if ([System.IO.Directory]::Exists(`$aimDirDelete)) { throw 'Empty AimInstallDir must be deleted when -PreserveExternalAimConfig:false' }

Invoke-StagedCleanAimTeardown -StagedPackage `$fakePkg -ScExe 'sc.exe' -PreserveExternalAimConfig:`$true -AimInstallDir `$aimDirPreserve -RegistryHive `$hive -TrustedRegistrySubKey `$trustSub -AimRegistrySubKey `$aimTkSub -UninstallSubKey `$uninstSub -DriverUnloadRetryDelayMs 0 -WarningVariable w 3>`$null
if (-not [System.IO.Directory]::Exists(`$aimDirPreserve)) { throw 'AimInstallDir directory must remain when -PreserveExternalAimConfig:true' }
if (([System.IO.Directory]::GetFileSystemEntries(`$aimDirPreserve)).Count -ne 0) { throw 'AimInstallDir contents must be cleared' }

`$script:pnpDeletes.Clear()
function Get-Service { param([string]`$Name, [string]`$ErrorAction='') return `$null }
Invoke-StagedCleanAimTeardown -StagedPackage `$fakePkg -ScExe 'sc.exe' -PreserveExternalAimConfig:`$false -AimInstallDir `$aimDirPreserve -RegistryHive `$hive -TrustedRegistrySubKey `$trustSub -AimRegistrySubKey `$aimTkSub -UninstallSubKey `$uninstSub -DriverUnloadRetryDelayMs 0
if (`$script:pnpDeletes -notcontains '/delete-driver oem77.inf /uninstall /force') { throw 'pnputil cleanup must run unconditionally even when phdskmnt service is missing' }
Write-Output 'R2_CLEAN_UNINSTALL_OK'
"@
            Assert-Equal $r2Child.ExitCode 0 "R2 clean uninstall child failed: $($r2Child.Output)"
            Assert-True ($r2Child.Output -match 'R2_CLEAN_UNINSTALL_OK') "Expected R2_CLEAN_UNINSTALL_OK"
        }
        finally {
            try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($r2Hkcu, $false) } catch {}
        }
    }

    Assert-Test "15. R3 Provisioner SetVolumeLabel & MoveDriveLetter (REBOOT_REQUIRED guard, robocopy, dismount rollback)" {
        Reset-TestSubstBackingDir -BackingPath $script:substBacking
        try {
            $dummyPkg = Join-Path $testRoot "r3_dummy.zip"
        [System.IO.File]::WriteAllText($dummyPkg, "zip")
        $dummySha = (Get-FileSha256Hex -FilePath $dummyPkg).ToLowerInvariant()
        $dig64 = ("a" * 64)

        $rLblRef = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "SetVolumeLabel", "-DriveLetter", "W", "-Label", "NEWLBL", "-RefreshTrustedAimHashes", "-ExpectedInstalledDigest", $dig64)
        Assert-Equal $rLblRef.ExitCode 1 "SetVolumeLabel must reject -RefreshTrustedAimHashes"
        $rLblInst = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "SetVolumeLabel", "-DriveLetter", "W", "-Label", "NEWLBL", "-InstallerPath", $dummyPkg, "-ExpectedSha256", $dummySha)
        Assert-Equal $rLblInst.ExitCode 1 "SetVolumeLabel must reject -InstallerPath"
        $rMoveSame = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "MoveDriveLetter", "-DriveLetter", "W", "-OldDriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3")
        Assert-Equal $rMoveSame.ExitCode 1 "MoveDriveLetter with same Old/New drive letter must fail"
        $rMoveBadTmp = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "MoveDriveLetter", "-DriveLetter", "W", "-OldDriveLetter", "Y", "-UserSid", "S-1-5-21-1-2-3", "-TempRelPath", "..\escape")
        Assert-Equal $rMoveBadTmp.ExitCode 1 "MoveDriveLetter must reject unsafe -TempRelPath"

        $r3SecondBacking = Join-Path $testRoot "r3_second_subst"
        [System.IO.Directory]::CreateDirectory($r3SecondBacking) | Out-Null
        $r3SecondDrive = ''
        $r3SecondMapped = $false
        $r3Hkcu = "Software\CachedRamBuildTest_" + [Guid]::NewGuid().ToString("N")
        try {
            $r3SecondDrive = New-TestSubstDrive -BackingPath $r3SecondBacking -ExcludeLetters @($script:substDrive)
            $r3SecondMapped = $true
            $r3Child = Invoke-ProvisionerDotSourcedChild @"
`$hive = [Microsoft.Win32.RegistryHive]::CurrentUser
`$aimTkSub = '$r3Hkcu\AIM-tk'
Write-AimDriveRegistryKeys -DriveLetter 'R' -SizeGB 4 -Dynamic 1 -BlockSizeExp 17 -Label 'OLDLBL' -RegistryHive `$hive -RegistrySubKey `$aimTkSub | Out-Null
`$ak = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$aimTkSub, `$true)
`$ak.SetValue('WantedDrive', 82, [Microsoft.Win32.RegistryValueKind]::DWord)
`$ak.SetValue('Label', 'OLDLBL', [Microsoft.Win32.RegistryValueKind]::String)
`$ak.Close()

function Test-AimLlSigned { }
function Assert-InstalledAimTrusted { throw 'TRUST_MUST_NOT_RUN_FOR_SETVOLUMELABEL' }
function Test-ActiveAimVolume { param([string]`$DriveLetter) return `$false }
function Test-ManagedAimDriveRegistry { param([string]`$DriveLetter, `$RegistryHive=`$null, [string]`$RegistrySubKey='') return `$false }

`$DriveLetter = 'R'
`$Label = 'UNMANAGED'
`$refusedUnm = `$false
try {
    Invoke-AimActionSetVolumeLabel -RegistryHive `$hive -RegistrySubKey `$aimTkSub | Out-Null
} catch { `$refusedUnm = `$_.Exception.Message -match 'not an active or managed' }
if (-not `$refusedUnm) { throw 'SetVolumeLabel must refuse unmanaged/inactive drive' }

function Test-ManagedAimDriveRegistry { param([string]`$DriveLetter, `$RegistryHive=`$null, [string]`$RegistrySubKey='') return (`$DriveLetter -eq 'R') }
`$script:setVolCalled = `$false
function Set-Volume { param([string]`$DriveLetter, [string]`$NewFileSystemLabel, [string]`$ErrorAction='') `$script:setVolCalled = `$true }
`$DriveLetter = 'R'
`$Label = 'NEWLBL'
`$rcLbl = Invoke-AimActionSetVolumeLabel -RegistryHive `$hive -RegistrySubKey `$aimTkSub
if (`$rcLbl -ne 0) { throw "SetVolumeLabel returned `$rcLbl" }
`$ak2 = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey(`$aimTkSub, `$false)
if (`$ak2.GetValue('R_Label') -ne 'NEWLBL' -or `$ak2.GetValue('Label') -ne 'NEWLBL') {
    `$ak2.Close(); throw 'SetVolumeLabel did not update R_Label and matching unprefixed Label'
}
`$ak2.Close()

`$DriveLetter = '$($script:substDrive)'
`$Label = 'MOUNTED_LBL'
function Test-ActiveAimVolume { param([string]`$DriveLetter) return (`$DriveLetter -eq '$($script:substDrive)') }
`$rcLbl2 = Invoke-AimActionSetVolumeLabel -RegistryHive `$hive -RegistrySubKey `$aimTkSub
if (-not `$script:setVolCalled) { throw 'SetVolumeLabel did not call Set-Volume for mounted drive' }

`$script:ensureSvcCalls = 0
function Assert-StaticCommitHeadroom { param([int]`$SizeGB, [int]`$Dynamic) throw 'MUST_SKIP_HEADROOM' }
function Assert-InstalledAimTrusted { param([switch]`$RefreshTrustedAimHashes, [string]`$ExpectedInstalledDigest='') throw 'MUST_SKIP_TRUST' }
function Assert-DriveUnoccupied { param([string]`$DriveLetter, [string]`$MessagePrefix='') throw 'MUST_SKIP_UNOCCUPIED' }
function Initialize-AimTkRdService { `$script:ensureSvcCalls++ }
function Set-CrbDirectoryAdminOnlyAcl { param([string]`$Path) }
function Set-RamDiskSteadyStateAcl { param([string]`$DriveLetter, [string]`$TempRelPath='') }
function Test-RamDiskSteadyStateAcl { param([string]`$RootPath, [string]`$TempRelPath='', [switch]`$RequireLayoutDirs, [switch]`$SkipOwnerCheck) return [ordered]@{ compliant = `$true; reasons = @(); checkedPaths = @() } }
function Write-AimDriveRegistryKeys { param(`$DriveLetter, `$SizeGB, `$Dynamic, `$BlockSizeExp, `$Label) return @() }
function Get-Service { param([string]`$Name, [string]`$ErrorAction='') if (`$Name -eq 'AIMtkRD') { return [pscustomobject]@{ Status = [System.ServiceProcess.ServiceControllerStatus]::Stopped } }; return `$null }
function Start-Service { param([string]`$Name, [string]`$ErrorAction='') }
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$true }
[Console]::Out.WriteLine('---REAL_SKIP_CHECKS_BEGIN---')
`$rcRealSkip = Invoke-MountAimVolume -DriveLetter '$r3SecondDrive' -SizeGB 4 -Dynamic 1 -BlockSizeExp 17 -Label 'MOVED' -UserSid 'S-1-5-21-1-2-3' -WaitTimeoutSec 5 -DefenderExclusionFlag 0 -SkipPreMountChecks -SuppressStatusLine
[Console]::Out.WriteLine('---REAL_SKIP_CHECKS_END---')
if (`$rcRealSkip -ne 0 -or `$script:ensureSvcCalls -ne 1) {
    throw "Real Invoke-MountAimVolume -SkipPreMountChecks failed (rc=`$rcRealSkip, ensureSvc=`$script:ensureSvcCalls)"
}

`$script:robocopyCalls = New-Object System.Collections.Generic.List[string]
`$script:dismountCalls = New-Object System.Collections.Generic.List[string]
`$script:trustCalls = 0
function Assert-InstalledAimTrusted { param([switch]`$RefreshTrustedAimHashes, [string]`$ExpectedInstalledDigest='') `$script:trustCalls++ }
function Assert-StaticCommitHeadroom { param([int]`$SizeGB, [int]`$Dynamic) }
function Assert-DriveUnoccupied { param([string]`$DriveLetter, [string]`$MessagePrefix='') }
function Invoke-MountAimVolume {
    param(`$DriveLetter, `$SizeGB, `$Dynamic, `$BlockSizeExp, `$Label, `$UserSid, `$WaitTimeoutSec, `$DefenderExclusionFlag, [switch]`$RefreshTrustedAimHashes, `$ExpectedInstalledDigest='', [switch]`$SkipPreMountChecks, [switch]`$SuppressStatusLine, [switch]`$AdminOnly, [string]`$TempRelPath='')
    if (-not `$SkipPreMountChecks) { Assert-InstalledAimTrusted }
    if (-not `$SuppressStatusLine) { [Console]::Out.WriteLine("[cached-ram-build] STATUS=OK DRIVE=`${DriveLetter}:") }
    return 0
}
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$true }
function Test-VolumeHasUserData { param([string]`$DriveLetter, [string]`$TempRelPath='') return `$true }
function Invoke-RobocopyMirror { param([string]`$SourceDir, [string]`$DestDir, [string[]]`$ExcludeDirs=@(), [switch]`$CopySecurity) `$script:robocopyCalls.Add("`$SourceDir->`$DestDir") }
function Invoke-DismountAimVolume { param([string]`$DriveLetter, [switch]`$Force) `$script:dismountCalls.Add(`$DriveLetter) }

`$Action = 'MoveDriveLetter'
`$OldDriveLetter = '$($script:substDrive)'
`$DriveLetter = '$r3SecondDrive'
`$Label = 'MOVED'
`$SizeGB = 4
`$Dynamic = 1
`$BlockSizeExp = 17
`$UserSid = 'S-1-5-21-1-2-3'
`$TempRelPath = 'sub\temp'
`$SetDefenderExclusion = 0
`$rcMoveReb = Invoke-AimActionMoveDriveLetter
if (`$rcMoveReb -ne 0 -or `$script:robocopyCalls.Count -ne 0 -or `$script:dismountCalls.Count -ne 0) {
    throw 'MoveDriveLetter REBOOT_REQUIRED guard failed: must NOT robocopy or dismount OldDriveLetter'
}
if (`$script:trustCalls -ne 1) {
    throw "MoveDriveLetter REBOOT_REQUIRED must call Assert-InstalledAimTrusted exactly once (got `$script:trustCalls)"
}

`$oldSubstDrive = '$($script:substDrive)'
`$newTargetDrive = '$r3SecondDrive'
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$false }
`$script:trustCalls = 0
`$script:robocopyCalls.Clear()
`$script:dismountCalls.Clear()
[Console]::Out.WriteLine('---MOVE_OK_BEGIN---')
`$rcMoveOk = Invoke-AimActionMoveDriveLetter
[Console]::Out.WriteLine('---MOVE_OK_END---')
if (`$rcMoveOk -ne 0 -or `$script:robocopyCalls.Count -ne 1 -or `$script:dismountCalls.Count -ne 1 -or `$script:dismountCalls[0] -ne `$oldSubstDrive) {
    throw "MoveDriveLetter success path mismatch (rc=`$rcMoveOk, rcCalls=`$(`$script:robocopyCalls.Count), dismounts=`$(`$script:dismountCalls -join ','))"
}
if (`$script:trustCalls -ne 1) {
    throw "MoveDriveLetter success must call Assert-InstalledAimTrusted exactly once (got `$script:trustCalls)"
}

function Invoke-RobocopyMirror { param([string]`$SourceDir, [string]`$DestDir, [string[]]`$ExcludeDirs=@(), [switch]`$CopySecurity) throw 'ROBOCOPY_FAIL' }
`$DriveLetter = `$newTargetDrive
`$OldDriveLetter = `$oldSubstDrive
`$script:dismountCalls.Clear()
`$threwRc = `$false
[Console]::Out.WriteLine('---MOVE_FAIL_BEGIN---')
try { Invoke-AimActionMoveDriveLetter | Out-Null } catch { `$threwRc = `$_.Exception.Message -match 'ROBOCOPY_FAIL' }
if (-not `$threwRc -or (`$script:dismountCalls -notcontains `$newTargetDrive) -or (`$script:dismountCalls -contains `$oldSubstDrive)) {
    throw "MoveDriveLetter robocopy failure must rollback `$newTargetDrive and preserve `$oldSubstDrive (dismounts: `$(`$script:dismountCalls -join ','))"
}

function Test-VolumeHasUserData { param([string]`$DriveLetter, [string]`$TempRelPath='') return `$false }
function Invoke-DismountAimVolume {
    param([string]`$DriveLetter, [switch]`$Force)
    `$script:dismountCalls.Add(`$DriveLetter)
    if (`$DriveLetter -eq `$oldSubstDrive) { throw 'OLD_DISMOUNT_LOCKED' }
}
`$script:dismountCalls.Clear()
`$threwOld = `$false
try { Invoke-AimActionMoveDriveLetter | Out-Null } catch { `$threwOld = `$_.Exception.Message -match 'OLD_DISMOUNT_LOCKED' }
[Console]::Out.WriteLine('---MOVE_FAIL_END---')
if (-not `$threwOld -or (`$script:dismountCalls -notcontains `$oldSubstDrive) -or (`$script:dismountCalls -notcontains `$newTargetDrive)) {
    throw "MoveDriveLetter dismount failure must rollback `$newTargetDrive (dismounts: `$(`$script:dismountCalls -join ','))"
}

Write-Output 'R3_PROVISIONER_OK'
"@
            Assert-Equal $r3Child.ExitCode 0 "R3 child failed: $($r3Child.Output)"
            Assert-True ($r3Child.Output -match 'R3_PROVISIONER_OK') "Expected R3_PROVISIONER_OK"
            Assert-True ($r3Child.Output -match '(?s)---REAL_SKIP_CHECKS_BEGIN---\r?\n(.*?)\r?\n---REAL_SKIP_CHECKS_END---') "Missing REAL_SKIP_CHECKS block"
            Assert-True ($Matches[1] -match 'STATUS=REBOOT_REQUIRED') "-SuppressStatusLine must never suppress STATUS=REBOOT_REQUIRED: $($Matches[1])"
            Assert-True ($r3Child.Output -match '(?s)---MOVE_OK_BEGIN---\r?\n(.*?)\r?\n---MOVE_OK_END---') "Missing MOVE_OK block"
            $moveOkLines = @($Matches[1] -split "`r?`n" | Where-Object { $_ -match 'STATUS=OK' })
            Assert-Equal $moveOkLines.Count 1 "MoveDriveLetter success must emit exactly 1 STATUS=OK (got $($moveOkLines.Count): $($Matches[1]))"
            Assert-True ($moveOkLines[0] -eq "[cached-ram-build] STATUS=OK DRIVE=${r3SecondDrive}: OLD_DRIVE=$($script:substDrive):") "Unexpected MoveDriveLetter STATUS=OK line: $($moveOkLines[0])"
            Assert-True ($r3Child.Output -match '(?s)---MOVE_FAIL_BEGIN---\r?\n(.*?)---MOVE_FAIL_END---') "Missing MOVE_FAIL block"
            $moveFailLines = @($Matches[1] -split "`r?`n" | Where-Object { $_ -match 'STATUS=OK' })
            Assert-Equal $moveFailLines.Count 0 "MoveDriveLetter rollback failures must emit zero STATUS=OK (got: $($moveFailLines -join '; '))"
        }
        finally {
            if ($r3SecondMapped) { Remove-TestSubstDrive -DriveLetter $r3SecondDrive }
            try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($r3Hkcu, $false) } catch {}
        }
        }
        finally {
            Reset-TestSubstBackingDir -BackingPath $script:substBacking
        }
    }

    Assert-Test "16. R4 Unified Migration (Assert-SafeOptionalTempRelPath, Test-VolumeHasUserData, Assert-SafeOnDiskStagingDir, TempRamDisk/OnDisk & STAGED_DATA_PRESERVED)" {
        Reset-TestSubstBackingDir -BackingPath $script:substBacking
        try {
            Assert-Equal (Assert-SafeOptionalTempRelPath -TempRelPath '') '' "Empty TempRelPath"
        Assert-Equal (Assert-SafeOptionalTempRelPath -TempRelPath 'temp') 'temp' "Simple temp"
        Assert-Equal (Assert-SafeOptionalTempRelPath -TempRelPath 'rambuild/temp') 'rambuild\temp' "Normalized slash"
        foreach ($badRel in @('\temp', 'temp\', 'C:\temp', '..\temp', 'a/../b', '.', '-temp', 'sub/-temp', 'a|b', "a`0b")) {
            Assert-Throws { Assert-SafeOptionalTempRelPath -TempRelPath $badRel } "" "TempRelPath '$badRel' must throw"
        }

        $substRoot = "$($script:substDrive):\"
        $subTmp = Join-Path $substRoot "rambuild\temp"
        $subBuilds = Join-Path $substRoot "rambuild\builds"
        [System.IO.Directory]::CreateDirectory($subTmp) | Out-Null
        [System.IO.Directory]::CreateDirectory($subBuilds) | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $subTmp "junk.tmp"), "ignored-temp")
        Assert-Equal (Test-VolumeHasUserData -DriveLetter $script:substDrive -TempRelPath 'rambuild\temp') $false "Files strictly inside TempRelPath + empty skeleton dirs must yield false"

        $userFile = Join-Path $subBuilds "user.txt"
        [System.IO.File]::WriteAllText($userFile, "")
        Assert-Equal (Test-VolumeHasUserData -DriveLetter $script:substDrive -TempRelPath 'rambuild\temp') $true "Even 0-byte user file outside TempRelPath must yield true"
        Remove-Item -LiteralPath $userFile -Force

        $validLeaf = Join-Path $fixedTestRoot "nonexistent_leaf\staging"
        $stVal = Assert-SafeOnDiskStagingDir -StagingDir $validLeaf -OldDriveLetter 'R' -NewDriveLetter 'S'
        Assert-Equal $stVal.DeepestExisting $fixedTestRoot "DeepestExisting mismatch"
        Assert-Throws { Assert-SafeOnDiskStagingDir -StagingDir '' } "" "Empty StagingDir must throw"
        Assert-Throws { Assert-SafeOnDiskStagingDir -StagingDir '\\server\share\stg' } "" "UNC StagingDir must throw"
        Assert-Throws { Assert-SafeOnDiskStagingDir -StagingDir 'C:\a\..\b' } "" "Traversal StagingDir must throw"
        Assert-Throws { Assert-SafeOnDiskStagingDir -StagingDir "$($script:substDrive):\stg" -OldDriveLetter $script:substDrive } "" "StagingDir resolving to OldDriveLetter must throw"
        Assert-Throws { Assert-SafeOnDiskStagingDir -StagingDir "$($script:substDrive):\stg" -NewDriveLetter $script:substDrive } "" "StagingDir resolving to NewDriveLetter must throw"

        # Explicitly verify RAMDisk rejection for OnDisk staging (live RAMDisk temp if active, plus mocked CIM Win32_Volume/MSFT_Disk)
        $testRootDriveLtr = $testRoot.Substring(0, 1).ToUpperInvariant()
        $fixedRootDriveLtr = $fixedTestRoot.Substring(0, 1).ToUpperInvariant()
        $testRootDriveInfo = New-Object System.IO.DriveInfo("${testRootDriveLtr}:\")
        if (($testRootDriveInfo.DriveType -eq [System.IO.DriveType]::Ram) -or
            (([int]$testRootDriveInfo.DriveType) -eq 6) -or
            ((-not [string]::IsNullOrWhiteSpace($env:CRB_TEST_FIXED_TEMP_DIR)) -and ($testRootDriveLtr -ne $fixedRootDriveLtr))) {
            Assert-Throws {
                Assert-SafeOnDiskStagingDir -StagingDir (Join-Path $testRoot "ram_ondisk_rejected")
            } "disallowed drive type|Win32_Volume\.DriveType=6|virtual RAMDisk" "OnDisk staging on live RAMDisk must be rejected"
        }

        $fixedStgProbe = Join-Path $fixedTestRoot "ram_cim_probe"

        $dummyPkg = Join-Path $testRoot "r4_dummy.zip"
        [System.IO.File]::WriteAllText($dummyPkg, "zip")
        $dummySha = (Get-FileSha256Hex -FilePath $dummyPkg).ToLowerInvariant()
        $rTmpWithInst = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Rebuild", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-MigrationMode", "TempRamDisk", "-InstallerPath", $dummyPkg, "-ExpectedSha256", $dummySha)
        Assert-Equal $rTmpWithInst.ExitCode 1 "TempRamDisk with -InstallerPath must fail"
        Assert-True ($rTmpWithInst.Output -match 'TempRamDisk cannot be used when -InstallerPath') "Unexpected TempRamDisk error: $($rTmpWithInst.Output)"

        $rNonRebMode = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-MigrationMode", "OnDisk")
        Assert-Equal $rNonRebMode.ExitCode 1 "-MigrationMode on Mount must fail"
        $rNonRebTmp = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Mount", "-DriveLetter", "W", "-UserSid", "S-1-5-21-1-2-3", "-TempRelPath", "temp")
        Assert-Equal $rNonRebTmp.ExitCode 1 "-TempRelPath on Mount must fail"

        $r4SpareDrive = @(Get-FreeTestDriveLetters -Count 1 -ExcludeLetters @($script:substDrive))[0]
        $r4Child = Invoke-ProvisionerDotSourcedChild @"
`$probePath = '$($fixedStgProbe.Replace("'", "''"))'
`$probeDrive = '$fixedRootDriveLtr'
`$script:cimMode = 'vol6'
function Get-CimInstance {
    param([string]`$Namespace='', [string]`$ClassName='', [string]`$Filter='', [string]`$ErrorAction='')
    if (`$script:cimMode -eq 'vol6' -and `$ClassName -eq 'Win32_Volume') {
        return @([pscustomobject]@{ DriveLetter = "`${probeDrive}:"; DriveType = 6 })
    }
    if (`$script:cimMode -eq 'msft' -and `$ClassName -eq 'MSFT_Partition') {
        return @([pscustomobject]@{ DiskNumber = 99 })
    }
    if (`$script:cimMode -eq 'msft' -and `$ClassName -eq 'MSFT_Disk') {
        return @([pscustomobject]@{ FriendlyName = 'Arsenal Virtual Disk'; Model = 'Virtual'; Manufacturer = 'Arsenal' })
    }
    return @()
}

`$threwVol6 = `$false
try {
    Assert-SafeOnDiskStagingDir -StagingDir `$probePath | Out-Null
} catch {
    `$threwVol6 = `$_.Exception.Message -match 'Win32_Volume\.DriveType=6'
}
if (-not `$threwVol6) { throw 'Assert-SafeOnDiskStagingDir must reject Win32_Volume.DriveType=6' }

`$Action = 'Rebuild'
`$DriveLetter = '$($script:substDrive)'
`$OldDriveLetter = '$($script:substDrive)'
`$Label = 'REB'
`$SizeGB = 4
`$Dynamic = 1
`$BlockSizeExp = 17
`$UserSid = 'S-1-5-21-1-2-3'
`$MigrationMode = 'OnDisk'
`$StagingDir = `$probePath
`$threwRebuildRam = `$false
try {
    Invoke-AimActionRebuild -ScExe 'sc.exe' | Out-Null
} catch {
    `$threwRebuildRam = `$_.Exception.Message -match 'Win32_Volume\.DriveType=6'
}
if (-not `$threwRebuildRam) { throw 'Invoke-AimActionRebuild -MigrationMode OnDisk must reject RAMDisk StagingDir' }
if ([System.IO.Directory]::Exists(`$probePath)) { throw 'Rejected RAMDisk StagingDir must not be created' }

`$script:cimMode = 'msft'
`$threwMsft = `$false
try {
    Assert-SafeOnDiskStagingDir -StagingDir `$probePath | Out-Null
} catch {
    `$threwMsft = `$_.Exception.Message -match 'virtual RAMDisk'
}
if (-not `$threwMsft) { throw 'Assert-SafeOnDiskStagingDir must reject Arsenal MSFT_Disk backing disk' }
function Get-CimInstance { param([string]`$Namespace='', [string]`$ClassName='', [string]`$Filter='', [string]`$ErrorAction='') return @() }
Write-Output 'RAMDISK_ONDISK_REJECT_OK'

`$oldDrv = '$($script:substDrive)'
[System.IO.File]::WriteAllText("`${oldDrv}:\keep.txt", 'keep-me')
`$script:steps = New-Object System.Collections.Generic.List[string]
`$script:dismountedDrives = New-Object System.Collections.Generic.List[string]
`$script:removedRegDrives = New-Object System.Collections.Generic.List[string]
`$script:robocopyExcludes = @()
`$script:preservedOut = New-Object System.Collections.Generic.List[string]
`$script:mountSuppressFlags = New-Object System.Collections.Generic.List[bool]
function Assert-InstalledAimTrusted { param([switch]`$RefreshTrustedAimHashes, [string]`$ExpectedInstalledDigest='') }
function Assert-StaticCommitHeadroom { param([int]`$SizeGB, [int]`$Dynamic) }
function Get-SpareTempDriveLetter { param([string[]]`$ExcludeLetters=@()) return `$oldDrv }
function Invoke-MountAimVolume {
    param(`$DriveLetter, `$SizeGB, `$Dynamic, `$BlockSizeExp, `$Label, `$UserSid, `$WaitTimeoutSec, `$DefenderExclusionFlag, [switch]`$SkipPreMountChecks, [switch]`$SuppressStatusLine, [switch]`$AdminOnly, [string]`$TempRelPath='')
    `$script:mountSuppressFlags.Add([bool]`$SuppressStatusLine)
    `$script:steps.Add("Mount:`${DriveLetter}:`${Label}")
    if (-not `$SuppressStatusLine) {
        [Console]::Out.WriteLine("[cached-ram-build] STATUS=OK DRIVE=`${DriveLetter}:")
    }
    return 0
}
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$false }
function Invoke-RobocopyMirror {
    param([string]`$SourceDir, [string]`$DestDir, [string[]]`$ExcludeDirs=@(), [switch]`$CopySecurity)
    `$script:steps.Add("Robocopy:`$SourceDir->`$DestDir")
    if (`$script:robocopyExcludes.Count -eq 0) {
        `$script:robocopyExcludes = @(`$ExcludeDirs)
    }
}
function Set-RamDiskSteadyStateAcl { param([string]`$DriveLetter, [string]`$TempRelPath='') }
function Test-RamDiskSteadyStateAcl { param([string]`$RootPath, [string]`$TempRelPath='', [switch]`$RequireLayoutDirs, [switch]`$SkipOwnerCheck) return [ordered]@{ compliant = `$true; reasons = @(); checkedPaths = @() } }
function Grant-OnDiskStagingRecoveryAccess { param([string]`$RunStagingDir, [string]`$UserSid) }
function Invoke-DismountAimVolume {
    param([string]`$DriveLetter, [switch]`$Force)
    `$script:steps.Add("Dismount:`$DriveLetter")
    `$script:dismountedDrives.Add(`$DriveLetter)
}
function Remove-AimDriveRegistryKeys {
    param([string]`$DriveLetter, `$RegistryHive=`$null, [string]`$RegistrySubKey='')
    `$script:removedRegDrives.Add(`$DriveLetter)
    return @("`${DriveLetter}_WantedDrive")
}

`$Action = 'Rebuild'
`$DriveLetter = `$oldDrv
`$OldDriveLetter = `$oldDrv
`$Label = 'REB'
`$SizeGB = 6
`$Dynamic = 1
`$BlockSizeExp = 17
`$UserSid = 'S-1-5-21-1-2-3'
`$MigrationMode = 'TempRamDisk'
`$TempRelPath = 'rambuild\temp'
`$SetDefenderExclusion = 0
[Console]::Out.WriteLine('---TRAM_OK_BEGIN---')
`$rc1 = Invoke-AimActionRebuild -ScExe 'sc.exe'
[Console]::Out.WriteLine('---TRAM_OK_END---')
if (`$rc1 -ne 0) { throw "TempRamDisk rebuild returned `$rc1" }
if (`$script:mountSuppressFlags.Count -ne 2 -or (`$script:mountSuppressFlags -contains `$false)) {
    throw "TempRamDisk rebuild must pass -SuppressStatusLine to both Invoke-MountAimVolume calls (got: `$(`$script:mountSuppressFlags -join ','))"
}
if (`$script:robocopyExcludes -notcontains "`${oldDrv}:\rambuild\temp") { throw "Expected exact TempRelPath exclusion, got: `$(`$script:robocopyExcludes -join ',')" }
if (`$script:robocopyExcludes -notcontains "`${oldDrv}:\rambuild\tests") { throw "Expected exact tests exclusion, got: `$(`$script:robocopyExcludes -join ',')" }
`$expectedOrder = "Mount:`${oldDrv}:CRB_STAGE|Robocopy:`${oldDrv}:\->`${oldDrv}:\|Dismount:`${oldDrv}|Mount:`${oldDrv}:REB|Robocopy:`${oldDrv}:\->`${oldDrv}:\|Dismount:`${oldDrv}"
if ((`$script:steps -join '|') -ne `$expectedOrder) {
    throw "Unexpected TempRamDisk 4-step sequence: `$(`$script:steps -join '|')"
}

`$stgBase = Join-Path '$($fixedTestRoot.Replace("'", "''"))' 'r4_ondisk_stg'
[System.IO.Directory]::CreateDirectory(`$stgBase) | Out-Null
`$script:steps.Clear()
`$script:mountCount = 0
function Invoke-MountAimVolume {
    param(`$DriveLetter, `$SizeGB, `$Dynamic, `$BlockSizeExp, `$Label, `$UserSid, `$WaitTimeoutSec, `$DefenderExclusionFlag, [switch]`$SkipPreMountChecks, [switch]`$SuppressStatusLine, [switch]`$AdminOnly, [string]`$TempRelPath='')
    `$script:mountCount++
    `$script:steps.Add("Mount:`$DriveLetter")
    return 0
}
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$true }
function New-OnDiskStagingRunDir { param([string]`$StagingBase, [string]`$UserSid) `$d = Join-Path `$StagingBase 'run1'; [System.IO.Directory]::CreateDirectory(`$d) | Out-Null; return `$d }
`$MigrationMode = 'OnDisk'
`$StagingDir = `$stgBase
`$rc2 = Invoke-AimActionRebuild -ScExe 'sc.exe'
if (`$rc2 -ne 0) { throw "OnDisk REBOOT_REQUIRED returned `$rc2" }
if (@(`$script:steps | Where-Object { `$_ -like 'Robocopy:*' }).Count -ne 1) {
    throw "Step 5 Robocopy MUST be skipped when Step 4 returns REBOOT_REQUIRED (steps: `$(`$script:steps -join '|'))"
}
if (-not [System.IO.Directory]::Exists((Join-Path `$stgBase 'run1'))) {
    throw 'Non-installer OnDisk staging dir must be preserved on Step 4 REBOOT_REQUIRED'
}

`$tempSpare = '$r4SpareDrive'
function Get-SpareTempDriveLetter { param([string[]]`$ExcludeLetters=@()) return `$tempSpare }
`$MigrationMode = 'TempRamDisk'
`$StagingDir = ''
`$script:steps.Clear()
`$script:dismountedDrives.Clear()
`$script:removedRegDrives.Clear()
`$rcStep1Reb = Invoke-AimActionRebuild -ScExe 'sc.exe'
if (`$rcStep1Reb -ne 0) { throw "Step 1 TempRamDisk REBOOT_REQUIRED returned `$rcStep1Reb" }
if (`$script:removedRegDrives -notcontains `$tempSpare) {
    throw "Step 1 TempRamDisk REBOOT_REQUIRED must invoke Remove-AimDriveRegistryKeys for `$tempSpare (got: `$(`$script:removedRegDrives -join ','))"
}
if (`$script:dismountedDrives -contains `$oldDrv) {
    throw "Step 1 TempRamDisk REBOOT_REQUIRED must NOT dismount OldDriveLetter `$oldDrv (dismounts: `$(`$script:dismountedDrives -join ','))"
}

function Invoke-MountAimVolume {
    param(`$DriveLetter, `$SizeGB, `$Dynamic, `$BlockSizeExp, `$Label, `$UserSid, `$WaitTimeoutSec, `$DefenderExclusionFlag, [switch]`$SkipPreMountChecks, [switch]`$SuppressStatusLine, [switch]`$AdminOnly, [string]`$TempRelPath='')
    throw 'STEP1_TEMP_MOUNT_FAIL'
}
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$false }
`$script:dismountedDrives.Clear()
`$script:removedRegDrives.Clear()
`$threwStep1Mount = `$false
try {
    Invoke-AimActionRebuild -ScExe 'sc.exe' | Out-Null
}
catch {
    `$threwStep1Mount = `$_.Exception.Message -match 'STEP1_TEMP_MOUNT_FAIL'
}
if (-not `$threwStep1Mount) { throw 'Step 1 TempRamDisk mount throw did not propagate STEP1_TEMP_MOUNT_FAIL' }
if (`$script:removedRegDrives -notcontains `$tempSpare) {
    throw "Step 1 TempRamDisk mount throw must invoke Remove-AimDriveRegistryKeys for `$tempSpare (got: `$(`$script:removedRegDrives -join ','))"
}
if (`$script:dismountedDrives -contains `$oldDrv) {
    throw "Step 1 TempRamDisk mount throw must NOT dismount OldDriveLetter `$oldDrv (dismounts: `$(`$script:dismountedDrives -join ','))"
}
Write-Output 'R4_MIGRATION_OK'
"@
        Assert-Equal $r4Child.ExitCode 0 "R4 migration child failed: $($r4Child.Output)"
        Assert-True ($r4Child.Output -match 'RAMDISK_ONDISK_REJECT_OK') "Expected RAMDISK_ONDISK_REJECT_OK"
        Assert-True ($r4Child.Output -match 'R4_MIGRATION_OK') "Expected R4_MIGRATION_OK"
        Assert-True ($r4Child.Output -match 'STAGED_DATA_PRESERVED=') "Expected STAGED_DATA_PRESERVED output marker"
        Assert-True ($r4Child.Output -match '(?s)---TRAM_OK_BEGIN---\r?\n(.*?)\r?\n---TRAM_OK_END---') "Missing TRAM_OK block"
        $tramStatusLines = @($Matches[1] -split "`r?`n" | Where-Object { $_ -match 'STATUS=OK' })
        Assert-Equal $tramStatusLines.Count 1 "TempRamDisk rebuild must emit exactly 1 STATUS=OK line (got $($tramStatusLines.Count): $($Matches[1]))"
        Assert-True ($tramStatusLines[0] -eq "[cached-ram-build] STATUS=OK DRIVE=$($script:substDrive):") "Unexpected TempRamDisk STATUS=OK line: $($tramStatusLines[0])"
        Assert-True ($tramStatusLines[0] -notmatch 'CRB_STAGE') "CRB_STAGE must never emit STATUS=OK"
        }
        finally {
            Reset-TestSubstBackingDir -BackingPath $script:substBacking
        }
    }

    Assert-Test "17. R5 Driver Upgrade Orchestration (Test-AimDriverBinaryChanged, zero-unit/zero-RamDyn, user-mode vs driver-change, REBOOT_REQUIRED cleanup)" {
        Reset-TestSubstBackingDir -BackingPath $script:substBacking
        try {
            $drvA = Join-Path $testRoot "r5_installed.sys"
        $extDir = Join-Path $testRoot "r5_extract"
        $extDrvDir = Join-Path $extDir "driver\Win10\x64"
        [System.IO.Directory]::CreateDirectory($extDrvDir) | Out-Null
        [System.IO.File]::WriteAllText($drvA, "driver-v1")
        [System.IO.File]::WriteAllText((Join-Path $extDrvDir "phdskmnt.sys"), "driver-v1")
        $fakePkg = [pscustomobject]@{ StageDir = $extDir; ExtractDir = $extDir; ConfigExe = (Join-Path $extDir 'config.exe'); ArchiveSha256 = ('1' * 64) }

        Assert-Equal (Test-AimDriverBinaryChanged -StagedPackage $fakePkg -DriverPath $drvA) $false "Identical driver SHA-256 -> false"
        [System.IO.File]::WriteAllText((Join-Path $extDrvDir "phdskmnt.sys"), "driver-v2")
        Assert-Equal (Test-AimDriverBinaryChanged -StagedPackage $fakePkg -DriverPath $drvA) $true "Changed driver SHA-256 -> true"
        Assert-Equal (Test-AimDriverBinaryChanged -StagedPackage $fakePkg -DriverPath (Join-Path $testRoot "missing.sys")) $true "Missing installed driver -> true"

        $r5Child = Invoke-ProvisionerDotSourcedChild @"
`$oldDrv = '$($script:substDrive)'
[System.IO.File]::WriteAllText("`${oldDrv}:\proj_data.txt", 'data')
`$extDir = '$extDir'
`$stgBase = Join-Path '$($fixedTestRoot.Replace("'", "''"))' 'r5_stg'
[System.IO.Directory]::CreateDirectory(`$stgBase) | Out-Null
[System.IO.File]::WriteAllText((Join-Path `$extDir 'aim_ll.exe'), 'MZ-staged')

function Expand-VerifiedAimPackage {
    param([string]`$InstallerPath, [string]`$ExpectedSha256, [switch]`$AllowUnpinnedInstaller)
    return [pscustomobject]@{ StageDir = `$extDir; ExtractDir = `$extDir; ConfigExe = (Join-Path `$extDir 'config.exe'); ArchiveSha256 = ('1' * 64) }
}
function Remove-StagingDirsSafe { param([pscustomobject]`$StagedPackage) }
function Assert-StaticCommitHeadroom { param([int]`$SizeGB, [int]`$Dynamic) }
function Test-AimLlSigned { }
function Invoke-DismountAimVolume { param([string]`$DriveLetter, [switch]`$Force) }
function New-OnDiskStagingRunDir { param([string]`$StagingBase, [string]`$UserSid) `$d = Join-Path `$StagingBase ('run_' + [guid]::NewGuid().ToString('N').Substring(0,6)); [System.IO.Directory]::CreateDirectory(`$d) | Out-Null; return `$d }
function Invoke-RobocopyMirror { param([string]`$SourceDir, [string]`$DestDir, [string[]]`$ExcludeDirs=@(), [switch]`$CopySecurity) }
function Get-AimLlFullListOutput { param([string]`$AimLlPath) return '' }
function Get-CimAimDisks { param([string]`$ExcludeDriveUpper='') return @() }
function Get-Service { param([string]`$Name, [string]`$ErrorAction='') return `$null }

`$script:installerRan = `$false
function Invoke-VerifiedAimInstaller { param([pscustomobject]`$StagedPackage) `$script:installerRan = `$true }
function Get-RamDynProcessDisks { param([string]`$ExcludeDriveUpper='') return @([pscustomobject]@{ Source = 'RamDynProcess'; DriveLetter = 'T'; Detail = 'RamDyn T:' }) }
function Get-AimLlUnitIdList { param([string]`$AimLlPath) return @() }

`$Action = 'Rebuild'
`$DriveLetter = `$oldDrv
`$OldDriveLetter = `$oldDrv
`$Label = 'REB'
`$SizeGB = 4
`$Dynamic = 1
`$BlockSizeExp = 17
`$UserSid = 'S-1-5-21-1-2-3'
`$InstallerPath = 'C:\dummy\aim.zip'
`$ExpectedSha256 = ('1' * 64)
`$MigrationMode = 'OnDisk'
`$StagingDir = `$stgBase
`$DismountOtherAimDisks = `$false
`$threwOther = `$false
try {
    Invoke-AimActionRebuild -ScExe 'sc.exe' | Out-Null
} catch {
    `$threwOther = `$_.Exception.Message -match 'DismountOtherAimDisks.*false' -and `$_.Exception.Message -match 'Staged data preserved'
}
if (-not `$threwOther -or `$script:installerRan) { throw 'Must abort before Step 3 and preserve staged data when other RamDyn.exe remains' }

`$script:zombieDismounts = New-Object System.Collections.Generic.List[string]
`$script:teardownCalls = 0
`$script:unitListPass = 0
function Get-AimLlFullListOutput { param([string]`$AimLlPath) return "Device number 000002``r``nNo volumes attached.``r``n1 devices found." }
`$realDiskList = @(Get-AimListDisks -ExcludeDriveUpper '' -AimListOutput (Get-AimLlFullListOutput -AimLlPath 'aim_ll.exe'))
if (`$realDiskList.Count -ne 1 -or `$realDiskList[0].Source -ne 'AimLlDevice') {
    throw "Expected real Get-AimListDisks to emit AimLlDevice for zombie unit 000002 (got: `$(`$realDiskList | ConvertTo-Json -Compress))"
}
function Get-RamDynProcessDisks { param([string]`$ExcludeDriveUpper='') return @() }
function Get-AimLlUnitIdList {
    param([string]`$AimLlPath)
    `$script:unitListPass++
    if (`$script:unitListPass -eq 1) { return @('000002') }
    return @()
}
function Invoke-NativeProcess {
    param([string]`$FilePath, [string[]]`$Arguments, [string]`$WorkingDirectory='', [int]`$TimeoutMs=0)
    if (`$FilePath -like '*aim_ll.exe' -and (`$Arguments -join ' ') -eq '-d -u 000002') {
        `$script:zombieDismounts.Add('000002')
    }
    return [pscustomobject]@{ ExitCode = 0; StdOut = ''; StdErr = '' }
}
function Test-AimDriverBinaryChanged { param([pscustomobject]`$StagedPackage, [string]`$DriverPath='') return `$false }
function Invoke-StagedCleanAimTeardown { param([pscustomobject]`$StagedPackage, [string]`$ScExe, [switch]`$Force, [switch]`$PreserveExternalAimConfig, [string]`$CleanupDriveLetter='', [switch]`$SkipDismount) `$script:teardownCalls++ }
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$false }
function Invoke-MountAimVolume { param(`$DriveLetter, `$SizeGB, `$Dynamic, `$BlockSizeExp, `$Label, `$UserSid, `$WaitTimeoutSec, `$DefenderExclusionFlag, [switch]`$SkipPreMountChecks, [switch]`$SuppressStatusLine, [switch]`$AdminOnly, [string]`$TempRelPath='') return 0 }

`$rcUserMode = Invoke-AimActionRebuild -ScExe 'sc.exe'
if (`$rcUserMode -ne 0 -or (`$script:zombieDismounts -notcontains '000002') -or `$script:teardownCalls -ne 0 -or (-not `$script:installerRan)) {
    throw "User-mode upgrade failed (rc=`$rcUserMode, zombies=`$(`$script:zombieDismounts -join ','), teardown=`$script:teardownCalls, inst=`$script:installerRan)"
}

`$script:teardownCalls = 0
`$script:unitListPass = 0
function Get-AimLlFullListOutput { param([string]`$AimLlPath) return '' }
function Get-AimLlUnitIdList { param([string]`$AimLlPath) return @() }
function Test-AimDriverBinaryChanged { param([pscustomobject]`$StagedPackage, [string]`$DriverPath='') return `$true }
function Test-AimRebootRequired { param([switch]`$MountSucceeded) return `$true }
`$stgBaseReb = Join-Path '$($fixedTestRoot.Replace("'", "''"))' 'r5_stg_reb'
[System.IO.Directory]::CreateDirectory(`$stgBaseReb) | Out-Null
`$StagingDir = `$stgBaseReb
`$rcDrvReb = Invoke-AimActionRebuild -ScExe 'sc.exe'
if (`$rcDrvReb -ne 0 -or `$script:teardownCalls -ne 1) {
    throw "Driver-changing upgrade must call Invoke-StagedCleanAimTeardown once (got `$script:teardownCalls)"
}
if ([System.IO.Directory]::Exists(`$stgBaseReb)) {
    throw 'OnDisk staging dir must be deleted when -InstallerPath upgrade hits REBOOT_REQUIRED'
}
Write-Output 'R5_UPGRADE_OK'
"@
        Assert-Equal $r5Child.ExitCode 0 "R5 child failed: $($r5Child.Output)"
        Assert-True ($r5Child.Output -match 'R5_UPGRADE_OK') "Expected R5_UPGRADE_OK"
        }
        finally {
            Reset-TestSubstBackingDir -BackingPath $script:substBacking
        }
    }

    Assert-Test "18. AimSelfUpdate.ps1 locked-down HTTPS allowlist, 308/relative redirects, 302->/releases, tag regex & SHA256SUMS.txt" {
        # 18a. URI allowlist & mock URL guard without -TestOnlyTrustSource
        foreach ($okUri in @(
            'https://github.com/Adam5Wu/Antigravity-CachedRAMBuild/releases/latest',
            'https://objects.githubusercontent.com/github-production-release-asset/123',
            'https://release-assets.githubusercontent.com/github-production-release-asset/456'
        )) {
            Assert-AllowedDownloadUri -Uri ([System.Uri]$okUri)
        }
        foreach ($badUri in @(
            'http://github.com/Adam5Wu/Antigravity-CachedRAMBuild',
            'https://github.com:8443/Adam5Wu/Antigravity-CachedRAMBuild',
            'https://api.github.com/repos/Adam5Wu/Antigravity-CachedRAMBuild',
            'https://evil.example.com/CRB-Provisioner.zip',
            'http://127.0.0.1:8080/releases/latest'
        )) {
            Assert-Throws { Assert-AllowedDownloadUri -Uri ([System.Uri]$badUri) } "" "Disallowed URI '$badUri' must throw without -TestOnlyTrustSource"
        }
        Assert-Throws {
            Invoke-LockedGitHubDownload -RelativePath 'releases/latest' -MockGitHubBaseUrl 'http://127.0.0.1:1234/Adam5Wu/Antigravity-CachedRAMBuild'
        } "strictly forbidden without -TestOnlyTrustSource" "MockGitHubBaseUrl must be rejected without -TestOnlyTrustSource"

        # 18b. Strict tag regex (-rc.N strictly gated on -TestOnlyTrustSource)
        Assert-Equal (Test-ValidReleaseTag -Tag 'v3.0.0') $true "v3.0.0 valid"
        Assert-Equal (Test-ValidReleaseTag -Tag 'v12.34.567') $true "Multi-digit semver valid"
        Assert-Equal (Test-ValidReleaseTag -Tag 'v3.0.0-rc.1') $false "-rc.1 invalid in production"
        Assert-Equal (Test-ValidReleaseTag -Tag 'v3.0.0-rc.1' -TestOnlyTrustSource) $true "-rc.1 valid with -TestOnlyTrustSource"
        Assert-Equal (Test-ValidReleaseTag -Tag '3.0.0') $false "Missing v prefix invalid"
        Assert-Equal (Test-ValidReleaseTag -Tag 'v3.0.0/../../evil') $false "Traversal tag invalid"

        # 18c. Loopback HttpListener redirect/tag/SHA256SUMS tests
        $srv = Start-LoopbackMockGitHubServer
        try {
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            # 308 Permanent Redirect + relative Location chain
            $srv.Routes["GET /Adam5Wu/Antigravity-CachedRAMBuild/step1"] = [pscustomobject]@{
                StatusCode = 308
                Headers    = @{ Location = 'step2/target.txt' }
                Body       = [byte[]]@()
            }
            $srv.Routes["GET /Adam5Wu/Antigravity-CachedRAMBuild/step2/target.txt"] = [pscustomobject]@{
                StatusCode = 302
                Headers    = @{ Location = '/final/payload.txt' }
                Body       = [byte[]]@()
            }
            $srv.Routes["GET /final/payload.txt"] = [pscustomobject]@{
                StatusCode = 200
                Headers    = @{ 'Content-Type' = 'text/plain' }
                Body       = $utf8NoBom.GetBytes('HELLO_308')
            }
            $dl308 = Invoke-LockedGitHubDownload -RelativePath 'step1' -Method 'GET' -TestOnlyTrustSource -MockGitHubBaseUrl $srv.BaseUrl
            Assert-Equal $dl308.StatusCode 200 "308 + relative Location must succeed"
            Assert-Equal ($utf8NoBom.GetString($dl308.Bytes)) 'HELLO_308' "Payload mismatch after 308"

            # Redirect to disallowed external host or HTTP downgrade fails closed
            $srv.Routes["GET /Adam5Wu/Antigravity-CachedRAMBuild/evil_host"] = [pscustomobject]@{
                StatusCode = 302
                Headers    = @{ Location = 'https://evil.example.com/payload.zip' }
                Body       = [byte[]]@()
            }
            Assert-Throws {
                Invoke-LockedGitHubDownload -RelativePath 'evil_host' -TestOnlyTrustSource -MockGitHubBaseUrl $srv.BaseUrl
            } "not in GitHub allowlist" "Redirect to disallowed host must throw"

            $srv.Routes["GET /Adam5Wu/Antigravity-CachedRAMBuild/http_downgrade"] = [pscustomobject]@{
                StatusCode = 301
                Headers    = @{ Location = 'http://github.com/Adam5Wu/Antigravity-CachedRAMBuild' }
                Body       = [byte[]]@()
            }
            Assert-Throws {
                Invoke-LockedGitHubDownload -RelativePath 'http_downgrade' -TestOnlyTrustSource -MockGitHubBaseUrl $srv.BaseUrl
            } "HTTPS is required" "HTTP downgrade redirect must throw"

            # Max 5 redirect hops exceeded
            for ($h = 0; $h -le 6; $h++) {
                $srv.Routes["GET /Adam5Wu/Antigravity-CachedRAMBuild/loop$h"] = [pscustomobject]@{
                    StatusCode = 302
                    Headers    = @{ Location = "/Adam5Wu/Antigravity-CachedRAMBuild/loop$($h + 1)" }
                    Body       = [byte[]]@()
                }
            }
            Assert-Throws {
                Invoke-LockedGitHubDownload -RelativePath 'loop0' -TestOnlyTrustSource -MockGitHubBaseUrl $srv.BaseUrl
            } "Exceeded maximum redirect hops" "Excessive redirect hops must throw"

            # Resolve-LatestGitHubReleaseTag: 302 -> .../releases returns $null ("no release yet")
            $srv.Routes["HEAD /Adam5Wu/Antigravity-CachedRAMBuild/releases/latest"] = [pscustomobject]@{
                StatusCode = 302
                Headers    = @{ Location = "$($srv.BaseUrl)/releases" }
                Body       = [byte[]]@()
            }
            Assert-Equal (Resolve-LatestGitHubReleaseTag -TestOnlyTrustSource -MockGitHubBaseUrl $srv.BaseUrl) $null "302 -> .../releases must return null cleanly"

            # Resolve-LatestGitHubReleaseTag: 302 -> .../releases/tag/v3.10.2 returns v3.10.2
            $srv.Routes["HEAD /Adam5Wu/Antigravity-CachedRAMBuild/releases/latest"] = [pscustomobject]@{
                StatusCode = 302
                Headers    = @{ Location = "$($srv.BaseUrl)/releases/tag/v3.10.2" }
                Body       = [byte[]]@()
            }
            Assert-Equal (Resolve-LatestGitHubReleaseTag -TestOnlyTrustSource -MockGitHubBaseUrl $srv.BaseUrl) 'v3.10.2' "Must resolve multi-digit tag"

            # SHA256SUMS.txt mismatch fail-closed
            $zip301 = New-SyntheticProvisionerZipBytes -Meta @{ protocol = 1; version = '3.0.1'; releaseTag = 'v3.0.1' }
            $catBytes = [System.IO.File]::ReadAllBytes((Join-Path $provDir "trusted-aim-releases.json"))
            Set-MockReleaseRoutes -Server $srv -Tag 'v3.0.1' -ZipBytes $zip301 -CatalogBytes $catBytes -ZipShaOverride ('f' * 64)
            Assert-Throws {
                Get-VerifiedReleaseSumsAndBytes -Tag 'v3.0.1' -AssetName 'CRB-Provisioner.zip' -TimeoutMs 10000 -TestOnlyTrustSource -MockGitHubBaseUrl $srv.BaseUrl
            } "SHA-256 mismatch" "SHA256SUMS.txt mismatch must fail closed"
        }
        finally {
            Stop-LoopbackMockGitHubServer -Server $srv
        }
    }

    Assert-Test "19. Unified SelfUpdate state machine (1-step fast path, floor+catalog-only, protocol alignment, downgrade refusal, rollback, -BestEffort)" {
        $srv = Start-LoopbackMockGitHubServer
        $selfUpSess = New-TestRunspaceSession
        try {
                $null = Invoke-InRunspaceSession -Session $selfUpSess -CaptureConsoleStreams -ScriptText ". '$($provPath.Replace("'", "''"))' -TestOnlyTrustSource"
                $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
                $baseCatObj = ([System.IO.File]::ReadAllText((Join-Path $provDir "trusted-aim-releases.json"), $utf8NoBom)) | ConvertFrom-Json

                $makeCatBytes = {
                    param([int]$SchemaVer, [int]$CatVer)
                    $def = $baseCatObj.releases.($baseCatObj.defaultVersion)
                    $obj = [ordered]@{
                        schemaVersion  = $SchemaVer
                        catalogVersion = $CatVer
                        defaultVersion = $baseCatObj.defaultVersion
                        releases       = [ordered]@{
                            $baseCatObj.defaultVersion = $def
                        }
                    }
                    return $utf8NoBom.GetBytes((($obj | ConvertTo-Json -Depth 8) + "`n"))
                }

                $catV1Bytes = & $makeCatBytes 1 1
                $catV2Bytes = & $makeCatBytes 1 2
                $catV3Bytes = & $makeCatBytes 1 3
                $catSchema2Bytes = & $makeCatBytes 2 4

                $zipV300 = New-SyntheticProvisionerZipBytes -Meta @{ protocol = 1; version = '3.0.0'; releaseTag = 'v3.0.0' } -CatalogOverride ($utf8NoBom.GetString($catV1Bytes))
                $zipV301 = New-SyntheticProvisionerZipBytes -Meta @{ protocol = 1; version = '3.0.1'; releaseTag = 'v3.0.1' } -CatalogOverride ($utf8NoBom.GetString($catV2Bytes))
                $zipV302 = New-SyntheticProvisionerZipBytes -Meta @{ protocol = 1; version = '3.0.2'; releaseTag = 'v3.0.2' } -CatalogOverride ($utf8NoBom.GetString($catV2Bytes))
                $zipV400 = New-SyntheticProvisionerZipBytes -Meta @{ protocol = 2; version = '4.0.0'; releaseTag = 'v4.0.0' } -CatalogOverride ($utf8NoBom.GetString($catV3Bytes))

                Set-MockReleaseRoutes -Server $srv -Tag 'v3.0.0' -ZipBytes $zipV300 -CatalogBytes $catV1Bytes
                Set-MockReleaseRoutes -Server $srv -Tag 'v3.0.1' -ZipBytes $zipV301 -CatalogBytes $catV2Bytes
                Set-MockReleaseRoutes -Server $srv -Tag 'v3.0.2' -ZipBytes $zipV302 -CatalogBytes $catV2Bytes
                Set-MockReleaseRoutes -Server $srv -Tag 'v4.0.0' -ZipBytes $zipV400 -CatalogBytes $catV3Bytes

                $instDir = Join-Path $testRoot "selfupdate_inst"
                # Seed initial v3.0.0 (protocol 1, catalogVersion 1) via InstallSelf
                $src300Dir = Join-Path $testRoot "src_v300"
                New-SyntheticProvisionerDir -DestinationDir $src300Dir -MetaOverride @{ protocol = 1; version = '3.0.0'; releaseTag = 'v3.0.0' } -CatalogOverride ($utf8NoBom.GetString($catV1Bytes))
                $rcSeed = Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $src300Dir -ReleaseTag 'v3.0.0' -TestOnlyTrustSource
                Assert-Equal $rcSeed 0 "Initial v3.0.0 InstallSelf failed"

                # 19a. 1-step fast path: /releases/latest = v3.0.1 -> STATUS=SYNC_OK + full CLI end-to-end check
                $srv.Routes["HEAD /Adam5Wu/Antigravity-CachedRAMBuild/releases/latest"] = [pscustomobject]@{
                    StatusCode = 302
                    Headers    = @{ Location = "$($srv.BaseUrl)/releases/tag/v3.0.1" }
                    Body       = [byte[]]@()
                }
                $prevGhBase = [System.Environment]::GetEnvironmentVariable('CRB_TEST_GITHUB_BASE_URL', 'Process')
                $prevFastEap = $ErrorActionPreference
                try {
                    [System.Environment]::SetEnvironmentVariable('CRB_TEST_GITHUB_BASE_URL', $srv.BaseUrl, 'Process')
                    $ErrorActionPreference = 'Continue'
                    $cliFastOut = (& $psExe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $instDir 'Elevated-AimProvisioner.ps1') -Action SelfUpdate -MaxProtocol 1 -BestEffort -InstallDir $instDir -TestOnlyTrustSource 2>&1 | Out-String)
                    $cliFastEc = $LASTEXITCODE
                }
                finally {
                    $ErrorActionPreference = $prevFastEap
                    [System.Environment]::SetEnvironmentVariable('CRB_TEST_GITHUB_BASE_URL', $prevGhBase, 'Process')
                }
                Assert-Equal $cliFastEc 0 "CLI fast-path SelfUpdate failed: $cliFastOut"
                Assert-True ($cliFastOut -match 'STATUS=SYNC_OK') "Expected STATUS=SYNC_OK: $cliFastOut"
                $pj1 = Read-ProvisionerJson -ProvisionerJsonPath (Join-Path $instDir "provisioner.json") -TestOnlyTrustSource
                Assert-Equal $pj1.version '3.0.1' "Fast-path must upgrade to 3.0.1"
                Assert-Equal $pj1.catalogVersion 2 "Fast-path must update catalogVersion to 2"

                # 19b. Up-to-date path: installed v3.0.1 == /releases/latest v3.0.1
                $resUpToDate = Invoke-InRunspaceSession -Session $selfUpSess -CaptureConsoleStreams -ScriptText "Invoke-AimActionSelfUpdate -MaxProtocol 1 -BestEffort -InstallDir '$($instDir.Replace("'", "''"))' -TestOnlyTrustSource -MockGitHubBaseUrl '$($srv.BaseUrl)'"
                Assert-Equal $resUpToDate.ExitCode 0 "Up-to-date SelfUpdate failed: $($resUpToDate.Output)"
                Assert-True ($resUpToDate.Output -match 'STATUS=SYNC_UP_TO_DATE') "Expected STATUS=SYNC_UP_TO_DATE: $($resUpToDate.Output)"

                # 19c. Floor + smart catalog-only path: installed v3.0.0, -TargetTag v3.0.1, /releases/latest = v4.0.0 (protocol 2, catalogVersion 3)
                Remove-InstalledProvisionerDir -InstallDir $instDir -TestOnlyTrustSource
                $null = Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $src300Dir -ReleaseTag 'v3.0.0' -TestOnlyTrustSource
                $srv.Routes["HEAD /Adam5Wu/Antigravity-CachedRAMBuild/releases/latest"] = [pscustomobject]@{
                    StatusCode = 302
                    Headers    = @{ Location = "$($srv.BaseUrl)/releases/tag/v4.0.0" }
                    Body       = [byte[]]@()
                }
                $resFloor = Invoke-InRunspaceSession -Session $selfUpSess -CaptureConsoleStreams -ScriptText "Invoke-AimActionSelfUpdate -MaxProtocol 1 -TargetTag 'v3.0.1' -BestEffort -InstallDir '$($instDir.Replace("'", "''"))' -TestOnlyTrustSource -MockGitHubBaseUrl '$($srv.BaseUrl)'"
                Assert-Equal $resFloor.ExitCode 0 "Floor+catalog-only SelfUpdate failed: $($resFloor.Output)"
                Assert-True ($resFloor.Output -match 'STATUS=SYNC_CATALOG_ONLY_OK') "Expected STATUS=SYNC_CATALOG_ONLY_OK: $($resFloor.Output)"
                $pjFloor = Read-ProvisionerJson -ProvisionerJsonPath (Join-Path $instDir "provisioner.json") -TestOnlyTrustSource
                Assert-Equal $pjFloor.protocol 1 "Floor path must keep protocol=1"
                Assert-Equal $pjFloor.version '3.0.1' "Floor path must install TargetTag v3.0.1"
                Assert-Equal $pjFloor.catalogVersion 3 "Smart catalog-only must adopt catalogVersion=3"
                $catFloorSha = Get-FileSha256Hex -FilePath (Join-Path $instDir "trusted-aim-releases.json")
                Assert-Equal $pjFloor.files['trusted-aim-releases.json'] $catFloorSha "provisioner.json must update trusted-aim-releases.json hash"
                # Self-check must still pass on updated dir!
                $rPostCatCheck = Invoke-TestProvisionerCliInProcess -TargetPath (Join-Path $instDir "Elevated-AimProvisioner.ps1") -CliArgs @("-Action", "InspectAimCab", "-CabPath", "C:\missing.cab", "-AsJson")
                Assert-Equal $rPostCatCheck.ExitCode 0 "Self-check after smart catalog-only failed: $($rPostCatCheck.Output)"

                # 19d. Autonomous protocol > MaxProtocol alignment via -AllowProtocolAlignment (v4.0.0 proto 2 -> v3.0.1 proto 1 + catVer 3)
                # 19a and 19c already exercised external powershell.exe Invoke-StageAndSpawnInstallSelf; run 19d/19i/19j staging via in-runspace InstallSelf
                $null = Invoke-InRunspaceSession -Session $selfUpSess -CaptureConsoleStreams -ScriptText @'
function Invoke-StageAndSpawnInstallSelf {
    param([string]$Tag, [string]$InstallDir, [byte[]]$ZipBytes, [switch]$AllowProtocolAlignment, [switch]$TestOnlyTrustSource)
    $stageDir = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), 'crb_selfup_' + [guid]::NewGuid().ToString('N'))
    try {
        $null = Expand-ProvisionerZipBytesToTemp -ZipBytes $ZipBytes -DestinationRoot $stageDir -TestOnlyTrustSource:$TestOnlyTrustSource
        $rc = Invoke-AimActionInstallSelf -InstallDir $InstallDir -LocalSourcePath $stageDir -ReleaseTag $Tag -AllowProtocolAlignment:$AllowProtocolAlignment -TestOnlyTrustSource:$TestOnlyTrustSource
        if ($rc -ne 0) { throw "In-runspace InstallSelf for '${Tag}' failed (exit $rc)." }
    }
    finally {
        if ([System.IO.Directory]::Exists($stageDir)) {
            try { Clear-DirectoryContentsReparseSafe -Path $stageDir; [System.IO.Directory]::Delete($stageDir, $false) }
            catch { Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue }
        }
    }
}
'@
                $src400Dir = Join-Path $testRoot "src_v400"
                New-SyntheticProvisionerDir -DestinationDir $src400Dir -MetaOverride @{ protocol = 2; version = '4.0.0'; releaseTag = 'v4.0.0' } -CatalogOverride ($utf8NoBom.GetString($catV3Bytes))
                $null = Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $src400Dir -ReleaseTag 'v4.0.0' -TestOnlyTrustSource
                $pj400 = Read-ProvisionerJson -ProvisionerJsonPath (Join-Path $instDir "provisioner.json") -TestOnlyTrustSource
                Assert-Equal $pj400.protocol 2 "Expected protocol=2 installed before alignment"

                $resAlign = Invoke-InRunspaceSession -Session $selfUpSess -CaptureConsoleStreams -ScriptText "Invoke-AimActionSelfUpdate -MaxProtocol 1 -TargetTag 'v3.0.1' -InstallDir '$($instDir.Replace("'", "''"))' -TestOnlyTrustSource -MockGitHubBaseUrl '$($srv.BaseUrl)'"
                Assert-Equal $resAlign.ExitCode 0 "Autonomous protocol alignment SelfUpdate failed: $($resAlign.Output)"
                Assert-True ($resAlign.Output -match 'STATUS=SYNC_CATALOG_ONLY_OK|STATUS=SYNC_OK') "Expected alignment status: $($resAlign.Output)"
                $pjAligned = Read-ProvisionerJson -ProvisionerJsonPath (Join-Path $instDir "provisioner.json") -TestOnlyTrustSource
                Assert-Equal $pjAligned.protocol 1 "Aligned install must have protocol=1"
                Assert-Equal $pjAligned.version '3.0.1' "Aligned install must be v3.0.1"
                Assert-Equal $pjAligned.catalogVersion 3 "Aligned install must preserve catalogVersion=3"

                # 19e. Same-protocol downgrade hard-refusal (v3.0.2 installed, /releases/latest = v3.0.1 proto 1) EVEN with -BestEffort
                $src302Dir = Join-Path $testRoot "src_v302"
                New-SyntheticProvisionerDir -DestinationDir $src302Dir -MetaOverride @{ protocol = 1; version = '3.0.2'; releaseTag = 'v3.0.2' } -CatalogOverride ($utf8NoBom.GetString($catV2Bytes))
                $null = Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $src302Dir -ReleaseTag 'v3.0.2' -TestOnlyTrustSource
                $srv.Routes["HEAD /Adam5Wu/Antigravity-CachedRAMBuild/releases/latest"] = [pscustomobject]@{
                    StatusCode = 302
                    Headers    = @{ Location = "$($srv.BaseUrl)/releases/tag/v3.0.1" }
                    Body       = [byte[]]@()
                }
                $resDown = Invoke-InRunspaceSession -Session $selfUpSess -CaptureConsoleStreams -ScriptText "Invoke-AimActionSelfUpdate -MaxProtocol 1 -BestEffort -InstallDir '$($instDir.Replace("'", "''"))' -TestOnlyTrustSource -MockGitHubBaseUrl '$($srv.BaseUrl)'"
                Assert-Equal $resDown.ExitCode 1 "Same-protocol downgrade must fail closed even with -BestEffort"
                Assert-True ($resDown.Output -match 'Refusing same-protocol version downgrade') "Expected downgrade refusal: $($resDown.Output)"

                # 19f. Incompatible schemaVersion=2 on cross-major /releases/latest: -BestEffort skips cleanly leaving disk untouched; mandatory throws
                $zipV400BadSchema = New-SyntheticProvisionerZipBytes -Meta @{ protocol = 2; version = '4.0.0'; releaseTag = 'v4.0.0' } -CatalogOverride ($utf8NoBom.GetString($catSchema2Bytes))
                Set-MockReleaseRoutes -Server $srv -Tag 'v4.0.0' -ZipBytes $zipV400BadSchema -CatalogBytes $catSchema2Bytes
                $srv.Routes["HEAD /Adam5Wu/Antigravity-CachedRAMBuild/releases/latest"] = [pscustomobject]@{
                    StatusCode = 302
                    Headers    = @{ Location = "$($srv.BaseUrl)/releases/tag/v4.0.0" }
                    Body       = [byte[]]@()
                }
                $beforeCatSha = Get-FileSha256Hex -FilePath (Join-Path $instDir "trusted-aim-releases.json")
                $resBadSchemaBest = Invoke-InRunspaceSession -Session $selfUpSess -CaptureConsoleStreams -ScriptText "Invoke-AimActionSelfUpdate -MaxProtocol 1 -BestEffort -InstallDir '$($instDir.Replace("'", "''"))' -TestOnlyTrustSource -MockGitHubBaseUrl '$($srv.BaseUrl)'"
                Assert-Equal $resBadSchemaBest.ExitCode 0 "-BestEffort incompatible schema must exit 0: $($resBadSchemaBest.Output)"
                Assert-True ($resBadSchemaBest.Output -match 'STATUS=SYNC_SKIPPED_INCOMPATIBLE_SCHEMA') "Expected SYNC_SKIPPED_INCOMPATIBLE_SCHEMA: $($resBadSchemaBest.Output)"
                Assert-Equal (Get-FileSha256Hex -FilePath (Join-Path $instDir "trusted-aim-releases.json")) $beforeCatSha "Disk must remain untouched on incompatible schema"

                $resBadSchemaMand = Invoke-InRunspaceSession -Session $selfUpSess -CaptureConsoleStreams -ScriptText "Invoke-AimActionSelfUpdate -MaxProtocol 1 -InstallDir '$($instDir.Replace("'", "''"))' -TestOnlyTrustSource -MockGitHubBaseUrl '$($srv.BaseUrl)'"
                Assert-Equal $resBadSchemaMand.ExitCode 1 "Mandatory incompatible schema must fail closed"

                # 19i. Step (1) -> Step (2) fallthrough: /releases/latest = v3.0.0 == installed v3.0.0, -TargetTag v3.0.1 -> falls through to Step (2) and installs v3.0.1
                Remove-InstalledProvisionerDir -InstallDir $instDir -TestOnlyTrustSource
                $null = Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $src300Dir -ReleaseTag 'v3.0.0' -TestOnlyTrustSource
                $srv.Routes["HEAD /Adam5Wu/Antigravity-CachedRAMBuild/releases/latest"] = [pscustomobject]@{
                    StatusCode = 302
                    Headers    = @{ Location = "$($srv.BaseUrl)/releases/tag/v3.0.0" }
                    Body       = [byte[]]@()
                }
                $resFallthrough = Invoke-InRunspaceSession -Session $selfUpSess -CaptureConsoleStreams -ScriptText "Invoke-AimActionSelfUpdate -MaxProtocol 1 -TargetTag 'v3.0.1' -InstallDir '$($instDir.Replace("'", "''"))' -TestOnlyTrustSource -MockGitHubBaseUrl '$($srv.BaseUrl)'"
                Assert-Equal $resFallthrough.ExitCode 0 "Step (1)->(2) fallthrough failed: $($resFallthrough.Output)"
                Assert-True ($resFallthrough.Output -match 'STATUS=SYNC_OK') "Expected STATUS=SYNC_OK on Step (1)->(2) fallthrough (not SYNC_UP_TO_DATE): $($resFallthrough.Output)"
                Assert-True ($resFallthrough.Output -notmatch 'STATUS=SYNC_UP_TO_DATE') "Must not emit STATUS=SYNC_UP_TO_DATE when installed < TargetTag"
                $pjFall = Read-ProvisionerJson -ProvisionerJsonPath (Join-Path $instDir "provisioner.json") -TestOnlyTrustSource
                Assert-Equal $pjFall.version '3.0.1' "Step (2) fallthrough must install TargetTag v3.0.1"

                # 19j. Step (2) alignment (v4.0.0 protocol 2 schemaVersion 2 -> v3.0.0 protocol 1) + Step (3) schemaVersion 2 warning (mandatory exits 0 on alignment; fails closed on repeat)
                $null = Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $src400Dir -ReleaseTag 'v4.0.0' -TestOnlyTrustSource
                [System.IO.File]::WriteAllBytes((Join-Path $instDir "trusted-aim-releases.json"), $catSchema2Bytes)
                $pj400Raw = ([System.IO.File]::ReadAllText((Join-Path $instDir "provisioner.json"), $utf8NoBom)) | ConvertFrom-Json
                $pj400Raw.files.'trusted-aim-releases.json' = Get-FileSha256Hex -FilePath (Join-Path $instDir "trusted-aim-releases.json")
                [System.IO.File]::WriteAllText((Join-Path $instDir "provisioner.json"), (($pj400Raw | ConvertTo-Json -Depth 4) + "`n"), $utf8NoBom)

                $srv.Routes["HEAD /Adam5Wu/Antigravity-CachedRAMBuild/releases/latest"] = [pscustomobject]@{
                    StatusCode = 302
                    Headers    = @{ Location = "$($srv.BaseUrl)/releases/tag/v4.0.0" }
                    Body       = [byte[]]@()
                }
                $resAlignSchema2 = Invoke-InRunspaceSession -Session $selfUpSess -CaptureConsoleStreams -ScriptText "Invoke-AimActionSelfUpdate -MaxProtocol 1 -TargetTag 'v3.0.0' -InstallDir '$($instDir.Replace("'", "''"))' -TestOnlyTrustSource -MockGitHubBaseUrl '$($srv.BaseUrl)'"
                Assert-Equal $resAlignSchema2.ExitCode 0 "Mandatory Step (2) alignment with Step (3) schemaVersion 2 must exit 0: $($resAlignSchema2.Output)"
                Assert-True ($resAlignSchema2.Output -match 'STATUS=SYNC_OK') "Expected STATUS=SYNC_OK after Step (2) alignment: $($resAlignSchema2.Output)"
                Assert-True ($resAlignSchema2.Output -match 'WARNING:.*incompatible') "Expected incompatible schema warning when alignment succeeded: $($resAlignSchema2.Output)"
                $pjAlignedS2 = Read-ProvisionerJson -ProvisionerJsonPath (Join-Path $instDir "provisioner.json") -TestOnlyTrustSource
                Assert-Equal $pjAlignedS2.protocol 1 "Aligned install must be protocol 1"
                Assert-Equal $pjAlignedS2.version '3.0.0' "Aligned install must be v3.0.0"
                $alignedCatObj = ([System.IO.File]::ReadAllText((Join-Path $instDir "trusted-aim-releases.json"), $utf8NoBom)) | ConvertFrom-Json
                Assert-Equal ([int]$alignedCatObj.schemaVersion) 1 "Aligned install must restore schemaVersion 1 catalog"

                # Subsequent mandatory SelfUpdate (now $didAlignment = $false) must fail closed on schemaVersion 2
                $resRepeatSchema2 = Invoke-InRunspaceSession -Session $selfUpSess -CaptureConsoleStreams -ScriptText "Invoke-AimActionSelfUpdate -MaxProtocol 1 -TargetTag 'v3.0.0' -InstallDir '$($instDir.Replace("'", "''"))' -TestOnlyTrustSource -MockGitHubBaseUrl '$($srv.BaseUrl)'"
                Assert-Equal $resRepeatSchema2.ExitCode 1 "Repeat mandatory SelfUpdate without alignment must fail closed on schemaVersion 2"
                Assert-True ($resRepeatSchema2.Output -match "unsupported schemaVersion '2'") "Expected unsupported schemaVersion '2' error: $($resRepeatSchema2.Output)"

                # 19g. Smart catalog-only rollback + .tmp.<guid> cleanup when provisioner.json swap fails
                $origCatBytes = [System.IO.File]::ReadAllBytes((Join-Path $instDir "trusted-aim-releases.json"))
                $pjLockStream = [System.IO.File]::Open((Join-Path $instDir "provisioner.json"), [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
                try {
                    Assert-Throws {
                        Invoke-SmartCatalogOnlyUpdate -InstallDir $instDir -CatalogBytes $catV3Bytes -InstalledMeta (Read-ProvisionerJson -ProvisionerJsonPath (Join-Path $instDir "provisioner.json") -TestOnlyTrustSource) -NewCatalogVersion 3
                    } "" "Locked provisioner.json must fail Invoke-SmartCatalogOnlyUpdate"
                }
                finally {
                    $pjLockStream.Dispose()
                }
                $afterRollbackBytes = [System.IO.File]::ReadAllBytes((Join-Path $instDir "trusted-aim-releases.json"))
                Assert-Equal (Get-BytesSha256Hex -Bytes $afterRollbackBytes) (Get-BytesSha256Hex -Bytes $origCatBytes) "trusted-aim-releases.json must be rolled back on provisioner.json swap failure"
                $leftoverTmps = @(Get-ChildItem -LiteralPath $instDir -Force | Where-Object { $_.Name -match '\.(tmp|bak)\.' })
                Assert-Equal $leftoverTmps.Count 0 "Zero .tmp.<guid> or .bak.<guid> files may remain after rollback"

                # 19h. Integrity fail-closed under -BestEffort vs offline skip
                Set-MockReleaseRoutes -Server $srv -Tag 'v3.0.3' -ZipBytes $zipV302 -CatalogBytes $catV3Bytes -ZipShaOverride ('e' * 64)
                $srv.Routes["HEAD /Adam5Wu/Antigravity-CachedRAMBuild/releases/latest"] = [pscustomobject]@{
                    StatusCode = 302
                    Headers    = @{ Location = "$($srv.BaseUrl)/releases/tag/v3.0.3" }
                    Body       = [byte[]]@()
                }
                $resCorruptBest = Invoke-InRunspaceSession -Session $selfUpSess -CaptureConsoleStreams -ScriptText "Invoke-AimActionSelfUpdate -MaxProtocol 1 -BestEffort -InstallDir '$($instDir.Replace("'", "''"))' -TestOnlyTrustSource -MockGitHubBaseUrl '$($srv.BaseUrl)'"
                Assert-Equal $resCorruptBest.ExitCode 1 "SHA-256 mismatch MUST fail closed even with -BestEffort"
                Assert-True ($resCorruptBest.Output -match 'SHA-256 mismatch') "Expected SHA-256 mismatch: $($resCorruptBest.Output)"

                # Stop server -> offline
                Stop-LoopbackMockGitHubServer -Server $srv
                $deadUrl = $srv.BaseUrl
                $srv = $null

                $resOfflineBest = Invoke-InRunspaceSession -Session $selfUpSess -CaptureConsoleStreams -ScriptText "Invoke-AimActionSelfUpdate -MaxProtocol 1 -BestEffort -InstallDir '$($instDir.Replace("'", "''"))' -TestOnlyTrustSource -MockGitHubBaseUrl '$deadUrl'"
                Assert-Equal $resOfflineBest.ExitCode 0 "-BestEffort offline must exit 0: $($resOfflineBest.Output)"
                Assert-True ($resOfflineBest.Output -match 'STATUS=SYNC_SKIPPED_OFFLINE') "Expected STATUS=SYNC_SKIPPED_OFFLINE: $($resOfflineBest.Output)"

                $resOfflineMand = Invoke-InRunspaceSession -Session $selfUpSess -CaptureConsoleStreams -ScriptText "Invoke-AimActionSelfUpdate -MaxProtocol 1 -InstallDir '$($instDir.Replace("'", "''"))' -TestOnlyTrustSource -MockGitHubBaseUrl '$deadUrl'"
                Assert-Equal $resOfflineMand.ExitCode 1 "Mandatory offline SelfUpdate must fail"
        }
        finally {
            Close-TestRunspaceSession -Session $selfUpSess
            if ($null -ne $srv) {
                Stop-LoopbackMockGitHubServer -Server $srv
            }
        }
    }

    Assert-Test "20. InstallSelf (-ReleaseTag parity, ZipSlip/10-file/-LocalSourcePath, :Zone.Identifier stripping, ACL+DATA copy, CWD unlock) & Remove-InstalledProvisionerDir" {
        $caseOrigPsLoc = (Get-Location).ProviderPath
        $caseOrigEnvCwd = [System.Environment]::CurrentDirectory
        try {
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $catText = [System.IO.File]::ReadAllText((Join-Path $provDir "trusted-aim-releases.json"), $utf8NoBom)

            # 20a. -LocalSourcePath <zip> validation: ZipSlip, extra 11th file, missing file, non-Zone.Identifier ADS, and :Zone.Identifier stripping
            $instDir = Join-Path $testRoot "installself_zip_target"
            $zipOk = Join-Path $testRoot "prov_v300.zip"
            [System.IO.File]::WriteAllBytes($zipOk, (New-SyntheticProvisionerZipBytes -Meta @{ protocol = 1; version = '3.0.0'; releaseTag = 'v3.0.0' }))
            Set-Content -LiteralPath $zipOk -Stream "Zone.Identifier" -Value "[ZoneTransfer]`r`nZoneId=3"

            # ReleaseTag mismatch rejected
            Assert-Throws {
                Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $zipOk -ReleaseTag 'v3.0.9' -TestOnlyTrustSource
            } "ReleaseTag parity mismatch" "Mismatched -ReleaseTag must throw"

            # Non-:Zone.Identifier ADS on zip rejected
            Set-Content -LiteralPath $zipOk -Stream "badads" -Value "evil"
            Assert-Throws {
                Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $zipOk -ReleaseTag 'v3.0.0' -TestOnlyTrustSource
            } "unexpected alternate data stream" "Non-Zone.Identifier ADS on zip must throw"
            Remove-Item -LiteralPath $zipOk -Stream "badads" -Force

            # Valid zip carrying :Zone.Identifier succeeds and strips :Zone.Identifier in $instDir
            $rcZipOk = Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $zipOk -ReleaseTag 'v3.0.0' -TestOnlyTrustSource
            Assert-Equal $rcZipOk 0 "InstallSelf from :Zone.Identifier zip failed"

            # Verify hardened protected ACL + Users ReadAndExecute + zero ADS on all installed files
            $instAcl = [System.IO.Directory]::GetAccessControl($instDir)
            Assert-Equal $instAcl.AreAccessRulesProtected $true "Installed provisioner dir must have AreAccessRulesProtected=true"
            $usersRules = @($instAcl.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]) | Where-Object { $_.IdentityReference.Value -eq 'S-1-5-32-545' })
            Assert-True ($usersRules.Count -ge 1) "Installed provisioner dir must grant Users ReadAndExecute"
            foreach ($f in (Get-ChildItem -LiteralPath $instDir -Recurse -File)) {
                $streams = @(Get-Item -LiteralPath $f.FullName -Stream * | Where-Object { $_.Stream -ne ':$DATA' })
                Assert-Equal $streams.Count 0 "Installed file '$($f.Name)' must have zero non-DATA streams"
            }

            # ZipSlip, extra file, missing file
            $zipSlip = Join-Path $testRoot "prov_zipslip.zip"
            [System.IO.File]::WriteAllBytes($zipSlip, (New-SyntheticProvisionerZipBytes -Meta @{ protocol = 1; version = '3.0.0'; releaseTag = 'v3.0.0' } -ExtraEntryName '../evil.ps1'))
            Assert-Throws { Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $zipSlip -TestOnlyTrustSource } "ZipSlip" "ZipSlip entry must throw"

            $zipExtra = Join-Path $testRoot "prov_extra.zip"
            [System.IO.File]::WriteAllBytes($zipExtra, (New-SyntheticProvisionerZipBytes -Meta @{ protocol = 1; version = '3.0.0'; releaseTag = 'v3.0.0' } -ExtraEntryName 'extra.ps1'))
            Assert-Throws { Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $zipExtra -TestOnlyTrustSource } "unexpected entry" "Extra 11th file in zip must throw"

            $zipMissing = Join-Path $testRoot "prov_missing.zip"
            [System.IO.File]::WriteAllBytes($zipMissing, (New-SyntheticProvisionerZipBytes -Meta @{ protocol = 1; version = '3.0.0'; releaseTag = 'v3.0.0' } -OmitFiles @('lib/AimSelfUpdate.ps1')))
            Assert-Throws { Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $zipMissing -TestOnlyTrustSource } "missing required file" "Missing 10th file in zip must throw"

            # 20b. -LocalSourcePath <dir> with :Zone.Identifier (exempt + stripped) vs non-Zone.Identifier ADS (rejected)
            $airGapDir = Join-Path $testRoot "airgap_downloads_dir"
            New-SyntheticProvisionerDir -DestinationDir $airGapDir -MetaOverride @{ protocol = 1; version = '3.0.1'; releaseTag = 'v3.0.1' }
            $airGapEntry = Join-Path $airGapDir "Elevated-AimProvisioner.ps1"
            Set-Content -LiteralPath $airGapEntry -Stream "Zone.Identifier" -Value "[ZoneTransfer]`r`nZoneId=3"

            # Air-gapped dir with :Zone.Identifier passes InstallSelf (even with CWD held inside $instDir!)
            Set-Location -LiteralPath $instDir
            [System.Environment]::CurrentDirectory = $instDir
            $rcAirGap = Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $airGapDir -ReleaseTag 'v3.0.1' -TestOnlyTrustSource
            Assert-Equal $rcAirGap 0 "InstallSelf from air-gapped dir with :Zone.Identifier and CWD inside target failed"
            Assert-True (-not ((Get-Location).ProviderPath.TrimEnd('\').Equals($instDir.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase))) "Set-Location must move out of InstallDir"
            Assert-True (-not ([System.Environment]::CurrentDirectory.TrimEnd('\').Equals($instDir.TrimEnd('\'), [System.StringComparison]::OrdinalIgnoreCase))) "Environment.CurrentDirectory must move out of InstallDir"
            $installedEntryStreams = @(Get-Item -LiteralPath (Join-Path $instDir "Elevated-AimProvisioner.ps1") -Stream * | Where-Object { $_.Stream -ne ':$DATA' })
            Assert-Equal $installedEntryStreams.Count 0 ":Zone.Identifier must be stripped from installed Elevated-AimProvisioner.ps1"

            Set-Content -LiteralPath $airGapEntry -Stream "notzone" -Value "bad"
            Assert-Throws {
                Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $airGapDir -TestOnlyTrustSource
            } "Unexpected alternate data stream" "Air-gapped dir with non-Zone.Identifier ADS must be rejected"
            Remove-Item -LiteralPath $airGapEntry -Stream "notzone" -Force

            # 20c. Anti-downgrade enforcement on InstallSelf
            $src300 = Join-Path $testRoot "inst_v300"
            New-SyntheticProvisionerDir -DestinationDir $src300 -MetaOverride @{ protocol = 1; version = '3.0.0'; releaseTag = 'v3.0.0' }
            Assert-Throws {
                Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $src300 -TestOnlyTrustSource
            } "same-protocol version downgrade" "Same-protocol version downgrade 3.0.1 -> 3.0.0 must throw"

            # Same-version catalog downgrade rejected
            $catV5 = ($catText | ConvertFrom-Json)
            $catV5.catalogVersion = 5
            $src301Cat5 = Join-Path $testRoot "inst_v301_cat5"
            New-SyntheticProvisionerDir -DestinationDir $src301Cat5 -MetaOverride @{ protocol = 1; version = '3.0.1'; releaseTag = 'v3.0.1' } -CatalogOverride $catV5
            $null = Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $src301Cat5 -TestOnlyTrustSource
            Assert-Throws {
                Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $airGapDir -TestOnlyTrustSource
            } "same-protocol catalog downgrade" "Same-version catalog downgrade 5 -> 1 must throw"

            # Cross-protocol downgrade (protocol 2 -> 1) requires -AllowProtocolAlignment
            $srcProto2 = Join-Path $testRoot "inst_v400_p2"
            New-SyntheticProvisionerDir -DestinationDir $srcProto2 -MetaOverride @{ protocol = 2; version = '4.0.0'; releaseTag = 'v4.0.0' }
            $null = Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $srcProto2 -TestOnlyTrustSource
            Assert-Throws {
                Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $src301Cat5 -TestOnlyTrustSource
            } "without -AllowProtocolAlignment" "Cross-protocol downgrade without -AllowProtocolAlignment must throw"
            $rcAlignInst = Invoke-AimActionInstallSelf -InstallDir $instDir -LocalSourcePath $src301Cat5 -AllowProtocolAlignment -TestOnlyTrustSource
            Assert-Equal $rcAlignInst 0 "Cross-protocol alignment with -AllowProtocolAlignment failed"

            # 20d. Remove-InstalledProvisionerDir unlocks Win32 CWD + deletes cleanly + handles junctions safely
            Set-Location -LiteralPath $instDir
            [System.Environment]::CurrentDirectory = $instDir
            Remove-InstalledProvisionerDir -InstallDir $instDir -TestOnlyTrustSource
            Assert-Equal ([System.IO.Directory]::Exists($instDir)) $false "Remove-InstalledProvisionerDir must delete target dir even when CWD was inside it"

            $juncKeepTarget = Join-Path $testRoot "rem_junc_keep"
            $juncProvDir = Join-Path $testRoot "rem_junc_prov"
            [System.IO.Directory]::CreateDirectory($juncKeepTarget) | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $juncKeepTarget "keep.txt"), "safe")
            $null = & cmd /c mklink /J "`"$juncProvDir`"" "`"$juncKeepTarget`""
            Assert-Equal $LASTEXITCODE 0 "mklink /J failed"
        Remove-InstalledProvisionerDir -InstallDir $juncProvDir -TestOnlyTrustSource
        Assert-Equal ([System.IO.Directory]::Exists($juncProvDir)) $false "Junction InstallDir must be removed"
        Assert-Equal ([System.IO.File]::Exists((Join-Path $juncKeepTarget "keep.txt"))) $true "Junction target contents must NOT be deleted"
        }
        finally {
            try { Set-Location -LiteralPath $caseOrigPsLoc } catch {}
            try { [System.Environment]::CurrentDirectory = $caseOrigEnvCwd } catch {}
        }
    }

    Assert-Test "21. Get-AimTrustInspection & Invoke-InspectAimTrust non-empty AimInstallDir regression (not_installed, unrecorded, verified, drifted, signature_invalid)" {
        $emptyInspDir = Join-Path $testRoot "insp_empty"
        [System.IO.Directory]::CreateDirectory($emptyInspDir) | Out-Null
        $resNotInst = Get-AimTrustInspection -AimInstallDir $emptyInspDir -SkipServiceCheck
        Assert-Equal $resNotInst.status 'not_installed' "Empty AimInstallDir must report not_installed"
        Assert-Equal $resNotInst.installedFiles.Count 0 "not_installed must have empty installedFiles"

        $aimInspDir = Join-Path $testRoot "insp_aim_dir"
        $drvInspDir = Join-Path $testRoot "insp_drv_dir"
        [System.IO.Directory]::CreateDirectory($aimInspDir) | Out-Null
        [System.IO.Directory]::CreateDirectory($drvInspDir) | Out-Null
        $drvInspFile = Join-Path $drvInspDir "phdskmnt.sys"
        foreach ($fName in @('aim_ll.exe', 'aim_cli.exe', 'aimapi.dll', 'RamDiskUI.exe', 'RamDyn.exe', 'config.exe')) {
            [System.IO.File]::WriteAllText((Join-Path $aimInspDir $fName), "insp-$fName")
        }
        [System.IO.File]::WriteAllText($drvInspFile, "insp-driver")

        $hkcuInspBase = "Software\CachedRamBuildTest_" + [Guid]::NewGuid().ToString("N")
        $hkcuInspTrust = "$hkcuInspBase\TrustedAimDigests"
        $hkcuInspUninst = "$hkcuInspBase\UninstallAim"
        try {
            $ukInsp = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($hkcuInspUninst, $true)
            $ukInsp.SetValue('DisplayVersion', '20260420', [Microsoft.Win32.RegistryValueKind]::String)
            $ukInsp.Close()

            # Unmocked call on unsigned non-empty AimInstallDir: must return signature_invalid cleanly (no -FileMap ParameterBindingException)
            $resUnmockedSig = Get-AimTrustInspection -AimInstallDir $aimInspDir -DriverPath $drvInspFile -RegistryHive CurrentUser -RegistrySubKey $hkcuInspTrust -UninstallSubKey $hkcuInspUninst -SkipServiceCheck
            Assert-Equal $resUnmockedSig.status 'signature_invalid' "Unmocked unsigned files must yield signature_invalid"
            Assert-True ($resUnmockedSig.signatureErrors.Count -gt 0) "Unmocked signature_invalid must populate signatureErrors"
            Assert-True ($resUnmockedSig.manifestSha256 -match '^[0-9A-F]{64}$') "Unmocked inspection must compute manifestSha256 cleanly (no -FileMap binding error)"
            Assert-Equal $resUnmockedSig.installedFiles.Count 7 "Expected 7 installedFiles entries"

            $inspCatPath = Join-Path $testRoot "insp_catalog.json"
            $inspChild = Invoke-ProvisionerDotSourcedChild @"
`$script:mockSigErr = `$null
function Test-AimAuthenticodeSignerNonThrowing {
    param([string]`$FilePath, [string]`$ExpectedCommonName)
    return `$script:mockSigErr
}
`$script:DefaultAimInstallDir = '$($aimInspDir.Replace("'", "''"))'
function Resolve-AimDriverPath { param([string]`$DriverPath = '') return '$($drvInspFile.Replace("'", "''"))' }
function Get-Service { param([string]`$Name, [string]`$ErrorAction='') return [pscustomobject]@{ Name = 'phdskmnt'; Status = 'Running' } }

`$aimDir = '$($aimInspDir.Replace("'", "''"))'
`$drvFile = '$($drvInspFile.Replace("'", "''"))'
`$hive = [Microsoft.Win32.RegistryHive]::CurrentUser
`$trustSub = '$hkcuInspTrust'
`$uninstSub = '$hkcuInspUninst'

# 1. unrecorded (missing HKCU TrustedAimDigests subkey under Set-StrictMode -Version Latest, non-matching catalog)
`$rUnrec = Get-AimTrustInspection -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$trustSub -UninstallSubKey `$uninstSub -SkipServiceCheck
if (`$rUnrec.status -ne 'unrecorded' -or `$rUnrec.needsHklmSeed) {
    throw "Expected unrecorded with needsHklmSeed=false, got status=`$(`$rUnrec.status) seed=`$(`$rUnrec.needsHklmSeed)"
}

# 2. verified (pinned-unrecorded via matching catalog) -> Write-TrustedAimDigests -> verified (recorded) & Invoke-InspectAimTrust JSON
`$snapInsp = Get-InstalledAimBinarySnapshot -AimInstallDir `$aimDir -DriverPath `$drvFile
`$catPayload = [ordered]@{
    schemaVersion  = 1
    catalogVersion = 1
    defaultVersion = '20260420'
    releases       = [ordered]@{
        '20260420' = [ordered]@{
            url            = 'https://downloads.sourceforge.net/project/aim-toolkit/20260420/AIMtk.zip'
            bytes          = 12345
            archiveSha256  = ('A' * 64)
            installedFiles = `$snapInsp.Files
        }
    }
}
[System.IO.File]::WriteAllText('$($inspCatPath.Replace("'", "''"))', ((`$catPayload | ConvertTo-Json -Depth 6) + "`n"), [System.Text.UTF8Encoding]::new(`$false))

`$rPinnedUnrec = Get-AimTrustInspection -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$trustSub -UninstallSubKey `$uninstSub -CatalogPath '$($inspCatPath.Replace("'", "''"))' -SkipServiceCheck
if (`$rPinnedUnrec.status -ne 'verified' -or `$rPinnedUnrec.trustSource -ne 'pinned-unrecorded' -or (-not `$rPinnedUnrec.needsHklmSeed) -or (-not `$rPinnedUnrec.pinnedMatch)) {
    throw "Expected verified/pinned-unrecorded/needsHklmSeed=true, got: `$(`$rPinnedUnrec | ConvertTo-Json -Compress)"
}

Write-TrustedAimDigests -Snapshot `$snapInsp -DisplayVersion '20260420' -TrustSource 'pinned-install' -InstallerSha256 ('A' * 64) -RegistryHive `$hive -RegistrySubKey `$trustSub
`$rVerRec = Invoke-InspectAimTrust -CatalogPath '$($inspCatPath.Replace("'", "''"))' -RegistryHive `$hive -RegistrySubKey `$trustSub -AsJson
if (`$rVerRec.status -ne 'verified' -or `$rVerRec.needsHklmSeed -or `$rVerRec.trustSource -ne 'pinned-install' -or `$rVerRec.recordedVersion -ne '20260420') {
    throw "Expected recorded verified from Invoke-InspectAimTrust, got: `$(`$rVerRec | ConvertTo-Json -Compress)"
}

# 3. drifted (modify RamDyn.exe)
[System.IO.File]::WriteAllText((Join-Path `$aimDir 'RamDyn.exe'), 'insp-drifted-ramdyn')
`$rDrifted = Get-AimTrustInspection -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$trustSub -UninstallSubKey `$uninstSub -CatalogPath '$($inspCatPath.Replace("'", "''"))' -SkipServiceCheck
if (`$rDrifted.status -ne 'drifted' -or @(`$rDrifted.changedFiles | Where-Object { `$_.name -eq 'ramdyn.exe' -and `$_.kind -eq 'modified' }).Count -ne 1) {
    throw "Expected drifted with modified ramdyn.exe, got: `$(`$rDrifted | ConvertTo-Json -Compress)"
}

# 4. signature_invalid (mocked Test-AimAuthenticodeSignerNonThrowing error)
`$script:mockSigErr = 'Authenticode signature verification failed (mock).'
`$rMockSig = Get-AimTrustInspection -AimInstallDir `$aimDir -DriverPath `$drvFile -RegistryHive `$hive -RegistrySubKey `$trustSub -UninstallSubKey `$uninstSub -CatalogPath '$($inspCatPath.Replace("'", "''"))' -SkipServiceCheck
if (`$rMockSig.status -ne 'signature_invalid' -or `$rMockSig.signatureErrors.Count -lt 1) {
    throw "Expected signature_invalid with signatureErrors, got: `$(`$rMockSig | ConvertTo-Json -Compress)"
}
Write-Output 'INSPECT_AIM_TRUST_ALL_OK'
"@
            Assert-Equal $inspChild.ExitCode 0 "Get-AimTrustInspection child failed: $($inspChild.Output)"
            Assert-True ($inspChild.Output -match 'INSPECT_AIM_TRUST_ALL_OK') "Expected INSPECT_AIM_TRUST_ALL_OK"
            # Verify Invoke-InspectAimTrust -AsJson emitted valid JSON line
            $jsonLines = @($inspChild.Output -split "`r?`n" | Where-Object { $_ -match '^\{.*"status":"verified".*\}$' })
            Assert-Equal $jsonLines.Count 1 "Expected Invoke-InspectAimTrust -AsJson to emit verified JSON line"
        }
        finally {
            try { [Microsoft.Win32.Registry]::CurrentUser.DeleteSubKeyTree($hkcuInspBase, $false) } catch {}
        }
    }

    Assert-Test "22. Amendments A/B/C: admin-only staging ACL, steady-state ACL & drift detection, multi-entry SHA256SUMS.txt" {
        $amTestDir = Join-Path $testRoot "amendments_abc"
        $invForeignBacking = Join-Path $amTestDir "inv_foreign_subst"
        Reset-TestSubstBackingDir -BackingPath $script:substBacking
        $invForeignMapped = $false
        $invForeignDrive = ''
        $t22Sess = New-TestRunspaceSession
        try {
            $null = Invoke-InRunspaceSession -Session $t22Sess -CaptureConsoleStreams -ScriptText "Add-Type -AssemblyName System.ServiceProcess; . '$($provPath.Replace("'", "''"))' -TestOnlyTrustSource"
            [System.IO.Directory]::CreateDirectory($amTestDir) | Out-Null

            $amChild = Invoke-InRunspaceSession -Session $t22Sess -CaptureConsoleStreams -ScriptText @"
`$utf8 = New-Object System.Text.UTF8Encoding(`$false)
# C: multi-entry SHA256SUMS.txt (plugin zip + provisioner zip + catalog) parses cleanly
`$zHash = ('a' * 64)
`$pHash = ('b' * 64)
`$cHash = ('c' * 64)
`$sumsRaw = "`${zHash}  CRB-Provisioner.zip`n`${pHash}  cached-ram-build-v3.0.0.zip`n`${cHash}  trusted-aim-releases.json`n"
`$sumsMap = Read-VerifiedSha256Sums -SumsBytes (`$utf8.GetBytes(`$sumsRaw))
if (`$sumsMap['CRB-Provisioner.zip'] -ne `$zHash.ToUpperInvariant()) { throw 'Multi-entry sums zip mismatch' }
if (`$sumsMap['cached-ram-build-v3.0.0.zip'] -ne `$pHash.ToUpperInvariant()) { throw 'Multi-entry sums plugin entry missing' }
if (`$sumsMap['trusted-aim-releases.json'] -ne `$cHash.ToUpperInvariant()) { throw 'Multi-entry sums catalog mismatch' }

# A: New-OnDiskStagingRunDir must NOT grant invoking UserSid during active migration
`$stgBase = Join-Path '$($amTestDir.Replace("'", "''"))' 'stg_base'
[System.IO.Directory]::CreateDirectory(`$stgBase) | Out-Null
`$testSid = 'S-1-5-21-11111-22222-33333-1001'
`$runDir = New-OnDiskStagingRunDir -StagingBase `$stgBase -UserSid `$testSid
`$runAcl = [System.IO.Directory]::GetAccessControl(`$runDir)
if (-not `$runAcl.AreAccessRulesProtected) { throw 'OnDisk runDir must disable ACL inheritance' }
`$runSids = @(`$runAcl.GetAccessRules(`$true, `$false, [System.Security.Principal.SecurityIdentifier]) | ForEach-Object { `$_.IdentityReference.Value })
if (`$runSids -contains `$testSid) { throw 'OnDisk runDir must NOT grant UserSid during migration' }
if ((`$runSids -notcontains 'S-1-5-18') -or (`$runSids -notcontains 'S-1-5-32-544')) { throw 'OnDisk runDir must grant SYSTEM and Administrators' }

# Grant-OnDiskStagingRecoveryAccess only grants UserSid for STAGED_DATA_PRESERVED recovery
Grant-OnDiskStagingRecoveryAccess -RunStagingDir `$runDir -UserSid `$testSid
`$recAcl = [System.IO.Directory]::GetAccessControl(`$runDir)
`$recSids = @(`$recAcl.GetAccessRules(`$true, `$false, [System.Security.Principal.SecurityIdentifier]) | ForEach-Object { `$_.IdentityReference.Value })
if (`$recSids -notcontains `$testSid) { throw 'Recovery grant must add UserSid after stop' }

# Restore user access before cleanup
[System.IO.Directory]::SetAccessControl(`$runDir, (New-Object System.Security.AccessControl.DirectorySecurity))

# B: Steady-state ACL layout + drift detection (Standard, PrivateUserParent for temp & tests, SharedLocksDir for tests\.locks)
`$aclRoot = Join-Path '$($amTestDir.Replace("'", "''"))' 'ram_acl_root'
[System.IO.Directory]::CreateDirectory(`$aclRoot) | Out-Null
Set-CrbDirectorySteadyStateAcl -Path `$aclRoot
foreach (`$sub in @('builds', 'cache', 'plugins')) {
    `$sp = Join-Path `$aclRoot `$sub
    [System.IO.Directory]::CreateDirectory(`$sp) | Out-Null
    Set-CrbDirectorySteadyStateAcl -Path `$sp
}
`$tp = Join-Path `$aclRoot 'temp'
[System.IO.Directory]::CreateDirectory(`$tp) | Out-Null
Set-CrbDirectorySteadyStateAcl -Path `$tp -IsTempDir

`$testsDir = Join-Path `$aclRoot 'tests'
[System.IO.Directory]::CreateDirectory(`$testsDir) | Out-Null
Set-CrbDirectorySteadyStateAcl -Path `$testsDir -DirectoryRole 'PrivateUserParent'

`$testsLocksDir = Join-Path `$testsDir '.locks'
[System.IO.Directory]::CreateDirectory(`$testsLocksDir) | Out-Null
Set-CrbDirectorySteadyStateAcl -Path `$testsLocksDir -DirectoryRole 'SharedLocksDir'

# Conflicting -IsTempDir + -DirectoryRole 'Standard' must throw
`$threwConflict = `$false
try {
    Set-CrbDirectorySteadyStateAcl -Path `$testsDir -IsTempDir -DirectoryRole 'Standard'
} catch {
    `$threwConflict = `$_.Exception.Message -match 'Conflicting parameters'
}
if (-not `$threwConflict) { throw 'Expected conflicting -IsTempDir/-DirectoryRole error' }

`$chkOk = Test-RamDiskSteadyStateAcl -RootPath `$aclRoot -RequireLayoutDirs -SkipOwnerCheck
if (-not `$chkOk.compliant) { throw ("Expected compliant steady-state ACL, got: " + (`$chkOk.reasons -join '; ')) }
if (`$chkOk.issues.Count -ne 0 -or `$chkOk.reasons.Count -ne 0) { throw 'Expected zero issues and zero reasons on compliant ACL' }
foreach (`$expectedChecked in @(`$tp, `$testsDir, `$testsLocksDir)) {
    if (`$chkOk.checkedPaths -notcontains `$expectedChecked) { throw "checkedPaths missing '`$expectedChecked'" }
}

# Verify PrivateUserParent (temp & tests): exact non-inheritable rights, GetAccessControl(Owner|Access) readability, 0x9L drift & inheritable rejection
`$inhNone = [System.Security.AccessControl.InheritanceFlags]::None
`$inhOiCi = ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit)
`$propNone = [System.Security.AccessControl.PropagationFlags]::None
`$allowType = [System.Security.AccessControl.AccessControlType]::Allow
`$authSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-11')
`$expectedPrivateBits = [int64]0x200A4L

foreach (`$privDir in @(`$tp, `$testsDir)) {
    `$privAcl = [System.IO.Directory]::GetAccessControl(
        `$privDir,
        ([System.Security.AccessControl.AccessControlSections]::Owner -bor [System.Security.AccessControl.AccessControlSections]::Access)
    )
    `$authRules = @(`$privAcl.GetAccessRules(`$true, `$false, [System.Security.Principal.SecurityIdentifier]) | Where-Object { `$_.IdentityReference.Value -eq 'S-1-5-11' })
    if (`$authRules.Count -ne 1) { throw "Expected exactly 1 S-1-5-11 ACE on '`$privDir', got `$(`$authRules.Count)" }
    `$rPriv = ([int64][int]`$authRules[0].FileSystemRights) -band 0xFFFFFFFFL
    if (`$authRules[0].InheritanceFlags -ne `$inhNone -or `$authRules[0].PropagationFlags -ne `$propNone) {
        throw "PrivateUserParent S-1-5-11 ACE must be InheritanceFlags::None on '`$privDir'"
    }
    if ((`$rPriv -band `$expectedPrivateBits) -ne `$expectedPrivateBits) {
        throw ("PrivateUserParent missing CreateDirectories|Traverse|ReadAttributes|ReadPermissions on '`$privDir': 0x" + `$rPriv.ToString('X'))
    }
    if ((`$rPriv -band [int64]0x9L) -ne 0) {
        throw ("PrivateUserParent must not grant ListDirectory|ReadExtendedAttributes (0x9) on '`$privDir': 0x" + `$rPriv.ToString('X'))
    }
    `$singlePrivReasons = @(Test-CrbSingleSteadyStateAclTarget -TargetPath `$privDir -DirectoryRole 'PrivateUserParent' -SkipOwnerCheck)
    if (`$singlePrivReasons.Count -ne 0) { throw ("PrivateUserParent audit failed on '`$privDir': " + (`$singlePrivReasons -join '; ')) }
}

# PrivateUserParent drift: ListDirectory (0x1), ReadExtendedAttributes (0x8), inheritable ACE, missing ReadPermissions (0x20000)
foreach (`$badBit in @([System.Security.AccessControl.FileSystemRights]::ListDirectory, [System.Security.AccessControl.FileSystemRights]::ReadExtendedAttributes)) {
    `$dPriv = [System.IO.Directory]::GetAccessControl(`$testsDir)
    `$dPriv.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(`$authSid, `$badBit, `$inhNone, `$propNone, `$allowType)))
    [System.IO.Directory]::SetAccessControl(`$testsDir, `$dPriv)
    `$rBad = @(Test-CrbSingleSteadyStateAclTarget -TargetPath `$testsDir -DirectoryRole 'PrivateUserParent' -SkipOwnerCheck)
    if (`$rBad.Count -eq 0 -or (`$rBad -join ';') -notmatch 'list/read-extended-attributes') {
        throw "Expected 0x9L drift rejection for `$badBit on tests/ (got: `$(`$rBad -join '; '))"
    }
    Set-CrbDirectorySteadyStateAcl -Path `$testsDir -DirectoryRole 'PrivateUserParent'
}

`$dPrivInh = [System.IO.Directory]::GetAccessControl(`$testsDir)
`$dPrivInh.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(`$authSid, ([System.Security.AccessControl.FileSystemRights]::CreateDirectories -bor [System.Security.AccessControl.FileSystemRights]::ReadPermissions), [System.Security.AccessControl.InheritanceFlags]::ContainerInherit, `$propNone, `$allowType)))
[System.IO.Directory]::SetAccessControl(`$testsDir, `$dPrivInh)
`$rPrivInh = @(Test-CrbSingleSteadyStateAclTarget -TargetPath `$testsDir -DirectoryRole 'PrivateUserParent' -SkipOwnerCheck)
if (`$rPrivInh.Count -eq 0 -or (`$rPrivInh -join ';') -notmatch 'non-inheritable') {
    throw "Expected inheritable ACE rejection on PrivateUserParent (got: `$(`$rPrivInh -join '; '))"
}

Set-CrbDirectorySteadyStateAcl -Path `$testsDir -DirectoryRole 'PrivateUserParent'
`$dNoReadPerms = [System.IO.Directory]::GetAccessControl(`$testsDir)
foreach (`$ar in @(`$dNoReadPerms.GetAccessRules(`$true, `$false, [System.Security.Principal.SecurityIdentifier]) | Where-Object { `$_.IdentityReference.Value -eq 'S-1-5-11' })) {
    [void]`$dNoReadPerms.RemoveAccessRule(`$ar)
}
`$noRpRights = ([System.Security.AccessControl.FileSystemRights]::CreateDirectories -bor [System.Security.AccessControl.FileSystemRights]::Traverse -bor [System.Security.AccessControl.FileSystemRights]::ReadAttributes)
`$dNoReadPerms.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(`$authSid, `$noRpRights, `$inhNone, `$propNone, `$allowType)))
[System.IO.Directory]::SetAccessControl(`$testsDir, `$dNoReadPerms)
`$rNoRp = @(Test-CrbSingleSteadyStateAclTarget -TargetPath `$testsDir -DirectoryRole 'PrivateUserParent' -SkipOwnerCheck)
if (`$rNoRp.Count -eq 0 -or (`$rNoRp -join ';') -notmatch 'ReadPermissions') {
    throw "Expected missing ReadPermissions rejection on PrivateUserParent (got: `$(`$rNoRp -join '; '))"
}
Set-CrbDirectorySteadyStateAcl -Path `$testsDir -DirectoryRole 'PrivateUserParent'

# Verify SharedLocksDir (tests\.locks): (OI)(CI)(RX) + non-inheritable CreateFiles (0x2), reject inheritable 0x2 & CreateDirectories, cross-user overwrite safety
`$locksAcl = [System.IO.Directory]::GetAccessControl(`$testsLocksDir, ([System.Security.AccessControl.AccessControlSections]::Owner -bor [System.Security.AccessControl.AccessControlSections]::Access))
`$locksAuthRules = @(`$locksAcl.GetAccessRules(`$true, `$false, [System.Security.Principal.SecurityIdentifier]) | Where-Object { `$_.IdentityReference.Value -eq 'S-1-5-11' })
`$foundOiCiRx = `$false
`$foundNonInhCreateFiles = `$false
foreach (`$lr in `$locksAuthRules) {
    `$lrBits = ([int64][int]`$lr.FileSystemRights) -band 0xFFFFFFFFL
    if ((`$lrBits -band [int64]0x4L) -ne 0) {
        throw 'SharedLocksDir S-1-5-11 must never grant CreateDirectories (0x4)'
    }
    if ((`$lr.InheritanceFlags -eq `$inhOiCi) -and ((`$lrBits -band [int64]0x200A9L) -eq [int64]0x200A9L) -and ((`$lrBits -band [int64]0x2L) -eq 0)) {
        `$foundOiCiRx = `$true
    }
    if ((`$lr.InheritanceFlags -eq `$inhNone) -and ((`$lrBits -band [int64]0x2L) -eq [int64]0x2L)) {
        `$foundNonInhCreateFiles = `$true
    }
}
if (-not `$foundOiCiRx) { throw 'SharedLocksDir missing Authenticated Users (OI)(CI)(RX) ACE' }
if (-not `$foundNonInhCreateFiles) { throw 'SharedLocksDir missing non-inheritable Authenticated Users CreateFiles (0x2) ACE' }

# SharedLocksDir drift: inheritable 0x2 rejected, CreateDirectories rejected
`$dLocksInh2 = [System.IO.Directory]::GetAccessControl(`$testsLocksDir)
`$dLocksInh2.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(`$authSid, [System.Security.AccessControl.FileSystemRights]::CreateFiles, [System.Security.AccessControl.InheritanceFlags]::ObjectInherit, `$propNone, `$allowType)))
[System.IO.Directory]::SetAccessControl(`$testsLocksDir, `$dLocksInh2)
`$rLocksInh2 = @(Test-CrbSingleSteadyStateAclTarget -TargetPath `$testsLocksDir -DirectoryRole 'SharedLocksDir' -SkipOwnerCheck)
if (`$rLocksInh2.Count -eq 0 -or (`$rLocksInh2 -join ';') -notmatch 'must not inherit') {
    throw "Expected inheritable CreateFiles (0x2) rejection on SharedLocksDir (got: `$(`$rLocksInh2 -join '; '))"
}
Set-CrbDirectorySteadyStateAcl -Path `$testsLocksDir -DirectoryRole 'SharedLocksDir'

`$dLocksCd = [System.IO.Directory]::GetAccessControl(`$testsLocksDir)
`$dLocksCd.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(`$authSid, [System.Security.AccessControl.FileSystemRights]::CreateDirectories, `$inhNone, `$propNone, `$allowType)))
[System.IO.Directory]::SetAccessControl(`$testsLocksDir, `$dLocksCd)
`$rLocksCd = @(Test-CrbSingleSteadyStateAclTarget -TargetPath `$testsLocksDir -DirectoryRole 'SharedLocksDir' -SkipOwnerCheck)
if (`$rLocksCd.Count -eq 0 -or (`$rLocksCd -join ';') -notmatch 'CreateDirectories') {
    throw "Expected CreateDirectories rejection on SharedLocksDir (got: `$(`$rLocksCd -join '; '))"
}
Set-CrbDirectorySteadyStateAcl -Path `$testsLocksDir -DirectoryRole 'SharedLocksDir'

# 0x2 (CreateFiles) must remain forbidden on Standard (builds)
`$buildsPath = Join-Path `$aclRoot 'builds'
`$dBuildsCf = [System.IO.Directory]::GetAccessControl(`$buildsPath)
`$dBuildsCf.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(`$authSid, [System.Security.AccessControl.FileSystemRights]::CreateFiles, `$inhNone, `$propNone, `$allowType)))
[System.IO.Directory]::SetAccessControl(`$buildsPath, `$dBuildsCf)
`$rBuildsCf = @(Test-CrbSingleSteadyStateAclTarget -TargetPath `$buildsPath -DirectoryRole 'Standard' -SkipOwnerCheck)
if (`$rBuildsCf.Count -eq 0) { throw 'Standard role must still reject CreateFiles (0x2)' }
Set-CrbDirectorySteadyStateAcl -Path `$buildsPath

# Cross-user overwrite/delete safety on child lock file inside tests\.locks:
# CREATOR OWNER grants creator FullControl, while Authenticated Users (another user) inherits ReadAndExecute ONLY (zero write/append/delete bits)
`$sampleLockFile = Join-Path `$testsLocksDir '1234-133800000000000000-test-deadbeef.json'
[System.IO.File]::WriteAllText(`$sampleLockFile, '{"kind":"test"}', `$utf8)
try {
    `$lockFileAcl = [System.IO.File]::GetAccessControl(`$sampleLockFile)
    `$curIdentity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    `$curUserSid = `$curIdentity.User.Value
    `$isAdmin = ([System.Security.Principal.WindowsPrincipal]::new(`$curIdentity)).IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
    `$fileOwnerSid = `$lockFileAcl.GetOwner([System.Security.Principal.SecurityIdentifier]).Value
    if (-not (`$fileOwnerSid -eq `$curUserSid -or (`$isAdmin -and `$fileOwnerSid -eq 'S-1-5-32-544'))) {
        throw "Unexpected lock file owner '`$fileOwnerSid' (expected '`$curUserSid' or 'S-1-5-32-544' when elevated)"
    }
    `$lockRules = @(`$lockFileAcl.GetAccessRules(`$true, `$true, [System.Security.Principal.SecurityIdentifier]))
    `$lockAuthRules = @(`$lockRules | Where-Object { `$_.IdentityReference.Value -eq 'S-1-5-11' })
    if (`$lockAuthRules.Count -eq 0) { throw 'Child lock file must inherit Authenticated Users RX for cross-user lock visibility' }
    foreach (`$la in `$lockAuthRules) {
        `$laBits = ([int64][int]`$la.FileSystemRights) -band 0xFFFFFFFFL
        if ((`$laBits -band [int64]0xD0156L) -ne 0) {
            throw ("Cross-user lock file must NOT grant Authenticated Users write/append/delete rights (bits=0x" + `$laBits.ToString('X') + ')')
        }
        if ((`$laBits -band [int64]0x200A9L) -ne [int64]0x200A9L) {
            throw ("Cross-user lock file must grant Authenticated Users ReadAndExecute (bits=0x" + `$laBits.ToString('X') + ')')
        }
    }
    `$ownerFull = @(`$lockRules | Where-Object { `$_.IdentityReference.Value -eq `$fileOwnerSid -and ((([int64][int]`$_.FileSystemRights) -band [int64]0x1F01FFL) -eq [int64]0x1F01FFL) })
    if (`$ownerFull.Count -eq 0) {
        throw "Creator/owner '`$fileOwnerSid' must receive FullControl on own lock file via CREATOR OWNER:(OI)(CI)(IO)F"
    }
}
finally {
    if ([System.IO.File]::Exists(`$sampleLockFile)) { [System.IO.File]::Delete(`$sampleLockFile) }
}

# Drift check 1: extra user ACE on root must fail compliance and emit matching reasons & issues
`$driftedSec = [System.IO.Directory]::GetAccessControl(`$aclRoot)
`$driftedSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(([System.Security.Principal.SecurityIdentifier]`$testSid), 'FullControl', `$inhOiCi, 'None', 'Allow')))
[System.IO.Directory]::SetAccessControl(`$aclRoot, `$driftedSec)
`$chkDrift1 = Test-RamDiskSteadyStateAcl -RootPath `$aclRoot -RequireLayoutDirs -SkipOwnerCheck
if (`$chkDrift1.compliant) { throw 'Expected drift when non-admin SID granted FullControl on root' }
if (`$chkDrift1.issues.Count -eq 0 -or (`$chkDrift1.issues -join '|') -ne (`$chkDrift1.reasons -join '|')) { throw 'Test-RamDiskSteadyStateAcl must populate matching reasons and issues arrays' }

# Verify Get-CrbConfiguredTempRelInfo derives TempRelPath from active config.json rootSubfolder
`$cfgTmpPath = Join-Path '$($amTestDir.Replace("'", "''"))' 'cfg_temprel.json'
[System.IO.File]::WriteAllText(`$cfgTmpPath, '{"schemaVersion":1,"volume":{"driveLetter":"r"},"build":{"rootSubfolder":"crb/sub"}}', `$utf8)
`$relInfo = Get-CrbConfiguredTempRelInfo -ConfigPath `$cfgTmpPath
if (`$relInfo.DriveLetter -ne 'R' -or `$relInfo.TempRelPath -ne 'crb\sub\temp') { throw ("Unexpected TempRelInfo: " + `$relInfo.DriveLetter + ' / ' + `$relInfo.TempRelPath) }

# Restore root & drift temp with RX -> must fail compliance
Set-CrbDirectorySteadyStateAcl -Path `$aclRoot
`$tempDrift = [System.IO.Directory]::GetAccessControl(`$tp)
`$tempDrift.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(([System.Security.Principal.SecurityIdentifier]'S-1-5-11'), 'ReadAndExecute', `$inhOiCi, 'None', 'Allow')))
[System.IO.Directory]::SetAccessControl(`$tp, `$tempDrift)
`$chkDrift2 = Test-RamDiskSteadyStateAcl -RootPath `$aclRoot -RequireLayoutDirs -SkipOwnerCheck
if (`$chkDrift2.compliant) { throw 'Expected drift when Authenticated Users granted ReadAndExecute on temp/' }

Write-Output 'AMENDMENTS_ABC_OK'
"@
            Assert-Equal $amChild.ExitCode 0 "Amendments A/B/C test failed: $($amChild.Output)"
            Assert-True ($amChild.Output -match 'AMENDMENTS_ABC_OK') "Expected AMENDMENTS_ABC_OK"

            # Get-CrbAimDiskInventory: -RequireLayoutDirs on active drive flags pre-upgrade missing tests/tests\.locks as aclDrift, while foreign AIM disks remain existence-only
            $actDrive = $script:substDrive
            [System.IO.Directory]::CreateDirectory($invForeignBacking) | Out-Null
            $invForeignDrive = New-TestSubstDrive -BackingPath $invForeignBacking -ExcludeLetters @($actDrive)
            $invForeignMapped = $true

            # Pre-upgrade active drive layout: root + builds/cache/plugins/temp (NO tests or tests\.locks)
            Set-CrbDirectorySteadyStateAcl -Path "${actDrive}:\"
            foreach ($sub in @('builds', 'cache', 'plugins')) {
                $sp = "${actDrive}:\${sub}"
                [System.IO.Directory]::CreateDirectory($sp) | Out-Null
                Set-CrbDirectorySteadyStateAcl -Path $sp
            }
            $actTemp = "${actDrive}:\temp"
            [System.IO.Directory]::CreateDirectory($actTemp) | Out-Null
            Set-CrbDirectorySteadyStateAcl -Path $actTemp -DirectoryRole 'PrivateUserParent'

            # Foreign AIM disk: root hardened only (no CRB layout subdirs)
            Set-CrbDirectorySteadyStateAcl -Path "${invForeignDrive}:\"

            $invCfgPath = Join-Path $amTestDir "inv_active_cfg.json"
            $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText($invCfgPath, "{`"schemaVersion`":1,`"volume`":{`"driveLetter`":`"$actDrive`"},`"build`":{`"rootSubfolder`":`"`"}}", $utf8NoBom)

            $invChild = Invoke-InRunspaceSession -Session $t22Sess -CaptureConsoleStreams -ScriptText @"
`$actDrv = '$actDrive'
`$forDrv = '$invForeignDrive'
`$cfgPath = '$($invCfgPath.Replace("'", "''"))'
`$isAdmin = `$(if ('$($script:IsCurrentAdmin)' -eq 'True') { `$true } else { `$false })

function Get-CrbAimRegistryDiskMap {
    param(`$RegistryHive, [string]`$RegistrySubKey='')
    `$used = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    [void]`$used.Add(`$actDrv)
    [void]`$used.Add(`$forDrv)
    return [pscustomobject]@{ RegDisks = @{}; UsedLetters = `$used }
}
function Get-CimMountedAimDiskMap {
    `$used = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    [void]`$used.Add(`$actDrv)
    [void]`$used.Add(`$forDrv)
    `$mounted = @{
        `$actDrv = @{ driveLetter = `$actDrv; volumeName = 'RAMBUILD'; totalBytes = 4GB; freeBytes = 3GB; fileSystem = 'NTFS'; diskSizeBytes = 4GB; model = 'Arsenal Virtual' }
        `$forDrv = @{ driveLetter = `$forDrv; volumeName = 'FOREIGN';  totalBytes = 2GB; freeBytes = 2GB; fileSystem = 'NTFS'; diskSizeBytes = 2GB; model = 'Arsenal Virtual' }
    }
    return [pscustomobject]@{ MountedByLetter = `$mounted; UsedLetters = `$used }
}

`$inv1 = Get-CrbAimDiskInventory -ConfigPath `$cfgPath
`$actDisk1 = @(`$inv1.Disks | Where-Object { `$_.driveLetter -eq `$actDrv })[0]
`$forDisk1 = @(`$inv1.Disks | Where-Object { `$_.driveLetter -eq `$forDrv })[0]

if (`$actDisk1.steadyStateAcl.compliant) { throw 'Pre-upgrade active drive missing tests/ must report compliant=false' }
if (`$actDisk1.steadyStateAcl.checkedPaths -notcontains "`${actDrv}:\tests" -or `$actDisk1.steadyStateAcl.checkedPaths -notcontains "`${actDrv}:\tests\.locks") {
    throw 'Active drive inventory must audit tests and tests\.locks via -RequireLayoutDirs'
}
`$actReasonsStr1 = (`$actDisk1.steadyStateAcl.reasons -join '; ')
if (`$actReasonsStr1 -notmatch "Directory missing: '`${actDrv}:\\tests'\." -or `$actReasonsStr1 -notmatch "Directory missing: '`${actDrv}:\\tests\\\.locks'\.") {
    throw "Expected missing tests/ and tests\.locks reasons on active drive, got: `$actReasonsStr1"
}

if (`$forDisk1.steadyStateAcl.checkedPaths.Count -ne 1 -or `$forDisk1.steadyStateAcl.checkedPaths[0] -ne "`${forDrv}:\") {
    throw ("Foreign AIM disk must remain in existence-only mode, checkedPaths=" + (`$forDisk1.steadyStateAcl.checkedPaths -join ','))
}
if ((`$forDisk1.steadyStateAcl.reasons -join '; ') -match 'Directory missing') {
    throw "Foreign AIM disk must not flag missing CRB layout dirs: `$(`$forDisk1.steadyStateAcl.reasons -join '; ')"
}

# Upgrade active drive via Set-RamDiskSteadyStateAcl -> tests and tests\.locks created & compliant (modulo Non-admin owner when non-elevated)
Set-RamDiskSteadyStateAcl -DriveLetter `$actDrv
`$inv2 = Get-CrbAimDiskInventory -ConfigPath `$cfgPath
`$actDisk2 = @(`$inv2.Disks | Where-Object { `$_.driveLetter -eq `$actDrv })[0]
`$nonOwnerIssues = @(`$actDisk2.steadyStateAcl.reasons | Where-Object { `$_ -notmatch '^Non-admin owner' })
if (`$nonOwnerIssues.Count -ne 0) {
    throw ("Upgraded active drive should have zero non-owner ACL issues, got: " + (`$nonOwnerIssues -join '; '))
}
if (`$isAdmin -and (-not `$actDisk2.steadyStateAcl.compliant)) {
    throw ("Elevated upgraded active drive must be compliant=true, got: " + (`$actDisk2.steadyStateAcl.reasons -join '; '))
}

Write-Output 'INVENTORY_REQUIRE_LAYOUT_OK'
"@
            Assert-Equal $invChild.ExitCode 0 "Get-CrbAimDiskInventory -RequireLayoutDirs child failed: $($invChild.Output)"
            Assert-True ($invChild.Output -match 'INVENTORY_REQUIRE_LAYOUT_OK') "Expected INVENTORY_REQUIRE_LAYOUT_OK"

            # Test-VolumeHasUserData & Get-VolumeMigrationExcludeDirs excluding <RamRoot>\tests in both subfoldered and root layouts
            Reset-TestSubstBackingDir -BackingPath $script:substBacking
            $xdSub = @(Get-VolumeMigrationExcludeDirs -OldDriveUpper $actDrive -TempRelPath 'rambuild\temp')
            Assert-True ($xdSub -contains "${actDrive}:\rambuild\temp") "Subfoldered exclude must include rambuild\temp"
            Assert-True ($xdSub -contains "${actDrive}:\rambuild\tests") "Subfoldered exclude must include rambuild\tests"

            $subLocks = "${actDrive}:\rambuild\tests\.locks"
            $subRun = "${actDrive}:\rambuild\tests\adam_1001\proj-20261227-abc123"
            $subTempDir = "${actDrive}:\rambuild\temp"
            $subBuildsDir = "${actDrive}:\rambuild\builds"
            [System.IO.Directory]::CreateDirectory($subLocks) | Out-Null
            [System.IO.Directory]::CreateDirectory($subRun) | Out-Null
            [System.IO.Directory]::CreateDirectory($subTempDir) | Out-Null
            [System.IO.Directory]::CreateDirectory($subBuildsDir) | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $subTempDir "junk.tmp"), "ignored-temp")
            [System.IO.File]::WriteAllText((Join-Path $subLocks "123-456-test-deadbeef.json"), "{}")
            [System.IO.File]::WriteAllText((Join-Path $subRun "scratch.tmp"), "ignored-tests")
            Assert-Equal (Test-VolumeHasUserData -DriveLetter $actDrive -TempRelPath 'rambuild\temp') $false "Subfoldered files strictly in temp and tests must yield false"
            [System.IO.File]::WriteAllText((Join-Path $subBuildsDir "real.txt"), "user-data")
            Assert-Equal (Test-VolumeHasUserData -DriveLetter $actDrive -TempRelPath 'rambuild\temp') $true "Subfoldered file in builds must yield true"

            Reset-TestSubstBackingDir -BackingPath $script:substBacking
            $xdRootTemp = @(Get-VolumeMigrationExcludeDirs -OldDriveUpper $actDrive -TempRelPath 'temp')
            Assert-True ($xdRootTemp -contains "${actDrive}:\temp") "Root-temp exclude must include temp"
            Assert-True ($xdRootTemp -contains "${actDrive}:\tests") "Root-temp exclude must include tests"
            $xdRootEmpty = @(Get-VolumeMigrationExcludeDirs -OldDriveUpper $actDrive -TempRelPath '')
            Assert-True ($xdRootEmpty -contains "${actDrive}:\tests") "Empty TempRelPath exclude must include tests"

            $rootLocks = "${actDrive}:\tests\.locks"
            $rootRun = "${actDrive}:\tests\adam_1001\proj-20261227-def456"
            $rootTempDir = "${actDrive}:\temp"
            $rootBuildsDir = "${actDrive}:\builds"
            [System.IO.Directory]::CreateDirectory($rootLocks) | Out-Null
            [System.IO.Directory]::CreateDirectory($rootRun) | Out-Null
            [System.IO.Directory]::CreateDirectory($rootTempDir) | Out-Null
            [System.IO.Directory]::CreateDirectory($rootBuildsDir) | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $rootTempDir "junk.tmp"), "ignored-temp")
            [System.IO.File]::WriteAllText((Join-Path $rootLocks "789-012-test-cafebabe.json"), "{}")
            [System.IO.File]::WriteAllText((Join-Path $rootRun "scratch.tmp"), "ignored-tests")
            Assert-Equal (Test-VolumeHasUserData -DriveLetter $actDrive -TempRelPath 'temp') $false "Root layout files strictly in temp and tests must yield false"
            Remove-Item -LiteralPath $rootTempDir -Recurse -Force
            Assert-Equal (Test-VolumeHasUserData -DriveLetter $actDrive -TempRelPath '') $false "Empty TempRelPath with files strictly in tests must yield false"
            [System.IO.File]::WriteAllText((Join-Path $rootBuildsDir "real.txt"), "user-data")
            Assert-Equal (Test-VolumeHasUserData -DriveLetter $actDrive -TempRelPath 'temp') $true "Root layout file in builds with TempRelPath='temp' must yield true"
            Assert-Equal (Test-VolumeHasUserData -DriveLetter $actDrive -TempRelPath '') $true "Root layout file in builds with empty TempRelPath must yield true"
        }
        finally {
            Close-TestRunspaceSession -Session $t22Sess
            if ($invForeignMapped) { Remove-TestSubstDrive -DriveLetter $invForeignDrive }
            Reset-TestDirectoryAclTree -RootPath $amTestDir
            Reset-TestSubstBackingDir -BackingPath $script:substBacking
        }
    }

    Invoke-RegisteredCrbTests -Salt 'ProvisionerContract'
}
finally {
    Close-TestRunspaceSession -Session $script:cliRunspaceSess
    try { Set-Location -LiteralPath $origPsLoc } catch {}
    try { [System.Environment]::CurrentDirectory = $origEnvCwd } catch {}
    if ($script:substMapped) {
        Remove-TestSubstDrive -DriveLetter $script:substDrive
    }
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $fixedTestRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-CrbTestSuite -SuiteName "Provisioner Contract"
