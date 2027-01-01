#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$null = . (Join-Path $PSScriptRoot '_ps-common.ps1')

$procLivenessPs = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\shared\ps\ProcessLiveness.ps1'))
if ((-not (Get-Command 'Get-AgyProcessLiveness' -ErrorAction SilentlyContinue)) -and [System.IO.File]::Exists($procLivenessPs)) {
    $null = . $procLivenessPs
}

$null = . (Join-Path $PSScriptRoot '_worker-handlers.ps1')

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$reader = New-Object System.IO.StreamReader([Console]::OpenStandardInput(), $utf8NoBom)
$writer = New-Object System.IO.StreamWriter([Console]::OpenStandardOutput(), $utf8NoBom)
$writer.AutoFlush = $true

try {
    $writer.WriteLine('{"ready":true}')

    while ($null -ne ($line = $reader.ReadLine())) {
        if ($line.Length -gt 0 -and $line[0] -eq [char]0xFEFF) {
            $line = $line.Substring(1)
        }
        if ([string]::IsNullOrWhiteSpace($line)) {
            continue
        }

        $reqId = $null
        try {
            $ErrorActionPreference = 'Stop'
            $req = $line | ConvertFrom-Json
            if ($null -eq $req) {
                throw 'Empty worker request.'
            }
            $reqId = Get-AgyPropertyValue -Object $req -Name 'id' -Default $null
            $op = [string](Get-AgyPropertyValue -Object $req -Name 'op' -Default '')
            $argsObj = Get-AgyPropertyValue -Object $req -Name 'args' -Default ([pscustomobject]@{})

            $res = switch ($op) {
                'config-rmw' { Invoke-WorkerConfigRmw -ArgsObj $argsObj }
                'projects-rmw' { Invoke-WorkerProjectsRmw -ArgsObj $argsObj }
                'query-locks' { Invoke-WorkerQueryLocks -ArgsObj $argsObj }
                'probe-provisioner-mutex' { Invoke-WorkerProbeProvisionerMutex }
                default { throw "Unknown worker operation '$op'." }
            }

            $respJson = ([ordered]@{
                id     = $reqId
                ok     = $true
                result = $res
            }) | ConvertTo-Json -Depth 10 -Compress
            $writer.WriteLine($respJson)
        }
        catch {
            $errMsg = if ($null -ne $_.Exception -and (-not [string]::IsNullOrWhiteSpace($_.Exception.Message))) {
                [string]$_.Exception.Message
            }
            else {
                [string]$_
            }
            $errJson = ([ordered]@{
                id    = $reqId
                ok    = $false
                error = $errMsg
            }) | ConvertTo-Json -Depth 4 -Compress
            $writer.WriteLine($errJson)
        }
    }
}
finally {
    try { $writer.Dispose() } catch {}
    try { $reader.Dispose() } catch {}
}

exit 0
