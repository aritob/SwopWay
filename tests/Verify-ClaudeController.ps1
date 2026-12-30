$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$tempRoot = [IO.Path]::GetFullPath($env:TEMP).TrimEnd('\') + '\'
$TestRoot = [IO.Path]::GetFullPath((Join-Path $tempRoot ('lg-ctl-' + [Guid]::NewGuid().ToString('N'))))
if (-not $TestRoot.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase)) { throw 'Invalid test root.' }
New-Item -ItemType Directory -Path $TestRoot | Out-Null
$env:LOCALAPPDATA = Join-Path $TestRoot 'local'
$env:CODEX_HOME = Join-Path $TestRoot 'codex'
New-Item -ItemType Directory -Force -Path $env:LOCALAPPDATA, $env:CODEX_HOME | Out-Null
$script:appDir = Join-Path $root 'src\tray'
$script:codexRoot = $env:CODEX_HOME
$lgInstallRoot = $root
$lgGatewayDir = Join-Path $root 'runtime\gateway'
$lgClaudeConfigPath = Join-Path $TestRoot 'claude.yaml'
. (Join-Path $script:appDir 'settings.ps1')
. (Join-Path $script:appDir 'claude_ctl.ps1')
$listener = $null
$job = $null
$ownedExe = $null
$realExe = $null
$realConfig = $null
$ownedRuntime = Join-Path $env:LOCALAPPDATA 'SwopWay\claude-runtime.json'
try {
    $listener = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $port = [int]$listener.LocalEndpoint.Port
    $yaml = @"
version: 1
server:
  host: 127.0.0.1
  port: $port
  default_anthropic_version: "2023-06-01"
secrets:
  backend: dpapi
  file: "$($TestRoot.Replace('\','/'))/dummy.dpapi"
models:
  claude-test:
    upstream_model: fixture
    api_base: https://example.test
    timeout_seconds: 30
"@
    [IO.File]::WriteAllText($lgClaudeConfigPath, $yaml, (New-Object Text.UTF8Encoding($false)))
    if ((Get-ClaudeGatewayPort) -ne $port) { throw 'Could not read configured port.' }
    $identity = Get-ClaudeGatewayIdentity
    if ($identity.State -ne 'UnknownOrOccupied') { throw 'Unknown listener not classified as occupied.' }
    $result = Stop-ClaudeGateway
    if ($result.Ok -or $result.Stopped) { throw 'Unknown listener was not safely rejected.' }
    $client = New-Object Net.Sockets.TcpClient
    try { $client.Connect([Net.IPAddress]::Loopback, $port) } finally { $client.Dispose() }
    $listener.Stop(); $listener = $null
    Write-Host 'PASS: unknown listener remains alive after stop request'

    $ready = Join-Path $TestRoot 'ready.flag'
    $job = Start-Job -ArgumentList $port, $ready -ScriptBlock {
        param($p, $flag)
        $server = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, [int]$p)
        try {
            $server.Start()
            [IO.File]::WriteAllText($flag, 'ready')
            for ($i = 0; $i -lt 2; $i++) {
                $c = $server.AcceptTcpClient()
                try {
                    $stream = $c.GetStream()
                    $buffer = New-Object byte[] 4096
                    $null = $stream.Read($buffer, 0, $buffer.Length)
                    $body = '{"status":"healthy","gateway":"thin","models":2,"available":2,"unavailable":0}'
                    $bytes = [Text.Encoding]::UTF8.GetBytes($body)
                    $head = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK`r`nContent-Type: application/json`r`nContent-Length: $($bytes.Length)`r`nConnection: close`r`n`r`n")
                    $stream.Write($head, 0, $head.Length); $stream.Write($bytes, 0, $bytes.Length); $stream.Flush()
                } finally { $c.Dispose() }
            }
        } finally { $server.Stop() }
    }
    $deadline = [DateTime]::UtcNow.AddSeconds(15)
    while (-not (Test-Path -LiteralPath $ready) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 100 }
    if (-not (Test-Path -LiteralPath $ready)) { throw 'Fixture HTTP server did not start.' }
    $env:HTTP_PROXY = 'http://127.0.0.1:1'
    $env:HTTPS_PROXY = 'http://127.0.0.1:1'
    $health = Get-ClaudeGatewayReadiness 3000
    if (-not $health.Reachable -or $health.Available -ne 2 -or $health.Models -ne 2) { throw 'Direct readiness check failed.' }
    $codexHealth = Invoke-LiteGatewayHttp 'GET' ('http://127.0.0.1:' + $port + '/health') 'fixture-token'
    if (-not $codexHealth.Ok -or $codexHealth.Status -ne 200) { throw 'Codex loopback HTTP check failed.' }
    Wait-Job $job -Timeout 10 | Out-Null
    if ($job.State -ne 'Completed') { throw 'Fixture HTTP server did not complete.' }
    Write-Host 'PASS: Claude and Codex loopback checks bypass invalid proxy'

    # A standalone fixture uses the exact production controller and process
    # identity checks, but it never binds a production port or reads credentials.
    $fixtureRoot = Join-Path $TestRoot 'owned'
    $fixtureDir = Join-Path $fixtureRoot 'runtime\gateway'
    New-Item -ItemType Directory -Force -Path $fixtureDir | Out-Null
    $ownedExe = Join-Path $fixtureDir 'swopway-gateway.exe'
    $csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
    & $csc /nologo /warnaserror /target:exe /platform:x64 /reference:System.Web.Extensions.dll "/out:$ownedExe" (Join-Path $PSScriptRoot 'Fake-ClaudeServer.cs')
    if ($LASTEXITCODE -ne 0) { throw 'Fixture process compilation failed.' }
    $probe = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
    $probe.Start(); $fixturePort = [int]$probe.LocalEndpoint.Port; $probe.Stop()
    $listener = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
    $listener.Start(); $otherPort = [int]$listener.LocalEndpoint.Port
    $env:LGA_TEST_PORT = [string]$fixturePort
    $lgInstallRoot = $fixtureRoot
    $lgGatewayDir = $fixtureDir
    $lgClaudeConfigPath = Join-Path $fixtureRoot 'fixture.yaml'
    [IO.File]::WriteAllText($lgClaudeConfigPath, 'fixture')
    $started = Start-ClaudeGateway
    if (-not $started.Ok) { throw ('Owned fixture did not start: ' + [string]$started.Error) }
    $first = Get-ClaudeGatewayIdentity
    if ($first.State -ne 'Owned') { throw 'Owned fixture identity was not verified.' }
    if (-not $started.Started -or $started.StartedIdentity.Pid -ne $first.Pid -or $started.StartedIdentity.StartTicks -ne $first.StartTicks) {
        throw 'Fixture launch identity was not attributed to the started process.'
    }
    $reused = Start-ClaudeGateway
    if (-not $reused.Ok -or $reused.Started) { throw 'Existing gateway was incorrectly attributed to a new launch.' }
    $wrongIdentity = @{ Pid = $first.Pid; StartTicks = 'wrong'; Port = $first.Port }
    $refused = Stop-ClaudeGateway $wrongIdentity
    if ($refused.Ok -or (Get-ClaudeGatewayIdentity).State -ne 'Owned') { throw 'Changed expected identity was not safely rejected.' }
    $restarted = Restart-ClaudeGateway
    if (-not $restarted.Ok) { throw ('Owned fixture restart failed: ' + [string]$restarted.Error) }
    $second = Get-ClaudeGatewayIdentity
    if ($second.State -ne 'Owned' -or $second.Pid -eq $first.Pid) { throw 'Owned fixture was not restarted.' }
    $client = New-Object Net.Sockets.TcpClient
    try { $client.Connect([Net.IPAddress]::Loopback, $otherPort) } finally { $client.Dispose() }
    $stopped = Stop-ClaudeGateway
    if (-not $stopped.Ok -or -not $stopped.Stopped) { throw 'Owned fixture did not stop.' }
    if ((Get-ClaudeGatewayIdentity).State -ne 'Stopped') { throw 'Owned fixture port was not released.' }
    $listener.Stop(); $listener = $null
    Write-Host 'PASS: owned fixture start, identity verification, restart and stop preserve another listener'

    # Exercise the real packaged gateway through the production PowerShell
    # controller with a dedicated DPAPI store and a non-production port.
    $realConfig = Join-Path $TestRoot 'real-claude.yaml'
    $realStore = Join-Path $TestRoot 'real-secrets.dpapi'
    $realExe = Join-Path $root 'runtime\gateway\swopway-gateway.exe'
    $probe = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
    $probe.Start(); $realPort = [int]$probe.LocalEndpoint.Port; $probe.Stop()
    if ($realPort -in @(4100, 4200)) { throw 'Fixture selected a production port.' }
    $env:LGA_CTL_CONFIG = $realConfig
    $env:LGA_CTL_STORE = $realStore
    $env:LGA_CTL_PORT = [string]$realPort
    $env:PYTHONPATH = Join-Path $root 'src'
    $fixtureScript = @'
