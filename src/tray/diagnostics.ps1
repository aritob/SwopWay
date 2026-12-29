function Protect-DiagnosticText([string]$Text) {
    if ($null -eq $Text) { return '' }
    $result = $Text
    foreach ($pair in @(@($env:LOCALAPPDATA, '%LOCALAPPDATA%'), @($env:APPDATA, '%APPDATA%'), @($env:USERPROFILE, '%USERPROFILE%'))) {
        if ($pair[0]) { $result = [regex]::Replace($result, [regex]::Escape([string]$pair[0]), [string]$pair[1], [Text.RegularExpressions.RegexOptions]::IgnoreCase) }
    }
    if ($env:USERNAME) { $result = [regex]::Replace($result, '(?i)(?<=[\\/])' + [regex]::Escape($env:USERNAME) + '(?=[\\/]|$)', '<USER>') }
    $result = [regex]::Replace($result, '(?i)Bearer\s+[^\s,;"'']+', 'Bearer [REDACTED]')
    $result = [regex]::Replace($result, '(?i)\bsk-[A-Za-z0-9_-]+', '[REDACTED]')
    $field = '(?i)(["'']?(?:master_key|controlTokenDpapi|api[_-]?key|token|password)["'']?\s*[:=]\s*)'
    $result = [regex]::Replace($result, $field + '"(?:\\.|[^"\\])*"', '$1[REDACTED]')
    $result = [regex]::Replace($result, $field + '''[^'']*''', '$1[REDACTED]')
    $result = [regex]::Replace($result, $field + '[^\s,"'';}]+', '$1[REDACTED]')
    return $result
}

