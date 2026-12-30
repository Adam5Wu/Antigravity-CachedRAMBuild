#Requires -Version 5.1
<#
.SYNOPSIS
    Shared in-process PowerShell runspace execution helpers for CRB test suites.
#>

Set-StrictMode -Version Latest

$script:CrbTestRunspaceHostSource = @'
using System;
using System.Globalization;
using System.Management.Automation.Host;
using System.Threading;

public sealed class CrbTestRunspaceHost : PSHost
{
    private readonly Guid _instanceId = Guid.NewGuid();
    private readonly Version _version = new Version(1, 0);
    private int? _exitCode;

    public int? ExitCode
    {
        get { return _exitCode; }
    }

    public override CultureInfo CurrentCulture
    {
        get { return Thread.CurrentThread.CurrentCulture; }
    }

    public override CultureInfo CurrentUICulture
    {
        get { return Thread.CurrentThread.CurrentUICulture; }
    }

    public override Guid InstanceId
    {
        get { return _instanceId; }
    }

    public override string Name
    {
        get { return "CrbTestRunspaceHost"; }
    }

    public override PSHostUserInterface UI
    {
        get { return null; }
    }

    public override Version Version
    {
        get { return _version; }
    }

    public override void EnterNestedPrompt()
    {
    }

    public override void ExitNestedPrompt()
    {
    }

    public override void NotifyBeginApplication()
    {
    }

    public override void NotifyEndApplication()
    {
    }

    public override void SetShouldExit(int exitCode)
    {
        _exitCode = exitCode;
    }

    public void ResetExitCode()
    {
        _exitCode = null;
    }
}
'@

if (-not ('CrbTestRunspaceHost' -as [type])) {
    $precompiledDll = $env:CRB_TEST_RUNSPACE_DLL
    if (-not [string]::IsNullOrWhiteSpace($precompiledDll) -and [System.IO.File]::Exists($precompiledDll)) {
        try {
            Add-Type -Path $precompiledDll -ErrorAction Stop
        }
        catch {
            Add-Type -TypeDefinition $script:CrbTestRunspaceHostSource
        }
    }
    else {
        Add-Type -TypeDefinition $script:CrbTestRunspaceHostSource
    }
}

$script:CrbDefaultInProcessSession = $null
$script:CrbDefaultCliRunspaceSession = $null

function Export-CrbTestRunspaceDll {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$OutputPath
    )

    $dir = Split-Path -Parent $OutputPath
    if (-not [string]::IsNullOrWhiteSpace($dir) -and (-not [System.IO.Directory]::Exists($dir))) {
        [System.IO.Directory]::CreateDirectory($dir) | Out-Null
    }
    if (-not [System.IO.File]::Exists($OutputPath)) {
        Add-Type -TypeDefinition $script:CrbTestRunspaceHostSource -OutputAssembly $OutputPath
    }
    return $OutputPath
}

function New-TestRunspaceSession {
    [CmdletBinding()]
    param()

    $rsHost = New-Object CrbTestRunspaceHost
    $iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    $rs = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace($rsHost, $iss)
    $rs.ThreadOptions = [System.Management.Automation.Runspaces.PSThreadOptions]::UseNewThread
    $rs.Open()

    return [pscustomobject]@{
        Host     = $rsHost
        Runspace = $rs
    }
}

function Close-TestRunspaceSession {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]
        $Session
    )

    if ($null -eq $Session) {
        return
    }
    $rsProp = $Session.PSObject.Properties['Runspace']
    $rs = if ($null -ne $rsProp) { $rsProp.Value } else { $null }
    if ($null -ne $rs) {
        try { $rs.Close() } catch {}
        try { $rs.Dispose() } catch {}
    }
}

