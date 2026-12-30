$ErrorActionPreference = "Stop"

function Resolve-CodexRoot {
    $explicit = $env:CODEX_HOME
    if (-not [string]::IsNullOrWhiteSpace($explicit)) {
        try { return [IO.Path]::GetFullPath($explicit.Trim()) } catch { return $explicit.Trim() }
    }
    return [IO.Path]::GetFullPath((Join-Path $env:USERPROFILE ".codex"))
}
if (-not $script:codexRoot) { $script:codexRoot = Resolve-CodexRoot }

function Write-TrayLog([string]$msg) {
    try {
        # 异常消息里可能带着整份 models.json（曾经把日志写成 5 MB），必须硬截断
        if ($msg.Length -gt 600) { $msg = $msg.Substring(0, 600) + "…<截断>" }
        $logPath = Join-Path $(if ($script:codexRoot) { $script:codexRoot } else { Resolve-CodexRoot }) "tray.log"
        ("[" + (Get-Date -Format "yyyy-MM-dd HH:mm:ss") + "] " + $msg) |
            Out-File $logPath -Append -Encoding utf8
    } catch { }
}

# 只兜底启动阶段的致命错误；切换过程中的异常由各处理器自己 try/catch，绝不退出托盘
trap {
    Write-TrayLog ("[fatal] " + ($_ | Out-String))
    exit 1
}
# 单实例：重复启动直接退出，避免托盘出现多个图标
# 新单实例互斥量；同时持有旧互斥量，保证旧版托盘不会与新版同时写入。
# 先抢旧锁：旧版正在运行时新版直接退出；新版运行时旧版也无法启动。
$legacyCreated = $false
$legacyMutex = New-Object System.Threading.Mutex($true, "Local\ModelProviderSwitchForCodex", [ref]$legacyCreated)
if (-not $legacyCreated) {
    try { Add-Type -AssemblyName System.Windows.Forms; [void][Windows.Forms.MessageBox]::Show('请先退出旧版 Codex 托盘。', 'SwopWay') } catch { }
    exit
}
$created = $false
$mutex = New-Object System.Threading.Mutex($true, "Local\LiteGatewayForCodex", [ref]$created)
if (-not $created) {
    try { Add-Type -AssemblyName System.Windows.Forms; [void][Windows.Forms.MessageBox]::Show('请先退出旧版 Codex 托盘。', 'SwopWay') } catch { }
    try { $legacyMutex.ReleaseMutex() } catch { }; exit
}
$thinCreated = $false
$thinMutex = New-Object System.Threading.Mutex($true, "Local\LiteGatewayThinTray", [ref]$thinCreated)
if (-not $thinCreated) {
    try { Add-Type -AssemblyName System.Windows.Forms; [void][Windows.Forms.MessageBox]::Show('请先退出旧版 Claude Code 托盘。', 'SwopWay') } catch { }
    try { $mutex.ReleaseMutex(); $legacyMutex.ReleaseMutex() } catch { }; exit
}
$unifiedCreated = $false
$unifiedMutex = New-Object System.Threading.Mutex($true, "Local\LiteGatewayForAIAgent", [ref]$unifiedCreated)
if (-not $unifiedCreated) {
    try { Add-Type -AssemblyName System.Windows.Forms; [void][Windows.Forms.MessageBox]::Show('请先退出旧版 Lite Gateway 托盘。', 'SwopWay') } catch { }
    try { $thinMutex.ReleaseMutex(); $mutex.ReleaseMutex(); $legacyMutex.ReleaseMutex() } catch { }; exit
}
$swopCreated = $false
$swopMutex = New-Object System.Threading.Mutex($true, "Local\SwopWay", [ref]$swopCreated)
if (-not $swopCreated) { try { $unifiedMutex.ReleaseMutex(); $thinMutex.ReleaseMutex(); $mutex.ReleaseMutex(); $legacyMutex.ReleaseMutex() } catch { }; exit }
$script:showSettingsEvent = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::AutoReset, 'Local\SwopWay.ShowSettings')

Write-TrayLog ("[start] pid=" + $PID + " psver=" + $PSVersionTable.PSVersion)

Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public class DpiHelp {
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern bool AllowSetForegroundWindow(int dwProcessId);
}
"@
# 高 DPI 下托盘图标是 24x24（150%）而不是 16x16，不设 DPI aware 会取错尺寸导致放大发虚
[void][DpiHelp]::SetProcessDPIAware()

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$cfg     = Join-Path $script:codexRoot "config.toml"
$catalog = Join-Path $script:codexRoot "models.json"
$lastModelFile = Join-Path $script:codexRoot ".tray-last-model.json"
$appId   = "shell:AppsFolder\OpenAI.Codex_2p2nqsd0c76g0!App"
$logDir  = $script:codexRoot
$script:busy = $false
$script:switchJob = $null
$script:switchTimer = $null
$script:switchUiAcquired = $false
# 热切换能力按“协议可连接 / 同桌面实例 / 该版本已验新会话路由”分开记录，不做永久失败缓存
$script:hotCapability = $null
$script:hotPending = $null
$script:hotPendingStatus = "missing"
$script:hotPendingCorruptReason = ""
$script:hotVerifiedProfiles = @()
$script:hotTestData = $null
$script:lastBridgeFailure = $null
$script:startupVerifyJob = $null
$script:startupVerifyTimer = $null
$script:fakeDesktopObservation = $null
# 菜单标题、托盘提示、气泡标题共用的显示名
$script:appName = "SwopWay"

# 内置 provider 在 config.toml 里没有 [model_providers.*] 段落，不能当成配置缺失
$script:builtinProviders = @("openai")

# 菜单按提供商列，顺序和每家的预设模型来自 ~\.codex\.tray-providers.json
# （由「管理提供商与模型…」窗口维护；文件不存在时用 Get-DefaultProviders 的内置默认值）。
# 这里的 $script:models 是全局唯一事实来源：config.toml 和 models.json 里都没有 provider 映射。
#
# 程序目录：exe 宿主会通过 runspace 变量 mpscAppDir 传入（脚本已解压到用户缓存目录）；
# 直接用 vbs / 脚本启动时回退到 $PSScriptRoot。
if (-not $script:appDir) {
    $script:appDir = if ($mpscAppDir) { $mpscAppDir } elseif ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
}
# 用 scriptblock 点源而不是直接执行 .ps1 文件：exe 宿主里的 runspace 不依赖执行策略
. ([scriptblock]::Create([IO.File]::ReadAllText((Join-Path $script:appDir "settings.ps1"))))
. ([scriptblock]::Create([IO.File]::ReadAllText((Join-Path $script:appDir "claude_ctl.ps1"))))
. ([scriptblock]::Create([IO.File]::ReadAllText((Join-Path $script:appDir "codex_ctl.ps1"))))
. ([scriptblock]::Create([IO.File]::ReadAllText((Join-Path $script:appDir "diagnostics.ps1"))))

