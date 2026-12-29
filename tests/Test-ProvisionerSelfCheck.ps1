#Requires -Version 5.1
<#
.SYNOPSIS
    Provisioner self-check, High-IL AST contract, input/path/reparse security,
    and Wave 1 reparse-safe deletion / non-recursive walk negative tests.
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
. (Join-Path $PSScriptRoot "lib\TestProvisionerFixtures.ps1")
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
        [string]$TargetPath = $provPath,
        [switch]$NoTestOnlyTrustSource
    )
    $effectiveArgs = New-Object System.Collections.Generic.List[string]
    foreach ($a in @($CliArgs)) { $effectiveArgs.Add([string]$a) }
    if (-not $NoTestOnlyTrustSource) {
        $effectiveArgs.Add('-TestOnlyTrustSource')
    }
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

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("crb_test_prov_sc_" + [Guid]::NewGuid().ToString("N"))
$testStageBase = Join-Path $testRoot "test_stage_base"
[System.IO.Directory]::CreateDirectory($testRoot) | Out-Null
[System.IO.Directory]::CreateDirectory($testStageBase) | Out-Null
$script:cliRunspaceSess = $null
$origPsLoc = (Get-Location).ProviderPath
$origEnvCwd = [System.Environment]::CurrentDirectory

. $provPath -TestOnlyTrustSource
$origAssertAdminOnlyStagingBase = (Get-Item -LiteralPath "Function:\Assert-AdminOnlyStagingBase").ScriptBlock

try {
    $script:cliRunspaceSess = New-TestRunspaceSession

    Assert-Test "1. Modular High-IL contract (zero [bool] params, -Switch=true @p splatting, zero Add-Type in SelfUpdate, zero -AllowDowngrade, expand.exe)" {
        $allProvPs1 = @($provPath) + @(Get-ChildItem -LiteralPath (Join-Path $provDir "lib") -Filter "*.ps1" -File | ForEach-Object { $_.FullName })
        Assert-Equal $allProvPs1.Count 8 "Expected Elevated-AimProvisioner.ps1 + 7 lib/*.ps1 files"

        foreach ($ps1Path in $allProvPs1) {
            $tokens = $null
            $parseErrs = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($ps1Path, [ref]$tokens, [ref]$parseErrs)
            Assert-Equal $parseErrs.Count 0 "AST parse errors in '$ps1Path'"
            $text = [System.IO.File]::ReadAllText($ps1Path)
            Assert-True ($text -notmatch 'extrac32') "Provisioner file '$ps1Path' must never use extrac32"
            Assert-True ($text -notmatch 'AllowDowngrade') "Provisioner file '$ps1Path' must never define or reference -AllowDowngrade"
        }

        $entrySrc = [System.IO.File]::ReadAllText($provPath)
        Assert-True ($entrySrc -match 'exit\s+\$exitCode') "Provisioner must terminate with explicit exit `$exitCode"
        $instSrc = [System.IO.File]::ReadAllText((Join-Path $provDir "lib\AimInstaller.ps1"))
        Assert-True ($instSrc -match "Get-System32ToolPath\s+-ToolName\s+'expand\.exe'") "AimInstaller.ps1 must use System32 expand.exe"
        $trustSrc = [System.IO.File]::ReadAllText((Join-Path $provDir "lib\AimTrust.ps1"))
        Assert-True ($trustSrc -match "Get-System32ToolPath\s+-ToolName\s+'expand\.exe'") "AimTrust.ps1 must use System32 expand.exe"

        $selfUpTokens = $null
        $selfUpErrs = $null
        $selfUpAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $provDir "lib\AimSelfUpdate.ps1"), [ref]$selfUpTokens, [ref]$selfUpErrs)
        $addTypeCmds = @($selfUpAst.FindAll({ param($node) ($node -is [System.Management.Automation.Language.CommandAst]) -and ($node.GetCommandName() -eq 'Add-Type') }, $true))
        Assert-Equal $addTypeCmds.Count 0 "AimSelfUpdate.ps1 must contain zero Add-Type calls"

        $entryTokens = $null
        $entryErrs = $null
        $entryAst = [System.Management.Automation.Language.Parser]::ParseFile($provPath, [ref]$entryTokens, [ref]$entryErrs)
        Assert-Equal $entryErrs.Count 0 "Entrypoint AST parse errors"
        foreach ($p in $entryAst.ParamBlock.Parameters) {
            $typeText = $p.StaticType.FullName
            Assert-True ($typeText -ne 'System.Boolean') "Parameter '$($p.Name.VariablePath.UserPath)' uses forbidden [bool] type"
        }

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

        $trScriptBody = @"
