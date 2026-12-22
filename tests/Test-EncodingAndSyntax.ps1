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
$passed = 0
$failed = 0

function Assert-Check {
    param(
        [string]$Name,
        [scriptblock]$Body
    )
    try {
        & $Body
        Write-Host "[PASS] $Name" -ForegroundColor Green
        $script:passed++
    }
    catch {
        Write-Host "[FAIL] ${Name}: $($_.Exception.Message)" -ForegroundColor Red
        $script:failed++
    }
}

function Resolve-AgyNodeCommand {
    if (-not [string]::IsNullOrWhiteSpace($env:AGY_NODE_PATH) -and [System.IO.File]::Exists($env:AGY_NODE_PATH)) {
        return $env:AGY_NODE_PATH
    }
    $cmd = Get-Command "agy-node.cmd" -ErrorAction SilentlyContinue
    if ($null -ne $cmd -and (-not [string]::IsNullOrWhiteSpace($cmd.Source)) -and [System.IO.File]::Exists($cmd.Source)) {
        return $cmd.Source
    }
    $fallback = Join-Path $env:APPDATA "Antigravity\bin\agy-node.cmd"
    if ([System.IO.File]::Exists($fallback)) {
        return $fallback
    }
    throw "agy-node.cmd not found."
}

function Resolve-AnyPython {
    $candidates = @(
        $env:SERIAL_MONITOR_PYTHON,
        (Join-Path $env:USERPROFILE ".platformio\penv\Scripts\python.exe"),
        (Join-Path $env:APPDATA "uv\tools\platformio\Scripts\python.exe"),
        (Join-Path $env:USERPROFILE "scoop\persist\uv\tools\versions\platformio\Scripts\python.exe"),
        (Join-Path $env:USERPROFILE "scoop\persist\uv\tools\platformio\Scripts\python.exe"),
        (Join-Path $env:USERPROFILE "pipx\venvs\platformio\Scripts\python.exe")
    )
    foreach ($c in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($c) -and [System.IO.File]::Exists($c)) {
            return $c
        }
    }
    $uvPyRoot = Join-Path $env:USERPROFILE "scoop\persist\uv\python\versions"
    if ([System.IO.Directory]::Exists($uvPyRoot)) {
        $pyExe = Get-ChildItem -LiteralPath $uvPyRoot -Filter "python.exe" -Recurse -File -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $pyExe) {
            return $pyExe.FullName
        }
    }
    foreach ($cmdName in @("python", "py")) {
        $cmd = Get-Command $cmdName -ErrorAction SilentlyContinue
        if ($null -ne $cmd -and [System.IO.File]::Exists($cmd.Source)) {
            return $cmd.Source
        }
    }
    throw "No Python executable found for py_compile check."
}

# Enumerate all files excluding .git, node_modules, __pycache__, .pytest_cache
$allFiles = @(
    Get-ChildItem -LiteralPath $repoRoot -Recurse -File -Force | Where-Object {
        $rel = $_.FullName.Substring($repoRoot.Length).TrimStart('\')
        $rel -notmatch '(^|\\)(\.git|node_modules|__pycache__|\.pytest_cache)(\\|$)'
    }
)

if ($allFiles.Count -eq 0) {
    throw "No files discovered under '$repoRoot'."
}

$ps1Files = @($allFiles | Where-Object { $_.Extension.Equals('.ps1', [System.StringComparison]::OrdinalIgnoreCase) })
$noBomExtensions = @('.json', '.mjs', '.js', '.html', '.css', '.py', '.md', '.svg')
$noBomFiles = @($allFiles | Where-Object { $noBomExtensions -contains $_.Extension.ToLowerInvariant() })

Assert-Check "PS1 UTF-8 BOM + strict UTF-8 + PowerShell 5.1 AST parse ($($ps1Files.Count) files)" {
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

Assert-Check "Non-PS1 UTF-8 without BOM + strict UTF-8 ($($noBomFiles.Count) files)" {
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

Assert-Check "JSON schema & manifest validation" {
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
}

Assert-Check "Node.js syntax check (--check) on all .mjs/.js files" {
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

Assert-Check "Python py_compile check (zero __pycache__ left in repo)" {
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

Write-Host ""
Write-Host ("Encoding & Syntax Summary: {0} passed, {1} failed." -f $passed, $failed) -ForegroundColor Cyan
if ($failed -gt 0) {
    exit 1
}
exit 0