# 进程名不硬编码：从 MSIX 清单里读 AUMID 对应的可执行文件，取不到才回退
function Resolve-ProcName {
    try {
        $pkg = @(Get-AppxPackage -Name "OpenAI.Codex" -ErrorAction Stop) | Select-Object -First 1
        if ($pkg -and $pkg.InstallLocation) {
            $mf = Join-Path $pkg.InstallLocation "AppxManifest.xml"
            if (Test-Path -LiteralPath $mf) {
                $x = [xml](Get-Content -LiteralPath $mf -Raw)
                $app = @($x.Package.Applications.Application) |
                        Where-Object { $_.Id -eq "App" } | Select-Object -First 1
                if (-not $app) {
                    $app = @($x.Package.Applications.Application) | Select-Object -First 1
                }
                if ($app -and $app.Executable) {
                    return [IO.Path]::GetFileNameWithoutExtension(($app.Executable -replace '/', '\'))
                }
            }
        }
    } catch { }
    return "ChatGPT"
}
$script:procName = Resolve-ProcName
Write-TrayLog ("[init] proc=" + $script:procName)

function Resolve-CodexCli {
    try {
        $pkg = @(Get-AppxPackage -Name "OpenAI.Codex" -ErrorAction Stop) | Select-Object -First 1
        if ($pkg -and $pkg.InstallLocation) {
            $cli = Join-Path $pkg.InstallLocation "app\resources\codex.exe"
            if (Test-Path -LiteralPath $cli) { return $cli }
        }
    } catch { }
    try {
        $cmd = Get-Command "codex.exe" -ErrorAction Stop | Select-Object -First 1
        if ($cmd -and $cmd.Source) { return [string]$cmd.Source }
    } catch { }
    return $null
}

function Test-ClientRunning {
    return (@(Get-Process -Name $script:procName -ErrorAction SilentlyContinue).Count -gt 0)
}

function Get-ProcessStartTicksSafe($proc) {
    if (-not $proc) { return "" }
    try { return [string]$proc.StartTime.ToUniversalTime().Ticks } catch { return "" }
}

function Test-ClientProcessInSnapshot($Snapshot, [int]$ProcessId, [string]$StartTicks) {
    if ($null -eq $Snapshot -or [string]::IsNullOrWhiteSpace($StartTicks)) { return $false }
    $items = @()
    if ($Snapshot -is [hashtable]) {
        if ($Snapshot.ContainsKey("Processes")) { $items = @($Snapshot.Processes) }
    } elseif ($Snapshot.PSObject.Properties.Name -contains "Processes") {
        $items = @($Snapshot.Processes)
    }
    foreach ($it in $items) {
        if ($null -eq $it) { continue }
        $id = 0; $tk = ""
        try { $id = [int]$it.Id } catch { continue }
        try { $tk = [string]$it.StartTicks } catch { continue }
        if ($id -eq $ProcessId -and (Test-StrEq $tk $StartTicks)) { return $true }
    }
    return $false
}

function Get-ClientProcessSnapshot {
    if ($script:test -and (Get-Variable -Name test -Scope Script -ErrorAction SilentlyContinue)) {
        if ($script:test.ContainsKey("SnapshotInvalid") -and [bool]$script:test.SnapshotInvalid) {
            return @{ Running = $false; Key = ""; Processes = @(); Valid = $false }
        }
        $running = [bool]$script:test.Running
        $key = Get-ClientIdentityKey
        $procs = @()
        if ($running) {
            $procs = @(@{ Id = 1; StartTicks = "1"; MainWindow = $true })
        }
        return @{ Running = $running; Key = $key; Processes = $procs; Valid = $true }
    }
    $all = @()
    try { $all = @(Get-Process -Name $script:procName -ErrorAction SilentlyContinue | Sort-Object Id) }
    catch { return @{ Running = $false; Key = ""; Processes = @(); Valid = $false } }
    if ($all.Count -eq 0) {
        return @{ Running = $false; Key = "not-running"; Processes = @(); Valid = $true }
    }
    $items = New-Object System.Collections.ArrayList
    $keys = New-Object System.Collections.ArrayList
    foreach ($p in $all) {
        $ticks = Get-ProcessStartTicksSafe $p
        if ([string]::IsNullOrWhiteSpace($ticks)) {
            return @{ Running = $true; Key = ""; Processes = @(); Valid = $false }
        }
        $hasWindow = $false
        try { $hasWindow = ($p.MainWindowHandle -ne 0) } catch { $hasWindow = $false }
        [void]$items.Add(@{ Id = [int]$p.Id; StartTicks = $ticks; MainWindow = $hasWindow })
        [void]$keys.Add([string]$p.Id + ":" + $ticks)
    }
    $key = ([string]$script:procName + "|" + (@($keys.ToArray()) -join ","))
    return @{ Running = $true; Key = $key; Processes = $items.ToArray(); Valid = $true }
}

function Get-LiteGatewayCurrentModeLive {
    try {
        if (-not (Test-Path -LiteralPath $cfg)) { return "" }
        return Get-LiteGatewayCurrentModeFromText ([IO.File]::ReadAllText($cfg))
    } catch { return "" }
}

$script:liteGatewayOffline = $false
$script:liteGatewayOfflineReason = ""

# 启动顺序：事务恢复 → 写锁下核对磁盘与网关状态 → 启动/接管/协调已验证网关。只加载已提交代次。
function Initialize-LiteGatewayAtStartup {
    $script:liteGatewayOffline = $false
    $script:liteGatewayOfflineReason = ""
    try {
        $prefs = Get-UiPrefs
        if (-not [bool]$prefs.autoStartGateways) {
            Write-TrayLog "[gateway] 已关闭“启动时自动启动网关”，跳过启动阶段自动拉起 Codex 网关。"
            return $null
        }
    } catch { }
    if ($script:writeBlocked -or ($script:pendingFile -and (Test-Path -LiteralPath $script:pendingFile))) {
        $script:liteGatewayOffline = $true
        $script:liteGatewayOfflineReason = if ($script:writeBlockedReason) { "写入已暂停，未启动网关" } else { "存在未完成事务，未启动网关" }
        Write-TrayLog ("[warn] 网关未启动：" + $script:liteGatewayOfflineReason)
        return $null
    }
    $lastErr = "网关未就绪"
    for ($attempt = 1; $attempt -le 2; $attempt++) {
        try {
            $r = Sync-LiteGatewayRuntimeState
            if ([bool]$r.Ok) {
                $script:liteGatewayOffline = $false
                $script:liteGatewayOfflineReason = ""
                if (-not $r.Started -and -not $r.Adopted) { return $null }
                Write-TrayLog ("[gateway] " + $(if ($r.Adopted) { "已接管" } else { "已启动" }) + " pid=" + [int]$r.Pid + " generation=" + [int]$r.Generation)
                return $r
            }
            $lastErr = [string]$r.Error
            if ([bool]$r.Blocked) { break }
        } catch {
            $lastErr = [string]$_.Exception.Message
        }
        if ($lastErr -match "端口 .* 已被占用|已有网关进程|找不到可启动的网关程序|受保护凭据存储|缺少网关|写入已暂停|控制管道|身份|所属用户|旧版网关|冻结|未完成事务|config\.toml") { break }
        if ($attempt -lt 2) { Start-Sleep -Milliseconds 500 }
    }
    $script:liteGatewayOffline = $true
    $script:liteGatewayOfflineReason = "网关状态未确认"
    Write-TrayLog ("[warn] 启动网关失败：" + (Get-SafeWorkerReasonText $lastErr))
    return @{ Ok = $false; Started = $false; Adopted = $false; Pid = 0; Generation = 0; Error = $lastErr }
}

# 上次保存/切换如果中途退出，会留下 .tray-pending.json。必须在读取提供商和目录之前处理，
# 否则菜单会拿半写状态去渲染。恢复需要改 config.toml 而客户端正在运行时，先暂停写入。
$script:writeBlocked = $false
$script:writeBlockedReason = ""
try {
    $rec = Invoke-PendingRecovery (Test-ClientRunning)
    if ($rec.Blocked) {
        $script:writeBlocked = $true
        $script:writeBlockedReason = $rec.Reason
        Write-TrayLog ("[warn] " + $rec.Reason)
    } elseif ($rec.Recovered) {
        Write-TrayLog "[recover] 已处理上次中断的写入"
    }
} catch {
    $script:writeBlocked = $true
    $script:writeBlockedReason = $_.Exception.Message
    Write-TrayLog ("[error] 启动恢复失败：" + $_.Exception.Message)
}

if (-not $script:test) {
    try { $null = New-LiteGatewayPreReleaseBackup } catch { Write-TrayLog ("[warn] 发布前备份失败：" + $_.Exception.Message) }
}

# 顶层键只存在于第一个 [表头] 之前；后面的表里可能有同名键，不能误伤
function Get-TopLevelText([string]$text) {
    $m = [regex]::Match($text, '(?m)^[ \t]*\[')
    if ($m.Success) { return $text.Substring(0, $m.Index) }
    return $text
}

function Get-TopLevelValue([string]$text, [string]$key) {
    $head = Get-TopLevelText $text
    $m = [regex]::Match($head, '(?m)^[ \t]*' + [regex]::Escape($key) + '[ \t]*=[ \t]*"((?:[^"\\]|\\.)*)"')
    if ($m.Success) { return $m.Groups[1].Value }
    return $null
}


function Get-CfgValue([string]$key) {
    $v = Get-TopLevelValue ([IO.File]::ReadAllText($cfg)) $key
    if ($null -eq $v) { return "?" }
    return $v
}

# 只替换顶层那唯一一行；0 处或 2 处都直接拒绝，不做猜测
function Set-TopLevelValue([string]$text, [string]$key, [string]$value) {
    $m = [regex]::Match($text, '(?m)^[ \t]*\[')
    $head = if ($m.Success) { $text.Substring(0, $m.Index) } else { $text }
    $tail = if ($m.Success) { $text.Substring($m.Index) }    else { "" }

    $pat = '(?m)^([ \t]*)' + [regex]::Escape($key) + '[ \t]*=[ \t]*"[^"]*"'
    $ms = [regex]::Matches($head, $pat)
    if ($ms.Count -eq 0) {
        throw ("config.toml 顶层找不到 " + $key + ' = "..."，未做任何改动')
    }
    if ($ms.Count -gt 1) {
        throw ("config.toml 顶层 " + $key + " 出现 " + $ms.Count + " 次，不敢猜，未做任何改动")
    }
    $head = [regex]::Replace($head, $pat, ('${1}' + $key + ' = "' + $value + '"'))
    return $head + $tail
}

function Test-TopLevelValue([string]$text, [string]$key, [string]$value) {
    $head = Get-TopLevelText $text
    $pat = '(?m)^[ \t]*' + [regex]::Escape($key) + '[ \t]*=[ \t]*"' + [regex]::Escape($value) + '"'
    return [regex]::IsMatch($head, $pat)
}

# GetNewClosure() 会创建独立动态模块，闭包内执行的函数看不到主线程或工作线程的
# $script: 变量；合并脚本/全局作用域，并保留默认内置值，避免闭包回读时误判缺段。
function Get-BuiltinProviderIds {
    $ids = New-Object System.Collections.ArrayList
    foreach ($candidate in @($script:builtinProviders, $global:builtinProviders)) {
        foreach ($p in @($candidate)) {
            if ($null -eq $p) { continue }
            $id = [string]$p
            if (-not $id) { continue }
            if (-not ($ids -contains $id)) { [void]$ids.Add($id) }
        }
    }
    if ($ids.Count -eq 0) { [void]$ids.Add("openai") }
    return $ids.ToArray()
}

function Test-ProviderSection([string]$text, [string]$provider) {
    if ((Get-BuiltinProviderIds) -contains $provider) { return $true }
    return [regex]::IsMatch($text, '(?m)^[ \t]*\[model_providers\.' + [regex]::Escape($provider) + '[ \t]*\]')
}

function Get-ObjProp($obj, [string]$name) {
    if ($null -eq $obj) { return $null }
    if ($obj -is [System.Collections.IDictionary]) {
        foreach ($k in @($obj.Keys)) {
            if ([string]$k -eq $name) { return $obj[$k] }
        }
        return $null
    }
    $p = $obj.PSObject.Properties[$name]
    if ($p) { return $p.Value }
    return $null
}

function Split-TomlKeyPath([string]$keyText) {
    $textKey = ([string]$keyText).Trim()
    if ([string]::IsNullOrWhiteSpace($textKey)) { return $null }
    $segments = New-Object System.Collections.ArrayList
    $sb = New-Object System.Text.StringBuilder
    $inDouble = $false; $inSingle = $false; $escaped = $false
    $flush = {
        $raw = $sb.ToString().Trim()
        [void]$sb.Clear()
        if ($raw.Length -eq 0) { return $null }
        if ($raw.StartsWith('"') -and $raw.EndsWith('"') -and $raw.Length -ge 2) {
            $inner = $raw.Substring(1, $raw.Length - 2)
            try {
                $out = [regex]::Replace($inner, '\\(["\\])', '$1')
                [void]$segments.Add($out)
                return $true
            } catch { return $null }
        }
        if ($raw.StartsWith("'") -and $raw.EndsWith("'") -and $raw.Length -ge 2) {
            [void]$segments.Add($raw.Substring(1, $raw.Length - 2))
            return $true
        }
        if ($raw -notmatch '^[A-Za-z0-9_-]+$') { return $null }
        [void]$segments.Add($raw)
        return $true
    }
    for ($i = 0; $i -lt $textKey.Length; $i++) {
        $c = $textKey[$i]
        if ($inDouble) {
            [void]$sb.Append($c)
            if ($escaped) { $escaped = $false }
            elseif ($c -eq '\') { $escaped = $true }
            elseif ($c -eq '"') { $inDouble = $false }
            continue
        }
        if ($inSingle) {
            [void]$sb.Append($c)
            if ($c -eq "'") { $inSingle = $false }
            continue
        }
        if ($c -eq '"') { [void]$sb.Append($c); $inDouble = $true; continue }
        if ($c -eq "'") { [void]$sb.Append($c); $inSingle = $true; continue }
        if ($c -eq '.') {
            if (-not (& $flush)) { return $null }
            continue
        }
        [void]$sb.Append($c)
    }
    if ($inDouble -or $inSingle) { return $null }
    if (-not (& $flush)) { return $null }
    return $segments.ToArray()
}

function ConvertFrom-TomlValueText([string]$raw) {
    $s = ([string]$raw).Trim()
    $inDouble = $false; $inSingle = $false; $escaped = $false
    for ($i = 0; $i -lt $s.Length; $i++) {
        $c = $s[$i]
        if ($inDouble) {
            if ($escaped) { $escaped = $false }
            elseif ($c -eq '\') { $escaped = $true }
            elseif ($c -eq '"') { $inDouble = $false }
            continue
        }
        if ($inSingle) {
            if ($c -eq "'") { $inSingle = $false }
            continue
        }
        if ($c -eq '"') { $inDouble = $true; continue }
        if ($c -eq "'") { $inSingle = $true; continue }
        if ($c -eq '#') { return $s.Substring(0, $i).Trim() }
    }
    return $s.Trim()
}

function Get-TomlAssignments([string]$body) {
    $list = New-Object System.Collections.ArrayList
    $lines = ([string]$body) -split "`r?`n"
    foreach ($line in $lines) {
        $s = $line.Trim()
        if ($s.Length -eq 0 -or $s.StartsWith('#')) { continue }
        $eq = -1
        $inDouble = $false; $inSingle = $false; $escaped = $false
        for ($i = 0; $i -lt $s.Length; $i++) {
            $c = $s[$i]
            if ($inDouble) {
                if ($escaped) { $escaped = $false }
                elseif ($c -eq '\') { $escaped = $true }
                elseif ($c -eq '"') { $inDouble = $false }
                continue
            }
            if ($inSingle) {
                if ($c -eq "'") { $inSingle = $false }
                continue
            }
            if ($c -eq '"') { $inDouble = $true; continue }
            if ($c -eq "'") { $inSingle = $true; continue }
            if ($c -eq '=') { $eq = $i; break }
            if ($c -eq '#') { break }
        }
        if ($eq -lt 0) { continue }
        $left = $s.Substring(0, $eq).Trim()
        $right = $s.Substring($eq + 1).Trim()
        $segs = @(Split-TomlKeyPath $left)
        $raw = ConvertFrom-TomlValueText $right
        if ($segs.Count -eq 0) {
            [void]$list.Add(@{ KeyPath = $left; Segments = @($left); RawValue = $raw; InvalidKey = $true })
            continue
        }
        [void]$list.Add(@{ KeyPath = ($segs -join "."); Segments = @($segs); RawValue = $raw; InvalidKey = $false })
    }
    return $list.ToArray()
}

function Test-AuthRelatedSegment([string]$seg) {
    $s = ([string]$seg).Trim().ToLowerInvariant()
    if ($s -eq "auth" -or $s.StartsWith("auth_")) { return $true }
    if ($s -eq "requires_openai_auth" -or $s -eq "env_key" -or $s -eq "experimental_bearer_token") { return $true }
    if ($s.Contains("openai_auth") -or $s.Contains("bearer_token") -or $s -eq "api_key") { return $true }
    return $false
}

function ConvertFrom-TomlScalar([string]$raw) {
    $s = ([string]$raw).Trim()
    if ($s.Length -ge 2 -and $s.StartsWith('"') -and $s.EndsWith('"')) {
        return [regex]::Replace($s.Substring(1, $s.Length - 2), '\\(.)', '$1')
    }
    if ($s.Length -ge 2 -and $s.StartsWith("'") -and $s.EndsWith("'")) {
        return $s.Substring(1, $s.Length - 2)
    }
    return $s
}

function Test-ObjHasProp($obj, [string]$name) {
    if ($null -eq $obj) { return $false }
    if ($obj -is [System.Collections.IDictionary]) { return $obj.Contains($name) }
    return ($null -ne $obj.PSObject.Properties[$name])
}

function Add-EffectiveAuthProblems($effectiveConfig, [string]$provider, $problems) {
    if (-not $effectiveConfig) { return }
    $providers = Get-ObjProp $effectiveConfig "model_providers"
    if (-not $providers) { return }
    $pObj = Get-ObjProp $providers $provider
    if (-not $pObj) { return }
    if (Test-ObjHasProp $pObj "requires_openai_auth") {
        $val = Get-ObjProp $pObj "requires_openai_auth"
        if ($val -is [bool]) {
            if ($val) {
                [void]$problems.Add("有效配置中 [model_providers.$provider] 的 requires_openai_auth 为 true，可能向第三方发送 OpenAI 凭据")
            }
        } else {
            [void]$problems.Add("有效配置中 [model_providers.$provider] 的 requires_openai_auth 无法识别为布尔量")
        }
    }
    if (Test-ObjHasProp $pObj "auth") {
        [void]$problems.Add("有效配置中 [model_providers.$provider] 含内联 auth 配置，无法确认不会使用 OpenAI 凭据")
    }
    $token = Get-ObjProp $pObj "experimental_bearer_token"
    $envKey = Get-ObjProp $pObj "env_key"
    if ($token -and $envKey) {
        [void]$problems.Add("有效配置中 [model_providers.$provider] 同时存在 experimental_bearer_token 与 env_key，认证来源冲突")
    }
}

function Test-ProviderAuthPolicy([string]$text, [string]$provider, $effectiveConfig = $null) {
    $problems = New-Object System.Collections.ArrayList
    if ([string]::IsNullOrWhiteSpace($provider)) {
        return @{ Ok = $true; Problems = @() }
    }
    $builtinIds = @(Get-BuiltinProviderIds)
    if ([string]::IsNullOrWhiteSpace($text)) {
        if ($builtinIds -notcontains $provider) { Add-EffectiveAuthProblems $effectiveConfig $provider $problems }
        return @{ Ok = ($problems.Count -eq 0); Problems = @($problems | Select-Object -Unique) }
    }
    if ($builtinIds -contains $provider) {
        $head = Get-TopLevelText $text
        $globalChecks = @{
            forced_login_method = "chatgpt"
            preferred_auth_method = "chatgpt"
        }
        $assignments = @(Get-TomlAssignments $head)
        foreach ($key in $globalChecks.Keys) {
            $matched = @($assignments | Where-Object { (-not $_.InvalidKey) -and @($_.Segments).Count -eq 1 -and ([string]($_.Segments[0])) -eq $key })
            if ($matched.Count -gt 1) {
                [void]$problems.Add("config.toml 顶层 $key 重复声明")
                continue
            }
            if ($matched.Count -eq 1) {
                $val = ConvertFrom-TomlScalar $matched[0].RawValue
                if (-not (Test-StrEq $val $globalChecks[$key])) {
                    [void]$problems.Add("全局登录限制字段 $key 不是 chatgpt，未切换以免改用 API Key 登录")
                }
            }
        }
        if ($effectiveConfig) {
            foreach ($key in @("forced_login_method", "preferred_auth_method")) {
                if (Test-ObjHasProp $effectiveConfig $key) {
                    $val = [string](Get-ObjProp $effectiveConfig $key)
                    if ($val -and -not (Test-StrEq $val "chatgpt")) {
                        [void]$problems.Add("有效配置中的 $key 不是 chatgpt，未切换以免改用 API Key 登录")
                    }
                }
            }
        }
        return @{ Ok = ($problems.Count -eq 0); Problems = @($problems | Select-Object -Unique) }
    }

    $count = Get-ProviderSectionCount $text $provider
    if ($count -gt 1) {
        [void]$problems.Add("[model_providers.$provider] 重复声明 $count 次，无法确认认证归属")
        return @{ Ok = $false; Problems = @($problems | Select-Object -Unique) }
    }
    if ($count -eq 0) {
        Add-EffectiveAuthProblems $effectiveConfig $provider $problems
        return @{ Ok = ($problems.Count -eq 0); Problems = @($problems | Select-Object -Unique) }
    }
    $body = Get-ProviderSectionBody $text $provider
    if ($null -eq $body) {
        Add-EffectiveAuthProblems $effectiveConfig $provider $problems
        return @{ Ok = ($problems.Count -eq 0); Problems = @($problems | Select-Object -Unique) }
    }

    $sections = @(Get-ConfigSections $text)
    $baseName = "model_providers." + $provider
    foreach ($sec in $sections) {
        $nm = [string]$sec.Name
        if ($nm.StartsWith($baseName + ".", [StringComparison]::Ordinal)) {
            $rest = $nm.Substring($baseName.Length + 1)
            $subSegs = @(Split-TomlKeyPath $rest)
            $firstSeg = if ($subSegs.Count -gt 0) { [string]($subSegs[0]) } else { (($rest -split '\.')[0]).Trim('"', "'") }
            if (Test-AuthRelatedSegment $firstSeg) {
                [void]$problems.Add("[model_providers.$provider] 含认证相关子表 [model_providers.$provider.$rest]，无法确认不会使用 OpenAI 凭据")
            }
        }
    }

    $assignments = @(Get-TomlAssignments $body)
    $byExact = @{}
    foreach ($a in $assignments) {
        if ($a.InvalidKey) {
            [void]$problems.Add("[model_providers.$provider] 含无法解析的配置键 $($a.KeyPath)，无法确认认证来源")
            continue
        }
        $segs = @($a.Segments)
        $firstSeg = if ($segs.Count -gt 0) { [string]($segs[0]) } else { "" }
        $keyPath = [string]$a.KeyPath
        if (Test-AuthRelatedSegment $firstSeg) {
            if ($firstSeg -eq "auth" -or $firstSeg.StartsWith("auth`.")) {
                [void]$problems.Add("[model_providers.$provider] 含内联或点分 auth 配置（$keyPath），无法确认不会使用 OpenAI 凭据")
            } elseif ($keyPath -ne "requires_openai_auth" -and $keyPath -ne "experimental_bearer_token" -and $keyPath -ne "env_key") {
                [void]$problems.Add("[model_providers.$provider] 含无法确认的认证相关键 $keyPath")
            }
        }
        if ($byExact.ContainsKey($keyPath)) { $byExact[$keyPath] = [int]($byExact[$keyPath]) + 1 }
        else { $byExact[$keyPath] = 1 }
    }
    foreach ($keyName in @("requires_openai_auth", "experimental_bearer_token", "env_key")) {
        if ($byExact.ContainsKey($keyName) -and [int]($byExact[$keyName]) -gt 1) {
            [void]$problems.Add("[model_providers.$provider] 的 $keyName 重复声明")
        }
    }

    $authValues = @($assignments | Where-Object { (-not $_.InvalidKey) -and @($_.Segments).Count -eq 1 -and ([string]($_.Segments[0])) -eq "requires_openai_auth" })
    foreach ($a in $authValues) {
        $v = ([string]$a.RawValue).Trim()
        if ($v -ceq "true") {
            [void]$problems.Add("[model_providers.$provider] 设置了 requires_openai_auth = true，可能向第三方发送 OpenAI 凭据")
        } elseif ($v -cne "false") {
            [void]$problems.Add("[model_providers.$provider] 的 requires_openai_auth 无法识别为 TOML 布尔量")
        }
    }

    $tokenCount = @($assignments | Where-Object { (-not $_.InvalidKey) -and @($_.Segments).Count -eq 1 -and ([string]($_.Segments[0])) -eq "experimental_bearer_token" }).Count
    $envCount = @($assignments | Where-Object { (-not $_.InvalidKey) -and @($_.Segments).Count -eq 1 -and ([string]($_.Segments[0])) -eq "env_key" }).Count
    if ($tokenCount -gt 0 -and $envCount -gt 0) {
        [void]$problems.Add("[model_providers.$provider] 同时配置了 experimental_bearer_token 与 env_key，认证来源冲突")
    }
    Add-EffectiveAuthProblems $effectiveConfig $provider $problems

    return @{ Ok = ($problems.Count -eq 0); Problems = @($problems | Select-Object -Unique) }
}

# 目录不可用或没有这个 slug 时返回 false（宁可拦下来，也不给假成功）。
# 真正的归属判定在 Test-ModelAllowed 里，这里只做名词性检查。
function Test-CatalogSlug([string]$slug) {
    $cs = Get-CatalogState
    if ($cs.Status -ne "ok") { return $false }
    return $cs.Entries.ContainsKey($slug)
}

function Get-CodexProcessCandidates {
    try { return @(Get-Process -Name $script:procName -ErrorAction SilentlyContinue) }
    catch { throw "CLIENT_UNVERIFIED" }
}

function Close-CodexProcessWindow($proc) {
    if ($null -eq $proc) { throw "CLIENT_UNVERIFIED" }
    try { [void]$proc.CloseMainWindow() } catch { throw "CLIENT_UNVERIFIED" }
}

function Stop-CodexProcessInstance($proc) {
    if ($null -eq $proc) { throw "CLIENT_UNVERIFIED" }
    try { $proc.Kill() } catch { throw "CLIENT_UNVERIFIED" }
}

# 温和关闭：只对持有主窗口的进程发关闭请求，等它自己退出；超时、无主窗口、身份不可核验或出现新实例时安全取消，绝不强杀。
# 始终绑定进程快照（未传入时先抓取当前快照），只操作同一 PID + 启动时间的已绑定进程实例。
function Stop-Codex($ApprovedSnapshot = $null) {
    if ($null -eq $ApprovedSnapshot) {
        $snap = $null
        try { $snap = Get-ClientProcessSnapshot } catch { $snap = $null }
        if ($null -eq $snap -or -not [bool]$snap.Valid) { throw "CLIENT_UNVERIFIED" }
        if (-not [bool]$snap.Running) { return 0 }
        $ApprovedSnapshot = $snap
    }

    $sw = [Diagnostics.Stopwatch]::StartNew()
    $getProcs = { @(Get-CodexProcessCandidates) }
    $classify = {
        param($list)
        $approved = New-Object System.Collections.ArrayList
        $hasNew = $false
        $unverified = $false
        foreach ($p in @($list)) {
            if (-not $p) { continue }
            $ticks = Get-ProcessStartTicksSafe $p
            if ([string]::IsNullOrWhiteSpace($ticks)) { $unverified = $true; continue }
            if (Test-ClientProcessInSnapshot $ApprovedSnapshot ([int]$p.Id) $ticks) {
                [void]$approved.Add($p)
            } else {
                $hasNew = $true
            }
        }
        return @{ Approved = @($approved.ToArray()); HasNew = $hasNew; Unverified = $unverified }
    }
    $first = & $classify (& $getProcs)
    if ($first.Unverified) { throw "CLIENT_UNVERIFIED" }
    if ($first.HasNew) { throw "CLIENT_REPLACED" }
    if ($first.Approved.Count -eq 0) { throw "CLIENT_EXITED" }

    $wins = @($first.Approved | Where-Object { try { $_.MainWindowHandle -ne 0 } catch { $false } })
    if ($wins.Count -gt 0) {
        foreach ($w in $wins) {
            $ticks = Get-ProcessStartTicksSafe $w
            if ([string]::IsNullOrWhiteSpace($ticks)) { throw "CLIENT_UNVERIFIED" }
            if (-not (Test-ClientProcessInSnapshot $ApprovedSnapshot ([int]$w.Id) $ticks)) { throw "CLIENT_REPLACED" }
            Close-CodexProcessWindow $w
        }
        while ($sw.Elapsed.TotalSeconds -lt 12) {
            Start-Sleep -Milliseconds 300
            $cur = & $classify (& $getProcs)
            if ($cur.Unverified) { throw "CLIENT_UNVERIFIED" }
            if ($cur.HasNew) { throw "CLIENT_REPLACED" }
            if ($cur.Approved.Count -eq 0) { break }
        }
    } else {
        Write-TrayLog ("[warn] " + $script:procName + " 没有主窗口可温和关闭，取消切换")
        throw "CLIENT_TIMEOUT"
    }

    $leftInfo = & $classify (& $getProcs)
    if ($leftInfo.Unverified) { throw "CLIENT_UNVERIFIED" }
    if ($leftInfo.HasNew) { throw "CLIENT_REPLACED" }
    if ($leftInfo.Approved.Count -gt 0) {
        Write-TrayLog '[warn] Codex 温和关闭超时，取消切换并保留进程。'
        throw "CLIENT_TIMEOUT"
    }
    $afterInfo = & $classify (& $getProcs)
    if ($afterInfo.Unverified) { throw "CLIENT_UNVERIFIED" }
    if ($afterInfo.HasNew) { throw "CLIENT_REPLACED" }
    return [int]$sw.Elapsed.TotalSeconds
}

function Start-Codex {
    if ((Get-LiteGatewayCurrentModeLive) -eq (Get-LiteGatewayModeApiId)) {
        $gw = Sync-LiteGatewayRuntimeState
        if (-not [bool]$gw.Ok) {
            throw ("网关离线，未启动 Codex：" + [string]$gw.Error)
        }
    }
    Start-Process $appId
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt 8) {
        Start-Sleep -Milliseconds 300
        if (@(Get-Process -Name $script:procName -ErrorAction SilentlyContinue).Count -gt 0) {
            return $true
        }
    }
    return $false
}

function Send-CodexBridgeLine($bridge, [string]$json) {
    if (-not $bridge -or -not $bridge.StdIn) { throw "RPC_CLOSED" }
    try {
        $bridge.StdIn.WriteLine($json)
        $bridge.StdIn.Flush()
    } catch {
        throw "RPC_CLOSED"
    }
}

function Read-CodexBridgeResponse($bridge, [int]$id, [int]$timeoutMs) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $remain = $timeoutMs - [int]$sw.ElapsedMilliseconds
        if ($remain -le 0) { throw "RPC_TIMEOUT" }
        $task = $bridge.StdOut.ReadLineAsync()
        try {
            if (-not $task.Wait($remain)) { throw "RPC_TIMEOUT" }
        } catch {
            if ($_.Exception.Message -eq "RPC_TIMEOUT") { throw "RPC_TIMEOUT" }
            throw "RPC_CLOSED"
        }
        $line = $task.Result
        if ($null -eq $line) { throw "RPC_CLOSED" }
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $obj = $null
        try { $obj = $line | ConvertFrom-Json } catch { continue }
        if ($null -eq $obj) { continue }
        if (-not ($obj.PSObject.Properties.Name -contains "id")) { continue }
        if ([string]$obj.id -ne [string]$id) { continue }
        if ($obj.PSObject.Properties.Name -contains "error" -and $obj.error) {
            $code = "error"
            try { if ($obj.error.PSObject.Properties.Name -contains "code" -and $obj.error.code) { $code = [string]$obj.error.code } } catch { }
            throw ("RPC_ERROR:" + $code)
        }
        if ($obj.PSObject.Properties.Name -contains "result") { return $obj.result }
        return $null
    }
}

function Invoke-CodexRpc($bridge, [string]$method, $params = @{}, [int]$timeoutMs = 3000) {
    if (-not $bridge) { throw "RPC_UNAVAILABLE" }
    if ($timeoutMs -le 0) { $timeoutMs = 3000 }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $bridge.NextId = [int]$bridge.NextId + 1
    $id = [int]$bridge.NextId
    $req = [ordered]@{ id = $id; method = $method; params = $params }
    $json = $req | ConvertTo-Json -Depth 10 -Compress
    try {
        Send-CodexBridgeLine $bridge $json
        $result = Read-CodexBridgeResponse $bridge $id $timeoutMs
        Write-TrayLog ("[rpc] " + $method + " " + [int]$sw.ElapsedMilliseconds + "ms ok")
        return $result
    } catch {
        $err = [string]$_.Exception.Message
        if ($err -notmatch '^RPC_') { $err = "RPC_CLOSED" }
        Write-TrayLog ("[rpc] " + $method + " " + [int]$sw.ElapsedMilliseconds + "ms " + $err)
        throw $err
    }
}

function Send-CodexBridgeNotification($bridge, [string]$method, $params = @{}) {
    $note = [ordered]@{ method = $method; params = $params }
    Send-CodexBridgeLine $bridge ($note | ConvertTo-Json -Depth 10 -Compress)
}

function Open-CodexBridge([int]$timeoutMs = 3000) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $proc = $null
    $stdin = $null
    $script:lastBridgeFailure = $null
    $sock = Join-Path $script:codexRoot "app-server-control\app-server-control.sock"
    try {
        $cli = Resolve-CodexCli
        if (-not $cli) {
            $script:lastBridgeFailure = @{ Kind = "CapabilityUnavailable"; Code = "NoCli" }
            Write-TrayLog ("[bridge] open failed " + [int]$sw.ElapsedMilliseconds + "ms RPC_UNAVAILABLE")
            return $null
        }
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $cli
        $psi.Arguments = "app-server proxy"
        if (Test-Path -LiteralPath $sock) {
            $psi.Arguments = $psi.Arguments + ' --sock "' + $sock + '"'
        }
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        $psi.StandardOutputEncoding = $utf8
        $psi.StandardErrorEncoding = $utf8

        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        if (-not $proc.Start()) {
            $script:lastBridgeFailure = @{ Kind = "CapabilityUnavailable"; Code = "ProxyStartFailed" }
            Write-TrayLog ("[bridge] open failed " + [int]$sw.ElapsedMilliseconds + "ms RPC_UNAVAILABLE")
            return $null
        }
        $stdin = New-Object System.IO.StreamWriter($proc.StandardInput.BaseStream, $utf8)
        $stdin.AutoFlush = $true
        $stdin.NewLine = "`n"
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        $bridge = @{
            Process = $proc
            StdIn = $stdin
            StdOut = $proc.StandardOutput
            StdErrTask = $stderrTask
            NextId = 0
            SockPath = $sock
            CliPath = $cli
        }
        $null = Invoke-CodexRpc $bridge "initialize" @{
            clientInfo = @{
                name = "swopway"
                title = "SwopWay"
                version = "0.1.0"
            }
        } $timeoutMs
        Send-CodexBridgeNotification $bridge "initialized" @{}
        Write-TrayLog ("[bridge] open " + [int]$sw.ElapsedMilliseconds + "ms ok")
        return $bridge
    } catch {
        $err = [string]$_.Exception.Message
        if ($err -notmatch '^RPC_') { $err = "RPC_CLOSED" }
        if ($err -eq "RPC_TIMEOUT") {
            $script:lastBridgeFailure = @{ Kind = "Retryable"; Code = "HandshakeTimeout" }
        } elseif (-not (Test-Path -LiteralPath $sock)) {
            $script:lastBridgeFailure = @{ Kind = "CapabilityUnavailable"; Code = "EndpointUnavailable" }
        } else {
            $script:lastBridgeFailure = @{ Kind = "Retryable"; Code = "ProxyClosed" }
        }
        Write-TrayLog ("[bridge] open failed " + [int]$sw.ElapsedMilliseconds + "ms " + $err)
        if ($stdin) { try { $stdin.Dispose() } catch { } }
        if ($proc) {
            try { if (-not $proc.HasExited) { $proc.Kill() } } catch { }
            try { $proc.Dispose() } catch { }
        }
        return $null
    }
}

function Close-CodexBridge($bridge) {
    if (-not $bridge) { return }
    try { if ($bridge.StdIn) { $bridge.StdIn.Dispose() } } catch { }
    $proc = $null
    if ($bridge.PSObject.Properties.Name -contains "Process") { $proc = $bridge.Process }
    if ($proc) {
        try { if (-not $proc.HasExited) { [void]$proc.WaitForExit(300) } } catch { }
        try { if (-not $proc.HasExited) { $proc.Kill() } } catch { }
    }
    try { if ($bridge.StdOut) { $bridge.StdOut.Dispose() } } catch { }
    if ($proc) { try { $proc.Dispose() } catch { } }
}

function Get-CodexAccountSummary($bridge) {
    # 只返回账号类型，不保留或记录账号标识
    try {
        $r = Invoke-CodexRpc $bridge "account/read" @{ refreshToken = $false } 3000
        $type = "none"
        $acct = Get-ObjProp $r "account"
        if ($acct) {
            $rawType = Get-ObjProp $acct "type"
            if ($rawType) { $type = [string]$rawType } else { $type = "unknown" }
        }
        return @{ Ok = $true; Type = $type }
    } catch {
        return @{ Ok = $false; Type = "unknown" }
    }
}

# 每家 provider 上一次用的模型。菜单项语义是“切到这家”，不是“切到这个模型”：
# 切回某家时沿用它上次那个模型，只有没记录（首次）才用 $models 里的预设。
function Get-LastModels {
    $h = @{}
    try {
        if (Test-Path -LiteralPath $lastModelFile) {
            $j = Get-Content -LiteralPath $lastModelFile -Raw | ConvertFrom-Json
            foreach ($p in $j.PSObject.Properties) {
                if ($p.Value) { $h[[string]$p.Name] = [string]$p.Value }
            }
        }
    } catch {
        # last-model-read 是测试用的固定标记，别改
        Write-TrayLog ("[warn] last-model-read 读取上次模型记录失败，按无记录处理：" + $_.Exception.Message)
    }
    return $h
}

function Save-LastModels($h) {
    try {
        $json = if ($h.Count -gt 0) { $h | ConvertTo-Json -Compress } else { "{}" }
        # 辅助状态也走同一套原子写入；失败只影响「记住上次模型」，不影响主配置
        Write-TextAtomicFile $lastModelFile $json
    } catch {
        # last-model-write 是测试用的固定标记，别改
        Write-TrayLog ("[warn] last-model-write 写上次模型记录失败，主配置不受影响：" + $_.Exception.Message)
        try {
            $script:ni.ShowBalloonTip(3000, $script:appName,
                "已切换，但上次模型记录没写进去", [Windows.Forms.ToolTipIcon]::None)
        } catch { }
    }
}

# 切换的非界面部分：测试直接调用这里，不经过 WinForms。
# 共用的提交前校验；输出旧提供商、旧模型、目标 ID/模型与同一份文件快照。
function Get-SwitchPlan([string]$label) {
    if ($script:writeBlocked) { throw ("写入已暂停：" + $script:writeBlockedReason) }
    $pstate = Get-ProviderDocumentState
    if ($pstate.Status -eq "invalid") { throw $pstate.Reason }
    $cstate = Get-CatalogState
    if ($cstate.Status -ne "ok") { throw $cstate.Reason }

    $rows = @($pstate.Rows)
    $row = @($rows | Where-Object { [string]$_.Label -eq $label }) | Select-Object -First 1
    if (-not $row) { throw ("未知菜单项：" + $label) }

    $last = Get-LastModels
    $ownership = New-ModelOwnership $rows
    $provider = [string]$row.Provider

    $cfgSnapEarly = Get-FileSnapshot $cfg
    if (-not $cfgSnapEarly.Existed) { throw "找不到 config.toml" }
    $orig = [string]$cfgSnapEarly.Text
    $curProv = Get-TopLevelValue $orig "model_provider"
    $curModel = Get-TopLevelValue $orig "model"
    $null = Set-TopLevelValue $orig "model" ([string]$curModel)
    $null = Set-TopLevelValue $orig "model_provider" ([string]$curProv)

    $auth = Test-ProviderAuthPolicy $orig $provider
    if (-not $auth.Ok) { throw (@($auth.Problems) -join "；") }

    $plan = @{
        Label = $label
        Provider = $provider
        Row = $row
        Rows = $rows
        Last = $last
        Ownership = $ownership
        CatalogState = $cstate
        ConfigSnapshot = $cfgSnapEarly
        OldText = $orig
        CurrentProvider = $curProv
        CurrentModel = $curModel
        TargetModel = $null
        NewText = $null
        RecordLeave = $false
        AlreadyCurrent = $false
        NoChange = $false
    }

    if (Test-StrEq $curProv $provider) {
        $curCheck = Test-ModelAllowed $provider $curModel $row $ownership $cstate
        if ($curCheck.Ok) {
            $plan.TargetModel = $curModel
            $plan.NewText = $orig
            $plan.AlreadyCurrent = $true
            return $plan
        }
    }

    $resolved = Resolve-ProviderModel $row $last $ownership $cstate
    if (@($resolved.Problems).Count -gt 0) { throw (@($resolved.Problems) -join "；") }
    $targetModel = [string]$resolved.Model
    $plan.TargetModel = $targetModel

    $new = Set-TopLevelValue $orig "model" $targetModel
    $new = Set-TopLevelValue $new "model_provider" $provider
    if (-not (Test-ProviderSection $new $provider)) {
        throw ("config.toml 里缺少 [model_providers." + $provider + "] 段，未做任何改动")
    }
    $plan.NewText = $new

    if ($curProv -and $curModel) {
        $curRow = @($rows | Where-Object { [string]$_.Provider -eq $curProv }) | Select-Object -First 1
        if ($curRow) {
            $chk = Test-ModelAllowed $curProv $curModel $curRow $ownership $cstate
            if ($chk.Ok) { $plan.RecordLeave = $true }
        }
    }
    if (Test-StrEq $new $orig) { $plan.NoChange = $true }
    return $plan
}

function Get-CodexPackageVersion {
    if ($script:hotTestData -and $script:hotTestData.ContainsKey("PackageVersion")) {
        return [string]$script:hotTestData["PackageVersion"]
    }
    try {
        $pkg = @(Get-AppxPackage -Name "OpenAI.Codex" -ErrorAction Stop) | Select-Object -First 1
        if ($pkg -and $pkg.Version) { return [string]$pkg.Version }
    } catch { }
    return "unknown"
}

function Get-CodexEndpointPath {
    $sock = Join-Path $script:codexRoot "app-server-control\app-server-control.sock"
    if (Test-Path -LiteralPath $sock) {
        try { return [IO.Path]::GetFullPath($sock).ToLowerInvariant() } catch { return $sock.ToLowerInvariant() }
    }
    return "default:app-server-control.sock"
}

function Get-DesktopProcessIdentity {
    if ($script:hotTestData -and $script:hotTestData.ContainsKey("DesktopPid")) {
        return @{
            Pid = [string]$script:hotTestData["DesktopPid"]
            StartTicks = [string]$script:hotTestData["DesktopStartTicks"]
            Count = [int]$script:hotTestData["DesktopCount"]
            MainDetected = $true
        }
    }
    # 只把持有主窗口的进程当作桌面主进程；无窗口的辅助/子进程不计入归属身份。
    $all = @(Get-Process -Name $script:procName -ErrorAction SilentlyContinue | Sort-Object Id)
    $main = @($all | Where-Object { $_.MainWindowHandle -ne 0 })
    if ($main.Count -eq 0) {
        return @{ Pid = ""; StartTicks = ""; Count = 0; MainDetected = $false; TotalCount = $all.Count }
    }
    $pids = @(); $ticks = @()
    foreach ($p in $main) {
        $pids += [string]$p.Id
        $t = ""
        try { $t = [string]$p.StartTime.ToUniversalTime().Ticks } catch { }
        $ticks += ([string]$p.Id + ":" + $t)
    }
    return @{
        Pid = ($pids -join ",")
        StartTicks = ($ticks -join ",")
        Count = $main.Count
        MainDetected = $true
        TotalCount = $all.Count
    }
}

function Get-ClientIdentityKey {
    if ($script:test -and (Get-Variable -Name test -Scope Script -ErrorAction SilentlyContinue)) {
        if (-not [bool]$script:test.Running) { return "not-running" }
        if ($script:test.ContainsKey("ClientKey") -and [string]$script:test.ClientKey) { return [string]$script:test.ClientKey }
        return "test-client"
    }
    $procs = @(Get-Process -Name $script:procName -ErrorAction SilentlyContinue | Sort-Object Id)
    if ($procs.Count -eq 0) { return "not-running" }
    $parts = @()
    foreach ($p in $procs) {
        $t = ""
        try { $t = [string]$p.StartTime.ToUniversalTime().Ticks } catch { }
        $parts += ([string]$p.Id + ":" + $t)
    }
    return ([string]$script:procName + "|" + ($parts -join ","))
}

function Get-HotCapabilityBinding {
    $id = Get-DesktopProcessIdentity
    $pkg = Get-CodexPackageVersion
    $endpoint = Get-CodexEndpointPath
    $cfgNorm = ""
    try { $cfgNorm = [IO.Path]::GetFullPath($cfg).ToLowerInvariant() } catch { $cfgNorm = [string]$cfg }
    $connMode = "app-server-proxy"
    $key = $pkg + "|" + $connMode + "|" + $endpoint + "|" + $cfgNorm + "|" + [string]$id.Pid + "|" + [string]$id.StartTicks
    return @{
        Pid = [string]$id.Pid
        StartTicks = [string]$id.StartTicks
        Count = [int]$id.Count
        MainDetected = [bool]$id.MainDetected
        PackageVersion = $pkg
        ConnectionMode = $connMode
        Endpoint = $endpoint
        ConfigPath = $cfgNorm
        Key = $key
    }
}

function Get-HotRouteProfilePath {
    return (Join-Path $script:codexRoot ".tray-hot-route-profiles.json")
}

function Save-HotVerifiedRouteProfile($profile) {
    if (-not $profile) { throw "缺少路由验证记录" }
    $pkg = [string](Get-ObjProp $profile "PackageVersion")
    $mode = [string](Get-ObjProp $profile "ConnectionMode")
    $rv = Get-ObjProp $profile "RouteVerified"
    $method = [string](Get-ObjProp $profile "VerifiedMethod")
    if ([string]::IsNullOrWhiteSpace($pkg)) { throw "路由验证记录缺少包版本" }
    if ([string]::IsNullOrWhiteSpace($mode)) { throw "路由验证记录缺少连接方式" }
    if (-not ($rv -is [bool] -and $rv)) { throw "路由验证记录未标记为已验证" }
    if ($method -ne "isolated-desktop-new-session") { throw "路由验证记录缺少隔离桌面新会话实测来源" }
    $path = Get-HotRouteProfilePath
    $doc = @{ version = 1; profiles = @() }
    if (Test-Path -LiteralPath $path) {
        try {
            $raw = [IO.File]::ReadAllText($path)
            $parsed = $raw | ConvertFrom-Json
            $list = New-Object System.Collections.ArrayList
            foreach ($p in @(Get-ObjProp $parsed "profiles")) {
                if ($p) {
                    $pp = [string](Get-ObjProp $p "PackageVersion")
                    $mm = [string](Get-ObjProp $p "ConnectionMode")
                    if ((Test-StrEq $pp $pkg) -and (Test-StrEq $mm $mode)) { continue }
                    [void]$list.Add($p)
                }
            }
            $doc = @{ version = 1; profiles = $list.ToArray() }
        } catch { }
    }
    $entry = [ordered]@{
        packageVersion = $pkg
        connectionMode = $mode
        routeVerified = $true
        verifiedMethod = $method
        verifiedAt = [string](Get-ObjProp $profile "VerifiedAt")
    }
    $profiles = New-Object System.Collections.ArrayList
    foreach ($p in @($doc.profiles)) { [void]$profiles.Add($p) }
    [void]$profiles.Add($entry)
    $outDoc = [ordered]@{ version = 1; profiles = $profiles.ToArray() }
    $json = $outDoc | ConvertTo-Json -Depth 6
    Write-TextAtomicFile $path $json "hot-route"
    return (Refresh-HotVerifiedRouteProfiles)
}

function Refresh-HotVerifiedRouteProfiles {
    $list = New-Object System.Collections.ArrayList
    $path = Get-HotRouteProfilePath
    if ($path -and (Test-Path -LiteralPath $path)) {
        try {
            $parsed = [IO.File]::ReadAllText($path) | ConvertFrom-Json
            foreach ($p in @(Get-ObjProp $parsed "profiles")) {
                if (-not $p) { continue }
                $rv = Get-ObjProp $p "routeVerified"
                if (-not ($rv -is [bool] -and $rv)) { continue }
                if ([string](Get-ObjProp $p "verifiedMethod") -ne "isolated-desktop-new-session") { continue }
                [void]$list.Add(@{
                    PackageVersion = [string](Get-ObjProp $p "packageVersion")
                    ConnectionMode = [string](Get-ObjProp $p "connectionMode")
                    RouteVerified = $true
                    VerifiedMethod = "isolated-desktop-new-session"
                    VerifiedAt = [string](Get-ObjProp $p "verifiedAt")
                })
            }
        } catch {
            Write-TrayLog "[warn] 路由验证记录无法读取，按未验证处理"
        }
    }
    $script:hotVerifiedProfiles = $list.ToArray()
    return $script:hotVerifiedProfiles
}

function Test-HotVerifiedRoute($binding) {
    $profiles = @(Refresh-HotVerifiedRouteProfiles)
    foreach ($p in $profiles) {
        if (-not $p) { continue }
        $rv = Get-ObjProp $p "RouteVerified"
        if (-not ($rv -is [bool] -and $rv)) { continue }
        if (-not (Test-StrEq ([string](Get-ObjProp $p "PackageVersion")) ([string]$binding.PackageVersion))) { continue }
        if (-not (Test-StrEq ([string](Get-ObjProp $p "ConnectionMode")) ([string]$binding.ConnectionMode))) { continue }
        return $true
    }
    return $false
}

function Get-HotLoadedThreadIds($bridge) {
    $res = Invoke-CodexRpc $bridge "thread/loaded/list" @{ limit = 100 } 3000
    $ids = New-Object System.Collections.ArrayList
    foreach ($item in @(Get-ObjProp $res "data")) {
        if ($null -eq $item) { continue }
        if ($item -is [string]) {
            if (-not [string]::IsNullOrWhiteSpace($item)) { [void]$ids.Add($item) }
            continue
        }
        $id = [string](Get-ObjProp $item "id")
        if (-not $id) { $id = [string](Get-ObjProp $item "threadId") }
        if (-not $id) { $id = [string](Get-ObjProp $item "thread_id") }
        if (-not [string]::IsNullOrWhiteSpace($id)) { [void]$ids.Add($id) }
    }
    return @($ids | Sort-Object -Unique)
}

function Get-HotDesktopObservation($binding) {
    # 生产实现只使用真实桌面主进程身份；当前 Windows 客户端没有可读的桌面
    # “已打开会话 / loaded 集合变化”观测接口，因此不能仅凭同目录和进程快照
    # 宣称同实例，明确返回未证明并保留重启入口。
    $id = Get-DesktopProcessIdentity
    return @{
        Ok = $false
        MainPid = [string]$id.Pid
        MainStartTicks = [string]$id.StartTicks
        KnownSessionId = ""
        ChangedFrom = @()
        ExpectedLoaded = @()
        Code = "DesktopProofUnavailable"
        Reason = "当前客户端未提供可核实的桌面会话归属观测"
    }
}

function Test-HotInstanceOwnership($binding, $bridge = $null) {
    if (-not $binding -or $binding.Count -le 0) { return $false }
    if (-not $binding.MainDetected -or [string]::IsNullOrWhiteSpace([string]$binding.Pid)) { return $false }
    if (-not $bridge) { return $false }
    $now = Get-HotCapabilityBinding
    if (-not (Test-StrEq $now.Key $binding.Key) -or $now.Count -le 0) { return $false }
    $obs = Get-HotDesktopObservation $binding
    if (-not $obs -or -not [bool](Get-ObjProp $obs "Ok")) { return $false }
    if (-not (Test-StrEq ([string](Get-ObjProp $obs "MainPid")) ([string]$binding.Pid))) { return $false }
    if (-not (Test-StrEq ([string](Get-ObjProp $obs "MainStartTicks")) ([string]$binding.StartTicks))) { return $false }
    $known = [string](Get-ObjProp $obs "KnownSessionId")
    if ([string]::IsNullOrWhiteSpace($known)) { return $false }
    $before = @(Get-ObjProp $obs "ChangedFrom" | ForEach-Object { [string]$_ } | Where-Object { $_ })
    $after = @(Get-ObjProp $obs "ExpectedLoaded" | ForEach-Object { [string]$_ } | Where-Object { $_ })
    if ($after.Count -eq 0 -or ($after -notcontains $known)) { return $false }
    $added = @($after | Where-Object { $before -notcontains $_ })
    if ($added.Count -eq 0 -or ($added -notcontains $known)) { return $false }
    try {
        $loaded = @(Get-HotLoadedThreadIds $bridge)
    } catch {
        return $false
    }
    if ($loaded.Count -eq 0) { return $false }
    $wantSet = (@($after | Sort-Object -Unique) -join "|")
    $gotSet = (@($loaded | Sort-Object -Unique) -join "|")
    return (Test-StrEq $gotSet $wantSet)
}

function Get-HotPendingFilePath {
    return (Join-Path (Split-Path -Parent $cfg) ".tray-hot-pending.json")
}

function Get-HotPendingState {
    $path = Get-HotPendingFilePath
    if (-not (Test-Path -LiteralPath $path)) {
        return @{ Status = "missing"; Record = $null; Reason = "" }
    }
    try {
        $raw = [IO.File]::ReadAllText($path)
        if ([string]::IsNullOrWhiteSpace($raw)) {
            return @{ Status = "corrupt"; Record = $null; Reason = "待核对记录为空" }
        }
        $j = $raw | ConvertFrom-Json
        $rec = @{
            OpId = [string](Get-ObjProp $j "opId")
            Provider = [string](Get-ObjProp $j "targetProvider")
            Model = [string](Get-ObjProp $j "targetModel")
            LeaveProvider = [string](Get-ObjProp $j "leaveProvider")
            LeaveModel = [string](Get-ObjProp $j "leaveModel")
            ExpectedVersion = [string](Get-ObjProp $j "expectedVersion")
            WriteVersion = [string](Get-ObjProp $j "writeVersion")
            Reason = "上次切换待确认，请核对"
        }
        if ([string]::IsNullOrWhiteSpace($rec.OpId) -or [string]::IsNullOrWhiteSpace($rec.Provider) -or [string]::IsNullOrWhiteSpace($rec.Model)) {
            return @{ Status = "corrupt"; Record = $null; Reason = "待核对记录缺少关键字段" }
        }
        return @{ Status = "valid"; Record = $rec; Reason = "" }
    } catch {
        return @{ Status = "corrupt"; Record = $null; Reason = "待核对记录无法解析或读取" }
    }
}

function Read-HotPendingRecord {
    $st = Get-HotPendingState
    if ($st.Status -eq "valid") { return $st.Record }
    if ($st.Status -eq "corrupt") {
        Write-TrayLog ("[warn] 待核对记录损坏，保留现场：" + [string]$st.Reason)
    }
    return $null
}

function Save-HotPendingRecord($rec) {
    $path = Get-HotPendingFilePath
    $doc = [ordered]@{
        opId = [string]$rec.OpId
        targetProvider = [string]$rec.Provider
        targetModel = [string]$rec.Model
        leaveProvider = [string]$rec.LeaveProvider
        leaveModel = [string]$rec.LeaveModel
        expectedVersion = [string]$rec.ExpectedVersion
        writeVersion = [string]$rec.WriteVersion
    }
    $json = $doc | ConvertTo-Json -Depth 5 -Compress
    Write-TextAtomicFile $path $json "hot-pending"
    $script:hotPending = $rec
    $script:hotPendingStatus = "valid"
    $script:hotPendingCorruptReason = ""
}

function Clear-HotPendingRecord([string]$ExpectedOpId = "") {
    $path = Get-HotPendingFilePath
    if (-not (Test-Path -LiteralPath $path)) {
        $script:hotPending = $null
        $script:hotPendingStatus = "missing"
        $script:hotPendingCorruptReason = ""
        return
    }
    if ($ExpectedOpId) {
        $st = Get-HotPendingState
        if ($st.Status -eq "corrupt") { throw "待核对记录损坏，无法安全清理" }
        if ($st.Status -eq "valid" -and -not (Test-StrEq ([string]$st.Record.OpId) $ExpectedOpId)) {
            throw "待核对记录不属于本次操作，保留现场"
        }
    }
    try {
        if ($script:testHooks -and $script:testHooks.FailHotPendingDelete) { throw "注入失败：待核对记录删除" }
        Remove-Item -LiteralPath $path -Force -ErrorAction Stop
        if (Test-Path -LiteralPath $path) { throw "待核对记录仍然存在" }
    } catch {
        throw ("待核对记录清理失败：" + $_.Exception.Message)
    }
    $script:hotPending = $null
    $script:hotPendingStatus = "missing"
    $script:hotPendingCorruptReason = ""
}

function Refresh-HotPendingCache {
    $st = Get-HotPendingState
    $script:hotPendingStatus = [string]$st.Status
    if ($st.Status -eq "valid") {
        $rec = $st.Record
        if ($script:hotPending -and (Test-StrEq ([string]$script:hotPending.OpId) ([string]$rec.OpId)) -and $script:hotPending.Reason) {
            $rec.Reason = [string]$script:hotPending.Reason
        }
        $script:hotPending = $rec
        $script:hotPendingCorruptReason = ""
    } else {
        $script:hotPending = $null
        if ($st.Status -eq "corrupt") {
            $script:hotPendingCorruptReason = [string]$st.Reason
            Write-TrayLog ("[warn] 待核对记录损坏，保留现场：" + [string]$st.Reason)
        } else {
            $script:hotPendingCorruptReason = ""
        }
    }
    return $script:hotPending
}

# 直接重启后的待确认状态：与历史热切换待核对记录分开保存，不触发 RPC 核对。
function Get-DirectRestartPendingFilePath {
    return (Join-Path (Split-Path -Parent $cfg) ".tray-restart-pending.json")
}

function Get-DirectRestartPendingRecord {
    $path = Get-DirectRestartPendingFilePath
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try {
        $raw = [IO.File]::ReadAllText($path)
        if ([string]::IsNullOrWhiteSpace($raw)) { throw "记录为空" }
        $j = $raw | ConvertFrom-Json
        $rec = @{
            Provider = [string](Get-ObjProp $j "provider")
            Model = [string](Get-ObjProp $j "model")
            Label = [string](Get-ObjProp $j "label")
            ConfigHash = [string](Get-ObjProp $j "configHash")
            Code = [string](Get-ObjProp $j "code")
            Reason = [string](Get-ObjProp $j "reason")
            ClientKey = [string](Get-ObjProp $j "clientKey")
        }
        if ([string]::IsNullOrWhiteSpace($rec.Provider) -or [string]::IsNullOrWhiteSpace($rec.Model)) { throw "缺少关键字段" }
        return $rec
    } catch {
        Write-TrayLog ("[warn] 直接重启待确认记录无法读取，按无记录处理：" + $_.Exception.Message)
        return $null
    }
}

function Clear-DirectRestartPendingRecord {
    $path = Get-DirectRestartPendingFilePath
    if (Test-Path -LiteralPath $path) {
        try { Remove-Item -LiteralPath $path -Force -ErrorAction Stop }
        catch { Write-TrayLog ("[warn] 清理直接重启待确认记录失败：" + $_.Exception.Message) }
    }
}

function Get-DirectRestartPendingActive {
    $rec = Get-DirectRestartPendingRecord
    if (-not $rec) { return $null }
    $snap = $null
    try { $snap = Get-FileSnapshot $cfg } catch { $snap = $null }
    if ($null -eq $snap -or -not [bool]$snap.Existed) {
        Clear-DirectRestartPendingRecord
        return $null
    }
    $curProv = Get-TopLevelValue ([string]$snap.Text) "model_provider"
    $curModel = Get-TopLevelValue ([string]$snap.Text) "model"
    if (-not (Test-StrEq ([string]$rec.Provider) ([string]$curProv)) -or
        -not (Test-StrEq ([string]$rec.Model) ([string]$curModel))) {
        Clear-DirectRestartPendingRecord
        return $null
    }
    if ([string]$rec.ConfigHash -and -not (Test-StrEq ([string]$rec.ConfigHash) ([string]$snap.Hash))) {
        Clear-DirectRestartPendingRecord
        return $null
    }
    $cs = $null
    try { $cs = Get-ClientProcessSnapshot } catch { $cs = $null }
    if ($null -ne $cs -and [bool]$cs.Valid) {
        if (-not [bool]$cs.Running) {
            Clear-DirectRestartPendingRecord
            return $null
        }
        if ([string]$rec.ClientKey -and -not (Test-StrEq ([string]$rec.ClientKey) ([string]$cs.Key))) {
            Clear-DirectRestartPendingRecord
            return $null
        }
    }
    return $rec
}

function Save-DirectRestartPendingResult([string]$label, $r) {
    try {
        if ($null -eq $r) { return }
        $code = [string]$r.Code
        if ([string]$r.Outcome -ne "Pending" -or ($code -ne "ClientStartedDuringCommit" -and $code -ne "ClientUnverified")) { return }
        $prov = [string]$r.Provider
        $model = [string]$r.Model
        if ([string]::IsNullOrWhiteSpace($prov) -or [string]::IsNullOrWhiteSpace($model)) { return }
        $hash = ""
        try { if (Test-Path -LiteralPath $cfg) { $hash = Get-FileSha256 $cfg } } catch { $hash = "" }
        $doc = [ordered]@{
            provider = $prov
            model = $model
            label = $label
            configHash = $hash
            code = $code
            reason = [string]$r.Reason
            clientKey = [string]$r.ClientKey
            savedAt = (Get-Date).ToString("o")
        }
        $json = $doc | ConvertTo-Json -Compress -Depth 4
        Write-TextAtomicFile (Get-DirectRestartPendingFilePath) $json "restart-pending"
    } catch {
        Write-TrayLog ("[warn] 保存直接重启待确认记录失败：" + $_.Exception.Message)
    }
}

function Get-UserLayerCheck($cfgRead, [string]$cfgPath) {
    $layers = Get-ObjProp $cfgRead "layers"
    $want = ""
    try { $want = [IO.Path]::GetFullPath($cfgPath).ToLowerInvariant() } catch { return @{ Ok = $false; Reason = "托盘配置路径无效"; Layer = $null; Version = "" } }
    $userItems = New-Object System.Collections.ArrayList
    $matches = New-Object System.Collections.ArrayList
    if ($null -ne $layers) {
        foreach ($layer in @($layers)) {
            if ($null -eq $layer) { continue }
            $name = Get-ObjProp $layer "name"
            if ($null -eq $name) { continue }
            if ([string](Get-ObjProp $name "type") -ne "user") { continue }
            $profile = Get-ObjProp $name "profile"
            if ($null -ne $profile -and [string]$profile -ne "") { continue }
            $file = [string](Get-ObjProp $name "file")
            if ([string]::IsNullOrWhiteSpace($file)) { continue }
            $norm = ""
            try { $norm = [IO.Path]::GetFullPath($file).ToLowerInvariant() } catch { continue }
            $rawVer = Get-ObjProp $layer "version"
            $ver = if ($null -ne $rawVer) { [string]$rawVer } else { "" }
            $item = @{ Layer = $layer; FileNorm = $norm; Version = $ver }
            [void]$userItems.Add($item)
            if ($norm -eq $want) { [void]$matches.Add($item) }
        }
    }
    if ($matches.Count -eq 0) {
        if ($userItems.Count -gt 0) {
            return @{ Ok = $false; Reason = "服务的用户配置层路径与托盘配置不一致，请核对启动环境"; Layer = $null; Version = "" }
        }
        return @{ Ok = $false; Reason = "缺少有效的用户配置层，无法安全写入"; Layer = $null; Version = "" }
    }
    if ($matches.Count -gt 1) {
        return @{ Ok = $false; Reason = "存在多个匹配的用户配置层，无法安全写入"; Layer = $null; Version = "" }
    }
    if ([string]::IsNullOrWhiteSpace([string]($matches[0].Version))) {
        return @{ Ok = $false; Reason = "用户配置层缺少版本，无法安全写入"; Layer = $matches[0].Layer; Version = "" }
    }
    return @{ Ok = $true; Reason = ""; Layer = $matches[0].Layer; Version = [string]($matches[0].Version) }
}

function Find-CodexUserLayer($cfgRead, [string]$cfgPath) {
    $chk = Get-UserLayerCheck $cfgRead $cfgPath
    if ($chk.Ok) { return $chk.Layer }
    return $null
}

function Get-HotServiceState($bridge) {
    $list = Invoke-CodexRpc $bridge "modelProvider/list" @{} 3000
    $read = Invoke-CodexRpc $bridge "config/read" @{ includeLayers = $true } 3000
    $cfgObj = Get-ObjProp $read "config"
    $layerCheck = Get-UserLayerCheck $read $cfg
    return @{
        List = $list
        Read = $read
        Config = $cfgObj
        LayerCheck = $layerCheck
        Layer = $layerCheck.Layer
        LayerVersion = [string]$layerCheck.Version
    }
}

function Get-HotDiskState($plan) {
    $snap = Get-FileSnapshot $cfg
    if (-not $snap.Existed) { return @{ Existed = $false; Target = $false; Old = $false; Provider = $null; Model = $null } }
    $text = [string]$snap.Text
    $prov = Get-TopLevelValue $text "model_provider"
    $model = Get-TopLevelValue $text "model"
    $target = (Test-StrEq $prov $plan.Provider) -and (Test-StrEq $model $plan.TargetModel) -and (Test-ProviderSection $text $plan.Provider)
    $old = (Test-StrEq $prov $plan.CurrentProvider) -and (Test-StrEq $model $plan.CurrentModel)
    return @{ Existed = $true; Target = $target; Old = $old; Provider = $prov; Model = $model; Text = $text }
}

function Test-HotEffectiveTarget($state, $plan) {
    if (-not $state) { return $false }
    $list = $state.List
    $cfgObj = $state.Config
    $def = [string](Get-ObjProp $list "defaultProviderId")
    $effProv = [string](Get-ObjProp $cfgObj "model_provider")
    $effModel = [string](Get-ObjProp $cfgObj "model")
    return ((Test-StrEq $def $plan.Provider) -and (Test-StrEq $effProv $plan.Provider) -and (Test-StrEq $effModel $plan.TargetModel))
}

function Test-HotEffectiveOld($state, $plan) {
    if (-not $state) { return $false }
    if ([string]::IsNullOrWhiteSpace([string]$plan.CurrentProvider) -or [string]::IsNullOrWhiteSpace([string]$plan.CurrentModel)) { return $false }
    $list = $state.List
    $cfgObj = $state.Config
    $def = [string](Get-ObjProp $list "defaultProviderId")
    $effProv = [string](Get-ObjProp $cfgObj "model_provider")
    $effModel = [string](Get-ObjProp $cfgObj "model")
    return ((Test-StrEq $def $plan.CurrentProvider) -and (Test-StrEq $effProv $plan.CurrentProvider) -and (Test-StrEq $effModel $plan.CurrentModel))
}

function Open-HotBridgeForProbe($binding) {
    $script:lastBridgeFailure = $null
    $bridge = $null
    try { $bridge = Open-CodexBridge } catch { $bridge = $null }
    if (-not $bridge) {
        $fail = $script:lastBridgeFailure
        $script:lastBridgeFailure = $null
        if (-not $fail) { $fail = @{ Kind = "CapabilityUnavailable"; Code = "EndpointUnavailable" } }
        return @{ Ok = $false; Bridge = $null; Kind = [string]$fail.Kind; Code = [string]$fail.Code; Reason = "" }
    }
    if (-not (Test-HotInstanceOwnership $binding $bridge)) {
        try { Close-CodexBridge $bridge } catch { }
        return @{
            Ok = $false; Bridge = $null; Kind = "Blocked"; Code = "InstanceMismatch"
            Reason = "已连接到服务，但无法确认属于当前桌面实例，未读取其配置也未写入"
        }
    }
    return @{ Ok = $true; Bridge = $bridge; Kind = ""; Code = ""; Reason = "" }
}

function Test-HotWriteAuthorized($binding) {
    return [bool](Test-HotVerifiedRoute $binding)
}

function Close-HotBridgeQuiet($bridge) {
    if ($bridge) { try { Close-CodexBridge $bridge } catch { } }
}

function Get-HotPreflightState($plan, [switch]$VerifyOnly, $PendingRecord = $null) {
    $out = @{
        Outcome = "Blocked"; Code = ""; Reason = ""
        Binding = $null; Bridge = $null; State = $null; Disk = $null
        RouteVerified = $false; ExpectedVersion = ""; ConfigWritten = $false
        KeepPending = $false; Version = ""; VerifiedOnly = $false
    }
    $binding = Get-HotCapabilityBinding
    $out.Binding = $binding
    if (-not $binding.MainDetected -or $binding.Count -le 0 -or [string]::IsNullOrWhiteSpace([string]$binding.Pid)) {
        $out.Outcome = "CapabilityUnavailable"
        $out.Code = "NoDesktop"
        $out.Reason = "未检测到桌面主进程，无法热切换"
        return $out
    }
    $probe = Open-HotBridgeForProbe $binding
    if (-not $probe.Ok) {
        if ($probe.Kind -eq "Retryable") {
            $out.Outcome = "Pending"; $out.Code = $probe.Code; $out.Reason = "同实例握手超时，请重试"
        } elseif ($probe.Kind -eq "Blocked") {
            $out.Outcome = "Blocked"; $out.Code = $probe.Code
            $out.Reason = if ($probe.Reason) { $probe.Reason } else { "无法确认服务属于当前桌面实例，未写入" }
        } else {
            $out.Outcome = "CapabilityUnavailable"; $out.Code = $probe.Code
            if ($probe.Code -eq "RouteUnverified") { $out.Reason = "当前版本未验证桌面同实例与新会话路由，未写入" }
            else { $out.Reason = "同实例控制端点不可用，无法免重启切换" }
        }
        return $out
    }
    $bridge = $probe.Bridge
    $out.Bridge = $bridge
    $out.RouteVerified = [bool](Test-HotWriteAuthorized $binding)
    $script:hotCapability = @{
        Binding = $binding
        ProtocolReachable = $true
        SameDesktopInstance = $true
        RouteVerified = [bool]$out.RouteVerified
        ProbedUtc = (Get-Date).ToUniversalTime().ToString("o")
    }
    try {
        $state = Get-HotServiceState $bridge
    } catch {
        $err = [string]$_.Exception.Message
        if ($err -notmatch '^RPC_') { $err = "RPC_CLOSED" }
        Write-TrayLog ("[hot] read failed " + $err)
        if ($err -match '^RPC_(TIMEOUT|CLOSED)$') {
            $out.Outcome = "Pending"; $out.Code = $err; $out.Reason = "读取服务状态失败，请重试"
        } else {
            $out.Outcome = "Blocked"; $out.Code = "ServiceRejected"; $out.Reason = "服务接口拒绝：" + $err
        }
        return $out
    }
    $out.State = $state
    $list = $state.List
    $cfgObj = $state.Config
    $disk = Get-HotDiskState $plan
    $out.Disk = $disk
    $diskText = if ($disk.Existed) { [string]$disk.Text } else { "" }
    $authEff = Test-ProviderAuthPolicy $diskText $plan.Provider $cfgObj
    if (-not $authEff.Ok) {
        $out.Outcome = "Blocked"; $out.Code = "AuthPolicy"; $out.Reason = (@($authEff.Problems) -join "；")
        return $out
    }
    if (-not $state.LayerCheck.Ok) {
        $out.Outcome = "Blocked"; $out.Code = "UserLayer"; $out.Reason = [string]$state.LayerCheck.Reason
        return $out
    }

    if ($VerifyOnly) {
        $targetOk = $disk.Target -and (Test-HotEffectiveTarget $state $plan)
        if ($targetOk -and $PendingRecord -and [string]$PendingRecord.WriteVersion) {
            if (-not (Test-StrEq ([string]$state.LayerVersion) ([string]$PendingRecord.WriteVersion))) {
                $out.Outcome = "Pending"; $out.Code = "VersionConflict"; $out.ConfigWritten = $true
                $out.KeepPending = $true
                $out.Reason = "写入后用户配置层版本发生变化，请核对"
                return $out
            }
        }
        if ($targetOk) {
            $out.Outcome = "Applied"; $out.VerifiedOnly = $true
            $out.Version = [string]$state.LayerVersion
            return $out
        }
        if ($disk.Old -and (Test-HotEffectiveOld $state $plan)) {
            $out.Outcome = "NotWritten"; $out.Reason = "原配置未变化"
            return $out
        }
        if ($disk.Target) {
            $out.Outcome = "Pending"; $out.ConfigWritten = $true
            $out.Reason = "配置已写入，但服务有效状态尚未确认，请重试核对"
            return $out
        }
        $out.Outcome = "Conflict"
        $out.Reason = "配置文件与上次待确认结果不一致，请核对"
        return $out
    }

    $canChange = Get-ObjProp $list "canChangeDefault"
    if ($canChange -ne $true) {
        $out.Outcome = "Blocked"; $out.Code = "DefaultLocked"
        $out.Reason = "当前版本或策略禁止更改新会话默认提供商"
        return $out
    }
    $listed = $false
    foreach ($item in @(Get-ObjProp $list "data")) {
        if ($item -and (Test-StrEq ([string](Get-ObjProp $item "id")) $plan.Provider)) { $listed = $true; break }
    }
    if (-not $listed) {
        $out.Outcome = "Blocked"; $out.Code = "TargetNotListed"
        $out.Reason = "服务的模型提供商列表不包含目标 ID"
        return $out
    }
    if (-not (Test-HotEffectiveOld $state $plan)) {
        $out.Outcome = "Conflict"
        $out.Reason = "服务有效配置与磁盘快照不一致，请核对或重试"
        return $out
    }
    if (-not $out.RouteVerified) {
        $out.Outcome = "CapabilityUnavailable"
        $out.Code = "RouteUnverified"
        $out.Reason = "当前版本未验证桌面同实例与新会话路由，未写入"
        return $out
    }
    $out.Outcome = "Ready"
    $out.ExpectedVersion = [string]$state.LayerVersion
    return $out
}

function Get-HotRecoveryOutcome($plan, $base, $record, [string]$errCode = "") {
    # 写请求可能送达后只读复读，绝不重发写请求；与首次/重连和 VerifyOnly 共用实例、用户层、版本、认证和目标校验
    $r = @{} + $base
    $r.Changed = $false
    $r.ConfigWritten = $true
    $explicitReject = ($errCode -and $errCode -notmatch '^RPC_(TIMEOUT|CLOSED)$')
    $binding = Get-HotCapabilityBinding
    $probe = Open-HotBridgeForProbe $binding
    if (-not $probe.Ok) {
        $r.Outcome = "Pending"
        $r.Retryable = $true
        if ($probe.Kind -eq "Retryable") { $r.Reason = "写入后重连超时，配置待确认，请重试核对" }
        else { $r.Reason = "写入后无法确认服务实例，配置待确认，请重试核对" }
        return $r
    }
    $bridge2 = $probe.Bridge
    try {
        $state = Get-HotServiceState $bridge2
        $disk = Get-HotDiskState $plan
        $diskText = if ($disk.Existed) { [string]$disk.Text } else { "" }
        if (-not $state.LayerCheck.Ok) {
            $r.Outcome = "Pending"
            $r.ConfigWritten = ($disk.Target -eq $true)
            $r.Reason = "写入后待确认：" + [string]$state.LayerCheck.Reason
            return $r
        }
        $authCheck = Test-ProviderAuthPolicy $diskText $plan.Provider $state.Config
        if (-not $authCheck.Ok) {
            $r.Outcome = "Conflict"
            $r.Reason = (@($authCheck.Problems) -join "；")
            if ($record) {
                try { Clear-HotPendingRecord -ExpectedOpId ([string]$record.OpId) }
                catch {
                    $r.Outcome = "Pending"
                    $r.Reason = $r.Reason + "；待核对记录清理失败，请重试"
                    return $r
                }
            }
            return $r
        }
        if ($disk.Target -and (Test-HotEffectiveTarget $state $plan)) {
            if ($record -and [string]$record.WriteVersion -and -not (Test-StrEq ([string]$state.LayerVersion) ([string]$record.WriteVersion))) {
                $r.Outcome = "Pending"
                $r.Code = "VersionConflict"
                $r.ConfigWritten = $true
                $r.Retryable = $true
                $r.Reason = "写入后用户配置层版本发生变化，请核对"
                return $r
            }
            if ($record) {
                try { Clear-HotPendingRecord -ExpectedOpId ([string]$record.OpId) }
                catch {
                    $r.Outcome = "Pending"
                    $r.Retryable = $true
                    $r.Reason = "切换已生效，但待核对记录清理失败，请重试"
                    return $r
                }
            }
            $r.Outcome = "Applied"
            $r.Changed = $true
            $r.ConfigWritten = $true
            $r.ConfirmedAfterTimeout = $true
            if ($record) {
                $r.RecordLeave = $true
                $r.LeaveProvider = [string]$record.LeaveProvider
                $r.LeaveModel = [string]$record.LeaveModel
            } else {
                $r.RecordLeave = $plan.RecordLeave
                $r.LeaveProvider = $plan.CurrentProvider
                $r.LeaveModel = $plan.CurrentModel
            }
            $r.Version = [string]$state.LayerVersion
            $r.Reason = ""
            return $r
        }
        if ($disk.Old -and (Test-HotEffectiveOld $state $plan)) {
            if ($record) {
                try { Clear-HotPendingRecord -ExpectedOpId ([string]$record.OpId) }
                catch {
                    $r.Outcome = "Pending"
                    $r.Retryable = $true
                    $r.Reason = "写入未生效，但待核对记录清理失败，请重试"
                    return $r
                }
            }
            if ($explicitReject) {
                $r.Outcome = "Conflict"
                $r.ConfigWritten = $false
                $r.Reason = "配置版本冲突或写入被拒绝，请重试"
            } else {
                $r.Outcome = "Pending"
                $r.ConfigWritten = $false
                $r.Retryable = $true
                $r.Reason = "写入超时，配置未变化，请重试"
            }
            return $r
        }
        if ($disk.Target) {
            $r.Outcome = "Pending"
            $r.Reason = "配置已写入，但服务有效状态尚未确认，请重试核对"
            return $r
        }
        $r.Outcome = "Conflict"
        $r.Reason = "写入后发现配置被外部修改，请核对"
        if ($record) {
            try { Clear-HotPendingRecord -ExpectedOpId ([string]$record.OpId) }
            catch {
                $r.Outcome = "Pending"
                $r.Reason = $r.Reason + "；待核对记录清理失败，请重试"
                return $r
            }
        }
        return $r
    } catch {
        $err = [string]$_.Exception.Message
        if ($err -notmatch '^RPC_') { $err = "RPC_CLOSED" }
        Write-TrayLog ("[hot] recovery read failed " + $err)
        $r.Outcome = "Pending"
        $r.Retryable = $true
        $r.Reason = "写入结果待确认，请重试核对"
        return $r
    } finally {
        Close-HotBridgeQuiet $bridge2
    }
}

function Invoke-HotSwitch($plan, [switch]$VerifyOnly, $PendingRecord = $null) {
    $r = @{
        Outcome = "Blocked"
        Code = ""
        Mode = "Hot"
        Changed = $false
        Retryable = $false
        Provider = $plan.Provider
        Model = $plan.TargetModel
        Label = $plan.Label
        Started = $false
        StartConfirmed = $false
        DidStop = $false
        CloseSeconds = 0
        Reason = ""
        ConfigWritten = $false
        RecordLeave = $false
        LeaveProvider = $plan.CurrentProvider
        LeaveModel = $plan.CurrentModel
    }
    $bridge = $null
    $record = $null
    $writeAttempted = $false
    try {
        $pre = Get-HotPreflightState $plan -VerifyOnly:$VerifyOnly -PendingRecord $PendingRecord
        $bridge = $pre.Bridge
        if ($pre.Outcome -ne "Ready") {
            $r.Outcome = [string]$pre.Outcome
            $r.Code = [string]$pre.Code
            $r.Reason = [string]$pre.Reason
            if ([bool]$pre.ConfigWritten) { $r.ConfigWritten = $true }
            if ($r.Outcome -eq "Pending") { $r.Retryable = $true }
            if ($r.Outcome -eq "Applied") {
                $r.Changed = $true
                $r.VerifiedOnly = $true
                $r.Version = [string]$pre.Version
                if ($PendingRecord) {
                    $r.RecordLeave = $true
                    $r.LeaveProvider = [string]$PendingRecord.LeaveProvider
                    $r.LeaveModel = [string]$PendingRecord.LeaveModel
                } else {
                    $r.RecordLeave = $plan.RecordLeave
                }
            }
            return $r
        }
        $state = $pre.State
        $disk = $pre.Disk
        $expectedVersion = [string]$pre.ExpectedVersion

        $opId = New-OperationId
        $record = @{
            OpId = $opId
            Provider = $plan.Provider
            Model = $plan.TargetModel
            LeaveProvider = $plan.CurrentProvider
            LeaveModel = $plan.CurrentModel
            ExpectedVersion = $expectedVersion
            WriteVersion = ""
            Reason = "等待写入确认"
        }
        try {
            Save-HotPendingRecord $record
        } catch {
            Write-TrayLog "[hot] pending record save failed"
            $r.Outcome = "Blocked"
            $r.Code = "PendingSaveFailed"
            $r.Reason = "无法保存待核对记录，未发送写入"
            $record = $null
            return $r
        }

        $writeParams = [ordered]@{
            expectedVersion = $expectedVersion
            reloadUserConfig = $false
            edits = @(
                [ordered]@{ keyPath = "model_provider"; value = $plan.Provider; mergeStrategy = "replace" },
                [ordered]@{ keyPath = "model"; value = $plan.TargetModel; mergeStrategy = "replace" }
            )
        }
        $writeAttempted = $true
        $writeResult = $null
        $writeErr = ""
        try {
            $writeResult = Invoke-CodexRpc $bridge "config/batchWrite" $writeParams 3000
        } catch {
            $writeErr = [string]$_.Exception.Message
            if ($writeErr -notmatch '^RPC_') { $writeErr = "RPC_CLOSED" }
        }
        if ($writeErr) {
            Write-TrayLog ("[hot] batchWrite failed " + $writeErr)
            try { Close-CodexBridge $bridge } catch { }
            $bridge = $null
            return Get-HotRecoveryOutcome $plan $r $record $writeErr
        }

        $status = [string](Get-ObjProp $writeResult "status")
        if ($status -eq "okOverridden") {
            $r.Outcome = "Conflict"
            $r.Code = "Overridden"
            $r.ConfigWritten = $true
            $r.Reason = "配置已写入，但被更高优先级配置覆盖"
            try { Clear-HotPendingRecord -ExpectedOpId ([string]$record.OpId) }
            catch { $r.Outcome = "Pending"; $r.Reason = $r.Reason + "；待核对记录清理失败，请重试" }
            return $r
        }
        if ($status -ne "ok") {
            try { Close-CodexBridge $bridge } catch { }
            $bridge = $null
            return Get-HotRecoveryOutcome $plan $r $record ""
        }
        $filePath = [string](Get-ObjProp $writeResult "filePath")
        $pathOk = $false
        if (-not [string]::IsNullOrWhiteSpace($filePath)) {
            try {
                $want = [IO.Path]::GetFullPath($cfg).ToLowerInvariant()
                $got = [IO.Path]::GetFullPath($filePath).ToLowerInvariant()
                $pathOk = ($want -eq $got)
            } catch { $pathOk = $false }
        }
        if (-not $pathOk) {
            $r.Outcome = "Conflict"
            $r.Code = "FilePathMismatch"
            $r.Reason = "服务写入的配置文件路径与托盘配置不一致，请核对启动环境"
            try { Clear-HotPendingRecord -ExpectedOpId ([string]$record.OpId) }
            catch { $r.Outcome = "Pending"; $r.Reason = $r.Reason + "；待核对记录清理失败，请重试" }
            return $r
        }
        $newVersion = [string](Get-ObjProp $writeResult "version")
        if ($newVersion) {
            $record.WriteVersion = $newVersion
            try { Save-HotPendingRecord $record } catch { }
        }

        try {
            $state2 = Get-HotServiceState $bridge
            $disk2 = Get-HotDiskState $plan
            $diskText2 = if ($disk2.Existed) { [string]$disk2.Text } else { "" }
            $auth2 = Test-ProviderAuthPolicy $diskText2 $plan.Provider $state2.Config
            if (-not $auth2.Ok) {
                $r.Outcome = "Conflict"
                $r.Reason = (@($auth2.Problems) -join "；")
                try { Clear-HotPendingRecord -ExpectedOpId ([string]$record.OpId) }
                catch { $r.Outcome = "Pending"; $r.Reason = $r.Reason + "；待核对记录清理失败，请重试" }
                return $r
            }
            if (-not $state2.LayerCheck.Ok) {
                $r.Outcome = "Pending"
                $r.ConfigWritten = $true
                $r.Reason = "配置已写入，但待确认：" + [string]$state2.LayerCheck.Reason
                return $r
            }
            if (-not $disk2.Target) {
                if ($disk2.Old) {
                    $r.Outcome = "Pending"
                    $r.ConfigWritten = $false
                    $r.Reason = "服务返回成功但磁盘尚未更新，请重试核对"
                } else {
                    $r.Outcome = "Conflict"
                    $r.Reason = "写入后发现配置被外部修改，请核对"
                    try { Clear-HotPendingRecord -ExpectedOpId ([string]$record.OpId) }
                    catch { $r.Outcome = "Pending"; $r.Reason = $r.Reason + "；待核对记录清理失败，请重试" }
                }
                return $r
            }
            if ($newVersion -and -not (Test-StrEq ([string]$state2.LayerVersion) $newVersion)) {
                $r.Outcome = "Pending"
                $r.Code = "VersionConflict"
                $r.ConfigWritten = $true
                $r.Retryable = $true
                $r.Reason = "写入后用户配置层版本发生变化，请核对"
                return $r
            }
            if (-not (Test-HotEffectiveTarget $state2 $plan)) {
                $r.Outcome = "Pending"
                $r.ConfigWritten = $true
                $r.Reason = "配置已写入，但服务有效状态尚未匹配目标，请重试核对"
                return $r
            }
            $r.Outcome = "Applied"
            $r.Changed = $true
            $r.ConfigWritten = $true
            $r.RecordLeave = $plan.RecordLeave
            $r.Version = $newVersion
            try { Clear-HotPendingRecord -ExpectedOpId ([string]$record.OpId) }
            catch {
                $r.Outcome = "Pending"
                $r.Retryable = $true
                $r.Reason = "切换已生效，但待核对记录清理失败，请重试"
            }
            return $r
        } catch {
            $verErr = [string]$_.Exception.Message
            if ($verErr -notmatch '^RPC_') { $verErr = "RPC_CLOSED" }
            Write-TrayLog ("[hot] verify failed " + $verErr)
            try { Close-CodexBridge $bridge } catch { }
            $bridge = $null
            return Get-HotRecoveryOutcome $plan $r $record $verErr
        }
    } catch {
        $err = [string]$_.Exception.Message
        if ($err -notmatch '^RPC_') { $err = "RPC_CLOSED" }
        Write-TrayLog ("[hot] failed " + $err)
        if ($writeAttempted -and $record) {
            if ($bridge) { try { Close-CodexBridge $bridge } catch { }; $bridge = $null }
            return Get-HotRecoveryOutcome $plan $r $record $err
        }
        if ($err -match '^RPC_(TIMEOUT|CLOSED)$') {
            $r.Outcome = "Pending"
            $r.Retryable = $true
            $r.Code = $err
            $r.Reason = "读取服务状态失败，请重试"
        } else {
            $r.Outcome = "Blocked"
            $r.Code = "InternalError"
            $r.Reason = "热切换预检失败：" + $err
        }
        return $r
    } finally {
        Close-HotBridgeQuiet $bridge
    }
}

function Test-RestartExecutionBasis($plan, $Execution, [string]$label) {
    if ($null -eq $Execution) { return @{ Ok = $true; Plan = $plan } }
    $outProv = [string]$Execution.Provider
    $outModel = [string]$Execution.TargetModel
    if ($plan) {
        if ([string]$plan.Provider) { $outProv = [string]$plan.Provider }
        if ([string]$plan.TargetModel) { $outModel = [string]$plan.TargetModel }
    }
    $fail = { param($code, $reason) return @{ Ok = $false; Outcome = "Blocked"; Code = $code; Reason = $reason; Provider = $outProv; Model = $outModel } }

    $cfgNormNow = ""
    try { $cfgNormNow = [IO.Path]::GetFullPath($cfg).ToLowerInvariant() } catch { $cfgNormNow = [string]$cfg }
    if (-not (Test-StrEq $cfgNormNow ([string]$Execution.ConfigPath))) {
        return (& $fail "ConfigChanged" "配置文件路径已变化，已中止重启，请重新选择")
    }
    $snapNow = $null
    try { $snapNow = Get-FileSnapshot $cfg } catch { $snapNow = $null }
    if ($null -eq $snapNow -or -not [bool]$snapNow.Existed -or [string]::IsNullOrWhiteSpace([string]$snapNow.Hash)) {
        return (& $fail "ConfigChanged" "无法读取配置文件摘要，已中止重启，请重新选择")
    }
    if (-not (Test-StrEq ([string]$snapNow.Hash) ([string]$Execution.ConfigHash))) {
        return (& $fail "ConfigChanged" "配置文件内容已变化，已中止重启，请重新选择")
    }

    $clientNow = $null
    try { $clientNow = Get-ClientProcessSnapshot } catch { $clientNow = $null }
    if ($null -eq $clientNow -or -not [bool]$clientNow.Valid) {
        return (& $fail "ClientChanged" "无法读取客户端进程状态，已中止重启，请重新选择")
    }
    $wasRunning = [bool]$Execution.InitiallyRunning
    $nowRunning = [bool]$clientNow.Running
    if (-not (Test-StrEq ([string]$clientNow.Key) ([string]$Execution.ClientKey)) -or ($nowRunning -ne $wasRunning)) {
        $reason = "客户端状态已变化，已中止重启，请重新选择"
        if ($wasRunning -and -not $nowRunning) { $reason = "客户端状态已变化（执行期间已退出），已中止重启，请重新选择" }
        elseif (-not $wasRunning -and $nowRunning) { $reason = "客户端状态已变化（执行期间已启动），已中止重启，请重新选择" }
        return (& $fail "ClientChanged" $reason)
    }

    if (-not (Test-StrEq ([string]$plan.Provider) ([string]$Execution.Provider)) -or
        -not (Test-StrEq ([string]$plan.TargetModel) ([string]$Execution.TargetModel))) {
        return (& $fail "TargetChanged" "切换目标已变化，已中止重启，请重新选择")
    }
    if ($label) {
        $fresh = $null
        try { $fresh = Get-SwitchPlan $label } catch {
            return (& $fail "TargetChanged" ("切换目标已变化，已中止重启：" + $_.Exception.Message))
        }
        if (-not (Test-StrEq ([string]$fresh.Provider) ([string]$Execution.Provider))) {
            return (& $fail "TargetChanged" "切换目标已变化，已中止重启，请重新选择")
        }
        if (-not (Test-StrEq ([string]$fresh.TargetModel) ([string]$Execution.TargetModel))) {
            return (& $fail "TargetChanged" "目标模型已变化，已中止重启，请重新选择")
        }
        if ($fresh.AlreadyCurrent -or $fresh.NoChange) {
            return (& $fail "TargetChanged" "目标已是当前项，已中止重启，请重新选择")
        }
        $freshHash = ""
        if ($fresh.ConfigSnapshot -and [bool]$fresh.ConfigSnapshot.Existed) { $freshHash = [string]$fresh.ConfigSnapshot.Hash }
        if (-not (Test-StrEq $freshHash ([string]$Execution.ConfigHash))) {
            return (& $fail "ConfigChanged" "配置文件内容已变化，已中止重启，请重新选择")
        }
        return @{ Ok = $true; Plan = $fresh }
    }
    return @{ Ok = $true; Plan = $plan }
}

function New-RestartExecutionSnapshot([string]$label, [string]$provider, [string]$targetModel, $cfgSnap, [string]$modeId = "") {
    $cfgNorm = ""
    try { $cfgNorm = [IO.Path]::GetFullPath($cfg).ToLowerInvariant() } catch { $cfgNorm = [string]$cfg }
    $clientSnap = $null
    try { $clientSnap = Get-ClientProcessSnapshot } catch { $clientSnap = $null }
    if ($null -eq $clientSnap -or -not [bool]$clientSnap.Valid -or [string]::IsNullOrWhiteSpace([string]$clientSnap.Key)) {
        return @{
            Ok = $false
            Result = (New-SwitchStopResult "Blocked" "ClientChanged" $label $provider $targetModel "无法读取客户端进程状态，已中止重启，请重新选择")
        }
    }
    $execHash = ""
    if ($cfgSnap -and [bool]$cfgSnap.Existed) { $execHash = [string]$cfgSnap.Hash }
    if ([string]::IsNullOrWhiteSpace($execHash)) {
        return @{
            Ok = $false
            Result = (New-SwitchStopResult "Blocked" "ConfigChanged" $label $provider $targetModel "无法读取配置文件摘要，已中止重启，请重新选择")
        }
    }
    return @{
        Ok = $true
        Execution = @{
            ConfigPath = $cfgNorm
            ConfigHash = $execHash
            Provider = $provider
            TargetModel = $targetModel
            Label = $label
            ModeId = $modeId
            InitiallyRunning = [bool]$clientSnap.Running
            ClientKey = [string]$clientSnap.Key
            ClientSnapshot = $clientSnap
        }
    }
}

function Test-RestartPreStopState($Execution, [string]$label, [string]$provider, [string]$targetModel) {
    if ($null -eq $Execution) { return @{ Ok = $true } }
    $cfgNormNow = ""
    try { $cfgNormNow = [IO.Path]::GetFullPath($cfg).ToLowerInvariant() } catch { $cfgNormNow = [string]$cfg }
    if (-not (Test-StrEq $cfgNormNow ([string]$Execution.ConfigPath))) {
        return @{ Ok = $false; Result = (New-SwitchStopResult "Blocked" "ConfigChanged" $label $provider $targetModel "配置文件路径已变化，已中止重启，请重新选择") }
    }
    $snapNow = $null
    try { $snapNow = Get-FileSnapshot $cfg } catch { $snapNow = $null }
    if ($null -eq $snapNow -or -not [bool]$snapNow.Existed -or [string]::IsNullOrWhiteSpace([string]$snapNow.Hash)) {
        return @{ Ok = $false; Result = (New-SwitchStopResult "Blocked" "ConfigChanged" $label $provider $targetModel "无法读取配置文件摘要，已中止重启，请重新选择") }
    }
    if (-not (Test-StrEq ([string]$snapNow.Hash) ([string]$Execution.ConfigHash))) {
        return @{ Ok = $false; Result = (New-SwitchStopResult "Blocked" "ConfigChanged" $label $provider $targetModel "配置文件内容已变化，已中止重启，请重新选择") }
    }
    $clientNow = $null
    try { $clientNow = Get-ClientProcessSnapshot } catch { $clientNow = $null }
    if ($null -eq $clientNow -or -not [bool]$clientNow.Valid) {
        return @{ Ok = $false; Result = (New-SwitchStopResult "Blocked" "ClientChanged" $label $provider $targetModel "无法读取客户端进程状态，已中止重启，请重新选择") }
    }
    $wasRunning = [bool]$Execution.InitiallyRunning
    $nowRunning = [bool]$clientNow.Running
    if (-not (Test-StrEq ([string]$clientNow.Key) ([string]$Execution.ClientKey)) -or ($nowRunning -ne $wasRunning)) {
        $reason = "客户端状态已变化，已中止重启，请重新选择"
        if ($wasRunning -and -not $nowRunning) { $reason = "客户端状态已变化（执行期间已退出），已中止重启，请重新选择" }
        elseif (-not $wasRunning -and $nowRunning) { $reason = "客户端状态已变化（执行期间已启动），已中止重启，请重新选择" }
        return @{ Ok = $false; Result = (New-SwitchStopResult "Blocked" "ClientChanged" $label $provider $targetModel $reason) }
    }
    return @{ Ok = $true; ConfigSnapshot = $snapNow }
}

function New-RestartPreReplaceCallback {
    return {
        $preSnap = $null
        try { $preSnap = Get-ClientProcessSnapshot } catch { $preSnap = $null }
        if ($null -eq $preSnap -or -not [bool]$preSnap.Valid) { throw "CLIENT_UNVERIFIED" }
        if ([bool]$preSnap.Running) { throw "CLIENT_REPLACED" }
    }
}

function Stop-ClientBeforeSwitch($Execution, [string]$label, [string]$provider, [string]$targetModel) {
    $didStop = $false
    $closeSeconds = 0
    if ($null -ne $Execution) {
        if ([bool]$Execution.InitiallyRunning) {
            $closeSeconds = Stop-Codex $Execution.ClientSnapshot
            $didStop = $true
            if (Test-ClientRunning) { throw "Codex 未能退出，未写入任何文件" }
        } else {
            $snapCheck = $null
            try { $snapCheck = Get-ClientProcessSnapshot } catch { $snapCheck = $null }
            if ($null -eq $snapCheck -or -not [bool]$snapCheck.Valid) { throw "CLIENT_UNVERIFIED" }
            if ([bool]$snapCheck.Running) { throw "CLIENT_REPLACED" }
        }
    } elseif (Test-ClientRunning) {
        $snapCheck = $null
        try { $snapCheck = Get-ClientProcessSnapshot } catch { $snapCheck = $null }
        if ($null -eq $snapCheck -or -not [bool]$snapCheck.Valid) { throw "CLIENT_UNVERIFIED" }
        if ([bool]$snapCheck.Running) {
            $closeSeconds = Stop-Codex $snapCheck
            $didStop = $true
            if (Test-ClientRunning) { throw "Codex 未能退出，未写入任何文件" }
        }
    }
    return @{ DidStop = $didStop; CloseSeconds = $closeSeconds }
}

function Complete-RestartPostCommit($Execution, [string]$label, [string]$provider, [string]$targetModel, [bool]$didStop, [int]$closeSeconds, [string]$appliedCode = "", [bool]$launchWhenOffline = $false) {
    if ($script:testHooks -and $script:testHooks.AfterCommit) { & $script:testHooks.AfterCommit "switch" }
    $postSnap = $null
    try { $postSnap = Get-ClientProcessSnapshot } catch { $postSnap = $null }
    $cfgHashAfter = ""
    try { $cfgHashAfter = Get-FileSha256 $cfg } catch { $cfgHashAfter = "" }
    if ($null -eq $postSnap -or -not [bool]$postSnap.Valid) {
        Write-TrayLog ("[switch] " + $label + " model=" + $targetModel + " provider=" + $provider +
                       " 关闭=" + $closeSeconds + "s 配置已保存，无法确认客户端进程状态，跳过启动")
        return @{
            Outcome = "Pending"; Code = "ClientUnverified"; Mode = "Restart"; Changed = $true
            Provider = $provider; Model = $targetModel; Label = $label
            Reason = "配置已保存，无法确认客户端进程状态，当前生效状态待确认"
            Started = $false; StartConfirmed = $false; DidStop = $didStop; CloseSeconds = $closeSeconds
            ConfigWritten = $true; ConfigHash = $cfgHashAfter; ClientKey = ""
        }
    }
    if ([bool]$postSnap.Running) {
        Write-TrayLog ("[switch] " + $label + " model=" + $targetModel + " provider=" + $provider +
                       " 关闭=" + $closeSeconds + "s 配置已保存，检测到新启动的 Codex，跳过再次启动")
        return @{
            Outcome = "Pending"; Code = "ClientStartedDuringCommit"; Mode = "Restart"; Changed = $true
            Provider = $provider; Model = $targetModel; Label = $label
            Reason = "配置已保存，检测到新启动的 Codex，当前生效状态待确认"
            Started = $false; StartConfirmed = $false; DidStop = $didStop; CloseSeconds = $closeSeconds
            ConfigWritten = $true; ConfigHash = $cfgHashAfter; ClientKey = [string]$postSnap.Key
        }
    }
    if ($didStop -or $launchWhenOffline) {
        $ok = $false
        try { $ok = [bool](Start-Codex) }
        catch { Write-TrayLog ("[warn] 切换后启动 Codex 失败：" + $_.Exception.Message) }
        if ($ok) { try { Clear-DirectRestartPendingRecord } catch { } }
        Write-TrayLog ("[switch] " + $label + " model=" + $targetModel + " provider=" + $provider +
                       " 关闭=" + $closeSeconds + "s 启动=" + $(if ($ok) { "OK" } else { "未检出" }))
        $res = @{
            Outcome = "Applied"; Mode = "Restart"; Changed = $true; Model = $targetModel; Provider = $provider; Label = $label
            Started = $true; StartConfirmed = $ok; DidStop = $didStop; CloseSeconds = $closeSeconds; ConfigWritten = $true
        }
        if ($appliedCode) { $res["Code"] = $appliedCode }
        return $res
    }
    try { Clear-DirectRestartPendingRecord } catch { }
    Write-TrayLog ("[switch] " + $label + " model=" + $targetModel + " provider=" + $provider + " 离线已保存")
    $resOff = @{
        Outcome = "Applied"; Mode = "Restart"; Changed = $true; Model = $targetModel; Provider = $provider; Label = $label
        Started = $false; StartConfirmed = $true; DidStop = $false; CloseSeconds = 0; ConfigWritten = $true
    }
    if ($appliedCode) { $resOff["Code"] = $appliedCode }
    return $resOff
}

function Convert-RestartClientException($origErr, [string]$label, [string]$provider, [string]$targetModel) {
    $errText = [string]$origErr.Exception.Message
    if ($errText -eq "CLIENT_REPLACED") {
        return (New-SwitchStopResult "Blocked" "ClientChanged" $label $provider $targetModel "检测到新的 Codex 实例，已中止重启，请重新选择")
    }
    if ($errText -eq "CLIENT_EXITED") {
        return (New-SwitchStopResult "Blocked" "ClientChanged" $label $provider $targetModel "客户端状态已变化（执行期间已退出），已中止重启，请重新选择")
    }
    if ($errText -eq "CLIENT_UNVERIFIED") {
        return (New-SwitchStopResult "Blocked" "ClientChanged" $label $provider $targetModel "无法确认客户端进程状态，已中止切换，请重新选择")
    }
    if ($errText -eq "CLIENT_TIMEOUT") {
        return (New-SwitchStopResult "Blocked" "ClientTimeout" $label $provider $targetModel "Codex 客户端未在 12 秒内关闭，已取消切换。请先手动关闭 Codex 客户端后重试。")
    }
    return $null
}

function Invoke-RestartSwitch($plan, $Execution = $null) {
    $label = [string]$plan.Label
    $provider = [string]$plan.Provider
    if ($null -ne $Execution) {
        $basis = Test-RestartExecutionBasis $plan $Execution $label
        if (-not [bool]$basis.Ok) {
            return (New-SwitchStopResult ([string]$basis.Outcome) ([string]$basis.Code) $label ([string]$basis.Provider) ([string]$basis.Model) ([string]$basis.Reason))
        }
        if ($basis.Plan) {
            $plan = $basis.Plan
            $label = [string]$plan.Label
            $provider = [string]$plan.Provider
        }
    }
    $last = Get-LastModels
    $didStop = $false
    $closeSeconds = 0
    try {
        # 2) 先关再写：Codex 退出时不会再把内存里的旧配置覆盖回来
        $stopInfo = Stop-ClientBeforeSwitch $Execution $label $provider ([string]$plan.TargetModel)
        $didStop = [bool]$stopInfo.DidStop
        $closeSeconds = [int]$stopInfo.CloseSeconds

        # 3) 退出后重新取快照：文本、存在状态和摘要来自同一次读取
        $snap = Get-FileSnapshot $cfg
        $latest = [string]$snap.Text
        if ($script:testHooks -and $script:testHooks.AfterSnapshot) { & $script:testHooks.AfterSnapshot "switch" }

        $pstate2 = Get-ProviderDocumentState
        if ($pstate2.Status -eq "invalid") { throw $pstate2.Reason }
        $cstate2 = Get-CatalogState
        if ($cstate2.Status -ne "ok") { throw $cstate2.Reason }
        $rows2 = @($pstate2.Rows)
        $row2 = @($rows2 | Where-Object { [string]$_.Label -eq $label }) | Select-Object -First 1
        if (-not $row2 -or -not (Test-StrEq ([string]$row2.Provider) $provider)) {
            throw "菜单对应的提供商已变化，请重试"
        }
        $auth2 = Test-ProviderAuthPolicy $latest $provider
        if (-not $auth2.Ok) { throw (@($auth2.Problems) -join "；") }
        $ownership2 = New-ModelOwnership $rows2
        $resolved2 = Resolve-ProviderModel $row2 $last $ownership2 $cstate2
        if (@($resolved2.Problems).Count -gt 0) { throw (@($resolved2.Problems) -join "；") }
        $targetModel = [string]$resolved2.Model
        if ($null -ne $Execution -and -not (Test-StrEq $targetModel ([string]$Execution.TargetModel))) {
            throw "目标模型已变化，未写入任何文件，请重新选择"
        }

        $new = Set-TopLevelValue $latest "model" $targetModel
        $new = Set-TopLevelValue $new "model_provider" $provider
        if (-not (Test-ProviderSection $new $provider)) {
            throw ("config.toml 里缺少 [model_providers." + $provider + "] 段，未做任何改动")
        }

        # 离开时的提供商/模型也以退出后的快照为准，且必须通过归属校验才写入历史
        $leaveProv = Get-TopLevelValue $latest "model_provider"
        $leaveModel = Get-TopLevelValue $latest "model"
        $recordLeave2 = $false
        if ($leaveProv -and $leaveModel) {
            $leaveRow = @($rows2 | Where-Object { [string]$_.Provider -eq $leaveProv }) | Select-Object -First 1
            if ($leaveRow) {
                $chk2 = Test-ModelAllowed $leaveProv $leaveModel $leaveRow $ownership2 $cstate2
                if ($chk2.Ok) { $recordLeave2 = $true }
            }
        }

        # 4) 单文件事务：临时文件 + 预期快照 + 原子替换 + 回读断言
        $op = New-OperationId
        $ch = New-FileChange "config" $cfg $new $snap $op 0
        $cfgPath = $cfg
        $verify = {
            $back = [IO.File]::ReadAllText($cfgPath)
            if (-not (Test-TopLevelValue $back "model" $targetModel)) {
                throw ("写盘后回读 model 不是 " + $targetModel)
            }
            if (-not (Test-TopLevelValue $back "model_provider" $provider)) {
                throw ("写盘后回读 model_provider 不是 " + $provider)
            }
            if (-not (Test-ProviderSection $back $provider)) { throw "写盘后 provider 段不见了" }
        }.GetNewClosure()
        $preReplace = if ($null -ne $Execution) { New-RestartPreReplaceCallback } else { $null }
        Invoke-ChangeBatch @($ch) $op $verify $preReplace

        if ($recordLeave2) { $last[$leaveProv] = $leaveModel }
        $last[$provider] = $targetModel
        Save-LastModels $last

        return Complete-RestartPostCommit $Execution $label $provider $targetModel $didStop $closeSeconds "" $true
    } catch {
        $origErr = $_
        $clientResult = Convert-RestartClientException $origErr $label $provider ([string]$plan.TargetModel)
        if ($clientResult) { return $clientResult }
        # 只有本操作确实关过客户端、且配置已确认一致时才重新拉起
        if ($didStop -and -not $script:writeBlocked -and -not (Test-ClientRunning)) {
            try { [void](Start-Codex) } catch { }
        }
        throw $origErr
    }
}

function Invoke-HotPendingVerify($pendingRec) {
    $r = @{
        Outcome = "Pending"
        Code = ""
        Mode = "Hot"
        Changed = $false
        Retryable = $true
        Provider = [string]$pendingRec.Provider
        Model = [string]$pendingRec.Model
        Label = [string]$pendingRec.Provider
        Started = $false
        StartConfirmed = $false
        DidStop = $false
        CloseSeconds = 0
        Reason = ""
        ConfigWritten = $false
        RecordLeave = $false
        LeaveProvider = [string]$pendingRec.LeaveProvider
        LeaveModel = [string]$pendingRec.LeaveModel
    }
    $plan = @{
        Label = [string]$pendingRec.Provider
        Provider = [string]$pendingRec.Provider
        TargetModel = [string]$pendingRec.Model
        CurrentProvider = [string]$pendingRec.LeaveProvider
        CurrentModel = [string]$pendingRec.LeaveModel
        OldText = ""
        RecordLeave = $true
    }
    try {
        $snap = Get-FileSnapshot $cfg
        if ($snap.Existed) { $plan.OldText = [string]$snap.Text }
    } catch { }
    $res = Invoke-HotSwitch $plan -VerifyOnly -PendingRecord $pendingRec
    $opId = [string]$pendingRec.OpId
    if ($res.Outcome -eq "Applied") {
        try {
            Clear-HotPendingRecord -ExpectedOpId $opId
        } catch {
            $r.Reason = "切换已生效，但待核对记录清理失败，请重试"
            $r.ConfigWritten = $true
            $r.Code = "PendingCleanupFailed"
            return $r
        }
        $last = Get-LastModels
        if ($pendingRec.LeaveProvider -and $pendingRec.LeaveModel) {
            $last[[string]$pendingRec.LeaveProvider] = [string]$pendingRec.LeaveModel
        }
        $last[[string]$pendingRec.Provider] = [string]$pendingRec.Model
        Save-LastModels $last
        $res.Label = [string]$pendingRec.Provider
        return $res
    }
    if ($res.Outcome -eq "NotWritten") {
        try {
            Clear-HotPendingRecord -ExpectedOpId $opId
        } catch {
            $r.Reason = "上次写入未生效，但待核对记录清理失败，请重试"
            $r.Code = "PendingCleanupFailed"
            return $r
        }
        return $res
    }
    if ($res.Outcome -eq "Conflict") {
        if ([bool]$res.KeepPending) {
            $r.Reason = "待确认：" + [string]$res.Reason
            $r.ConfigWritten = [bool]$res.ConfigWritten
            $r.Code = [string]$res.Code
            return $r
        }
        try {
            Clear-HotPendingRecord -ExpectedOpId $opId
        } catch {
            $r.Reason = "切换冲突：" + [string]$res.Reason + "；待核对记录清理失败，请重试"
            $r.ConfigWritten = [bool]$res.ConfigWritten
            $r.Code = "PendingCleanupFailed"
            return $r
        }
        return $res
    }
    $r.Reason = "待确认：" + [string]$res.Reason
    $r.ConfigWritten = [bool]$res.ConfigWritten
    $r.Code = [string]$res.Code
    return $r
}

function Find-ProviderIdByLabelSafe([string]$label) {
    try {
        $ps = Get-ProviderDocumentState
        if ($ps.Status -eq "invalid") { return $null }
        $row = @($ps.Rows | Where-Object { [string]$_.Label -eq $label }) | Select-Object -First 1
        if ($row) { return [string]$row.Provider }
    } catch { }
    return $null
}

function Get-RestartPreflightDecision($pre) {
    if (-not $pre) {
        return @{ Allowed = $false; Outcome = "Blocked"; Code = "ConditionChanged"; Reason = "无法核对当前条件，已中止重启" }
    }
    $outcome = [string]$pre.Outcome
    $code = [string]$pre.Code
    $capCodes = @("NoEndpoint", "EndpointUnavailable", "NoCli", "ProxyStartFailed", "RouteUnverified", "NoDesktop")
    if ($outcome -eq "Ready") { return @{ Allowed = $true } }
    if ($outcome -eq "CapabilityUnavailable" -and ($capCodes -contains $code)) { return @{ Allowed = $true } }
    if ($outcome -eq "CapabilityUnavailable") {
        return @{ Allowed = $false; Outcome = "Blocked"; Code = "BlockReasonChanged"; Reason = ("无法确认热切换能力状态（" + $code + "），已中止重启") }
    }
    if ($outcome -ne "Blocked" -and $outcome -ne "Conflict" -and $outcome -ne "Pending") {
        $outcome = "Blocked"; $code = "ConditionChanged"
    }
    $reason = [string]$pre.Reason
    if (-not $reason) { $reason = "当前条件不允许切换，已中止重启" }
    return @{ Allowed = $false; Outcome = $outcome; Code = $code; Reason = $reason }
}

function New-SwitchStopResult([string]$outcome, [string]$code, [string]$label, [string]$provider, [string]$model, [string]$reason) {
    return @{
        Outcome = $outcome; Code = $code; Mode = "Restart"; Changed = $false
        Provider = $provider; Model = $model; Label = $label; Reason = $reason
        Started = $false; StartConfirmed = $false; DidStop = $false; CloseSeconds = 0
    }
}

function Switch-Provider([string]$label) {
    $modeId = Get-LiteGatewayModeIdFromLabel $label
    if ($modeId) { return Switch-LiteGatewayMode $modeId }
    if ($script:writeBlocked) { throw ("写入已暂停：" + $script:writeBlockedReason) }
    Enter-WriteLock
    try {
        $null = Refresh-HotPendingCache
        if ($script:hotPendingStatus -eq "corrupt") {
            return (New-SwitchStopResult "Blocked" "PendingCorrupt" $label "" "" ("待核对记录损坏，已暂停切换：" + [string]$script:hotPendingCorruptReason))
        }
        $pendingRec = $script:hotPending

        if ($pendingRec) {
            $verify = Invoke-HotPendingVerify $pendingRec
            if ($verify.Outcome -eq "Pending") {
                $rec = Read-HotPendingRecord
                if ($rec) {
                    $rec.Reason = [string]$verify.Reason
                    $script:hotPending = $rec
                }
                return $verify
            }
            if ($verify.Outcome -eq "Conflict") {
                return $verify
            }
            $clickedProv = Find-ProviderIdByLabelSafe $label
            if ($verify.Outcome -eq "Applied") {
                if ($clickedProv -and (Test-StrEq ([string]$pendingRec.Provider) $clickedProv)) {
                    return $verify
                }
            } elseif ($verify.Outcome -eq "NotWritten") {
                if ($clickedProv -and (Test-StrEq ([string]$pendingRec.Provider) $clickedProv)) {
                    return @{
                        Outcome = "Pending"; Code = "NotWritten"; Mode = "Hot"; Changed = $false; Retryable = $true
                        ConfigWritten = $false; Provider = $clickedProv; Model = [string]$pendingRec.Model; Label = $label
                        Started = $false; StartConfirmed = $false; DidStop = $false; CloseSeconds = 0
                        Reason = "上次写入未生效，请重试"
                    }
                }
            } else {
                return $verify
            }
        }

        $directPending = Get-DirectRestartPendingActive
        if ($directPending) {
            $clickedDirectProv = Find-ProviderIdByLabelSafe $label
            if ($clickedDirectProv -and (Test-StrEq ([string]$directPending.Provider) ([string]$clickedDirectProv))) {
                return @{
                    Outcome = "Pending"; Code = "DirectRestartPending"; Mode = "Restart"; Changed = $false
                    ConfigWritten = $true; Provider = [string]$directPending.Provider; Model = [string]$directPending.Model
                    Label = $label; Reason = "配置已保存，当前生效状态待确认"
                    Started = $false; StartConfirmed = $false; DidStop = $false; CloseSeconds = 0
                }
            }
        }

        $plan = Get-SwitchPlan $label
        if ($plan.AlreadyCurrent) {
            $last = Get-LastModels
            $last[$plan.Provider] = $plan.TargetModel
            Save-LastModels $last
            Write-TrayLog ("[switch] " + $label + " 已是当前项，保留当前模型 " + $plan.TargetModel)
            return @{ Outcome = "AlreadyCurrent"; Mode = "None"; Changed = $false; Model = $plan.TargetModel; Provider = $plan.Provider; Started = $false; StartConfirmed = $false; DidStop = $false; CloseSeconds = 0 }
        }
        if ($plan.NoChange) {
            if ($plan.RecordLeave) {
                $last = Get-LastModels
                $last[$plan.CurrentProvider] = $plan.CurrentModel
                Save-LastModels $last
            }
            Write-TrayLog ("[switch] " + $label + " 已是当前项，跳过重启")
            return @{ Outcome = "AlreadyCurrent"; Mode = "None"; Changed = $false; Model = $plan.TargetModel; Provider = $plan.Provider; Started = $false; StartConfirmed = $false; DidStop = $false; CloseSeconds = 0 }
        }

        $cfgNorm = ""
        try { $cfgNorm = [IO.Path]::GetFullPath($cfg).ToLowerInvariant() } catch { $cfgNorm = [string]$cfg }
        $clientSnap = $null
        try { $clientSnap = Get-ClientProcessSnapshot } catch { $clientSnap = $null }
        if ($null -eq $clientSnap -or -not [bool]$clientSnap.Valid -or [string]::IsNullOrWhiteSpace([string]$clientSnap.Key)) {
            return (New-SwitchStopResult "Blocked" "ClientChanged" $label ([string]$plan.Provider) ([string]$plan.TargetModel) "无法读取客户端进程状态，已中止重启，请重新选择")
        }
        $execHash = ""
        if ($plan.ConfigSnapshot -and [bool]$plan.ConfigSnapshot.Existed) { $execHash = [string]$plan.ConfigSnapshot.Hash }
        if ([string]::IsNullOrWhiteSpace($execHash)) {
            return (New-SwitchStopResult "Blocked" "ConfigChanged" $label ([string]$plan.Provider) ([string]$plan.TargetModel) "无法读取配置文件摘要，已中止重启，请重新选择")
        }
        $execution = @{
            ConfigPath = $cfgNorm
            ConfigHash = $execHash
            Provider = [string]$plan.Provider
            TargetModel = [string]$plan.TargetModel
            Label = $label
            InitiallyRunning = [bool]$clientSnap.Running
            ClientKey = [string]$clientSnap.Key
            ClientSnapshot = $clientSnap
        }
        if (-not [bool]$clientSnap.Running) {
            return Invoke-RestartSwitch $plan $execution
        }

        $pre = $null
        try { $pre = Get-HotPreflightState $plan } finally { if ($pre) { Close-HotBridgeQuiet $pre.Bridge } }
        $decision = Get-RestartPreflightDecision $pre
        if (-not [bool]$decision.Allowed) {
            $null = Refresh-HotPendingCache
            return (New-SwitchStopResult ([string]$decision.Outcome) ([string]$decision.Code) $label ([string]$plan.Provider) ([string]$plan.TargetModel) ([string]$decision.Reason))
        }

        if ($script:testHooks -and $script:testHooks.AfterPreflight) { & $script:testHooks.AfterPreflight }

        # 执行前复核：配置路径/快照摘要、客户端进程身份、目标提供商/模型
        $basis1 = Test-RestartExecutionBasis $plan $execution $label
        if (-not [bool]$basis1.Ok) {
            return (New-SwitchStopResult ([string]$basis1.Outcome) ([string]$basis1.Code) $label ([string]$basis1.Provider) ([string]$basis1.Model) ([string]$basis1.Reason))
        }
        $freshPlan = $basis1.Plan
        $pre2 = $null
        try { $pre2 = Get-HotPreflightState $freshPlan } finally { if ($pre2) { Close-HotBridgeQuiet $pre2.Bridge } }
        $decision2 = Get-RestartPreflightDecision $pre2
        if (-not [bool]$decision2.Allowed) {
            $null = Refresh-HotPendingCache
            return (New-SwitchStopResult ([string]$decision2.Outcome) ([string]$decision2.Code) $label ([string]$freshPlan.Provider) ([string]$freshPlan.TargetModel) ([string]$decision2.Reason))
        }
        if ($script:testHooks -and $script:testHooks.AfterSecondPreflight) { & $script:testHooks.AfterSecondPreflight }
        # Invoke-RestartSwitch 在首次停止动作前再次执行完整复核
        return Invoke-RestartSwitch $freshPlan $execution
    } finally {
        Exit-WriteLock
    }
}

function Get-LiteGatewayModeIdFromLabel([string]$label) {
    if ($label -eq "mode:official" -or $label -eq "official" -or $label -eq "ChatGPT账号登录" -or $label -eq "ChatGPT账号登录模式" -or $label -eq "ChatGPT账户登录") { return (Get-LiteGatewayModeOfficialId) }
    if ($label -eq "mode:api" -or $label -eq "api" -or $label -eq "API接入模式" -or $label -eq "API接入") { return (Get-LiteGatewayModeApiId) }
    return ""
}

function Get-LiteGatewayRowsForSwitch($rows, [string]$cfgText, $store) {
    $out = New-Object System.Collections.ArrayList
    foreach ($r in @($rows)) {
        $copy = @{}
        foreach ($k in $r.Keys) { $copy[$k] = $r[$k] }
        if (-not $r.Builtin) {
            $vals = Get-ProviderSectionValues $cfgText ([string]$r.Provider)
            $copy["BaseUrl"] = if ($vals -and $vals.base_url) { [string]$vals.base_url } else { "" }
            $copy["WireApi"] = if ($vals -and $vals.wire_api) { [string]$vals.wire_api } else { "responses" }
            $copy["Token"] = if ($vals -and $null -ne $vals.token) { [string]$vals.token } else { "" }
            if (-not $copy.Token -and $store) {
                $tok = Get-LiteGatewayCredentialForRow $store ([string]$r.Provider) ([string]$copy.BaseUrl)
                if ($tok) { $copy["Token"] = $tok }
            }
        }
        [void]$out.Add($copy)
    }
    return $out.ToArray()
}

function Resolve-LiteGatewayApiTarget($rows, $store, [string]$currentModel) {
    $available = @{}
    foreach ($r in @($rows)) {
        if ($r.Builtin) { continue }
        $info = Test-GatewayBaseUrl ([string]$r.BaseUrl)
        $cred = Get-LiteGatewayCredentialForRow $store ([string]$r.Provider) ([string]$r.BaseUrl)
        $wire = [string]$r.WireApi
        if (-not $wire) { $wire = "responses" }
        if (-not [bool]$info.Ok -or -not $cred -or $wire -ne "responses") { continue }
        foreach ($m in @($r.Models)) { if ([string]$m.Slug) { $available[[string]$m.Slug] = [string]$r.Provider } }
    }
    if ($available.Count -eq 0) { throw "没有可用模型：请检查第三方提供商的接口地址和 API Key" }
    if ($currentModel -and $available.ContainsKey($currentModel)) { return @{ Model = $currentModel; Provider = $available[$currentModel] } }
    $last = Get-LastModels
    foreach ($r in @($rows)) {
        if ($r.Builtin) { continue }
        $want = [string]$last[[string]$r.Provider]
        if ($want -and $available.ContainsKey($want) -and $available[$want] -eq [string]$r.Provider) { return @{ Model = $want; Provider = [string]$r.Provider } }
    }
    foreach ($r in @($rows)) {
        if ($r.Builtin) { continue }
        $preset = [string]$r.Preset
        if ($preset -and $available.ContainsKey($preset) -and $available[$preset] -eq [string]$r.Provider) { return @{ Model = $preset; Provider = [string]$r.Provider } }
    }
    foreach ($r in @($rows)) {
        if ($r.Builtin) { continue }
        foreach ($m in @($r.Models)) {
            $slug = [string]$m.Slug
            if ($slug -and $available.ContainsKey($slug) -and $available[$slug] -eq [string]$r.Provider) { return @{ Model = $slug; Provider = [string]$r.Provider } }
        }
    }
    throw "没有可用模型：请检查第三方提供商的接口地址和 API Key"
}

function New-LiteGatewayFileBackup([string]$path) {
    $snap = Get-FileSnapshot $path
    return @{ Path = $path; Existed = [bool]$snap.Existed; Text = [string]$snap.Text }
}

function Restore-LiteGatewayFileBackup($bak) {
    try {
        if (-not $bak) { return }
        if ($bak.Existed) {
            $dir = [IO.Path]::GetDirectoryName([string]$bak.Path)
            if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            Write-TextAtomicFile ([string]$bak.Path) ([string]$bak.Text) "litegw-rollback"
        } else {
            if (Test-Path -LiteralPath ([string]$bak.Path)) { Remove-Item -LiteralPath ([string]$bak.Path) -Force -ErrorAction SilentlyContinue }
        }
    } catch { }
}

function New-ModeSwitchResult([string]$outcome, [string]$code, [string]$label, [string]$provider, [string]$model, [string]$reason) {
    return @{
        Outcome = $outcome; Code = $code; Mode = "Restart"; Changed = $false
        Provider = $provider; Model = $model; Label = $label; Reason = $reason
        Started = $false; StartConfirmed = $false; DidStop = $false; CloseSeconds = 0
        ConfigWritten = $false
    }
}

function Invoke-SwitchToOfficialMode {
    $label = Get-LiteGatewayModeLabel (Get-LiteGatewayModeOfficialId)
    if ($script:writeBlocked) { return (New-ModeSwitchResult "Blocked" "WriteBlocked" $label "openai" "" ("写入已暂停：" + $script:writeBlockedReason)) }
    $cfgSnap = Get-FileSnapshot $cfg
    if (-not [bool]$cfgSnap.Existed) { throw "找不到 config.toml" }
    $text = [string]$cfgSnap.Text
    $pstate = Get-ProviderDocumentState
    if ($pstate.Status -eq "invalid") { throw $pstate.Reason }
    $rows = @($pstate.Rows)
    $last = Get-LastModels
    $target = ""
    $curProv = Get-TopLevelValue $text "model_provider"
    $curModel = Get-TopLevelValue $text "model"
    if ($curProv -eq "openai" -and $curModel) {
        $target = [string]$curModel
    }
    if (-not $target) {
        $want = [string]$last["openai"]
        if ($want) { $target = $want }
    }
    $existingStore = Read-LiteGatewaySecureStore
    $localTokForOwn = if ($existingStore -and $existingStore.Valid) { [string]$existingStore.LocalToken } else { "" }
    $managed = Get-LiteGatewayManagedState
    $newCfg = Apply-LiteGatewayOfficialConfig $text $target $managed $localTokForOwn
    $managedSnap0 = Get-FileSnapshot (Get-LiteGatewayManagedPath)
    if (Test-StrEq $newCfg $text) {
        # 已是官方模式：只尝试释放网关（有在途请求时保留）
        $stopWarning = ''
        try { $stop = Stop-LiteGatewayService; if (-not $stop.Ok) { $stopWarning = '已切换为 ChatGPT账号登录，但本地网关仍在处理请求或未能停止，稍后可在界面点击「停止网关」。' } } catch { $stopWarning = '已切换为 ChatGPT账号登录，但本地网关未能停止，稍后可在界面点击「停止网关」。' }
        if ($stopWarning) { Write-TrayLog ('[codex] ' + $stopWarning) }
        return (New-ModeSwitchResult "AlreadyCurrent" "AlreadyCurrent" $label "openai" $target $stopWarning)
    }

    $execInit = New-RestartExecutionSnapshot $label "openai" $target $cfgSnap (Get-LiteGatewayModeOfficialId)
    if (-not [bool]$execInit.Ok) { return $execInit.Result }
    $execution = $execInit.Execution
    if ([bool]$execution.InitiallyRunning) {
        if ($script:testHooks -and $script:testHooks.AfterPreflight) { & $script:testHooks.AfterPreflight }
        $preCheck = Test-RestartPreStopState $execution $label "openai" $target
        if (-not [bool]$preCheck.Ok) { return $preCheck.Result }
        if ($script:testHooks -and $script:testHooks.AfterSecondPreflight) { & $script:testHooks.AfterSecondPreflight }
        $preCheck2 = Test-RestartPreStopState $execution $label "openai" $target
        if (-not [bool]$preCheck2.Ok) { return $preCheck2.Result }
    }

    $didStop = $false
    $closeSeconds = 0
    try {
        $stopInfo = Stop-ClientBeforeSwitch $execution $label "openai" $target
        $didStop = [bool]$stopInfo.DidStop
        $closeSeconds = [int]$stopInfo.CloseSeconds

        $snapNow = Get-FileSnapshot $cfg
        $mSnapNow = Get-FileSnapshot (Get-LiteGatewayManagedPath)
        if ($script:testHooks -and $script:testHooks.AfterSnapshot) { & $script:testHooks.AfterSnapshot "switch" }
        if (-not [bool]$snapNow.Existed) { throw "config.toml 不存在" }
        if (([bool]$mSnapNow.Existed -ne [bool]$managedSnap0.Existed) -or ([bool]$mSnapNow.Existed -and -not (Test-StrEq ([string]$mSnapNow.Hash) ([string]$managedSnap0.Hash)))) {
            throw "托管状态文件在切换期间被外部修改，请重新选择"
        }
        $latest = [string]$snapNow.Text
        if (-not (Test-StrEq ([string](Get-TopLevelValue $latest "model_provider")) ([string]$curProv)) -or
            -not (Test-StrEq ([string](Get-TopLevelValue $latest "model")) ([string]$curModel))) {
            throw "config.toml 顶层配置在切换期间被修改，请重新选择"
        }
        $managedNow = Get-LiteGatewayManagedState
        $finalCfg = Apply-LiteGatewayOfficialConfig $latest $target $managedNow $localTokForOwn
        $managedNow.PendingGatewayGeneration = 0
        $managedNow.PendingGatewayError = ""
        $managedTextNow = ConvertTo-LiteGatewayManagedStateText $managedNow
        $op = New-OperationId
        $changes = New-Object System.Collections.ArrayList
        $idx = 0
        [void]$changes.Add((New-FileChange "managed" (Get-LiteGatewayManagedPath) $managedTextNow $mSnapNow $op $idx)); $idx++
        [void]$changes.Add((New-FileChange "config" $cfg $finalCfg $snapNow $op $idx)); $idx++
        $cfgPath = $cfg
        $targetModel = $target
        $expectCatalog = Get-LiteGatewayTopLevelAssignment $finalCfg "model_catalog_json"
        $expectCatalogPresent = [bool]$expectCatalog.Present
        $expectCatalogRaw = [string]$expectCatalog.Raw
        $verify = {
            $back = [IO.File]::ReadAllText($cfgPath)
            if (-not (Test-TopLevelValue $back "model_provider" "openai")) { throw "写盘后 model_provider 不是 openai" }
            if ($targetModel) {
                if (-not (Test-TopLevelValue $back "model" $targetModel)) { throw ("写盘后 model 不是 " + $targetModel) }
            } else {
                if ((Get-LiteGatewayTopLevelAssignment $back "model").Count -ne 0) { throw "写盘后仍存在顶层 model" }
            }
            $backCatalog = Get-LiteGatewayTopLevelAssignment $back "model_catalog_json"
            if ($expectCatalogPresent) {
                if (-not $backCatalog.Present -or ([string]$backCatalog.Raw -cne $expectCatalogRaw)) { throw "写盘后 model_catalog_json 与预期不一致" }
            } else {
                if ($backCatalog.Count -ne 0) { throw "写盘后仍存在 model_catalog_json" }
            }
        }.GetNewClosure()
        $preReplace = New-RestartPreReplaceCallback
        Invoke-ChangeBatch $changes.ToArray() $op $verify $preReplace
        try { Update-LiteGatewayRollbackManifest } catch { }
        if ($target) {
            $last = Get-LastModels
            $last["openai"] = $target
            Save-LastModels $last
        }
        $postRes = Complete-RestartPostCommit $execution $label "openai" $target $didStop $closeSeconds "ModeOfficial" $false
        if ([string]$postRes.Outcome -ne "Pending") {
            $stopWarning = ''
            try { $stop = Stop-LiteGatewayService; if (-not $stop.Ok) { $stopWarning = '已切换为 ChatGPT账号登录，但本地网关仍在处理请求或未能停止，稍后可在界面点击「停止网关」。' } } catch { $stopWarning = '已切换为 ChatGPT账号登录，但本地网关未能停止，稍后可在界面点击「停止网关」。' }
            if ($stopWarning) { $postRes.Reason = (([string]$postRes.Reason + ' ' + $stopWarning).Trim()); Write-TrayLog ('[codex] ' + $stopWarning) }
        }
        return $postRes
    } catch {
        $origErr = $_
        $clientResult = Convert-RestartClientException $origErr $label "openai" $target
        if ($clientResult) { return $clientResult }
        if ($didStop -and -not $script:writeBlocked -and -not (Test-ClientRunning)) {
            try { [void](Start-Codex) } catch { }
        }
        throw $origErr
    }
}

function Invoke-SwitchToApiMode {
    $label = Get-LiteGatewayModeLabel (Get-LiteGatewayModeApiId)
    if ($script:writeBlocked) { return (New-ModeSwitchResult "Blocked" "WriteBlocked" $label "swopway" "" ("写入已暂停：" + $script:writeBlockedReason)) }
    $cfgSnap = Get-FileSnapshot $cfg
    if (-not [bool]$cfgSnap.Existed) { throw "找不到 config.toml" }
    $text = [string]$cfgSnap.Text
    $pstate = Get-ProviderDocumentState
    if ($pstate.Status -eq "invalid") { throw $pstate.Reason }
    $baseRows = @($pstate.Rows)
    $existingStore = Read-LiteGatewaySecureStore
    if ($existingStore -and [bool]$existingStore.Exists -and -not [bool]$existingStore.Valid) {
        return (New-ModeSwitchResult "Blocked" "SecureStoreInvalid" $label "swopway" "" ("受保护凭据存储异常，已保留原文件：" + [string]$existingStore.Error))
    }
    $rows = @(Get-LiteGatewayRowsForSwitch $baseRows $text $existingStore)
    $curProv = Get-TopLevelValue $text "model_provider"
    $curModel = Get-TopLevelValue $text "model"
    if ($curProv -eq (Get-LiteGatewayProviderId)) {
        $syncRes = Sync-LiteGatewayRuntimeState
        if (-not [bool]$syncRes.Ok) {
            return (New-ModeSwitchResult "Blocked" "GatewayOffline" $label "swopway" $curModel ("网关离线：" + [string]$syncRes.Error))
        }
        $script:liteGatewayOffline = $false
        $script:liteGatewayOfflineReason = ""
        $recRes = New-ModeSwitchResult "AlreadyCurrent" "AlreadyCurrent" $label "swopway" $curModel ""
        $recRes["Recovered"] = [bool]$syncRes.Recovered
        return $recRes
    }

    $provSnap0 = Get-FileSnapshot $script:providersFile
    $securePath = Get-LiteGatewaySecurePath
    $projPath = Get-LiteGatewayCatalogPath
    $pointerPath = Get-LiteGatewayActivePath
    $managedPath = Get-LiteGatewayManagedPath
    $secureSnap0 = Get-FileSnapshot $securePath
    $projSnap0 = Get-FileSnapshot $projPath
    $pointerSnap0 = Get-FileSnapshot $pointerPath
    $managedSnap0 = Get-FileSnapshot $managedPath

    $managed0 = Get-LiteGatewayManagedState
    $null = Test-LiteGatewayProjectionOwnership $managed0
    $localTokForOwn = if ($existingStore -and $existingStore.Valid) { [string]$existingStore.LocalToken } else { "" }
    $null = Test-LiteGatewaySectionOwnership $text $managed0 $localTokForOwn

    $sync = Sync-LiteGatewayCredentialStore $rows $rows $text $text $existingStore
    $targetInfo = Resolve-LiteGatewayApiTarget $rows $sync.Store $curModel
    $targetModel = [string]$targetInfo.Model
    $targetProvider = [string]$targetInfo.Provider
    $null = Apply-LiteGatewayApiConfig $text $targetModel ([string]$sync.Store.LocalToken) $managed0

    $oldGen = Get-LiteGatewayCurrentGeneration
    $newGen = $oldGen + 1
    if ($newGen -lt 1) { $newGen = 1 }
    while (Test-Path -LiteralPath (Get-LiteGatewayRoutePath $newGen)) { $newGen++ }
    $routePath = Get-LiteGatewayRoutePath $newGen
    $instanceId = "lite-" + [Guid]::NewGuid().ToString("N").Substring(0, 10)
    $routeDoc = Build-LiteGatewayRouteDoc $rows $sync.Store $newGen $instanceId
    $routeText = ConvertTo-JsonPrettyText $routeDoc
    $projectionText = Get-LiteGatewayThirdPartyCatalogText $rows $routeDoc.routes
    $pointerText = Get-LiteGatewayActivePointerText $newGen
    $secureText = ConvertTo-LiteGatewaySecureStoreText $sync.Store
    $routeCheck = @(Get-ObjProp $routeDoc "routes")
    if (@($routeCheck | Where-Object { [string](Get-ObjProp $_ "slug") -eq $targetModel -and [bool](Get-ObjProp $_ "available") }).Count -eq 0) {
        throw ("目标模型 " + $targetModel + " 在本机网关不可用")
    }

    $gwDir = Get-LiteGatewayDir
    $didStop = $false
    $closeSeconds = 0
    $gatewayStartedPreflight = $false
    $committed = $false
    $stagingId = New-OperationId
    try {
        New-Item -ItemType Directory -Path $gwDir -Force | Out-Null
        $null = New-LiteGatewayStaging $stagingId $newGen $secureText $routeText

        $own = Test-LiteGatewayOwnership
        if ($own.State -eq "UnknownOrOccupied") {
            throw ("本机网关未就绪：" + [string]$own.Reason)
        }
        if ($own.State -eq "Owned" -or $own.State -eq "GenerationMismatch") {
            $ctrlTok = if ($existingStore -and $existingStore.Valid -and $existingStore.ControlToken) { [string]$existingStore.ControlToken } else { [string]$sync.Store.ControlToken }
            $pre = Invoke-LiteGatewayControl "preflight" "POST" @{ generation = $newGen; stagingId = $stagingId } $ctrlTok
            if (-not [bool]$pre.Ok) { throw ("本机网关未就绪：网关预校验失败：" + [string]$pre.Error) }
        } else {
            $startPre = Start-LiteGatewayService $stagingId $newGen ([string]$sync.Store.LocalToken) ([string]$sync.Store.ControlToken)
            if (-not [bool]$startPre.Ok) { throw ("本机网关未就绪：" + [string]$startPre.Error) }
            $gatewayStartedPreflight = [bool]$startPre.Started
        }

        $execInit = New-RestartExecutionSnapshot $label "swopway" $targetModel $cfgSnap (Get-LiteGatewayModeApiId)
        if (-not [bool]$execInit.Ok) {
            if ($gatewayStartedPreflight) { try { $null = Stop-LiteGatewayService ([string]$sync.Store.ControlToken) } catch { } }
            return $execInit.Result
        }
        $execution = $execInit.Execution
        if ([bool]$execution.InitiallyRunning) {
            if ($script:testHooks -and $script:testHooks.AfterPreflight) { & $script:testHooks.AfterPreflight }
            $preCheck = Test-RestartPreStopState $execution $label "swopway" $targetModel
            if (-not [bool]$preCheck.Ok) {
                if ($gatewayStartedPreflight) { try { $null = Stop-LiteGatewayService ([string]$sync.Store.ControlToken) } catch { } }
                return $preCheck.Result
            }
            if ($script:testHooks -and $script:testHooks.AfterSecondPreflight) { & $script:testHooks.AfterSecondPreflight }
            $preCheck2 = Test-RestartPreStopState $execution $label "swopway" $targetModel
            if (-not [bool]$preCheck2.Ok) {
                if ($gatewayStartedPreflight) { try { $null = Stop-LiteGatewayService ([string]$sync.Store.ControlToken) } catch { } }
                return $preCheck2.Result
            }
        }

        $stopInfo = Stop-ClientBeforeSwitch $execution $label "swopway" $targetModel
        $didStop = [bool]$stopInfo.DidStop
        $closeSeconds = [int]$stopInfo.CloseSeconds

        $snapNow = Get-FileSnapshot $cfg
        $provSnapNow = Get-FileSnapshot $script:providersFile
        $secureSnapNow = Get-FileSnapshot $securePath
        $projSnapNow = Get-FileSnapshot $projPath
        $pointerSnapNow = Get-FileSnapshot $pointerPath
        $managedSnapNow = Get-FileSnapshot $managedPath
        if ($script:testHooks -and $script:testHooks.AfterSnapshot) { & $script:testHooks.AfterSnapshot "switch" }

        if (-not [bool]$snapNow.Existed) { throw "config.toml 不存在" }
        foreach ($pair in @(
            @{ Name = ".tray-providers.json"; A = $provSnap0; B = $provSnapNow },
            @{ Name = "secure.json"; A = $secureSnap0; B = $secureSnapNow },
            @{ Name = "swopway-models.json"; A = $projSnap0; B = $projSnapNow },
            @{ Name = "active.json"; A = $pointerSnap0; B = $pointerSnapNow },
            @{ Name = ".tray-swopway.json"; A = $managedSnap0; B = $managedSnapNow }
        )) {
            if (([bool]$pair.A.Existed -ne [bool]$pair.B.Existed) -or ([bool]$pair.A.Existed -and -not (Test-StrEq ([string]$pair.A.Hash) ([string]$pair.B.Hash)))) {
                throw ($pair.Name + " 在切换期间被外部修改，已中止切换以免覆盖")
            }
        }

        $latest = [string]$snapNow.Text
        if (-not (Test-StrEq ([string](Get-TopLevelValue $latest "model_provider")) ([string]$curProv)) -or
            -not (Test-StrEq ([string](Get-TopLevelValue $latest "model")) ([string]$curModel))) {
            throw "config.toml 顶层配置在切换期间被修改，请重新选择"
        }
        $managedNow = Get-LiteGatewayManagedState
        $null = Test-LiteGatewayProjectionOwnership $managedNow
        $null = Test-LiteGatewaySectionOwnership $latest $managedNow $localTokForOwn
        $finalCfg = Apply-LiteGatewayApiConfig $latest $targetModel ([string]$sync.Store.LocalToken) $managedNow
        $finalCfg = Remove-MigratedProviderTokensExact $finalCfg $sync.MigratedBindings $rows
        $managedNow.ProjectionManaged = $true
        $managedNow.ProjectionHash = Get-TextSha256 $projectionText
        $managedNow.PendingGatewayGeneration = 0
        $managedNow.PendingGatewayError = ""
        $managedText = ConvertTo-LiteGatewayManagedStateText $managedNow

        $op = New-OperationId
        $changes = New-Object System.Collections.ArrayList
        $idx = 0
        if ((-not $secureSnapNow.Existed) -or -not (Test-StrEq ([string]$secureSnapNow.Text) $secureText)) {
            [void]$changes.Add((New-FileChange "secure" $securePath $secureText $secureSnapNow $op $idx)); $idx++
        }
        [void]$changes.Add((New-FileChange "projection" $projPath $projectionText $projSnapNow $op $idx)); $idx++
        $routeSnapNow = Get-FileSnapshot $routePath
        [void]$changes.Add((New-FileChange "routes" $routePath $routeText $routeSnapNow $op $idx)); $idx++
        [void]$changes.Add((New-FileChange "pointer" $pointerPath $pointerText $pointerSnapNow $op $idx)); $idx++
        [void]$changes.Add((New-FileChange "managed" $managedPath $managedText $managedSnapNow $op $idx)); $idx++
        [void]$changes.Add((New-FileChange "config" $cfg $finalCfg $snapNow $op $idx)); $idx++

        $cfgPath = $cfg
        $verifyTarget = $targetModel
        $secureOutPath = $securePath
        $projOutPath = $projPath
        $pointerOutPath = $pointerPath
        $routeOutPath = $routePath
        $verifyBindings = $sync.MigratedBindings
        $verifyGen = $newGen
        $verify = {
            $back = [IO.File]::ReadAllText($cfgPath)
            if (-not (Test-TopLevelValue $back "model_provider" "swopway")) { throw "写盘后 model_provider 不是 swopway" }
            if (-not (Test-TopLevelValue $back "model" $verifyTarget)) { throw ("写盘后 model 不是 " + $verifyTarget) }
            if (-not (Test-ProviderSection $back "swopway")) { throw "写盘后缺少 swopway 提供商段" }
            if (-not (Test-Path -LiteralPath $secureOutPath)) { throw "写盘后缺少受保护凭据存储" }
            $backStore = Read-LiteGatewaySecureStore $secureOutPath
            if (-not $backStore.Valid) { throw "写盘后受保护凭据存储不可读" }
            foreach ($mid in @($verifyBindings.Keys)) {
                $mb = $verifyBindings[$mid]
                if (-not $backStore.Credentials.ContainsKey($mid) -or
                    ([string]$backStore.Credentials[$mid].BaseUrl -cne [string]$mb.BaseUrl) -or
                    ([string]$backStore.Credentials[$mid].Token -cne [string]$mb.Token)) {
                    throw ("写盘后受保护凭据绑定回读不一致：" + $mid)
                }
                $valsAfter = Get-ProviderSectionValues $back $mid
                if ($valsAfter -and $valsAfter.token) { throw ("写盘后仍有未移除的明文密钥：" + $mid) }
            }
            if (-not (Test-Path -LiteralPath $projOutPath)) { throw "写盘后缺少第三方模型投影" }
            if (-not (Test-Path -LiteralPath $routeOutPath)) { throw "写盘后缺少网关路由快照" }
            $ptrDoc = ConvertFrom-JsonSafe ([IO.File]::ReadAllText($pointerOutPath))
            if (-not $ptrDoc -or [int](Get-ObjProp $ptrDoc "generation") -ne $verifyGen) { throw "写盘后活动代次指针不一致" }
        }.GetNewClosure()
        $preReplace = New-RestartPreReplaceCallback
        Invoke-ChangeBatch $changes.ToArray() $op $verify $preReplace
        $committed = $true

        try { Set-LiteGatewayUserOnlyAclSafe $securePath } catch { }
        foreach ($ch in @($changes)) {
            if ($ch.Kind -eq "secure" -and $ch.Backup) { try { Set-LiteGatewayUserOnlyAclSafe ([string]$ch.Backup) } catch { } }
        }
        try { Update-LiteGatewayRollbackManifest } catch { }
        $last = Get-LastModels
        if ($curProv -eq "openai" -and $curModel) {
            $last["openai"] = $curModel
        }
        $last[$targetProvider] = $targetModel
        Save-LastModels $last

        $actRes = Invoke-LiteGatewayPostCommit $newGen
        if (-not [bool]$actRes.Ok) {
            try {
                $managedPost = Get-LiteGatewayManagedState
                $managedPost.PendingGatewayGeneration = [int]$newGen
                $managedPost.PendingGatewayError = [string]$actRes.Error
                Write-TextAtomicFile $managedPath (ConvertTo-LiteGatewayManagedStateText $managedPost) "managed"
            } catch { }
            $script:liteGatewayOffline = $true
            $script:liteGatewayOfflineReason = "网关未生效"
            $actErrText = if ([string]$actRes.Error) { [string]$actRes.Error } else { "激活新代次失败" }
            if (-not $actErrText.StartsWith("已保存")) { $actErrText = "已保存，网关未生效：" + $actErrText }
            return @{
                Outcome = "Blocked"; Code = "GatewayActivationFailed"; Mode = "Restart"; Changed = $true
                Provider = "swopway"; Model = $targetModel; Label = $label
                Reason = $actErrText
                Started = $false; StartConfirmed = $false; DidStop = $didStop; CloseSeconds = $closeSeconds
                ConfigWritten = $true
            }
        }

        $script:liteGatewayOffline = $false
        $script:liteGatewayOfflineReason = ""
        return Complete-RestartPostCommit $execution $label "swopway" $targetModel $didStop $closeSeconds "ModeApi" $false
    } catch {
        $origErr = $_
        $errMsg = [string]$origErr.Exception.Message
        if (-not $committed -and $gatewayStartedPreflight) {
            try { $null = Stop-LiteGatewayService ([string]$sync.Store.ControlToken) } catch { }
        }
        if (-not $committed) {
            $clientResult = Convert-RestartClientException $origErr $label "swopway" $targetModel
            if ($clientResult) { return $clientResult }
        }
        if ($didStop -and -not $script:writeBlocked -and -not (Test-ClientRunning)) {
            try { [void](Start-Codex) } catch { }
        }
        if ($errMsg.StartsWith("本机网关未就绪") -or $errMsg.StartsWith("网关") -or $errMsg.StartsWith("目标模型")) {
            return (New-ModeSwitchResult "Blocked" "GatewayNotReady" $label "swopway" $targetModel $errMsg)
        }
        throw $origErr
    } finally {
        Remove-LiteGatewayStaging $stagingId
    }
}

function Switch-LiteGatewayMode([string]$modeId) {
    if ($script:writeBlocked) { throw ("写入已暂停：" + $script:writeBlockedReason) }
    if (-not $script:test) { try { $null = New-LiteGatewayPreReleaseBackup } catch { } }
    Enter-WriteLock
    try {
        $null = Refresh-HotPendingCache
        if ($script:hotPendingStatus -eq "corrupt") {
            return (New-SwitchStopResult "Blocked" "PendingCorrupt" $modeId "" "" ("待核对记录损坏，已暂停切换：" + [string]$script:hotPendingCorruptReason))
        }
        $direct = Get-DirectRestartPendingActive
        if ($direct) {
            $curMode = Get-LiteGatewayCurrentModeFromText ([IO.File]::ReadAllText($cfg))
            $wantedProv = if ($modeId -eq (Get-LiteGatewayModeApiId)) { Get-LiteGatewayProviderId } else { "openai" }
            if ([string]$direct.Provider -eq $wantedProv) {
                return @{
                    Outcome = "Pending"; Code = "DirectRestartPending"; Mode = "Restart"; Changed = $false
                    ConfigWritten = $true; Provider = [string]$direct.Provider; Model = [string]$direct.Model
                    Label = (Get-LiteGatewayModeLabel $modeId); Reason = "配置已保存，当前生效状态待确认"
                    Started = $false; StartConfirmed = $false; DidStop = $false; CloseSeconds = 0
                }
            }
        }
        if ($modeId -eq (Get-LiteGatewayModeOfficialId)) { return Invoke-SwitchToOfficialMode }
        if ($modeId -eq (Get-LiteGatewayModeApiId)) { return Invoke-SwitchToApiMode }
        throw ("未知模式：" + $modeId)
    } finally { Exit-WriteLock }
}

function Get-WorkerSourceText([string]$fileName) {
    $candidates = New-Object System.Collections.ArrayList
    if ($script:workerSourceDir) { [void]$candidates.Add([string]$script:workerSourceDir) }
    if ($script:appDir) { [void]$candidates.Add([string]$script:appDir) }
    foreach ($d in $candidates) {
        $p = Join-Path $d $fileName
        if (Test-Path -LiteralPath $p) { return [IO.File]::ReadAllText($p) }
    }
    return $null
}

function Get-WorkerFunctionTexts {
    $list = New-Object System.Collections.ArrayList
    if (-not $script:workerFunctionCache) { $script:workerFunctionCache = @{} }
    foreach ($file in @("tray.ps1", "settings.ps1", "claude_ctl.ps1", "codex_ctl.ps1", "diagnostics.ps1")) {
        $text = Get-WorkerSourceText $file
        if (-not $text) { continue }
        $cached = $script:workerFunctionCache[$file]
        if (-not $cached -or -not (Test-StrEq $cached.Source $text)) {
            $tokens = $null; $parseErrors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($text, [ref]$tokens, [ref]$parseErrors)
            if ($parseErrors.Count -gt 0) { continue }
            $funcs = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)
            $entries = foreach ($f in $funcs) {
                $body = ([string]$f.Body.Extent.Text).Trim()
                if ($body.StartsWith("{") -and $body.EndsWith("}")) {
                    $body = $body.Substring(1, $body.Length - 2)
                }
                $paramText = (@($f.Parameters | ForEach-Object { [string]$_.Extent.Text }) -join ", ")
                if ($paramText) { $body = "param(" + $paramText + ")`n" + $body }
                @{ Name = [string]$f.Name; Text = $body }
            }
            $cached = @{ Source = $text; Entries = @($entries) }
            $script:workerFunctionCache[$file] = $cached
        }
        $list.AddRange($cached.Entries)
    }
    $overrideNames = @("Test-ClientRunning", "Stop-Codex", "Start-Codex", "Write-TrayLog", "Open-CodexBridge", "Invoke-CodexRpc", "Close-CodexBridge", "Get-HotDesktopObservation", "Read-Text", "Write-Utf8")
    foreach ($name in $overrideNames) {
        $cmd = Get-Command $name -CommandType Function -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $cmd) { continue }
        $found = $false
        for ($i = 0; $i -lt $list.Count; $i++) {
            if ([string]($list[$i].Name) -eq $name) {
                $list[$i] = @{ Name = $name; Text = $cmd.ScriptBlock.ToString() }
                $found = $true
                break
            }
        }
        if (-not $found) { [void]$list.Add(@{ Name = $name; Text = $cmd.ScriptBlock.ToString() }) }
    }
    return $list.ToArray()
}

