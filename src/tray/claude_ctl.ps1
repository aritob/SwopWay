# Claude process control. This file is dot-sourced by the tray.
# Failure to establish ownership always leaves the listener untouched.
function Get-ClaudeConfigFingerprint([string]$path) {
    $hasher = [Security.Cryptography.SHA256]::Create()
    try { return [Convert]::ToBase64String($hasher.ComputeHash([IO.File]::ReadAllBytes($path))) }
    finally { $hasher.Dispose() }
}

function Get-ClaudeGatewayPort {
    if (-not (Test-Path -LiteralPath $lgClaudeConfigPath)) { return 4100 }
    $configPath = [IO.Path]::GetFullPath($lgClaudeConfigPath)
    $fingerprint = Get-ClaudeConfigFingerprint $configPath
    $cached = $script:claudePortCache
    if ($cached -and [string]$cached.Path -ieq $configPath -and [string]$cached.Fingerprint -ceq $fingerprint) {
        return [int]$cached.Port
    }
    $exe = Join-Path $lgGatewayDir 'lite-gateway.exe'
    if (-not (Test-Path -LiteralPath $exe)) { throw 'Claude gateway executable is unavailable.' }
    $value = & $exe claude --config $lgClaudeConfigPath --print-port 2>$null
    $port = 0
    if ($LASTEXITCODE -ne 0 -or -not [int]::TryParse(([string]($value | Select-Object -Last 1)).Trim(), [ref]$port) -or $port -lt 1 -or $port -gt 65535) {
        throw 'Cannot determine the Claude gateway port from its configuration.'
    }
    if ((Get-ClaudeConfigFingerprint $configPath) -cne $fingerprint) { throw 'Claude gateway configuration changed while reading its port.' }
    $script:claudePortCache = @{ Path = $configPath; Fingerprint = $fingerprint; Port = $port }
    return $port
}

function Test-ClaudeGatewayPortFree([int]$port) {
    $listener = $null
    try {
        $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $port)
        $listener.Start()
        return $true
    } catch { return $false }
    finally { if ($listener) { $listener.Stop() } }
}

function Format-ClaudeGatewaySummary([string]$Status, [int]$Available, [int]$Models) {
    if ($Status -eq 'degraded') { return ('网关部分可用 (' + $Available + '/' + $Models + ')') }
    return '网关运行中'
}

function Get-ClaudeGatewayReadiness([int]$TimeoutMs = 2000) {
    $out = @{ Reachable = $false; StatusCode = 0; Status = 'stopped'; Models = 0; Available = 0; Unavailable = 0; Summary = '网关已停止' }
    $response = $null; $reader = $null
    try {
        $port = Get-ClaudeGatewayPort
        $request = [System.Net.HttpWebRequest]::Create('http://127.0.0.1:' + $port + '/health/readiness')
        $request.Proxy = $null; $request.Method = 'GET'
        $request.Timeout = $TimeoutMs; $request.ReadWriteTimeout = $TimeoutMs
        $response = $request.GetResponse()
        $reader = New-Object IO.StreamReader($response.GetResponseStream(), [Text.Encoding]::UTF8)
        $doc = $reader.ReadToEnd() | ConvertFrom-Json
        if ([int]$response.StatusCode -ne 200 -or [string]$doc.gateway -ne 'thin') { return $out }
        $out.Reachable = $true; $out.StatusCode = 200; $out.Status = [string]$doc.status
        $out.Models = [int]$doc.models; $out.Available = [int]$doc.available; $out.Unavailable = [int]$doc.unavailable
        $out.Summary = Format-ClaudeGatewaySummary ([string]$out.Status) ([int]$out.Available) ([int]$out.Models)
    } catch { }
    finally { if ($reader) { $reader.Dispose() }; if ($response) { $response.Dispose() } }
    return $out
}

