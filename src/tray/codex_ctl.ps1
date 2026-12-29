$script:codexJob = $null
function Protect-SecretText([string]$Text, [string]$Secret) {
    if ($null -eq $Text) { return '' }
    $result = [regex]::Replace($Text, '(?i)Bearer\s+\S+', 'Bearer [REDACTED]')
    if ([string]::IsNullOrEmpty($Secret)) { return $result }
    if ($Secret.Length -lt 6) {
        if ($result.Contains($Secret)) { return '[REDACTED]' }
        return $result
    }
    $encoded = [Uri]::EscapeDataString($Secret)
    $result = $result.Replace($Secret, '[REDACTED]')
    if ($encoded -ne $Secret) { $result = [regex]::Replace($result, [regex]::Escape($encoded), '[REDACTED]', [Text.RegularExpressions.RegexOptions]::IgnoreCase) }
    for ($i = 0; $i -le $Secret.Length - 6; $i++) {
        $result = $result.Replace($Secret.Substring($i, 6), '[REDACTED]')
    }
    return $result
}

function Invoke-CodexProviderTest([string]$ProviderId, [string]$ModelName = '') {
    if ($script:test -and $script:testHooks -and $script:testHooks.CodexTestProvider) { return (& $script:testHooks.CodexTestProvider $ProviderId $ModelName) }
    $provider = @(Get-ManagedProviders | Where-Object { [string]$_.Provider -ceq $ProviderId -and -not $_.Builtin }) | Select-Object -First 1
    if (-not $provider) { return @{ Ok = $false; Message = '提供商不存在或不可测试。' } }
    $models = @($provider.Models)
    if (-not $ModelName -and $models.Count -gt 0) { $ModelName = [string]$models[0].Slug }
    if (-not $ModelName -or -not @($models | Where-Object { [string]$_.Slug -ceq $ModelName }).Count) { return @{ Ok = $false; Message = '请先保存该提供商的 API Key 并至少配置一个模型后再测试连接。' } }
    $key = ''; $response = $null
    try {
        $secure = ConvertFrom-JsonSafe ([IO.File]::ReadAllText((Get-LiteGatewaySecurePath)))
        $credentials = Get-ObjProp $secure 'credentials'; $item = Get-ObjProp $credentials $ProviderId
        if (-not $secure.protected -or -not $item -or -not $item.protected) { throw 'missing credentials' }
        $url = ConvertTo-GatewayBaseUrl ([string]$item.baseUrl)
        $key = Unprotect-LiteGatewaySecret ([string]$item.token)
        if (-not $key) { throw 'missing credentials' }
    } catch { return @{ Ok = $false; Message = '请先保存该提供商的 API Key 并至少配置一个模型后再测试连接。' } }
    $watch = [Diagnostics.Stopwatch]::StartNew()
    try {
        $request = [Net.HttpWebRequest]::Create($url.TrimEnd('/') + '/responses')
        $request.Proxy = $null; $request.AllowAutoRedirect = $false; $request.Timeout = 30000; $request.ReadWriteTimeout = 30000
        $request.Method = 'POST'; $request.ContentType = 'application/json'; $request.Headers['Authorization'] = 'Bearer ' + $key
        $body = @{ model = $ModelName; input = 'Reply with OK.'; max_output_tokens = 16; stream = $false } | ConvertTo-Json -Compress
        $bytes = [Text.Encoding]::UTF8.GetBytes($body); $request.ContentLength = $bytes.Length
        $pending = $request.BeginGetRequestStream($null, $null)
        if (-not $pending.AsyncWaitHandle.WaitOne(10000)) { $request.Abort(); return @{ Ok = $false; Message = '连接或响应超时' } }
        $stream = $request.EndGetRequestStream($pending); try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
        try { $response = $request.GetResponse() } catch [Net.WebException] { if ($_.Exception.Response) { $response = $_.Exception.Response } else { throw } }
        $code = [int]$response.StatusCode
        $reader = $response.GetResponseStream()
        try {
            $buffer = New-Object byte[] 65537; $count = 0
            while ($count -lt $buffer.Length) {
                $n = $reader.Read($buffer, $count, $buffer.Length - $count)
                if ($n -le 0) { break }; $count += $n
            }
            $detail = [Text.Encoding]::UTF8.GetString($buffer, 0, [Math]::Min($count, 65536))
        } finally { $reader.Dispose() }
        if ($code -ge 200 -and $code -lt 300) {
            $trimmed = $detail.Trim()
            if ($code -eq 204 -or -not $trimmed) { return @{ Ok = $false; Message = '上游返回空响应（HTTP 204/空正文），无法确认模型可用' } }
            if ([string]$response.ContentType -match '(?i)text/html' -or $trimmed -match '(?i)^\s*(<!doctype|<html)') { return @{ Ok = $false; Message = '上游返回网页内容（非 API JSON），请检查接口地址' } }
            $parsed = $null
            if ($count -le 65536) { try { $parsed = ConvertFrom-Json -InputObject $detail -ErrorAction Stop } catch { } }
            if (-not $trimmed.StartsWith('{') -or $parsed -isnot [System.Management.Automation.PSCustomObject]) { return @{ Ok = $false; Message = '上游返回非 JSON 响应，无法确认协议可用' } }
            $businessError = Get-ObjProp $parsed 'error'
            if ($businessError -is [System.Management.Automation.PSCustomObject] -and @($businessError.PSObject.Properties).Count -eq 0) { $businessError = $null }
            if ($businessError) {
                $safeError = Protect-SecretText (ConvertTo-Json -InputObject $businessError -Depth 20 -Compress) $key
                if ($safeError.Length -gt 300) { $safeError = $safeError.Substring(0, 300) }
                return @{ Ok = $false; Message = '上游返回业务错误：' + $safeError }
            }
            return @{ Ok = $true; Message = ([string]$provider.Label + '（' + $ModelName + '）：连接正常，用时 ' + $watch.Elapsed.TotalSeconds.ToString('F2') + ' 秒') }
        }
        $detail = Protect-SecretText $detail $key
        if ($detail.Length -gt 300) { $detail = $detail.Substring(0, 300) }
        $reason = if ($code -ge 300 -and $code -lt 400) { '上游返回重定向（HTTP 3xx），已拒绝跟随' } elseif ($code -in @(401,403)) { '鉴权失败（HTTP 401/403），请检查 API Key 或权限' } elseif ($code -eq 404) { '接口地址或模型不可用（HTTP 404）' } elseif ($code -eq 429) { '请求触发限流（HTTP 429），请稍后重试' } elseif ($code -ge 500) { '上游服务异常（HTTP 5xx）' } else { 'HTTP ' + $code }
        return @{ Ok = $false; Message = ($reason + ' ' + $detail).Trim() }
    } catch [Net.WebException] {
        $message = if ($_.Exception.Status -eq [Net.WebExceptionStatus]::Timeout) { '连接或响应超时' } else { '地址不可达或连接失败' }
        return @{ Ok = $false; Message = $message }
    } catch { return @{ Ok = $false; Message = '连接测试失败。' } }
    finally { if ($response) { $response.Dispose() }; $key = '' }
}