function Get-SafeWorkerReasonText([string]$text) {
    if ($null -eq $text) { return "" }
    $s = ([string]$text -replace "[\r\n]+", " ").Trim()
    if ($s.Length -gt 300) { $s = $s.Substring(0, 300) + "…" }
    return $s
}

function Initialize-WorkerTestHooks {
    if (-not ($script:testHooks -is [System.Collections.IDictionary])) { return }
    foreach ($hk in @($script:testHooks.Keys)) {
        $hv = $script:testHooks[$hk]
        if ($hv -is [System.Collections.IDictionary] -and $hv.Contains("__MpscSbText")) {
            $script:testHooks[$hk] = [scriptblock]::Create([string]$hv["__MpscSbText"])
        } elseif ($hv -is [scriptblock]) {
            $script:testHooks[$hk] = [scriptblock]::Create($hv.ToString())
        }
    }
}

function New-WorkerJob([string]$workerScript, $argValues) {
    $iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault2()
    foreach ($f in @(Get-WorkerFunctionTexts)) {
        $iss.Commands.Add([System.Management.Automation.Runspaces.SessionStateFunctionEntry]::new([string]$f.Name, [string]$f.Text))
    }
    $hasTest = [bool](Get-Variable -Name test -Scope Script -ErrorAction SilentlyContinue)
    $workerHooks = $null
    if ($hasTest -and $script:testHooks) {
        $workerHooks = @{}
        foreach ($hk in @($script:testHooks.Keys)) {
            $hv = $script:testHooks[$hk]
            if ($hv -is [scriptblock]) { $workerHooks[$hk] = @{ __MpscSbText = $hv.ToString() } }
            else { $workerHooks[$hk] = $hv }
        }
    }
    $vars = @{
        cfg = $cfg
        catalog = $catalog
        lastModelFile = $lastModelFile
        providersFile = $script:providersFile
        pendingFile = $script:pendingFile
        codexRoot = $script:codexRoot
        procName = $script:procName
        builtinProviders = $script:builtinProviders
        appId = $appId
        writeBlocked = $script:writeBlocked
        writeBlockedReason = $script:writeBlockedReason
        writeLocked = $false
        busy = $false
        hotPending = $null
        hotPendingStatus = "missing"
        hotPendingCorruptReason = ""
        hotCapability = $null
        hotVerifiedProfiles = $script:hotVerifiedProfiles
        hotTestData = $script:hotTestData
        lastBridgeFailure = $null
        testHooks = $workerHooks
        test = $(if ($hasTest) { $script:test } else { $null })
    }
    foreach ($extra in @("logLines", "fakeHot", "gwStub", "workerSourceDir", "fakeDesktopObservation", "mpscGatewayDir", "mpscAppDir", "mpscNativeUiDir", "liteGatewayLaunchSpec", "templateFile", "lgInstallRoot", "lgGatewayDir", "lgClaudeConfigPath", "claudeConfigLibraryDir", "claudePortCache")) {
        $v = Get-Variable -Name $extra -Scope Script -ErrorAction SilentlyContinue
        if ($v) { $vars[$extra] = $v.Value }
    }
    foreach ($k in @($vars.Keys)) {
        $iss.Variables.Add([System.Management.Automation.Runspaces.SessionStateVariableEntry]::new($k, $vars[$k], ""))
    }
    $rs = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace($iss)
    $rs.Open()
    $ps = [System.Management.Automation.PowerShell]::Create()
    $ps.Runspace = $rs
    $box = [hashtable]::Synchronized(@{
        Result = $null; Error = $null; Done = $false
        WriteBlocked = $false; WriteBlockedReason = ""; ErrorType = ""
    })
    $null = $ps.AddScript($workerScript).AddArgument($box)
    foreach ($a in @($argValues)) { $null = $ps.AddArgument($a) }
    try {
        $handle = $ps.BeginInvoke()
    } catch {
        try { $ps.Dispose() } catch { }
        try { $rs.Close(); $rs.Dispose() } catch { }
        throw
    }
    return @{ PS = $ps; Runspace = $rs; Handle = $handle; Box = $box }
}

