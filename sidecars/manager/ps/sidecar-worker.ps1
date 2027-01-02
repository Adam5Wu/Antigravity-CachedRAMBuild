#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$null = . (Join-Path $PSScriptRoot '_ps-common.ps1')
$null = . (Join-Path $PSScriptRoot '_worker-handlers.ps1')

$crbCorePs = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\tools\lib\CrbCore.ps1'))
$procLivenessPs = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\shared\ps\ProcessLiveness.ps1'))
$psPrimitivesPs = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\shared\ps\PsPrimitives.ps1'))
$script:LoadedDetectEnvKey = ''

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
                'config-rmw' {
                    if (-not (Get-Command 'Invoke-WithCrbMutex' -ErrorAction SilentlyContinue)) {
                        $null = . $crbCorePs
                    }
                    Invoke-WorkerConfigRmw -ArgsObj $argsObj
                }
                'projects-rmw' {
                    if (-not (Get-Command 'Invoke-WithCrbMutex' -ErrorAction SilentlyContinue)) {
                        $null = . $crbCorePs
                    }
                    Invoke-WorkerProjectsRmw -ArgsObj $argsObj
                }
                'query-locks' {
                    if ((-not (Get-Command 'Get-AgyProcessLiveness' -ErrorAction SilentlyContinue)) -and [System.IO.File]::Exists($procLivenessPs)) {
                        $null = . $procLivenessPs
                    }
                    Invoke-WorkerQueryLocks -ArgsObj $argsObj
                }
                'detect-env' {
                    $readOnlyLibDir = [string](Get-AgyPropertyValue -Object $argsObj -Name 'readOnlyLibDir' -Default '' -TrimString)
                    $authCatPath = [string](Get-AgyPropertyValue -Object $argsObj -Name 'authoritativeCatalogPath' -Default '' -TrimString)
                    $resolved = Resolve-CrbReadOnlyProvisionerPaths -ReadOnlyLibDir $readOnlyLibDir -AuthoritativeCatalogPath $authCatPath
                    if ((-not (Get-Command 'Get-AgySha256Hex' -ErrorAction SilentlyContinue)) -and [System.IO.File]::Exists($psPrimitivesPs)) {
                        $null = . $psPrimitivesPs
                    }
                    $roCommonPath = [System.IO.Path]::Combine($resolved.ReadOnlyLibDir, 'AimReadOnlyCommon.ps1')
                    $roDiscoveryPath = [System.IO.Path]::Combine($resolved.ReadOnlyLibDir, 'AimDiscovery.ps1')
                    $roTrustPath = [System.IO.Path]::Combine($resolved.ReadOnlyLibDir, 'AimTrust.ps1')
                    $keyParts = New-Object System.Collections.Generic.List[string]
                    $keyParts.Add($resolved.ReadOnlyLibDir)
                    foreach ($modFile in @($roCommonPath, $roDiscoveryPath, $roTrustPath)) {
                        $fi = [System.IO.FileInfo]::new($modFile)
                        $keyParts.Add("$($fi.LastWriteTimeUtc.Ticks):$($fi.Length)")
                    }
                    $currentKey = $keyParts -join '|'
                    if ($script:LoadedDetectEnvKey -ne $currentKey) {
                        $null = . $roCommonPath
                        $null = . $roDiscoveryPath
                        $null = . $roTrustPath
                        $script:LoadedDetectEnvKey = $currentKey
                    }
                    Invoke-WorkerDetectEnv -ArgsObj $argsObj -AuthoritativeCatalogPath $resolved.AuthoritativeCatalogPath
                }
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
