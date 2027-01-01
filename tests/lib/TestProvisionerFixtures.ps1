#Requires -Version 5.1
<#
.SYNOPSIS
    Shared synthetic provisioner directory/zip builders and loopback mock GitHub HTTP server
    for CRB ProvisionerContract test suites.
#>

Set-StrictMode -Version Latest

function Resolve-CrbTestProvisionerDir {
    param([string]$ProvisionerDir = '')
    if (-not [string]::IsNullOrWhiteSpace($ProvisionerDir)) {
        return $ProvisionerDir
    }
    $repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
    return (Join-Path $repoRoot 'provisioner')
}

function New-SyntheticProvisionerDir {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$DestinationDir,

        [Parameter(Mandatory = $false)]
        [string]$ProvisionerDir = '',

        [Parameter(Mandatory = $false)]
        [hashtable]$MetaOverride = $null,

        [Parameter(Mandatory = $false)]
        [object]$CatalogOverride = $null,

        [Parameter(Mandatory = $false)]
        [switch]$WriteProvisionerJson
    )

    $effProvDir = Resolve-CrbTestProvisionerDir -ProvisionerDir $ProvisionerDir
    $effProvPath = Join-Path $effProvDir 'Elevated-AimProvisioner.ps1'
    $effRepoRoot = Split-Path -Parent $effProvDir

    if (-not [System.IO.Directory]::Exists($DestinationDir)) {
        [void][System.IO.Directory]::CreateDirectory($DestinationDir)
    }
    $libDst = Join-Path $DestinationDir 'lib'
    if (-not [System.IO.Directory]::Exists($libDst)) {
        [void][System.IO.Directory]::CreateDirectory($libDst)
    }

    [System.IO.File]::WriteAllBytes((Join-Path $DestinationDir 'Elevated-AimProvisioner.ps1'), [System.IO.File]::ReadAllBytes($effProvPath))
    foreach ($libFile in (Get-ChildItem -LiteralPath (Join-Path $effProvDir 'lib') -Filter '*.ps1' -File)) {
        [System.IO.File]::WriteAllBytes((Join-Path $libDst $libFile.Name), [System.IO.File]::ReadAllBytes($libFile.FullName))
    }
    $sharedSafeDel = Join-Path $effRepoRoot 'shared\ps\SafeDelete.ps1'
    [System.IO.File]::WriteAllBytes((Join-Path $libDst 'SafeDelete.ps1'), [System.IO.File]::ReadAllBytes($sharedSafeDel))
    $sharedPsPrim = Join-Path $effRepoRoot 'shared\ps\PsPrimitives.ps1'
    [System.IO.File]::WriteAllBytes((Join-Path $libDst 'PsPrimitives.ps1'), [System.IO.File]::ReadAllBytes($sharedPsPrim))

    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    if ($null -ne $MetaOverride) {
        $metaText = ($MetaOverride | ConvertTo-Json -Depth 4) + "`n"
        [System.IO.File]::WriteAllText((Join-Path $DestinationDir 'manifest-meta.json'), $metaText, $utf8NoBom)
    }
    else {
        [System.IO.File]::WriteAllBytes((Join-Path $DestinationDir 'manifest-meta.json'), [System.IO.File]::ReadAllBytes((Join-Path $effProvDir 'manifest-meta.json')))
    }

    if ($null -ne $CatalogOverride) {
        $catText = if ($CatalogOverride -is [string]) { $CatalogOverride } else { ($CatalogOverride | ConvertTo-Json -Depth 8) + "`n" }
        [System.IO.File]::WriteAllText((Join-Path $DestinationDir 'trusted-aim-releases.json'), $catText, $utf8NoBom)
    }
    else {
        [System.IO.File]::WriteAllBytes((Join-Path $DestinationDir 'trusted-aim-releases.json'), [System.IO.File]::ReadAllBytes((Join-Path $effProvDir 'trusted-aim-releases.json')))
    }

    if ($WriteProvisionerJson) {
        $metaObj = ([System.IO.File]::ReadAllText((Join-Path $DestinationDir 'manifest-meta.json'), $utf8NoBom)) | ConvertFrom-Json
        $catObj = ([System.IO.File]::ReadAllText((Join-Path $DestinationDir 'trusted-aim-releases.json'), $utf8NoBom)) | ConvertFrom-Json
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
            'lib/PsPrimitives.ps1',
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
        [System.IO.File]::WriteAllText((Join-Path $DestinationDir 'provisioner.json'), (($pj | ConvertTo-Json -Depth 4) + "`n"), $utf8NoBom)
    }
}