function Start-SwitchWorker([string]$label) {
    $workerScript = @'
param($box, $label)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try {
    Initialize-WorkerTestHooks
    $out = @(Switch-Provider $label)
    if ($out.Count -eq 1) {
        $box.Result = $out[0]
    } elseif ($out.Count -gt 1) {
        $box.Result = $out
    }
} catch {
    $box.Error = [string]$_.Exception.Message
    try { $box.ErrorType = $_.Exception.GetType().Name } catch { }
} finally {
    try {
        $box.WriteBlocked = [bool]$script:writeBlocked
        $box.WriteBlockedReason = Get-SafeWorkerReasonText ([string]$script:writeBlockedReason)
    } catch { }
    $box.Done = $true
}
'@
    $job = New-WorkerJob $workerScript @($label)
    $job.Label = $label
    return $job
}

function Start-StartupPendingVerify {
    if ($script:startupVerifyJob) { return $false }
    $null = Refresh-HotPendingCache
    if ($script:hotPendingStatus -ne "valid" -or -not $script:hotPending) { return $false }
    $startupScript = @'
param($box)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try {
    Initialize-WorkerTestHooks
    $null = Refresh-HotPendingCache
    if ($script:hotPendingStatus -eq "valid" -and $script:hotPending) {
        $out = @(Invoke-HotPendingVerify $script:hotPending)
        if ($out.Count -eq 1) { $box.Result = $out[0] } elseif ($out.Count -gt 1) { $box.Result = $out }
    } else {
        $box.Result = @{ Outcome = "None"; Reason = "" }
    }
} catch {
    $box.Error = [string]$_.Exception.Message
    try { $box.ErrorType = $_.Exception.GetType().Name } catch { }
} finally {
    try {
        $box.WriteBlocked = [bool]$script:writeBlocked
        $box.WriteBlockedReason = Get-SafeWorkerReasonText ([string]$script:writeBlockedReason)
    } catch { }
    $box.Done = $true
}
'@
    $job = New-WorkerJob $startupScript @()
    $script:startupVerifyJob = $job
    if (-not $script:startupVerifyTimer) {
        $script:startupVerifyTimer = New-Object System.Windows.Forms.Timer
        $script:startupVerifyTimer.Interval = 50
        $script:startupVerifyTimer.Add_Tick({
            try { [void](Complete-StartupVerifyJob) }
            catch { Write-TrayLog ("[error] 轮询启动核对失败：" + $_.Exception.Message) }
        })
    }
    $script:startupVerifyTimer.Start()
    return $true
}