function Invoke-InRunspaceSession {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        $Session,

        [Parameter(Mandatory = $true)]
        [string]$ScriptText,

        [Parameter(Mandatory = $false)]
        [hashtable]$EnvOverrides = @{},

        [Parameter(Mandatory = $false)]
        [string]$WorkingDirectory = '',

        [Parameter(Mandatory = $false)]
        [hashtable]$Variables = @{},

        [Parameter(Mandatory = $false)]
        [switch]$CaptureConsoleStreams
    )

    $null = $CaptureConsoleStreams
    if ($null -eq $Session -or $null -eq $Session.Runspace -or $null -eq $Session.Host) {
        throw 'Invalid test runspace session.'
    }

    $rsHost = $Session.Host
    $rs = $Session.Runspace

    $origEnv = @{}
    $procVars = [Environment]::GetEnvironmentVariables('Process')
    foreach ($entry in $procVars.GetEnumerator()) {
        $origEnv[[string]$entry.Key] = [string]$entry.Value
    }
    $origCurDir = [Environment]::CurrentDirectory
    $origPsLoc = $null
    try {
        $origPsLoc = $rs.SessionStateProxy.Path.CurrentLocation
    }
    catch {}

    $origConsoleOut = [Console]::Out
    $origConsoleErr = [Console]::Error
    $consoleOutWriter = New-Object System.IO.StringWriter
    $consoleErrWriter = New-Object System.IO.StringWriter

    $ps = $null
    $sb = New-Object System.Text.StringBuilder
    $threw = $false
    $lec = $null

    try {
        $rsHost.ResetExitCode()
        $rs.SessionStateProxy.SetVariable('LASTEXITCODE', $null)
        try {
            $errList = $rs.SessionStateProxy.GetVariable('Error')
            if ($null -ne $errList) {
                $errList.Clear()
            }
        }
        catch {}

        [Console]::SetOut($consoleOutWriter)
        [Console]::SetError($consoleErrWriter)

        if ($null -ne $EnvOverrides) {
            foreach ($k in $EnvOverrides.Keys) {
                $keyStr = [string]$k
                $val = $EnvOverrides[$k]
                if ($null -eq $val) {
                    [Environment]::SetEnvironmentVariable($keyStr, $null, 'Process')
                }
                else {
                    [Environment]::SetEnvironmentVariable($keyStr, [string]$val, 'Process')
                }
            }
        }

        if ($null -ne $Variables) {
            foreach ($k in $Variables.Keys) {
                $rs.SessionStateProxy.SetVariable([string]$k, $Variables[$k])
            }
        }

        $body = if (-not [string]::IsNullOrWhiteSpace($WorkingDirectory)) {
            "Set-Location -LiteralPath '$($WorkingDirectory.Replace("'", "''"))'`n$ScriptText"
        }
        else {
            $ScriptText
        }

        $ps = [powershell]::Create()
        $ps.Runspace = $rs
        [void]$ps.AddScript($body)

        $outputCol = New-Object 'System.Management.Automation.PSDataCollection[psobject]'
        try {
            [void]$ps.Invoke($null, $outputCol)
        }
        catch {
            $threw = $true
            $ex = $_.Exception
            $msg = if ($null -ne $ex.InnerException -and -not [string]::IsNullOrEmpty($ex.InnerException.Message)) {
                $ex.InnerException.Message
            }
            else {
                $ex.Message
            }
            if (-not [string]::IsNullOrEmpty($msg)) {
                [void]$sb.AppendLine($msg)
            }
        }

        foreach ($r in $outputCol) {
            if ($null -ne $r) {
                [void]$sb.AppendLine($r.ToString())
            }
        }
        if ($null -ne $ps.Streams.Information) {
            foreach ($info in $ps.Streams.Information) {
                if ($null -ne $info) {
                    [void]$sb.AppendLine($info.ToString())
                }
            }
        }
        if ($null -ne $ps.Streams.Warning) {
            foreach ($w in $ps.Streams.Warning) {
                if ($null -ne $w) {
                    [void]$sb.AppendLine("WARNING: $($w.Message)")
                }
            }
        }
        if ($null -ne $ps.Streams.Error) {
            foreach ($e in $ps.Streams.Error) {
                if ($null -ne $e) {
                    [void]$sb.AppendLine($e.ToString())
                }
            }
        }

        $lec = $rs.SessionStateProxy.GetVariable('LASTEXITCODE')
    }
    finally {
        if ($null -ne $ps) {
            try { $ps.Dispose() } catch {}
        }

        if ($null -ne $origPsLoc -and (-not [string]::IsNullOrWhiteSpace($origPsLoc.Path))) {
            try { [void]$rs.SessionStateProxy.Path.SetLocation($origPsLoc.Path) } catch {}
        }

        try { [Console]::SetOut($origConsoleOut) } catch {}
        try { [Console]::SetError($origConsoleErr) } catch {}

        $consoleOutText = ''
        $consoleErrText = ''
        try {
            $consoleOutText = $consoleOutWriter.ToString()
            $consoleErrText = $consoleErrWriter.ToString()
        }
        catch {}
        finally {
            $consoleOutWriter.Dispose()
            $consoleErrWriter.Dispose()
        }

        if (-not [string]::IsNullOrEmpty($consoleOutText)) {
            [void]$sb.Append($consoleOutText)
            if (-not $consoleOutText.EndsWith("`n")) {
                [void]$sb.AppendLine()
            }
        }
        if (-not [string]::IsNullOrEmpty($consoleErrText)) {
            [void]$sb.Append($consoleErrText)
            if (-not $consoleErrText.EndsWith("`n")) {
                [void]$sb.AppendLine()
            }
        }

        $curVars = [Environment]::GetEnvironmentVariables('Process')
        $toRemove = New-Object System.Collections.Generic.List[string]
        foreach ($entry in $curVars.GetEnumerator()) {
            $k = [string]$entry.Key
            if (-not $origEnv.ContainsKey($k)) {
                $toRemove.Add($k)
            }
        }
        foreach ($k in $toRemove) {
            [Environment]::SetEnvironmentVariable($k, $null, 'Process')
        }
        foreach ($k in $origEnv.Keys) {
            $curVal = [Environment]::GetEnvironmentVariable($k, 'Process')
            $origVal = $origEnv[$k]
            if ($curVal -cne $origVal) {
                [Environment]::SetEnvironmentVariable($k, $origVal, 'Process')
            }
        }
        try {
            [Environment]::CurrentDirectory = $origCurDir
        }
        catch {}
    }

    $exitCode = if ($null -ne $rsHost.ExitCode) {
        [int]$rsHost.ExitCode
    }
    elseif ($threw) {
        1
    }
    elseif ($null -ne $lec) {
        [int]$lec
    }
    else {
        0
    }

    return [pscustomobject]@{
        ExitCode = $exitCode
        Output   = $sb.ToString()
    }
}