function Handle-CodexTestProviderRequest($msg) {
    $requestId = 0; [void][int]::TryParse([string]$msg.requestId, [ref]$requestId)
    if ($script:codexJob -or $script:exitPending -or $script:busy -or $script:switchJob) {
        $null = Send-NativeUi @{ type = 'codexTestProviderResult'; requestId = $requestId; ok = $false; message = 'Codex 操作进行中，请稍候。' }; return
    }
    $worker = @'
param($box, $provider, $model)
try { Initialize-WorkerTestHooks; $box.Result = Invoke-CodexProviderTest $provider $model } catch { $box.Result = @{ Ok = $false; Message = '连接测试失败。' } } finally { $box.Done = $true }
'@
    try {
        $job = New-WorkerJob $worker @([string]$msg.providerId, [string]$msg.modelName)
        $job.Action = 'testProvider'; $job.RequestId = $requestId; $job.UiAcquired = $false; $script:codexJob = $job
    } catch { $null = Send-NativeUi @{ type = 'codexTestProviderResult'; requestId = $requestId; ok = $false; message = '无法启动连接测试。' } }
}

function Send-CodexManageResult([int]$requestId, $result) {
    if ($requestId -le 0) { return }
    if (-not $result) {
        $result = @{ Ok = $false; Message = 'Codex 网关操作失败。'; CurrentProvider = ''; PendingProvider = ''; PendingReason = ''; GatewayOnline = $false; GatewayStatusReason = '' }
    }
    $null = Send-NativeUi @{
        type                = 'codexManageResult'
        requestId           = $requestId
        ok                  = [bool]$result.Ok
        message             = [string]$result.Message
        currentProvider     = [string]$result.CurrentProvider
        pendingProvider     = [string]$result.PendingProvider
        pendingReason       = [string]$result.PendingReason
        gatewayOnline       = [bool]$result.GatewayOnline
        gatewayStatusReason = [string]$result.GatewayStatusReason
    }
}