function Complete-StartupVerifyJob {
    if (-not $script:startupVerifyJob) { return $false }
    $job = $script:startupVerifyJob
    if (-not $job.Handle.IsCompleted) { return $false }
    $script:startupVerifyJob = $null
    if ($script:startupVerifyTimer) { try { $script:startupVerifyTimer.Stop() } catch { } }
    $endErr = $null
    $streamErrs = @()
    try { $null = $job.PS.EndInvoke($job.Handle) } catch { $endErr = $_.Exception }
    try { $streamErrs = @($job.PS.Streams.Error) } catch { }
    try { $job.PS.Dispose() } catch { }
    try { $job.Runspace.Close() } catch { }
    try { $job.Runspace.Dispose() } catch { }
    $box = $job.Box
    if ([bool]$box.WriteBlocked) {
        $script:writeBlocked = $true
        if ([string]$box.WriteBlockedReason) { $script:writeBlockedReason = [string]$box.WriteBlockedReason }
    }
    $errMsg = ""
    if ($box.Error) { $errMsg = [string]$box.Error }
    elseif ($endErr) { $errMsg = [string]$endErr.Message }
    elseif ($streamErrs.Count -gt 0) { $errMsg = [string]$streamErrs[0].Exception.Message }
    if ((($endErr) -or ($streamErrs.Count -gt 0) -or (-not $box.Done)) -and -not $script:writeBlocked) {
        if ($script:pendingFile -and (Test-Path -LiteralPath $script:pendingFile)) {
            $script:writeBlocked = $true
            $script:writeBlockedReason = "启动核对异常退出，存在未完成的恢复清单，请重启托盘恢复"
        }
    }
    if ($errMsg) { Write-TrayLog ("[error] 启动核对待确认项失败：" + (Get-SafeWorkerReasonText $errMsg)) }
    $null = Refresh-HotPendingCache
    $res = $box.Result
    if ($res -and [string]$res.Outcome -eq "Pending") {
        $rec = Read-HotPendingRecord
        if ($rec) {
            $rec.Reason = [string]$res.Reason
            $script:hotPending = $rec
        }
    } elseif ($res -and [string]$res.Reason -and -not $errMsg) {
        $rec = Read-HotPendingRecord
        if ($rec) {
            $rec.Reason = [string]$res.Reason
            $script:hotPending = $rec
        }
    }
    try { Build-Menu } catch { }
    return $true
}