function Invoke-InProcessPowerShell {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ScriptText,

        [Parameter(Mandatory = $false)]
        [hashtable]$EnvOverrides = @{},

        [Parameter(Mandatory = $false)]
        [string]$WorkingDirectory = '',

        [Parameter(Mandatory = $false)]
        [hashtable]$Variables = @{},

        [Parameter(Mandatory = $false)]
        [switch]$CaptureConsoleStreams,

        [Parameter(Mandatory = $false)]
        [switch]$ReuseSession
    )

    $requiresFreshHome = $false
    if ($null -ne $EnvOverrides) {
        foreach ($hk in @('USERPROFILE', 'HOME', 'HOMEDRIVE', 'HOMEPATH')) {
            if ($EnvOverrides.ContainsKey($hk)) {
                $requiresFreshHome = $true
                break
            }
        }
    }

    if ($ReuseSession -and (-not $requiresFreshHome)) {
        if ($null -eq $script:CrbDefaultInProcessSession) {
            $script:CrbDefaultInProcessSession = New-TestRunspaceSession
        }
        return Invoke-InRunspaceSession -Session $script:CrbDefaultInProcessSession -ScriptText $ScriptText -EnvOverrides $EnvOverrides -WorkingDirectory $WorkingDirectory -Variables $Variables -CaptureConsoleStreams:$CaptureConsoleStreams
    }

    $origEnv = @{}
    $procVars = [Environment]::GetEnvironmentVariables('Process')
    foreach ($entry in $procVars.GetEnumerator()) {
        $origEnv[[string]$entry.Key] = [string]$entry.Value
    }
    $origCurDir = [Environment]::CurrentDirectory

    $sess = $null
    try {
        # Apply EnvOverrides before opening the fresh runspace so $HOME initializes from overridden USERPROFILE.
        if ($null -ne $EnvOverrides) {
            foreach ($k in $EnvOverrides.Keys) {
                $keyStr = [string]$k
                $val = $EnvOverrides[$k]
                if ($null -eq $val) {
                    [Environment]::SetEnvironmentVariable($keyStr, $null, 'Process')
                }
                else {
                    [Environment]::SetEnvironmentVariable($keyStr, [string]$val, 'Process')
                }
            }
        }

        $sess = New-TestRunspaceSession
        return Invoke-InRunspaceSession -Session $sess -ScriptText $ScriptText -EnvOverrides @{} -WorkingDirectory $WorkingDirectory -Variables $Variables -CaptureConsoleStreams:$CaptureConsoleStreams
    }
    finally {
        Close-TestRunspaceSession -Session $sess

        $curVars = [Environment]::GetEnvironmentVariables('Process')
        $toRemove = New-Object System.Collections.Generic.List[string]
        foreach ($entry in $curVars.GetEnumerator()) {
            $k = [string]$entry.Key
            if (-not $origEnv.ContainsKey($k)) {
                $toRemove.Add($k)
            }
        }
        foreach ($k in $toRemove) {
            [Environment]::SetEnvironmentVariable($k, $null, 'Process')
        }
        foreach ($k in $origEnv.Keys) {
            $curVal = [Environment]::GetEnvironmentVariable($k, 'Process')
            $origVal = $origEnv[$k]
            if ($curVal -cne $origVal) {
                [Environment]::SetEnvironmentVariable($k, $origVal, 'Process')
            }
        }
        try {
            [Environment]::CurrentDirectory = $origCurDir
        }
        catch {}
    }
}

