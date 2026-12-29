param([string]$Python = '')
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
Set-Location -LiteralPath $root
if (-not $Python) {
    $candidate = Join-Path $env:LOCALAPPDATA 'Programs\Python\Python312\python.exe'
    if (Test-Path -LiteralPath $candidate) { $Python = $candidate }
    else {
        $command = Get-Command python.exe -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($command) { $Python = $command.Source }
    }
}
if (-not $Python -or -not (Test-Path -LiteralPath $Python)) { throw 'Python 3.12 is required for the tests.' }
$testRoot = Join-Path $root ('build\a' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
$local = Join-Path $testRoot 'local'; $temp = Join-Path $testRoot 'temp'; $codex = Join-Path $testRoot 'codex'
New-Item -ItemType Directory -Force -Path $local,$temp,$codex | Out-Null
$env:LOCALAPPDATA = $local; $env:TEMP = $temp; $env:TMP = $temp; $env:CODEX_HOME = $codex
$env:PYTHONPATH = Join-Path $root 'src'
$env:PATH = (Split-Path $Python -Parent) + ';' + $env:PATH
$failed = New-Object System.Collections.ArrayList

function Invoke-Step([string]$name, [scriptblock]$body) {
    Write-Host ("--- " + $name)
    $global:LASTEXITCODE = 0
    try {
        $saved = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { & $body } finally { $ErrorActionPreference = $saved }
        if ($LASTEXITCODE -ne 0) { throw ("exit code " + $LASTEXITCODE) }
        Write-Host ("PASS: " + $name)
    } catch {
        [void]$failed.Add($name)
        Write-Host ("FAIL: " + $name + ': ' + $_.Exception.Message)
    }
}

Invoke-Step 'PowerShell encoding and syntax' {
    $files = @(Get-ChildItem (Join-Path $root 'src\tray') -Filter '*.ps1' -File) +
             @(Get-ChildItem (Join-Path $root 'scripts') -Filter '*.ps1' -File) +
             @(Get-Item (Join-Path $root 'build.ps1')) +
             @(Get-Item (Join-Path $root 'tools\Build-Installer.ps1')) +
             @(Get-Item (Join-Path $root 'tools\Restore-OfficialDefaults.ps1')) +
             @(Get-ChildItem (Join-Path $root 'tests') -Filter '*.ps1' -File)
    $utf8 = New-Object Text.UTF8Encoding($false, $true)
    foreach ($file in $files) {
        $bytes = [IO.File]::ReadAllBytes($file.FullName)
        $isTest = $file.DirectoryName -ieq (Join-Path $root 'tests')
        if ($isTest) {
            foreach ($byte in $bytes) { if ($byte -gt 127) { throw ('Test entry is not ASCII: ' + $file.Name) } }
        } elseif ($bytes.Length -lt 3 -or $bytes[0] -ne 239 -or $bytes[1] -ne 187 -or $bytes[2] -ne 191) {
            throw ('Missing UTF-8 BOM: ' + $file.Name)
        }
        $null = $utf8.GetString($bytes)
        $tokens = $null; $errors = $null
        [void][Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors)
        if ($errors.Count -gt 0) { throw ('Parse error: ' + $file.Name + ' ' + $errors[0].Message) }
    }
    $hostBytes = [IO.File]::ReadAllBytes((Join-Path $root 'src\host\launcher.cs'))
    foreach ($byte in $hostBytes) { if ($byte -gt 127) { throw 'launcher.cs is not ASCII' } }
}
Invoke-Step 'Codex credential policy' { & powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File tests\Verify-CredentialPolicy.ps1 }
Invoke-Step 'Claude Python tests' { & $Python -B -m unittest discover -s tests\python\claude }
Invoke-Step 'Claude standalone test isolation' { & $Python -B tests\Verify-ClaudeTestIsolation.py }
Invoke-Step 'Codex Python tests' { & $Python -B -m unittest discover -s tests\python\codex }
Invoke-Step 'Host regression T01-T42' { & powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File tests\Run-CodexTests.ps1 }
Invoke-Step 'Desktop reload self-test' { & powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File tests\Measure-DesktopProviderReload.ps1 -Mode SelfTest }
Invoke-Step 'Gateway hot-switch self-test' { & powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File tests\Measure-LiteGatewayHotSwitch.ps1 -Mode SelfTest }
Invoke-Step 'Claude controller safety and proxy' { & powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File tests\Verify-ClaudeController.ps1 }
Invoke-Step 'Claude desktop lifecycle and snapshot safety' {
    if ([Environment]::UserInteractive) { & powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File tests\Verify-ClaudeDesktopLifecycle.ps1 }
    else { Write-Host 'SKIP: Claude desktop lifecycle requires an interactive desktop session.' }
}
Invoke-Step 'Native UI three self-tests' {
    $exe = Join-Path $root 'runtime\ui\LiteGateway.NativeUi.exe'
    foreach ($mode in @('light','dark','compact')) {
        $out = Join-Path $testRoot ($mode + '.out'); $err = Join-Path $testRoot ($mode + '.err')
        $args = if ($mode -eq 'compact') { @('--self-test','--preview-theme=light','--preview-size=compact') } else { @('--self-test',('--preview-theme=' + $mode)) }
        $p = Start-Process -FilePath $exe -ArgumentList $args -WindowStyle Hidden -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
        $null = $p.Handle
        if (-not $p.WaitForExit(30000)) { $p.Kill(); $p.WaitForExit(); throw ($mode + ' UI self-test timed out') }
        $p.Refresh()
        $text = [IO.File]::ReadAllText($out)
        if ($p.ExitCode -ne 0 -or $text -notmatch 'PASS:') { throw ($mode + ' UI self-test failed') }
        Write-Host ($mode + ': ' + $text.Trim())
    }
}
Invoke-Step 'Native UI protocol and quit handshake' { & $Python -B tests\Verify-NativeUi.py }
Invoke-Step 'Packaged dual-process integration' { & $Python -B tests\Verify-Packaged.py }

Write-Host ('Failures: ' + $failed.Count)
if ($failed.Count -gt 0) { $failed | ForEach-Object { Write-Host (' - ' + $_) }; exit 1 }
exit 0