function Get-ClaudeGatewayIdentity {
    $result = @{ State = 'UnknownOrOccupied'; Pid = 0; StartTicks = ''; Reason = '无法核验 Claude Code 网关身份'; Port = 0; Process = $null }
    try {
        $port = Get-ClaudeGatewayPort
        $runtime = Join-Path $env:LOCALAPPDATA 'LiteGateway\claude-runtime.json'
        $doc = $null
        if (Test-Path -LiteralPath $runtime) {
            try { $doc = [IO.File]::ReadAllText($runtime, [Text.Encoding]::UTF8) | ConvertFrom-Json } catch { }
        }
        # A running owned instance may still listen on the previous port after
        # the config changes. Verify its runtime port before using it.
        $runtimePort = 0; $runtimePid = 0
        if ($doc -and [int]::TryParse([string]$doc.port, [ref]$runtimePort) -and
            [int]::TryParse([string]$doc.pid, [ref]$runtimePid) -and $runtimePid -gt 0 -and
            $runtimePort -gt 0 -and $runtimePort -le 65535 -and $runtimePort -ne $port) {
            $oldPids = @(Get-LiteGatewayListeningPids $runtimePort)
            if ($oldPids.Count -eq 1 -and [int]$oldPids[0] -eq $runtimePid) { $port = $runtimePort }
        }
        $result.Port = $port
        $pids = @(Get-LiteGatewayListeningPids $port)
        if ($pids.Count -eq 0 -and (Test-ClaudeGatewayPortFree $port)) {
            $result.State = 'Stopped'; $result.Reason = ''; return $result
        }
        if ($pids.Count -ne 1) { return $result }
        if (-not (Test-Path -LiteralPath $runtime)) { return $result }
        $doc = [IO.File]::ReadAllText($runtime, [Text.Encoding]::UTF8) | ConvertFrom-Json
        if ([int]$doc.pid -le 0 -or [int]$doc.pid -ne [int]$pids[0] -or [int]$doc.port -ne $port) { return $result }
        if ([string]$doc.startTicks -eq '' -or [string]$doc.startTicks -eq '0') { return $result }
        if ([IO.Path]::GetFullPath([string]$doc.configPath) -ine [IO.Path]::GetFullPath($lgClaudeConfigPath)) { return $result }
        if ([IO.Path]::GetFullPath([string]$doc.installRoot).TrimEnd('\') -ine [IO.Path]::GetFullPath($lgInstallRoot).TrimEnd('\')) { return $result }
        $info = Get-LiteGatewayOsProcessInfo ([int]$doc.pid)
        $expectedExe = [IO.Path]::GetFullPath((Join-Path $lgGatewayDir 'lite-gateway.exe'))
        if (-not $info.Exists -or [string]$info.StartTicks -ne [string]$doc.startTicks -or
            [string]$info.ExePath -ine $expectedExe -or -not $info.UserSid -or
            [string]$info.UserSid -ne [string](Get-LiteGatewayCurrentUserSid)) { return $result }
        $proc = Get-CimInstance Win32_Process -Filter ('ProcessId=' + [int]$doc.pid) -ErrorAction Stop
        $cmd = [string]$proc.CommandLine
        if ($cmd -notmatch '(?i)(?:^|\s)claude(?:\s|$)' -or $cmd -notmatch '(?i)(?:^|\s)--config(?:\s|=)' -or
            $cmd -notmatch '(?i)(?:^|\s)--runtime-file(?:\s|=)' -or
            $cmd.IndexOf($lgClaudeConfigPath, [StringComparison]::OrdinalIgnoreCase) -lt 0 -or
            $cmd.IndexOf($runtime, [StringComparison]::OrdinalIgnoreCase) -lt 0) { return $result }
        $result.State = 'Owned'; $result.Pid = [int]$doc.pid; $result.StartTicks = [string]$doc.startTicks
        $result.Process = $info.Process; $result.Reason = ''
    } catch { }
    return $result
}

function Get-ClaudeGatewayControlToken($identity) {
    if (-not $identity -or $identity.State -ne 'Owned') { return $null }
    try {
        $runtime = Join-Path $env:LOCALAPPDATA 'LiteGateway\claude-runtime.json'
        $doc = [IO.File]::ReadAllText($runtime, [Text.Encoding]::UTF8) | ConvertFrom-Json
        if ([int]$doc.pid -ne [int]$identity.Pid -or [string]$doc.startTicks -cne [string]$identity.StartTicks -or
            [int]$doc.port -ne [int]$identity.Port -or -not [string]$doc.controlTokenDpapi) { return $null }
        return (Unprotect-LiteGatewaySecret ([string]$doc.controlTokenDpapi))
    } catch { return $null }
}

function Invoke-ClaudeGatewayControl([string]$Path, [string]$Method = 'POST', [int]$TimeoutMs = 3000, $ExpectedIdentity = $null) {
    $result = @{ Ok = $false; Status = 0; Json = $null; Error = 'Claude Code 网关控制请求失败。'; NoToken = $false }
    if ($Path -notin @('status', 'reload', 'shutdown') -or $Method -notin @('GET', 'POST')) { return $result }
    $response = $null; $reader = $null
    try {
        $identity = Get-ClaudeGatewayIdentity
        if ($identity.State -ne 'Owned') { $result.Error = 'Claude Code 网关未运行或身份无法核验。'; return $result }
        if ($ExpectedIdentity -and ($identity.Pid -ne $ExpectedIdentity.Pid -or
            $identity.StartTicks -ne $ExpectedIdentity.StartTicks -or $identity.Port -ne $ExpectedIdentity.Port)) {
            $result.Error = '进程身份已变化。'; return $result
        }
        $token = Get-ClaudeGatewayControlToken $identity
        if (-not $token) { $result.NoToken = $true; $result.Error = 'Claude Code 网关缺少控制令牌，请重启网关。'; return $result }
        $request = [System.Net.HttpWebRequest]::Create('http://127.0.0.1:' + [int]$identity.Port + '/control/' + $Path)
        $request.Proxy = $null; $request.Method = $Method
        $request.Timeout = $TimeoutMs; $request.ReadWriteTimeout = $TimeoutMs
        $request.Headers['Authorization'] = 'Bearer ' + $token
        if ($Method -eq 'POST') { $request.ContentLength = 0 }
        try { $response = $request.GetResponse() }
        catch [Net.WebException] {
            $response = $_.Exception.Response
            if (-not $response) { return $result }
        }
        $result.Status = [int]$response.StatusCode
        $reader = New-Object IO.StreamReader($response.GetResponseStream(), [Text.Encoding]::UTF8)
        $body = $reader.ReadToEnd()
        try { $result.Json = $body | ConvertFrom-Json } catch { }
        $result.Ok = ($result.Status -ge 200 -and $result.Status -lt 300 -and [bool]$result.Json.ok)
        if ($result.Ok) { $result.Error = '' }
    } catch { }
    finally { if ($reader) { $reader.Dispose() }; if ($response) { $response.Dispose() } }
    return $result
}

function Invoke-ClaudeGatewayReload([int]$TimeoutMs = 5000) {
    $result = Invoke-ClaudeGatewayControl 'reload' 'POST' $TimeoutMs
    if ($result.Status -eq 409) {
        return @{ Ok = $false; NeedsRestart = $true; Error = '配置端口已变更，请重启 Claude Code 网关生效。' }
    }
    if (-not $result.Ok) { return @{ Ok = $false; NeedsRestart = $false; Error = [string]$result.Error } }
    $doc = $result.Json
    return @{ Ok = $true; NeedsRestart = $false; Error = ''; Generation = [int]$doc.generation;
        Status = [string]$doc.status; Models = [int]$doc.models; Available = [int]$doc.available;
        Unavailable = [int]$doc.unavailable;
        Summary = (Format-ClaudeGatewaySummary ([string]$doc.status) ([int]$doc.available) ([int]$doc.models)) }
}

function Remove-ClaudeGatewayRuntimeIfOwned($identity) {
    $runtime = Join-Path $env:LOCALAPPDATA 'LiteGateway\claude-runtime.json'
    if (-not (Test-Path -LiteralPath $runtime)) { return }
    $doc = [IO.File]::ReadAllText($runtime, [Text.Encoding]::UTF8) | ConvertFrom-Json
    if ([int]$doc.pid -eq [int]$identity.Pid -and [string]$doc.startTicks -ceq [string]$identity.StartTicks -and
        [int]$doc.port -eq [int]$identity.Port) { Remove-Item -LiteralPath $runtime -Force }
}

function Start-ClaudeGateway {
    $identity = Get-ClaudeGatewayIdentity
    if ($identity.State -eq 'Owned') {
        if ((Get-ClaudeGatewayReadiness 1500).Reachable) { return @{ Ok = $true; Error = ''; Started = $false } }
        return @{ Ok = $false; Error = 'Claude Code 网关进程已存在但尚未就绪。' }
    }
    if ($identity.State -ne 'Stopped') { return @{ Ok = $false; Error = '端口被未知进程占用或身份无法核验。' } }
    if (-not (Test-Path -LiteralPath $lgClaudeConfigPath)) { return @{ Ok = $false; Error = 'Claude Code 配置尚未导入。' } }
    $runtime = Join-Path $env:LOCALAPPDATA 'LiteGateway\claude-runtime.json'
    $exe = Join-Path $lgGatewayDir 'lite-gateway.exe'
    try {
        $args = @('claude', '--config', ('"' + $lgClaudeConfigPath + '"'), '--runtime-file', ('"' + $runtime + '"'))
        $p = Start-Process -FilePath $exe -ArgumentList $args -WorkingDirectory $lgInstallRoot -WindowStyle Hidden -PassThru
        $watch = [Diagnostics.Stopwatch]::StartNew()
        while ($watch.Elapsed.TotalSeconds -lt 20) {
            if ($p.HasExited) { return @{ Ok = $false; Error = 'Claude Code 网关启动失败，请检查日志。' } }
            $owned = Get-ClaudeGatewayIdentity
            if ($owned.State -eq 'Owned' -and (Get-ClaudeGatewayReadiness 1000).Reachable) {
                # A concurrent start must never be mistaken for this launch.
                $isOurLaunch = $false
                try { $isOurLaunch = ([int]$owned.Pid -eq [int]$p.Id -and [string]$owned.StartTicks -ceq [string]$p.StartTime.ToUniversalTime().Ticks) } catch { }
                return @{ Ok = $true; Error = ''; Started = $isOurLaunch; StartedIdentity = $owned }
            }
            Start-Sleep -Milliseconds 300
        }
        return @{ Ok = $false; Error = 'Claude Code 网关就绪超时，请检查日志。' }
    } catch { return @{ Ok = $false; Error = 'Claude Code 网关启动失败，请检查日志。' } }
}

function Stop-ClaudeGateway($ExpectedIdentity = $null) {
    $identity = Get-ClaudeGatewayIdentity
    if ($identity.State -eq 'Stopped') { return @{ Ok = $true; Stopped = $false; Error = '' } }
    if ($identity.State -ne 'Owned') { return @{ Ok = $false; Stopped = $false; Error = '未知监听进程，未停止。' } }
    if ($ExpectedIdentity -and ($identity.Pid -ne $ExpectedIdentity.Pid -or
        [string]$identity.StartTicks -cne [string]$ExpectedIdentity.StartTicks -or $identity.Port -ne $ExpectedIdentity.Port)) {
        return @{ Ok = $false; Stopped = $false; Error = '进程身份已变化，未停止。' }
    }
    try {
        $graceful = Invoke-ClaudeGatewayControl 'shutdown' 'POST' 2000 $identity
        if ($graceful.Ok) {
            $watch = [Diagnostics.Stopwatch]::StartNew()
            while ($watch.Elapsed.TotalSeconds -lt 4) {
                $identity.Process.Refresh()
                if ($identity.Process.HasExited -and (Test-ClaudeGatewayPortFree $identity.Port)) {
                    Remove-ClaudeGatewayRuntimeIfOwned $identity
                    return @{ Ok = $true; Stopped = $true; Error = '' }
                }
                Start-Sleep -Milliseconds 100
            }
        }
        $now = Get-ClaudeGatewayIdentity
        if ($now.State -eq 'Stopped' -and (Test-ClaudeGatewayPortFree $identity.Port)) {
            $identity.Process.Refresh()
            if ($identity.Process.HasExited) {
                Remove-ClaudeGatewayRuntimeIfOwned $identity
                return @{ Ok = $true; Stopped = $true; Error = '' }
            }
        }
        if ($now.State -ne 'Owned' -or $now.Pid -ne $identity.Pid -or $now.StartTicks -ne $identity.StartTicks -or $now.Port -ne $identity.Port) {
            return @{ Ok = $false; Stopped = $false; Error = '进程身份已变化，未停止。' }
        }
        $now.Process.Kill()
        $null = $now.Process.WaitForExit(10000)
        $watch = [Diagnostics.Stopwatch]::StartNew()
        while ($watch.Elapsed.TotalSeconds -lt 10 -and -not (Test-ClaudeGatewayPortFree $identity.Port)) { Start-Sleep -Milliseconds 100 }
        if (-not (Test-ClaudeGatewayPortFree $identity.Port)) { return @{ Ok = $false; Stopped = $false; Error = '端口仍被占用。' } }
        Remove-ClaudeGatewayRuntimeIfOwned $identity
        return @{ Ok = $true; Stopped = $true; Error = '' }
    } catch { return @{ Ok = $false; Stopped = $false; Error = '停止 Claude Code 网关失败。' } }
}

function Restart-ClaudeGateway {
    $stop = Stop-ClaudeGateway
    if (-not $stop.Ok) { return $stop }
    return Start-ClaudeGateway
}

function Get-ClaudeDesktopModeState {
    $mode = 'official'; $reason = ''; $canSwitch = $true
    try {
        $hasPolicyFixture = $script:test -and $script:testHooks -and $script:testHooks.ContainsKey('ClaudePolicyManaged')
        if ($hasPolicyFixture) {
            if ([bool]$script:testHooks.ClaudePolicyManaged) { $mode = 'policy'; $reason = '检测到系统策略托管的 Claude 推理配置，禁止覆盖。'; $canSwitch = $false }
        } else {
            foreach ($path in @('HKLM:\SOFTWARE\Policies\Claude', 'HKCU:\SOFTWARE\Policies\Claude')) {
                if (Test-Path -LiteralPath $path) {
                    $policy = Get-ItemProperty -LiteralPath $path -ErrorAction Stop
                    if (-not [string]::IsNullOrWhiteSpace([string]$policy.inferenceProvider) -or
                        -not [string]::IsNullOrWhiteSpace([string]$policy.inferenceGatewayBaseUrl)) {
                        $mode = 'policy'; $reason = '检测到系统策略托管的 Claude 推理配置，禁止覆盖。'; $canSwitch = $false; break
                    }
                }
            }
        }
        if ($canSwitch) {
            $library = if ($script:claudeConfigLibraryDir) { [string]$script:claudeConfigLibraryDir } else { Join-Path $env:LOCALAPPDATA 'Claude-3p\configLibrary' }
            $metaPath = Join-Path $library '_meta.json'
            if (Test-Path -LiteralPath $metaPath) {
                $meta = [IO.File]::ReadAllText($metaPath, [Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
                if (-not $meta -or $meta -is [array] -or $meta.entries -isnot [array]) { throw 'invalid metadata' }
                $id = $meta.appliedId
                if ($null -ne $id -and $id -isnot [string]) { throw 'invalid id' }
                if (-not [string]::IsNullOrEmpty([string]$id)) {
                    if ([string]$id -in @('.', '..') -or [string]$id -match '[\\/:*?"<>|]' -or [string]$id -match '[ .]$') { throw 'invalid id' }
                    $entry = [IO.File]::ReadAllText((Join-Path $library ([string]$id + '.json')), [Text.Encoding]::UTF8) | ConvertFrom-Json -ErrorAction Stop
                    if (-not $entry -or $entry -is [array] -or $entry -is [string] -or $entry -is [ValueType]) { throw 'invalid entry' }
                    $port = Get-ClaudeGatewayPort
                    $uri = $null
                    $local = [string]$entry.inferenceGatewayBaseUrl -match '^http://(127\.0\.0\.1|localhost):[0-9]+/?$' -and
                        [Uri]::TryCreate([string]$entry.inferenceGatewayBaseUrl, [UriKind]::Absolute, [ref]$uri) -and
                        [string]$entry.inferenceProvider -ceq 'gateway' -and $uri.Scheme -ceq 'http' -and
                        $uri.Host -in @('localhost','127.0.0.1') -and $uri.Port -eq $port -and
                        -not $uri.UserInfo -and $uri.AbsolutePath -eq '/' -and -not $uri.Query -and -not $uri.Fragment
                    if ($local) { $mode = 'api' }
                    else { $mode = 'unmanaged'; $canSwitch = $false; $reason = '检测到自定义第三方推理配置（非本机网关），为保护原有配置已暂停自动切换。' }
                }
            }
        }
    } catch {
        $mode = 'corrupt'; $canSwitch = $false
        $reason = 'Claude 桌面应用配置文件 _meta.json 损坏或无法读取，已暂停切换。'
    }
    $items = @(
        @{ ModeId = 'official'; Label = 'Claude账号登录'; Checked = ($mode -eq 'official'); Enabled = $canSwitch; Reason = $reason },
        @{ ModeId = 'api'; Label = 'API接入'; Checked = ($mode -eq 'api'); Enabled = $canSwitch; Reason = $reason }
    )
    return @{ Mode = $mode; CanSwitch = $canSwitch; Reason = $reason; ModeItems = $items }
}

function Get-ClaudeDesktopAppInfo {
    if ($script:test -and $script:testHooks -and $script:testHooks.ClaudeGetAppInfo) { return (& $script:testHooks.ClaudeGetAppInfo) }
    try {
        $package = Get-AppxPackage -Name 'Claude' -ErrorAction Stop | Select-Object -First 1
        if ($package -and $package.InstallLocation -and $package.PackageFamilyName) {
            $manifestPath = Join-Path $package.InstallLocation 'AppxManifest.xml'
            [xml]$manifest = [IO.File]::ReadAllText($manifestPath)
            $application = $manifest.SelectSingleNode("//*[local-name()='Applications']/*[local-name()='Application']")
            if ($application -and $application.Id -and $application.Executable) {
                $exe = [IO.Path]::GetFullPath((Join-Path $package.InstallLocation ([string]$application.Executable)))
                if (Test-Path -LiteralPath $exe -PathType Leaf) {
                    return @{ ExePath = $exe; Aumid = ([string]$package.PackageFamilyName + '!' + [string]$application.Id); IsMsix = $true }
                }
            }
        }
    } catch { }
    $fallback = Join-Path $env:LOCALAPPDATA 'AnthropicClaude\claude.exe'
    if (Test-Path -LiteralPath $fallback -PathType Leaf) { return @{ ExePath = [IO.Path]::GetFullPath($fallback); Aumid = ''; IsMsix = $false } }
    return $null
}

function Get-ClaudeDesktopProcesses($appInfo) {
    if ($script:test -and $script:testHooks -and $script:testHooks.ClaudeGetProcesses) { return @(& $script:testHooks.ClaudeGetProcesses $appInfo) }
    if (-not $appInfo -or -not $appInfo.ExePath) { return @() }
    $expected = [IO.Path]::GetFullPath([string]$appInfo.ExePath)
    return @(Get-Process -Name 'Claude' -ErrorAction SilentlyContinue | Where-Object {
        try { $_.Path -and [IO.Path]::GetFullPath([string]$_.Path) -ieq $expected } catch { $false }
    })
}

function Get-ClaudeDesktopProcessStartTicks($proc) {
    if ($script:test -and $script:testHooks -and $script:testHooks.ClaudeGetProcessStartTicks) {
        try { return [string](& $script:testHooks.ClaudeGetProcessStartTicks $proc) } catch { return '' }
    }
    try {
        if (Get-Command Get-LiteGatewayOsProcessInfo -ErrorAction SilentlyContinue) {
            $info = Get-LiteGatewayOsProcessInfo ([int]$proc.Id)
            if ($info.Exists -and $info.StartTicks -and [string]$info.StartTicks -ne '0') { return [string]$info.StartTicks }
        }
    } catch { }
    try { return [string]$proc.StartTime.ToUniversalTime().Ticks } catch { return '' }
}

function Get-ClaudeDesktopProcessSnapshot($appInfo) {
    try {
        $items = New-Object System.Collections.ArrayList
        foreach ($proc in @(Get-ClaudeDesktopProcesses $appInfo)) {
            $ticks = Get-ClaudeDesktopProcessStartTicks $proc
            if (-not $ticks -or $ticks -eq '0') { return @{ Ok = $false; Code = 'CLIENT_UNVERIFIED'; Items = @() } }
            [void]$items.Add(@{ Id = [int]$proc.Id; StartTicks = $ticks; ExePath = [IO.Path]::GetFullPath([string]$appInfo.ExePath) })
        }
        return @{ Ok = $true; Code = ''; Items = $items.ToArray() }
    } catch { return @{ Ok = $false; Code = 'CLIENT_UNVERIFIED'; Items = @() } }
}

function Test-ClaudeProcessInSnapshot($snapshotItems, [int]$processId, [string]$startTicks) {
    return (@($snapshotItems | Where-Object { [int]$_.Id -eq $processId -and [string]$_.StartTicks -ceq $startTicks }).Count -gt 0)
}

function Get-ClaudeDesktopSnapshotState($appInfo, $approvedItems) {
    try {
        $current = @(Get-ClaudeDesktopProcesses $appInfo)
        foreach ($proc in $current) {
            $ticks = Get-ClaudeDesktopProcessStartTicks $proc
            if (-not $ticks -or $ticks -eq '0') {
                return @{ Ok = $false; Code = 'CLIENT_UNVERIFIED'; Error = '无法核验 Claude 桌面应用进程身份，已取消模式切换。'; Processes = @() }
            }
            if (-not (Test-ClaudeProcessInSnapshot $approvedItems ([int]$proc.Id) $ticks)) {
                return @{ Ok = $false; Code = 'CLIENT_REPLACED'; Error = '检测到新启动的 Claude 桌面应用，已取消模式切换，请手动关闭后重试。'; Processes = @() }
            }
        }
        return @{ Ok = $true; Code = ''; Error = ''; Processes = $current }
    } catch {
        return @{ Ok = $false; Code = 'CLIENT_UNVERIFIED'; Error = '无法核验 Claude 桌面应用进程身份，已取消模式切换。'; Processes = @() }
    }
}

function Stop-ClaudeDesktopGracefully($appInfo, $ApprovedSnapshot = $null, [int]$TimeoutSeconds = 12) {
    if ($script:test -and $script:testHooks -and $script:testHooks.ClaudeStopDesktop) { return (& $script:testHooks.ClaudeStopDesktop $appInfo $ApprovedSnapshot $TimeoutSeconds) }
    if ($null -eq $ApprovedSnapshot) {
        $snapshot = Get-ClaudeDesktopProcessSnapshot $appInfo
        if (-not $snapshot.Ok) { return @{ Ok = $false; Code = 'CLIENT_UNVERIFIED'; Error = '无法核验 Claude 桌面应用进程身份，已取消模式切换。' } }
        $ApprovedSnapshot = @($snapshot.Items)
    }
    $approved = @($ApprovedSnapshot)
    if ($approved.Count -eq 0) { return @{ Ok = $true; Code = ''; Error = '' } }
    try {
        $expectedPath = [IO.Path]::GetFullPath([string]$appInfo.ExePath)
        foreach ($item in $approved) {
            if (-not $item.StartTicks -or [IO.Path]::GetFullPath([string]$item.ExePath) -ine $expectedPath) {
                return @{ Ok = $false; Code = 'CLIENT_UNVERIFIED'; Error = '无法核验 Claude 桌面应用进程身份，已取消模式切换。' }
            }
        }
        $initial = Get-ClaudeDesktopSnapshotState $appInfo $approved
        if (-not $initial.Ok) { return $initial }
        foreach ($proc in @($initial.Processes)) {
            # Recheck the entire set and the identity before sending a close.
            $current = Get-ClaudeDesktopSnapshotState $appInfo $approved
            if (-not $current.Ok) { return $current }
            $match = @($current.Processes | Where-Object { $_.Id -eq $proc.Id }) | Select-Object -First 1
            if ($match -and $match.MainWindowHandle -ne [IntPtr]::Zero) {
                try { [void]$match.CloseMainWindow() } catch { }
            }
        }
        $watch = [Diagnostics.Stopwatch]::StartNew()
        do {
            $current = Get-ClaudeDesktopSnapshotState $appInfo $approved
            if (-not $current.Ok) { return $current }
            if (@($current.Processes).Count -eq 0) { return @{ Ok = $true; Code = ''; Error = '' } }
            if ($watch.Elapsed.TotalSeconds -ge $TimeoutSeconds) { break }
            Start-Sleep -Milliseconds 200
        } while ($true)
        return @{ Ok = $false; Code = 'CLIENT_TIMEOUT'; Error = ('Claude 桌面应用未在 ' + $TimeoutSeconds + ' 秒内关闭，已取消模式切换。请先手动关闭 Claude 桌面应用后重试。') }
    } catch { return @{ Ok = $false; Code = 'CLIENT_UNVERIFIED'; Error = '无法核验 Claude 桌面应用进程身份，已取消模式切换。' } }
}

function Start-ClaudeDesktop($appInfo) {
    if ($script:test -and $script:testHooks -and $script:testHooks.ClaudeStartDesktop) { return (& $script:testHooks.ClaudeStartDesktop $appInfo) }
    try {
        if (-not $appInfo) { throw 'application unavailable' }
        if ($appInfo.IsMsix) { Start-Process -FilePath 'explorer.exe' -ArgumentList ('shell:AppsFolder\' + $appInfo.Aumid) | Out-Null }
        else { Start-Process -FilePath ([string]$appInfo.ExePath) | Out-Null }
        return @{ Ok = $true; Error = '' }
    } catch { return @{ Ok = $false; Error = 'Claude 桌面应用未能自动启动，请手动打开。' } }
}

function Undo-ClaudeGatewayAfterFailedSwitch([bool]$startedByThisSwitch, $startedIdentity) {
    if (-not $startedByThisSwitch) { return '' }
    try {
        $mode = Get-ClaudeDesktopModeState
        if ($mode.Mode -ne 'official' -or -not $mode.CanSwitch) {
            return '无法确认配置仍为 Claude账号登录，已保留网关，请刷新状态并核对。'
        }
        $current = Get-ClaudeGatewayIdentity
        if ($current.State -eq 'Stopped') { return '' }
        if ($current.State -ne 'Owned' -or $current.Pid -ne $startedIdentity.Pid -or
            [string]$current.StartTicks -cne [string]$startedIdentity.StartTicks -or $current.Port -ne $startedIdentity.Port) {
            return '网关进程身份已变化或无法核验，已保留现场，请刷新状态并核对。'
        }
        $stopped = Stop-ClaudeGateway $startedIdentity
        if (-not $stopped.Ok) { return '本次启动的本地网关未能自动停止，请在界面点击「停止网关」处理。' }
        return ''
    } catch { return '本次启动的本地网关未能自动停止，请在界面点击「停止网关」处理。' }
}

function Invoke-ClaudeModeSwitch([string]$TargetMode) {
    if ($TargetMode -notin @('official', 'api')) { return @{ Ok = $false; Error = '无效的 Claude Code 运行模式。' } }
    $state = Get-ClaudeDesktopModeState
    if (-not $state.CanSwitch) { return @{ Ok = $false; Error = [string]$state.Reason } }
    $label = if ($TargetMode -eq 'official') { 'Claude账号登录' } else { 'API接入' }
    if ($state.Mode -eq $TargetMode) {
        if ($TargetMode -eq 'api' -and (Get-ClaudeGatewayIdentity).State -ne 'Owned') {
            $started = Start-ClaudeGateway
            if (-not $started.Ok) { return $started }
            return @{ Ok = $true; Error = ''; Message = '当前已是 API接入，网关已启动。' }
        }
        return @{ Ok = $true; Error = ''; Message = ('当前已是 ' + $label + '。') }
    }
    $appInfo = Get-ClaudeDesktopAppInfo
    $startedByThisSwitch = $false; $startedIdentity = $null; $unverifiedLaunch = $false
    if ($TargetMode -eq 'api') {
        $preflight = Invoke-ClaudeBridge '{"protocol":1,"action":"list","args":{}}' $false
        try {
            $data = $preflight.RawJson | ConvertFrom-Json
            $ready = $preflight.Ok -and $preflight.BridgeOk -and $data.data.initialized -and $data.data.master_valid -and @($data.data.models | Where-Object { $_.has_key }).Count -gt 0
        } catch { $ready = $false }
        if (-not $ready) { return @{ Ok = $false; Error = '请先完成 Claude Code 初始化主口令并至少配置一个可用模型后，再切换为 API接入。' } }
        $previousIdentity = Get-ClaudeGatewayIdentity
        $started = Start-ClaudeGateway
        if (-not $started.Ok) { return $started }
        $startedIdentity = Get-ClaudeGatewayIdentity
        if ($previousIdentity.State -ne 'Owned') {
            $launchIdentity = $started.StartedIdentity
            $startedByThisSwitch = [bool]($startedIdentity.State -eq 'Owned' -and $started.Started -and $launchIdentity -and
                $startedIdentity.Pid -eq $launchIdentity.Pid -and
                [string]$startedIdentity.StartTicks -ceq [string]$launchIdentity.StartTicks -and
                $startedIdentity.Port -eq $launchIdentity.Port)
            $unverifiedLaunch = -not $startedByThisSwitch
        }
        if ($previousIdentity.State -eq 'Owned') {
            $reloaded = Invoke-ClaudeGatewayReload
            if (-not $reloaded.Ok) { return @{ Ok = $false; Error = ('网关配置未能更新：' + [string]$reloaded.Error) } }
        }
    }
    $snapshot = Get-ClaudeDesktopProcessSnapshot $appInfo
    $failure = ''; $failureCode = ''
    if (-not $snapshot.Ok) {
        $failure = '无法核验 Claude 桌面应用进程身份，已取消模式切换。'; $failureCode = 'CLIENT_UNVERIFIED'
    }
    $wasRunning = @($snapshot.Items).Count -gt 0
    if (-not $failure -and $wasRunning) {
        $stopped = Stop-ClaudeDesktopGracefully $appInfo $snapshot.Items
        if (-not $stopped.Ok) { $failure = [string]$stopped.Error; $failureCode = [string]$stopped.Code }
    }
    if ($failure) {
        $warning = Undo-ClaudeGatewayAfterFailedSwitch $startedByThisSwitch $startedIdentity
        if ($unverifiedLaunch) { $warning = '网关启动来源或身份无法确认，已保留现场，请刷新状态并核对。' }
        return @{ Ok = $false; Code = $failureCode; Error = (($failure + ' ' + $warning).Trim()) }
    }
    $switched = $false
    try {
        $args = @{ target_mode = $TargetMode }
        if ($script:claudeConfigLibraryDir) { $args.library_dir = [string]$script:claudeConfigLibraryDir }
        $request = @{ protocol = 1; action = 'switch_mode'; args = $args } | ConvertTo-Json -Compress
        $bridge = Invoke-ClaudeBridge $request $true
        if (-not $bridge.Ok) { $failure = [string]$bridge.Error }
        elseif (-not $bridge.BridgeOk) {
            try { $failure = [string](($bridge.RawJson | ConvertFrom-Json).error.message) } catch { $failure = '' }
            if (-not $failure) { $failure = 'Claude 桌面应用模式切换失败。' }
        } else { $switched = $true }
        if ($switched -and $TargetMode -eq 'official') {
            $gatewayStop = Stop-ClaudeGateway
            if (-not $gatewayStop.Ok) { $failure = '已切换为 Claude账号登录，但本地网关未能停止，请在界面点击「停止网关」重试。' }
        }
    } catch { $failure = 'Claude 桌面应用模式切换失败。' }
    finally {
        if ($wasRunning) {
            $restart = Start-ClaudeDesktop $appInfo
            if (-not $restart.Ok) {
                if ($switched -and -not $failure) { $failure = '模式已切换成功，但 Claude 桌面应用未能自动启动，请手动打开。' }
                else { $failure = (($failure + ' ' + [string]$restart.Error).Trim()) }
            }
        }
    }
    if (-not $switched -and $TargetMode -eq 'api') {
        $warning = Undo-ClaudeGatewayAfterFailedSwitch $startedByThisSwitch $startedIdentity
        if ($unverifiedLaunch) { $warning = '网关启动来源或身份无法确认，已保留现场，请刷新状态并核对。' }
        $failure = (($failure + ' ' + $warning).Trim())
    }
    if ($failure) { return @{ Ok = $false; Error = $failure } }
    return @{ Ok = $true; Error = ''; Message = ('已切换为 ' + $label + '。') }
}

function Add-ClaudeModeToStatus($status, $modeState) {
    $status.Mode = [string]$modeState.Mode; $status.ModeReason = [string]$modeState.Reason; $status.ModeItems = @($modeState.ModeItems)
    if ($modeState.Mode -eq 'official') {
        if ($status.Running) { $status.Summary = '账号登录，网关仍在运行'; $status.CanControl = $true }
        else { $status.Summary = 'Claude账号登录'; $status.Running = $false; $status.CanControl = $false }
    }
    elseif (-not $modeState.CanSwitch) {
        $status.Summary = switch ($modeState.Mode) { 'policy' { '策略托管' } 'unmanaged' { '外部推理配置' } default { '配置异常' } }
        $status.CanControl = $false
    }
    return $status
}

function Get-UnifiedMenuSnapshot {
    $snapshot = Get-MenuSnapshot
    $status = $script:claudeStatus
    if (-not $status) { $status = @{ Status = 'unknown'; Summary = '检查中'; Running = $false; CanControl = $false } }
    $snapshot.ClaudeStatus = [string]$status.Status
    $snapshot.ClaudeSummary = [string]$status.Summary
    $snapshot.ClaudeRunning = [bool]$status.Running
    $snapshot.ClaudeCanControl = [bool]$status.CanControl
    $modeState = Get-ClaudeDesktopModeState
    $snapshot.ClaudeMode = [string]$modeState.Mode
    $snapshot.ClaudeModeReason = [string]$modeState.Reason
    $snapshot.ClaudeModes = @($modeState.ModeItems)
    if ($modeState.Mode -eq 'official') {
        if ($snapshot.ClaudeRunning) { $snapshot.ClaudeSummary = '账号登录，网关仍在运行'; $snapshot.ClaudeCanControl = $true }
        else { $snapshot.ClaudeSummary = 'Claude账号登录'; $snapshot.ClaudeCanControl = $false }
    }
    elseif (-not $modeState.CanSwitch) { $snapshot.ClaudeCanControl = $false }
    return $snapshot
}

function Invoke-ClaudeBridge([string]$RequestJson, [bool]$IsMutation = $false) {
    $exe = Join-Path $lgGatewayDir 'lite-gateway.exe'
    if (-not (Test-Path -LiteralPath $exe -PathType Leaf) -or -not $lgClaudeConfigPath) {
        return @{ Ok = $false; RawJson = ''; BridgeOk = $false; Error = '界面适配层或配置文件不可用。' }
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.WorkingDirectory = $lgGatewayDir
    $psi.Arguments = ('claude-bridge --config "' + $lgClaudeConfigPath + '"')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    $psi.EnvironmentVariables['PYTHONIOENCODING'] = 'utf-8'
    $psi.EnvironmentVariables['PYTHONUTF8'] = '1'
    $proc = $null
    try {
        $proc = [System.Diagnostics.Process]::Start($psi)
        if (-not $proc) {
            return @{ Ok = $false; RawJson = ''; BridgeOk = $false; Error = '无法启动界面适配层。' }
        }
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        $bytes = $utf8NoBom.GetBytes($RequestJson + "`n")
        $stdin = $proc.StandardInput.BaseStream
        $stdin.Write($bytes, 0, $bytes.Length)
        $stdin.Flush()
        $stdin.Close()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        if ($IsMutation) {
            $proc.WaitForExit()
        } elseif (-not $proc.WaitForExit(60000)) {
            try { if (-not $proc.HasExited) { $proc.Kill() } } catch { }
            try { $null = $proc.WaitForExit(5000) } catch { }
            try { $null = $outTask.Result } catch { }
            try { $null = $errTask.Result } catch { }
            return @{ Ok = $false; RawJson = ''; BridgeOk = $false; Error = '操作超时，请重试。' }
        }
        $raw = [string]$outTask.GetAwaiter().GetResult()
        $null = $errTask.GetAwaiter().GetResult()
        if ($proc.ExitCode -ne 0 -or $raw.Length -gt 1048576) {
            return @{ Ok = $false; RawJson = ''; BridgeOk = $false; Error = '界面适配层未完成操作。' }
        }
        $bridgeOk = $false
        try {
            $parsed = $raw | ConvertFrom-Json
            if ($parsed -and $parsed.protocol -eq 1 -and [bool]$parsed.ok) { $bridgeOk = $true }
        } catch {
            return @{ Ok = $false; RawJson = ''; BridgeOk = $false; Error = '界面适配层响应无效。' }
        }
        return @{ Ok = $true; RawJson = $raw.Trim(); BridgeOk = $bridgeOk; Error = '' }
    } catch {
        return @{ Ok = $false; RawJson = ''; BridgeOk = $false; Error = '界面适配层调用失败。' }
    } finally {
        if ($proc) { try { $proc.Dispose() } catch { } }
    }
}

function Send-ClaudeManageResult([int]$requestId, $result) {
    if ($requestId -le 0) { return }
    if (-not $result) {
        $result = @{ Ok = $false; Error = 'Claude Code 网关操作失败。'; Status = 'unknown'; Summary = '状态不可用'; Running = $false; CanControl = $false }
    }
    $null = Send-NativeUi @{ type = 'claudeManageResult'; requestId = $requestId;
        ok = [bool]$result.Ok; message = $(if ($result.Ok) { [string]$result.Message } else { [string]$result.Error }); claudeStatus = [string]$result.Status;
        claudeSummary = [string]$result.Summary; claudePort = [int]$result.Port; claudeRunning = [bool]$result.Running; claudeCanControl = [bool]$result.CanControl;
        claudeMode = [string]$result.Mode; claudeModeReason = [string]$result.ModeReason; claudeModes = @($result.ModeItems) }
}

function Send-ClaudeModeResult([int]$requestId, $result) {
    if ($requestId -le 0) { return }
    $null = Send-NativeUi @{ type = 'claudeModeResult'; requestId = $requestId; ok = [bool]$result.Ok;
        message = $(if ($result.Ok) { [string]$result.Message } else { [string]$result.Error });
        claudeStatus = [string]$result.Status; claudeSummary = [string]$result.Summary; claudePort = [int]$result.Port;
        claudeRunning = [bool]$result.Running; claudeCanControl = [bool]$result.CanControl;
        claudeMode = [string]$result.Mode; claudeModeReason = [string]$result.ModeReason; claudeModes = @($result.ModeItems) }
}

function Send-ClaudeStatusPush($result) {
    $null = Send-NativeUi @{ type = 'claudeStatusPush'; ok = $true; claudeStatus = [string]$result.Status;
        claudeSummary = [string]$result.Summary; claudePort = [int]$result.Port; claudeRunning = [bool]$result.Running;
        claudeCanControl = [bool]$result.CanControl; claudeMode = [string]$result.Mode;
        claudeModeReason = [string]$result.ModeReason; claudeModes = @($result.ModeItems) }
}

function Send-ClaudeSettingsResult([int]$requestId, $result) {
    if ($requestId -le 0) { return }
    if (-not $result) {
        $result = @{ Ok = $false; Error = 'Claude Code 配置操作失败。'; Payload = ''; Reloaded = $false; NeedsRestart = $false; ReloadMessage = ''; Status = ''; Summary = ''; Port = 0; Running = $false; CanControl = $false }
    }
    $null = Send-NativeUi @{
        type             = 'claudeSettingsResult'
        requestId        = $requestId
        ok               = [bool]$result.Ok
        message          = [string]$result.Error
        payload          = [string]$result.Payload
        reloaded         = [bool]$result.Reloaded
        needsRestart     = [bool]$result.NeedsRestart
        reloadMessage    = [string]$result.ReloadMessage
        claudeStatus     = [string]$result.Status
        claudeSummary    = [string]$result.Summary
        claudePort       = [int]$result.Port
        claudeRunning    = [bool]$result.Running
        claudeCanControl = [bool]$result.CanControl
        claudeMode       = [string]$result.Mode
        claudeModeReason = [string]$result.ModeReason
        claudeModes      = @($result.ModeItems)
    }
}

function Initialize-ClaudeControlState {
    if ($null -eq $script:claudeStatusWaiters) { $script:claudeStatusWaiters = New-Object System.Collections.ArrayList }
    if ($null -eq $script:claudeStatusAt) { $script:claudeStatusAt = [DateTime]::MinValue }
    if ($null -eq $script:claudeQueuedSettings) { $script:claudeQueuedSettings = New-Object System.Collections.ArrayList }
}

function Test-ClaudeStatusFresh {
    if (-not $script:claudeStatus) { return $false }
    if ([string]::IsNullOrEmpty([string]$script:claudeStatus.Summary)) { return $false }
    if ($null -eq $script:claudeStatusAt) { return $false }
    $age = (Get-Date) - [DateTime]$script:claudeStatusAt
    return ($age.TotalSeconds -ge 0 -and $age.TotalSeconds -le 4)
}

function Handle-ClaudeManageRequest($msg) {
    Initialize-ClaudeControlState
    $action = [string]$msg.action
    $requestId = 0
    [void][int]::TryParse([string]$msg.requestId, [ref]$requestId)
    $busy = @{ Ok = $false; Error = 'Claude Code 网关操作进行中，请稍候。'; Status = 'unknown'; Summary = ''; Running = $false; CanControl = $false }
    if ($action -eq 'status') {
        # Merge concurrent status requests and reuse a fresh cache instead of
        # reporting a false busy error while a poll or control operation runs.
        if (-not $script:claudeJob -and (Test-ClaudeStatusFresh)) {
            Send-ClaudeManageResult $requestId $script:claudeStatus
            return
        }
        if ($script:claudeJob) {
            if ($requestId -gt 0 -and -not $script:claudeStatusWaiters.Contains($requestId)) {
                [void]$script:claudeStatusWaiters.Add($requestId)
            }
            return
        }
        if (-not (Start-ClaudeControl 'status' $requestId $true)) {
            Send-ClaudeManageResult $requestId $busy
        }
        return
    }
    if ($action -in @('start', 'restart', 'reload', 'stop')) {
        $modeState = Get-ClaudeDesktopModeState
        if (-not $modeState.CanSwitch -or ($modeState.Mode -eq 'official' -and $action -ne 'stop') -or
            ($action -eq 'stop' -and $modeState.Mode -notin @('official', 'api'))) {
            $reason = if ($modeState.Mode -eq 'official') { '当前为 Claude账号登录，无需本地网关。' } else { [string]$modeState.Reason }
            $result = Add-ClaudeModeToStatus @{ Ok = $false; Error = $reason; Status = 'unknown'; Summary = ''; Running = $false; CanControl = $false } $modeState
            Send-ClaudeManageResult $requestId $result
            return
        }
        if ($script:claudeJob) {
            if ([string]$script:claudeJob.Action -eq 'status') {
                # A read-only status poll must not reject a real user action;
                # run it as soon as the poll completes.
                $previous = $script:claudeQueuedControl
                if ($previous) {
                    if ($previous.Action -eq 'switchMode') { Send-ClaudeModeResult ([int]$previous.RequestId) $busy }
                    else { Send-ClaudeManageResult ([int]$previous.RequestId) $busy }
                }
                $script:claudeQueuedControl = @{ Action = $action; RequestId = $requestId }
                return
            }
            Send-ClaudeManageResult $requestId $busy
            return
        }
        if (-not (Start-ClaudeControl $action $requestId $true)) {
            Send-ClaudeManageResult $requestId $busy
        }
        return
    }
    Send-ClaudeManageResult $requestId @{ Ok = $false; Error = '不支持的 Claude Code 网关操作。'; Status = 'unknown'; Summary = ''; Running = $false; CanControl = $false }
}

function Handle-ClaudeModeSwitchRequest($msg) {
    Initialize-ClaudeControlState
    $requestId = 0; [void][int]::TryParse([string]$msg.requestId, [ref]$requestId)
    $target = [string]$msg.modeId
    if ($target -notin @('official', 'api')) {
        Send-ClaudeModeResult $requestId @{ Ok = $false; Error = '无效的 Claude Code 运行模式。' }; return
    }
    $state = Get-ClaudeDesktopModeState
    if (-not $state.CanSwitch) {
        $result = Add-ClaudeModeToStatus @{ Ok = $false; Error = [string]$state.Reason; Status = 'unknown'; Summary = ''; Running = $false; CanControl = $false } $state
        Send-ClaudeModeResult $requestId $result
        if ($requestId -le 0) { Show-TrayBalloon 4000 $script:appName ([string]$result.Error) ([Windows.Forms.ToolTipIcon]::None) $true }
        return
    }
    if ($script:claudeJob -and [string]$script:claudeJob.Action -eq 'status' -and -not $script:claudeQueuedControl) {
        $script:claudeQueuedControl = @{ Action = 'switchMode'; RequestId = $requestId; TargetMode = $target }; return
    }
    if ($script:claudeJob -or $script:exitPending -or -not (Start-ClaudeControl 'switchMode' $requestId $true $target)) {
        $busyReason = 'Claude Code 网关或配置操作进行中，请稍候。'
        Send-ClaudeModeResult $requestId @{ Ok = $false; Error = $busyReason }
        if ($requestId -le 0) { Show-TrayBalloon 4000 $script:appName $busyReason ([Windows.Forms.ToolTipIcon]::None) $true }
    }
}

function Handle-ClaudeSettingsRequest($msg) {
    Initialize-ClaudeControlState
    $action = [string]$msg.action
    $payload = [string]$msg.payload
    $requestId = 0
    [void][int]::TryParse([string]$msg.requestId, [ref]$requestId)
    if ($script:maintenanceRestoreBusy) { Send-ClaudeSettingsResult $requestId @{ Ok = $false; Error = '恢复操作进行中，请稍候。' }; return }
    $allowed = @('list', 'save_model', 'delete_model', 'move_model', 'confirm', 'set_master', 'init_store', 'test_provider', 'get_desktop_sync')
    if ($action -notin $allowed) {
        Send-ClaudeSettingsResult $requestId @{ Ok = $false; Error = '不支持的 Claude Code 配置操作。' }
        return
    }
    if ([string]::IsNullOrEmpty($payload) -or $payload.Length -gt 1048576) {
        Send-ClaudeSettingsResult $requestId @{ Ok = $false; Error = '配置请求内容无效或过大。' }
        return
    }
    if ($script:exitPending) {
        Send-ClaudeSettingsResult $requestId @{ Ok = $false; Error = '程序正在退出，已忽略配置请求。' }
        return
    }
    if ($script:claudeJob) {
        $jobAction = [string]$script:claudeJob.Action
        if ($jobAction -eq 'status' -or ($jobAction -eq 'start' -and $action -eq 'list')) {
            [void]$script:claudeQueuedSettings.Add(@{ Action = $action; Payload = $payload; RequestId = $requestId })
            return
        }
        Send-ClaudeSettingsResult $requestId @{ Ok = $false; Error = 'Claude Code 网关或配置操作进行中，请稍候。' }
        return
    }
    if (-not (Start-ClaudeSettings $action $payload $requestId)) {
        Send-ClaudeSettingsResult $requestId @{ Ok = $false; Error = '无法启动 Claude Code 配置操作。' }
    }
}

function Invoke-ClaudeDesktopSync([string]$ExpectedEntryId = '', [string]$ExpectedFingerprint = '') {
    $args = @{}
    if ($script:claudeConfigLibraryDir) { $args.library_dir = [string]$script:claudeConfigLibraryDir }
    $request = @{ protocol = 1; action = 'get_desktop_sync'; args = $args } | ConvertTo-Json -Compress
    $probe = Invoke-ClaudeBridge $request $false
    if (-not $probe.Ok -or -not $probe.BridgeOk) { return @{ Ok = $false; Error = '无法检查桌面配置同步状态。'; Payload = [string]$probe.RawJson } }
    $state = ($probe.RawJson | ConvertFrom-Json).data
    $targetEntryId = if ($ExpectedEntryId) { $ExpectedEntryId } else { [string]$state.entry_id }
    if (($ExpectedEntryId -and [string]$state.entry_id -cne $ExpectedEntryId) -or
        ($ExpectedFingerprint -and [string]$state.preview_fingerprint -cne $ExpectedFingerprint)) {
        return @{ Ok = $false; Error = '配置或目标桌面条目在确认后已变化，请刷新预览后重新同步。'; Payload = [string]$probe.RawJson }
    }
    if ($state.status -eq 'in_sync') { return @{ Ok = $true; Message = 'Claude 桌面应用配置已是最新，无需同步。'; Payload = [string]$probe.RawJson } }
    if (-not $state.can_sync -or $state.status -ne 'out_of_sync') { return @{ Ok = $false; Error = [string]$state.reason; Payload = [string]$probe.RawJson } }
    $app = Get-ClaudeDesktopAppInfo
    $snapshot = Get-ClaudeDesktopProcessSnapshot $app
    if (-not $snapshot.Ok) { return @{ Ok = $false; Error = '无法核验 Claude 桌面应用进程身份，已取消同步。' } }
    $running = @($snapshot.Items).Count -gt 0
    if ($running) {
        $stop = Stop-ClaudeDesktopGracefully $app $snapshot.Items
        if (-not $stop.Ok) { return @{ Ok = $false; Error = [string]$stop.Error } }
    }
    $failure = ''; $bridge = $null; $restartFailed = $false
    try {
        $syncArgs = @{} + $args
        if ($ExpectedEntryId) { $syncArgs.expected_entry_id = $ExpectedEntryId }
        if ($ExpectedFingerprint) { $syncArgs.expected_fingerprint = $ExpectedFingerprint }
        $request = @{ protocol = 1; action = 'sync_desktop_entry'; args = $syncArgs } | ConvertTo-Json -Compress
        $bridge = Invoke-ClaudeBridge $request $true
        if (-not $bridge.Ok -or -not $bridge.BridgeOk) {
            try { $failure = [string](($bridge.RawJson | ConvertFrom-Json).error.message) } catch { }
            if (-not $failure) { $failure = '同步 Claude 桌面应用配置失败。' }
        }
    } catch { $failure = '同步 Claude 桌面应用配置失败。' }
    finally {
        if ($running) {
            $restart = Start-ClaudeDesktop $app
            if (-not $restart.Ok) { $restartFailed = $true }
        }
    }
    $latest = Invoke-ClaudeBridge (@{ protocol = 1; action = 'get_desktop_sync'; args = $args } | ConvertTo-Json -Compress) $false
    if ($failure) { return @{ Ok = $false; Error = $failure; Payload = [string]$latest.RawJson } }
    if ($restartFailed) { return @{ Ok = $false; Error = '配置已写入，但 Claude 桌面应用未能自动启动，请手动打开。'; Payload = [string]$latest.RawJson } }
    $latestState = ''
    $latestEntryId = ''
    try {
        if ($latest.Ok -and $latest.BridgeOk) {
            $latestData = ($latest.RawJson | ConvertFrom-Json).data
            $latestState = [string]$latestData.status
            $latestEntryId = [string]$latestData.entry_id
        }
    } catch { }
    if ($latestState -eq 'in_sync' -and (-not $targetEntryId -or $latestEntryId -ceq $targetEntryId)) {
        return @{ Ok = $true; Message = 'Claude 桌面应用配置已确认同步。'; Payload = [string]$latest.RawJson }
    }
    if ($latestState -eq 'in_sync') {
        return @{ Ok = $false; Error = '原目标条目已写入，但检测到当前启用条目已变更，请刷新核对。'; Payload = [string]$latest.RawJson }
    }
    if ($latestState -eq 'out_of_sync') { return @{ Ok = $false; Error = '配置已写入，但复查仍有差异，请刷新核对。'; Payload = [string]$latest.RawJson } }
    return @{ Ok = $false; Error = '配置已写入，但无法确认最终同步状态，请刷新核对。'; Payload = [string]$latest.RawJson }
}

function Handle-ClaudeDesktopSyncRequest($msg) {
    $requestId = 0; [void][int]::TryParse([string]$msg.requestId, [ref]$requestId)
    if ($script:claudeJob -or $script:exitPending -or $script:maintenanceRestoreBusy) {
        $null = Send-NativeUi @{ type = 'claudeSyncDesktopResult'; requestId = $requestId; ok = $false; message = 'Claude Code 操作进行中，请稍候。' }; return
    }
    if (-not [string]$msg.entryId -or [string]$msg.previewFingerprint -notmatch '^[0-9a-f]{64}$') {
        $null = Send-NativeUi @{ type = 'claudeSyncDesktopResult'; requestId = $requestId; ok = $false; message = '请刷新预览后重新同步。' }; return
    }
    $worker = @'
param($box, $entryId, $fingerprint)
try { Initialize-WorkerTestHooks; $box.Result = Invoke-ClaudeDesktopSync $entryId $fingerprint } catch { $box.Error = '同步失败，请检查配置。' } finally { $box.Done = $true }
'@
    try {
        $job = New-WorkerJob $worker @([string]$msg.entryId, [string]$msg.previewFingerprint)
        $job.Action = 'syncDesktop'; $job.RequestId = $requestId; $job.Reply = $true
        $script:claudeJob = $job
    } catch { $null = Send-NativeUi @{ type = 'claudeSyncDesktopResult'; requestId = $requestId; ok = $false; message = '无法启动同步操作。' } }
}

function Start-ClaudeSettings([string]$action, [string]$payload, [int]$requestId) {
    if ($script:claudeJob -or $script:exitPending -or $script:maintenanceRestoreBusy) { return $false }
    $isMutation = $action -in @('save_model', 'delete_model', 'move_model', 'confirm', 'set_master', 'init_store')
    $shouldReload = $action -in @('save_model', 'delete_model', 'move_model', 'confirm', 'set_master')
    $worker = @'
param($box, $action, $payload, $isMutation, $shouldReload)
$ErrorActionPreference = 'Stop'
try {
    $bridge = Invoke-ClaudeBridge $payload ([bool]$isMutation)
    $modeState = Get-ClaudeDesktopModeState
    $reloaded = $false
    $needsRestart = $false
    $reloadMessage = ''
    if ([bool]$shouldReload -and $modeState.Mode -eq 'api' -and [bool]$bridge.Ok -and [bool]$bridge.BridgeOk) {
        $ident = Get-ClaudeGatewayIdentity
        if ($ident.State -eq 'Owned') {
            $rel = Invoke-ClaudeGatewayReload
            if ([bool]$rel.Ok) {
                $reloaded = $true
            } else {
                $needsRestart = $true
                $reloadMessage = [string]$rel.Error
            }
        }
    }
    $status = ''; $summary = ''; $port = 0; $running = $false; $canControl = $false
    if ([bool]$shouldReload -or $action -eq 'init_store') {
        $identity = Get-ClaudeGatewayIdentity
        $health = if ($identity.State -eq 'Owned') { Get-ClaudeGatewayReadiness 1500 } else { $null }
        $summary = if ($identity.State -eq 'UnknownOrOccupied') { '身份未核验或端口被占用' }
                   elseif ($health -and $health.Reachable) { [string]$health.Summary }
                   elseif ($identity.State -eq 'Owned') { '网关启动中或不可用' }
                   else { '网关已停止' }
        $status = if ($health -and $health.Reachable) { [string]$health.Status } else { [string]$identity.State }
        $port = [int]$identity.Port
        $running = [bool]($identity.State -eq 'Owned')
        $canControl = [bool]($identity.State -in @('Owned', 'Stopped'))
    }
    $box.Result = Add-ClaudeModeToStatus @{
        Ok            = [bool]$bridge.Ok
        Error         = [string]$bridge.Error
        Payload       = [string]$bridge.RawJson
        Reloaded      = $reloaded
        NeedsRestart  = $needsRestart
        ReloadMessage = $reloadMessage
        Status        = $status
        Summary       = $summary
        Port          = $port
        Running       = $running
        CanControl    = $canControl
    } $modeState
} catch {
    $box.Error = [string]$_.Exception.Message
} finally {
    $box.Done = $true
}
'@
    try {
        $job = New-WorkerJob $worker @($action, $payload, $isMutation, $shouldReload)
        $job.Action = 'settings'
        $job.SettingsAction = $action
        $job.IsMutation = $isMutation
        $job.RequestId = $requestId
        $job.Reply = $true
        $script:claudeJob = $job
        return $true
    } catch {
        Write-TrayLog ('[claude] 无法启动配置操作：' + $_.Exception.Message)
        return $false
    }
}

function Start-ClaudeControl([string]$action, [int]$requestId = 0, [bool]$reply = $false, [string]$targetMode = '') {
    if ($action -notin @('start', 'restart', 'reload', 'stop', 'status', 'switchMode') -or $script:claudeJob -or $script:exitPending -or $script:maintenanceRestoreBusy) { return $false }
    $worker = @'
param($box, $action, $targetMode)
$ErrorActionPreference = 'Stop'
try {
    Initialize-WorkerTestHooks
    $initialMode = Get-ClaudeDesktopModeState
    if (($action -in @('start','restart','reload') -and ($initialMode.Mode -eq 'official' -or -not $initialMode.CanSwitch)) -or
        ($action -eq 'stop' -and (-not $initialMode.CanSwitch -or $initialMode.Mode -notin @('official','api')))) {
        $operation = @{ Ok = $false; Error = $(if ($initialMode.Mode -eq 'official') { '当前为 Claude账号登录，无需本地网关。' } else { [string]$initialMode.Reason }) }
    } else {
        $operation = switch ($action) {
            'start' { Start-ClaudeGateway }
            'restart' { Restart-ClaudeGateway }
            'reload' { Invoke-ClaudeGatewayReload }
            'stop' {
                $toStop = Get-ClaudeGatewayIdentity
                if ($toStop.State -eq 'Owned') { Stop-ClaudeGateway $toStop }
                elseif ($toStop.State -eq 'Stopped') { @{ Ok = $true; Error = ''; Message = 'Claude Code 网关已停止。' } }
                else { @{ Ok = $false; Error = '网关进程身份无法核验或端口被占用，未停止。' } }
            }
            'switchMode' { Invoke-ClaudeModeSwitch $targetMode }
            default { @{ Ok = $true; Error = '' } }
        }
    }
    $identity = Get-ClaudeGatewayIdentity
    $health = if ($identity.State -eq 'Owned') { Get-ClaudeGatewayReadiness 1500 } else { $null }
    $summary = if ($identity.State -eq 'UnknownOrOccupied') { '身份未核验或端口被占用' }
               elseif ($health -and $health.Reachable) { [string]$health.Summary }
               elseif ($identity.State -eq 'Owned') { '网关启动中或不可用' }
               else { '网关已停止' }
    $box.Result = Add-ClaudeModeToStatus @{ Ok = [bool]$operation.Ok; Error = [string]$operation.Error; Message = [string]$operation.Message;
        Status = $(if ($health -and $health.Reachable) { [string]$health.Status } else { [string]$identity.State });
        Summary = $summary; Port = [int]$identity.Port; Running = [bool]($identity.State -eq 'Owned');
        CanControl = [bool]($identity.State -in @('Owned', 'Stopped'));
        NeedsRestart = [bool]$operation.NeedsRestart; Generation = [int]$operation.Generation;
        Models = [int]$operation.Models; Available = [int]$operation.Available; Unavailable = [int]$operation.Unavailable } (Get-ClaudeDesktopModeState)
} catch { $box.Error = [string]$_.Exception.Message }
finally { $box.Done = $true }
'@
    try {
        $job = New-WorkerJob $worker @($action, $targetMode)
        $job.Action = $action; $job.RequestId = $requestId; $job.Reply = $reply
        $script:claudeJob = $job
        return $true
    } catch {
        Write-TrayLog ('[claude] 无法启动后台操作：' + $_.Exception.Message)
        return $false
    }
}

function Complete-ClaudeControl {
    $job = $script:claudeJob
    if (-not $job -or -not $job.Handle.IsCompleted) { return }
    Initialize-ClaudeControlState
    $script:claudeJob = $null
    try { $null = $job.PS.EndInvoke($job.Handle) } catch { $job.Box.Error = $_.Exception.Message }
    $result = $job.Box.Result
    if ([string]$job.Action -eq 'syncDesktop') {
        if (-not $result) { $result = @{ Ok = $false; Error = '同步失败，请检查配置。' } }
        $null = Send-NativeUi @{ type = 'claudeSyncDesktopResult'; requestId = [int]$job.RequestId; ok = [bool]$result.Ok;
            message = $(if ($result.Ok) { [string]$result.Message } else { [string]$result.Error }); payload = [string]$result.Payload }
    } elseif ([string]$job.Action -eq 'settings') {
        if (-not $result) {
            $result = @{ Ok = $false; Error = 'Claude Code 配置操作失败。'; Payload = ''; Reloaded = $false; NeedsRestart = $false; ReloadMessage = ''; Status = ''; Summary = ''; Port = 0; Running = $false; CanControl = $false }
        }
        Send-ClaudeSettingsResult ([int]$job.RequestId) $result
        if ([bool]$job.IsMutation -and -not [string]::IsNullOrEmpty([string]$result.Summary)) {
            $statusSnapshot = @{
                Ok         = $true
                Error      = ''
                Status     = [string]$result.Status
                Summary    = [string]$result.Summary
                Port       = [int]$result.Port
                Running    = [bool]$result.Running
                CanControl = [bool]$result.CanControl
                Mode       = [string]$result.Mode
                ModeReason = [string]$result.ModeReason
                ModeItems  = @($result.ModeItems)
            }
            $script:claudeStatus = $statusSnapshot
            $script:claudeStatusAt = Get-Date
            $script:claudeNextStatus = (Get-Date).AddSeconds(10)
            foreach ($waiter in @($script:claudeStatusWaiters)) {
                $waiterId = 0
                [void][int]::TryParse([string]$waiter, [ref]$waiterId)
                if ($waiterId -gt 0) { Send-ClaudeManageResult $waiterId $statusSnapshot }
            }
            $script:claudeStatusWaiters.Clear()
            try { Build-Menu } catch { }
        }
        Write-TrayLog ('[claude] settings action=' + [string]$job.SettingsAction + ' ok=' + [bool]$result.Ok + ' reloaded=' + [bool]$result.Reloaded)
    } else {
        if (-not $result) { $result = @{ Ok = $false; Error = 'Claude Code 网关操作失败。'; Status = 'unknown'; Summary = '状态不可用'; Running = $false; CanControl = $false } }
        $script:claudeStatus = $result
        $script:claudeStatusAt = Get-Date
        $script:claudeNextStatus = (Get-Date).AddSeconds(10)
        $targets = New-Object System.Collections.ArrayList
        if ($job.Reply -and $job.Action -ne 'switchMode' -and [int]$job.RequestId -gt 0 -and -not $targets.Contains([int]$job.RequestId)) {
            [void]$targets.Add([int]$job.RequestId)
        }
        foreach ($waiter in @($script:claudeStatusWaiters)) {
            $waiterId = 0
            [void][int]::TryParse([string]$waiter, [ref]$waiterId)
            if ($waiterId -gt 0 -and -not $targets.Contains($waiterId)) { [void]$targets.Add($waiterId) }
        }
        $script:claudeStatusWaiters.Clear()
        foreach ($targetId in $targets) { Send-ClaudeManageResult $targetId $result }
        if ($job.Action -eq 'switchMode') {
            Send-ClaudeModeResult ([int]$job.RequestId) $result
            Send-ClaudeStatusPush $result
            try { Build-Menu } catch { }
        }
        if ($job.Action -eq 'stop' -and $result.Ok -and $result.Mode -eq 'official') {
            Send-ClaudeStatusPush $result
            try { Build-Menu } catch { }
        }
        if ($job.Action -eq 'status' -and $script:maintenancePushClaudeAfterStatus) {
            $script:maintenancePushClaudeAfterStatus = $false
            Send-ClaudeStatusPush $result
            try { Build-Menu } catch { }
        }
        if ($job.Action -ne 'status') {
            $message = if (-not $result.Ok) { [string]$result.Error } elseif ($job.Action -eq 'switchMode') { [string]$result.Message } else { 'Claude Code 网关：' + [string]$result.Summary }
            Write-TrayLog ('[claude] ' + $message)
            if (Get-Command Show-TrayBalloon -ErrorAction SilentlyContinue) {
                Show-TrayBalloon 4000 $script:appName $message ([Windows.Forms.ToolTipIcon]::None) (-not [bool]$result.Ok)
            } else {
                try { $script:ni.ShowBalloonTip(4000, $script:appName, $message, [Windows.Forms.ToolTipIcon]::None) } catch { }
            }
        }
    }
    try { $job.PS.Dispose() } catch { }
    try { $job.Runspace.Close(); $job.Runspace.Dispose() } catch { }
    if (-not $script:exitPending) {
        $queued = $script:claudeQueuedControl
        $script:claudeQueuedControl = $null
        if ($queued) {
            $started = $false
            try { $started = Start-ClaudeControl ([string]$queued.Action) ([int]$queued.RequestId) $true ([string]$queued.TargetMode) } catch { $started = $false }
            if (-not $started) {
                if ($queued.Action -eq 'switchMode') { Send-ClaudeModeResult ([int]$queued.RequestId) @{ Ok = $false; Error = 'Claude Code 操作进行中，请稍候。' } }
                else { Send-ClaudeManageResult ([int]$queued.RequestId) @{ Ok = $false; Error = 'Claude Code 网关操作进行中，请稍候。'; Status = 'unknown'; Summary = ''; Running = $false; CanControl = $false } }
            }
        } elseif ($script:claudeQueuedSettings -and $script:claudeQueuedSettings.Count -gt 0) {
            $nextSet = $script:claudeQueuedSettings[0]
            $script:claudeQueuedSettings.RemoveAt(0)
            $startedSet = $false
            try { $startedSet = Start-ClaudeSettings ([string]$nextSet.Action) ([string]$nextSet.Payload) ([int]$nextSet.RequestId) } catch { $startedSet = $false }
            if (-not $startedSet) {
                Send-ClaudeSettingsResult ([int]$nextSet.RequestId) @{ Ok = $false; Error = '无法启动 Claude Code 配置操作。' }
            }
        }
    }
}
