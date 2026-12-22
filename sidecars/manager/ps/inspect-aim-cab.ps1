#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

. (Join-Path $PSScriptRoot '_ps-common.ps1')

$argsObj = Get-CrbPsArgs

$cabPath = [string](Get-CrbPsProp -Object $argsObj -Name 'cabPath' -Default '')
if ([string]::IsNullOrWhiteSpace($cabPath) -or (-not [System.IO.File]::Exists($cabPath))) {
    [ordered]@{
        ok              = $false
        signatureValid  = $false
        signatureErrors = @("CAB file missing: '${cabPath}'.")
        manifestSha256  = $null
        files           = [ordered]@{}
    } | ConvertTo-Json -Depth 6 -Compress
    exit 0
}

$tempExtractDir = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), 'crb_cab_inspect_' + [guid]::NewGuid().ToString('N'))
[void][System.IO.Directory]::CreateDirectory($tempExtractDir)

$signatureErrors = New-Object System.Collections.Generic.List[string]
$filesOrdered = [ordered]@{}
$manifestSha256 = $null

try {
    $expandExe = [System.IO.Path]::Combine([System.Environment]::SystemDirectory, 'expand.exe')
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $expandExe
    $psi.Arguments = "`"$cabPath`" -F:* `"$tempExtractDir`""
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    if (-not $proc.WaitForExit(60000)) {
        try { $proc.Kill() } catch {}
        throw 'expand.exe timed out extracting CAB.'
    }
    $null = $outTask.GetAwaiter().GetResult()
    $errText = $errTask.GetAwaiter().GetResult()
    if ($proc.ExitCode -ne 0) {
        throw "expand.exe failed (exit $($proc.ExitCode)): ${errText}"
    }

    $rootInfo = New-Object System.IO.DirectoryInfo($tempExtractDir)
    $rootFull = [System.IO.Path]::GetFullPath($tempExtractDir).TrimEnd('\') + '\'
    foreach ($item in $rootInfo.GetFileSystemInfos('*', [System.IO.SearchOption]::AllDirectories)) {
        if ($null -eq $item) { continue }
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "ReparsePoint detected inside extracted CAB: '$($item.FullName)'."
        }
        $full = [System.IO.Path]::GetFullPath($item.FullName)
        if (-not $full.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
            throw "Extracted CAB path escapes temp directory: '$($item.FullName)'."
        }
    }

    $driverPath = [System.IO.Path]::Combine($tempExtractDir, 'driver\Win10\x64\phdskmnt.sys')
    foreach ($arsenalName in @('aim_ll.exe', 'aim_cli.exe', 'aimapi.dll')) {
        $p = [System.IO.Path]::Combine($tempExtractDir, $arsenalName)
        if (-not [System.IO.File]::Exists($p)) {
            $signatureErrors.Add("Required signed binary missing in CAB: '${arsenalName}'.")
        }
        else {
            $sigErr = Test-CrbAuthenticodeSigner -FilePath $p -ExpectedCn 'Arsenal Consulting, Inc.'
            if ($null -ne $sigErr) { $signatureErrors.Add($sigErr) }
        }
    }
    if (-not [System.IO.File]::Exists($driverPath)) {
        $signatureErrors.Add("Required signed driver missing in CAB: 'driver\Win10\x64\phdskmnt.sys'.")
    }
    else {
        $sigErr = Test-CrbAuthenticodeSigner -FilePath $driverPath -ExpectedCn 'Microsoft Windows Hardware Compatibility Publisher'
        if ($null -ne $sigErr) { $signatureErrors.Add($sigErr) }
    }

    $actualFiles = @{}
    foreach ($fi in $rootInfo.GetFiles('*', [System.IO.SearchOption]::TopDirectoryOnly)) {
        $ext = $fi.Extension.ToLowerInvariant()
        if ($ext -ne '.exe' -and $ext -ne '.dll') { continue }
        $actualFiles[$fi.Name.ToLowerInvariant()] = Get-CrbFileSha256Hex -FilePath $fi.FullName
    }
    if ([System.IO.File]::Exists($driverPath)) {
        $actualFiles['driver:phdskmnt.sys'] = Get-CrbFileSha256Hex -FilePath $driverPath
    }

    if ($actualFiles.Count -gt 0) {
        $sortedKeys = New-Object 'System.Collections.Generic.List[string]'
        foreach ($k in $actualFiles.Keys) { $sortedKeys.Add([string]$k) }
        $sortedKeys.Sort([System.StringComparer]::Ordinal)

        foreach ($k in $sortedKeys) {
            $filesOrdered[$k] = $actualFiles[$k]
        }
        $manifestSha256 = Get-CrbManifestSha256Hex -FileMap $actualFiles
    }

    [ordered]@{
        ok              = $true
        signatureValid  = ($signatureErrors.Count -eq 0)
        signatureErrors = @($signatureErrors.ToArray())
        manifestSha256  = $manifestSha256
        files           = $filesOrdered
    } | ConvertTo-Json -Depth 6 -Compress
}
catch {
    [ordered]@{
        ok              = $false
        signatureValid  = $false
        signatureErrors = @($_.Exception.Message)
        manifestSha256  = $null
        files           = [ordered]@{}
    } | ConvertTo-Json -Depth 6 -Compress
}
finally {
    if ([System.IO.Directory]::Exists($tempExtractDir)) {
        Remove-Item -LiteralPath $tempExtractDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
exit 0
