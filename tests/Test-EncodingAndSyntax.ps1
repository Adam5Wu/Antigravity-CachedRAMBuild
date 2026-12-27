#Requires -Version 5.1
<#
.SYNOPSIS
    Verifies encoding hygiene (UTF-8 BOM on .ps1, no-BOM on others) and static syntax/parse validity across the repository.
#>
[CmdletBinding(PositionalBinding = $false)]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)

. (Join-Path $PSScriptRoot "lib\TestAssertions.ps1")
. (Join-Path $PSScriptRoot "lib\TestResolvers.ps1")
Initialize-CrbTestCounters

# Enumerate all files excluding .git, node_modules, __pycache__, .pytest_cache, .ruff_cache, dist, shared
$allFiles = @(
    Get-ChildItem -LiteralPath $repoRoot -Recurse -File -Force | Where-Object {
        $rel = $_.FullName.Substring($repoRoot.Length).TrimStart('\')
        $rel -notmatch '(^|\\)(\.git|node_modules|__pycache__|\.pytest_cache|\.ruff_cache|dist|shared)(\\|$)'
    }
)

if ($allFiles.Count -eq 0) {
    throw "No files discovered under '$repoRoot'."
}

$ps1Files = @($allFiles | Where-Object { $_.Extension.ToLowerInvariant() -in @('.ps1', '.psd1', '.psm1') })
$noBomExtensions = @('.json', '.mjs', '.js', '.html', '.css', '.py', '.md', '.svg', '.yml', '.yaml')
$noBomFiles = @($allFiles | Where-Object { $noBomExtensions -contains $_.Extension.ToLowerInvariant() })

try {
    Assert-Test "PS1 UTF-8 BOM + strict UTF-8 + PowerShell 5.1 AST parse ($($ps1Files.Count) files)" {
    if ($ps1Files.Count -lt 10) {
        throw "Expected at least 10 .ps1 files, found $($ps1Files.Count)."
    }
    foreach ($f in $ps1Files) {
        $bytes = [System.IO.File]::ReadAllBytes($f.FullName)
        if ($bytes.Length -lt 3 -or $bytes[0] -ne 0xEF -or $bytes[1] -ne 0xBB -or $bytes[2] -ne 0xBF) {
            throw "Missing UTF-8 BOM in '$($f.FullName)'."
        }
        $payload = New-Object byte[] ($bytes.Length - 3)
        [Array]::Copy($bytes, 3, $payload, 0, $payload.Length)
        [void]$strictUtf8.GetString($payload)

        $tokens = $null
        $parseErrors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$parseErrors)
        if ($null -ne $parseErrors -and $parseErrors.Count -gt 0) {
            $errText = ($parseErrors | ForEach-Object { "Line $($_.Extent.StartLineNumber): $($_.Message)" }) -join "; "
            throw "PS 5.1 AST parse error(s) in '$($f.FullName)': $errText"
        }
    }
}

Assert-Test "Non-PS1 UTF-8 without BOM + strict UTF-8 ($($noBomFiles.Count) files)" {
    if ($noBomFiles.Count -lt 10) {
        throw "Expected at least 10 non-PS1 text files, found $($noBomFiles.Count)."
    }
    foreach ($f in $noBomFiles) {
        $bytes = [System.IO.File]::ReadAllBytes($f.FullName)
        if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
            throw "Unexpected UTF-8 BOM in '$($f.FullName)'."
        }
        [void]$strictUtf8.GetString($bytes)
    }
}

Assert-Test "JSON schema & manifest validation" {
    $jsonFiles = @($allFiles | Where-Object { $_.Extension.Equals('.json', [System.StringComparison]::OrdinalIgnoreCase) })
    if ($jsonFiles.Count -lt 3) {
        throw "Expected at least 3 JSON files, found $($jsonFiles.Count)."
    }
    foreach ($jf in $jsonFiles) {
        $raw = [System.IO.File]::ReadAllText($jf.FullName, $strictUtf8)
        $parsed = $raw | ConvertFrom-Json
        if ($null -eq $parsed) {
            throw "Parsed null JSON from '$($jf.FullName)'."
        }
    }

    $pluginJson = ([System.IO.File]::ReadAllText((Join-Path $repoRoot "plugin.json"), $strictUtf8)) | ConvertFrom-Json
    if ($pluginJson.name -ne "cached-ram-build") {
        throw "plugin.json.name expected 'cached-ram-build', got '$($pluginJson.name)'."
    }

    $sidecarJson = ([System.IO.File]::ReadAllText((Join-Path $repoRoot "sidecars\manager\sidecar.json"), $strictUtf8)) | ConvertFrom-Json
    $entrypoint = $sidecarJson.ui_config.views[0].entrypoint
    if ($entrypoint -ne "SIDECAR_UI_ENTRYPOINT_AUX_PANE") {
        throw "sidecar.json entrypoint expected 'SIDECAR_UI_ENTRYPOINT_AUX_PANE', got '$entrypoint'."
    }

    $pkgJson = ([System.IO.File]::ReadAllText((Join-Path $repoRoot "sidecars\manager\package.json"), $strictUtf8)) | ConvertFrom-Json
    if ([string]::IsNullOrWhiteSpace([string]$pkgJson.version)) {
        throw "sidecars/manager/package.json.version must be non-empty."
    }
    if ([string]$pluginJson.version -ne [string]$pkgJson.version) {
        throw "Version mismatch: plugin.json.version ('$($pluginJson.version)') != sidecars/manager/package.json.version ('$($pkgJson.version)')."
    }

    $metaPath = Join-Path $repoRoot "provisioner\manifest-meta.json"
    if (-not [System.IO.File]::Exists($metaPath)) {
        throw "Required manifest file not found: '$metaPath'."
    }
    $metaJson = ([System.IO.File]::ReadAllText($metaPath, $strictUtf8)) | ConvertFrom-Json
    if ([string]::IsNullOrWhiteSpace([string]$metaJson.version)) {
        throw "provisioner/manifest-meta.json.version must be non-empty."
    }
    if ([string]$pluginJson.version -ne [string]$metaJson.version) {
        throw "Version mismatch: plugin.json.version ('$($pluginJson.version)') != provisioner/manifest-meta.json.version ('$($metaJson.version)')."
    }
    if ([string]$metaJson.releaseTag -ne ("v" + [string]$metaJson.version)) {
        throw "provisioner/manifest-meta.json.releaseTag ('$($metaJson.releaseTag)') != 'v$($metaJson.version)'."
    }
    if ($null -eq $metaJson.protocol -or [int]$metaJson.protocol -lt 1) {
        throw "provisioner/manifest-meta.json.protocol must be a positive integer."
    }
}

