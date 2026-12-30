$ErrorActionPreference = 'Stop'
$probeMutex = $null; $probeOwned = $false
$legacyProbe = $null; $legacyOwned = $false
try {
    $created = $false
    $probeMutex = New-Object Threading.Mutex($true, 'Local\SwopWay', [ref]$created)
    if (-not $created) { throw 'SwopWay tray is running (Local\SwopWay held); exit the tray before running Verify-OfficialRestore.ps1.' }
    $probeOwned = $true
    $legacyCreated = $false
    $legacyProbe = New-Object Threading.Mutex($true, 'Local\LiteGatewayForAIAgent', [ref]$legacyCreated)
    if (-not $legacyCreated) { throw 'SwopWay tray is running (Local\LiteGatewayForAIAgent held); exit the tray before running Verify-OfficialRestore.ps1.' }
    $legacyOwned = $true
} finally {
    if ($legacyOwned) { $legacyProbe.ReleaseMutex() }
    if ($legacyProbe) { $legacyProbe.Dispose() }
    if ($probeOwned) { $probeMutex.ReleaseMutex() }
    if ($probeMutex) { $probeMutex.Dispose() }
}
$projectRoot = Split-Path $PSScriptRoot -Parent
$tempRoot = [IO.Path]::GetFullPath($env:TEMP).TrimEnd('\') + '\'
$fixture = [IO.Path]::GetFullPath((Join-Path $tempRoot ('lg-restore-' + [Guid]::NewGuid().ToString('N'))))
if (-not $fixture.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase)) { throw 'Invalid fixture root.' }
$tray = Join-Path $fixture 'src\tray'; $local = Join-Path $fixture 'local'; $codex = Join-Path $fixture 'codex'
$library = Join-Path $local 'Claude-3p\configLibrary'; $configDir = Join-Path $fixture 'config'
New-Item -ItemType Directory -Force -Path $tray,$library,$codex,$configDir,(Join-Path $fixture 'runtime') | Out-Null
$utf8 = New-Object Text.UTF8Encoding($false)
try {
    foreach ($name in @('tray.ps1','settings.ps1','claude_ctl.ps1','codex_ctl.ps1','diagnostics.ps1','model-template.json')) {
        Copy-Item -LiteralPath (Join-Path $projectRoot ('src\tray\' + $name)) -Destination (Join-Path $tray $name)
    }
    Copy-Item -LiteralPath (Join-Path $projectRoot 'runtime\gateway') -Destination (Join-Path $fixture 'runtime\gateway') -Recurse
    # Never enumerate or close a real desktop client in an isolated fixture.
    [IO.File]::AppendAllText((Join-Path $tray 'claude_ctl.ps1'), "`r`nfunction Get-ClaudeDesktopAppInfo { return `$null }`r`n", $utf8)
    [IO.File]::AppendAllText((Join-Path $tray 'tray.ps1'), "`r`nfunction Resolve-ProcName { return 'lg-fixture-never-running-027' }`r`n", $utf8)
    $probe = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0); $probe.Start(); $claudePort = [int]$probe.LocalEndpoint.Port; $probe.Stop()
    $probe = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0); $probe.Start(); $codexPort = [int]$probe.LocalEndpoint.Port; $probe.Stop()
    [IO.File]::AppendAllText((Join-Path $tray 'settings.ps1'), ("`r`nfunction Get-LiteGatewayPort { return " + $codexPort + " }`r`n"), $utf8)
    $yaml = @"
version: 1
server:
  host: 127.0.0.1
  port: $claudePort
  default_anthropic_version: "2023-06-01"
secrets:
  backend: dpapi
  file: "$($fixture.Replace('\','/'))/unused.dpapi"
models:
  claude-fixture:
    upstream_model: fixture
    api_base: https://example.test
    timeout_seconds: 30
"@
    [IO.File]::WriteAllText((Join-Path $configDir 'config.thin.yaml'), $yaml, $utf8)
    $entry = '{"inferenceProvider":"gateway","inferenceGatewayBaseUrl":"http://127.0.0.1:' + $claudePort + '","custom":"preserve"}'
    $entryPath = Join-Path $library 'fixture.json'; $metaPath = Join-Path $library '_meta.json'
    [IO.File]::WriteAllText($entryPath, $entry, $utf8)
    [IO.File]::WriteAllText($metaPath, '{"appliedId":"fixture","entries":[{"id":"fixture","name":"fixture"}],"extra":"preserve"}', $utf8)
    $auth = Join-Path $codex 'auth.json'; [IO.File]::WriteAllText($auth, '{"fixture":"preserve"}', $utf8)
    $toml = @'
model_provider = "swopway"
model = "fixture-model"

[model_providers.external]
name = "preserve"
base_url = "https://example.test/v1"
wire_api = "responses"
'@
    $cfg = Join-Path $codex 'config.toml'; [IO.File]::WriteAllText($cfg, $toml, $utf8)
    $beforeEntry = [IO.File]::ReadAllBytes($entryPath); $beforeAuth = [IO.File]::ReadAllBytes($auth)
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $projectRoot 'tools\Restore-OfficialDefaults.ps1') -InstallRoot $fixture -LocalAppData $local -CodexHome $codex -Silent
    if ($LASTEXITCODE -ne 0) { throw ('Isolated restore failed: ' + $LASTEXITCODE) }
    $meta = [IO.File]::ReadAllText($metaPath) | ConvertFrom-Json
    if ($null -ne $meta.appliedId -or $meta.entries.Count -ne 1 -or $meta.extra -ne 'preserve') { throw 'Claude metadata was not safely restored.' }
    if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($entryPath)) -ne [Convert]::ToBase64String($beforeEntry)) { throw 'Claude entry changed.' }
    if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($auth)) -ne [Convert]::ToBase64String($beforeAuth)) { throw 'Codex auth changed.' }
    $text = [IO.File]::ReadAllText($cfg)
    if ($text -notmatch '(?m)^model_provider\s*=\s*"openai"' -or $text -notmatch '\[model_providers\.external\]' -or $text -notmatch 'name = "preserve"') { throw 'Codex official mode or external section was not preserved.' }
    Write-Host 'PASS: isolated standalone restore preserves Claude entry, Codex auth and external section'
    $external = '{"inferenceProvider":"gateway","inferenceGatewayBaseUrl":"https://example.test/v1","custom":"preserve"}'
    [IO.File]::WriteAllText($entryPath, $external, $utf8)
    [IO.File]::WriteAllText($metaPath, '{"appliedId":"fixture","entries":[{"id":"fixture","name":"fixture"}]}', $utf8)
    [IO.File]::WriteAllText($cfg, 'model_provider = "external"' + "`r`n" + '[model_providers.external]' + "`r`n" + 'name = "preserve"', $utf8)
    $beforeMeta = [IO.File]::ReadAllBytes($metaPath); $beforeCfg = [IO.File]::ReadAllBytes($cfg)
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $projectRoot 'tools\Restore-OfficialDefaults.ps1') -InstallRoot $fixture -LocalAppData $local -CodexHome $codex -Silent
    if ($LASTEXITCODE -ne 0) { throw 'External fixture failed.' }
    if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($metaPath)) -ne [Convert]::ToBase64String($beforeMeta) -or
        [Convert]::ToBase64String([IO.File]::ReadAllBytes($cfg)) -ne [Convert]::ToBase64String($beforeCfg) -or
        [IO.File]::ReadAllText($entryPath) -cne $external) { throw 'External settings were modified.' }
    Write-Host 'PASS: external Claude and Codex settings remain unchanged'
    [IO.File]::AppendAllText((Join-Path $tray 'claude_ctl.ps1'), "`r`nfunction Get-ClaudeDesktopModeState { return @{ Mode = 'policy'; CanSwitch = `$false; Reason = 'fixture' } }`r`n", $utf8)
    [IO.File]::WriteAllText($entryPath, $entry, $utf8)
    [IO.File]::WriteAllText($metaPath, '{"appliedId":"fixture","entries":[{"id":"fixture","name":"fixture"}]}', $utf8)
    [IO.File]::WriteAllText($cfg, 'model_provider = "swopway"' + "`r`n" + 'model = "fixture-model"', $utf8)
    [IO.File]::WriteAllText((Join-Path $codex '.tray-hot-pending.json'), '{broken', $utf8)
    $beforeMeta = [IO.File]::ReadAllBytes($metaPath); $beforeCfg = [IO.File]::ReadAllBytes($cfg)
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $projectRoot 'tools\Restore-OfficialDefaults.ps1') -InstallRoot $fixture -LocalAppData $local -CodexHome $codex -Silent
    if ($LASTEXITCODE -eq 0) { throw 'Pending configuration should report incomplete restore.' }
    if ([Convert]::ToBase64String([IO.File]::ReadAllBytes($metaPath)) -ne [Convert]::ToBase64String($beforeMeta) -or
        [Convert]::ToBase64String([IO.File]::ReadAllBytes($cfg)) -ne [Convert]::ToBase64String($beforeCfg)) { throw 'Policy or pending settings were modified.' }
    Write-Host 'PASS: policy and pending configuration remain unchanged'
} finally {
    if ($fixture.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $fixture)) { Remove-Item -LiteralPath $fixture -Recurse -Force }
}