function New-SyntheticProvisionerZipBytes {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [hashtable]$Meta,

        [Parameter(Mandatory = $false)]
        [string]$ProvisionerDir = '',

        [Parameter(Mandatory = $false)]
        [object]$CatalogOverride = $null,

        [Parameter(Mandatory = $false)]
        [string[]]$OmitFiles = @(),

        [Parameter(Mandatory = $false)]
        [string]$ExtraEntryName = '',

        [Parameter(Mandatory = $false)]
        [string]$ExtraEntryContent = 'extra'
    )

    $effProvDir = Resolve-CrbTestProvisionerDir -ProvisionerDir $ProvisionerDir
    $effRepoRoot = Split-Path -Parent $effProvDir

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
        'lib/PsPrimitives.ps1',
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
                    [System.IO.File]::ReadAllBytes((Join-Path $effRepoRoot 'shared\ps\SafeDelete.ps1'))
                }
                elseif ($rp -eq 'lib/PsPrimitives.ps1') {
                    [System.IO.File]::ReadAllBytes((Join-Path $effRepoRoot 'shared\ps\PsPrimitives.ps1'))
                }
                else {
                    [System.IO.File]::ReadAllBytes((Join-Path $effProvDir ($rp -replace '/', '\')))
                }
                $entry = $arch.CreateEntry($rp, [System.IO.Compression.CompressionLevel]::NoCompression)
                $es = $entry.Open()
                try { $es.Write($bytes, 0, $bytes.Length) } finally { $es.Dispose() }
            }
            if (-not [string]::IsNullOrEmpty($ExtraEntryName)) {
                $eb = $utf8NoBom.GetBytes($ExtraEntryContent)
                $ee = $arch.CreateEntry($ExtraEntryName, [System.IO.Compression.CompressionLevel]::NoCompression)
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
    [CmdletBinding()]
    param()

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
            $resp.ContentLength64 = $bodyBytes.Length
            if (-not $req.HttpMethod.Equals('HEAD', [System.StringComparison]::OrdinalIgnoreCase) -and $bodyBytes.Length -gt 0) {
                $resp.OutputStream.Write($bodyBytes, 0, $bodyBytes.Length)
            }
            $resp.Close()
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
        throw 'Timed out starting loopback mock HTTP server.'
    }
    if ($null -ne $startupError['Error']) {
        try { $ps.Dispose() } catch {}
        try { $rs.Close(); $rs.Dispose() } catch {}
        throw "Failed starting loopback mock HTTP server: $($startupError['Error'])"
    }

    return [pscustomobject]@{
        BaseUrl     = "http://127.0.0.1:${port}/Adam5Wu/Antigravity-CachedRAMBuild"
        Origin      = "http://127.0.0.1:${port}"
        Port        = $port
        Routes      = $routes
        Requests    = $requests
        Runspace    = $rs
        PowerShell  = $ps
        AsyncHandle = $asyncHandle
        ReadyEvent  = $readyEvent
    }
}

function Stop-LoopbackMockGitHubServer {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        [pscustomobject]$Server
    )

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
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [pscustomobject]$Server,

        [Parameter(Mandatory = $true)]
        [string]$Tag,

        [Parameter(Mandatory = $true)]
        [byte[]]$ZipBytes,

        [Parameter(Mandatory = $true)]
        [byte[]]$CatalogBytes,

        [Parameter(Mandatory = $false)]
        [string]$ZipShaOverride = '',

        [Parameter(Mandatory = $false)]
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

function Invoke-ProvisionerDotSourcedChild {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$BodyScript,

        [Parameter(Mandatory = $false)]
        [string]$ProvisionerPath = ''
    )

    $effProvPath = if (-not [string]::IsNullOrWhiteSpace($ProvisionerPath)) {
        $ProvisionerPath
    }
    else {
        Join-Path (Resolve-CrbTestProvisionerDir) 'Elevated-AimProvisioner.ps1'
    }
    $fullScript = @"
`$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
Add-Type -AssemblyName System.ServiceProcess
. '$($effProvPath.Replace("'", "''"))' -TestOnlyTrustSource
$BodyScript
"@
    return Invoke-InProcessPowerShell -CaptureConsoleStreams -ScriptText $fullScript
}

function Reset-TestDirectoryAclTree {
    [CmdletBinding()]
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
    [CmdletBinding()]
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
            if (($_.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                try { [System.IO.Directory]::Delete($_.FullName, $false) } catch { try { [System.IO.File]::Delete($_.FullName) } catch {} }
            }
            else {
                Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }
    else {
        [void][System.IO.Directory]::CreateDirectory($BackingPath)
    }
}
