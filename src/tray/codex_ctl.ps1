$script:codexJob = $null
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
    if ($action -ne 'start' -and $action -ne 'restart') {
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
    if ($modeNow -ne (Get-LiteGatewayModeApiId)) {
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
    if ($action -notin @('start', 'restart') -or $script:codexJob -or $script:exitPending) { return $false }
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
        if ($modeNow -ne (Get-LiteGatewayModeApiId)) {
            $box.Result = @{ Ok = $false; Message = '当前为 ChatGPT账号登录，无需本地网关。' }
            return
        }
        if ($action -eq 'restart') {
            $stop = Stop-LiteGatewayService
            if (-not [bool]$stop.Ok) {
                $box.Result = @{ Ok = $false; Message = $(if ($stop.Error) { [string]$stop.Error } else { '停止 Codex 网关失败。' }) }
                return
            }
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
    } finally {
        try { $job.PS.Dispose() } catch { }
        try { $job.Runspace.Close(); $job.Runspace.Dispose() } catch { }
        Exit-UiBusy ([bool]$job.UiAcquired)
    }
}