function Show-SwitchOutcome([string]$label, $r) {
    if ($null -eq $r) {
        try { $script:ni.ShowBalloonTip(5000, $script:appName, "切换状态未确认", [Windows.Forms.ToolTipIcon]::None) } catch { }
        return
    }
    $displayLabel = if ($r.Label) { [string]$r.Label } else { $label }
    switch ([string]$r.Outcome) {
        "Applied" {
            if ($r.Started -and -not $r.StartConfirmed) {
                try {
                    $script:ni.ShowBalloonTip(5000, $script:appName,
                        ("配置已切到 " + $displayLabel + "，但没检测到 Codex 启动，请手动打开"),
                        [Windows.Forms.ToolTipIcon]::None)
                } catch { }
            } else {
                Show-TrayBalloon 2500 $script:appName ("已切换到 " + $displayLabel) ([Windows.Forms.ToolTipIcon]::Info) $false
            }
        }
        "AlreadyCurrent" {
            $alreadyMsg = if ([bool]$r.Recovered) { "已恢复本机网关（" + $displayLabel + "）" } else { $displayLabel + " 已经是当前提供商" }
            Show-TrayBalloon 2500 $script:appName $alreadyMsg ([Windows.Forms.ToolTipIcon]::Info) $false
        }
        "Pending" {
            $reasonText = [string]$r.Reason
            $tip = if ([string]$r.Code -eq "ClientStartedDuringCommit" -or [string]$r.Code -eq "ClientUnverified" -or $reasonText.StartsWith("配置已保存")) { "" }
                   elseif ($r.ConfigWritten) { "配置已写入但尚未确认生效：" }
                   else { "切换待确认：" }
            try { $script:ni.ShowBalloonTip(5000, $script:appName, ($tip + $reasonText), [Windows.Forms.ToolTipIcon]::None) } catch { }
        }
        "Blocked" {
            Write-TrayLog ("[blocked] " + $displayLabel + " : " + [string]$r.Reason)
            $blockedMsg = if ([string]$r.Code -eq "GatewayActivationFailed") { [string]$r.Reason } else { "无法切换：" + [string]$r.Reason }
            try { $script:ni.ShowBalloonTip(6000, $script:appName, $blockedMsg, [Windows.Forms.ToolTipIcon]::None) } catch { }
        }
        "Conflict" {
            Write-TrayLog ("[conflict] " + $label + " : " + [string]$r.Reason)
            try { $script:ni.ShowBalloonTip(6000, $script:appName, ("切换冲突：" + [string]$r.Reason), [Windows.Forms.ToolTipIcon]::None) } catch { }
        }
        default {
            try { $script:ni.ShowBalloonTip(5000, $script:appName, ("切换状态未确认：" + [string]$r.Reason), [Windows.Forms.ToolTipIcon]::None) } catch { }
        }
    }
}

$script:pendingCodexModeRequestId = 0

function Send-CodexModePayload([string]$type, [int]$requestId, [bool]$ok, [string]$message) {
    $st = New-CodexStatusResult $ok $message
    $payload = @{
        type                = $type
        ok                  = [bool]$st.Ok
        message             = [string]$st.Message
        currentProvider     = [string]$st.CurrentProvider
        pendingProvider     = [string]$st.PendingProvider
        pendingReason       = [string]$st.PendingReason
        gatewayOnline       = [bool]$st.GatewayOnline
        gatewayStatusReason = [string]$st.GatewayStatusReason
    }
    if ($requestId -gt 0) { $payload['requestId'] = $requestId }
    $null = Send-NativeUi $payload
}

function Finish-SwitchUi([bool]$SwitchOk = $true, [string]$SwitchMessage = "") {
    if ($script:switchUiAcquired) {
        Exit-UiBusy $true
        $script:switchUiAcquired = $false
    }
    try { Build-Menu } catch { try { $script:ni.Text = $script:appName } catch { } }
    if ($script:pendingCodexModeRequestId -gt 0) {
        $reqId = [int]$script:pendingCodexModeRequestId
        $script:pendingCodexModeRequestId = 0
        Send-CodexModePayload 'codexModeResult' $reqId $SwitchOk $SwitchMessage
    }
    if ($script:nativeUiReady) {
        Send-CodexModePayload 'codexStatusPush' 0 $SwitchOk $SwitchMessage
    }
}

function Complete-SwitchJob {
    if (-not $script:switchJob) { return $false }
    $job = $script:switchJob
    if (-not $job.Handle.IsCompleted) { return $false }
    $script:switchJob = $null
    if ($script:switchTimer) { try { $script:switchTimer.Stop() } catch { } }
    $endErr = $null
    $streamErrs = @()
    try { $null = $job.PS.EndInvoke($job.Handle) } catch { $endErr = $_.Exception }
    try { $streamErrs = @($job.PS.Streams.Error) } catch { }
    try { $job.PS.Dispose() } catch { }
    try { $job.Runspace.Close() } catch { }
    try { $job.Runspace.Dispose() } catch { }
    $box = $job.Box
    # 先合并工作线程的暂停状态，再做错误提示或释放 busy
    if ([bool]$box.WriteBlocked) {
        $script:writeBlocked = $true
        if ([string]$box.WriteBlockedReason) { $script:writeBlockedReason = [string]$box.WriteBlockedReason }
    }
    $errMsg = ""
    if ($box.Error) { $errMsg = [string]$box.Error }
    elseif ($endErr) { $errMsg = [string]$endErr.Message }
    elseif ($streamErrs.Count -gt 0) { $errMsg = [string]$streamErrs[0].Exception.Message }
    if ((($endErr) -or ($streamErrs.Count -gt 0) -or (-not $box.Done)) -and -not $script:writeBlocked) {
        if ($script:pendingFile -and (Test-Path -LiteralPath $script:pendingFile)) {
            $script:writeBlocked = $true
            $script:writeBlockedReason = "工作线程异常退出，存在未完成的恢复清单，请重启托盘恢复"
        }
    }
    if (-not $box.Done -and -not $errMsg) { $errMsg = "切换工作线程未正常完成" }
    $null = Refresh-HotPendingCache
    if ($errMsg) {
        $safeMsg = Get-SafeWorkerReasonText $errMsg
        Write-TrayLog ("[error] " + $job.Label + " : " + $safeMsg)
        if ($script:writeBlocked) {
            Write-TrayLog ("[blocked] 写入已暂停：" + (Get-SafeWorkerReasonText ([string]$script:writeBlockedReason)))
        }
        try { $script:ni.ShowBalloonTip(6000, $script:appName, ("切换失败：" + $safeMsg), [Windows.Forms.ToolTipIcon]::None) } catch { }
        Finish-SwitchUi $false ("切换失败：" + $safeMsg)
        return $true
    }
    $r = $box.Result
    if ($r) {
        $outcomeR = [string]$r.Outcome
        $codeR = [string]$r.Code
        if ($outcomeR -eq "Pending" -and ($codeR -eq "ClientStartedDuringCommit" -or $codeR -eq "ClientUnverified")) {
            Save-DirectRestartPendingResult ([string]$job.Label) $r
        } elseif (($outcomeR -eq "Applied" -and [bool]$r.StartConfirmed) -or $outcomeR -eq "AlreadyCurrent") {
            Clear-DirectRestartPendingRecord
            $script:liteGatewayOffline = $false
            $script:liteGatewayOfflineReason = ""
        } elseif ($outcomeR -eq "Blocked" -and ($codeR -eq "GatewayOffline" -or $codeR -eq "GatewayActivationFailed")) {
            $script:liteGatewayOffline = $true
            $script:liteGatewayOfflineReason = if ($codeR -eq "GatewayActivationFailed") { "网关未生效" } else { "网关离线" }
        }
    }
    Show-SwitchOutcome ([string]$job.Label) $r
    $switchOk = $false
    $switchMsg = ""
    if ($r) {
        $outName = [string]$r.Outcome
        $switchOk = ($outName -eq "Applied" -or $outName -eq "AlreadyCurrent")
        $dispLabel = if ($r.Label) { [string]$r.Label } else { [string]$job.Label }
        if ($outName -eq "Applied") { $switchMsg = "已切换到 " + $dispLabel }
        elseif ($outName -eq "AlreadyCurrent") { $switchMsg = if ([bool]$r.Recovered) { "已恢复本机网关（" + $dispLabel + "）" } else { $dispLabel + " 已经是当前提供商" } }
        else { $switchMsg = [string]$r.Reason }
        if ($switchOk -and [string]$r.Reason) { $switchMsg = ($switchMsg + '。' + [string]$r.Reason) }
    }
    Finish-SwitchUi $switchOk $switchMsg
    return $true
}

function Set-Model([string]$label) {
    $acquired = Enter-UiBusy
    if (-not $acquired) { return }
    $script:switchUiAcquired = $true
    try { $script:ni.Text = $script:appName } catch { }
    try {
        if ($script:switchJob) {
            try { $script:switchJob.PS.Stop() } catch { }
            try { $script:switchJob.PS.Dispose() } catch { }
            try { $script:switchJob.Runspace.Dispose() } catch { }
            $script:switchJob = $null
        }
        $job = Start-SwitchWorker $label
        $script:switchJob = $job
        if (-not $script:switchTimer) {
            $script:switchTimer = New-Object System.Windows.Forms.Timer
            $script:switchTimer.Interval = 50
            $script:switchTimer.Add_Tick({
                try { [void](Complete-SwitchJob) }
                catch { Write-TrayLog ("[error] 轮询切换任务失败：" + $_.Exception.Message) }
            })
        }
        $script:switchTimer.Start()
    } catch {
        $msg = $_.Exception.Message
        Write-TrayLog ("[error] " + $label + " : " + $msg)
        try { $script:ni.ShowBalloonTip(6000, $script:appName, ("切换失败：" + $msg), [Windows.Forms.ToolTipIcon]::None) } catch { }
        Finish-SwitchUi $false ("切换失败：" + $msg)
    }
}

function Get-UiPrefsPath {
    return (Join-Path (Join-Path $env:LOCALAPPDATA 'SwopWay') 'ui-prefs.json')
}

function Get-UiPrefs {
    $defaults = @{ theme = 'system'; notifications = $true; autoStartGateways = $true }
    $path = Get-UiPrefsPath
    if (-not (Test-Path -LiteralPath $path)) { return $defaults }
    try {
        $doc = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8) | ConvertFrom-Json
        if (-not $doc) { return $defaults }
        $theme = [string]$doc.theme
        if ($theme -notin @('system', 'light', 'dark')) { $theme = 'system' }
        $notifications = if ($null -ne $doc.PSObject.Properties['notifications'] -and $doc.notifications -is [bool]) { [bool]$doc.notifications } else { $true }
        $autoStart = if ($null -ne $doc.PSObject.Properties['autoStartGateways'] -and $doc.autoStartGateways -is [bool]) { [bool]$doc.autoStartGateways } else { $true }
        return @{ theme = $theme; notifications = $notifications; autoStartGateways = $autoStart }
    } catch {
        return $defaults
    }
}