function New-CodexStatusResult([bool]$ok, [string]$message) {
    $displayState = Get-DisplayProviderState
    $snapshot = Get-MenuSnapshot
    return @{
        Ok                  = $ok
        Message             = $message
        CurrentProvider     = [string]$displayState.CurrentProvider
        PendingProvider     = [string]$displayState.PendingProvider
        PendingReason       = [string]$displayState.PendingReason
        GatewayOnline       = [bool]$(if ($snapshot) { $snapshot.GatewayOnline } else { $false })
        GatewayStatusReason = [string]$(if ($snapshot) { $snapshot.GatewayStatusReason } else { '' })
    }
}

function Handle-CodexManageRequest($msg) {
    $action = [string]$msg.action
    $requestId = 0
    [void][int]::TryParse([string]$msg.requestId, [ref]$requestId)
    if ($action -notin @('start', 'restart', 'stop')) {
        Send-CodexManageResult $requestId (New-CodexStatusResult $false '不支持的 Codex 网关操作。')
        return
    }
    if ($script:exitPending -or $script:busy -or $script:switchJob -or $script:codexJob) {
        $busyMsg = 'Codex 网关操作进行中，请稍候。'
        Send-CodexManageResult $requestId (New-CodexStatusResult $false $busyMsg)
        if ($requestId -le 0) {
            Show-TrayBalloon 4000 $script:appName $busyMsg ([Windows.Forms.ToolTipIcon]::None) $false
        }
        return
    }
    if ($script:writeBlocked) {
        $blkMsg = '写入已暂停：' + [string]$script:writeBlockedReason
        Send-CodexManageResult $requestId (New-CodexStatusResult $false $blkMsg)
        if ($requestId -le 0) {
            try { $script:ni.ShowBalloonTip(4000, $script:appName, $blkMsg, [Windows.Forms.ToolTipIcon]::None) } catch { }
        }
        return
    }
    $displayState = Get-DisplayProviderState
    if ([string]$displayState.PendingStatus -eq 'corrupt' -or -not [string]::IsNullOrEmpty([string]$displayState.PendingProvider)) {
        $pendMsg = '存在待确认的配置切换：' + $(if ($displayState.PendingReason) { [string]$displayState.PendingReason } else { '状态待确认' })
        Send-CodexManageResult $requestId (New-CodexStatusResult $false $pendMsg)
        if ($requestId -le 0) {
            try { $script:ni.ShowBalloonTip(4000, $script:appName, $pendMsg, [Windows.Forms.ToolTipIcon]::None) } catch { }
        }
        return
    }
    $modeNow = Get-LiteGatewayCurrentModeLive
    if ($action -eq 'stop' -and $modeNow -notin @((Get-LiteGatewayModeApiId), (Get-LiteGatewayModeOfficialId))) {
        Send-CodexManageResult $requestId (New-CodexStatusResult $false '当前配置非受管，已保留现场。')
        return
    }
    if ($modeNow -ne (Get-LiteGatewayModeApiId) -and $action -ne 'stop') {
        $offMsg = '当前为 ChatGPT账号登录，无需本地网关。'
        Send-CodexManageResult $requestId (New-CodexStatusResult $false $offMsg)
        if ($requestId -le 0) {
            Show-TrayBalloon 4000 $script:appName $offMsg ([Windows.Forms.ToolTipIcon]::None) $false
        }
        return
    }
    if (-not (Start-CodexControl $action $requestId)) {
        Send-CodexManageResult $requestId (New-CodexStatusResult $false '无法启动 Codex 网关操作。')
    }
}