Assert-Test "Node.js syntax check (--check) on all .mjs/.js files" {
    $agyNode = Resolve-AgyNodeCommand
    $jsFiles = @($allFiles | Where-Object { $_.Extension.ToLowerInvariant() -in @('.mjs', '.js') })
    if ($jsFiles.Count -lt 3) {
        throw "Expected at least 3 .mjs/.js files, found $($jsFiles.Count)."
    }
    $jsDriver = "const {execFile}=require('node:child_process');const files=JSON.parse(process.env.CRB_SYNTAX_FILES||'[]');let idx=0,errs=[];async function worker(){while(idx<files.length){const f=files[idx++];await new Promise((res)=>{execFile(process.execPath,['--check',f],{windowsHide:true},(err,so,se)=>{if(err){const code=(typeof err.code==='number')?err.code:1;errs.push({file:f,code,stderr:String(se||err.message||'')});}res();});});}}Promise.all(Array.from({length:Math.min(8,Math.max(1,files.length))},worker)).then(()=>{if(errs.length>0){process.stdout.write(JSON.stringify(errs));process.exit(1);}});"
    $prevSyntaxFiles = $env:CRB_SYNTAX_FILES
    $prevEap = $ErrorActionPreference
    try {
        $env:CRB_SYNTAX_FILES = ConvertTo-Json -InputObject ([string[]]@($jsFiles | ForEach-Object { $_.FullName })) -Compress
        $ErrorActionPreference = "Continue"
        $out = & $agyNode -e $jsDriver 2>&1
        $ec = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $prevEap
        if ($null -eq $prevSyntaxFiles) {
            Remove-Item Env:\CRB_SYNTAX_FILES -ErrorAction SilentlyContinue
        }
        else {
            $env:CRB_SYNTAX_FILES = $prevSyntaxFiles
        }
    }
    if ($ec -ne 0) {
        $outText = ($out | Out-String).Trim()
        $parsedErrs = $null
        try {
            $parsedErrs = $outText | ConvertFrom-Json
        }
        catch {}
        if ($null -ne $parsedErrs) {
            $msgs = @($parsedErrs | ForEach-Object { "agy-node --check failed for '$($_.file)' (exit $($_.code)): $($_.stderr)" })
            throw ($msgs -join "`n")
        }
        throw "agy-node --check batch failed (exit $ec): $outText"
    }
}

Assert-Test "Python py_compile check (zero __pycache__ left in repo)" {
    $py = Resolve-AnyPython
    $pyFiles = @($allFiles | Where-Object { $_.Extension.Equals('.py', [System.StringComparison]::OrdinalIgnoreCase) })
    if ($pyFiles.Count -lt 1) {
        throw "Expected at least 1 .py file, found 0."
    }
    $tempPycDir = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_pyc_" + [Guid]::NewGuid().ToString("N"))
    [System.IO.Directory]::CreateDirectory($tempPycDir) | Out-Null
    try {
        foreach ($pf in $pyFiles) {
            $pycOut = Join-Path $tempPycDir ($pf.BaseName + ".pyc")
            $prevEap = $ErrorActionPreference
            try {
                $ErrorActionPreference = "Continue"
                $out = & $py -c "import py_compile, sys; py_compile.compile(sys.argv[1], cfile=sys.argv[2], doraise=True)" $pf.FullName $pycOut 2>&1
                $ec = $LASTEXITCODE
            }
            finally {
                $ErrorActionPreference = $prevEap
            }
            if ($ec -ne 0) {
                throw "py_compile failed for '$($pf.FullName)' (exit $ec): $($out | Out-String)"
            }
        }
    }
    finally {
        Remove-Item -LiteralPath $tempPycDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

    Invoke-RegisteredCrbTests -Salt 'EncodingAndSyntax'
}
finally {
}

Complete-CrbTestSuite -SuiteName "Encoding & Syntax"