import os
from pathlib import Path
import yaml
from gateway.claude.secrets import write_dpapi_store
config = {"version": 1, "server": {"host": "127.0.0.1", "port": int(os.environ["LGA_CTL_PORT"]),
          "default_anthropic_version": "2023-06-01"},
          "secrets": {"backend": "dpapi", "file": os.environ["LGA_CTL_STORE"]},
          "models": {"claude-fixture": {"upstream_model": "fixture", "api_base": "https://example.test", "timeout_seconds": 30}}}
Path(os.environ["LGA_CTL_CONFIG"]).write_text(yaml.safe_dump(config), encoding="utf-8")
write_dpapi_store(os.environ["LGA_CTL_STORE"], {"master_key": "fixture-master", "providers": {"claude-fixture": "fixture-key"},
                  "provider_endpoints": {"claude-fixture": "https://example.test"}})
'@
    $fixtureScript | & python.exe -B -
    if ($LASTEXITCODE -ne 0) { throw 'Packaged controller fixture preparation failed.' }
    $lgInstallRoot = $root
    $lgGatewayDir = Join-Path $root 'runtime\gateway'
    $lgClaudeConfigPath = $realConfig
    $observedPort = Get-ClaudeGatewayPort
    if ($observedPort -ne $realPort -or -not (Test-ClaudeGatewayPortFree $realPort)) {
        throw 'Packaged fixture port is invalid or unavailable.'
    }
    $started = Start-ClaudeGateway
    if (-not $started.Ok) { throw ('Packaged fixture did not start: ' + [string]$started.Error) }
    $actual = Get-ClaudeGatewayIdentity
    if ($actual.State -ne 'Owned') { throw 'Packaged fixture identity was not verified.' }
    if (-not $started.Started -or $started.StartedIdentity.Pid -ne $actual.Pid -or $started.StartedIdentity.StartTicks -ne $actual.StartTicks) {
        throw 'Packaged launch identity was not attributed to the started process.'
    }
    $actualProcess = $actual.Process
    $null = $actualProcess.Handle
    $control = Invoke-ClaudeGatewayControl 'status' 'GET' 3000
    if (-not $control.Ok -or [int]$control.Json.generation -ne 1) { throw 'Packaged status control failed.' }
    $reload = Invoke-ClaudeGatewayReload
    if (-not $reload.Ok -or $reload.Generation -ne 2 -or (Get-ClaudeGatewayIdentity).Pid -ne $actual.Pid) {
        throw 'Packaged controller reload failed or replaced process.'
    }
    $probe = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
    $probe.Start(); $newPort = [int]$probe.LocalEndpoint.Port; $probe.Stop()
    if ($newPort -in @(4100, 4200, $realPort)) { throw 'Fixture selected an unsuitable changed port.' }
    $text = [IO.File]::ReadAllText($realConfig)
    $changed = $text.Replace(('port: ' + $realPort), ('port: ' + $newPort))
    if ($changed -ceq $text) { throw 'Fixture port replacement failed.' }
    [IO.File]::WriteAllText($realConfig, $changed, (New-Object Text.UTF8Encoding($false)))
    $reload = Invoke-ClaudeGatewayReload
    if ($reload.Ok -or -not $reload.NeedsRestart) { throw 'Changed port did not require restart.' }
    $stopped = Stop-ClaudeGateway
    $actualProcess.Refresh()
    if (-not $stopped.Ok -or -not $stopped.Stopped -or -not $actualProcess.HasExited -or $actualProcess.ExitCode -ne 0) {
        throw 'Packaged controller graceful shutdown failed.'
    }
    if (-not (Test-ClaudeGatewayPortFree $realPort) -or (Test-Path -LiteralPath $ownedRuntime)) {
        throw 'Packaged graceful shutdown left its port or runtime file.'
    }
    Write-Host 'PASS: packaged controller DPAPI status, reload, port-change detection and graceful shutdown'
} finally {
    if ($listener) { $listener.Stop() }
    if ($job) { Stop-Job $job -ErrorAction SilentlyContinue; Remove-Job $job -Force -ErrorAction SilentlyContinue }
    if ($ownedExe -and (Test-Path -LiteralPath $ownedRuntime)) {
        try {
            $doc = [IO.File]::ReadAllText($ownedRuntime) | ConvertFrom-Json
            $p = Get-Process -Id ([int]$doc.pid) -ErrorAction Stop
            if ($p.Path -ieq $ownedExe -and [string]$p.StartTime.ToUniversalTime().Ticks -eq [string]$doc.startTicks -and
                [string]$doc.installRoot -ieq $fixtureRoot) { $p.Kill(); $p.WaitForExit(10000) | Out-Null }
        } catch { }
    }
    if ($realExe -and $realConfig -and (Test-Path -LiteralPath $ownedRuntime)) {
        try {
            $doc = [IO.File]::ReadAllText($ownedRuntime) | ConvertFrom-Json
            $p = Get-Process -Id ([int]$doc.pid) -ErrorAction Stop
            if ($p.Path -ieq $realExe -and [string]$p.StartTime.ToUniversalTime().Ticks -eq [string]$doc.startTicks -and
                [string]$doc.configPath -ieq $realConfig -and [string]$doc.installRoot -ieq $root) {
                $p.Kill(); $p.WaitForExit(10000) | Out-Null
            }
        } catch { }
    }
    if (Test-Path -LiteralPath $TestRoot) { Remove-Item -LiteralPath $TestRoot -Recurse -Force }
}