function Start-CodexControl([string]$action, [int]$requestId = 0) {
    if ($action -notin @('start', 'restart', 'stop') -or $script:codexJob -or $script:exitPending) { return $false }
    $acquired = Enter-UiBusy
    if (-not $acquired) { return $false }
    $worker = @'
param($box, $action)
$ErrorActionPreference = 'Stop'
try {
    Initialize-WorkerTestHooks
    Enter-WriteLock
    try {
        if ($script:writeBlocked) {
            $box.Result = @{ Ok = $false; Message = ('写入已暂停：' + [string]$script:writeBlockedReason) }
            return
        }
        $modeNow = Get-LiteGatewayCurrentModeLive
        if ($action -eq 'stop' -and $modeNow -notin @((Get-LiteGatewayModeApiId), (Get-LiteGatewayModeOfficialId))) {
            $box.Result = @{ Ok = $false; Message = '当前配置非受管，已保留现场。' }; return
        }
        if ($modeNow -ne (Get-LiteGatewayModeApiId) -and $action -ne 'stop') {
            $box.Result = @{ Ok = $false; Message = '当前为 ChatGPT账号登录，无需本地网关。' }
            return
        }
        if ($action -in @('restart', 'stop')) {
            $stop = Stop-LiteGatewayService
            if (-not [bool]$stop.Ok) {
                $box.Result = @{ Ok = $false; Message = $(if ($stop.Error) { [string]$stop.Error } else { '停止 Codex 网关失败。' }) }
                return
            }
            if ($action -eq 'stop') { $box.Result = @{ Ok = $true; Message = 'Codex 网关已停止。' }; return }
        }
        $sync = Sync-LiteGatewayRuntimeState
        if (-not [bool]$sync.Ok) {
            $box.Result = @{ Ok = $false; Message = $(if ($sync.Error) { [string]$sync.Error } else { '启动 Codex 网关失败。' }) }
            return
        }
        $box.Result = @{ Ok = $true; Message = $(if ($action -eq 'restart') { 'Codex 网关已重启。' } else { 'Codex 网关已启动。' }) }
    } finally {
        Exit-WriteLock
    }
} catch {
    $box.Error = [string]$_.Exception.Message
} finally {
    $box.Done = $true
}
'@
    try {
        $job = New-WorkerJob $worker @($action)
        $job.Action = $action
        $job.RequestId = $requestId
        $job.UiAcquired = $acquired
        $script:codexJob = $job
        return $true
    } catch {
        Exit-UiBusy $acquired
        Write-TrayLog ('[codex] 无法启动后台操作：' + $_.Exception.Message)
        return $false
    }
}

function Complete-CodexControl {
    $job = $script:codexJob
    if (-not $job -or -not $job.Handle.IsCompleted) { return }
    $script:codexJob = $null
    if ($job.Action -eq 'testProvider') {
        try { $null = $job.PS.EndInvoke($job.Handle) } catch { }
        $result = $job.Box.Result
        if (-not $result) { $result = @{ Ok = $false; Message = '连接测试失败。' } }
        $null = Send-NativeUi @{ type = 'codexTestProviderResult'; requestId = [int]$job.RequestId; ok = [bool]$result.Ok; message = [string]$result.Message }
        try { $job.PS.Dispose(); $job.Runspace.Close(); $job.Runspace.Dispose() } catch { }
        return
    }
    try {
        try { $null = $job.PS.EndInvoke($job.Handle) } catch { $job.Box.Error = $_.Exception.Message }
        $opOk = $false
        $opMsg = ''
        if ($job.Box.Result) {
            $opOk = [bool]$job.Box.Result.Ok
            $opMsg = [string]$job.Box.Result.Message
        } elseif ($job.Box.Error) {
            $opMsg = [string]$job.Box.Error
        } else {
            $opMsg = 'Codex 网关操作失败。'
        }
        $payload = New-CodexStatusResult $opOk $opMsg
        if ([int]$job.RequestId -gt 0) {
            Send-CodexManageResult ([int]$job.RequestId) $payload
        }
        $logText = if ($opMsg) { $opMsg } elseif ($opOk) { 'Codex 网关操作完成。' } else { 'Codex 网关操作失败。' }
        Write-TrayLog ('[codex] ' + $logText)
        Show-TrayBalloon 4000 $script:appName $logText ([Windows.Forms.ToolTipIcon]::None) (-not $opOk)
        try { Build-Menu } catch { }
        if ($script:nativeUiReady) { Send-CodexModePayload 'codexStatusPush' 0 $opOk $opMsg }
    } finally {
        try { $job.PS.Dispose() } catch { }
        try { $job.Runspace.Close(); $job.Runspace.Dispose() } catch { }
        Exit-UiBusy ([bool]$job.UiAcquired)
    }
}
