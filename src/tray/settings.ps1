# settings.ps1 — 设置窗口与配置改写（由 tray.ps1 点源加载）
#
# 职责：
#   1. ~\.codex\.tray-providers.json —— 菜单顺序、每家的预设模型、第三方模型清单
#   2. config.toml  —— 增删改 [model_providers.<id>] 段（只动管理过的段，其余原样保留）
#   3. models.json  —— 增删改第三方模型条目（官方条目原样保留，用 JavaScriptSerializer 解析）
#
# 约定：
#   - 任何异常都不能让托盘退出；窗口里用 MessageBox，托盘里用 Write-TrayLog。
#   - 写盘前先备份，token 永远不进日志。
#   - PS 5.1 的 ConvertFrom-Json 解析不了这份 600 KB 的 models.json，统一用 JavaScriptSerializer。

if (-not $script:codexRoot) {
    $explicit = $env:CODEX_HOME
    if (-not [string]::IsNullOrWhiteSpace($explicit)) {
        try { $script:codexRoot = [IO.Path]::GetFullPath($explicit.Trim()) } catch { $script:codexRoot = $explicit.Trim() }
    } else {
        $script:codexRoot = [IO.Path]::GetFullPath((Join-Path $env:USERPROFILE ".codex"))
    }
}
$script:providersFile = Join-Path $script:codexRoot ".tray-providers.json"
$script:pendingFile   = Join-Path $script:codexRoot ".tray-pending.json"
# tray.ps1 点源前会把 $script:appDir 设成程序目录；被测试脚本以 scriptblock 方式加载时，
# $PSScriptRoot 可能为空，再回退到当前目录。
if (-not $script:appDir) {
    $script:appDir = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
}
$script:templateFile = Join-Path $script:appDir "model-template.json"
$script:settingsOpen  = $false
$script:st            = $null
# 写入暂停：上次事务恢复未完成，或恢复需要客户端先退出。此时切换/保存一律拒绝。
$script:writeBlocked       = $false
$script:writeBlockedReason = ""
# 写入串行化；设置窗口的 DoEvents() 可能让第二次保存重入
$script:writeLocked        = $false
# 仅测试使用：注入 Replace / 备份 / 提交后校验等故障。正常运行时为 $null。
$script:testHooks          = $null

# ---------------- JSON ----------------

function Get-JsonSerializer {
    Add-Type -AssemblyName System.Web.Extensions -ErrorAction Stop
    $ser = New-Object System.Web.Script.Serialization.JavaScriptSerializer
    $ser.MaxJsonLength = [int]::MaxValue
    return $ser
}

function ConvertFrom-JsonSafe([string]$text) {
    return (Get-JsonSerializer).DeserializeObject($text)
}

function Format-JsonNumber($n) {
    if ($n -is [double] -or $n -is [single]) {
        return ([double]$n).ToString("R", [Globalization.CultureInfo]::InvariantCulture)
    }
    try { return ([decimal]$n).ToString([Globalization.CultureInfo]::InvariantCulture) }
    catch { return [string]$n }
}

function Format-JsonString([string]$s) {
    $s = $s.Replace('\', '\\').Replace('"', '\"')
    $s = $s.Replace("`b", '\b').Replace("`f", '\f').Replace("`n", '\n').Replace("`r", '\r').Replace("`t", '\t')
    if ([regex]::IsMatch($s, '[\x00-\x1f]')) {
        $s = [regex]::Replace($s, '[\x00-\x1f]', { param($m) '\u{0:x4}' -f [int][char]$m.Value })
    }
    return '"' + $s + '"'
}

function Write-JsonValue($value, $sb, [int]$ind) {
    $pad = "  " * $ind
    if ($null -eq $value) { [void]$sb.Append("null"); return }
    if ($value -is [string]) { [void]$sb.Append((Format-JsonString $value)); return }
    if ($value -is [bool]) { [void]$sb.Append($(if ($value) { "true" } else { "false" })); return }
    if ($value -is [ValueType]) { [void]$sb.Append((Format-JsonNumber $value)); return }
    if ($value -is [System.Collections.IDictionary]) {
        if ($value.Count -eq 0) { [void]$sb.Append("{}"); return }
        [void]$sb.Append("{")
        $i = 0
        foreach ($k in $value.Keys) {
            if ($i -gt 0) { [void]$sb.Append(",") }
            [void]$sb.Append("`r`n" + $pad + "  " + (Format-JsonString ([string]$k)) + ": ")
            Write-JsonValue $value[$k] $sb ($ind + 1)
            $i++
        }
        [void]$sb.Append("`r`n" + $pad + "}")
        return
    }
    if ($value -is [System.Collections.IList]) {
        if ($value.Count -eq 0) { [void]$sb.Append("[]"); return }
        [void]$sb.Append("[")
        for ($i = 0; $i -lt $value.Count; $i++) {
            if ($i -gt 0) { [void]$sb.Append(",") }
            [void]$sb.Append("`r`n" + $pad + "  ")
            Write-JsonValue $value[$i] $sb ($ind + 1)
        }
        [void]$sb.Append("`r`n" + $pad + "]")
        return
    }
    [void]$sb.Append((Format-JsonString ([string]$value)))
}

function ConvertTo-JsonPrettyText($value) {
    $sb = New-Object System.Text.StringBuilder
    Write-JsonValue $value $sb 0
    return $sb.ToString()
}

function Clone-JsonValue($value) {
    $ser = Get-JsonSerializer
    return $ser.DeserializeObject($ser.Serialize($value))
}

# ---------------- 原子写入、事务与恢复 ----------------
#
# 正式文件只通过「同目录临时文件 + 原子替换」提交。替换失败时不再直接覆盖原文件，
# 而是回滚到本批开始前的字节。多文件保存另外写一份 .tray-pending.json 恢复清单，
# 进程中途退出后，下次启动按清单回滚或完成清理。
#
# 测试通过 $script:testHooks 注入故障；正常运行时是 $null。

function Get-FileSha256([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $fs = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
        try { $bytes = $sha.ComputeHash($fs) } finally { $fs.Dispose() }
        return ([BitConverter]::ToString($bytes)).Replace("-", "")
    } finally {
        $sha.Dispose()
    }
}

function Get-TextSha256([string]$text) {
    if ($null -eq $text) { $text = "" }
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes([string]$text)
        return ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace("-", "")
    } finally {
        $sha.Dispose()
    }
}

function Get-BytesSha256([byte[]]$bytes) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace("-", "") }
    finally { $sha.Dispose() }
}

# 大小写敏感的字符串比较：token、URL 的大小写变化也是一次真实修改。
function Test-StrEq([string]$a, [string]$b) {
    return [string]::Equals([string]$a, [string]$b, [StringComparison]::Ordinal)
}

function New-OperationId {
    return [Guid]::NewGuid().ToString("N").Substring(0, 12)
}

function New-TempSibling([string]$target, [string]$opId, [string]$tag) {
    $dir = [IO.Path]::GetDirectoryName($target)
    return (Join-Path $dir ("." + [IO.Path]::GetFileName($target) + "." + $tag + "-" + $opId))
}

function Write-NewTextFile([string]$path, [string]$text) {
    $enc = New-Object System.Text.UTF8Encoding($false)
    $bytes = $enc.GetBytes([string]$text)
    $fs = New-Object IO.FileStream($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $fs.Write($bytes, 0, $bytes.Length)
        $fs.Flush($true)
    } finally {
        $fs.Dispose()
    }
    return (Get-FileSha256 $path)
}

