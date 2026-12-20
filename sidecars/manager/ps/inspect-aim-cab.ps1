#Requires -Version 5.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$rawB64 = $env:CRB_PS_ARGS_B64
if ([string]::IsNullOrWhiteSpace($rawB64)) {
    throw 'Missing CRB_PS_ARGS_B64.'
}
$argsObj = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($rawB64)) | ConvertFrom-Json

$cabPath = [string]$argsObj.cabPath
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

    $driverPath = [System.IO.Path]::Combine($tempExtractDir, 'driver\Win10\x64\phdskmnt.sys')
    foreach ($arsenalName in @('aim_ll.exe', 'aim_cli.exe', 'aimapi.dll')) {
        $p = [System.IO.Path]::Combine($tempExtractDir, $arsenalName)
        if (-not [System.IO.File]::Exists($p)) {
            $signatureErrors.Add("Required signed binary missing in CAB: '${arsenalName}'.")
        }
        else {
            & $verifySig $p 'Arsenal Consulting, Inc.'
        }
    }
    if (-not [System.IO.File]::Exists($driverPath)) {
        $signatureErrors.Add("Required signed driver missing in CAB: 'driver\Win10\x64\phdskmnt.sys'.")
    }
    else {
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
    foreach ($fi in $rootInfo.GetFiles('*', [System.IO.SearchOption]::TopDirectoryOnly)) {
        $ext = $fi.Extension.ToLowerInvariant()
        if ($ext -ne '.exe' -and $ext -ne '.dll') { continue }
        $actualFiles[$fi.Name.ToLowerInvariant()] = & $computeFileSha256 $fi.FullName
    }
    if ([System.IO.File]::Exists($driverPath)) {
        $actualFiles['driver:phdskmnt.sys'] = & $computeFileSha256 $driverPath
    }

    if ($actualFiles.Count -gt 0) {
        $sortedKeys = New-Object 'System.Collections.Generic.List[string]'
        foreach ($k in $actualFiles.Keys) { $sortedKeys.Add([string]$k) }
        $sortedKeys.Sort([System.StringComparer]::Ordinal)

        $lines = New-Object 'System.Collections.Generic.List[string]'
        foreach ($k in $sortedKeys) {
            $filesOrdered[$k] = $actualFiles[$k]
            $lines.Add("${k}=$($actualFiles[$k])")
        }
        $canonBytes = ([System.Text.UTF8Encoding]::new($false)).GetBytes(($lines.ToArray() -join "`n"))
        $mSha = [System.Security.Cryptography.SHA256]::Create()
        try {
            $manifestSha256 = ([System.BitConverter]::ToString($mSha.ComputeHash($canonBytes)) -replace '-', '').ToUpperInvariant()
        }
        finally {
            $mSha.Dispose()
        }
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