`$ErrorActionPreference = 'Continue'
Write-Output '---TR1_BEGIN---'
`$tr1Out = (& '$($trampolineScript.Replace("'", "''"))' -Action InspectAimCab -CabPath '$((Join-Path $testRoot "missing.cab").Replace("'", "''"))' -AsJson=true -TestOnlyTrustSource=true 2>&1 | Out-String).TrimEnd()
`$tr1Ec = `$LASTEXITCODE
if (-not [string]::IsNullOrEmpty(`$tr1Out)) { Write-Output `$tr1Out }
Write-Output "TR1_EC=`$tr1Ec"
Write-Output '---TR1_END---'
Write-Output '---TR2_BEGIN---'
`$tr2Out = (& '$($trampolineScript.Replace("'", "''"))' -Action ApplyInPlaceSettings -DriveLetter C -Label '-Action' -UserSid 'S-1-5-21-1-2-3' -TestOnlyTrustSource=true 2>&1 | Out-String).TrimEnd()
`$tr2Ec = `$LASTEXITCODE
if (-not [string]::IsNullOrEmpty(`$tr2Out)) { Write-Output `$tr2Out }
Write-Output "TR2_EC=`$tr2Ec"
Write-Output '---TR2_END---'
"@
        $trWrapperPath = Join-Path $testRoot "test_tr_wrapper.ps1"
        [System.IO.File]::WriteAllText($trWrapperPath, $trScriptBody, [System.Text.UTF8Encoding]::new($true))
        $prevEap = $ErrorActionPreference
        try {
            $ErrorActionPreference = "Continue"
            $trCombOut = (& $psExe -NoProfile -ExecutionPolicy Bypass -File $trWrapperPath 2>&1 | Out-String)
        }
        finally { $ErrorActionPreference = $prevEap }

        Assert-True ($trCombOut -match '(?s)---TR1_BEGIN---\r?\n(.*?)\r?\nTR1_EC=(\d+)\r?\n---TR1_END---') "Missing TR1 block: $trCombOut"
        $trOut = $Matches[1]
        $trEc = [int]$Matches[2]
        Assert-Equal $trEc 0 "-Switch=true @p trampoline InspectAimCab failed: $trOut"
        $trJson = $trOut.Trim() | ConvertFrom-Json
        Assert-Equal ([bool]$trJson.ok) $false "Expected InspectAimCab JSON with ok=false"

        Assert-True ($trCombOut -match '(?s)---TR2_BEGIN---\r?\n(.*?)\r?\nTR2_EC=(\d+)\r?\n---TR2_END---') "Missing TR2 block: $trCombOut"
        $trLeadOut = $Matches[1]
        $trLeadEc = [int]$Matches[2]
        Assert-Equal $trLeadEc 1 "Expected Drive C failure after binding -Label '-Action'"
        Assert-True ($trLeadOut -match 'system drive C: is strictly forbidden') "Expected C: error (not arg parse failure): $trLeadOut"
    }

    Assert-Test "1b. Self-verification prelude (admin-gated positive, negative ACL/ADS/tamper/extra/reparse/dot-source/%ProgramFiles%)" {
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

            $zFile = Join-Path $adminDir "lib\AimReadOnlyCommon.ps1"
            Set-Content -LiteralPath $zFile -Stream "Zone.Identifier" -Value "[ZoneTransfer]`r`nZoneId=3"
            $rZoneRoutine = Invoke-ProvisionerCli -TargetPath $adminProv -NoTestOnlyTrustSource -CliArgs @("-Action", "InspectAimCab", "-CabPath", (Join-Path $testRoot "absent.cab"), "-AsJson")
            Assert-Equal $rZoneRoutine.ExitCode 1 "Routine run with :Zone.Identifier ADS must fail self-check"
            Assert-True ($rZoneRoutine.Output -match "alternate data stream 'Zone\.Identifier'") "Expected Zone.Identifier rejection: $($rZoneRoutine.Output)"
            Remove-Item -LiteralPath $zFile -Stream "Zone.Identifier" -Force

            $pjBackup = [System.IO.File]::ReadAllBytes((Join-Path $adminDir "provisioner.json"))
            Remove-Item -LiteralPath (Join-Path $adminDir "provisioner.json") -Force
            $rMissingPj = Invoke-ProvisionerCli -TargetPath $adminProv -NoTestOnlyTrustSource -CliArgs @("-Action", "InspectAimCab", "-CabPath", (Join-Path $testRoot "absent.cab"), "-AsJson")
            Assert-Equal $rMissingPj.ExitCode 1 "Missing provisioner.json must fail routine self-check"
            Assert-True ($rMissingPj.Output -match "Missing integrity manifest 'provisioner\.json'") "Expected missing provisioner.json error: $($rMissingPj.Output)"
            [System.IO.File]::WriteAllBytes((Join-Path $adminDir "provisioner.json"), $pjBackup)
        }

        $negDir = Join-Path $testRoot "neg_selfcheck"
        New-SyntheticProvisionerDir -DestinationDir $negDir -WriteProvisionerJson
        $negProv = Join-Path $negDir "Elevated-AimProvisioner.ps1"

        $rUnprot = Invoke-TestProvisionerCliInProcess -TargetPath $negProv -NoTestOnlyTrustSource -CliArgs @("-Action", "InspectAimCab", "-CabPath", "C:\missing.cab", "-AsJson")
        Assert-Equal $rUnprot.ExitCode 1 "Unprotected root ACL must fail self-check"
        Assert-True ($rUnprot.Output -match 'AreAccessRulesProtected=true') "Expected protected ACL error: $($rUnprot.Output)"

        $protUserDir = Join-Path $testRoot "neg_prot_nonadmin"
        New-SyntheticProvisionerDir -DestinationDir $protUserDir -WriteProvisionerJson
        $curIdentity = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        $nonAdminAcl = New-Object System.Security.AccessControl.DirectorySecurity
        $nonAdminAcl.SetAccessRuleProtection($true, $false)
        $nonAdminAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($curIdentity, [System.Security.AccessControl.FileSystemRights]::FullControl, ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit), [System.Security.AccessControl.PropagationFlags]::None, [System.Security.AccessControl.AccessControlType]::Allow)))
        [System.IO.Directory]::SetAccessControl($protUserDir, $nonAdminAcl)
        $protUserProv = Join-Path $protUserDir "Elevated-AimProvisioner.ps1"
        $rNonAdm = Invoke-TestProvisionerCliInProcess -TargetPath $protUserProv -NoTestOnlyTrustSource -CliArgs @("-Action", "InspectAimCab", "-CabPath", "C:\missing.cab", "-AsJson")
        Assert-Equal $rNonAdm.ExitCode 1 "Protected non-admin directory must fail self-check"
        Assert-True ($rNonAdm.Output -match 'not owned by Administrators or SYSTEM|disallowed write access') "Expected non-admin owner/ACE error: $($rNonAdm.Output)"

        $pfSub = Join-Path $env:ProgramFiles "CachedRamBuild"
        $rPfSelfUp = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "SelfUpdate", "-MaxProtocol", "1", "-InstallDir", $pfSub)
        Assert-Equal $rPfSelfUp.ExitCode 1 "SelfUpdate targeting %ProgramFiles% under -TestOnlyTrustSource must fail"
        Assert-True ($rPfSelfUp.Output -match 'Refusing Program Files -InstallDir') "Unexpected ProgramFiles SelfUpdate msg: $($rPfSelfUp.Output)"

        $rPfInstSelf = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "InstallSelf", "-InstallDir", $pfSub)
        Assert-Equal $rPfInstSelf.ExitCode 1 "InstallSelf targeting %ProgramFiles% under -TestOnlyTrustSource must fail"
        Assert-True ($rPfInstSelf.Output -match 'Refusing Program Files -InstallDir') "Unexpected ProgramFiles InstallSelf msg: $($rPfInstSelf.Output)"

        $rDotAndPf = Invoke-InProcessPowerShell -CaptureConsoleStreams -ScriptText @"