function Test-LiteGatewayReleaseUrl([string]$Url) {
    try {
        $u = [Uri]$Url
        if ($u.Scheme -cne 'https' -or $u.Host -ine 'github.com' -or $u.Port -ne 443 -or $u.UserInfo -or $u.Query -or $u.Fragment) { return $false }
        if ($Url.Contains('\') -or $u.AbsolutePath.Contains('%')) { return $false }
        $path = '/aritob/lite-gateway-for-ai-agent/releases'
        return ($u.AbsolutePath -ceq $path -or $u.AbsolutePath.StartsWith($path + '/', [StringComparison]::Ordinal))
    } catch { return $false }
}

function Compare-LiteGatewayVersion([string]$Current, [string]$Latest) {
    $versions = @($Current, $Latest)
    $parts = @()
    foreach ($version in $versions) {
        if ($version -notmatch '^[vV]?\d+(?:\.\d+)*$') { throw '无效版本号。' }
        $nums = New-Object System.Collections.ArrayList
        foreach ($piece in $version.TrimStart('v', 'V').Split('.')) {
            $n = [uint64]0
            if (-not [uint64]::TryParse($piece, [ref]$n)) { throw '无效版本号。' }
            [void]$nums.Add($n)
        }
        $parts += ,$nums.ToArray()
    }
    $count = [Math]::Max($parts[0].Count, $parts[1].Count)
    for ($i = 0; $i -lt $count; $i++) {
        $a = if ($i -lt $parts[0].Count) { $parts[0][$i] } else { 0 }
        $b = if ($i -lt $parts[1].Count) { $parts[1][$i] } else { 0 }
        if ($a -lt $b) { return -1 }; if ($a -gt $b) { return 1 }
    }
    return 0
}

function Invoke-LiteGatewayUpdateCheck {
    if ($script:test -and $script:testHooks -and $script:testHooks.CheckUpdate) { return (& $script:testHooks.CheckUpdate) }
    $failure = @{ Ok = $false; HasUpdate = $false; Message = '检查更新失败（网络不可达或请求超时），不影响本地网关使用。' }
    $response = $null
    try {
        $current = ([IO.File]::ReadAllText((Join-Path $lgInstallRoot 'VERSION'), [Text.Encoding]::UTF8)).Trim()
        $url = if ($script:test -and $script:updateCheckApiUrl) { [string]$script:updateCheckApiUrl } else { 'https://api.github.com/repos/aritob/lite-gateway-for-ai-agent/releases/latest' }
        $request = [Net.HttpWebRequest]::Create($url)
        if ($script:test -and $script:updateCheckApiUrl) { $request.Proxy = $null }
        $request.UserAgent = 'LiteGateway/' + $current; $request.Accept = 'application/vnd.github+json'
        $request.Timeout = 10000; $request.ReadWriteTimeout = 10000; $request.AllowAutoRedirect = $false
        $response = $request.GetResponse()
        $reader = New-Object IO.StreamReader($response.GetResponseStream(), [Text.Encoding]::UTF8)
        try { $doc = $reader.ReadToEnd() | ConvertFrom-Json } finally { $reader.Dispose() }
        $latest = [string]$doc.tag_name
        $newer = (Compare-LiteGatewayVersion $current $latest) -lt 0
        $release = [string]$doc.html_url
        if (-not (Test-LiteGatewayReleaseUrl $release)) { $release = 'https://github.com/aritob/lite-gateway-for-ai-agent/releases' }
        $notes = Protect-DiagnosticText ([string]$doc.body)
        if ($notes.Length -gt 600) { $notes = $notes.Substring(0, 600) }
        return @{ Ok = $true; HasUpdate = $newer; CurrentVersion = $current; LatestVersion = $latest; ReleaseUrl = $release; Notes = $notes;
            Message = $(if ($newer) { '发现新版本。' } else { '当前已是最新版本。' }) }
    } catch { return $failure }
    finally { if ($response) { $response.Dispose() } }
}

function Get-LiteGatewayDiagnostics {
    try {
        $version = ([IO.File]::ReadAllText((Join-Path $lgInstallRoot 'VERSION'), [Text.Encoding]::UTF8)).Trim()
        if ($version -notmatch '^\d+(?:\.\d+){1,2}$') { $version = 'unknown' }
        $claude = Get-ClaudeDesktopModeState
        $identity = Get-ClaudeGatewayIdentity
        $health = if ($identity.State -eq 'Owned') { Get-ClaudeGatewayReadiness 1500 } else { $null }
        $sync = 'unavailable'
        try {
            $bridge = Invoke-ClaudeBridge '{"protocol":1,"action":"get_desktop_sync","args":{}}' $false
            if ($bridge.Ok -and $bridge.BridgeOk) {
                $candidate = [string](($bridge.RawJson | ConvertFrom-Json).data.status)
                if ($candidate -in @('in_sync','out_of_sync','no_entry','blocked','uninitialized','corrupt')) { $sync = $candidate }
            }
        } catch { }
        # Read pending files directly: the interactive display helper may
        # clean stale records or write logs, which diagnostics must never do.
        $pending = Get-HotPendingState
        $pendingStatus = [string]$pending.Status
        if ($pendingStatus -eq 'missing' -and (Test-Path -LiteralPath (Get-DirectRestartPendingFilePath))) { $pendingStatus = 'valid' }
        $runtime = Get-LiteGatewayRuntimeInfo
        $codexMode = Get-LiteGatewayCurrentModeLive
        $providerCount = 0
        try {
            if (Test-Path -LiteralPath $script:providersFile) {
                $doc = ConvertFrom-JsonSafe ([IO.File]::ReadAllText($script:providersFile))
                $providerCount = @((Get-ObjProp $doc 'providers') | Where-Object {
                    -not [bool](Get-ObjProp $_ 'builtin') -and [string](Get-ObjProp $_ 'provider') -ne 'openai'
                }).Count
            }
        } catch { }
        $suggestions = New-Object System.Collections.ArrayList
        if ($sync -eq 'out_of_sync') { [void]$suggestions.Add('Claude 桌面条目存在差异，可在 Claude Code 页点击同步到桌面应用。') }
        if ($identity.State -eq 'UnknownOrOccupied') { [void]$suggestions.Add('Claude 端口存在未核验进程占用，请检查本地占用进程。') }
        if ($pendingStatus -eq 'valid' -or $pendingStatus -eq 'corrupt' -or $script:writeBlocked) { [void]$suggestions.Add('Codex 配置状态待确认，请先检查待处理操作。') }
        if ($suggestions.Count -eq 0) { [void]$suggestions.Add('未发现需要处理的问题。') }
        $report = @(
            '# Lite Gateway 故障诊断', ('版本: ' + $version), ('Windows: ' + [Environment]::OSVersion.VersionString),
            ('PowerShell: ' + $PSVersionTable.PSVersion), '安装目录: <INSTALL_ROOT>', '',
            '## Claude Code', ('桌面模式: ' + [string]$claude.Mode), ('桌面同步: ' + $sync),
            ('端口: ' + [int]$identity.Port), ('身份: ' + [string]$identity.State),
            ('就绪: ' + [bool]($health -and $health.Reachable)), ('可用模型: ' + $(if ($health) { [int]$health.Available } else { 0 })), '',
            '## Codex', ('模式: ' + [string]$codexMode), ('待确认: ' + $pendingStatus),
            ('端口: ' + (Get-LiteGatewayPort)), ('网关在线: ' + [bool]($runtime.Valid -and $runtime.Ready)),
            ('托管提供商数: ' + $providerCount), '',
            '## 建议', (($suggestions | ForEach-Object { '- ' + $_ }) -join "`n")
        ) -join "`n"
        return @{ Ok = $true; Text = (Protect-DiagnosticText $report); Message = '' }
    } catch { return @{ Ok = $false; Text = ''; Message = '无法生成诊断信息，请检查配置。' } }
}

function Invoke-LiteGatewayRestoreOfficial {
    $ok = $true; $claudeSummary = ''; $codexSummary = ''
    try {
        $mode = Get-ClaudeDesktopModeState
        if ($mode.Mode -eq 'api') {
            $result = Invoke-ClaudeModeSwitch 'official'
            if ($result.Ok) { $claudeSummary = 'Claude Code 已恢复账号登录。' }
            else { $ok = $false; $claudeSummary = 'Claude Code 恢复未完成：' + [string]$result.Error }
        } elseif ($mode.Mode -eq 'official') {
            $identity = Get-ClaudeGatewayIdentity
            if ($identity.State -eq 'Owned') {
                $result = Stop-ClaudeGateway $identity
                if (-not $result.Ok) { $ok = $false; $claudeSummary = 'Claude Code 网关未能停止。' }
                else { $claudeSummary = 'Claude Code 已为账号登录，残留网关已停止。' }
            } elseif ($identity.State -eq 'Stopped') { $claudeSummary = 'Claude Code 已为账号登录，无需恢复。' }
            else { $ok = $false; $claudeSummary = 'Claude Code 网关身份无法核验，已保留现场。' }
        } else { $claudeSummary = 'Claude Code 为非受管或策略托管配置，已原样保留。' }
    } catch { $ok = $false; $claudeSummary = 'Claude Code 恢复失败，请检查配置。' }
    try {
        $pending = Get-HotPendingState
        $hasRestartPending = Test-Path -LiteralPath (Get-DirectRestartPendingFilePath)
        if ($script:writeBlocked -or $pending.Status -ne 'missing' -or $hasRestartPending -or (Test-Path -LiteralPath $script:pendingFile)) {
            $ok = $false; $codexSummary = 'Codex 存在待确认或阻塞状态，已原样保留。'
        } else {
            $mode = Get-LiteGatewayCurrentModeLive
            if ($mode -eq (Get-LiteGatewayModeApiId)) {
                $result = Switch-LiteGatewayMode (Get-LiteGatewayModeOfficialId)
                if ($result.Outcome -in @('Applied', 'AlreadyCurrent') -and (Get-LiteGatewayCurrentModeLive) -eq (Get-LiteGatewayModeOfficialId)) {
                    $stop = Stop-LiteGatewayService
                    if ($stop.Ok) { $codexSummary = 'Codex 已恢复账号登录。' }
                    else { $ok = $false; $codexSummary = 'Codex 配置已恢复，但网关未能停止。' }
                } else { $ok = $false; $codexSummary = 'Codex 恢复未完成或状态待确认。' }
            } elseif ($mode -eq (Get-LiteGatewayModeOfficialId)) {
                $ownership = Test-LiteGatewayOwnership
                if ($ownership.State -in @('Owned', 'GenerationMismatch', 'Preflight')) {
                    $stop = Stop-LiteGatewayService
                    if ($stop.Ok) { $codexSummary = 'Codex 已为账号登录，残留网关已停止。' }
                    else { $ok = $false; $codexSummary = 'Codex 残留网关未能停止：' + [string]$stop.Error }
                } elseif ($ownership.State -eq 'NotRunning') { $codexSummary = 'Codex 已为账号登录，无需恢复。' }
                else { $ok = $false; $codexSummary = 'Codex 网关身份无法核验，已保留现场。' }
            }
            else { $codexSummary = 'Codex 为非受管配置，已原样保留。' }
        }
    } catch { $ok = $false; $codexSummary = 'Codex 恢复失败，请检查配置。' }
    $summary = Protect-DiagnosticText ($claudeSummary + "`n" + $codexSummary)
    return @{ Ok = $ok; Summary = $summary; ClaudeSummary = (Protect-DiagnosticText $claudeSummary); CodexSummary = (Protect-DiagnosticText $codexSummary) }
}

function Start-LiteGatewayMaintenance([string]$action, [int]$requestId) {
    $type = switch ($action) { 'diagnostics' { 'diagnosticsResult' } 'update' { 'updateCheckResult' } default { 'restoreOfficialResult' } }
    if ($script:maintenanceJob -or $script:exitPending -or
        ($action -eq 'restore' -and ($script:busy -or $script:claudeJob -or $script:codexJob -or $script:switchJob -or $script:writeLocked))) {
        $null = Send-NativeUi @{ type = $type; requestId = $requestId; ok = $false; message = '操作进行中，请稍候。' }; return
    }
    $acquired = $false
    if ($action -eq 'restore') {
        $acquired = Enter-UiBusy
        if (-not $acquired) { $null = Send-NativeUi @{ type = $type; requestId = $requestId; ok = $false; message = '操作进行中，请稍候。' }; return }
        $script:maintenanceRestoreBusy = $true
    }
    $worker = @'
param($box, $action)
try {
    Initialize-WorkerTestHooks
    $box.Result = switch ($action) {
        'diagnostics' { Get-LiteGatewayDiagnostics }
        'update' { Invoke-LiteGatewayUpdateCheck }
        'restore' { Invoke-LiteGatewayRestoreOfficial }
    }
} catch { $box.Error = '维护操作未完成。' } finally { $box.Done = $true }
'@
    try {
        $job = New-WorkerJob $worker @($action)
        $job.Action = $action; $job.RequestId = $requestId; $job.UiAcquired = $acquired
        $script:maintenanceJob = $job
    } catch {
        $script:maintenanceRestoreBusy = $false; Exit-UiBusy $acquired
        $null = Send-NativeUi @{ type = $type; requestId = $requestId; ok = $false; message = '无法启动维护操作。' }
    }
}

function Complete-LiteGatewayMaintenance {
    $job = $script:maintenanceJob
    if (-not $job -or -not $job.Handle.IsCompleted) { return }
    $script:maintenanceJob = $null
    try { $null = $job.PS.EndInvoke($job.Handle) } catch { }
    $result = $job.Box.Result
    if (-not $result) { $result = @{ Ok = $false; Message = '维护操作未完成。' } }
    $type = switch ($job.Action) { 'diagnostics' { 'diagnosticsResult' } 'update' { 'updateCheckResult' } default { 'restoreOfficialResult' } }
    $message = if ($job.Action -eq 'restore') { [string]$result.Summary } else { [string]$result.Message }
    $null = Send-NativeUi @{ type = $type; requestId = [int]$job.RequestId; ok = [bool]$result.Ok;
        text = [string]$result.Text; message = $message; hasUpdate = [bool]$result.HasUpdate;
        currentVersion = [string]$result.CurrentVersion; latestVersion = [string]$result.LatestVersion;
        releaseUrl = [string]$result.ReleaseUrl; notes = [string]$result.Notes }
    try { $job.PS.Dispose(); $job.Runspace.Close(); $job.Runspace.Dispose() } catch { }
    if ($job.Action -eq 'restore') {
        $script:maintenanceRestoreBusy = $false; Exit-UiBusy ([bool]$job.UiAcquired)
        $script:claudeStatus = $null; $script:maintenancePushClaudeAfterStatus = $true
        if (-not (Start-ClaudeControl 'status')) { $script:maintenancePushClaudeAfterStatus = $false }
        try { Send-CodexModePayload 'codexStatusPush' 0 ([bool]$result.Ok) $message } catch { }
        try { Build-Menu } catch { }
    }
}