# 按原始字节复制（备份不经过编码转换），源文件用 ReadWrite 共享方式打开。
function Copy-NewFile([string]$src, [string]$dst) {
    $bytes = $null
    $fsIn = [IO.File]::Open($src, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $ms = New-Object IO.MemoryStream
        try { $fsIn.CopyTo($ms); $bytes = $ms.ToArray() } finally { $ms.Dispose() }
    } finally {
        $fsIn.Dispose()
    }
    $fsOut = New-Object IO.FileStream($dst, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try {
        $fsOut.Write($bytes, 0, $bytes.Length)
        $fsOut.Flush($true)
    } finally {
        $fsOut.Dispose()
    }
    return (Get-FileSha256 $dst)
}

# 配置备份可能包含迁移前的第三方明文；只把 DPAPI 密文写入备份文件，
# 保留原始字节和摘要以便事务回滚，兼容 UTF-8 BOM 等既有编码。
function Copy-NewProtectedConfigBackup([string]$src, [string]$dst) {
    $fsIn = [IO.File]::Open($src, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $ms = New-Object IO.MemoryStream
        try { $fsIn.CopyTo($ms); $bytes = $ms.ToArray() } finally { $ms.Dispose() }
    } finally { $fsIn.Dispose() }
    $hash = Get-BytesSha256 $bytes
    Initialize-LiteGatewayCrypto
    $blob = [Security.Cryptography.ProtectedData]::Protect($bytes, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
    $fsOut = New-Object IO.FileStream($dst, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try { $fsOut.Write($blob, 0, $blob.Length); $fsOut.Flush($true) } finally { $fsOut.Dispose() }
    $roundTrip = [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($dst), $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
    if ((Get-BytesSha256 $roundTrip) -ne $hash) { throw "受保护配置备份校验失败" }
    return $hash
}

function Copy-NewUnprotectedConfigBackup([string]$src, [string]$dst, [string]$expectedHash) {
    Initialize-LiteGatewayCrypto
    $bytes = [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($src), $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
    if ((Get-BytesSha256 $bytes) -ne $expectedHash) { throw "受保护配置备份摘要不一致" }
    $fsOut = New-Object IO.FileStream($dst, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::None)
    try { $fsOut.Write($bytes, 0, $bytes.Length); $fsOut.Flush($true) } finally { $fsOut.Dispose() }
    return (Get-FileSha256 $dst)
}

function Remove-FileQuiet([string]$path) {
    if (-not $path) { return }
    try {
        if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force -ErrorAction Stop }
    } catch {
        Write-TrayLog ("[warn] 清理文件失败：" + $_.Exception.Message)
    }
}

# 不注入故障的替换，供恢复清单和恢复动作本身使用。
function Invoke-PlainReplace([string]$temp, [string]$target) {
    # 一定要用 [NullString]::Value：PowerShell 会把 $null 绑成 ""，
    # File.Replace 收到空字符串会报「路径的形式不合法」。
    [IO.File]::Replace($temp, $target, [NullString]::Value)
}

function Invoke-PlainMove([string]$temp, [string]$target) {
    [IO.File]::Move($temp, $target)
}

function Invoke-CommitReplace([string]$temp, [string]$target) {
    if ($script:testHooks -and $script:testHooks.FailReplace) { throw "注入失败：Replace" }
    [IO.File]::Replace($temp, $target, [NullString]::Value)
}

function Invoke-CommitMove([string]$temp, [string]$target) {
    if ($script:testHooks -and $script:testHooks.FailMove) { throw "注入失败：Move" }
    [IO.File]::Move($temp, $target)
}

# 单文件安全写入：临时文件 + 原子替换，失败不再回退到直接覆盖。
# $tag 仅用于测试注入：替换成功、回读之前模拟一次读取异常。
function Write-TextAtomicFile([string]$path, [string]$text, [string]$tag = "") {
    $op = New-OperationId
    $tmp = New-TempSibling $path $op "w"
    try {
        $h = Write-NewTextFile $tmp $text
        if (Test-Path -LiteralPath $path) {
            Invoke-PlainReplace $tmp $path
        } else {
            Invoke-PlainMove $tmp $path
        }
        $tmp = $null
        if ($tag -and $script:testHooks -and $script:testHooks.FailReadbackTag -eq $tag) {
            throw "注入失败：回读"
        }
        if ((Get-FileSha256 $path) -ne $h) { throw "回读摘要不一致" }
    } finally {
        if ($tmp) { Remove-FileQuiet $tmp }
    }
}

function Enter-WriteLock {
    if ($script:writeLocked) { throw "另一个写入操作正在进行，请稍后再试" }
    $script:writeLocked = $true
}

function Exit-WriteLock {
    $script:writeLocked = $false
}

# UI 忙标记：只有真正拿到标记的调用方才能释放。
# 旧写法把 busy 检查放在 try 里，重入的调用返回时仍会执行 finally 清掉外层标记。
function Enter-UiBusy {
    if ($script:busy) { return $false }
    $script:busy = $true
    return $true
}

function Exit-UiBusy([bool]$acquired) {
    if ($acquired) { $script:busy = $false }
}

# 一次读取同时得到文本、存在状态和摘要，避免“文本来自一个版本、摘要来自另一个版本”。
function Get-FileSnapshot([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) {
        return @{ Existed = $false; Text = $null; Hash = $null }
    }
    $fs = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $ms = New-Object IO.MemoryStream
        try { $fs.CopyTo($ms); $bytes = $ms.ToArray() } finally { $ms.Dispose() }
    } finally {
        $fs.Dispose()
    }
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $hash = ([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace("-", "")
    } finally {
        $sha.Dispose()
    }
    $mem = New-Object IO.MemoryStream
    $mem.Write($bytes, 0, $bytes.Length)
    $mem.Position = 0
    $sr = New-Object IO.StreamReader($mem, $true)
    try { $text = $sr.ReadToEnd() } finally { $sr.Dispose() }
    return @{ Existed = $true; Text = $text; Hash = $hash }
}

# 为一个目标准备临时文件和原始备份。$expected 是读取最终输入时的快照：
# 准备阶段必须仍然匹配它，否则说明快照之后文件被外部改过，直接报冲突。
function New-FileChange([string]$kind, [string]$target, [string]$text, $expected, [string]$opId, [int]$index) {
    $expectedExists = [bool]$expected.Existed
    $expectedHash = [string]$expected.Hash
    $nowExists = Test-Path -LiteralPath $target
    if ($nowExists -ne $expectedExists) { throw ("准备阶段目标存在状态已变化：" + $kind) }
    if ($nowExists) {
        $nowHash = Get-FileSha256 $target
        if (-not (Test-StrEq $nowHash $expectedHash)) { throw ("准备阶段目标已被修改：" + $kind) }
    }

    $exists = $expectedExists
    $base = if ($exists) { $expectedHash } else { $null }

    $backup = $null
    $backupHash = $null
    $backupProtected = $exists -and ($kind -eq "config")
    if ($exists) {
        $backup = $target + ".bak-" + (Get-Date -Format "yyyyMMddHHmmss") + "-" + $opId
        if ($script:testHooks -and $script:testHooks.FailBackup) { throw "注入失败：备份" }
        if ($backupProtected) { $backupHash = Copy-NewProtectedConfigBackup $target $backup }
        else { $backupHash = Copy-NewFile $target $backup }
        if ($backupHash -ne $base) { throw ("备份校验失败：" + $kind) }
    }

    $tmp = New-TempSibling $target $opId ("tmp" + $index)
    try {
        $cand = Write-NewTextFile $tmp $text
    } catch {
        Remove-FileQuiet $tmp
        if ($backup) { Remove-FileQuiet $backup }
        throw
    }
    return @{
        Kind       = $kind
        Target     = $target
        Existed    = $exists
        Baseline   = $base
        Candidate  = $cand
        Temp       = $tmp
        Backup     = $backup
        BackupHash = $backupHash
        BackupProtected = [bool]$backupProtected
        OpId       = $opId
        Touched    = $false
    }
}

function Assert-ChangeBaseline($ch) {
    $now = Test-Path -LiteralPath $ch.Target
    if ($now -ne [bool]$ch.Existed) { throw ("提交前目标存在状态变化：" + $ch.Kind) }
    if ($now) {
        $h = Get-FileSha256 $ch.Target
        if ($h -ne $ch.Baseline) { throw ("提交前目标已被修改：" + $ch.Kind) }
    }
}

function Invoke-CommitChange($ch, [scriptblock]$beforeReplace = $null) {
    Assert-ChangeBaseline $ch
    if ($script:testHooks -and $script:testHooks.FailCommitKind -eq $ch.Kind) {
        throw ("注入失败：提交 " + $ch.Kind)
    }
    if ($beforeReplace) { & $beforeReplace $ch }
    if ($ch.Existed) {
        Invoke-CommitReplace $ch.Temp $ch.Target
    } else {
        Invoke-CommitMove $ch.Temp $ch.Target
    }
    # 从这里开始，正式文件已经是本批内容；失败时必须回滚
    $ch.Touched = $true
    $ch.Temp = $null
    if ((Get-FileSha256 $ch.Target) -ne $ch.Candidate) { throw ("提交后摘要不一致：" + $ch.Kind) }
    if ($script:testHooks -and $script:testHooks.FailVerifyKind -eq $ch.Kind) {
        throw ("注入失败：提交后校验 " + $ch.Kind)
    }
}

# 把单个文件恢复到本批开始前的字节；遇到第三种内容就保留现场并拒绝覆盖。
function Restore-FileChange($ch) {
    if ($script:testHooks -and $script:testHooks.CountRestore) {
        $script:testHooks.RestoreCalls = [int]$script:testHooks.RestoreCalls + 1
    }
    $exists = Test-Path -LiteralPath $ch.Target
    if (-not $exists -and -not [bool]$ch.Existed) { return }

    if ($exists) {
        $h = Get-FileSha256 $ch.Target
        if ([bool]$ch.Existed -and $h -eq $ch.Baseline) { return }
        if ($h -eq $ch.Candidate) {
            if ([bool]$ch.Existed) {
                if (-not $ch.Backup -or -not (Test-Path -LiteralPath $ch.Backup)) {
                    throw ("缺少备份，无法恢复：" + $ch.Kind)
                }
                if (-not [bool]$ch.BackupProtected -and (Get-FileSha256 $ch.Backup) -ne $ch.Baseline) {
                    throw ("备份损坏，无法恢复：" + $ch.Kind)
                }
                $tag = "restore-" + [Guid]::NewGuid().ToString("N").Substring(0, 6)
                $tmp = New-TempSibling $ch.Target $ch.OpId $tag
                try {
                    if ([bool]$ch.BackupProtected) { $restoredHash = Copy-NewUnprotectedConfigBackup $ch.Backup $tmp $ch.Baseline }
                    else { $restoredHash = Copy-NewFile $ch.Backup $tmp }
                    if ($restoredHash -ne $ch.Baseline) { throw ("恢复副本校验失败：" + $ch.Kind) }
                    Invoke-PlainReplace $tmp $ch.Target
                    $tmp = $null
                } finally {
                    if ($tmp) { Remove-FileQuiet $tmp }
                }
                if ((Get-FileSha256 $ch.Target) -ne $ch.Baseline) { throw ("恢复后摘要不一致：" + $ch.Kind) }
            } else {
                Remove-Item -LiteralPath $ch.Target -Force -ErrorAction Stop
                if (Test-Path -LiteralPath $ch.Target) { throw ("未能删除本批新建的文件：" + $ch.Kind) }
            }
            return
        }
        throw ("文件内容已被外部修改，保留现场：" + $ch.Kind)
    }

    throw ("文件在恢复前消失，保留现场：" + $ch.Kind)
}

# 准备阶段失败时清理本批已经建好的临时文件和备份（正式文件还没被动过）。
function Remove-PreparedChanges($changes) {
    foreach ($ch in @($changes)) {
        Remove-FileQuiet $ch.Temp
        if ($ch.Backup) { Remove-FileQuiet $ch.Backup }
    }
}

function Read-PendingJournal {
    if (-not $script:pendingFile -or -not (Test-Path -LiteralPath $script:pendingFile)) { return $null }
    return ConvertFrom-JsonSafe ([IO.File]::ReadAllText($script:pendingFile))
}

function Test-JournalField($obj, [string]$key) {
    # JavaScriptSerializer 返回 Dictionary<string,object>（只有 ContainsKey），
    # ConvertFrom-Json 返回 PSCustomObject；两种都按“键是否存在”判断。
    if ($obj -is [System.Collections.IDictionary]) { return (@($obj.Keys) -contains $key) }
    return (@($obj.PSObject.Properties.Name) -contains $key)
}

# 恢复清单结构校验：合法返回 $null，否则返回原因。任何异常都按不合法处理。
# 启动恢复在改动任何文件之前必须先通过这里；复读判断也用它。
function Get-JournalStructureError($doc) {
    try {
        if ($null -eq $doc) { return "清单不是对象" }
        if (-not (Test-JournalField $doc "version")) { return "缺少 version" }
        if ([int]$doc["version"] -ne 1) { return "版本不支持" }
        if (-not (Test-JournalField $doc "opId")) { return "缺少 opId" }
        if ([string]::IsNullOrWhiteSpace([string]$doc["opId"])) { return "操作 ID 为空" }
        if (-not (Test-JournalField $doc "stage")) { return "缺少 stage" }
        $stage = [string]$doc["stage"]
        if (@("prepared", "committed") -notcontains $stage) { return "阶段不合法" }
        if (-not (Test-JournalField $doc "files")) { return "缺少 files" }
        $files = $doc["files"]
        if ($null -eq $files -or
            (-not ($files -is [System.Array]) -and -not ($files -is [System.Collections.IList]))) {
            return "files 不是数组"
        }
        if (@($files).Count -eq 0) { return "files 为空" }
        $i = 0
        foreach ($f in $files) {
            $prefix = "第 " + $i + " 项"
            if ($null -eq $f) { return ($prefix + "为空") }
            $isDict = $f -is [System.Collections.IDictionary]
            if (-not $isDict -and -not ($f -is [System.Management.Automation.PSCustomObject])) {
                return ($prefix + "不是对象")
            }
            foreach ($k in @("kind", "target", "existed", "baseline", "candidate", "temp", "backup")) {
                if (-not (Test-JournalField $f $k)) { return ($prefix + "缺少 " + $k) }
            }
            $kind = [string]$f["kind"]
            if (@("config", "catalog", "providers", "projection", "secure", "routes", "pointer", "managed") -notcontains $kind) { return ($prefix + "的 kind 不支持") }
            if (Test-JournalField $f "backupProtected") {
                if (-not ($f["backupProtected"] -is [bool])) { return ($prefix + "的 backupProtected 不是布尔值") }
                if ([bool]$f["backupProtected"] -and $kind -ne "config") { return ($prefix + "的备份保护标记与 kind 不匹配") }
            }
            if ([string]::IsNullOrWhiteSpace([string]$f["target"])) { return ($prefix + "的 target 为空") }
            if (-not ($f["existed"] -is [bool])) { return ($prefix + "的 existed 不是布尔值") }
            if ([string]::IsNullOrWhiteSpace([string]$f["candidate"])) { return ($prefix + "缺少 candidate") }
            # 字段间一致性：原先存在的目标必须有基线摘要和备份，新建目标两者都必须为空。
            # 备份只在路径层面校验，不在这里读取（已提交批次只依赖候选内容）。
            if ([bool]$f["existed"]) {
                if ([string]::IsNullOrWhiteSpace([string]$f["baseline"])) {
                    return ($prefix + "缺少 baseline")
                }
                if ([string]::IsNullOrWhiteSpace([string]$f["backup"])) {
                    return ($prefix + "缺少 backup")
                }
            } else {
                # 首次创建只允许托管清单与网关受管文件。
                if (@("providers", "projection", "secure", "routes", "pointer", "managed") -notcontains $kind) {
                    return ($prefix + "新建目标只能是受管文件")
                }
                if (-not [string]::IsNullOrWhiteSpace([string]$f["baseline"])) {
                    return ($prefix + "新建目标不应有 baseline")
                }
                if (-not [string]::IsNullOrWhiteSpace([string]$f["backup"])) {
                    return ($prefix + "新建目标不应有 backup")
                }
            }
            # temp 允许为空
            $i++
        }
        return $null
    } catch {
        return ("清单结构异常：" + $_.Exception.Message)
    }
}

# 首次创建清单：只允许新建。目标已存在（上一轮未处理、或别的操作）就中止，
# 绝不能像普通文件那样替换掉。
function New-PendingJournal($doc) {
    if (Test-Path -LiteralPath $script:pendingFile) {
        $msg = ("已有未完成的恢复清单，未开始新的写入；请重启托盘完成恢复：" + $script:pendingFile)
        $script:writeBlocked = $true
        $script:writeBlockedReason = $msg
        throw $msg
    }
    if ($script:testHooks -and $script:testHooks.FailJournal) { throw "注入失败：恢复清单" }
    $text = ConvertTo-Json $doc -Depth 8
    $op = [string]$doc["opId"]
    $tmp = New-TempSibling $script:pendingFile $op "journal"
    try {
        $h = Write-NewTextFile $tmp $text
        # Move 在目标已存在时失败，天然保证“只创建、不覆盖”
        [IO.File]::Move($tmp, $script:pendingFile)
        $tmp = $null
        if ((Get-FileSha256 $script:pendingFile) -ne $h) { throw "恢复清单回读摘要不一致" }
    } finally {
        if ($tmp) { Remove-FileQuiet $tmp }
    }
}

function Save-PendingJournal($doc) {
    if ($script:testHooks -and $script:testHooks.FailJournal) { throw "注入失败：恢复清单" }
    if ($script:testHooks -and $script:testHooks.FailJournalMark) { throw "注入失败：清单标记" }
    $text = ConvertTo-Json $doc -Depth 8
    Write-TextAtomicFile $script:pendingFile $text "journal"
}

# 更新提交标记失败后，独立复读清单判断真实阶段。只有操作 ID、阶段、
# 文件集合与基线/候选摘要都能对上，才给出 prepared 或 committed；
# 其余情况一律 unknown，调用方不得回滚。
function Get-JournalCommitState([string]$opId, $doc) {
    try {
        if ($script:testHooks -and $script:testHooks.FailJournalRecheck) { throw "注入失败：复读清单" }
        $cur = Read-PendingJournal
        if (-not $cur) { return "unknown" }
        if (Get-JournalStructureError $cur) { return "unknown" }
        if (-not (Test-StrEq ([string]$cur["opId"]) $opId)) { return "unknown" }
        $stage = [string]$cur["stage"]

        $wantFiles = @($doc["files"])
        $gotFiles = @($cur["files"])
        if ($gotFiles.Count -ne $wantFiles.Count) { return "unknown" }
        for ($i = 0; $i -lt $wantFiles.Count; $i++) {
            foreach ($k in @("kind", "target", "existed", "baseline", "candidate")) {
                $got = $gotFiles[$i][$k]
                $want = $wantFiles[$i][$k]
                if ($k -eq "existed") {
                    if ([bool]$got -ne [bool]$want) { return "unknown" }
                } elseif (-not (Test-StrEq ([string]$got) ([string]$want))) {
                    return "unknown"
                }
            }
        }
        return $stage
    } catch {
        # 读取、结构、字段比较的任何异常都按“无法确认”处理
        return "unknown"
    }
}

# 更新阶段前核对归属：只允许本次操作、且当前仍是调用方以为的阶段。
function Assert-PendingJournalOwner([string]$opId, [string]$stage) {
    $cur = Read-PendingJournal
    if (-not $cur) { throw "恢复清单已消失，不能更新阶段" }
    if (-not (Test-StrEq ([string]$cur["opId"]) $opId)) { throw "恢复清单不属于本次操作" }
    if (-not (Test-StrEq ([string]$cur["stage"]) $stage)) { throw ("恢复清单阶段不是 " + $stage) }
}

# 只删除本次操作、指定阶段的清单。删除失败保留清单和恢复材料、暂停新写入，
# 错误里写明阶段，供用户重启托盘重试。
function Remove-PendingJournal([string]$opId, [string[]]$allowedStages, [string]$phase) {
    if (-not $script:pendingFile -or -not (Test-Path -LiteralPath $script:pendingFile)) { return }
    $cur = $null
    try { $cur = Read-PendingJournal } catch { }
    if (-not $cur) {
        $msg = ("恢复清单无法解析，保留现场（阶段：" + $phase + "）")
        $script:writeBlocked = $true
        $script:writeBlockedReason = $msg
        throw $msg
    }
    $fileOp = [string]$cur["opId"]
    $fileStage = [string]$cur["stage"]
    if (-not (Test-StrEq $fileOp $opId) -or ($allowedStages -notcontains $fileStage)) {
        $msg = ("恢复清单不属于本次操作，保留现场（阶段：" + $phase + "，期望 " + $opId + "/" +
                ($allowedStages -join "|") + "，实际 " + $fileOp + "/" + $fileStage + "）")
        $script:writeBlocked = $true
        $script:writeBlockedReason = $msg
        throw $msg
    }
    if ($script:testHooks -and ($script:testHooks.FailJournalDelete -or
        $script:testHooks.FailJournalDeletePhase -eq $phase)) {
        $msg = ("注入失败：删除恢复清单（阶段：" + $phase + "）")
        $script:writeBlocked = $true
        $script:writeBlockedReason = $msg
        throw $msg
    }
    try {
        Remove-Item -LiteralPath $script:pendingFile -Force -ErrorAction Stop
        if (Test-Path -LiteralPath $script:pendingFile) { throw "恢复清单仍然存在" }
    } catch {
        $lead = "恢复清单清理未完成"
        if ($phase -eq "commit") { $lead = "配置已提交，但恢复清单清理未完成" }
        elseif ($phase -eq "rollback") { $lead = "已回滚到原版，但恢复清单清理未完成" }
        elseif ($phase -eq "recover-prepared") { $lead = "启动恢复已回滚到原版，但恢复清单清理未完成" }
        elseif ($phase -eq "recover-committed") { $lead = "已提交批次核对完成，但恢复清单清理未完成" }
        $msg = ($lead + "（阶段：" + $phase + "）：" + $_.Exception.Message + "；请关闭 Codex 后重启托盘重试")
        $script:writeBlocked = $true
        $script:writeBlockedReason = $msg
        throw $msg
    }
}

function New-JournalDocument([string]$opId, [string]$stage, $changes) {
    $files = New-Object System.Collections.ArrayList
    foreach ($ch in @($changes)) {
        [void]$files.Add([ordered]@{
            kind      = $ch.Kind
            target    = $ch.Target
            existed   = [bool]$ch.Existed
            baseline  = $ch.Baseline
            candidate = $ch.Candidate
            temp      = $ch.Temp
            backup    = $ch.Backup
            backupProtected = [bool]$ch.BackupProtected
        })
    }
    return [ordered]@{
        version   = 1
        opId      = $opId
        stage     = $stage
        createdAt = (Get-Date).ToString("o")
        files     = $files.ToArray()
    }
}

# 提交一批变更。$verifyAll 在全部提交后执行，失败同样触发回滚。
# 已提交后的清单清理放在可回滚的 try 块之外：清理失败只暂停写入，
# 绝不因此把已经提交的新内容回滚掉。
function Invoke-ChangeBatch($changes, [string]$opId, [scriptblock]$verifyAll, [scriptblock]$beforeReplace = $null) {
    $doc = New-JournalDocument $opId "prepared" $changes
    $attempted = New-Object System.Collections.ArrayList
    $done = 0
    $journalCreated = $false
    $keepScene = $false
    $keepMsg = $null
    try {
        New-PendingJournal $doc
        $journalCreated = $true
        foreach ($ch in @($changes)) {
            if ($script:testHooks -and $script:testHooks.BeforeCommit) {
                & $script:testHooks.BeforeCommit $ch
            }
            # 只有真正碰过正式文件（Touched）才需要回滚。基线冲突或第三方新建
            # 发生在提交之前，回滚列表里不能有它，否则会把别人的文件当成「第三种内容」。
            try {
                Invoke-CommitChange $ch $beforeReplace
            } finally {
                if ($ch.Touched) { [void]$attempted.Add($ch) }
            }
            $done++
            if ($script:testHooks -and $script:testHooks.CrashAfterCommit -eq $done) {
                throw "MPSC_TEST_CRASH"
            }
        }
        if ($verifyAll) { & $verifyAll }
        Assert-PendingJournalOwner $opId "prepared"
        $doc.stage = "committed"
        try {
            Save-PendingJournal $doc
        } catch {
            # 替换可能已经生效，只是回读失败。先独立复读清单再决定要不要回滚。
            $markErr = $_
            Write-TrayLog ("[tx] op=" + $opId + " 清单标记失败：" + $markErr.Exception.Message)
            if ($script:testHooks -and $script:testHooks.OnJournalMarkFailure) {
                & $script:testHooks.OnJournalMarkFailure
            }
            $state = Get-JournalCommitState $opId $doc
            if ($state -eq "committed") {
                # 业务文件都已提交且验证过，按已提交继续清理。
                Write-TrayLog ("[tx] op=" + $opId + " 清单实际已是 committed，继续按已提交处理")
            } elseif ($state -eq "prepared") {
                # 只有确认标记未生效，才允许回滚。
                throw $markErr
            } else {
                # 状态无法确认：保留现场。这里不抛异常，避免被下面的回滚 catch 接住。
                $keepScene = $true
                $keepMsg = ("提交清单状态无法确认，已保留现场（操作 " + $opId + "）：" + $markErr.Exception.Message)
                $script:writeBlocked = $true
                $script:writeBlockedReason = $keepMsg
            }
        }
        if (-not $keepScene -and $script:testHooks -and $script:testHooks.CrashAfterMark) {
            throw "MPSC_TEST_CRASH"
        }
    } catch {
        $orig = $_
        if ($orig.Exception.Message -eq "MPSC_TEST_CRASH") { throw }
        Write-TrayLog ("[tx] op=" + $opId + " 失败：" + $orig.Exception.Message)
        $failed = New-Object System.Collections.ArrayList
        for ($i = $attempted.Count - 1; $i -ge 0; $i--) {
            try { Restore-FileChange $attempted[$i] }
            catch { [void]$failed.Add($_.Exception.Message) }
        }
        if ($failed.Count -gt 0) {
            $script:writeBlocked = $true
            $script:writeBlockedReason = ("上次写入恢复未完成：" + ($failed -join "；"))
            throw $script:writeBlockedReason
        }
        # 回滚已完成：先清清单，再清临时文件。清单清理失败时保留全部恢复材料，
        # 文件已经是本批开始前的版本（原版），不会再被撤销。
        if ($journalCreated) {
            try {
                Remove-PendingJournal $opId @("prepared") "rollback"
            } catch {
                Write-TrayLog ("[tx] op=" + $opId + " 回滚后清单清理失败：" + $_.Exception.Message)
                throw
            }
        }
        if ($attempted.Count -eq 0) {
            # 没有任何正式文件被碰过，连备份也不需要留
            foreach ($ch in @($changes)) { Remove-FileQuiet $ch.Backup }
        }
        foreach ($ch in @($changes)) { Remove-FileQuiet $ch.Temp }
        Write-TrayLog ("[tx] op=" + $opId + " 已回滚")
        throw $orig
    }

    if ($keepScene) {
        Write-TrayLog ("[tx] op=" + $opId + " 保留现场：" + $keepMsg)
        throw $keepMsg
    }

    # 已确认 committed：删除清单前核对三份目标，缺失、摘要不符或无法读取
    # 都算冲突，保留现场。核验本身再出意外也必须先暂停写入再抛，不能让
    # 外层 catch 误以为可以重新启动客户端。
    $conflicts = @()
    try {
        $conflicts = @(Get-CommittedBatchConflicts $changes)
    } catch {
        $conflicts = @("核验失败：" + $_.Exception.Message)
    }
    if ($conflicts.Count -gt 0) {
        $msg = ("已提交批次的目标文件与清单不一致，保留现场：" + ($conflicts -join "；"))
        $script:writeBlocked = $true
        $script:writeBlockedReason = $msg
        throw $msg
    }

    # 已提交。清理失败会抛出并暂停写入，但新内容保留。
    Remove-PendingJournal $opId @("committed") "commit"
    foreach ($ch in @($changes)) { Remove-FileQuiet $ch.Temp }
    Write-TrayLog ("[tx] op=" + $opId + " 提交完成：" + ((@($changes) | ForEach-Object { $_.Kind }) -join ","))
}

# 恢复清单的目标白名单：路径 → 允许的 kind。恢复时逐条核对类别，
# 不能只按路径放行；lastModelFile 从不进清单，不在这里放行。
function Get-AllowedWriteTargets {
    $map = @{}
    $defs = @(
        @{ Name = "cfg";     Kind = "config" },
        @{ Name = "catalog"; Kind = "catalog" }
    )
    foreach ($d in $defs) {
        $v = Get-Variable -Name $d.Name -ValueOnly -ErrorAction SilentlyContinue
        if ($v) { $map[([IO.Path]::GetFullPath([string]$v)).ToLowerInvariant()] = $d.Kind }
    }
    if ($script:providersFile) {
        $map[([IO.Path]::GetFullPath([string]$script:providersFile)).ToLowerInvariant()] = "providers"
    }
    try {
        $gwMap = @(
            @{ Path = (Get-LiteGatewaySecurePath); Kind = "secure" },
            @{ Path = (Get-LiteGatewayActivePath); Kind = "pointer" },
            @{ Path = (Get-LiteGatewayManagedPath); Kind = "managed" },
            @{ Path = (Get-LiteGatewayCatalogPath); Kind = "projection" }
        )
        foreach ($g in $gwMap) {
            if ($g.Path) { $map[([IO.Path]::GetFullPath([string]$g.Path)).ToLowerInvariant()] = [string]$g.Kind }
        }
    } catch { }
    return $map
}

# 已提交批次的目标核验：全部存在且摘要等于候选才算完成。启动恢复和
# 在线提交清理共用这一份判断。单个目标的存在性探测或摘要读取失败
# （例如被别的进程独占）同样按“无法核验”返回冲突，绝不向外抛异常。
function Get-CommittedBatchConflicts($changes) {
    $conflicts = New-Object System.Collections.ArrayList
    foreach ($ch in @($changes)) {
        try {
            $exists = Test-Path -LiteralPath $ch.Target
            if (-not $exists) {
                [void]$conflicts.Add($ch.Kind + "：" + $ch.Target + "（文件不存在）")
                continue
            }
            $h = Get-FileSha256 $ch.Target
            if (-not (Test-StrEq $h $ch.Candidate)) {
                [void]$conflicts.Add($ch.Kind + "：" + $ch.Target + "（摘要不符）")
            }
        } catch {
            [void]$conflicts.Add($ch.Kind + "：" + $ch.Target + "（无法核验：" +
                $_.Exception.GetType().Name + "）")
        }
    }
    return $conflicts.ToArray()
}

# 启动时按恢复清单处理未完成事务。可重复执行；遇到第三种内容时保留现场并抛错。
function Invoke-PendingRecovery([bool]$ClientRunning) {
    $result = @{ Recovered = $false; Blocked = $false; Reason = "" }
    if (-not $script:pendingFile -or -not (Test-Path -LiteralPath $script:pendingFile)) { return $result }

    $doc = ConvertFrom-JsonSafe ([IO.File]::ReadAllText($script:pendingFile))
    $structErr = Get-JournalStructureError $doc
    if ($structErr) {
        $msg = ("恢复清单结构无效，未改动任何文件：" + $structErr + "（" + $script:pendingFile + "）")
        $script:writeBlocked = $true
        $script:writeBlockedReason = $msg
        throw $msg
    }
    $opId = [string]$doc["opId"]
    $stage = [string]$doc["stage"]

    $allowed = Get-AllowedWriteTargets
    $files = New-Object System.Collections.ArrayList
    $seenTargets = @{}
    $cfgValue = Get-Variable -Name "cfg" -ValueOnly -ErrorAction SilentlyContinue
    $cfgKey = if ($cfgValue) { ([IO.Path]::GetFullPath([string]$cfgValue)).ToLowerInvariant() } else { $null }
    $needsConfig = $false
    try {
        foreach ($f in @($doc["files"])) {
            if ($null -eq $f) { continue }
            $target = [IO.Path]::GetFullPath([string]$f["target"])
            $key = $target.ToLowerInvariant()
            $kind = [string]$f["kind"]
            if (-not $allowed.ContainsKey($key)) {
                $gwDir = ""
                try { $gwDir = [IO.Path]::GetFullPath((Get-LiteGatewayDir)).ToLowerInvariant() } catch { }
                $tDir = [IO.Path]::GetDirectoryName($target).ToLowerInvariant()
                $tName = [IO.Path]::GetFileName($target)
                if ($gwDir -and $tDir -eq $gwDir -and $tName -match '^routes\.[0-9]+\.json$' -and $kind -eq "routes") {
                    $allowed[$key] = "routes"
                }
            }
            if (-not $allowed.ContainsKey($key)) { throw ("恢复清单包含未知目标：" + $target) }
            if (-not (Test-StrEq $kind ([string]$allowed[$key]))) {
                throw ("恢复清单目标类别不匹配：" + $kind + " → " + $target)
            }
            if ($seenTargets.ContainsKey($key)) { throw ("恢复清单包含重复目标：" + $target) }
            $seenTargets[$key] = $true

            $dir = [IO.Path]::GetDirectoryName($target)
            foreach ($field in @("temp", "backup")) {
                $p = [string]$f[$field]
                if (-not $p) { continue }
                $full = [IO.Path]::GetFullPath($p)
                if ([IO.Path]::GetDirectoryName($full) -ne $dir) { throw ("恢复清单路径越界：" + $full) }
                $name = [IO.Path]::GetFileName($full)
                $okName = $name.StartsWith("." + [IO.Path]::GetFileName($target) + ".") -or
                          $name.StartsWith([IO.Path]::GetFileName($target) + ".bak-")
                if (-not $okName -or -not $name.Contains($opId)) { throw ("恢复清单文件名不匹配：" + $full) }
            }
            # 是否需要先关闭客户端，按已校验的目标路径判断，不信任清单里的 kind。
            if ($key -eq $cfgKey) { $needsConfig = $true }
            [void]$files.Add(@{
                Kind      = $kind
                Target    = $target
                Existed   = [bool]$f["existed"]
                Baseline  = [string]$f["baseline"]
                Candidate = [string]$f["candidate"]
                Temp      = [string]$f["temp"]
                Backup    = [string]$f["backup"]
                BackupProtected = if (Test-JournalField $f "backupProtected") { [bool]$f["backupProtected"] } else { $false }
                OpId      = $opId
            })
        }
        if ($files.Count -eq 0) { throw "恢复清单没有文件" }
    } catch {
        # 整批校验通过之前不进入恢复循环：保留清单和全部文件，暂停写入。
        $msg = $_.Exception.Message
        $script:writeBlocked = $true
        $script:writeBlockedReason = $msg
        throw
    }

    if ($needsConfig -and $ClientRunning) {
        $result.Blocked = $true
        $result.Reason = "上次写入未完成，需要先关闭 Codex 才能恢复"
        return $result
    }

    if ($stage -eq "committed") {
        # 已提交批次只能核验和清理，绝不能撤销：只要有一份不符，整批保持原样。
        $conflicts = @(Get-CommittedBatchConflicts $files)
        if ($conflicts.Count -gt 0) {
            $msg = "已提交批次与恢复清单不一致，保留现场：" + ($conflicts -join "；")
            $script:writeBlocked = $true
            $script:writeBlockedReason = $msg
            throw $msg
        }
        Remove-PendingJournal $opId @("committed") "recover-committed"
        foreach ($ch in $files) { Remove-FileQuiet $ch.Temp }
        $script:writeBlocked = $false
        $script:writeBlockedReason = ""
        $result.Recovered = $true
        return $result
    }

    $failed = New-Object System.Collections.ArrayList
    for ($i = $files.Count - 1; $i -ge 0; $i--) {
        try { Restore-FileChange $files[$i] }
        catch { [void]$failed.Add($_.Exception.Message) }
    }
    if ($failed.Count -gt 0) {
        $msg = "启动恢复未完成：" + ($failed -join "；")
        $script:writeBlocked = $true
        $script:writeBlockedReason = $msg
        throw $msg
    }
    Remove-PendingJournal $opId @("prepared") "recover-prepared"
    foreach ($ch in $files) { Remove-FileQuiet $ch.Temp }
    $script:writeBlocked = $false
    $script:writeBlockedReason = ""
    $result.Recovered = $true
    return $result
}

# ---------------- 提供商清单（.tray-providers.json） ----------------

function Get-DefaultProviders {
    # 设置页与正式切换只管理 API 方式的第三方提供商，不再包含官方 OpenAI 行，
    # 也不依赖 models.json 来补齐默认模型与推理强度。
    return @(
        @{
            Label = "DeepSeek"; Provider = "deepseek"; Preset = "deepseek-flash"; Builtin = $false
            Models = @(@{ Slug = "deepseek-flash"; Display = "DeepSeek-Flash"; Levels = @("low", "high", "max"); Default = "high" })
        },
        @{
            Label = "BigModel"; Provider = "glm"; Preset = "glm-5.3-flash"; Builtin = $false
            Models = @(@{ Slug = "glm-5.3-flash"; Display = "GLM-5.3-Flash"; Levels = @("low", "high", "max"); Default = "high" })
        },
        @{
            Label = "MiniMax"; Provider = "minimax"; Preset = "MiniMax-M4"; Builtin = $false
            Models = @(@{ Slug = "MiniMax-M4"; Display = "MiniMax-M4"; Levels = @("low", "medium", "high", "xhigh", "max"); Default = "high" })
        }
    )
}

function ConvertFrom-ProviderDocument($doc) {
    $out = New-Object System.Collections.ArrayList
    foreach ($rp in @($doc["providers"])) {
        if ($null -eq $rp) { continue }
        $models = New-Object System.Collections.ArrayList
        foreach ($rm in @($rp["models"])) {
            if ($null -eq $rm) { continue }
            $levels = New-Object System.Collections.ArrayList
            foreach ($lv in @($rm["levels"])) {
                if ($null -ne $lv) { [void]$levels.Add([string]$lv) }
            }
            [void]$models.Add(@{
                Slug = [string]$rm["slug"]
                Display = [string]$rm["display_name"]
                Levels = $levels.ToArray()
                Default = [string]$rm["default"]
            })
        }
        [void]$out.Add(@{
            Label = [string]$rp["label"]
            Provider = [string]$rp["provider"]
            Preset = [string]$rp["preset"]
            Builtin = [bool]$rp["builtin"]
            Models = $models.ToArray()
            IsNew = $false
        })
    }
    return $out.ToArray()
}

# 区分三种情况：首次没有清单（用默认值）、清单正常、清单存在但损坏（暂停写入）。
function Get-ProviderDocumentState {
    $state = @{ Status = "default"; Rows = @(); Text = $null; Reason = "" }
    if (-not (Test-Path -LiteralPath $script:providersFile)) {
        $state.Rows = @(Get-DefaultProviders)
        return $state
    }
    try {
        $text = [IO.File]::ReadAllText($script:providersFile)
        if ([string]::IsNullOrWhiteSpace($text)) { throw "文件为空" }
        $doc = ConvertFrom-JsonSafe $text
        if ($null -eq $doc -or -not ($doc -is [System.Collections.IDictionary])) { throw "清单结构无效" }
        $hasProviders = $false
        foreach ($k in @($doc.Keys)) { if ([string]$k -eq "providers") { $hasProviders = $true; break } }
        if (-not $hasProviders) { throw "缺少 providers 字段" }
        $pv = $doc["providers"]
        if ($null -eq $pv -or -not ($pv -is [System.Array])) { throw "providers 不是数组" }
        $rows = @(ConvertFrom-ProviderDocument $doc)
        if ($pv.Length -gt 0 -and $rows.Count -eq 0) { throw "没有列出任何提供商" }
        $state.Status = "ok"
        $state.Rows = $rows
        $state.Text = $text
        return $state
    } catch {
        $msg = [string]$_.Exception.Message
        if ($msg.Length -gt 200) { $msg = $msg.Substring(0, 200) + "…" }
        Write-TrayLog ("[warn] 提供商清单损坏：" + $msg)
        $state.Status = "invalid"
        $state.Rows = @(Get-DefaultProviders)
        $state.Reason = ("提供商清单无法解析（" + $script:providersFile + "）：" + $msg)
        return $state
    }
}

function Get-ManagedProviders {
    return @((Get-ProviderDocumentState).Rows)
}

# 模型目录状态：missing / invalid 时暂停依赖目录的切换与保存，避免用默认值覆盖真实数据。
function Get-CatalogState {
    $state = @{ Status = "missing"; Entries = @{}; Text = $null; Document = $null; Reason = "" }
    if (-not (Test-Path -LiteralPath $catalog)) {
        $state.Reason = ("找不到模型目录：" + $catalog)
        return $state
    }
    try {
        $text = [IO.File]::ReadAllText($catalog)
        if ([string]::IsNullOrWhiteSpace($text)) { throw "文件为空" }
        $doc = ConvertFrom-JsonSafe $text
        $entries = @{}
        foreach ($e in @($doc["models"])) {
            if ($null -eq $e) { continue }
            $slug = [string]$e["slug"]
            if (-not $slug) { continue }
            $entries[$slug] = @{
                Display    = [string]$e["display_name"]
                Visibility = [string]$e["visibility"]
            }
        }
        if ($entries.Count -eq 0) { throw "没有模型条目" }
        $state.Status = "ok"
        $state.Entries = $entries
        $state.Text = $text
        $state.Document = $doc
        return $state
    } catch {
        $msg = [string]$_.Exception.Message
        if ($msg.Length -gt 200) { $msg = $msg.Substring(0, 200) + "…" }
        Write-TrayLog ("[warn] 模型目录不可用：" + $msg)
        $state.Status = "invalid"
        $state.Reason = ("models.json 无法解析（" + $catalog + "）：" + $msg)
        return $state
    }
}

# 提供商 → 模型、模型 → 提供商。第三方模型以这里为准，不再从目录反推归属。
function New-ModelOwnership($rows) {
    $byProvider = @{}
    $bySlug = @{}
    $dupes = @{}
    foreach ($r in @($rows)) {
        if ($r.Builtin) { continue }
        $p = [string]$r.Provider
        if (-not $byProvider.ContainsKey($p)) { $byProvider[$p] = @{} }
        foreach ($m in @($r.Models)) {
            $s = [string]$m.Slug
            if (-not $s) { continue }
            $byProvider[$p][$s] = $true
            if ($bySlug.ContainsKey($s)) { $dupes[$s] = $true } else { $bySlug[$s] = $p }
        }
    }
    return @{ ByProvider = $byProvider; BySlug = $bySlug; Duplicates = $dupes }
}

function Test-ModelAllowed([string]$provider, [string]$model, $row, $ownership, $cstate) {
    if (-not $model) { return @{ Ok = $false; Reason = "没有可用模型" } }
    if ($ownership.Duplicates.ContainsKey($model)) {
        return @{ Ok = $false; Reason = ("模型 " + $model + " 被多家提供商重复声明") }
    }
    if ($cstate.Status -ne "ok") { return @{ Ok = $false; Reason = $cstate.Reason } }
    if (-not $cstate.Entries.ContainsKey($model)) {
        return @{ Ok = $false; Reason = ("models.json 里没有 " + $model) }
    }
    if ($row.Builtin) {
        if ($ownership.BySlug.ContainsKey($model)) {
            return @{ Ok = $false; Reason = ("模型 " + $model + " 不属于官方目录") }
        }
        if ([string]$cstate.Entries[$model].Visibility -eq "hide") {
            return @{ Ok = $false; Reason = ("模型 " + $model + " 未在官方目录中展示") }
        }
        return @{ Ok = $true; Reason = "" }
    }
    if (-not $ownership.ByProvider.ContainsKey($provider) -or
        -not $ownership.ByProvider[$provider].ContainsKey($model)) {
        return @{ Ok = $false; Reason = ("模型 " + $model + " 不属于提供商 " + $provider) }
    }
    return @{ Ok = $true; Reason = "" }
}

# 菜单与点击共用的解析：上次模型优先，失效才回落预设；两者都不可用时给出原因。
function Resolve-ProviderModel($row, $last, $ownership, $cstate) {
    $provider = [string]$row.Provider
    $preset = [string]$row.Preset
    $remembered = $null
    if ($last -and $last.ContainsKey($provider)) { $remembered = [string]$last[$provider] }

    $problems = New-Object System.Collections.ArrayList
    foreach ($cand in @($remembered, $preset)) {
        if (-not $cand) { continue }
        $chk = Test-ModelAllowed $provider $cand $row $ownership $cstate
        if ($chk.Ok) {
            $src = if (Test-StrEq $cand $remembered) { "last" } else { "preset" }
            return @{ Model = $cand; Source = $src; Problems = @() }
        }
        [void]$problems.Add($chk.Reason)
    }
    if ($problems.Count -eq 0) { [void]$problems.Add("没有可用模型") }
    return @{ Model = $null; Source = $null; Problems = @($problems | Select-Object -Unique) }
}

function ConvertTo-ModelsTable($rows) {
    $t = [ordered]@{}
    foreach ($r in @($rows)) {
        $t[[string]$r.Label] = @{ model = [string]$r.Preset; provider = [string]$r.Provider }
    }
    return $t
}

function Get-ModelsTable {
    return (ConvertTo-ModelsTable (Get-ManagedProviders))
}

function ConvertTo-ProviderDocument($rows) {
    $ps = New-Object System.Collections.ArrayList
    foreach ($r in @($rows)) {
        $ms = New-Object System.Collections.ArrayList
        foreach ($m in @($r.Models)) {
            [void]$ms.Add([ordered]@{
                slug = [string]$m.Slug
                display_name = [string]$m.Display
                levels = @([string[]]@($m.Levels))
                default = [string]$m.Default
            })
        }
        [void]$ps.Add([ordered]@{
            label = [string]$r.Label
            provider = [string]$r.Provider
            preset = [string]$r.Preset
            builtin = [bool]$r.Builtin
            models = $ms
        })
    }
    return [ordered]@{ version = 1; providers = $ps }
}

# ---------------- config.toml 段 ----------------

function ConvertTo-TomlString([string]$v) {
    return $v.Replace('\', '\\').Replace('"', '\"')
}

function Get-ConfigSections([string]$text) {
    $ms = [regex]::Matches($text, '(?m)^[ \t]*\[([^\]\r\n]+)\][ \t]*(?=\r?$)')
    $list = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $ms.Count; $i++) {
        $end = if ($i + 1 -lt $ms.Count) { $ms[$i + 1].Index } else { $text.Length }
        [void]$list.Add(@{
            Name = $ms[$i].Groups[1].Value.Trim()
            Start = $ms[$i].Index
            HeaderEnd = $ms[$i].Index + $ms[$i].Length
            End = $end
        })
    }
    # 不要在这里加逗号包一层：调用方用管道筛选（Get-ConfigSections ... | Where-Object），
    # 包成单元素数组会让整组 section 变成一个对象，$s[0].End 就变成数组了。
    return $list.ToArray()
}

function Get-SectionValue([string]$body, [string]$key) {
    # 值里可能有 \" 或 \\，所以不能简单用 [^"]* 去截
    $m = [regex]::Match($body, '(?m)^[ \t]*' + [regex]::Escape($key) + '[ \t]*=[ \t]*"((?:[^"\\]|\\.)*)"[ \t]*\r?$')
    if ($m.Success) { return [regex]::Replace($m.Groups[1].Value, '\\(.)', '$1') }
    return $null
}

function Get-ProviderSectionValues([string]$text, [string]$id) {
    $s = @(Get-ConfigSections $text | Where-Object { $_.Name -eq ("model_providers." + $id) })
    if ($s.Count -ne 1) { return $null }
    $body = $text.Substring($s[0].HeaderEnd, $s[0].End - $s[0].HeaderEnd)
    return @{
        base_url = Get-SectionValue $body "base_url"
        wire_api = Get-SectionValue $body "wire_api"
        token    = Get-SectionValue $body "experimental_bearer_token"
        name     = Get-SectionValue $body "name"
    }
}

function Get-ProviderSectionCount([string]$text, [string]$id) {
    return @(Get-ConfigSections $text | Where-Object { $_.Name -eq ("model_providers." + $id) }).Count
}

function Get-ProviderSectionBody([string]$text, [string]$id) {
    $s = @(Get-ConfigSections $text | Where-Object { $_.Name -eq ("model_providers." + $id) })
    if ($s.Count -ne 1) { return $null }
    return $text.Substring($s[0].HeaderEnd, $s[0].End - $s[0].HeaderEnd)
}

function Set-SectionBodyValues([string]$body, $kv) {
    $newline = if ($body.Contains("`r`n")) { "`r`n" } else { "`n" }
    $missing = New-Object System.Collections.ArrayList
    foreach ($k in $kv.Keys) {
        $line = $k + ' = "' + (ConvertTo-TomlString ([string]$kv[$k])) + '"'
        $pat = '(?m)^([ \t]*)' + [regex]::Escape($k) + '[ \t]*=[^\r\n]*'
        $ms = [regex]::Matches($body, $pat)
        if ($ms.Count -gt 1) { throw ("[model_providers] 段里 " + $k + " 出现了 " + $ms.Count + " 次，不敢改") }
        if ($ms.Count -eq 1) {
            $body = [regex]::Replace($body, $pat, ('${1}' + $k + ' = "' + (ConvertTo-TomlString ([string]$kv[$k])) + '"'))
        } else {
            [void]$missing.Add($line)
        }
    }
    if ($missing.Count -gt 0) {
        $ins = ($missing -join $newline) + $newline
        $pos = 0
        if ($body.StartsWith("`r`n")) { $pos = 2 } elseif ($body.StartsWith("`n")) { $pos = 1 }
        $body = $body.Substring(0, $pos) + $ins + $body.Substring($pos)
    }
    return $body
}

function Set-ProviderSectionText([string]$text, [string]$id, $kv) {
    $s = @(Get-ConfigSections $text | Where-Object { $_.Name -eq ("model_providers." + $id) })
    if ($s.Count -gt 1) { throw ("config.toml 里 [model_providers." + $id + "] 出现了 " + $s.Count + " 次，不敢改") }
    if ($s.Count -eq 1) {
        $sec = $s[0]
        $body = $text.Substring($sec.HeaderEnd, $sec.End - $sec.HeaderEnd)
        $newBody = Set-SectionBodyValues $body $kv
        return $text.Substring(0, $sec.HeaderEnd) + $newBody + $text.Substring($sec.End)
    }
    $newline = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $lines = New-Object System.Collections.ArrayList
    [void]$lines.Add($newline + "[model_providers." + $id + "]")
    foreach ($k in $kv.Keys) {
        [void]$lines.Add($k + ' = "' + (ConvertTo-TomlString ([string]$kv[$k])) + '"')
    }
    $suffix = if ($text.EndsWith("`n")) { "" } else { $newline }
    return $text + $suffix + ($lines -join $newline) + $newline
}

function Remove-ProviderSectionText([string]$text, [string]$id) {
    $s = @(Get-ConfigSections $text | Where-Object { $_.Name -eq ("model_providers." + $id) })
    if ($s.Count -eq 0) { return $text }
    if ($s.Count -gt 1) { throw ("config.toml 里 [model_providers." + $id + "] 出现了 " + $s.Count + " 次，不敢删") }
    $sec = $s[0]
    return $text.Substring(0, $sec.Start) + $text.Substring($sec.End)
}

function Apply-ProviderSections([string]$text, $rows, $oldRows, [bool]$AllowPlaintextToken = $false) {
    $newIds = @()
    foreach ($r in @($rows)) { if (-not $r.Builtin) { $newIds += [string]$r.Provider } }
    $oldIds = @()
    foreach ($r in @($oldRows)) { if (-not $r.Builtin) { $oldIds += [string]$r.Provider } }
    foreach ($id in $oldIds) {
        if ($newIds -notcontains $id) { $text = Remove-ProviderSectionText $text $id }
    }
    foreach ($r in @($rows)) {
        if ($r.Builtin) { continue }
        # 用户没改受管字段的段保留磁盘原文，不重建 name 等键
        if ($r.SkipWrite) { continue }
        $kv = [ordered]@{
            name     = [string]$r.Provider
            base_url = [string]$r.BaseUrl
            wire_api = [string]$r.WireApi
        }
        if ($AllowPlaintextToken) { $kv["experimental_bearer_token"] = [string]$r.Token }
        $text = Set-ProviderSectionText $text ([string]$r.Provider) $kv
        if (-not $AllowPlaintextToken) {
            $text = Remove-MigratedProviderTokenLine $text ([string]$r.Provider)
        }
    }
    return $text
}

function Test-ProviderSectionsApplied([string]$text, $rows, $oldRows, [bool]$AllowPlaintextToken = $false) {
    $newIds = @()
    foreach ($r in @($rows)) { if (-not $r.Builtin) { $newIds += [string]$r.Provider } }
    foreach ($r in @($rows)) {
        if ($r.Builtin) { continue }
        $vals = Get-ProviderSectionValues $text ([string]$r.Provider)
        if (-not $vals) { throw ("写盘后找不到 [model_providers." + $r.Provider + "]") }
        if ([string]$vals.base_url -ne [string]$r.BaseUrl) { throw ("写盘后 " + $r.Provider + " 的 base_url 不对") }
        if ([string]$vals.wire_api -ne [string]$r.WireApi) { throw ("写盘后 " + $r.Provider + " 的 wire_api 不对") }
        if (-not $AllowPlaintextToken -and -not [bool]$r.SkipWrite -and [string]$vals.token) { throw ("写盘后 " + $r.Provider + " 仍有明文 experimental_bearer_token") }
    }
    foreach ($r in @($oldRows)) {
        if ($r.Builtin) { continue }
        if ($newIds -notcontains [string]$r.Provider) {
            if (Get-ProviderSectionValues $text ([string]$r.Provider)) {
                throw ("写盘后 [model_providers." + $r.Provider + "] 仍然存在")
            }
        }
    }
}

# ---------------- models.json ----------------

function Get-LevelDescription([string]$effort) {
    switch ($effort) {
        "low"    { return "Fast responses with lighter reasoning" }
        "medium" { return "Balances speed and reasoning depth for everyday tasks" }
        "high"   { return "Greater reasoning depth for complex problems" }
        "xhigh"  { return "Extra high reasoning depth for complex problems" }
        "max"    { return "Maximum reasoning depth for the hardest problems" }
        "ultra"  { return "Maximum reasoning with automatic task delegation" }
    }
    return ""
}

function New-LevelsArray($entry, $levels) {
    $old = @{}
    if ($entry) {
        foreach ($l in @($entry["supported_reasoning_levels"])) {
            if ($l) { $old[[string]$l["effort"]] = [string]$l["description"] }
        }
    }
    $arr = New-Object System.Collections.ArrayList
    foreach ($lv in @($levels)) {
        $e = [string]$lv
        $desc = if ($old.ContainsKey($e)) { $old[$e] } else { Get-LevelDescription $e }
        [void]$arr.Add([ordered]@{ effort = $e; description = $desc })
    }
    # 注意：这里必须返回 object[]。ArrayList 直接塞进 Dictionary<string,object> 会被
    # 包一层 PSObject，之后 JavaScriptSerializer 克隆条目时会报 PSParameterizedProperty 循环引用。
    return ,$arr.ToArray()
}

function Set-CatalogEntry($entry, $m, [int]$priority) {
    $entry["slug"] = [string]$m.Slug
    $entry["display_name"] = [string]$m.Display
    $entry["priority"] = $priority
    $entry["visibility"] = "list"
    $entry["default_reasoning_level"] = [string]$m.Default
    $entry["supported_reasoning_levels"] = New-LevelsArray $entry $m.Levels
}

function Apply-CatalogDocument($doc, $rows, $oldRows) {
    $oldSlugs = @{}
    $oldByProvider = @{}
    foreach ($r in @($oldRows)) {
        if ($r.Builtin) { continue }
        foreach ($m in @($r.Models)) { $oldSlugs[[string]$m.Slug] = $true }
        $first = @($r.Models) | Select-Object -First 1
        if ($first) { $oldByProvider[[string]$r.Provider] = [string]$first.Slug }
    }

    # 目标清单（顺序 = 菜单里的顺序），并给托管条目分配 101 起的优先级
    $desired = New-Object System.Collections.ArrayList
    $prio = 100
    foreach ($r in @($rows)) {
        if ($r.Builtin) { continue }
        foreach ($m in @($r.Models)) {
            $prio++
            [void]$desired.Add(@{ Slug = [string]$m.Slug; Model = $m; Prio = $prio; Provider = [string]$r.Provider })
        }
    }
    $desiredBySlug = @{}
    foreach ($d in $desired) { $desiredBySlug[$d.Slug] = $d }

    # 第一遍：非托管条目原样保留；托管条目留在原位置更新。
    # 不要把它们统一挪到末尾——那样即使没有任何改动，生成的文本也会变，
    # 会把整份 600 KB 的 models.json 白白重写一遍。
    $kept = New-Object System.Collections.ArrayList
    $oldEntries = @{}
    $template = $null
    $used = @{}
    foreach ($e in @($doc["models"])) {
        if ($null -eq $e) { continue }
        $slug = [string]$e["slug"]
        if ($oldSlugs.ContainsKey($slug)) {
            $oldEntries[$slug] = $e
            if (-not $template) { $template = $e }
            if ($desiredBySlug.ContainsKey($slug)) {
                $d = $desiredBySlug[$slug]
                Set-CatalogEntry $e $d.Model $d.Prio
                [void]$kept.Add($e)
                $used[$slug] = $true
            }
            continue
        }
        [void]$kept.Add($e)
    }
    if (-not $template) {
        foreach ($e in $kept) { if ($e["base_instructions"]) { $template = $e; break } }
    }
    if (-not $template -and (Test-Path -LiteralPath $script:templateFile)) {
        $template = ConvertFrom-JsonSafe ([IO.File]::ReadAllText($script:templateFile))
    }
    if (-not $template) { throw "找不到可用的模型模板：models.json 里没有条目，model-template.json 也不在" }

    # 第二遍：新增的托管条目按顺序追加；目录里已有同名非托管条目时就地更新
    foreach ($d in $desired) {
        if ($used.ContainsKey($d.Slug)) { continue }
        $existing = $null
        foreach ($e in $kept) { if ([string]$e["slug"] -eq $d.Slug) { $existing = $e; break } }
        if ($existing) {
            Set-CatalogEntry $existing $d.Model $d.Prio
            $used[$d.Slug] = $true
            continue
        }
        $providerTpl = $null
        if ($oldByProvider.ContainsKey([string]$d.Provider)) {
            $s = $oldByProvider[[string]$d.Provider]
            if ($oldEntries.ContainsKey($s)) { $providerTpl = $oldEntries[$s] }
        }
        $tpl = if ($providerTpl) { $providerTpl } else { $template }
        $entry = Clone-JsonValue $tpl
        Set-CatalogEntry $entry $d.Model $d.Prio
        [void]$kept.Add($entry)
        $used[$d.Slug] = $true
    }
    $doc["models"] = $kept.ToArray()
    return $doc
}

function Test-CatalogHasManaged($doc, $rows) {
    $bySlug = @{}
    foreach ($e in @($doc["models"])) { if ($e) { $bySlug[[string]$e["slug"]] = $e } }
    foreach ($r in @($rows)) {
        if ($r.Builtin) { continue }
        foreach ($m in @($r.Models)) {
            if (-not $bySlug.ContainsKey([string]$m.Slug)) { throw ("写盘后 models.json 里找不到 " + $m.Slug) }
            $e = $bySlug[[string]$m.Slug]
            if ([string]$e["display_name"] -ne [string]$m.Display) {
                throw ("写盘后 " + $m.Slug + " 的 display_name 不对")
            }
            if ([string]$e["default_reasoning_level"] -ne [string]$m.Default) {
                throw ("写盘后 " + $m.Slug + " 的默认推理强度不对")
            }
        }
    }
}

# ---------------- 校验 ----------------

function Get-ValidationErrors($rows, $st) {
    $errs = New-Object System.Collections.ArrayList
    $labels = @{}
    $ids = @{}
    $slugs = @{}
    $n = 0
    foreach ($r in @($rows)) {
        $n++
        $label = [string]$r.Label
        if (-not $label) { [void]$errs.Add("第 " + $n + " 行：提供商名称不能为空") }
        elseif ($labels.ContainsKey($label)) { [void]$errs.Add("提供商名称重复：" + $label) }
        else { $labels[$label] = $true }

        $id = [string]$r.Provider
        if ($r.Builtin) {
            [void]$errs.Add($label + "：官方提供商不在 API 设置范围内，不能保存")
            continue
        }
        if ($id -notmatch '^[a-z0-9][a-z0-9_-]*$') {
            [void]$errs.Add($label + "：provider id 不合法（只允许小写字母、数字、下划线、短横线）")
        } elseif ($ids.ContainsKey($id)) {
            [void]$errs.Add("provider id 重复：" + $id)
        } else {
            $ids[$id] = $true
        }
        if ($id -eq "openai") { [void]$errs.Add("openai 是内置提供商，不能再建一个同名的第三方") }
        if ($id -eq (Get-LiteGatewayProviderId) -or $id -eq 'lite_gateway') { [void]$errs.Add("$id 是本机网关保留 ID，不能作为第三方提供商 ID") }

        $legacyCatalogManaged = ($st -is [System.Collections.IDictionary]) -and $st.ContainsKey("LegacyCatalogManaged") -and [bool]$st.LegacyCatalogManaged
        $urlCheck = Test-GatewayBaseUrl ([string]$r.BaseUrl)
        if (-not [bool]$urlCheck.Ok) {
            [void]$errs.Add($label + "：接口地址无效：" + [string]$urlCheck.Reason)
        }
        if (@("responses", "chat") -notcontains [string]$r.WireApi) {
            [void]$errs.Add($label + "：协议必须是 responses 或 chat")
        }
        if (@($r.Models).Count -eq 0) { [void]$errs.Add($label + "：至少要有一个模型") }

        $preset = [string]$r.Preset
        $presetOk = $false
        foreach ($m in @($r.Models)) {
            $slug = [string]$m.Slug
            if (-not $slug) {
                [void]$errs.Add($label + "：有模型的代号是空的")
            } elseif ($slug -notmatch '^[A-Za-z0-9][A-Za-z0-9._:/-]*$') {
                [void]$errs.Add($label + "：模型ID含不支持的字符：" + $slug)
            } elseif ($slugs.ContainsKey($slug)) {
                [void]$errs.Add("模型ID重复：" + $slug)
            } else {
                $slugs[$slug] = $true
            }
            if ($slug -and $legacyCatalogManaged -and $st.AllCatalogSlugs.ContainsKey($slug) -and -not $st.OldManagedSlugs.ContainsKey($slug)) {
                [void]$errs.Add($label + "：模型ID和目录里已有的条目重名：" + $slug)
            }
            if (-not [string]$m.Display) { [void]$errs.Add($label + " / " + $slug + "：显示名称不能为空") }
            $levels = @($m.Levels)
            if ($levels.Count -eq 0) {
                [void]$errs.Add($label + " / " + $slug + "：至少要选一个推理强度")
            } elseif ($levels -notcontains [string]$m.Default) {
                [void]$errs.Add($label + " / " + $slug + "：默认推理强度必须在已选推理强度中")
            }
            if ($preset -eq $slug) { $presetOk = $true }
        }
        if (-not $presetOk) { [void]$errs.Add($label + "：预设模型必须是该提供商模型列表里的一项") }
    }
    return $errs.ToArray()
}

# ---------------- 保存 ----------------

# 设置窗口打开后 Codex 退出时可能重写 config.toml。保存前按三个来源合并受管字段：
# 打开时的值、用户编辑后的值、当前磁盘值。用户没改的字段跟随磁盘，双方改同一字段则中止。
function Merge-ManagedConfigValues($rows, $oldRows, [string]$baselineText, [string]$latestText) {
    $fields = @(
        @{ Row = "BaseUrl"; Key = "base_url" },
        @{ Row = "WireApi"; Key = "wire_api" },
        @{ Row = "Token";   Key = "token" }
    )
    $out = New-Object System.Collections.ArrayList
    $newIds = @{}
    $oldById = @{}
    foreach ($r in @($oldRows)) {
        if (-not $r.Builtin) { $oldById[[string]$r.Provider] = $true }
    }
    foreach ($r in @($rows)) {
        if (-not $r.Builtin) { $newIds[[string]$r.Provider] = $true }
        $copy = @{}
        foreach ($k in $r.Keys) { $copy[$k] = $r[$k] }
        if (-not $r.Builtin) {
            $id = [string]$r.Provider
            $bCount = Get-ProviderSectionCount $baselineText $id
            $dCount = Get-ProviderSectionCount $latestText $id
            if ($dCount -gt 1) {
                throw ("config.toml 里 [model_providers." + $id + "] 出现 " + $dCount + " 次，请重新打开设置窗口")
            }
            if ($bCount -gt 1) {
                throw ("config.toml 里 [model_providers." + $id + "] 出现 " + $bCount + " 次，请重新打开设置窗口")
            }
            $b = if ($bCount -eq 1) { Get-ProviderSectionValues $baselineText $id } else { $null }
            $d = if ($dCount -eq 1) { Get-ProviderSectionValues $latestText $id } else { $null }

            # 改名碰撞：窗口里新出现的 id 在磁盘上已有同名段，不能当成“新增”去覆盖
            if (-not $oldById.ContainsKey($id) -and $bCount -gt 0) {
                throw ("config.toml 里已经有 [model_providers." + $id + "] 段，不能把提供商改成这个 id，请重新打开设置窗口")
            }

            # 段的存在状态也要做三方比较：外部删除、外部同名新增都中止
            if (-not $b -and $d) {
                throw ("config.toml 里已经有外部创建的 [model_providers." + $id + "]，与本次新增冲突，请重新打开设置窗口")
            }
            if ($b -and -not $d) {
                throw ("config.toml 里 [model_providers." + $id + "] 已被外部删除，请重新打开设置窗口")
            }

            if ($b) {
                $allUnchanged = $true
                foreach ($f in $fields) {
                    $bv = [string]$b[$f.Key]
                    $dv = [string]$d[$f.Key]
                    $uv = [string]$r[$f.Row]
                    if (-not (Test-StrEq $uv $bv)) { $allUnchanged = $false }
                    if (Test-StrEq $uv $bv) {
                        # 用户没改：跟随磁盘（可能是客户端退出时写的）
                        $copy[$f.Row] = $dv
                    } elseif (-not (Test-StrEq $dv $bv) -and -not (Test-StrEq $dv $uv)) {
                        throw ("config.toml 里 " + $id + " 的 " + $f.Key + " 已被外部修改，请重新打开设置窗口")
                    }
                }
                # 整段都没改：保留磁盘原文，不重建 name 等键
                $copy["SkipWrite"] = $allUnchanged
            } else {
                $copy["SkipWrite"] = $false
            }
        }
        [void]$out.Add($copy)
    }

    # 删除提供商前核对整个段；外部改过就拒绝删除，避免误删新增的键
    foreach ($r in @($oldRows)) {
        if ($r.Builtin) { continue }
        $id = [string]$r.Provider
        if ($newIds.ContainsKey($id)) { continue }
        $dCount = Get-ProviderSectionCount $latestText $id
        if ($dCount -gt 1) {
            throw ("config.toml 里 [model_providers." + $id + "] 出现 " + $dCount + " 次，请重新打开设置窗口")
        }
        if ($dCount -eq 0) { continue }   # 外部已删除，本次删除是 no-op
        $bBody = Get-ProviderSectionBody $baselineText $id
        $dBody = Get-ProviderSectionBody $latestText $id
        if ($null -eq $bBody) {
            throw ("config.toml 里 [model_providers." + $id + "] 是外部新增的，不能由本次保存删除")
        }
        if (-not (Test-StrEq ([string]$bBody) ([string]$dBody))) {
            throw ("config.toml 里 [model_providers." + $id + "] 已被外部修改，不能删除该提供商")
        }
    }
    return $out.ToArray()
}

function Get-LiteGatewayRoutePath([int]$generation) {
    return (Join-Path (Get-LiteGatewayDir) ("routes." + $generation + ".json"))
}

function Resolve-LiteGatewayApiModel($rows, [string]$currentModel, $store = $null) {
    $available = @{}
    foreach ($r in @($rows)) {
        if ($r.Builtin) { continue }
        $urlInfo = Test-GatewayBaseUrl ([string]$r.BaseUrl)
        $wire = [string]$r.WireApi
        if (-not $wire) { $wire = "responses" }
        $cred = $false
        if ($store) {
            $tok = Get-LiteGatewayCredentialForRow $store ([string]$r.Provider) ([string]$r.BaseUrl)
            $cred = [bool]$tok
        } else {
            $cred = $true
        }
        if (-not [bool]$urlInfo.Ok -or -not $cred -or $wire -ne "responses") { continue }
        foreach ($m in @($r.Models)) { $slug = [string]$m.Slug; if ($slug) { $available[$slug] = [string]$r.Provider } }
    }
    if ($available.Count -eq 0) { throw "API接入下至少需要一个可用的第三方模型和凭据" }
    if ($currentModel -and $available.ContainsKey($currentModel)) { return $currentModel }
    $last = Get-LastModels
    foreach ($r in @($rows)) {
        if ($r.Builtin) { continue }
        $want = [string]$last[[string]$r.Provider]
        if ($want -and $available.ContainsKey($want) -and $available[$want] -eq [string]$r.Provider) { return $want }
    }
    foreach ($r in @($rows)) {
        if ($r.Builtin) { continue }
        $preset = [string]$r.Preset
        if ($preset -and $available.ContainsKey($preset) -and $available[$preset] -eq [string]$r.Provider) { return $preset }
    }
    foreach ($r in @($rows)) {
        if ($r.Builtin) { continue }
        foreach ($m in @($r.Models)) {
            $slug = [string]$m.Slug
            if ($slug -and $available.ContainsKey($slug) -and $available[$slug] -eq [string]$r.Provider) { return $slug }
        }
    }
    throw "API接入下至少需要一个可用的第三方模型和凭据"
}

function Test-LiteGatewayFormalMode([string]$mode, $store) {
    return ($mode -eq (Get-LiteGatewayModeApiId)) -or
           ($mode -eq (Get-LiteGatewayModeOfficialId)) -or
           ($store -and [bool]$store.Valid)
}

function Get-ProviderSaveConfig($rows, $oldRows, [string]$cfgBase, [string]$cfgText, [bool]$applySections) {
    $mode = Get-LiteGatewayCurrentModeFromText $cfgText
    $store = Read-LiteGatewaySecureStore
    if ($store -and $store.Exists -and -not $store.Valid) {
        throw ("受保护凭据存储已损坏或无法解密，已保留原文件，不能保存或回写明文：" + [string]$store.Error)
    }
    $formal = Test-LiteGatewayFormalMode $mode $store
    $preparedRows = $rows
    $desired = $cfgText
    if ($applySections) {
        $preparedRows = @(Merge-ManagedConfigValues $rows $oldRows $cfgBase $cfgText)
        $desired = Apply-ProviderSections $cfgText $preparedRows $oldRows (-not $formal)
    }
    $managed = Get-LiteGatewayManagedState
    $sync = @{ Store = $store; Changed = $false; MigratedProviderIds = @(); Conflicts = @() }
    if ($formal) {
        $null = Test-LiteGatewayProjectionOwnership $managed
        $sync = Sync-LiteGatewayCredentialStore $preparedRows $oldRows $cfgBase $cfgText $store
        $desired = Remove-MigratedProviderTokens $desired $sync.MigratedProviderIds
    }
    if ($mode -eq (Get-LiteGatewayModeApiId)) {
        $null = Test-LiteGatewaySectionOwnership $cfgText $managed ([string]$store.LocalToken)
        $target = Resolve-LiteGatewayApiModel $preparedRows (Get-TopLevelValue $cfgText "model") $sync.Store
        $desired = Apply-LiteGatewayApiConfig $desired $target ([string]$sync.Store.LocalToken) $managed
    }
    return @{ Mode = $mode; Store = $store; Formal = $formal; Rows = $preparedRows; Sync = $sync; Managed = $managed; Text = $desired }
}

function Assert-ProviderSaveGatewayIdentity($ownership, [bool]$credentialMutation, [bool]$apiRestart) {
    if ($ownership.State -ne "UnknownOrOccupied") { return }
    if ($credentialMutation) {
        throw ("网关身份不明，无法冻结或更新受影响路由，撤销或换绑未完成；原有配置与旧凭据仍保持未变，请先核查端口 4200（" + [string]$ownership.Reason + "）")
    }
    if ($apiRestart) {
        throw ("网关身份不明，无法确认保存后可启动 Codex，请先核查端口 4200（" + [string]$ownership.Reason + "）")
    }
}

function Restore-CodexAfterProviderSave($result) {
    $reason = ""
    if ($script:writeBlocked) {
        $reason = "配置事务需要恢复，写入已暂停"
    } elseif (-not (Get-LiteGatewayCurrentModeLive)) {
        $reason = "无法读取 config.toml 并确认配置模式"
    } else {
        $result.Started = $true
        try {
            $result.StartConfirmed = [bool](Start-Codex)
            if (-not $result.StartConfirmed) { $reason = "等待启动超时，未检测到 Codex 进程" }
        } catch {
            $reason = if ($_.Exception.Message -match '^网关离线，未启动 Codex：.*(?:身份|占用|监听|握手|控制管道)') {
                "网关身份无法核验"
            } elseif ($_.Exception.Message.StartsWith("网关离线，未启动 Codex：")) {
                "网关未就绪"
            } else {
                "启动 Codex 时发生错误"
            }
        }
    }
    if ($reason) { Write-TrayLog ("[warn] 保存设置后 Codex 未恢复：" + $reason) }
    return $reason
}

function Save-ProviderSetup($rows, $oldRows, $baseline) {
    if ($script:writeBlocked) { throw ("写入已暂停：" + $script:writeBlockedReason) }
    if ($script:hotPendingStatus -eq "corrupt") { throw ("待核对记录损坏，已暂停写入：" + [string]$script:hotPendingCorruptReason) }
    if (-not (Test-Path -LiteralPath $cfg)) { throw "找不到 config.toml" }
    $cfgMode0 = "legacy"
    try { $cfgMode0 = Get-LiteGatewayCurrentModeFromText ([IO.File]::ReadAllText($cfg)) } catch { }
    $store0 = Read-LiteGatewaySecureStore
    $formal0 = Test-LiteGatewayFormalMode $cfgMode0 $store0
    # 只有未进入正式双模式的遗留直连配置，且 models.json 存在时，才继续维护旧目录。
    $useLegacyCatalog = ((-not $formal0) -and ($cfgMode0 -eq "legacy") -and (Test-Path -LiteralPath $catalog))
    $pguard = Get-ProviderDocumentState
    if ($pguard.Status -eq "invalid") { throw $pguard.Reason }
    if ($useLegacyCatalog) {
        $cguard = Get-CatalogState
        if ($cguard.Status -ne "ok") { throw $cguard.Reason }
    }

    if (-not $baseline) {
        $baseline = @{
            CfgText          = [IO.File]::ReadAllText($cfg)
            CatalogText      = $(if ($useLegacyCatalog) { [IO.File]::ReadAllText($catalog) } else { $null })
            ProvidersText    = $(if (Test-Path -LiteralPath $script:providersFile) { [IO.File]::ReadAllText($script:providersFile) } else { $null })
            ProvidersExisted = (Test-Path -LiteralPath $script:providersFile)
        }
    } else {
        if ($null -eq $baseline.CfgText) { $baseline.CfgText = [IO.File]::ReadAllText($cfg) }
        if ($useLegacyCatalog -and $null -eq $baseline.CatalogText) { $baseline.CatalogText = [IO.File]::ReadAllText($catalog) }
        if ($null -eq $baseline.ProvidersText -and $baseline.ProvidersExisted) {
            $baseline.ProvidersText = [IO.File]::ReadAllText($script:providersFile)
        }
    }

    $cfgBase  = [string]$baseline.CfgText
    $catBase  = [string]$baseline.CatalogText
    $provBase = [string]$baseline.ProvidersText

    $catalogChanged = $false
    if ($useLegacyCatalog) {
        $docBefore0 = ConvertFrom-JsonSafe $catBase
        $beforeText0 = ConvertTo-JsonPrettyText $docBefore0
        $docAfter0 = Apply-CatalogDocument $docBefore0 $rows $oldRows
        $afterText0 = ConvertTo-JsonPrettyText $docAfter0
        $catalogChanged = -not (Test-StrEq $beforeText0 $afterText0)
        if ($catalogChanged) { Test-CatalogHasManaged $docAfter0 $rows }
    }

    $provDesired = ConvertTo-JsonPrettyText (ConvertTo-ProviderDocument $rows)
    $providersChanged = $true
    if ($baseline.ProvidersExisted) {
        $providersChanged = -not (Test-StrEq $provDesired $provBase)
    }

    $result = @{
        ConfigChanged      = $false
        CatalogChanged     = $catalogChanged
        ProvidersChanged   = $providersChanged
        CredentialsChanged = $false
        GatewayChanged     = $false
        GatewayGeneration  = (Get-LiteGatewayCurrentGeneration)
        GatewayError       = ""
        Stopped            = $false
        CloseSeconds       = 0
        Started            = $false
        StartConfirmed     = $false
        RestartError       = ""
    }

    Enter-WriteLock
    $didStop = $false
    try {
        # 持锁按当前磁盘配置准备候选值。在关闭客户端前拦截已知不可提交的改动。
        $preCfg = Get-FileSnapshot $cfg
        if (-not $preCfg.Existed) { throw "找不到 config.toml" }
        $pre = Get-ProviderSaveConfig $rows $oldRows $cfgBase ([string]$preCfg.Text) $true
        $configChanged = -not (Test-StrEq ([string]$pre.Text) ([string]$preCfg.Text))
        $saveClientSnap = $null
        $needsRestart = $false
        if ($configChanged) {
            try { $saveClientSnap = Get-ClientProcessSnapshot } catch { $saveClientSnap = $null }
            if ($null -eq $saveClientSnap -or -not [bool]$saveClientSnap.Valid) {
                throw '无法核验 Codex 客户端进程身份，已取消保存，未写入任何文件。'
            }
            $needsRestart = [bool]$saveClientSnap.Running
        }
        $apiRestart = $needsRestart -and ($pre.Mode -eq (Get-LiteGatewayModeApiId))
        $credMutation = $pre.Formal -and (
            @(Get-LiteGatewayAffectedSlugsForCredentialChange $oldRows $pre.Rows $pre.Store $pre.Sync.Store).Count -gt 0 -or
            (Test-LiteGatewayCredentialMutation $pre.Store $pre.Sync.Store $oldRows $pre.Rows))
        if ($apiRestart -or $credMutation) {
            Assert-ProviderSaveGatewayIdentity (Test-LiteGatewayOwnership) $credMutation $apiRestart
        }

        # 2) 只有确实要改 config.toml 且客户端在运行时才关闭它
        if ($needsRestart) {
            try {
                $result.CloseSeconds = Stop-Codex $saveClientSnap
                $result.Stopped = $true
                $didStop = $true
            } catch {
                $stopCode = [string]$_.Exception.Message
                if ($stopCode -eq 'CLIENT_EXITED') {
                    # 客户端已自行退出，不标记 didStop，继续重新拍三份快照安全写盘
                    $needsRestart = $false
                } elseif ($stopCode -eq 'CLIENT_TIMEOUT') {
                    throw 'Codex 客户端未在 12 秒内关闭，已取消保存。请先手动关闭 Codex 客户端后重试。'
                } elseif ($stopCode -eq 'CLIENT_REPLACED') {
                    throw '检测到新启动的 Codex 客户端，已取消保存。请关闭客户端后重试。'
                } elseif ($stopCode -eq 'CLIENT_UNVERIFIED') {
                    throw '无法核验 Codex 客户端进程身份，已取消保存。'
                } else {
                    throw
                }
            }
            if ($didStop -and (Test-ClientRunning)) { throw "Codex 未能退出，未写入任何文件" }
        }

        # 3) 退出后重新取三份快照
        $cfgSnap  = Get-FileSnapshot $cfg
        $catSnap  = if ($useLegacyCatalog) { Get-FileSnapshot $catalog } else { $null }
        $provSnap = Get-FileSnapshot $script:providersFile
        $cfgLatest  = [string]$cfgSnap.Text
        $catLatest  = if ($useLegacyCatalog) { [string]$catSnap.Text } else { $null }
        $provExists = [bool]$provSnap.Existed
        $provLatest = if ($provExists) { [string]$provSnap.Text } else { $null }
        if ($script:testHooks -and $script:testHooks.AfterSnapshot) { & $script:testHooks.AfterSnapshot "save" }

        if (-not $cfgSnap.Existed) { throw "找不到 config.toml" }
        $prepared = Get-ProviderSaveConfig $rows $oldRows $cfgBase $cfgLatest $configChanged
        $modeNow = $prepared.Mode
        $formalNow = $prepared.Formal
        $existingStoreNow = $prepared.Store
        $rowsFinal = $prepared.Rows
        $sync = $prepared.Sync
        $managed = $prepared.Managed
        $cfgFinal = [string]$prepared.Text
        $configChanged = -not (Test-StrEq $cfgFinal $cfgLatest)
        if ($configChanged -and -not $didStop -and (Test-ClientRunning)) {
            throw "保存期间配置或 Codex 运行状态已变化，请重试"
        }
        $useLegacyCatalogNow = ((-not $formalNow) -and ($modeNow -eq "legacy") -and (Test-Path -LiteralPath $catalog))
        if ($useLegacyCatalogNow -ne $useLegacyCatalog) {
            throw "配置模式在保存期间发生变化，请重新打开设置窗口再保存"
        }

        if ($useLegacyCatalog) {
            if ($catalogChanged -and -not (Test-StrEq $catLatest $catBase)) {
                throw "models.json 在设置窗口打开后被修改，请重新打开设置窗口再保存"
            }
            if ($catalogChanged) {
                $docFinal = Apply-CatalogDocument (ConvertFrom-JsonSafe $catLatest) $rowsFinal $oldRows
                Test-CatalogHasManaged $docFinal $rowsFinal
                $catFinal = ConvertTo-JsonPrettyText $docFinal
            } else {
                $catFinal = $catLatest
            }
        }

        if ($providersChanged) {
            if (-not $baseline.ProvidersExisted -and $provExists) {
                throw ".tray-providers.json 已被其他程序创建，请重新打开设置窗口"
            }
            if ($baseline.ProvidersExisted -and -not (Test-StrEq ([string]$provLatest) $provBase)) {
                throw ".tray-providers.json 在设置窗口打开后被修改，请重新打开设置窗口再保存"
            }
        }
        $provFinal = $provDesired

        $result.ConfigChanged = $configChanged
        $result.CatalogChanged = $catalogChanged
        $result.ProvidersChanged = $providersChanged
        $result.CredentialsChanged = [bool]$sync.Changed

        # 4) 生成网关投影、路由快照与活动指针；顺序：受保护存储 → 目录投影 → 目录/清单 → 路由/指针 → 主配置
        $gwDir = Get-LiteGatewayDir
        $needGateway = $formalNow -and ($sync.Changed -or $configChanged -or $catalogChanged -or $providersChanged -or (-not (Test-Path -LiteralPath (Get-LiteGatewayCatalogPath))) -or (-not (Test-Path -LiteralPath (Get-LiteGatewaySecurePath))))
        $securePath = Get-LiteGatewaySecurePath
        $projectionPath = Get-LiteGatewayCatalogPath
        $pointerPath = Get-LiteGatewayActivePath
        $managedPath = Get-LiteGatewayManagedPath
        $secureSnap = Get-FileSnapshot $securePath
        $projSnap = Get-FileSnapshot $projectionPath
        $pointerSnap = Get-FileSnapshot $pointerPath
        $managedSnap = Get-FileSnapshot $managedPath
        $secureFinal = ""
        $projFinal = ""
        $pointerFinal = ""
        $managedFinal = ""
        $routeFinal = ""
        $routePath = ""
        $gatewayGeneration = Get-LiteGatewayCurrentGeneration
        $projectionChanged = $false
        $affectedSlugs = @()
        $hasCredMutation = $false
        $frozeRoutes = $false
        $frozeControlToken = ""
        $stoppedForCoord = $false
        $stagingId = ""
        $op = New-OperationId
        if ($needGateway) {
            $secureFinal = ConvertTo-LiteGatewaySecureStoreText $sync.Store
            $gatewayGeneration = (Get-LiteGatewayCurrentGeneration) + 1
            if ($gatewayGeneration -lt 1) { $gatewayGeneration = 1 }
            while (Test-Path -LiteralPath (Get-LiteGatewayRoutePath $gatewayGeneration)) { $gatewayGeneration++ }
            $routePath = Get-LiteGatewayRoutePath $gatewayGeneration
            $instanceId = "lite-" + [Guid]::NewGuid().ToString("N").Substring(0, 10)
            $routeDoc = Build-LiteGatewayRouteDoc $rowsFinal $sync.Store $gatewayGeneration $instanceId
            $routeFinal = ConvertTo-JsonPrettyText $routeDoc
            $projFinal = Get-LiteGatewayThirdPartyCatalogText $rowsFinal $routeDoc.routes
            $projectionChanged = (-not $projSnap.Existed) -or (-not (Test-StrEq ([string]$projSnap.Text) $projFinal))
            $pointerFinal = Get-LiteGatewayActivePointerText $gatewayGeneration
            $affectedSlugs = @(Get-LiteGatewayAffectedSlugsForCredentialChange $oldRows $rowsFinal $existingStoreNow $sync.Store)
            $hasCredMutation = ($affectedSlugs.Count -gt 0) -or (Test-LiteGatewayCredentialMutation $existingStoreNow $sync.Store $oldRows $rowsFinal)
        }
        $gatewayChanged = $needGateway -and ($sync.Changed -or $projectionChanged -or $configChanged -or $catalogChanged -or $providersChanged)
        if ($gatewayChanged) {
            $managed.ProjectionManaged = $true
            $managed.ProjectionHash = Get-TextSha256 $projFinal
        }
        $managedFinal = ConvertTo-LiteGatewayManagedStateText $managed
        $managedChanged = $formalNow -and ((-not $managedSnap.Existed) -or (-not (Test-StrEq ([string]$managedSnap.Text) $managedFinal)))
        $result.GatewayChanged = [bool]$gatewayChanged
        $result.GatewayGeneration = [int]$gatewayGeneration

        if ($gatewayChanged) {
            $ownPre = Test-LiteGatewayOwnership
            Assert-ProviderSaveGatewayIdentity $ownPre $hasCredMutation ($didStop -and $modeNow -eq (Get-LiteGatewayModeApiId))
            if ($ownPre.State -eq "OldVersion") {
                $ctrlTokenForPre = if ($existingStoreNow -and $existingStoreNow.Valid -and $existingStoreNow.ControlToken) { [string]$existingStoreNow.ControlToken } else { [string]$sync.Store.ControlToken }
                $stopOld = Stop-LiteGatewayService $ctrlTokenForPre
                if (-not [bool]$stopOld.Ok) {
                    throw ("已检测到旧版网关且安全协调停止失败，未提交配置或凭据变更：" + [string]$stopOld.Error)
                }
                $stoppedForCoord = $true
            } elseif ($ownPre.State -eq "Preflight") {
                $ctrlTokenForPre = if ($existingStoreNow -and $existingStoreNow.Valid -and $existingStoreNow.ControlToken) { [string]$existingStoreNow.ControlToken } else { [string]$sync.Store.ControlToken }
                $stopPre = Stop-VerifiedPreflightProcess $ownPre $ctrlTokenForPre
                if (-not [bool]$stopPre.Ok) {
                    throw ("检测到未激活的预检网关且安全协调停止失败，未提交配置或凭据变更：" + [string]$stopPre.Error)
                }
                $stoppedForCoord = $true
            } elseif ($ownPre.State -eq "Owned" -or $ownPre.State -eq "GenerationMismatch") {
                $ctrlTokenForPre = if ($existingStoreNow -and $existingStoreNow.Valid -and $existingStoreNow.ControlToken) { [string]$existingStoreNow.ControlToken } else { [string]$sync.Store.ControlToken }
                $stPre = Invoke-LiteGatewayControl "status" "GET" $null $ctrlTokenForPre
                if (-not [bool]$stPre.Ok -or -not $stPre.Json) {
                    throw ("本机网关状态核验失败，未提交变更：" + [string]$stPre.Error)
                }
                $liveInstId = [string](Get-ObjProp $stPre.Json "instanceId")
                if ($ownPre.Runtime -and $ownPre.Runtime.InstanceId -and $liveInstId -and (-not (Test-StrEq $liveInstId ([string]$ownPre.Runtime.InstanceId)))) {
                    throw "本机网关实例标识核验不一致，未提交变更"
                }
                $liveGen = if ($null -ne (Get-ObjProp $stPre.Json "generation")) { [int](Get-ObjProp $stPre.Json "generation") } else { [int]$ownPre.ActualGeneration }
                if ($ownPre.State -eq "GenerationMismatch") {
                    if ($liveGen -gt 0) {
                        foreach ($ls in @(Get-LiteGatewayAffectedSlugsFromLiveGeneration $liveGen $rowsFinal $sync.Store)) {
                            if ($ls -and ($affectedSlugs -notcontains $ls)) { $affectedSlugs += $ls }
                        }
                    }
                    $expPre = [int]$ownPre.ExpectedGeneration
                    if ($expPre -gt 0 -and (Test-Path -LiteralPath (Get-LiteGatewayRoutePath $expPre))) {
                        $coordPre = Invoke-LiteGatewayControl "preflight" "POST" @{ generation = $expPre } $ctrlTokenForPre
                        if (-not [bool]$coordPre.Ok) {
                            throw ("网关代次不一致且预检协调失败，未提交变更：" + [string]$coordPre.Error)
                        }
                        $coordAct = Invoke-LiteGatewayControl "activate" "POST" @{ generation = $expPre } $ctrlTokenForPre
                        if (-not [bool]$coordAct.Ok) {
                            throw ("网关代次不一致且激活协调失败，未提交变更：" + [string]$coordAct.Error)
                        }
                        $stCoord = Invoke-LiteGatewayControl "status" "GET" $null $ctrlTokenForPre
                        if (-not [bool]$stCoord.Ok -or -not $stCoord.Json -or [int](Get-ObjProp $stCoord.Json "generation") -ne $expPre) {
                            throw "网关代次协调后状态核验未通过，未提交变更"
                        }
                        $liveGen = $expPre
                    } elseif ($liveGen -gt 0 -and -not (Test-Path -LiteralPath (Get-LiteGatewayRoutePath $liveGen)) -and $hasCredMutation) {
                        throw "网关代次不一致且无法核对在用路由快照，未提交凭据变更"
                    }
                } elseif ([int]$ownPre.ActualGeneration -gt 0 -and $liveGen -ne [int]$ownPre.ActualGeneration) {
                    throw "本机网关活动代次核验不一致，未提交变更"
                }
                $stagingId = $op
                $null = New-LiteGatewayStaging $stagingId $gatewayGeneration $secureFinal $routeFinal
                $pre = Invoke-LiteGatewayControl "preflight" "POST" @{ generation = [int]$gatewayGeneration; stagingId = $stagingId } $ctrlTokenForPre
                if (-not [bool]$pre.Ok) {
                    throw ("本机网关预校验失败：" + [string]$pre.Error)
                }
                if ($affectedSlugs.Count -gt 0) {
                    $fzPre = Invoke-LiteGatewayControl "freeze" "POST" @{ slugs = $affectedSlugs; frozen = $true } $ctrlTokenForPre
                    if (-not [bool]$fzPre.Ok) {
                        throw ("暂停受影响路由失败，未提交凭据变更：" + [string]$fzPre.Error)
                    }
                    if ($fzPre.Json -and ($null -ne (Get-ObjProp $fzPre.Json "frozenCount")) -and ([int](Get-ObjProp $fzPre.Json "frozenCount") -lt 1)) {
                        throw "暂停受影响路由未确认生效，未提交凭据变更"
                    }
                    $frozeRoutes = $true
                    $frozeControlToken = $ctrlTokenForPre
                }
            }
        }

        $changes = New-Object System.Collections.ArrayList
        try {
            if ($gatewayChanged -or $managedChanged) {
                New-Item -ItemType Directory -Path $gwDir -Force | Out-Null
            }
            $idx = 0
            if ($gatewayChanged -and ((-not $secureSnap.Existed) -or -not (Test-StrEq ([string]$secureSnap.Text) $secureFinal) -or $sync.Changed)) {
                [void]$changes.Add((New-FileChange "secure" $securePath $secureFinal $secureSnap $op $idx)); $idx++
            }
            if ($gatewayChanged) {
                [void]$changes.Add((New-FileChange "projection" $projectionPath $projFinal $projSnap $op $idx)); $idx++
            }
            if ($useLegacyCatalog -and $catalogChanged) {
                [void]$changes.Add((New-FileChange "catalog" $catalog $catFinal $catSnap $op $idx)); $idx++
            }
            if ($providersChanged) {
                [void]$changes.Add((New-FileChange "providers" $script:providersFile $provFinal $provSnap $op $idx)); $idx++
            }
            if ($gatewayChanged) {
                $routeSnap = Get-FileSnapshot $routePath
                [void]$changes.Add((New-FileChange "routes" $routePath $routeFinal $routeSnap $op $idx)); $idx++
                [void]$changes.Add((New-FileChange "pointer" $pointerPath $pointerFinal $pointerSnap $op $idx)); $idx++
            }
            if ($managedChanged) {
                [void]$changes.Add((New-FileChange "managed" $managedPath $managedFinal $managedSnap $op $idx)); $idx++
            }
            if ($configChanged) {
                [void]$changes.Add((New-FileChange "config" $cfg $cfgFinal $cfgSnap $op $idx)); $idx++
            }
        } catch {
            Remove-PreparedChanges $changes
            throw
        }

        if ($changes.Count -gt 0) {
            $cfgPath = $cfg
            $catPath = $catalog
            $provPath = [string]$script:providersFile
            $secureOut = $securePath
            $projOut = $projectionPath
            $pointerOut = $pointerPath
            $managedOut = $managedPath
            $verify = {
                if ($catalogChanged) {
                    $docBack = ConvertFrom-JsonSafe ([IO.File]::ReadAllText($catPath))
                    Test-CatalogHasManaged $docBack $rowsFinal
                }
                if ($configChanged) {
                    Test-ProviderSectionsApplied ([IO.File]::ReadAllText($cfgPath)) $rowsFinal $oldRows (-not $formalNow)
                }
                if ($providersChanged) {
                    $docProv = ConvertFrom-JsonSafe ([IO.File]::ReadAllText($provPath))
                    $backRows = @(ConvertFrom-ProviderDocument $docProv)
                    $want = @($rowsFinal | ForEach-Object { [string]$_.Label })
                    $got  = @($backRows | ForEach-Object { [string]$_.Label })
                    if ($backRows.Count -ne $want.Count -or (($want -join "|") -cne ($got -join "|"))) {
                        throw "写盘后提供商清单与预期不一致"
                    }
                }
                if ($gatewayChanged) {
                    if (-not (Test-Path -LiteralPath $secureOut)) { throw "写盘后缺少受保护凭据存储" }
                    if (-not (Test-Path -LiteralPath $projOut)) { throw "写盘后缺少第三方模型投影" }
                }
            }.GetNewClosure()
            Invoke-ChangeBatch $changes.ToArray() $op $verify
        }
        $frozeRoutes = $false
        if ($gatewayChanged) {
            try { Set-LiteGatewayUserOnlyAclSafe $securePath } catch { }
            foreach ($ch in @($changes)) {
                if ($ch.Kind -eq "secure" -and $ch.Backup) { try { Set-LiteGatewayUserOnlyAclSafe ([string]$ch.Backup) } catch { } }
            }
        }

        if ($formalNow) { try { Update-LiteGatewayRollbackManifest } catch { } }
        if ($gatewayChanged) {
            try {
                if ($stoppedForCoord -and $modeNow -eq (Get-LiteGatewayModeApiId)) {
                    $gwResult = Sync-LiteGatewayRuntimeState
                } else {
                    $gwResult = Invoke-LiteGatewayPostCommit $gatewayGeneration
                }
                if (-not [bool]$gwResult.Ok) {
                    $result.GatewayError = [string]$gwResult.Error
                    try {
                        $managed.PendingGatewayGeneration = [int]$gatewayGeneration
                        $managed.PendingGatewayError = [string]$gwResult.Error
                        Write-TextAtomicFile $managedPath (ConvertTo-LiteGatewayManagedStateText $managed) "managed"
                    } catch { }
                } elseif ($managed.PendingGatewayGeneration -gt 0) {
                    try {
                        $managed.PendingGatewayGeneration = 0
                        $managed.PendingGatewayError = ""
                        Write-TextAtomicFile $managedPath (ConvertTo-LiteGatewayManagedStateText $managed) "managed"
                    } catch { }
                }
            } catch {
                $result.GatewayError = "网关未生效：" + [string]$_.Exception.Message
            }
        }

        if ($didStop) {
            $result.RestartError = Restore-CodexAfterProviderSave $result
        }
        return $result
    } catch {
        $orig = $_
        if ($frozeRoutes -and $affectedSlugs.Count -gt 0) {
            $pendingLeft = ($script:pendingFile -and (Test-Path -LiteralPath $script:pendingFile))
            if (-not $script:writeBlocked -and -not $pendingLeft) {
                try { $null = Invoke-LiteGatewayControl "freeze" "POST" @{ slugs = $affectedSlugs; frozen = $false } $frozeControlToken } catch { }
            }
        }
        if ($didStop -and -not (Test-ClientRunning)) {
            $restartError = Restore-CodexAfterProviderSave $result
            if ($restartError) { throw ("保存失败：" + $orig.Exception.Message + "；Codex 未恢复：" + $restartError) }
        }
        throw $orig
    } finally {
        if ($stagingId) { Remove-LiteGatewayStaging $stagingId }
        Exit-WriteLock
        Write-TrayLog ("[manage] 保存：config=" + $result.ConfigChanged + " catalog=" + $result.CatalogChanged +
            " providers=" + $result.ProvidersChanged + " credentials=" + $result.CredentialsChanged +
            " gateway=" + $result.GatewayChanged + " 关闭=" + $result.CloseSeconds + "s 启动=" +
            $(if ($result.Started) { $(if ($result.StartConfirmed) { "OK" } else { "未检出" }) } else { "无需" }))
    }
}

# ---------------- 设置窗口 ----------------

# 保存结果 → 用户提示。只有 StartConfirmed 才算真的重启成功；
# 启动返回假或抛异常都按“已保存、未检测到启动”提示，避免误报“已重启”。
function Get-SaveResultMessage($res) {
    if (-not $res) { return @{ Code = "saved"; Text = "设置已保存" } }
    $changed = $res.ConfigChanged -or $res.CatalogChanged -or $res.ProvidersChanged -or $res.CredentialsChanged -or $res.GatewayChanged
    if (-not $changed) {
        if ([string]$res.GatewayError) {
            return @{ Code = "gateway-error"; Text = "已保存，网关未生效：" + [string]$res.GatewayError }
        }
        return @{ Code = "no-change"; Text = "没有改动" }
    }
    if ($res.Stopped -and [string]$res.RestartError) {
        $message = "设置已保存，Codex 未恢复：" + [string]$res.RestartError
        if ([string]$res.GatewayError) { $message += "；网关未生效：" + [string]$res.GatewayError }
        return @{ Code = "start-unconfirmed"; Text = $message }
    }
    if ([string]$res.GatewayError) {
        return @{ Code = "gateway-error"; Text = "已保存，网关未生效：" + [string]$res.GatewayError }
    }
    if ($res.Stopped) {
        if ($res.StartConfirmed) {
            return @{ Code = "restarted"; Text = "设置已保存，Codex 已重启" }
        }
        return @{ Code = "start-unconfirmed"; Text = "设置已保存，未检测到 Codex 启动，请手动打开" }
    }
    if ($res.CatalogChanged) {
        return @{ Code = "catalog-only"; Text = "设置已保存；模型目录改动在 Codex 下次启动后生效" }
    }
    if ($res.GatewayChanged) {
        return @{ Code = "gateway-reloaded"; Text = "设置已保存，网关配置已更新" }
    }
    return @{ Code = "saved"; Text = "设置已保存" }
}

function Set-SettingsStatus([string]$text) {
    if ($script:st -and $script:st.LblStatus) { $script:st.LblStatus.Text = $text }
}

# 保存按钮的统一入口：忙检查在进入保存之前，只有拿到标记的调用才执行保存并负责释放。
# DoEvents() 送来的第二次点击会在这里被拒绝，既不重复提交，也不会清掉外层的忙标记。
function Invoke-SaveButtonAction([scriptblock]$SaveBody, [scriptblock]$OnBusy) {
    $acquired = Enter-UiBusy
    if (-not $acquired) {
        if ($OnBusy) { & $OnBusy }
        return $false
    }
    try {
        & $SaveBody $script:st
        return $true
    } finally {
        Exit-UiBusy $acquired
    }
}

function Save-SettingsDetail {
    $st = $script:st
    $i = $st.CurIndex
    if ($i -lt 0 -or $i -ge $st.Rows.Count) { return }
    $r = $st.Rows[$i]
    $r.Label = $st.TxtLabel.Text.Trim()
    if ($r.IsNew) { $r.Provider = $st.TxtId.Text.Trim() }
    if (-not $r.Builtin) {
        $r.BaseUrl = $st.TxtUrl.Text.Trim()
        if ($st.CmbWire.SelectedItem) { $r.WireApi = [string]$st.CmbWire.SelectedItem }
        $r.Token = $st.TxtToken.Text
    }
    if ($st.CmbPreset.SelectedItem) { $r.Preset = [string]$st.CmbPreset.SelectedItem }
}

function Refresh-SettingsPresetCombo {
    $st = $script:st
    $i = $st.CurIndex
    if ($i -lt 0 -or $i -ge $st.Rows.Count) { return }
    $r = $st.Rows[$i]
    $cur = [string]$r.Preset
    $st.CmbPreset.Items.Clear()
    foreach ($m in $r.Models) { [void]$st.CmbPreset.Items.Add([string]$m.Slug) }
    $ix = $st.CmbPreset.Items.IndexOf($cur)
    if ($ix -ge 0) { $st.CmbPreset.SelectedIndex = $ix } else { $st.CmbPreset.SelectedIndex = -1 }
}

function Refresh-SettingsModelList {
    $st = $script:st
    $i = $st.CurIndex
    $st.LvModels.BeginUpdate()
    try {
        $st.LvModels.Items.Clear()
        $st.BtnEditModel.Enabled = $false
        $st.BtnDelModel.Enabled = $false
        if ($i -lt 0 -or $i -ge $st.Rows.Count) {
            $st.BtnAddModel.Enabled = $false
            return
        }
        $r = $st.Rows[$i]
        foreach ($m in $r.Models) {
            $it = New-Object System.Windows.Forms.ListViewItem([string]$m.Slug)
            [void]$it.SubItems.Add([string]$m.Display)
            $levelsText = if (@($m.Levels).Count -gt 0) { @($m.Levels) -join " / " } else { "—" }
            [void]$it.SubItems.Add($levelsText)
            $defaultText = if ([string]$m.Default) { [string]$m.Default } else { "—" }
            [void]$it.SubItems.Add($defaultText)
            [void]$st.LvModels.Items.Add($it)
        }
        $st.BtnAddModel.Enabled = $true
        $st.LblModelHint.Text = "改完点「保存」保存更改"
    } finally {
        $st.LvModels.EndUpdate()
    }
}

function Load-SettingsDetail {
    $st = $script:st
    $st.Syncing = $true
    try {
        $i = $st.CurIndex
        $has = ($i -ge 0 -and $i -lt $st.Rows.Count)
        $st.BtnDelProvider.Enabled = $has
        $st.BtnUp.Enabled = ($has -and $i -gt 0)
        $st.BtnDown.Enabled = ($has -and $i -lt $st.Rows.Count - 1)
        $st.TxtLabel.Enabled = $has
        $st.TxtId.Enabled = $has
        $st.TxtUrl.Enabled = $has
        $st.TxtToken.Enabled = $has
        $st.CmbWire.Enabled = $has
        $st.CmbPreset.Enabled = $has
        $st.ChkShow.Enabled = $has
        if (-not $has) {
            $st.TxtLabel.Text = ""
            $st.TxtId.ReadOnly = $false
            $st.TxtId.Text = ""
            $st.TxtUrl.ReadOnly = $false
            $st.TxtUrl.Text = ""
            $st.TxtToken.ReadOnly = $false
            $st.TxtToken.Text = ""
            $st.CmbWire.SelectedIndex = -1
            $st.CmbPreset.Items.Clear()
            Refresh-SettingsModelList
            return
        }
        $r = $st.Rows[$i]
        $st.TxtLabel.Text = [string]$r.Label
        $st.TxtId.Text = [string]$r.Provider
        $st.TxtUrl.Text = [string]$r.BaseUrl
        $st.TxtToken.Text = [string]$r.Token
        $st.CmbWire.SelectedItem = [string]$r.WireApi
        if ($st.CmbWire.SelectedIndex -lt 0) { $st.CmbWire.SelectedIndex = 0 }

        $st.TxtId.ReadOnly = -not [bool]$r.IsNew
        $st.TxtUrl.ReadOnly = $false
        $st.TxtToken.ReadOnly = $false

        Refresh-SettingsPresetCombo
        Refresh-SettingsModelList
    } finally {
        $st.Syncing = $false
    }
}

function Refresh-SettingsProviderList([int]$select) {
    $st = $script:st
    $st.Syncing = $true
    try {
        $st.Lst.BeginUpdate()
        $st.Lst.Items.Clear()
        foreach ($r in $st.Rows) {
            $txt = [string]$r.Label
            [void]$st.Lst.Items.Add($txt)
        }
        if ($select -ge 0 -and $select -lt $st.Lst.Items.Count) {
            $st.Lst.SelectedIndex = $select
        } elseif ($st.Lst.Items.Count -gt 0) {
            $select = 0
            $st.Lst.SelectedIndex = 0
        } else {
            $select = -1
        }
        $st.CurIndex = $select
    } finally {
        $st.Lst.EndUpdate()
        $st.Syncing = $false
    }
    Load-SettingsDetail
}

function New-SettingsLabel([string]$text, [int]$x, [int]$y, [int]$w) {
    $l = New-Object System.Windows.Forms.Label
    $l.Text = $text
    $l.Location = New-Object System.Drawing.Point($x, $y)
    $l.Size = New-Object System.Drawing.Size($w, 20)
    $l.TextAlign = [System.Drawing.ContentAlignment]::MiddleLeft
    return $l
}

function New-SettingsTextBox([int]$x, [int]$y, [int]$w) {
    $t = New-Object System.Windows.Forms.TextBox
    $t.Location = New-Object System.Drawing.Point($x, $y)
    $t.Size = New-Object System.Drawing.Size($w, 26)
    return $t
}

function New-SettingsButton([string]$text, [int]$x, [int]$y, [int]$w) {
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $text
    $b.Location = New-Object System.Drawing.Point($x, $y)
    $b.Size = New-Object System.Drawing.Size($w, 30)
    return $b
}

function Show-ModelEditorDialog($model, [string]$title) {
    $ui = @{ Result = $null }

    $form = New-Object System.Windows.Forms.Form
    $form.Text = $title
    $form.ClientSize = New-Object System.Drawing.Size(440, 372)
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.StartPosition = [System.Windows.Forms.FormStartPosition]::CenterParent
    $form.Font = New-Object System.Drawing.Font("Microsoft YaHei UI", 9)
    $ui.Form = $form

    [void]$form.Controls.Add((New-SettingsLabel "模型ID" 16 24 120))
    $ui.TxtSlug = New-SettingsTextBox 140 20 280
    [void]$form.Controls.Add($ui.TxtSlug)

    [void]$form.Controls.Add((New-SettingsLabel "显示名称" 16 60 120))
    $ui.TxtDisplay = New-SettingsTextBox 140 56 280
    [void]$form.Controls.Add($ui.TxtDisplay)

    [void]$form.Controls.Add((New-SettingsLabel "推理强度" 16 96 120))
    $ui.Chk = New-Object System.Windows.Forms.CheckedListBox
    $ui.Chk.Location = New-Object System.Drawing.Point(140, 92)
    $ui.Chk.Size = New-Object System.Drawing.Size(180, 122)
    $ui.Chk.CheckOnClick = $true
    foreach ($lv in @("low", "medium", "high", "xhigh", "max", "ultra")) {
        [void]$ui.Chk.Items.Add($lv)
    }
    [void]$form.Controls.Add($ui.Chk)

    [void]$form.Controls.Add((New-SettingsLabel "默认推理强度" 16 228 120))
    $ui.Cmb = New-Object System.Windows.Forms.ComboBox
    $ui.Cmb.Location = New-Object System.Drawing.Point(140, 224)
    $ui.Cmb.Size = New-Object System.Drawing.Size(180, 26)
    $ui.Cmb.DropDownStyle = [System.Windows.Forms.ComboBoxStyle]::DropDownList
    foreach ($lv in @("low", "medium", "high", "xhigh", "max", "ultra")) {
        [void]$ui.Cmb.Items.Add($lv)
    }
    [void]$form.Controls.Add($ui.Cmb)

    $hint = New-SettingsLabel "推理强度要和厂商文档一致：写错轻则静默降级，重则请求直接失败。" 16 262 400
    $hint.Height = 34
    [void]$form.Controls.Add($hint)

    $btnOk = New-SettingsButton "确定" 244 322 84
    $btnCancel = New-SettingsButton "取消" 338 322 84
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    [void]$form.Controls.Add($btnOk)
    [void]$form.Controls.Add($btnCancel)
    $form.CancelButton = $btnCancel

    if ($model) {
        $ui.TxtSlug.Text = [string]$model.Slug
        $ui.TxtDisplay.Text = [string]$model.Display
        $chosen = @($model.Levels)
        for ($i = 0; $i -lt $ui.Chk.Items.Count; $i++) {
            if ($chosen -contains [string]$ui.Chk.Items[$i]) { $ui.Chk.SetItemChecked($i, $true) }
        }
        $di = $ui.Cmb.Items.IndexOf([string]$model.Default)
        $ui.Cmb.SelectedIndex = if ($di -ge 0) { $di } else { 0 }
    } else {
        $ui.Chk.SetItemChecked(0, $true)
        $ui.Chk.SetItemChecked(2, $true)
        $ui.Cmb.SelectedIndex = 2
    }

    $btnOk.Add_Click({
        try {
            $slug = $ui.TxtSlug.Text.Trim()
            $disp = $ui.TxtDisplay.Text.Trim()
            $levels = @()
            for ($i = 0; $i -lt $ui.Chk.Items.Count; $i++) {
                if ($ui.Chk.GetItemChecked($i)) { $levels += [string]$ui.Chk.Items[$i] }
            }
            $def = [string]$ui.Cmb.SelectedItem
            if (-not $slug) { throw "模型ID不能为空" }
            if ($slug -notmatch '^[A-Za-z0-9][A-Za-z0-9._:/-]*$') { throw "模型ID含不支持的字符（只允许字母、数字、点、下划线、冒号、斜杠、短横线）" }
            if (-not $disp) { throw "显示名称不能为空" }
            if ($levels.Count -eq 0) { throw "至少要选一个推理强度" }
            if ($levels -notcontains $def) { throw "默认推理强度必须在已选推理强度中" }
            $ui.Result = @{ Slug = $slug; Display = $disp; Levels = $levels; Default = $def }
            $ui.Form.DialogResult = [System.Windows.Forms.DialogResult]::OK
            $ui.Form.Close()
        } catch {
            [void][System.Windows.Forms.MessageBox]::Show($_.Exception.Message, "检查一下",
                [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning)
        }
    }.GetNewClosure())

    [void]$form.ShowDialog()
    $res = $ui.Result
    $form.Dispose()
    return $res
}

# 设置会话初始化：WinForms 窗口与原生界面共用。只读配置和目录，不创建控件。
function New-SettingsState {
    $st = @{
        Saved = $false
        Result = $null
        CurIndex = -1
        Syncing = $false
        Rows = (New-Object System.Collections.ArrayList)
        OldRows = @()
        Official = (New-Object System.Collections.ArrayList)
        OfficialSlugs = @{}
        AllCatalogSlugs = @{}
        OldManagedSlugs = @{}
        LegacyCatalogManaged = $false
        Baseline = $null
    }

    foreach ($r in @(Get-ManagedProviders)) {
        if ($r.Builtin -or ([string]$r.Provider -eq "openai")) { continue }
        $models = New-Object System.Collections.ArrayList
        foreach ($m in @($r.Models)) {
            [void]$models.Add(@{
                Slug = [string]$m.Slug
                Display = [string]$m.Display
                Levels = @([string[]]@($m.Levels))
                Default = [string]$m.Default
            })
        }
        [void]$st.Rows.Add(@{
            Label = [string]$r.Label
            Provider = [string]$r.Provider
            Preset = [string]$r.Preset
            Builtin = $false
            BaseUrl = ""
            WireApi = "responses"
            Token = ""
            Models = $models
            IsNew = $false
        })
    }
    # 旧状态快照：保存时用它判断哪些段/条目要删除（只含第三方 API 行）
    $st.OldRows = @(ConvertTo-OldRowsSnapshot $st.Rows)

    foreach ($r in $st.OldRows) {
        if ($r.Builtin) { continue }
        foreach ($m in @($r.Models)) { $st.OldManagedSlugs[[string]$m.Slug] = $true }
    }

    $cfgText = ""
    try { $cfgText = [IO.File]::ReadAllText($cfg) } catch { }
    $provText = $null
    try {
        if (Test-Path -LiteralPath $script:providersFile) {
            $provText = [IO.File]::ReadAllText($script:providersFile)
        }
    } catch { }
    $secureStoreForRows = Read-LiteGatewaySecureStore
    $cfgMode = Get-LiteGatewayCurrentModeFromText $cfgText
    $formalRows = Test-LiteGatewayFormalMode $cfgMode $secureStoreForRows
    $legacyCatalogManaged = ((-not $formalRows) -and ($cfgMode -eq "legacy") -and (Test-Path -LiteralPath $catalog))
    $st.LegacyCatalogManaged = [bool]$legacyCatalogManaged
    $catText = $null
    if ($legacyCatalogManaged) {
        try { $catText = [IO.File]::ReadAllText($catalog) } catch { }
    }
    # 保存时用这三份基线判断「用户改了什么」和「窗口打开后外部改了什么」
    $st.Baseline = @{
        CfgText          = $cfgText
        CatalogText      = $catText
        ProvidersText    = $provText
        ProvidersExisted = (Test-Path -LiteralPath $script:providersFile)
    }
    foreach ($r in $st.Rows) {
        if ($r.Builtin) { continue }
        $vals = Get-ProviderSectionValues $cfgText $r.Provider
        if ($vals) {
            if ($vals.base_url) { $r.BaseUrl = [string]$vals.base_url }
            if ($vals.wire_api) { $r.WireApi = [string]$vals.wire_api }
            if ($null -ne $vals.token) { $r.Token = [string]$vals.token }
        }
        if ([string]::IsNullOrEmpty([string]$r.Token) -and [string]$r.BaseUrl) {
            $storedToken = Get-LiteGatewayCredentialForRow $secureStoreForRows ([string]$r.Provider) ([string]$r.BaseUrl)
            if ($storedToken) { $r.Token = $storedToken }
        }
    }

    if ($legacyCatalogManaged) {
        try {
            if ($null -ne $catText) {
                $doc = ConvertFrom-JsonSafe $catText
                foreach ($e in @($doc["models"])) {
                    if ($null -eq $e) { continue }
                    $slug = [string]$e["slug"]
                    $st.AllCatalogSlugs[$slug] = $true
                }
            }
        } catch {
            Write-TrayLog ("[warn] 打开设置窗口时读取目录失败：" + $_.Exception.Message)
        }
    }
    return $st
}

# 原生界面会话：保留完整行（含密钥）只在宿主内存里，投影给界面的行只带 hasKey。
function New-NativeSettingsSession([string]$currentProvider, [string]$pendingProvider = "", [string]$pendingReason = "", [string]$pendingStatus = "") {
    $st = New-SettingsState
    $sessionId = [Guid]::NewGuid().ToString("N").Substring(0, 12)
    $map = @{}
    $uiRows = New-Object System.Collections.ArrayList
    $i = 0
    foreach ($r in @($st.Rows)) {
        if ($r.Builtin -or ([string]$r.Provider -eq "openai")) { continue }
        $rowId = "r" + $i
        $i++
        $map[$rowId] = $r
        $models = New-Object System.Collections.ArrayList
        foreach ($m in @($r.Models)) {
            [void]$models.Add(@{
                slug    = [string]$m.Slug
                display = [string]$m.Display
                levels  = @([string[]]@($m.Levels))
                default = [string]$m.Default
            })
        }
        [void]$uiRows.Add(@{
            rowId    = $rowId
            label    = [string]$r.Label
            provider = [string]$r.Provider
            preset   = [string]$r.Preset
            builtin  = $false
            baseUrl  = [string]$r.BaseUrl
            wireApi  = [string]$r.WireApi
            hasKey   = (-not [string]::IsNullOrEmpty([string]$r.Token))
            models   = $models.ToArray()
        })
    }
    # 设置页只管理 API 提供商；official 传空数组保持协议结构兼容。
    $blockedText = ""
    if ($script:writeBlocked) {
        $blockedText = [string]$script:writeBlockedReason
    } elseif (($script:hotPendingStatus -eq "corrupt") -or ($pendingStatus -eq "corrupt")) {
        $blockedText = "待核对记录损坏，已暂停切换：" + [string]$script:hotPendingCorruptReason
    }
    return @{
        Id        = $sessionId
        St        = $st
        RowMap    = $map
        NextIndex = $i
        Payload   = @{
            type            = "openSettings"
            sessionId       = $sessionId
            currentProvider = $currentProvider
            pendingProvider = $pendingProvider
            pendingReason   = $pendingReason
            pendingStatus   = $pendingStatus
            blockedReason   = $blockedText
            rows            = $uiRows.ToArray()
            official        = @()
            levels          = @("low", "medium", "high", "xhigh", "max", "ultra")
        }
    }
}

# 把界面草稿还原成保存函数需要的行。密钥按 keep / replace / clear 三种意图处理，
# 行与密钥只靠 rowId 关联，重排、改名、删除后再新增都不会串用。
function ConvertFrom-NativeSettingsDraft($session, $draftRows) {
    $rows = New-Object System.Collections.ArrayList
    foreach ($d in @($draftRows)) {
        $rowId = [string]$d.rowId
        $token = ""
        $tokenCleared = $false
        $tokenReplaced = $false
        $mode = [string]$d.keyMode
        if ($mode -ceq "replace") {
            $token = [string]$d.key
            $tokenReplaced = $true
        } elseif ($mode -ceq "clear") {
            $token = ""
            $tokenCleared = $true
        } else {
            $orig = $session.RowMap[$rowId]
            if ($orig) { $token = [string]$orig.Token }
        }
        $models = New-Object System.Collections.ArrayList
        foreach ($m in @($d.models)) {
            [void]$models.Add(@{
                Slug    = [string]$m.slug
                Display = [string]$m.display
                Levels  = @([string[]]@($m.levels))
                Default = [string]$m.default
            })
        }
        [void]$rows.Add(@{
            Label    = [string]$d.label
            Provider = [string]$d.provider
            Preset   = [string]$d.preset
            Builtin  = [bool]$d.builtin
            BaseUrl  = [string]$d.baseUrl
            WireApi  = [string]$d.wireApi
            Token    = $token
            TokenCleared = $tokenCleared
            TokenReplaced = $tokenReplaced
            Models   = $models
            IsNew    = $false
        })
    }
    return $rows.ToArray()
}

function Invoke-NativeSettingsSave($session, $draftRows) {
    try {
        $rows = @(ConvertFrom-NativeSettingsDraft $session $draftRows)
        $errs = @(Get-ValidationErrors $rows $session.St)
        if ($errs.Count -gt 0) {
            return @{ ok = $false; message = ($errs -join "`n"); errors = $errs; close = $false }
        }
        $res = Save-ProviderSetup $rows $session.St.OldRows $session.St.Baseline
        $msg = Get-SaveResultMessage $res
        return @{ ok = $true; message = [string]$msg.Text; code = [string]$msg.Code; close = $true }
    } catch {
        return @{ ok = $false; message = $_.Exception.Message; errors = @($_.Exception.Message); close = $false }
    }
}

function Refresh-NativeSettingsSession($session, $savedRows) {
    $payload = $session.Payload
    $fresh = New-NativeSettingsSession ([string]$payload.currentProvider) ([string]$payload.pendingProvider) ([string]$payload.pendingReason) ([string]$payload.pendingStatus)
    $freshRows = @($fresh.Payload.rows)
    $drafts = @($savedRows)
    if ($freshRows.Count -ne $drafts.Count) { throw '保存后提供商列表已变化，请重新打开设置。' }
    $newMap = @{}
    foreach ($draft in $drafts) {
        $rowId = [string]$draft.rowId
        if (-not $rowId -or $newMap.ContainsKey($rowId)) { throw '保存后提供商标识无效，请重新打开设置。' }
        $matches = @($freshRows | Where-Object { Test-StrEq ([string]$_.provider) ([string]$draft.provider) })
        if ($matches.Count -ne 1) { throw '保存后提供商状态已变化，请重新打开设置。' }
        $generated = [string]$matches[0].rowId
        $newMap[$rowId] = $fresh.RowMap[$generated]
        $matches[0].rowId = $rowId
    }
    $fresh.RowMap = $newMap
    $fresh.Id = $session.Id
    $fresh.Payload.sessionId = $session.Id
    return $fresh
}

function Get-NativeSettingsKey($session, [string]$rowId) {
    $orig = $session.RowMap[$rowId]
    if (-not $orig) { return "" }
    return [string]$orig.Token
}



function ConvertTo-OldRowsSnapshot($rows) {
    $out = New-Object System.Collections.ArrayList
    foreach ($r in @($rows)) {
        $models = New-Object System.Collections.ArrayList
        foreach ($m in @($r.Models)) {
            [void]$models.Add(@{
                Slug = [string]$m.Slug
                Display = [string]$m.Display
                Levels = @([string[]]@($m.Levels))
                Default = [string]$m.Default
            })
        }
        [void]$out.Add(@{
            Label = [string]$r.Label
            Provider = [string]$r.Provider
            Preset = [string]$r.Preset
            Builtin = [bool]$r.Builtin
            Models = $models.ToArray()
        })
    }
    return $out.ToArray()
}


# ---------------- SwopWay for Codex 正式接入 ----------------

function Get-LiteGatewayProviderId { return "swopway" }
function Get-LiteGatewayLegacyProviderId { return "lite_gateway" }
function Get-LiteGatewayPort { return 4200 }
function Get-LiteGatewayBaseUrl { return "http://127.0.0.1:4200/v1" }
function Get-LiteGatewayControlBaseUrl { return "http://127.0.0.1:4200/control" }
function Get-LiteGatewayCodexRoot {
    if ($script:codexRoot) { return [string]$script:codexRoot }
    if ($global:codexRoot) { return [string]$global:codexRoot }
    return (Resolve-CodexRoot)
}
function Get-LiteGatewayDir { return (Join-Path (Get-LiteGatewayCodexRoot) "swopway") }
function Get-LiteGatewayLegacyDir { return (Join-Path (Get-LiteGatewayCodexRoot) "lite-gateway") }
function Get-LiteGatewaySecurePath { return (Join-Path (Get-LiteGatewayDir) "secure.json") }
function Get-LiteGatewayActivePath { return (Join-Path (Get-LiteGatewayDir) "active.json") }
function Get-LiteGatewayRuntimePath { return (Join-Path (Get-LiteGatewayDir) "runtime.json") }
function Get-LiteGatewayCatalogPath { return (Join-Path (Get-LiteGatewayCodexRoot) "swopway-models.json") }
function Get-LiteGatewayLegacyCatalogPath { return (Join-Path (Get-LiteGatewayCodexRoot) "lite-gateway-models.json") }
function Get-LiteGatewayManagedPath { return (Join-Path (Get-LiteGatewayCodexRoot) ".tray-swopway.json") }
function Get-LiteGatewayLegacyManagedPath { return (Join-Path (Get-LiteGatewayCodexRoot) ".tray-lite-gateway.json") }
function Get-LiteGatewayModeOfficialId { return "official" }
function Get-LiteGatewayModeApiId { return "api" }

function Get-LiteGatewayCurrentModeFromText([string]$text) {
    $prov = Get-TopLevelValue $text "model_provider"
    if ($prov -eq (Get-LiteGatewayProviderId) -or $prov -eq (Get-LiteGatewayLegacyProviderId)) { return (Get-LiteGatewayModeApiId) }
    if ($prov -eq "openai") { return (Get-LiteGatewayModeOfficialId) }
    return "legacy"
}

function Get-LiteGatewayModeLabel([string]$mode) {
    if ($mode -eq (Get-LiteGatewayModeApiId)) { return "API接入" }
    return "ChatGPT账号登录"
}

# URL 规范化：远端仅 HTTPS，回环 HTTP 仅明确本地地址；拒绝账号、查询、片段、点和网关自身。
function ConvertTo-GatewayBaseUrl([string]$url) {
    if ($null -eq $url) { throw "接口地址不能为空" }
    if ($url -ne $url.Trim()) { throw "接口地址不能带首尾空白" }
    if ([string]::IsNullOrWhiteSpace($url)) { throw "接口地址不能为空" }
    if ($url -match '[\s]') { throw "接口地址不能包含空白" }
    if ($url -match '[?#]') { throw "接口地址不能包含查询参数或片段" }
    # 在 Uri 规范化之前检查原始路径，避免 /a/../v1 被静默折叠成 /v1。
    $rawPath = ($url -replace '^[A-Za-z][A-Za-z0-9+.-]*://[^/]*', '')
    if ($rawPath -match '(^|/)\.\.?(/|$)') { throw "接口地址不能包含点路径段" }
    if ($url -match '\\') { throw "接口地址格式无效" }
    $u = $null
    if (-not [Uri]::TryCreate($url, [UriKind]::Absolute, [ref]$u)) { throw "接口地址格式无效" }
    if (-not $u.UserInfo) { } else { throw "接口地址不能包含账号密码" }
    $scheme = $u.Scheme.ToLowerInvariant()
    if ($scheme -ne "https" -and $scheme -ne "http") { throw "接口地址只支持 HTTPS（回环测试允许 HTTP）" }
    $hostName = $u.Host.ToLowerInvariant()
    $isLoopback = ($hostName -eq "127.0.0.1" -or $hostName -eq "localhost" -or $hostName -eq "::1" -or $hostName -eq "[::1]")
    if ($scheme -eq "http" -and -not $isLoopback) { throw "远端接口地址必须使用 HTTPS" }
    $path = $u.AbsolutePath
    if ($path -eq "/") { $path = "" }
    if ($path.Contains("/../") -or $path.EndsWith("/..") -or $path.Contains("/./") -or $path.EndsWith("/.")) { throw "接口地址不能包含点路径段" }
    $path = $path.TrimEnd("/")
    $port = $u.Port
    $isDefault = (($scheme -eq "https" -and $port -eq 443) -or ($scheme -eq "http" -and $port -eq 80))
    if ($isLoopback -and $port -eq (Get-LiteGatewayPort)) { throw "接口地址不能指向本机 SwopWay 自身" }
    $hostPart = if ($hostName.Contains(":")) { "[" + $hostName.Trim("[", "]") + "]" } else { $hostName }
    $authority = if ($isDefault -or $port -le 0) { $hostPart } else { $hostPart + ":" + $port }
    return ($scheme + "://" + $authority + $path)
}

function Test-GatewayBaseUrl([string]$url) {
    try {
        $norm = ConvertTo-GatewayBaseUrl $url
        return @{ Ok = $true; BaseUrl = $norm; Reason = "" }
    } catch {
        return @{ Ok = $false; BaseUrl = ""; Reason = [string]$_.Exception.Message }
    }
}

function Initialize-LiteGatewayCrypto {
    try { Add-Type -AssemblyName System.Security -ErrorAction Stop } catch { }
}

function Protect-LiteGatewaySecret([string]$plain) {
    if ($null -eq $plain) { $plain = "" }
    Initialize-LiteGatewayCrypto
    $bytes = [Text.Encoding]::UTF8.GetBytes($plain)
    $blob = [Security.Cryptography.ProtectedData]::Protect($bytes, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
    return [Convert]::ToBase64String($blob)
}

function Unprotect-LiteGatewaySecret([string]$protected) {
    if ([string]::IsNullOrWhiteSpace($protected)) { throw "受保护凭据为空" }
    Initialize-LiteGatewayCrypto
    $blob = [Convert]::FromBase64String($protected)
    $bytes = [Security.Cryptography.ProtectedData]::Unprotect($blob, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
    return [Text.Encoding]::UTF8.GetString($bytes)
}

function New-LiteGatewaySecretToken {
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $bytes = New-Object byte[] 32
        $rng.GetBytes($bytes)
        return ([BitConverter]::ToString($bytes)).Replace("-", "").ToLowerInvariant()
    } finally { $rng.Dispose() }
}

function Set-LiteGatewayUserOnlyAclSafe([string]$path) {
    try {
        if (-not (Test-Path -LiteralPath $path)) { return }
        $acl = Get-Acl -LiteralPath $path
        $acl.SetAccessRuleProtection($true, $false)
        $me = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $rule = New-Object System.Security.AccessControl.FileSystemAccessRule($me, "FullControl", "Allow")
        $acl.AddAccessRule($rule)
        Set-Acl -LiteralPath $path -AclObject $acl
    } catch { }
}

function New-LiteGatewaySecureStoreObject {
    return @{ Valid = $true; LocalToken = ""; ControlToken = ""; Credentials = @{} }
}

function Read-LiteGatewaySecureStore([string]$PathOverride = "") {
    $path = if ($PathOverride) { $PathOverride } else { Get-LiteGatewaySecurePath }
    $out = @{ Exists = $false; Valid = $false; Error = ""; LocalToken = ""; ControlToken = ""; Credentials = @{} }
    if (-not (Test-Path -LiteralPath $path)) { return $out }
    $out.Exists = $true
    try {
        $doc = ConvertFrom-JsonSafe ([IO.File]::ReadAllText($path))
        if (-not $doc -or [bool](Get-ObjProp $doc "protected") -ne $true) { throw "凭据存储未标记受保护" }
        $out.LocalToken = Unprotect-LiteGatewaySecret ([string](Get-ObjProp $doc "localToken"))
        $out.ControlToken = Unprotect-LiteGatewaySecret ([string](Get-ObjProp $doc "controlToken"))
        $creds = Get-ObjProp $doc "credentials"
        if ($null -eq $creds -or -not ($creds -is [System.Collections.IDictionary])) { throw "凭据列表结构无效" }
        foreach ($k in @($creds.Keys)) {
            $item = $creds[$k]
            if (-not $item -or -not ($item -is [System.Collections.IDictionary])) { throw ("凭据项结构无效：" + $k) }
            if ([bool](Get-ObjProp $item "protected") -ne $true) { throw ("凭据项未标记受保护：" + $k) }
            $base = [string](Get-ObjProp $item "baseUrl")
            $norm = ConvertTo-GatewayBaseUrl $base
            $token = Unprotect-LiteGatewaySecret ([string](Get-ObjProp $item "token"))
            if (-not $token) { throw ("凭据项为空：" + $k) }
            $out.Credentials[[string]$k] = @{ BaseUrl = $norm; Token = $token }
        }
        $out.Valid = ($out.LocalToken -ne "" -and $out.ControlToken -ne "")
        if (-not $out.Valid) { $out.Error = "本地令牌缺失" }
    } catch {
        $out.Valid = $false
        $out.LocalToken = ""
        $out.ControlToken = ""
        $out.Credentials = @{}
        $out.Error = "受保护凭据存储无法读取：" + [string]$_.Exception.Message
    }
    return $out
}

function ConvertTo-LiteGatewaySecureStoreText($store) {
    $doc = [ordered]@{
        version      = 1
        protected    = $true
        localToken   = (Protect-LiteGatewaySecret ([string]$store.LocalToken))
        controlToken = (Protect-LiteGatewaySecret ([string]$store.ControlToken))
        credentials  = [ordered]@{}
    }
    foreach ($k in @($store.Credentials.Keys | Sort-Object)) {
        $c = $store.Credentials[$k]
        if (-not $c -or -not [string]$c.Token) { continue }
        $doc.credentials[[string]$k] = [ordered]@{
            baseUrl   = [string]$c.BaseUrl
            protected = $true
            token     = (Protect-LiteGatewaySecret ([string]$c.Token))
        }
    }
    return (ConvertTo-JsonPrettyText $doc)
}

function Write-LiteGatewaySecureStoreText([string]$text) {
    $dir = Get-LiteGatewayDir
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $path = Get-LiteGatewaySecurePath
    Write-TextAtomicFile $path $text "secure"
    Set-LiteGatewayUserOnlyAclSafe $path
}

function Get-LiteGatewayManagedState {
    $path = Get-LiteGatewayManagedPath
    $st = @{
        CatalogOriginalPresent = $false
        CatalogOriginalRaw = ""
        CatalogManagedRaw = ""
        WebSearchOriginalPresent = $false
        WebSearchOriginalRaw = ""
        WebSearchManagedRaw = ""
        GatewaySectionManaged = $false
        GatewaySectionHash = ""
        ProjectionManaged = $false
        ProjectionHash = ""
        PendingGatewayGeneration = 0
        PendingGatewayError = ""
    }
    if (-not (Test-Path -LiteralPath $path)) { return $st }
    try {
        $doc = ConvertFrom-JsonSafe ([IO.File]::ReadAllText($path))
        if (-not $doc) { return $st }
        $st.CatalogOriginalPresent = [bool](Get-ObjProp $doc "catalogOriginalPresent")
        $st.CatalogOriginalRaw = [string](Get-ObjProp $doc "catalogOriginalRaw")
        $st.CatalogManagedRaw = [string](Get-ObjProp $doc "catalogManagedRaw")
        $st.WebSearchOriginalPresent = [bool](Get-ObjProp $doc "webSearchOriginalPresent")
        $st.WebSearchOriginalRaw = [string](Get-ObjProp $doc "webSearchOriginalRaw")
        $st.WebSearchManagedRaw = [string](Get-ObjProp $doc "webSearchManagedRaw")
        $st.GatewaySectionManaged = [bool](Get-ObjProp $doc "gatewaySectionManaged")
        $st.GatewaySectionHash = [string](Get-ObjProp $doc "gatewaySectionHash")
        $st.ProjectionManaged = [bool](Get-ObjProp $doc "projectionManaged")
        $st.ProjectionHash = [string](Get-ObjProp $doc "projectionHash")
        $st.PendingGatewayGeneration = [int](Get-ObjProp $doc "pendingGatewayGeneration")
        $st.PendingGatewayError = [string](Get-ObjProp $doc "pendingGatewayError")
    } catch { }
    return $st
}

function ConvertTo-LiteGatewayManagedStateText($st) {
    return (ConvertTo-JsonPrettyText ([ordered]@{
        catalogOriginalPresent   = [bool]$st.CatalogOriginalPresent
        catalogOriginalRaw       = [string]$st.CatalogOriginalRaw
        catalogManagedRaw        = [string]$st.CatalogManagedRaw
        webSearchOriginalPresent = [bool]$st.WebSearchOriginalPresent
        webSearchOriginalRaw     = [string]$st.WebSearchOriginalRaw
        webSearchManagedRaw      = [string]$st.WebSearchManagedRaw
        gatewaySectionManaged    = [bool]$st.GatewaySectionManaged
        gatewaySectionHash       = [string]$st.GatewaySectionHash
        projectionManaged        = [bool]$st.ProjectionManaged
        projectionHash           = [string]$st.ProjectionHash
        pendingGatewayGeneration = [int]$st.PendingGatewayGeneration
        pendingGatewayError      = [string]$st.PendingGatewayError
    }))
}

function ConvertFrom-LiteGatewayTomlBasicString([string]$raw) {
    if ($null -eq $raw) { return $null }
    $m = [regex]::Match(([string]$raw).Trim(), '^"((?:\\.|[^"\\])*)"[ \t]*(?:#.*)?$')
    if (-not $m.Success) { return $null }
    $body = [string]$m.Groups[1].Value
    $sb = New-Object System.Text.StringBuilder
    $i = 0
    while ($i -lt $body.Length) {
        $ch = $body[$i]
        if ($ch -ne '\') {
            [void]$sb.Append($ch)
            $i++
            continue
        }
        if ($i + 1 -ge $body.Length) { return $null }
        $nxt = $body[$i + 1]
        switch -CaseSensitive ($nxt) {
            '\' { [void]$sb.Append('\'); $i += 2 }
            '"' { [void]$sb.Append('"'); $i += 2 }
            'b' { [void]$sb.Append([char]8); $i += 2 }
            't' { [void]$sb.Append("`t"); $i += 2 }
            'n' { [void]$sb.Append("`n"); $i += 2 }
            'f' { [void]$sb.Append([char]12); $i += 2 }
            'r' { [void]$sb.Append("`r"); $i += 2 }
            'u' {
                if ($i + 6 -gt $body.Length) { return $null }
                $hex = $body.Substring($i + 2, 4)
                if ($hex -notmatch '^[0-9A-Fa-f]{4}$') { return $null }
                [void]$sb.Append([char]([Convert]::ToInt32($hex, 16)))
                $i += 6
            }
            'U' {
                if ($i + 10 -gt $body.Length) { return $null }
                $hex = $body.Substring($i + 2, 8)
                if ($hex -notmatch '^[0-9A-Fa-f]{8}$') { return $null }
                [void]$sb.Append([char]::ConvertFromUtf32([Convert]::ToInt32($hex, 16)))
                $i += 10
            }
            default { return $null }
        }
    }
    return $sb.ToString()
}

# 判断 TOML 原始值是否指向旧版 <codexRoot>\models.json（即 $catalog）。
function Test-IsLegacyManagedCatalogRaw([string]$raw) {
    $path = ConvertFrom-LiteGatewayTomlBasicString $raw
    if ($null -eq $path -or [string]::IsNullOrWhiteSpace($path)) { return $false }
    try {
        $root = Get-LiteGatewayCodexRoot
        $legacy = [string]$catalog
        if (-not $legacy) { $legacy = Join-Path $root "models.json" }
        if (-not [IO.Path]::IsPathRooted($path)) { $path = Join-Path $root $path }
        $candFull = [IO.Path]::GetFullPath($path)
        $legacyFull = [IO.Path]::GetFullPath($legacy)
        return [string]::Equals($candFull, $legacyFull, [StringComparison]::OrdinalIgnoreCase)
    } catch {
        return $false
    }
}

function Get-LiteGatewayTopLevelAssignment([string]$text, [string]$key) {
    $head = Get-TopLevelText $text
    $pat = '(?m)^[ \t]*' + [regex]::Escape($key) + '[ \t]*=[ \t]*(.*?)[ \t]*\r?$'
    $ms = [regex]::Matches($head, $pat)
    if ($ms.Count -eq 0) { return @{ Present = $false; Raw = ""; Count = 0 } }
    if ($ms.Count -gt 1) { return @{ Present = $true; Raw = [string]$ms[0].Groups[1].Value; Count = $ms.Count } }
    return @{ Present = $true; Raw = [string]$ms[0].Groups[1].Value; Count = 1 }
}

function Set-LiteGatewayTopLevelRaw([string]$text, [string]$key, [string]$rawValue) {
    $m = [regex]::Match($text, '(?m)^[ \t]*\[')
    $head = if ($m.Success) { $text.Substring(0, $m.Index) } else { $text }
    $tail = if ($m.Success) { $text.Substring($m.Index) } else { "" }
    $nl = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
    if ($head.Length -gt 0 -and -not $head.EndsWith("`n")) { $head += $nl; $tail = $nl + $tail }
    $pat = '(?m)^([ \t]*)' + [regex]::Escape($key) + '[ \t]*=[^\r\n]*'
    $ms = [regex]::Matches($head, $pat)
    if ($ms.Count -gt 1) { throw ("config.toml 顶层 " + $key + " 出现 " + $ms.Count + " 次，不敢改") }
    $line = $key + " = " + $rawValue
    if ($ms.Count -eq 1) {
        $head = [regex]::Replace($head, $pat, ($line))
        return $head + $tail
    }
    if ($tail.Length -gt 0) {
        return $head + $line + $nl + $tail
    }
    if ($head.Length -gt 0 -and -not $head.EndsWith("`n")) { $head += $nl }
    return $head + $line + $nl
}

function Remove-LiteGatewayTopLevelKey([string]$text, [string]$key) {
    $m = [regex]::Match($text, '(?m)^[ \t]*\[')
    $head = if ($m.Success) { $text.Substring(0, $m.Index) } else { $text }
    $tail = if ($m.Success) { $text.Substring($m.Index) } else { "" }
    $pat = '(?m)^[ \t]*' + [regex]::Escape($key) + '[ \t]*=[^\r\n]*(?:\r?\n)?'
    $ms = [regex]::Matches($head, $pat)
    if ($ms.Count -gt 1) { throw ("config.toml 顶层 " + $key + " 出现 " + $ms.Count + " 次，不敢删") }
    if ($ms.Count -eq 1) { $head = [regex]::Replace($head, $pat, "") }
    return $head + $tail
}

function Get-LiteGatewayQuotedRaw([string]$value) {
    return '"' + ([string]$value).Replace('\', '\\').Replace('"', '\"') + '"'
}

function Get-LiteGatewayExpectedSectionBody([string]$localToken, [string]$nl = "`r`n", [string]$displayName = "SwopWay") {
    return (@(
        ('name = "' + $displayName + '"')
        ('base_url = "' + (Get-LiteGatewayBaseUrl) + '"')
        'wire_api = "responses"'
        'requires_openai_auth = false'
        ('experimental_bearer_token = "' + $localToken + '"')
    ) -join $nl)
}

function Get-LiteGatewaySectionHash([string]$body) {
    if ($null -eq $body) { $body = "" }
    $norm = ([string]$body -replace "`r`n", "`n").Trim()
    return (Get-TextSha256 $norm)
}

function Test-LiteGatewaySingleSectionOwnership([string]$text, [string]$id, $managed, [string]$localToken = "", [bool]$allowLegacyNames = $false) {
    $sections = @(Get-ConfigSections $text | Where-Object { $_.Name -eq ("model_providers." + $id) })
    if ($sections.Count -gt 1) { throw "config.toml 里 [model_providers.$id] 重复，不能自动改写" }
    if ($sections.Count -eq 0) { return @{ Present = $false; Owned = $true; Id = $id } }
    $sec = $sections[0]
    $body = $text.Substring($sec.HeaderEnd, $sec.End - $sec.HeaderEnd)
    $bodyHash = Get-LiteGatewaySectionHash $body
    if ($managed -and [bool]$managed.GatewaySectionManaged) {
        if ([string]$managed.GatewaySectionHash -and (Test-StrEq $bodyHash ([string]$managed.GatewaySectionHash))) {
            return @{ Present = $true; Owned = $true; Id = $id }
        }
        if (-not $allowLegacyNames) {
            throw "config.toml 的 [model_providers.$id] 已被外部修改，停止切换以免覆盖"
        }
    }
    # 兼容升级前未写 section hash 或旧名称的已有托管段：仅当五键与本机回环地址/令牌完全一致才认领。
    if ($managed -and ([string]$managed.CatalogManagedRaw -or $allowLegacyNames) -and $localToken) {
        $normLines = @((($body -replace "`r`n", "`n").Trim()) -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" })
        $names = if ($allowLegacyNames) { @("SwopWay", "Lite Gateway for Codex") } else { @("SwopWay", "Lite Gateway for Codex") }
        foreach ($nm in $names) {
            $expectedLines = @(
                ('name = "' + $nm + '"')
                ('base_url = "' + (Get-LiteGatewayBaseUrl) + '"')
                'wire_api = "responses"'
                'requires_openai_auth = false'
                ('experimental_bearer_token = "' + $localToken + '"')
            )
            if ($normLines.Count -eq $expectedLines.Count -and (($normLines -join "`n") -ceq ($expectedLines -join "`n"))) {
                return @{ Present = $true; Owned = $true; Id = $id }
            }
        }
    }
    throw "config.toml 里已存在用户自定义的 [model_providers.$id] 段，停止切换以免覆盖"
}

function Test-LiteGatewaySectionOwnership([string]$text, $managed, [string]$localToken = "") {
    $id = Get-LiteGatewayProviderId
    $legacyId = Get-LiteGatewayLegacyProviderId
    $newRes = Test-LiteGatewaySingleSectionOwnership $text $id $managed $localToken $false
    $legacySections = @(Get-ConfigSections $text | Where-Object { $_.Name -eq ("model_providers." + $legacyId) })
    $legacyPresent = ($legacySections.Count -gt 0)
    if ($legacyPresent) {
        $null = Test-LiteGatewaySingleSectionOwnership $text $legacyId $managed $localToken $true
    }
    return @{ Present = ([bool]$newRes.Present -or $legacyPresent); NewPresent = [bool]$newRes.Present; LegacyPresent = $legacyPresent; Owned = $true }
}

function Test-LiteGatewayProjectionOwnership($managed) {
    $projPath = Get-LiteGatewayCatalogPath
    if (-not (Test-Path -LiteralPath $projPath)) { return @{ Exists = $false; Owned = $true } }
    if ($managed -and [bool]$managed.ProjectionManaged) {
        $h = Get-FileSha256 $projPath
        if ([string]$managed.ProjectionHash -and -not (Test-StrEq $h ([string]$managed.ProjectionHash))) {
            throw "swopway-models.json 已被外部修改，停止切换以免覆盖"
        }
        return @{ Exists = $true; Owned = $true }
    }
    if ($managed -and [string]$managed.CatalogManagedRaw) {
        try {
            $doc = ConvertFrom-JsonSafe ([IO.File]::ReadAllText($projPath))
            if ($doc -and ($null -ne $doc["models"])) { return @{ Exists = $true; Owned = $true } }
        } catch { }
    }
    throw "已存在用户自定义的 swopway-models.json，停止覆盖"
}

function Set-LiteGatewayProviderSectionText([string]$text, [string]$localToken, $managed = $null) {
    $nl = if ($text.Contains("`r`n")) { "`r`n" } else { "`n" }
    $body = Get-LiteGatewayExpectedSectionBody $localToken $nl "SwopWay"
    $id = Get-LiteGatewayProviderId
    $legacyId = Get-LiteGatewayLegacyProviderId
    $null = Test-LiteGatewaySectionOwnership $text $managed $localToken
    $out = $text
    $legacySections = @(Get-ConfigSections $out | Where-Object { $_.Name -eq ("model_providers." + $legacyId) })
    if ($legacySections.Count -eq 1) {
        $out = Remove-ProviderSectionText $out $legacyId
    }
    $sections = @(Get-ConfigSections $out | Where-Object { $_.Name -eq ("model_providers." + $id) })
    if ($sections.Count -gt 1) { throw "config.toml 里 [model_providers.$id] 重复，不能自动改写" }
    if ($sections.Count -eq 1) {
        $sec = $sections[0]
        $out = $out.Substring(0, $sec.HeaderEnd) + $nl + $body + $nl + $out.Substring($sec.End)
    } else {
        $suffix = if ($out.EndsWith("`n")) { "" } else { $nl }
        $out = $out + $suffix + $nl + "[model_providers." + $id + "]" + $nl + $body + $nl
    }
    if ($managed) {
        $managed.GatewaySectionManaged = $true
        $managed.GatewaySectionHash = Get-LiteGatewaySectionHash $body
    }
    return $out
}

function Get-ThirdPartyModelTemplate($fallbackCatalogDoc = $null) {
    $candidates = New-Object System.Collections.ArrayList
    if ($script:templateFile) { [void]$candidates.Add([string]$script:templateFile) }
    if ($script:appDir) { [void]$candidates.Add((Join-Path ([string]$script:appDir) "model-template.json")) }
    try {
        if ($PSScriptRoot) {
            [void]$candidates.Add((Join-Path ([string]$PSScriptRoot) "model-template.json"))
            [void]$candidates.Add((Join-Path (Split-Path ([string]$PSScriptRoot) -Parent) "src\model-template.json"))
        }
    } catch { }
    $projRoot = $null
    try { $projRoot = Get-Variable -Name projectRoot -ValueOnly -ErrorAction Stop } catch { $projRoot = $null }
    if ($projRoot) { [void]$candidates.Add((Join-Path ([string]$projRoot) "src\model-template.json")) }
    try { [void]$candidates.Add((Join-Path (Get-Location).Path "src\model-template.json")) } catch { }
    foreach ($p in $candidates) {
        if (-not $p -or -not (Test-Path -LiteralPath $p)) { continue }
        try {
            $tpl = ConvertFrom-JsonSafe ([IO.File]::ReadAllText([string]$p))
            if ($tpl -and ($tpl -is [System.Collections.IDictionary])) { return $tpl }
        } catch { }
    }
    if ($fallbackCatalogDoc) {
        foreach ($e in @($fallbackCatalogDoc["models"])) {
            if ($e -and ($e -is [System.Collections.IDictionary])) { return (Clone-JsonValue $e) }
        }
    }
    throw "找不到可用的模型模板：model-template.json 不存在"
}

function Get-LiteGatewayThirdPartyCatalogText($rows, $routes = $null, $fallbackCatalogDoc = $null) {
    $template = Get-ThirdPartyModelTemplate $fallbackCatalogDoc
    $availableBySlug = $null
    if ($null -ne $routes) {
        $availableBySlug = @{}
        foreach ($rt in @($routes)) {
            if (-not $rt) { continue }
            $s = [string](Get-ObjProp $rt "slug")
            if ($s -and [bool](Get-ObjProp $rt "available")) { $availableBySlug[$s] = $true }
        }
    }
    $filtered = New-Object System.Collections.ArrayList
    $used = @{}
    $prio = 100
    foreach ($r in @($rows)) {
        if ($r.Builtin) { continue }
        foreach ($m in @($r.Models)) {
            $slug = [string]$m.Slug
            if (-not $slug -or $used.ContainsKey($slug)) { continue }
            if ($null -ne $availableBySlug -and -not $availableBySlug.ContainsKey($slug)) { continue }
            $used[$slug] = $true
            $prio++
            $entry = Clone-JsonValue $template
            if (-not ($entry -is [System.Collections.IDictionary])) { throw "模型模板结构无效" }
            Set-CatalogEntry $entry $m $prio
            $entry["prefer_websockets"] = $false
            $entry["visibility"] = "list"
            [void]$filtered.Add($entry)
        }
    }
    $out = [ordered]@{ models = $filtered.ToArray() }
    return (ConvertTo-JsonPrettyText $out)
}

function Build-LiteGatewayRouteDoc($rows, $store, [int]$generation, [string]$instanceId) {
    $routes = New-Object System.Collections.ArrayList
    $seen = @{}
    foreach ($r in @($rows)) {
        if ($r.Builtin) { continue }
        $providerId = [string]$r.Provider
        $urlInfo = Test-GatewayBaseUrl ([string]$r.BaseUrl)
        foreach ($m in @($r.Models)) {
            $slug = [string]$m.Slug
            if (-not $slug) { continue }
            $key = $slug.ToLowerInvariant()
            if ($seen.ContainsKey($key)) { throw ("模型 " + $slug + " 重复，不能生成网关路由") }
            $seen[$key] = $true
            $avail = $false
            $reason = ""
            $wire = [string]$r.WireApi
            if (-not $wire) { $wire = "responses" }
            if (-not [bool]$urlInfo.Ok) {
                $reason = "接口地址无效：" + [string]$urlInfo.Reason
            } elseif ($wire -ne "responses") {
                $reason = "仅支持 responses 协议的提供商（当前：" + $wire + "）"
            } else {
                $cred = $null
                if ($store -and $store.Credentials.ContainsKey($providerId)) {
                    $c = $store.Credentials[$providerId]
                    if (([string]$c.BaseUrl -ceq [string]$urlInfo.BaseUrl) -and [string]$c.Token) { $cred = $c }
                }
                if ($cred) { $avail = $true } else { $reason = "缺少与当前地址绑定的凭据" }
            }
            $levels = @()
            foreach ($lv in @($m.Levels)) { if ($lv) { $levels += [string]$lv } }
            if ($levels.Count -eq 0) { $levels = @("low", "high") }
            $defaultEffort = [string]$m.Default
            if (-not $defaultEffort -or ($levels -notcontains $defaultEffort)) { $defaultEffort = [string]$levels[0] }
            [void]$routes.Add([ordered]@{
                slug = $slug
                providerId = $providerId
                upstreamModel = $slug
                baseUrl = $(if ([bool]$urlInfo.Ok) { [string]$urlInfo.BaseUrl } else { "https://invalid.invalid" })
                credentialRef = $providerId
                available = $avail
                unavailableReason = $reason
                supportedReasoningEfforts = $levels
                defaultReasoningEffort = $defaultEffort
            })
        }
    }
    return [ordered]@{
        instanceId = $instanceId
        version = "0.2.0"
        generation = $generation
        ready = $true
        routes = $routes.ToArray()
    }
}

function Get-LiteGatewayCurrentGeneration {
    $p = Get-LiteGatewayActivePath
    if (-not (Test-Path -LiteralPath $p)) { return 0 }
    try {
        $doc = ConvertFrom-JsonSafe ([IO.File]::ReadAllText($p))
        return [int](Get-ObjProp $doc "generation")
    } catch { return 0 }
}

function Get-LiteGatewayActivePointerText([int]$generation) {
    return (ConvertTo-JsonPrettyText ([ordered]@{ generation = $generation }))
}

# 从配置/清单同步受保护凭据；返回新 store 与需要从托管段移除明文的提供商。
function Sync-LiteGatewayCredentialStore($rows, $oldRows, [string]$cfgBase, [string]$cfgLatest, $existingStore) {
    if ($existingStore -and [bool]$existingStore.Exists -and -not [bool]$existingStore.Valid) {
        throw ("受保护凭据存储已损坏或无法解密，已保留原文件，不能重建凭据：" + [string]$existingStore.Error)
    }
    $store = New-LiteGatewaySecureStoreObject
    if ($existingStore -and $existingStore.Valid) {
        $store.LocalToken = [string]$existingStore.LocalToken
        $store.ControlToken = [string]$existingStore.ControlToken
        foreach ($k in @($existingStore.Credentials.Keys)) {
            $store.Credentials[$k] = @{ BaseUrl = [string]$existingStore.Credentials[$k].BaseUrl; Token = [string]$existingStore.Credentials[$k].Token }
        }
    } else {
        $store.LocalToken = New-LiteGatewaySecretToken
        $store.ControlToken = New-LiteGatewaySecretToken
    }
    $changed = (-not ($existingStore -and $existingStore.Valid))
    $migrated = New-Object System.Collections.ArrayList
    $migratedBindings = @{}
    $conflicts = New-Object System.Collections.ArrayList
    $oldByProvider = @{}
    foreach ($r in @($oldRows)) { if (-not $r.Builtin) { $oldByProvider[[string]$r.Provider] = $r } }
    foreach ($r in @($rows)) {
        if ($r.Builtin) { continue }
        $id = [string]$r.Provider
        if ($id -eq (Get-LiteGatewayProviderId)) { continue }
        $baseNorm = ""
        $urlInfo = Test-GatewayBaseUrl ([string]$r.BaseUrl)
        if ([bool]$urlInfo.Ok) { $baseNorm = [string]$urlInfo.BaseUrl }
        $oldCred = $null
        if ($store.Credentials.ContainsKey($id)) { $oldCred = $store.Credentials[$id] }
        $sectionToken = $null
        $sectionClean = $false
        $sectionBaseNorm = ""
        try {
            $cnt = Get-ProviderSectionCount $cfgLatest $id
            if ($cnt -eq 1) {
                $vals = Get-ProviderSectionValues $cfgLatest $id
                if ($vals -and $vals.token) { $sectionToken = [string]$vals.token }
                $policy = Test-ProviderAuthPolicy $cfgLatest $id
                $body = Get-ProviderSectionBody $cfgLatest $id
                $hasEnv = $false
                $hasAuth = $false
                if ($body -and [regex]::IsMatch($body, '(?m)^[ \t]*(env_key|auth)[ \t]*=')) { $hasEnv = $true }
                if ([regex]::IsMatch($cfgLatest, '(?m)^[ \t]*\[model_providers\.' + [regex]::Escape($id) + '\.(auth|env_key)')) { $hasAuth = $true }
                if ($vals -and $vals.base_url) {
                    $sbi = Test-GatewayBaseUrl ([string]$vals.base_url)
                    if ([bool]$sbi.Ok) { $sectionBaseNorm = [string]$sbi.BaseUrl }
                }
                $sectionClean = ([bool]$policy.Ok -and $sectionToken -and -not $hasEnv -and -not $hasAuth -and $sectionBaseNorm -and ($sectionBaseNorm -ceq $baseNorm))
            }
        } catch { }
        $rowToken = [string]$r.Token
        $cleared = ($r.ContainsKey("TokenCleared") -and [bool]$r.TokenCleared)
        $replacedFlag = ($r.ContainsKey("TokenReplaced") -and [bool]$r.TokenReplaced)
        if ($baseNorm -eq "") {
            if ($store.Credentials.ContainsKey($id)) { $store.Credentials.Remove($id); $changed = $true }
            continue
        }
        $oldBase = if ($oldCred) { [string]$oldCred.BaseUrl } else { "" }
        $oldToken = if ($oldCred) { [string]$oldCred.Token } else { "" }
        $explicitReplace = $false
        if ($rowToken) {
            if ($replacedFlag) {
                $explicitReplace = $true
            } elseif ($sectionToken) {
                # 配置段里的旧明文不是用户新输入；只有与旧明文大小写精确不同才算显式替换。
                $explicitReplace = ($rowToken -cne [string]$sectionToken)
            } elseif ($oldCred) {
                # 已迁移后的空白保留会从受保护存储回填；同地址同密钥不算替换。
                if (($baseNorm -cne $oldBase) -and ($rowToken -ceq $oldToken)) { $explicitReplace = $false }
                elseif (($rowToken -cne $oldToken) -or ($baseNorm -cne $oldBase)) { $explicitReplace = $true }
            } else {
                $explicitReplace = $true
            }
        }
        if ($cleared) {
            if ($store.Credentials.ContainsKey($id)) { $store.Credentials.Remove($id); $changed = $true }
        } elseif ($explicitReplace) {
            if ($rowToken) {
                if (-not $oldCred -or ([string]$oldCred.BaseUrl -cne $baseNorm) -or ([string]$oldCred.Token -cne $rowToken)) {
                    $store.Credentials[$id] = @{ BaseUrl = $baseNorm; Token = $rowToken }
                    $changed = $true
                }
            }
        } elseif ($oldCred -and ([string]$oldCred.BaseUrl -ceq $baseNorm) -and [string]$oldCred.Token) {
            # 空白未编辑：保留现有绑定凭据
        } elseif ($sectionClean) {
            $store.Credentials[$id] = @{ BaseUrl = $baseNorm; Token = [string]$sectionToken }
            $changed = $true
            [void]$migrated.Add($id)
            $migratedBindings[$id] = @{ BaseUrl = $baseNorm; Token = [string]$sectionToken }
        } elseif ($sectionToken -and -not $sectionClean) {
            [void]$conflicts.Add($id)
        }
        if ($store.Credentials.ContainsKey($id)) {
            $c = $store.Credentials[$id]
            if (([string]$c.BaseUrl -cne $baseNorm) -or -not [string]$c.Token) {
                $store.Credentials.Remove($id); $changed = $true
            }
        }
        if ($store.Credentials.ContainsKey($id) -and ([string]$store.Credentials[$id].BaseUrl -ceq $baseNorm) -and $sectionToken -and $sectionClean) {
            # 已迁移或已有受保护绑定：仅当当前绑定地址和密钥都完全一致才允许移除旧明文
            if (([string]$store.Credentials[$id].Token -ceq $sectionToken)) {
                if ($migrated -notcontains $id) { [void]$migrated.Add($id) }
                $migratedBindings[$id] = @{ BaseUrl = $baseNorm; Token = [string]$sectionToken }
            }
        }
    }
    # 删除配置/清单中已不存在的提供商凭据
    $validIds = @{}
    foreach ($r in @($rows)) { if (-not $r.Builtin) { $validIds[[string]$r.Provider] = $true } }
    foreach ($k in @($store.Credentials.Keys)) {
        if (-not $validIds.ContainsKey($k)) { $store.Credentials.Remove($k); $changed = $true }
    }
    return @{ Store = $store; Changed = $changed; MigratedProviderIds = @($migrated.ToArray()); MigratedBindings = $migratedBindings; Conflicts = @($conflicts.ToArray()) }
}

function Remove-MigratedProviderTokenLine([string]$text, [string]$id) {
    $sections = @(Get-ConfigSections $text | Where-Object { $_.Name -eq ("model_providers." + $id) })
    if ($sections.Count -ne 1) { return $text }
    $sec = $sections[0]
    $body = $text.Substring($sec.HeaderEnd, $sec.End - $sec.HeaderEnd)
    $body2 = [regex]::Replace($body, '(?m)^[ \t]*experimental_bearer_token[ \t]*=[^\r\n]*(?:\r?\n)?', "")
    return $text.Substring(0, $sec.HeaderEnd) + $body2 + $text.Substring($sec.End)
}

function Remove-MigratedProviderTokens([string]$text, $providerIds) {
    foreach ($id in @($providerIds)) {
        if ($id) { $text = Remove-MigratedProviderTokenLine $text ([string]$id) }
    }
    return $text
}

function Remove-MigratedProviderTokensExact([string]$text, $migratedBindings, $rows) {
    if (-not $migratedBindings -or $migratedBindings.Count -eq 0) { return $text }
    $rowMap = @{}
    foreach ($r in @($rows)) { if (-not $r.Builtin) { $rowMap[[string]$r.Provider] = $r } }
    foreach ($id in @($migratedBindings.Keys)) {
        $bind = $migratedBindings[$id]
        if (-not $bind) { continue }
        $cnt = Get-ProviderSectionCount $text ([string]$id)
        if ($cnt -ne 1) { throw ("配置提交前检测到提供商段变化：" + $id) }
        $policy = Test-ProviderAuthPolicy $text ([string]$id)
        if (-not [bool]$policy.Ok) { throw ("配置提交前检测到认证策略冲突：" + $id) }
        $body = Get-ProviderSectionBody $text ([string]$id)
        if ($body -and [regex]::IsMatch($body, '(?m)^[ \t]*(env_key|auth)[ \t]*=')) { throw ("配置提交前检测到认证字段变化：" + $id) }
        if ([regex]::IsMatch($text, '(?m)^[ \t]*\[model_providers\.' + [regex]::Escape([string]$id) + '\.(auth|env_key)')) { throw ("配置提交前检测到认证子表：" + $id) }
        $vals = Get-ProviderSectionValues $text ([string]$id)
        if (-not $vals -or -not $vals.token) { throw ("配置提交前原明文密钥已缺失或变更：" + $id) }
        $sbi = Test-GatewayBaseUrl ([string]$vals.base_url)
        if (-not [bool]$sbi.Ok -or ([string]$sbi.BaseUrl -cne [string]$bind.BaseUrl)) {
            throw ("配置提交前检测到提供商地址变化：" + $id)
        }
        if ([string]$vals.token -cne [string]$bind.Token) {
            throw ("配置提交前检测到原明文密钥已被修改：" + $id)
        }
        if ($rowMap.ContainsKey([string]$id)) {
            $rUrl = Test-GatewayBaseUrl ([string]$rowMap[[string]$id].BaseUrl)
            if (-not [bool]$rUrl.Ok -or ([string]$rUrl.BaseUrl -cne [string]$bind.BaseUrl)) {
                throw ("配置提交前检测到提供商清单地址不一致：" + $id)
            }
        }
        $text = Remove-MigratedProviderTokenLine $text ([string]$id)
    }
    return $text
}

function Get-LiteGatewayAffectedSlugsForCredentialChange($oldRows, $newRows, $oldStore, $newStore) {
    $slugs = New-Object System.Collections.ArrayList
    $newById = @{}
    foreach ($r in @($newRows)) { if (-not $r.Builtin) { $newById[[string]$r.Provider] = $r } }
    foreach ($oldR in @($oldRows)) {
        if ($oldR.Builtin) { continue }
        $id = [string]$oldR.Provider
        $changed = $false
        $oldCred = if ($oldStore -and $oldStore.Valid -and $oldStore.Credentials.ContainsKey($id)) { $oldStore.Credentials[$id] } else { $null }
        $newR = if ($newById.ContainsKey($id)) { $newById[$id] } else { $null }
        if (-not $newR) {
            $changed = $true
        } else {
            $newCred = if ($newStore -and $newStore.Credentials.ContainsKey($id)) { $newStore.Credentials[$id] } else { $null }
            $wireOld = if ($oldR.WireApi) { [string]$oldR.WireApi } else { "responses" }
            $wireNew = if ($newR.WireApi) { [string]$newR.WireApi } else { "responses" }
            if ($wireOld -ne $wireNew) { $changed = $true }
            if ($oldCred -and -not $newCred) { $changed = $true }
            elseif ($oldCred -and $newCred -and (([string]$oldCred.BaseUrl -cne [string]$newCred.BaseUrl) -or ([string]$oldCred.Token -cne [string]$newCred.Token))) { $changed = $true }
            elseif ([bool]$newR.TokenCleared -or [bool]$newR.TokenReplaced) { $changed = $true }
        }
        if ($changed) {
            foreach ($m in @($oldR.Models)) {
                $s = [string]$m.Slug
                if ($s -and ($slugs -notcontains $s)) { [void]$slugs.Add($s) }
            }
            if ($newR) {
                foreach ($m in @($newR.Models)) {
                    $s = [string]$m.Slug
                    if ($s -and ($slugs -notcontains $s)) { [void]$slugs.Add($s) }
                }
            }
        }
    }
    return $slugs.ToArray()
}

function Test-LiteGatewayCredentialMutation($oldStore, $newStore, $oldRows, $newRows) {
    if ($oldStore -and $oldStore.Valid) {
        foreach ($k in @($oldStore.Credentials.Keys)) {
            if (-not $newStore -or -not $newStore.Credentials.ContainsKey($k)) { return $true }
            $oc = $oldStore.Credentials[$k]
            $nc = $newStore.Credentials[$k]
            if (([string]$oc.BaseUrl -cne [string]$nc.BaseUrl) -or ([string]$oc.Token -cne [string]$nc.Token)) { return $true }
        }
    }
    $newById = @{}
    foreach ($r in @($newRows)) { if (-not $r.Builtin) { $newById[[string]$r.Provider] = $r } }
    foreach ($oldR in @($oldRows)) {
        if ($oldR.Builtin) { continue }
        $id = [string]$oldR.Provider
        if (-not $newById.ContainsKey($id)) { return $true }
        $newR = $newById[$id]
        $wireOld = if ($oldR.WireApi) { [string]$oldR.WireApi } else { "responses" }
        $wireNew = if ($newR.WireApi) { [string]$newR.WireApi } else { "responses" }
        if ($wireOld -ne $wireNew) { return $true }
        if ([bool]$newR.TokenCleared -or [bool]$newR.TokenReplaced) { return $true }
    }
    return $false
}

function Get-LiteGatewayAffectedSlugsFromLiveGeneration([int]$liveGen, $rowsFinal, $newStore) {
    $slugs = New-Object System.Collections.ArrayList
    if ($liveGen -le 0) { return $slugs.ToArray() }
    $routePath = Get-LiteGatewayRoutePath $liveGen
    if (-not (Test-Path -LiteralPath $routePath)) { return $slugs.ToArray() }
    try {
        $doc = ConvertFrom-JsonSafe ([IO.File]::ReadAllText($routePath))
        if (-not $doc) { return $slugs.ToArray() }
        $rowById = @{}
        foreach ($r in @($rowsFinal)) { if (-not $r.Builtin) { $rowById[[string]$r.Provider] = $r } }
        foreach ($rt in @(Get-ObjProp $doc "routes")) {
            if (-not $rt) { continue }
            $slug = [string](Get-ObjProp $rt "slug")
            $provId = [string](Get-ObjProp $rt "providerId")
            $rtBase = [string](Get-ObjProp $rt "baseUrl")
            $rtAvail = [bool](Get-ObjProp $rt "available")
            if (-not $slug) { continue }
            $affected = $false
            if (-not $provId -or -not $rowById.ContainsKey($provId)) {
                $affected = $true
            } else {
                $nr = $rowById[$provId]
                $wire = if ($nr.WireApi) { [string]$nr.WireApi } else { "responses" }
                $uInfo = Test-GatewayBaseUrl ([string]$nr.BaseUrl)
                $normNew = if ([bool]$uInfo.Ok) { [string]$uInfo.BaseUrl } else { "" }
                $uLive = Test-GatewayBaseUrl $rtBase
                $normLive = if ([bool]$uLive.Ok) { [string]$uLive.BaseUrl } else { $rtBase }
                if ($wire -ne "responses" -or (-not $normNew) -or ($normNew -cne $normLive) -or [bool]$nr.TokenCleared -or [bool]$nr.TokenReplaced) {
                    $affected = $true
                } elseif ($rtAvail) {
                    $credNow = Get-LiteGatewayCredentialForRow $newStore $provId ([string]$nr.BaseUrl)
                    if (-not $credNow) { $affected = $true }
                }
                if (-not $affected) {
                    $stillHasSlug = $false
                    foreach ($m in @($nr.Models)) {
                        if ([string]$m.Slug -ceq $slug) { $stillHasSlug = $true; break }
                    }
                    if (-not $stillHasSlug) { $affected = $true }
                }
            }
            if ($affected -and ($slugs -notcontains $slug)) { [void]$slugs.Add($slug) }
        }
    } catch { }
    return $slugs.ToArray()
}

function Get-LiteGatewayStagingDir([string]$stagingId) {
    return (Join-Path (Join-Path (Get-LiteGatewayDir) "staging") $stagingId)
}

function New-LiteGatewayStaging([string]$stagingId, [int]$generation, [string]$secureText, [string]$routeText) {
    $dir = Get-LiteGatewayStagingDir $stagingId
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $secPath = Join-Path $dir "secure.json"
    $rtPath = Join-Path $dir ("routes." + [int]$generation + ".json")
    Write-TextAtomicFile $secPath $secureText "stage-secure"
    Set-LiteGatewayUserOnlyAclSafe $secPath
    Write-TextAtomicFile $rtPath $routeText "stage-routes"
    return $dir
}

function Remove-LiteGatewayStaging([string]$stagingId) {
    if (-not $stagingId) { return }
    try {
        $dir = Get-LiteGatewayStagingDir $stagingId
        if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
    } catch { }
}

function Get-LiteGatewayCredentialForRow($store, [string]$providerId, [string]$baseUrl) {
    if (-not $store -or -not $store.Credentials.ContainsKey($providerId)) { return "" }
    $info = Test-GatewayBaseUrl $baseUrl
    if (-not [bool]$info.Ok) { return "" }
    $c = $store.Credentials[$providerId]
    if ([string]$c.BaseUrl -ceq [string]$info.BaseUrl) { return [string]$c.Token }
    return ""
}

function Apply-LiteGatewayApiConfig([string]$text, [string]$model, [string]$localToken, $managed) {
    $curCatalog = Get-LiteGatewayTopLevelAssignment $text "model_catalog_json"
    $curWeb = Get-LiteGatewayTopLevelAssignment $text "web_search"
    if ($curCatalog.Count -gt 1 -or $curWeb.Count -gt 1) { throw "config.toml 顶层目录或搜索配置重复，不能切换 API接入" }
    $curCatalogLegacy = ($curCatalog.Present -and (Test-IsLegacyManagedCatalogRaw ([string]$curCatalog.Raw)))
    if ($curCatalogLegacy) {
        $managed.CatalogOriginalPresent = $false
        $managed.CatalogOriginalRaw = ""
    }
    if (([string]$managed.CatalogOriginalRaw) -and (Test-IsLegacyManagedCatalogRaw ([string]$managed.CatalogOriginalRaw))) {
        $managed.CatalogOriginalPresent = $false
        $managed.CatalogOriginalRaw = ""
    }
    $curCatalogLegacyRaw = Get-LiteGatewayQuotedRaw (Get-LiteGatewayLegacyCatalogPath)
    $curCatalogOldProj = ($curCatalog.Present -and ([string]$curCatalog.Raw -eq $curCatalogLegacyRaw))
    if ($curCatalogOldProj) {
        $managed.CatalogManagedRaw = Get-LiteGatewayQuotedRaw (Get-LiteGatewayCatalogPath)
    }
    if (-not $managed.CatalogManagedRaw) {
        $managed.CatalogOriginalPresent = ([bool]$curCatalog.Present -and (-not $curCatalogLegacy) -and (-not $curCatalogOldProj))
        $managed.CatalogOriginalRaw = if ($managed.CatalogOriginalPresent) { [string]$curCatalog.Raw } else { "" }
        $managed.CatalogManagedRaw = Get-LiteGatewayQuotedRaw (Get-LiteGatewayCatalogPath)
    }
    if ($curCatalog.Present -and (-not $curCatalogLegacy) -and (-not $curCatalogOldProj) -and ([string]$curCatalog.Raw -ne [string]$managed.CatalogOriginalRaw) -and ([string]$curCatalog.Raw -ne [string]$managed.CatalogManagedRaw)) {
        throw "config.toml 的 model_catalog_json 已被外部修改，停止切换以免覆盖"
    }
    if (-not $managed.WebSearchManagedRaw) {
        $managed.WebSearchOriginalPresent = [bool]$curWeb.Present
        $managed.WebSearchOriginalRaw = if ($curWeb.Present) { [string]$curWeb.Raw } else { "" }
        $managed.WebSearchManagedRaw = '"disabled"'
    }
    if ($curWeb.Present -and ([string]$curWeb.Raw -ne [string]$managed.WebSearchOriginalRaw) -and ([string]$curWeb.Raw -ne [string]$managed.WebSearchManagedRaw)) {
        throw "config.toml 的 web_search 已被外部修改，停止切换以免覆盖"
    }
    $new = $text
    $new = Set-LiteGatewayTopLevelRaw $new "model_provider" ('"' + (Get-LiteGatewayProviderId) + '"')
    $new = Set-LiteGatewayTopLevelRaw $new "model" (Get-LiteGatewayQuotedRaw $model)
    $new = Set-LiteGatewayTopLevelRaw $new "model_catalog_json" ([string]$managed.CatalogManagedRaw)
    $new = Set-LiteGatewayTopLevelRaw $new "web_search" ([string]$managed.WebSearchManagedRaw)
    $new = Set-LiteGatewayProviderSectionText $new $localToken $managed
    return $new
}

function Apply-LiteGatewayOfficialConfig([string]$text, [string]$model, $managed, [string]$localToken = "") {
    $curCatalog = Get-LiteGatewayTopLevelAssignment $text "model_catalog_json"
    $curWeb = Get-LiteGatewayTopLevelAssignment $text "web_search"
    $curCatalogLegacy = ($curCatalog.Present -and (Test-IsLegacyManagedCatalogRaw ([string]$curCatalog.Raw)))
    $origCatalogLegacy = (([string]$managed.CatalogOriginalRaw) -and (Test-IsLegacyManagedCatalogRaw ([string]$managed.CatalogOriginalRaw)))
    $projRaw = Get-LiteGatewayQuotedRaw (Get-LiteGatewayCatalogPath)
    $legacyProjRaw = Get-LiteGatewayQuotedRaw (Get-LiteGatewayLegacyCatalogPath)
    $curCatalogProjection = ($curCatalog.Present -and (([string]$curCatalog.Raw -eq $projRaw) -or ([string]$curCatalog.Raw -eq $legacyProjRaw)))
    if ($curCatalog.Present -and (-not $curCatalogLegacy) -and (-not $curCatalogProjection) -and
        ([string]$curCatalog.Raw -ne [string]$managed.CatalogOriginalRaw) -and
        ([string]$managed.CatalogManagedRaw -or $origCatalogLegacy)) {
        throw "config.toml 的 model_catalog_json 已被外部修改，停止切回官方"
    }
    if ($managed.WebSearchManagedRaw -and $curWeb.Present -and [string]$curWeb.Raw -ne [string]$managed.WebSearchOriginalRaw -and [string]$curWeb.Raw -ne [string]$managed.WebSearchManagedRaw) {
        throw "config.toml 的 web_search 已被外部修改，停止切回官方"
    }
    $secOwn = Test-LiteGatewaySectionOwnership $text $managed $localToken
    $new = $text
    $new = Set-LiteGatewayTopLevelRaw $new "model_provider" '"openai"'
    if ($model) {
        $new = Set-LiteGatewayTopLevelRaw $new "model" (Get-LiteGatewayQuotedRaw $model)
    } else {
        $new = Remove-LiteGatewayTopLevelKey $new "model"
    }
    if ($curCatalogLegacy -or $origCatalogLegacy) {
        # 旧版 <codexRoot>\models.json 覆盖不再还原，交还 Codex 原生自动更新。
        $new = Remove-LiteGatewayTopLevelKey $new "model_catalog_json"
        $managed.CatalogOriginalPresent = $false
        $managed.CatalogOriginalRaw = ""
    } elseif ($managed.CatalogManagedRaw -or $curCatalogProjection) {
        if ($managed.CatalogOriginalPresent) {
            $new = Set-LiteGatewayTopLevelRaw $new "model_catalog_json" ([string]$managed.CatalogOriginalRaw)
        } else {
            $new = Remove-LiteGatewayTopLevelKey $new "model_catalog_json"
        }
    }
    if ($managed.WebSearchManagedRaw) {
        if ($managed.WebSearchOriginalPresent) {
            $new = Set-LiteGatewayTopLevelRaw $new "web_search" ([string]$managed.WebSearchOriginalRaw)
        } else {
            $new = Remove-LiteGatewayTopLevelKey $new "web_search"
        }
    }
    if ([bool]$secOwn.NewPresent) {
        $new = Remove-ProviderSectionText $new (Get-LiteGatewayProviderId)
    }
    if ([bool]$secOwn.LegacyPresent) {
        $new = Remove-ProviderSectionText $new (Get-LiteGatewayLegacyProviderId)
    }
    $managed.CatalogManagedRaw = ""
    $managed.WebSearchManagedRaw = ""
    $managed.GatewaySectionManaged = $false
    $managed.GatewaySectionHash = ""
    return $new
}



# ---------------- 发布前备份、回滚清单与旧入口迁移 ----------------

function Get-LiteGatewayRollbackDir {
    return (Join-Path (Get-LiteGatewayDir) "rollback")
}

function Get-LiteGatewayPreReleaseBackupPath {
    return (Join-Path (Get-LiteGatewayRollbackDir) "backup.json")
}

function Get-LiteGatewayRollbackManifestPath {
    return (Join-Path $script:codexRoot ".tray-swopway-rollback.json")
}

function Get-LiteGatewayFileDigest([string]$path) {
    if (-not $path -or -not (Test-Path -LiteralPath $path)) { return "" }
    try {
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try {
            $bytes = [IO.File]::ReadAllBytes($path)
            return (([BitConverter]::ToString($sha.ComputeHash($bytes))).Replace("-", "")).ToLowerInvariant()
        } finally { $sha.Dispose() }
    } catch { return "" }
}

function Get-LiteGatewayBackupFileNames {
    return @("config.toml", "models.json", ".tray-providers.json", ".tray-last-model.json")
}

function New-LiteGatewayPreReleaseBackup {
    $backupPath = Get-LiteGatewayPreReleaseBackupPath
    if (Test-Path -LiteralPath $backupPath) { return @{ Ok = $true; Created = $false; Path = $backupPath } }
    $dir = Get-LiteGatewayRollbackDir
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    $files = [ordered]@{}
    foreach ($name in @(Get-LiteGatewayBackupFileNames)) {
        $path = Join-Path $script:codexRoot $name
        $entry = [ordered]@{ existed = $false; protected = ""; sha256 = "" }
        if (Test-Path -LiteralPath $path) {
            $text = [IO.File]::ReadAllText($path)
            $entry.existed = $true
            $entry.protected = Protect-LiteGatewaySecret $text
            $entry.sha256 = Get-LiteGatewayFileDigest $path
        }
        $files[$name] = $entry
    }
    $doc = [ordered]@{
        version = 1
        product = "SwopWay"
        createdAt = (Get-Date).ToString("o")
        files = $files
        legacyEntries = @()
    }
    Write-TextAtomicFile $backupPath (ConvertTo-JsonPrettyText $doc) "rollback-backup"
    try { Set-LiteGatewayUserOnlyAclSafe $backupPath } catch { }
    return @{ Ok = $true; Created = $true; Path = $backupPath }
}

function Set-JsonObjProp($obj, [string]$name, $value) {
    if ($null -eq $obj) { return }
    if ($obj -is [System.Collections.IDictionary]) { $obj[$name] = $value; return }
    $obj | Add-Member -NotePropertyName $name -NotePropertyValue $value -Force
}

function Get-LiteGatewayRollbackManifest {
    $path = Get-LiteGatewayRollbackManifestPath
    if (-not (Test-Path -LiteralPath $path)) {
        return [ordered]@{ version = 1; managedFiles = [ordered]@{}; legacyEntries = @(); updatedAt = ""; rolledBack = $false }
    }
    try {
        $doc = ConvertFrom-JsonSafe ([IO.File]::ReadAllText($path))
        if (-not $doc) { throw "无法解析" }
        return $doc
    } catch {
        return [ordered]@{ version = 1; managedFiles = [ordered]@{}; legacyEntries = @(); updatedAt = ""; rolledBack = $false }
    }
}

function Save-LiteGatewayRollbackManifest($manifest) {
    Set-JsonObjProp $manifest "updatedAt" ((Get-Date).ToString("o"))
    Write-TextAtomicFile (Get-LiteGatewayRollbackManifestPath) (ConvertTo-JsonPrettyText $manifest) "rollback-manifest"
}

function Update-LiteGatewayRollbackManifest {
    if (-not (Test-Path -LiteralPath (Get-LiteGatewayPreReleaseBackupPath))) { return }
    $m = Get-LiteGatewayRollbackManifest
    $managed = [ordered]@{}
    $paths = [ordered]@{
        "config.toml" = $cfg
        "models.json" = $catalog
        ".tray-providers.json" = [string]$script:providersFile
        "swopway-models.json" = (Get-LiteGatewayCatalogPath)
        "swopway-common.json" = (Get-LiteGatewayManagedPath)
        "swopway/secure.json" = (Get-LiteGatewaySecurePath)
        "swopway/active.json" = (Get-LiteGatewayActivePath)
        "swopway/runtime.json" = (Get-LiteGatewayRuntimePath)
    }
    foreach ($name in @($paths.Keys)) {
        $p = [string]$paths[$name]
        if (-not $p) { continue }
        $managed[$name] = [ordered]@{ path = $p; sha256 = (Get-LiteGatewayFileDigest $p) }
    }
    Set-JsonObjProp $m "managedFiles" $managed
    try { Save-LiteGatewayRollbackManifest $m } catch { }
}

function Restore-LiteGatewayBackupItemCore($backup, [string]$name, $manifest, [switch]$Force) {
    $item = $null
    $files = Get-ObjProp $backup "files"
    if ($files) { $item = Get-ObjProp $files $name }
    if (-not $item) { return @{ Ok = $false; Name = $name; Reason = "备份中没有该项" } }
    $target = Join-Path $script:codexRoot $name
    $managedFiles = Get-ObjProp $manifest "managedFiles"
    if (-not $Force -and $managedFiles) {
        $expected = Get-ObjProp $managedFiles $name
        if ($expected) {
            $expectedHash = [string](Get-ObjProp $expected "sha256")
            $currentHash = Get-LiteGatewayFileDigest $target
            if ($expectedHash -and $currentHash -ne $expectedHash) {
                return @{ Ok = $false; Name = $name; Reason = "文件已被后续修改，未自动覆盖" }
            }
        }
    }
    try {
        $existed = [bool](Get-ObjProp $item "existed")
        if ($existed) {
            $protected = [string](Get-ObjProp $item "protected")
            if (-not $protected) { return @{ Ok = $false; Name = $name; Reason = "备份缺少受保护内容" } }
            $text = Unprotect-LiteGatewaySecret $protected
            $dir = [IO.Path]::GetDirectoryName($target)
            if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
            Write-TextAtomicFile $target $text "rollback-restore"
        } else {
            if (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Force -ErrorAction Stop }
        }
        return @{ Ok = $true; Name = $name; Reason = "" }
    } catch {
        return @{ Ok = $false; Name = $name; Reason = "恢复失败" }
    }
}

function Restore-LiteGatewayBackupItem([string]$name, [switch]$Force) {
    $bp = Get-LiteGatewayPreReleaseBackupPath
    if (-not (Test-Path -LiteralPath $bp)) { return @{ Ok = $false; Name = $name; Reason = "没有发布前备份" } }
    $backup = ConvertFrom-JsonSafe ([IO.File]::ReadAllText($bp))
    $manifest = Get-LiteGatewayRollbackManifest
    return Restore-LiteGatewayBackupItemCore $backup $name $manifest -Force:$Force
}

# 回滚：先在托盘里停止写入并确认 Codex 已退出；核对受管文件摘要，不覆盖后续被手工修改的文件；
# 停在客户端不再连接本机端点后再停止网关；只恢复受管配置，绝不触碰 auth.json。
function Invoke-LiteGatewayRollback {
    $bp = Get-LiteGatewayPreReleaseBackupPath
    if (-not (Test-Path -LiteralPath $bp)) { return @{ Ok = $false; Reason = "没有发布前备份"; Restored = @(); Skipped = @() } }
    if (Test-ClientRunning) { return @{ Ok = $false; Reason = "请先退出 Codex 再回滚"; Restored = @(); Skipped = @() } }
    try {
        $stop = Stop-LiteGatewayService
        if (-not [bool]$stop.Ok) { return @{ Ok = $false; Reason = [string]$stop.Error; Restored = @(); Skipped = @() } }
    } catch { }
    $backup = ConvertFrom-JsonSafe ([IO.File]::ReadAllText($bp))
    $manifest = Get-LiteGatewayRollbackManifest
    $restored = New-Object System.Collections.ArrayList
    $skipped = New-Object System.Collections.ArrayList
    foreach ($name in @("config.toml", "models.json", ".tray-providers.json", ".tray-last-model.json")) {
        $r = Restore-LiteGatewayBackupItemCore $backup $name $manifest
        if ([bool]$r.Ok) { [void]$restored.Add($name) } else { [void]$skipped.Add(@{ Name = $name; Reason = [string]$r.Reason }) }
    }
    foreach ($name in @("swopway-models.json", "swopway-common.json")) {
        try {
            $target = Join-Path $script:codexRoot $name
            $mf = Get-ObjProp $manifest "managedFiles"
            $expected = if ($mf) { Get-ObjProp $mf $name } else { $null }
            if ($expected -and (Get-ObjProp $expected "sha256") -and (Get-LiteGatewayFileDigest $target) -ne [string](Get-ObjProp $expected "sha256")) {
                [void]$skipped.Add(@{ Name = $name; Reason = "文件已被后续修改，未自动覆盖" })
                continue
            }
            if (Test-Path -LiteralPath $target) { Remove-Item -LiteralPath $target -Force -ErrorAction Stop; [void]$restored.Add($name) }
        } catch { [void]$skipped.Add(@{ Name = $name; Reason = "清理失败" }) }
    }
    Set-JsonObjProp $manifest "rolledBack" $true
    try { Save-LiteGatewayRollbackManifest $manifest } catch { }
    return @{ Ok = ($skipped.Count -eq 0); Reason = $(if ($skipped.Count -eq 0) { "" } else { "部分文件未恢复" }); Restored = $restored.ToArray(); Skipped = $skipped.ToArray() }
}

function Get-LegacyEntryRoots {
    if ($script:testHooks -and $script:testHooks.LegacyEntryRoots) { return $script:testHooks.LegacyEntryRoots }
    return @{
        Programs = [Environment]::GetFolderPath("Programs")
        Startup = [Environment]::GetFolderPath("Startup")
        RunKey = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run"
        StartupApprovedFolder = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\StartupFolder"
        StartupApprovedRun = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run"
    }
}

function Get-LiteGatewayCurrentReleaseExe {
    if ($script:testHooks -and $script:testHooks.CurrentReleaseExe) { return [string]$script:testHooks.CurrentReleaseExe }
    try {
        $self = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        if ($self -and ([IO.Path]::GetFileName($self) -ieq "LiteGatewayForCodex.exe") -and (Test-Path -LiteralPath $self)) {
            return [IO.Path]::GetFullPath($self)
        }
    } catch { }
    $roots = New-Object System.Collections.ArrayList
    if ($script:appDir) {
        [void]$roots.Add((Split-Path $script:appDir -Parent))
        [void]$roots.Add($script:appDir)
    }
    if ($PSScriptRoot) { [void]$roots.Add((Split-Path $PSScriptRoot -Parent)) }
    foreach ($r in $roots) {
        if (-not $r) { continue }
        $cand = Join-Path $r "dist\LiteGatewayForCodex.exe"
        if (Test-Path -LiteralPath $cand) { return [IO.Path]::GetFullPath($cand) }
    }
    return ""
}

function Normalize-LegacyPathSafe([string]$p) {
    if ([string]::IsNullOrWhiteSpace($p)) { return "" }
    $s = $p.Trim().Trim('"')
    try { return [IO.Path]::GetFullPath($s).TrimEnd('\') } catch { return $s }
}

function Test-IsOurProjectExe([string]$exePath, [string]$currentReleaseExe = "") {
    $norm = Normalize-LegacyPathSafe $exePath
    if (-not $norm) { return $false }
    $name = [IO.Path]::GetFileName($norm)
    if ($name -ine "ModelProviderSwitchForCodex.exe" -and $name -ine "LiteGatewayForCodex.exe") { return $false }
    if ($currentReleaseExe) {
        $relNorm = Normalize-LegacyPathSafe $currentReleaseExe
        if ($norm -ieq $relNorm) { return $true }
        $relDir = [IO.Path]::GetDirectoryName($relNorm)
        if (([IO.Path]::GetDirectoryName($norm)) -ieq $relDir) { return $true }
    }
    $dir = [IO.Path]::GetDirectoryName($norm)
    if (-not $dir) { return $false }
    if ([IO.Path]::GetFileName($dir) -ine "dist") { return $false }
    $proj = [IO.Path]::GetFileName(([IO.Path]::GetDirectoryName($dir)))
    return ($proj -ieq "Model Provider Switch for Codex" -or $proj -ieq "Lite Gateway for Codex")
}

function Split-RunCommandExeAndArgs([string]$cmd) {
    $s = ([string]$cmd).Trim()
    if (-not $s) { return @{ Exe = ""; Args = ""; Quoted = $false } }
    if ($s.StartsWith('"')) {
        $end = $s.IndexOf('"', 1)
        if ($end -gt 1) {
            return @{ Exe = $s.Substring(1, $end - 1); Args = $s.Substring($end + 1).TrimStart(); Quoted = $true }
        }
    }
    $sp = $s.IndexOf(' ')
    if ($sp -gt 0) {
        return @{ Exe = $s.Substring(0, $sp); Args = $s.Substring($sp + 1).TrimStart(); Quoted = $false }
    }
    return @{ Exe = $s; Args = ""; Quoted = $false }
}

function Get-LegacyEntryCandidates {
    $out = New-Object System.Collections.ArrayList
    $roots = Get-LegacyEntryRoots
    $targetExe = Get-LiteGatewayCurrentReleaseExe
    $targetExeNorm = Normalize-LegacyPathSafe $targetExe
    $targetDistNorm = if ($targetExeNorm) { Normalize-LegacyPathSafe ([IO.Path]::GetDirectoryName($targetExeNorm)) } else { "" }
    $seen = @{}
    $scanDirs = @(
        @{ Kind = "ProgramsShortcut"; Dir = [string]$roots.Programs },
        @{ Kind = "StartupShortcut";  Dir = [string]$roots.Startup }
    )
    try { $wsh = New-Object -ComObject WScript.Shell } catch { $wsh = $null }
    if ($wsh) {
        foreach ($sd in $scanDirs) {
            $dir = $sd.Dir
            if (-not $dir -or -not (Test-Path -LiteralPath $dir)) { continue }
            foreach ($f in @(Get-ChildItem -LiteralPath $dir -Filter "*.lnk" -ErrorAction SilentlyContinue)) {
                $fullKey = (Normalize-LegacyPathSafe $f.FullName).ToLowerInvariant()
                if ($seen.ContainsKey($fullKey)) { continue }
                $seen[$fullKey] = $true
                try {
                    $sc = $wsh.CreateShortcut($f.FullName)
                    $scTarget = [string]$sc.TargetPath
                    if (-not (Test-IsOurProjectExe $scTarget $targetExe)) { continue }
                    $scTargetNorm = Normalize-LegacyPathSafe $scTarget
                    $scWorkNorm = Normalize-LegacyPathSafe ([string]$sc.WorkingDirectory)
                    $scArgs = [string]$sc.Arguments
                    $iconRaw = [string]$sc.IconLocation
                    $iconPath = $iconRaw
                    $iconIdx = "0"
                    if ($iconRaw -match '^(.*),\s*(-?\d+)\s*$') { $iconPath = $Matches[1]; $iconIdx = $Matches[2] }
                    $iconNorm = Normalize-LegacyPathSafe $iconPath
                    $alreadyMigrated = $false
                    if ($targetExeNorm -and
                        ([IO.Path]::GetFileName($f.FullName) -ieq "Lite Gateway for Codex.lnk") -and
                        ($scTargetNorm -ieq $targetExeNorm) -and
                        ($scWorkNorm -ieq $targetDistNorm) -and
                        ($iconNorm -ieq $targetExeNorm) -and
                        ($iconIdx -eq "0") -and
                        ($scArgs -notmatch 'Model Provider Switch for Codex')) {
                        $alreadyMigrated = $true
                    }
                    if (-not $alreadyMigrated) {
                        [void]$out.Add(@{
                            Kind = [string]$sd.Kind
                            Path = $f.FullName
                            TargetPath = $scTarget
                            Arguments = $scArgs
                            WorkingDirectory = [string]$sc.WorkingDirectory
                            IconLocation = $iconRaw
                        })
                    }
                } catch { }
            }
        }
    }
    try {
        $runKey = [string]$roots.RunKey
        if ($runKey -and (Test-Path -LiteralPath $runKey)) {
            $props = Get-ItemProperty -LiteralPath $runKey
            foreach ($p in $props.PSObject.Properties) {
                if ($p.Name -like "PS*") { continue }
                $v = [string]$p.Value
                $parsed = Split-RunCommandExeAndArgs $v
                if (-not (Test-IsOurProjectExe $parsed.Exe $targetExe)) { continue }
                $cmdExeNorm = Normalize-LegacyPathSafe $parsed.Exe
                if ($targetExeNorm -and ($cmdExeNorm -ieq $targetExeNorm) -and ($parsed.Args -notmatch 'Model Provider Switch for Codex')) {
                    continue
                }
                [void]$out.Add(@{ Kind = "RunValue"; Name = [string]$p.Name; Command = $v; TargetPath = $parsed.Exe; Arguments = $parsed.Args })
            }
        }
    } catch { }
    return $out.ToArray()
}

function Invoke-LegacyEntryMigration([bool]$Confirmed) {
    $entries = @(Get-LegacyEntryCandidates)
    if ($entries.Count -eq 0) { return @{ Ok = $true; Migrated = @(); Skipped = @(); HasLegacy = $false } }
    $manifest = Get-LiteGatewayRollbackManifest
    Set-JsonObjProp $manifest "legacyEntries" $entries
    if (-not (Get-ObjProp $manifest "managedFiles")) { Set-JsonObjProp $manifest "managedFiles" ([ordered]@{}) }
    try { Save-LiteGatewayRollbackManifest $manifest } catch { }
    if (-not $Confirmed) { return @{ Ok = $true; Migrated = @(); Skipped = $entries; HasLegacy = $true } }
    $targetExe = Get-LiteGatewayCurrentReleaseExe
    if (-not $targetExe -or -not (Test-Path -LiteralPath $targetExe)) {
        return @{ Ok = $false; Migrated = @(); Skipped = $entries; HasLegacy = $true }
    }
    $targetDist = [IO.Path]::GetDirectoryName($targetExe)
    $targetRoot = [IO.Path]::GetDirectoryName($targetDist)
    $roots = Get-LegacyEntryRoots
    $migrated = New-Object System.Collections.ArrayList
    $skipped = New-Object System.Collections.ArrayList
    foreach ($e in $entries) {
        try {
            if ($e.Kind -eq "StartupShortcut" -or $e.Kind -eq "ProgramsShortcut") {
                $oldPath = [string]$e.Path
                $dir = [IO.Path]::GetDirectoryName($oldPath)
                $newPath = Join-Path $dir "Lite Gateway for Codex.lnk"
                $wsh = New-Object -ComObject WScript.Shell
                if ((Normalize-LegacyPathSafe $oldPath) -ine (Normalize-LegacyPathSafe $newPath) -and (Test-Path -LiteralPath $newPath)) {
                    $existing = $wsh.CreateShortcut($newPath)
                    if (-not (Test-IsOurProjectExe ([string]$existing.TargetPath) $targetExe)) {
                        [void]$skipped.Add($e); continue
                    }
                }
                $newArgs = [string]$e.Arguments
                if ($newArgs -and $targetRoot) {
                    $oldProjDir = [IO.Path]::GetDirectoryName([IO.Path]::GetDirectoryName((Normalize-LegacyPathSafe ([string]$e.TargetPath))))
                    if ($oldProjDir -and ($oldProjDir -ine $targetRoot)) {
                        $newArgs = $newArgs.Replace($oldProjDir, $targetRoot)
                    }
                }
                $sc = $wsh.CreateShortcut($newPath)
                $sc.TargetPath = $targetExe
                $sc.WorkingDirectory = $targetDist
                $sc.IconLocation = ($targetExe + ",0")
                $sc.Arguments = $newArgs
                $sc.Save()
                # 回读确认目标存在且字段正确后再移除旧快捷方式
                if (-not (Test-Path -LiteralPath $newPath)) { throw "新快捷方式未生成" }
                $rb = $wsh.CreateShortcut($newPath)
                if ((Normalize-LegacyPathSafe ([string]$rb.TargetPath)) -ine (Normalize-LegacyPathSafe $targetExe) -or
                    (Normalize-LegacyPathSafe ([string]$rb.WorkingDirectory)) -ine (Normalize-LegacyPathSafe $targetDist)) {
                    throw "新快捷方式回读校验失败"
                }
                if ($e.Kind -eq "StartupShortcut" -and (Normalize-LegacyPathSafe $oldPath) -ine (Normalize-LegacyPathSafe $newPath)) {
                    $saKey = [string]$roots.StartupApprovedFolder
                    if ($saKey -and (Test-Path -LiteralPath $saKey)) {
                        $oldLeaf = [IO.Path]::GetFileName($oldPath)
                        $newLeaf = [IO.Path]::GetFileName($newPath)
                        try {
                            $saVal = Get-ItemProperty -LiteralPath $saKey -Name $oldLeaf -ErrorAction Stop
                            $bytes = $saVal.$oldLeaf
                            if ($null -ne $bytes) {
                                Set-ItemProperty -LiteralPath $saKey -Name $newLeaf -Value $bytes -ErrorAction Stop
                                Remove-ItemProperty -LiteralPath $saKey -Name $oldLeaf -ErrorAction SilentlyContinue
                            }
                        } catch { }
                    }
                }
                if ((Normalize-LegacyPathSafe $oldPath) -ine (Normalize-LegacyPathSafe $newPath) -and (Test-Path -LiteralPath $oldPath)) {
                    Remove-Item -LiteralPath $oldPath -Force -ErrorAction Stop
                }
                [void]$migrated.Add(@{ Kind = $e.Kind; OldPath = $oldPath; NewPath = $newPath; OldTarget = [string]$e.TargetPath; NewTarget = $targetExe })
            } elseif ($e.Kind -eq "RunValue") {
                $parsed = Split-RunCommandExeAndArgs ([string]$e.Command)
                $newArgs = [string]$parsed.Args
                if ($newArgs -and $targetRoot) {
                    $oldProjDir = [IO.Path]::GetDirectoryName([IO.Path]::GetDirectoryName((Normalize-LegacyPathSafe $parsed.Exe)))
                    if ($oldProjDir -and ($oldProjDir -ine $targetRoot)) {
                        $newArgs = $newArgs.Replace($oldProjDir, $targetRoot)
                    }
                }
                $newCmd = '"' + $targetExe + '"'
                if ($newArgs) { $newCmd = $newCmd + " " + $newArgs }
                Set-ItemProperty -LiteralPath ([string]$roots.RunKey) -Name ([string]$e.Name) -Value $newCmd
                [void]$migrated.Add(@{ Kind = $e.Kind; Name = $e.Name; OldCommand = [string]$e.Command; NewCommand = $newCmd })
            }
        } catch { [void]$skipped.Add($e) }
    }
    if ($migrated.Count -gt 0) {
        Set-JsonObjProp $manifest "legacyEntries" $entries
        if ($manifest -is [System.Collections.IDictionary]) { $manifest["migratedEntries"] = $migrated.ToArray() }
        else { $manifest | Add-Member -NotePropertyName migratedEntries -NotePropertyValue $migrated.ToArray() -Force }
        try { Save-LiteGatewayRollbackManifest $manifest } catch { }
    }
    return @{ Ok = ($skipped.Count -eq 0); Migrated = $migrated.ToArray(); Skipped = $skipped.ToArray(); HasLegacy = $true }
}

# ---------------- 网关进程、控制管道握手与生命周期 ----------------

function Get-LiteGatewayExpectedVersion { return "0.2.0" }

function Get-LiteGatewayCurrentUserSid {
    try { return [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value }
    catch { return "" }
}

function Get-LiteGatewayExpectedPipeName([string]$stateDir, [int]$port = 4200) {
    $norm = ""
    try { $norm = [IO.Path]::GetFullPath($stateDir).TrimEnd('\').ToLowerInvariant() } catch { $norm = ([string]$stateDir).ToLowerInvariant() }
    $hash = (Get-TextSha256 ($norm + "|" + [string]$port)).ToLowerInvariant()
    return ("swopway-ctrl-" + $hash.Substring(0, 16))
}

function Ensure-LiteGatewayProcessNative {
    if ("LiteGatewayProcessNative" -as [type]) { return }
    Add-Type -TypeDefinition @"
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;

public static class LiteGatewayProcessNative
{
    private const int AF_INET = 2;
    private const int TCP_TABLE_OWNER_PID_LISTENER = 3;
    private const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
    private const uint TOKEN_QUERY = 0x0008;
    private const int TokenUser = 1;

    [DllImport("iphlpapi.dll", SetLastError = true)]
    private static extern uint GetExtendedTcpTable(IntPtr pTcpTable, ref int pdwSize, bool bOrder, int ulAf, int TableClass, uint Reserved);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, int dwProcessId);

    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern bool QueryFullProcessImageNameW(IntPtr hProcess, uint dwFlags, StringBuilder lpExeName, ref int lpdwSize);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool OpenProcessToken(IntPtr ProcessHandle, uint DesiredAccess, out IntPtr TokenHandle);

    [DllImport("advapi32.dll", SetLastError = true)]
    private static extern bool GetTokenInformation(IntPtr TokenHandle, int TokenInformationClass, IntPtr TokenInformation, int TokenInformationLength, out int ReturnLength);

    [StructLayout(LayoutKind.Sequential)]
    private struct MIB_TCPROW_OWNER_PID
    {
        public uint state;
        public uint localAddr;
        public uint localPort;
        public uint remoteAddr;
        public uint remotePort;
        public uint owningPid;
    }

    public static int[] GetListeningPids(int port)
    {
        int size = 0;
        GetExtendedTcpTable(IntPtr.Zero, ref size, true, AF_INET, TCP_TABLE_OWNER_PID_LISTENER, 0);
        if (size <= 0) return new int[0];
        IntPtr buffer = Marshal.AllocHGlobal(size);
        try
        {
            uint ret = GetExtendedTcpTable(buffer, ref size, true, AF_INET, TCP_TABLE_OWNER_PID_LISTENER, 0);
            if (ret != 0) return new int[0];
            int count = Marshal.ReadInt32(buffer);
            IntPtr rowPtr = IntPtr.Add(buffer, 4);
            int rowSize = Marshal.SizeOf(typeof(MIB_TCPROW_OWNER_PID));
            var pids = new List<int>();
            for (int i = 0; i < count; i++)
            {
                MIB_TCPROW_OWNER_PID row = (MIB_TCPROW_OWNER_PID)Marshal.PtrToStructure(rowPtr, typeof(MIB_TCPROW_OWNER_PID));
                int p = (int)(((row.localPort & 0xFF) << 8) | ((row.localPort >> 8) & 0xFF));
                // 0.0.0.0 or 127.0.0.1 (0x0100007F in little-endian)
                if (row.state == 2 && p == port && (row.localAddr == 0 || row.localAddr == 0x0100007Fu))
                {
                    int pid = unchecked((int)row.owningPid);
                    if (!pids.Contains(pid)) pids.Add(pid);
                }
                rowPtr = IntPtr.Add(rowPtr, rowSize);
            }
            return pids.ToArray();
        }
        finally
        {
            Marshal.FreeHGlobal(buffer);
        }
    }

    public static string GetProcessImagePath(int pid)
    {
        IntPtr hProc = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (hProc == IntPtr.Zero) return "";
        try
        {
            var sb = new StringBuilder(1024);
            int len = sb.Capacity;
            if (!QueryFullProcessImageNameW(hProc, 0, sb, ref len)) return "";
            return sb.ToString();
        }
        finally
        {
            CloseHandle(hProc);
        }
    }

    public static string GetProcessUserSid(int pid)
    {
        IntPtr hProc = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (hProc == IntPtr.Zero) return "";
        try
        {
            IntPtr hTok;
            if (!OpenProcessToken(hProc, TOKEN_QUERY, out hTok)) return "";
            try
            {
                int needed = 0;
                GetTokenInformation(hTok, TokenUser, IntPtr.Zero, 0, out needed);
                if (needed <= 0) return "";
                IntPtr buf = Marshal.AllocHGlobal(needed);
                try
                {
                    if (!GetTokenInformation(hTok, TokenUser, buf, needed, out needed)) return "";
                    IntPtr sidPtr = Marshal.ReadIntPtr(buf);
                    if (sidPtr == IntPtr.Zero) return "";
                    return new SecurityIdentifier(sidPtr).Value;
                }
                finally
                {
                    Marshal.FreeHGlobal(buf);
                }
            }
            finally
            {
                CloseHandle(hTok);
            }
        }
        finally
        {
            CloseHandle(hProc);
        }
    }
}
"@
}

function Get-LiteGatewayListeningPids([int]$port = 4200) {
    if ($script:testHooks -and $script:testHooks.GatewayListeningPids) {
        return @(& $script:testHooks.GatewayListeningPids $port)
    }
    try {
        Ensure-LiteGatewayProcessNative
        return @([LiteGatewayProcessNative]::GetListeningPids($port))
    } catch {
        return @()
    }
}

function Get-LiteGatewayOsProcessInfo([int]$procId) {
    if ($script:testHooks -and $script:testHooks.GatewayProcessInfo) {
        return & $script:testHooks.GatewayProcessInfo $procId
    }
    $out = @{ Exists = $false; Pid = $procId; ProcessName = ""; StartTicks = ""; ExePath = ""; UserSid = ""; Process = $null }
    if ($procId -le 0) { return $out }
    try {
        $proc = Get-Process -Id $procId -ErrorAction Stop
        $out.Exists = $true
        $out.Process = $proc
        $out.ProcessName = [string]$proc.ProcessName
        try { $out.StartTicks = [string]$proc.StartTime.ToUniversalTime().Ticks } catch { $out.StartTicks = "" }
        Ensure-LiteGatewayProcessNative
        $out.ExePath = [string][LiteGatewayProcessNative]::GetProcessImagePath($procId)
        $out.UserSid = [string][LiteGatewayProcessNative]::GetProcessUserSid($procId)
    } catch { }
    return $out
}

function Invoke-LiteGatewayControlPipeHandshake([string]$pipeName) {
    if ($script:testHooks -and $script:testHooks.GatewayPipeHandshake) {
        return & $script:testHooks.GatewayPipeHandshake $pipeName
    }
    $out = @{ Ok = $false; Error = "控制管道不可达"; Pid = 0; StartTicks = ""; ExePath = ""; UserSid = ""; Version = ""; InstanceId = ""; Generation = 0; Port = 0; Ready = $false; Preflight = $false }
    if ([string]::IsNullOrWhiteSpace($pipeName)) { return $out }
    $nonce = New-LiteGatewaySecretToken
    $pipe = $null
    try {
        Add-Type -AssemblyName System.Core -ErrorAction SilentlyContinue
        $pipe = New-Object System.IO.Pipes.NamedPipeClientStream(".", $pipeName, [System.IO.Pipes.PipeDirection]::InOut, [System.IO.Pipes.PipeOptions]::None, [System.Security.Principal.TokenImpersonationLevel]::Identification)
        $pipe.Connect(1500)
        $meSid = Get-LiteGatewayCurrentUserSid
        $ownerSid = ""
        try { $ownerSid = $pipe.GetAccessControl().GetOwner([System.Security.Principal.SecurityIdentifier]).Value } catch { $ownerSid = "" }
        if ($meSid -and $ownerSid -and (-not (Test-StrEq $ownerSid $meSid))) {
            $out.Error = "控制管道所有权与当前用户不符"
            return $out
        }
        $reqLine = (ConvertTo-Json ([ordered]@{ op = "handshake"; nonce = $nonce }) -Compress) + "`n"
        $bytes = [Text.Encoding]::UTF8.GetBytes($reqLine)
        $pipe.Write($bytes, 0, $bytes.Length)
        $pipe.Flush()
        $sr = New-Object IO.StreamReader($pipe, [Text.Encoding]::UTF8, $false, 4096, $true)
        try { $respLine = $sr.ReadLine() } finally { $sr.Dispose() }
        if ([string]::IsNullOrWhiteSpace($respLine)) { $out.Error = "控制管道握手无响应"; return $out }
        $doc = ConvertFrom-JsonSafe $respLine
        if (-not $doc -or [bool](Get-ObjProp $doc "ok") -ne $true) { $out.Error = "控制管道握手被拒绝"; return $out }
        if (-not (Test-StrEq ([string](Get-ObjProp $doc "nonce")) $nonce)) { $out.Error = "控制管道握手随机数不匹配"; return $out }
        $out.Ok = $true
        $out.Error = ""
        $out.Pid = [int](Get-ObjProp $doc "pid")
        $out.StartTicks = [string](Get-ObjProp $doc "startTicks")
        $out.ExePath = [string](Get-ObjProp $doc "exePath")
        $out.UserSid = [string](Get-ObjProp $doc "userSid")
        $out.Version = [string](Get-ObjProp $doc "version")
        $out.InstanceId = [string](Get-ObjProp $doc "instanceId")
        $out.Generation = [int](Get-ObjProp $doc "generation")
        $out.Port = [int](Get-ObjProp $doc "port")
        $out.Ready = [bool](Get-ObjProp $doc "ready")
        $out.Preflight = [bool](Get-ObjProp $doc "preflight")
    } catch {
        $out.Error = "控制管道连接失败"
    } finally {
        if ($pipe) { try { $pipe.Dispose() } catch { } }
    }
    return $out
}

function Invoke-LiteGatewayHttp([string]$method, [string]$url, [string]$token, [string]$bodyText = "") {
    $res = @{ Ok = $false; Status = 0; Body = ""; Error = "" }
    try {
        $req = [Net.HttpWebRequest]::Create($url)
        $req.Method = $method
        $req.Proxy = $null
        $req.Timeout = 5000
        $req.ReadWriteTimeout = 5000
        $req.AllowAutoRedirect = $false
        if ($token) { $req.Headers.Add("Authorization", "Bearer " + $token) }
        if ($null -ne $bodyText -and $bodyText -ne "") {
            $req.ContentType = "application/json"
            $bytes = [Text.Encoding]::UTF8.GetBytes($bodyText)
            $req.ContentLength = $bytes.Length
            $stream = $req.GetRequestStream()
            try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }
        }
        $resp = $null
        try {
            $resp = $req.GetResponse()
            $res.Status = [int]([Net.HttpWebResponse]$resp).StatusCode
            $rs = $resp.GetResponseStream()
            try {
                $reader = New-Object IO.StreamReader($rs, [Text.Encoding]::UTF8)
                $res.Body = $reader.ReadToEnd()
                $reader.Dispose()
            } finally { if ($rs) { $rs.Dispose() } }
            $res.Ok = ($res.Status -ge 200 -and $res.Status -lt 300)
        } catch [Net.WebException] {
            $we = $_.Exception
            if ($we.Response) {
                $resp = $we.Response
                $res.Status = [int]([Net.HttpWebResponse]$resp).StatusCode
                try {
                    $rs = $resp.GetResponseStream()
                    $reader = New-Object IO.StreamReader($rs, [Text.Encoding]::UTF8)
                    $res.Body = $reader.ReadToEnd()
                    $reader.Dispose()
                } catch { }
            } else {
                $res.Error = "无法连接本机网关"
            }
        } finally {
            if ($resp) { try { $resp.Dispose() } catch { } }
        }
    } catch {
        $res.Error = "本机网关请求失败"
    }
    return $res
}

function ConvertFrom-LiteGatewayResponseJson([string]$text) {
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    try { return (ConvertFrom-Json $text) } catch { return $null }
}

function Get-LiteGatewayRuntimeInfo {
    if ($script:testHooks -and $script:testHooks.GatewayRuntime) { return & $script:testHooks.GatewayRuntime }
    $p = Get-LiteGatewayRuntimePath
    $out = @{ Exists = $false; Valid = $false; Pid = 0; StartTicks = ""; ExePath = ""; UserSid = ""; Version = ""; InstanceId = ""; Generation = 0; Port = 0; PipeName = ""; Preflight = $false; Ready = $false; Process = $null }
    if (-not (Test-Path -LiteralPath $p)) { return $out }
    $out.Exists = $true
    try {
        $doc = ConvertFrom-JsonSafe ([IO.File]::ReadAllText($p))
        if (-not $doc) { return $out }
        $out.Pid = [int](Get-ObjProp $doc "pid")
        $out.StartTicks = [string](Get-ObjProp $doc "startTicks")
        $out.ExePath = [string](Get-ObjProp $doc "exePath")
        $out.UserSid = [string](Get-ObjProp $doc "userSid")
        $out.Version = [string](Get-ObjProp $doc "version")
        $out.InstanceId = [string](Get-ObjProp $doc "instanceId")
        $out.Generation = [int](Get-ObjProp $doc "generation")
        $out.Port = [int](Get-ObjProp $doc "port")
        $out.PipeName = [string](Get-ObjProp $doc "pipeName")
        $out.Preflight = [bool](Get-ObjProp $doc "preflight")
        $out.Ready = [bool](Get-ObjProp $doc "ready")
    } catch { return $out }
    if ($out.Pid -le 0 -or -not $out.Ready -or [string]::IsNullOrWhiteSpace($out.StartTicks) -or $out.StartTicks -eq "0") { return $out }
    if ([string]::IsNullOrWhiteSpace($out.InstanceId) -or [string]::IsNullOrWhiteSpace($out.ExePath)) { return $out }
    try {
        $info = Get-LiteGatewayOsProcessInfo $out.Pid
        if (-not [bool]$info.Exists) { return $out }
        $pname = ([string]$info.ProcessName).ToLowerInvariant()
        if ($pname -notmatch '^(python|pythonw|swopway-gateway|lite-gateway|gateway)$') { return $out }
        if (-not (Test-StrEq ([string]$info.StartTicks) ([string]$out.StartTicks))) { return $out }
        $meSid = Get-LiteGatewayCurrentUserSid
        if ($meSid -and ([string]$info.UserSid) -and (-not (Test-StrEq ([string]$info.UserSid) $meSid))) { return $out }
        if ($out.UserSid -and $info.UserSid -and (-not (Test-StrEq ([string]$out.UserSid) ([string]$info.UserSid)))) { return $out }
        if ((Normalize-LegacyPathSafe $info.ExePath) -ine (Normalize-LegacyPathSafe $out.ExePath)) { return $out }
        $out.Process = $info.Process
        $out.Valid = $true
    } catch { }
    return $out
}

function Test-LiteGatewayPortFree {
    if ($script:testHooks -and $script:testHooks.GatewayPortFree) { return [bool](& $script:testHooks.GatewayPortFree) }
    $listener = $null
    try {
        $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, (Get-LiteGatewayPort))
        $listener.Start()
        return $true
    } catch { return $false }
    finally { if ($listener) { try { $listener.Stop() } catch { } } }
}

function Test-IsGatewayExecutablePath([string]$exePath, $spec) {
    $norm = Normalize-LegacyPathSafe $exePath
    if (-not $norm) { return $false }
    if ($spec -and [string]$spec.Exe) {
        if ($norm -ieq (Normalize-LegacyPathSafe ([string]$spec.Exe))) { return $true }
    }
    $leaf = [IO.Path]::GetFileName($norm)
    if ($leaf -ieq "swopway-gateway.exe" -or $leaf -ieq "lite-gateway.exe" -or $leaf -ieq "gateway.exe") {
        $parent = [IO.Path]::GetDirectoryName($norm)
        $grand = if ($parent) { [IO.Path]::GetDirectoryName($parent) } else { "" }
        $great = if ($grand) { [IO.Path]::GetDirectoryName($grand) } else { "" }
        if ($grand -and ([IO.Path]::GetFileName($grand) -ieq "gateway") -and $great -and
            (([IO.Path]::GetFileName($great) -ieq "SwopWay") -or ([IO.Path]::GetFileName($great) -ieq "LiteGatewayForCodex") -or ([IO.Path]::GetFileName($great) -ieq "ModelProviderSwitchForCodex"))) {
            return $true
        }
    }
    return $false
}

function Test-LiteGatewayOwnership([int]$port = 0) {
    if ($port -le 0) { $port = Get-LiteGatewayPort }
    # 兼容仅替换 GatewayRuntime 的旧测试替身；一旦存在底层探针即走完整核验。
    $hasLowLevelHooks = ($script:testHooks -and ($script:testHooks.GatewayListeningPids -or $script:testHooks.GatewayPipeHandshake -or $script:testHooks.GatewayProcessInfo))
    $rt = Get-LiteGatewayRuntimeInfo
    if ($script:testHooks -and $script:testHooks.GatewayRuntime -and -not $hasLowLevelHooks) {
        if ([bool]$rt.Valid) {
            $expStub = Get-LiteGatewayCurrentGeneration
            if ([bool]$rt.Preflight) {
                return @{ State = "Preflight"; Runtime = $rt; Handshake = $rt; Reason = "网关处于预检待激活状态"; ExpectedGeneration = $expStub; ActualGeneration = [int]$rt.Generation }
            }
            if ($expStub -gt 0 -and ([int]$rt.Generation -ne $expStub)) {
                return @{ State = "GenerationMismatch"; Runtime = $rt; Handshake = $rt; Reason = "网关活动代次与配置指针不一致"; ExpectedGeneration = $expStub; ActualGeneration = [int]$rt.Generation }
            }
            return @{ State = "Owned"; Runtime = $rt; Handshake = $null; Reason = ""; ExpectedGeneration = $expStub; ActualGeneration = [int]$rt.Generation }
        }
        if ($script:testHooks.GatewayPortFree -and -not [bool](Test-LiteGatewayPortFree)) {
            return @{ State = "UnknownOrOccupied"; Runtime = $rt; Handshake = $null; Reason = "端口 4200 已被占用或旧网关状态不可读"; ExpectedGeneration = 0; ActualGeneration = 0 }
        }
        return @{ State = "NotRunning"; Runtime = $rt; Handshake = $null; Reason = ""; ExpectedGeneration = 0; ActualGeneration = 0 }
    }

    $listenPids = @(Get-LiteGatewayListeningPids $port)
    if ($listenPids.Count -eq 0) {
        if (Test-LiteGatewayPortFree) {
            return @{ State = "NotRunning"; Runtime = $rt; Handshake = $null; Reason = ""; ExpectedGeneration = 0; ActualGeneration = 0 }
        }
        return @{ State = "UnknownOrOccupied"; Runtime = $rt; Handshake = $null; Reason = "端口 4200 已被占用，未结束未知监听进程"; ExpectedGeneration = 0; ActualGeneration = 0 }
    }
    if ($listenPids.Count -gt 1) {
        return @{ State = "UnknownOrOccupied"; Runtime = $rt; Handshake = $null; Reason = "端口 4200 存在多个监听进程，未发送令牌或终止"; ExpectedGeneration = 0; ActualGeneration = 0 }
    }
    $listenPid = [int]$listenPids[0]
    if (-not $rt.Exists) {
        return @{ State = "UnknownOrOccupied"; Runtime = $rt; Handshake = $null; Reason = "端口 4200 已被未知进程占用，未结束未知监听进程"; ExpectedGeneration = 0; ActualGeneration = 0 }
    }
    if (-not [bool]$rt.Valid) {
        return @{ State = "UnknownOrOccupied"; Runtime = $rt; Handshake = $null; Reason = "端口 4200 已有监听进程且运行记录无效或已陈旧，未发送令牌或终止"; ExpectedGeneration = 0; ActualGeneration = 0 }
    }
    if ($listenPid -ne [int]$rt.Pid) {
        return @{ State = "UnknownOrOccupied"; Runtime = $rt; Handshake = $null; Reason = "端口 4200 监听 PID 与网关运行记录不符，未发送令牌或终止"; ExpectedGeneration = 0; ActualGeneration = 0 }
    }
    $procInfo = Get-LiteGatewayOsProcessInfo $listenPid
    if (-not [bool]$procInfo.Exists) {
        return @{ State = "UnknownOrOccupied"; Runtime = $rt; Handshake = $null; Reason = "无法读取监听进程身份，未发送令牌或终止"; ExpectedGeneration = 0; ActualGeneration = 0 }
    }
    $meSid = Get-LiteGatewayCurrentUserSid
    if (-not $procInfo.UserSid -or ($meSid -and (-not (Test-StrEq ([string]$procInfo.UserSid) $meSid)))) {
        return @{ State = "UnknownOrOccupied"; Runtime = $rt; Handshake = $null; Reason = "监听进程所属用户与当前用户不符，未发送令牌或终止"; ExpectedGeneration = 0; ActualGeneration = 0 }
    }
    if (-not $procInfo.StartTicks -or (-not (Test-StrEq ([string]$procInfo.StartTicks) ([string]$rt.StartTicks)))) {
        return @{ State = "UnknownOrOccupied"; Runtime = $rt; Handshake = $null; Reason = "监听进程启动时间与运行记录不符，未发送令牌或终止"; ExpectedGeneration = 0; ActualGeneration = 0 }
    }
    $spec = Get-LiteGatewayLaunchSpec (Get-LiteGatewayDir)
    if (-not (Test-IsGatewayExecutablePath ([string]$procInfo.ExePath) $spec)) {
        return @{ State = "UnknownOrOccupied"; Runtime = $rt; Handshake = $null; Reason = "监听进程路径不属于 SwopWay，未发送令牌或终止"; ExpectedGeneration = 0; ActualGeneration = 0 }
    }

    $pipeName = if ($rt.PipeName) { [string]$rt.PipeName } else { Get-LiteGatewayExpectedPipeName (Get-LiteGatewayDir) $port }
    $hs = Invoke-LiteGatewayControlPipeHandshake $pipeName
    if (-not [bool]$hs.Ok) {
        return @{ State = "UnknownOrOccupied"; Runtime = $rt; Handshake = $hs; Reason = ("网关控制管道握手失败（" + [string]$hs.Error + "），未发送令牌或终止"); ExpectedGeneration = 0; ActualGeneration = 0 }
    }
    if ([int]$hs.Pid -ne $listenPid -or
        (-not (Test-StrEq ([string]$hs.StartTicks) ([string]$procInfo.StartTicks))) -or
        (-not (Test-StrEq ([string]$hs.UserSid) ([string]$procInfo.UserSid))) -or
        ((Normalize-LegacyPathSafe $hs.ExePath) -ine (Normalize-LegacyPathSafe $procInfo.ExePath)) -or
        (-not (Test-StrEq ([string]$hs.InstanceId) ([string]$rt.InstanceId))) -or
        ([int]$hs.Port -ne $port)) {
        return @{ State = "UnknownOrOccupied"; Runtime = $rt; Handshake = $hs; Reason = "控制管道返回的进程身份或实例标识与本地核验不符，未发送令牌或终止"; ExpectedGeneration = 0; ActualGeneration = 0 }
    }

    $expVer = Get-LiteGatewayExpectedVersion
    $sameExe = (-not $spec) -or ((Normalize-LegacyPathSafe $procInfo.ExePath) -ieq (Normalize-LegacyPathSafe ([string]$spec.Exe)))
    if ((-not (Test-StrEq ([string]$hs.Version) $expVer)) -or (-not $sameExe)) {
        return @{ State = "OldVersion"; Runtime = $rt; Handshake = $hs; Reason = ("检测到旧版网关实例（" + [string]$hs.Version + "）"); ExpectedGeneration = (Get-LiteGatewayCurrentGeneration); ActualGeneration = [int]$hs.Generation }
    }

    $expectedGen = Get-LiteGatewayCurrentGeneration
    if ([bool]$hs.Preflight) {
        return @{ State = "Preflight"; Runtime = $rt; Handshake = $hs; Reason = "网关处于预检待激活状态"; ExpectedGeneration = $expectedGen; ActualGeneration = [int]$hs.Generation }
    }
    if ($expectedGen -gt 0 -and ([int]$hs.Generation -ne $expectedGen)) {
        return @{ State = "GenerationMismatch"; Runtime = $rt; Handshake = $hs; Reason = "网关活动代次与配置指针不一致"; ExpectedGeneration = $expectedGen; ActualGeneration = [int]$hs.Generation }
    }

    return @{ State = "Owned"; Runtime = $rt; Handshake = $hs; Reason = ""; ExpectedGeneration = $expectedGen; ActualGeneration = [int]$hs.Generation }
}

function Get-LiteGatewayLaunchSpec([string]$stateDir) {
    if ($script:liteGatewayLaunchSpec) { return $script:liteGatewayLaunchSpec }
    $port = [string](Get-LiteGatewayPort)
    $candidates = New-Object System.Collections.ArrayList
    $gwVar = Get-Variable -Name mpscGatewayDir -ValueOnly -ErrorAction SilentlyContinue
    if ($gwVar) { [void]$candidates.Add([string]$gwVar) }
    if ($env:MPSC_GATEWAY_DIR) { [void]$candidates.Add([string]$env:MPSC_GATEWAY_DIR) }
    if ($script:appDir) { [void]$candidates.Add((Join-Path $script:appDir "gateway")) }
    foreach ($d in $candidates) {
        if (-not $d) { continue }
        foreach ($name in @("swopway-gateway.exe", "lite-gateway.exe", "gateway.exe")) {
            $exe = Join-Path $d $name
            if (Test-Path -LiteralPath $exe) {
                return @{ Exe = $exe; Args = @("codex", "--state-dir", ('"' + $stateDir + '"'), "--port", $port); WorkDir = $d; Kind = "packaged" }
            }
        }
    }
    # 开发/脚本运行回退：仓库 src 目录下的 Python 包
    $py = Join-Path $env:LOCALAPPDATA "Programs\Python\Python312\python.exe"
    if (-not (Test-Path -LiteralPath $py)) {
        try { $cmd = Get-Command python.exe -ErrorAction Stop | Select-Object -First 1; if ($cmd) { $py = [string]$cmd.Source } } catch { }
    }
    if ($py -and (Test-Path -LiteralPath $py)) {
        $srcCandidates = New-Object System.Collections.ArrayList
        if ($script:appDir) { [void]$srcCandidates.Add($script:appDir) }
        [void]$srcCandidates.Add((Split-Path $PSScriptRoot -Parent))
        [void]$srcCandidates.Add((Join-Path $script:appDir "src"))
        foreach ($src in $srcCandidates) {
            if ($src -and (Test-Path -LiteralPath (Join-Path $src "gateway\__main__.py"))) {
                return @{ Exe = $py; Args = @("-m", "gateway", "codex", "--state-dir", ('"' + $stateDir + '"'), "--port", $port); WorkDir = $src; Kind = "python" }
            }
        }
    }
    return $null
}

function Test-LiteGatewayHealth([string]$LocalTokenOverride = "") {
    if ($script:testHooks -and $script:testHooks.GatewayHealth) { return & $script:testHooks.GatewayHealth }
    $tok = $LocalTokenOverride
    if (-not $tok) {
        $store = Read-LiteGatewaySecureStore
        if (-not $store.Valid) { return @{ Ok = $false; Status = 0; Error = "受保护凭据存储不可用" } }
        $tok = [string]$store.LocalToken
    }
    $own = Test-LiteGatewayOwnership
    if ($own.State -eq "NotRunning" -or $own.State -eq "UnknownOrOccupied") {
        $err = if ($own.Reason) { [string]$own.Reason } else { "网关未运行或身份无法验证" }
        return @{ Ok = $false; Status = 0; Error = $err }
    }
    $r = Invoke-LiteGatewayHttp "GET" ("http://127.0.0.1:" + (Get-LiteGatewayPort) + "/health") $tok ""
    if (-not $r.Ok) { return @{ Ok = $false; Status = [int]$r.Status; Error = $(if ($r.Error) { [string]$r.Error } else { "health HTTP " + [int]$r.Status }) } }
    $doc = ConvertFrom-LiteGatewayResponseJson ([string]$r.Body)
    if (-not $doc -or -not [bool]$doc.ready) { return @{ Ok = $false; Status = [int]$r.Status; Error = "网关未就绪" } }
    return @{ Ok = $true; Status = [int]$r.Status; InstanceId = [string]$doc.instanceId; Generation = [int]$doc.generation; ModelCount = [int]$doc.modelCount; Error = "" }
}

function Invoke-LiteGatewayControl([string]$path, [string]$method = "POST", $body = $null, [string]$ControlTokenOverride = "") {
    if ($script:testHooks -and $script:testHooks.GatewayControl) { return & $script:testHooks.GatewayControl $path $method $body }
    $tok = $ControlTokenOverride
    if (-not $tok) {
        $store = Read-LiteGatewaySecureStore
        if (-not $store.Valid) { return @{ Ok = $false; Status = 0; Error = "受保护凭据存储不可用" } }
        $tok = [string]$store.ControlToken
    }
    $own = Test-LiteGatewayOwnership
    if ($own.State -eq "NotRunning" -or $own.State -eq "UnknownOrOccupied") {
        $err = if ($own.Reason) { [string]$own.Reason } else { "网关未运行或身份无法验证" }
        return @{ Ok = $false; Status = 0; Error = $err }
    }
    $bodyText = ""
    if ($null -ne $body) { $bodyText = ConvertTo-Json $body -Depth 6 -Compress }
    $url = "http://127.0.0.1:" + (Get-LiteGatewayPort) + "/control/" + $path.TrimStart("/")
    $r = Invoke-LiteGatewayHttp $method $url $tok $bodyText
    $doc = ConvertFrom-LiteGatewayResponseJson ([string]$r.Body)
    $errCode = ""
    if ($doc -and $doc.error) { $errCode = [string]$doc.error.code }
    if ($r.Error) { $errCode = [string]$r.Error }
    return @{ Ok = [bool]$r.Ok; Status = [int]$r.Status; Body = $r.Body; Json = $doc; Error = $errCode }
}

function Stop-VerifiedPreflightProcess($own, [string]$ControlTokenOverride = "") {
    if (-not $own -or $own.State -ne "Preflight") {
        return @{ Ok = $false; Stopped = $false; Error = "目标不是已核验的预检网关实例" }
    }
    if ($script:testHooks -and $script:testHooks.StopGateway) { return & $script:testHooks.StopGateway }
    $tok = $ControlTokenOverride
    if (-not $tok) {
        $store = Read-LiteGatewaySecureStore
        if ($store -and $store.Valid) { $tok = [string]$store.ControlToken }
    }
    if ($tok) {
        $stopTry = Stop-LiteGatewayService $tok
        if ([bool]$stopTry.Ok) { return $stopTry }
    }
    $rt = $own.Runtime
    if (-not $rt -or -not $rt.Valid -or [int]$rt.Pid -le 0) {
        return @{ Ok = $false; Stopped = $false; Error = "预检网关身份记录不完整，未停止进程" }
    }
    # 仅在确认为未激活的预检实例（ready=false）且无有效控制令牌时，短暂等待其自清理后再按 PID+启动时间终止。
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalMilliseconds -lt 1200) {
        $infoWait = Get-LiteGatewayOsProcessInfo ([int]$rt.Pid)
        if (-not [bool]$infoWait.Exists) {
            return @{ Ok = $true; Stopped = $true; Error = "" }
        }
        if (-not $infoWait.StartTicks -or (-not (Test-StrEq ([string]$infoWait.StartTicks) ([string]$rt.StartTicks)))) {
            return @{ Ok = $true; Stopped = $true; Error = "" }
        }
        Start-Sleep -Milliseconds 150
    }
    try {
        $infoNow = Get-LiteGatewayOsProcessInfo ([int]$rt.Pid)
        if (-not [bool]$infoNow.Exists) { return @{ Ok = $true; Stopped = $false; Error = "" } }
        if (-not $infoNow.StartTicks -or (-not (Test-StrEq ([string]$infoNow.StartTicks) ([string]$rt.StartTicks)))) {
            return @{ Ok = $false; Stopped = $false; Error = "预检网关进程身份已变化，未停止" }
        }
        $spec = Get-LiteGatewayLaunchSpec (Get-LiteGatewayDir)
        if (-not (Test-IsGatewayExecutablePath ([string]$infoNow.ExePath) $spec)) {
            return @{ Ok = $false; Stopped = $false; Error = "预检网关路径校验失败，未停止" }
        }
        Stop-Process -Id ([int]$rt.Pid) -Force -ErrorAction Stop
        $swFree = [Diagnostics.Stopwatch]::StartNew()
        while ($swFree.Elapsed.TotalMilliseconds -lt 2000) {
            if (Test-LiteGatewayPortFree) { break }
            Start-Sleep -Milliseconds 100
        }
        return @{ Ok = $true; Stopped = $true; Error = "" }
    } catch {
        return @{ Ok = $false; Stopped = $false; Error = "停止未激活预检网关失败" }
    }
}

function Test-LiteGatewayDiskStateConsistent {
    $out = @{ Ok = $false; Mode = ""; Store = $null; Generation = 0; RouteDoc = $null; Error = "" }
    if (-not (Test-Path -LiteralPath $cfg)) {
        $out.Error = "找不到 config.toml"
        return $out
    }
    try {
        $cfgText = [IO.File]::ReadAllText($cfg)
        $provider = Get-LiteGatewayTopLevelAssignment $cfgText "model_provider"
        if ($provider.Count -ne 1 -or $provider.Raw -notmatch '^"[A-Za-z0-9_-]+"[ 	]*(?:#.*)?$') {
            $out.Error = "无法从 config.toml 确认配置模式"
            return $out
        }
        $out.Mode = Get-LiteGatewayCurrentModeFromText $cfgText
    } catch {
        $out.Error = "无法读取 config.toml"
        return $out
    }
    $store = Read-LiteGatewaySecureStore
    $out.Store = $store
    if ($store -and [bool]$store.Exists -and -not [bool]$store.Valid) {
        $out.Error = ("受保护凭据存储已损坏或无法解密：" + [string]$store.Error)
        return $out
    }
    if ($out.Mode -ne (Get-LiteGatewayModeApiId)) {
        $out.Ok = $true
        return $out
    }
    if (-not $store -or -not [bool]$store.Valid) {
        $out.Error = "受保护凭据存储不可用"
        return $out
    }
    $pstate = Get-ProviderDocumentState
    if ($pstate.Status -eq "invalid") {
        $out.Error = [string]$pstate.Reason
        return $out
    }
    $activePath = Get-LiteGatewayActivePath
    if (-not (Test-Path -LiteralPath $activePath)) {
        $out.Error = "缺少网关活动代次指针"
        return $out
    }
    $gen = Get-LiteGatewayCurrentGeneration
    if ($gen -le 0) {
        $out.Error = "网关活动代次无效"
        return $out
    }
    $out.Generation = $gen
    $routePath = Get-LiteGatewayRoutePath $gen
    if (-not (Test-Path -LiteralPath $routePath)) {
        $out.Error = ("缺少网关路由快照 routes." + $gen + ".json")
        return $out
    }
    try {
        $doc = ConvertFrom-JsonSafe ([IO.File]::ReadAllText($routePath))
        if (-not $doc) { $out.Error = "网关路由快照不可解析"; return $out }
        if ([int](Get-ObjProp $doc "generation") -ne $gen) { $out.Error = "网关路由快照代次不一致"; return $out }
        if (-not [bool](Get-ObjProp $doc "ready")) { $out.Error = "网关路由快照未就绪"; return $out }
        foreach ($rt in @(Get-ObjProp $doc "routes")) {
            if ($null -eq $rt) { $out.Error = "网关路由条目无效"; return $out }
            $urlInfo = Test-GatewayBaseUrl ([string](Get-ObjProp $rt "baseUrl"))
            if (-not [bool]$urlInfo.Ok) { $out.Error = "网关路由地址无效"; return $out }
            $avail = [bool](Get-ObjProp $rt "available")
            if ($avail) {
                $ref = [string](Get-ObjProp $rt "credentialRef")
                if (-not $ref -or -not $store.Credentials.ContainsKey($ref)) {
                    $out.Error = ("网关路由与受保护凭据不一致（缺少凭据）：" + $ref)
                    return $out
                }
                $cred = $store.Credentials[$ref]
                if (([string]$cred.BaseUrl -cne [string]$urlInfo.BaseUrl) -or [string]::IsNullOrWhiteSpace([string]$cred.Token)) {
                    $out.Error = ("网关路由与受保护凭据地址绑定不一致：" + $ref)
                    return $out
                }
            }
        }
        $out.RouteDoc = $doc
    } catch {
        $out.Error = ("校验网关路由快照失败：" + $_.Exception.Message)
        return $out
    }
    $out.Ok = $true
    return $out
}

function Start-LiteGatewayService([string]$StagingId = "", [int]$StagedGeneration = 0, [string]$LocalTokenOverride = "", [string]$ControlTokenOverride = "") {
    if ($script:testHooks -and $script:testHooks.StartGateway) { return & $script:testHooks.StartGateway }
    $isPreflight = (-not [string]::IsNullOrWhiteSpace($StagingId))
    if (-not $isPreflight) {
        $store = Read-LiteGatewaySecureStore
        if (-not $store.Valid) { return @{ Ok = $false; Started = $false; Adopted = $false; Error = "受保护凭据存储不可用" } }
        if (-not (Test-Path -LiteralPath (Get-LiteGatewayActivePath))) {
            return @{ Ok = $false; Started = $false; Adopted = $false; Error = "缺少网关路由快照" }
        }
    }
    $own = Test-LiteGatewayOwnership
    if ($own.State -eq "UnknownOrOccupied") {
        return @{ Ok = $false; Started = $false; Adopted = $false; Error = [string]$own.Reason }
    }
    if (-not $isPreflight -and $own.State -eq "Owned") {
        $health = Test-LiteGatewayHealth $LocalTokenOverride
        if ([bool]$health.Ok) {
            $stOwned = Invoke-LiteGatewayControl "status" "GET" $null $ControlTokenOverride
            $stOwnedReadyProp = if ($stOwned.Ok -and $stOwned.Json) { Get-ObjProp $stOwned.Json "ready" } else { $null }
            $stOwnedReady = if ($null -ne $stOwnedReadyProp) { [bool]$stOwnedReadyProp } else { $true }
            if ([bool]$stOwned.Ok -and $stOwned.Json -and ([int](Get-ObjProp $stOwned.Json "frozenCount") -gt 0 -or -not $stOwnedReady)) {
                $pendingStill = ($script:pendingFile -and (Test-Path -LiteralPath $script:pendingFile))
                $diskChk = Test-LiteGatewayDiskStateConsistent
                if ($script:writeBlocked -or $pendingStill -or -not [bool]$diskChk.Ok) {
                    $why = if ($script:writeBlocked) { "写入已暂停：" + $script:writeBlockedReason } elseif ($pendingStill) { "存在未完成事务清单" } else { [string]$diskChk.Error }
                    return @{ Ok = $false; Started = $false; Adopted = $false; Error = ("未能核对磁盘与凭据一致性，不能解除路由冻结：" + $why) }
                }
                $expOwned = [int]$diskChk.Generation
                $preOwned = Invoke-LiteGatewayControl "preflight" "POST" @{ generation = $expOwned } $ControlTokenOverride
                if ([bool]$preOwned.Ok) {
                    $actOwned = Invoke-LiteGatewayControl "activate" "POST" @{ generation = $expOwned } $ControlTokenOverride
                    if ([bool]$actOwned.Ok) {
                        $hOwned = Test-LiteGatewayHealth $LocalTokenOverride
                        $stAfterOwned = Invoke-LiteGatewayControl "status" "GET" $null $ControlTokenOverride
                        $stAfterReadyProp = if ($stAfterOwned.Ok -and $stAfterOwned.Json) { Get-ObjProp $stAfterOwned.Json "ready" } else { $null }
                        $stAfterReady = if ($null -ne $stAfterReadyProp) { [bool]$stAfterReadyProp } else { $true }
                        if ([bool]$hOwned.Ok -and [int]$hOwned.Generation -eq $expOwned -and
                            [bool]$stAfterOwned.Ok -and $stAfterOwned.Json -and $stAfterReady -and
                            [int](Get-ObjProp $stAfterOwned.Json "generation") -eq $expOwned -and [int](Get-ObjProp $stAfterOwned.Json "frozenCount") -eq 0) {
                            return @{ Ok = $true; Started = $false; Adopted = $true; Pid = [int]$own.Runtime.Pid; InstanceId = [string]$hOwned.InstanceId; Generation = [int]$hOwned.Generation; Error = "" }
                        }
                    }
                }
                return @{ Ok = $false; Started = $false; Adopted = $false; Error = "网关存在遗留冻结路由且重新加载失败" }
            }
            return @{ Ok = $true; Started = $false; Adopted = $true; Pid = [int]$own.Runtime.Pid; InstanceId = [string]$health.InstanceId; Generation = [int]$health.Generation; Error = "" }
        }
        return @{ Ok = $false; Started = $false; Adopted = $false; Error = ("已确认网关身份但健康检查失败：" + [string]$health.Error) }
    }
    if (-not $isPreflight -and $own.State -eq "Preflight") {
        $pendingStill = ($script:pendingFile -and (Test-Path -LiteralPath $script:pendingFile))
        $diskChk = Test-LiteGatewayDiskStateConsistent
        if ($script:writeBlocked -or $pendingStill) {
            return @{ Ok = $false; Started = $false; Adopted = $false; Error = "存在未完成事务，暂不接管或变更预检网关" }
        }
        if ([bool]$diskChk.Ok -and [int]$diskChk.Generation -gt 0) {
            $expPre = [int]$diskChk.Generation
            $preP = Invoke-LiteGatewayControl "preflight" "POST" @{ generation = $expPre } $ControlTokenOverride
            if ([bool]$preP.Ok) {
                $actP = Invoke-LiteGatewayControl "activate" "POST" @{ generation = $expPre } $ControlTokenOverride
                if ([bool]$actP.Ok) {
                    $hP = Test-LiteGatewayHealth $LocalTokenOverride
                    $stP = Invoke-LiteGatewayControl "status" "GET" $null $ControlTokenOverride
                    $stPReadyProp = if ($stP.Ok -and $stP.Json) { Get-ObjProp $stP.Json "ready" } else { $null }
                    $stPReady = if ($null -ne $stPReadyProp) { [bool]$stPReadyProp } else { $true }
                    if ([bool]$hP.Ok -and [int]$hP.Generation -eq $expPre -and
                        [bool]$stP.Ok -and $stP.Json -and $stPReady -and
                        [int](Get-ObjProp $stP.Json "generation") -eq $expPre -and [int](Get-ObjProp $stP.Json "frozenCount") -eq 0) {
                        return @{ Ok = $true; Started = $false; Adopted = $true; Pid = [int]$own.Runtime.Pid; InstanceId = [string]$hP.InstanceId; Generation = [int]$hP.Generation; Error = "" }
                    }
                }
            }
        }
        $stopPre = Stop-VerifiedPreflightProcess $own $ControlTokenOverride
        if (-not [bool]$stopPre.Ok) {
            return @{ Ok = $false; Started = $false; Adopted = $false; Error = ("预检网关恢复失败：" + [string]$stopPre.Error) }
        }
    } elseif ($isPreflight -and ($own.State -eq "Preflight" -or $own.State -eq "OldVersion")) {
        $stopStale = if ($own.State -eq "Preflight") { Stop-VerifiedPreflightProcess $own $ControlTokenOverride } else { Stop-LiteGatewayService $ControlTokenOverride }
        if (-not [bool]$stopStale.Ok) {
            return @{ Ok = $false; Started = $false; Adopted = $false; Error = ("清理旧网关实例失败：" + [string]$stopStale.Error) }
        }
    } elseif ($own.State -eq "GenerationMismatch") {
        $expGen = [int]$own.ExpectedGeneration
        if ($expGen -gt 0 -and (Test-Path -LiteralPath (Get-LiteGatewayRoutePath $expGen))) {
            $pre = Invoke-LiteGatewayControl "preflight" "POST" @{ generation = $expGen } $ControlTokenOverride
            if ([bool]$pre.Ok) {
                $act = Invoke-LiteGatewayControl "activate" "POST" @{ generation = $expGen } $ControlTokenOverride
                if ([bool]$act.Ok) {
                    $h2 = Test-LiteGatewayHealth $LocalTokenOverride
                    $st2 = Invoke-LiteGatewayControl "status" "GET" $null $ControlTokenOverride
                    $st2ReadyProp = if ($st2.Ok -and $st2.Json) { Get-ObjProp $st2.Json "ready" } else { $null }
                    $st2Ready = if ($null -ne $st2ReadyProp) { [bool]$st2ReadyProp } else { $true }
                    if ([bool]$h2.Ok -and [int]$h2.Generation -eq $expGen -and
                        [bool]$st2.Ok -and $st2.Json -and $st2Ready -and
                        [int](Get-ObjProp $st2.Json "generation") -eq $expGen -and [int](Get-ObjProp $st2.Json "frozenCount") -eq 0) {
                        return @{ Ok = $true; Started = $false; Adopted = $true; Pid = [int]$own.Runtime.Pid; InstanceId = [string]$h2.InstanceId; Generation = [int]$h2.Generation; Error = "" }
                    }
                }
            }
        }
        $stopOld = Stop-LiteGatewayService $ControlTokenOverride
        if (-not [bool]$stopOld.Ok) {
            return @{ Ok = $false; Started = $false; Adopted = $false; Error = ("网关代次不一致且协调恢复失败：" + [string]$stopOld.Error) }
        }
    } elseif ($own.State -eq "OldVersion") {
        $stopOldVer = Stop-LiteGatewayService $ControlTokenOverride
        if (-not [bool]$stopOldVer.Ok) {
            return @{ Ok = $false; Started = $false; Adopted = $false; Error = ("检测到旧版网关且停止失败：" + [string]$stopOldVer.Error) }
        }
    }

    if (-not (Test-LiteGatewayPortFree)) {
        return @{ Ok = $false; Started = $false; Adopted = $false; Error = "端口 4200 已被占用，未结束未知监听进程" }
    }
    $gwDir = Get-LiteGatewayDir
    New-Item -ItemType Directory -Path $gwDir -Force | Out-Null
    $spec = Get-LiteGatewayLaunchSpec $gwDir
    if (-not $spec) { return @{ Ok = $false; Started = $false; Adopted = $false; Error = "找不到可启动的网关程序" } }
    $launchArgs = @($spec.Args)
    if ($isPreflight) {
        $launchArgs += @("--staging-id", $StagingId, "--generation", [string]$StagedGeneration, "--parent-pid", [string]$PID)
        try {
            $parentTicks = [string]([System.Diagnostics.Process]::GetCurrentProcess().StartTime.ToUniversalTime().Ticks)
            if ($parentTicks) { $launchArgs += @("--parent-start-ticks", $parentTicks) }
        } catch { }
    }
    $outLog = Join-Path $gwDir "gateway.out.log"
    $errLog = Join-Path $gwDir "gateway.err.log"
    $proc = $null
    try {
        $proc = Start-Process -FilePath ([string]$spec.Exe) -ArgumentList $launchArgs -WorkingDirectory ([string]$spec.WorkDir) -PassThru -WindowStyle Hidden -RedirectStandardOutput $outLog -RedirectStandardError $errLog
    } catch {
        return @{ Ok = $false; Started = $false; Adopted = $false; Error = "启动网关进程失败" }
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $lastErr = "网关未就绪"
    while ($sw.Elapsed.TotalSeconds -lt 20) {
        if ($proc.HasExited) { $lastErr = "网关进程提前退出"; break }
        $own2 = Test-LiteGatewayOwnership
        if (($own2.State -eq "Owned" -or $own2.State -eq "GenerationMismatch" -or $own2.State -eq "Preflight") -and $own2.Runtime -and [int]$own2.Runtime.Pid -eq [int]$proc.Id) {
            if ($isPreflight) {
                $st2 = Invoke-LiteGatewayControl "status" "GET" $null $ControlTokenOverride
                $pre2 = Invoke-LiteGatewayControl "preflight" "POST" @{ generation = [int]$StagedGeneration; stagingId = $StagingId } $ControlTokenOverride
                if ([bool]$st2.Ok -and [bool]$pre2.Ok) {
                    return @{ Ok = $true; Started = $true; Adopted = $false; Preflight = $true; Pid = [int]$proc.Id; InstanceId = [string]$own2.Runtime.InstanceId; Generation = 0; Error = "" }
                }
                $lastErr = if ($pre2.Error) { [string]$pre2.Error } elseif ($st2.Error) { [string]$st2.Error } else { "候选预检失败" }
            } else {
                $health = Test-LiteGatewayHealth $LocalTokenOverride
                if ([bool]$health.Ok) {
                    return @{ Ok = $true; Started = $true; Adopted = $false; Preflight = $false; Pid = [int]$proc.Id; InstanceId = [string]$health.InstanceId; Generation = [int]$health.Generation; Error = "" }
                }
                $lastErr = if ($health.Error) { [string]$health.Error } else { "网关未就绪" }
            }
        }
        Start-Sleep -Milliseconds 250
    }
    try {
        if ($proc -and -not $proc.HasExited) {
            $pNow = Get-Process -Id ([int]$proc.Id) -ErrorAction SilentlyContinue
            if ($pNow) {
                $ticks = ""
                try { $ticks = [string]$pNow.StartTime.ToUniversalTime().Ticks } catch { }
                $expected = ""
                try { $expected = [string]$proc.StartTime.ToUniversalTime().Ticks } catch { }
                if (-not $expected -or $ticks -eq $expected) { Stop-Process -Id ([int]$proc.Id) -Force -ErrorAction SilentlyContinue }
            }
        }
    } catch { }
    return @{ Ok = $false; Started = $false; Adopted = $false; Error = $lastErr }
}

function Sync-LiteGatewayRuntimeState {
    $lockTaken = $false
    if (-not $script:writeLocked) {
        Enter-WriteLock
        $lockTaken = $true
    }
    try {
        if ($script:writeBlocked) {
            return @{ Ok = $false; Started = $false; Adopted = $false; Blocked = $true; Pid = 0; Generation = 0; Error = ("写入已暂停：" + $script:writeBlockedReason) }
        }
        if ($script:pendingFile -and (Test-Path -LiteralPath $script:pendingFile)) {
            try {
                $rec = Invoke-PendingRecovery (Test-ClientRunning)
                if ([bool]$rec.Blocked) {
                    $script:writeBlocked = $true
                    $script:writeBlockedReason = [string]$rec.Reason
                }
            } catch {
                $script:writeBlocked = $true
                $script:writeBlockedReason = $_.Exception.Message
            }
            if ($script:writeBlocked -or (Test-Path -LiteralPath $script:pendingFile)) {
                $why = if ($script:writeBlockedReason) { [string]$script:writeBlockedReason } else { "存在未完成事务清单，请先关闭 Codex 并完成恢复" }
                return @{ Ok = $false; Started = $false; Adopted = $false; Blocked = $true; Pid = 0; Generation = 0; Error = $why }
            }
        }

        $disk = Test-LiteGatewayDiskStateConsistent
        if (-not $disk.Mode) {
            return @{ Ok = $false; Started = $false; Adopted = $false; Blocked = $false; Pid = 0; Generation = 0; Error = ([string]$disk.Error + "，已保留现有网关，请恢复配置后重试") }
        }
        if ($disk.Mode -ne (Get-LiteGatewayModeApiId)) {
            $ownOff = Test-LiteGatewayOwnership
            if ($ownOff.State -eq "Preflight") {
                $ctrlOff = if ($disk.Store -and $disk.Store.Valid) { [string]$disk.Store.ControlToken } else { "" }
                $null = Stop-VerifiedPreflightProcess $ownOff $ctrlOff
            } elseif ($ownOff.State -eq "Owned" -or $ownOff.State -eq "GenerationMismatch" -or $ownOff.State -eq "OldVersion") {
                try {
                    $ctrlOff = if ($disk.Store -and $disk.Store.Valid) { [string]$disk.Store.ControlToken } else { "" }
                    $null = Stop-LiteGatewayService $ctrlOff
                } catch { }
            }
            return @{ Ok = $true; Started = $false; Adopted = $false; Blocked = $false; Pid = 0; Generation = 0; Error = "" }
        }
        if (-not [bool]$disk.Ok) {
            return @{ Ok = $false; Started = $false; Adopted = $false; Blocked = $false; Pid = 0; Generation = 0; Error = [string]$disk.Error }
        }

        $diskGen = [int]$disk.Generation
        $localTok = [string]$disk.Store.LocalToken
        $ctrlTok = [string]$disk.Store.ControlToken
        $own = Test-LiteGatewayOwnership
        if ($own.State -eq "UnknownOrOccupied") {
            return @{ Ok = $false; Started = $false; Adopted = $false; Blocked = $false; Pid = 0; Generation = 0; Error = [string]$own.Reason }
        }

        $res = $null
        $didRecover = $false
        if ($own.State -eq "NotRunning" -or $own.State -eq "OldVersion") {
            $res = Start-LiteGatewayService "" 0 $localTok $ctrlTok
            $didRecover = [bool]($res -and $res.Ok)
        } elseif ($own.State -eq "Preflight") {
            $didRecover = $true
            $pre = Invoke-LiteGatewayControl "preflight" "POST" @{ generation = $diskGen } $ctrlTok
            if ([bool]$pre.Ok) {
                $act = Invoke-LiteGatewayControl "activate" "POST" @{ generation = $diskGen } $ctrlTok
                if ([bool]$act.Ok) {
                    $hAct = Test-LiteGatewayHealth $localTok
                    $stAct = Invoke-LiteGatewayControl "status" "GET" $null $ctrlTok
                    $stActReadyProp = if ($stAct.Ok -and $stAct.Json) { Get-ObjProp $stAct.Json "ready" } else { $null }
                    $stActReady = if ($null -ne $stActReadyProp) { [bool]$stActReadyProp } else { $true }
                    if ([bool]$hAct.Ok -and [int]$hAct.Generation -eq $diskGen -and
                        [bool]$stAct.Ok -and $stAct.Json -and $stActReady -and
                        [int](Get-ObjProp $stAct.Json "generation") -eq $diskGen -and [int](Get-ObjProp $stAct.Json "frozenCount") -eq 0) {
                        $res = @{ Ok = $true; Started = $false; Adopted = $true; Pid = [int]$own.Runtime.Pid; InstanceId = [string]$hAct.InstanceId; Generation = $diskGen; Error = "" }
                    }
                }
            }
            if (-not $res -or -not [bool]$res.Ok) {
                $stopPre = Stop-VerifiedPreflightProcess $own $ctrlTok
                if (-not [bool]$stopPre.Ok) {
                    return @{ Ok = $false; Started = $false; Adopted = $false; Recovered = $false; Blocked = $false; Pid = 0; Generation = 0; Error = ("预检网关恢复失败：" + [string]$stopPre.Error) }
                }
                $res = Start-LiteGatewayService "" 0 $localTok $ctrlTok
            }
        } else {
            # Owned 或 GenerationMismatch：先核对 /control/status，必要时重新预检并激活磁盘已核验代次以同步状态与解除遗留冻结。
            $st = Invoke-LiteGatewayControl "status" "GET" $null $ctrlTok
            $needActivate = $true
            if ([bool]$st.Ok -and $st.Json) {
                $liveGen = [int](Get-ObjProp $st.Json "generation")
                $liveReadyProp = Get-ObjProp $st.Json "ready"
                $liveReady = if ($null -ne $liveReadyProp) { [bool]$liveReadyProp } else { $true }
                $frozenCount = [int](Get-ObjProp $st.Json "frozenCount")
                if ($own.State -eq "Owned" -and $liveReady -and $liveGen -eq $diskGen -and $frozenCount -eq 0) {
                    $needActivate = $false
                }
            }
            if ($needActivate) {
                $didRecover = $true
                $pre = Invoke-LiteGatewayControl "preflight" "POST" @{ generation = $diskGen } $ctrlTok
                if ([bool]$pre.Ok) {
                    $act = Invoke-LiteGatewayControl "activate" "POST" @{ generation = $diskGen } $ctrlTok
                    if ([bool]$act.Ok) {
                        $hAct = Test-LiteGatewayHealth $localTok
                        $stAct = Invoke-LiteGatewayControl "status" "GET" $null $ctrlTok
                        $stActReadyProp = if ($stAct.Ok -and $stAct.Json) { Get-ObjProp $stAct.Json "ready" } else { $null }
                        $stActReady = if ($null -ne $stActReadyProp) { [bool]$stActReadyProp } else { $true }
                        if ([bool]$hAct.Ok -and [int]$hAct.Generation -eq $diskGen -and
                            [bool]$stAct.Ok -and $stAct.Json -and $stActReady -and
                            [int](Get-ObjProp $stAct.Json "generation") -eq $diskGen -and [int](Get-ObjProp $stAct.Json "frozenCount") -eq 0) {
                            $res = @{ Ok = $true; Started = $false; Adopted = $true; Pid = [int]$own.Runtime.Pid; InstanceId = [string]$hAct.InstanceId; Generation = $diskGen; Error = "" }
                        }
                    }
                }
                if (-not $res -or -not [bool]$res.Ok) {
                    $stopOld = Stop-LiteGatewayService $ctrlTok
                    if (-not [bool]$stopOld.Ok) {
                        return @{ Ok = $false; Started = $false; Adopted = $false; Recovered = $false; Blocked = $false; Pid = 0; Generation = 0; Error = ("网关协调恢复失败：" + [string]$stopOld.Error) }
                    }
                    $res = Start-LiteGatewayService "" 0 $localTok $ctrlTok
                }
            } else {
                $hOk = Test-LiteGatewayHealth $localTok
                if ([bool]$hOk.Ok -and [int]$hOk.Generation -eq $diskGen) {
                    $res = @{ Ok = $true; Started = $false; Adopted = $true; Pid = [int]$own.Runtime.Pid; InstanceId = [string]$hOk.InstanceId; Generation = $diskGen; Error = "" }
                } else {
                    return @{ Ok = $false; Started = $false; Adopted = $false; Recovered = $false; Blocked = $false; Pid = 0; Generation = 0; Error = ("网关健康检查失败：" + [string]$hOk.Error) }
                }
            }
        }

        if (-not $res -or -not [bool]$res.Ok) {
            $errMsg = if ($res -and $res.Error) { [string]$res.Error } else { "网关未就绪" }
            return @{ Ok = $false; Started = $false; Adopted = $false; Recovered = $false; Blocked = $false; Pid = 0; Generation = 0; Error = $errMsg }
        }
        $hFinal = Test-LiteGatewayHealth $localTok
        $stFinal = Invoke-LiteGatewayControl "status" "GET" $null $ctrlTok
        if (-not [bool]$hFinal.Ok -or [int]$hFinal.Generation -ne $diskGen) {
            return @{ Ok = $false; Started = [bool]$res.Started; Adopted = $false; Recovered = $false; Blocked = $false; Pid = 0; Generation = 0; Error = "网关代次或健康核验未通过" }
        }
        $stFinalReadyProp = if ($stFinal.Ok -and $stFinal.Json) { Get-ObjProp $stFinal.Json "ready" } else { $null }
        $stFinalReady = if ($null -ne $stFinalReadyProp) { [bool]$stFinalReadyProp } else { $true }
        if (-not [bool]$stFinal.Ok -or -not $stFinal.Json -or -not $stFinalReady -or
            [int](Get-ObjProp $stFinal.Json "generation") -ne $diskGen -or [int](Get-ObjProp $stFinal.Json "frozenCount") -ne 0) {
            return @{ Ok = $false; Started = [bool]$res.Started; Adopted = $false; Recovered = $false; Blocked = $false; Pid = 0; Generation = 0; Error = "网关状态或冻结计数核验未通过" }
        }
        try {
            $mgNow = Get-LiteGatewayManagedState
            if ($mgNow.PendingGatewayGeneration -gt 0) {
                $mgNow.PendingGatewayGeneration = 0
                $mgNow.PendingGatewayError = ""
                Write-TextAtomicFile (Get-LiteGatewayManagedPath) (ConvertTo-LiteGatewayManagedStateText $mgNow) "managed"
            }
        } catch { }
        return @{ Ok = $true; Started = [bool]$res.Started; Adopted = [bool]$res.Adopted; Recovered = [bool]$didRecover; Blocked = $false; Pid = [int]$res.Pid; InstanceId = [string]$hFinal.InstanceId; Generation = $diskGen; Error = "" }
    } finally {
        if ($lockTaken) { Exit-WriteLock }
    }
}

function Stop-LiteGatewayService([string]$ControlTokenOverride = "") {
    if ($script:testHooks -and $script:testHooks.StopGateway) { return & $script:testHooks.StopGateway }
    $own = Test-LiteGatewayOwnership
    if ($own.State -eq "NotRunning") { return @{ Ok = $true; Stopped = $false; Error = "" } }
    if ($own.State -eq "UnknownOrOccupied") {
        return @{ Ok = $false; Stopped = $false; Error = [string]$own.Reason }
    }
    $rt = $own.Runtime
    if (-not $rt -or -not $rt.Valid) { return @{ Ok = $false; Stopped = $false; Error = "网关身份无法验证，未停止进程" } }
    # 等待在途流结束（最多 5 秒）；无法取得状态时不强杀
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $drained = $false
    while ($sw.Elapsed.TotalSeconds -lt 5) {
        $st = Invoke-LiteGatewayControl "status" "GET" $null $ControlTokenOverride
        if (-not [bool]$st.Ok) { Start-Sleep -Milliseconds 200; continue }
        $active = 0
        if ($st.Json) { $active = [int]$st.Json.activeRequests }
        if ($active -le 0) { $drained = $true; break }
        Start-Sleep -Milliseconds 200
    }
    if (-not $drained) { return @{ Ok = $false; Stopped = $false; Error = "网关仍有在途请求，暂未停止" } }
    try {
        $infoNow = Get-LiteGatewayOsProcessInfo ([int]$rt.Pid)
        if (-not [bool]$infoNow.Exists) { return @{ Ok = $true; Stopped = $false; Error = "" } }
        if (-not $infoNow.StartTicks -or (-not (Test-StrEq ([string]$infoNow.StartTicks) ([string]$rt.StartTicks)))) {
            return @{ Ok = $false; Stopped = $false; Error = "网关进程身份已变化，未停止" }
        }
        Stop-Process -Id ([int]$rt.Pid) -Force -ErrorAction Stop
        $swFree = [Diagnostics.Stopwatch]::StartNew()
        while ($swFree.Elapsed.TotalMilliseconds -lt 2000) {
            if (Test-LiteGatewayPortFree) { break }
            Start-Sleep -Milliseconds 100
        }
        try {
            $rtPath = Get-LiteGatewayRuntimePath
            if (Test-Path -LiteralPath $rtPath) {
                $rtDoc = ConvertFrom-JsonSafe ([IO.File]::ReadAllText($rtPath))
                if ($rtDoc -and [int](Get-ObjProp $rtDoc "pid") -eq [int]$rt.Pid) {
                    Remove-Item -LiteralPath $rtPath -Force -ErrorAction SilentlyContinue
                }
            }
        } catch { }
        return @{ Ok = $true; Stopped = $true; Error = "" }
    } catch {
        return @{ Ok = $false; Stopped = $false; Error = "停止网关进程失败" }
    }
}

function Invoke-LiteGatewayPostCommit([int]$generation) {
    $own = Test-LiteGatewayOwnership
    if ($own.State -eq "NotRunning") {
        return @{ Ok = $true; Restarted = $false; Error = "" }
    }
    if ($own.State -eq "UnknownOrOccupied") {
        return @{ Ok = $false; Restarted = $false; Error = [string]$own.Reason }
    }
    $r = Invoke-LiteGatewayControl "activate" "POST" @{ generation = [int]$generation }
    if ([bool]$r.Ok) {
        $h = Test-LiteGatewayHealth
        $stAfter = Invoke-LiteGatewayControl "status" "GET" $null
        $stAfterReadyProp = if ($stAfter.Ok -and $stAfter.Json) { Get-ObjProp $stAfter.Json "ready" } else { $null }
        $stAfterReady = if ($null -ne $stAfterReadyProp) { [bool]$stAfterReadyProp } else { $true }
        if ([bool]$h.Ok -and [int]$h.Generation -eq [int]$generation -and
            $stAfter.Ok -and $stAfter.Json -and $stAfterReady -and
            [int](Get-ObjProp $stAfter.Json "generation") -eq [int]$generation -and [int](Get-ObjProp $stAfter.Json "frozenCount") -eq 0) {
            return @{ Ok = $true; Restarted = $false; Error = "" }
        }
    }
    # 激活失败：先冻结旧路由，防止撤销密钥后继续接新请求，再尝试重启网关加载新代次。
    $freezeErr = ""
    try {
        $st = Invoke-LiteGatewayControl "status" "GET" $null
        $oldGen = 0
        if ($st.Ok -and $st.Json) { $oldGen = [int]$st.Json.generation }
        $oldRoutes = Get-LiteGatewayRoutePath $oldGen
        $slugs = @()
        if ($oldGen -gt 0 -and (Test-Path -LiteralPath $oldRoutes)) {
            $doc = ConvertFrom-JsonSafe ([IO.File]::ReadAllText($oldRoutes))
            foreach ($rtItem in @(Get-ObjProp $doc "routes")) {
                if ($rtItem) { $s = [string](Get-ObjProp $rtItem "slug"); if ($s) { $slugs += $s } }
            }
            if ($slugs.Count -gt 0) {
                $fz = Invoke-LiteGatewayControl "freeze" "POST" @{ slugs = $slugs; frozen = $true }
                if (-not [bool]$fz.Ok) { $freezeErr = "（冻结旧路由失败）" }
            }
        }
    } catch { }
    $stop = Stop-LiteGatewayService
    if ([bool]$stop.Ok) {
        $start = Start-LiteGatewayService
        if ([bool]$start.Ok) {
            $act = Invoke-LiteGatewayControl "activate" "POST" @{ generation = [int]$generation }
            $h2 = Test-LiteGatewayHealth
            $st2 = Invoke-LiteGatewayControl "status" "GET" $null
            $st2ReadyProp = if ($st2.Ok -and $st2.Json) { Get-ObjProp $st2.Json "ready" } else { $null }
            $st2Ready = if ($null -ne $st2ReadyProp) { [bool]$st2ReadyProp } else { $true }
            if ([bool]$act.Ok -and [bool]$h2.Ok -and [int]$h2.Generation -eq [int]$generation -and
                $st2.Ok -and $st2.Json -and $st2Ready -and
                [int](Get-ObjProp $st2.Json "generation") -eq [int]$generation -and [int](Get-ObjProp $st2.Json "frozenCount") -eq 0) {
                return @{ Ok = $true; Restarted = $true; Error = "" }
            }
        }
    }
    $err = "已保存，网关未生效" + $freezeErr
    return @{ Ok = $false; Restarted = $false; Error = $err }
}


# ---------------- SwopWay v3.0 安全无损自动迁移 ----------------

function Invoke-SwopWayDataDirMigration([string]$OldRoot = '', [string]$NewRoot = '', [string]$ClaudeConfigPath = '', [string]$RuntimeFilePath = '') {
    $localAppData = [string]$env:LOCALAPPDATA
    if (-not $OldRoot) { $OldRoot = Join-Path $localAppData 'LiteGateway' }
    if (-not $NewRoot) { $NewRoot = Join-Path $localAppData 'SwopWay' }
    if (-not $ClaudeConfigPath) {
        $cfgVar = Get-Variable -Name lgClaudeConfigPath -ValueOnly -ErrorAction SilentlyContinue
        if ($cfgVar) { $ClaudeConfigPath = [string]$cfgVar }
    }
    if (-not $RuntimeFilePath) { $RuntimeFilePath = Join-Path $OldRoot 'claude-runtime.json' }

    if (-not (Test-Path -LiteralPath $OldRoot -PathType Container)) {
        return @{ Ok = $true; Migrated = $false; ConfigUpdated = $false; Reason = 'NoLegacyDir' }
    }
    $markerPath = Join-Path $NewRoot '.migrated-from-litegateway'
    $newSecrets = Join-Path $NewRoot 'secrets.dpapi'
    if ((Test-Path -LiteralPath $newSecrets) -or (Test-Path -LiteralPath $markerPath)) {
        return @{ Ok = $true; Migrated = $false; ConfigUpdated = $false; Reason = 'AlreadyMigrated' }
    }
    $pendingPath = Join-Path $OldRoot 'secrets.dpapi.pending'
    if (Test-Path -LiteralPath $pendingPath) {
        return @{ Ok = $false; Migrated = $false; ConfigUpdated = $false; Reason = 'PendingSecretTransaction'; Error = '检测到旧数据目录存在未完成的凭据事务（secrets.dpapi.pending），已中止自动迁移并保留原现场。' }
    }
    if (Test-Path -LiteralPath $RuntimeFilePath) {
        try {
            $rtDoc = ConvertFrom-JsonSafe ([IO.File]::ReadAllText($RuntimeFilePath, [Text.UTF8Encoding]::new($false)))
            $rtPid = 0
            if ($rtDoc) { $rtPid = [int](Get-ObjProp $rtDoc 'pid') }
            $rtPort = if ($rtDoc) { [int](Get-ObjProp $rtDoc 'port') } else { 0 }
            $rtTicks = if ($rtDoc) { [string](Get-ObjProp $rtDoc 'startTicks') } else { '' }
            if ($rtPid -gt 0 -and (Get-Command Get-LiteGatewayOsProcessInfo -ErrorAction SilentlyContinue)) {
                $info = Get-LiteGatewayOsProcessInfo $rtPid
                if ($info -and [bool]$info.Exists -and ((-not $rtTicks) -or (Test-StrEq ([string]$info.StartTicks) $rtTicks))) {
                    return @{ Ok = $false; Migrated = $false; ConfigUpdated = $false; Reason = 'LegacyGatewayRunning'; Error = '检测到旧 Claude Code 网关仍在运行，已中止数据目录自动迁移。请先退出旧网关后重试。' }
                }
            } elseif ($rtPort -gt 0 -and (Get-Command Get-LiteGatewayListeningPids -ErrorAction SilentlyContinue)) {
                $pids = @(Get-LiteGatewayListeningPids $rtPort)
                if ($pids.Count -gt 0) {
                    return @{ Ok = $false; Migrated = $false; ConfigUpdated = $false; Reason = 'LegacyGatewayRunning'; Error = '检测到旧 Claude Code 网关端口仍在监听，已中止数据目录自动迁移。' }
                }
            }
        } catch { }
    }

    $oldSecrets = Join-Path $OldRoot 'secrets.dpapi'
    New-Item -ItemType Directory -Force -Path $NewRoot | Out-Null
    $copiedFiles = 0
    $secretsVerified = $false
    if (Test-Path -LiteralPath $oldSecrets -PathType Leaf) {
        $srcHash = Get-FileSha256 $oldSecrets
        $tmpSecrets = $newSecrets + '.migrating.' + [Guid]::NewGuid().ToString('N')
        Copy-Item -LiteralPath $oldSecrets -Destination $tmpSecrets -Force
        $dstHash = Get-FileSha256 $tmpSecrets
        if (-not (Test-StrEq $srcHash $dstHash)) {
            Remove-Item -LiteralPath $tmpSecrets -Force -ErrorAction SilentlyContinue
            return @{ Ok = $false; Migrated = $false; ConfigUpdated = $false; Reason = 'ChecksumMismatch'; Error = '复制凭据库时 SHA-256 校验失败，已中止迁移并保留原文件。' }
        }
        Set-LiteGatewayUserOnlyAclSafe $tmpSecrets
        Move-Item -LiteralPath $tmpSecrets -Destination $newSecrets -Force
        Set-LiteGatewayUserOnlyAclSafe $newSecrets
        $secretsVerified = $true
        $copiedFiles++
    }

    $oldBackups = Join-Path $OldRoot 'backups\claude-3p'
    if (Test-Path -LiteralPath $oldBackups -PathType Container) {
        $newBackups = Join-Path $NewRoot 'backups\claude-3p'
        New-Item -ItemType Directory -Force -Path $newBackups | Out-Null
        foreach ($item in @(Get-ChildItem -LiteralPath $oldBackups -File)) {
            $dst = Join-Path $newBackups $item.Name
            if (-not (Test-Path -LiteralPath $dst)) {
                Copy-Item -LiteralPath $item.FullName -Destination $dst -Force
                $copiedFiles++
            }
        }
    }

    $oldLog = Join-Path $OldRoot 'logs\thin-gateway.log'
    if (Test-Path -LiteralPath $oldLog -PathType Leaf) {
        $newLogDir = Join-Path $NewRoot 'logs'
        New-Item -ItemType Directory -Force -Path $newLogDir | Out-Null
        $legacyLogDst = Join-Path $newLogDir 'claude-gateway.legacy.log'
        if (-not (Test-Path -LiteralPath $legacyLogDst)) {
            Copy-Item -LiteralPath $oldLog -Destination $legacyLogDst -Force
            $copiedFiles++
        }
    }

    $oldPrefs = Join-Path $OldRoot 'ui-prefs.json'
    $newPrefs = Join-Path $NewRoot 'ui-prefs.json'
    if ((Test-Path -LiteralPath $oldPrefs -PathType Leaf) -and (-not (Test-Path -LiteralPath $newPrefs))) {
        Copy-Item -LiteralPath $oldPrefs -Destination $newPrefs -Force
        $copiedFiles++
    }

    $configUpdated = $false
    if ($secretsVerified -and $ClaudeConfigPath -and (Test-Path -LiteralPath $ClaudeConfigPath -PathType Leaf)) {
        $cfgText = [IO.File]::ReadAllText($ClaudeConfigPath, [Text.UTF8Encoding]::new($false))
        $oldNorm = ($OldRoot -replace '\\', '/').TrimEnd('/') + '/secrets.dpapi'
        $newNorm = ($NewRoot -replace '\\', '/').TrimEnd('/') + '/secrets.dpapi'
        $newCfg = $cfgText
        $pattern = '(?im)^(\s*file\s*:\s*[''"]?)(%LOCALAPPDATA%[/\\]LiteGateway[/\\]secrets\.dpapi|' + [regex]::Escape($OldRoot) + '[/\\]secrets\.dpapi|' + [regex]::Escape($oldNorm) + ')([''"]?\s*)$'
        if ([regex]::IsMatch($cfgText, $pattern)) {
            $replacementValue = if ($cfgText -match '(?i)%LOCALAPPDATA%[/\\]LiteGateway[/\\]secrets\.dpapi') { '%LOCALAPPDATA%/SwopWay/secrets.dpapi' } else { $newNorm }
            $newCfg = [regex]::Replace($cfgText, $pattern, ('$1' + $replacementValue + '$3'))
            if (-not (Test-StrEq $newCfg $cfgText)) {
                Write-TextAtomicFile $ClaudeConfigPath $newCfg 'swopway-claude-config-migrate'
                $configUpdated = $true
            }
        }
    }

    $marker = (@{ migratedAt = [DateTime]::UtcNow.ToString('o'); source = 'LiteGateway'; copiedFiles = $copiedFiles; configUpdated = $configUpdated } | ConvertTo-Json -Compress)
    Write-TextAtomicFile $markerPath $marker 'swopway-migrate-marker'
    return @{ Ok = $true; Migrated = $true; ConfigUpdated = $configUpdated; CopiedFiles = $copiedFiles; Reason = 'Migrated' }
}

function Invoke-SwopWayCodexMigration([string]$CodexRoot = '') {
    if (-not $CodexRoot) { $CodexRoot = Get-LiteGatewayCodexRoot }
    $oldDir = Join-Path $CodexRoot 'lite-gateway'
    $newDir = Join-Path $CodexRoot 'swopway'
    $oldSecure = Join-Path $oldDir 'secure.json'
    $newSecure = Join-Path $newDir 'secure.json'
    if ((Test-Path -LiteralPath $newSecure) -or (-not (Test-Path -LiteralPath $oldSecure))) {
        return @{ Ok = $true; Migrated = $false; ConfigUpgraded = $false; Reason = 'NotNeeded' }
    }

    foreach ($pName in @('.tray-hot-pending.json', '.tray-direct-restart-pending.json', '.tray-pending.json')) {
        if (Test-Path -LiteralPath (Join-Path $CodexRoot $pName)) {
            return @{ Ok = $false; Migrated = $false; ConfigUpgraded = $false; Reason = 'PendingTransaction'; Error = "检测到 Codex 存在未完成事务（$pName），已中止自动迁移并保留原现场。" }
        }
    }

    $oldRuntime = Join-Path $oldDir 'runtime.json'
    if (Test-Path -LiteralPath $oldRuntime) {
        try {
            $rtDoc = ConvertFrom-JsonSafe ([IO.File]::ReadAllText($oldRuntime, [Text.UTF8Encoding]::new($false)))
            $rtPid = if ($rtDoc) { [int](Get-ObjProp $rtDoc 'pid') } else { 0 }
            $rtTicks = if ($rtDoc) { [string](Get-ObjProp $rtDoc 'startTicks') } else { '' }
            if ($rtPid -gt 0 -and (Get-Command Get-LiteGatewayOsProcessInfo -ErrorAction SilentlyContinue)) {
                $info = Get-LiteGatewayOsProcessInfo $rtPid
                if ($info -and [bool]$info.Exists -and ((-not $rtTicks) -or (Test-StrEq ([string]$info.StartTicks) $rtTicks))) {
                    return @{ Ok = $false; Migrated = $false; ConfigUpgraded = $false; Reason = 'LegacyGatewayRunning'; Error = '检测到旧 Codex 网关（lite-gateway）仍在运行，已中止目录自动迁移。' }
                }
            }
        } catch { }
    }

    New-Item -ItemType Directory -Force -Path $newDir | Out-Null
    $srcHash = Get-FileSha256 $oldSecure
    $tmpSecure = $newSecure + '.migrating.' + [Guid]::NewGuid().ToString('N')
    Copy-Item -LiteralPath $oldSecure -Destination $tmpSecure -Force
    $dstHash = Get-FileSha256 $tmpSecure
    if (-not (Test-StrEq $srcHash $dstHash)) {
        Remove-Item -LiteralPath $tmpSecure -Force -ErrorAction SilentlyContinue
        return @{ Ok = $false; Migrated = $false; ConfigUpgraded = $false; Reason = 'ChecksumMismatch'; Error = '复制 Codex 凭据库时 SHA-256 校验失败，已中止迁移并保留原文件。' }
    }
    Set-LiteGatewayUserOnlyAclSafe $tmpSecure
    Move-Item -LiteralPath $tmpSecure -Destination $newSecure -Force
    Set-LiteGatewayUserOnlyAclSafe $newSecure

    $oldActive = Join-Path $oldDir 'active.json'
    if (Test-Path -LiteralPath $oldActive -PathType Leaf) {
        Copy-Item -LiteralPath $oldActive -Destination (Join-Path $newDir 'active.json') -Force
    }
    foreach ($rtFile in @(Get-ChildItem -LiteralPath $oldDir -Filter 'routes*.json' -File -ErrorAction SilentlyContinue)) {
        Copy-Item -LiteralPath $rtFile.FullName -Destination (Join-Path $newDir $rtFile.Name) -Force
    }
    $oldRoutesDir = Join-Path $oldDir 'routes'
    if (Test-Path -LiteralPath $oldRoutesDir -PathType Container) {
        $newRoutesDir = Join-Path $newDir 'routes'
        New-Item -ItemType Directory -Force -Path $newRoutesDir | Out-Null
        Copy-Item -Path (Join-Path $oldRoutesDir '*') -Destination $newRoutesDir -Recurse -Force -ErrorAction SilentlyContinue
    }

    $oldCatalog = Join-Path $CodexRoot 'lite-gateway-models.json'
    $newCatalog = Join-Path $CodexRoot 'swopway-models.json'
    if ((Test-Path -LiteralPath $oldCatalog -PathType Leaf) -and (-not (Test-Path -LiteralPath $newCatalog))) {
        Copy-Item -LiteralPath $oldCatalog -Destination $newCatalog -Force
    }
    $oldManaged = Join-Path $CodexRoot '.tray-lite-gateway.json'
    $newManaged = Join-Path $CodexRoot '.tray-swopway.json'
    if ((Test-Path -LiteralPath $oldManaged -PathType Leaf) -and (-not (Test-Path -LiteralPath $newManaged))) {
        $mText = [IO.File]::ReadAllText($oldManaged, [Text.UTF8Encoding]::new($false))
        $mText = $mText -replace 'lite-gateway-models\.json', 'swopway-models.json'
        Write-TextAtomicFile $newManaged $mText 'swopway-managed-migrate'
    }

    $configUpgraded = $false
    $cfgPath = Join-Path $CodexRoot 'config.toml'
    if (Test-Path -LiteralPath $cfgPath -PathType Leaf) {
        $cfgText = [IO.File]::ReadAllText($cfgPath, [Text.UTF8Encoding]::new($false))
        $prov = Get-TopLevelValue $cfgText 'model_provider'
        $hasLegacySec = (@(Get-ConfigSections $cfgText | Where-Object { $_.Name -eq 'model_providers.lite_gateway' }).Count -gt 0)
        if ($prov -eq 'lite_gateway' -or $hasLegacySec) {
            $snap = $null
            try { $snap = Get-ClientProcessSnapshot } catch { $snap = $null }
            if ($null -eq $snap -or -not [bool]$snap.Valid) {
                return @{ Ok = $true; Migrated = $true; ConfigUpgraded = $false; Reason = 'ClientUnverified' }
            }
            if ([bool]$snap.Running) {
                return @{ Ok = $true; Migrated = $true; ConfigUpgraded = $false; Reason = 'ClientRunningDeferred' }
            }
            $savedRoot = $script:codexRoot
            try {
                $script:codexRoot = $CodexRoot
                $store = Read-LiteGatewaySecureStore
                $managed = Get-LiteGatewayManagedState
                $localToken = [string]$store.LocalToken
                if ($localToken) {
                    $newCfg = if ($prov -eq 'lite_gateway') {
                        $modelVal = Get-TopLevelValue $cfgText 'model'
                        if (-not $modelVal) { $modelVal = 'gpt-5' }
                        Apply-LiteGatewayApiConfig $cfgText $modelVal $localToken $managed
                    } else {
                        Set-LiteGatewayProviderSectionText $cfgText $localToken $managed
                    }
                    Write-TextAtomicFile $cfgPath $newCfg 'swopway-codex-config-migrate'
                    $readback = [IO.File]::ReadAllText($cfgPath, [Text.UTF8Encoding]::new($false))
                    $hasNewSec = (@(Get-ConfigSections $readback | Where-Object { $_.Name -eq 'model_providers.swopway' }).Count -eq 1)
                    if ($hasNewSec -and ($prov -ne 'lite_gateway' -or (Get-TopLevelValue $readback 'model_provider') -eq 'swopway')) {
                        Write-TextAtomicFile $newManaged (ConvertTo-LiteGatewayManagedStateText $managed) 'swopway-managed-save'
                        $configUpgraded = $true
                    }
                }
            } catch {
                return @{ Ok = $true; Migrated = $true; ConfigUpgraded = $false; Reason = 'ConfigUpgradeSkipped'; Error = [string]$_.Exception.Message }
            } finally {
                $script:codexRoot = $savedRoot
            }
        }
    }

    return @{ Ok = $true; Migrated = $true; ConfigUpgraded = $configUpgraded; Reason = 'Migrated' }
}