`$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
`$dotThrew = `$false
try {
    . '$($negProv.Replace("'", "''"))'
} catch {
    `$dotThrew = `$_.Exception.Message -match 'AreAccessRulesProtected=true'
}
if (-not `$dotThrew) { throw 'Dot-source without -TestOnlyTrustSource must enforce ACL self-check' }
Add-Type -AssemblyName System.ServiceProcess
. '$($provPath.Replace("'", "''"))' -TestOnlyTrustSource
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
Write-Output 'DOT_AND_PF_OK'
"@
        Assert-Equal $rDotAndPf.ExitCode 0 "Dot-source/ProgramFiles refusal child failed: $($rDotAndPf.Output)"
        Assert-True ($rDotAndPf.Output -match 'DOT_AND_PF_OK') "Expected DOT_AND_PF_OK: $($rDotAndPf.Output)"

        $modDir = Join-Path $testRoot "neg_mod_lib"
        New-SyntheticProvisionerDir -DestinationDir $modDir -WriteProvisionerJson
        $modLib = Join-Path $modDir "lib\AimReadOnlyCommon.ps1"
        [System.IO.File]::AppendAllText($modLib, "`n# tampered`n")
        $rMod = Invoke-TestProvisionerCliInProcess -TargetPath (Join-Path $modDir "Elevated-AimProvisioner.ps1") -CliArgs @("-Action", "InspectAimCab", "-CabPath", "C:\missing.cab", "-AsJson")
        Assert-Equal $rMod.ExitCode 1 "Modified lib/*.ps1 must fail provisioner.json integrity check"
        Assert-True ($rMod.Output -match "Integrity check failed for 'lib/AimReadOnlyCommon\.ps1'") "Unexpected modified lib msg: $($rMod.Output)"

        $tamperDir = Join-Path $testRoot "neg_tamper_pj"
        New-SyntheticProvisionerDir -DestinationDir $tamperDir -WriteProvisionerJson
        [System.IO.File]::WriteAllText((Join-Path $tamperDir "provisioner.json"), '{"protocol":1,"version":"3.0.0","releaseTag":"v3.0.0","catalogVersion":1,"files":{"Elevated-AimProvisioner.ps1":"AAAA"}}')
        $rTamper = Invoke-TestProvisionerCliInProcess -TargetPath (Join-Path $tamperDir "Elevated-AimProvisioner.ps1") -CliArgs @("-Action", "InspectAimCab", "-CabPath", "C:\missing.cab", "-AsJson")
        Assert-Equal $rTamper.ExitCode 1 "Tampered provisioner.json must fail self-check"
        Assert-True ($rTamper.Output -match 'provisioner\.json files count mismatch') "Unexpected tampered provisioner.json msg: $($rTamper.Output)"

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

    Assert-Test "3. PowerShell -File string argument binding & invalid arg rejection" {
        $r1 = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Install", "-DriveLetter", "C", "-UserSid", "S-1-5-21-1-2-3")
        Assert-Equal $r1.ExitCode 1 "Drive C must exit 1"
        Assert-True ($r1.Output -match 'system drive C: is strictly forbidden') "Unexpected C: error: $($r1.Output)"

        $r2 = Invoke-ProvisionerCli -CliArgs @("-Action", "Install", "-DriveLetter", "R", "-Label", 'bad"inject&calc', "-UserSid", "S-1-5-21-1-2-3")
        Assert-Equal $r2.ExitCode 1 "Injection label must exit 1"
        Assert-True ($r2.Output -match 'Invalid -Label') "Unexpected label error: $($r2.Output)"

        $r3 = Invoke-TestProvisionerCliInProcess -CliArgs @("-DriveLetter", "R", "-Dynamic", "1")
        Assert-Equal $r3.ExitCode 1 "Missing -Action must exit 1"
        Assert-True ($r3.Output -match 'Missing required parameter -Action') "Unexpected missing Action output: $($r3.Output)"

        $r4 = Invoke-TestProvisionerCliInProcess -CliArgs @("-Action", "Install", "-DriveLetter", "R", "-Dynamic", "2")
        Assert-True ($r4.ExitCode -ne 0) "Invalid -Dynamic 2 must fail"
    }

    Assert-Test "4. Strict input, security, NTFS reparse path chain, ZipSlip & SHA-256 validation" {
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

        Assert-True (([string](Test-ZipEntrySafePath -EntryFullName "files.cab" -DestinationRoot $testRoot)) -ne "") "files.cab should pass"
        Assert-True (([string](Test-ZipEntrySafePath -EntryFullName "sub/files.cab" -DestinationRoot $testRoot)) -ne "") "sub/files.cab should pass"
        foreach ($evil in @("../evil", "..\evil", "/abs", "C:\abs", "a`0b", "")) {
            Assert-Throws { Test-ZipEntrySafePath -EntryFullName $evil -DestinationRoot $testRoot } "" "ZipSlip '$evil' must throw"
        }

        Assert-Throws { Assert-StaticCommitHeadroom -SizeGB 8 -Dynamic 0 -FreeVirtualMemoryKB (4L * 1048576L) } "" "Static commit headroom exceeded must throw"
        Assert-StaticCommitHeadroom -SizeGB 8 -Dynamic 1 -FreeVirtualMemoryKB (1L * 1048576L)

        try {
            Set-Item -Path "Function:\Assert-AdminOnlyStagingBase" -Value ([scriptblock]::Create("return '$testStageBase'"))
            Assert-Throws { Install-AimToolkitFromPackage -InstallerPath $regularZip -ExpectedSha256 ("0" * 64) } "SHA-256 mismatch" "SHA-256 mismatch must throw"
        }
        finally {
            Set-Item -Path "Function:\Assert-AdminOnlyStagingBase" -Value $origAssertAdminOnlyStagingBase
        }
    }

    Assert-Test "5. Wave 1 negative reparse-trap deletion tests (Remove-DirectoryReparseSafe, AimInstaller, AimSelfUpdate, AimVolume)" {
        $outsideKeepDir = Join-Path $testRoot "reparse_trap_outside_keep"
        [System.IO.Directory]::CreateDirectory($outsideKeepDir) | Out-Null
        $outsideSentinel = Join-Path $outsideKeepDir "must_survive.txt"
        [System.IO.File]::WriteAllText($outsideSentinel, "precious-data")

        foreach ($unsafeDel in @('', 'C:\', 'C:', '.', '..', '\\server\share')) {
            Assert-Throws { Remove-DirectoryReparseSafe -Path $unsafeDel -RetryDelayMs 0 } "" "Remove-DirectoryReparseSafe must reject unsafe path '$unsafeDel'"
        }

        $directJunc = Join-Path $testRoot "reparse_trap_direct_junc"
        $null = & cmd /c mklink /J "`"$directJunc`"" "`"$outsideKeepDir`""
        Assert-Equal $LASTEXITCODE 0 "mklink /J direct failed"
        Remove-DirectoryReparseSafe -Path $directJunc -RetryDelayMs 0
        Assert-Equal ([System.IO.Directory]::Exists($directJunc)) $false "Direct junction must be unlinked"
        Assert-True ([System.IO.File]::Exists($outsideSentinel)) "Outside target sentinel must survive direct junction delete"

        $instStageTrap = Join-Path $testRoot "inst_stage_trap"
        $instExtractTrap = Join-Path $testRoot "inst_extract_trap"
        [System.IO.Directory]::CreateDirectory($instStageTrap) | Out-Null
        [System.IO.Directory]::CreateDirectory($instExtractTrap) | Out-Null
        $j1 = Join-Path $instStageTrap "junc"
        $j2 = Join-Path $instExtractTrap "junc"
        $null = & cmd /c mklink /J "`"$j1`"" "`"$outsideKeepDir`""
        Assert-Equal $LASTEXITCODE 0 "mklink /J j1 failed"
        $null = & cmd /c mklink /J "`"$j2`"" "`"$outsideKeepDir`""
        Assert-Equal $LASTEXITCODE 0 "mklink /J j2 failed"
        Remove-StagingDirsSafe -StagedPackage ([pscustomobject]@{ StageDir = $instStageTrap; ExtractDir = $instExtractTrap })
        Assert-Equal ([System.IO.Directory]::Exists($instStageTrap)) $false "StageDir must be removed"
        Assert-Equal ([System.IO.Directory]::Exists($instExtractTrap)) $false "ExtractDir must be removed"
        Assert-True ([System.IO.File]::Exists($outsideSentinel)) "Outside sentinel must survive Remove-StagingDirsSafe"

        $suStageTrap = Join-Path $testRoot "su_stage_trap"
        $suBakTrap = Join-Path $testRoot "su_bak_trap"
        [System.IO.Directory]::CreateDirectory($suStageTrap) | Out-Null
        [System.IO.Directory]::CreateDirectory($suBakTrap) | Out-Null
        $j3 = Join-Path $suStageTrap "junc"
        $j4 = Join-Path $suBakTrap "junc"
        $null = & cmd /c mklink /J "`"$j3`"" "`"$outsideKeepDir`""
        Assert-Equal $LASTEXITCODE 0 "mklink /J j3 failed"
        $null = & cmd /c mklink /J "`"$j4`"" "`"$outsideKeepDir`""
        Assert-Equal $LASTEXITCODE 0 "mklink /J j4 failed"
        Remove-StagingDirsSafe -Paths @($suStageTrap, $suBakTrap)
        Assert-Equal ([System.IO.Directory]::Exists($suStageTrap)) $false "SelfUpdate staging dir must be removed"
        Assert-Equal ([System.IO.Directory]::Exists($suBakTrap)) $false "SelfUpdate backup dir must be removed"
        Assert-True ([System.IO.File]::Exists($outsideSentinel)) "Outside sentinel must survive Remove-StagingDirsSafe"

        $volBase = Join-Path $testRoot "vol_stg_base"
        $volRun = Join-Path $volBase "run_trap"
        [System.IO.Directory]::CreateDirectory($volRun) | Out-Null
        $j5 = Join-Path $volRun "junc"
        $null = & cmd /c mklink /J "`"$j5`"" "`"$outsideKeepDir`""
        Assert-Equal $LASTEXITCODE 0 "mklink /J j5 failed"
        Remove-OnDiskStagingRunDirSafe -RunStagingDir $volRun -BaseStagingDir $volBase
        Assert-Equal ([System.IO.Directory]::Exists($volRun)) $false "RunStagingDir must be removed"
        Assert-Equal ([System.IO.Directory]::Exists($volBase)) $false "Empty BaseStagingDir must be removed"
        Assert-True ([System.IO.File]::Exists($outsideSentinel)) "Outside sentinel must survive Remove-OnDiskStagingRunDirSafe"
    }

    Assert-Test "6. Wave 1 static AST contract: zero Remove-Item -Recurse in runtime provisioner & non-reparse stack walk in Grant-OnDiskStagingRecoveryAccess" {
        $allProvPs1 = @($provPath) + @(Get-ChildItem -LiteralPath (Join-Path $provDir "lib") -Filter "*.ps1" -File | ForEach-Object { $_.FullName })
        $deleteAliases = @('remove-item', 'ri', 'rm', 'del', 'erase', 'rd', 'rmdir')

        foreach ($ps1Path in $allProvPs1) {
            $tokens = $null
            $parseErrs = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($ps1Path, [ref]$tokens, [ref]$parseErrs)
            Assert-Equal $parseErrs.Count 0 "AST parse errors in '$ps1Path'"

            $recurseCmds = @($ast.FindAll({
                param($node)
                if ($node -isnot [System.Management.Automation.Language.CommandAst]) { return $false }
                $cmdName = $node.GetCommandName()
                if ([string]::IsNullOrEmpty($cmdName) -or ($deleteAliases -notcontains $cmdName.ToLowerInvariant())) { return $false }
                foreach ($el in $node.CommandElements) {
                    if ($el -is [System.Management.Automation.Language.CommandParameterAst] -and $el.ParameterName -match '^Recurse?$|^r$') {
                        return $true
                    }
                }
                return $false
            }, $true))
            Assert-Equal $recurseCmds.Count 0 "Runtime provisioner '$ps1Path' must NEVER call Remove-Item -Recurse"

            $rawText = [System.IO.File]::ReadAllText($ps1Path)
            Assert-True ($rawText -notmatch '(?i)\b(?:Remove-Item|ri|rm|del|erase|rd|rmdir)\b[^\r\n]*-(?:Recurse|r)\b') "Regex forbidden recursive delete in '$ps1Path'"
        }

        $aimVolTokens = $null
        $aimVolErrs = $null
        $aimVolAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $provDir "lib\AimVolume.ps1"), [ref]$aimVolTokens, [ref]$aimVolErrs)
        Assert-Equal $aimVolErrs.Count 0 "AimVolume.ps1 parse errors"
        $grantFnAst = $aimVolAst.Find({
            param($node)
            ($node -is [System.Management.Automation.Language.FunctionDefinitionAst]) -and ($node.Name -eq 'Grant-OnDiskStagingRecoveryAccess')
        }, $true)
        Assert-True ($null -ne $grantFnAst) "Grant-OnDiskStagingRecoveryAccess AST missing in AimVolume.ps1"
        $grantSrc = $grantFnAst.Extent.Text
        Assert-True ($grantSrc -notmatch 'AllDirectories') "Grant-OnDiskStagingRecoveryAccess must NOT use SearchOption.AllDirectories"
        Assert-True ($grantSrc -match 'Get-ChildItem' -eq $false) "Grant-OnDiskStagingRecoveryAccess must NOT use Get-ChildItem"

        $recRoot = Join-Path $testRoot "grant_recovery_root"
        $recSub = Join-Path $recRoot "sub"
        $recOutside = Join-Path $testRoot "grant_recovery_outside"
        $recOutsideFile = Join-Path $recOutside "untouched.txt"
        [System.IO.Directory]::CreateDirectory($recSub) | Out-Null
        [System.IO.Directory]::CreateDirectory($recOutside) | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $recSub "inner.txt"), "data")
        [System.IO.File]::WriteAllText($recOutsideFile, "safe")

        $extraSid = 'S-1-5-21-55555-66666-77777-1001'
        $juncInRec = Join-Path $recRoot "trap_link"
        $null = & cmd /c mklink /J "`"$juncInRec`"" "`"$recOutside`""
        Assert-Equal $LASTEXITCODE 0 "mklink /J failed"
        try {
            $protSubSec = [System.IO.Directory]::GetAccessControl($recSub)
            $protSubSec.SetAccessRuleProtection($true, $false)
            $curSidObj = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
            $protSubSec.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($curSidObj, [System.Security.AccessControl.FileSystemRights]::FullControl, ([System.Security.AccessControl.InheritanceFlags]::ContainerInherit -bor [System.Security.AccessControl.InheritanceFlags]::ObjectInherit), [System.Security.AccessControl.PropagationFlags]::None, [System.Security.AccessControl.AccessControlType]::Allow)))
            [System.IO.Directory]::SetAccessControl($recSub, $protSubSec)

            Grant-OnDiskStagingRecoveryAccess -RunStagingDir $recRoot -UserSid $extraSid

            $subAcl = [System.IO.Directory]::GetAccessControl($recSub)
            $subSids = @($subAcl.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]) | ForEach-Object { $_.IdentityReference.Value })
            Assert-True ($subSids -contains $extraSid) "Protected subdirectory inside RunStagingDir must receive recovery UserSid"

            $outAcl = [System.IO.Directory]::GetAccessControl($recOutside)
            $outSids = @($outAcl.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]) | ForEach-Object { $_.IdentityReference.Value })
            Assert-True ($outSids -notcontains $extraSid) "Grant-OnDiskStagingRecoveryAccess must NOT traverse junction into outside target directory"
        }
        finally {
            [System.IO.Directory]::Delete($juncInRec, $false)
        }
    }

    Invoke-RegisteredCrbTests -Salt 'ProvisionerSelfCheck'
}
finally {
    Close-TestRunspaceSession -Session $script:cliRunspaceSess
    try { Set-Location -LiteralPath $origPsLoc } catch {}
    try { [System.Environment]::CurrentDirectory = $origEnvCwd } catch {}
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Complete-CrbTestSuite -SuiteName "Provisioner SelfCheck & Security"