function Save-UiPrefs($patch) {
    $cur = Get-UiPrefs
    if ($null -ne $patch) {
        if ($patch.ContainsKey('theme') -and $null -ne $patch.theme) {
            $t = [string]$patch.theme
            if ($t -in @('system', 'light', 'dark')) { $cur.theme = $t }
        }
        if ($patch.ContainsKey('notifications') -and $null -ne $patch.notifications) {
            $cur.notifications = [bool]$patch.notifications
        }
        if ($patch.ContainsKey('autoStartGateways') -and $null -ne $patch.autoStartGateways) {
            $cur.autoStartGateways = [bool]$patch.autoStartGateways
        }
    }
    $path = Get-UiPrefsPath
    $dir = Split-Path -Parent $path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $json = [ordered]@{
        theme             = [string]$cur.theme
        notifications     = [bool]$cur.notifications
        autoStartGateways = [bool]$cur.autoStartGateways
    } | ConvertTo-Json -Compress
    $tmp = $path + '.tmp'
    [IO.File]::WriteAllText($tmp, $json, (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $path -Force
    return $cur
}

function Get-StartupShortcutPath {
    if ($script:startupShortcutPath) { return [string]$script:startupShortcutPath }
    return (Join-Path ([Environment]::GetFolderPath('Startup')) 'SwopWay.lnk')
}

function Get-StartMenuShortcutPath {
    if ($script:startMenuShortcutPath) { return [string]$script:startMenuShortcutPath }
    return (Join-Path ([Environment]::GetFolderPath('Programs')) 'SwopWay.lnk')
}

function Get-DesktopShortcutPath {
    if ($script:desktopShortcutPath) { return [string]$script:desktopShortcutPath }
    return (Join-Path ([Environment]::GetFolderPath('Desktop')) 'SwopWay.lnk')
}

function New-AppShortcut([string]$target) {
    if ($target -notin @('startMenu', 'desktop')) { throw ('不支持的快捷方式目标：' + $target) }
    $lnkPath = if ($target -eq 'startMenu') { Get-StartMenuShortcutPath } else { Get-DesktopShortcutPath }
    $baseDir = if ($script:appDir) { [string]$script:appDir } else { $PSScriptRoot }
    $rootDir = if ($lgInstallRoot) { [string]$lgInstallRoot } else { Split-Path -Parent (Split-Path -Parent $baseDir) }
    $rootDir = $rootDir.Trim()
    if ($rootDir.Length -gt 3) { $rootDir = $rootDir.TrimEnd('\', '/') }
    $icoPath = if (Test-Path -LiteralPath (Join-Path $rootDir 'src\tray\app.ico')) { Join-Path $rootDir 'src\tray\app.ico' }
               elseif (Test-Path -LiteralPath (Join-Path $baseDir 'app.ico')) { Join-Path $baseDir 'app.ico' }
               else { '' }
    $syncScript = Join-Path $rootDir 'tools\Sync-Shortcuts.ps1'
    if (Test-Path -LiteralPath $syncScript) {
        $syncBlock = [scriptblock]::Create([IO.File]::ReadAllText($syncScript, [Text.Encoding]::UTF8))
        $syncParams = @{
            InstallRoot = $rootDir
            Quiet       = $true
        }
        if ($target -eq 'startMenu') {
            $syncParams['CreateStartMenu'] = $true
            $syncParams['StartMenuPath'] = $lnkPath
        } else {
            $syncParams['CreateDesktop'] = $true
            $syncParams['DesktopPath'] = $lnkPath
        }
        & $syncBlock @syncParams
    } else {
        $dir = Split-Path -Parent $lnkPath
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        $exe = Join-Path $rootDir 'SwopWay.exe'
        $shell = New-Object -ComObject WScript.Shell
        $link = $shell.CreateShortcut($lnkPath)
        $link.TargetPath = $exe
        $link.WorkingDirectory = $rootDir
        $link.IconLocation = $(if ($icoPath) { $icoPath + ',0' } else { $exe + ',0' })
        $link.Save()
    }
    return $lnkPath
}

function Get-StartupEnabled {
    try { return [bool](Test-Path -LiteralPath (Get-StartupShortcutPath)) }
    catch { return $false }
}

function Set-StartupEnabled([bool]$enabled) {
    $lnkPath = Get-StartupShortcutPath
    $baseDir = if ($script:appDir) { [string]$script:appDir } else { $PSScriptRoot }
    $rootDir = if ($lgInstallRoot) { [string]$lgInstallRoot } else { Split-Path -Parent (Split-Path -Parent $baseDir) }
    $rootDir = $rootDir.Trim()
    if ($rootDir.Length -gt 3) { $rootDir = $rootDir.TrimEnd('\', '/') }
    $icoPath = if (Test-Path -LiteralPath (Join-Path $rootDir 'src\tray\app.ico')) { Join-Path $rootDir 'src\tray\app.ico' }
               elseif (Test-Path -LiteralPath (Join-Path $baseDir 'app.ico')) { Join-Path $baseDir 'app.ico' }
               else { '' }
    $syncScript = Join-Path $rootDir 'tools\Sync-Shortcuts.ps1'
    if (Test-Path -LiteralPath $syncScript) {
        $syncBlock = [scriptblock]::Create([IO.File]::ReadAllText($syncScript, [Text.UTF8Encoding]::new($false)))
        $syncParams = @{
            InstallRoot = $rootDir
            StartupPath = $lnkPath
            Quiet       = $true
        }
        if ($enabled) { $syncParams['EnableStartup'] = $true } else { $syncParams['DisableStartup'] = $true }
        & $syncBlock @syncParams
    } elseif ($enabled) {
        $dir = Split-Path -Parent $lnkPath
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        $exe = Join-Path $rootDir 'SwopWay.exe'
        $shell = New-Object -ComObject WScript.Shell
        $link = $shell.CreateShortcut($lnkPath)
        $link.TargetPath = $exe
        $link.WorkingDirectory = $rootDir
        $link.IconLocation = $(if ($icoPath) { $icoPath + ',0' } else { $exe + ',0' })
        $link.Save()
    } else {
        if (Test-Path -LiteralPath $lnkPath) { Remove-Item -LiteralPath $lnkPath -Force }
    }
    return (Get-StartupEnabled)
}

function Show-TrayBalloon([int]$timeoutMs, [string]$title, [string]$message, [Windows.Forms.ToolTipIcon]$icon = [Windows.Forms.ToolTipIcon]::None, [bool]$isError = $false) {
    $alwaysShow = $isError -or ($icon -eq [Windows.Forms.ToolTipIcon]::Error)
    if (-not $alwaysShow) {
        try {
            $prefs = Get-UiPrefs
            if (-not [bool]$prefs.notifications) { return }
        } catch { }
    }
    try { $script:ni.ShowBalloonTip($timeoutMs, $title, $message, [Windows.Forms.ToolTipIcon]::None) } catch { }
}

# 所有辅助函数定义完成后先执行安全无损自动迁移，再启动/接管网关，供后续托盘提示与菜单读取。
if (-not $script:test) {
    try {
        $migData = Invoke-SwopWayDataDirMigration
        if (-not [bool]$migData.Ok) { Write-TrayLog ('[migrate] Claude 数据目录迁移已跳过：' + [string]$migData.Reason + ' ' + [string]$migData.Error) }
        elseif ([bool]$migData.Migrated) { Write-TrayLog ('[migrate] Claude 数据目录已安全迁移至 SwopWay，files=' + [string]$migData.CopiedFiles + ' configUpdated=' + [string]$migData.ConfigUpdated) }
    } catch { Write-TrayLog ('[migrate] Claude 数据目录迁移异常：' + $_.Exception.Message) }
    try {
        $migCodex = Invoke-SwopWayCodexMigration
        if (-not [bool]$migCodex.Ok) { Write-TrayLog ('[migrate] Codex 迁移已跳过：' + [string]$migCodex.Reason + ' ' + [string]$migCodex.Error) }
        elseif ([bool]$migCodex.Migrated) { Write-TrayLog ('[migrate] Codex 目录已安全迁移至 swopway，configUpgraded=' + [string]$migCodex.ConfigUpgraded + ' reason=' + [string]$migCodex.Reason) }
    } catch { Write-TrayLog ('[migrate] Codex 迁移异常：' + $_.Exception.Message) }
}
$script:liteGatewayStartupResult = Initialize-LiteGatewayAtStartup
$script:models = Get-ModelsTable

# ---- 图标：用同目录的 app.ico（Codex 官方 logo，16/20/24/32/48/64/256 共 7 档，均 32bpp）----
$iconPath = Join-Path $script:appDir "app.ico"
if (Test-Path $iconPath) {
    $sz = [System.Windows.Forms.SystemInformation]::SmallIconSize
    $icon = New-Object System.Drawing.Icon($iconPath, $sz.Width, $sz.Height)
} else {
    $icon = [System.Drawing.SystemIcons]::Application
}

$script:ni = New-Object System.Windows.Forms.NotifyIcon
$script:ni.Icon = $icon
$script:ni.Text = $script:appName
$script:ni.Visible = $true

# 启动恢复被阻塞时，托盘照常出现，但切换/保存会拒绝执行，先把原因弹出来
if ($script:writeBlocked) {
    try {
        $script:ni.ShowBalloonTip(8000, $script:appName,
            ("写入已暂停：" + $script:writeBlockedReason), [Windows.Forms.ToolTipIcon]::None)
    } catch { }
}
if ($script:liteGatewayOffline) {
    $offReason = [string]$script:liteGatewayOfflineReason
    if ($script:liteGatewayStartupResult -and [string]$script:liteGatewayStartupResult.Error) {
        $offReason = $offReason + "：" + [string]$script:liteGatewayStartupResult.Error
    }
    try {
        $script:ni.ShowBalloonTip(8000, $script:appName,
            $offReason, [Windows.Forms.ToolTipIcon]::None)
    } catch { }
}
if (-not $script:test -and $env:MPSC_NO_MIGRATION_PROMPT -ne "1") {
    try {
        $legacyCandidates = @(Get-LegacyEntryCandidates)
        if ($legacyCandidates.Count -gt 0) {
            $ans = [System.Windows.Forms.MessageBox]::Show(
                "检测到旧版 Model Provider Switch for Codex 的自启项或快捷方式。" + [Environment]::NewLine +
                "是否将其指向 SwopWay？选择否将保持原样。",
                $script:appName,
                [System.Windows.Forms.MessageBoxButtons]::YesNo,
                [System.Windows.Forms.MessageBoxIcon]::Question)
            $confirmed = ($ans -eq [System.Windows.Forms.DialogResult]::Yes)
            $mig = Invoke-LegacyEntryMigration $confirmed
            if ($confirmed -and @($mig.Migrated).Count -gt 0) {
                Write-TrayLog ("[migrate] 旧入口迁移=" + @($mig.Migrated).Count)
            }
        }
    } catch { Write-TrayLog ("[warn] 旧入口迁移检查失败：" + $_.Exception.Message) }
}

# 菜单外观：标题是禁用项，默认会被画成灰色；当前项只有系统勾。这里只改渲染层——
# 一个继承 ToolStripProfessionalRenderer 的小类，悬停高亮、勾、分隔线等其余样式全部沿用系统默认。
# 编译失败只记 [warn] 并回退默认样式，绝不让托盘起不来。
function New-MenuRenderer {
    try {
        if (-not ("SwitchMenuRenderer" -as [type])) {
            Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing -TypeDefinition @"
using System.Drawing;
using System.Windows.Forms;

public class SwitchMenuRenderer : ToolStripProfessionalRenderer
{
    public Color TitleColor { get; set; }
    public Color CurrentFill { get; set; }

    // 标题（Name = "title" 的禁用项）画成正常深色，而不是禁用态的灰色
    protected override void OnRenderItemText(ToolStripItemTextRenderEventArgs e)
    {
        ToolStripMenuItem mi = e.Item as ToolStripMenuItem;
        if (mi != null && !mi.Enabled && mi.Name == "title")
        {
            TextRenderer.DrawText(e.Graphics, e.Text, e.TextFont, e.TextRectangle, this.TitleColor,
                e.TextFormat | TextFormatFlags.VerticalCenter);
            return;
        }
        base.OnRenderItemText(e);
    }

    // 当前项（打勾的那个）铺一条浅底色；鼠标悬停时仍走系统默认高亮
    protected override void OnRenderMenuItemBackground(ToolStripItemRenderEventArgs e)
    {
        ToolStripMenuItem mi = e.Item as ToolStripMenuItem;
        if (mi != null && mi.Checked && mi.Enabled && !mi.Selected)
        {
            using (SolidBrush b = new SolidBrush(this.CurrentFill))
            {
                e.Graphics.FillRectangle(b, new Rectangle(Point.Empty, mi.Size));
            }
            return;
        }
        base.OnRenderMenuItemBackground(e);
    }
}
"@
        }
        $r = New-Object SwitchMenuRenderer
        $r.TitleColor = [System.Drawing.Color]::FromArgb(255, 28, 28, 28)
        $r.CurrentFill = [System.Drawing.Color]::FromArgb(255, 232, 240, 252)
        return $r
    } catch {
        Write-TrayLog ("[warn] 菜单自绘不可用，回退默认样式：" + $_.Exception.Message)
        return $null
    }
}

# 菜单对象挂到 script 作用域：点击处理器是独立作用域，不挂就重建不了菜单
$script:menu = New-Object System.Windows.Forms.ContextMenuStrip
# 标题用粗体；字号跟随菜单默认字体——写死 9pt 时，高 DPI 下会比其他行小一号
$script:menuFont = New-Object System.Drawing.Font($script:menu.Font, [System.Drawing.FontStyle]::Bold)

# 外观：只换渲染器（标题深色、当前项浅底），菜单项的 Tag / Enabled / Click 一律不动
$script:renderer = New-MenuRenderer
if ($script:renderer) { $script:menu.Renderer = $script:renderer }

# 菜单展开时重建，旧项要释放；但 Set-Model 结束时菜单可能还在关闭过程中，
# 这时候 Dispose 会撞上正在绘制/收尾的项，所以只在菜单不可见时才真正 Dispose。
function Clear-MenuItems {
    $items = @($script:menu.Items)
    $script:menu.Items.Clear()
    if (-not $script:menu.Visible) {
        foreach ($it in $items) { try { $it.Dispose() } catch { } }
    }
}

# 返回这个提供商当前配不配得上菜单；空数组表示可用。
# 判定与 Switch-Provider 共用 Resolve-ProviderModel，菜单显示和点击结果不会分叉。
function Get-ModelProblems([string]$cfgText, $pstate, $cstate, $ownership, $row, $last) {
    $problems = New-Object System.Collections.ArrayList
    if ($cfgText.Length -gt 0 -and -not (Test-ProviderSection $cfgText ([string]$row.Provider))) {
        [void]$problems.Add("缺 [model_providers." + $row.Provider + "]")
    }
    if ($pstate.Status -eq "invalid") { [void]$problems.Add($pstate.Reason) }
    if ($cstate.Status -ne "ok") { [void]$problems.Add($cstate.Reason) }
    $authPolicy = Test-ProviderAuthPolicy $cfgText ([string]$row.Provider)
    foreach ($p in @($authPolicy.Problems)) { [void]$problems.Add($p) }
    $res = Resolve-ProviderModel $row $last $ownership $cstate
    foreach ($p in @($res.Problems)) { [void]$problems.Add($p) }
    return @($problems | Select-Object -Unique)
}

function Exit-Tray { Request-ExitTray }

function Get-DisplayProviderState {
    $cur = Get-CfgValue "model_provider"
    $pending = Refresh-HotPendingCache
    if ($script:hotPendingStatus -eq "corrupt") {
        return @{
            CurrentProvider = ""
            PendingProvider = ""
            PendingReason = ("待核对记录损坏，已暂停切换：" + [string]$script:hotPendingCorruptReason)
            PendingStatus = "corrupt"
        }
    }
    if ($pending) {
        return @{
            CurrentProvider = ""
            PendingProvider = [string]$pending.Provider
            PendingReason = [string]$pending.Reason
            PendingStatus = "valid"
        }
    }
    if (-not $script:writeBlocked) {
        $direct = Get-DirectRestartPendingActive
        if ($direct) {
            return @{
                CurrentProvider = ""
                PendingProvider = [string]$direct.Provider
                PendingReason = [string]$direct.Reason
                PendingStatus = "valid"
            }
        }
    }
    return @{ CurrentProvider = $cur; PendingProvider = ""; PendingReason = ""; PendingStatus = "missing" }
}

# 菜单快照：WinForms 回退菜单和原生菜单共用这一份数据。
# 每家能否点击的判断仍走 Get-ModelProblems / Resolve-ProviderModel，显示和点击结果不分叉。
function Get-MenuSnapshot {
    $displayState = Get-DisplayProviderState
    $curProv = [string]$displayState.CurrentProvider

    # 一次读齐，后面每项都拿同一份快照做校验，不再反复读盘
    $cfgText = ""
    try { $cfgText = [IO.File]::ReadAllText($cfg) } catch { }
    $pstate = Get-ProviderDocumentState
    $cstate = Get-CatalogState
    $last = Get-LastModels
    $ownership = New-ModelOwnership $pstate.Rows
    $script:models = ConvertTo-ModelsTable $pstate.Rows

    $modeNow = Get-LiteGatewayCurrentModeFromText $cfgText
    $gatewayOnline = $false
    $gatewayStatusReason = ""
    if ($modeNow -eq (Get-LiteGatewayModeOfficialId)) {
        try {
            $ownMenu = Test-LiteGatewayOwnership
            $gatewayOnline = $ownMenu.State -in @('Owned', 'GenerationMismatch', 'Preflight')
            if (-not $gatewayOnline -and $ownMenu.State -eq 'UnknownOrOccupied') { $gatewayStatusReason = [string]$ownMenu.Reason }
        } catch { $gatewayStatusReason = '网关身份无法核验' }
    } elseif ($modeNow -eq (Get-LiteGatewayModeApiId)) {
        try {
            $ownMenu = Test-LiteGatewayOwnership
            if ($ownMenu.State -eq "Owned") {
                $gwHealth = Test-LiteGatewayHealth
                $gatewayOnline = [bool]$gwHealth.Ok
                if ($gatewayOnline) {
                    try {
                        $stMenu = Invoke-LiteGatewayControl "status" "GET" $null
                        if ($stMenu.Ok -and $stMenu.Json) {
                            $stMenuReadyProp = Get-ObjProp $stMenu.Json "ready"
                            $stMenuReady = if ($null -ne $stMenuReadyProp) { [bool]$stMenuReadyProp } else { $true }
                            if (-not $stMenuReady -or [int](Get-ObjProp $stMenu.Json "frozenCount") -gt 0) {
                                $gatewayOnline = $false
                                $gatewayStatusReason = "网关路由待恢复"
                            }
                        }
                    } catch { }
                } else { $gatewayStatusReason = "网关已停止" }
            } else {
                $gatewayStatusReason = "网关已停止"
            }
        } catch { $gatewayStatusReason = "网关已停止" }
    }

    # 悬停提示固定为程序名；提供商状态、待确认与异常原因只通过菜单项和设置页表达。
    $pendingCorrupt = ([string]$displayState.PendingStatus -eq "corrupt")
    $pending = $null
    if (-not $pendingCorrupt -and [string]$displayState.PendingProvider) {
        $pending = @{
            Provider = [string]$displayState.PendingProvider
            Reason = [string]$displayState.PendingReason
        }
    }
    $script:ni.Text = $script:appName

    $items = New-Object System.Collections.ArrayList
    foreach ($label in $script:models.Keys) {
        $row = @($pstate.Rows | Where-Object { [string]$_.Label -eq $label }) | Select-Object -First 1
        if (-not $row) { continue }
        $problems = @(Get-ModelProblems $cfgText $pstate $cstate $ownership $row $last)
        $pendingHere = $false
        if ($pending -and (Test-StrEq ([string]$pending.Provider) ([string]$row.Provider))) {
            $pendingHere = $true
        }
        $reasonText = ($problems -join "；")
        if ($pendingCorrupt) {
            $cr = "待核对记录损坏，已暂停切换：" + [string]$script:hotPendingCorruptReason
            $reasonText = if ($reasonText) { $cr + "；" + $reasonText } else { $cr }
        } elseif ($pendingHere) {
            $pr = "待确认：" + [string]$pending.Reason
            $reasonText = if ($reasonText) { $pr + "；" + $reasonText } else { $pr }
        }
        [void]$items.Add(@{
            Label    = [string]$label
            Provider = [string]$row.Provider
            # 未决期间统一取消勾选，目标项可点击重试只读核对；记录损坏时全部禁用
            Checked  = (([string]$row.Provider -eq $curProv) -and -not $pending -and -not $pendingHere -and -not $pendingCorrupt)
            Enabled  = (($problems.Count -eq 0) -and -not $pendingCorrupt)
            Reason   = $reasonText
        })
    }

    # 模式菜单（正式版）：官方账户登录 / 本机 Lite Gateway（API接入）。
    # 旧的 Items 保留给已有集成与兼容逻辑；菜单展示和点击走 ModeItems。
    $modeItems = New-Object System.Collections.ArrayList
    $officialLabel = Get-LiteGatewayModeLabel (Get-LiteGatewayModeOfficialId)
    $apiLabel = Get-LiteGatewayModeLabel (Get-LiteGatewayModeApiId)
    $modePending = ($pending -and -not $pendingCorrupt)
    $officialProblems = New-Object System.Collections.ArrayList
    $officialNotes = New-Object System.Collections.ArrayList
    if ($pendingCorrupt) { [void]$officialProblems.Add("待核对记录损坏，已暂停切换：" + [string]$script:hotPendingCorruptReason) }
    if ($pstate.Status -eq "invalid") { [void]$officialProblems.Add([string]$pstate.Reason) }
    if ($modePending -and (Test-StrEq ([string]$pending.Provider) "openai")) {
        [void]$officialNotes.Add("待确认：" + [string]$pending.Reason)
    }
    if ($modeNow -eq (Get-LiteGatewayModeOfficialId)) {
        $curCatalogAssign = Get-LiteGatewayTopLevelAssignment $cfgText "model_catalog_json"
        if ($curCatalogAssign.Count -eq 1 -and (Test-IsLegacyManagedCatalogRaw ([string]$curCatalogAssign.Raw))) {
            [void]$officialNotes.Add("检测到旧版模型目录覆盖，点击可切换为 Codex 原生自动更新")
        }
    }
    $officialChecked = ($modeNow -eq (Get-LiteGatewayModeOfficialId)) -and -not $modePending -and -not $pendingCorrupt
    $officialReason = ((@($officialProblems.ToArray()) + @($officialNotes.ToArray())) -join "；")
    [void]$modeItems.Add(@{
        ModeId  = (Get-LiteGatewayModeOfficialId)
        Label   = $officialLabel
        Provider = "openai"
        Checked = $officialChecked
        Enabled = (($officialProblems.Count -eq 0) -and -not $pendingCorrupt)
        Reason  = $officialReason
    })
    $apiProblems = New-Object System.Collections.ArrayList
    $apiNotes = New-Object System.Collections.ArrayList
    $apiStore = Read-LiteGatewaySecureStore
    $apiRows = @($pstate.Rows)
    if ($pstate.Status -ne "invalid") {
        $apiRows = @(Get-LiteGatewayRowsForSwitch $pstate.Rows $cfgText $apiStore)
    }
    $apiAvailable = $false
    if ($pstate.Status -ne "invalid" -and -not ($apiStore -and [bool]$apiStore.Exists -and -not [bool]$apiStore.Valid)) {
        foreach ($r in $apiRows) {
            if ($r.Builtin) { continue }
            $urlCheck = Test-GatewayBaseUrl ([string]$r.BaseUrl)
            $cred = Get-LiteGatewayCredentialForRow $apiStore ([string]$r.Provider) ([string]$r.BaseUrl)
            if (-not $cred) { $cred = [string]$r.Token }
            $wire = [string]$r.WireApi
            if (-not $wire) { $wire = "responses" }
            if ([bool]$urlCheck.Ok -and $cred -and $wire -eq "responses") { $apiAvailable = $true; break }
        }
    }
    if ($pendingCorrupt) { [void]$apiProblems.Add("待核对记录损坏，已暂停切换：" + [string]$script:hotPendingCorruptReason) }
    if ($pstate.Status -eq "invalid") { [void]$apiProblems.Add([string]$pstate.Reason) }
    if ($apiStore -and [bool]$apiStore.Exists -and -not [bool]$apiStore.Valid) { [void]$apiProblems.Add([string]$apiStore.Error) }
    elseif (-not $apiAvailable -and $pstate.Status -ne "invalid") { [void]$apiProblems.Add("没有可用第三方模型或凭据") }
    if ($modePending -and (Test-StrEq ([string]$pending.Provider) (Get-LiteGatewayProviderId))) {
        [void]$apiNotes.Add("待确认：" + [string]$pending.Reason)
    }
    if ($gatewayStatusReason -and $apiProblems.Count -eq 0) {
        [void]$apiNotes.Add($gatewayStatusReason + "（点击尝试恢复）")
    }
    $apiChecked = ($modeNow -eq (Get-LiteGatewayModeApiId)) -and -not $modePending -and -not $pendingCorrupt
    $apiReason = ((@($apiProblems.ToArray()) + @($apiNotes.ToArray())) -join "；")
    [void]$modeItems.Add(@{
        ModeId  = (Get-LiteGatewayModeApiId)
        Label   = $apiLabel
        Provider = (Get-LiteGatewayProviderId)
        Checked = $apiChecked
        Enabled = (($apiProblems.Count -eq 0) -and -not $pendingCorrupt)
        Reason  = $apiReason
    })
    return @{
        CurrentProvider = $curProv; PendingProvider = [string]$displayState.PendingProvider
        PendingReason = [string]$displayState.PendingReason; PendingStatus = [string]$displayState.PendingStatus
        Items = $items.ToArray(); HasProviders = ($items.Count -gt 0)
        ModeItems = $modeItems.ToArray(); HasModes = ($modeItems.Count -gt 0)
        GatewayOnline = [bool]$gatewayOnline; GatewayStatusReason = $gatewayStatusReason
    }
}

function Build-Menu {
    try {
        Clear-MenuItems
        $snapshot = Get-UnifiedMenuSnapshot

        $claudeMenu = New-Object System.Windows.Forms.ToolStripMenuItem 'Claude Code'
        $claudeStateItem = New-Object System.Windows.Forms.ToolStripMenuItem ('状态：' + [string]$snapshot.ClaudeSummary)
        $claudeStateItem.Enabled = $false
        [void]$claudeMenu.DropDownItems.Add($claudeStateItem)
        $claudeRunning = [bool]$snapshot.ClaudeRunning
        $claudeResidual = ($snapshot.ClaudeMode -eq 'official' -and $claudeRunning)
        $claudeActionLabel = if ($claudeResidual) { '停止网关' } elseif ($claudeRunning) { '重启网关' } else { '启动网关' }
        $claudeActionName = if ($claudeResidual) { 'stop' } elseif ($claudeRunning) { 'restart' } else { 'start' }
        $claudeAction = New-Object System.Windows.Forms.ToolStripMenuItem $claudeActionLabel
        $claudeAction.Enabled = [bool]$snapshot.ClaudeCanControl
        $claudeAction.Add_Click({ $null = Start-ClaudeControl $claudeActionName }.GetNewClosure())
        [void]$claudeMenu.DropDownItems.Add($claudeAction)
        [void]$claudeMenu.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator))
        $claudeModeMenu = New-Object System.Windows.Forms.ToolStripMenuItem '运行模式'
        foreach ($entry in @($snapshot.ClaudeModes)) {
            $mi = New-Object System.Windows.Forms.ToolStripMenuItem ([string]$entry.Label)
            $mi.Tag = [string]$entry.ModeId
            $mi.Enabled = [bool]$entry.Enabled
            $mi.Checked = [bool]$entry.Checked
            if ([string]$entry.Reason) { $mi.ToolTipText = [string]$entry.Reason }
            $mi.Add_Click({ Handle-ClaudeModeSwitchRequest @{ requestId = 0; modeId = [string]$this.Tag } }.GetNewClosure())
            [void]$claudeModeMenu.DropDownItems.Add($mi)
        }
        [void]$claudeMenu.DropDownItems.Add($claudeModeMenu)
        [void]$script:menu.Items.Add($claudeMenu)

        # Codex 二级菜单：顶部状态 + 单动态网关操作项；模式切换收进三级「运行模式」。
        $codexMenu = New-Object System.Windows.Forms.ToolStripMenuItem 'Codex'
        $codexPending = ([string]$snapshot.PendingStatus -eq 'corrupt') -or -not [string]::IsNullOrEmpty([string]$snapshot.PendingProvider)
        $codexIsApi = ([string]$snapshot.CurrentProvider -eq (Get-LiteGatewayProviderId))
        $codexStateText = if ($codexPending) { '状态待确认' }
                          elseif ($codexIsApi -and [bool]$snapshot.GatewayOnline) { '网关运行中' }
                          elseif ($codexIsApi) { '网关已停止' }
                          elseif ([bool]$snapshot.GatewayOnline) { '账号登录，网关仍在运行' }
                          else { 'ChatGPT账号登录' }
        $codexStateItem = New-Object System.Windows.Forms.ToolStripMenuItem ('状态：' + $codexStateText)
        $codexStateItem.Enabled = $false
        [void]$codexMenu.DropDownItems.Add($codexStateItem)
        $codexRunning = $codexIsApi -and [bool]$snapshot.GatewayOnline
        $codexResidual = -not $codexIsApi -and [bool]$snapshot.GatewayOnline
        $codexActionLabel = if ($codexResidual) { '停止网关' } elseif ($codexRunning) { '重启网关' } else { '启动网关' }
        $codexActionName = if ($codexResidual) { 'stop' } elseif ($codexRunning) { 'restart' } else { 'start' }
        $codexAction = New-Object System.Windows.Forms.ToolStripMenuItem $codexActionLabel
        $codexAction.Enabled = ($codexIsApi -or $codexResidual) -and -not $codexPending
        $codexAction.Add_Click({ Handle-CodexManageRequest @{ action = $codexActionName; requestId = 0 } }.GetNewClosure())
        [void]$codexMenu.DropDownItems.Add($codexAction)
        if ($snapshot.HasModes -or $snapshot.HasProviders) {
            [void]$codexMenu.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator))
            $modeMenu = New-Object System.Windows.Forms.ToolStripMenuItem '运行模式'
            if ($snapshot.HasModes) {
                foreach ($entry in @($snapshot.ModeItems)) {
                    $mi = New-Object System.Windows.Forms.ToolStripMenuItem ([string]$entry.Label)
                    $mi.Tag = "mode:" + [string]$entry.ModeId
                    $mi.Enabled = [bool]$entry.Enabled
                    if ($mi.Enabled) {
                        if ([bool]$entry.Checked) { $mi.Checked = $true }
                        if ([string]$entry.Reason) { $mi.ToolTipText = [string]$entry.Reason }
                    } elseif ([string]$entry.Reason) {
                        $mi.ToolTipText = [string]$entry.Reason
                    }
                    $mi.Add_Click({ Set-Model $this.Tag }.GetNewClosure())
                    [void]$modeMenu.DropDownItems.Add($mi)
                }
            } else {
                foreach ($entry in @($snapshot.Items)) {
                    $mi = New-Object System.Windows.Forms.ToolStripMenuItem ([string]$entry.Label)
                    $mi.Tag = [string]$entry.Label
                    $mi.Enabled = [bool]$entry.Enabled
                    if ($mi.Enabled) {
                        if ([bool]$entry.Checked) { $mi.Checked = $true }
                        if ([string]$entry.Reason) { $mi.ToolTipText = [string]$entry.Reason }
                    } elseif ([string]$entry.Reason) {
                        $mi.ToolTipText = [string]$entry.Reason
                    }
                    $mi.Add_Click({ Set-Model $this.Tag }.GetNewClosure())
                    [void]$modeMenu.DropDownItems.Add($mi)
                }
            }
            [void]$codexMenu.DropDownItems.Add($modeMenu)
        }
        [void]$script:menu.Items.Add($codexMenu)

        [void]$script:menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
        $manage = New-Object System.Windows.Forms.ToolStripMenuItem "设置"
        $manage.Add_Click({ Open-SettingsWindow })
        [void]$script:menu.Items.Add($manage)

        $exit = New-Object System.Windows.Forms.ToolStripMenuItem "退出"
        $exit.Add_Click({ Exit-Tray })
        [void]$script:menu.Items.Add($exit)
    } catch {
        Write-TrayLog ("[error] 重建菜单失败：" + $_.Exception.Message)
    }
}

# ---------------- 原生界面进程（WinUI 3） ----------------

# 读取子进程标准输出的线程不能跑 PowerShell 脚本块（后台线程没有 runspace），
# 用一个小 C# 类把行放进线程安全队列，由 UI 线程的 Timer 排空。
if (-not ("UiPipeReader" -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Collections.Concurrent;
using System.IO;
using System.Threading;

public static class UiPipeReader
{
    public static readonly ConcurrentQueue<string> Lines = new ConcurrentQueue<string>();

    public static void Start(StreamReader output, StreamReader error)
    {
        StartOne(output, "OUT:");
        StartOne(error, "ERR:");
    }

    private static void StartOne(StreamReader reader, string prefix)
    {
        if (reader == null) return;
        var thread = new Thread(() =>
        {
            try
            {
                string line;
                while ((line = reader.ReadLine()) != null)
                    Lines.Enqueue(prefix + line);
            }
            catch { }
        });
        thread.IsBackground = true;
        thread.Start();
    }
}
"@
}

$script:nativeUiProc = $null
$script:nativeUiReady = $false
$script:nativeMenuReady = $false
$script:nativeUiStopping = $false
$script:nativeUiRequest = 0
$script:nativeShownRequest = 0
$script:nativeUiTimer = $null
$script:nativeSettings = $null
$script:nativeRefreshCandidate = $null
$script:exitPending = $false
$script:exitRequestId = 0
$script:exitAckDeadline = $null
$script:nativeExitSeq = 0

# 通信握手和菜单锚点加载是两件事：两者都完成才允许原生展开。
function Test-NativeMenuReady {
    return ($script:nativeUiReady -and $script:nativeMenuReady)
}

function Get-NativeUiExe {
    $dir = [string]$mpscNativeUiDir
    if (-not $dir) { $dir = [string]$env:MPSC_NATIVE_UI_DIR }
    if (-not $dir) { $dir = Join-Path $script:appDir "native-ui" }
    if (-not $dir) { return $null }
    $exe = Join-Path $dir "SwopWay.NativeUi.exe"
    if (Test-Path -LiteralPath $exe) { return $exe }
    return $null
}

# PowerShell 5.1 的 ProcessStartInfo 没有 StandardInputEncoding，
# 直接按 UTF-8 字节写进 BaseStream，避免中文标签被按 OEM 代码页发送。
function Write-NativeUiLine([string]$json) {
    $p = $script:nativeUiProc
    if (-not $p -or $p.HasExited) { return $false }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json + "`n")
    $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
    $p.StandardInput.BaseStream.Flush()
    return $true
}

function Send-NativeUi($message) {
    try {
        $message["protocol"] = 1
        $json = ConvertTo-Json $message -Compress -Depth 8
        return (Write-NativeUiLine $json)
    } catch {
        Write-TrayLog ("[ui] 发送失败：" + $_.Exception.Message)
        return $false
    }
}

function Stop-NativeUi {
    $script:nativeUiStopping = $true
    $p = $script:nativeUiProc
    $script:nativeUiProc = $null
    $script:nativeUiReady = $false
    $script:nativeMenuReady = $false
    $script:nativeSettings = $null
    $script:nativeRefreshCandidate = $null
    if ($p) {
        try {
            if (-not $p.HasExited) {
                # 必须用本地 $p 直接写：此时 $script:nativeUiProc 已经清空。
                try {
                    $bytes = [System.Text.Encoding]::UTF8.GetBytes('{"protocol":1,"type":"quit"}' + "`n")
                    $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
                    $p.StandardInput.BaseStream.Flush()
                } catch { }
                if (-not $p.WaitForExit(1500)) { $p.Kill() }
            }
        } catch { }
        try { $p.Dispose() } catch { }
    }
    $script:nativeUiStopping = $false
}

function Enable-LegacyMenu {
    try { $script:ni.ContextMenuStrip = $script:menu } catch { }
}

function Start-NativeUi {
    $exe = Get-NativeUiExe
    if (-not $exe) { return $false }
    if ($script:nativeUiProc -and -not $script:nativeUiProc.HasExited) { return $true }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $exe
    $psi.Arguments = "--tray"
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $enc = New-Object System.Text.UTF8Encoding($false)
    $psi.StandardOutputEncoding = $enc
    $psi.StandardErrorEncoding = $enc

    try {
        $p = [System.Diagnostics.Process]::Start($psi)
    } catch {
        Write-TrayLog ("[warn] 原生界面启动失败，使用兼容菜单：" + $_.Exception.Message)
        return $false
    }
    $script:nativeUiProc = $p
    $script:nativeUiReady = $false
    $script:nativeMenuReady = $false
    [UiPipeReader]::Start($p.StandardOutput, $p.StandardError)
    Write-TrayLog ("[ui] 已启动 pid=" + $p.Id)
    return $true
}

function Get-NativeSettingsLiveState {
    $gatewayOnline = $false
    $gatewayStatusReason = ""
    try {
        $snapshot = Get-UnifiedMenuSnapshot
        if ($snapshot) {
            $gatewayOnline = [bool]$snapshot.GatewayOnline
            $gatewayStatusReason = [string]$snapshot.GatewayStatusReason
        }
    } catch {
        Write-TrayLog ('[ui] 读取实时摘要失败：' + $_.Exception.Message)
    }
    $status = $script:claudeStatus
    $port = 0
    if ($status -and $status.Port) { try { $port = [int]$status.Port } catch { $port = 0 } }
    if ($port -le 0) { try { $port = Get-ClaudeGatewayPort } catch { $port = 0 } }
    $prefs = Get-UiPrefs
    return @{
        gatewayOnline        = $gatewayOnline
        gatewayStatusReason  = $gatewayStatusReason
        claudeStatus         = [string]$(if ($status -and $status.Status) { $status.Status } else { 'unknown' })
        claudeSummary        = [string]$(if ($status -and $status.Summary) { $status.Summary } else { '检查中' })
        claudePort           = $port
        claudeRunning        = [bool]$(if ($status) { $status.Running } else { $false })
        claudeCanControl     = [bool]$(if ($status) { $status.CanControl } else { $false })
        claudeMode           = [string]$snapshot.ClaudeMode
        claudeModeReason     = [string]$snapshot.ClaudeModeReason
        claudeModes          = @($snapshot.ClaudeModes)
        startupEnabled       = (Get-StartupEnabled)
        uiTheme              = [string]$prefs.theme
        notificationsEnabled = [bool]$prefs.notifications
        autoStartGateways    = [bool]$prefs.autoStartGateways
    }
}

function Send-NativeSettingsPayload($payload) {
    if (-not $payload) { return $false }
    $live = Get-NativeSettingsLiveState
    foreach ($key in @($live.Keys)) { $payload[$key] = $live[$key] }
    return (Send-NativeUi $payload)
}

# 打开设置：优先原生窗口；会话已存在就重新激活，不丢弃未保存草稿。
function Open-SettingsWindow {
    if ($script:nativeUiReady) {
        try {
            if ($script:nativeSettings) {
                if (Send-NativeSettingsPayload $script:nativeSettings.Payload) { return }
                $script:nativeSettings = $null
            } else {
                $displayState = Get-DisplayProviderState
                $session = New-NativeSettingsSession ([string]$displayState.CurrentProvider) ([string]$displayState.PendingProvider) ([string]$displayState.PendingReason) ([string]$displayState.PendingStatus)
                $script:nativeSettings = $session
                if (Send-NativeSettingsPayload $session.Payload) { return }
                $script:nativeSettings = $null
            }
        } catch {
            Write-TrayLog ("[warn] 原生设置会话失败，回退 WinForms：" + $_.Exception.Message)
            $script:nativeSettings = $null
        }
    }
    try { throw '原生设置界面不可用，请检查安装文件。' }
    catch {
        Write-TrayLog ("[error] 打开设置窗口失败：" + $_.Exception.Message)
        try {
            $script:ni.ShowBalloonTip(4000, $script:appName,
                ("打开设置窗口失败：" + $_.Exception.Message), [Windows.Forms.ToolTipIcon]::None)
        } catch { }
    }
}

# 退出先问界面：设置窗口有草稿或正在保存时由界面决定是否继续。
# 送达确认只等几秒；用户决定期间不设强制退出时限。
function Finalize-ExitTray {
    $script:exitPending = $true
    if ($script:nativeUiTimer) {
        try { $script:nativeUiTimer.Stop(); $script:nativeUiTimer.Dispose() } catch { }
        $script:nativeUiTimer = $null
    }
    $script:exitRequestId = 0
    $script:exitAckDeadline = $null
    try {
        $stopped = Stop-LiteGatewayService
        if (-not $stopped.Ok) { Write-TrayLog ('[gateway] 未停止 Codex 网关：' + [string]$stopped.Error) }
    } catch { Write-TrayLog ('[gateway] 停止 Codex 网关失败：' + $_.Exception.Message) }
    try {
        $stopped = Stop-ClaudeGateway
        if (-not $stopped.Ok) { Write-TrayLog ('[claude] 未停止 Claude Code 网关：' + [string]$stopped.Error) }
    } catch { Write-TrayLog ('[claude] 停止 Claude Code 网关失败：' + $_.Exception.Message) }
    Stop-NativeUi
    try { $script:ni.Visible = $false; $script:ni.Dispose() } catch { }
    try { if ($script:showSettingsEvent) { $script:showSettingsEvent.Dispose() } } catch { }
    $script:showSettingsEvent = $null
    foreach ($held in @($swopMutex, $unifiedMutex, $thinMutex, $mutex, $legacyMutex)) { try { $held.ReleaseMutex(); $held.Dispose() } catch { } }
    [System.Windows.Forms.Application]::Exit()
}

function Request-ExitTray {
    if ($script:claudeJob -or $script:switchJob -or $script:writeLocked -or $script:maintenanceRestoreBusy) {
        try { $script:ni.ShowBalloonTip(3000, $script:appName, '网关或配置操作进行中，请稍后退出。', [Windows.Forms.ToolTipIcon]::None) } catch { }
        return
    }
    $hasUi = ($script:nativeUiProc -and -not $script:nativeUiProc.HasExited)
    if ($script:exitPending -and $hasUi) {
        # 重复退出：换一个请求号再问一次，界面只激活已有对话框。
        $script:nativeExitSeq++
        $retryId = $script:nativeExitSeq
        if (Send-NativeUi @{ type = "quit"; requestId = $retryId }) {
            $script:exitRequestId = $retryId
            $script:exitAckDeadline = (Get-Date).AddSeconds(5)
            Write-TrayLog ("[ui] 重复退出请求 request=" + $retryId)
            return
        }
        Finalize-ExitTray
        return
    }
    if ($hasUi) {
        $script:nativeExitSeq++
        $id = $script:nativeExitSeq
        if (Send-NativeUi @{ type = "quit"; requestId = $id }) {
            $script:exitPending = $true
            $script:exitRequestId = $id
            $script:exitAckDeadline = (Get-Date).AddSeconds(5)
            Write-TrayLog ("[ui] 已请求退出 request=" + $id + "，等待界面确认")
            return
        }
    }
    Finalize-ExitTray
}

function Open-CodexFromTray {
    try {
        if ((Get-LiteGatewayCurrentModeLive) -eq (Get-LiteGatewayModeApiId)) {
            $gw = Sync-LiteGatewayRuntimeState
            if (-not [bool]$gw.Ok) {
                Write-TrayLog ('[warn] 网关离线，未打开 Codex：' + (Get-SafeWorkerReasonText ([string]$gw.Error)))
                try { $script:ni.ShowBalloonTip(6000, $script:appName, ('网关离线：' + [string]$gw.Error + '；未打开 Codex，请先恢复网关'), [Windows.Forms.ToolTipIcon]::None) } catch { }
                return
            }
        }
        Start-Process $appId
    } catch {
        Write-TrayLog ('[error] 打开 Codex 失败：' + $_.Exception.Message)
        try { $script:ni.ShowBalloonTip(6000, $script:appName, '打开 Codex 失败。', [Windows.Forms.ToolTipIcon]::None) } catch { }
    }
}

# 菜单命令必须属于当前这次展开，且提供商 ID、标签和可用状态都与最新快照一致。
# 请求号在校验通过后立即消费，同一请求不会执行第二次。
function Invoke-NativeMenuCommand($msg) {
    $requestId = 0
    [void][int]::TryParse([string]$msg.requestId, [ref]$requestId)
    if ($requestId -le 0 -or $requestId -ne $script:nativeShownRequest) {
        Write-TrayLog ("[ui] 忽略过期菜单命令 request=" + $requestId + " current=" + $script:nativeShownRequest)
        return
    }
    $action = [string]$msg.action
    if ($action -eq "settings") {
        $script:nativeShownRequest = 0
        Open-SettingsWindow
        return
    }
    if ($action -eq "exit") {
        $script:nativeShownRequest = 0
        Request-ExitTray
        return
    }
    if ($action -eq 'openCodex') {
        $script:nativeShownRequest = 0
        Open-CodexFromTray
        return
    }
    if ($action -in @('claudeStart', 'claudeRestart', 'claudeStop')) {
        $script:nativeShownRequest = 0
        $operation = if ($action -eq 'claudeStart') { 'start' } elseif ($action -eq 'claudeStop') { 'stop' } else { 'restart' }
        if (-not (Start-ClaudeControl $operation)) { Write-TrayLog '[claude] 操作进行中，未重复执行。' }
        return
    }
    if ($action -eq 'claudeMode') {
        $modeId = [string]$msg.provider
        $snapshot = Get-UnifiedMenuSnapshot
        $entry = @($snapshot.ClaudeModes | Where-Object { [string]$_.ModeId -eq $modeId -and [bool]$_.Enabled }) | Select-Object -First 1
        if (-not $entry) { Write-TrayLog '[ui] Claude Code 菜单已过期，拒绝切换模式。'; return }
        $script:nativeShownRequest = 0
        Handle-ClaudeModeSwitchRequest @{ requestId = 0; modeId = $modeId }
        return
    }
    if ($action -in @('codexStart', 'codexRestart', 'codexStop')) {
        $script:nativeShownRequest = 0
        $operation = if ($action -eq 'codexStart') { 'start' } elseif ($action -eq 'codexStop') { 'stop' } else { 'restart' }
        Handle-CodexManageRequest @{ action = $operation; requestId = 0 }
        return
    }
    if ($action -eq "mode") {
        $modeId = [string]$msg.provider
        $snapshot = Get-MenuSnapshot
        $modeEntry = @($snapshot.ModeItems | Where-Object { [string]$_.ModeId -eq $modeId }) | Select-Object -First 1
        if (-not $modeEntry -or -not [bool]$modeEntry.Enabled) {
            Write-TrayLog ("[ui] 菜单已过期，拒绝切换模式：" + $modeId)
            try {
                $script:ni.ShowBalloonTip(4000, $script:appName,
                    "菜单状态已变化，请重新打开菜单", [Windows.Forms.ToolTipIcon]::None)
            } catch { }
            return
        }
        $script:nativeShownRequest = 0
        Set-Model ("mode:" + $modeId)
        return
    }
    if ($action -ne "switch") { return }

    $label = [string]$msg.label
    $provider = [string]$msg.provider
    $snapshot = Get-MenuSnapshot
    $entry = @($snapshot.Items | Where-Object { [string]$_.Label -eq $label }) | Select-Object -First 1
    if (-not $entry -or -not (Test-StrEq ([string]$entry.Provider) $provider) -or -not [bool]$entry.Enabled) {
        Write-TrayLog ("[ui] 菜单已过期，拒绝切换：" + $label + "/" + $provider)
        try {
            $script:ni.ShowBalloonTip(4000, $script:appName,
                "菜单状态已变化，请重新打开菜单", [Windows.Forms.ToolTipIcon]::None)
        } catch { }
        return
    }
    # 所有校验通过、即将执行时才消费；同一合法请求只执行一次。
    $script:nativeShownRequest = 0
    Set-Model $label
}

function Get-CodexGatewayLogPath {
    $codexDir = if ($script:codexRoot) { $script:codexRoot } else { Resolve-CodexRoot }
    $dir = Join-Path $codexDir 'swopway'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $out = Join-Path $dir 'gateway.out.log'; $err = Join-Path $dir 'gateway.err.log'
    if (-not (Test-Path -LiteralPath $out)) { New-Item -ItemType File -Force -Path $out | Out-Null }
    if ((Get-Item -LiteralPath $out).Length -eq 0 -and (Test-Path -LiteralPath $err -PathType Leaf) -and (Get-Item -LiteralPath $err).Length -gt 0) { return $err }
    return $out
}

function Complete-NativeUiMessage($msg) {
    switch ([string]$msg.type) {
        "ready" {
            $script:nativeUiReady = $true
            $prefs = Get-UiPrefs
            if ($lgGatewayDir -and $lgClaudeConfigPath) {
                $null = Send-NativeUi @{
                    type                 = 'init'
                    gatewayExe           = (Join-Path $lgGatewayDir 'swopway-gateway.exe')
                    claudeConfigPath     = $lgClaudeConfigPath
                    startupEnabled       = (Get-StartupEnabled)
                    uiTheme              = [string]$prefs.theme
                    notificationsEnabled = [bool]$prefs.notifications
                    autoStartGateways    = [bool]$prefs.autoStartGateways
                }
            }
            Write-TrayLog "[ui] 握手完成"
        }
        "trayReady" {
            $script:nativeMenuReady = $true
            Write-TrayLog "[ui] 菜单锚点已就绪"
        }
        "menuClosed" {
            $closedId = 0
            [void][int]::TryParse([string]$msg.requestId, [ref]$closedId)
            # 旧实例的 Closed 不得清掉新菜单的请求号。
            if ($closedId -gt 0 -and $closedId -eq $script:nativeShownRequest) {
                $script:nativeShownRequest = 0
            }
        }
        "menuCommand" { Invoke-NativeMenuCommand $msg }
        "openCodex" { Open-CodexFromTray }
        "codexStatus" {
            $reqId = 0
            try { $reqId = [int]$msg.requestId } catch { $reqId = 0 }
            try {
                $displayState = Get-DisplayProviderState
                $snapshot = Get-MenuSnapshot
                $fresh = New-NativeSettingsSession ([string]$displayState.CurrentProvider) ([string]$displayState.PendingProvider) ([string]$displayState.PendingReason) ([string]$displayState.PendingStatus)
                $token = ''; $sessionId = [string]$msg.sessionId
                $script:nativeRefreshCandidate = $null
                if ([bool]$msg.refreshRows -and $script:nativeSettings -and $sessionId -and (Test-StrEq $sessionId ([string]$script:nativeSettings.Id))) {
                    $fresh.Id = $sessionId; $fresh.Payload.sessionId = $sessionId
                    $token = [Guid]::NewGuid().ToString('N')
                    $script:nativeRefreshCandidate = @{ Token = $token; Original = $script:nativeSettings; Session = $fresh }
                }
                $null = Send-NativeUi @{
                    type                = "codexStatusResult"
                    requestId           = $reqId
                    ok                  = $true
                    sessionId           = $sessionId
                    refreshToken        = $token
                    rows                = @($fresh.Payload.rows)
                    blockedReason       = [string]$fresh.Payload.blockedReason
                    writeBlocked        = [bool]$script:writeBlocked
                    writeBlockedReason  = [string]$script:writeBlockedReason
                    currentProvider     = [string]$displayState.CurrentProvider
                    pendingProvider     = [string]$displayState.PendingProvider
                    pendingReason       = [string]$displayState.PendingReason
                    gatewayOnline       = [bool]$(if ($snapshot) { $snapshot.GatewayOnline } else { $false })
                    gatewayStatusReason = [string]$(if ($snapshot) { $snapshot.GatewayStatusReason } else { '' })
                }
            } catch {
                Write-TrayLog ('[ui] 读取 Codex 状态失败：' + $_.Exception.Message)
                $null = Send-NativeUi @{
                    type      = "codexStatusResult"
                    requestId = $reqId
                    ok        = $false
                    message   = "读取 Codex 状态失败：" + $_.Exception.Message
                }
            }
        }
        "codexAcceptRefresh" {
            $candidate = $script:nativeRefreshCandidate
            $script:nativeRefreshCandidate = $null
            if ($candidate -and $script:nativeSettings -and
                [object]::ReferenceEquals($candidate.Original, $script:nativeSettings) -and
                (Test-StrEq ([string]$msg.sessionId) ([string]$script:nativeSettings.Id)) -and
                (Test-StrEq ([string]$msg.refreshToken) ([string]$candidate.Token))) {
                $script:nativeSettings = $candidate.Session
            }
        }
        "openClaudeLog" {
            try {
                $claudeLogDir = Join-Path $env:LOCALAPPDATA 'SwopWay\logs'
                if (-not (Test-Path -LiteralPath $claudeLogDir)) { New-Item -ItemType Directory -Force -Path $claudeLogDir | Out-Null }
                $logPath = Join-Path $claudeLogDir 'claude-gateway.log'
                if (-not (Test-Path -LiteralPath $logPath)) { New-Item -ItemType File -Force -Path $logPath | Out-Null }
                Start-Process -FilePath 'notepad.exe' -ArgumentList @('"' + $logPath + '"') | Out-Null
            } catch {
                Write-TrayLog ('[ui] 打开 Claude Code 日志失败：' + $_.Exception.Message)
            }
        }
        "openCodexLog" {
            try {
                $codexDir = if ($script:codexRoot) { $script:codexRoot } else { Resolve-CodexRoot }
                if (-not (Test-Path -LiteralPath $codexDir)) { New-Item -ItemType Directory -Force -Path $codexDir | Out-Null }
                $logPath = Join-Path $codexDir 'tray.log'
                if (-not (Test-Path -LiteralPath $logPath)) { New-Item -ItemType File -Force -Path $logPath | Out-Null }
                Start-Process -FilePath 'notepad.exe' -ArgumentList @('"' + $logPath + '"') | Out-Null
            } catch {
                Write-TrayLog ('[ui] 打开 Codex 日志失败：' + $_.Exception.Message)
            }
        }
        "openCodexGatewayLog" {
            try {
                $logPath = Get-CodexGatewayLogPath
                Start-Process -FilePath 'notepad.exe' -ArgumentList @('"' + $logPath + '"') | Out-Null
            } catch { Write-TrayLog ('[ui] 打开 Codex 网关日志失败：' + $_.Exception.Message) }
        }
        "claudeManage" { Handle-ClaudeManageRequest $msg }
        "claudeSwitchMode" { Handle-ClaudeModeSwitchRequest $msg }
        "claudeSettings" { Handle-ClaudeSettingsRequest $msg }
        "claudeSyncDesktop" { Handle-ClaudeDesktopSyncRequest $msg }
        "codexManage" { Handle-CodexManageRequest $msg }
        "codexTestProvider" { Handle-CodexTestProviderRequest $msg }
        "collectDiagnostics" { Start-LiteGatewayMaintenance 'diagnostics' ([int]$msg.requestId) }
        "checkUpdate" { Start-LiteGatewayMaintenance 'update' ([int]$msg.requestId) }
        "restoreOfficial" { Start-LiteGatewayMaintenance 'restore' ([int]$msg.requestId) }
        "openUrl" {
            $url = [string]$msg.url
            if (Test-LiteGatewayReleaseUrl $url) { try { Start-Process $url } catch { Write-TrayLog '[ui] 无法打开发布页面。' } }
        }
        "setStartup" {
            $reqId = 0
            try { $reqId = [int]$msg.requestId } catch { $reqId = 0 }
            $enabled = [bool]$msg.enabled
            try {
                $actual = Set-StartupEnabled $enabled
                $null = Send-NativeUi @{
                    type      = 'setStartupResult'
                    requestId = $reqId
                    ok        = $true
                    enabled   = [bool]$actual
                    message   = $(if ($actual) { '已开启开机自启动。' } else { '已关闭开机自启动。' })
                }
            } catch {
                Write-TrayLog ('[ui] 更新开机自启动失败：' + $_.Exception.Message)
                $null = Send-NativeUi @{
                    type      = 'setStartupResult'
                    requestId = $reqId
                    ok        = $false
                    enabled   = (Get-StartupEnabled)
                    message   = '更新开机自启动失败：' + $_.Exception.Message
                }
            }
        }
        "setUiPrefs" {
            $reqId = 0
            try { $reqId = [int]$msg.requestId } catch { $reqId = 0 }
            try {
                $patch = @{}
                if ($null -ne $msg.PSObject.Properties['uiTheme'] -and -not [string]::IsNullOrEmpty([string]$msg.uiTheme)) {
                    $patch['theme'] = [string]$msg.uiTheme
                }
                if ($null -ne $msg.PSObject.Properties['notificationsEnabled'] -and $null -ne $msg.notificationsEnabled) {
                    $patch['notifications'] = [bool]$msg.notificationsEnabled
                }
                if ($null -ne $msg.PSObject.Properties['autoStartGateways'] -and $null -ne $msg.autoStartGateways) {
                    $patch['autoStartGateways'] = [bool]$msg.autoStartGateways
                }
                $saved = Save-UiPrefs $patch
                $null = Send-NativeUi @{
                    type                 = 'setUiPrefsResult'
                    requestId            = $reqId
                    ok                   = $true
                    uiTheme              = [string]$saved.theme
                    notificationsEnabled = [bool]$saved.notifications
                    autoStartGateways    = [bool]$saved.autoStartGateways
                    message              = '偏好设置已保存。'
                }
            } catch {
                Write-TrayLog ('[ui] 保存偏好设置失败：' + $_.Exception.Message)
                $cur = Get-UiPrefs
                $null = Send-NativeUi @{
                    type                 = 'setUiPrefsResult'
                    requestId            = $reqId
                    ok                   = $false
                    uiTheme              = [string]$cur.theme
                    notificationsEnabled = [bool]$cur.notifications
                    autoStartGateways    = [bool]$cur.autoStartGateways
                    message              = '保存偏好设置失败：' + $_.Exception.Message
                }
            }
        }
        "openDir" {
            $target = [string]$msg.target
            if ($target -notin @('claude', 'codex')) {
                Write-TrayLog ('[ui] 拒绝非法目录打开请求：' + $target)
                return
            }
            try {
                $dirPath = if ($target -eq 'claude') {
                    $p = if ($lgClaudeConfigPath) { Split-Path -Parent $lgClaudeConfigPath } else { '' }
                    if ($p -and (Test-Path -LiteralPath $p)) { $p } else { $lgInstallRoot }
                } else {
                    if ($script:codexRoot) { $script:codexRoot } else { Resolve-CodexRoot }
                }
                if ($dirPath -and -not (Test-Path -LiteralPath $dirPath)) {
                    New-Item -ItemType Directory -Force -Path $dirPath | Out-Null
                }
                if ($dirPath) {
                    $openDir = ([string]$dirPath).Trim()
                    if ($openDir.Length -gt 3) { $openDir = $openDir.TrimEnd('\', '/') }
                    Start-Process -FilePath 'explorer.exe' -ArgumentList @('"' + $openDir + '"') | Out-Null
                }
            } catch {
                Write-TrayLog ('[ui] 打开目录失败：' + $_.Exception.Message)
            }
        }
        "createShortcut" {
            $reqId = 0
            try { $reqId = [int]$msg.requestId } catch { $reqId = 0 }
            $target = [string]$msg.target
            if ($target -notin @('startMenu', 'desktop')) {
                Write-TrayLog ('[ui] 拒绝非法快捷方式目标：' + $target)
                $null = Send-NativeUi @{
                    type      = 'createShortcutResult'
                    requestId = $reqId
                    ok        = $false
                    target    = $target
                    message   = '不支持的快捷方式目标。'
                }
                return
            }
            try {
                $null = New-AppShortcut $target
                $okMsg = if ($target -eq 'startMenu') { '已创建或更新开始菜单快捷方式。' } else { '已创建或更新桌面快捷方式。' }
                $null = Send-NativeUi @{
                    type      = 'createShortcutResult'
                    requestId = $reqId
                    ok        = $true
                    target    = $target
                    message   = $okMsg
                }
            } catch {
                Write-TrayLog ('[ui] 创建快捷方式失败：' + $_.Exception.Message)
                $null = Send-NativeUi @{
                    type      = 'createShortcutResult'
                    requestId = $reqId
                    ok        = $false
                    target    = $target
                    message   = '创建快捷方式失败：' + $_.Exception.Message
                }
            }
        }
        "codexSwitchMode" {
            $reqId = 0
            try { $reqId = [int]$msg.requestId } catch { $reqId = 0 }
            $modeId = [string]$msg.modeId
            if ($modeId -notin @('official', 'api')) {
                Send-CodexModePayload 'codexModeResult' $reqId $false '不支持的 Codex 模式。'
                return
            }
            if ($script:exitPending -or $script:busy -or $script:codexJob -or $script:switchJob) {
                Send-CodexModePayload 'codexModeResult' $reqId $false 'Codex 网关操作或模式切换进行中，请稍候。'
                return
            }
            $snapshot = Get-MenuSnapshot
            $modeEntry = @($snapshot.ModeItems | Where-Object { [string]$_.ModeId -eq $modeId }) | Select-Object -First 1
            if (-not $modeEntry -or -not [bool]$modeEntry.Enabled) {
                $denyMsg = if ($modeEntry -and [string]$modeEntry.Reason) { [string]$modeEntry.Reason } else { '当前不可切换到该模式。' }
                Send-CodexModePayload 'codexModeResult' $reqId $false $denyMsg
                return
            }
            try {
                $script:pendingCodexModeRequestId = $reqId
                Set-Model ('mode:' + $modeId)
            } catch {
                $script:pendingCodexModeRequestId = 0
                Send-CodexModePayload 'codexModeResult' $reqId $false ('模式切换失败：' + $_.Exception.Message)
            }
        }
        "settingsReveal" {
            $s = $script:nativeSettings
            if ($s -and (Test-StrEq ([string]$msg.sessionId) $s.Id)) {
                $null = Send-NativeUi @{
                    type       = "settingsKey"
                    sessionId  = $s.Id
                    rowId      = [string]$msg.rowId
                    requestSeq = [int]$msg.requestSeq
                    key        = (Get-NativeSettingsKey $s ([string]$msg.rowId))
                }
            }
        }
        "settingsSave" {
            $s = $script:nativeSettings
            if (-not $s -or -not (Test-StrEq ([string]$msg.sessionId) $s.Id)) {
                $null = Send-NativeUi @{
                    type      = "settingsResult"
                    sessionId = [string]$msg.sessionId
                    ok        = $false
                    close     = $false
                    message   = "设置会话已过期，请重新打开设置。"
                }
                return
            }
            if ($script:busy -or $script:codexJob -or $script:switchJob) {
                $null = Send-NativeUi @{
                    type      = "settingsResult"
                    sessionId = [string]$msg.sessionId
                    ok        = $false
                    close     = $false
                    message   = "Codex 网关操作或模式切换进行中，请稍候再保存。"
                }
                return
            }
            $immediate = [bool]$msg.immediate
            $result = Invoke-NativeSettingsSave $s @($msg.rows)
            $refreshedRows = $null
            if ($result.ok) {
                try {
                    $script:nativeSettings = Refresh-NativeSettingsSession $s @($msg.rows)
                    $refreshedRows = @($script:nativeSettings.Payload.rows)
                } catch {
                    $script:nativeSettings = $null
                    $result.message = [string]$result.message + ' 设置已保存，但后续会话刷新失败，请关闭并重新打开设置。'
                    Write-TrayLog ('[ui] 保存后会话刷新失败：' + $_.Exception.Message)
                }
                Build-Menu
            }
            $outPayload = @{
                type      = "settingsResult"
                sessionId = $s.Id
                ok        = [bool]$result.ok
                close     = $(if ($immediate) { $false } else { [bool]$result.close })
                message   = [string]$result.message
                errors    = @($result.errors)
            }
            if ($immediate -and $null -ne $refreshedRows) {
                $outPayload['rows'] = $refreshedRows
                $liveNow = New-CodexStatusResult $true ''
                $outPayload['currentProvider'] = [string]$liveNow.CurrentProvider
                $outPayload['pendingProvider'] = [string]$liveNow.PendingProvider
                $outPayload['pendingReason'] = [string]$liveNow.PendingReason
                $outPayload['gatewayOnline'] = [bool]$liveNow.GatewayOnline
                $outPayload['gatewayStatusReason'] = [string]$liveNow.GatewayStatusReason
            }
            $null = Send-NativeUi $outPayload
        }
        "settingsCancel" {
            $s = $script:nativeSettings
            if ($s -and (Test-StrEq ([string]$msg.sessionId) $s.Id)) { $script:nativeSettings = $null; $script:nativeRefreshCandidate = $null }
        }
        "settingsClosed" {
            $s = $script:nativeSettings
            if ($s -and (Test-StrEq ([string]$msg.sessionId) $s.Id)) { $script:nativeSettings = $null; $script:nativeRefreshCandidate = $null }
        }
        "quitAcknowledged" {
            $ackId = 0
            [void][int]::TryParse([string]$msg.requestId, [ref]$ackId)
            if ($script:exitPending -and $ackId -eq $script:exitRequestId) {
                $script:exitAckDeadline = $null
                Write-TrayLog "[ui] 界面已接收退出请求，等待用户决定"
            }
        }
        "bye" {
            $byeId = 0
            [void][int]::TryParse([string]$msg.requestId, [ref]$byeId)
            if ($script:exitPending -and $byeId -eq $script:exitRequestId) { Finalize-ExitTray }
        }
        "quitCancelled" {
            $cancelId = 0
            [void][int]::TryParse([string]$msg.requestId, [ref]$cancelId)
            if ($script:exitPending -and $cancelId -eq $script:exitRequestId) {
                $script:exitPending = $false
                $script:exitRequestId = 0
                $script:exitAckDeadline = $null
                Write-TrayLog "[ui] 用户取消退出"
            }
        }
    }
}

function Drain-NativeUi {
    $line = $null
    while ([UiPipeReader]::Lines.TryDequeue([ref]$line)) {
        if (-not $line) { continue }
        if ($line.StartsWith("ERR:")) {
            Write-TrayLog ("[ui] " + $line.Substring(4))
            continue
        }
        if (-not $line.StartsWith("OUT:")) { continue }
        try {
            $msg = $line.Substring(4) | ConvertFrom-Json
        } catch {
            continue
        }
        try { Complete-NativeUiMessage $msg }
        catch { Write-TrayLog ("[ui] 处理消息失败：" + $_.Exception.Message) }
    }

    # 只对“请求是否送达”设时限。用户看确认框多久都可以，不能强杀丢草稿。
    if ($script:exitPending -and $script:exitAckDeadline -and (Get-Date) -gt $script:exitAckDeadline) {
        $script:exitPending = $false
        $script:exitRequestId = 0
        $script:exitAckDeadline = $null
        Write-TrayLog "[warn] 界面未确认退出请求，已取消本次退出"
        try {
            $script:ni.ShowBalloonTip(4000, $script:appName,
                "界面未响应，已取消退出，请重试", [Windows.Forms.ToolTipIcon]::None)
        } catch { }
    }

    $p = $script:nativeUiProc
    if ($p -and $p.HasExited) {
        $script:nativeUiProc = $null
        $script:nativeUiReady = $false
        $script:nativeMenuReady = $false
        $script:nativeSettings = $null
        $script:nativeRefreshCandidate = $null
        $script:exitPending = $false
        $script:exitRequestId = 0
        $script:exitAckDeadline = $null
        if (-not $script:nativeUiStopping) {
            Write-TrayLog ("[warn] 原生界面已退出，切换回兼容菜单（代码 " + $p.ExitCode + "）")
            Enable-LegacyMenu
        }
    }
}

function Show-NativeMenu([int]$x, [int]$y) {
    if (-not (Test-NativeMenuReady)) { return $false }
    $snapshot = Get-UnifiedMenuSnapshot
    $nativeProc = $script:nativeUiProc
    if ($nativeProc -and -not $nativeProc.HasExited) {
        try { [void][DpiHelp]::AllowSetForegroundWindow([int]$nativeProc.Id) } catch { }
    }
    $script:nativeUiRequest++
    $items = New-Object System.Collections.ArrayList
    foreach ($entry in @($snapshot.Items)) {
        [void]$items.Add(@{
            label    = [string]$entry.Label
            provider = [string]$entry.Provider
            checked  = [bool]$entry.Checked
            enabled  = [bool]$entry.Enabled
            reason   = [string]$entry.Reason
        })
    }
    $modeItems = New-Object System.Collections.ArrayList
    foreach ($entry in @($snapshot.ModeItems)) {
        [void]$modeItems.Add(@{
            modeId   = [string]$entry.ModeId
            label    = [string]$entry.Label
            provider = [string]$entry.Provider
            checked  = [bool]$entry.Checked
            enabled  = [bool]$entry.Enabled
            reason   = [string]$entry.Reason
        })
    }
    $prefs = Get-UiPrefs
    $ok = Send-NativeUi @{
        type                 = "showMenu"
        requestId            = $script:nativeUiRequest
        x                    = $x
        y                    = $y
        items                = $items.ToArray()
        modes                = $modeItems.ToArray()
        currentProvider      = [string]$snapshot.CurrentProvider
        pendingProvider      = [string]$snapshot.PendingProvider
        pendingReason        = [string]$snapshot.PendingReason
        gatewayOnline        = [bool]$snapshot.GatewayOnline
        gatewayStatusReason  = [string]$snapshot.GatewayStatusReason
        claudeStatus         = [string]$snapshot.ClaudeStatus
        claudeSummary        = [string]$snapshot.ClaudeSummary
        claudeRunning        = [bool]$snapshot.ClaudeRunning
        claudeCanControl     = [bool]$snapshot.ClaudeCanControl
        claudeMode           = [string]$snapshot.ClaudeMode
        claudeModeReason     = [string]$snapshot.ClaudeModeReason
        claudeModes          = @($snapshot.ClaudeModes)
        startupEnabled       = (Get-StartupEnabled)
        uiTheme              = [string]$prefs.theme
        notificationsEnabled = [bool]$prefs.notifications
        autoStartGateways    = [bool]$prefs.autoStartGateways
    }
    if ($ok) {
        $script:nativeShownRequest = $script:nativeUiRequest
    } else {
        $script:nativeUiReady = $false
        Enable-LegacyMenu
    }
    return $ok
}

try { $null = Refresh-HotPendingCache } catch { }
Build-Menu
# 启动后安排一次异步只读核对；记录损坏时保持待处理并阻止重新写入
try {
    if ($script:hotPendingStatus -eq "valid" -and $script:hotPending) {
        [void](Start-StartupPendingVerify)
    }
} catch {
    Write-TrayLog ("[warn] 启动待核对检查失败：" + $_.Exception.Message)
}

# UI 线程的排空器：读取线程只往队列里放行，所有命令仍在原 STA 线程执行。
$script:nativeUiTimer = New-Object System.Windows.Forms.Timer
$script:nativeUiTimer.Interval = 50
$script:claudeJob = $null
$script:claudeStatus = $null
$script:claudeStatusAt = [DateTime]::MinValue
$script:claudeStatusWaiters = New-Object System.Collections.ArrayList
$script:claudeQueuedControl = $null
$script:claudeQueuedSettings = New-Object System.Collections.ArrayList
$script:claudeNextStatus = (Get-Date)
$script:nativeUiTimer.Add_Tick({
    try { Drain-NativeUi } catch { Write-TrayLog ('[ui] 排空失败：' + $_.Exception.Message) }
    try { Complete-ClaudeControl } catch { Write-TrayLog ('[claude] 处理结果失败：' + $_.Exception.Message) }
    try { Complete-CodexControl } catch { Write-TrayLog ('[codex] 处理结果失败：' + $_.Exception.Message) }
    try { Complete-LiteGatewayMaintenance } catch { Write-TrayLog '[maintenance] 处理结果失败。' }
    try {
        if (-not $script:exitPending -and $null -ne $script:showSettingsEvent -and $script:showSettingsEvent.WaitOne(0)) { Open-SettingsWindow }
    } catch [ObjectDisposedException] { } catch { Write-TrayLog ('[ui] 唤醒失败：' + $_.Exception.Message) }
    try { if (-not $script:exitPending -and -not $script:claudeJob -and (Get-Date) -ge $script:claudeNextStatus) { $null = Start-ClaudeControl 'status' } } catch { }
})
$script:nativeUiTimer.Start()
try {
    if (Test-Path -LiteralPath $lgClaudeConfigPath) {
        $prefsStart = Get-UiPrefs
        $startupMode = (Get-ClaudeDesktopModeState).Mode
        if ([bool]$prefsStart.autoStartGateways -and $startupMode -eq 'api') {
            $null = Start-ClaudeControl 'start'
        } else {
            if ([bool]$prefsStart.autoStartGateways) {
                Write-TrayLog ('[claude] 当前模式为 ' + $startupMode + '，启动阶段仅检测状态。')
            } else {
                Write-TrayLog '[claude] 已关闭“启动时自动启动网关”，启动阶段仅检测状态。'
            }
            $null = Start-ClaudeControl 'status'
        }
    }
} catch { Write-TrayLog ('[claude] 启动检查失败：' + $_.Exception.Message) }

# 每次展开前重建一次：Codex 自己改了配置、或用户在别处改过，勾选都不会过期
$script:menu.Add_Opening({ Build-Menu })
$script:ni.Add_DoubleClick({
    try { Open-SettingsWindow } catch { Write-TrayLog ('[ui] 双击打开设置失败：' + $_.Exception.Message) }
})
$script:ni.Add_MouseUp({
    param($sender, $e)
    if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Right) { return }
    # 兼容模式由 ContextMenuStrip 自己弹出，避免两套菜单同时响应
    if ($script:ni.ContextMenuStrip) { return }
    # 先记录松手位置，再读快照；快照期间鼠标可能已经移动。
    $pos = [System.Windows.Forms.Cursor]::Position
    $p = $script:nativeUiProc
    if ((-not $p -or $p.HasExited) -and (Get-NativeUiExe)) {
        if ($p -and $p.HasExited) { Write-TrayLog '[ui] 原生界面进程已退出，尝试重新启动并回退兼容菜单' }
        else { Write-TrayLog '[ui] 原生界面未运行，尝试启动并回退兼容菜单' }
        try { [void](Start-NativeUi) } catch { Write-TrayLog ('[ui] 重新启动原生界面失败：' + $_.Exception.Message) }
    }
    if (-not (Show-NativeMenu $pos.X $pos.Y)) {
        try { $script:menu.Show($pos) } catch { }
    }
})

# 原生界面可用时默认不挂 ContextMenuStrip；启动失败或之后异常退出才切回兼容菜单。
if (Get-NativeUiExe) {
    if (-not (Start-NativeUi)) { Enable-LegacyMenu }
} else {
    Enable-LegacyMenu
}

$form = New-Object System.Windows.Forms.Form
$form.ShowInTaskbar = $false
$form.WindowState = "Minimized"
$form.FormBorderStyle = "None"
$form.Opacity = 0
$form.Show()
[System.Windows.Forms.Application]::Run()