function Invoke-ProvisionerCliInProcess {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [string]$ProvisionerPath,

        [Parameter(Mandatory = $false)]
        [string[]]$CliArgs = @(),

        [Parameter(Mandatory = $false)]
        $Session = $null,

        [Parameter(Mandatory = $false)]
        [switch]$NoTestOnlyTrustSource
    )

    $effectiveArgs = New-Object System.Collections.Generic.List[string]
    foreach ($a in @($CliArgs)) {
        $effectiveArgs.Add([string]$a)
    }
    if (-not $NoTestOnlyTrustSource -and ($effectiveArgs -notcontains '-TestOnlyTrustSource')) {
        $effectiveArgs.Add('-TestOnlyTrustSource')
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

    $targetSession = $Session
    if ($null -eq $targetSession) {
        if ($null -eq $script:CrbDefaultCliRunspaceSession) {
            $script:CrbDefaultCliRunspaceSession = New-TestRunspaceSession
        }
        $targetSession = $script:CrbDefaultCliRunspaceSession
    }
    $escapedPath = $ProvisionerPath.Replace("'", "''")
    $cliScript = "& '$escapedPath' @CRB_CliParams`nif (-not `$?) { if (`$null -ne `$LASTEXITCODE -and `$LASTEXITCODE -ne 0) { exit `$LASTEXITCODE }; exit 1 }"
    return Invoke-InRunspaceSession -Session $targetSession -CaptureConsoleStreams -Variables @{ CRB_CliParams = $paramMap } -ScriptText $cliScript
}
