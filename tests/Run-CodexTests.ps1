# Regression tests for Lite Gateway for Codex.
# Pure ASCII, no BOM (PowerShell 5.1 treats BOM-less UTF-8 as GBK).
#
# Run from the repository root:
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\Run-Tests.ps1
#
# Every case builds its own workspace under %TEMP%. The script never touches
# the real ~\.codex files, never stops the real client and never calls upstream.

param([switch]$Keep, [string]$Only)

$ErrorActionPreference = "Stop"

$projectRoot = Split-Path $PSScriptRoot -Parent
$srcDir = Join-Path $projectRoot "src\tray"

# ---------------------------------------------------------------- load source
# Dot-source each function at TOP LEVEL. Doing this inside a helper function
# would define the functions in that helper's local scope, which disappears
# when it returns (the first version of this file made exactly that mistake).
function Get-SourceFunctionTexts([string]$path) {
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) {
        throw ("cannot parse " + $path + ": " + $errors[0].Message)
    }
    $funcs = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)
    foreach ($f in $funcs) { Write-Output $f.Extent.Text }
}

foreach ($text in @(Get-SourceFunctionTexts (Join-Path $srcDir "tray.ps1"))) {
    . ([scriptblock]::Create($text))
}
foreach ($text in @(Get-SourceFunctionTexts (Join-Path $srcDir "settings.ps1"))) {
    . ([scriptblock]::Create($text))
}
foreach ($text in @(Get-SourceFunctionTexts (Join-Path $srcDir "claude_ctl.ps1"))) {
    . ([scriptblock]::Create($text))
}

foreach ($text in @(Get-SourceFunctionTexts (Join-Path $srcDir "codex_ctl.ps1"))) {
    . ([scriptblock]::Create($text))
}
foreach ($text in @(Get-SourceFunctionTexts (Join-Path $srcDir "diagnostics.ps1"))) {
    . ([scriptblock]::Create($text))
}

# Keep the production Stop-Codex classifier available for 021 lower-level
# tests while the regular switch tests use the Stop-Codex double below.
$script:productionStopCodex = [scriptblock]::Create(((Get-Command Stop-Codex).ScriptBlock.ToString()))

$script:productionStartCodex = [scriptblock]::Create(((Get-Command Start-Codex).ScriptBlock.ToString()))

# ---------------------------------------------------------------- test doubles
$script:testRoot = Join-Path $env:TEMP ("mpsc-r-" + [Guid]::NewGuid().ToString("N").Substring(0, 12))
$script:workspaceNumber = 0
New-Item -ItemType Directory -Path $script:testRoot | Out-Null

$script:logLines = [System.Collections.ArrayList]::Synchronized((New-Object System.Collections.ArrayList))
$script:test = @{
    Running = $false
    StopCalls = 0
    StartCalls = 0
    StartResult = $true
    StartThrows = $false
    OnStop = $null
    AfterStopText = $null
    CloseSeconds = 1
    SnapshotInvalid = $false
}
$script:passCount = 0
$script:failCount = 0
$utf8 = New-Object System.Text.UTF8Encoding($false)

function Write-TrayLog([string]$msg) {
    if ($msg.Length -gt 600) { $msg = $msg.Substring(0, 600) }
    [void]$script:logLines.Add($msg)
}

function Test-ClientRunning {
    return [bool]$script:test.Running
}

function Stop-Codex {
    param($ApprovedSnapshot = $null)
    $script:test.StopCalls++
    if ($null -ne $ApprovedSnapshot) { $script:test.LastStopSnapshot = $ApprovedSnapshot }
    $approvedKey = ""
    if ($null -ne $ApprovedSnapshot) { $approvedKey = [string]$ApprovedSnapshot.Key }
    $script:test.Running = $false
    if ($script:test.OnStop) {
        $onStopSb = if ($script:test.OnStop -is [scriptblock]) { [scriptblock]::Create($script:test.OnStop.ToString()) } else { $script:test.OnStop }
        & $onStopSb
    }
    if ($approvedKey) {
        $nowSnap = Get-ClientProcessSnapshot
        if ([bool]$nowSnap.Running -and -not (Test-StrEq ([string]$nowSnap.Key) $approvedKey)) {
            $script:test.NewInstancePreserved = $true
            throw "CLIENT_REPLACED"
        }
    }
    return [int]$script:test.CloseSeconds
}

# 021: lower-level process action stubs used by production Stop-Codex tests.
$script:procStub = @{
    Candidates = @()
    Closed = New-Object System.Collections.ArrayList
    Killed = New-Object System.Collections.ArrayList
    OnCandidate = $null
    OnClose = $null
    OnKill = $null
}
function Get-CodexProcessCandidates {
    if ($script:procStub.OnCandidate) { return @(& $script:procStub.OnCandidate) }
    return @($script:procStub.Candidates)
}
function Close-CodexProcessWindow($proc) {
    [void]$script:procStub.Closed.Add($proc)
    if ($script:procStub.OnClose) { & $script:procStub.OnClose $proc }
}
function Stop-CodexProcessInstance($proc) {
    [void]$script:procStub.Killed.Add($proc)
    if ($script:procStub.OnKill) { & $script:procStub.OnKill $proc }
}

function Start-Codex {
    $script:test.StartCalls++
    if ($script:test.VerifyGatewayBeforeStart) {
        function Start-Process { throw "UNEXPECTED_REAL_CLIENT_LAUNCH" }
        return & $script:productionStartCodex
    }
    if ($script:test.StartThrows) { throw "INJECTED_START_FAILURE" }
    $script:test.Running = [bool]$script:test.StartResult
    return [bool]$script:test.StartResult
}

# Bridge/RPC doubles: tests must never launch codex or contact the real
# desktop instance. They are plain functions (no cross-runspace scriptblocks)
# so the async switch worker can use the same fixed responses.
$script:fakeHot = $null
function Open-CodexBridge([int]$timeoutMs = 3000) {
    if (-not $script:fakeHot) {
        $script:lastBridgeFailure = @{ Kind = "CapabilityUnavailable"; Code = "EndpointUnavailable" }
        return $null
    }
    if ($script:fakeHot.OpenReturnsNull) {
        $kind = [string]$script:fakeHot.OpenFailureKind
        $code = [string]$script:fakeHot.OpenFailureCode
        if (-not $kind) { $kind = "CapabilityUnavailable" }
        if (-not $code) { $code = "EndpointUnavailable" }
        $script:lastBridgeFailure = @{ Kind = $kind; Code = $code }
        return $null
    }
    if ([int]$script:fakeHot.SlowMs -gt 0) { Start-Sleep -Milliseconds ([int]$script:fakeHot.SlowMs) }
    $script:fakeHot.Opens++
    return @{ Fake = $true; Seq = $script:fakeHot.Opens }
}
function Invoke-CodexRpc($bridge, [string]$method, $params = @{}, [int]$timeoutMs = 3000) {
    if (-not $script:fakeHot) { throw "RPC_UNAVAILABLE" }
    [void]$script:fakeHot.Calls.Add(@{ Method = $method; Params = $params })
    if ([int]$script:fakeHot.SlowRpcMs -gt 0) { Start-Sleep -Milliseconds ([int]$script:fakeHot.SlowRpcMs) }
    if ($method -eq "modelProvider/list") {
        if ([int]$script:fakeHot.FailListRemaining -gt 0) {
            $script:fakeHot.FailListRemaining = [int]$script:fakeHot.FailListRemaining - 1
            throw "RPC_TIMEOUT"
        }
        $items = @(
            @{ id = "openai"; name = "OpenAI"; canEdit = $false; settings = @{} },
            @{ id = "deepseek"; name = "deepseek"; canEdit = $true; settings = @{} },
            @{ id = "glm"; name = "glm"; canEdit = $true; settings = @{} },
            @{ id = "minimax"; name = "minimax"; canEdit = $true; settings = @{} }
        )
        return @{
            canChangeDefault = [bool]$script:fakeHot.CanChangeDefault
            defaultProviderId = [string]$script:fakeHot.Provider
            data = $items
        }
    }
    if ($method -eq "config/read") {
        $layers = @()
        if ($script:fakeHot.LayerMode -eq "ok") {
            $layers = @(@{
                name = @{ type = "user"; file = $script:cfg; profile = $null }
                version = [string]$script:fakeHot.Version
                config = @{}
            })
        } elseif ($script:fakeHot.LayerMode -eq "wrongpath") {
            $layers = @(@{
                name = @{ type = "user"; file = ($script:cfg + ".other"); profile = $null }
                version = [string]$script:fakeHot.Version
                config = @{}
            })
        }
        $cfgObj = @{
            model_provider = [string]$script:fakeHot.Provider
            model = [string]$script:fakeHot.Model
        }
        if ($script:fakeHot.EffectiveProviders) {
            $cfgObj["model_providers"] = $script:fakeHot.EffectiveProviders
        }
        return @{ config = $cfgObj; layers = $layers }
    }
    if ($method -eq "config/batchWrite") {
        [void]$script:fakeHot.Writes.Add($params)
        if ($script:fakeHot.VersionConflict) { throw "RPC_ERROR:versionConflict" }
        if ($script:fakeHot.Overridden) {
            return @{ status = "okOverridden"; filePath = $script:cfg; version = [string]$script:fakeHot.Version }
        }
        $text = [IO.File]::ReadAllText($script:cfg)
        $np = $script:fakeHot.Provider
        $nm = $script:fakeHot.Model
        foreach ($e in @($params["edits"])) {
            $k = [string]$e["keyPath"]
            $v = [string]$e["value"]
            $text = Set-TopLevelValue $text $k $v
            if ($k -eq "model_provider") { $np = $v }
            elseif ($k -eq "model") { $nm = $v }
        }
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [IO.File]::WriteAllText($script:cfg, $text, $utf8NoBom)
        $script:fakeHot.Version = "v2"
        if (-not $script:fakeHot.ServiceStaleAfterWrite) {
            $script:fakeHot.Provider = $np
            $script:fakeHot.Model = $nm
        }
        if ([int]$script:fakeHot.ArmListFailuresAfterWrite -gt 0) {
            $script:fakeHot.FailListRemaining = [int]$script:fakeHot.ArmListFailuresAfterWrite
            $script:fakeHot.ArmListFailuresAfterWrite = 0
        }
        if ($script:fakeHot.TimeoutAfterWrite) { throw "RPC_TIMEOUT" }
        return @{
            status = "ok"
            filePath = [string]$script:fakeHot.WriteResultFilePath
            version = [string]$script:fakeHot.Version
        }
    }
    if ($method -eq "account/read") { return @{ account = @{ type = "chatgpt" } } }
    if ($method -eq "thread/loaded/list") {
        $ids = @()
        if ($null -ne $script:fakeHot.LoadedThreadIds) { $ids = @($script:fakeHot.LoadedThreadIds) }
        return @{ data = $ids }
    }
    throw "RPC_ERROR:unsupported"
}
function Close-CodexBridge($bridge) {
    if ($script:fakeHot) { $script:fakeHot.Closes++ }
}
# Desktop observation input double: production judgment functions stay intact,
# only the OS/desktop observation source is replaced during tests.
function Get-HotDesktopObservation($binding) {
    if ($script:fakeDesktopObservation) { return $script:fakeDesktopObservation }
    return @{
        Ok = $false
        MainPid = ""
        MainStartTicks = ""
        KnownSessionId = ""
        ChangedFrom = @()
        ExpectedLoaded = @()
        Code = "DesktopProofUnavailable"
        Reason = "test observation missing"
    }
}

# ---------------------------------------------------------------- fixtures
function Write-Utf8([string]$path, [string]$text) {
    [IO.File]::WriteAllText($path, $text, (New-Object System.Text.UTF8Encoding($false)))
}

function Read-Text([string]$path) {
    return [IO.File]::ReadAllText($path)
}

function New-ConfigText([string]$provider, [string]$model) {
    $t = @'
model = "__MODEL__"
model_provider = "__PROVIDER__"

[model_providers.deepseek]
name = "deepseek"
base_url = "https://api.deepseek.com/"
wire_api = "responses"
experimental_bearer_token = "sk-ds"

[model_providers.glm]
name = "glm"
base_url = "https://open.bigmodel.cn/api/v1"
wire_api = "responses"
experimental_bearer_token = "sk-glm"

[model_providers.minimax]
name = "minimax"
base_url = "https://api.minimax.cn/v1"
wire_api = "responses"
experimental_bearer_token = "sk-mm"
'@
    return $t.Replace("__MODEL__", $model).Replace("__PROVIDER__", $provider)
}

function New-CatalogDocument([int]$padBytes) {
    # Priorities and reasoning levels mirror what Apply-CatalogDocument would
    # generate for the default rows, so an unchanged save is a true no-op.
    $defs = @(
        @{ Slug = "gpt-6.3-astra";  Display = "GPT-6.3 Astra";   Vis = "list"; Prio = 1;   Levels = @("low") },
        @{ Slug = "deepseek-flash"; Display = "DeepSeek Flash";  Vis = "list"; Prio = 101; Levels = @("low", "high") },
        @{ Slug = "glm-5.3-flash";  Display = "GLM-5.3-Flash";   Vis = "list"; Prio = 102; Levels = @("low", "high") },
        @{ Slug = "MiniMax-M4";     Display = "MiniMax-M4";      Vis = "list"; Prio = 103; Levels = @("low", "medium") },
        @{ Slug = "hidden-x";       Display = "Hidden";          Vis = "hide"; Prio = 201; Levels = @("low") }
    )
    $desc = @{
        low = "Fast responses with lighter reasoning"
        medium = "Balances speed and reasoning depth for everyday tasks"
        high = "Greater reasoning depth for complex problems"
    }
    $models = New-Object System.Collections.ArrayList
    foreach ($d in $defs) {
        $levels = New-Object System.Collections.ArrayList
        foreach ($lv in @($d.Levels)) {
            [void]$levels.Add([ordered]@{ effort = [string]$lv; description = [string]$desc[[string]$lv] })
        }
        [void]$models.Add([ordered]@{
            slug = [string]$d.Slug
            display_name = [string]$d.Display
            visibility = [string]$d.Vis
            priority = [int]$d.Prio
            supported_reasoning_levels = $levels.ToArray()
            default_reasoning_level = "low"
            base_instructions = "x"
            context_window = 1000
        })
    }
    if ($padBytes -gt 0) {
        $models[0]["base_instructions"] = ("x" * $padBytes)
    }
    return [ordered]@{ models = $models.ToArray() }
}

function New-ProviderRows {
    return @(
        @{
            Label = "OpenAI"; Provider = "openai"; Preset = "gpt-6.3-astra"; Builtin = $true
            BaseUrl = ""; WireApi = "responses"; Token = ""; Models = @()
        },
        @{
            Label = "DeepSeek"; Provider = "deepseek"; Preset = "deepseek-flash"; Builtin = $false
            BaseUrl = "https://api.deepseek.com/"; WireApi = "responses"; Token = "sk-ds"
            Models = @(@{ Slug = "deepseek-flash"; Display = "DeepSeek Flash"; Levels = @("low", "high"); Default = "low" })
        },
        @{
            Label = "BigModel"; Provider = "glm"; Preset = "glm-5.3-flash"; Builtin = $false
            BaseUrl = "https://open.bigmodel.cn/api/v1"; WireApi = "responses"; Token = "sk-glm"
            Models = @(@{ Slug = "glm-5.3-flash"; Display = "GLM-5.3-Flash"; Levels = @("low", "high"); Default = "low" })
        },
        @{
            Label = "MiniMax"; Provider = "minimax"; Preset = "MiniMax-M4"; Builtin = $false
            BaseUrl = "https://api.minimax.cn/v1"; WireApi = "responses"; Token = "sk-mm"
            Models = @(@{ Slug = "MiniMax-M4"; Display = "MiniMax-M4"; Levels = @("low", "medium"); Default = "low" })
        }
    )
}

function Set-Workspace([string]$name) {
    # PowerShell 5.1 FileStream paths must fit even with a long sandbox TEMP.
    $script:workspaceNumber++
    $dir = Join-Path $script:testRoot ([string]$script:workspaceNumber)
    New-Item -ItemType Directory -Path $dir | Out-Null
    if ($Keep) { Write-Host ("workspace " + $script:workspaceNumber + ": " + $name) }

    $script:cfg = Join-Path $dir "config.toml"
    $script:catalog = Join-Path $dir "models.json"
    $script:providersFile = Join-Path $dir ".tray-providers.json"
    $script:lastModelFile = Join-Path $dir ".tray-last-model.json"
    $script:pendingFile = Join-Path $dir ".tray-pending.json"
    $script:codexRoot = $dir
    $script:appDir = $dir
    $script:templateFile = Join-Path $srcDir "model-template.json"

    $script:procName = "ChatGPT"
    $script:appName = "SwopWay"
    $script:builtinProviders = @("openai")
    $script:testHooks = $null
    $script:writeBlocked = $false
    $script:writeBlockedReason = ""
    $script:writeLocked = $false
    $script:busy = $false
    $script:logLines.Clear()

    $script:test.Running = $false
    $script:test.StopCalls = 0
    $script:test.StartCalls = 0
    $script:test.StartResult = $true
    $script:test.StartThrows = $false
    $script:test.VerifyGatewayBeforeStart = $false
    $script:test.OnStop = $null
    $script:test.AfterStopText = $null
    $script:test.CloseSeconds = 1
    $script:test.ClientKey = "test-client"
    $script:test.SnapshotInvalid = $false
    $script:test.LastStopSnapshot = $null
    $script:test.NewInstancePreserved = $false
    $script:procStub.Candidates = @()
    $script:procStub.Closed.Clear()
    $script:procStub.Killed.Clear()
    $script:procStub.OnCandidate = $null
    $script:procStub.OnClose = $null
    $script:procStub.OnKill = $null
    $script:hotCapability = $null
    $script:hotPending = $null
    $script:hotPendingStatus = "missing"
    $script:hotPendingCorruptReason = ""
    $script:hotVerifiedProfiles = @()
    $script:hotTestData = $null
    $script:lastBridgeFailure = $null
    $script:fakeHot = $null
    $script:fakeDesktopObservation = $null
    $script:switchJob = $null
    $script:switchTimer = $null
    $script:switchUiAcquired = $false
    $script:startupVerifyJob = $null
    $script:startupVerifyTimer = $null
    $script:workerSourceDir = $srcDir
    return $dir
}

# Legacy direct-connection fixture: config.toml uses a third-party provider
# directly, so Save-ProviderSetup still maintains models.json for compatibility.
function Initialize-LegacyCase([string]$name, [int]$padBytes = 0) {
    $previous = $script:legacyFixture
    $script:legacyFixture = $true
    try { return (Initialize-Case $name $padBytes) }
    finally { $script:legacyFixture = $previous }
}
$script:legacyFixture = $false

function Initialize-Case([string]$name, [int]$padBytes = 0) {
    $dir = Set-Workspace $name
    $rows = New-ProviderRows
    $cfgText = if ($script:legacyFixture) { New-ConfigText "glm" "glm-5.3-flash" } else { New-ConfigText "openai" "gpt-6.3-astra" }
    Write-Utf8 $script:cfg $cfgText
    Write-Utf8 $script:catalog (ConvertTo-JsonPrettyText (New-CatalogDocument $padBytes))
    Write-Utf8 $script:providersFile (ConvertTo-JsonPrettyText (ConvertTo-ProviderDocument $rows))
    return @{ Dir = $dir; Rows = $rows }
}

function Get-Baseline {
    $exists = Test-Path -LiteralPath $script:providersFile
    $catExists = Test-Path -LiteralPath $script:catalog
    return @{
        CfgText          = Read-Text $script:cfg
        CatalogText      = $(if ($catExists) { Read-Text $script:catalog } else { $null })
        ProvidersText    = $(if ($exists) { Read-Text $script:providersFile } else { $null })
        ProvidersExisted = $exists
    }
}

function Find-Row($rows, [string]$provider) {
    return @($rows | Where-Object { [string]$_.Provider -eq $provider }) | Select-Object -First 1
}

function Add-RowModel($row, $model) {
    $list = New-Object System.Collections.ArrayList
    foreach ($m in @($row.Models)) { [void]$list.Add($m) }
    [void]$list.Add($model)
    $row.Models = $list.ToArray()
}

function Get-FileHashHex([string]$path) {
    return (Get-FileSha256 $path)
}

function Get-TargetPath([string]$kind) {
    switch ($kind) {
        "config"    { return $script:cfg }
        "catalog"   { return $script:catalog }
        "providers" { return $script:providersFile }
    }
    throw ("unknown target kind: " + $kind)
}

function Find-JournalKindIndex($doc, [string]$kind) {
    $list = @($doc["files"])
    for ($i = 0; $i -lt $list.Count; $i++) {
        if ([string]$list[$i]["kind"] -eq $kind) { return $i }
    }
    throw ("journal entry not found: " + $kind)
}

function Get-TargetHashes {
    return @{
        config    = Get-FileSha256 $script:cfg
        catalog   = Get-FileSha256 $script:catalog
        providers = Get-FileSha256 $script:providersFile
    }
}

# Change all three managed files so a committed batch really has three targets.
function Set-AllThreeChanges($rows) {
    $rows[1].Models[0].Display = "DeepSeek Flash X"
    $rows[1].BaseUrl = "https://api.deepseek.com/vX"
    $rows[1].Label = "DeepSeek X"
}

function Assert-WritesBlocked {
    $rows = New-ProviderRows
    $null = Assert-Throws { Switch-Provider "DeepSeek" } "switch must be rejected while writes are blocked"
    $null = Assert-Throws { Save-ProviderSetup $rows @(ConvertTo-OldRowsSnapshot $rows) (Get-Baseline) } "save must be rejected while writes are blocked"
}

function Chars([int[]]$codes) {
    return (-join ($codes | ForEach-Object { [char]$_ }))
}

# ---------------------------------------------------------------- assertions
function Assert-True([bool]$cond, [string]$msg) {
    if (-not $cond) { throw ("assertion failed: " + $msg) }
}

function Assert-Throws([scriptblock]$body, [string]$msg) {
    try { & $body } catch { return $_.Exception.Message }
    throw ("assertion failed (expected an exception): " + $msg)
}

function Assert-FileText([string]$path, [string]$expected, [string]$msg) {
    $actual = Read-Text $path
    if (-not (Test-StrEq $actual $expected)) { throw ("assertion failed: " + $msg) }
}

function Assert-FilesEqual($before, [string]$msg) {
    Assert-True ((Get-FileHashHex $script:cfg) -eq $before.Cfg) ($msg + " (config)")
    Assert-True ((Get-FileHashHex $script:catalog) -eq $before.Catalog) ($msg + " (catalog)")
    $now = if (Test-Path -LiteralPath $script:providersFile) { Get-FileHashHex $script:providersFile } else { $null }
    Assert-True ($now -eq $before.Providers) ($msg + " (providers)")
}

function Get-Hashes {
    return @{
        Cfg = (Get-FileHashHex $script:cfg)
        Catalog = (Get-FileHashHex $script:catalog)
        Providers = $(if (Test-Path -LiteralPath $script:providersFile) { Get-FileHashHex $script:providersFile } else { $null })
    }
}

function Get-BackupNames {
    return @(Get-ChildItem -LiteralPath (Split-Path $script:cfg -Parent) -Filter "*.bak-*" -ErrorAction SilentlyContinue |
        ForEach-Object { $_.Name })
}

function Get-BackupFingerprints {
    return @(Get-ChildItem -LiteralPath (Split-Path $script:cfg -Parent) -Filter "*.bak-*" -ErrorAction SilentlyContinue |
        Sort-Object Name |
        ForEach-Object { $_.Name + "=" + (Get-FileSha256 $_.FullName) })
}

function Run-Case([string]$id, [scriptblock]$body) {
    if ($Only -and $id -ne $Only) { return }
    $script:legacyFixture = $false
    try {
        & $body
        $script:passCount++
        Write-Host ("PASS  " + $id)
    } catch {
        $script:failCount++
        Write-Host ("FAIL  " + $id + " : " + $_.Exception.Message)
        $stack = ($_.ScriptStackTrace -replace "`r?`n", " <- ")
        if ($stack) { Write-Host ("      at " + $stack) }
    }
}

# ================================================================ T01
Run-Case "T01" {
    # Replace fails during a switch: the original config must be byte-identical.
    $fx = Initialize-Case "T01-switch"
    $before = Get-Hashes
    $script:test.Running = $true
    $script:testHooks = @{ FailReplace = $true }
    $msg = Assert-Throws { Switch-Provider "DeepSeek" } "switch with failing Replace"
    Assert-True ($msg.Length -gt 0) "switch reports a reason"
    Assert-FilesEqual $before "switch failure leaves files untouched"
    Assert-True (-not (Test-Path -LiteralPath $script:pendingFile)) "no recovery journal left"
    Assert-True (@(Get-ChildItem -LiteralPath $fx.Dir -Filter "*.tmp-*" -Force -ErrorAction SilentlyContinue).Count -eq 0) "no temp files left"

    # Same failure during a settings save.
    $fx = Initialize-Case "T01-save"
    $before = Get-Hashes
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].Models[0].Display = "DeepSeek Flash 2"
    $script:testHooks = @{ FailReplace = $true }
    $msg = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } "save with failing Replace"
    Assert-True ($msg.Length -gt 0) "save reports a reason"
    Assert-FilesEqual $before "save failure leaves files untouched"
    Assert-True (-not (Test-Path -LiteralPath $script:pendingFile)) "no recovery journal after save failure"
}

# ================================================================ T02
Run-Case "T02" {
    # First creation of the providers file succeeds through File.Move.
    $fx = Initialize-Case "T02-create"
    Remove-Item -LiteralPath $script:providersFile -Force
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].Models[0].Display = "DeepSeek Flash 2"
    $base = Get-Baseline
    $res = Save-ProviderSetup $rows $old $base
    Assert-True ($res.ProvidersChanged) "providers file counted as changed"
    Assert-True (Test-Path -LiteralPath $script:providersFile) "providers file created"

    # A target that appears between prepare and commit is a conflict, not an overwrite.
    $fx = Initialize-Case "T02-conflict"
    Remove-Item -LiteralPath $script:providersFile -Force
    $base = Get-Baseline
    $script:testHooks = @{ BeforeCommit = { param($ch) if ($ch.Kind -eq "providers") { Write-Utf8 $script:providersFile "EXTERNAL" } } }
    $msg = Assert-Throws { Save-ProviderSetup (New-ProviderRows) @(ConvertTo-OldRowsSnapshot (New-ProviderRows)) $base } "target created before commit"
    Assert-True ($msg.Length -gt 0) "conflict is reported"
    Assert-FileText $script:providersFile "EXTERNAL" "external file preserved"
    Assert-True (-not (Test-Path -LiteralPath $script:pendingFile)) "journal cleaned after conflict"

    # A last-model write failure must not break the already written main config.
    $fx = Initialize-Case "T02-lastmodel"
    $cfgBefore = Read-Text $script:cfg
    $script:lastModelFile = Join-Path $fx.Dir "missing-dir\last.json"
    Save-LastModels @{ deepseek = "deepseek-flash" }
    Assert-FileText $script:cfg $cfgBefore "main config untouched by last-model failure"
    # Use Contains with a literal marker: -like "*[warn]*" also matches any single
    # bracketed character, so a normal log line could pass it.
    $lastWarn = $script:logLines[$script:logLines.Count - 1]
    Assert-True ($lastWarn.Contains("[warn] last-model-write")) "last-model failure is logged with its marker"
    Assert-True (-not ("[manage] config=False".Contains("[warn] last-model-write"))) "normal log cannot pass the marker check"
}

# ================================================================ T03
Run-Case "T03" {
    # Fail at each commit position; every file must return to its original bytes.
    # Legacy direct-connection path still maintains models.json.
    $script:legacyFixture = $true
    foreach ($kind in @("catalog", "providers", "config")) {
        $fx = Initialize-Case ("T03-" + $kind)
        $before = Get-Hashes
        $rows = New-ProviderRows
        $old = @(ConvertTo-OldRowsSnapshot $rows)
        $rows[1].Models[0].Display = "DeepSeek Flash 2"
        $rows[1].Label = "DeepSeek X"
        $rows[1].BaseUrl = "https://api.deepseek.com/v2"
        $script:testHooks = @{ FailCommitKind = $kind }
        $null = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } ("commit failure at " + $kind)
        Assert-FilesEqual $before ("rollback after " + $kind + " failure")
        Assert-True (-not (Test-Path -LiteralPath $script:pendingFile)) ("journal cleaned after " + $kind)
    }

    # Failure at the post-commit readback also rolls back.
    $fx = Initialize-Case "T03-verify"
    $before = Get-Hashes
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].Models[0].Display = "DeepSeek Flash 2"
    $script:testHooks = @{ FailVerifyKind = "catalog" }
    $null = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } "post-commit verification failure"
    Assert-FilesEqual $before "rollback after verification failure"

    # A file that did not exist must be removed again.
    $fx = Initialize-Case "T03-newfile"
    Remove-Item -LiteralPath $script:providersFile -Force
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].Models[0].Display = "DeepSeek Flash 2"
    $script:testHooks = @{ FailVerifyKind = "providers" }
    $null = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } "new providers file verification failure"
    Assert-True (-not (Test-Path -LiteralPath $script:providersFile)) "newly created file removed on rollback"

    # Backup preparation failure changes nothing.
    $fx = Initialize-Case "T03-backup"
    $before = Get-Hashes
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].Models[0].Display = "DeepSeek Flash 2"
    $script:testHooks = @{ FailBackup = $true }
    $null = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } "backup failure"
    Assert-FilesEqual $before "backup failure leaves files untouched"
}

# ================================================================ T04
Run-Case "T04" {
    # Crash after each commit; recovery must restore the baseline, twice.
    # Legacy direct-connection path still maintains models.json.
    $script:legacyFixture = $true
    foreach ($n in @(1, 2, 3)) {
        $fx = Initialize-Case ("T04-crash" + $n)
        $before = Get-Hashes
        $rows = New-ProviderRows
        $old = @(ConvertTo-OldRowsSnapshot $rows)
        $rows[1].Models[0].Display = "DeepSeek Flash 2"
        $rows[1].Label = "DeepSeek X"
        $rows[1].BaseUrl = "https://api.deepseek.com/v2"
        $script:testHooks = @{ CrashAfterCommit = $n }
        $msg = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } ("crash after commit " + $n)
        Assert-True ($msg -eq "MPSC_TEST_CRASH") "crash is simulated"
        Assert-True (Test-Path -LiteralPath $script:pendingFile) "journal survives the crash"
        $script:testHooks = $null
        $r1 = Invoke-PendingRecovery $false
        Assert-True ($r1.Recovered) ("recovery ran after crash " + $n)
        Assert-FilesEqual $before ("baseline restored after crash " + $n)
        Assert-True (-not (Test-Path -LiteralPath $script:pendingFile)) "journal removed after recovery"
        $r2 = Invoke-PendingRecovery $false
        Assert-True (-not $r2.Recovered) "second recovery is a no-op"
    }

    # Crash after the batch is marked committed: keep the new files.
    $fx = Initialize-Case "T04-marked"
    $before = Get-Hashes
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].Models[0].Display = "DeepSeek Flash 2"
    $script:testHooks = @{ CrashAfterMark = $true }
    $msg = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } "crash after mark"
    Assert-True ($msg -eq "MPSC_TEST_CRASH") "mark crash is simulated"
    $script:testHooks = $null
    $r = Invoke-PendingRecovery $false
    Assert-True ($r.Recovered) "committed batch is finished by recovery"
    Assert-True ((Get-FileHashHex $script:catalog) -ne $before.Catalog) "new catalog kept"
    Assert-True (-not (Test-Path -LiteralPath $script:pendingFile)) "journal removed after committed recovery"

    # A file first created by the committed batch must also survive recovery.
    $fx = Initialize-Case "T04-marked-new"
    Remove-Item -LiteralPath $script:providersFile -Force
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].Models[0].Display = "DeepSeek Flash 4"
    $script:testHooks = @{ CrashAfterMark = $true }
    $null = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } "mark crash with a new file"
    $script:testHooks = $null
    $r = Invoke-PendingRecovery $false
    Assert-True ($r.Recovered) "new-file batch is finished by recovery"
    Assert-True (Test-Path -LiteralPath $script:providersFile) "newly created providers file kept"
    Assert-True (-not (Test-Path -LiteralPath $script:pendingFile)) "journal removed after new-file recovery"

    # A committed batch that touches all three files: the journal must record
    # three targets before we test each target individually.
    $fx = Initialize-Case "T04-three-targets"
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    Set-AllThreeChanges $rows
    $script:testHooks = @{ CrashAfterMark = $true }
    $null = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } "three-file mark crash"
    $script:testHooks = $null
    $doc = ConvertFrom-JsonSafe (Read-Text $script:pendingFile)
    $kinds = @(@($doc["files"]) | ForEach-Object { [string]$_["kind"] })
    Assert-True ($kinds.Count -eq 3) "journal records three targets"
    foreach ($k in @("config", "catalog", "providers")) {
        Assert-True ($kinds -contains $k) ("journal records " + $k)
    }

    # Committed batch + external edit of one target: verification fails and
    # NOTHING is rolled back. Before the fix the committed branch fell through
    # into the reverse rollback and partially undid the committed batch.
    foreach ($kind in @("config", "catalog", "providers")) {
        $fx = Initialize-Case ("T04-committed-edit-" + $kind)
        $rows = New-ProviderRows
        $old = @(ConvertTo-OldRowsSnapshot $rows)
        Set-AllThreeChanges $rows
        $script:testHooks = @{ CrashAfterMark = $true }
        $null = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } ("mark crash before editing " + $kind)
        $script:testHooks = $null
        $after = Get-TargetHashes
        $journalHash = Get-FileHashHex $script:pendingFile
        $path = Get-TargetPath $kind
        Write-Utf8 $path "EXTERNAL AFTER COMMIT"
        $editedHash = Get-FileSha256 $path
        $null = Assert-Throws { Invoke-PendingRecovery $false } ("committed batch with edited " + $kind)
        foreach ($k in @("config", "catalog", "providers")) {
            $want = if ($k -eq $kind) { $editedHash } else { $after[$k] }
            Assert-True ((Get-FileSha256 (Get-TargetPath $k)) -eq $want) ("scene kept after editing " + $kind + " (" + $k + ")")
        }
        Assert-True ((Get-FileHashHex $script:pendingFile) -eq $journalHash) "journal digest unchanged"
        Assert-True ($script:writeBlocked) "writes blocked after committed edit"
        $null = Assert-Throws { Invoke-PendingRecovery $false } "second recovery keeps the same scene"
        foreach ($k in @("config", "catalog", "providers")) {
            $want = if ($k -eq $kind) { $editedHash } else { $after[$k] }
            Assert-True ((Get-FileSha256 (Get-TargetPath $k)) -eq $want) ("scene unchanged after second recovery (" + $k + ")")
        }
        Assert-True ((Get-FileHashHex $script:pendingFile) -eq $journalHash) "journal digest unchanged after second recovery"
    }

    # Committed batch with a deleted target: same rule, for each target.
    foreach ($kind in @("config", "catalog", "providers")) {
        $fx = Initialize-Case ("T04-committed-missing-" + $kind)
        $rows = New-ProviderRows
        $old = @(ConvertTo-OldRowsSnapshot $rows)
        Set-AllThreeChanges $rows
        $script:testHooks = @{ CrashAfterMark = $true }
        $null = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } ("mark crash before deleting " + $kind)
        $script:testHooks = $null
        $after = Get-TargetHashes
        $journalHash = Get-FileHashHex $script:pendingFile
        $path = Get-TargetPath $kind
        Remove-Item -LiteralPath $path -Force
        $null = Assert-Throws { Invoke-PendingRecovery $false } ("committed batch with missing " + $kind)
        foreach ($k in @("config", "catalog", "providers")) {
            if ($k -eq $kind) {
                Assert-True (-not (Test-Path -LiteralPath $path)) ("deleted committed file is not recreated: " + $kind)
            } else {
                Assert-True ((Get-FileSha256 (Get-TargetPath $k)) -eq $after[$k]) ("other committed file kept: " + $k)
            }
        }
        Assert-True ((Get-FileHashHex $script:pendingFile) -eq $journalHash) "journal digest unchanged after missing target"
        Assert-True ($script:writeBlocked) "writes blocked after missing committed file"
        $null = Assert-Throws { Invoke-PendingRecovery $false } "second recovery keeps the missing scene"
        Assert-True (-not (Test-Path -LiteralPath $path)) "deleted file stays missing on retry"
        Assert-True ((Get-FileHashHex $script:pendingFile) -eq $journalHash) "journal digest unchanged on retry"
    }

    # Cleanup failure right after a normal commit: new content stays, journal
    # remains, writes are blocked, and a restart can finish the cleanup.
    $fx = Initialize-Case "T04-cleanup-commit"
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    Set-AllThreeChanges $rows
    $before = Get-Hashes
    $script:testHooks = @{ FailJournalDeletePhase = "commit" }
    $msg = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } "commit cleanup failure"
    Assert-True ($msg.Contains("commit")) "commit phase is reported"
    $afterCommit = Get-Hashes
    Assert-True ($afterCommit.Cfg -ne $before.Cfg) "new config kept after commit cleanup failure"
    Assert-True ($afterCommit.Catalog -ne $before.Catalog) "new catalog kept after commit cleanup failure"
    Assert-True ($afterCommit.Providers -ne $before.Providers) "new providers file kept after commit cleanup failure"
    $journalHash = Get-FileHashHex $script:pendingFile
    Assert-True ($script:writeBlocked) "commit cleanup failure blocks writes"
    Assert-WritesBlocked
    Assert-True ((Get-FileHashHex $script:pendingFile) -eq $journalHash) "commit cleanup keeps the journal digest"
    Assert-True ((Get-FileHashHex $script:cfg) -eq $afterCommit.Cfg) "blocked commit leaves config committed"
    Assert-True ((Get-FileHashHex $script:catalog) -eq $afterCommit.Catalog) "blocked commit leaves catalog committed"
    Assert-True ((Get-FileHashHex $script:providersFile) -eq $afterCommit.Providers) "blocked commit leaves providers committed"
    $script:testHooks = $null
    $r = Invoke-PendingRecovery $false
    Assert-True ($r.Recovered) "committed cleanup is retryable after restart"
    Assert-True (-not (Test-Path -LiteralPath $script:pendingFile)) "journal removed by committed retry"
    Assert-True ((Get-FileHashHex $script:cfg) -eq $afterCommit.Cfg) "retry keeps the committed config"
    $r2 = Invoke-PendingRecovery $false
    Assert-True (-not $r2.Recovered) "second restart has no side effects"

    # Cleanup failure after an online rollback: original content stays.
    $fx = Initialize-Case "T04-cleanup-rollback"
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    Set-AllThreeChanges $rows
    $before = Get-Hashes
    $script:testHooks = @{ FailCommitKind = "config"; FailJournalDeletePhase = "rollback" }
    $msg = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } "rollback cleanup failure"
    Assert-True ($msg.Contains("rollback")) "rollback phase is reported"
    Assert-FilesEqual $before "rollback content kept after cleanup failure"
    $journalHash = Get-FileHashHex $script:pendingFile
    Assert-True ($script:writeBlocked) "rollback cleanup failure blocks writes"
    Assert-WritesBlocked
    Assert-True ((Get-FileHashHex $script:pendingFile) -eq $journalHash) "rollback cleanup keeps the journal digest"
    Assert-FilesEqual $before "blocked rollback leaves all three targets original"
    $script:testHooks = $null
    $r = Invoke-PendingRecovery $false
    Assert-True ($r.Recovered) "prepared journal left by rollback is cleaned on restart"
    Assert-FilesEqual $before "restart keeps the rolled-back content"
    Assert-True (-not (Test-Path -LiteralPath $script:pendingFile)) "journal removed after rollback retry"

    # Cleanup failure during prepared startup recovery.
    $fx = Initialize-Case "T04-cleanup-recover-prepared"
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    Set-AllThreeChanges $rows
    $before = Get-Hashes
    $script:testHooks = @{ CrashAfterCommit = 1 }
    $null = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } "crash before prepared cleanup failure"
    $script:testHooks = @{ FailJournalDeletePhase = "recover-prepared" }
    $msg = Assert-Throws { Invoke-PendingRecovery $false } "prepared recovery cleanup failure"
    Assert-True ($msg.Contains("recover-prepared")) "prepared recovery phase is reported"
    Assert-FilesEqual $before "prepared recovery restored the original content"
    $journalHash = Get-FileHashHex $script:pendingFile
    Assert-True ($script:writeBlocked) "prepared cleanup failure blocks writes"
    Assert-WritesBlocked
    Assert-True ((Get-FileHashHex $script:pendingFile) -eq $journalHash) "prepared cleanup keeps the journal digest"
    Assert-FilesEqual $before "blocked prepared recovery leaves all three targets original"
    $script:testHooks = $null
    $r = Invoke-PendingRecovery $false
    Assert-True ($r.Recovered) "prepared recovery cleanup is retryable"
    Assert-True (-not (Test-Path -LiteralPath $script:pendingFile)) "journal removed by prepared retry"
    $r2 = Invoke-PendingRecovery $false
    Assert-True (-not $r2.Recovered) "second prepared recovery has no side effects"

    # Cleanup failure during committed startup recovery.
    $fx = Initialize-Case "T04-cleanup-recover-committed"
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    Set-AllThreeChanges $rows
    $script:testHooks = @{ CrashAfterMark = $true }
    $null = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } "mark crash before committed cleanup failure"
    $script:testHooks = @{ FailJournalDeletePhase = "recover-committed" }
    $journalHash = Get-FileHashHex $script:pendingFile
    $msg = Assert-Throws { Invoke-PendingRecovery $false } "committed recovery cleanup failure"
    Assert-True ($msg.Contains("recover-committed")) "committed recovery phase is reported"
    Assert-True ((Get-FileHashHex $script:pendingFile) -eq $journalHash) "committed journal digest unchanged"
    Assert-True ($script:writeBlocked) "committed cleanup failure blocks writes"
    Assert-WritesBlocked
    $script:testHooks = $null
    $r = Invoke-PendingRecovery $false
    Assert-True ($r.Recovered) "recovery is retryable after a committed cleanup failure"
    Assert-True (-not (Test-Path -LiteralPath $script:pendingFile)) "journal removed on committed retry"

    # Marker update fails before the journal is replaced: the independent
    # re-read confirms "prepared", so the normal rollback must run.
    $fx = Initialize-Case "T04-mark-before-replace"
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    Set-AllThreeChanges $rows
    $before = Get-Hashes
    $script:testHooks = @{ FailJournalMark = $true; CountRestore = $true }
    $null = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } "mark update failed before replace"
    Assert-FilesEqual $before "prepared re-read restores all three targets"
    Assert-True ([int]$script:testHooks.RestoreCalls -eq 3) "all three targets were rolled back"
    Assert-True (-not (Test-Path -LiteralPath $script:pendingFile)) "prepared journal removed after rollback"

    # Replace succeeds but the first readback fails; the independent re-read
    # sees "committed", so nothing is rolled back and cleanup continues.
    $fx = Initialize-Case "T04-mark-readback-committed"
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    Set-AllThreeChanges $rows
    $before = Get-Hashes
    $script:markStage = $null
    $script:markCandidates = @{}
    $script:testHooks = @{
        FailReadbackTag = "journal"
        CountRestore = $true
        OnJournalMarkFailure = {
            $cur = Read-PendingJournal
            if ($cur) {
                $script:markStage = [string]$cur["stage"]
                foreach ($f in @($cur["files"])) { $script:markCandidates[[string]$f["kind"]] = [string]$f["candidate"] }
            }
        }
    }
    $resMark = Save-ProviderSetup $rows $old (Get-Baseline)
    Assert-True ($resMark.ConfigChanged -and $resMark.CatalogChanged -and $resMark.ProvidersChanged) "save succeeds after committed re-read"
    Assert-True ($script:markStage -eq "committed") "journal stage seen as committed"
    Assert-True ([int]$script:testHooks.RestoreCalls -eq 0) "no rollback when the journal is committed"
    foreach ($k in @("config", "catalog", "providers")) {
        Assert-True ((Get-FileSha256 (Get-TargetPath $k)) -eq $script:markCandidates[$k]) ("final digest equals candidate: " + $k)
    }
    Assert-True (-not (Test-Path -LiteralPath $script:pendingFile)) "committed journal cleaned after re-read"
    $script:testHooks = $null

    # 005: after the re-read confirms committed, every target is verified
    # before the journal is deleted.
    foreach ($kind in @("config", "catalog", "providers")) {
        foreach ($action in @("modify", "remove")) {
            $fx = Initialize-Case ("T04-mark-target-" + $action + "-" + $kind)
            $rows = New-ProviderRows
            $old = @(ConvertTo-OldRowsSnapshot $rows)
            Set-AllThreeChanges $rows
            $script:test.Running = $true
            $script:targetKind = $kind
            $script:targetAction = $action
            $script:injectedJournalHash = $null
            $script:injectedHashes = $null
            $script:testHooks = @{
                FailReadbackTag = "journal"
                CountRestore = $true
                OnJournalMarkFailure = {
                    $path = Get-TargetPath $script:targetKind
                    if ($script:targetAction -eq "modify") { Write-Utf8 $path "EXTERNAL AFTER COMMIT" }
                    else { Remove-Item -LiteralPath $path -Force }
                    $script:injectedHashes = Get-TargetHashes
                    $script:injectedJournalHash = Get-FileHashHex $script:pendingFile
                }
            }
            $null = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } ("target " + $action + " " + $kind)
            Assert-True ([int]$script:testHooks.RestoreCalls -eq 0) ("no rollback for target " + $action + " " + $kind)
            Assert-True ($script:test.StopCalls -eq 1 -and $script:test.StartCalls -eq 0) ("no restart for target " + $action + " " + $kind)
            Assert-True ($script:writeBlocked) ("writes blocked for target " + $action + " " + $kind)
            Assert-True ((Get-FileHashHex $script:pendingFile) -eq $script:injectedJournalHash) ("journal kept for target " + $action + " " + $kind)
            $now = Get-TargetHashes
            foreach ($k in @("config", "catalog", "providers")) {
                Assert-True ($now[$k] -eq $script:injectedHashes[$k]) ("file kept for target " + $action + " " + $kind + " (" + $k + ")")
            }
            Assert-WritesBlocked
            Assert-True ((Get-FileHashHex $script:pendingFile) -eq $script:injectedJournalHash) "blocked writes keep the conflicted journal"
            for ($n = 0; $n -lt 2; $n++) {
                $null = Assert-Throws { Invoke-PendingRecovery $false } ("recovery conflict " + $action + " " + $kind + " #" + $n)
                Assert-True ((Get-FileHashHex $script:pendingFile) -eq $script:injectedJournalHash) "conflicted journal still kept"
                $nowR = Get-TargetHashes
                foreach ($k in @("config", "catalog", "providers")) {
                    Assert-True ($nowR[$k] -eq $script:injectedHashes[$k]) ("recovery does not rewrite " + $k)
                }
            }
            Assert-True ([int]$script:testHooks.RestoreCalls -eq 0) "conflict recovery never restores"
        }
    }

    # 006 P1: a committed target held with an exclusive handle cannot be read.
    # That is a conflict too: no rollback, no restart, scene and journal stay.
    foreach ($kind in @("config", "catalog", "providers")) {
        $fx = Initialize-Case ("T04-mark-locked-" + $kind)
        $rows = New-ProviderRows
        $old = @(ConvertTo-OldRowsSnapshot $rows)
        Set-AllThreeChanges $rows
        $script:test.Running = $true
        $script:lockPath = Get-TargetPath $kind
        $script:lockStream = $null
        $script:markCandidates = @{}
        $script:testHooks = @{
            FailReadbackTag = "journal"
            CountRestore = $true
            OnJournalMarkFailure = {
                $cur = Read-PendingJournal
                if ($cur) {
                    foreach ($f in @($cur["files"])) {
                        $script:markCandidates[[string]$f["kind"]] = [string]$f["candidate"]
                    }
                }
                # FileShare.None makes Get-FileSha256 fail while Test-Path passes.
                $script:lockStream = [IO.File]::Open($script:lockPath, "Open", "Read", "None")
            }
        }
        try {
            $null = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } ("locked target " + $kind)
            Assert-True ([int]$script:testHooks.RestoreCalls -eq 0) ("no rollback for locked " + $kind)
            Assert-True ($script:test.StopCalls -eq 1 -and $script:test.StartCalls -eq 0) ("no restart for locked " + $kind)
            Assert-True ($script:writeBlocked) ("writes blocked for locked " + $kind)
            Assert-True (Test-Path -LiteralPath $script:pendingFile) ("journal kept for locked " + $kind)
        } finally {
            if ($script:lockStream) { $script:lockStream.Dispose(); $script:lockStream = $null }
        }
        foreach ($k in @("config", "catalog", "providers")) {
            Assert-True ((Get-FileSha256 (Get-TargetPath $k)) -eq $script:markCandidates[$k]) ("locked scene keeps candidate: " + $kind + "/" + $k)
        }
        $journalHash = Get-FileHashHex $script:pendingFile
        Assert-WritesBlocked
        Assert-True ((Get-FileHashHex $script:pendingFile) -eq $journalHash) ("blocked writes keep locked journal " + $kind)
        # Simulated restart: the committed journal verifies and is cleaned only.
        $script:testHooks = $null
        $script:writeBlocked = $false
        $rLock = Invoke-PendingRecovery $false
        Assert-True ($rLock.Recovered) ("first restart cleans locked journal " + $kind)
        Assert-True (-not (Test-Path -LiteralPath $script:pendingFile)) ("journal removed after locked recovery " + $kind)
        $rLock2 = Invoke-PendingRecovery $false
        Assert-True (-not $rLock2.Recovered) ("second restart no-op after locked " + $kind)
        # After the fault is gone, saving works again.
        $rowsNext = New-ProviderRows
        $oldNext = @(ConvertTo-OldRowsSnapshot $rowsNext)
        $rowsNext[1].BaseUrl = "https://api.deepseek.com/v31"
        $resNext = Save-ProviderSetup $rowsNext $oldNext (Get-Baseline)
        Assert-True ($resNext.ConfigChanged) ("save works after locked recovery " + $kind)
    }

    # 006 P1: the same for a single-file switch.
    $fx = Initialize-Case "T04-switch-locked"
    $script:test.Running = $true
    $script:lockStream = $null
    $script:switchCandidate = $null
    $script:testHooks = @{
        FailReadbackTag = "journal"
        CountRestore = $true
        OnJournalMarkFailure = {
            $cur = Read-PendingJournal
            if ($cur) {
                $fs = @($cur["files"])
                if ($fs.Count -gt 0) { $script:switchCandidate = [string]$fs[0]["candidate"] }
            }
            $script:lockStream = [IO.File]::Open($script:cfg, "Open", "Read", "None")
        }
    }
    try {
        $null = Assert-Throws { Switch-Provider "DeepSeek" } "locked switch target"
        Assert-True ([int]$script:testHooks.RestoreCalls -eq 0) "no rollback on locked switch"
        Assert-True ($script:test.StopCalls -eq 1 -and $script:test.StartCalls -eq 0) "no restart on locked switch"
        Assert-True ($script:writeBlocked) "writes blocked on locked switch"
        Assert-True (Test-Path -LiteralPath $script:pendingFile) "journal kept on locked switch"
    } finally {
        if ($script:lockStream) { $script:lockStream.Dispose(); $script:lockStream = $null }
    }
    Assert-True ((Get-FileSha256 $script:cfg) -eq $script:switchCandidate) "switch target kept candidate while locked"
    $journalHash = Get-FileHashHex $script:pendingFile
    Assert-WritesBlocked
    Assert-True ((Get-FileHashHex $script:pendingFile) -eq $journalHash) "blocked switch keeps journal"
    $script:testHooks = $null
    $script:writeBlocked = $false
    $rSw = Invoke-PendingRecovery $false
    Assert-True ($rSw.Recovered) "restart cleans locked switch journal"
    $rSw2 = Invoke-PendingRecovery $false
    Assert-True (-not $rSw2.Recovered) "second restart no-op after locked switch"
    $resSw = Switch-Provider "BigModel"
    Assert-True $resSw.Changed "switch works again after locked recovery"

    # Replace succeeds but the journal stays unreadable: never roll back,
    # never delete, block writes, then recover from the actual stage.
    $fx = Initialize-Case "T04-mark-unknown"
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    Set-AllThreeChanges $rows
    $before = Get-Hashes
    $script:testHooks = @{ FailReadbackTag = "journal"; FailJournalRecheck = $true; CountRestore = $true }
    $msg = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } "mark state unknown"
    Assert-True ($msg.Length -gt 0) "unknown state is reported"
    Assert-True ([int]$script:testHooks.RestoreCalls -eq 0) "unknown state never rolls back"
    $afterUnknown = Get-Hashes
    Assert-True ($afterUnknown.Cfg -ne $before.Cfg) "config kept when state is unknown"
    Assert-True ($afterUnknown.Catalog -ne $before.Catalog) "catalog kept when state is unknown"
    Assert-True ($afterUnknown.Providers -ne $before.Providers) "providers file kept when state is unknown"
    Assert-True (Test-Path -LiteralPath $script:pendingFile) "journal kept when state is unknown"
    $docUnknown = ConvertFrom-JsonSafe (Read-Text $script:pendingFile)
    Assert-True ([string]$docUnknown["stage"] -eq "committed") "journal actually holds the committed stage"
    $journalHash = Get-FileHashHex $script:pendingFile
    Assert-True ($script:writeBlocked) "unknown state blocks writes"
    Assert-WritesBlocked
    Assert-True ((Get-FileHashHex $script:pendingFile) -eq $journalHash) "blocked writes keep the journal intact"
    Assert-True (@(Get-BackupNames).Count -ge 1) "recovery materials are kept"
    # Simulated restart: the journal is readable again.
    $script:testHooks = $null
    $script:writeBlocked = $false
    $rMark = Invoke-PendingRecovery $false
    Assert-True ($rMark.Recovered) "first restart finishes the committed batch"
    Assert-True (-not (Test-Path -LiteralPath $script:pendingFile)) "journal removed by restart"
    Assert-True ((Get-Hashes).Cfg -eq $afterUnknown.Cfg) "committed content kept after restart"
    $rMark2 = Invoke-PendingRecovery $false
    Assert-True (-not $rMark2.Recovered) "second restart has no side effects"
    $rowsNext = New-ProviderRows
    $oldNext = @(ConvertTo-OldRowsSnapshot $rowsNext)
    $rowsNext[1].BaseUrl = "https://api.deepseek.com/v31"
    $resNext = Save-ProviderSetup $rowsNext $oldNext (Get-Baseline)
    Assert-True ($resNext.ConfigChanged) "save works again after recovery"

    # Journal ownership changes between the failed marker update and the
    # re-read: keep everything, including that foreign journal.
    $fx = Initialize-Case "T04-mark-foreign"
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    Set-AllThreeChanges $rows
    $before = Get-Hashes
    $script:testHooks = @{
        FailReadbackTag = "journal"
        CountRestore = $true
        OnJournalMarkFailure = {
            $other = [ordered]@{
                version = 1; opId = "otheroperation"; stage = "prepared"
                createdAt = "2026-01-01T00:00:00"; files = @()
            }
            Write-Utf8 $script:pendingFile (ConvertTo-Json $other -Depth 8)
        }
    }
    $null = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } "journal ownership changed"
    Assert-True ([int]$script:testHooks.RestoreCalls -eq 0) "ownership change never rolls back"
    $afterForeign = Get-Hashes
    Assert-True ($afterForeign.Cfg -ne $before.Cfg -and $afterForeign.Catalog -ne $before.Catalog -and $afterForeign.Providers -ne $before.Providers) "all three targets stay committed"
    $journalHash = Get-FileHashHex $script:pendingFile
    Assert-True ($script:writeBlocked) "ownership change blocks writes"
    Assert-WritesBlocked
    Assert-True ((Get-FileHashHex $script:pendingFile) -eq $journalHash) "foreign journal is not touched"
    $null = Assert-Throws { Remove-PendingJournal "mine" @("prepared") "rollback" } "mismatched cleanup"
    Assert-True ((Get-FileHashHex $script:pendingFile) -eq $journalHash) "mismatched cleanup does not delete the foreign journal"

    # A journal that belongs to another operation must never be replaced or
    # deleted by this one.
    $fx = Initialize-Case "T04-foreign-journal"
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    Set-AllThreeChanges $rows
    $before = Get-Hashes
    $foreign = [ordered]@{
        version = 1; opId = "otheroperation"; stage = "prepared"
        createdAt = "2026-01-01T00:00:00"; files = @()
    }
    Write-Utf8 $script:pendingFile (ConvertTo-Json $foreign -Depth 8)
    $journalHash = Get-FileHashHex $script:pendingFile
    $null = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } "existing foreign journal"
    Assert-FilesEqual $before "foreign journal blocks before any file is written"
    Assert-True ((Get-FileHashHex $script:pendingFile) -eq $journalHash) "foreign journal preserved"
    Assert-True ($script:writeBlocked) "foreign journal blocks writes"
    $null = Assert-Throws { Remove-PendingJournal "mine" @("prepared") "rollback" } "foreign journal cleanup"
    Assert-True ((Get-FileHashHex $script:pendingFile) -eq $journalHash) "mismatched cleanup does not delete the foreign journal"
}

# ================================================================ T05
Run-Case "T05" {
    # Third-party edit during recovery: keep the scene.
    $script:legacyFixture = $true
    $fx = Initialize-Case "T05-thirdparty"
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].Models[0].Display = "DeepSeek Flash 2"
    $rows[1].Label = "DeepSeek X"
    $script:testHooks = @{ CrashAfterCommit = 1 }
    $null = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } "crash before third-party edit"
    $script:testHooks = $null
    Write-Utf8 $script:catalog "EXTERNAL EDIT"
    $msg = Assert-Throws { Invoke-PendingRecovery $false } "recovery with third-party edit"
    Assert-True ($msg.Length -gt 0) "external edit blocks recovery"
    Assert-FileText $script:catalog "EXTERNAL EDIT" "external content preserved"
    Assert-True (Test-Path -LiteralPath $script:pendingFile) "journal kept for manual repair"
    Assert-True ($script:writeBlocked) "writes blocked after failed recovery"

    # Corrupted backup: refuse to restore and keep the journal.
    $fx = Initialize-Case "T05-backup"
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].Models[0].Display = "DeepSeek Flash 2"
    $rows[1].Label = "DeepSeek X"
    $script:testHooks = @{ CrashAfterCommit = 1 }
    $null = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } "crash before backup damage"
    $script:testHooks = $null
    $doc = ConvertFrom-JsonSafe (Read-Text $script:pendingFile)
    $backup = $null
    foreach ($f in @($doc["files"])) { if ($f["backup"]) { $backup = [string]$f["backup"]; break } }
    Assert-True ([bool]$backup) "journal records a backup"
    Write-Utf8 $backup "BROKEN"
    $null = Assert-Throws { Invoke-PendingRecovery $false } "recovery with broken backup"
    Assert-True (Test-Path -LiteralPath $script:pendingFile) "journal kept after broken backup"

    # Locked target: recovery fails and keeps the journal.
    $fx = Initialize-Case "T05-locked"
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].Models[0].Display = "DeepSeek Flash 2"
    $rows[1].Label = "DeepSeek X"
    $script:testHooks = @{ CrashAfterCommit = 1 }
    $null = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } "crash before lock"
    $script:testHooks = $null
    $lock = [IO.File]::Open($script:catalog, "Open", "ReadWrite", "None")
    try {
        $null = Assert-Throws { Invoke-PendingRecovery $false } "recovery with locked file"
        Assert-True (Test-Path -LiteralPath $script:pendingFile) "journal kept after lock"
    } finally {
        $lock.Dispose()
    }
}

# ================================================================ T06
Run-Case "T06" {
    # Legacy direct mode with no change: zero writes, restarts, or backups.
    # The first official-mode save deliberately migrates plaintext instead.
    $fx = Initialize-LegacyCase "T06-noop"
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $res = Save-ProviderSetup $rows $old (Get-Baseline)
    Assert-True (-not ($res.ConfigChanged -or $res.CatalogChanged -or $res.ProvidersChanged)) "no-op detected"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "no restart on no-op"
    Assert-True (@(Get-BackupNames).Count -eq 0) "no backups on no-op"
    Assert-True (-not (Test-Path -LiteralPath $script:pendingFile)) "no journal on no-op"

    # Two saves in the same second: backups must not collide.
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].Models[0].Display = "DeepSeek Flash A"
    $null = Save-ProviderSetup $rows $old (Get-Baseline)
    $rows[1].Models[0].Display = "DeepSeek Flash B"
    $null = Save-ProviderSetup $rows @(ConvertTo-OldRowsSnapshot $rows) (Get-Baseline)
    $names = @(Get-BackupNames)
    Assert-True ($names.Count -ge 2) "at least two backups"
    Assert-True (($names | Select-Object -Unique).Count -eq $names.Count) "backup names are unique"

    # Reentrancy: the shared write lock rejects a second writer, for both the
    # switch path and the save path (they must guard the same critical section).
    Enter-WriteLock
    try {
        $msg = Assert-Throws { Save-ProviderSetup (New-ProviderRows) @(ConvertTo-OldRowsSnapshot (New-ProviderRows)) (Get-Baseline) } "second save writer"
        Assert-True ($msg.Length -gt 0) "save reentrancy is rejected"
        $msg2 = Assert-Throws { Switch-Provider "DeepSeek" } "switch during save"
        Assert-True ($msg2.Length -gt 0) "switch cannot run during another write"
        Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "rejected switch touches no process"
    } finally {
        Exit-WriteLock
    }
    Assert-True (-not $script:writeLocked) "write lock released after the guard"

    # Save-callback reentrancy: DoEvents can deliver a second click while the
    # first handler is still inside Save-ProviderSetup. Drive it through the
    # same entry point the button handler uses.
    Assert-True (-not $script:busy) "busy flag starts clear"
    $script:t06SecondRuns = 0
    $script:t06InnerRejected = $false
    $script:t06SawBusy = $false
    $outer = Invoke-SaveButtonAction {
        param($s)
        # Simulate the second click delivered by DoEvents().
        $inner = Invoke-SaveButtonAction { param($s2) $script:t06SecondRuns++ } { }
        $script:t06InnerRejected = (-not $inner)
        $script:t06SawBusy = [bool]$script:busy
    } { }
    Assert-True $outer "outer save callback is accepted"
    Assert-True $script:t06InnerRejected "reentrant callback is refused"
    Assert-True ($script:t06SecondRuns -eq 0) "reentrant callback does not submit twice"
    Assert-True $script:t06SawBusy "outer callback still owns the busy flag"
    Assert-True (-not $script:busy) "outer callback releases the flag after it returns"

    $script:t06BusyNotice = $false
    $script:busy = $true
    $refused = Invoke-SaveButtonAction { param($s) $script:t06SecondRuns++ } { $script:t06BusyNotice = $true }
    Assert-True (-not $refused) "second save while busy is refused"
    Assert-True $script:t06BusyNotice "busy notice is shown on the refused path"
    Assert-True ($script:t06SecondRuns -eq 0) "refused path never runs the save body"
    $script:busy = $false
}

# ================================================================ T07
Run-Case "T07" {
    # Switch: client exit appends sections; only the two top-level values change.
    $fx = Initialize-Case "T07-switch"
    $script:test.Running = $true
    $script:test.OnStop = {
        [IO.File]::AppendAllText($script:cfg, "`r`n[plugins.foo]`r`nkey = 1`r`n[mcp_servers.bar]`r`nurl = `"u`"`r`n", $utf8)
        $script:test.AfterStopText = [IO.File]::ReadAllText($script:cfg)
    }
    $null = Switch-Provider "DeepSeek"
    $final = Read-Text $script:cfg
    Assert-True ($final -like "*[plugins.foo]*") "plugin section survives switch"
    Assert-True ($final -like "*[mcp_servers.bar]*") "MCP section survives switch"
    Assert-True ($final -like "*model_provider = `"deepseek`"*") "provider switched"
    $a = @($script:test.AfterStopText -split "`r?`n")
    $b = @($final -split "`r?`n")
    $diff = @(Compare-Object $a $b)
    Assert-True ($diff.Count -eq 4) "only the two top-level lines changed"

    # Save: same protection for managed fields.
    $fx = Initialize-Case "T07-save"
    $script:test.Running = $true
    $script:test.OnStop = {
        [IO.File]::AppendAllText($script:cfg, "`r`n[plugins.foo]`r`nkey = 1`r`n", $utf8)
    }
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].BaseUrl = "https://api.deepseek.com/v2"
    $null = Save-ProviderSetup $rows $old (Get-Baseline)
    $final = Read-Text $script:cfg
    Assert-True ($final -like "*[plugins.foo]*") "plugin section survives save"
    Assert-True ($final -like "*base_url = `"https://api.deepseek.com/v2`"*") "edited field written"
}

# ================================================================ T08
Run-Case "T08" {
    # External change to a field the user did not edit: keep the disk value.
    $fx = Initialize-Case "T08-merge"
    $script:test.Running = $true
    $script:test.OnStop = {
        $t = [IO.File]::ReadAllText($script:cfg)
        $t = $t.Replace('wire_api = "responses"', 'wire_api = "chat"')
        Write-Utf8 $script:cfg $t
    }
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].BaseUrl = "https://api.deepseek.com/v2"
    $null = Save-ProviderSetup $rows $old (Get-Baseline)
    $final = Read-Text $script:cfg
    Assert-True ($final -like "*wire_api = `"chat`"*") "external wire_api kept"
    Assert-True ($final -like "*base_url = `"https://api.deepseek.com/v2`"*") "user edit kept"

    # A case-only change is still a change.
    $fx = Initialize-Case "T08-case"
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].Token = "SK-DS"
    $null = Save-ProviderSetup $rows $old (Get-Baseline)
    $caseStore = Read-LiteGatewaySecureStore
    Assert-True ([bool]$caseStore.Valid -and $caseStore.Credentials["deepseek"].Token -ceq "SK-DS") "case-sensitive token stored securely"
    Assert-True (-not ((Read-Text $script:cfg).Contains("SK-DS"))) "case-sensitive token is absent from config"

    # Both sides changed the same field differently: abort, keep the external value.
    $fx = Initialize-Case "T08-conflict"
    $script:test.Running = $true
    $script:test.OnStop = {
        $t = [IO.File]::ReadAllText($script:cfg)
        $t = $t.Replace('experimental_bearer_token = "sk-ds"', 'experimental_bearer_token = "sk-other"')
        Write-Utf8 $script:cfg $t
    }
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].Token = "sk-user"
    $rows[1].BaseUrl = "https://api.deepseek.com/v3"
    $msg = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } "managed field conflict"
    Assert-True ($msg.Length -gt 0) "conflict is explained"
    Assert-True ((Read-Text $script:cfg) -like '*experimental_bearer_token = "sk-other"*') "external token preserved"

    # File changes between prepare and commit: no overwrite.
    $fx = Initialize-Case "T08-late"
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].BaseUrl = "https://api.deepseek.com/v4"
    $script:testHooks = @{ BeforeCommit = { param($ch) if ($ch.Kind -eq "config") { [IO.File]::AppendAllText($script:cfg, "`r`n# external", $utf8) } } }
    $null = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } "file changed before commit"
    Assert-True ((Read-Text $script:cfg) -like "*# external*") "late external edit preserved"
    Assert-True (-not (Test-Path -LiteralPath $script:pendingFile)) "journal cleaned after late conflict"

    # The section was deleted externally after the window opened: abort instead
    # of silently restoring it from the edit buffer.
    $fx = Initialize-Case "T08-section-deleted"
    $base = Get-Baseline
    $t = Read-Text $script:cfg
    $t = $t -replace '(?ms)\r?\n\[model_providers\.deepseek\].*?(?=\r?\n\[|\z)', ''
    Write-Utf8 $script:cfg $t
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].BaseUrl = "https://api.deepseek.com/v5"
    $null = Assert-Throws { Save-ProviderSetup $rows $old $base } "externally deleted section"
    Assert-True (-not ((Read-Text $script:cfg).Contains("[model_providers.deepseek]"))) "deleted section is not restored"

    # A same-name section appeared externally after the window opened: abort,
    # do not overwrite the new section.
    $fx = Initialize-Case "T08-section-added"
    $t = Read-Text $script:cfg
    $t = $t -replace '(?ms)\r?\n\[model_providers\.deepseek\].*?(?=\r?\n\[|\z)', ''
    Write-Utf8 $script:cfg $t
    $base = Get-Baseline
    [IO.File]::AppendAllText($script:cfg, "`r`n[model_providers.deepseek]`r`nname = `"ext`"`r`nbase_url = `"https://ext`"`r`nwire_api = `"responses`"`r`nexperimental_bearer_token = `"sk-ext`"`r`n", $utf8)
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].BaseUrl = "https://api.deepseek.com/v6"
    $null = Assert-Throws { Save-ProviderSetup $rows $old $base } "externally added same-name section"
    Assert-True ((Read-Text $script:cfg) -like "*https://ext*") "external section preserved"

    # Duplicate sections for the same id: abort.
    $fx = Initialize-Case "T08-duplicate-section"
    $base = Get-Baseline
    [IO.File]::AppendAllText($script:cfg, "`r`n[model_providers.deepseek]`r`nname = `"copy`"`r`nbase_url = `"https://copy`"`r`nwire_api = `"responses`"`r`nexperimental_bearer_token = `"sk-copy`"`r`n", $utf8)
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].BaseUrl = "https://api.deepseek.com/v7"
    $null = Assert-Throws { Save-ProviderSetup $rows $old $base } "duplicate provider section"
    Assert-True ((Read-Text $script:cfg) -like "*https://copy*") "duplicate section preserved"

    # Renaming a provider onto an id that already has a section on disk: abort.
    $fx = Initialize-Case "T08-rename-collision"
    [IO.File]::AppendAllText($script:cfg, "`r`n[model_providers.custom]`r`nname = `"custom`"`r`nbase_url = `"https://custom`"`r`nwire_api = `"responses`"`r`nexperimental_bearer_token = `"sk-cust`"`r`n", $utf8)
    $base = Get-Baseline
    $before = Get-Hashes
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].Provider = "custom"
    $null = Assert-Throws { Save-ProviderSetup $rows $old $base } "rename collision"
    Assert-FilesEqual $before "rename collision writes nothing"
    Assert-True ((Read-Text $script:cfg) -like "*https://custom*") "existing custom section preserved"

    # An untouched section keeps its exact disk text (name and custom keys),
    # even while another section is edited in the same save.
    $fx = Initialize-Case "T08-preserve"
    $base = Get-Baseline
    $t = Read-Text $script:cfg
    $t = $t.Replace('name = "deepseek"', 'name = "DeepSeek Custom"')
    $t = $t.Replace("[model_providers.deepseek]", "[model_providers.deepseek]`r`ncustom_key = `"keep`"")
    Write-Utf8 $script:cfg $t
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[2].BaseUrl = "https://open.bigmodel.cn/api/v2"
    $null = Save-ProviderSetup $rows $old $base
    $final = Read-Text $script:cfg
    Assert-True ($final -like '*name = "DeepSeek Custom"*') "custom name kept"
    Assert-True ($final -like '*custom_key = "keep"*') "custom key kept"
    Assert-True ($final -like '*https://open.bigmodel.cn/api/v2*') "edited section written"

    # A change after the final snapshot (before preparation) is a conflict even
    # when the text was built from the earlier snapshot.
    $fx = Initialize-Case "T08-snapshot"
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].BaseUrl = "https://api.deepseek.com/v8"
    $script:testHooks = @{ AfterSnapshot = {
        param($who)
        if ($who -eq "save") { [IO.File]::AppendAllText($script:cfg, "`r`n# external-after-snapshot", $utf8) }
    } }
    $null = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } "file changed after the final snapshot"
    Assert-True ((Read-Text $script:cfg) -like "*# external-after-snapshot*") "post-snapshot edit preserved"
    Assert-True (-not (Test-Path -LiteralPath $script:pendingFile)) "journal cleaned after prepare conflict"
}

# ================================================================ T09
Run-Case "T09" {
    # Missing top-level model: stop before touching the client.
    $fx = Initialize-Case "T09-missing"
    Write-Utf8 $script:cfg "model_provider = `"openai`"`r`n"
    $before = Get-Hashes
    $null = Assert-Throws { Switch-Provider "OpenAI" } "missing model key"
    Assert-FilesEqual $before "missing key leaves files untouched"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "client never touched"

    # Duplicate top-level model.
    $fx = Initialize-Case "T09-duplicate"
    Write-Utf8 $script:cfg "model = `"a`"`r`nmodel = `"b`"`r`nmodel_provider = `"openai`"`r`n"
    $null = Assert-Throws { Switch-Provider "OpenAI" } "duplicate model key"
    Assert-True ($script:test.StopCalls -eq 0) "duplicate key stops before close"

    # Client refuses to exit: abort without writing and without starting a second copy.
    $fx = Initialize-Case "T09-residual"
    $script:test.Running = $true
    $script:test.OnStop = { $script:test.Running = $true }
    $before = Get-Hashes
    $null = Assert-Throws { Switch-Provider "DeepSeek" } "client did not exit"
    Assert-FilesEqual $before "residual process leaves files untouched"
    Assert-True ($script:test.StartCalls -eq 0) "no restart when the client is still running"

    # Start-Codex returns false: config is committed, result says not confirmed.
    $fx = Initialize-Case "T09-startfalse"
    $script:test.Running = $true
    $script:test.StartResult = $false
    $res = Switch-Provider "DeepSeek"
    Assert-True ($res.Changed -and $res.Started -and (-not $res.StartConfirmed)) "start failure is reported"

    # Initially not running: a successful switch still starts the client once
    # (the old success path always launched it; this had regressed to never).
    $fx = Initialize-Case "T09-start-when-closed"
    $res = Switch-Provider "DeepSeek"
    Assert-True ($res.Changed -and $res.Started) "switch starts a client that was not running"
    Assert-True ($script:test.StartCalls -eq 1) "exactly one start"
    Assert-True ($script:test.StopCalls -eq 0) "no stop when it was not running"

    # Start-Codex throws: the committed config is still a success, not a rollback.
    $fx = Initialize-Case "T09-start-throws"
    $script:test.StartThrows = $true
    $res = Switch-Provider "DeepSeek"
    Assert-True ($res.Changed -and $res.Started -and (-not $res.StartConfirmed)) "start exception is contained"
    Assert-True ((Read-Text $script:cfg) -like '*model_provider = "deepseek"*') "config stays committed"
    Assert-True (@($script:logLines | Where-Object { $_.StartsWith("[warn]") }).Count -eq 1) "start exception is logged as a warning"

    # A failure after the operation stopped the client restarts it exactly once.
    $fx = Initialize-Case "T09-failure-restart"
    $script:test.Running = $true
    $script:testHooks = @{ FailReplace = $true }
    $null = Assert-Throws { Switch-Provider "DeepSeek" } "switch failure after stop"
    Assert-True ($script:test.StopCalls -eq 1 -and $script:test.StartCalls -eq 1) "restart only the stopped client"
    Assert-True ($script:test.Running) "client restarted after rollback"

    # A failure while the client was never running must not start it.
    $fx = Initialize-Case "T09-failure-nostart"
    $script:testHooks = @{ FailReplace = $true }
    $null = Assert-Throws { Switch-Provider "DeepSeek" } "switch failure without stop"
    Assert-True ($script:test.StartCalls -eq 0) "no start when the client was never stopped"

    # An external edit after the final snapshot is a prepare-time conflict.
    $fx = Initialize-Case "T09-snapshot"
    $script:testHooks = @{ AfterSnapshot = {
        param($who)
        if ($who -eq "switch") { [IO.File]::AppendAllText($script:cfg, "`r`n# external-after-snapshot", $utf8) }
    } }
    $null = Assert-Throws { Switch-Provider "DeepSeek" } "switch snapshot conflict"
    Assert-True ((Read-Text $script:cfg) -like "*# external-after-snapshot*") "post-snapshot edit preserved"
    Assert-True (-not (Test-Path -LiteralPath $script:pendingFile)) "no journal after switch prepare conflict"

    # Initially not running and precheck fails: never call stop or start.
    $fx = Initialize-Case "T09-notrunning"
    $t = Read-Text $script:cfg
    $t = $t -replace '(?ms)\r?\n\[model_providers\.glm\].*?(?=\r?\n\[|\z)', ''
    Write-Utf8 $script:cfg $t
    $script:test.Running = $false
    $null = Assert-Throws { Switch-Provider "BigModel" } "missing provider section"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "no process calls on precheck failure"

    # Settings save: start success is the only case reported as restarted.
    $fx = Initialize-Case "T09-save-start-ok"
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].BaseUrl = "https://api.deepseek.com/v20"
    $script:test.Running = $true
    $resOk = Save-ProviderSetup $rows $old (Get-Baseline)
    Assert-True ($resOk.Stopped -and $resOk.Started -and $resOk.StartConfirmed) "save waits for and confirms the start"
    Assert-True ($script:test.StartCalls -eq 1) "save starts exactly once"
    Assert-True ((Read-Text $script:cfg) -like "*v20*") "save commits before starting"

    # Start-Codex returns false: saved, but the message must not claim restart.
    $fx = Initialize-Case "T09-save-start-false"
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].BaseUrl = "https://api.deepseek.com/v21"
    $script:test.Running = $true
    $script:test.StartResult = $false
    $resFalse = Save-ProviderSetup $rows $old (Get-Baseline)
    Assert-True ($resFalse.Stopped -and $resFalse.Started -and (-not $resFalse.StartConfirmed)) "false start is not confirmed"
    Assert-True ($script:test.StartCalls -eq 1) "false start is attempted once"
    Assert-True ((Read-Text $script:cfg) -like "*v21*") "config committed when start returns false"

    # Start-Codex throws: the save is still a success, with one warning.
    # The old code let this exception escape and reported a failed save.
    $fx = Initialize-Case "T09-save-start-throws"
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].BaseUrl = "https://api.deepseek.com/v22"
    $script:test.Running = $true
    $script:test.StartThrows = $true
    $resThrows = Save-ProviderSetup $rows $old (Get-Baseline)
    Assert-True ($resThrows.Stopped -and $resThrows.Started -and (-not $resThrows.StartConfirmed)) "start exception does not fail the save"
    Assert-True ($script:test.StartCalls -eq 1) "throwing start is attempted once"
    Assert-True ((Read-Text $script:cfg) -like "*v22*") "config committed when start throws"
    Assert-True (@($script:logLines | Where-Object { $_.StartsWith("[warn]") }).Count -eq 1) "one sanitized warning"

    # Legacy direct mode, initially not running: save must not start the client.
    $fx = Initialize-LegacyCase "T09-save-notrunning"
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].BaseUrl = "https://api.deepseek.com/v23"
    $script:test.Running = $false
    $resClosed = Save-ProviderSetup $rows $old (Get-Baseline)
    Assert-True (-not $resClosed.Stopped -and -not $resClosed.Started) "no start for save when the client was closed"
    Assert-True ($script:test.StartCalls -eq 0) "save never starts a closed client"
    Assert-True ((Read-Text $script:cfg) -like "*v23*") "config committed without start"

    # Message mapping is checked after the behavior so a behavioral failure
    # is reported first when running against older sources.
    $mOk = Get-SaveResultMessage $resOk
    Assert-True ($mOk.Code -eq "restarted") "restarted result code"
    $expRestarted = (Chars @(0x8BBE,0x7F6E,0x5DF2,0x4FDD,0x5B58,0xFF0C)) + "Codex " + (Chars @(0x5DF2,0x91CD,0x542F))
    Assert-True (Test-StrEq $mOk.Text $expRestarted) "restarted message text"

    $mFalse = Get-SaveResultMessage $resFalse
    Assert-True ($mFalse.Code -eq "start-unconfirmed") "false start result code"
    $mThrows = Get-SaveResultMessage $resThrows
    Assert-True ($mThrows.Code -eq "start-unconfirmed") "throwing start result code"
    $expUnconfirmed = (Chars @(0x8BBE,0x7F6E,0x5DF2,0x4FDD,0x5B58,0xFF0C)) + "Codex " + (Chars @(0x672A,0x6062,0x590D,0xFF1A))
    Assert-True (Test-StrEq $mFalse.Text ($expUnconfirmed + $resFalse.RestartError)) "false start message includes the reason"
    Assert-True (Test-StrEq $mThrows.Text ($expUnconfirmed + $resThrows.RestartError)) "throwing start message includes a sanitized reason"
    Assert-True ($resFalse.RestartError -and $resThrows.RestartError -and $resFalse.RestartError -cne $resThrows.RestartError) "timeout and start exception have distinct reasons"
    Assert-True (-not $mThrows.Text.Contains("INJECTED_START_FAILURE")) "raw exception is omitted from the restart message"
    Assert-True ((Get-SaveResultMessage $resClosed).Code -eq "saved") "saved result code"

    # Commit failure after stopping: the recovery path still restarts once.
    $fx = Initialize-Case "T09-save-fail-restart"
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].BaseUrl = "https://api.deepseek.com/v24"
    $script:test.Running = $true
    $script:testHooks = @{ FailReplace = $true }
    $null = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } "save commit failure after stop"
    Assert-True ($script:test.StopCalls -eq 1 -and $script:test.StartCalls -eq 1) "commit failure restarts the stopped client"
    Assert-True ($script:test.Running) "client is running after the failure path"
}

# ================================================================ T10
Run-Case "T10" {
    $fx = Initialize-Case "T10"
    Save-LastModels @{ deepseek = "glm-5.3-flash" }
    $res = Switch-Provider "DeepSeek"
    Assert-True ($res.Model -eq "deepseek-flash") "A falls back to its own preset"
    Assert-True ((Read-Text $script:lastModelFile) -like '*deepseek*deepseek-flash*') "A history rewritten"

    $rows = New-ProviderRows
    $ownership = New-ModelOwnership $rows
    $cstate = Get-CatalogState
    $openai = Find-Row $rows "openai"
    $glm = Find-Row $rows "glm"
    $chk = Test-ModelAllowed "openai" "glm-5.3-flash" $openai $ownership $cstate
    Assert-True (-not $chk.Ok) "OpenAI rejects a third-party model"
    $chk2 = Test-ModelAllowed "glm" "glm-5.3-flash" $glm $ownership $cstate
    Assert-True ($chk2.Ok) "B can use its own model"
}

# ================================================================ T11
Run-Case "T11" {
    $fx = Initialize-Case "T11"
    $rows = New-ProviderRows
    $ownership = New-ModelOwnership $rows
    $cstate = Get-CatalogState
    $ds = Find-Row $rows "deepseek"

    $r1 = Resolve-ProviderModel $ds @{} $ownership $cstate
    Assert-True ($r1.Model -eq "deepseek-flash") "first use picks the preset"

    $r2 = Resolve-ProviderModel $ds @{ deepseek = "deepseek-flash" } $ownership $cstate
    Assert-True ($r2.Model -eq "deepseek-flash" -and $r2.Source -eq "last") "valid history is used"

    $ds.Preset = "missing-model"
    $r3 = Resolve-ProviderModel $ds @{ deepseek = "deepseek-flash" } $ownership $cstate
    Assert-True ($r3.Model -eq "deepseek-flash") "valid history beats an invalid preset"

    $openai = Find-Row $rows "openai"
    $openai.Preset = "hidden-x"
    $r4 = Resolve-ProviderModel $openai @{} $ownership $cstate
    Assert-True (@($r4.Problems).Count -gt 0) "hidden official model is rejected"

    $rows2 = New-ProviderRows
    $ds2 = Find-Row $rows2 "deepseek"
    $glm2 = Find-Row $rows2 "glm"
    $ds2.Preset = "dup"
    $glm2.Preset = "dup"
    Add-RowModel $ds2 @{ Slug = "dup"; Display = "Dup"; Levels = @("low"); Default = "low" }
    Add-RowModel $glm2 @{ Slug = "dup"; Display = "Dup"; Levels = @("low"); Default = "low" }
    $own2 = New-ModelOwnership $rows2
    $r5 = Resolve-ProviderModel $ds2 @{} $own2 $cstate
    Assert-True (@($r5.Problems).Count -gt 0) "duplicate ownership is rejected"
}

# ================================================================ T12
Run-Case "T12" {
    # First load without a providers file: defaults, and the tool still works.
    $fx = Initialize-Case "T12-default"
    Remove-Item -LiteralPath $script:providersFile -Force
    $state = Get-ProviderDocumentState
    Assert-True ($state.Status -eq "default" -and @($state.Rows).Count -eq 3) "defaults on first run contain only API providers"
    Assert-True (@($state.Rows | Where-Object { [bool]$_.Builtin -or [string]$_.Provider -eq "openai" }).Count -eq 0) "defaults exclude OpenAI"
    $defs = @(Get-DefaultProviders)
    $dsDef = Find-Row $defs "deepseek"
    $glmDef = Find-Row $defs "glm"
    $mmDef = Find-Row $defs "minimax"
    Assert-True (-not [bool]$dsDef.Builtin -and [string]$dsDef.Preset -eq "deepseek-flash" -and (@($dsDef.Models[0].Levels) -join ",") -eq "low,high,max" -and [string]$dsDef.Models[0].Default -eq "high") "DeepSeek default model and levels"
    Assert-True (-not [bool]$glmDef.Builtin -and [string]$glmDef.Preset -eq "glm-5.3-flash" -and (@($glmDef.Models[0].Levels) -join ",") -eq "low,high,max" -and [string]$glmDef.Models[0].Default -eq "high") "BigModel default model and levels"
    Assert-True (-not [bool]$mmDef.Builtin -and [string]$mmDef.Preset -eq "MiniMax-M4" -and (@($mmDef.Models[0].Levels) -join ",") -eq "low,medium,high,xhigh,max" -and [string]$mmDef.Models[0].Default -eq "high") "MiniMax default model and levels"
    $res = Switch-Provider "DeepSeek"
    Assert-True ($res.Changed) "switch works with defaults"

    # Corrupt providers file: report, do not overwrite.
    $fx = Initialize-Case "T12-corrupt"
    Write-Utf8 $script:providersFile "{ broken"
    $state = Get-ProviderDocumentState
    Assert-True ($state.Status -eq "invalid") "corrupt providers file detected"
    $rows = New-ProviderRows
    $msg = Assert-Throws { Save-ProviderSetup $rows @(ConvertTo-OldRowsSnapshot $rows) (Get-Baseline) } "save with corrupt providers"
    Assert-True ($msg.Length -gt 0) "corrupt providers blocks save"
    Assert-FileText $script:providersFile "{ broken" "corrupt file not overwritten"

    # Missing catalog: legacy provider switch still needs models.json, but
    # formal/official settings save no longer requires or creates it.
    $fx = Initialize-Case "T12-nocatalog"
    Remove-Item -LiteralPath $script:catalog -Force
    $state = Get-CatalogState
    Assert-True ($state.Status -eq "missing") "missing catalog detected"
    $null = Assert-Throws { Switch-Provider "OpenAI" } "legacy switch without catalog"
    $rows = New-ProviderRows
    $resNoCat = Save-ProviderSetup $rows @(ConvertTo-OldRowsSnapshot $rows) (Get-Baseline)
    Assert-True (-not [bool]$resNoCat.CatalogChanged) "official save reports no catalog change"
    Assert-True (-not (Test-Path -LiteralPath $script:catalog)) "official save never creates models.json"

    # Corrupt catalog: detected, then becomes usable after repair.
    $fx = Initialize-Case "T12-badcatalog"
    Write-Utf8 $script:catalog "{ nope"
    Assert-True ((Get-CatalogState).Status -eq "invalid") "corrupt catalog detected"
    Write-Utf8 $script:catalog (ConvertTo-JsonPrettyText (New-CatalogDocument 0))
    Assert-True ((Get-CatalogState).Status -eq "ok") "repaired catalog reloads"
}

# ================================================================ T13
Run-Case "T13" {
    # Large catalog, Chinese display name, single reasoning level, add + reorder.
    $script:legacyFixture = $true
    $fx = Initialize-Case "T13" (600 * 1024)
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $cnName = [string]([char]0x6DF1) + [char]0x5EA6 + [char]0x6C42 + [char]0x7D22 + " Flash"
    $rows[1].Models[0].Display = $cnName
    Add-RowModel $rows[1] @{ Slug = "deepseek-new"; Display = "New Model"; Levels = @("high"); Default = "high" }
    $null = Save-ProviderSetup $rows $old (Get-Baseline)

    $size = (Get-Item -LiteralPath $script:catalog).Length
    Assert-True ($size -gt 500000) "catalog stays large"
    $doc = ConvertFrom-JsonSafe (Read-Text $script:catalog)
    $bySlug = @{}
    foreach ($e in @($doc["models"])) { $bySlug[[string]$e["slug"]] = $e }
    Assert-True ($bySlug.ContainsKey("gpt-6.3-astra")) "non-managed entry preserved"
    Assert-True ($bySlug.ContainsKey("deepseek-new")) "new entry added"
    Assert-True ([string]$bySlug["deepseek-flash"]["display_name"] -eq $cnName) "Chinese display name stored"
    $levels = @($bySlug["deepseek-new"]["supported_reasoning_levels"])
    Assert-True ($levels.Count -eq 1 -and [string]$levels[0]["effort"] -eq "high") "single-level array intact"

    # Secrets must never reach the log.
    $rows2 = New-ProviderRows
    $old2 = @(ConvertTo-OldRowsSnapshot $rows2)
    $rows2[1].Token = "sk-SECRET-TEST"
    $rows2[1].BaseUrl = "https://api.deepseek.com/v9"
    $script:testHooks = @{ FailCommitKind = "config" }
    $null = Assert-Throws { Save-ProviderSetup $rows2 $old2 (Get-Baseline) } "failure with a secret in memory"
    Assert-True (-not (($script:logLines -join "`n") -like "*sk-SECRET-TEST*")) "token never written to the log"
}

# ================================================================ T14
Run-Case "T14" {
    # Order-only change: no config write and no client restart.
    $script:legacyFixture = $true
    $fx = Initialize-Case "T14-order"
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $tmp = $rows[1]
    $rows[1] = $rows[2]
    $rows[2] = $tmp
    $cfgBefore = Read-Text $script:cfg
    $res = Save-ProviderSetup $rows $old (Get-Baseline)
    Assert-True (-not $res.ConfigChanged) "menu order does not touch config"
    Assert-True ($res.CatalogChanged -and $res.ProvidersChanged) "order change updates catalog and providers"
    Assert-FileText $script:cfg $cfgBefore "config bytes unchanged by reorder"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "no restart for reorder"

    # Catalog-only change: no config write.
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $rows[1].Models[0].Display = "DeepSeek Flash 3"
    $provBefore = Read-Text $script:providersFile
    $res = Save-ProviderSetup $rows $old (Get-Baseline)
    # Display names also live in .tray-providers.json, so ProvidersChanged is true
    # here; what matters is that config.toml is untouched and the client is not restarted.
    Assert-True (-not $res.ConfigChanged) "catalog-only change does not touch config"
    Assert-True ($res.CatalogChanged) "catalog change detected"
    Assert-True ($res.ProvidersChanged) "display name also updates the providers file"
    Assert-True ($script:test.StopCalls -eq 0) "no client stop for catalog-only change"

    # Repeating the current provider: no restart, no stop.
    $script:legacyFixture = $false
    $fx = Initialize-Case "T14-current"
    $res = Switch-Provider "OpenAI"
    Assert-True (-not $res.Changed) "current provider is a no-op"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "no restart for current provider"

    # Current provider with a valid non-preset model: keep that model (B), not
    # the history/preset (A). Zero writes, zero process calls.
    $fx = Initialize-Case "T14-current-model"
    $doc = ConvertFrom-JsonSafe (Read-Text $script:catalog)
    $list = New-Object System.Collections.ArrayList
    foreach ($m in @($doc["models"])) { [void]$list.Add($m) }
    [void]$list.Add([ordered]@{
        slug = "gpt-6.3-nova"; display_name = "GPT-6.3 Nova"; visibility = "list"; priority = 2
        supported_reasoning_levels = @([ordered]@{ effort = "low"; description = "Fast responses with lighter reasoning" })
        default_reasoning_level = "low"; base_instructions = "x"; context_window = 1000
    })
    $doc["models"] = $list.ToArray()
    Write-Utf8 $script:catalog (ConvertTo-JsonPrettyText $doc)
    Write-Utf8 $script:cfg (New-ConfigText "openai" "gpt-6.3-nova")
    Save-LastModels @{ openai = "gpt-6.3-astra" }
    $cfgBefore = Read-Text $script:cfg
    $res = Switch-Provider "OpenAI"
    Assert-True (-not $res.Changed) "current provider with a valid model is a no-op"
    Assert-True ($res.Model -eq "gpt-6.3-nova") "current model B kept, not history A"
    Assert-FileText $script:cfg $cfgBefore "no config write for the current model"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "no process calls for the current model"
    Assert-True ((Read-Text $script:lastModelFile) -like "*gpt-6.3-nova*") "current model B recorded"

    # Current provider but invalid current model: fall back to history/preset.
    $fx = Initialize-Case "T14-current-invalid"
    Write-Utf8 $script:cfg (New-ConfigText "openai" "glm-5.3-flash")
    Save-LastModels @{ openai = "gpt-6.3-astra" }
    $res = Switch-Provider "OpenAI"
    Assert-True ($res.Changed -and $res.Model -eq "gpt-6.3-astra") "invalid current model falls back"

    # Whitespace in history is not a valid model: preset is used.
    $fx = Initialize-Case "T14-history-space"
    Save-LastModels @{ deepseek = " deepseek-flash " }
    $res = Switch-Provider "DeepSeek"
    Assert-True ($res.Model -eq "deepseek-flash") "whitespace history falls back to preset"

    # Stale history (model no longer in the catalog): preset is used.
    $fx = Initialize-Case "T14-history-stale"
    Save-LastModels @{ deepseek = "deepseek-gone" }
    $res = Switch-Provider "DeepSeek"
    Assert-True ($res.Model -eq "deepseek-flash") "stale history falls back to preset"
}

# ================================================================ T15
Run-Case "T15" {
    # 005: a journal that parses but is structurally broken must be treated as
    # unknown: no rollback, no cleanup, no restart, and startup must refuse it.
    # Legacy direct-connection path still maintains models.json.
    $script:legacyFixture = $true
    foreach ($case in @("null-entry", "string-entry", "bad-version", "missing-field")) {
        $fx = Initialize-Case ("T15-structure-" + $case)
        $rows = New-ProviderRows
        $old = @(ConvertTo-OldRowsSnapshot $rows)
        Set-AllThreeChanges $rows
        $script:test.Running = $true
        $script:structCase = $case
        $script:injectedHashes = $null
        $script:injectedJournalHash = $null
        $script:testHooks = @{
            FailReadbackTag = "journal"
            CountRestore = $true
            OnJournalMarkFailure = {
                $cur = ConvertFrom-JsonSafe ([IO.File]::ReadAllText($script:pendingFile))
                switch ($script:structCase) {
                    "null-entry"   { $cur["files"][1] = $null }
                    "string-entry" { $cur["files"][1] = "bad" }
                    "bad-version"  { $cur["version"] = 2 }
                    "missing-field" {
                        $entry = $cur["files"][0]
                        if ($entry -is [System.Collections.IDictionary]) {
                            [void]$entry.Remove("candidate")
                        } else {
                            $first = [ordered]@{}
                            foreach ($p in @($entry.PSObject.Properties)) {
                                if ($p.Name -ne "candidate") { $first[$p.Name] = $p.Value }
                            }
                            $cur["files"][0] = $first
                        }
                    }
                }
                Write-Utf8 $script:pendingFile (ConvertTo-Json $cur -Depth 8)
                $script:injectedJournalHash = Get-FileHashHex $script:pendingFile
                $script:injectedHashes = Get-TargetHashes
            }
        }
        $null = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } ("structure " + $case)
        Assert-True ([int]$script:testHooks.RestoreCalls -eq 0) ("no rollback on structure " + $case)
        Assert-True ($script:test.StopCalls -eq 1 -and $script:test.StartCalls -eq 0) ("no restart on structure " + $case)
        Assert-True ($script:writeBlocked) ("writes blocked on structure " + $case)
        Assert-True ((Get-FileHashHex $script:pendingFile) -eq $script:injectedJournalHash) ("journal kept on structure " + $case)
        $now = Get-TargetHashes
        foreach ($k in @("config", "catalog", "providers")) {
            Assert-True ($now[$k] -eq $script:injectedHashes[$k]) ("file kept on structure " + $case + " (" + $k + ")")
        }
        Assert-True (@(Get-BackupNames).Count -ge 3) ("backups kept on structure " + $case)
        Assert-WritesBlocked
        Assert-True ((Get-FileHashHex $script:pendingFile) -eq $script:injectedJournalHash) ("blocked writes keep structure journal " + $case)
        $null = Assert-Throws { Invoke-PendingRecovery $false } ("startup rejects structure " + $case)
        Assert-True ((Get-FileHashHex $script:pendingFile) -eq $script:injectedJournalHash) ("startup keeps structure journal " + $case)
        $now2 = Get-TargetHashes
        foreach ($k in @("config", "catalog", "providers")) {
            Assert-True ($now2[$k] -eq $script:injectedHashes[$k]) ("startup keeps file " + $case + " (" + $k + ")")
        }
        Assert-True ([int]$script:testHooks.RestoreCalls -eq 0) ("startup never restores structure " + $case)
    }

    # 006 P0: cross-field contradictions and a damaged target set must be
    # rejected before any restore, on every simulated startup.
    foreach ($case in @("fake-first-create-config", "fake-first-create-catalog",
                        "contradict-existed", "kind-mismatch", "duplicate-target", "empty-files")) {
        $fx = Initialize-Case ("T15-batch-" + $case)
        $rows = New-ProviderRows
        $old = @(ConvertTo-OldRowsSnapshot $rows)
        Set-AllThreeChanges $rows
        $script:testHooks = @{ CrashAfterCommit = 3 }
        $null = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } ("crash before batch " + $case)
        $script:testHooks = @{ CountRestore = $true }
        $doc = ConvertFrom-JsonSafe (Read-Text $script:pendingFile)
        Assert-True ([string]$doc["stage"] -eq "prepared") ("prepared journal before " + $case)
        foreach ($f in @($doc["files"])) {
            Assert-True ((Get-FileSha256 ([string]$f["target"])) -eq [string]$f["candidate"]) ("target matches candidate before " + $case)
        }
        switch ($case) {
            "fake-first-create-config" {
                $i = Find-JournalKindIndex $doc "config"
                $doc["files"][$i]["existed"] = $false
                $doc["files"][$i]["baseline"] = $null
                $doc["files"][$i]["backup"] = $null
            }
            "fake-first-create-catalog" {
                $i = Find-JournalKindIndex $doc "catalog"
                $doc["files"][$i]["existed"] = $false
                $doc["files"][$i]["baseline"] = $null
                $doc["files"][$i]["backup"] = $null
            }
            "contradict-existed" {
                $i = Find-JournalKindIndex $doc "config"
                $doc["files"][$i]["existed"] = $false
            }
            "kind-mismatch" {
                $i = Find-JournalKindIndex $doc "catalog"
                $doc["files"][$i]["kind"] = "config"
            }
            "duplicate-target" {
                $i = Find-JournalKindIndex $doc "config"
                $copy = [ordered]@{}
                foreach ($k in @("kind", "target", "existed", "baseline", "candidate", "temp", "backup")) {
                    $copy[$k] = $doc["files"][$i][$k]
                }
                $list = New-Object System.Collections.ArrayList
                foreach ($e in @($doc["files"])) { [void]$list.Add($e) }
                [void]$list.Add($copy)
                $doc["files"] = $list.ToArray()
            }
            "empty-files" { $doc["files"] = @() }
        }
        Write-Utf8 $script:pendingFile (ConvertTo-Json $doc -Depth 8)
        $injectedJournal = Get-FileHashHex $script:pendingFile
        $injectedHashes = Get-TargetHashes
        $backupCount = @(Get-BackupNames).Count
        $backupBefore = Get-BackupFingerprints
        Assert-True ($backupCount -ge 3) ("backups exist before " + $case)
        for ($n = 0; $n -lt 2; $n++) {
            $null = Assert-Throws { Invoke-PendingRecovery $false } ("batch invalid " + $case + " #" + $n)
            Assert-True ((Get-FileHashHex $script:pendingFile) -eq $injectedJournal) ("journal kept on " + $case)
            $now = Get-TargetHashes
            foreach ($k in @("config", "catalog", "providers")) {
                Assert-True ($now[$k] -eq $injectedHashes[$k]) ("startup keeps file " + $case + " (" + $k + ")")
            }
            Assert-True ((($backupBefore -join "|") -eq ((Get-BackupFingerprints) -join "|"))) ("backups kept on " + $case)
        }
        Assert-True ([int]$script:testHooks.RestoreCalls -eq 0) ("no restore on " + $case)
        Assert-True ($script:writeBlocked) ("writes blocked on " + $case)
        Assert-WritesBlocked
        Assert-True ((Get-FileHashHex $script:pendingFile) -eq $injectedJournal) ("blocked writes keep batch journal " + $case)
    }

    # Positive: a legitimate first-created providers file is still removable by
    # a prepared rollback, and existing files return to their baseline.
    $fx = Initialize-Case "T15-valid-first-create"
    Remove-Item -LiteralPath $script:providersFile -Force
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    Set-AllThreeChanges $rows
    $beforeConfig = Get-FileHashHex $script:cfg
    $beforeCatalog = Get-FileHashHex $script:catalog
    $script:testHooks = @{ CrashAfterCommit = 3 }
    $null = Assert-Throws { Save-ProviderSetup $rows $old (Get-Baseline) } "crash after first create"
    $script:testHooks = $null
    $doc = ConvertFrom-JsonSafe (Read-Text $script:pendingFile)
    $provIndex = Find-JournalKindIndex $doc "providers"
    $provEntry = @($doc["files"])[$provIndex]
    Assert-True ([bool]$provEntry["existed"] -eq $false) "providers entry is first-create"
    $r = Invoke-PendingRecovery $false
    Assert-True ($r.Recovered) "prepared rollback recovers first-create batch"
    Assert-True (-not (Test-Path -LiteralPath $script:providersFile)) "first-created providers removed"
    Assert-True ((Get-FileHashHex $script:cfg) -eq $beforeConfig) "config restored to baseline"
    Assert-True ((Get-FileHashHex $script:catalog) -eq $beforeCatalog) "catalog restored to baseline"
    Assert-True (-not (Test-Path -LiteralPath $script:pendingFile)) "journal removed after first-create rollback"
}

# ================================================================ T16
Run-Case "T16" {
    # 008: the native tray menu and the WinForms fallback share one snapshot.
    # 009: menu commands must belong to the current flyout (see the end).
    $fx = Initialize-Case "T16-menu"
    $script:ni = [pscustomobject]@{ Text = "" }
    $snap = Get-MenuSnapshot
    Assert-True (@($snap.Items).Count -eq 4) "four providers in menu snapshot"
    Assert-True ([string]$snap.Items[0].Label -eq "OpenAI") "provider order preserved"
    Assert-True ([bool]$snap.Items[0].Checked) "current provider checked"
    Assert-True (-not [bool]$snap.Items[1].Checked) "other provider not checked"
    Assert-True ([string]$snap.Items[0].Provider -eq "openai") "provider id carried"
    Assert-True ($script:ni.Text -eq "SwopWay") "official tooltip stays fixed app name"

    # A provider missing its config section is disabled with a reason.
    $broken = (New-ConfigText "openai" "gpt-6.3-astra").Replace("[model_providers.deepseek]", "[model_providers.deepseek_off]")
    Write-Utf8 $script:cfg $broken
    $snap2 = Get-MenuSnapshot
    $deep = @($snap2.Items | Where-Object { [string]$_.Provider -eq "deepseek" })[0]
    Assert-True (-not [bool]$deep.Enabled) "missing section disables the item"
    Assert-True (([string]$deep.Reason).Length -gt 0) "disabled item carries a reason"

    # The settings projection never carries tokens.
    $fx = Initialize-Case "T16-session"
    $script:policyGatewayStarts = 0
    $script:testHooks = @{
        GatewayRuntime = { return @{ Exists = $false; Valid = $false } }
        GatewayPortFree = { return $true }
        StartGateway = { $script:policyGatewayStarts++; throw "unexpected gateway start" }
    }
    Assert-True (-not (Test-Path -LiteralPath (Get-LiteGatewaySecurePath))) "official starts without secure store"
    $originalOfficialConfig = Get-FileSnapshot $script:cfg
    $session = New-NativeSettingsSession "openai"
    $json = ConvertTo-Json $session.Payload -Depth 10 -Compress
    Assert-True ($json -notmatch "sk-ds") "settings projection omits tokens"
    $deepRow = @($session.Payload.rows | Where-Object { [string]$_.provider -eq "deepseek" })[0]
    Assert-True ([bool]$deepRow.hasKey) "projection reports a configured key"

    # Keep preserves the original token.
    $draft = @($session.Payload.rows)
    foreach ($d in $draft) { $d.keyMode = "keep"; $d.key = "" }
    $res = Invoke-NativeSettingsSave $session $draft
    Assert-True ([bool]$res.ok) ("native save succeeds: " + [string]$res.message)
    $cfgText = Read-Text $script:cfg
    $store1 = Read-LiteGatewaySecureStore
    Assert-True ([bool]$store1.Valid -and [string]$store1.Credentials['deepseek'].Token -ceq 'sk-ds') "keep migrates existing key to protected store"
    Assert-True ($cfgText -notmatch 'sk-ds|sk-glm|sk-mm') "official migration removes provider plaintext from TOML"
    Assert-True (Test-TopLevelValue $cfgText 'model_provider' 'openai') "first save keeps official top-level mode"
    Assert-True ((Test-Path -LiteralPath (Get-LiteGatewayCatalogPath)) -and (Test-Path -LiteralPath (Get-LiteGatewayActivePath))) "first official save creates projection and active route"
    $encrypted1 = Read-Text (Get-LiteGatewaySecurePath)
    $route1 = Read-Text (Get-LiteGatewayRoutePath (Get-LiteGatewayCurrentGeneration))
    Assert-True ($encrypted1 -notmatch 'sk-ds|sk-glm|sk-mm' -and $route1 -notmatch 'sk-ds|sk-glm|sk-mm') "first save stores no plaintext provider keys in artifacts"
    Assert-True (-not $encrypted1.Contains([string]$store1.ControlToken) -and -not $route1.Contains([string]$store1.ControlToken)) "control token stays protected"
    $configBackups = @(Get-ChildItem -LiteralPath $fx.Dir -Filter 'config.toml.bak-*' -File)
    Assert-True ($configBackups.Count -eq 1) "migration retains one protected config backup"
    $backupBytes = [IO.File]::ReadAllBytes($configBackups[0].FullName)
    $backupText = [Text.Encoding]::ASCII.GetString($backupBytes)
    Assert-True ($backupText -notmatch 'sk-ds|sk-glm|sk-mm') "migration backup contains no plaintext provider keys"
    $unprotectedBackup = [Security.Cryptography.ProtectedData]::Unprotect($backupBytes, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
    Assert-True ((Get-BytesSha256 $unprotectedBackup) -eq $originalOfficialConfig.Hash) "protected backup preserves original config bytes"
    foreach ($artifact in @(Get-ChildItem -LiteralPath $fx.Dir -Recurse -File)) {
        $artifactText = [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($artifact.FullName))
        Assert-True ($artifactText -notmatch 'sk-ds|sk-glm|sk-mm' -and -not $artifactText.Contains([string]$store1.ControlToken)) ("first save artifact contains no provider or control plaintext: " + $artifact.Name)
    }
    Assert-True ($script:policyGatewayStarts -eq 0) "first official save does not start gateway"

    # Replace and clear affect only the selected rows.
    $session2 = New-NativeSettingsSession "openai"
    $draft2 = @($session2.Payload.rows)
    foreach ($d in $draft2) {
        if ([string]$d.provider -eq "deepseek") { $d.keyMode = "replace"; $d.key = "sk-new-deepseek" }
        elseif ([string]$d.provider -eq "glm") { $d.keyMode = "clear"; $d.key = "" }
        else { $d.keyMode = "keep"; $d.key = "" }
    }
    $res2 = Invoke-NativeSettingsSave $session2 $draft2
    Assert-True ([bool]$res2.ok) ("native save with key intents: " + [string]$res2.message)
    $cfg2 = Read-Text $script:cfg
    $store2 = Read-LiteGatewaySecureStore
    Assert-True ([string]$store2.Credentials['deepseek'].Token -ceq 'sk-new-deepseek') "replace updates protected key"
    Assert-True (-not $store2.Credentials.ContainsKey('glm')) "clear removes protected key"
    Assert-True ([string]$store2.Credentials['minimax'].Token -ceq 'sk-mm') "untouched protected key stays"
    Assert-True ($cfg2 -notmatch 'sk-new-deepseek|sk-glm|sk-mm') "updated official TOML contains no provider keys"

    # A saved window may stay open because another page is committing or the
    # user edited during save. Refresh the saved baseline and retain row IDs.
    $refreshed = Refresh-NativeSettingsSession $session2 $draft2
    Assert-True ($refreshed.Id -eq $session2.Id) "saved session identity remains stable"
    foreach ($d in $draft2) {
        $d.keyMode = "keep"; $d.key = ""
        if ([string]$d.provider -eq "deepseek") { $d.label = "DeepSeek revised" }
    }
    $resRepeat = Invoke-NativeSettingsSave $refreshed $draft2
    Assert-True ([bool]$resRepeat.ok) ("subsequent save uses refreshed baseline: " + [string]$resRepeat.message)
    $cfgRepeat = Read-Text $script:cfg
    $storeRepeat = Read-LiteGatewaySecureStore
    Assert-True ([string]$storeRepeat.Credentials['deepseek'].Token -ceq 'sk-new-deepseek') "refreshed mapping preserves replaced protected key"
    Assert-True (-not $storeRepeat.Credentials.ContainsKey('glm')) "refreshed mapping preserves cleared protected key"
    Assert-True ([string]$storeRepeat.Credentials['minimax'].Token -ceq 'sk-mm') "refreshed mapping preserves untouched protected key"
    Assert-True ($cfgRepeat -notmatch 'sk-new-deepseek|sk-glm|sk-mm') "subsequent official save does not write plaintext"

    # A validation failure writes nothing.
    $beforeCfg = Get-FileHashHex $script:cfg
    $session3 = New-NativeSettingsSession "openai"
    $draft3 = @($session3.Payload.rows)
    $draft3[0].label = ""
    $res3 = Invoke-NativeSettingsSave $session3 $draft3
    Assert-True (-not [bool]$res3.ok) "invalid draft is rejected"
    Assert-True ((Get-FileHashHex $script:cfg) -eq $beforeCfg) "invalid draft writes nothing"

    $fx = Initialize-Case "T16-official-first-key"
    $script:policyGatewayStarts = 0
    $script:testHooks = @{
        GatewayRuntime = { return @{ Exists = $false; Valid = $false } }
        GatewayPortFree = { return $true }
        StartGateway = { $script:policyGatewayStarts++; throw "unexpected gateway start" }
    }
    $firstSession = New-NativeSettingsSession "openai"
    $firstDraft = @($firstSession.Payload.rows)
    foreach ($d in $firstDraft) {
        $d.keyMode = 'keep'; $d.key = ''
        if ([string]$d.provider -eq 'deepseek') { $d.keyMode = 'replace'; $d.key = 'fixture-official-first' }
    }
    $firstResult = Invoke-NativeSettingsSave $firstSession $firstDraft
    Assert-True ([bool]$firstResult.ok) ('first official key save succeeds: ' + [string]$firstResult.message)
    $firstCfg = Read-Text $script:cfg
    $firstStore = Read-LiteGatewaySecureStore
    Assert-True ([bool]$firstStore.Valid -and [string]$firstStore.Credentials['deepseek'].Token -ceq 'fixture-official-first') "first official key saved in DPAPI"
    Assert-True (-not $firstCfg.Contains('fixture-official-first')) "first official key absent from config"
    Assert-True (Test-TopLevelValue $firstCfg 'model_provider' 'openai') "first official key save preserves mode"
    Assert-True ($script:policyGatewayStarts -eq 0) "first official key save does not start gateway"

    # A crash after replacing config recovers from the protected backup.
    $fx = Initialize-Case "T16-protected-backup-recovery"
    $snap = Get-FileSnapshot $script:cfg
    $op = New-OperationId
    $ch = New-FileChange "config" $script:cfg ($snap.Text + "`r`n# fixture-change") $snap $op 0
    $script:testHooks = @{ CrashAfterCommit = 1 }
    $null = Assert-Throws { Invoke-ChangeBatch @($ch) $op $null } "crash after protected config replacement"
    $journal = Read-PendingJournal
    Assert-True ([bool]$journal['files'][0]['backupProtected']) "journal marks protected config backup"
    $script:testHooks = $null
    $recovery = Invoke-PendingRecovery $false
    Assert-True ([bool]$recovery.Recovered -and (Get-FileSha256 $script:cfg) -eq $snap.Hash) "crash recovery restores exact config bytes"

    # Recovery remains compatible with a pre-existing version-1 plain backup.
    $fx = Initialize-Case "T16-legacy-backup-recovery"
    $snap = Get-FileSnapshot $script:cfg
    $oldBytes = [IO.File]::ReadAllBytes($script:cfg)
    $op = New-OperationId
    $ch = New-FileChange "config" $script:cfg ($snap.Text + "`r`n# old-fixture-change") $snap $op 0
    [IO.File]::WriteAllBytes($ch.Backup, $oldBytes)
    $ch.BackupProtected = $false
    $journal = New-JournalDocument $op "prepared" @($ch)
    $journal['files'][0].Remove('backupProtected')
    New-PendingJournal $journal
    Invoke-CommitChange $ch
    $recovery = Invoke-PendingRecovery $false
    Assert-True ([bool]$recovery.Recovered -and (Get-FileSha256 $script:cfg) -eq $snap.Hash) "old journal and backup still recover"

    # An unreadable protected backup must preserve the journal and new file.
    $fx = Initialize-Case "T16-corrupt-protected-backup"
    $snap = Get-FileSnapshot $script:cfg
    $op = New-OperationId
    $ch = New-FileChange "config" $script:cfg ($snap.Text + "`r`n# fixture-candidate") $snap $op 0
    $journal = New-JournalDocument $op "prepared" @($ch)
    New-PendingJournal $journal
    Invoke-CommitChange $ch
    [IO.File]::WriteAllBytes($ch.Backup, [byte[]](1,2,3,4))
    $null = Assert-Throws { Invoke-PendingRecovery $false } "corrupt protected backup"
    Assert-True ((Test-Path -LiteralPath $script:pendingFile) -and (Get-FileSha256 $script:cfg) -eq $ch.Candidate) "corrupt backup leaves candidate and journal intact"

    # 009: menu commands must belong to the current flyout and still match a
    # live, enabled provider. Stale or mismatched commands dispatch nothing.
    $fx = Initialize-Case "T16-menu-command"
    $script:ni = New-Object PSObject -Property @{ Text = "" }
    Add-Member -InputObject $script:ni -MemberType ScriptMethod -Name ShowBalloonTip -Value { param($a, $b, $c, $d) }
    $script:switchCalls = 0
    function Set-Model([string]$label) { $script:switchCalls++ }

    $script:nativeShownRequest = 10
    Invoke-NativeMenuCommand @{ requestId = 9; action = "switch"; label = "DeepSeek"; provider = "deepseek" }
    Assert-True ($script:switchCalls -eq 0) "stale request dispatches nothing"

    Invoke-NativeMenuCommand @{ requestId = 10; action = "switch"; label = "DeepSeek"; provider = "openai" }
    Assert-True ($script:switchCalls -eq 0) "provider mismatch dispatches nothing"

    $broken = (New-ConfigText "openai" "gpt-6.3-astra").Replace("[model_providers.deepseek]", "[model_providers.deepseek_off]")
    Write-Utf8 $script:cfg $broken
    Invoke-NativeMenuCommand @{ requestId = 10; action = "switch"; label = "DeepSeek"; provider = "deepseek" }
    Assert-True ($script:switchCalls -eq 0) "disabled provider dispatches nothing"

    Write-Utf8 $script:cfg (New-ConfigText "openai" "gpt-6.3-astra")
    Invoke-NativeMenuCommand @{ requestId = 10; action = "switch"; label = "DeepSeek"; provider = "deepseek" }
    Assert-True ($script:switchCalls -eq 1) "valid command dispatches once"

    # 010: a consumed request cannot run twice, and Closed only invalidates
    # the request it belongs to.
    Invoke-NativeMenuCommand @{ requestId = 10; action = "switch"; label = "DeepSeek"; provider = "deepseek" }
    Assert-True ($script:switchCalls -eq 1) "duplicate command is ignored"

    $script:nativeShownRequest = 12
    Complete-NativeUiMessage @{ type = "menuClosed"; requestId = 11 }
    Invoke-NativeMenuCommand @{ requestId = 12; action = "switch"; label = "DeepSeek"; provider = "deepseek" }
    Assert-True ($script:switchCalls -eq 2) "stale closed event keeps current request"

    $script:nativeShownRequest = 13
    Complete-NativeUiMessage @{ type = "menuClosed"; requestId = 13 }
    Invoke-NativeMenuCommand @{ requestId = 13; action = "switch"; label = "DeepSeek"; provider = "deepseek" }
    Assert-True ($script:switchCalls -eq 2) "closed request is rejected"

    # 010: protocol ready and anchor ready are separate gates.
    $script:nativeUiReady = $false
    $script:nativeMenuReady = $false
    Assert-True (-not (Test-NativeMenuReady)) "both ready flags required"
    Complete-NativeUiMessage @{ type = "ready" }
    Assert-True (-not (Test-NativeMenuReady)) "protocol ready alone is not enough"
    Complete-NativeUiMessage @{ type = "trayReady" }
    Assert-True (Test-NativeMenuReady) "both ready flags enable native menu"

    # 013: tray entries use the provider's actual label. The settings list may
    # add a display-only login suffix, but commands must match the stable
    # provider id and the original label instead of parsing that suffix.
    $fx = Initialize-Case "T16-menu-labels"
    $script:ni = New-Object PSObject -Property @{ Text = "" }
    Add-Member -InputObject $script:ni -MemberType ScriptMethod -Name ShowBalloonTip -Value { param($a, $b, $c, $d) }
    $script:switchCalls = 0
    $script:lastSwitchLabel = ""
    function Set-Model([string]$label) { $script:switchCalls++; $script:lastSwitchLabel = $label }
    $rows = New-ProviderRows
    $rows[0].Label = "My OpenAI"
    $rows[1].Label = "DeepSeek (login)"
    $rows[2].Label = "BigModel (login)"
    Write-Utf8 $script:providersFile (ConvertTo-JsonPrettyText (ConvertTo-ProviderDocument $rows))
    $snap = Get-MenuSnapshot
    Assert-True ($script:ni.Text -eq "SwopWay") "official tooltip stays fixed app name without OpenAI row"
    Assert-True (@($snap.Items | Where-Object { [string]$_.Label -eq "DeepSeek (login)" -and [string]$_.Provider -eq "deepseek" }).Count -eq 1) "snapshot keeps custom label with provider id"

    $script:nativeShownRequest = 20
    Invoke-NativeMenuCommand @{ requestId = 20; action = "switch"; label = "My OpenAI"; provider = "openai" }
    Assert-True ($script:switchCalls -eq 1 -and $script:lastSwitchLabel -eq "My OpenAI") "custom label dispatches by provider id"

    $script:nativeShownRequest = 21
    Invoke-NativeMenuCommand @{ requestId = 21; action = "switch"; label = "DeepSeek (login)"; provider = "deepseek" }
    Assert-True ($script:switchCalls -eq 2) "same-suffix label dispatches with its provider"

    $script:nativeShownRequest = 22
    Invoke-NativeMenuCommand @{ requestId = 22; action = "switch"; label = "DeepSeek (login)"; provider = "glm" }
    Assert-True ($script:switchCalls -eq 2) "same-suffix label with the wrong provider is rejected"

    $script:nativeShownRequest = 23
    Invoke-NativeMenuCommand @{ requestId = 22; action = "switch"; label = "My OpenAI"; provider = "openai" }
    Assert-True ($script:switchCalls -eq 2) "expired request is rejected"

    $script:nativeShownRequest = 24
    Invoke-NativeMenuCommand @{ requestId = 24; action = "switch"; label = "My OpenAI"; provider = "openai" }
    Invoke-NativeMenuCommand @{ requestId = 24; action = "switch"; label = "My OpenAI"; provider = "openai" }
    Assert-True ($script:switchCalls -eq 3) "duplicate label command dispatches once"
}

# ================================================================ T17
# 015: hot-switch protocol stubs, auth policy, CODEX_HOME, pending retry.
function New-FakeHotService([string]$cfgPath, [string]$provider, [string]$model, [string]$version) {
    return @{
        Provider = $provider
        Model = $model
        Version = $version
        Calls = (New-Object System.Collections.ArrayList)
        Writes = (New-Object System.Collections.ArrayList)
        Opens = 0
        Closes = 0
        CanChangeDefault = $true
        VersionConflict = $false
        TimeoutAfterWrite = $false
        ServiceStaleAfterWrite = $false
        Overridden = $false
        WriteResultFilePath = $cfgPath
        LayerMode = "ok"
        OpenReturnsNull = $false
        OpenFailureKind = "CapabilityUnavailable"
        OpenFailureCode = "EndpointUnavailable"
        SlowMs = 0
        SlowRpcMs = 0
        ArmListFailuresAfterWrite = 0
        FailListRemaining = 0
        EffectiveProviders = $null
        LoadedThreadIds = @("session-old", "session-known", "session-new")
    }
}

function Clear-FakeRouteProfiles {
    $p = Get-HotRouteProfilePath
    if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force }
    $null = Refresh-HotVerifiedRouteProfiles
}

function Install-FakeHotBridge($fake) {
    $script:fakeHot = $fake
    if (-not $script:hotTestData) {
        $script:hotTestData = @{
            DesktopPid = "test-pid"
            DesktopStartTicks = "1"
            DesktopCount = 1
            PackageVersion = "test-pkg"
        }
    }
    $b = Get-HotCapabilityBinding
    $script:fakeDesktopObservation = @{
        Ok = $true
        MainPid = [string]$script:hotTestData["DesktopPid"]
        MainStartTicks = [string]$script:hotTestData["DesktopStartTicks"]
        KnownSessionId = "session-known"
        ChangedFrom = @("session-old")
        ExpectedLoaded = @("session-old", "session-known", "session-new")
        Code = ""
        Reason = ""
    }
    $null = Save-HotVerifiedRouteProfile @{
        PackageVersion = [string]$b.PackageVersion
        ConnectionMode = [string]$b.ConnectionMode
        RouteVerified = $true
        VerifiedMethod = "isolated-desktop-new-session"
        VerifiedAt = "2026-12-15T00:00:00Z"
    }
}

function Get-LastModelsFileObject {
    if (-not (Test-Path -LiteralPath $script:lastModelFile)) { return @{} }
    $j = Get-Content -LiteralPath $script:lastModelFile -Raw | ConvertFrom-Json
    $h = @{}
    foreach ($p in $j.PSObject.Properties) { $h[[string]$p.Name] = [string]$p.Value }
    return $h
}

function Set-TestTrayIcon {
    $global:MpscTestBalloons = New-Object System.Collections.ArrayList
    $script:testBalloons = $global:MpscTestBalloons
    $script:ni = New-Object PSObject -Property @{ Text = "" }
    Add-Member -InputObject $script:ni -MemberType ScriptMethod -Name ShowBalloonTip -Value {
        param($timeout, $title, $text, $icon)
        if ($null -ne $global:MpscTestBalloons) {
            [void]$global:MpscTestBalloons.Add(@{ Title = [string]$title; Text = [string]$text; Icon = [string]$icon })
        }
    }
}

function Pump-SwitchJobForTest([int]$timeoutMs = 10000) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($script:switchJob -and $sw.ElapsedMilliseconds -lt $timeoutMs) {
        if ($script:switchJob.Handle.IsCompleted) {
            [void](Complete-SwitchJob)
        } else {
            Start-Sleep -Milliseconds 15
        }
    }
    return (-not $script:switchJob)
}

function Pump-StartupVerifyForTest([int]$timeoutMs = 10000) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($script:startupVerifyJob -and $sw.ElapsedMilliseconds -lt $timeoutMs) {
        if ($script:startupVerifyJob.Handle.IsCompleted) {
            [void](Complete-StartupVerifyJob)
        } else {
            Start-Sleep -Milliseconds 15
        }
    }
    return (-not $script:startupVerifyJob)
}

function Get-WorkspaceJunkCount([string]$dir) {
    $n = 0
    foreach ($p in @(Get-ChildItem -LiteralPath $dir -Force -ErrorAction SilentlyContinue)) {
        $nm = [string]$p.Name
        if ($nm -like "*.bak-*" -or $nm -like "*.tmp*" -or $nm -eq ".tray-hot-pending.json") { $n++ }
    }
    return $n
}

Run-Case "T17" {
    Set-TestTrayIcon
    # Shared root honors CODEX_HOME and normalizes it to an absolute path.
    $oldCodexHome = $env:CODEX_HOME
    try {
        $homeRoot = Join-Path $script:testRoot "custom-codex-home"
        $env:CODEX_HOME = (Join-Path $homeRoot "sub\..")
        $expectedRoot = [IO.Path]::GetFullPath($homeRoot)
        Assert-True ((Resolve-CodexRoot) -eq $expectedRoot) "CODEX_HOME is normalized to absolute path"
        $env:CODEX_HOME = ""
        $expectedDefault = [IO.Path]::GetFullPath((Join-Path $env:USERPROFILE ".codex"))
        Assert-True ((Resolve-CodexRoot) -eq $expectedDefault) "empty CODEX_HOME falls back to USERPROFILE .codex"
    } finally {
        $env:CODEX_HOME = $oldCodexHome
    }

    # Auth policy: TOML boolean, duplicates, nested auth tables, external auth
    # conflicts and global login restrictions are blocked before any write.
    $fx = Initialize-Case "T17-auth"
    $baseText = New-ConfigText "openai" "gpt-6.3-astra"
    $okPolicy = Test-ProviderAuthPolicy $baseText "deepseek"
    Assert-True ([bool]$okPolicy.Ok) "normal third-party section passes auth policy"
    $openAiOk = Test-ProviderAuthPolicy ($baseText + "`nforced_login_method = `"chatgpt`"`n") "openai"
    Assert-True ([bool]$openAiOk.Ok) "openai with chatgpt login method passes auth policy"

    $badBool = $baseText.Replace('experimental_bearer_token = "sk-ds"', "experimental_bearer_token = `"sk-ds`"`nrequires_openai_auth = true")
    $p1 = Test-ProviderAuthPolicy $badBool "deepseek"
    Assert-True (-not [bool]$p1.Ok) "requires_openai_auth = true is blocked"
    Assert-True ((@($p1.Problems) -join " ") -match "requires_openai_auth") "reason names requires_openai_auth"

    $quotedBool = $baseText.Replace('experimental_bearer_token = "sk-ds"', "experimental_bearer_token = `"sk-ds`"`nrequires_openai_auth = `"true`"")
    $p2 = Test-ProviderAuthPolicy $quotedBool "deepseek"
    Assert-True (-not [bool]$p2.Ok) "quoted requires_openai_auth is not accepted as a TOML boolean"

    $dupBool = $baseText.Replace('experimental_bearer_token = "sk-ds"', "experimental_bearer_token = `"sk-ds`"`nrequires_openai_auth = false`nrequires_openai_auth = false")
    $p3 = Test-ProviderAuthPolicy $dupBool "deepseek"
    Assert-True (-not [bool]$p3.Ok) "duplicate requires_openai_auth is blocked"

    $nested = $baseText + "`n[model_providers.deepseek.auth]`nmode = `"token`"`n"
    $p4 = Test-ProviderAuthPolicy $nested "deepseek"
    Assert-True (-not [bool]$p4.Ok) "nested auth table under provider is blocked"

    $conflict = $baseText.Replace('experimental_bearer_token = "sk-ds"', "experimental_bearer_token = `"sk-ds`"`nenv_key = `"DEEPSEEK_API_KEY`"")
    $p5 = Test-ProviderAuthPolicy $conflict "deepseek"
    Assert-True (-not [bool]$p5.Ok) "env_key plus bearer token conflict is blocked"

    $badGlobal = $baseText.Replace("model = `"openai`"", "model = `"openai`"") + "`npreferred_auth_method = `"apikey`"`n"
    $badGlobal = (New-ConfigText "openai" "gpt-6.3-astra").Replace("model_provider = `"openai`"", "model_provider = `"openai`"`npreferred_auth_method = `"apikey`"")
    $p6 = Test-ProviderAuthPolicy $badGlobal "openai"
    Assert-True (-not [bool]$p6.Ok) "openai global API-key preference is blocked"

    # 016: quoted TOML keys, inline auth, effective-config auth and unrelated
    # subtables must be classified by real key semantics.
    $quotedKey = $baseText.Replace('experimental_bearer_token = "sk-ds"', 'experimental_bearer_token = "sk-ds"' + "`n" + '"requires_openai_auth" = true')
    $pq1 = Test-ProviderAuthPolicy $quotedKey "deepseek"
    Assert-True (-not [bool]$pq1.Ok) "quoted requires_openai_auth = true is blocked"
    Assert-True ((@($pq1.Problems) -join " ") -match "requires_openai_auth") "quoted key reason names the field"
    $quotedDup = $baseText.Replace('experimental_bearer_token = "sk-ds"', 'experimental_bearer_token = "sk-ds"' + "`n" + 'requires_openai_auth = false' + "`n" + '"requires_openai_auth" = false')
    $pq2 = Test-ProviderAuthPolicy $quotedDup "deepseek"
    Assert-True (-not [bool]$pq2.Ok) "duplicate bare/quoted key declaration is blocked"
    $inlineAuth = $baseText.Replace('experimental_bearer_token = "sk-ds"', 'experimental_bearer_token = "sk-ds"' + "`n" + 'auth = { mode = "token" }')
    $pq3 = Test-ProviderAuthPolicy $inlineAuth "deepseek"
    Assert-True (-not [bool]$pq3.Ok) "inline auth table is blocked"
    $dottedAuth = $baseText.Replace('experimental_bearer_token = "sk-ds"', 'experimental_bearer_token = "sk-ds"' + "`n" + 'auth.mode = "token"')
    $pq4 = Test-ProviderAuthPolicy $dottedAuth "deepseek"
    Assert-True (-not [bool]$pq4.Ok) "dotted auth key is blocked"
    $unrelatedSub = $baseText + "`n[model_providers.deepseek.headers]`nX-Test = `"1`"`n"
    $pq5 = Test-ProviderAuthPolicy $unrelatedSub "deepseek"
    Assert-True ([bool]$pq5.Ok) "unrelated provider subtable is not mislabeled as auth"

    $diskFalse = $baseText.Replace('experimental_bearer_token = "sk-ds"', 'experimental_bearer_token = "sk-ds"' + "`n" + 'requires_openai_auth = false')
    $pq6 = Test-ProviderAuthPolicy $diskFalse "deepseek"
    Assert-True ([bool]$pq6.Ok) "disk requires_openai_auth = false passes without effective override"
    $effTrue = @{ model_providers = @{ deepseek = @{ requires_openai_auth = $true } } }
    $pq7 = Test-ProviderAuthPolicy $diskFalse "deepseek" $effTrue
    Assert-True (-not [bool]$pq7.Ok) "effective provider requires_openai_auth = true is blocked"
    $effAuth = @{ model_providers = @{ deepseek = @{ auth = @{ mode = "token" } } } }
    $pq8 = Test-ProviderAuthPolicy $diskFalse "deepseek" $effAuth
    Assert-True (-not [bool]$pq8.Ok) "effective provider inline auth is blocked"
    $effDiscord = @{ model_providers = @{ deepseek = @{ experimental_bearer_token = "x"; env_key = "KEY" } } }
    $pq9 = Test-ProviderAuthPolicy $diskFalse "deepseek" $effDiscord
    Assert-True (-not [bool]$pq9.Ok) "effective provider token/env_key conflict is blocked"

    Write-Utf8 $script:cfg $badBool
    $script:test.Running = $true
    $thrown = Assert-Throws { Switch-Provider "DeepSeek" } "auth policy blocks switch before touching the client"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "auth block does not stop or start Codex"
    Assert-True ((Read-Text $script:cfg) -eq $badBool) "auth block preserves user config"

    $snapAuth = Get-MenuSnapshot
    $deepAuth = @($snapAuth.Items | Where-Object { [string]$_.Provider -eq "deepseek" })[0]
    Assert-True (-not [bool]$deepAuth.Enabled) "menu disables provider blocked by auth policy"
    Assert-True (([string]$deepAuth.Reason) -match "requires_openai_auth") "menu reason names the auth field"

    # 019: a valid running switch performs read-only preflight probes and then
    # directly restarts Codex without asking for confirmation or writing RPC.
    $fx = Initialize-Case "T17-hot-ok"
    $script:test.Running = $true
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    Install-FakeHotBridge $fake
    $res = Switch-Provider "DeepSeek"
    Assert-True ([string]$res.Outcome -eq "Applied" -and [string]$res.Mode -eq "Restart") "direct switch returns Applied Restart"
    Assert-True ($res.Changed -and $res.DidStop -and $res.Started -and $res.StartConfirmed) "direct switch stops, writes and confirms start"
    Assert-True ($script:test.StopCalls -eq 1 -and $script:test.StartCalls -eq 1) "direct switch stops and starts once"
    Assert-True ($fake.Writes.Count -eq 0) "direct switch never sends a hot RPC write"
    Assert-True ($fake.Opens -ge 1 -and $fake.Opens -eq $fake.Closes) "read-only preflight bridge is closed"
    Assert-True (@(Get-Command Ask-SwitchRestart -ErrorAction SilentlyContinue).Count -eq 0) "no confirmation prompt helper exists"
    $cfgAfterHot = Read-Text $script:cfg
    Assert-True ((Test-TopLevelValue $cfgAfterHot "model_provider" "deepseek") -and (Test-TopLevelValue $cfgAfterHot "model" "deepseek-flash")) "disk contains target provider and model"
    $hist = Get-LastModelsFileObject
    Assert-True ([string]$hist["openai"] -eq "gpt-6.3-astra") "leaving valid model is recorded"
    Assert-True ([string]$hist["deepseek"] -eq "deepseek-flash") "target model is recorded after direct switch"
    $snapHot = Get-MenuSnapshot
    $deepHot = @($snapHot.Items | Where-Object { [string]$_.Provider -eq "deepseek" })[0]
    Assert-True ([bool]$deepHot.Checked) "confirmed target is checked in the menu"

    # Preflight conflict: service effective state disagrees with disk. The
    # switch must abort without stopping Codex or writing anything.
    $fx = Initialize-Case "T17-preflight-conflict"
    $script:test.Running = $true
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    $fake.Provider = "glm"
    $fake.Model = "glm-5.3-flash"
    Install-FakeHotBridge $fake
    $beforeCfg = Read-Text $script:cfg
    $resC = Switch-Provider "DeepSeek"
    Assert-True ([string]$resC.Outcome -eq "Conflict") "preflight conflict returns Conflict"
    Assert-True (([string]$resC.Reason).Contains(([string][char]0x6838) + [string][char]0x5BF9)) "preflight conflict reason is actionable"
    Assert-True ($fake.Writes.Count -eq 0) "preflight conflict sends no RPC write"
    Assert-True ((Read-Text $script:cfg) -eq $beforeCfg) "preflight conflict leaves config unchanged"
    Assert-True (-not (Test-Path -LiteralPath $script:lastModelFile)) "preflight conflict does not record history"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "preflight conflict never stops or starts Codex"

    # Lower-level hot write recovery remains covered for internal pending
    # verification: version conflict reports Conflict without process stop.
    $fx = Initialize-Case "T17-conflict"
    $script:test.Running = $true
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    $fake.VersionConflict = $true
    Install-FakeHotBridge $fake
    $beforeCfg = Read-Text $script:cfg
    $planConflict = Get-SwitchPlan "DeepSeek"
    $resC = Invoke-HotSwitch $planConflict
    Assert-True ([string]$resC.Outcome -eq "Conflict") "version conflict returns Conflict"
    Assert-True (([string]$resC.Reason).Contains(([string][char]0x7248) + [string][char]0x672C + [string][char]0x51B2 + [string][char]0x7A81)) "conflict reason is actionable"
    Assert-True ($fake.Writes.Count -eq 1) "conflict does not retry the write automatically"
    Assert-True ((Read-Text $script:cfg) -eq $beforeCfg) "conflict leaves config unchanged"
    Assert-True (-not (Test-Path -LiteralPath $script:lastModelFile)) "conflict does not record history"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "conflict never stops or starts Codex"

    # Lower-level write then timeout: one fresh read-only connection verifies
    # the target took effect, records history, and never resends the write.
    $fx = Initialize-Case "T17-timeout"
    $script:test.Running = $true
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    $fake.TimeoutAfterWrite = $true
    Install-FakeHotBridge $fake
    $planTimeout = Get-SwitchPlan "BigModel"
    $resT = Invoke-HotSwitch $planTimeout
    Assert-True ([string]$resT.Outcome -eq "Applied") ("write-then-timeout recovers after fresh read: " + [string]$resT.Outcome + "/" + [string]$resT.Reason)
    Assert-True ([bool]$resT.ConfirmedAfterTimeout) "recovery result is marked ConfirmedAfterTimeout"
    Assert-True ($fake.Writes.Count -eq 1) "timeout recovery never resends batchWrite"
    Assert-True ($fake.Opens -ge 2) "timeout recovery opens a fresh connection for read-only verification"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "timeout recovery never stops or starts Codex"
    Assert-True ([string]$resT.LeaveProvider -eq "openai" -and [string]$resT.LeaveModel -eq "gpt-6.3-astra" -and [string]$resT.Provider -eq "glm" -and [string]$resT.Model -eq "glm-5.3-flash") "recovered success reports leaving and target models"

    # Pending: disk written but service state not yet matching. Menu unchecks
    # and allows retry; retry verifies read-only and then confirms.
    $fx = Initialize-Case "T17-pending"
    $script:test.Running = $true
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    $fake.ServiceStaleAfterWrite = $true
    Install-FakeHotBridge $fake
    $planPending = Get-SwitchPlan "MiniMax"
    $resP = Invoke-HotSwitch $planPending
    Assert-True ([string]$resP.Outcome -eq "Pending") "stale service state returns Pending"
    Assert-True ([bool]$resP.ConfigWritten) "pending marks config as written"
    Assert-True ($fake.Writes.Count -eq 1) "pending does not resend the write"
    Assert-True (-not (Test-Path -LiteralPath $script:lastModelFile)) "pending does not record history"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "pending never restarts Codex"
    $script:ni = [pscustomobject]@{ Text = "" }
    $snapP = Get-MenuSnapshot
    $mmP = @($snapP.Items | Where-Object { [string]$_.Provider -eq "minimax" })[0]
    Assert-True (-not [bool]$mmP.Checked) "pending target is unchecked"
    Assert-True ([bool]$mmP.Enabled) "pending target remains clickable for retry"
    Assert-True (([string]$mmP.Reason).Contains(([string][char]0x5F85) + [string][char]0x786E + [string][char]0x8BA4)) "pending item explains the pending state"
    # Service catches up; retry uses verify-only and never sends another write
    # or stops/starts Codex.
    $fake.ServiceStaleAfterWrite = $false
    $fake.Provider = "minimax"
    $fake.Model = "MiniMax-M4"
    $resR = Switch-Provider "MiniMax"
    Assert-True ([string]$resR.Outcome -eq "Applied") "pending retry confirms Applied"
    Assert-True ([bool]$resR.VerifiedOnly) "pending retry is read-only verification"
    Assert-True ($fake.Writes.Count -eq 1) "pending retry never writes again"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "pending retry never stops or starts Codex"
    $snapR = Get-MenuSnapshot
    $mmR = @($snapR.Items | Where-Object { [string]$_.Provider -eq "minimax" })[0]
    Assert-True ([bool]$mmR.Checked) "confirmed retry checks the target"

    # Proxy unavailable (known capability missing) and no pending write:
    # switch directly restarts without any confirmation prompt.
    $fx = Initialize-Case "T17-unavailable"
    $script:test.Running = $true
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    $fake.OpenReturnsNull = $true
    Install-FakeHotBridge $fake
    $resU = Switch-Provider "DeepSeek"
    Assert-True ([string]$resU.Outcome -eq "Applied" -and [string]$resU.Mode -eq "Restart") "missing endpoint falls back to direct restart"
    Assert-True ($script:test.StopCalls -eq 1 -and $script:test.StartCalls -eq 1) "missing endpoint restarts once without prompt"
    Assert-True ($fake.Writes.Count -eq 0) "missing endpoint sends no hot RPC write"
    Assert-True ((Test-TopLevelValue (Read-Text $script:cfg) "model_provider" "deepseek")) "direct restart writes target provider"

    # Missing user layer / wrong config path / policy-disabled default block
    # before any write.
    $fx = Initialize-Case "T17-gates"
    $script:test.Running = $true
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    $fake.LayerMode = "wrongpath"
    Install-FakeHotBridge $fake
    $resG = Switch-Provider "DeepSeek"
    Assert-True ([string]$resG.Outcome -eq "Blocked") "wrong user layer path returns Blocked"
    Assert-True ($fake.Writes.Count -eq 0) "wrong layer path writes nothing"
    Assert-True ((@($resG.Reason) -join "").Contains(([string][char]0x7528) + [string][char]0x6237 + [string][char]0x914D + [string][char]0x7F6E + [string][char]0x5C42)) "wrong layer path reason is specific"

    $fx = Initialize-Case "T17-gates2"
    $script:test.Running = $true
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    $fake.CanChangeDefault = $false
    Install-FakeHotBridge $fake
    $resG2 = Switch-Provider "DeepSeek"
    Assert-True ([string]$resG2.Outcome -eq "Blocked") "policy-disabled default returns Blocked"
    Assert-True ($fake.Writes.Count -eq 0) "policy-disabled default writes nothing"

    # Account helper reports only the type, never an account identifier.
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    Install-FakeHotBridge $fake
    $acct = Get-CodexAccountSummary @{ Fake = $true }
    Assert-True ([bool]$acct.Ok -and [string]$acct.Type -eq "chatgpt") "account helper returns account type"
    Assert-True (-not ($acct.Keys -contains "AccountId")) "account helper exposes no account identifier"

    # 016 P1: Set-Model only prompts for restart when capability is missing.
    # Blocked cases (wrong user-layer path, policy-disabled default, effective
    # auth conflict) must not prompt, stop, start, write RPC, replace files or
    # record history.
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
    $successPrefix = ([string][char]0x5DF2) + [string][char]0x5207 + [string][char]0x6362 + [string][char]0x5230
    $pendingWord = ([string][char]0x5F85) + [string][char]0x786E + [string][char]0x8BA4

    $fx = Initialize-Case "T17-p0-blocked-layer"
    $script:test.Running = $true
    Set-TestTrayIcon
    $script:test.HookCount = 0
    $script:testHooks = @{ AfterPreflight = { $script:test.HookCount++ } }
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    $fake.LayerMode = "wrongpath"
    Install-FakeHotBridge $fake
    $beforeBlocked = Read-Text $script:cfg
    Set-Model "DeepSeek"
    Assert-True (Pump-SwitchJobForTest) "blocked layer Set-Model completes"
    Assert-True ($script:test.HookCount -eq 0) "blocked layer stops before execution recheck"
    Assert-True ($fake.Writes.Count -eq 0) "blocked layer sends no RPC write"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "blocked layer never stops or starts Codex"
    Assert-True ((Read-Text $script:cfg) -eq $beforeBlocked) "blocked layer leaves config unchanged"
    Assert-True (-not (Test-Path -LiteralPath $script:lastModelFile)) "blocked layer records no history"
    Assert-True ((Get-WorkspaceJunkCount $fx.Dir) -eq 0) "blocked layer creates no replacement or pending files"
    Assert-True (-not $script:busy) "blocked layer releases UI busy"

    $fx = Initialize-Case "T17-p0-blocked-default"
    $script:test.Running = $true
    Set-TestTrayIcon
    $script:test.HookCount = 0
    $script:testHooks = @{ AfterPreflight = { $script:test.HookCount++ } }
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    $fake.CanChangeDefault = $false
    Install-FakeHotBridge $fake
    $beforeBlocked = Read-Text $script:cfg
    Set-Model "DeepSeek"
    Assert-True (Pump-SwitchJobForTest) "disabled-default Set-Model completes"
    Assert-True ($script:test.HookCount -eq 0) "disabled-default stops before execution recheck"
    Assert-True ($fake.Writes.Count -eq 0) "disabled-default sends no RPC write"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "disabled-default never stops or starts Codex"
    Assert-True ((Read-Text $script:cfg) -eq $beforeBlocked) "disabled-default leaves config unchanged"
    Assert-True (-not (Test-Path -LiteralPath $script:lastModelFile)) "disabled-default records no history"
    Assert-True ((Get-WorkspaceJunkCount $fx.Dir) -eq 0) "disabled-default creates no replacement files"

    $fx = Initialize-Case "T17-p0-blocked-auth"
    $script:test.Running = $true
    Set-TestTrayIcon
    $script:test.HookCount = 0
    $script:testHooks = @{ AfterPreflight = { $script:test.HookCount++ } }
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    $fake.EffectiveProviders = @{ deepseek = @{ requires_openai_auth = $true } }
    Install-FakeHotBridge $fake
    $beforeBlocked = Read-Text $script:cfg
    Set-Model "DeepSeek"
    Assert-True (Pump-SwitchJobForTest) "effective-auth Set-Model completes"
    Assert-True ($script:test.HookCount -eq 0) "effective-auth conflict stops before execution recheck"
    Assert-True ($fake.Writes.Count -eq 0) "effective-auth conflict sends no RPC write"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "effective-auth conflict never stops or starts Codex"
    Assert-True ((Read-Text $script:cfg) -eq $beforeBlocked) "effective-auth conflict leaves config unchanged"
    Assert-True (-not (Test-Path -LiteralPath $script:lastModelFile)) "effective-auth conflict records no history"
    Assert-True ((Get-WorkspaceJunkCount $fx.Dir) -eq 0) "effective-auth conflict creates no replacement files"

    # Positive capability-missing case restarts directly with no confirmation.
    $fx = Initialize-Case "T17-p0-capability-confirm"
    $script:test.Running = $true
    Set-TestTrayIcon
    $script:test.HookCount = 0
    $script:testHooks = @{ AfterPreflight = { $script:test.HookCount++ } }
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    $fake.OpenReturnsNull = $true
    Install-FakeHotBridge $fake
    Set-Model "DeepSeek"
    Assert-True (Pump-SwitchJobForTest) "capability-missing Set-Model completes"
    Assert-True ($script:test.HookCount -eq 1) ("capability missing passes preflight recheck once; balloons=" + (($script:testBalloons | ForEach-Object { $_.Text }) -join " | ") + "; logs=" + ($script:logLines -join " | "))
    Assert-True ($script:test.StopCalls -eq 1 -and $script:test.StartCalls -eq 1) ("capability-missing restart stops and starts once; stop=" + $script:test.StopCalls + " start=" + $script:test.StartCalls + "; balloons=" + (($script:testBalloons | ForEach-Object { $_.Text }) -join " | ") + "; logs=" + ($script:logLines -join " | "))
    Assert-True ($fake.Writes.Count -eq 0) "capability-missing restart uses local file path, not hot RPC write"
    Assert-True ((Test-TopLevelValue (Read-Text $script:cfg) "model_provider" "deepseek")) "capability-missing restart writes target"
    Assert-True ((Test-Path -LiteralPath $script:lastModelFile)) "capability-missing restart records history"
    Assert-True (@(Get-Command Ask-SwitchRestart -ErrorAction SilentlyContinue).Count -eq 0) "restart path has no confirmation prompt"

    # 019: config content/path changes after preflight abort before stop/write.
    $fx = Initialize-Case "T17-p0-bind"
    $script:test.Running = $true
    Set-TestTrayIcon
    $utf8NoBomBind = New-Object System.Text.UTF8Encoding($false)
    $script:testHooks = @{ AfterPreflight = {
        [IO.File]::AppendAllText($script:cfg, "`n# external-change", (New-Object System.Text.UTF8Encoding($false)))
    } }
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    Install-FakeHotBridge $fake
    Set-Model "DeepSeek"
    Assert-True (Pump-SwitchJobForTest 15000) "content-changed preflight job completes"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "config content change aborts stop and start"
    Assert-True ($fake.Writes.Count -eq 0) "config content change sends no RPC write"
    $afterBindContent = Read-Text $script:cfg
    Assert-True ($afterBindContent.Contains("# external-change") -and -not (Test-TopLevelValue $afterBindContent "model_provider" "deepseek")) "config content change preserves external edit"
    Assert-True (-not (Test-Path -LiteralPath $script:lastModelFile)) "config content change records no history"
    Assert-True (-not $script:busy) "config content change releases busy"

    $fx = Initialize-Case "T17-p0-bind-path"
    $script:test.Running = $true
    $script:testHooks = $null
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    Install-FakeHotBridge $fake
    $beforeBindPath = Read-Text $script:cfg
    $savedBindCfg = $script:cfg
    $script:testHooks = @{ AfterPreflight = { $script:cfg = $script:cfg + ".other" } }
    try { $resBindPath = Switch-Provider "DeepSeek" } finally {
        $script:cfg = $savedBindCfg
        $script:testHooks = $null
    }
    Assert-True ([string]$resBindPath.Outcome -eq "Blocked" -and [string]$resBindPath.Code -eq "ConfigChanged") "config path change aborts restart"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "config path change aborts stop and start"
    Assert-True ($fake.Writes.Count -eq 0) "config path change sends no RPC write"
    Assert-True ((Read-Text $script:cfg) -eq $beforeBindPath) "config path change writes nothing"
    Assert-True (-not (Test-Path -LiteralPath $script:lastModelFile)) "config path change records no history"

    # Different instance with same config directory/defaults: zero RPC calls
    # and zero writes.
    $fx = Initialize-Case "T17-p0-instance"
    $script:test.Running = $true
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    Install-FakeHotBridge $fake
    $fake.LoadedThreadIds = @("other-service-session")
    $beforeInst = Read-Text $script:cfg
    $resInst = Switch-Provider "DeepSeek"
    Assert-True ([string]$resInst.Outcome -eq "Blocked" -and [string]$resInst.Code -eq "InstanceMismatch") "instance mismatch is blocked"
    Assert-True ($fake.Writes.Count -eq 0) "instance mismatch never writes"
    $stateCalls = @($fake.Calls | Where-Object { [string]$_.Method -ne "thread/loaded/list" })
    Assert-True ($stateCalls.Count -eq 0) "wrong service stops after loaded-session ownership check"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "instance mismatch never stops Codex"
    Assert-True ((Read-Text $script:cfg) -eq $beforeInst) "instance mismatch leaves config unchanged"

    # Process identity change invalidates ownership; after re-confirming the new
    # desktop main process, the direct restart path becomes reachable again.
    $fx = Initialize-Case "T17-p0-restart-identity"
    $script:test.Running = $true
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    Install-FakeHotBridge $fake
    $script:hotTestData["DesktopPid"] = "other-pid"
    $script:hotTestData["DesktopStartTicks"] = "2"
    $beforeId = Read-Text $script:cfg
    $resId = Switch-Provider "DeepSeek"
    Assert-True ([string]$resId.Outcome -eq "Blocked" -and [string]$resId.Code -eq "InstanceMismatch") "desktop process change invalidates instance ownership"
    Assert-True ($fake.Writes.Count -eq 0) "invalid instance never writes"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "invalid instance never restarts Codex"
    Assert-True ((Read-Text $script:cfg) -eq $beforeId) "invalid instance leaves config unchanged"
    $script:fakeDesktopObservation.MainPid = "other-pid"
    $script:fakeDesktopObservation.MainStartTicks = "2"
    $resId2 = Switch-Provider "DeepSeek"
    Assert-True ([string]$resId2.Outcome -eq "Applied" -and [string]$resId2.Mode -eq "Restart") "re-confirmed desktop process can restart switch"
    Assert-True ($fake.Writes.Count -eq 0) "re-confirmed instance sends no hot RPC write"
    Assert-True ($script:test.StopCalls -eq 1 -and $script:test.StartCalls -eq 1) "re-confirmed instance restarts once"

    # Handshake timeout is Pending: abort without restart, and retry re-probes
    # without caching the transient failure.
    $fx = Initialize-Case "T17-p0-handshake-timeout"
    $script:test.Running = $true
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    $fake.OpenReturnsNull = $true
    $fake.OpenFailureKind = "Retryable"
    $fake.OpenFailureCode = "HandshakeTimeout"
    Install-FakeHotBridge $fake
    $beforeHs = Read-Text $script:cfg
    $resHs = Switch-Provider "DeepSeek"
    Assert-True ([string]$resHs.Outcome -eq "Pending" -and [string]$resHs.Code -eq "HandshakeTimeout") "handshake timeout aborts as Pending"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $fx.Dir ".tray-hot-pending.json"))) "handshake timeout creates no pending record"
    Assert-True ($fake.Writes.Count -eq 0 -and $script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "handshake timeout does not write or stop"
    Assert-True ((Read-Text $script:cfg) -eq $beforeHs) "handshake timeout leaves config unchanged"
    $fake.OpenReturnsNull = $false
    $resHs2 = Switch-Provider "DeepSeek"
    Assert-True ([string]$resHs2.Outcome -eq "Applied" -and [string]$resHs2.Mode -eq "Restart") "next attempt re-probes and directly restarts"
    Assert-True ($fake.Writes.Count -eq 0) "re-probe never sends a hot RPC write"
    Assert-True ($script:test.StopCalls -eq 1 -and $script:test.StartCalls -eq 1) "re-probe restarts once"

    # 016 P1 / 019: persistent pending record survives a simulated tray
    # restart and pending switches only verify read-only, never restart.
    $fx = Initialize-Case "T17-p0-pending-restart"
    $script:test.Running = $true
    Set-TestTrayIcon
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    $fake.ArmListFailuresAfterWrite = 2
    Install-FakeHotBridge $fake
    $planP0 = Get-SwitchPlan "DeepSeek"
    $createP0 = Invoke-HotSwitch $planP0
    Assert-True ([string]$createP0.Outcome -eq "Pending") "lower-level write leaves pending record"
    $fake.FailListRemaining = 2
    Set-Model "DeepSeek"
    Assert-True (Pump-SwitchJobForTest 12000) "pending job completes after read failure"
    $hotPendingPath = Join-Path $fx.Dir ".tray-hot-pending.json"
    Assert-True (Test-Path -LiteralPath $hotPendingPath) "pending record is persisted before read verification"
    $pendingJson = Read-Text $hotPendingPath
    Assert-True ($pendingJson -notmatch "sk-ds") "pending record contains no API key"
    Assert-True ($fake.Writes.Count -eq 1) "read failure after write does not resend batchWrite"
    Assert-True (-not (Test-Path -LiteralPath $script:lastModelFile)) "unconfirmed pending state records no history"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "pending switch never stops or starts Codex"
    Assert-True ($script:testBalloons.Count -ge 1) "pending warning balloon shown"
    Assert-True (-not ([string]$script:testBalloons[0].Text).StartsWith($successPrefix)) "unconfirmed pending state shows no success text"
    Assert-True (([string]$script:testBalloons[0].Text).Contains($pendingWord)) "pending warning mentions pending state"

    $snapPending = Get-MenuSnapshot
    $mmPending = @($snapPending.Items | Where-Object { [string]$_.Provider -eq "deepseek" })[0]
    Assert-True (-not [bool]$mmPending.Checked) "pending target is unchecked after write"
    Assert-True (([string]$mmPending.Reason).Contains($pendingWord)) "pending target reason mentions pending state"
    Assert-True ([string]$script:ni.Text -eq "SwopWay") "tray tooltip stays fixed app name during pending"
    $dispPending = Get-DisplayProviderState
    Assert-True ([string]$dispPending.CurrentProvider -eq "" -and [string]$dispPending.PendingProvider -eq "deepseek") "settings display state uses pending source"
    $settingsPending = New-NativeSettingsSession ([string]$dispPending.CurrentProvider) ([string]$dispPending.PendingProvider) ([string]$dispPending.PendingReason)
    Assert-True ([string]$settingsPending.Payload.pendingProvider -eq "deepseek") "settings payload carries pending provider"
    Assert-True ([string]$settingsPending.Payload.currentProvider -eq "") "settings payload clears in-use provider while pending"

    # Simulate tray restart: memory cache cleared, only the on-disk record remains.
    $script:hotPending = $null
    $fake.FailListRemaining = 0
    $beforeRetryWrites = $fake.Writes.Count
    Set-Model "DeepSeek"
    Assert-True (Pump-SwitchJobForTest 12000) "pending verify after simulated restart completes"
    Assert-True ($fake.Writes.Count -eq $beforeRetryWrites) "pending retry never sends another write"
    Assert-True (-not (Test-Path -LiteralPath $hotPendingPath)) "pending record cleared after confirmation"
    $histPending = Get-LastModelsFileObject
    Assert-True ([string]$histPending["openai"] -eq "gpt-6.3-astra" -and [string]$histPending["deepseek"] -eq "deepseek-flash") "confirmed pending retry records leaving and target models"
    $lastBalloon = [string]$script:testBalloons[$script:testBalloons.Count - 1].Text
    Assert-True ($lastBalloon.StartsWith($successPrefix)) "confirmed pending retry shows success text only after verification"
    $snapConfirmed = Get-MenuSnapshot
    $mmConfirmed = @($snapConfirmed.Items | Where-Object { [string]$_.Provider -eq "deepseek" })[0]
    Assert-True ([bool]$mmConfirmed.Checked) "confirmed pending retry restores menu check"
    Assert-True ($fake.Opens -eq $fake.Closes) "all bridge proxies closed after pending retry"

    # 016 P2: slow RPC runs in a separate runspace; Set-Model returns and the
    # tray thread remains usable while the worker waits.
    $fx = Initialize-Case "T17-p2-slow"
    $script:test.Running = $true
    Set-TestTrayIcon
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    $fake.SlowMs = 1000
    Install-FakeHotBridge $fake
    $swSlow = [Diagnostics.Stopwatch]::StartNew()
    Set-Model "DeepSeek"
    $elapsedStart = $swSlow.ElapsedMilliseconds
    Assert-True ($elapsedStart -lt 600) ("Set-Model returned before slow RPC: " + $elapsedStart + "ms")
    Assert-True ($script:busy) "busy stays set while worker runs"
    Assert-True ($null -ne $script:switchJob) "async switch job exists"
    Assert-True (-not $script:switchJob.Handle.IsCompleted) "slow worker still running when Set-Model returns"
    $uiTicks = 0
    for ($i = 0; $i -lt 5; $i++) { $uiTicks++; Start-Sleep -Milliseconds 20 }
    Assert-True ($uiTicks -eq 5) "tray thread performs work during slow worker"
    Assert-True (Pump-SwitchJobForTest 15000) "slow async worker completes"
    Assert-True (-not $script:busy) "busy released after async completion"
    Assert-True ($null -eq $script:switchJob) "async worker disposed after completion"
    Assert-True ($script:test.StopCalls -eq 1 -and $script:test.StartCalls -eq 1) "slow direct switch stops and starts once"
    Assert-True ($fake.Writes.Count -eq 0) "slow direct switch sends no hot RPC write"
    $histSlow = Get-LastModelsFileObject
    Assert-True ([string]$histSlow["deepseek"] -eq "deepseek-flash") "slow direct switch records history after completion"

    # 019 P1: empty route-verification list is a known capability-missing
    # condition, so a valid running switch skips hot write and restarts once.
    $fx = Initialize-Case "T17-p1-route-empty"
    $script:test.Running = $true
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    Install-FakeHotBridge $fake
    Clear-FakeRouteProfiles
    Assert-True (@($script:hotVerifiedProfiles).Count -eq 0) "route profile list starts empty"
    $routeFile = Join-Path $fx.Dir ".tray-hot-route-profiles.json"
    Assert-True (-not (Test-Path -LiteralPath $routeFile)) "no prefilled route profile file"
    $resEmpty = Switch-Provider "DeepSeek"
    Assert-True ([string]$resEmpty.Outcome -eq "Applied" -and [string]$resEmpty.Mode -eq "Restart") "empty route list falls back to direct restart"
    Assert-True ($fake.Writes.Count -eq 0) "empty route list never sends a hot write"
    Assert-True ($script:test.StopCalls -eq 1 -and $script:test.StartCalls -eq 1) "empty route list restarts once"
    Assert-True ((Test-TopLevelValue (Read-Text $script:cfg) "model_provider" "deepseek")) "empty route list writes target locally"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $fx.Dir ".tray-hot-pending.json"))) "empty route list creates no pending record"
    Assert-True (-not (Test-Path -LiteralPath $routeFile)) "direct restart does not fabricate a verified route profile"

    # 017 P1 / 019: route profile and ownership checks still block or permit
    # the read-only preflight before direct restart.
    $fx = Initialize-Case "T17-p1-route-profile"
    $script:test.Running = $true
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    Install-FakeHotBridge $fake
    Clear-FakeRouteProfiles
    $routeFile = Join-Path $fx.Dir ".tray-hot-route-profiles.json"
    Assert-True (-not (Test-Path -LiteralPath $routeFile)) "route file starts absent in new workspace"
    $routeBinding = Get-HotCapabilityBinding
    $null = Save-HotVerifiedRouteProfile @{
        PackageVersion = [string]$routeBinding.PackageVersion
        ConnectionMode = [string]$routeBinding.ConnectionMode
        RouteVerified = $true
        VerifiedMethod = "isolated-desktop-new-session"
        VerifiedAt = "2026-12-15T00:00:00Z"
    }
    Assert-True (Test-Path -LiteralPath $routeFile) "verified route profile is persisted"
    Assert-True (@($script:hotVerifiedProfiles).Count -eq 1) "saved route profile is loaded"

    # Same config directory and same profile, but a different service instance:
    # loaded-session ownership rejects it after a single read-only call.
    $fake.LoadedThreadIds = @("other-service-session")
    $callBeforeWrong = $fake.Calls.Count
    $beforeWrong = Read-Text $script:cfg
    $resWrong = Switch-Provider "DeepSeek"
    Assert-True ([string]$resWrong.Outcome -eq "Blocked" -and [string]$resWrong.Code -eq "InstanceMismatch") "wrong service with same config is blocked"
    Assert-True ($fake.Writes.Count -eq 0) "wrong service zero writes"
    $newCalls = @()
    for ($ci = $callBeforeWrong; $ci -lt $fake.Calls.Count; $ci++) { $newCalls += $fake.Calls[$ci] }
    Assert-True ($newCalls.Count -eq 1 -and [string]$newCalls[0].Method -eq "thread/loaded/list") "wrong service only performs ownership probe"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "wrong service never stops Codex"
    Assert-True ((Read-Text $script:cfg) -eq $beforeWrong) "wrong service leaves config unchanged"

    # Correct service with verified route and matching ownership reaches the
    # read-only preflight and then directly restarts.
    $fake.LoadedThreadIds = @("session-old", "session-known", "session-new")
    $resRight = Switch-Provider "DeepSeek"
    Assert-True ([string]$resRight.Outcome -eq "Applied" -and [string]$resRight.Mode -eq "Restart") ("correct service reaches direct restart: " + [string]$resRight.Outcome + "/" + [string]$resRight.Reason)
    Assert-True ($fake.Writes.Count -eq 0) "correct service sends no hot write"
    Assert-True ($script:test.StopCalls -eq 1 -and $script:test.StartCalls -eq 1) "correct service restarts once"
    Assert-True ((Test-TopLevelValue (Read-Text $script:cfg) "model_provider" "deepseek")) "correct service writes disk target"

    # 017 P1: desktop observation must be proven. Missing proof, empty known
    # session, no loaded-set change, and empty loaded list all block with zero
    # writes and zero configuration reads.
    $fx = Initialize-Case "T17-p1-proof-inputs"
    $script:test.Running = $true
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    Install-FakeHotBridge $fake
    $beforeProof = Read-Text $script:cfg
    $script:fakeDesktopObservation = $null
    $callBeforeObs = $fake.Calls.Count
    $resObs = Switch-Provider "DeepSeek"
    Assert-True ([string]$resObs.Outcome -eq "Blocked" -and [string]$resObs.Code -eq "InstanceMismatch") "missing desktop proof blocks hot path"
    Assert-True ($fake.Writes.Count -eq 0 -and $fake.Calls.Count -eq $callBeforeObs) "missing desktop proof reads no service config"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "missing desktop proof never stops Codex"
    Assert-True ((Read-Text $script:cfg) -eq $beforeProof) "missing desktop proof leaves config unchanged"

    $script:fakeDesktopObservation = @{
        Ok = $true; MainPid = "test-pid"; MainStartTicks = "1"
        KnownSessionId = ""; ChangedFrom = @("session-old")
        ExpectedLoaded = @("session-old", "session-known", "session-new"); Code = ""; Reason = ""
    }
    $resNoKnown = Switch-Provider "DeepSeek"
    Assert-True ([string]$resNoKnown.Outcome -eq "Blocked" -and [string]$resNoKnown.Code -eq "InstanceMismatch") "observation without known session is rejected"
    Assert-True ($fake.Writes.Count -eq 0 -and $fake.Calls.Count -eq $callBeforeObs) "rejected observation reads no service config"

    $script:fakeDesktopObservation = @{
        Ok = $true; MainPid = "test-pid"; MainStartTicks = "1"
        KnownSessionId = "session-known"; ChangedFrom = @("session-old", "session-known", "session-new")
        ExpectedLoaded = @("session-old", "session-known", "session-new"); Code = ""; Reason = ""
    }
    $resNoChange = Switch-Provider "DeepSeek"
    Assert-True ([string]$resNoChange.Outcome -eq "Blocked" -and [string]$resNoChange.Code -eq "InstanceMismatch") "observation without loaded-set change is rejected"
    Assert-True ($fake.Writes.Count -eq 0 -and $fake.Calls.Count -eq $callBeforeObs) "unchanged loaded set reads no service config"

    $script:fakeDesktopObservation = @{
        Ok = $true; MainPid = "test-pid"; MainStartTicks = "1"
        KnownSessionId = "session-known"; ChangedFrom = @("session-old")
        ExpectedLoaded = @("session-old", "session-known", "session-new"); Code = ""; Reason = ""
    }
    $fake.LoadedThreadIds = @()
    $resEmptyLoaded = Switch-Provider "DeepSeek"
    Assert-True ([string]$resEmptyLoaded.Outcome -eq "Blocked" -and [string]$resEmptyLoaded.Code -eq "InstanceMismatch") "empty loaded list is rejected"
    Assert-True ($fake.Writes.Count -eq 0) "empty loaded list zero writes"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "empty loaded list never stops Codex"
    Assert-True ((Read-Text $script:cfg) -eq $beforeProof) "proof rejections leave config unchanged"

    # 017 P1 / 019: mutations after the first preflight must abort at the
    # pre-execution recheck before stop/start/file replace/RPC write.
    $fx = Initialize-Case "T17-p1-confirm-client"
    $script:test.Running = $true
    Set-TestTrayIcon
    $script:test.HookCount = 0
    $script:testHooks = @{ AfterPreflight = { $script:test.HookCount++; $script:test.Running = $false } }
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    $fake.OpenReturnsNull = $true
    Install-FakeHotBridge $fake
    $beforeClient = Read-Text $script:cfg
    $beforeClientProv = Read-Text $script:providersFile
    $beforeClientCat = Read-Text $script:catalog
    Set-Model "DeepSeek"
    Assert-True (Pump-SwitchJobForTest 15000) "client-changed restart job finishes"
    Assert-True ($script:test.HookCount -eq 1) "client mutation happened at execution recheck"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "client change aborts stop and start"
    Assert-True ($fake.Writes.Count -eq 0) "client change zero RPC writes"
    Assert-True ((Read-Text $script:cfg) -eq $beforeClient) "client change leaves config unchanged"
    Assert-True ((Read-Text $script:providersFile) -eq $beforeClientProv) "client change leaves providers unchanged"
    Assert-True ((Read-Text $script:catalog) -eq $beforeClientCat) "client change leaves catalog unchanged"
    Assert-True (-not (Test-Path -LiteralPath $script:lastModelFile)) "client change records no history"
    Assert-True ((Get-WorkspaceJunkCount $fx.Dir) -eq 0) "client change creates no pending or replacement file"
    Assert-True (-not $script:busy) "client change releases busy"
    $clientWord = Chars @(0x5BA2, 0x6237, 0x7AEF, 0x72B6, 0x6001, 0x5DF2, 0x53D8, 0x5316)
    Assert-True (((@($script:logLines) -join "`n")).Contains($clientWord)) ("client change logs a specific reason: " + (@($script:logLines) -join " | "))

    $fx = Initialize-Case "T17-p1-confirm-target"
    $script:test.Running = $true
    Set-TestTrayIcon
    $script:test.HookCount = 0
    $script:testHooks = @{ AfterPreflight = {
        $script:test.HookCount++
        $doc = [IO.File]::ReadAllText($script:providersFile) | ConvertFrom-Json
        foreach ($p in @($doc.providers)) {
            if ([string]$p.label -eq "DeepSeek") { $p.provider = "deepseek-x" }
        }
        [IO.File]::WriteAllText($script:providersFile, ($doc | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))
    } }
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    $fake.OpenReturnsNull = $true
    Install-FakeHotBridge $fake
    $beforeTarget = Read-Text $script:cfg
    $beforeTargetCat = Read-Text $script:catalog
    Set-Model "DeepSeek"
    Assert-True (Pump-SwitchJobForTest 15000) "target-changed restart job finishes"
    Assert-True ($script:test.HookCount -eq 1) "target mutation happened at execution recheck"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "target change aborts stop and start"
    Assert-True ($fake.Writes.Count -eq 0) "target change zero RPC writes"
    Assert-True ((Read-Text $script:cfg) -eq $beforeTarget) "target change leaves config unchanged"
    Assert-True ((Read-Text $script:catalog) -eq $beforeTargetCat) "target change leaves catalog unchanged"
    Assert-True (-not (Test-Path -LiteralPath $script:lastModelFile)) "target change records no history"
    Assert-True ((Get-WorkspaceJunkCount $fx.Dir) -eq 0) "target change creates no pending or replacement file"
    Assert-True (-not $script:busy) "target change releases busy"
    $targetWord = Chars @(0x76EE, 0x6807, 0x5DF2, 0x53D8, 0x5316)
    Assert-True (((@($script:logLines) -join "`n")).Contains($targetWord)) "target change logs a specific reason"

    $fx = Initialize-Case "T17-p1-confirm-policy"
    $script:test.Running = $true
    Set-TestTrayIcon
    $script:test.HookCount = 0
    $script:testHooks = @{ AfterPreflight = {
        $script:test.HookCount++
        $script:fakeHot.OpenReturnsNull = $false
        $script:fakeHot.CanChangeDefault = $false
    } }
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    $fake.OpenReturnsNull = $true
    Install-FakeHotBridge $fake
    $beforePolicy = Read-Text $script:cfg
    $beforePolicyProv = Read-Text $script:providersFile
    $beforePolicyCat = Read-Text $script:catalog
    Set-Model "DeepSeek"
    Assert-True (Pump-SwitchJobForTest 15000) "policy-changed restart job finishes"
    Assert-True ($script:test.HookCount -eq 1) "policy mutation happened at execution recheck"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "policy change aborts stop and start"
    Assert-True ($fake.Writes.Count -eq 0) "policy change zero RPC writes"
    Assert-True ((Read-Text $script:cfg) -eq $beforePolicy) "policy change leaves config unchanged"
    Assert-True ((Read-Text $script:providersFile) -eq $beforePolicyProv) "policy change leaves providers unchanged"
    Assert-True ((Read-Text $script:catalog) -eq $beforePolicyCat) "policy change leaves catalog unchanged"
    Assert-True (-not (Test-Path -LiteralPath $script:lastModelFile)) "policy change records no history"
    Assert-True ((Get-WorkspaceJunkCount $fx.Dir) -eq 0) "policy change creates no pending or replacement file"
    Assert-True (-not $script:busy) "policy change releases busy"
    $policyWord = Chars @(0x7981, 0x6B62, 0x66F4, 0x6539)
    Assert-True (((@($script:logLines) -join "`n")).Contains($policyWord)) "policy change logs the policy block"

    # 017 P1: worker transaction pause state propagates to the main thread,
    # settings payload, and the next switch. Verified recovery clears it and
    # preserves the committed config version.
    $fx = Initialize-Case "T17-p1-worker-pause"
    $script:test.Running = $false
    Set-TestTrayIcon
    $script:testHooks = @{ FailJournalDeletePhase = "commit" }
    Set-Model "DeepSeek"
    Assert-True (Pump-SwitchJobForTest 15000) "commit cleanup failure job completes"
    Assert-True ($script:writeBlocked) "worker writeBlocked reaches main thread"
    $pauseReason = [string]$script:writeBlockedReason
    Assert-True ($pauseReason.Length -gt 0) "worker pause reason reaches main thread"
    $cleanupWord = Chars @(0x6062, 0x590D, 0x6E05, 0x5355)
    Assert-True ($pauseReason.Contains($cleanupWord)) "pause reason names journal cleanup"
    Assert-True ((Test-TopLevelValue (Read-Text $script:cfg) "model_provider" "deepseek")) "committed target is preserved after cleanup failure"
    Assert-True (Test-Path -LiteralPath $script:pendingFile) "journal remains after cleanup failure"
    $dispPaused = Get-DisplayProviderState
    $setPaused = New-NativeSettingsSession ([string]$dispPaused.CurrentProvider) ([string]$dispPaused.PendingProvider) ([string]$dispPaused.PendingReason) ([string]$dispPaused.PendingStatus)
    Assert-True (([string]$setPaused.Payload.blockedReason).Contains($cleanupWord)) "settings payload reports write pause"

    $script:testHooks = $null
    $script:test.Running = $true
    $fake = New-FakeHotService $script:cfg "deepseek" "deepseek-flash" "v1"
    Install-FakeHotBridge $fake
    Set-Model "OpenAI"
    Assert-True (Pump-SwitchJobForTest 15000) "second click while paused completes"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "second click while paused never stops client"
    Assert-True ($fake.Writes.Count -eq 0) "second click while paused sends no RPC write"
    Assert-True ($script:writeBlocked) "second click remains paused"
    Assert-True ((Test-TopLevelValue (Read-Text $script:cfg) "model_provider" "deepseek")) "second click preserves committed config"

    $recPaused = Invoke-PendingRecovery $false
    Assert-True ([bool]$recPaused.Recovered) "verified recovery succeeds"
    Assert-True (-not $script:writeBlocked -and [string]$script:writeBlockedReason -eq "") "verified recovery clears write pause"
    Assert-True (-not (Test-Path -LiteralPath $script:pendingFile)) "verified recovery removes journal"
    Assert-True ((Test-TopLevelValue (Read-Text $script:cfg) "model_provider" "deepseek")) "verified recovery keeps committed version"
    $dispAfterRecovery = Get-DisplayProviderState
    $setAfterRecovery = New-NativeSettingsSession ([string]$dispAfterRecovery.CurrentProvider) ([string]$dispAfterRecovery.PendingProvider) ([string]$dispAfterRecovery.PendingReason) ([string]$dispAfterRecovery.PendingStatus)
    Assert-True ([string]$setAfterRecovery.Payload.blockedReason -eq "") "settings clears pause after verified recovery"

    # 018 follow-up: switching from a third-party provider back to builtin
    # OpenAI through the real worker/restart path must not require a
    # [model_providers.openai] section during the post-write verify closure.
    $fx = Initialize-Case "T17-p1-worker-builtin-openai"
    Write-Utf8 $script:cfg (New-ConfigText "deepseek" "deepseek-flash")
    $script:test.Running = $false
    Set-TestTrayIcon
    Set-Model "OpenAI"
    Assert-True (Pump-SwitchJobForTest 15000) "worker switch back to builtin openai completes"
    Assert-True ((Test-TopLevelValue (Read-Text $script:cfg) "model_provider" "openai")) "builtin openai provider is written"
    Assert-True ((Test-TopLevelValue (Read-Text $script:cfg) "model" "gpt-6.3-astra")) "builtin openai model is written"
    Assert-True (-not (($script:logLines -join "`n").Contains("[error] OpenAI"))) "builtin openai switch has no post-write section error"
    Assert-True ($script:test.StartCalls -eq 1) "builtin openai switch starts client once"
    Assert-True (-not $script:writeBlocked) "builtin openai switch leaves writes unblocked"

    # 017 P1: corrupt pending record is preserved, blocks writes, and shares
    # one visible state across menu, tooltip, and settings.
    $fx = Initialize-Case "T17-p1-pending-corrupt"
    $script:test.Running = $true
    Set-TestTrayIcon
    $corruptPath = Join-Path $fx.Dir ".tray-hot-pending.json"
    $corruptText = "{ not-json"
    Write-Utf8 $corruptPath $corruptText
    $corruptHash = Get-FileSha256 $corruptPath
    $script:hotPending = $null
    $script:hotPendingStatus = "missing"
    $script:hotPendingCorruptReason = ""
    $script:testHooks = $null
    $refreshedCorrupt = Refresh-HotPendingCache
    Assert-True ($null -eq $refreshedCorrupt) "corrupt pending yields no usable record"
    Assert-True ([string]$script:hotPendingStatus -eq "corrupt") "corrupt pending status is distinct"
    Assert-True ([string]$script:hotPendingCorruptReason -ne "") "corrupt pending reports a reason"
    Assert-True (Test-Path -LiteralPath $corruptPath) "corrupt pending file is preserved"
    Assert-True ((Get-FileSha256 $corruptPath) -eq $corruptHash) "corrupt pending file bytes unchanged"
    $snapCorrupt = Get-MenuSnapshot
    Assert-True ([string]$script:ni.Text -eq "SwopWay") "corrupt tooltip stays fixed app name"
    foreach ($entry in @($snapCorrupt.Items)) {
        Assert-True (-not [bool]$entry.Checked) "corrupt state unchecks every menu item"
        Assert-True (-not [bool]$entry.Enabled) "corrupt state disables every menu item"
        Assert-True (([string]$entry.Reason).Contains($script:hotPendingCorruptReason)) "corrupt menu item shares the reason"
    }
    $dispCorrupt = Get-DisplayProviderState
    Assert-True ([string]$dispCorrupt.CurrentProvider -eq "" -and [string]$dispCorrupt.PendingProvider -eq "") "corrupt display clears current and pending provider"
    Assert-True ([string]$dispCorrupt.PendingStatus -eq "corrupt") "corrupt display carries corrupt status"
    $setCorrupt = New-NativeSettingsSession ([string]$dispCorrupt.CurrentProvider) ([string]$dispCorrupt.PendingProvider) ([string]$dispCorrupt.PendingReason) ([string]$dispCorrupt.PendingStatus)
    Assert-True ([string]$setCorrupt.Payload.pendingStatus -eq "corrupt") "settings payload carries corrupt status"
    Assert-True (([string]$setCorrupt.Payload.blockedReason).Contains($script:hotPendingCorruptReason)) "settings payload shows corrupt reason"
    $saveCorruptMsg = Assert-Throws { Save-ProviderSetup @() @() $null } "settings save blocked by corrupt pending"
    Assert-True ($saveCorruptMsg.Contains($script:hotPendingCorruptReason)) "settings save error names corrupt reason"
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    Install-FakeHotBridge $fake
    $beforeCorruptCfg = Read-Text $script:cfg
    $resCorrupt = Switch-Provider "DeepSeek"
    Assert-True ([string]$resCorrupt.Outcome -eq "Blocked" -and [string]$resCorrupt.Code -eq "PendingCorrupt") "corrupt pending blocks switch"
    Assert-True ($fake.Writes.Count -eq 0 -and $fake.Calls.Count -eq 0) "corrupt pending starts no bridge or write"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "corrupt pending never stops Codex"
    Assert-True ((Read-Text $script:cfg) -eq $beforeCorruptCfg) "corrupt pending leaves config unchanged"
    Assert-True ((Test-Path -LiteralPath $corruptPath) -and (Get-FileSha256 $corruptPath) -eq $corruptHash) "corrupt pending file stays for investigation"
    Assert-True (-not (Test-Path -LiteralPath $script:lastModelFile)) "corrupt pending records no history"

    # 017 P1: valid pending record with changed layer version after simulated
    # tray restart stays pending; startup async verification is read-only.
    $fx = Initialize-Case "T17-p1-pending-restart-conflict"
    $script:test.Running = $true
    Set-TestTrayIcon
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    $fake.ServiceStaleAfterWrite = $true
    Install-FakeHotBridge $fake
    $planConflictPending = Get-SwitchPlan "DeepSeek"
    $createConflictPending = Invoke-HotSwitch $planConflictPending
    Assert-True ([string]$createConflictPending.Outcome -eq "Pending") "lower-level write leaves pending for conflict test"
    $conflictPendingPath = Join-Path $fx.Dir ".tray-hot-pending.json"
    Assert-True (Test-Path -LiteralPath $conflictPendingPath) "pending record created before verification"
    $pendingRecBefore = Read-HotPendingRecord
    Assert-True ($null -ne $pendingRecBefore -and [string]$pendingRecBefore.WriteVersion -eq "v2") "pending record stores write version"
    $pendingHashBefore = Get-FileSha256 $conflictPendingPath
    Assert-True ($fake.Writes.Count -eq 1) "pending creation writes once"
    Assert-True (-not (Test-Path -LiteralPath $script:lastModelFile)) "pending creation records no history"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "pending creation never stops or starts Codex"

    # Simulate tray restart: memory state is empty, only disk record remains.
    $script:hotPending = $null
    $script:hotPendingStatus = "missing"
    $script:hotPendingCorruptReason = ""
    Set-TestTrayIcon
    # Service now reports the target effective but the user-layer version changed.
    $fake.Provider = "deepseek"
    $fake.Model = "deepseek-flash"
    $fake.Version = "v9"
    Assert-True (Start-StartupPendingVerify) "startup schedules async pending verification"
    Assert-True (Pump-StartupVerifyForTest 15000) "startup async verification completes"
    Assert-True (Test-Path -LiteralPath $conflictPendingPath) "version conflict keeps pending record"
    Assert-True ((Get-FileSha256 $conflictPendingPath) -eq $pendingHashBefore) "version conflict leaves record bytes untouched"
    Assert-True (-not (Test-Path -LiteralPath $script:lastModelFile)) "version conflict records no history"
    Assert-True ($fake.Writes.Count -eq 1) "version conflict sends no new write"
    Assert-True ($script:testBalloons.Count -eq 0) "version conflict shows no success notification"
    Assert-True ([string]$script:hotPendingStatus -eq "valid" -and $null -ne $script:hotPending) "version conflict keeps in-memory pending state"
    Assert-True (([string]$script:hotPending.Reason).Contains($pendingWord)) "version conflict pending reason is visible"
    $snapConflictPending = Get-MenuSnapshot
    $mmConflictPending = @($snapConflictPending.Items | Where-Object { [string]$_.Provider -eq "deepseek" })[0]
    Assert-True (-not [bool]$mmConflictPending.Checked) "version conflict leaves target unchecked"
    Assert-True (([string]$mmConflictPending.Reason).Contains($pendingWord)) "version conflict menu item shared state"
    Assert-True ([string]$script:ni.Text -eq "SwopWay") "version conflict tooltip stays fixed app name"
    $dispConflictPending = Get-DisplayProviderState
    Assert-True ([string]$dispConflictPending.PendingStatus -eq "valid" -and [string]$dispConflictPending.PendingProvider -eq "deepseek") "version conflict display state stays pending"
    $setConflictPending = New-NativeSettingsSession ([string]$dispConflictPending.CurrentProvider) ([string]$dispConflictPending.PendingProvider) ([string]$dispConflictPending.PendingReason) ([string]$dispConflictPending.PendingStatus)
    Assert-True ([string]$setConflictPending.Payload.pendingProvider -eq "deepseek") "version conflict settings state stays pending"
    $wrongOpMsg = Assert-Throws { Clear-HotPendingRecord -ExpectedOpId "wrong-op" } "pending clear requires matching operation id"
    Assert-True ($wrongOpMsg.Contains($pendingWord) -or $wrongOpMsg.Length -gt 0) "wrong operation id reports an error"
    Assert-True ((Test-Path -LiteralPath $conflictPendingPath) -and (Get-FileSha256 $conflictPendingPath) -eq $pendingHashBefore) "wrong operation id preserves record"

    # Consistency restored: one read-only verification applies, clears the
    # record, and records history once.
    $fake.Version = "v2"
    $script:hotPending = $null
    $script:hotPendingStatus = "missing"
    $script:hotPendingCorruptReason = ""
    Set-TestTrayIcon
    Assert-True (Start-StartupPendingVerify) "startup schedules verification after consistency restored"
    Assert-True (Pump-StartupVerifyForTest 15000) "startup verification after restore completes"
    Assert-True (-not (Test-Path -LiteralPath $conflictPendingPath)) "confirmed pending record is cleared"
    Assert-True ($fake.Writes.Count -eq 1) "confirmed pending verification never writes again"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "confirmed pending verification never stops Codex"
    $histConflict = Get-LastModelsFileObject
    Assert-True ([string]$histConflict["openai"] -eq "gpt-6.3-astra" -and [string]$histConflict["deepseek"] -eq "deepseek-flash") "confirmed pending records leaving and target models"
    Assert-True (@($histConflict.Keys).Count -eq 2) "confirmed pending records expected history only"
    $snapConflictRecovered = Get-MenuSnapshot
    $mmConflictRecovered = @($snapConflictRecovered.Items | Where-Object { [string]$_.Provider -eq "deepseek" })[0]
    Assert-True ([bool]$mmConflictRecovered.Checked) "confirmed pending restores target check"
    Assert-True (-not (Start-StartupPendingVerify)) "no pending verification after record cleared"
    Assert-True ((Get-FileSha256 $script:lastModelFile) -ne $null) "history file remains after single recovery"

    # 017 P1: pending cleanup failure keeps the pending record and does not
    # write history until cleanup succeeds.
    $fx = Initialize-Case "T17-p1-pending-cleanup"
    $script:test.Running = $true
    Set-TestTrayIcon
    $fake = New-FakeHotService $script:cfg "deepseek" "deepseek-flash" "v2"
    Install-FakeHotBridge $fake
    Write-Utf8 $script:cfg (New-ConfigText "deepseek" "deepseek-flash")
    $cleanupRec = @{
        OpId = "op-clean-1"; Provider = "deepseek"; Model = "deepseek-flash"
        LeaveProvider = "openai"; LeaveModel = "gpt-6.3-astra"
        ExpectedVersion = "v1"; WriteVersion = "v2"; Reason = "pending cleanup test"
    }
    Save-HotPendingRecord $cleanupRec
    $cleanupPendingPath = Join-Path $fx.Dir ".tray-hot-pending.json"
    $script:testHooks = @{ FailHotPendingDelete = $true }
    $resCleanupFail = Invoke-HotPendingVerify $cleanupRec
    Assert-True ([string]$resCleanupFail.Outcome -eq "Pending" -and [string]$resCleanupFail.Code -eq "PendingCleanupFailed") "cleanup failure keeps pending outcome"
    Assert-True (Test-Path -LiteralPath $cleanupPendingPath) "cleanup failure keeps pending file"
    Assert-True (-not (Test-Path -LiteralPath $script:lastModelFile)) "cleanup failure records no history before confirmation"
    $script:testHooks = $null
    $resCleanupOk = Invoke-HotPendingVerify $cleanupRec
    Assert-True ([string]$resCleanupOk.Outcome -eq "Applied") "cleanup retry confirms applied"
    Assert-True (-not (Test-Path -LiteralPath $cleanupPendingPath)) "cleanup retry removes pending file"
    $histCleanup = Get-LastModelsFileObject
    Assert-True ([string]$histCleanup["openai"] -eq "gpt-6.3-astra" -and [string]$histCleanup["deepseek"] -eq "deepseek-flash") "cleanup retry records history once after clear"

    # 019: two valid worker switches OpenAI -> DeepSeek -> OpenAI each restart
    # once with no confirmation popup and no hot RPC write.
    $fx = Initialize-Case "T17-019-direct-two-switches"
    $script:test.Running = $true
    Set-TestTrayIcon
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    Install-FakeHotBridge $fake
    Set-Model "DeepSeek"
    Assert-True (Pump-SwitchJobForTest 15000) "first direct worker switch completes"
    Assert-True ($script:test.StopCalls -eq 1 -and $script:test.StartCalls -eq 1) "first direct switch stops and starts once"
    Assert-True ($fake.Writes.Count -eq 0) "first direct switch sends no hot RPC write"
    Assert-True ((Test-TopLevelValue (Read-Text $script:cfg) "model_provider" "deepseek")) "first direct switch writes deepseek"
    Assert-True ((Test-TopLevelValue (Read-Text $script:cfg) "model" "deepseek-flash")) "first direct switch writes deepseek model"
    Assert-True ($script:testBalloons.Count -eq 1 -and ([string]$script:testBalloons[0].Text).StartsWith($successPrefix)) "first direct switch shows one success balloon"
    $fake.Provider = "deepseek"
    $fake.Model = "deepseek-flash"
    $fake.Version = "v2"
    Set-Model "OpenAI"
    Assert-True (Pump-SwitchJobForTest 15000) "second direct worker switch completes"
    Assert-True ($script:test.StopCalls -eq 2 -and $script:test.StartCalls -eq 2) "second direct switch stops and starts once more"
    Assert-True ($fake.Writes.Count -eq 0) "second direct switch sends no hot RPC write"
    Assert-True ((Test-TopLevelValue (Read-Text $script:cfg) "model_provider" "openai")) "second direct switch writes builtin openai"
    Assert-True ((Test-TopLevelValue (Read-Text $script:cfg) "model" "gpt-6.3-astra")) "second direct switch writes openai model"
    Assert-True ($script:testBalloons.Count -eq 2 -and ([string]$script:testBalloons[1].Text).StartsWith($successPrefix)) "second direct switch shows one success balloon"
    Assert-True (@(Get-Command Ask-SwitchRestart -ErrorAction SilentlyContinue).Count -eq 0) "worker direct switch has no confirmation popup helper"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $fx.Dir ".tray-hot-pending.json"))) "direct switches create no pending record"
    Assert-True (-not $script:busy) "direct worker switches release busy"
    $swParams = (Get-Command Switch-Provider).Parameters.Keys
    Assert-True (-not ($swParams -contains "ForceRestart") -and -not ($swParams -contains "ExpectedProvider")) "Switch-Provider has no legacy confirmation parameters"

    # 019: repeating the current selection never starts/stops or probes RPC.
    $fx = Initialize-Case "T17-019-repeat-selection"
    $script:test.Running = $true
    Set-TestTrayIcon
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    Install-FakeHotBridge $fake
    Set-Model "OpenAI"
    Assert-True (Pump-SwitchJobForTest 15000) "repeat-selection worker completes"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "repeat selection never stops or starts Codex"
    Assert-True ($fake.Writes.Count -eq 0 -and $fake.Opens -eq 0) "repeat selection never probes or writes RPC"
    Assert-True ((Test-TopLevelValue (Read-Text $script:cfg) "model_provider" "openai")) "repeat selection keeps config"
    Assert-True (-not $script:busy) "repeat selection releases busy"

    # 020: process snapshot matching requires the approved PID and start time.
    $approvalSnap = @{ Processes = @(@{ Id = 123; StartTicks = "456" }) }
    Assert-True (Test-ClientProcessInSnapshot $approvalSnap 123 "456") "approved PID and start time match snapshot"
    Assert-True (-not (Test-ClientProcessInSnapshot $approvalSnap 123 "457")) "different start time is not approved"
    Assert-True (-not (Test-ClientProcessInSnapshot $approvalSnap 124 "456")) "different PID is not approved"
    Assert-True (-not (Test-ClientProcessInSnapshot $approvalSnap 123 "")) "missing start time is not approved"

    # 020: identity change at the second preflight return aborts before stop/write.
    $fx = Initialize-Case "T17-020-preflight2-client"
    $script:test.Running = $true
    $script:test.HookCount = 0
    $script:testHooks = @{ AfterSecondPreflight = {
        $script:test.HookCount++
        $script:test.ClientKey = "new-client"
    } }
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    Install-FakeHotBridge $fake
    $beforeP2Client = Read-Text $script:cfg
    $resP2Client = Switch-Provider "DeepSeek"
    Assert-True ($script:test.HookCount -eq 1) "second preflight hook ran once"
    Assert-True ([string]$resP2Client.Outcome -eq "Blocked" -and [string]$resP2Client.Code -eq "ClientChanged") "client identity change after second preflight is blocked"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "client identity change after second preflight never stops or starts"
    Assert-True ($fake.Writes.Count -eq 0) "client identity change after second preflight sends no RPC write"
    Assert-True ((Read-Text $script:cfg) -eq $beforeP2Client) "client identity change after second preflight leaves config unchanged"
    Assert-True (-not (Test-Path -LiteralPath $script:lastModelFile)) "client identity change after second preflight records no history"

    # 020: external config edit at the second preflight return aborts before stop/write.
    $fx = Initialize-Case "T17-020-preflight2-config"
    $script:test.Running = $true
    $script:test.HookCount = 0
    $script:testHooks = @{ AfterSecondPreflight = {
        $script:test.HookCount++
        [IO.File]::AppendAllText($script:cfg, "`n# external-after-second-preflight", (New-Object System.Text.UTF8Encoding($false)))
    } }
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    Install-FakeHotBridge $fake
    $resP2Cfg = Switch-Provider "DeepSeek"
    Assert-True ($script:test.HookCount -eq 1) "second preflight config hook ran once"
    Assert-True ([string]$resP2Cfg.Outcome -eq "Blocked" -and [string]$resP2Cfg.Code -eq "ConfigChanged") "config edit after second preflight is blocked"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "config edit after second preflight never stops or starts"
    Assert-True ($fake.Writes.Count -eq 0) "config edit after second preflight sends no RPC write"
    $afterP2Cfg = Read-Text $script:cfg
    Assert-True ($afterP2Cfg.Contains("# external-after-second-preflight") -and -not (Test-TopLevelValue $afterP2Cfg "model_provider" "deepseek")) "config edit after second preflight preserves external content"
    Assert-True (-not (Test-Path -LiteralPath $script:lastModelFile)) "config edit after second preflight records no history"

    # 020: unreadable config digest aborts before stop/write.
    $fx = Initialize-Case "T17-020-preflight2-digest"
    $script:test.Running = $true
    $script:test.HookCount = 0
    $script:test.LockStream = $null
    $script:testHooks = @{ AfterSecondPreflight = {
        $script:test.HookCount++
        $script:test.LockStream = [IO.File]::Open($script:cfg, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    } }
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    Install-FakeHotBridge $fake
    $beforeP2Digest = Read-Text $script:cfg
    try {
        $resP2Digest = Switch-Provider "DeepSeek"
    } finally {
        if ($script:test.LockStream) { try { $script:test.LockStream.Dispose() } catch { }; $script:test.LockStream = $null }
    }
    Assert-True ($script:test.HookCount -eq 1) "second preflight digest hook ran once"
    Assert-True ([string]$resP2Digest.Outcome -eq "Blocked" -and [string]$resP2Digest.Code -eq "ConfigChanged") "unreadable config digest is blocked"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "unreadable config digest never stops or starts"
    Assert-True ($fake.Writes.Count -eq 0) "unreadable config digest sends no RPC write"
    Assert-True ((Read-Text $script:cfg) -eq $beforeP2Digest) "unreadable config digest leaves config unchanged"
    Assert-True (-not (Test-Path -LiteralPath $script:lastModelFile)) "unreadable config digest records no history"

    # 020: old process exits during close wait and a new instance appears; the
    # new instance is preserved and the switch stops before write/relaunch.
    $fx = Initialize-Case "T17-020-stop-replaced"
    $script:test.Running = $true
    $script:test.OnStop = {
        $script:test.Running = $true
        $script:test.ClientKey = "new-client"
    }
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    Install-FakeHotBridge $fake
    $beforeReplaced = Read-Text $script:cfg
    $resReplaced = Switch-Provider "DeepSeek"
    Assert-True ([string]$resReplaced.Outcome -eq "Blocked" -and [string]$resReplaced.Code -eq "ClientChanged") "new client during close wait aborts switch"
    Assert-True ($script:test.StopCalls -eq 1 -and $script:test.StartCalls -eq 0) "new client during close wait is not stopped again or relaunched"
    Assert-True ([bool]$script:test.NewInstancePreserved -and [bool]$script:test.Running -and [string]$script:test.ClientKey -eq "new-client") "new client instance remains running"
    Assert-True ($null -ne $script:test.LastStopSnapshot -and [string]$script:test.LastStopSnapshot.Key -eq "test-client") "stop received the approved client snapshot"
    Assert-True (@($script:test.LastStopSnapshot.Processes).Count -ge 1) "approved snapshot carries PID and start time records"
    Assert-True ($fake.Writes.Count -eq 0) "new client during close wait sends no RPC write"
    Assert-True ((Read-Text $script:cfg) -eq $beforeReplaced) "new client during close wait leaves config unchanged"
    Assert-True (-not (Test-Path -LiteralPath $script:lastModelFile)) "new client during close wait records no history"
    Assert-True ((Get-WorkspaceJunkCount $fx.Dir) -eq 0) "new client during close wait creates no replacement or pending files"

    # 021: new client appears at the switch snapshot point (after the original
    # client exited). Pre-commit recheck aborts, rolls back the prepared
    # transaction, keeps the new instance running and skips history/start.
    $fx = Initialize-Case "T17-021-snapshot-new-after-close"
    $script:test.Running = $true
    $script:test.HookCount = 0
    $script:testHooks = @{ AfterSnapshot = {
        param($stage)
        if ($stage -eq "switch") {
            $script:test.HookCount++
            $script:test.Running = $true
            $script:test.ClientKey = "new-client"
        }
    } }
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    Install-FakeHotBridge $fake
    $beforeSnapNew = Read-Text $script:cfg
    $resSnapNew = Switch-Provider "DeepSeek"
    Assert-True ($script:test.HookCount -eq 1) "snapshot new-client hook ran once after close"
    Assert-True ([string]$resSnapNew.Outcome -eq "Blocked" -and [string]$resSnapNew.Code -eq "ClientChanged") "new client after close aborts before commit"
    Assert-True ($script:test.StopCalls -eq 1 -and $script:test.StartCalls -eq 0) "new client after close is not stopped or started again"
    Assert-True ([bool]$script:test.Running -and [string]$script:test.ClientKey -eq "new-client") "new client after close remains running"
    Assert-True ($fake.Writes.Count -eq 0) "new client after close sends no RPC write"
    Assert-True ((Read-Text $script:cfg) -eq $beforeSnapNew) "new client after close leaves config unchanged"
    Assert-True (-not (Test-Path -LiteralPath $script:lastModelFile)) "new client after close records no history"
    Assert-True ((Get-WorkspaceJunkCount $fx.Dir) -eq 0) "new client after close cleans prepared transaction files"
    Assert-True (-not $script:writeBlocked) "new client after close does not pause writes"

    # 021: initially not running, new client appears before commit.
    $fx = Initialize-Case "T17-021-snapshot-new-initially-closed"
    $script:test.Running = $false
    $script:test.HookCount = 0
    $script:testHooks = @{ AfterSnapshot = {
        param($stage)
        if ($stage -eq "switch") {
            $script:test.HookCount++
            $script:test.Running = $true
            $script:test.ClientKey = "new-client"
        }
    } }
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    Install-FakeHotBridge $fake
    $beforeSnapClosed = Read-Text $script:cfg
    $resSnapClosed = Switch-Provider "DeepSeek"
    Assert-True ($script:test.HookCount -eq 1) "initially-closed snapshot hook ran once"
    Assert-True ([string]$resSnapClosed.Outcome -eq "Blocked" -and [string]$resSnapClosed.Code -eq "ClientChanged") "initially-closed new client aborts before commit"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "initially-closed new client is not stopped or started"
    Assert-True ([bool]$script:test.Running -and [string]$script:test.ClientKey -eq "new-client") "initially-closed new client remains running"
    Assert-True ($fake.Writes.Count -eq 0) "initially-closed new client sends no RPC write"
    Assert-True ((Read-Text $script:cfg) -eq $beforeSnapClosed) "initially-closed new client leaves config unchanged"
    Assert-True (-not (Test-Path -LiteralPath $script:lastModelFile)) "initially-closed new client records no history"
    Assert-True ((Get-WorkspaceJunkCount $fx.Dir) -eq 0) "initially-closed new client cleans prepared transaction files"
    Assert-True (-not $script:writeBlocked) "initially-closed new client does not pause writes"

    # 021: after commit, before Start-Codex, a new client appears. Keep the
    # committed config and new instance, skip Start-Codex, show the exact
    # pending prompt, and never report a switch success or roll back.
    $fx = Initialize-Case "T17-021-postcommit-new-client"
    $script:test.Running = $true
    Set-TestTrayIcon
    $script:test.HookCount = 0
    $script:testHooks = @{ AfterCommit = {
        param($stage)
        if ($stage -eq "switch") {
            $script:test.HookCount++
            $script:test.Running = $true
            $script:test.ClientKey = "new-client"
        }
    } }
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    Install-FakeHotBridge $fake
    $expectedPostCommitPrompt = Chars @(
        0x914D, 0x7F6E, 0x5DF2, 0x4FDD, 0x5B58, 0xFF0C, 0x68C0, 0x6D4B, 0x5230,
        0x65B0, 0x542F, 0x52A8, 0x7684, 0x0020, 0x0043, 0x006F, 0x0064, 0x0065,
        0x0078, 0xFF0C, 0x5F53, 0x524D, 0x751F, 0x6548, 0x72B6, 0x6001, 0x5F85,
        0x786E, 0x8BA4
    )
    Set-Model "DeepSeek"
    Assert-True (Pump-SwitchJobForTest 15000) "post-commit new-client worker completes"
    Assert-True ($script:test.HookCount -eq 1) "post-commit hook ran once"
    Assert-True ($script:test.StopCalls -eq 1 -and $script:test.StartCalls -eq 0) "post-commit new client skips duplicate start"
    Assert-True ([bool]$script:test.Running -and [string]$script:test.ClientKey -eq "new-client") "post-commit new client remains running"
    Assert-True ($fake.Writes.Count -eq 0) "post-commit new client sends no RPC write"
    Assert-True ((Test-TopLevelValue (Read-Text $script:cfg) "model_provider" "deepseek") -and (Test-TopLevelValue (Read-Text $script:cfg) "model" "deepseek-flash")) "post-commit new client keeps committed config"
    $histPost = Get-LastModelsFileObject
    Assert-True ([string]$histPost["deepseek"] -eq "deepseek-flash") "post-commit new client records committed target history"
    Assert-True (-not (Test-Path -LiteralPath $script:pendingFile)) "post-commit new client leaves no pending journal"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $fx.Dir ".tray-hot-pending.json"))) "post-commit new client leaves no pending hot record"
    Assert-True (-not $script:writeBlocked) "post-commit new client does not roll back or block writes"
    Assert-True (-not $script:busy) "post-commit new client releases busy"
    Assert-True ($script:testBalloons.Count -eq 1) "post-commit new client shows one notification"
    $postBalloon = [string]$script:testBalloons[0].Text
    Assert-True ($postBalloon -eq $expectedPostCommitPrompt) ("post-commit notification uses exact pending prompt: " + $postBalloon)
    Assert-True (-not $postBalloon.StartsWith($successPrefix)) "post-commit new client shows no switch success balloon"

    # 022 P2: direct-restart pending state survives menu refresh, unchecks the
    # target, is shared by tooltip/settings, and a repeated click on the saved
    # target only shows the pending prompt without another stop/start/write.
    $restartPendingPath = Join-Path $fx.Dir ".tray-restart-pending.json"
    Assert-True (Test-Path -LiteralPath $restartPendingPath) "post-commit pending writes separate restart record"
    $pendingWord = Chars @(0x5F85, 0x786E, 0x8BA4)
    $expectedRepeatPrompt = Chars @(
        0x914D, 0x7F6E, 0x5DF2, 0x4FDD, 0x5B58, 0xFF0C, 0x5F53, 0x524D,
        0x751F, 0x6548, 0x72B6, 0x6001, 0x5F85, 0x786E, 0x8BA4
    )
    $snapDirect = Get-MenuSnapshot
    $directDeep = @($snapDirect.Items | Where-Object { [string]$_.Provider -eq "deepseek" })[0]
    $directOpen = @($snapDirect.Items | Where-Object { [string]$_.Provider -eq "openai" })[0]
    Assert-True (-not [bool]$directDeep.Checked) "direct pending target stays unchecked after refresh"
    Assert-True (-not [bool]$directOpen.Checked) "direct pending unchecks previous provider too"
    Assert-True (([string]$directDeep.Reason).Contains($pendingWord)) "direct pending target names pending state"
    $savedWord = Chars @(0x914D, 0x7F6E, 0x5DF2, 0x4FDD, 0x5B58)
    Assert-True (([string]$directDeep.Reason).Contains($savedWord)) "direct pending target shows saved-config reason"
    Assert-True ([string]$script:ni.Text -eq "SwopWay") "direct pending tooltip stays fixed app name"
    $dispDirect = Get-DisplayProviderState
    Assert-True ([string]$dispDirect.CurrentProvider -eq "" -and [string]$dispDirect.PendingProvider -eq "deepseek") "direct pending display state clears current and names target"
    $settingsDirect = New-NativeSettingsSession ([string]$dispDirect.CurrentProvider) ([string]$dispDirect.PendingProvider) ([string]$dispDirect.PendingReason) ([string]$dispDirect.PendingStatus)
    Assert-True ([string]$settingsDirect.Payload.pendingProvider -eq "deepseek") "direct pending settings payload names target"
    Assert-True ([string]$settingsDirect.Payload.currentProvider -eq "") "direct pending settings payload clears in-use"
    $directCfgBeforeRepeat = Read-Text $script:cfg
    $directHistBeforeRepeat = (Get-LastModelsFileObject)["deepseek"]
    $directStopBefore = $script:test.StopCalls
    $directStartBefore = $script:test.StartCalls
    $directBalloonsBefore = $script:testBalloons.Count
    Set-Model "DeepSeek"
    Assert-True (Pump-SwitchJobForTest 15000) "direct pending repeat click completes"
    Assert-True ($script:test.StopCalls -eq $directStopBefore -and $script:test.StartCalls -eq $directStartBefore) "direct pending repeat click skips stop and start"
    Assert-True ((Read-Text $script:cfg) -eq $directCfgBeforeRepeat) "direct pending repeat click leaves config unchanged"
    Assert-True ([string](Get-LastModelsFileObject)["deepseek"] -eq [string]$directHistBeforeRepeat) "direct pending repeat click leaves history unchanged"
    Assert-True ($script:testBalloons.Count -eq $directBalloonsBefore + 1) "direct pending repeat click shows one notification"
    $repeatBalloon = [string]$script:testBalloons[$script:testBalloons.Count - 1].Text
    Assert-True ($repeatBalloon -eq $expectedRepeatPrompt) ("direct pending repeat click uses exact prompt: " + $repeatBalloon)
    $snapDirectRepeat = Get-MenuSnapshot
    $directDeepRepeat = @($snapDirectRepeat.Items | Where-Object { [string]$_.Provider -eq "deepseek" })[0]
    Assert-True (-not [bool]$directDeepRepeat.Checked -and (([string]$directDeepRepeat.Reason).Contains($pendingWord))) "direct pending repeat click keeps pending menu state"

    # Selecting a different valid provider follows the normal 019 direct
    # restart and clears the direct pending state after confirmed start.
    $fake.Provider = "deepseek"
    $fake.Model = "deepseek-flash"
    $fake.Version = "v2"
    $script:testHooks = $null
    Set-Model "BigModel"
    Assert-True (Pump-SwitchJobForTest 15000) "switch to another provider after direct pending completes"
    Assert-True ($script:test.StopCalls -eq $directStopBefore + 1 -and $script:test.StartCalls -eq $directStartBefore + 1) "different provider after direct pending stops and starts once"
    Assert-True ((Test-TopLevelValue (Read-Text $script:cfg) "model_provider" "glm") -and (Test-TopLevelValue (Read-Text $script:cfg) "model" "glm-5.3-flash")) "different provider after direct pending writes new target"
    Assert-True (-not (Test-Path -LiteralPath $restartPendingPath)) "confirmed normal switch clears direct pending record"
    $snapAfterNext = Get-MenuSnapshot
    $glmAfterNext = @($snapAfterNext.Items | Where-Object { [string]$_.Provider -eq "glm" })[0]
    Assert-True ([bool]$glmAfterNext.Checked) "normal switch after direct pending restores check on new target"
    Assert-True ([string]$script:ni.Text -eq "SwopWay") "normal switch keeps fixed app tooltip"
    $dispAfterNext = Get-DisplayProviderState
    Assert-True ([string]$dispAfterNext.CurrentProvider -eq "glm" -and [string]$dispAfterNext.PendingProvider -eq "") "normal switch after direct pending clears display pending state"

    # 022 P2: unverified process status after commit also becomes pending and
    # keeps the same display/click behavior; later config change invalidates it.
    $fx = Initialize-Case "T17-022-direct-pending-unverified"
    $script:test.Running = $true
    Set-TestTrayIcon
    $script:test.HookCount = 0
    $script:testHooks = @{ AfterCommit = {
        param($stage)
        if ($stage -eq "switch") {
            $script:test.HookCount++
            $script:test.SnapshotInvalid = $true
        }
    } }
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    Install-FakeHotBridge $fake
    $expectedUnverifiedPrompt = Chars @(
        0x914D, 0x7F6E, 0x5DF2, 0x4FDD, 0x5B58, 0xFF0C, 0x65E0, 0x6CD5,
        0x786E, 0x8BA4, 0x5BA2, 0x6237, 0x7AEF, 0x8FDB, 0x7A0B, 0x72B6,
        0x6001, 0xFF0C, 0x5F53, 0x524D, 0x751F, 0x6548, 0x72B6, 0x6001,
        0x5F85, 0x786E, 0x8BA4
    )
    Set-Model "DeepSeek"
    Assert-True (Pump-SwitchJobForTest 15000) "direct pending unverified worker completes"
    Assert-True ($script:test.HookCount -eq 1) "direct pending unverified hook ran once"
    Assert-True ($script:test.StopCalls -eq 1 -and $script:test.StartCalls -eq 0) "direct pending unverified skips duplicate start"
    Assert-True ($script:testBalloons.Count -eq 1 -and [string]$script:testBalloons[0].Text -eq $expectedUnverifiedPrompt) "direct pending unverified shows exact prompt"
    $unverifiedPath = Join-Path $fx.Dir ".tray-restart-pending.json"
    Assert-True (Test-Path -LiteralPath $unverifiedPath) "direct pending unverified writes separate restart record"
    $snapUnverified = Get-MenuSnapshot
    $unvDeep = @($snapUnverified.Items | Where-Object { [string]$_.Provider -eq "deepseek" })[0]
    Assert-True (-not [bool]$unvDeep.Checked -and (([string]$unvDeep.Reason).Contains($pendingWord))) "direct pending unverified menu stays pending"
    $dispUnverified = Get-DisplayProviderState
    Assert-True ([string]$dispUnverified.CurrentProvider -eq "" -and [string]$dispUnverified.PendingProvider -eq "deepseek") "direct pending unverified display state names target"
    $cfgBeforeRepeat2 = Read-Text $script:cfg
    Set-Model "DeepSeek"
    Assert-True (Pump-SwitchJobForTest 15000) "direct pending unverified repeat click completes"
    Assert-True ($script:test.StopCalls -eq 1 -and $script:test.StartCalls -eq 0) "direct pending unverified repeat click skips stop and start"
    Assert-True ((Read-Text $script:cfg) -eq $cfgBeforeRepeat2) "direct pending unverified repeat click leaves config unchanged"
    Assert-True ([string]$script:testBalloons[$script:testBalloons.Count - 1].Text -eq $expectedRepeatPrompt) "direct pending unverified repeat click shows exact prompt"
    # Status readable again and still running: next different provider proceeds.
    $script:test.SnapshotInvalid = $false
    $script:test.Running = $true
    $script:test.ClientKey = "new-client"
    $fake.Provider = "deepseek"
    $fake.Model = "deepseek-flash"
    $fake.Version = "v2"
    $script:testHooks = $null
    Set-Model "BigModel"
    Assert-True (Pump-SwitchJobForTest 15000) "switch after unverified direct pending completes"
    Assert-True ($script:test.StopCalls -eq 2 -and $script:test.StartCalls -eq 1) "switch after unverified direct pending stops and starts once"
    Assert-True (-not (Test-Path -LiteralPath $unverifiedPath)) "unverified direct pending cleared after next confirmed switch"
    Assert-True ((Test-TopLevelValue (Read-Text $script:cfg) "model_provider" "glm")) "switch after unverified direct pending writes new target"

    # External config change invalidates stale direct pending markers.
    $fx = Initialize-Case "T17-022-direct-pending-stale-config"
    $script:test.Running = $true
    Set-TestTrayIcon
    $script:testHooks = @{ AfterCommit = {
        param($stage)
        if ($stage -eq "switch") {
            $script:test.Running = $true
            $script:test.ClientKey = "new-client"
        }
    } }
    $fake = New-FakeHotService $script:cfg "openai" "gpt-6.3-astra" "v1"
    Install-FakeHotBridge $fake
    Set-Model "DeepSeek"
    Assert-True (Pump-SwitchJobForTest 15000) "stale config pending setup completes"
    $stalePath = Join-Path $fx.Dir ".tray-restart-pending.json"
    Assert-True (Test-Path -LiteralPath $stalePath) "stale config setup writes pending record"
    Write-Utf8 $script:cfg (New-ConfigText "openai" "gpt-6.3-astra")
    $dispStale = Get-DisplayProviderState
    Assert-True ([string]$dispStale.CurrentProvider -eq "openai" -and [string]$dispStale.PendingProvider -eq "") "external config change clears stale direct pending state"
    Assert-True (-not (Test-Path -LiteralPath $stalePath)) "external config change removes stale direct pending record"

    # 021: production Stop-Codex classification with replaced low-level
    # enumeration/close/terminate actions. Same PID with a different start time
    # is a different instance and must never be closed or terminated.
    $oldTime = New-Object System.DateTime(2026, 1, 1, 0, 0, 0, [System.DateTimeKind]::Utc)
    $newTime = $oldTime.AddSeconds(1)
    $pOldWin = [pscustomobject]@{ Id = 4321; StartTime = $oldTime; MainWindowHandle = [IntPtr]1 }
    $pNewSamePidWin = [pscustomobject]@{ Id = 4321; StartTime = $newTime; MainWindowHandle = [IntPtr]1 }
    $pOldNoWin = [pscustomobject]@{ Id = 4321; StartTime = $oldTime; MainWindowHandle = [IntPtr]::Zero }
    $pNewSamePidNoWin = [pscustomobject]@{ Id = 4321; StartTime = $newTime; MainWindowHandle = [IntPtr]::Zero }
    $oldRealTicks = Get-ProcessStartTicksSafe $pOldWin
    $snapProduction = @{
        Key = ("ChatGPT|4321:" + $oldRealTicks)
        Processes = @(@{ Id = 4321; StartTicks = $oldRealTicks })
    }

    $script:procStub.Candidates = @($pNewSamePidWin)
    $prodErr1 = ""
    try { $null = & $script:productionStopCodex $snapProduction } catch { $prodErr1 = [string]$_.Exception.Message }
    Assert-True ($prodErr1 -eq "CLIENT_REPLACED") "production stop rejects same PID with different start time"
    Assert-True ($script:procStub.Closed.Count -eq 0 -and $script:procStub.Killed.Count -eq 0) "same PID different start time is never closed or killed"

    $script:procStub.Closed.Clear()
    $script:procStub.Killed.Clear()
    $script:procStub.Candidates = @($pOldWin)
    $script:procStub.OnClose = { param($p) $script:procStub.Candidates = @($pNewSamePidWin) }
    $prodErr2 = ""
    try { $null = & $script:productionStopCodex $snapProduction } catch { $prodErr2 = [string]$_.Exception.Message }
    Assert-True ($prodErr2 -eq "CLIENT_REPLACED") "new instance after close is detected before termination"
    Assert-True ($script:procStub.Closed.Count -eq 1 -and [object]::ReferenceEquals($script:procStub.Closed[0], $pOldWin)) "close action receives the approved bound process object"
    Assert-True ($script:procStub.Killed.Count -eq 0) "new same-PID instance after close is never killed"

    $script:procStub.Closed.Clear()
    $script:procStub.Killed.Clear()
    $script:procStub.OnClose = $null
    $script:procStub.Candidates = @($pOldWin)
    $script:procStub.OnClose = { param($p) $script:procStub.Candidates = @() }
    $prodSec3 = & $script:productionStopCodex $snapProduction
    Assert-True ([int]$prodSec3 -ge 0) "approved windowed process closes and exits normally"
    Assert-True ($script:procStub.Closed.Count -eq 1 -and [object]::ReferenceEquals($script:procStub.Closed[0], $pOldWin)) "normal close uses the approved bound process object"
    Assert-True ($script:procStub.Killed.Count -eq 0) "normal close does not force kill"

    $script:procStub.Closed.Clear()
    $script:procStub.Killed.Clear()
    $script:procStub.OnClose = $null
    $script:procStub.Candidates = @($pOldNoWin)
    $prodErr4 = ""
    try { $null = & $script:productionStopCodex $snapProduction } catch { $prodErr4 = [string]$_.Exception.Message }
    Assert-True ($prodErr4 -eq 'CLIENT_TIMEOUT') "approved windowless process cancels safely"
    Assert-True ($script:procStub.Closed.Count -eq 0) "windowless process has no window close call"
    Assert-True ($script:procStub.Killed.Count -eq 0) "windowless process is never force killed"

    $script:procStub.Candidates = @($pOldWin)
    $script:procStub.OnClose = $null
    $prodTimeout = ""
    try { $null = & $script:productionStopCodex $snapProduction } catch { $prodTimeout = [string]$_.Exception.Message }
    Assert-True ($prodTimeout -eq 'CLIENT_TIMEOUT' -and $script:procStub.Killed.Count -eq 0) "resistant window times out without force kill"
    $timeoutResult = $null
    try { throw 'CLIENT_TIMEOUT' } catch { $timeoutResult = Convert-RestartClientException $_ 'fixture' 'openai' 'fixture-model' }
    Assert-True ($timeoutResult.Outcome -eq 'Blocked' -and $timeoutResult.Code -eq 'ClientTimeout' -and -not $timeoutResult.ConfigWritten) 'timeout result blocks without writing config'

    $script:procStub.Closed.Clear()
    $script:procStub.Killed.Clear()
    $script:procStub.OnKill = $null
    $script:procStub.EnumerateCount = 0
    $script:procStub.Candidates = @()
    $script:procStub.OnCandidate = {
        $script:procStub.EnumerateCount++
        if ($script:procStub.EnumerateCount -eq 1) { return $pOldWin }
        return $pNewSamePidWin
    }
    $prodErr5 = ""
    try { $null = & $script:productionStopCodex $snapProduction } catch { $prodErr5 = [string]$_.Exception.Message }
    Assert-True ($prodErr5 -eq "CLIENT_REPLACED") "same PID different start time during graceful wait aborts"
    Assert-True ($script:procStub.Killed.Count -eq 0) "replaced same-PID process is not killed"

    $script:procStub.OnCandidate = $null
    $script:procStub.Closed.Clear()
    $script:procStub.Killed.Clear()
    $pNoStartTime = [pscustomobject]@{ Id = 4321; MainWindowHandle = [IntPtr]1 }
    $script:procStub.Candidates = @($pNoStartTime)
    $prodErr6 = ""
    try { $null = & $script:productionStopCodex $snapProduction } catch { $prodErr6 = [string]$_.Exception.Message }
    Assert-True ($prodErr6 -eq "CLIENT_UNVERIFIED") "unverifiable process identity aborts production stop"
    Assert-True ($script:procStub.Closed.Count -eq 0 -and $script:procStub.Killed.Count -eq 0) "unverifiable process is not closed or killed"

    # ---- 022 formal migration: URL, protected store, API/official switch, rollback ----
    $fx = Initialize-Case "T17-022-url"
    Assert-True ([bool](Test-GatewayBaseUrl "https://api.deepseek.com/").Ok) "https remote URL accepted"
    Assert-True ([bool](Test-GatewayBaseUrl "https://API.DeepSeek.com:443/v1/").Ok) "https default port and trailing slash normalized"
    foreach ($bad in @("http://api.deepseek.com/v1", "https://user:pw@api.deepseek.com/v1", "https://api.deepseek.com/v1?x=1",
                       "https://api.deepseek.com/v1#f", "https://api.deepseek.com/a/../v1", "http://127.0.0.1:4200/v1",
                       "http://192.168.1.2/v1", "ftp://api.deepseek.com/v1")) {
        Assert-True (-not [bool](Test-GatewayBaseUrl $bad).Ok) ("invalid gateway URL rejected: " + $bad)
    }
    Assert-True ([bool](Test-GatewayBaseUrl "http://127.0.0.1:4201/v1").Ok) "loopback HTTP non-gateway port accepted"

    $fx = Initialize-Case "T17-022-store"
    $store = New-LiteGatewaySecureStoreObject
    $store.LocalToken = New-LiteGatewaySecretToken
    $store.ControlToken = New-LiteGatewaySecretToken
    $store.Credentials["deepseek"] = @{ BaseUrl = "https://api.deepseek.com"; Token = "sk-ds" }
    $storeText = ConvertTo-LiteGatewaySecureStoreText $store
    Assert-True ($storeText -notmatch "sk-ds") "protected store text never contains plaintext token"
    Assert-True ($storeText -notmatch [regex]::Escape([string]$store.LocalToken)) "protected store text never contains local token"
    Assert-True ($storeText -notmatch [regex]::Escape([string]$store.ControlToken)) "protected store text never contains control token"
    New-Item -ItemType Directory -Path (Get-LiteGatewayDir) -Force | Out-Null
    Write-Utf8 (Get-LiteGatewaySecurePath) $storeText
    $read = Read-LiteGatewaySecureStore
    Assert-True ([bool]$read.Valid) "protected store reads back valid"
    Assert-True ([string]$read.LocalToken -eq [string]$store.LocalToken) "local token roundtrip"
    Assert-True ([string]$read.ControlToken -eq [string]$store.ControlToken) "control token roundtrip"
    Assert-True ([string]$read.Credentials["deepseek"].Token -eq "sk-ds") "credential token roundtrip"
    Assert-True ([string]$read.Credentials["deepseek"].BaseUrl -eq "https://api.deepseek.com") "credential base URL roundtrip"

    # Unmigrated plaintext third-party tokens still make API mode available in the menu.
    $fx = Initialize-Case "T17-022-mode-menu-plaintext"
    Assert-True (-not (Test-Path -LiteralPath (Get-LiteGatewaySecurePath))) "no protected store before first API switch"
    $script:ni = [pscustomobject]@{ Text = "" }
    $snapPlain = Get-MenuSnapshot
    $plainApi = @($snapPlain.ModeItems | Where-Object { [string]$_.ModeId -eq "api" })[0]
    Assert-True ([bool]$plainApi.Enabled) ("api mode enabled from legacy plaintext config: " + [string]$plainApi.Reason)
    Assert-True (([string]$plainApi.Reason) -eq "") "enabled api mode has no reason"

    $fx = Initialize-Case "T17-022-mode-switch"
    $origRows = New-ProviderRows
    $of = Find-Row $origRows "openai"
    $script:ni = [pscustomobject]@{ Text = "" }
    $script:test.Running = $false
    $script:gwStub = @{ Running = $false; Started = 0; Stopped = 0; Frozen = @() }
    $script:testHooks = @{
        GatewayRuntime = {
            if ($script:gwStub.Running) {
                return @{ Exists = $true; Valid = $true; Pid = 4242; StartTicks = "1"; InstanceId = "inst-stub"; Generation = 1; Port = 4200; Ready = $true; Process = $null }
            }
            return @{ Exists = $false; Valid = $false; Pid = 0; StartTicks = ""; InstanceId = ""; Generation = 0; Port = 0; Ready = $false; Process = $null }
        }
        GatewayHealth = {
            return @{ Ok = $true; Status = 200; InstanceId = "inst-stub"; Generation = [int](Get-LiteGatewayCurrentGeneration); ModelCount = 3; Error = "" }
        }
        StartGateway = {
            $script:gwStub.Running = $true
            $script:gwStub.Started++
            return @{ Ok = $true; Started = $true; Adopted = $false; Pid = 4242; InstanceId = "inst-stub"; Generation = [int](Get-LiteGatewayCurrentGeneration); Error = "" }
        }
        StopGateway = {
            $script:gwStub.Running = $false
            $script:gwStub.Stopped++
            return @{ Ok = $true; Stopped = $true; Error = "" }
        }
        GatewayControl = {
            param($path, $method, $body)
            if ($path -eq "status") {
                return @{ Ok = $true; Status = 200; Body = ""; Json = [pscustomobject]@{ instanceId = "inst-stub"; generation = [int](Get-LiteGatewayCurrentGeneration); activeRequests = 0; frozenCount = 0 }; Error = "" }
            }
            if ($path -eq "preflight" -or $path -eq "activate") {
                return @{ Ok = $true; Status = 200; Body = ""; Json = [pscustomobject]@{ ok = $true; generation = [int]$body.generation }; Error = "" }
            }
            if ($path -eq "freeze") {
                return @{ Ok = $true; Status = 200; Body = ""; Json = [pscustomobject]@{ ok = $true; frozenCount = 0 }; Error = "" }
            }
            return @{ Ok = $false; Status = 500; Body = ""; Json = $null; Error = "unsupported" }
        }
    }
    $resApi = Switch-LiteGatewayMode "api"
    Assert-True ([string]$resApi.Outcome -eq "Applied") ("api mode switch applied: " + [string]$resApi.Outcome + " / " + [string]$resApi.Reason)
    Assert-True ($script:gwStub.Started -eq 1) "gateway started before config commit"
    $cfgText = Read-Text $script:cfg
    Assert-True (Test-TopLevelValue $cfgText "model_provider" "swopway") "api mode sets lite_gateway provider"
    Assert-True ((Test-TopLevelValue $cfgText "model" "deepseek-flash")) "api mode picks available third-party model"
    Assert-True (Test-TopLevelValue $cfgText "web_search" "disabled") "api mode disables hosted web search"
    $catAssign = Get-LiteGatewayTopLevelAssignment $cfgText "model_catalog_json"
    Assert-True ([bool]$catAssign.Present -and ([string]$catAssign.Raw -like "*swopway-models.json*")) "api mode points model_catalog_json at projection"
    Assert-True ((([regex]::Matches($cfgText, '(?m)^[ \t]*experimental_bearer_token[ \t]*=')).Count) -eq 1) "only lite_gateway section carries local token"
    Assert-True ($cfgText -notmatch "sk-ds" -and $cfgText -notmatch "sk-glm" -and $cfgText -notmatch "sk-mm") "migrated provider tokens removed from config"
    $readStore = Read-LiteGatewaySecureStore
    Assert-True ([bool]$readStore.Valid) "api mode wrote protected store"
    Assert-True ([string]$readStore.Credentials["deepseek"].Token -eq "sk-ds") "deepseek token migrated"
    Assert-True ([string]$readStore.Credentials["glm"].Token -eq "sk-glm") "glm token migrated"
    Assert-True ((Read-Text (Get-LiteGatewaySecurePath)) -notmatch "sk-ds") "secure.json has no plaintext token"
    $gwSection = Get-ProviderSectionValues $cfgText "swopway"
    Assert-True ([string]$gwSection.base_url -eq "http://127.0.0.1:4200/v1") "lite_gateway fixed base URL"
    Assert-True ([string]$gwSection.token -eq [string]$readStore.LocalToken) "lite_gateway uses local token"
    $gwBody = Get-ProviderSectionBody $cfgText "swopway"
    Assert-True ($gwBody -match 'requires_openai_auth = false' -and $gwBody -match 'wire_api = "responses"') "lite_gateway protocol flags"
    Assert-True ($gwBody -match 'name = "SwopWay"') "lite_gateway name uses product name"
    $projText = Read-Text (Get-LiteGatewayCatalogPath)
    $projDoc = ConvertFrom-JsonSafe $projText
    $projSlugs = @(@($projDoc["models"]) | ForEach-Object { [string]$_["slug"] })
    Assert-True (($projSlugs -contains "deepseek-flash") -and ($projSlugs -contains "glm-5.3-flash") -and ($projSlugs -contains "MiniMax-M4")) "projection contains third-party models"
    Assert-True ($projSlugs -notcontains "gpt-6.3-astra") "projection excludes official models"
    foreach ($e in @($projDoc["models"])) { Assert-True ([bool]$e["prefer_websockets"] -eq $false) "projection disables websockets" }
    $activeDoc = ConvertFrom-JsonSafe (Read-Text (Get-LiteGatewayActivePath))
    Assert-True ([int]$activeDoc["generation"] -eq 1) "active pointer recorded generation 1"
    $routeText = Read-Text (Get-LiteGatewayRoutePath 1)
    Assert-True ($routeText -notmatch "sk-ds" -and $routeText -notmatch [regex]::Escape([string]$readStore.LocalToken)) "route snapshot has no secrets"
    $routeDoc = ConvertFrom-JsonSafe $routeText
    $routes = @($routeDoc["routes"])
    Assert-True ($routes.Count -eq 3) "route snapshot has three third-party models"
    $dsRoute = @($routes | Where-Object { [string]$_["slug"] -eq "deepseek-flash" })[0]
    Assert-True ([string]$dsRoute["providerId"] -eq "deepseek" -and [string]$dsRoute["upstreamModel"] -eq "deepseek-flash") "route exact model mapping"
    Assert-True ([string]$dsRoute["baseUrl"] -eq "https://api.deepseek.com") "route base URL normalized"
    Assert-True ([bool]$dsRoute["available"]) "route available with migrated credential"

    $snapApi = Get-MenuSnapshot
    $apiEntry = @($snapApi.ModeItems | Where-Object { [string]$_.ModeId -eq "api" })[0]
    $offEntry = @($snapApi.ModeItems | Where-Object { [string]$_.ModeId -eq "official" })[0]
    Assert-True ([bool]$apiEntry.Checked -and [bool]$apiEntry.Enabled) "api mode checked and enabled in mode menu"
    Assert-True (-not [bool]$offEntry.Checked -and [bool]$offEntry.Enabled) "official mode enabled independent of gateway"
    Assert-True ([bool]$snapApi.GatewayOnline) "mode snapshot reports gateway online"

    # Managed projection key cannot be silently overwritten by external edits.
    $mg = Get-LiteGatewayManagedState
    $extCfg = $cfgText -replace '(?m)^model_catalog_json = "[^"]*"', 'model_catalog_json = "C:/external/catalog.json"'
    $conflictMsg = Assert-Throws { Apply-LiteGatewayApiConfig $extCfg "deepseek-flash" ([string]$readStore.LocalToken) $mg } "external model_catalog_json conflict"
    Assert-True ($conflictMsg.Length -gt 0) "external catalog conflict explained"

    # Official mode restores original keys/section even if gateway is running/stopped.
    $resOff = Switch-LiteGatewayMode "official"
    Assert-True ([string]$resOff.Outcome -eq "Applied") ("official switch applied: " + [string]$resOff.Reason)
    $offCfg = Read-Text $script:cfg
    Assert-True (Test-TopLevelValue $offCfg "model_provider" "openai") "official switch restores model_provider openai"
    Assert-True (Test-TopLevelValue $offCfg "model" "gpt-6.3-astra") "official switch restores official model"
    Assert-True (-not (Get-LiteGatewayTopLevelAssignment $offCfg "model_catalog_json").Present) "official switch removes managed catalog key"
    Assert-True (-not (Get-LiteGatewayTopLevelAssignment $offCfg "web_search").Present) "official switch restores absent web_search"
    Assert-True (-not (Test-ProviderSection $offCfg "swopway")) "official switch removes lite_gateway section"
    Assert-True ($offCfg -notmatch "experimental_bearer_token") "official mode emits no third-party or local token"
    Assert-True ($script:gwStub.Stopped -ge 1) "official switch stops gateway after commit"
    $snapOff = Get-MenuSnapshot
    $offEntry2 = @($snapOff.ModeItems | Where-Object { [string]$_.ModeId -eq "official" })[0]
    Assert-True ([bool]$offEntry2.Checked) "official mode checked in mode menu"

    # Credential migration conflicts: env_key/auth subtable or ambiguous section is kept.
    $fx = Initialize-Case "T17-022-cred-conflict"
    $baseCfg = Read-Text $script:cfg
    $cfgConflict = $baseCfg.Replace('wire_api = "responses"', "wire_api = `"responses`"`nenv_key = `"DEEPSEEK_API_KEY`"")
    $rowsC = New-ProviderRows
    $oldC = @(ConvertTo-OldRowsSnapshot $rowsC)
    $syncC = Sync-LiteGatewayCredentialStore $rowsC $oldC $cfgConflict $cfgConflict (Read-LiteGatewaySecureStore)
    Assert-True (@($syncC.Conflicts) -contains "deepseek") "auth conflict reported"
    Assert-True (-not $syncC.Store.Credentials.ContainsKey("deepseek")) "conflicted provider has no stored credential"
    Assert-True (@($syncC.MigratedProviderIds) -notcontains "deepseek") "conflicted provider token not removed"

    # Blank unedited keeps; explicit clear revokes; URL change drops old bound token.
    $fx = Initialize-Case "T17-022-cred-rules"
    $cfgClean = Read-Text $script:cfg
    $rowsR = New-ProviderRows
    $oldR = @(ConvertTo-OldRowsSnapshot $rowsR)
    $sync1 = Sync-LiteGatewayCredentialStore $rowsR $oldR $cfgClean $cfgClean (Read-LiteGatewaySecureStore)
    Assert-True (@($sync1.MigratedProviderIds) -contains "deepseek") "clean provider token migrated"
    Assert-True ([string]$sync1.Store.Credentials["deepseek"].Token -eq "sk-ds") "migrated token stored"
    $rowsBlank = New-ProviderRows
    foreach ($rr in $rowsBlank) { if (-not $rr.Builtin) { $rr.Token = "" } }
    $oldBlank = @(ConvertTo-OldRowsSnapshot $rowsBlank)
    $sync2 = Sync-LiteGatewayCredentialStore $rowsBlank $oldBlank $cfgClean $cfgClean $sync1.Store
    Assert-True ([string]$sync2.Store.Credentials["deepseek"].Token -eq "sk-ds") "blank unedited keeps stored credential"
    $rowsBlank[1].TokenCleared = $true
    $sync3 = Sync-LiteGatewayCredentialStore $rowsBlank $oldBlank $cfgClean $cfgClean $sync1.Store
    Assert-True (-not $sync3.Store.Credentials.ContainsKey("deepseek")) "explicit clear revokes credential"
    $rowsMove = New-ProviderRows
    $oldMove = @(ConvertTo-OldRowsSnapshot $rowsMove)
    $rowsMove[1].BaseUrl = "https://api.deepseek.com/v2"
    $sync4 = Sync-LiteGatewayCredentialStore $rowsMove $oldMove $cfgClean $cfgClean $sync1.Store
    Assert-True (-not $sync4.Store.Credentials.ContainsKey("deepseek")) "changed base URL does not reuse old token"

    # Pre-release backup and rollback: encrypted backup, digest guard, per-item force restore.
    $fx = Initialize-Case "T17-022-rollback"
    $origCfg = Read-Text $script:cfg
    $origCat = Read-Text $script:catalog
    $origProv = Read-Text $script:providersFile
    $bk = New-LiteGatewayPreReleaseBackup
    Assert-True ([bool]$bk.Created) "pre-release backup created once"
    $bkAgain = New-LiteGatewayPreReleaseBackup
    Assert-True (-not [bool]$bkAgain.Created) "pre-release backup not overwritten"
    $bkText = Read-Text (Get-LiteGatewayPreReleaseBackupPath)
    Assert-True ($bkText -notmatch "sk-ds" -and $bkText -notmatch "auth\.json") "backup encrypted and excludes auth.json"
    Write-Utf8 $script:cfg (New-ConfigText "deepseek" "deepseek-flash")
    Write-Utf8 $script:catalog ($origCat + "`n")
    Update-LiteGatewayRollbackManifest
    Write-Utf8 $script:cfg ((Read-Text $script:cfg) + "`n# external edit")
    $script:testHooks = @{
        StopGateway = { return @{ Ok = $true; Stopped = $true; Error = "" } }
    }
    $rb = Invoke-LiteGatewayRollback
    Assert-True (-not [bool]$rb.Ok) "rollback reports skipped modified file"
    $skippedNames = @($rb.Skipped | ForEach-Object { [string]$_["Name"] })
    Assert-True ($skippedNames -contains "config.toml") "externally edited config not overwritten"
    Assert-True ((Read-Text $script:cfg) -like "*# external edit*") "external edit preserved by rollback"
    Assert-True ((Read-Text $script:catalog) -eq $origCat) "catalog restored from backup"
    Assert-True ((Read-Text $script:providersFile) -eq $origProv) "providers restored from backup"
    $force = Restore-LiteGatewayBackupItem "config.toml" -Force
    Assert-True ([bool]$force.Ok) "per-item forced restore succeeds"
    Assert-True ((Read-Text $script:cfg) -eq $origCfg) "forced restore returns original config"
    $script:testHooks = $null
    $fx = Initialize-Case "T17-022-legacy-entry-noop"
    Assert-True ([bool](Invoke-LegacyEntryMigration $false).Ok) "legacy entry migration without entries is safe"

    # ---- 023 P1: mode:api & mode:official restart recheck & pending ----
    $newModeGatewayHooks = {
        $script:gwStub = @{ Running = $false; Started = 0; Stopped = 0; Activations = 0; Preflights = 0; FailActivate = $false; FrozenCalls = 0; LastFrozen = @() }
        $script:testHooks = @{
            GatewayRuntime = {
                if ($script:gwStub.Running) {
                    return @{ Exists = $true; Valid = $true; Pid = 4242; StartTicks = "1"; ExePath = "C:\gw\swopway-gateway.exe"; UserSid = "S-1-5-test"; Version = "0.2.0"; InstanceId = "inst-stub"; Generation = [int](Get-LiteGatewayCurrentGeneration); Port = 4200; PipeName = "pipe-stub"; Preflight = $false; Ready = $true; Process = $null }
                }
                return @{ Exists = $false; Valid = $false; Pid = 0; StartTicks = ""; ExePath = ""; UserSid = ""; Version = ""; InstanceId = ""; Generation = 0; Port = 0; PipeName = ""; Preflight = $false; Ready = $false; Process = $null }
            }
            GatewayHealth = {
                return @{ Ok = $true; Status = 200; InstanceId = "inst-stub"; Generation = [int](Get-LiteGatewayCurrentGeneration); ModelCount = 3; Error = "" }
            }
            StartGateway = {
                $script:gwStub.Running = $true
                $script:gwStub.Started++
                return @{ Ok = $true; Started = $true; Adopted = $false; Pid = 4242; InstanceId = "inst-stub"; Generation = [int](Get-LiteGatewayCurrentGeneration); Error = "" }
            }
            StopGateway = {
                $script:gwStub.Running = $false
                $script:gwStub.Stopped++
                return @{ Ok = $true; Stopped = $true; Error = "" }
            }
            GatewayControl = {
                param($path, $method, $body)
                if ($path -eq "status") {
                    return @{ Ok = $true; Status = 200; Body = ""; Json = [pscustomobject]@{ instanceId = "inst-stub"; generation = [int](Get-LiteGatewayCurrentGeneration); activeRequests = 0; frozenCount = 0 }; Error = "" }
                }
                if ($path -eq "preflight") {
                    $script:gwStub.Preflights++
                    return @{ Ok = $true; Status = 200; Body = ""; Json = [pscustomobject]@{ ok = $true; generation = [int]$body.generation }; Error = "" }
                }
                if ($path -eq "activate") {
                    $script:gwStub.Activations++
                    if ($script:gwStub.FailActivate) { return @{ Ok = $false; Status = 500; Body = ""; Json = $null; Error = "injected_activate_fail" } }
                    return @{ Ok = $true; Status = 200; Body = ""; Json = [pscustomobject]@{ ok = $true; generation = [int]$body.generation }; Error = "" }
                }
                if ($path -eq "freeze") {
                    $script:gwStub.FrozenCalls++
                    if ($body -and $body.slugs) { $script:gwStub.LastFrozen = @($body.slugs) }
                    return @{ Ok = $true; Status = 200; Body = ""; Json = [pscustomobject]@{ ok = $true; frozenCount = @($script:gwStub.LastFrozen).Count }; Error = "" }
                }
                return @{ Ok = $false; Status = 500; Body = ""; Json = $null; Error = "unsupported" }
            }
        }
    }

    # 1) mode:api pre-stop replacement, pre-commit new client, post-commit new client & unreadable, repeat click, next official switch
    $fx = Initialize-Case "T17-023-mode-api-restart"
    & $newModeGatewayHooks
    $script:test.Running = $true
    Set-TestTrayIcon
    $script:test.OnStop = {
        $script:test.Running = $true
        $script:test.ClientKey = "new-client-stop"
    }
    $beforeStopRep = Read-Text $script:cfg
    Set-Model "mode:api"
    Assert-True (Pump-SwitchJobForTest 15000) "mode:api stop-replaced completes"
    Assert-True ($script:test.StopCalls -eq 1 -and $script:test.StartCalls -eq 0) ("mode:api stop-replaced skips relaunch (stops={0}, starts={1}): {2}" -f $script:test.StopCalls, $script:test.StartCalls, ($script:logLines -join " | "))
    Assert-True ([bool]$script:test.Running -and [string]$script:test.ClientKey -eq "new-client-stop") "mode:api stop-replaced keeps new client"
    Assert-True ((Read-Text $script:cfg) -eq $beforeStopRep) "mode:api stop-replaced leaves config unchanged"
    Assert-True (-not (Test-Path -LiteralPath (Get-LiteGatewayActivePath))) "mode:api stop-replaced leaves no formal active pointer"

    $fx = Initialize-Case "T17-023-mode-api-precommit"
    & $newModeGatewayHooks
    $script:test.Running = $true
    Set-TestTrayIcon
    $script:testHooks.AfterSnapshot = {
        param($stage)
        if ($stage -eq "switch") {
            $script:test.Running = $true
            $script:test.ClientKey = "new-client-precommit"
        }
    }
    $beforePre = Read-Text $script:cfg
    Set-Model "mode:api"
    Assert-True (Pump-SwitchJobForTest 15000) "mode:api pre-commit client completes"
    Assert-True ($script:test.StopCalls -eq 1 -and $script:test.StartCalls -eq 0) "mode:api pre-commit client skips duplicate start"
    Assert-True ([bool]$script:test.Running -and [string]$script:test.ClientKey -eq "new-client-precommit") "mode:api pre-commit client preserved"
    Assert-True ((Read-Text $script:cfg) -eq $beforePre) "mode:api pre-commit client rolls back config"
    Assert-True (-not (Test-Path -LiteralPath (Get-LiteGatewaySecurePath))) "mode:api pre-commit client rolls back secure store"
    Assert-True ((Get-WorkspaceJunkCount $fx.Dir) -eq 0) "mode:api pre-commit client cleans transaction files"

    $fx = Initialize-Case "T17-023-mode-api-postcommit"
    & $newModeGatewayHooks
    $script:test.Running = $true
    Set-TestTrayIcon
    $script:testHooks.AfterCommit = {
        param($stage)
        if ($stage -eq "switch") {
            $script:test.Running = $true
            $script:test.ClientKey = "new-client-post"
        }
    }
    Set-Model "mode:api"
    Assert-True (Pump-SwitchJobForTest 15000) "mode:api post-commit client completes"
    Assert-True ($script:test.StopCalls -eq 1 -and $script:test.StartCalls -eq 0) ("mode:api post-commit skips Start-Codex (stop={0}, start={1}): {2}" -f $script:test.StopCalls, $script:test.StartCalls, ($script:logLines -join " | "))
    Assert-True ([bool]$script:test.Running -and [string]$script:test.ClientKey -eq "new-client-post") "mode:api post-commit keeps new client"
    Assert-True ([bool]$script:gwStub.Running) "mode:api post-commit keeps gateway running"
    Assert-True (Test-TopLevelValue (Read-Text $script:cfg) "model_provider" "swopway") "mode:api post-commit keeps committed config"
    $pendingWord = Chars @(0x5F85, 0x786E, 0x8BA4)
    $expectedPostCommitPrompt = Chars @(0x914D, 0x7F6E, 0x5DF2, 0x4FDD, 0x5B58, 0xFF0C, 0x68C0, 0x6D4B, 0x5230, 0x65B0, 0x542F, 0x52A8, 0x7684, 0x0020, 0x0043, 0x006F, 0x0064, 0x0065, 0x0078, 0xFF0C, 0x5F53, 0x524D, 0x751F, 0x6548, 0x72B6, 0x6001, 0x5F85, 0x786E, 0x8BA4)
    $expectedRepeatPrompt = Chars @(0x914D, 0x7F6E, 0x5DF2, 0x4FDD, 0x5B58, 0xFF0C, 0x5F53, 0x524D, 0x751F, 0x6548, 0x72B6, 0x6001, 0x5F85, 0x786E, 0x8BA4)
    Assert-True ([string]$script:testBalloons[$script:testBalloons.Count - 1].Text -eq $expectedPostCommitPrompt) "mode:api post-commit exact pending balloon"
    $snapModePost = Get-MenuSnapshot
    $apiModeItem = @($snapModePost.ModeItems | Where-Object { [string]$_.ModeId -eq "api" })[0]
    $offModeItem = @($snapModePost.ModeItems | Where-Object { [string]$_.ModeId -eq "official" })[0]
    Assert-True (-not [bool]$apiModeItem.Checked -and -not [bool]$offModeItem.Checked) "mode:api pending unchecks both ModeItems"
    Assert-True ([bool]$apiModeItem.Enabled -and (([string]$apiModeItem.Reason).Contains($pendingWord))) "mode:api pending ModeItem shows pending reason"
    Assert-True ([string]$script:ni.Text -eq "SwopWay") "mode:api pending tooltip stays fixed app name"
    $dispApiPost = Get-DisplayProviderState
    Assert-True ([string]$dispApiPost.CurrentProvider -eq "" -and [string]$dispApiPost.PendingProvider -eq "swopway") "mode:api pending display state"
    $sessApiPost = New-NativeSettingsSession ([string]$dispApiPost.CurrentProvider) ([string]$dispApiPost.PendingProvider) ([string]$dispApiPost.PendingReason) ([string]$dispApiPost.PendingStatus)
    Assert-True ([string]$sessApiPost.Payload.pendingProvider -eq "swopway" -and [string]$sessApiPost.Payload.currentProvider -eq "") "mode:api pending settings payload"
    $stopsBeforeRep = $script:test.StopCalls
    $startsBeforeRep = $script:test.StartCalls
    Set-Model "mode:api"
    Assert-True (Pump-SwitchJobForTest 15000) "mode:api repeat click completes"
    Assert-True ($script:test.StopCalls -eq $stopsBeforeRep -and $script:test.StartCalls -eq $startsBeforeRep) "mode:api repeat click skips stop/start"
    Assert-True ([string]$script:testBalloons[$script:testBalloons.Count - 1].Text -eq $expectedRepeatPrompt) "mode:api repeat click exact prompt"

    # Next switch in opposite direction (mode:official) via Set-Model with post-commit unverified, then repeat & clear
    $script:testHooks.AfterCommit = {
        param($stage)
        if ($stage -eq "switch") {
            $script:test.SnapshotInvalid = $true
        }
    }
    Set-Model "mode:official"
    Assert-True (Pump-SwitchJobForTest 15000) "mode:official post-commit unverified completes"
    Assert-True ($script:test.StopCalls -eq $stopsBeforeRep + 1 -and $script:test.StartCalls -eq $startsBeforeRep) "mode:official unverified skips Start-Codex"
    Assert-True ([bool]$script:gwStub.Running) "mode:official unverified retains gateway when post-commit client unverified"
    Assert-True (Test-TopLevelValue (Read-Text $script:cfg) "model_provider" "openai") "mode:official unverified keeps committed official config"
    $snapOffUnv = Get-MenuSnapshot
    $offModeUnv = @($snapOffUnv.ModeItems | Where-Object { [string]$_.ModeId -eq "official" })[0]
    Assert-True (-not [bool]$offModeUnv.Checked -and (([string]$offModeUnv.Reason).Contains($pendingWord))) "mode:official unverified ModeItem shows pending"
    Set-Model "mode:official"
    Assert-True (Pump-SwitchJobForTest 15000) "mode:official repeat click completes"
    Assert-True ($script:test.StopCalls -eq $stopsBeforeRep + 1 -and $script:test.StartCalls -eq $startsBeforeRep) "mode:official repeat click skips stop/start"
    Assert-True ([string]$script:testBalloons[$script:testBalloons.Count - 1].Text -eq $expectedRepeatPrompt) "mode:official repeat click exact prompt"

    $script:test.SnapshotInvalid = $false
    $script:test.Running = $true
    $script:test.ClientKey = "recovered-client"
    $script:testHooks.AfterCommit = $null
    Set-Model "mode:api"
    Assert-True (Pump-SwitchJobForTest 15000) "next normal mode:api switch completes"
    Assert-True ($script:test.StopCalls -eq $stopsBeforeRep + 2 -and $script:test.StartCalls -eq $startsBeforeRep + 1) "next normal mode:api stops and starts once"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $fx.Dir ".tray-restart-pending.json"))) "next normal mode switch clears direct pending"
    $snapCleared = Get-MenuSnapshot
    $apiCleared = @($snapCleared.ModeItems | Where-Object { [string]$_.ModeId -eq "api" })[0]
    Assert-True ([bool]$apiCleared.Checked -and -not (([string]$apiCleared.Reason).Contains($pendingWord))) "normal switch restores ModeItem check"

    # mode:official stop-replaced & pre-commit client appearance
    $script:test.Running = $true
    $script:test.ClientKey = "off-stop-orig"
    $script:test.OnStop = { $script:test.Running = $true; $script:test.ClientKey = "off-stop-new" }
    $beforeOffRep = Read-Text $script:cfg
    Set-Model "mode:official"
    Assert-True (Pump-SwitchJobForTest 15000) "mode:official stop-replaced completes"
    Assert-True ((Read-Text $script:cfg) -eq $beforeOffRep) "mode:official stop-replaced leaves config unchanged"
    Assert-True ([string]$script:test.ClientKey -eq "off-stop-new") "mode:official stop-replaced keeps new client"

    $script:test.OnStop = $null
    $script:test.Running = $true
    $script:test.ClientKey = "off-pre-orig"
    $script:testHooks.AfterSnapshot = {
        param($stage)
        if ($stage -eq "switch") { $script:test.Running = $true; $script:test.ClientKey = "off-pre-new" }
    }
    Set-Model "mode:official"
    Assert-True (Pump-SwitchJobForTest 15000) "mode:official pre-commit new client completes"
    Assert-True ((Read-Text $script:cfg) -eq $beforeOffRep) "mode:official pre-commit new client keeps config unchanged"
    Assert-True ([string]$script:test.ClientKey -eq "off-pre-new") "mode:official pre-commit keeps new client"
    $script:testHooks = $null

    # ---- 023 P1: API mode transaction atomicity, key replacement, section/projection conflict, crash & activation failure ----
    $fx = Initialize-Case "T17-023-key-replace-preflight"
    & $newModeGatewayHooks
    $script:test.Running = $true
    Set-TestTrayIcon
    $script:testHooks.AfterPreflight = {
        $txt = Read-Text $script:cfg
        Write-Utf8 $script:cfg ($txt.Replace("sk-ds", "sk-ds-replaced-during-preflight"))
    }
    Set-Model "mode:api"
    Assert-True (Pump-SwitchJobForTest 15000) "key replace during preflight completes"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "key replace during preflight aborts before stop"
    Assert-True ((Read-Text $script:cfg) -match "sk-ds-replaced-during-preflight") "key replace during preflight preserves new key"
    Assert-True (-not (Test-Path -LiteralPath (Get-LiteGatewaySecurePath))) "key replace during preflight writes no formal secure store"

    $fx = Initialize-Case "T17-023-unrelated-exit-edit-preserved"
    & $newModeGatewayHooks
    $script:test.Running = $true
    Set-TestTrayIcon
    $script:test.OnStop = {
        $txt = Read-Text $script:cfg
        Write-Utf8 $script:cfg ($txt + "`r`n[projects.`"C:\\demo`"]`r`ntrust_level = `"trusted`"`r`n")
    }
    Set-Model "mode:api"
    Assert-True (Pump-SwitchJobForTest 15000) "unrelated exit edit switch completes"
    $cfgAfterExit = Read-Text $script:cfg
    Assert-True (Test-TopLevelValue $cfgAfterExit "model_provider" "swopway") "unrelated exit edit switches to api"
    Assert-True ($cfgAfterExit -match 'trust_level = "trusted"') "unrelated exit edit preserved in config"
    Assert-True ($cfgAfterExit -notmatch "sk-ds") "migrated token removed cleanly while unrelated edit preserved"

    $fx = Initialize-Case "T17-023-lite-gateway-section-conflict"
    & $newModeGatewayHooks
    $customSection = "`r`n[model_providers.swopway]`r`nname = `"User Custom`"`r`nbase_url = `"https://custom.example/v1`"`r`nwire_api = `"responses`"`r`n"
    Write-Utf8 $script:cfg ((Read-Text $script:cfg) + $customSection)
    $errCustom = Assert-Throws { Switch-LiteGatewayMode "api" } "user-created lite_gateway section rejected"
    Assert-True ($errCustom.Length -gt 0) "user-created lite_gateway section conflict explained"
    Assert-True ((Read-Text $script:cfg) -match 'name = "User Custom"') "user-created lite_gateway section preserved"

    $fx = Initialize-Case "T17-023-pointer-crash-recovery"
    & $newModeGatewayHooks
    $script:test.Running = $false
    $script:testHooks.CrashAfterCommit = 4
    $beforeCrashCfg = Read-Text $script:cfg
    $crashErr = Assert-Throws { Switch-LiteGatewayMode "api" } "crash after pointer write throws"
    Assert-True ($crashErr -eq "MPSC_TEST_CRASH") "simulated crash after pointer write"
    Assert-True (Test-Path -LiteralPath $script:pendingFile) "crash after pointer leaves pending journal"
    $script:testHooks = $null
    $recOut = Invoke-PendingRecovery $false
    Assert-True ([bool]$recOut.Recovered) "startup recovery rolls back incomplete API migration"
    Assert-True ((Read-Text $script:cfg) -eq $beforeCrashCfg) "recovery restores original config"
    Assert-True (-not (Test-Path -LiteralPath (Get-LiteGatewayActivePath))) "recovery removes uncommitted active pointer"
    Assert-True (-not (Test-Path -LiteralPath (Get-LiteGatewaySecurePath))) "recovery removes uncommitted secure store"
    Assert-True (-not (Test-Path -LiteralPath (Get-LiteGatewayCatalogPath))) "recovery removes uncommitted projection"

    $fx = Initialize-Case "T17-023-postcommit-activate-fail"
    & $newModeGatewayHooks
    $script:test.Running = $true
    Set-TestTrayIcon
    $script:gwStub.FailActivate = $true
    Set-Model "mode:api"
    Assert-True (Pump-SwitchJobForTest 15000) "post-commit activation failure completes"
    Assert-True ($script:test.StartCalls -eq 0) "post-commit activation failure skips Codex launch"
    Assert-True (Test-TopLevelValue (Read-Text $script:cfg) "model_provider" "swopway") "post-commit activation failure keeps committed config"
    $mgFail = Get-LiteGatewayManagedState
    Assert-True ([int]$mgFail.PendingGatewayGeneration -eq 1) "post-commit activation failure records pending generation"
    $failMsg = [string]$script:testBalloons[$script:testBalloons.Count - 1].Text
    $savedPrefix = Chars @(0x5DF2, 0x4FDD, 0x5B58, 0xFF0C, 0x7F51, 0x5173, 0x672A, 0x751F, 0x6548)
    Assert-True ($failMsg.Contains($savedPrefix)) ("post-commit activation failure explains saved-but-inactive: " + $failMsg)
    $script:gwStub.FailActivate = $false
    $initRec = Initialize-LiteGatewayAtStartup
    Assert-True ([bool]$initRec.Ok) "next startup recovers gateway at committed generation"
    Assert-True ((Get-LiteGatewayManagedState).PendingGatewayGeneration -eq 0) "next startup clears pending gateway generation"

    # ---- 023 P1: post-migration add/edit/delete model & missing credential projection ----
    $fx = Initialize-Case "T17-023-catalog-projection"
    & $newModeGatewayHooks
    $script:test.Running = $false
    $resApiCat = Switch-LiteGatewayMode "api"
    Assert-True ([string]$resApiCat.Outcome -eq "Applied") "enter api mode before model edits"
    $catHashApiCat = Get-FileHashHex $script:catalog
    $stCat = New-SettingsState
    $dsRow = Find-Row $stCat.Rows "deepseek"
    [void]$dsRow.Models.Add(@{ Slug = "deepseek-new-023"; Display = "DeepSeek New 023"; Levels = @("low", "high"); Default = "high" })
    $dsRow.Preset = "deepseek-new-023"
    $saveNew = Save-ProviderSetup $stCat.Rows $stCat.OldRows $stCat.Baseline
    Assert-True (-not [bool]$saveNew.CatalogChanged -and [bool]$saveNew.GatewayChanged) "adding brand-new model ID saves cleanly in api mode without touching models.json"
    $projAfterAdd = ConvertFrom-JsonSafe (Read-Text (Get-LiteGatewayCatalogPath))
    $projSlugsAdd = @(@($projAfterAdd["models"]) | ForEach-Object { [string]$_["slug"] })
    Assert-True ($projSlugsAdd -contains "deepseek-new-023") "projection includes newly added model ID"
    $routeDocAdd = ConvertFrom-JsonSafe (Read-Text (Get-LiteGatewayRoutePath (Get-LiteGatewayCurrentGeneration)))
    Assert-True ((@($routeDocAdd["routes"] | Where-Object { [string]$_["slug"] -eq "deepseek-new-023" })).Count -eq 1) "routes include newly added model ID"

    # Rename model ID
    $stCat2 = New-SettingsState
    $dsRow2 = Find-Row $stCat2.Rows "deepseek"
    $mNew = @($dsRow2.Models | Where-Object { [string]$_.Slug -eq "deepseek-new-023" })[0]
    $mNew.Slug = "deepseek-renamed-023"
    $dsRow2.Preset = "deepseek-renamed-023"
    $null = Save-ProviderSetup $stCat2.Rows $stCat2.OldRows $stCat2.Baseline
    $projSlugsRen = @(@((ConvertFrom-JsonSafe (Read-Text (Get-LiteGatewayCatalogPath)))["models"]) | ForEach-Object { [string]$_["slug"] })
    Assert-True (($projSlugsRen -contains "deepseek-renamed-023") -and ($projSlugsRen -notcontains "deepseek-new-023")) "projection reflects renamed model ID"

    # Clear credential on deepseek: models.json retains model, projection omits unroutable model, default model picks glm
    $stCat3 = New-SettingsState
    $dsRow3 = Find-Row $stCat3.Rows "deepseek"
    $dsRow3["Token"] = ""
    $dsRow3["TokenCleared"] = $true
    $null = Save-ProviderSetup $stCat3.Rows $stCat3.OldRows $stCat3.Baseline
    Assert-True ((Get-FileHashHex $script:catalog) -eq $catHashApiCat) "models.json stays untouched by formal API settings save"
    $projSlugsClear = @(@((ConvertFrom-JsonSafe (Read-Text (Get-LiteGatewayCatalogPath)))["models"]) | ForEach-Object { [string]$_["slug"] })
    Assert-True (($projSlugsClear -notcontains "deepseek-renamed-023") -and ($projSlugsClear -contains "glm-5.3-flash")) "projection only includes available routes"
    Assert-True ((Get-TopLevelValue (Read-Text $script:cfg) "model") -eq "glm-5.3-flash") "default model switches to available route"

    # Restore credential & delete renamed model
    $stCat4 = New-SettingsState
    $dsRow4 = Find-Row $stCat4.Rows "deepseek"
    $dsRow4["Token"] = "sk-ds-restored"
    $dsRow4["TokenReplaced"] = $true
    $null = Save-ProviderSetup $stCat4.Rows $stCat4.OldRows $stCat4.Baseline
    $projSlugsRestored = @(@((ConvertFrom-JsonSafe (Read-Text (Get-LiteGatewayCatalogPath)))["models"]) | ForEach-Object { [string]$_["slug"] })
    Assert-True ($projSlugsRestored -contains "deepseek-renamed-023") "restored credential brings model back into projection"

    $stCat5 = New-SettingsState
    $dsRow5 = Find-Row $stCat5.Rows "deepseek"
    $dsRow5.Models = @($dsRow5.Models | Where-Object { [string]$_.Slug -ne "deepseek-renamed-023" })
    $dsRow5.Preset = "deepseek-flash"
    $null = Save-ProviderSetup $stCat5.Rows $stCat5.OldRows $stCat5.Baseline
    $projSlugsDel = @(@((ConvertFrom-JsonSafe (Read-Text (Get-LiteGatewayCatalogPath)))["models"]) | ForEach-Object { [string]$_["slug"] })
    Assert-True ($projSlugsDel -notcontains "deepseek-renamed-023") "deleted model removed from projection"

    # Switch back to official mode, then add a new model ID
    $resOffAdd = Switch-LiteGatewayMode "official"
    Assert-True ([string]$resOffAdd.Outcome -eq "Applied") "switch back to official before model add"
    $stCat6 = New-SettingsState
    $glmRow6 = Find-Row $stCat6.Rows "glm"
    [void]$glmRow6.Models.Add(@{ Slug = "glm-extra-023"; Display = "GLM Extra 023"; Levels = @("low", "high"); Default = "low" })
    $null = Save-ProviderSetup $stCat6.Rows $stCat6.OldRows $stCat6.Baseline
    $projSlugsOffAdd = @(@((ConvertFrom-JsonSafe (Read-Text (Get-LiteGatewayCatalogPath)))["models"]) | ForEach-Object { [string]$_["slug"] })
    Assert-True ($projSlugsOffAdd -contains "glm-extra-023") "adding model after switching back to official updates projection cleanly"
    $script:testHooks = $null

    # ---- 023 P1: credential case sensitivity, corrupt store protection, gateway ownership & freeze ----
    $fx = Initialize-Case "T17-023-cred-case-and-corrupt"
    $cfgCase = Read-Text $script:cfg
    $rowsCase = New-ProviderRows
    $oldCase = @(ConvertTo-OldRowsSnapshot $rowsCase)
    $syncBase = Sync-LiteGatewayCredentialStore $rowsCase $oldCase $cfgCase $cfgCase (Read-LiteGatewaySecureStore)
    Assert-True ([string]$syncBase.Store.Credentials["deepseek"].Token -ceq "sk-ds") "initial migration lowercase token"
    # Token differing only in case must update and never compare equal
    $rowsTokCase = New-ProviderRows
    $rowsTokCase[1].Token = "SK-DS"
    $rowsTokCase[1].TokenReplaced = $true
    $syncTokCase = Sync-LiteGatewayCredentialStore $rowsTokCase $oldCase $cfgCase $cfgCase $syncBase.Store
    Assert-True ([string]$syncTokCase.Store.Credentials["deepseek"].Token -ceq "SK-DS") "token case change is preserved"
    # Path differing only in case must drop old bound credential unless re-entered
    $rowsPathCase = New-ProviderRows
    $rowsPathCase[1].BaseUrl = "https://api.deepseek.com/V1"
    $rowsPathCase[1].Token = "sk-ds"
    $syncPathCase = Sync-LiteGatewayCredentialStore $rowsPathCase $oldCase $cfgCase $cfgCase $syncBase.Store
    Assert-True (-not $syncPathCase.Store.Credentials.ContainsKey("deepseek")) "path case change does not reuse old bound token"

    # Corrupt secure.json: preserved, blocks Save-ProviderSetup and API switch, allows Official switch
    New-Item -ItemType Directory -Path (Get-LiteGatewayDir) -Force | Out-Null
    Write-Utf8 (Get-LiteGatewaySecurePath) "{not-valid-json"
    $corruptHash = Get-FileSha256 (Get-LiteGatewaySecurePath)
    $corruptRead = Read-LiteGatewaySecureStore
    Assert-True ([bool]$corruptRead.Exists -and -not [bool]$corruptRead.Valid) "corrupt secure store distinguished from missing"
    $stCorrupt = New-SettingsState
    $errCorruptSave = Assert-Throws { Save-ProviderSetup $stCorrupt.Rows $stCorrupt.OldRows $stCorrupt.Baseline } "save blocks when secure.json is corrupt"
    Assert-True ($errCorruptSave.Length -gt 0) "corrupt store save error explained"
    Assert-True ((Get-FileSha256 (Get-LiteGatewaySecurePath)) -eq $corruptHash) "corrupt secure.json preserved untouched"
    $resApiCorrupt = Switch-LiteGatewayMode "api"
    Assert-True ([string]$resApiCorrupt.Outcome -eq "Blocked" -and [string]$resApiCorrupt.Code -eq "SecureStoreInvalid") "api switch blocked on corrupt secure.json"
    Assert-True ((Get-FileSha256 (Get-LiteGatewaySecurePath)) -eq $corruptHash) "api switch preserves corrupt secure.json"
    Write-Utf8 $script:cfg (New-ConfigText "swopway" "deepseek-flash")
    $resOffCorrupt = Switch-LiteGatewayMode "official"
    Assert-True ([string]$resOffCorrupt.Outcome -eq "Applied") "official switch still works when secure.json is corrupt"

    # Ownership / pipe handshake / unknown process / stale runtime / old version / generation mismatch / unknown post-commit state
    $fx = Initialize-Case "T17-023-gateway-ownership"
    New-Item -ItemType Directory -Path (Get-LiteGatewayDir) -Force | Out-Null
    $ownStore = New-LiteGatewaySecureStoreObject
    $ownStore.LocalToken = New-LiteGatewaySecretToken
    $ownStore.ControlToken = New-LiteGatewaySecretToken
    $ownStore.Credentials["deepseek"] = @{ BaseUrl = "https://api.deepseek.com"; Token = "sk-ds" }
    Write-LiteGatewaySecureStoreText (ConvertTo-LiteGatewaySecureStoreText $ownStore)
    Write-Utf8 (Get-LiteGatewayActivePath) (Get-LiteGatewayActivePointerText 2)
    $localAppGw = Join-Path $env:LOCALAPPDATA "LiteGatewayForCodex\gateway\abc123\swopway-gateway.exe"
    $script:liteGatewayLaunchSpec = @{ Exe = $localAppGw; Args = @("--state-dir", (Get-LiteGatewayDir), "--port", "4200"); WorkDir = (Split-Path $localAppGw -Parent); Kind = "packaged" }
    $meSid = Get-LiteGatewayCurrentUserSid
    $httpCalls = New-Object System.Collections.ArrayList
    $script:ownStub = @{
        ListenPids = @(9999)
        PortFree = $false
        ProcExists = $true
        ProcName = "notepad"
        ProcTicks = "555"
        ProcExe = "C:\Windows\System32\notepad.exe"
        ProcSid = $meSid
        PipeOk = $false
        PipeVer = "0.2.0"
        PipeInst = "inst-1"
        PipeGen = 2
    }
    $script:testHooks = @{
        GatewayListeningPids = { param($p) return @($script:ownStub.ListenPids) }
        GatewayPortFree = { return [bool]$script:ownStub.PortFree }
        GatewayProcessInfo = {
            param($procId)
            return @{ Exists = [bool]$script:ownStub.ProcExists; Pid = $procId; ProcessName = [string]$script:ownStub.ProcName; StartTicks = [string]$script:ownStub.ProcTicks; ExePath = [string]$script:ownStub.ProcExe; UserSid = [string]$script:ownStub.ProcSid; Process = $null }
        }
        GatewayPipeHandshake = {
            param($pipe)
            if (-not $script:ownStub.PipeOk) { return @{ Ok = $false; Error = "denied" } }
            return @{ Ok = $true; Error = ""; Pid = [int]$script:ownStub.ListenPids[0]; StartTicks = [string]$script:ownStub.ProcTicks; ExePath = [string]$script:ownStub.ProcExe; UserSid = [string]$script:ownStub.ProcSid; Version = [string]$script:ownStub.PipeVer; InstanceId = [string]$script:ownStub.PipeInst; Generation = [int]$script:ownStub.PipeGen; Port = 4200; Ready = $true; Preflight = $false }
        }
    }
    # Port occupied with missing runtime.json -> UnknownOrOccupied; Start/Stop/PostCommit refuse to kill or return Ok
    $ownMissingRt = Test-LiteGatewayOwnership 4200
    Assert-True ($ownMissingRt.State -eq "UnknownOrOccupied") "port occupied without runtime is UnknownOrOccupied"
    $stopUnk = Stop-LiteGatewayService
    Assert-True (-not [bool]$stopUnk.Ok -and -not [bool]$stopUnk.Stopped) "unknown listener is never stopped"
    $postUnk = Invoke-LiteGatewayPostCommit 2
    Assert-True (-not [bool]$postUnk.Ok) "Invoke-LiteGatewayPostCommit fails when gateway running with unreadable/missing runtime"

    # Stale runtime.json (wrong ticks) while unknown listener is on 4200 -> UnknownOrOccupied
    Write-Utf8 (Get-LiteGatewayRuntimePath) (ConvertTo-JsonPrettyText ([ordered]@{ pid = 9999; startTicks = "111"; exePath = $localAppGw; userSid = $meSid; version = "0.2.0"; instanceId = "inst-1"; generation = 2; port = 4200; pipeName = "p"; ready = $true }))
    $ownStale = Test-LiteGatewayOwnership 4200
    Assert-True ($ownStale.State -eq "UnknownOrOccupied") "stale runtime startTicks rejected"

    # Old version verified via pipe -> OldVersion
    $script:ownStub.ProcName = "lite-gateway"
    $script:ownStub.ProcTicks = "111"
    $script:ownStub.ProcExe = $localAppGw
    $script:ownStub.PipeOk = $true
    $script:ownStub.PipeVer = "0.1.0"
    $ownOldVer = Test-LiteGatewayOwnership 4200
    Assert-True ($ownOldVer.State -eq "OldVersion") "old version instance detected"

    # Generation mismatch verified via pipe -> GenerationMismatch
    $script:ownStub.PipeVer = "0.2.0"
    $script:ownStub.PipeGen = 1
    $ownGenMis = Test-LiteGatewayOwnership 4200
    Assert-True ($ownGenMis.State -eq "GenerationMismatch") "generation mismatch detected"

    # Matching current version & active generation -> Owned
    $script:ownStub.PipeGen = 2
    $ownValid = Test-LiteGatewayOwnership 4200
    Assert-True ($ownValid.State -eq "Owned") "matching verified instance is Owned"

    # Confirmed no process -> NotRunning and PostCommit succeeds
    $script:ownStub.ListenPids = @()
    $script:ownStub.PortFree = $true
    $ownFree = Test-LiteGatewayOwnership 4200
    Assert-True ($ownFree.State -eq "NotRunning") "free port with no listeners is NotRunning"
    $postFree = Invoke-LiteGatewayPostCommit 2
    Assert-True ([bool]$postFree.Ok) "PostCommit succeeds when confirmed no process running"
    $script:liteGatewayLaunchSpec = $null
    $script:testHooks = $null

    # Pre-commit freeze on credential revoke in Save-ProviderSetup
    $fx = Initialize-Case "T17-023-freeze-before-revoke"
    & $newModeGatewayHooks
    $script:test.Running = $false
    $null = Switch-LiteGatewayMode "api"
    $script:gwStub.FrozenCalls = 0
    $script:gwStub.LastFrozen = @()
    $stRev = New-SettingsState
    $dsRev = Find-Row $stRev.Rows "deepseek"
    $dsRev["Token"] = ""
    $dsRev["TokenCleared"] = $true
    $resRev = Save-ProviderSetup $stRev.Rows $stRev.OldRows $stRev.Baseline
    Assert-True ($script:gwStub.FrozenCalls -ge 1 -and ($script:gwStub.LastFrozen -contains "deepseek-flash")) "revoking key freezes affected route before commit"
    Assert-True ([string]$resRev.GatewayError -eq "") "activate succeeds after pre-commit freeze"
    $script:testHooks = $null

    # ---- 023 P2: offline API recovery from menu ----
    $fx = Initialize-Case "T17-023-offline-menu-recover"
    & $newModeGatewayHooks
    $script:test.Running = $false
    $null = Switch-LiteGatewayMode "api"
    $script:gwStub.Running = $false
    $script:test.Running = $true
    Set-TestTrayIcon
    $snapOffMenu = Get-MenuSnapshot
    $apiOffEntry = @($snapOffMenu.ModeItems | Where-Object { [string]$_.ModeId -eq "api" })[0]
    Assert-True ([bool]$apiOffEntry.Enabled) "API mode stays enabled in menu when gateway is offline"
    Assert-True ([bool]$apiOffEntry.Checked) "API mode stays checked when active even if gateway offline"
    $stoppedWord = Chars @(0x7F51, 0x5173, 0x5DF2, 0x505C, 0x6B62)
    Assert-True (([string]$apiOffEntry.Reason).Contains($stoppedWord)) "stopped API menu item explains stopped status"
    $cfgBeforeRecover = Read-Text $script:cfg
    $startsGwBefore = $script:gwStub.Started
    Set-Model "mode:api"
    Assert-True (Pump-SwitchJobForTest 15000) "menu recovery completes"
    Assert-True ($script:gwStub.Started -eq $startsGwBefore + 1) "menu recovery starts gateway"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "menu recovery never restarts Codex"
    Assert-True ((Read-Text $script:cfg) -eq $cfgBeforeRecover) "menu recovery leaves config unchanged"
    $snapRecMenu = Get-MenuSnapshot
    $apiRecEntry = @($snapRecMenu.ModeItems | Where-Object { [string]$_.ModeId -eq "api" })[0]
    Assert-True ([bool]$snapRecMenu.GatewayOnline -and [string]$apiRecEntry.Reason -eq "") "menu refreshes after gateway recovery"
    $script:testHooks = $null

    # ---- 023 P1: legacy shortcut and Run entry migration ----
    $fx = Initialize-Case "T17-023-legacy-entry-migration"
    $migRoot = Join-Path $fx.Dir "mig-test"
    $progDir = Join-Path $migRoot "Programs"
    $startDir = Join-Path $migRoot "Startup"
    $oldDist = Join-Path $migRoot "Model Provider Switch for Codex\dist"
    $newDist = Join-Path $migRoot "Lite Gateway for Codex\dist"
    New-Item -ItemType Directory -Path $progDir, $startDir, $oldDist, $newDist -Force | Out-Null
    $oldExe = Join-Path $oldDist "ModelProviderSwitchForCodex.exe"
    $newExe = Join-Path $newDist "LiteGatewayForCodex.exe"
    Write-Utf8 $oldExe "old"
    Write-Utf8 $newExe "new"
    $wshTest = New-Object -ComObject WScript.Shell
    $scProg = $wshTest.CreateShortcut((Join-Path $progDir "Model Provider Switch for Codex.lnk"))
    $scProg.TargetPath = $oldExe
    $scProg.WorkingDirectory = $oldDist
    $scProg.IconLocation = ($oldExe + ",0")
    $scProg.Save()
    $scUnrelated = $wshTest.CreateShortcut((Join-Path $progDir "Unrelated.lnk"))
    $scUnrelated.TargetPath = "C:\Windows\System32\notepad.exe"
    $scUnrelated.Save()
    $scSameNameOther = $wshTest.CreateShortcut((Join-Path $startDir "Model Provider Switch for Codex.lnk"))
    $scSameNameOther.TargetPath = "C:\Windows\System32\notepad.exe"
    $scSameNameOther.Save()
    $scStart = $wshTest.CreateShortcut((Join-Path $startDir "LegacyAutostart.lnk"))
    $scStart.TargetPath = (Join-Path $oldDist "LiteGatewayForCodex.exe")
    $scStart.WorkingDirectory = $oldDist
    $scStart.IconLocation = ($oldExe + ",0")
    $scStart.Arguments = "--minimized"
    $scStart.Save()
    $script:testHooks = @{
        CurrentReleaseExe = $newExe
        LegacyEntryRoots = @{ Programs = $progDir; Startup = $startDir; RunKey = ""; StartupApprovedFolder = ""; StartupApprovedRun = "" }
    }
    $cands = @(Get-LegacyEntryCandidates)
    Assert-True ($cands.Count -eq 2) ("detects both Programs and Startup legacy shortcuts: " + $cands.Count)
    $migDone = Invoke-LegacyEntryMigration $true
    Assert-True ([bool]$migDone.Ok -and @($migDone.Migrated).Count -eq 2) "migrates both shortcuts"
    $newProgLnk = Join-Path $progDir "Lite Gateway for Codex.lnk"
    $newStartLnk = Join-Path $startDir "Lite Gateway for Codex.lnk"
    Assert-True ((Test-Path -LiteralPath $newProgLnk) -and -not (Test-Path -LiteralPath (Join-Path $progDir "Model Provider Switch for Codex.lnk"))) "Programs shortcut renamed"
    Assert-True ((Test-Path -LiteralPath $newStartLnk) -and -not (Test-Path -LiteralPath (Join-Path $startDir "LegacyAutostart.lnk"))) "Startup shortcut renamed"
    $rbStart = $wshTest.CreateShortcut($newStartLnk)
    Assert-True (($rbStart.TargetPath -ieq $newExe) -and ($rbStart.WorkingDirectory -ieq $newDist) -and ($rbStart.Arguments -eq "--minimized")) "migrated shortcut reads back new target/workdir/args"
    Assert-True (($rbStart.IconLocation -like ($newExe + ",0*"))) "migrated shortcut icon updated to index 0"
    Assert-True (Test-Path -LiteralPath (Join-Path $progDir "Unrelated.lnk")) "unrelated shortcut untouched"
    Assert-True (Test-Path -LiteralPath (Join-Path $startDir "Model Provider Switch for Codex.lnk")) "same-name non-project shortcut never claimed or removed"
    Assert-True ((@(Get-LegacyEntryCandidates)).Count -eq 0) "re-scanning after migration returns zero candidates"
    $script:testHooks = $null

    # ---- 024 P1: credential revoke/rebind/delete ownership & freeze guards ----
    $fx = Initialize-Case "T17-024-revoke-ownership-guard"
    & $newModeGatewayHooks
    $script:test.Running = $false
    $resApi024 = Switch-LiteGatewayMode "api"
    Assert-True ([string]$resApi024.Outcome -eq "Applied") "024 enters api mode"

    $snapFormal = {
        $paths = @(
            $script:cfg,
            $script:catalog,
            $script:providersFile,
            (Get-LiteGatewaySecurePath),
            (Get-LiteGatewayActivePath),
            (Get-LiteGatewayRoutePath (Get-LiteGatewayCurrentGeneration)),
            (Get-LiteGatewayCatalogPath),
            (Get-LiteGatewayManagedPath)
        )
        $h = @{}
        foreach ($p in $paths) {
            $h[$p] = if (Test-Path -LiteralPath $p) { Get-FileHashHex $p } else { "" }
        }
        return @{ Hashes = $h; Gen = [int](Get-LiteGatewayCurrentGeneration) }
    }
    $assertUnchanged = {
        param($before, $ctx)
        $after = & $snapFormal
        Assert-True ($after.Gen -eq $before.Gen) ($ctx + " generation unchanged")
        foreach ($p in @($before.Hashes.Keys)) {
            Assert-True ($after.Hashes[$p] -eq $before.Hashes[$p]) ($ctx + " hash unchanged: " + [IO.Path]::GetFileName($p))
        }
    }

    $localAppGw024 = Join-Path $env:LOCALAPPDATA "LiteGatewayForCodex\gateway\abc123\swopway-gateway.exe"
    $script:liteGatewayLaunchSpec = @{ Exe = $localAppGw024; Args = @("--state-dir", (Get-LiteGatewayDir), "--port", "4200"); WorkDir = (Split-Path $localAppGw024 -Parent); Kind = "packaged" }
    $meSid024 = Get-LiteGatewayCurrentUserSid
    $script:gw024 = @{
        ListenPids = @(9123)
        PortFree = $false
        ProcExists = $true
        ProcName = "notepad"
        ProcTicks = "777"
        ProcExe = "C:\Windows\System32\notepad.exe"
        ProcSid = $meSid024
        PipeOk = $false
        PipeVer = "0.2.0"
        PipeInst = "inst-024"
        PipeGen = 1
        PipePreflight = $false
        Ready = $true
        CtrlCalls = 0
        StopCalls = 0
        StartCalls = 0
        StopOk = $true
        FreezeCalls = 0
        UnfreezeCalls = 0
        FailFreeze = $false
        FailCoordAct = $false
        FrozenSlugs = @()
    }
    $install024Hooks = {
        param($extra)
        $base = @{
            GatewayListeningPids = { param($p) return @($script:gw024.ListenPids) }
            GatewayPortFree = { return [bool]$script:gw024.PortFree }
            GatewayProcessInfo = {
                param($procId)
                return @{ Exists = [bool]$script:gw024.ProcExists; Pid = $procId; ProcessName = [string]$script:gw024.ProcName; StartTicks = [string]$script:gw024.ProcTicks; ExePath = [string]$script:gw024.ProcExe; UserSid = [string]$script:gw024.ProcSid; Process = $null }
            }
            GatewayPipeHandshake = {
                param($pipe)
                if (-not $script:gw024.PipeOk) { return @{ Ok = $false; Error = "denied" } }
                return @{ Ok = $true; Error = ""; Pid = [int]$script:gw024.ListenPids[0]; StartTicks = [string]$script:gw024.ProcTicks; ExePath = [string]$script:gw024.ProcExe; UserSid = [string]$script:gw024.ProcSid; Version = [string]$script:gw024.PipeVer; InstanceId = [string]$script:gw024.PipeInst; Generation = [int]$script:gw024.PipeGen; Port = 4200; Ready = [bool]$script:gw024.Ready; Preflight = [bool]$script:gw024.PipePreflight }
            }
            GatewayHealth = {
                if (-not [bool]$script:gw024.Ready -or [bool]$script:gw024.PipePreflight) {
                    return @{ Ok = $false; Status = 200; Error = "not_ready" }
                }
                return @{ Ok = $true; Status = 200; InstanceId = [string]$script:gw024.PipeInst; Generation = [int]$script:gw024.PipeGen; ModelCount = 3; Error = "" }
            }
            StartGateway = {
                $script:gw024.StartCalls++
                $script:gw024.ListenPids = @(9124)
                $script:gw024.PortFree = $false
                $script:gw024.ProcName = "lite-gateway"
                $script:gw024.ProcTicks = "888"
                $script:gw024.ProcExe = $localAppGw024
                $script:gw024.PipeOk = $true
                $script:gw024.PipeVer = "0.2.0"
                $script:gw024.PipePreflight = $false
                $script:gw024.Ready = $true
                $script:gw024.PipeGen = [int](Get-LiteGatewayCurrentGeneration)
                $script:gw024.FrozenSlugs = @()
                Write-Utf8 (Get-LiteGatewayRuntimePath) (ConvertTo-JsonPrettyText ([ordered]@{ pid = 9124; startTicks = "888"; exePath = $localAppGw024; userSid = $meSid024; version = "0.2.0"; instanceId = [string]$script:gw024.PipeInst; generation = [int]$script:gw024.PipeGen; port = 4200; pipeName = "p024"; ready = $true }))
                return @{ Ok = $true; Started = $true; Adopted = $false; Pid = 9124; InstanceId = [string]$script:gw024.PipeInst; Generation = [int]$script:gw024.PipeGen; Error = "" }
            }
            StopGateway = {
                $script:gw024.StopCalls++
                if (-not [bool]$script:gw024.StopOk) { return @{ Ok = $false; Stopped = $false; Error = "inflight_requests" } }
                $script:gw024.ListenPids = @()
                $script:gw024.PortFree = $true
                $script:gw024.PipeOk = $false
                return @{ Ok = $true; Stopped = $true; Error = "" }
            }
            GatewayControl = {
                param($path, $method, $body)
                $script:gw024.CtrlCalls++
                if ($path -eq "status") {
                    return @{ Ok = $true; Status = 200; Body = ""; Json = [pscustomobject]@{ instanceId = [string]$script:gw024.PipeInst; generation = [int]$script:gw024.PipeGen; ready = [bool]$script:gw024.Ready; preflight = [bool]$script:gw024.PipePreflight; frozenCount = @($script:gw024.FrozenSlugs).Count; activeRequests = 0 }; Error = "" }
                }
                if ($path -eq "preflight") {
                    return @{ Ok = $true; Status = 200; Body = ""; Json = [pscustomobject]@{ ok = $true; generation = [int]$body.generation }; Error = "" }
                }
                if ($path -eq "activate") {
                    if ([bool]$script:gw024.FailCoordAct) { return @{ Ok = $false; Status = 500; Body = ""; Json = $null; Error = "injected_activate_fail" } }
                    $script:gw024.PipePreflight = $false
                    $script:gw024.Ready = $true
                    $script:gw024.PipeGen = [int]$body.generation
                    $script:gw024.FrozenSlugs = @()
                    return @{ Ok = $true; Status = 200; Body = ""; Json = [pscustomobject]@{ ok = $true; generation = [int]$body.generation }; Error = "" }
                }
                if ($path -eq "freeze") {
                    if ([bool]$body.frozen) {
                        $script:gw024.FreezeCalls++
                        if ([bool]$script:gw024.FailFreeze) { return @{ Ok = $false; Status = 500; Body = ""; Json = $null; Error = "injected_freeze_fail" } }
                        $script:gw024.FrozenSlugs = @($body.slugs)
                    } else {
                        $script:gw024.UnfreezeCalls++
                        $script:gw024.FrozenSlugs = @()
                    }
                    return @{ Ok = $true; Status = 200; Body = ""; Json = [pscustomobject]@{ ok = $true; frozenCount = @($script:gw024.FrozenSlugs).Count }; Error = "" }
                }
                return @{ Ok = $false; Status = 500; Body = ""; Json = $null; Error = "unsupported" }
            }
        }
        if ($extra) {
            foreach ($k in @($extra.Keys)) { $base[$k] = $extra[$k] }
        }
        $script:testHooks = $base
    }

    & $install024Hooks $null
    # Missing runtime identity must block all three normal settings saves before Codex is stopped.
    Assert-True (Test-TopLevelValue (Read-Text $script:cfg) "model" "deepseek-flash") "025 uses DeepSeek as the active API model"
    $script:test.Running = $true
    $snapUnk = & $snapFormal
    foreach ($change in @("revoke", "rebind", "delete")) {
        $session = New-NativeSettingsSession "swopway"
        $draft = @($session.Payload.rows)
        $deepseek = @($draft | Where-Object { $_.provider -eq "deepseek" })[0]
        if ($change -eq "revoke") { $deepseek.keyMode = "clear" }
        if ($change -eq "rebind") {
            $deepseek.baseUrl = "https://api.deepseek.com/v2"
            $deepseek.keyMode = "replace"
            $deepseek.key = "sk-ds-v2"
        }
        if ($change -eq "delete") { $draft = @($draft | Where-Object { $_.provider -ne "deepseek" }) }
        $draftBefore = ConvertTo-JsonPrettyText $draft
        $resUnknown = Invoke-NativeSettingsSave $session $draft
        Assert-True (-not $resUnknown.ok -and -not $resUnknown.close) ("unknown listener retains native draft: " + $change)
        Assert-True ($resUnknown.message.Contains((Chars @(0x8EAB, 0x4EFD, 0x4E0D, 0x660E)))) ("identity error: " + $change + ": " + $resUnknown.message)
        Assert-True ((ConvertTo-JsonPrettyText $draft) -ceq $draftBefore) ("native draft unchanged: " + $change)
        Assert-True ($script:test.Running -and $script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) ("Codex untouched: " + $change)
        Assert-True ($script:gw024.CtrlCalls -eq 0 -and $script:gw024.StopCalls -eq 0) ("unknown listener untouched: " + $change)
        & $assertUnchanged $snapUnk ("unknown-listener-" + $change)
        if ($change -eq "revoke") { $revokeSession = $session; $revokeDraft = $draft }
        if ($change -eq "rebind") { $rebindSession = $session; $rebindDraft = $draft }
    }

    # Reject an impossible API fallback before shutting down a running client.
    $noRouteSession = New-NativeSettingsSession "swopway"
    $noRouteDraft = @($noRouteSession.Payload.rows)
    foreach ($d in $noRouteDraft) { if (-not $d.builtin) { $d.keyMode = "clear" } }
    $noRoute = Invoke-NativeSettingsSave $noRouteSession $noRouteDraft
    Assert-True (-not $noRoute.ok -and -not $noRoute.close -and $noRoute.message.Contains((Chars @(0x81F3, 0x5C11)))) ("no fallback is rejected: " + $noRoute.message)
    Assert-True ($script:test.Running -and $script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "no fallback leaves Codex running"
    & $assertUnchanged $snapUnk "no-available-fallback"

    # Identity can become unverifiable during shutdown. The commit guard still wins,
    # and the failed recovery uses the production start gate and reports the reason.
    $script:gw024.ProcName = "lite-gateway"
    $script:gw024.ProcExe = $localAppGw024
    $script:gw024.PipeOk = $true
    $script:gw024.PipeGen = [int](Get-LiteGatewayCurrentGeneration)
    Write-Utf8 (Get-LiteGatewayRuntimePath) (ConvertTo-JsonPrettyText ([ordered]@{ pid = 9123; startTicks = "777"; exePath = $localAppGw024; userSid = $meSid024; version = "0.2.0"; instanceId = "inst-024"; generation = [int]$script:gw024.PipeGen; port = 4200; pipeName = "p024"; ready = $true }))
    Assert-True ((Test-LiteGatewayOwnership).State -eq "Owned") "identity is verified before client stop"
    $script:test.OnStop = { $script:gw024.PipeOk = $false }
    $script:test.VerifyGatewayBeforeStart = $true
    $race = Invoke-NativeSettingsSave $revokeSession $revokeDraft
    $notRestored = "Codex " + (Chars @(0x672A, 0x6062, 0x590D))
    $identityUnverified = Chars @(0x7F51, 0x5173, 0x8EAB, 0x4EFD, 0x65E0, 0x6CD5, 0x6838, 0x9A8C)
    Assert-True (-not $race.ok -and -not $race.close -and $race.message.Contains($notRestored) -and $race.message.Contains($identityUnverified)) ("race reports failed restart and its cause: " + $race.message)
    Assert-True (-not $script:test.Running -and $script:test.StopCalls -eq 1 -and $script:test.StartCalls -eq 1) "race stops once and attempts one guarded recovery"
    Assert-True ($script:gw024.CtrlCalls -eq 0 -and $script:gw024.StopCalls -eq 0) "race sends no HTTP control or stop to unverifiable listener"
    Assert-True (@($script:logLines | Where-Object { $_.StartsWith("[warn]") -and $_.Contains($identityUnverified) }).Count -eq 1) "restart cause logged once"
    & $assertUnchanged $snapUnk "post-stop-identity-race"
    $script:test.OnStop = $null
    $script:test.VerifyGatewayBeforeStart = $false

    # Reuse a previously rejected draft once identity is restored.
    $script:gw024.PipeOk = $true
    $script:test.Running = $true
    $retry = Invoke-NativeSettingsSave $rebindSession $rebindDraft
    Assert-True ($retry.ok -and $retry.close -and $retry.code -eq "restarted") ("native retry commits and restarts: " + $retry.message)
    Assert-True ($script:test.Running -and $script:test.StopCalls -eq 2 -and $script:test.StartCalls -eq 2) "retry performs exactly one stop and start"
    Assert-True ((Read-LiteGatewaySecureStore).Credentials["deepseek"].BaseUrl -ceq "https://api.deepseek.com/v2") "retry updates the protected binding"
    $script:gw024.PipeOk = $false
    $script:test.Running = $false

    # Official ChatGPT switch remains independent even when port 4200 is UnknownOrOccupied
    $resOffUnk = Switch-LiteGatewayMode "official"
    Assert-True ([string]$resOffUnk.Outcome -eq "Applied") "official switch remains available under UnknownOrOccupied"
    $script:gw024.ListenPids = @()
    $script:gw024.PortFree = $true
    $resBackApi = Switch-LiteGatewayMode "api"
    Assert-True ([string]$resBackApi.Outcome -eq "Applied") "switch back to api mode succeeds when port free"

    # 2) OldVersion verified via pipe: failed stop aborts cleanly; successful stop commits and restarts new version
    $script:gw024.ListenPids = @(9123)
    $script:gw024.PortFree = $false
    $script:gw024.ProcName = "lite-gateway"
    $script:gw024.ProcTicks = "777"
    $script:gw024.ProcExe = $localAppGw024
    $script:gw024.PipeOk = $true
    $script:gw024.PipeVer = "0.1.0"
    $script:gw024.PipeGen = [int](Get-LiteGatewayCurrentGeneration)
    $script:gw024.StopOk = $false
    $script:gw024.StopCalls = 0
    $script:gw024.StartCalls = 0
    Write-Utf8 (Get-LiteGatewayRuntimePath) (ConvertTo-JsonPrettyText ([ordered]@{ pid = 9123; startTicks = "777"; exePath = $localAppGw024; userSid = $meSid024; version = "0.1.0"; instanceId = "inst-024"; generation = [int]$script:gw024.PipeGen; port = 4200; pipeName = "p024"; ready = $true }))
    $snapOld = & $snapFormal
    $stOldFail = New-SettingsState
    (Find-Row $stOldFail.Rows "deepseek")["Token"] = ""
    (Find-Row $stOldFail.Rows "deepseek")["TokenCleared"] = $true
    $null = Assert-Throws { Save-ProviderSetup $stOldFail.Rows $stOldFail.OldRows $stOldFail.Baseline } "old version stop failure aborts before commit"
    & $assertUnchanged $snapOld "old-version-stop-fail"

    $script:gw024.StopOk = $true
    $resOldOk = Save-ProviderSetup $stOldFail.Rows $stOldFail.OldRows $stOldFail.Baseline
    Assert-True ([string]$resOldOk.GatewayError -eq "") "old version coordinated stop + commit + restart succeeds"
    Assert-True ($script:gw024.StopCalls -ge 1 -and $script:gw024.StartCalls -eq 1) "old version stopped and new version started"
    $storeAfterOld = Read-LiteGatewaySecureStore
    Assert-True (-not $storeAfterOld.Credentials.ContainsKey("deepseek")) "revoked deepseek credential removed after old version coordination"

    # 3) Confirmed offline (NotRunning): rebind succeeds offline
    $script:gw024.ListenPids = @()
    $script:gw024.PortFree = $true
    $script:gw024.PipeOk = $false
    $stOffRebind = New-SettingsState
    $glmOff = Find-Row $stOffRebind.Rows "glm"
    $glmOff["BaseUrl"] = "https://open.bigmodel.cn/api/v2"
    $glmOff["Token"] = "sk-glm-v2"
    $glmOff["TokenReplaced"] = $true
    $resOffRebind = Save-ProviderSetup $stOffRebind.Rows $stOffRebind.OldRows $stOffRebind.Baseline
    Assert-True ([string]$resOffRebind.GatewayError -eq "") "confirmed offline rebind succeeds"
    $storeAfterOff = Read-LiteGatewaySecureStore
    Assert-True ([string]$storeAfterOff.Credentials["glm"].BaseUrl -ceq "https://open.bigmodel.cn/api/v2") "offline rebind updates baseUrl"
    Assert-True ([string]$storeAfterOff.Credentials["glm"].Token -ceq "sk-glm-v2") "offline rebind updates token"

    # 4) Owned pre-commit freeze failure, clean rollback unfreeze, writeBlocked no-unfreeze, and GenerationMismatch
    $script:gw024.ListenPids = @(9124)
    $script:gw024.PortFree = $false
    $script:gw024.ProcName = "lite-gateway"
    $script:gw024.ProcTicks = "888"
    $script:gw024.ProcExe = $localAppGw024
    $script:gw024.PipeOk = $true
    $script:gw024.PipeVer = "0.2.0"
    $script:gw024.PipeGen = [int](Get-LiteGatewayCurrentGeneration)
    $script:gw024.Ready = $true
    $script:gw024.PipePreflight = $false
    $script:gw024.FrozenSlugs = @()
    Write-Utf8 (Get-LiteGatewayRuntimePath) (ConvertTo-JsonPrettyText ([ordered]@{ pid = 9124; startTicks = "888"; exePath = $localAppGw024; userSid = $meSid024; version = "0.2.0"; instanceId = "inst-024"; generation = [int]$script:gw024.PipeGen; port = 4200; pipeName = "p024"; ready = $true }))

    $snapOwned = & $snapFormal
    $script:gw024.FailFreeze = $true
    $stFzFail = New-SettingsState
    (Find-Row $stFzFail.Rows "minimax")["Token"] = ""
    (Find-Row $stFzFail.Rows "minimax")["TokenCleared"] = $true
    $null = Assert-Throws { Save-ProviderSetup $stFzFail.Rows $stFzFail.OldRows $stFzFail.Baseline } "freeze failure aborts before commit"
    & $assertUnchanged $snapOwned "freeze-failure"
    $script:gw024.FailFreeze = $false

    # Clean commit failure rolls back first, then unfreezes
    & $install024Hooks @{ FailCommitKind = "pointer" }
    $script:gw024.UnfreezeCalls = 0
    $stCleanRb = New-SettingsState
    (Find-Row $stCleanRb.Rows "minimax")["Token"] = ""
    (Find-Row $stCleanRb.Rows "minimax")["TokenCleared"] = $true
    $null = Assert-Throws { Save-ProviderSetup $stCleanRb.Rows $stCleanRb.OldRows $stCleanRb.Baseline } "clean commit failure rolls back"
    Assert-True ($script:gw024.UnfreezeCalls -eq 1 -and $script:gw024.FrozenSlugs.Count -eq 0) "clean rollback completes and unfreezes original routes"
    & $assertUnchanged $snapOwned "clean-rollback-unfreeze"

    # Rollback cleanup failure (writeBlocked) must NOT unfreeze
    & $install024Hooks @{ FailCommitKind = "pointer"; FailJournalDelete = $true; FailJournalDeletePhase = "rollback" }
    $script:gw024.UnfreezeCalls = 0
    $stBlockedRb = New-SettingsState
    (Find-Row $stBlockedRb.Rows "minimax")["Token"] = ""
    (Find-Row $stBlockedRb.Rows "minimax")["TokenCleared"] = $true
    $null = Assert-Throws { Save-ProviderSetup $stBlockedRb.Rows $stBlockedRb.OldRows $stBlockedRb.Baseline } "rollback cleanup failure blocks writes"
    Assert-True ($script:writeBlocked) "writeBlocked set when rollback cleanup fails"
    Assert-True ($script:gw024.UnfreezeCalls -eq 0 -and ($script:gw024.FrozenSlugs -contains "MiniMax-M4")) "incomplete rollback does NOT unfreeze affected routes"
    $script:testHooks = $null
    $rec024 = Invoke-PendingRecovery $false
    Assert-True ([bool]$rec024.Recovered -and -not $script:writeBlocked) "pending recovery clears writeBlocked"

    # Retry after recovery succeeds and activates new generation (minimax revoked, glm still works)
    & $install024Hooks $null
    $stRetry = New-SettingsState
    (Find-Row $stRetry.Rows "minimax")["Token"] = ""
    (Find-Row $stRetry.Rows "minimax")["TokenCleared"] = $true
    $resRetry = Save-ProviderSetup $stRetry.Rows $stRetry.OldRows $stRetry.Baseline
    Assert-True ([string]$resRetry.GatewayError -eq "") "retry after recovery succeeds"
    Assert-True ($script:gw024.FrozenSlugs.Count -eq 0 -and $script:gw024.PipeGen -eq [int](Get-LiteGatewayCurrentGeneration)) "gateway active at new generation with no leftover freezes"
    $storeFinal024 = Read-LiteGatewaySecureStore
    Assert-True (-not $storeFinal024.Credentials.ContainsKey("minimax")) "minimax credential revoked"

    # GenerationMismatch: live gateway on older generation coordinates before freezing and committing next generation
    $diskGenBeforeMis = [int](Get-LiteGatewayCurrentGeneration)
    $script:gw024.PipeGen = 1
    $stMis = New-SettingsState
    $glmMis = Find-Row $stMis.Rows "glm"
    $glmMis["Token"] = "sk-glm-v3"
    $glmMis["TokenReplaced"] = $true
    $resMis = Save-ProviderSetup $stMis.Rows $stMis.OldRows $stMis.Baseline
    Assert-True ([string]$resMis.GatewayError -eq "") "generation mismatch coordinates and saves next generation"
    Assert-True ($script:gw024.PipeGen -eq [int](Get-LiteGatewayCurrentGeneration) -and $script:gw024.PipeGen -gt $diskGenBeforeMis) "gateway advances from mismatched generation to new generation"
    $script:liteGatewayLaunchSpec = $null
    $script:testHooks = $null

    # ---- 024 P1: crash recovery scenarios A (preflight) & B (frozen) ----
    $fx = Initialize-Case "T17-024-crash-recovery-scenarios"
    $script:gwStub = [hashtable]::Synchronized(@{ Running = $true; Preflight = $false; Ready = $true; Generation = 1; FrozenSlugs = @(); Started = 0; Stopped = 0; Activations = 0 })
    $script:testHooks = @{
        GatewayRuntime = {
            if ($script:gwStub.Running) {
                return @{ Exists = $true; Valid = $true; Pid = 5151; StartTicks = "2"; ExePath = "C:\gw\swopway-gateway.exe"; UserSid = "S-1-5-test"; Version = "0.2.0"; InstanceId = "inst-rec"; Generation = [int]$script:gwStub.Generation; Port = 4200; PipeName = "pipe-rec"; Preflight = [bool]$script:gwStub.Preflight; Ready = $true; Process = $null }
            }
            return @{ Exists = $false; Valid = $false; Pid = 0; StartTicks = ""; ExePath = ""; UserSid = ""; Version = ""; InstanceId = ""; Generation = 0; Port = 0; PipeName = ""; Preflight = $false; Ready = $false; Process = $null }
        }
        GatewayHealth = {
            if (-not [bool]$script:gwStub.Running -or [bool]$script:gwStub.Preflight -or -not [bool]$script:gwStub.Ready) {
                return @{ Ok = $false; Status = 200; Error = "not_ready" }
            }
            return @{ Ok = $true; Status = 200; InstanceId = "inst-rec"; Generation = [int]$script:gwStub.Generation; ModelCount = 3; Error = "" }
        }
        StartGateway = {
            $script:gwStub.Running = $true
            $script:gwStub.Preflight = $false
            $script:gwStub.Ready = $true
            $script:gwStub.Generation = [int](Get-LiteGatewayCurrentGeneration)
            $script:gwStub.FrozenSlugs = @()
            $script:gwStub.Started++
            return @{ Ok = $true; Started = $true; Adopted = $false; Pid = 5151; InstanceId = "inst-rec"; Generation = [int]$script:gwStub.Generation; Error = "" }
        }
        StopGateway = {
            $script:gwStub.Running = $false
            $script:gwStub.Stopped++
            return @{ Ok = $true; Stopped = $true; Error = "" }
        }
        GatewayControl = {
            param($path, $method, $body)
            if ($path -eq "status") {
                return @{ Ok = $true; Status = 200; Body = ""; Json = [pscustomobject]@{ instanceId = "inst-rec"; generation = [int]$script:gwStub.Generation; ready = [bool]$script:gwStub.Ready; preflight = [bool]$script:gwStub.Preflight; frozenCount = @($script:gwStub.FrozenSlugs).Count; activeRequests = 0 }; Error = "" }
            }
            if ($path -eq "preflight") {
                return @{ Ok = $true; Status = 200; Body = ""; Json = [pscustomobject]@{ ok = $true; generation = [int]$body.generation }; Error = "" }
            }
            if ($path -eq "activate") {
                $script:gwStub.Activations++
                $script:gwStub.Preflight = $false
                $script:gwStub.Ready = $true
                $script:gwStub.Generation = [int]$body.generation
                $script:gwStub.FrozenSlugs = @()
                return @{ Ok = $true; Status = 200; Body = ""; Json = [pscustomobject]@{ ok = $true; generation = [int]$body.generation }; Error = "" }
            }
            if ($path -eq "freeze") {
                if ([bool]$body.frozen) { $script:gwStub.FrozenSlugs = @($body.slugs) } else { $script:gwStub.FrozenSlugs = @() }
                return @{ Ok = $true; Status = 200; Body = ""; Json = [pscustomobject]@{ ok = $true; frozenCount = @($script:gwStub.FrozenSlugs).Count }; Error = "" }
            }
            return @{ Ok = $false; Status = 500; Body = ""; Json = $null; Error = "unsupported" }
        }
    }

    # First-migration pre-commit crash: official mode without formal store cleans up verified preflight orphan
    $script:gwStub.Running = $true
    $script:gwStub.Preflight = $true
    $script:gwStub.Ready = $false
    $script:gwStub.Generation = 0
    $ownFirst = Test-LiteGatewayOwnership
    Assert-True ($ownFirst.State -eq "Preflight") "preflight state is distinguished from Owned"
    $initPreOrphan = Initialize-LiteGatewayAtStartup
    Assert-True (-not $script:gwStub.Running -and $script:gwStub.Stopped -eq 1) "startup cleans up pre-commit preflight orphan when in official mode"

    # Enter formal API mode
    $script:test.Running = $false
    $resApiRec = Switch-LiteGatewayMode "api"
    Assert-True ([string]$resApiRec.Outcome -eq "Applied") "enter api mode for crash recovery scenarios"
    $committedGen = [int](Get-LiteGatewayCurrentGeneration)

    # Missing, locked or ambiguous config must not stop, activate or unfreeze the running gateway.
    $configOriginal = Read-Text $script:cfg
    $gatewayStops = $script:gwStub.Stopped
    $gatewayStarts = $script:gwStub.Started
    $gatewayActivations = $script:gwStub.Activations
    $script:gwStub.FrozenSlugs = @("deepseek-flash")
    $cfgHoldPath = Join-Path $fx.Dir "config.saved"
    Move-Item -LiteralPath $script:cfg -Destination $cfgHoldPath
    try { $missingConfig = Initialize-LiteGatewayAtStartup }
    finally { Move-Item -LiteralPath $cfgHoldPath -Destination $script:cfg }
    $configLock = [IO.File]::Open($script:cfg, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
    try { $lockedConfig = Initialize-LiteGatewayAtStartup }
    finally { $configLock.Dispose() }
    Write-Utf8 $script:cfg ('model_provider = "openai"' + "`r`n" + $configOriginal)
    try { $ambiguousConfig = Initialize-LiteGatewayAtStartup }
    finally { Write-Utf8 $script:cfg $configOriginal }
    foreach ($startupResult in @($missingConfig, $lockedConfig, $ambiguousConfig)) {
        Assert-True ($startupResult -and -not $startupResult.Ok -and $startupResult.Error.Contains("config.toml")) "unknown mode reaches startup warning"
    }
    Assert-True ($script:liteGatewayOffline -and $script:liteGatewayOfflineReason) "startup exposes retryable error to the tray"
    Assert-True ($script:gwStub.Running -and $script:gwStub.Stopped -eq $gatewayStops -and $script:gwStub.Started -eq $gatewayStarts) "unreadable config preserves the running gateway"
    Assert-True ($script:gwStub.Activations -eq $gatewayActivations -and $script:gwStub.FrozenSlugs.Count -eq 1) "unreadable config preserves frozen routes"
    $readableConfig = Initialize-LiteGatewayAtStartup
    Assert-True ($readableConfig.Ok -and $readableConfig.Adopted -and $readableConfig.Pid -eq 5151) "readable config adopts the original gateway PID"
    Assert-True ($script:gwStub.Stopped -eq $gatewayStops -and $script:gwStub.Started -eq $gatewayStarts -and $script:gwStub.FrozenSlugs.Count -eq 0) "verified recovery unfreezes without process replacement"

    # Scenario A: formal files committed, tray crashed before activate -> gateway still Preflight, gen=0, ready=false
    $script:gwStub.Running = $true
    $script:gwStub.Preflight = $true
    $script:gwStub.Ready = $false
    $script:gwStub.Generation = 0
    $script:gwStub.Activations = 0
    $script:gwStub.Started = 0
    $snapScenA = Get-MenuSnapshot
    Assert-True (-not [bool]$snapScenA.GatewayOnline) "menu reports offline when gateway is stuck in preflight"
    $apiEntryA = @($snapScenA.ModeItems | Where-Object { [string]$_.ModeId -eq "api" })[0]
    Assert-True ([bool]$apiEntryA.Enabled) "menu keeps API mode clickable for preflight recovery"

    $initA = Initialize-LiteGatewayAtStartup
    Assert-True ([bool]$initA.Ok -and [int]$initA.Generation -eq $committedGen -and -not [bool]$script:gwStub.Preflight -and [bool]$script:gwStub.Ready) "startup activates committed generation on preflight gateway"
    Assert-True ($script:gwStub.Started -eq 0 -and $script:gwStub.Activations -eq 1) "startup adopts and activates without restarting gateway"
    # Repeat recovery is idempotent
    $initARepeat = Initialize-LiteGatewayAtStartup
    Assert-True ([bool]$initARepeat.Ok -and $script:gwStub.Activations -eq 1 -and $script:gwStub.Started -eq 0) "repeated startup recovery is idempotent"

    # Menu re-select recovery for Scenario A
    $script:gwStub.Preflight = $true
    $script:gwStub.Ready = $false
    $script:gwStub.Generation = 0
    $script:test.Running = $true
    $script:test.StopCalls = 0
    $script:test.StartCalls = 0
    Set-TestTrayIcon
    Set-Model "mode:api"
    Assert-True (Pump-SwitchJobForTest 15000) "menu recovery for Scenario A completes"
    Assert-True (-not [bool]$script:gwStub.Preflight -and [bool]$script:gwStub.Ready -and [int]$script:gwStub.Generation -eq $committedGen) "menu recovery activates preflight gateway"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "menu recovery for Scenario A never restarts Codex"
    $snapScenAAfter = Get-MenuSnapshot
    Assert-True ([bool]$snapScenAAfter.GatewayOnline) "menu reports online after Scenario A recovery"

    # Scenario B: freeze before commit + tray crash (rolled back on disk, gateway still has frozenCount > 0 while /health ready=true)
    $script:gwStub.FrozenSlugs = @("deepseek-flash")
    $snapScenB = Get-MenuSnapshot
    Assert-True (-not [bool]$snapScenB.GatewayOnline) "menu detects frozen routes even when /health is ready"

    # Pending journal / writeBlocked prevents clearing freeze
    Write-Utf8 $script:pendingFile "{}"
    $script:writeBlocked = $true
    $script:writeBlockedReason = "pending test"
    $initBBlocked = Initialize-LiteGatewayAtStartup
    Assert-True (($null -eq $initBBlocked) -and ($script:gwStub.FrozenSlugs.Count -eq 1)) "startup preserves frozen gateway while writeBlocked"
    $script:writeBlocked = $false
    $script:writeBlockedReason = ""
    Remove-Item -LiteralPath $script:pendingFile -Force

    # Disk/credential inconsistency prevents clearing freeze
    $route1Path = Get-LiteGatewayRoutePath $committedGen
    $route1Orig = Read-Text $route1Path
    $badRoute1 = $route1Orig -replace '"credentialRef":[ \t]*"deepseek"', '"credentialRef": "missing-ref"'
    Write-Utf8 $route1Path $badRoute1
    $initBInconsistent = Initialize-LiteGatewayAtStartup
    Assert-True ((-not [bool]$initBInconsistent.Ok) -and ($script:gwStub.FrozenSlugs.Count -eq 1)) "inconsistent disk route vs secure store blocks clearing freeze"
    Write-Utf8 $route1Path $route1Orig

    # Startup recovery for Scenario B reloads verified generation and clears freeze
    $initB = Initialize-LiteGatewayAtStartup
    Assert-True ([bool]$initB.Ok -and $script:gwStub.FrozenSlugs.Count -eq 0 -and [int]$script:gwStub.Generation -eq $committedGen) "startup recovery clears leftover freeze after verifying disk consistency"

    # Menu re-select recovery for Scenario B
    $script:gwStub.FrozenSlugs = @("deepseek-flash")
    $script:test.StopCalls = 0
    $script:test.StartCalls = 0
    Set-Model "mode:api"
    Assert-True (Pump-SwitchJobForTest 15000) "menu recovery for Scenario B completes"
    Assert-True ($script:gwStub.FrozenSlugs.Count -eq 0 -and [int]$script:gwStub.Generation -eq $committedGen) "menu recovery clears leftover freeze"
    Assert-True ($script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) "menu recovery for Scenario B never restarts Codex"
    $snapScenBAfter = Get-MenuSnapshot
    Assert-True ([bool]$snapScenBAfter.GatewayOnline) "menu reports online after Scenario B recovery"
    $script:testHooks = $null
}

# ================================================================ T18
Run-Case "T18" {
    $gwHooks = {
        $script:gwStub = @{ Running = $false; Started = 0; Stopped = 0; Activations = 0; Preflights = 0; FailActivate = $false; FrozenCalls = 0; LastFrozen = @() }
        $script:testHooks = @{
            GatewayRuntime = {
                if ($script:gwStub.Running) {
                    return @{ Exists = $true; Valid = $true; Pid = 4242; StartTicks = "1"; ExePath = "C:\gw\swopway-gateway.exe"; UserSid = "S-1-5-test"; Version = "0.2.0"; InstanceId = "inst-stub"; Generation = [int](Get-LiteGatewayCurrentGeneration); Port = 4200; PipeName = "pipe-stub"; Preflight = $false; Ready = $true; Process = $null }
                }
                return @{ Exists = $false; Valid = $false; Pid = 0; StartTicks = ""; ExePath = ""; UserSid = ""; Version = ""; InstanceId = ""; Generation = 0; Port = 0; PipeName = ""; Preflight = $false; Ready = $false; Process = $null }
            }
            GatewayHealth = {
                return @{ Ok = $true; Status = 200; InstanceId = "inst-stub"; Generation = [int](Get-LiteGatewayCurrentGeneration); ModelCount = 3; Error = "" }
            }
            StartGateway = {
                $script:gwStub.Running = $true
                $script:gwStub.Started++
                return @{ Ok = $true; Started = $true; Adopted = $false; Pid = 4242; InstanceId = "inst-stub"; Generation = [int](Get-LiteGatewayCurrentGeneration); Error = "" }
            }
            StopGateway = {
                $script:gwStub.Running = $false
                $script:gwStub.Stopped++
                return @{ Ok = $true; Stopped = $true; Error = "" }
            }
            GatewayControl = {
                param($path, $method, $body)
                if ($path -eq "status") {
                    return @{ Ok = $true; Status = 200; Body = ""; Json = [pscustomobject]@{ instanceId = "inst-stub"; generation = [int](Get-LiteGatewayCurrentGeneration); activeRequests = 0; frozenCount = 0 }; Error = "" }
                }
                if ($path -eq "preflight") {
                    $script:gwStub.Preflights++
                    return @{ Ok = $true; Status = 200; Body = ""; Json = [pscustomobject]@{ ok = $true; generation = [int]$body.generation }; Error = "" }
                }
                if ($path -eq "activate") {
                    $script:gwStub.Activations++
                    if ($script:gwStub.FailActivate) { return @{ Ok = $false; Status = 500; Body = ""; Json = $null; Error = "injected_activate_fail" } }
                    return @{ Ok = $true; Status = 200; Body = ""; Json = [pscustomobject]@{ ok = $true; generation = [int]$body.generation }; Error = "" }
                }
                if ($path -eq "freeze") {
                    $script:gwStub.FrozenCalls++
                    if ($body -and $body.slugs) { $script:gwStub.LastFrozen = @($body.slugs) }
                    return @{ Ok = $true; Status = 200; Body = ""; Json = [pscustomobject]@{ ok = $true; frozenCount = @($script:gwStub.LastFrozen).Count }; Error = "" }
                }
                return @{ Ok = $false; Status = 500; Body = ""; Json = $null; Error = "unsupported" }
            }
        }
    }
    $modeLabel = "ChatGPT" + (Chars @(0x8D26, 0x6237, 0x767B, 0x5F55))
    $apiOnlyProviders = {
        $apiRows = @((New-ProviderRows) | Where-Object { -not $_.Builtin })
        Write-Utf8 $script:providersFile (ConvertTo-JsonPrettyText (ConvertTo-ProviderDocument $apiRows))
    }

    # A1: official mode with the legacy models.json override is clickable with a hint;
    # switching removes the override, clears managed original flags, then is current.
    $fx = Initialize-Case "T18-legacy-override"
    & $gwHooks
    $legacyRaw = Get-LiteGatewayQuotedRaw $script:catalog
    $cfgLegacy = (Read-Text $script:cfg).Replace('model_provider = "openai"', 'model_provider = "openai"' + "`r`n" + 'model_catalog_json = ' + $legacyRaw)
    Write-Utf8 $script:cfg $cfgLegacy
    $catHashLegacy = Get-FileHashHex $script:catalog
    $script:ni = [pscustomobject]@{ Text = "" }
    $snapLegacy = Get-MenuSnapshot
    $offLegacy = @($snapLegacy.ModeItems | Where-Object { [string]$_.ModeId -eq "official" })[0]
    Assert-True ([bool]$offLegacy.Enabled -and [bool]$offLegacy.Checked) "legacy override keeps official mode clickable"
    Assert-True (([string]$offLegacy.Reason).Contains("Codex")) "legacy override exposes update hint"
    $script:test.Running = $false
    $resLegacy = Switch-LiteGatewayMode "official"
    Assert-True ([string]$resLegacy.Outcome -eq "Applied") ("legacy override removed by official switch: " + [string]$resLegacy.Reason)
    $cfgLegacyAfter = Read-Text $script:cfg
    Assert-True (-not (Get-LiteGatewayTopLevelAssignment $cfgLegacyAfter "model_catalog_json").Present) "legacy model_catalog_json removed"
    Assert-True (Test-TopLevelValue $cfgLegacyAfter "model_provider" "openai") "official provider kept"
    $mgLegacy = Get-LiteGatewayManagedState
    Assert-True (-not [bool]$mgLegacy.CatalogOriginalPresent -and [string]$mgLegacy.CatalogOriginalRaw -eq "") "managed catalog original flags cleared"
    Assert-True ((Test-Path -LiteralPath $script:catalog) -and (Get-FileHashHex $script:catalog) -eq $catHashLegacy) "legacy models.json on disk untouched"
    $resLegacy2 = Switch-LiteGatewayMode "official"
    Assert-True ([string]$resLegacy2.Outcome -eq "AlreadyCurrent") "official mode after override removal is current"

    # A2: official(with legacy override) -> api -> official roundtrip leaves no override.
    $fx = Initialize-Case "T18-legacy-roundtrip"
    & $gwHooks
    $cfgRt0 = (Read-Text $script:cfg).Replace('model_provider = "openai"', 'model_provider = "openai"' + "`r`n" + 'model_catalog_json = ' + (Get-LiteGatewayQuotedRaw $script:catalog))
    Write-Utf8 $script:cfg $cfgRt0
    $script:test.Running = $false
    $resRtApi = Switch-LiteGatewayMode "api"
    Assert-True ([string]$resRtApi.Outcome -eq "Applied") ("legacy override roundtrip enters api: " + [string]$resRtApi.Reason)
    $mgRt = Get-LiteGatewayManagedState
    Assert-True (-not [bool]$mgRt.CatalogOriginalPresent -and [string]$mgRt.CatalogOriginalRaw -eq "") "api switch normalizes legacy original flags"
    $resRtOff = Switch-LiteGatewayMode "official"
    Assert-True ([string]$resRtOff.Outcome -eq "Applied") ("legacy override roundtrip returns official: " + [string]$resRtOff.Reason)
    $cfgRt1 = Read-Text $script:cfg
    Assert-True (-not (Get-LiteGatewayTopLevelAssignment $cfgRt1 "model_catalog_json").Present) "roundtrip leaves no model_catalog_json"

    # A3: a custom non-legacy catalog path is preserved and stays protected.
    $fx = Initialize-Case "T18-custom-catalog"
    & $gwHooks
    $customRaw = Get-LiteGatewayQuotedRaw "C:\custom\my-catalog.json"
    $cfgCustom = (Read-Text $script:cfg).Replace('model_provider = "openai"', 'model_provider = "openai"' + "`r`n" + 'model_catalog_json = ' + $customRaw)
    Write-Utf8 $script:cfg $cfgCustom
    $script:test.Running = $false
    $resCustomApi = Switch-LiteGatewayMode "api"
    Assert-True ([string]$resCustomApi.Outcome -eq "Applied") "custom catalog switch enters api"
    $mgCustom = Get-LiteGatewayManagedState
    Assert-True ([bool]$mgCustom.CatalogOriginalPresent -and [string]$mgCustom.CatalogOriginalRaw -eq $customRaw) "custom catalog original recorded"
    $cfgCustomApi = Read-Text $script:cfg
    $tamperedCfg = $cfgCustomApi -replace '(?m)^model_catalog_json = .*$', ('model_catalog_json = ' + (Get-LiteGatewayQuotedRaw "C:\external\other.json"))
    $tamperMsg = Assert-Throws { Apply-LiteGatewayOfficialConfig $tamperedCfg "" $mgCustom } "external catalog tampering rejected on official switch"
    Assert-True ($tamperMsg.Length -gt 0) "external catalog tampering explained"
    $resCustomOff = Switch-LiteGatewayMode "official"
    Assert-True ([string]$resCustomOff.Outcome -eq "Applied") "custom catalog switch returns official"
    $cfgCustomOff = Read-Text $script:cfg
    $assignCustom = Get-LiteGatewayTopLevelAssignment $cfgCustomOff "model_catalog_json"
    Assert-True ([bool]$assignCustom.Present -and ([string]$assignCustom.Raw -eq $customRaw)) "custom catalog path restored"

    # A4: migrated managed state whose original raw points at legacy models.json
    # still removes the override instead of restoring the old catalog path.
    $fx = Initialize-Case "T18-legacy-managed-original"
    & $gwHooks
    $legacyRaw4 = Get-LiteGatewayQuotedRaw $script:catalog
    $projRaw4 = Get-LiteGatewayQuotedRaw (Get-LiteGatewayCatalogPath)
    $mgOld4 = Get-LiteGatewayManagedState
    $mgOld4.CatalogOriginalPresent = $true
    $mgOld4.CatalogOriginalRaw = $legacyRaw4
    $mgOld4.CatalogManagedRaw = $projRaw4
    $mgOld4.ProjectionManaged = $true
    Write-Utf8 (Get-LiteGatewayManagedPath) (ConvertTo-LiteGatewayManagedStateText $mgOld4)
    Write-Utf8 $script:cfg ('model_provider = "swopway"' + "`r`n" + 'model = "deepseek-flash"' + "`r`n" + 'model_catalog_json = ' + $projRaw4 + "`r`n")
    Remove-Item -LiteralPath $script:lastModelFile -Force -ErrorAction SilentlyContinue
    $script:test.Running = $false
    $resLegacyMg = Switch-LiteGatewayMode "official"
    Assert-True ([string]$resLegacyMg.Outcome -eq "Applied") ("managed legacy original removed on official switch: " + [string]$resLegacyMg.Reason)
    $cfgLegacyMg = Read-Text $script:cfg
    Assert-True (-not (Get-LiteGatewayTopLevelAssignment $cfgLegacyMg "model_catalog_json").Present) "migrated legacy original is not restored"
    Assert-True (Test-TopLevelValue $cfgLegacyMg "model_provider" "openai") "migrated official provider written"
    $mgLegacyMg = Get-LiteGatewayManagedState
    Assert-True (-not [bool]$mgLegacyMg.CatalogOriginalPresent -and [string]$mgLegacyMg.CatalogOriginalRaw -eq "") "managed flags cleared after migrated switch"

    # B1: no remembered official model removes top-level model; API switch from
    # official without model inserts it normally.
    $fx = Initialize-Case "T18-official-no-history"
    & $gwHooks
    Remove-Item -LiteralPath $script:lastModelFile -Force -ErrorAction SilentlyContinue
    Write-Utf8 $script:cfg ('model_provider = "swopway"' + "`r`n" + 'model = "deepseek-flash"' + "`r`n")
    $script:test.Running = $false
    $resNoHist = Switch-LiteGatewayMode "official"
    Assert-True ([string]$resNoHist.Outcome -eq "Applied") "official switch without history applied"
    $cfgNoHist = Read-Text $script:cfg
    Assert-True (Test-TopLevelValue $cfgNoHist "model_provider" "openai") "official provider written without history"
    Assert-True ((Get-LiteGatewayTopLevelAssignment $cfgNoHist "model").Count -eq 0) "top-level model removed without history"
    Assert-True (-not (Test-Path -LiteralPath $script:lastModelFile)) "empty official model is not recorded"

    $fx = Initialize-Case "T18-official-no-model-to-api"
    & $gwHooks
    $noModelCfg = (New-ConfigText "openai" "gpt-6.3-astra") -replace '(?m)^model = "[^"]*"\r?\n', ''
    Write-Utf8 $script:cfg $noModelCfg
    Remove-Item -LiteralPath $script:catalog -Force
    $script:test.Running = $false
    $resNoModelApi = Switch-LiteGatewayMode "api"
    Assert-True ([string]$resNoModelApi.Outcome -eq "Applied") ("api switch from official without model: " + [string]$resNoModelApi.Reason)
    $cfgNoModelApi = Read-Text $script:cfg
    Assert-True (Test-TopLevelValue $cfgNoModelApi "model_provider" "swopway") "api provider written from no-model official"
    Assert-True (Test-TopLevelValue $cfgNoModelApi "model" "deepseek-flash") "api switch inserts top-level model"
    Assert-True (-not (Test-Path -LiteralPath $script:catalog)) "api switch without models.json never creates it"

    # B2: official model outside legacy models.json is remembered and restored.
    $fx = Initialize-Case "T18-official-new-model"
    & $gwHooks
    & $apiOnlyProviders
    Write-Utf8 $script:cfg (New-ConfigText "openai" "gpt-6.9-auto-test")
    $script:test.Running = $false
    $resNewApi = Switch-LiteGatewayMode "api"
    Assert-True ([string]$resNewApi.Outcome -eq "Applied") "api switch with new official model"
    $lastNew = Get-LastModelsFileObject
    Assert-True ([string]$lastNew["openai"] -eq "gpt-6.9-auto-test") "leaving official remembers new official model"
    $resNewOff = Switch-LiteGatewayMode "official"
    Assert-True ([string]$resNewOff.Outcome -eq "Applied") "official switch restores new official model"
    $cfgNewOff = Read-Text $script:cfg
    Assert-True (Test-TopLevelValue $cfgNewOff "model_provider" "openai") "official provider restored for new model"
    Assert-True (Test-TopLevelValue $cfgNewOff "model" "gpt-6.9-auto-test") "new official model restored exactly"
    Assert-True (-not (Get-LiteGatewayTopLevelAssignment $cfgNewOff "model_catalog_json").Present) "new official model has no catalog override"

    # B3: with models.json deleted, switches and full native settings saves work
    # and project complete template fields.
    $fx = Initialize-Case "T18-no-models-full"
    & $gwHooks
    Remove-Item -LiteralPath $script:catalog -Force
    $script:test.Running = $false
    $resNmApi = Switch-LiteGatewayMode "api"
    Assert-True ([string]$resNmApi.Outcome -eq "Applied") "no-models api switch applied"
    Assert-True (Test-TopLevelValue (Read-Text $script:cfg) "model_provider" "swopway") "no-models api provider"
    Assert-True (Test-Path -LiteralPath (Get-LiteGatewayCatalogPath)) "no-models api projection created"
    $resNmOff = Switch-LiteGatewayMode "official"
    Assert-True ([string]$resNmOff.Outcome -eq "Applied") "no-models official switch applied"
    $cfgNmOff = Read-Text $script:cfg
    Assert-True (Test-TopLevelValue $cfgNmOff "model_provider" "openai") "no-models official provider"
    Assert-True (Test-TopLevelValue $cfgNmOff "model" "gpt-6.3-astra") "no-models official model restored from history"
    Assert-True (-not (Test-Path -LiteralPath $script:catalog)) "models.json stays absent after switches"

    $sessNm = New-NativeSettingsSession "openai"
    Assert-True (@($sessNm.Payload.rows).Count -eq 3) "no-models session has three API rows"
    Assert-True (@($sessNm.Payload.rows | Where-Object { [bool]$_.builtin -or [string]$_.provider -eq "openai" }).Count -eq 0) "no-models session excludes OpenAI"
    Assert-True (@($sessNm.Payload.official).Count -eq 0) "session official list is empty"
    $draftAdd = @($sessNm.Payload.rows) + @([ordered]@{
        rowId = "new-026"; label = "NewAPI"; provider = "newapi"; preset = "newmodel"; builtin = $false
        baseUrl = "https://api.newapi.example/v1"; wireApi = "responses"; keyMode = "replace"; key = "sk-new026"
        models = @(@{ slug = "newmodel"; display = "New Model"; levels = @("low", "high"); default = "high" })
    })
    $saveAdd = Invoke-NativeSettingsSave $sessNm $draftAdd
    Assert-True ([bool]$saveAdd.ok) ("no-models add provider save: " + [string]$saveAdd.message)
    $provAfterAdd = Get-ProviderDocumentState
    Assert-True (@($provAfterAdd.Rows | Where-Object { [string]$_.Provider -eq "newapi" }).Count -eq 1) "new API provider saved"
    Assert-True (@($provAfterAdd.Rows | Where-Object { [bool]$_.Builtin -or [string]$_.Provider -eq "openai" }).Count -eq 0) "saved providers file drops OpenAI row"
    $storeAfterAdd = Read-LiteGatewaySecureStore
    Assert-True ([string]$storeAfterAdd.Credentials["newapi"].Token -eq "sk-new026") "new provider credential migrated to protected store"
    $projAdd = ConvertFrom-JsonSafe (Read-Text (Get-LiteGatewayCatalogPath))
    $entryAdd = @($projAdd["models"] | Where-Object { [string]$_["slug"] -eq "newmodel" })[0]
    Assert-True ($null -ne $entryAdd) "projection includes new provider model"
    Assert-True ([bool]$entryAdd["prefer_websockets"] -eq $false) "projection disables websockets"
    Assert-True (([string]$entryAdd["display_name"] -eq "New Model") -and (@($entryAdd["supported_reasoning_levels"]).Count -eq 2)) "projection model display and levels set"
    Assert-True (($null -ne $entryAdd["model_messages"]) -and ($null -ne $entryAdd["base_instructions"]) -and ($null -ne $entryAdd["context_window"])) "projection carries complete template fields"

    $sessNm2 = New-NativeSettingsSession "openai"
    $draftNm2 = @($sessNm2.Payload.rows)
    $dsNm2 = @($draftNm2 | Where-Object { [string]$_.provider -eq "deepseek" })[0]
    $dsNm2.models = @($dsNm2.models) + @(@{ slug = "deepseek-026"; display = "DeepSeek 026"; levels = @("low", "high"); default = "high" })
    $dsNm2.preset = "deepseek-026"
    $glmNm2 = @($draftNm2 | Where-Object { [string]$_.provider -eq "glm" })[0]
    $glmNm2.label = "BigModel 026"
    $glmNm2.models[0].slug = "glm-5.3-flash-026"
    $glmNm2.preset = "glm-5.3-flash-026"
    $saveNm2 = Invoke-NativeSettingsSave $sessNm2 $draftNm2
    Assert-True ([bool]$saveNm2.ok) ("no-models add/rename model save: " + [string]$saveNm2.message)
    $provAfterNm2 = Get-ProviderDocumentState
    Assert-True (([string](Find-Row $provAfterNm2.Rows "glm").Label -eq "BigModel 026")) "provider label renamed"
    $projNm2 = ConvertFrom-JsonSafe (Read-Text (Get-LiteGatewayCatalogPath))
    $slugsNm2 = @(@($projNm2["models"]) | ForEach-Object { [string]$_["slug"] })
    Assert-True (($slugsNm2 -contains "deepseek-026") -and ($slugsNm2 -contains "glm-5.3-flash-026") -and ($slugsNm2 -notcontains "glm-5.3-flash")) "projection reflects added and renamed model IDs"

    $sessNm3 = New-NativeSettingsSession "openai"
    $draftNm3 = @($sessNm3.Payload.rows)
    $newapiNm3 = @($draftNm3 | Where-Object { [string]$_.provider -eq "newapi" })[0]
    $newapiNm3.keyMode = "clear"
    $newapiNm3.key = ""
    $saveNm3 = Invoke-NativeSettingsSave $sessNm3 $draftNm3
    Assert-True ([bool]$saveNm3.ok) ("no-models revoke credential save: " + [string]$saveNm3.message)
    $storeAfterNm3 = Read-LiteGatewaySecureStore
    Assert-True (-not $storeAfterNm3.Credentials.ContainsKey("newapi")) "revoked provider credential removed from store"
    $projNm3 = ConvertFrom-JsonSafe (Read-Text (Get-LiteGatewayCatalogPath))
    Assert-True (@(@($projNm3["models"]) | Where-Object { [string]$_["slug"] -eq "newmodel" }).Count -eq 0) "uncredentialed model omitted from projection"
    Assert-True (-not (Test-Path -LiteralPath $script:catalog)) "models.json still absent after settings saves"

    # C1: filter legacy OpenAI rows and migrate old credentials without
    # changing the official top-level provider.
    $fx = Initialize-Case "T18-session-filter"
    & $gwHooks
    $beforeCfgFilter = Get-FileHashHex $script:cfg
    $sessFl = New-NativeSettingsSession "openai"
    Assert-True (@($sessFl.Payload.rows).Count -eq 3) "legacy OpenAI row filtered from session"
    Assert-True (@($sessFl.Payload.rows | Where-Object { [bool]$_.builtin -or [string]$_.provider -eq "openai" }).Count -eq 0) "session rows contain no builtin or openai"
    $draftFl = @($sessFl.Payload.rows)
    foreach ($d in $draftFl) { $d.keyMode = "keep"; $d.key = "" }
    $saveFl = Invoke-NativeSettingsSave $sessFl $draftFl
    Assert-True ([bool]$saveFl.ok) ("unmodified filtered save: " + [string]$saveFl.message)
    $docFl = ConvertFrom-JsonSafe (Read-Text $script:providersFile)
    Assert-True (@(@($docFl["providers"]) | Where-Object { [bool]$_["builtin"] -or [string]$_["provider"] -eq "openai" }).Count -eq 0) "providers file drops OpenAI after save"
    $filteredCfg = Read-Text $script:cfg
    $afterCfgFilter = Get-FileHashHex $script:cfg
    Assert-True ($afterCfgFilter -ne $beforeCfgFilter) "first official save migrates old plaintext credentials"
    Assert-True (Test-TopLevelValue $filteredCfg 'model_provider' 'openai') "first filtered save retains official mode"
    Assert-True ($filteredCfg -notmatch 'sk-ds|sk-glm|sk-mm') "filtered save removes provider plaintext"
    Assert-True ([bool](Read-LiteGatewaySecureStore).Valid -and $script:gwStub.Started -eq 0) "filtered save protects credentials without starting gateway"
    $sessFl2 = New-NativeSettingsSession "openai"
    $draftFl2 = @($sessFl2.Payload.rows)
    $dsFl2 = @($draftFl2 | Where-Object { [string]$_.provider -eq "deepseek" })[0]
    $dsFl2.models[0].display = "DeepSeek Flash 026"
    $saveFl2 = Invoke-NativeSettingsSave $sessFl2 $draftFl2
    Assert-True ([bool]$saveFl2.ok) ("modified third-party save: " + [string]$saveFl2.message)
    $docFl2 = ConvertFrom-JsonSafe (Read-Text $script:providersFile)
    Assert-True (@(@($docFl2["providers"]) | Where-Object { [bool]$_["builtin"] -or [string]$_["provider"] -eq "openai" }).Count -eq 0) "providers file still drops OpenAI after display edit"
    Assert-True ((Get-FileHashHex $script:cfg) -eq $afterCfgFilter) "config unchanged by subsequent third-party display edit"

    # C2: saving an empty provider list in official mode writes providers: []
    # and keeps official mode available while API mode is disabled with a reason.
    $fx = Initialize-Case "T18-empty-providers"
    & $gwHooks
    $script:ni = [pscustomobject]@{ Text = "" }
    $sessEmpty = New-NativeSettingsSession "openai"
    $draftEmpty = @()
    $saveEmpty = Invoke-NativeSettingsSave $sessEmpty $draftEmpty
    Assert-True ([bool]$saveEmpty.ok) ("empty provider list save: " + [string]$saveEmpty.message + " " + $(if ($Error.Count) { [string]$Error[0].ScriptStackTrace } else { "" }))
    $docEmpty = ConvertFrom-JsonSafe (Read-Text $script:providersFile)
    Assert-True (@($docEmpty["providers"]).Count -eq 0) "providers file stores empty array"
    $pstateEmpty = Get-ProviderDocumentState
    Assert-True ([string]$pstateEmpty.Status -eq "ok" -and @($pstateEmpty.Rows).Count -eq 0) "empty providers array is valid"
    $snapEmpty = Get-MenuSnapshot
    $offEmpty = @($snapEmpty.ModeItems | Where-Object { [string]$_.ModeId -eq "official" })[0]
    $apiEmpty = @($snapEmpty.ModeItems | Where-Object { [string]$_.ModeId -eq "api" })[0]
    Assert-True ([bool]$offEmpty.Enabled -and [bool]$offEmpty.Checked) "official mode remains available with empty providers"
    Assert-True (-not [bool]$apiEmpty.Enabled -and ([string]$apiEmpty.Reason).Length -gt 0) "api mode disabled with reason when providers empty"
    foreach ($badDoc in @("no-providers", "providers-object", "empty-file")) {
        if ($badDoc -eq "no-providers") { Write-Utf8 $script:providersFile '{"version":1}' }
        elseif ($badDoc -eq "providers-object") { Write-Utf8 $script:providersFile '{"version":1,"providers":{}}' }
        else { Write-Utf8 $script:providersFile "   " }
        $stateBad = Get-ProviderDocumentState
        Assert-True ([string]$stateBad.Status -eq "invalid") ("invalid providers document rejected: " + $badDoc)
    }

    # C3: in API mode a third-party model matching a legacy models.json slug is
    # accepted; openai, lite_gateway and builtin rows are rejected.
    $fx = Initialize-Case "T18-api-duplicate-slug"
    & $gwHooks
    $script:test.Running = $false
    $resSlugApi = Switch-LiteGatewayMode "api"
    Assert-True ([string]$resSlugApi.Outcome -eq "Applied") "duplicate-slug test enters api"
    $catHashSlug = Get-FileHashHex $script:catalog
    $sessDup = New-NativeSettingsSession "swopway"
    $draftDup = @($sessDup.Payload.rows)
    $dsDup = @($draftDup | Where-Object { [string]$_.provider -eq "deepseek" })[0]
    $dsDup.models = @($dsDup.models) + @(@{ slug = "gpt-6.3-astra"; display = "GPT 6.3 Astra API"; levels = @("low", "high"); default = "high" })
    $saveDup = Invoke-NativeSettingsSave $sessDup $draftDup
    Assert-True ([bool]$saveDup.ok) ("third-party slug matching legacy catalog accepted: " + [string]$saveDup.message)
    $projDup = ConvertFrom-JsonSafe (Read-Text (Get-LiteGatewayCatalogPath))
    Assert-True (@(@($projDup["models"]) | Where-Object { [string]$_["slug"] -eq "gpt-6.3-astra" }).Count -eq 1) "accepted slug projected for API mode"
    Assert-True ((Get-FileHashHex $script:catalog) -eq $catHashSlug) "legacy models.json untouched by duplicate-slug save"

    $badRows = @(
        @{ Name = "openai"; Row = [ordered]@{ rowId = "bad-open"; label = "Bad Open"; provider = "openai"; preset = "bad-open-model"; builtin = $false; baseUrl = "https://api.bad.example/v1"; wireApi = "responses"; keyMode = "keep"; key = ""; models = @(@{ slug = "bad-open-model"; display = "Bad"; levels = @("low"); default = "low" }) } },
        @{ Name = "swopway"; Row = [ordered]@{ rowId = "bad-gw"; label = "Bad GW"; provider = "swopway"; preset = "bad-gw-model"; builtin = $false; baseUrl = "https://api.bad.example/v2"; wireApi = "responses"; keyMode = "keep"; key = ""; models = @(@{ slug = "bad-gw-model"; display = "Bad"; levels = @("low"); default = "low" }) } },
        @{ Name = "builtin-row"; Row = [ordered]@{ rowId = "bad-builtin"; label = "Bad Builtin"; provider = "openai"; preset = "bad-builtin-model"; builtin = $true; baseUrl = ""; wireApi = "responses"; keyMode = "keep"; key = ""; models = @(@{ slug = "bad-builtin-model"; display = "Bad"; levels = @("low"); default = "low" }) } }
    )
    foreach ($br in $badRows) {
        $sessBad = New-NativeSettingsSession "swopway"
        $draftBad = @($sessBad.Payload.rows) + @($br.Row)
        $resBad = Invoke-NativeSettingsSave $sessBad $draftBad
        Assert-True (-not [bool]$resBad.ok) ("invalid provider row rejected: " + [string]$br.Name)
        Assert-True (-not [bool]$resBad.close) ("invalid provider row keeps dialog open: " + [string]$br.Name)
    }

    # C4: tooltip in official mode without an OpenAI managed row shows the mode label.
    $fx = Initialize-Case "T18-tooltip-no-openai"
    & $apiOnlyProviders
    $script:ni = [pscustomobject]@{ Text = "" }
    $snapTip = Get-MenuSnapshot
    Assert-True ($script:ni.Text -eq "SwopWay") "tooltip stays fixed app name in official mode"
    $offTip = @($snapTip.ModeItems | Where-Object { [string]$_.ModeId -eq "official" })[0]
    Assert-True ([bool]$offTip.Enabled -and [bool]$offTip.Checked) "official mode enabled without OpenAI row"

    $script:testHooks = $null
    $script:gwStub = $null
}

# ================================================================ T19
Run-Case "T19" {
    # Verify that the real launcher signals a fresh named event before it
    # acquires tray mutexes. Never intercept an already running unified tray.
    $eventName = 'Local\LiteGatewayForAIAgent.ShowSettings'
    $present = $null
    try { $present = [Threading.EventWaitHandle]::OpenExisting($eventName) }
    catch [Threading.WaitHandleCannotBeOpenedException] { }
    if ($present) { $present.Dispose(); throw 'Unified tray already running; wake test blocked.' }
    $created = $false
    $wake = New-Object Threading.EventWaitHandle($false, [Threading.EventResetMode]::AutoReset, $eventName, [ref]$created)
    Assert-True $created 'created isolated wake event'
    $child = $null
    try {
        $exe = Join-Path $projectRoot 'SwopWay.exe'
        Assert-True (Test-Path -LiteralPath $exe) 'built launcher exists'
        $child = Start-Process -FilePath $exe -WindowStyle Hidden -PassThru
        Assert-True ($wake.WaitOne(10000)) 'second launcher signals settings event'
        Assert-True ($child.WaitForExit(10000) -and $child.ExitCode -eq 0) 'signalling launcher exits cleanly'
    } finally {
        if ($child -and -not $child.HasExited) { $child.Kill(); $child.WaitForExit() }
        $wake.Dispose()
    }

    # Verify the source wiring and preserve the existing isolated T01-T18
    # transaction tests. These checks do not claim real dual-process coverage.
    $trayText = [IO.File]::ReadAllText((Join-Path $srcDir 'tray.ps1'))
    foreach ($name in @('Local\SwopWay', 'Local\LiteGatewayThinTray',
                         'Local\ModelProviderSwitchForCodex', 'Local\LiteGatewayForCodex')) {
        Assert-True ($trayText.Contains($name)) ('compatibility mutex declared: ' + $name)
    }
    Assert-True ($trayText -match '(?s)Add_DoubleClick\(\{\s*try\s*\{\s*Open-SettingsWindow') 'double click opens settings'
    $stopClaudeBody = (Get-Command Stop-ClaudeGateway).ScriptBlock
    function Get-ClaudeGatewayIdentity { return @{ State = 'UnknownOrOccupied' } }
    $unknown = & $stopClaudeBody
    Assert-True (-not [bool]$unknown.Ok -and -not [bool]$unknown.Stopped) 'unknown Claude listener is not stopped'

    function Get-MenuSnapshot { return @{ ModeItems = @(@{ ModeId = 'api' }); Items = @() } }
    function Get-ClaudeDesktopModeState { return @{ Mode = 'api'; CanSwitch = $true; Reason = ''; ModeItems = @() } }
    $script:claudeStatus = @{ Status = 'healthy'; Summary = 'fixture'; Running = $true; CanControl = $true }
    $unified = Get-UnifiedMenuSnapshot
    Assert-True (@($unified.ModeItems).Count -eq 1 -and $unified.ClaudeRunning -and $unified.ClaudeSummary -eq 'fixture') 'unified snapshot includes both engines'

    $script:openCount = 0
    $script:gatewayOk = $false
    function Get-LiteGatewayCurrentModeLive { return (Get-LiteGatewayModeApiId) }
    function Sync-LiteGatewayRuntimeState { return @{ Ok = $script:gatewayOk; Error = 'fixture offline' } }
    function Start-Process { $script:openCount++ }
    Open-CodexFromTray
    Assert-True ($script:openCount -eq 0) 'open Codex blocks when gateway offline'
    $script:gatewayOk = $true
    Open-CodexFromTray
    Assert-True ($script:openCount -eq 1) 'open Codex proceeds when gateway ready'

    $script:stopCodexCount = 0
    $script:stopClaudeCount = 0
    function Stop-LiteGatewayService { $script:stopCodexCount++; return @{ Ok = $true } }
    function Stop-ClaudeGateway { $script:stopClaudeCount++; return @{ Ok = $true } }
    function Stop-NativeUi { }
    Add-Type -AssemblyName System.Windows.Forms
    Finalize-ExitTray
    Assert-True ($script:stopCodexCount -eq 1 -and $script:stopClaudeCount -eq 1) 'final exit requests both identity-checked stops'
}

# Only fictional test keys appear here. Verify all three managed bindings and
# their corresponding TOML sections after a formal-mode migration.
function Assert-ManagedCredentialsProtected([string]$text, $store) {
    Assert-True ([bool]$store.Valid) "protected credential store is valid"
    foreach ($item in @(
        @{ Id = 'deepseek'; Token = 'sk-ds' },
        @{ Id = 'glm'; Token = 'sk-glm' },
        @{ Id = 'minimax'; Token = 'sk-mm' }
    )) {
        $id = [string]$item.Id
        $token = [string]$item.Token
        Assert-True ($store.Credentials.ContainsKey($id) -and [string]$store.Credentials[$id].Token -ceq $token) ("managed credential protected: " + $id)
        $vals = Get-ProviderSectionValues $text $id
        Assert-True ($null -ne $vals -and -not [string]$vals.token -and -not $text.Contains($token)) ("managed plaintext removed: " + $id)
    }
}

function Get-TestSectionText([string]$text, [string]$name) {
    $sections = @(Get-ConfigSections $text | Where-Object { $_.Name -ceq $name })
    Assert-True ($sections.Count -eq 1) ("one fixture section: " + $name)
    return $text.Substring($sections[0].Start, $sections[0].End - $sections[0].Start)
}

# ================================================================ T20
Run-Case "T20" {
    # Legacy direct mode can always return to official without creating a store;
    # the following official save migrates the existing managed credentials.
    $fx = Initialize-LegacyCase "T20-legacy-to-official"
    $before = Read-Text $script:cfg
    $beforeTokenLines = @([regex]::Matches($before, '(?m)^[ \t]*experimental_bearer_token[ \t]*=[^\r\n]*') | ForEach-Object { $_.Value })
    $beforeSections = @{}
    foreach ($id in @('deepseek', 'glm', 'minimax')) { $beforeSections[$id] = Get-TestSectionText $before ("model_providers." + $id) }
    Assert-True (-not (Test-Path -LiteralPath (Get-LiteGatewaySecurePath))) "legacy mode starts without secure store"
    $script:policyGatewayStarts = 0
    $script:testHooks = @{
        GatewayRuntime = { return @{ Exists = $false; Valid = $false } }
        GatewayPortFree = { return $true }
        StartGateway = { $script:policyGatewayStarts++; throw "unexpected gateway start" }
        StopGateway = { return @{ Ok = $true; Stopped = $false; Error = "" } }
    }
    $result = Switch-LiteGatewayMode "official"
    $after = Read-Text $script:cfg
    Assert-True ([string]$result.Outcome -eq "Applied") "legacy to official switch succeeds"
    Assert-True (Test-TopLevelValue $after "model_provider" "openai") "switch enters official mode"
    Assert-True (-not (Test-Path -LiteralPath (Get-LiteGatewaySecurePath))) "official switch does not require secure store"
    $afterTokenLines = @([regex]::Matches($after, '(?m)^[ \t]*experimental_bearer_token[ \t]*=[^\r\n]*') | ForEach-Object { $_.Value })
    Assert-True (($beforeTokenLines -join "`n") -ceq ($afterTokenLines -join "`n")) "official switch adds no plaintext token"
    foreach ($id in @('deepseek', 'glm', 'minimax')) {
        Assert-True ((Get-TestSectionText $after ("model_providers." + $id)) -ceq $beforeSections[$id]) ("official switch preserves existing section: " + $id)
    }
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $save = Save-ProviderSetup $rows $old (Get-Baseline)
    $saved = Read-Text $script:cfg
    Assert-True ([bool]$save.ConfigChanged -and [bool]$save.GatewayChanged) "official save performs formal migration"
    Assert-True (Test-TopLevelValue $saved "model_provider" "openai") "official save preserves mode"
    Assert-ManagedCredentialsProtected $saved (Read-LiteGatewaySecureStore)
    Assert-True ($script:policyGatewayStarts -eq 0) "official switch and save do not start gateway"

    # Failure to inspect or stop a gateway must not block the official escape.
    $fx = Initialize-LegacyCase "T20-gateway-unavailable"
    $before = Read-Text $script:cfg
    $script:policyGatewayStarts = 0
    $script:policyGatewayStops = 0
    $script:testHooks = @{
        GatewayRuntime = { throw "fixture gateway unavailable" }
        StartGateway = { $script:policyGatewayStarts++; throw "unexpected gateway start" }
        StopGateway = { $script:policyGatewayStops++; throw "fixture gateway stop failure" }
    }
    $result = Switch-LiteGatewayMode "official"
    $after = Read-Text $script:cfg
    Assert-True ([string]$result.Outcome -eq "Applied" -and (Test-TopLevelValue $after "model_provider" "openai")) "official escape succeeds when gateway is unavailable"
    Assert-True (-not (Test-Path -LiteralPath (Get-LiteGatewaySecurePath)) -and $script:policyGatewayStarts -eq 0 -and $script:policyGatewayStops -eq 1) "gateway failure does not require store or start"
    foreach ($id in @('deepseek', 'glm', 'minimax')) {
        Assert-True ((Get-TestSectionText $after ("model_providers." + $id)) -ceq (Get-TestSectionText $before ("model_providers." + $id))) ("gateway failure preserves existing section: " + $id)
    }
}

# ================================================================ T21
Run-Case "T21" {
    # Official first save protects managed keys and preserves unmanaged text.
    $fx = Initialize-Case "T21-unmanaged-provider"
    $cfgText = Read-Text $script:cfg
    $cfgText += "`r`n[model_providers.unmanaged]`r`nbase_url = `"https://unmanaged.example.test/v1`"`r`nexperimental_bearer_token = `"fixture-unmanaged-token`"`r`ncustom_key = `"preserve`"`r`n[fixture_tail]`r`nmarker = `"keep`"`r`n[model_providers.unmanaged_eof]`r`nbase_url = `"https://eof.example.test/v1`"`r`nexperimental_bearer_token = `"fixture-eof-token`"`r`n"
    Write-Utf8 $script:cfg $cfgText
    $unmanagedBefore = Get-TestSectionText $cfgText 'model_providers.unmanaged'
    $unmanagedEofBefore = Get-TestSectionText $cfgText 'model_providers.unmanaged_eof'
    $rows = New-ProviderRows
    $old = @(ConvertTo-OldRowsSnapshot $rows)
    $script:policyGatewayStarts = 0
    $script:testHooks = @{
        GatewayRuntime = { return @{ Exists = $false; Valid = $false } }
        GatewayPortFree = { return $true }
        StartGateway = { $script:policyGatewayStarts++; throw "unexpected gateway start" }
    }
    $result = Save-ProviderSetup $rows $old (Get-Baseline)
    $after = Read-Text $script:cfg
    $store = Read-LiteGatewaySecureStore
    Assert-True ([bool]$result.ConfigChanged -and [bool]$result.GatewayChanged) "official first save succeeds"
    Assert-True (Test-TopLevelValue $after "model_provider" "openai") "official save preserves mode"
    Assert-ManagedCredentialsProtected $after $store
    Assert-True ((Get-TestSectionText $after 'model_providers.unmanaged') -ceq $unmanagedBefore) "official save preserves unmanaged section exactly"
    Assert-True ((Get-TestSectionText $after 'model_providers.unmanaged_eof') -ceq $unmanagedEofBefore) "official save preserves unmanaged section at EOF exactly"
    Assert-True (-not $store.Credentials.ContainsKey('unmanaged') -and -not $store.Credentials.ContainsKey('unmanaged_eof')) "official save does not claim unmanaged credentials"
    Assert-True ($script:policyGatewayStarts -eq 0) "official save does not start gateway"
}

# ================================================================ T22
Run-Case "T22" {
    # API activation protects managed keys and leaves unmanaged text intact.
    $fx = Initialize-Case "T22-api-unmanaged"
    $cfgText = Read-Text $script:cfg
    $cfgText += "`r`n[model_providers.unmanaged]`r`nbase_url = `"https://unmanaged.example.test/v1`"`r`nexperimental_bearer_token = `"fixture-unmanaged-token`"`r`ncustom_key = `"preserve`"`r`n[fixture_tail]`r`nmarker = `"keep`"`r`n[model_providers.unmanaged_eof]`r`nbase_url = `"https://eof.example.test/v1`"`r`nexperimental_bearer_token = `"fixture-eof-token`"`r`n"
    Write-Utf8 $script:cfg $cfgText
    $unmanagedBefore = Get-TestSectionText $cfgText 'model_providers.unmanaged'
    $unmanagedEofBefore = Get-TestSectionText $cfgText 'model_providers.unmanaged_eof'
    $script:gwStub = @{ Running = $false; Started = 0 }
    $script:testHooks = @{
        GatewayRuntime = {
            if ($script:gwStub.Running) { return @{ Exists=$true; Valid=$true; Pid=4242; StartTicks='1'; InstanceId='inst-stub'; Generation=1; Port=4200; Ready=$true; Process=$null } }
            return @{ Exists=$false; Valid=$false; Pid=0; StartTicks=''; InstanceId=''; Generation=0; Port=0; Ready=$false; Process=$null }
        }
        GatewayHealth = { return @{ Ok=$true; Status=200; InstanceId='inst-stub'; Generation=[int](Get-LiteGatewayCurrentGeneration); ModelCount=3; Error='' } }
        StartGateway = { $script:gwStub.Running=$true; $script:gwStub.Started++; return @{ Ok=$true; Started=$true; Adopted=$false; Pid=4242; InstanceId='inst-stub'; Generation=[int](Get-LiteGatewayCurrentGeneration); Error='' } }
        StopGateway = { $script:gwStub.Running=$false; return @{ Ok=$true; Stopped=$true; Error='' } }
        GatewayControl = { param($path,$method,$body) return @{ Ok=$true; Status=200; Body=''; Json=[pscustomobject]@{ok=$true; generation=[int](Get-LiteGatewayCurrentGeneration); frozenCount=0}; Error='' } }
    }
    $result = Switch-LiteGatewayMode "api"
    $after = Read-Text $script:cfg
    $store = Read-LiteGatewaySecureStore
    Assert-True ([string]$result.Outcome -eq "Applied") "API mode switch succeeds"
    Assert-True (Test-TopLevelValue $after "model_provider" "swopway") "switch enters API mode"
    Assert-ManagedCredentialsProtected $after $store
    Assert-True ((Get-TestSectionText $after 'model_providers.unmanaged') -ceq $unmanagedBefore) "API switch preserves unmanaged section exactly"
    $unmanagedEofAfter = Get-TestSectionText $after 'model_providers.unmanaged_eof'
    Assert-True ($unmanagedEofAfter.StartsWith($unmanagedEofBefore, [StringComparison]::Ordinal)) "API switch preserves unmanaged EOF content"
    $separator = $unmanagedEofAfter.Substring($unmanagedEofBefore.Length)
    Assert-True ($separator -ceq '' -or $separator -ceq "`n" -or $separator -ceq "`r`n") "API switch adds at most one section separator after unmanaged EOF content"
    Assert-True (-not $store.Credentials.ContainsKey('unmanaged') -and -not $store.Credentials.ContainsKey('unmanaged_eof')) "API switch does not claim unmanaged credentials"
    $localToken = [string]$store.LocalToken
    Assert-True ([bool]$localToken) "API store contains local loopback token"
    $gateway = Get-ProviderSectionValues $after 'swopway'
    Assert-True ($null -ne $gateway -and [string]$gateway.token -ceq $localToken -and [string]$gateway.base_url -ceq 'http://127.0.0.1:4200/v1') "gateway section uses loopback token and endpoint"
    Assert-True (([regex]::Matches($after, [regex]::Escape($localToken))).Count -eq 1) "local token appears only once in the gateway section"
    Assert-True (-not $after.Contains([string]$store.ControlToken)) "API config excludes control token"
}

# ================================================================ T23
Run-Case "T23" {
    Add-Type -AssemblyName System.Windows.Forms
    $fixedTooltip = "SwopWay"
    $fx = Initialize-Case "T23-hover"
    Set-TestTrayIcon
    $script:openCodexCalls = 0
    function Open-CodexFromTray { $script:openCodexCalls++ }
    Complete-NativeUiMessage @{ type = "openCodex" }
    Assert-True ($script:openCodexCalls -eq 1) "settings openCodex request reaches Codex opener"
    $snap = Get-MenuSnapshot
    Assert-True ([string]$script:ni.Text -eq $fixedTooltip) "normal snapshot keeps fixed tray tooltip"

    $pendingPath = Join-Path $fx.Dir ".tray-hot-pending.json"
    Write-Utf8 $pendingPath '{"opId":"op-fixture","targetProvider":"deepseek","targetModel":"deepseek-flash","leaveProvider":"openai","leaveModel":"gpt-6.3-astra","expectedVersion":"v1","writeVersion":"v2"}'
    $script:hotPending = $null
    $script:hotPendingStatus = "missing"
    $script:hotPendingCorruptReason = ""
    $null = Get-MenuSnapshot
    Assert-True ([string]$script:ni.Text -eq $fixedTooltip) "pending snapshot keeps fixed tray tooltip"

    Write-Utf8 $pendingPath "{ not-json"
    $script:hotPending = $null
    $script:hotPendingStatus = "missing"
    $script:hotPendingCorruptReason = ""
    $null = Get-MenuSnapshot
    Assert-True ([string]$script:ni.Text -eq $fixedTooltip) "corrupt pending snapshot keeps fixed tray tooltip"

    Remove-Item -LiteralPath $pendingPath -Force -ErrorAction SilentlyContinue
    $script:hotPending = $null
    $script:hotPendingStatus = "missing"
    $script:hotPendingCorruptReason = ""
    Write-Utf8 $script:cfg (New-ConfigText "swopway" "deepseek-flash")
    $null = Get-MenuSnapshot
    Assert-True ([string]$script:ni.Text -eq $fixedTooltip) "API mode snapshot keeps fixed tray tooltip"

    $traySource = [IO.File]::ReadAllText((Join-Path $srcDir "tray.ps1"))
    $switchWord = Chars @(0x5207, 0x6362, 0x4E2D)
    Assert-True (-not $traySource.Contains("Model Provider: ")) "no legacy provider tooltip assignment remains"
    Assert-True (-not $traySource.Contains($switchWord)) "no switching tooltip assignment remains"
    $setModelText = @(Get-SourceFunctionTexts (Join-Path $srcDir "tray.ps1") | Where-Object { $_ -match "function Set-Model" }) | Select-Object -First 1
    Assert-True ($setModelText.Contains('$script:ni.Text = $script:appName')) "switching path keeps fixed app tooltip"

    # Claude polling concurrency: concurrent status waits, control queues behind
    # a read-only poll, control during control reports busy, fresh cache reuses.
    $script:claudeStarted = New-Object System.Collections.ArrayList
    $script:claudeMessages = New-Object System.Collections.ArrayList
    $script:claudeJob = $null
    $script:claudeStatus = $null
    $script:claudeStatusAt = [DateTime]::MinValue
    $script:claudeStatusWaiters = New-Object System.Collections.ArrayList
    $script:claudeQueuedControl = $null
    $script:exitPending = $false
    function Get-ClaudeDesktopModeState { return @{ Mode = 'api'; CanSwitch = $true; Reason = ''; ModeItems = @() } }

    function New-FakeClaudeJob([string]$action, [int]$requestId, [bool]$reply) {
        $box = New-Object psobject -Property @{ Result = $null; Error = ""; Done = $true }
        $handle = New-Object psobject -Property @{ IsCompleted = $true }
        $ps = New-Object psobject
        Add-Member -InputObject $ps -MemberType ScriptMethod -Name EndInvoke -Value { param($h) return $null }
        Add-Member -InputObject $ps -MemberType ScriptMethod -Name Dispose -Value { }
        $rs = New-Object psobject
        Add-Member -InputObject $rs -MemberType ScriptMethod -Name Close -Value { }
        Add-Member -InputObject $rs -MemberType ScriptMethod -Name Dispose -Value { }
        return (New-Object psobject -Property @{ Action = $action; RequestId = $requestId; Reply = $reply; Box = $box; Handle = $handle; PS = $ps; Runspace = $rs })
    }
    function Start-ClaudeControl([string]$action, [int]$requestId = 0, [bool]$reply = $false) {
        [void]$script:claudeStarted.Add(@{ Action = $action; RequestId = $requestId; Reply = $reply })
        $script:claudeJob = New-FakeClaudeJob $action $requestId $reply
        return $true
    }
    function Send-NativeUi($message) {
        [void]$script:claudeMessages.Add($message)
        return $true
    }

    Handle-ClaudeManageRequest @{ action = "status"; requestId = 1 }
    Assert-True ($script:claudeStarted.Count -eq 1 -and $script:claudeStarted[0].Action -eq "status") "status starts one read-only job"
    Handle-ClaudeManageRequest @{ action = "status"; requestId = 2 }
    Assert-True ($script:claudeStarted.Count -eq 1 -and $script:claudeStatusWaiters.Contains(2)) "concurrent status waits instead of busy error"
    Handle-ClaudeManageRequest @{ action = "restart"; requestId = 3 }
    Assert-True ($null -ne $script:claudeQueuedControl -and [int]$script:claudeQueuedControl.RequestId -eq 3) "restart queues behind status poll"
    Handle-ClaudeManageRequest @{ action = "start"; requestId = 4 }
    Assert-True ([int]$script:claudeQueuedControl.RequestId -eq 4) "newer queued control replaces older"
    $replaced = @($script:claudeMessages | Where-Object { [int]$_.requestId -eq 3 })
    Assert-True ($replaced.Count -eq 1 -and -not [bool]$replaced[0].ok) "replaced queued control receives busy reply"

    $script:claudeJob.Box.Result = @{ Ok = $true; Error = ""; Status = "healthy"; Summary = "fixture status one"; Port = 4100; Running = $true; CanControl = $true }
    Complete-ClaudeControl
    $r1 = @($script:claudeMessages | Where-Object { [int]$_.requestId -eq 1 })
    $r2 = @($script:claudeMessages | Where-Object { [int]$_.requestId -eq 2 })
    Assert-True ($r1.Count -eq 1 -and [bool]$r1[0].ok -and $r1[0].claudeSummary -eq "fixture status one") "status job replies to requester"
    Assert-True ($r2.Count -eq 1 -and [bool]$r2[0].ok -and $r2[0].claudeSummary -eq "fixture status one") "waiter receives merged status result"
    Assert-True ($script:claudeStatusWaiters.Count -eq 0 -and $null -eq $script:claudeQueuedControl) "waiters and queue cleared after status"
    Assert-True ($script:claudeStarted.Count -eq 2 -and $script:claudeStarted[1].Action -eq "start" -and [int]$script:claudeStarted[1].RequestId -eq 4) "queued control starts after status completes"

    Handle-ClaudeManageRequest @{ action = "restart"; requestId = 5 }
    $busy5 = @($script:claudeMessages | Where-Object { [int]$_.requestId -eq 5 })
    Assert-True ($busy5.Count -eq 1 -and -not [bool]$busy5[0].ok -and $script:claudeStarted.Count -eq 2) "control during control reports busy without queueing"
    Handle-ClaudeManageRequest @{ action = "status"; requestId = 6 }
    Assert-True ($script:claudeStatusWaiters.Contains(6)) "status waits behind a control job"
    $script:claudeJob.Box.Result = @{ Ok = $true; Error = ""; Status = "healthy"; Summary = "fixture status two"; Port = 4100; Running = $true; CanControl = $true }
    Complete-ClaudeControl
    $r4 = @($script:claudeMessages | Where-Object { [int]$_.requestId -eq 4 })
    $r6 = @($script:claudeMessages | Where-Object { [int]$_.requestId -eq 6 })
    Assert-True ($r4.Count -eq 1 -and [bool]$r4[0].ok -and $r4[0].claudeSummary -eq "fixture status two") "control job replies to requester"
    Assert-True ($r6.Count -eq 1 -and [bool]$r6[0].ok -and $r6[0].claudeSummary -eq "fixture status two") "waiter behind control receives fresh result"

    $startedBefore = $script:claudeStarted.Count
    Handle-ClaudeManageRequest @{ action = "status"; requestId = 7 }
    $r7 = @($script:claudeMessages | Where-Object { [int]$_.requestId -eq 7 })
    Assert-True ($r7.Count -eq 1 -and [bool]$r7[0].ok -and $r7[0].claudeSummary -eq "fixture status two" -and $script:claudeStarted.Count -eq $startedBefore) "fresh status cache is reused without a new job"
    $script:claudeStatusAt = (Get-Date).AddSeconds(-5)
    Handle-ClaudeManageRequest @{ action = "status"; requestId = 8 }
    Assert-True ($script:claudeStarted.Count -eq $startedBefore + 1 -and $script:claudeStarted[$startedBefore].Action -eq "status") "expired status cache starts a new status job"
    $script:claudeJob = $null
}

Run-Case "T24" {
    $fx = Initialize-Case "T24-codex-status-and-icons"
    Set-TestTrayIcon
    $script:sentUi = New-Object System.Collections.ArrayList
    function Send-NativeUi($message) {
        [void]$script:sentUi.Add($message)
        return $true
    }
    Write-Utf8 $script:cfg (New-ConfigText "swopway" "deepseek-flash")
    $cfgBefore = Get-FileHashHex $script:cfg
    Complete-NativeUiMessage @{ type = "codexStatus"; requestId = 42 }
    $reply = @($script:sentUi | Where-Object { $_.type -eq "codexStatusResult" -and [int]$_.requestId -eq 42 })
    Assert-True ($reply.Count -eq 1 -and [bool]$reply[0].ok) "codexStatus returns ok codexStatusResult"
    Assert-True ([string]$reply[0].currentProvider -eq "swopway") "codexStatus reports current provider"
    Assert-True ((Get-FileHashHex $script:cfg) -eq $cfgBefore) "codexStatus is read-only"

    $traySource = [IO.File]::ReadAllText((Join-Path $srcDir "tray.ps1"))
    Assert-True ($traySource.Contains('"openCodexLog"')) "tray handles openCodexLog message"
    Assert-True ($traySource.Contains("tray.log")) "openCodexLog targets tray.log"

    $repoRoot = Split-Path -Parent $srcDir
    $uiAssets = Join-Path $repoRoot "native-ui\Assets"
    Assert-True (Test-Path -LiteralPath (Join-Path $uiAssets "claude-icon.png")) "claude-icon.png asset exists"
    Assert-True (Test-Path -LiteralPath (Join-Path $uiAssets "codex-icon.png")) "codex-icon.png asset exists"
    Assert-True (Test-Path -LiteralPath (Join-Path $srcDir "app.ico")) "unified app.ico exists"
    Assert-True ((Get-Item -LiteralPath (Join-Path $srcDir "app.ico")).Length -gt 100000) "unified app.ico contains full multi-size BMP entries"
}

Run-Case "T25" {
    $fx = Initialize-Case "T25-symmetry-and-codex-manage"
    Set-TestTrayIcon
    $apiLabel = Get-LiteGatewayModeLabel (Get-LiteGatewayModeApiId)
    $offLabel = Get-LiteGatewayModeLabel (Get-LiteGatewayModeOfficialId)
    $expectedApi = "API" + (Chars @(0x63A5, 0x5165))
    $expectedOff = "ChatGPT" + (Chars @(0x8D26, 0x53F7, 0x767B, 0x5F55))
    $legacyApi = "API" + (Chars @(0x63A5, 0x5165, 0x6A21, 0x5F0F))
    $legacyOff = "ChatGPT" + (Chars @(0x8D26, 0x53F7, 0x767B, 0x5F55, 0x6A21, 0x5F0F))
    $legacyOffAlt = "ChatGPT" + (Chars @(0x8D26, 0x6237, 0x767B, 0x5F55))
    Assert-True ($apiLabel -eq $expectedApi) "API mode label matches unified wording"
    Assert-True ($offLabel -eq $expectedOff) "official mode label matches unified wording"
    Assert-True ((Get-LiteGatewayModeIdFromLabel $expectedApi) -eq (Get-LiteGatewayModeApiId)) "Get-LiteGatewayModeIdFromLabel accepts new API label"
    Assert-True ((Get-LiteGatewayModeIdFromLabel $legacyApi) -eq (Get-LiteGatewayModeApiId)) "Get-LiteGatewayModeIdFromLabel accepts legacy API label"
    Assert-True ((Get-LiteGatewayModeIdFromLabel $expectedOff) -eq (Get-LiteGatewayModeOfficialId)) "Get-LiteGatewayModeIdFromLabel accepts new official label"
    Assert-True ((Get-LiteGatewayModeIdFromLabel $legacyOff) -eq (Get-LiteGatewayModeOfficialId)) "Get-LiteGatewayModeIdFromLabel accepts legacy official label"
    Assert-True ((Get-LiteGatewayModeIdFromLabel $legacyOffAlt) -eq (Get-LiteGatewayModeOfficialId)) "Get-LiteGatewayModeIdFromLabel accepts alternate legacy official label"

    $script:sentUi = New-Object System.Collections.ArrayList
    $script:codexStarted = New-Object System.Collections.ArrayList
    $script:codexJob = $null
    $script:exitPending = $false
    $script:busy = $false
    $script:switchJob = $null
    $script:writeBlocked = $false
    $script:writeBlockedReason = ""
    function Send-NativeUi($message) { [void]$script:sentUi.Add($message); return $true }
    function Start-CodexControl([string]$action, [int]$requestId = 0) {
        [void]$script:codexStarted.Add(@{ Action = $action; RequestId = $requestId })
        return $true
    }

    # Official mode refuses Codex gateway start/restart without side effects.
    Write-Utf8 $script:cfg (New-ConfigText "openai" "gpt-5")
    $cfgOffHash = Get-FileHashHex $script:cfg
    Handle-CodexManageRequest @{ action = "start"; requestId = 101 }
    $r101 = @($script:sentUi | Where-Object { $_.type -eq "codexManageResult" -and [int]$_.requestId -eq 101 })
    Assert-True ($r101.Count -eq 1 -and -not [bool]$r101[0].ok -and $script:codexStarted.Count -eq 0) "official mode rejects codexManage start"
    Assert-True ((Get-FileHashHex $script:cfg) -eq $cfgOffHash) "official mode rejection leaves config unchanged"

    # Write-blocked state refuses Codex gateway control.
    Write-Utf8 $script:cfg (New-ConfigText "swopway" "deepseek-flash")
    $script:writeBlocked = $true
    $script:writeBlockedReason = "blocked fixture"
    Handle-CodexManageRequest @{ action = "restart"; requestId = 102 }
    $r102 = @($script:sentUi | Where-Object { $_.type -eq "codexManageResult" -and [int]$_.requestId -eq 102 })
    Assert-True ($r102.Count -eq 1 -and -not [bool]$r102[0].ok -and $script:codexStarted.Count -eq 0) "write-blocked rejects codexManage restart"
    $script:writeBlocked = $false
    $script:writeBlockedReason = ""

    # Busy state refuses concurrent Codex gateway control.
    $script:busy = $true
    Handle-CodexManageRequest @{ action = "start"; requestId = 103 }
    $r103 = @($script:sentUi | Where-Object { $_.type -eq "codexManageResult" -and [int]$_.requestId -eq 103 })
    Assert-True ($r103.Count -eq 1 -and -not [bool]$r103[0].ok -and $script:codexStarted.Count -eq 0) "busy rejects codexManage start"
    $script:busy = $false

    # Pending switch refuses Codex gateway control.
    $pendingPath = Join-Path $fx.Dir ".tray-hot-pending.json"
    Write-Utf8 $pendingPath '{"opId":"op-fixture","targetProvider":"deepseek","targetModel":"deepseek-flash","leaveProvider":"openai","leaveModel":"gpt-6.3-astra","expectedVersion":"v1","writeVersion":"v2"}'
    $script:hotPending = $null
    $script:hotPendingStatus = "missing"
    $script:hotPendingCorruptReason = ""
    Handle-CodexManageRequest @{ action = "restart"; requestId = 104 }
    $r104 = @($script:sentUi | Where-Object { $_.type -eq "codexManageResult" -and [int]$_.requestId -eq 104 })
    Assert-True ($r104.Count -eq 1 -and -not [bool]$r104[0].ok -and $script:codexStarted.Count -eq 0) "pending switch rejects codexManage restart"
    Remove-Item -LiteralPath $pendingPath -Force -ErrorAction SilentlyContinue
    $script:hotPending = $null
    $script:hotPendingStatus = "missing"
    $script:hotPendingCorruptReason = ""

    # Clean API mode dispatches start and restart to background control.
    Handle-CodexManageRequest @{ action = "start"; requestId = 105 }
    Handle-CodexManageRequest @{ action = "restart"; requestId = 106 }
    Assert-True ($script:codexStarted.Count -eq 2 -and $script:codexStarted[0].Action -eq "start" -and $script:codexStarted[1].Action -eq "restart") "clean API mode starts and restarts Codex control"

    # Unified menu snapshot includes Codex mode/pending fields.
    $script:claudeStatus = @{ Status = "healthy"; Summary = "ok"; Running = $true; CanControl = $true }
    $snap = Get-UnifiedMenuSnapshot
    Assert-True ($snap.ContainsKey("CurrentProvider") -and $snap.ContainsKey("PendingProvider") -and $snap.ContainsKey("GatewayOnline")) "unified snapshot exposes Codex state"

    # UI sources contain no legacy supplier/endpoint/open-codex button wording.
    $repoRoot = Split-Path -Parent $srcDir
    $uiFiles = Get-ChildItem (Join-Path $repoRoot "native-ui") -File | Where-Object { $_.Extension -in @(".xaml", ".cs") }
    $wordSupplier = Chars @(0x4F9B, 0x5E94, 0x5546)
    $wordApiEndpoint = "API " + (Chars @(0x7AEF, 0x70B9))
    foreach ($f in $uiFiles) {
        $text = [IO.File]::ReadAllText($f.FullName)
        Assert-True (-not $text.Contains($wordSupplier)) ("no legacy supplier wording in " + $f.Name)
        Assert-True (-not $text.Contains($wordApiEndpoint)) ("no legacy API endpoint wording in " + $f.Name)
        Assert-True (-not $text.Contains($legacyApi)) ("no legacy API mode suffix wording in " + $f.Name)
        Assert-True (-not $text.Contains($legacyOff)) ("no legacy official mode suffix wording in " + $f.Name)
    }
    $trayMenu = [IO.File]::ReadAllText((Join-Path $repoRoot "native-ui\TrayMenuWindow.cs"))
    $wordOpenCodex = (Chars @(0x6253, 0x5F00)) + " Codex"
    Assert-True (-not $trayMenu.Contains($wordOpenCodex)) "tray menu removes Open Codex item"
}

Run-Case "T26" {
    Add-Type -AssemblyName System.Windows.Forms
    $fx = Initialize-Case "T26-real-codex-worker-and-concurrency"
    Set-TestTrayIcon
    $trayText = [IO.File]::ReadAllText((Join-Path $srcDir "tray.ps1"))
    $codexCtl = [IO.File]::ReadAllText((Join-Path $srcDir "codex_ctl.ps1"))
    Assert-True (-not $codexCtl.Contains("Invoke-WithWriteLock")) "codex_ctl.ps1 does not call nonexistent Invoke-WithWriteLock"
    Assert-True (-not $codexCtl.Contains("Stop-LiteGatewayService 'restart'")) "codex_ctl.ps1 does not pass restart as ControlTokenOverride"
    Assert-True (-not $trayText.Contains("Invoke-WithWriteLock")) "tray.ps1 does not call nonexistent Invoke-WithWriteLock"
    Assert-True (-not $trayText.Contains("Stop-LiteGatewayService 'restart'")) "tray.ps1 does not pass restart as ControlTokenOverride"
    $buildMenuText = @(Get-SourceFunctionTexts (Join-Path $srcDir "tray.ps1") | Where-Object { $_ -match "function Build-Menu" }) | Select-Object -First 1
    Assert-True ($buildMenuText.Contains("if (`$codexRunning) { 'restart' } else { 'start' }")) "fallback menu derives dynamic Codex start/restart action"
    Assert-True ($buildMenuText.Contains("Handle-CodexManageRequest @{ action = `$codexActionName; requestId = 0 }")) "fallback menu dynamic action routes through Handle-CodexManageRequest"

    Write-Utf8 $script:cfg (New-ConfigText "swopway" "deepseek-flash")
    $store = New-LiteGatewaySecureStoreObject
    $store.LocalToken = New-LiteGatewaySecretToken
    $store.ControlToken = New-LiteGatewaySecretToken
    $store.Credentials["deepseek"] = @{ BaseUrl = "https://api.deepseek.com"; Token = "sk-fixture" }
    New-Item -ItemType Directory -Path (Get-LiteGatewayDir) -Force | Out-Null
    Write-Utf8 (Get-LiteGatewaySecurePath) (ConvertTo-LiteGatewaySecureStoreText $store)
    Write-Utf8 (Get-LiteGatewayActivePath) (Get-LiteGatewayActivePointerText 1)
    Write-Utf8 (Join-Path (Get-LiteGatewayDir) "routes.1.json") '{"instanceId":"inst-t26","version":"0.2.0","generation":1,"ready":true,"routes":[{"slug":"deepseek-flash","providerId":"deepseek","upstreamModel":"deepseek-flash","baseUrl":"https://api.deepseek.com","credentialRef":"deepseek","available":true,"unavailableReason":"","supportedReasoningEfforts":["low","high"],"defaultReasoningEffort":"high"}]}'
    $script:workerSourceDir = $srcDir
    $script:sentUi = New-Object System.Collections.ArrayList
    $script:codexJob = $null
    $script:busy = $false
    $script:exitPending = $false
    $script:switchJob = $null
    $script:writeBlocked = $false
    $script:writeBlockedReason = ""
    $script:nativeSettings = @{ Id = "t26-session" }
    function Send-NativeUi($message) { [void]$script:sentUi.Add($message); return $true }

    $flagPath = Join-Path $script:codexRoot "t26-stop-called.flag"
    $script:testHooks = @{
        GatewayListeningPids = { return @() }
        GatewayPortFree = { return $true }
        GatewayRuntime = {
            return @{ Exists = $false; Valid = $false; Pid = 0; StartTicks = ""; InstanceId = ""; Generation = 0; Port = 0; Ready = $false; Process = $null }
        }
        StopGateway = {
            Set-Content -LiteralPath (Join-Path $script:codexRoot "t26-stop-called.flag") -Value "1" -Encoding Ascii
            return @{ Ok = $true; Stopped = $true; Error = "" }
        }
        StartGateway = {
            return @{ Ok = $true; Started = $true; Adopted = $false; Pid = 4242; InstanceId = "inst-t26"; Generation = 1; Error = "" }
        }
        GatewayHealth = {
            return @{ Ok = $true; Status = 200; InstanceId = "inst-t26"; Generation = 1; ModelCount = 1; Error = "" }
        }
        GatewayControl = {
            param($path, $method, $body)
            return @{ Ok = $true; Status = 200; Body = ""; Json = [pscustomobject]@{ instanceId = "inst-t26"; generation = 1; ready = $true; activeRequests = 0; frozenCount = 0 }; Error = "" }
        }
    }
    $script:test = @{ Running = $false; StopCalls = 0; StartCalls = 0 }

    # 1. Real worker execution for restart + concurrency guards while in flight
    $started = Start-CodexControl "restart" 201
    Assert-True $started "real Start-CodexControl restart starts Runspace worker"
    Assert-True ([bool]$script:busy) "Start-CodexControl acquires script:busy"
    Assert-True ($null -ne $script:codexJob) "script:codexJob populated"

    # Concurrent settingsSave must be rejected while codexJob / busy is active
    $cfgBeforeSave = Get-FileHashHex $script:cfg
    Complete-NativeUiMessage @{ type = "settingsSave"; sessionId = "t26-session"; rows = @() }
    $saveReply = @($script:sentUi | Where-Object { $_.type -eq "settingsResult" -and $_.sessionId -eq "t26-session" })
    Assert-True ($saveReply.Count -eq 1 -and -not [bool]$saveReply[0].ok) "settingsSave blocked during active codexJob"
    Assert-True ((Get-FileHashHex $script:cfg) -eq $cfgBeforeSave) "blocked settingsSave does not touch config"

    # Concurrent Handle-CodexManageRequest must return busy
    Handle-CodexManageRequest @{ action = "restart"; requestId = 203 }
    $busyReply = @($script:sentUi | Where-Object { $_.type -eq "codexManageResult" -and [int]$_.requestId -eq 203 })
    Assert-True ($busyReply.Count -eq 1 -and -not [bool]$busyReply[0].ok) "concurrent codexManage rejected while busy"

    $sw = [Diagnostics.Stopwatch]::StartNew()
    while (-not $script:codexJob.Handle.IsCompleted -and $sw.Elapsed.TotalSeconds -lt 15) {
        Start-Sleep -Milliseconds 50
    }
    Assert-True $script:codexJob.Handle.IsCompleted "restart worker completed within timeout"
    Complete-CodexControl
    Assert-True (-not [bool]$script:busy) "Complete-CodexControl releases script:busy"
    Assert-True ($null -eq $script:codexJob) "Complete-CodexControl clears script:codexJob"
    $r201 = @($script:sentUi | Where-Object { $_.type -eq "codexManageResult" -and [int]$_.requestId -eq 201 })
    Assert-True ($r201.Count -eq 1 -and [bool]$r201[0].ok) ("real restart worker succeeded: " + $(if ($r201.Count -gt 0) { [string]$r201[0].message } else { "<none>" }))
    Assert-True (Test-Path -LiteralPath $flagPath) "restart worker invoked Stop-LiteGatewayService"

    # 2. Real worker execution for start (must NOT call Stop-LiteGatewayService)
    Remove-Item -LiteralPath $flagPath -Force -ErrorAction SilentlyContinue
    $started2 = Start-CodexControl "start" 202
    Assert-True $started2 "real Start-CodexControl start starts Runspace worker"
    Assert-True ([bool]$script:busy) "Start-CodexControl start acquires script:busy"
    $sw2 = [Diagnostics.Stopwatch]::StartNew()
    while (-not $script:codexJob.Handle.IsCompleted -and $sw2.Elapsed.TotalSeconds -lt 15) {
        Start-Sleep -Milliseconds 50
    }
    Assert-True $script:codexJob.Handle.IsCompleted "start worker completed within timeout"
    Complete-CodexControl
    Assert-True (-not [bool]$script:busy) "Complete-CodexControl releases script:busy after start"
    $r202 = @($script:sentUi | Where-Object { $_.type -eq "codexManageResult" -and [int]$_.requestId -eq 202 })
    Assert-True ($r202.Count -eq 1 -and [bool]$r202[0].ok) ("real start worker succeeded: " + $(if ($r202.Count -gt 0) { [string]$r202[0].message } else { "<none>" }))
    Assert-True (-not (Test-Path -LiteralPath $flagPath)) "start worker did not invoke Stop-LiteGatewayService"

    $script:nativeSettings = $null
    $script:testHooks = $null
}

Run-Case "T27" {
    $fx = Initialize-Case "T27-prefs-startup-shortcuts-and-immediate-save"
    Set-TestTrayIcon
    $script:sentUi = New-Object System.Collections.ArrayList
    function Send-NativeUi($message) { [void]$script:sentUi.Add($message); return $true }

    # 1. Isolated startup shortcut toggle (never touches real user Startup folder)
    $fakeStartup = Join-Path $fx.Dir "fake-startup\SwopWay.lnk"
    $script:startupShortcutPath = $fakeStartup
    $savedInstallRoot = $lgInstallRoot
    $repoInstallRoot = Split-Path -Parent (Split-Path -Parent $srcDir)
    $lgInstallRoot = $repoInstallRoot
    Assert-True (-not (Get-StartupEnabled)) "startup shortcut initially absent"
    $enabled = Set-StartupEnabled $true
    Assert-True ($enabled -and (Test-Path -LiteralPath $fakeStartup)) "Set-StartupEnabled creates isolated shortcut"
    $shell = New-Object -ComObject WScript.Shell
    $lnk = $shell.CreateShortcut($fakeStartup)
    Assert-True ($lnk.IconLocation -like "*app.ico*") ("startup shortcut IconLocation points to app.ico: " + $lnk.IconLocation)
    $disabled = Set-StartupEnabled $false
    Assert-True (-not $disabled -and -not (Test-Path -LiteralPath $fakeStartup)) "Set-StartupEnabled removes isolated shortcut"
    $lgInstallRoot = $savedInstallRoot
    $script:startupShortcutPath = $null

    # 2. UI preferences persistence and corrupt fallback
    $savedLocalAppData = $env:LOCALAPPDATA
    $env:LOCALAPPDATA = Join-Path $fx.Dir "fake-local"
    $prefsPath = Get-UiPrefsPath
    Remove-Item -LiteralPath $prefsPath -Force -ErrorAction SilentlyContinue
    $d = Get-UiPrefs
    Assert-True ($d.theme -eq "system" -and [bool]$d.notifications -and [bool]$d.autoStartGateways) "default prefs match expected baseline"
    $saved = Save-UiPrefs @{ theme = "dark"; notifications = $false; autoStartGateways = $false }
    Assert-True ($saved.theme -eq "dark" -and -not [bool]$saved.notifications -and -not [bool]$saved.autoStartGateways) "Save-UiPrefs persists values"
    $loaded = Get-UiPrefs
    Assert-True ($loaded.theme -eq "dark" -and -not [bool]$loaded.notifications -and -not [bool]$loaded.autoStartGateways) "Get-UiPrefs reads persisted values"
    Write-Utf8 $prefsPath "{ invalid-json"
    $fallback = Get-UiPrefs
    Assert-True ($fallback.theme -eq "system" -and [bool]$fallback.notifications -and [bool]$fallback.autoStartGateways) "corrupt prefs safely fall back to defaults"

    # 3. autoStartGateways = false skips Initialize-LiteGatewayAtStartup
    $null = Save-UiPrefs @{ autoStartGateways = $false }
    $startupRes = Initialize-LiteGatewayAtStartup
    Assert-True ($null -eq $startupRes) "Initialize-LiteGatewayAtStartup skips auto-start when disabled"

    # 4. openDir rejects non-whitelisted targets
    $script:logLines = New-Object System.Collections.ArrayList
    Complete-NativeUiMessage @{ type = "openDir"; target = "C:\Windows\System32" }
    Assert-True (@($script:logLines | Where-Object { $_ -like "*System32*" }).Count -ge 1) "openDir logs and rejects arbitrary paths"

    # 5. Immediate settingsSave keeps close=$false and returns refreshed rows
    $null = Save-UiPrefs @{ theme = "system"; notifications = $true; autoStartGateways = $true }
    $script:busy = $false
    $script:codexJob = $null
    $script:switchJob = $null
    $script:writeBlocked = $false
    $script:writeBlockedReason = ""
    $disp = Get-DisplayProviderState
    $session = New-NativeSettingsSession ([string]$disp.CurrentProvider) ([string]$disp.PendingProvider) ([string]$disp.PendingReason) ([string]$disp.PendingStatus)
    $script:nativeSettings = $session
    $newRow = [pscustomobject]@{
        rowId = "newt2701"
        label = "T27 Provider"
        provider = "t27prov"
        preset = "t27-model"
        builtin = $false
        baseUrl = "https://api.example.com/v1"
        wireApi = "responses"
        hasKey = $false
        keyMode = "replace"
        key = "sk-t27-fixture"
        models = @([pscustomobject]@{ slug = "t27-model"; display = "T27 Model"; levels = @("low", "high"); default = "high" })
    }
    Complete-NativeUiMessage ([pscustomobject]@{
        type = "settingsSave"
        sessionId = $session.Id
        immediate = $true
        rows = @($newRow)
    })
    $resAdd = @($script:sentUi | Where-Object { $_.type -eq "settingsResult" -and $_.sessionId -eq $session.Id }) | Select-Object -Last 1
    Assert-True ($null -ne $resAdd -and [bool]$resAdd.ok -and -not [bool]$resAdd.close) ("immediate add succeeds with close=false: " + $(if ($resAdd) { [string]$resAdd.message } else { "<none>" }))
    Assert-True (@($resAdd.rows).Count -eq 1 -and [bool]$resAdd.rows[0].hasKey) "immediate add returns refreshed row with hasKey=true"

    # Delete back to 0 rows immediately
    Complete-NativeUiMessage ([pscustomobject]@{
        type = "settingsSave"
        sessionId = $session.Id
        immediate = $true
        rows = @()
    })
    $resDel = @($script:sentUi | Where-Object { $_.type -eq "settingsResult" -and $_.sessionId -eq $session.Id }) | Select-Object -Last 1
    Assert-True ($null -ne $resDel -and [bool]$resDel.ok -and -not [bool]$resDel.close -and @($resDel.rows).Count -eq 0) "immediate delete to 0 rows succeeds with close=false"

    # 6. Static check: no redundant parenthetical or ProviderDetailPanel
    $repoRoot = Split-Path -Parent $srcDir
    $wordParens = "(" + (Chars @(0x65E0, 0x9700, 0x672C, 0x5730, 0x7F51, 0x5173)) + ")"
    $wordParensCn = (Chars @(0xFF08, 0x65E0, 0x9700, 0x672C, 0x5730, 0x7F51, 0x5173, 0xFF09))
    foreach ($f in (Get-ChildItem (Join-Path $repoRoot "native-ui") -File | Where-Object { $_.Extension -in @(".xaml", ".cs") })) {
        $text = [IO.File]::ReadAllText($f.FullName)
        Assert-True (-not $text.Contains($wordParens) -and -not $text.Contains($wordParensCn)) ("no redundant parenthetical in " + $f.Name)
        Assert-True (-not $text.Contains("ProviderDetailPanel")) ("ProviderDetailPanel removed from " + $f.Name)
    }
    $env:LOCALAPPDATA = $savedLocalAppData
    $script:nativeSettings = $null
}

Run-Case "T28" {
    $fx = Initialize-Case "T28-reveal-mode-sync-and-balloon-pref"
    Set-TestTrayIcon
    $savedLocalAppData = $env:LOCALAPPDATA
    $env:LOCALAPPDATA = Join-Path $fx.Dir "fake-local"
    $script:sentUi = New-Object System.Collections.ArrayList
    function Send-NativeUi($message) { [void]$script:sentUi.Add($message); return $true }

    # 1. Static assertions for RevealRequested setter & Show-TrayBalloon usage
    $repoRoot = Split-Path -Parent $srcDir
    $dialogSrc = [IO.File]::ReadAllText((Join-Path $repoRoot "native-ui\ProviderEditorDialog.xaml.cs"))
    Assert-True ($dialogSrc.Contains("revealRequested = value;") -and $dialogSrc.Contains("RefreshKeyUi();")) "ProviderEditorDialog RevealRequested setter calls RefreshKeyUi()"
    $traySrc = [IO.File]::ReadAllText((Join-Path $srcDir "tray.ps1"))
    $wordSwitched = Chars @(0x5DF2, 0x5207, 0x6362, 0x5230)
    $showOutcomeSrc = @(Get-SourceFunctionTexts (Join-Path $srcDir "tray.ps1") | Where-Object { $_ -match "function Show-SwitchOutcome" }) | Select-Object -First 1
    Assert-True ($showOutcomeSrc.Contains("Show-TrayBalloon") -and $showOutcomeSrc.Contains($wordSwitched)) "Show-SwitchOutcome routes switched toast through Show-TrayBalloon"

    # 2. codexSwitchMode rejects disabled mode immediately
    $script:busy = $false
    $script:codexJob = $null
    $script:switchJob = $null
    $script:exitPending = $false
    $script:pendingCodexModeRequestId = 0
    $script:nativeUiReady = $true
    Write-Utf8 $script:cfg (New-ConfigText "openai" "gpt-5")
    # Remove any providers/models so API mode is unavailable
    function Get-MenuSnapshot {
        return @{
            CurrentProvider = "openai"
            PendingProvider = ""
            PendingReason = ""
            PendingStatus = "missing"
            GatewayOnline = $false
            GatewayStatusReason = ""
            ModeItems = @(
                @{ ModeId = "official"; Label = "ChatGPT"; Checked = $true; Enabled = $true; Reason = "" },
                @{ ModeId = "api"; Label = "API"; Checked = $false; Enabled = $false; Reason = "fixture api disabled" }
            )
        }
    }
    $script:setModelCalls = 0
    function Set-Model([string]$label) { $script:setModelCalls++ }
    Complete-NativeUiMessage @{ type = "codexSwitchMode"; requestId = 301; modeId = "api" }
    $deny = @($script:sentUi | Where-Object { $_.type -eq "codexModeResult" -and [int]$_.requestId -eq 301 })
    Assert-True ($deny.Count -eq 1 -and -not [bool]$deny[0].ok -and $script:setModelCalls -eq 0) "disabled target mode rejected immediately"
    Assert-True ([string]$deny[0].message -eq "fixture api disabled") "rejection includes reason"

    # 3. Valid codexSwitchMode defers codexModeResult until Finish-SwitchUi and pushes codexStatusPush
    function Get-MenuSnapshot {
        return @{
            CurrentProvider = "swopway"
            PendingProvider = ""
            PendingReason = ""
            PendingStatus = "missing"
            GatewayOnline = $true
            GatewayStatusReason = ""
            ModeItems = @(
                @{ ModeId = "official"; Label = "ChatGPT"; Checked = $false; Enabled = $true; Reason = "" },
                @{ ModeId = "api"; Label = "API"; Checked = $true; Enabled = $true; Reason = "" }
            )
        }
    }
    Complete-NativeUiMessage @{ type = "codexSwitchMode"; requestId = 302; modeId = "api" }
    $early = @($script:sentUi | Where-Object { $_.type -eq "codexModeResult" -and [int]$_.requestId -eq 302 })
    Assert-True ($script:setModelCalls -eq 1 -and $early.Count -eq 0) "valid codexSwitchMode does not send stale early result"

    Write-Utf8 $script:cfg (New-ConfigText "swopway" "deepseek-flash")
    Finish-SwitchUi $true "switched ok"
    $done = @($script:sentUi | Where-Object { $_.type -eq "codexModeResult" -and [int]$_.requestId -eq 302 })
    $push = @($script:sentUi | Where-Object { $_.type -eq "codexStatusPush" })
    Assert-True ($done.Count -eq 1 -and [bool]$done[0].ok -and [string]$done[0].currentProvider -eq "swopway") "Finish-SwitchUi emits fresh codexModeResult"
    Assert-True ($push.Count -ge 1 -and [bool]$push[-1].gatewayOnline) "Finish-SwitchUi emits codexStatusPush with fresh state"
    Assert-True ([int]$script:pendingCodexModeRequestId -eq 0) "pendingCodexModeRequestId consumed"

    # 4. notifications = false suppresses Info balloon while keeping Error balloon
    Add-Type -AssemblyName System.Windows.Forms
    $script:balloonCalls = New-Object System.Collections.ArrayList
    $niMock = New-Object psobject
    Add-Member -InputObject $niMock -MemberType NoteProperty -Name Text -Value "SwopWay"
    Add-Member -InputObject $niMock -MemberType ScriptMethod -Name ShowBalloonTip -Value {
        param($t, $title, $msg, $icon)
        [void]$script:balloonCalls.Add(@{ Title = $title; Msg = $msg; Icon = $icon })
    }
    $script:ni = $niMock
    $null = Save-UiPrefs @{ notifications = $false }
    Show-TrayBalloon 2500 "app" "info toast" ([Windows.Forms.ToolTipIcon]::Info) $false
    Assert-True ($script:balloonCalls.Count -eq 0) "notifications=false suppresses Info balloon"
    Show-TrayBalloon 2500 "app" "error toast" ([Windows.Forms.ToolTipIcon]::Error) $true
    Assert-True ($script:balloonCalls.Count -eq 1) "notifications=false preserves Error balloon"

    $env:LOCALAPPDATA = $savedLocalAppData
}

Run-Case "T29" {
    $repoRoot = Split-Path -Parent (Split-Path -Parent $srcDir)
    $issPath = Join-Path $repoRoot "installer\SwopWay.iss"
    $packagerPath = Join-Path $repoRoot "tools\Build-Installer.ps1"
    $gitignorePath = Join-Path $repoRoot ".gitignore"
    Assert-True (Test-Path -LiteralPath $issPath) "installer/SwopWay.iss exists"
    Assert-True (Test-Path -LiteralPath $packagerPath) "tools/Build-Installer.ps1 exists"
    $issText = [IO.File]::ReadAllText($issPath)
    Assert-True ($issText.Contains("PrivilegesRequired=lowest")) "installer runs without elevation"
    Assert-True ($issText.Contains("AppMutex=Local\SwopWay,Local\LiteGatewayForAIAgent")) "installer checks unified tray mutex"
    Assert-True ($issText.Contains("DefaultDirName={localappdata}\Programs\SwopWay")) "installer uses per-user default directory"
    Assert-True (-not $issText.Contains("config.thin.yaml")) "installer does not reference local config.thin.yaml"
    $packText = [IO.File]::ReadAllText($packagerPath)
    foreach ($needle in @("config.thin.yaml", "secure.json", "auth.json", ".dpapi", ".pending", ".log", ".pdb", ".git", "__pycache__", "backups")) {
        Assert-True ($packText.Contains($needle)) ("packager enforces forbidden entry check: " + $needle)
    }
    Assert-True ($packText.Contains("config.thin.example.yaml")) "packager includes example config template"
    $giText = [IO.File]::ReadAllText($gitignorePath)
    Assert-True ($giText.Contains("/dist/")) ".gitignore excludes /dist/"
}

Run-Case "T30" {
    $repoRoot = Split-Path -Parent (Split-Path -Parent $srcDir)
    $versionFile = Join-Path $repoRoot "VERSION"
    Assert-True (Test-Path -LiteralPath $versionFile -PathType Leaf) "root VERSION file exists"
    $appVer = ([IO.File]::ReadAllText($versionFile, [Text.UTF8Encoding]::new($false))).Trim()
    Assert-True ($appVer -match '^\d+\.\d+(?:\.\d+)?$') ("VERSION format valid: " + $appVer)
    $parts = $appVer.Split('.')
    $numericVer = if ($parts.Count -eq 2) { "$appVer.0.0" } else { "$appVer.0" }

    foreach ($rel in @("SwopWay.exe", "runtime\ui\SwopWay.NativeUi.exe")) {
        $binPath = Join-Path $repoRoot $rel
        Assert-True (Test-Path -LiteralPath $binPath -PathType Leaf) ("built binary exists: " + $rel)
        $vi = [System.Diagnostics.FileVersionInfo]::GetVersionInfo($binPath)
        Assert-True ($vi.FileVersion -eq $numericVer) ("FileVersion matches for " + $rel + " (got " + $vi.FileVersion + ")")
        Assert-True ($vi.ProductVersion -eq $appVer) ("ProductVersion matches for " + $rel + " (got " + $vi.ProductVersion + ")")
    }

    $codexInit = [IO.File]::ReadAllText((Join-Path $repoRoot "src\gateway\codex\__init__.py"))
    Assert-True ($codexInit.Contains('VERSION = "0.2.0"')) "Codex internal control pipe VERSION remains 0.2.0"
}

Run-Case "T31" {
    $fx = Initialize-Case "T31-startup-trailing-backslash"
    $repoRoot = Split-Path -Parent (Split-Path -Parent $srcDir)
    $spacedDir = Join-Path $fx.Dir "My App Dir"
    New-Item -ItemType Directory -Force -Path (Join-Path $spacedDir "src\tray"), (Join-Path $spacedDir "tools") | Out-Null
    [IO.File]::WriteAllBytes((Join-Path $spacedDir "SwopWay.exe"), [byte[]]@(0x4D, 0x5A))
    Copy-Item -LiteralPath (Join-Path $repoRoot "src\tray\app.ico") -Destination (Join-Path $spacedDir "src\tray\app.ico") -Force
    $copiedSync = Join-Path $spacedDir "tools\Sync-Shortcuts.ps1"
    Copy-Item -LiteralPath (Join-Path $repoRoot "tools\Sync-Shortcuts.ps1") -Destination $copiedSync -Force

    $fakeStartup = Join-Path $fx.Dir "fake startup\SwopWay.lnk"
    $savedInstallRoot = $lgInstallRoot
    $savedStartupPath = $script:startupShortcutPath
    try {
        # Inject path with BOTH spaces and trailing backslash (matching AppDomain.CurrentDomain.BaseDirectory)
        $lgInstallRoot = $spacedDir + "\"
        $script:startupShortcutPath = $fakeStartup

        Assert-True (-not (Get-StartupEnabled)) "T31 startup shortcut initially absent"
        $enabled = Set-StartupEnabled $true
        Assert-True ($enabled -and (Test-Path -LiteralPath $fakeStartup)) "T31 Set-StartupEnabled($true) succeeds with spaced trailing-slash root"
        $shell = New-Object -ComObject WScript.Shell
        $lnk = $shell.CreateShortcut($fakeStartup)
        Assert-True ($lnk.TargetPath -ieq (Join-Path $spacedDir "SwopWay.exe")) ("T31 TargetPath exact: " + $lnk.TargetPath)
        Assert-True ($lnk.WorkingDirectory -ieq $spacedDir) ("T31 WorkingDirectory normalized: " + $lnk.WorkingDirectory)
        Assert-True ($lnk.IconLocation -ieq ((Join-Path $spacedDir "src\tray\app.ico") + ",0")) ("T31 IconLocation exact: " + $lnk.IconLocation)

        $disabled = Set-StartupEnabled $false
        Assert-True (-not $disabled -and -not (Test-Path -LiteralPath $fakeStartup)) "T31 Set-StartupEnabled($false) removes shortcut"

        # Verify external CLI invocation with normalized spaced path also succeeds
        & powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File $copiedSync -InstallRoot $spacedDir -StartupPath $fakeStartup -EnableStartup -Quiet
        Assert-True ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $fakeStartup)) "T31 external Sync-Shortcuts CLI exits 0"
        Remove-Item -LiteralPath $fakeStartup -Force -ErrorAction SilentlyContinue
    } finally {
        $lgInstallRoot = $savedInstallRoot
        $script:startupShortcutPath = $savedStartupPath
    }

    $launcherSrc = [IO.File]::ReadAllText((Join-Path $repoRoot "src\host\launcher.cs"))
    Assert-True ($launcherSrc.Contains("TrimEnd('\\', '/')")) "T31 launcher.cs trims trailing slashes"
    $traySrc = [IO.File]::ReadAllText((Join-Path $repoRoot "src\tray\tray.ps1"))
    Assert-True ($traySrc.Contains("[scriptblock]::Create")) "T31 tray.ps1 executes Sync-Shortcuts in-process"
}

Run-Case "T32" {
    $fx = Initialize-Case "T32-create-shortcut-startmenu-desktop"
    $repoRoot = Split-Path -Parent (Split-Path -Parent $srcDir)
    $spacedDir = Join-Path $fx.Dir "My App Dir"
    New-Item -ItemType Directory -Force -Path (Join-Path $spacedDir "src\tray"), (Join-Path $spacedDir "tools") | Out-Null
    [IO.File]::WriteAllBytes((Join-Path $spacedDir "SwopWay.exe"), [byte[]]@(0x4D, 0x5A))
    Copy-Item -LiteralPath (Join-Path $repoRoot "src\tray\app.ico") -Destination (Join-Path $spacedDir "src\tray\app.ico") -Force
    Copy-Item -LiteralPath (Join-Path $repoRoot "tools\Sync-Shortcuts.ps1") -Destination (Join-Path $spacedDir "tools\Sync-Shortcuts.ps1") -Force

    $fakeStartMenu = Join-Path $fx.Dir "fake programs\SwopWay.lnk"
    $fakeDesktop = Join-Path $fx.Dir "fake desktop\SwopWay.lnk"
    $savedInstallRoot = $lgInstallRoot
    $savedStartMenu = $script:startMenuShortcutPath
    $savedDesktop = $script:desktopShortcutPath
    $script:sentUi = New-Object System.Collections.ArrayList
    function Send-NativeUi($message) { [void]$script:sentUi.Add($message); return $true }
    try {
        $lgInstallRoot = $spacedDir + "\"
        $script:startMenuShortcutPath = $fakeStartMenu
        $script:desktopShortcutPath = $fakeDesktop

        Complete-NativeUiMessage @{ type = "createShortcut"; requestId = 401; target = "startMenu" }
        $r401 = @($script:sentUi | Where-Object { $_.type -eq "createShortcutResult" -and [int]$_.requestId -eq 401 })
        Assert-True ($r401.Count -eq 1 -and [bool]$r401[0].ok -and (Test-Path -LiteralPath $fakeStartMenu)) "T32 startMenu shortcut created"
        $shell = New-Object -ComObject WScript.Shell
        $smLnk = $shell.CreateShortcut($fakeStartMenu)
        Assert-True ($smLnk.TargetPath -ieq (Join-Path $spacedDir "SwopWay.exe")) ("T32 startMenu TargetPath exact: " + $smLnk.TargetPath)
        Assert-True ($smLnk.WorkingDirectory -ieq $spacedDir) ("T32 startMenu WorkingDirectory normalized: " + $smLnk.WorkingDirectory)
        Assert-True ($smLnk.IconLocation -ieq ((Join-Path $spacedDir "src\tray\app.ico") + ",0")) ("T32 startMenu IconLocation exact: " + $smLnk.IconLocation)

        Complete-NativeUiMessage @{ type = "createShortcut"; requestId = 402; target = "desktop" }
        $r402 = @($script:sentUi | Where-Object { $_.type -eq "createShortcutResult" -and [int]$_.requestId -eq 402 })
        Assert-True ($r402.Count -eq 1 -and [bool]$r402[0].ok -and (Test-Path -LiteralPath $fakeDesktop)) "T32 desktop shortcut created"
        $dtLnk = $shell.CreateShortcut($fakeDesktop)
        Assert-True ($dtLnk.TargetPath -ieq (Join-Path $spacedDir "SwopWay.exe")) ("T32 desktop TargetPath exact: " + $dtLnk.TargetPath)
        Assert-True ($dtLnk.WorkingDirectory -ieq $spacedDir) ("T32 desktop WorkingDirectory normalized: " + $dtLnk.WorkingDirectory)
        Assert-True ($dtLnk.IconLocation -ieq ((Join-Path $spacedDir "src\tray\app.ico") + ",0")) ("T32 desktop IconLocation exact: " + $dtLnk.IconLocation)

        $script:logLines = New-Object System.Collections.ArrayList
        Complete-NativeUiMessage @{ type = "createShortcut"; requestId = 403; target = "invalid" }
        $r403 = @($script:sentUi | Where-Object { $_.type -eq "createShortcutResult" -and [int]$_.requestId -eq 403 })
        Assert-True ($r403.Count -eq 1 -and -not [bool]$r403[0].ok) "T32 invalid target rejected"
    } finally {
        $lgInstallRoot = $savedInstallRoot
        $script:startMenuShortcutPath = $savedStartMenu
        $script:desktopShortcutPath = $savedDesktop
    }
}

Run-Case "T33" {
    $repoRoot = Split-Path -Parent (Split-Path -Parent $srcDir)
    $ctlPath = Join-Path $repoRoot "src\tray\claude_ctl.ps1"
    . $ctlPath
    $wordRunning = Chars @(0x7F51, 0x5173, 0x8FD0, 0x884C, 0x4E2D)
    $wordStopped = Chars @(0x7F51, 0x5173, 0x5DF2, 0x505C, 0x6B62)
    $wordOffline = Chars @(0x7F51, 0x5173, 0x79BB, 0x7EBF)
    $wordDegraded = Chars @(0x7F51, 0x5173, 0x90E8, 0x5206, 0x53EF, 0x7528)
    $wordRunningRatio = $wordRunning + " (3/3)"

    # 1. Claude summary formatting
    Assert-True ((Format-ClaudeGatewaySummary "healthy" 3 3) -eq $wordRunning) "T33 healthy 3/3 returns concise running text"
    Assert-True ((Format-ClaudeGatewaySummary "healthy" 0 0) -eq $wordRunning) "T33 healthy 0/0 returns concise running text"
    Assert-True ((Format-ClaudeGatewaySummary "degraded" 2 3) -eq ($wordDegraded + " (2/3)")) "T33 degraded 2/3 retains ratio"

    # 2. tray.ps1 menu snapshot & fallback tray menu use unified stopped wording
    $trayText = [IO.File]::ReadAllText((Join-Path $repoRoot "src\tray\tray.ps1"))
    Assert-True ($trayText.Contains("elseif (`$codexIsApi) { '$wordStopped' }")) "T33 fallback menu uses stopped wording"
    Assert-True (-not $trayText.Contains("elseif (`$codexIsApi) { '$wordOffline' }")) "T33 fallback menu drops offline wording"
    Assert-True (-not $trayText.Contains("`$gatewayStatusReason = `"$wordOffline`"")) "T33 Get-MenuSnapshot drops offline wording"
    Assert-True ($trayText.Contains("`$gatewayStatusReason = `"$wordStopped`"")) "T33 Get-MenuSnapshot uses stopped wording"

    # 3. Native UI sources drop ratio on healthy Claude and unify Codex stopped wording
    $uiDir = Join-Path $repoRoot "src\native-ui"
    foreach ($f in (Get-ChildItem -LiteralPath $uiDir -File | Where-Object { $_.Extension -in @(".xaml", ".cs") })) {
        $text = [IO.File]::ReadAllText($f.FullName)
        Assert-True (-not $text.Contains($wordRunningRatio)) ("T33 no running (3/3) in " + $f.Name)
    }
    $homeCs = [IO.File]::ReadAllText((Join-Path $uiDir "HomeView.xaml.cs"))
    $codexCs = [IO.File]::ReadAllText((Join-Path $uiDir "CodexSettingsView.xaml.cs"))
    $trayWin = [IO.File]::ReadAllText((Join-Path $uiDir "TrayMenuWindow.cs"))
    Assert-True ($homeCs.Contains("CodexStatusText.Text = `"$wordStopped`";")) "T33 HomeView uses unified stopped text"
    Assert-True ($codexCs.Contains("CodexGatewayStatus.Text = `"$wordStopped`";")) "T33 CodexSettingsView uses unified stopped text"
    Assert-True ($trayWin.Contains(": codexIsApi ? `"$wordStopped`"")) "T33 TrayMenuWindow uses unified stopped text"
}

Run-Case "T34" {
    $fx = Initialize-Case "T34-balloon-none-claudecode-naming-menu-symmetry"
    $repoRoot = Split-Path -Parent (Split-Path -Parent $srcDir)
    Add-Type -AssemblyName System.Windows.Forms
    $savedLocalAppData = $env:LOCALAPPDATA
    $env:LOCALAPPDATA = Join-Path $fx.Dir "fake-local"
    $script:balloonCalls = New-Object System.Collections.ArrayList
    $niMock = New-Object psobject
    Add-Member -InputObject $niMock -MemberType NoteProperty -Name Text -Value "SwopWay"
    Add-Member -InputObject $niMock -MemberType ScriptMethod -Name ShowBalloonTip -Value {
        param($t, $title, $msg, $icon)
        [void]$script:balloonCalls.Add(@{ Title = $title; Msg = $msg; Icon = [string]$icon })
    }
    $script:ni = $niMock
    try {
        # 1. All balloon notifications pass ToolTipIcon.None regardless of severity
        $null = Save-UiPrefs @{ notifications = $true }
        Show-TrayBalloon 2000 "app" "info" ([Windows.Forms.ToolTipIcon]::Info) $false
        Show-TrayBalloon 2000 "app" "warn" ([Windows.Forms.ToolTipIcon]::Warning) $false
        Show-TrayBalloon 2000 "app" "err" ([Windows.Forms.ToolTipIcon]::Error) $true
        Assert-True ($script:balloonCalls.Count -eq 3) "T34 emits all 3 balloons when notifications=true"
        Assert-True (@($script:balloonCalls | Where-Object { $_.Icon -ne "None" }).Count -eq 0) "T34 all balloons use ToolTipIcon.None"

        $script:balloonCalls.Clear()
        $null = Save-UiPrefs @{ notifications = $false }
        Show-TrayBalloon 2000 "app" "info" ([Windows.Forms.ToolTipIcon]::Info) $false
        Show-TrayBalloon 2000 "app" "err" ([Windows.Forms.ToolTipIcon]::Error) $true
        Assert-True ($script:balloonCalls.Count -eq 1 -and $script:balloonCalls[0].Icon -eq "None") "T34 notifications=false suppresses info and keeps iconless error"
    } finally {
        $env:LOCALAPPDATA = $savedLocalAppData
    }

    # Static check (AST): every direct ShowBalloonTip call in the tray and both controllers passes ToolTipIcon.None
    foreach ($rel in @("src\tray\tray.ps1", "src\tray\claude_ctl.ps1", "src\tray\codex_ctl.ps1")) {
        $fullPath = Join-Path $repoRoot $rel
        $astTokens = $null
        $astErrors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($fullPath, [ref]$astTokens, [ref]$astErrors)
        Assert-True ($astErrors.Count -eq 0) ("T34 parses cleanly: " + $rel)
        $calls = @($ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Member.Extent.Text -eq 'ShowBalloonTip' }, $true))
        Assert-True ($calls.Count -gt 0) ("T34 found ShowBalloonTip calls in " + $rel)
        foreach ($call in $calls) {
            Assert-True ($call.Arguments.Count -eq 4 -and $call.Arguments[3].Extent.Text -eq '[Windows.Forms.ToolTipIcon]::None') ("T34 ShowBalloonTip uses ToolTipIcon.None in " + $rel + " line " + $call.Extent.StartLineNumber)
        }
    }

    # 2. User-visible Claude naming unified to Claude Code
    $legacyPatterns = @(
        ("Claude " + (Chars @(0x7F51, 0x5173))),
        ("Claude " + (Chars @(0x76EE, 0x5F55))),
        ("Claude " + (Chars @(0x684C, 0x9762, 0x7248))),
        ("Claude " + (Chars @(0x6A21, 0x578B)) + " ID")
    )
    foreach ($rel in @(
        "src\tray\claude_ctl.ps1",
        "src\native-ui\HomeView.xaml",
        "src\native-ui\HomeView.xaml.cs",
        "src\native-ui\ClaudeSettingsView.Live.cs",
        "src\native-ui\MasterKeyDialog.xaml.cs",
        "src\native-ui\ModelEditorDialog.xaml"
    )) {
        $text = [IO.File]::ReadAllText((Join-Path $repoRoot $rel))
        Assert-True ($text.Contains("Claude Code")) ("T34 uses Claude Code in " + $rel)
        foreach ($lp in $legacyPatterns) {
            Assert-True (-not $text.Contains($lp)) ("T34 no legacy '" + $lp + "' in " + $rel)
        }
    }

    # 3. WinForms fallback Build-Menu & WinUI TrayMenuWindow structure symmetry
    function Get-ClaudeDesktopModeState {
        return @{ Mode = 'api'; CanSwitch = $true; Reason = ''; ModeItems = @(
            @{ ModeId = 'official'; Label = 'Claude login'; Enabled = $true; Checked = $false; Reason = '' },
            @{ ModeId = 'api'; Label = 'API'; Enabled = $true; Checked = $true; Reason = '' }) }
    }
    $script:claudeStatus = @{ Status = "healthy"; Summary = (Chars @(0x7F51, 0x5173, 0x8FD0, 0x884C, 0x4E2D)); Running = $true; CanControl = $true }
    $script:menu = New-Object System.Windows.Forms.ContextMenuStrip
    Build-Menu
    $claudeItem = $script:menu.Items[0]
    $codexItem = $script:menu.Items[1]
    Assert-True ($claudeItem.Text -eq "Claude Code" -and $claudeItem.DropDownItems.Count -eq 4) "T34 WinForms Claude Code submenu has status, action, separator, and modes"
    $wordRestart = Chars @(0x91CD, 0x542F, 0x7F51, 0x5173)
    $wordRunMode = Chars @(0x8FD0, 0x884C, 0x6A21, 0x5F0F)
    Assert-True ($claudeItem.DropDownItems[1].Text -eq $wordRestart) "T34 WinForms Claude Code shows single restart item when running"
    Assert-True ($claudeItem.DropDownItems[2] -is [System.Windows.Forms.ToolStripSeparator] -and $claudeItem.DropDownItems[3].Text -eq $wordRunMode -and $claudeItem.DropDownItems[3].DropDownItems.Count -eq 2) "T34 WinForms Claude nests two modes"
    Assert-True ($codexItem.Text -eq "Codex" -and $codexItem.DropDownItems.Count -ge 4) "T34 WinForms Codex submenu has status, action, separator, and mode submenu"
    Assert-True ($codexItem.DropDownItems[2] -is [System.Windows.Forms.ToolStripSeparator]) "T34 WinForms Codex separator separates mode submenu"
    Assert-True ($codexItem.DropDownItems[3].Text -eq $wordRunMode -and $codexItem.DropDownItems[3].DropDownItems.Count -ge 2) "T34 WinForms Codex nests modes under Run Mode submenu"

    $trayWinCs = [IO.File]::ReadAllText((Join-Path $repoRoot "src\native-ui\TrayMenuWindow.cs"))
    Assert-True ($trayWinCs.Contains("hookCodexModeSubmenu") -and $trayWinCs.Contains("CollapseSubmenu(hookCodexModeSubmenu)")) "T34 TrayMenuWindow collapses tertiary mode submenu on Esc"
    Assert-True ($trayWinCs.Contains("modeMenu.Loaded += (_, _) => onPromote();") -and $trayWinCs.Contains("modeMenu.PointerEntered += (_, _) => onPromote();")) "T34 TrayMenuWindow promotes tertiary mode submenu topmost"
}

# ================================================================ T35
Run-Case "T35" {
    $tray = [IO.File]::ReadAllText((Join-Path $srcDir "tray.ps1"))
    $installer = [IO.File]::ReadAllText((Join-Path $projectRoot "tools\Build-Installer.ps1"))
    $worker = (Get-Command Get-WorkerFunctionTexts).ScriptBlock.ToString()
    $workerList = [regex]::Match($worker, 'foreach \(\$file in @\(([^)]+)\)\)').Groups[1].Value
    $packageList = [regex]::Match($installer, 'foreach \(\$name in @\(([^)]+)\)\)').Groups[1].Value
    foreach ($name in @("claude_ctl.ps1", "codex_ctl.ps1")) {
        $path = Join-Path $srcDir $name
        Assert-True (Test-Path -LiteralPath $path -PathType Leaf) ("controller exists: " + $name)
        $bytes = [IO.File]::ReadAllBytes($path)
        Assert-True ($bytes.Length -gt 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191) ("UTF-8 BOM: " + $name)
        $null = [Text.UTF8Encoding]::new($false, $true).GetString($bytes)
        $load = '. ([scriptblock]::Create([IO.File]::ReadAllText((Join-Path $script:appDir "' + $name + '"))))'
        Assert-True ($tray.Contains($load)) ("tray loads " + $name)
        Assert-True ($workerList.Contains('"' + $name + '"')) ("worker loads " + $name)
        Assert-True ($packageList.Contains("'" + $name + "'")) ("installer includes " + $name)
    }
    $controller = [IO.File]::ReadAllText((Join-Path $srcDir "codex_ctl.ps1"))
    foreach ($function in @('Send-CodexManageResult', 'New-CodexStatusResult', 'Handle-CodexManageRequest', 'Start-CodexControl', 'Complete-CodexControl')) {
        $definition = '(?m)^\s*function\s+' + $function + '\b'
        Assert-True ($tray -notmatch $definition -and $controller -match $definition) ("controller owns " + $function)
    }
    Assert-True ($tray.Contains('try { Complete-CodexControl }')) "tray still completes jobs on the timer"
}

# ================================================================ T36
Run-Case "T36" {
    $fx = Initialize-Case "T36-claude-control-plane"
    foreach ($name in @('Get-ClaudeGatewayControlToken', 'Invoke-ClaudeGatewayControl', 'Invoke-ClaudeGatewayReload')) {
        Assert-True ([bool](Get-Command $name -ErrorAction SilentlyContinue)) ("Claude control function: " + $name)
    }
    $stop = (Get-Command Stop-ClaudeGateway).ScriptBlock.ToString()
    $manage = (Get-Command Handle-ClaudeManageRequest).ScriptBlock.ToString()
    $worker = (Get-Command Start-ClaudeControl).ScriptBlock.ToString()
    Assert-True ($stop.Contains("Invoke-ClaudeGatewayControl 'shutdown'") -and $stop.IndexOf("Invoke-ClaudeGatewayControl 'shutdown'") -lt $stop.IndexOf('.Kill()')) "shutdown precedes identity-checked kill"
    Assert-True ($manage.Contains("'reload'") -and $worker.Contains("'reload'") -and $worker.Contains('Invoke-ClaudeGatewayReload')) "reload is routed through the worker"

    $previousLocal = $env:LOCALAPPDATA
    try {
        $env:LOCALAPPDATA = Join-Path $fx.Dir 'local'
        $dir = Join-Path $env:LOCALAPPDATA 'SwopWay'
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $runtime = Join-Path $dir 'claude-runtime.json'
        $identity = @{ State = 'Owned'; Pid = 123; StartTicks = '456'; Port = 14100 }
        $doc = @{ pid = 123; startTicks = '456'; port = 14100; controlTokenDpapi = (Protect-LiteGatewaySecret 'fixture-control-token') }
        Write-Utf8 $runtime (ConvertTo-Json $doc)
        Assert-True (-not (Read-Text $runtime).Contains('fixture-control-token')) "runtime control token is encrypted"
        Assert-True ((Get-ClaudeGatewayControlToken $identity) -ceq 'fixture-control-token') "owned identity decrypts control token"
        foreach ($bad in @(
            @{ State = 'UnknownOrOccupied'; Pid = 123; StartTicks = '456'; Port = 14100 },
            @{ State = 'Owned'; Pid = 124; StartTicks = '456'; Port = 14100 },
            @{ State = 'Owned'; Pid = 123; StartTicks = '457'; Port = 14100 },
            @{ State = 'Owned'; Pid = 123; StartTicks = '456'; Port = 14101 }
        )) { Assert-True (-not (Get-ClaudeGatewayControlToken $bad)) "unverified identity cannot read control token" }
        $doc.controlTokenDpapi = 'invalid'
        Write-Utf8 $runtime (ConvertTo-Json $doc)
        Assert-True (-not (Get-ClaudeGatewayControlToken $identity)) "invalid protected control token is rejected"
    } finally { $env:LOCALAPPDATA = $previousLocal }

    $reloadImpl = (Get-Command Invoke-ClaudeGatewayReload).ScriptBlock
    function Invoke-ClaudeGatewayControl { return @{ Ok = $false; Status = 409; Error = 'fixture'; NoToken = $false } }
    $result = & $reloadImpl
    Assert-True (-not $result.Ok -and $result.NeedsRestart -and [string]$result.Error) "port change requires restart"

    # Use the original source because the local reload double shadows the name.
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $srcDir 'claude_ctl.ps1'), [ref]$tokens, [ref]$errors)
    $definition = $ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-ClaudeGatewayControl' }, $true)[0]
    $original = $definition.Extent.Text -replace '^function Invoke-ClaudeGatewayControl', 'function Invoke-OriginalClaudeGatewayControl'
    . ([scriptblock]::Create($original))
    $script:tokenReads = 0
    $script:controlIdentityReads = 0
    function Get-ClaudeGatewayIdentity { $script:controlIdentityReads++; return @{ State='Owned'; Pid=124; StartTicks='457'; Port=14100 } }
    function Get-ClaudeGatewayControlToken { $script:tokenReads++; return 'fixture-control-token' }
    $expected = @{ State='Owned'; Pid=123; StartTicks='456'; Port=14100 }
    $result = Invoke-OriginalClaudeGatewayControl 'shutdown' 'POST' 2000 $expected
    Assert-True (-not $result.Ok -and $script:controlIdentityReads -eq 1 -and $script:tokenReads -eq 0) "changed identity is rejected before sending control token"

    $stopImpl = (Get-Command Stop-ClaudeGateway).ScriptBlock
    $script:identityReads = 0
    function Get-ClaudeGatewayIdentity {
        $script:identityReads++
        if ($script:identityReads -eq 1) { return @{ State='Owned'; Pid=123; StartTicks='456'; Port=14100; Process=$null } }
        return @{ State='Owned'; Pid=124; StartTicks='457'; Port=14100; Process=$null }
    }
    $result = & $stopImpl
    Assert-True (-not $result.Ok -and -not $result.Stopped -and $script:identityReads -eq 2) "fallback refuses process replacement after recheck"
}

# ================================================================ T37
Run-Case "T37" {
    $fx = Initialize-Case "T37-single-channel-and-auto-reload"
    $repoRoot = Split-Path -Parent (Split-Path -Parent $srcDir)

    # 1. Static single-channel guard in src/native-ui
    $uiDir = Join-Path $repoRoot "src\native-ui"
    foreach ($f in (Get-ChildItem -LiteralPath $uiDir -File -Filter "*.cs")) {
        $text = [IO.File]::ReadAllText($f.FullName)
        Assert-True (-not $text.Contains("claude-bridge")) ("T37 no claude-bridge in " + $f.Name)
    }
    $clientCs = [IO.File]::ReadAllText((Join-Path $uiDir "ClaudeSettingsClient.cs"))
    Assert-True (-not $clientCs.Contains("Process.Start")) "T37 ClaudeSettingsClient never spawns subprocesses"
    $liveCs = [IO.File]::ReadAllText((Join-Path $uiDir "ClaudeSettingsView.Live.cs"))
    Assert-True (-not $liveCs.Contains("healthClient")) "T37 ClaudeSettingsView.Live removes unused healthClient"
    $wordAskRestart = Chars @(0x662F, 0x5426, 0x7ACB, 0x5373, 0x91CD, 0x542F, 0x7F51, 0x5173)
    Assert-True (-not $liveCs.Contains($wordAskRestart)) "T37 ClaudeSettingsView.Live removes restart confirmation popup"

    # 2. tray.ps1 routes claudeSettings and openClaudeLog
    $trayText = [IO.File]::ReadAllText((Join-Path $repoRoot "src\tray\tray.ps1"))
    Assert-True ($trayText.Contains('"claudeSettings" { Handle-ClaudeSettingsRequest $msg }')) "T37 tray.ps1 routes claudeSettings"
    Assert-True ($trayText.Contains('"openClaudeLog"')) "T37 tray.ps1 routes openClaudeLog"

    # 3. Host dispatch, queueing, and auto-reload logic (isolated mocks)
    foreach ($fn in @('Invoke-ClaudeBridge', 'Send-ClaudeSettingsResult', 'Handle-ClaudeSettingsRequest', 'Start-ClaudeSettings')) {
        Assert-True ([bool](Get-Command $fn -ErrorAction SilentlyContinue)) ("T37 function exists: " + $fn)
    }
    $script:sentUi = New-Object System.Collections.ArrayList
    $script:claudeJob = $null
    $script:claudeQueuedControl = $null
    $script:claudeQueuedSettings = New-Object System.Collections.ArrayList
    $script:claudeStatusWaiters = New-Object System.Collections.ArrayList
    $script:claudeStatus = $null
    $script:exitPending = $false
    $script:testReloadCalls = 0
    function Send-NativeUi($message) { [void]$script:sentUi.Add($message); return $true }
    function Build-Menu { }

    # 3a. Invalid action rejected immediately
    Handle-ClaudeSettingsRequest @{ requestId = 501; action = 'exec_shell'; payload = '{}' }
    $r501 = @($script:sentUi | Where-Object { $_.type -eq 'claudeSettingsResult' -and [int]$_.requestId -eq 501 })
    Assert-True ($r501.Count -eq 1 -and -not [bool]$r501[0].ok) "T37 invalid action rejected"

    # 3b. Status poll in progress queues claudeSettings(list) without false busy
    $script:claudeJob = @{ Action = 'status'; RequestId = 0; Handle = $null }
    Handle-ClaudeSettingsRequest @{ requestId = 502; action = 'list'; payload = '{"protocol":1,"action":"list","args":{}}' }
    Assert-True ($script:claudeQueuedSettings.Count -eq 1 -and $script:claudeQueuedSettings[0].Action -eq 'list') "T37 list queued behind status poll"
    $script:claudeJob = $null
    $script:claudeQueuedSettings.Clear()

    # 3c. Extract Start-ClaudeSettings worker scriptblock and test list / save_model(Owned) / save_model(NeedsRestart) / save_model(Stopped)
    $startSrc = (Get-Command Start-ClaudeSettings).ScriptBlock.ToString()
    $m = [regex]::Match($startSrc, "(?s)\`$worker\s*=\s*@'\r?\n(.*?)\r?\n'@")
    Assert-True $m.Success "T37 extracted Start-ClaudeSettings worker script"
    $workerSb = [scriptblock]::Create($m.Groups[1].Value)

    # list -> does not trigger reload
    function Invoke-ClaudeBridge($p, $mut) { return @{ Ok = $true; RawJson = '{"protocol":1,"ok":true,"data":{}}'; BridgeOk = $true; Error = '' } }
    function Get-ClaudeDesktopModeState { return @{ Mode = 'api'; CanSwitch = $true; Reason = ''; ModeItems = @() } }
    function Get-ClaudeGatewayIdentity { return @{ State = 'Owned'; Pid = 100; StartTicks = '1'; Port = 4100 } }
    function Get-ClaudeGatewayReadiness($t) { return @{ Reachable = $true; Status = 'healthy'; Summary = 'ok' } }
    function Invoke-ClaudeGatewayReload { $script:testReloadCalls++; return @{ Ok = $true; Error = '' } }

    $box1 = @{ Done = $false; Result = $null; Error = '' }
    & $workerSb $box1 'list' '{"protocol":1,"action":"list","args":{}}' $false $false
    Assert-True ($box1.Result.Ok -and -not $box1.Result.Reloaded -and $script:testReloadCalls -eq 0) "T37 list does not trigger reload"

    # save_model when Owned -> triggers reload -> Reloaded=$true
    $box2 = @{ Done = $false; Result = $null; Error = '' }
    & $workerSb $box2 'save_model' '{"protocol":1,"action":"save_model","args":{}}' $true $true
    Assert-True ($box2.Result.Ok -and $box2.Result.Reloaded -and -not $box2.Result.NeedsRestart -and $script:testReloadCalls -eq 1) "T37 save_model auto-reloads when Owned"

    # save_model when reload fails (409 port changed) -> NeedsRestart=$true
    function Invoke-ClaudeGatewayReload { return @{ Ok = $false; NeedsRestart = $true; Error = 'port changed' } }
    $box3 = @{ Done = $false; Result = $null; Error = '' }
    & $workerSb $box3 'save_model' '{"protocol":1,"action":"save_model","args":{}}' $true $true
    Assert-True ($box3.Result.Ok -and -not $box3.Result.Reloaded -and $box3.Result.NeedsRestart -and $box3.Result.ReloadMessage -eq 'port changed') "T37 save_model flags NeedsRestart on reload failure"

    # save_model when Stopped -> no reload, no error
    function Get-ClaudeGatewayIdentity { return @{ State = 'Stopped'; Pid = 0; StartTicks = ''; Port = 4100 } }
    $script:stoppedReloadCalls = 0
    function Invoke-ClaudeGatewayReload { $script:stoppedReloadCalls++; return @{ Ok = $true } }
    $box4 = @{ Done = $false; Result = $null; Error = '' }
    & $workerSb $box4 'save_model' '{"protocol":1,"action":"save_model","args":{}}' $true $true
    Assert-True ($box4.Result.Ok -and -not $box4.Result.Reloaded -and -not $box4.Result.NeedsRestart -and $script:stoppedReloadCalls -eq 0) "T37 save_model skips reload when Stopped"
    function Get-ClaudeDesktopModeState { return @{ Mode = 'official'; CanSwitch = $true; Reason = ''; ModeItems = @() } }
    function Get-ClaudeGatewayIdentity { return @{ State = 'Owned'; Pid = 100; StartTicks = '1'; Port = 4100 } }
    $box5 = @{ Done = $false; Result = $null; Error = '' }
    & $workerSb $box5 'save_model' '{"protocol":1,"action":"save_model","args":{}}' $true $true
    Assert-True ($box5.Result.Ok -and $box5.Result.Mode -eq 'official' -and -not $box5.Result.Reloaded -and $script:stoppedReloadCalls -eq 0) "T37 official mode skips reload even when gateway is owned"
}

# ================================================================ T38
Run-Case "T38" {
    Add-Type -AssemblyName System.Windows.Forms
    $fx = Initialize-Case "T38-claude-desktop-modes"
    $portImpl = (Get-Command Get-ClaudeGatewayPort).ScriptBlock
    $lgGatewayDir = Join-Path $projectRoot 'runtime\gateway'
    $lgClaudeConfigPath = Join-Path $fx.Dir 'claude-port.yaml'
    $portConfig = @'
version: 1
server:
  host: 127.0.0.1
  port: 4100
  default_anthropic_version: "2023-06-01"
secrets:
  backend: dpapi
  file: fixture.dpapi
models:
  claude-fixture:
    upstream_model: fixture
    api_base: https://example.test
'@
    Write-Utf8 $lgClaudeConfigPath $portConfig
    $script:claudePortCache = $null
    Assert-True ((& $portImpl) -eq 4100) 'T38 packaged port reader initializes cache'
    $cacheBefore = $script:claudePortCache
    Assert-True ((& $portImpl) -eq 4100 -and [object]::ReferenceEquals($cacheBefore, $script:claudePortCache)) 'T38 unchanged config reuses port cache'
    $lastWrite = [IO.File]::GetLastWriteTimeUtc($lgClaudeConfigPath)
    Write-Utf8 $lgClaudeConfigPath ($portConfig.Replace('port: 4100', 'port: 4101'))
    [IO.File]::SetLastWriteTimeUtc($lgClaudeConfigPath, $lastWrite)
    Assert-True ((& $portImpl) -eq 4101 -and -not [object]::ReferenceEquals($cacheBefore, $script:claudePortCache)) 'T38 same-size and same-timestamp config changes invalidate port cache'
    $cacheWorker = @'
param($box)
$box.Result = [int]$script:claudePortCache.Port
$box.Done = $true
'@
    $cacheJob = New-WorkerJob $cacheWorker @()
    try {
        $wait = [Diagnostics.Stopwatch]::StartNew()
        while (-not $cacheJob.Handle.IsCompleted -and $wait.Elapsed.TotalSeconds -lt 10) { Start-Sleep -Milliseconds 50 }
        Assert-True $cacheJob.Handle.IsCompleted 'T38 cache worker completes'
        $null = $cacheJob.PS.EndInvoke($cacheJob.Handle)
        Assert-True ([int]$cacheJob.Box.Result -eq 4101) 'T38 worker receives the current port cache'
    } finally {
        $cacheJob.PS.Dispose(); $cacheJob.Runspace.Close(); $cacheJob.Runspace.Dispose()
    }
    $script:claudePortCache = $null
    $script:testHooks = @{ ClaudePolicyManaged = $false }
    $script:claudeConfigLibraryDir = Join-Path $fx.Dir 'library'
    New-Item -ItemType Directory -Path $script:claudeConfigLibraryDir | Out-Null
    function Get-ClaudeGatewayPort { return 4100 }
    $metaPath = Join-Path $script:claudeConfigLibraryDir '_meta.json'
    $entryPath = Join-Path $script:claudeConfigLibraryDir 'entry.json'
    $state = Get-ClaudeDesktopModeState
    Assert-True ($state.Mode -eq 'official' -and $state.CanSwitch -and $state.ModeItems.Count -eq 2) 'T38 missing library metadata is official'
    Write-Utf8 $entryPath '{"inferenceProvider":"gateway","inferenceGatewayBaseUrl":"http://localhost:4100/"}'
    Write-Utf8 $metaPath '{"entries":[{"id":"entry","name":"fixture"}],"appliedId":"entry"}'
    Assert-True ((Get-ClaudeDesktopModeState).Mode -eq 'api') 'T38 exact loopback entry is API'
    Write-Utf8 $entryPath '{"inferenceProvider":"gateway","inferenceGatewayBaseUrl":"http://example.test:4100/"}'
    Assert-True ((Get-ClaudeDesktopModeState).Mode -eq 'unmanaged') 'T38 external entry is unmanaged'
    Write-Utf8 $entryPath '{"inferenceProvider":"gateway","inferenceGatewayBaseUrl":"http://127.1:4100/"}'
    Assert-True ((Get-ClaudeDesktopModeState).Mode -eq 'unmanaged') 'T38 abbreviated loopback is not accepted as a managed origin'
    Write-Utf8 $metaPath '{broken'
    Assert-True ((Get-ClaudeDesktopModeState).Mode -eq 'corrupt') 'T38 corrupt metadata fails closed'
    $script:testHooks.ClaudePolicyManaged = $true
    Assert-True ((Get-ClaudeDesktopModeState).Mode -eq 'policy') 'T38 policy overrides metadata'
    $script:testHooks.ClaudePolicyManaged = $false
    Write-Utf8 $metaPath '{"entries":[],"appliedId":null}'
    $script:claudeJob = $null; $script:claudeStatusWaiters = New-Object System.Collections.ArrayList
    $script:sentUi = New-Object System.Collections.ArrayList
    function Send-NativeUi($message) { [void]$script:sentUi.Add($message); return $true }
    Handle-ClaudeManageRequest @{ action = 'start'; requestId = 1 }
    Handle-ClaudeManageRequest @{ action = 'restart'; requestId = 2 }
    Assert-True (@($script:sentUi | Where-Object { $_.type -eq 'claudeManageResult' -and -not $_.ok }).Count -eq 2 -and -not $script:claudeJob) 'T38 official mode rejects start and restart'

    $processImpl = (Get-Command Get-ClaudeDesktopProcesses).ScriptBlock
    $expected = Join-Path $fx.Dir 'app\Claude.exe'
    $other = Join-Path $fx.Dir 'cli\Claude.exe'
    function Get-Process { return @([pscustomobject]@{ Id = 41; Path = $expected }, [pscustomobject]@{ Id = 42; Path = $other }) }
    $matched = @(& $processImpl @{ ExePath = $expected })
    Assert-True ($matched.Count -eq 1 -and $matched[0].Id -eq 41) 'T38 matches only the desktop executable path'

    # Exercise the production snapshot checker with inert process objects.
    $script:fakeClaudeProcesses = @([pscustomobject]@{ Id = 41; MainWindowHandle = [IntPtr]::Zero; Ticks = '111' })
    $script:testHooks.ClaudeGetProcesses = { param($info) return $script:fakeClaudeProcesses }
    $script:testHooks.ClaudeGetProcessStartTicks = { param($proc) return $proc.Ticks }
    $snapshot = Get-ClaudeDesktopProcessSnapshot @{ ExePath = $expected }
    Assert-True ($snapshot.Ok -and $snapshot.Items.Count -eq 1 -and $snapshot.Items[0].StartTicks -eq '111') 'T38 captures desktop identity'
    $script:fakeClaudeProcesses = @([pscustomobject]@{ Id = 42; MainWindowHandle = [IntPtr]::Zero; Ticks = '222' })
    $check = Stop-ClaudeDesktopGracefully @{ ExePath = $expected } $snapshot.Items 0
    Assert-True (-not $check.Ok -and $check.Code -eq 'CLIENT_REPLACED') 'T38 new desktop instance cancels'
    $script:fakeClaudeProcesses = @([pscustomobject]@{ Id = 41; MainWindowHandle = [IntPtr]::Zero; Ticks = '222' })
    $check = Stop-ClaudeDesktopGracefully @{ ExePath = $expected } $snapshot.Items 0
    Assert-True (-not $check.Ok -and $check.Code -eq 'CLIENT_REPLACED') 'T38 PID reuse cancels'
    $script:fakeClaudeProcesses = @([pscustomobject]@{ Id = 41; MainWindowHandle = [IntPtr]::Zero; Ticks = '' })
    $check = Stop-ClaudeDesktopGracefully @{ ExePath = $expected } $snapshot.Items 0
    Assert-True (-not $check.Ok -and $check.Code -eq 'CLIENT_UNVERIFIED' -and -not (Get-ClaudeDesktopProcessSnapshot @{ ExePath = $expected }).Ok) 'T38 unreadable identity cancels'
    $script:fakeClaudeProcesses = @([pscustomobject]@{ Id = 41; MainWindowHandle = [IntPtr]::Zero; Ticks = '111' })
    $script:fakeKilled = $false
    $script:fakeClaudeProcesses[0] | Add-Member ScriptMethod Kill { $script:fakeKilled = $true }
    $check = Stop-ClaudeDesktopGracefully @{ ExePath = $expected } $snapshot.Items 0
    Assert-True (-not $check.Ok -and $check.Code -eq 'CLIENT_TIMEOUT' -and -not $script:fakeKilled) 'T38 timeout never kills desktop'
    $script:testHooks.Remove('ClaudeGetProcesses'); $script:testHooks.Remove('ClaudeGetProcessStartTicks')

    $switchImpl = (Get-Command Invoke-ClaudeModeSwitch).ScriptBlock
    $script:modeSteps = New-Object System.Collections.ArrayList
    function Reset-ClaudeModeFixture {
        $script:modeSteps.Clear(); $script:modeFixture = 'official'; $script:desktopRunning = $true
        $script:failStart = $false; $script:failSwitch = $false; $script:failReload = $false; $script:failStop = $false
        $script:masterFixture = $true; $script:gatewayFixture = 'Stopped'; $script:gatewayPid = 100; $script:gatewayTicks = '111'; $script:gatewayPort = 4100
        $script:desktopFailure = ''; $script:replaceGateway = $false; $script:afterFailureMode = ''; $script:externalStart = $false
    }
    function Get-ClaudeDesktopModeState { return @{ Mode = $script:modeFixture; CanSwitch = ($script:modeFixture -in @('official','api')); Reason = ''; ModeItems = @() } }
    function Get-ClaudeDesktopAppInfo { return @{ ExePath = 'fixture'; IsMsix = $true } }
    function Get-ClaudeDesktopProcessSnapshot($info) {
        if ($script:desktopFailure -eq 'CLIENT_UNVERIFIED') { return @{ Ok = $false; Code = 'CLIENT_UNVERIFIED'; Items = @() } }
        if ($script:desktopRunning) { return @{ Ok = $true; Items = @(@{ Id = 41; StartTicks = '1'; ExePath = 'fixture' }) } }
        return @{ Ok = $true; Items = @() }
    }
    function Get-ClaudeGatewayIdentity { return @{ State = $script:gatewayFixture; Pid = $script:gatewayPid; StartTicks = $script:gatewayTicks; Port = $script:gatewayPort } }
    function Stop-ClaudeDesktopGracefully($info, $approved) {
        [void]$script:modeSteps.Add('stop-desktop')
        if ($script:desktopFailure) { return @{ Ok = $false; Code = $script:desktopFailure; Error = 'fixture desktop failure' } }
        return @{ Ok = $true; Error = '' }
    }
    function Start-ClaudeDesktop($info) { [void]$script:modeSteps.Add('start-desktop'); return @{ Ok = $true; Error = '' } }
    function Start-ClaudeGateway {
        [void]$script:modeSteps.Add('start-gateway')
        if ($script:failStart) { return @{ Ok = $false; Error = 'fixture failure' } }
        $isNew = ($script:gatewayFixture -eq 'Stopped'); $script:gatewayFixture = 'Owned'
        return @{ Ok = $true; Started = ($isNew -and -not $script:externalStart); StartedIdentity = (Get-ClaudeGatewayIdentity); Error = '' }
    }
    function Invoke-ClaudeGatewayReload { [void]$script:modeSteps.Add('reload'); return @{ Ok = (-not $script:failReload); Error = 'fixture failure' } }
    function Stop-ClaudeGateway($identity) {
        [void]$script:modeSteps.Add('stop-gateway')
        if ($script:failStop) { return @{ Ok = $false; Error = 'fixture stop failure' } }
        $script:gatewayFixture = 'Stopped'; return @{ Ok = $true; Error = '' }
    }
    function Invoke-ClaudeBridge($request, $mut) {
        $doc = $request | ConvertFrom-Json
        if ($doc.action -eq 'list') {
            [void]$script:modeSteps.Add('preflight')
            $data = @{ ok = $true; data = @{ initialized = $true; master_valid = $script:masterFixture; models = @(@{ has_key = $true }) } } | ConvertTo-Json -Compress -Depth 5
            return @{ Ok = $true; BridgeOk = $true; RawJson = $data }
        }
        [void]$script:modeSteps.Add('switch')
        if ($script:failSwitch) {
            if ($script:replaceGateway) { $script:gatewayPid++; $script:gatewayTicks = '222' }
            if ($script:afterFailureMode) { $script:modeFixture = $script:afterFailureMode }
            return @{ Ok = $true; BridgeOk = $false; RawJson = '{"error":{"message":"fixture failure"}}' }
        }
        $script:modeFixture = [string]$doc.args.target_mode
        return @{ Ok = $true; BridgeOk = $true; RawJson = '{"ok":true}' }
    }
    Reset-ClaudeModeFixture
    $result = & $switchImpl 'api'
    Assert-True ($result.Ok -and $script:modeFixture -eq 'api' -and $script:gatewayFixture -eq 'Owned' -and ($script:modeSteps -join ',') -eq 'preflight,start-gateway,stop-desktop,switch,start-desktop') 'T38 API switch succeeds'
    Reset-ClaudeModeFixture; $script:failStart = $true
    $result = & $switchImpl 'api'
    Assert-True (-not $result.Ok -and ($script:modeSteps -join ',') -eq 'preflight,start-gateway') 'T38 failed gateway start never stops desktop or writes metadata'
    Reset-ClaudeModeFixture; $script:masterFixture = $false
    $result = & $switchImpl 'api'
    Assert-True (-not $result.Ok -and ($script:modeSteps -join ',') -eq 'preflight') 'T38 invalid master rejects switch before gateway or desktop changes'
    Reset-ClaudeModeFixture; $script:gatewayFixture = 'Owned'; $script:failReload = $true
    $result = & $switchImpl 'api'
    Assert-True (-not $result.Ok -and ($script:modeSteps -join ',') -eq 'preflight,start-gateway,reload') 'T38 owned gateway reload failure leaves desktop and metadata untouched'
    foreach ($code in @('CLIENT_TIMEOUT', 'CLIENT_REPLACED', 'CLIENT_UNVERIFIED')) {
        Reset-ClaudeModeFixture; $script:desktopFailure = $code
        $result = & $switchImpl 'api'
        Assert-True (-not $result.Ok -and $result.Code -eq $code -and $script:modeFixture -eq 'official' -and $script:gatewayFixture -eq 'Stopped' -and -not $script:modeSteps.Contains('switch') -and -not $script:modeSteps.Contains('start-desktop') -and $script:modeSteps.Contains('stop-gateway')) ('T38 rollback after ' + $code)
    }
    Reset-ClaudeModeFixture; $script:failSwitch = $true
    $result = & $switchImpl 'api'
    Assert-True (-not $result.Ok -and $script:gatewayFixture -eq 'Stopped' -and ($script:modeSteps -join ',') -eq 'preflight,start-gateway,stop-desktop,switch,start-desktop,stop-gateway') 'T38 failed switch restarts desktop and rolls back new gateway'
    Reset-ClaudeModeFixture; $script:failSwitch = $true; $script:gatewayFixture = 'Owned'
    $result = & $switchImpl 'api'
    Assert-True (-not $result.Ok -and $script:gatewayFixture -eq 'Owned' -and -not $script:modeSteps.Contains('stop-gateway')) 'T38 failed switch preserves previous gateway'
    Reset-ClaudeModeFixture; $script:failSwitch = $true; $script:replaceGateway = $true
    $result = & $switchImpl 'api'
    Assert-True (-not $result.Ok -and $script:gatewayFixture -eq 'Owned' -and -not $script:modeSteps.Contains('stop-gateway') -and $result.Error.Length -gt 15) 'T38 failed switch preserves replaced gateway and warns'
    Reset-ClaudeModeFixture; $script:failSwitch = $true; $script:externalStart = $true
    $result = & $switchImpl 'api'
    Assert-True (-not $result.Ok -and $script:gatewayFixture -eq 'Owned' -and -not $script:modeSteps.Contains('stop-gateway') -and $result.Error.Length -gt 15) 'T38 failed switch preserves concurrently started gateway'
    Reset-ClaudeModeFixture; $script:failSwitch = $true; $script:afterFailureMode = 'corrupt'
    $result = & $switchImpl 'api'
    Assert-True (-not $result.Ok -and $script:gatewayFixture -eq 'Owned' -and -not $script:modeSteps.Contains('stop-gateway')) 'T38 uncertain effective mode preserves gateway'
    Reset-ClaudeModeFixture; $script:desktopFailure = 'CLIENT_TIMEOUT'; $script:failStop = $true
    $result = & $switchImpl 'api'
    $warningText = Chars @(0x8d26,0x53f7,0x767b,0x5f55,0xff0c,0x7f51,0x5173,0x4ecd,0x5728,0x8fd0,0x884c)
    $warning = Add-ClaudeModeToStatus @{ Running = $true; CanControl = $false } (Get-ClaudeDesktopModeState)
    Assert-True (-not $result.Ok -and $result.Error.Length -gt 30 -and $warning.Running -and $warning.CanControl -and $warning.Summary -eq $warningText) 'T38 failed rollback exposes recoverable residual gateway'
    Reset-ClaudeModeFixture; $script:modeFixture = 'api'; $script:gatewayFixture = 'Owned'; $script:failStop = $true
    $result = & $switchImpl 'official'
    $warning = Add-ClaudeModeToStatus @{ Running = $true; CanControl = $false } (Get-ClaudeDesktopModeState)
    Assert-True (-not $result.Ok -and $script:modeFixture -eq 'official' -and $warning.Running -and $warning.CanControl -and $warning.Summary -eq $warningText) 'T38 official switch stop failure exposes residual gateway'
    Reset-ClaudeModeFixture; $script:modeFixture = 'api'; $script:gatewayFixture = 'Owned'
    $result = & $switchImpl 'official'
    Assert-True ($result.Ok -and ($script:modeSteps -join ',') -eq 'stop-desktop,switch,stop-gateway,start-desktop') 'T38 official mode stops gateway after configuration switch'
    Reset-ClaudeModeFixture; $script:modeFixture = 'api'; $script:gatewayFixture = 'Owned'; $script:desktopRunning = $false
    $result = & $switchImpl 'official'
    Assert-True ($result.Ok -and ($script:modeSteps -join ',') -eq 'switch,stop-gateway') 'T38 previously stopped desktop remains stopped'

    # Execute the real background worker against controlled identity fixtures.
    $startSrc = (Get-Command Start-ClaudeControl).ScriptBlock.ToString()
    $m = [regex]::Match($startSrc, "(?s)\`$worker\s*=\s*@'\r?\n(.*?)\r?\n'@")
    Assert-True $m.Success 'T38 extracted Claude control worker'
    $worker = [scriptblock]::Create($m.Groups[1].Value)
    function Initialize-WorkerTestHooks { }
    function Get-ClaudeGatewayReadiness($timeout) { return @{ Reachable = $true; Status = 'healthy'; Summary = 'ok' } }
    Reset-ClaudeModeFixture; $script:gatewayFixture = 'Owned'
    $box = @{ Done = $false; Result = $null; Error = '' }; & $worker $box 'stop' ''
    Assert-True ($box.Result.Ok -and $script:gatewayFixture -eq 'Stopped') 'T38 stop worker stops verified owned gateway'
    Reset-ClaudeModeFixture; $script:gatewayFixture = 'UnknownOrOccupied'
    $box = @{ Done = $false; Result = $null; Error = '' }; & $worker $box 'stop' ''
    Assert-True (-not $box.Result.Ok -and -not $script:modeSteps.Contains('stop-gateway')) 'T38 stop worker preserves unknown listener'
    Reset-ClaudeModeFixture
    $box = @{ Done = $false; Result = $null; Error = '' }; & $worker $box 'stop' ''
    Assert-True ($box.Result.Ok -and -not $script:modeSteps.Contains('stop-gateway')) 'T38 stop worker accepts stopped gateway'
    $script:queuedAction = ''
    function Start-ClaudeControl($action, $requestId, $reply) { $script:queuedAction = $action; return $true }
    $script:claudeJob = $null
    Handle-ClaudeManageRequest @{ action = 'stop'; requestId = 3 }
    Assert-True ($script:queuedAction -eq 'stop') 'T38 official mode accepts stop request'
    $script:claudeStatus = @{ Status = 'Owned'; Summary = 'fixture'; Running = $true; CanControl = $true }
    function Get-MenuSnapshot { return @{} }
    $menuSnapshot = Get-UnifiedMenuSnapshot
    Assert-True ($menuSnapshot.ClaudeRunning -and $menuSnapshot.ClaudeCanControl -and $menuSnapshot.ClaudeSummary -eq $warningText) 'T38 official tray snapshot exposes residual gateway'
    $script:sentUi.Clear(); $script:menuBuilds = 0; $script:exitPending = $true
    function Build-Menu { $script:menuBuilds++ }
    function Show-TrayBalloon($timeout, $title, $message, $icon, $isError) { }
    $script:claudeJob = @{ Action = 'stop'; RequestId = 3; Reply = $true; Handle = @{ IsCompleted = $true }; PS = $null; Runspace = $null;
        Box = @{ Result = @{ Ok = $true; Error = ''; Message = ''; Status = 'Stopped'; Summary = 'fixture'; Running = $false; CanControl = $false; Mode = 'official'; ModeItems = @() } } }
    Complete-ClaudeControl
    Assert-True (@($script:sentUi | Where-Object { $_.type -eq 'claudeStatusPush' -and $_.claudeMode -eq 'official' -and -not $_.claudeRunning }).Count -eq 1 -and $script:menuBuilds -eq 1) 'T38 successful official stop pushes status and refreshes menu'

    $trayWin = [IO.File]::ReadAllText((Join-Path $projectRoot 'src\native-ui\TrayMenuWindow.cs'))
    Assert-True ($trayWin.Contains('CollapseSubmenu(hookClaudeModeSubmenu)') -and $trayWin.Contains('modeMenu.PointerEntered += (_, _) => onPromote();')) 'T38 native Claude tertiary menu has Esc and promotion hooks'
    $tray = [IO.File]::ReadAllText((Join-Path $srcDir 'tray.ps1'))
    Assert-True ($tray.Contains("`$startupMode -eq 'api'") -and $tray.Contains('autoStartGateways') -and $tray.Contains("' + `$startupMode + '")) 'T38 auto-start and log distinguish API and other modes'
    $exitSource = (Get-Command Finalize-ExitTray).ScriptBlock.ToString()
    Assert-True ($exitSource.IndexOf('nativeUiTimer.Stop()') -lt $exitSource.IndexOf('showSettingsEvent.Dispose()') -and $exitSource.Contains('nativeUiTimer = $null') -and $exitSource.Contains('showSettingsEvent = $null') -and $exitSource.Contains('exitPending = $true')) 'T38 exit disposes timer before event'
    Assert-True ($tray.Contains('catch [ObjectDisposedException]') -and $tray.Contains('$null -ne $script:showSettingsEvent')) 'T38 timer guards disposed event'
    $script:claudeConfigLibraryDir = $null
}

# ================================================================ T39
Run-Case "T39" {
    $fx = Initialize-Case "T39-desktop-sync"
    $plain = Protect-SecretText '{"error":"model_not_found"}' 'fixture-secret-123'
    Assert-True ($plain.Contains('model_not_found')) 'T39 ordinary upstream detail remains readable'
    $masked = Protect-SecretText 'prefix fixture-secret-123 secret- suffix' 'fixture-secret-123'
    Assert-True (-not $masked.Contains('fixture-secret-123') -and -not $masked.Contains('secret-')) 'T39 full secret and fragments are redacted'
    $encoded = Protect-SecretText 'Bearer sample-token key%2Fwith%2Bspecial' 'key/with+special'
    Assert-True (-not $encoded.Contains('sample-token') -and -not $encoded.Contains('key%2Fwith%2Bspecial')) 'T39 bearer and encoded secrets are redacted'
    Assert-True ((Protect-SecretText 'prefix abc suffix' 'abc') -eq '[REDACTED]') 'T39 short secret redacts full text'
    $claudeXaml = [IO.File]::ReadAllText((Join-Path $projectRoot 'src\native-ui\ClaudeSettingsView.xaml'))
    $codexXaml = [IO.File]::ReadAllText((Join-Path $projectRoot 'src\native-ui\CodexSettingsView.xaml'))
    $testLabel = Chars @(0x6d4b,0x8bd5,0x8fde,0x63a5)
    Assert-True ($claudeXaml.Contains($testLabel) -and $codexXaml.Contains($testLabel)) 'T39 both provider menus expose connection test'
    $syncImpl = (Get-Command Invoke-ClaudeDesktopSync).ScriptBlock
    $script:syncState = 'in_sync'; $script:syncSteps = New-Object System.Collections.ArrayList
    $script:syncStopCode = ''; $script:claudeConfigLibraryDir = $null; $script:syncAfter = 'in_sync'; $script:syncAfterEntry = 'entry'; $script:restartFail = $false; $script:syncArgs = $null
    function Invoke-ClaudeBridge($request, $mutation) {
        $doc = $request | ConvertFrom-Json
        [void]$script:syncSteps.Add([string]$doc.action)
        if ($doc.action -eq 'sync_desktop_entry') { $script:syncArgs = $doc.args; $script:syncState = $script:syncAfter }
        if ($script:syncState -eq 'unreadable') { return @{ Ok = $false; BridgeOk = $false; RawJson = '' } }
        $respEntry = if ($script:syncSteps.Count -gt 1 -and $doc.action -eq 'get_desktop_sync') { [string]$script:syncAfterEntry } else { 'entry' }
        $data = @{ status = $script:syncState; can_sync = $true; summary = 'fixture'; entry_id = $respEntry; preview_fingerprint = ('a' * 64) }
        return @{ Ok = $true; BridgeOk = $true; RawJson = (@{ ok = $true; data = $data } | ConvertTo-Json -Compress) }
    }
    function Get-ClaudeDesktopAppInfo { return @{ ExePath = 'fixture' } }
    function Get-ClaudeDesktopProcessSnapshot($app) { return @{ Ok = $true; Items = @(@{ Id = 5; StartTicks = '1'; ExePath = 'fixture' }) } }
    function Stop-ClaudeDesktopGracefully($app, $approved) {
        [void]$script:syncSteps.Add('stop')
        if ($script:syncStopCode) { return @{ Ok = $false; Code = $script:syncStopCode; Error = 'fixture stop failure' } }
        return @{ Ok = $true }
    }
    function Start-ClaudeDesktop($app) { [void]$script:syncSteps.Add('start'); return @{ Ok = (-not $script:restartFail) } }
    $result = & $syncImpl
    Assert-True ($result.Ok -and ($script:syncSteps -join ',') -eq 'get_desktop_sync') 'T39 unchanged entry does not close desktop'
    $script:syncSteps.Clear(); $script:syncState = 'out_of_sync'
    $result = & $syncImpl 'entry' ('a' * 64)
    Assert-True ($result.Ok -and ($script:syncSteps -join ',') -eq 'get_desktop_sync,stop,sync_desktop_entry,start,get_desktop_sync') 'T39 changed entry closes and restores desktop'
    Assert-True ($script:syncArgs.expected_entry_id -eq 'entry' -and $script:syncArgs.expected_fingerprint -eq ('a' * 64)) 'T39 preview fingerprint forwarded'
    $script:syncSteps.Clear(); $script:syncState = 'out_of_sync'; $result = & $syncImpl 'other' ('a' * 64)
    Assert-True (-not $result.Ok -and -not $script:syncSteps.Contains('stop')) 'T39 stale preview is rejected before close'
    foreach ($after in @('out_of_sync', 'unreadable', 'no_entry')) {
        $script:syncSteps.Clear(); $script:syncState = 'out_of_sync'; $script:syncAfter = $after; $script:syncAfterEntry = 'entry'
        $result = & $syncImpl 'entry' ('a' * 64)
        Assert-True (-not $result.Ok -and $result.Error.Length -gt 5) ('T39 post-write status fails safely: ' + $after)
    }
    $script:syncSteps.Clear(); $script:syncState = 'out_of_sync'; $script:syncAfter = 'in_sync'; $script:syncAfterEntry = 'other-entry'
    $result = & $syncImpl 'entry' ('a' * 64)
    Assert-True (-not $result.Ok -and $result.Error.Length -gt 5) 'T39 post-write switched entry_id is never reported as confirmed sync'
    $script:syncAfterEntry = 'entry'
    $script:syncSteps.Clear(); $script:syncState = 'out_of_sync'; $script:syncAfter = 'in_sync'; $script:restartFail = $true
    $result = & $syncImpl 'entry' ('a' * 64)
    Assert-True (-not $result.Ok -and $result.Error.Length -gt 5) 'T39 restart failure reported after successful write'
    $script:restartFail = $false; $script:syncState = 'out_of_sync'
    foreach ($code in @('CLIENT_TIMEOUT', 'CLIENT_REPLACED')) {
        $script:syncSteps.Clear(); $script:syncStopCode = $code
        $result = & $syncImpl
        Assert-True (-not $result.Ok -and -not $script:syncSteps.Contains('sync_desktop_entry') -and -not $script:syncSteps.Contains('start')) ('T39 failed close preserves desktop: ' + $code)
    }
    $testImpl = (Get-Command Invoke-CodexProviderTest).ScriptBlock
    $script:testCodexSecure = Join-Path $fx.Dir 'secure.json'
    $script:testProviderPort = 0
    function Get-ManagedProviders { return @(@{ Provider = 'fixture'; Label = 'fixture'; Builtin = $false; Models = @(@{ Slug = 'model-fixture' }) }) }
    function Get-LiteGatewaySecurePath { return $script:testCodexSecure }
    function Unprotect-LiteGatewaySecret($value) { return 'fixture-secret-123' }
    foreach ($case in @(@{code=200; kind='ok'}, @{code=200; kind='error'}, @{code=200; kind='html'}, @{code=200; kind='array'}, @{code=200; kind='large'}, @{code=204; kind='empty'}, @{code=401}, @{code=403}, @{code=404}, @{code=429}, @{code=500}, @{code=302})) {
        $code = $case.code; $kind = [string]$case.kind
        $probe = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0); $probe.Start()
        $port = [int]$probe.LocalEndpoint.Port; $probe.Stop()
        $ready = Join-Path $fx.Dir ('ready-' + $code + '-' + $kind)
        $server = Start-Job -ArgumentList $port, $ready, $code, $kind -ScriptBlock {
            param($port, $ready, $code, $kind)
            $listener = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, [int]$port)
            try {
                $listener.Start(); [IO.File]::WriteAllText($ready, 'ready')
                $client = $listener.AcceptTcpClient()
                try {
                    $stream = $client.GetStream(); $buffer = New-Object byte[] 8192; $received = 0; $needed = -1
                    do {
                        $n = $stream.Read($buffer, $received, $buffer.Length - $received)
                        if ($n -le 0) { break }; $received += $n
                        $requestText = [Text.Encoding]::ASCII.GetString($buffer, 0, $received)
                        $end = $requestText.IndexOf("`r`n`r`n")
                        if ($end -ge 0 -and $requestText -match '(?im)^Content-Length:\s*(\d+)') { $needed = $end + 4 + [int]$matches[1] }
                    } while (($needed -lt 0 -or $received -lt $needed) -and $received -lt $buffer.Length)
                    $bodyText = if ($kind -eq 'ok') { '{"id":"resp_test","status":"completed","output":[]}' } elseif ($kind -eq 'error') { '{"error":{"message":"bad model fixture-secret-123"}}' } elseif ($kind -eq 'html') { '<html>login</html>' } elseif ($kind -eq 'array') { '[{"id":"fixture"}]' } elseif ($kind -eq 'large') { '{"value":"' + ('x' * 70000) + '"}' } elseif ($code -eq 204) { '' } elseif ($code -eq 429) { 'fixture-secret' } else { 'fixture-secret-123' }
                    $body = [Text.Encoding]::UTF8.GetBytes($bodyText)
                    $header = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 $code fixture`r`nContent-Length: $($body.Length)`r`nConnection: close`r`nLocation: http://127.0.0.1:1/`r`n`r`n")
                    $stream.Write($header, 0, $header.Length); $stream.Write($body, 0, $body.Length); $stream.Flush()
                } finally { $client.Dispose() }
            } finally { $listener.Stop() }
        }
        try {
            $limit = [DateTime]::UtcNow.AddSeconds(15)
            while (-not (Test-Path -LiteralPath $ready) -and [DateTime]::UtcNow -lt $limit) { Start-Sleep -Milliseconds 50 }
            Assert-True (Test-Path -LiteralPath $ready) 'T39 loopback fixture ready'
            $secure = @{ protected = $true; credentials = @{ fixture = @{ protected = $true; token = 'fixture'; baseUrl = ('http://127.0.0.1:' + $port) } } } | ConvertTo-Json -Compress -Depth 5
            Write-Utf8 $script:testCodexSecure $secure
            $result = & $testImpl 'fixture' 'model-fixture'
            Assert-True ([bool]$result.Ok -eq ($kind -eq 'ok')) ('T39 status classification: ' + $code + '/' + $kind + ' ' + [string]$result.Message)
            Assert-True (-not $result.Message.Contains('fixture-secret')) ('T39 credential redaction: ' + $code)
            $expected = switch ($code) { 302 { 'HTTP 3xx' } 401 { 'HTTP 401/403' } 403 { 'HTTP 401/403' } 404 { 'HTTP 404' } 429 { 'HTTP 429' } 500 { 'HTTP 5xx' } default { '' } }
            if ($expected) { Assert-True ($result.Message.Contains($expected)) ('T39 expected error category: ' + $code) }
            Wait-Job $server -Timeout 5 | Out-Null
        } finally { Stop-Job $server -ErrorAction SilentlyContinue; Remove-Job $server -Force -ErrorAction SilentlyContinue }
    }
    Remove-Item -LiteralPath $script:testCodexSecure -Force
    $result = & $testImpl 'fixture' 'model-fixture'
    Assert-True (-not $result.Ok) 'T39 missing credential rejected'
    $result = & $testImpl 'fixture' 'unconfigured-model'
    Assert-True (-not $result.Ok) 'T39 missing model rejected'
    $script:testHooks = @{ CodexTestProvider = { param($provider, $model) return @{ Ok = $true; Message = ($provider + ':' + $model) } } }
    $workerText = @'
param($box)
Initialize-WorkerTestHooks
$box.Result = Invoke-CodexProviderTest 'fixture' 'model-fixture'
$box.Done = $true
'@
    $workerJob = New-WorkerJob $workerText @()
    try {
        $deadline = [DateTime]::UtcNow.AddSeconds(15)
        while (-not $workerJob.Handle.IsCompleted -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 50 }
        Assert-True $workerJob.Handle.IsCompleted 'T39 provider test worker completes'
        $null = $workerJob.PS.EndInvoke($workerJob.Handle)
        Assert-True ($workerJob.Box.Result.Ok -and $workerJob.Box.Result.Message -eq 'fixture:model-fixture') 'T39 provider test hook works in worker'
    } finally { $workerJob.PS.Dispose(); $workerJob.Runspace.Close(); $workerJob.Runspace.Dispose() }
}

# ================================================================ T40
Run-Case "T40" {
    $fx = Initialize-Case 'T40-diagnostics'
    $lgInstallRoot = $fx.Dir
    Write-Utf8 (Join-Path $fx.Dir 'VERSION') '2.22'
    Assert-True ((Compare-LiteGatewayVersion '2.22' 'v2.22.0') -eq 0) 'T40 missing version components compare equal'
    Assert-True ((Compare-LiteGatewayVersion '2.22.1' '2.23') -lt 0 -and (Compare-LiteGatewayVersion '2.100' '2.23') -gt 0) 'T40 numeric version ordering'
    Assert-True (Test-LiteGatewayReleaseUrl 'https://github.com/aritob/SwopWay/releases/tag/v2.23') 'T40 trusted release URL'
    Assert-True (-not (Test-LiteGatewayReleaseUrl 'https://github.com.evil.test/aritob/SwopWay/releases/tag/v1')) 'T40 rejects foreign host'
    Assert-True (-not (Test-LiteGatewayReleaseUrl 'https://github.com/aritob/SwopWay/releases-evil')) 'T40 rejects path prefix spoofing'
    $sample = 'Bearer fixture-token sk-fixture-secret master_key="private value here" C:\Users\fixture-user\doc'
    $oldUser = $env:USERNAME
    try { $env:USERNAME = 'fixture-user'; $safe = Protect-DiagnosticText $sample } finally { $env:USERNAME = $oldUser }
    Assert-True (-not $safe.Contains('fixture-token') -and -not $safe.Contains('sk-fixture-secret') -and -not $safe.Contains('private value here') -and -not $safe.Contains('fixture-user')) 'T40 diagnostics redact credentials and user path'
    $plain = Protect-SecretText '{"error":"model_not_found"}' 'fixture-secret-123'
    Assert-True ($plain.Contains('model_not_found')) 'T40 normal error detail retained'
    $masked = Protect-SecretText 'fixture-secret-123 secret- Bearer unrelated-token' 'fixture-secret-123'
    Assert-True (-not $masked.Contains('fixture-secret-123') -and -not $masked.Contains('secret-') -and -not $masked.Contains('unrelated-token')) 'T40 secrets and fragments redacted'
    function Get-ClaudeDesktopModeState { return @{ Mode = 'api' } }
    function Get-ClaudeGatewayIdentity { return @{ State = 'Owned'; Port = 4100 } }
    function Get-ClaudeGatewayReadiness($timeout) { return @{ Reachable = $true; Available = 1 } }
    function Invoke-ClaudeBridge($request, $mutation) { return @{ Ok = $true; BridgeOk = $true; RawJson = '{"data":{"status":"out_of_sync"}}' } }
    function Get-HotPendingState { return @{ Status = 'missing' } }
    function Get-DirectRestartPendingFilePath { return (Join-Path $fx.Dir 'no-pending') }
    function Get-LiteGatewayRuntimeInfo { return @{ Valid = $true; Ready = $true } }
    function Get-LiteGatewayCurrentModeLive { return 'official' }
    $beforeFiles = @(Get-ChildItem -LiteralPath $fx.Dir -File -Recurse | Sort-Object FullName | ForEach-Object { $_.FullName + ':' + (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash }) -join '|'
    $diag = Get-LiteGatewayDiagnostics
    Assert-True ($diag.Ok -and $diag.Text.Contains('Claude Code') -and $diag.Text.Contains('Codex') -and $diag.Text.Contains('out_of_sync')) 'T40 diagnostics show both engines and sync state'
    $afterFiles = @(Get-ChildItem -LiteralPath $fx.Dir -File -Recurse | Sort-Object FullName | ForEach-Object { $_.FullName + ':' + (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash }) -join '|'
    Assert-True ($beforeFiles -ceq $afterFiles) 'T40 diagnostics do not modify fixture files'
    foreach ($case in @('new', 'same', 'bad-url', 'error', 'timeout')) {
        $probe = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0); $probe.Start()
        $port = [int]$probe.LocalEndpoint.Port; $probe.Stop()
        $ready = Join-Path $fx.Dir ('update-' + $case)
        $server = Start-Job -ArgumentList $port, $ready, $case -ScriptBlock {
            param($port, $ready, $case)
            $listener = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, [int]$port)
            try {
                $listener.Start(); [IO.File]::WriteAllText($ready, 'ready'); $client = $listener.AcceptTcpClient()
                try {
                    $stream = $client.GetStream(); $buffer = New-Object byte[] 4096; $null = $stream.Read($buffer, 0, $buffer.Length)
                    if ($case -eq 'timeout') { Start-Sleep -Seconds 12; return }
                    $tag = if ($case -eq 'same') { 'v2.22.0' } else { 'v2.23' }
                    $url = if ($case -eq 'bad-url') { 'https://github.com.evil.test/releases/x' } else { 'https://github.com/aritob/SwopWay/releases/tag/v2.23' }
                    $body = [Text.Encoding]::UTF8.GetBytes((@{ tag_name = $tag; html_url = $url; body = 'fixture notes' } | ConvertTo-Json -Compress))
                    $status = if ($case -eq 'error') { '500 Error' } else { '200 OK' }
                    $header = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 $status`r`nContent-Type: application/json`r`nContent-Length: $($body.Length)`r`nConnection: close`r`n`r`n")
                    $stream.Write($header, 0, $header.Length); $stream.Write($body, 0, $body.Length); $stream.Flush()
                } finally { $client.Dispose() }
            } finally { $listener.Stop() }
        }
        try {
            $limit = [DateTime]::UtcNow.AddSeconds(15)
            while (-not (Test-Path -LiteralPath $ready) -and [DateTime]::UtcNow -lt $limit) { Start-Sleep -Milliseconds 50 }
            Assert-True (Test-Path -LiteralPath $ready) 'T40 update fixture ready'
            $script:updateCheckApiUrl = 'http://127.0.0.1:' + $port + '/latest'
            $result = Invoke-LiteGatewayUpdateCheck
            if ($case -in @('error', 'timeout')) { Assert-True (-not $result.Ok) ('T40 update failure is nonfatal: ' + $case) }
            else {
                Assert-True ($result.Ok -and [bool]$result.HasUpdate -eq ($case -ne 'same')) ('T40 update comparison: ' + $case)
                if ($case -eq 'bad-url') { Assert-True ($result.ReleaseUrl -eq 'https://github.com/aritob/SwopWay/releases') 'T40 unsafe URL falls back to release list' }
            }
            Wait-Job $server -Timeout 5 | Out-Null
        } finally { Stop-Job $server -ErrorAction SilentlyContinue; Remove-Job $server -Force -ErrorAction SilentlyContinue }
    }
    $script:updateCheckApiUrl = $null
    $installer = [IO.File]::ReadAllText((Join-Path $projectRoot 'installer\SwopWay.iss'))
    $packager = [IO.File]::ReadAllText((Join-Path $projectRoot 'tools\Build-Installer.ps1'))
    Assert-True ($installer.Contains('CurUninstallStepChanged') -and $installer.Contains('usUninstall') -and $installer.Contains('UninstallSilent')) 'T40 uninstall hook is limited to uninstall'
    Assert-True ($packager.Contains('diagnostics.ps1') -and $packager.Contains('Restore-OfficialDefaults.ps1') -and $packager.Contains('SHA256SUMS-v')) 'T40 packaging includes tools and checksum logic'
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $projectRoot 'tests\Verify-OfficialRestore.ps1')
    Assert-True ($LASTEXITCODE -eq 0) 'T40 standalone isolated restore'
}

# ================================================================ T41
Run-Case "T41" {
    $fx = Initialize-Case 'T41-residual'
    $realStop = (Get-Command Stop-LiteGatewayService).ScriptBlock
    $restore = (Get-Command Invoke-LiteGatewayRestoreOfficial).ScriptBlock
    $workerSource = (Get-Command Start-CodexControl).ScriptBlock.ToString()
    $workerMatch = [regex]::Match($workerSource, "(?s)\`$worker\s*=\s*@'\r?\n(.*?)\r?\n'@")
    Assert-True $workerMatch.Success 'T41 extracts real Codex worker'
    $codexWorker = [scriptblock]::Create($workerMatch.Groups[1].Value)
    $script:testHooks = @{}; $script:writeBlocked = $false; $script:exitPending = $false
    $script:busy = $false; $script:switchJob = $null; $script:codexJob = $null
    $script:ownership = 'UnknownOrOccupied'; $script:controlCalls = 0
    function Test-LiteGatewayOwnership { return @{ State = $script:ownership; Reason = 'unknown fixture'; Runtime = @{ Valid = $true; Pid = 999999; StartTicks = 'fixture' } } }
    function Invoke-LiteGatewayControl($name, $method, $body, $token) { $script:controlCalls++; return @{ Ok = $true; Json = @{ activeRequests = 1 } } }
    $result = & $realStop
    Assert-True (-not $result.Ok -and $script:controlCalls -eq 0) 'T41 unknown listener is never controlled or stopped'
    $script:ownership = 'Owned'
    $result = & $realStop
    Assert-True (-not $result.Ok -and $script:controlCalls -gt 0) 'T41 active requests prevent gateway termination'

    $script:queuedCodexAction = ''
    function Get-DisplayProviderState { return @{ CurrentProvider = 'openai'; PendingStatus = 'missing'; PendingProvider = '' } }
    function Get-LiteGatewayCurrentModeLive { return 'official' }
    function New-CodexStatusResult($ok, $message) { return @{ Ok = $ok; Message = $message } }
    function Send-CodexManageResult($requestId, $result) { }
    function Start-CodexControl($action, $requestId) { $script:queuedCodexAction = $action; return $true }
    Handle-CodexManageRequest @{ action = 'stop'; requestId = 1 }
    Assert-True ($script:queuedCodexAction -eq 'stop') 'T41 official mode accepts controlled stop'
    $script:queuedCodexAction = ''
    Handle-CodexManageRequest @{ action = 'start'; requestId = 1 }
    Assert-True (-not $script:queuedCodexAction) 'T41 official mode still rejects start'

    function Get-ClaudeDesktopModeState { return @{ Mode = 'official' } }
    function Get-ClaudeGatewayIdentity { return @{ State = 'Stopped' } }
    function Get-HotPendingState { return @{ Status = 'missing' } }
    function Get-DirectRestartPendingFilePath { return (Join-Path $fx.Dir 'no-pending') }
    $script:pendingFile = Join-Path $fx.Dir 'no-txn'
    $script:stopCalled = 0; $script:stopOk = $true
    function Stop-LiteGatewayService { $script:stopCalled++; return @{ Ok = $script:stopOk; Error = 'fixture pending' } }
    function Initialize-WorkerTestHooks { }
    function Enter-WriteLock { }
    function Exit-WriteLock { }
    $box = @{ Done = $false; Result = $null; Error = '' }; & $codexWorker $box 'stop'
    Assert-True ($box.Result.Ok -and $script:stopCalled -eq 1) 'T41 real worker stops in official mode'
    $script:stopOk = $false; $box = @{ Done = $false; Result = $null; Error = '' }; & $codexWorker $box 'stop'
    Assert-True (-not $box.Result.Ok -and $script:stopCalled -eq 2) 'T41 real worker reports failed drain'
    $script:stopCalled = 0; $script:stopOk = $true
    $script:ownership = 'Owned'; $result = & $restore
    Assert-True ($result.Ok -and $script:stopCalled -eq 1) 'T41 official restore stops owned residual'
    $script:stopOk = $false; $result = & $restore
    Assert-True (-not $result.Ok -and $script:stopCalled -eq 2) 'T41 official restore reports stop failure'
    $script:ownership = 'UnknownOrOccupied'; $result = & $restore
    Assert-True (-not $result.Ok -and $script:stopCalled -eq 2) 'T41 official restore preserves unknown listener'
    $tray = [IO.File]::ReadAllText((Join-Path $srcDir 'tray.ps1'))
    $menu = [IO.File]::ReadAllText((Join-Path $projectRoot 'src\native-ui\TrayMenuWindow.cs'))
    Assert-True ($tray.Contains("'codexStop'") -and $menu.Contains('codexResidual')) 'T41 native and fallback menus expose controlled stop'
}

# ================================================================ T42
Run-Case "T42" {
    $fx = Initialize-Case 'T42-refresh-and-log'
    Set-TestTrayIcon
    $script:sentUi = New-Object System.Collections.ArrayList
    function Send-NativeUi($message) { [void]$script:sentUi.Add($message); return $true }
    $display = Get-DisplayProviderState
    $script:nativeSettings = New-NativeSettingsSession ([string]$display.CurrentProvider) '' '' 'missing'
    $original = $script:nativeSettings
    $fx.Rows[1].Label = 'Fresh fixture provider'
    Write-Utf8 $script:providersFile (ConvertTo-JsonPrettyText (ConvertTo-ProviderDocument $fx.Rows))
    Complete-NativeUiMessage @{ type = 'codexStatus'; requestId = 42; sessionId = $original.Id; refreshRows = $true }
    $reply = @($script:sentUi | Where-Object { $_.type -eq 'codexStatusResult' -and $_.requestId -eq 42 })
    Assert-True ($reply.Count -eq 1 -and $reply[0].ok -and @($reply[0].rows | Where-Object { $_.label -eq 'Fresh fixture provider' }).Count -eq 1) 'T42 status returns refreshed providers'
    $json = $reply[0] | ConvertTo-Json -Depth 20 -Compress
    Assert-True (-not $json.Contains('sk-ds') -and -not $json.Contains('sk-glm') -and -not $json.Contains('sk-mm')) 'T42 provider status never exposes credentials'
    Assert-True ([object]::ReferenceEquals($script:nativeSettings, $original) -and $reply[0].refreshToken) 'T42 session remains unchanged until UI accepts rows'
    Complete-NativeUiMessage @{ type = 'codexAcceptRefresh'; sessionId = $original.Id; refreshToken = $reply[0].refreshToken }
    Assert-True (-not [object]::ReferenceEquals($script:nativeSettings, $original) -and $script:nativeSettings.Id -eq $original.Id) 'T42 accepted refresh replaces session with matching id'
    $freshRow = @($reply[0].rows | Where-Object { $_.label -eq 'Fresh fixture provider' })[0]
    Assert-True ((Get-NativeSettingsKey $script:nativeSettings ([string]$freshRow.rowId)) -eq 'sk-ds') 'T42 accepted row id retains the correct credential association'
    $active = $script:nativeSettings
    $script:writeBlocked = $true; $script:writeBlockedReason = 'fixture blocked'
    Complete-NativeUiMessage @{ type = 'codexStatus'; requestId = 43; sessionId = $active.Id; refreshRows = $false }
    $editingReply = @($script:sentUi | Where-Object { $_.type -eq 'codexStatusResult' -and $_.requestId -eq 43 })
    Assert-True ($editingReply.Count -eq 1 -and -not $editingReply[0].refreshToken -and [object]::ReferenceEquals($active, $script:nativeSettings)) 'T42 editing status does not change session'
    Assert-True ($editingReply[0].writeBlocked -and $editingReply[0].writeBlockedReason -eq 'fixture blocked') 'T42 status returns write-block state'
    $script:writeBlocked = $false; $script:writeBlockedReason = ''
    Complete-NativeUiMessage @{ type = 'codexStatus'; requestId = 44; sessionId = $active.Id; refreshRows = $true }
    $staleReply = @($script:sentUi | Where-Object { $_.type -eq 'codexStatusResult' -and $_.requestId -eq 44 })[0]
    $replacement = New-NativeSettingsSession ([string]$display.CurrentProvider) '' '' 'missing'
    $replacement.Id = $active.Id; $script:nativeSettings = $replacement
    Complete-NativeUiMessage @{ type = 'codexAcceptRefresh'; sessionId = $active.Id; refreshToken = $staleReply.refreshToken }
    Assert-True ([object]::ReferenceEquals($replacement, $script:nativeSettings)) 'T42 stale refresh cannot replace a newer session'

    $script:openedPath = ''
    function Start-Process($FilePath, $ArgumentList) { $script:openedPath = [string]$ArgumentList[0]; return $null }
    $out = Join-Path (Join-Path $fx.Dir 'swopway') 'gateway.out.log'
    $err = Join-Path (Join-Path $fx.Dir 'swopway') 'gateway.err.log'
    Complete-NativeUiMessage @{ type = 'openCodexGatewayLog' }
    Assert-True ((Test-Path -LiteralPath $out) -and $script:openedPath.Contains('gateway.out.log')) 'T42 missing output log is created and opened'
    Write-Utf8 $err 'fixture error'
    Complete-NativeUiMessage @{ type = 'openCodexGatewayLog' }
    Assert-True ($script:openedPath.Contains('gateway.err.log')) 'T42 nonempty error log preferred when output is empty'
    Write-Utf8 $out 'fixture output'
    Complete-NativeUiMessage @{ type = 'openCodexGatewayLog' }
    Assert-True ($script:openedPath.Contains('gateway.out.log')) 'T42 nonempty output log takes priority'

    $created = $false; $mutex = New-Object Threading.Mutex($true, 'Local\SwopWay', [ref]$created)
    if (-not $created) { $mutex.Dispose(); throw 'T42 requires the tray to be stopped' }
    try {
        $savedPreference = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            $diagnostic = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $projectRoot 'tests\Verify-OfficialRestore.ps1') 2>&1 | Out-String
            $testExit = $LASTEXITCODE
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $projectRoot 'tools\Restore-OfficialDefaults.ps1') -Silent | Out-Null
            $restoreExit = $LASTEXITCODE
        } finally { $ErrorActionPreference = $savedPreference }
        Assert-True ($testExit -ne 0 -and $diagnostic.Contains('SwopWay tray is running') -and $diagnostic.Contains('exit the tray')) 'T42 restore test provides clear mutex diagnostic'
        Assert-True ($restoreExit -ne 0) 'T42 standalone restore refuses held mutex'
    } finally { $mutex.ReleaseMutex(); $mutex.Dispose() }
    $workflow = [IO.File]::ReadAllText((Join-Path $projectRoot '.github\workflows\ci.yml'))
    Assert-True ($workflow.Contains("'T42'") -and -not $workflow.Contains("'T38','T39'") -and -not $workflow.Contains("'T40','T41'")) 'T42 CI includes source-only case and excludes binary-dependent cases'

    # PLAN033: no-snapshot force-kill path removed from tray.ps1 / settings.ps1.
    $traySrc = [IO.File]::ReadAllText((Join-Path $projectRoot 'src\tray\tray.ps1'))
    $settingsSrc = [IO.File]::ReadAllText((Join-Path $projectRoot 'src\tray\settings.ps1'))
    Assert-True ($traySrc -notmatch 'Stop-Process\s+-Force') 'T42 tray.ps1 has no Stop-Process -Force fallback'
    Assert-True ($settingsSrc -notmatch 'Stop-Process\s+-Force') 'T42 settings.ps1 has no Stop-Process -Force fallback'

    # PLAN033: production Stop-Codex called with NO snapshot captures a snapshot
    # and never force-kills on invalid/unreadable/windowless/replaced/timeout.
    $origGetSnap = (Get-Command Get-ClientProcessSnapshot).ScriptBlock
    $tOld = New-Object System.DateTime(2026, 2, 1, 0, 0, 0, [System.DateTimeKind]::Utc)
    $tNew = $tOld.AddSeconds(2)
    $pWin = [pscustomobject]@{ Id = 8123; StartTime = $tOld; MainWindowHandle = [IntPtr]1 }
    $pNoWin = [pscustomobject]@{ Id = 8123; StartTime = $tOld; MainWindowHandle = [IntPtr]::Zero }
    $pReplaced = [pscustomobject]@{ Id = 8123; StartTime = $tNew; MainWindowHandle = [IntPtr]1 }
    $pBadTime = [pscustomobject]@{ Id = 8123; StartTime = $null; MainWindowHandle = [IntPtr]1 }
    $winTicks = Get-ProcessStartTicksSafe $pWin
    $snapValidWin = @{ Running = $true; Valid = $true; Key = ('ChatGPT|8123:' + $winTicks); Processes = @(@{ Id = 8123; StartTicks = $winTicks; MainWindow = $true }) }
    $snapValidNoWin = @{ Running = $true; Valid = $true; Key = ('ChatGPT|8123:' + $winTicks); Processes = @(@{ Id = 8123; StartTicks = $winTicks; MainWindow = $false }) }
    $snapInvalid = @{ Running = $false; Valid = $false; Key = ''; Processes = @() }
    $snapStopped = @{ Running = $false; Valid = $true; Key = 'not-running'; Processes = @() }
    $script:t42MockSnap = $snapInvalid
    function Get-ClientProcessSnapshot { return $script:t42MockSnap }
    try {
        $script:procStub.Closed.Clear(); $script:procStub.Killed.Clear(); $script:procStub.OnClose = $null
        $script:t42MockSnap = $snapInvalid
        $err = ''
        try { $null = & $script:productionStopCodex } catch { $err = [string]$_.Exception.Message }
        Assert-True ($err -eq 'CLIENT_UNVERIFIED' -and $script:procStub.Killed.Count -eq 0) 'T42 no-arg Stop-Codex rejects invalid snapshot'

        $script:t42MockSnap = $snapStopped
        $secStopped = & $script:productionStopCodex
        Assert-True ([int]$secStopped -eq 0 -and $script:procStub.Closed.Count -eq 0 -and $script:procStub.Killed.Count -eq 0) 'T42 no-arg Stop-Codex returns 0 when not running'

        $script:procStub.Closed.Clear(); $script:procStub.Killed.Clear()
        $script:t42MockSnap = $snapValidNoWin
        $script:procStub.Candidates = @($pNoWin)
        $err = ''
        try { $null = & $script:productionStopCodex } catch { $err = [string]$_.Exception.Message }
        Assert-True ($err -eq 'CLIENT_TIMEOUT' -and $script:procStub.Closed.Count -eq 0 -and $script:procStub.Killed.Count -eq 0) 'T42 no-arg Stop-Codex cancels windowless client without kill'

        $script:procStub.Closed.Clear(); $script:procStub.Killed.Clear()
        $script:t42MockSnap = $snapValidWin
        $script:procStub.Candidates = @($pBadTime)
        $err = ''
        try { $null = & $script:productionStopCodex } catch { $err = [string]$_.Exception.Message }
        Assert-True ($err -eq 'CLIENT_UNVERIFIED' -and $script:procStub.Killed.Count -eq 0) 'T42 no-arg Stop-Codex cancels unreadable start time without kill'

        $script:procStub.Closed.Clear(); $script:procStub.Killed.Clear()
        $script:t42MockSnap = $snapValidWin
        $script:procStub.Candidates = @($pWin)
        $script:procStub.OnClose = { param($p) $script:procStub.Candidates = @($pReplaced) }
        $err = ''
        try { $null = & $script:productionStopCodex } catch { $err = [string]$_.Exception.Message }
        Assert-True ($err -eq 'CLIENT_REPLACED' -and $script:procStub.Closed.Count -eq 1 -and $script:procStub.Killed.Count -eq 0) 'T42 no-arg Stop-Codex detects replaced same-PID instance without kill'

        $script:procStub.Closed.Clear(); $script:procStub.Killed.Clear(); $script:procStub.OnClose = $null
        $script:t42MockSnap = $snapValidWin
        $script:procStub.Candidates = @($pWin)
        $err = ''
        try { $null = & $script:productionStopCodex } catch { $err = [string]$_.Exception.Message }
        Assert-True ($err -eq 'CLIENT_TIMEOUT' -and $script:procStub.Killed.Count -eq 0) 'T42 no-arg Stop-Codex times out resistant window without kill'
    } finally {
        Set-Item -Path Function:\Get-ClientProcessSnapshot -Value $origGetSnap
        $script:procStub.OnClose = $null
    }

    # PLAN033: Save-ProviderSetup / Invoke-NativeSettingsSave cancel safely and preserve drafts.
    $origStopStub = (Get-Command Stop-Codex).ScriptBlock
    $script:t42ThrowStop = ''
    function Stop-Codex {
        param($ApprovedSnapshot = $null)
        $script:test.StopCalls++
        if ($null -ne $ApprovedSnapshot) { $script:test.LastStopSnapshot = $ApprovedSnapshot }
        if ($script:t42ThrowStop) {
            if ($script:t42ThrowStop -eq 'CLIENT_EXITED') { $script:test.Running = $false }
            throw $script:t42ThrowStop
        }
        return 0
    }
    try {
        foreach ($stopCode in @('CLIENT_TIMEOUT', 'CLIENT_REPLACED', 'CLIENT_UNVERIFIED')) {
            $saveFx = Initialize-Case ('T42-save-' + $stopCode)
            $cfgBefore = [IO.File]::ReadAllText($cfg)
            $script:test.Running = $true
            $script:test.SnapshotInvalid = $false
            $script:test.StopCalls = 0
            $script:test.StartCalls = 0
            $script:t42ThrowStop = $stopCode
            $sess = New-NativeSettingsSession 'openai' '' '' 'missing'
            $draft = @($sess.Payload.rows | ForEach-Object { $_ })
            $draft[0].baseUrl = 'https://changed.example.test/v1'
            $saveReply = Invoke-NativeSettingsSave $sess $draft
            Assert-True (-not $saveReply.ok -and -not $saveReply.close) ('T42 save preserves draft on ' + $stopCode)
            Assert-True ($script:test.StopCalls -eq 1 -and $script:test.StartCalls -eq 0) ('T42 save does not relaunch on ' + $stopCode)
            Assert-True ([IO.File]::ReadAllText($cfg) -eq $cfgBefore) ('T42 save writes zero bytes on ' + $stopCode)
        }
        $saveFx = Initialize-Case 'T42-save-invalid-snap'
        $cfgBefore = [IO.File]::ReadAllText($cfg)
        $script:test.Running = $true
        $script:test.SnapshotInvalid = $true
        $script:test.StopCalls = 0
        $script:test.StartCalls = 0
        $script:t42ThrowStop = ''
        $sess = New-NativeSettingsSession 'openai' '' '' 'missing'
        $draft = @($sess.Payload.rows | ForEach-Object { $_ })
        $draft[0].baseUrl = 'https://changed.example.test/v1'
        $saveReply = Invoke-NativeSettingsSave $sess $draft
        Assert-True (-not $saveReply.ok -and -not $saveReply.close -and $script:test.StopCalls -eq 0 -and $script:test.StartCalls -eq 0) 'T42 save cancels before stop when snapshot invalid'
        Assert-True ([IO.File]::ReadAllText($cfg) -eq $cfgBefore) 'T42 save invalid snapshot writes zero bytes'

        $saveFx = Initialize-Case 'T42-save-exited'
        $script:test.Running = $true
        $script:test.SnapshotInvalid = $false
        $script:test.StopCalls = 0
        $script:t42ThrowStop = 'CLIENT_EXITED'
        $exitedRows = @($saveFx.Rows | ForEach-Object { $_ })
        $exitedRows[0].BaseUrl = 'https://changed-exited.example.test/v1'
        $exitedRes = Save-ProviderSetup $exitedRows $saveFx.Rows $saveFx.Baseline
        Assert-True ($exitedRes.ConfigChanged -and -not $exitedRes.Stopped -and $script:test.StopCalls -eq 1) 'T42 save continues cleanly without marking Stopped on CLIENT_EXITED'
    } finally {
        Set-Item -Path Function:\Stop-Codex -Value $origStopStub
        $script:test.SnapshotInvalid = $false
        $script:test.Running = $false
        $script:t42ThrowStop = ''
    }
}

Run-Case "T43" {
    $fx = Initialize-Case 'T43-swopway-migration'

    # 1. %LOCALAPPDATA%\LiteGateway -> %LOCALAPPDATA%\SwopWay safe migration
    $oldData = Join-Path $fx.Dir 'old-local-lg'
    $newData = Join-Path $fx.Dir 'new-local-sw'
    $oldBackups = Join-Path $oldData 'backups\claude-3p'
    $oldLogs = Join-Path $oldData 'logs'
    New-Item -ItemType Directory -Force -Path $oldBackups, $oldLogs | Out-Null
    $secretBytes = [Text.Encoding]::UTF8.GetBytes('fixture-dpapi-bytes-034')
    [IO.File]::WriteAllBytes((Join-Path $oldData 'secrets.dpapi'), $secretBytes)
    [IO.File]::WriteAllText((Join-Path $oldBackups 'entry.json.bak'), '{}', $utf8)
    [IO.File]::WriteAllText((Join-Path $oldLogs 'thin-gateway.log'), "legacy log`n", $utf8)
    [IO.File]::WriteAllText((Join-Path $oldData 'ui-prefs.json'), '{"theme":"dark","notifications":true,"autoStartGateways":true}', $utf8)
    [IO.File]::WriteAllText((Join-Path $oldData 'claude-runtime.json'), '{"pid":999999,"startTicks":"1","port":14199}', $utf8)
    $claudeCfg = Join-Path $fx.Dir 'config.thin.yaml'
    Write-Utf8 $claudeCfg "version: 1`nsecrets:`n  backend: dpapi`n  file: `"%LOCALAPPDATA%/LiteGateway/secrets.dpapi`"`n"

    # Pending secret transaction must abort migration safely
    [IO.File]::WriteAllText((Join-Path $oldData 'secrets.dpapi.pending'), 'pending', $utf8)
    $mBlocked = Invoke-SwopWayDataDirMigration $oldData $newData $claudeCfg
    Assert-True (-not $mBlocked.Ok -and -not $mBlocked.Migrated -and $mBlocked.Reason -eq 'PendingSecretTransaction') 'T43 pending secret aborts migration'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $newData 'secrets.dpapi'))) 'T43 aborted migration writes no target secrets'
    Remove-Item -LiteralPath (Join-Path $oldData 'secrets.dpapi.pending') -Force

    # Clean migration copies secrets byte-identically, updates config pointer, preserves old dir, skips runtime.json
    $mOk = Invoke-SwopWayDataDirMigration $oldData $newData $claudeCfg
    Assert-True ($mOk.Ok -and $mOk.Migrated -and $mOk.ConfigUpdated) 'T43 clean data dir migration succeeds'
    $srcHash = Get-FileSha256 (Join-Path $oldData 'secrets.dpapi')
    $dstHash = Get-FileSha256 (Join-Path $newData 'secrets.dpapi')
    Assert-True ($srcHash -eq $dstHash) 'T43 secrets.dpapi SHA-256 matches byte-for-byte'
    Assert-True (Test-Path -LiteralPath (Join-Path $oldData 'secrets.dpapi')) 'T43 legacy secrets.dpapi preserved'
    Assert-True (Test-Path -LiteralPath (Join-Path $newData 'backups\claude-3p\entry.json.bak')) 'T43 claude-3p backups migrated'
    Assert-True (Test-Path -LiteralPath (Join-Path $newData 'logs\claude-gateway.legacy.log')) 'T43 legacy log preserved'
    Assert-True (Test-Path -LiteralPath (Join-Path $newData 'ui-prefs.json')) 'T43 ui-prefs migrated'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $newData 'claude-runtime.json'))) 'T43 stale claude-runtime.json not copied'
    $migratedCfg = [IO.File]::ReadAllText($claudeCfg, $utf8)
    Assert-True ($migratedCfg.Contains('%LOCALAPPDATA%/SwopWay/secrets.dpapi')) 'T43 config.thin.yaml pointer atomically updated'

    # Second run is idempotent
    $mAgain = Invoke-SwopWayDataDirMigration $oldData $newData $claudeCfg
    Assert-True ($mAgain.Ok -and -not $mAgain.Migrated -and $mAgain.Reason -eq 'AlreadyMigrated') 'T43 data dir migration is idempotent'

    # 2. Codex lite-gateway -> swopway migration (pending blocked / client running deferred / client stopped upgraded)
    $cxPend = Join-Path $fx.Dir 'codex-pending'
    New-Item -ItemType Directory -Force -Path (Join-Path $cxPend 'lite-gateway') | Out-Null
    $tokRun = 'tok-fixture-run-034'
    $secJson = ConvertTo-LiteGatewaySecureStoreText @{ LocalToken = $tokRun; ControlToken = 'ctrl-fixture-034'; Credentials = @{} }
    Write-Utf8 (Join-Path $cxPend 'lite-gateway\secure.json') $secJson
    Write-Utf8 (Join-Path $cxPend '.tray-hot-pending.json') '{}'
    $cxPendRes = Invoke-SwopWayCodexMigration $cxPend
    Assert-True (-not $cxPendRes.Ok -and $cxPendRes.Reason -eq 'PendingTransaction') 'T43 codex pending transaction aborts migration'

    $cxRun = Join-Path $fx.Dir 'codex-running'
    New-Item -ItemType Directory -Force -Path (Join-Path $cxRun 'lite-gateway') | Out-Null
    Write-Utf8 (Join-Path $cxRun 'lite-gateway\secure.json') $secJson
    Write-Utf8 (Join-Path $cxRun 'lite-gateway-models.json') '{"models":[]}'
    Write-Utf8 (Join-Path $cxRun '.tray-lite-gateway.json') '{"catalogManagedRaw":"","gatewaySectionManaged":false}'
    $oldCatRaw = Get-LiteGatewayQuotedRaw (Join-Path $cxRun 'lite-gateway-models.json')
    $legacyToml = "model_provider = `"lite_gateway`"`r`nmodel = `"gpt-5`"`r`nmodel_catalog_json = $oldCatRaw`r`n`r`n[model_providers.lite_gateway]`r`nname = `"Lite Gateway for Codex`"`r`nbase_url = `"http://127.0.0.1:4200/v1`"`r`nwire_api = `"responses`"`r`nrequires_openai_auth = false`r`nexperimental_bearer_token = `"$tokRun`"`r`n"
    Write-Utf8 (Join-Path $cxRun 'config.toml') $legacyToml
    $script:test.Running = $true
    $script:test.SnapshotInvalid = $false
    $cxRunRes = Invoke-SwopWayCodexMigration $cxRun
    Assert-True ($cxRunRes.Ok -and $cxRunRes.Migrated -and -not $cxRunRes.ConfigUpgraded -and $cxRunRes.Reason -eq 'ClientRunningDeferred') 'T43 running codex defers config.toml rewrite'
    Assert-True ((Get-FileSha256 (Join-Path $cxRun 'lite-gateway\secure.json')) -eq (Get-FileSha256 (Join-Path $cxRun 'swopway\secure.json'))) 'T43 codex secure.json SHA-256 matches'
    Assert-True ((Get-TopLevelValue ([IO.File]::ReadAllText((Join-Path $cxRun 'config.toml'), $utf8)) 'model_provider') -eq 'lite_gateway') 'T43 running codex config.toml untouched'
    Assert-True ((Get-LiteGatewayCurrentModeFromText $legacyToml) -eq 'api') 'T43 legacy lite_gateway recognized as managed api mode'
    Assert-True (Test-Path -LiteralPath (Join-Path $cxRun 'lite-gateway\secure.json')) 'T43 legacy codex dir preserved'

    $cxStop = Join-Path $fx.Dir 'codex-stopped'
    New-Item -ItemType Directory -Force -Path (Join-Path $cxStop 'lite-gateway') | Out-Null
    Write-Utf8 (Join-Path $cxStop 'lite-gateway\secure.json') $secJson
    Write-Utf8 (Join-Path $cxStop 'lite-gateway-models.json') '{"models":[]}'
    Write-Utf8 (Join-Path $cxStop '.tray-lite-gateway.json') '{"catalogManagedRaw":"\"x\"","gatewaySectionManaged":false}'
    $oldCatRaw2 = Get-LiteGatewayQuotedRaw (Join-Path $cxStop 'lite-gateway-models.json')
    $legacyToml2 = "model_provider = `"lite_gateway`"`r`nmodel = `"gpt-5`"`r`nmodel_catalog_json = $oldCatRaw2`r`n`r`n[model_providers.lite_gateway]`r`nname = `"Lite Gateway for Codex`"`r`nbase_url = `"http://127.0.0.1:4200/v1`"`r`nwire_api = `"responses`"`r`nrequires_openai_auth = false`r`nexperimental_bearer_token = `"$tokRun`"`r`n"
    Write-Utf8 (Join-Path $cxStop 'config.toml') $legacyToml2
    $script:test.Running = $false
    $cxStopRes = Invoke-SwopWayCodexMigration $cxStop
    Assert-True ($cxStopRes.Ok -and $cxStopRes.Migrated -and $cxStopRes.ConfigUpgraded) 'T43 stopped codex upgrades config.toml to swopway'
    $upgradedToml = [IO.File]::ReadAllText((Join-Path $cxStop 'config.toml'), $utf8)
    Assert-True ((Get-TopLevelValue $upgradedToml 'model_provider') -eq 'swopway') 'T43 upgraded model_provider is swopway'
    Assert-True ($upgradedToml.Contains('[model_providers.swopway]') -and -not $upgradedToml.Contains('[model_providers.lite_gateway]')) 'T43 upgraded section replaced cleanly'
    Assert-True ($upgradedToml.Contains('swopway-models.json')) 'T43 upgraded catalog points to swopway-models.json'
    Assert-True (Test-Path -LiteralPath (Join-Path $cxStop 'lite-gateway\secure.json')) 'T43 stopped migration preserves legacy backup dir'

    # 3. Dual-compat restore official default (swopway & legacy lite_gateway)
    $mgLegacy = @{ CatalogManagedRaw = ''; WebSearchManagedRaw = ''; GatewaySectionManaged = $false; GatewaySectionHash = ''; CatalogOriginalPresent = $false; CatalogOriginalRaw = ''; WebSearchOriginalPresent = $false; WebSearchOriginalRaw = '' }
    $restoredLegacy = Apply-LiteGatewayOfficialConfig $legacyToml2 'gpt-5' $mgLegacy $tokRun
    Assert-True ((Get-TopLevelValue $restoredLegacy 'model_provider') -eq 'openai' -and -not $restoredLegacy.Contains('[model_providers.lite_gateway]')) 'T43 restore handles legacy lite_gateway'

    $savedRoot43 = $script:codexRoot
    try {
        $script:codexRoot = $cxStop
        $mgNew = Get-LiteGatewayManagedState
        $restoredNew = Apply-LiteGatewayOfficialConfig $upgradedToml 'gpt-5' $mgNew $tokRun
    } finally { $script:codexRoot = $savedRoot43 }
    Assert-True ((Get-TopLevelValue $restoredNew 'model_provider') -eq 'openai' -and -not $restoredNew.Contains('[model_providers.swopway]')) 'T43 restore handles new swopway'

    # Dual mutex protection in Restore-OfficialDefaults.ps1
    foreach ($mName in @('Local\SwopWay', 'Local\LiteGatewayForAIAgent')) {
        $mCreated = $false
        $held = New-Object Threading.Mutex($true, $mName, [ref]$mCreated)
        if (-not $mCreated) { $held.Dispose(); throw ('T43 mutex already held: ' + $mName) }
        try {
            $null = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $projectRoot 'tools\Restore-OfficialDefaults.ps1') -Silent
            Assert-True ($LASTEXITCODE -ne 0) ('T43 Restore-OfficialDefaults refuses held mutex: ' + $mName)
        } finally {
            $held.ReleaseMutex()
            $held.Dispose()
        }
    }

    # 4. Update check release URL whitelist
    Assert-True (Test-LiteGatewayReleaseUrl 'https://github.com/aritob/SwopWay/releases/tag/v3.0') 'T43 accepts SwopWay release URL'
    Assert-True (-not (Test-LiteGatewayReleaseUrl 'https://github.com/aritob/lite-gateway-for-ai-agent/releases/tag/v2.24.1')) 'T43 rejects legacy repo release URL'
    Assert-True (-not (Test-LiteGatewayReleaseUrl 'https://github.com.evil.test/aritob/SwopWay/releases/tag/v3.0')) 'T43 rejects spoofed host'
}

# ---------------------------------------------------------------- summary
Write-Host "----------------------------------------"
Write-Host ("PASS: " + $script:passCount + "   FAIL: " + $script:failCount)

if (-not $Keep) {
    try { Remove-Item -LiteralPath $script:testRoot -Recurse -Force } catch { }
} else {
    Write-Host ("workspace kept: " + $script:testRoot)
}

if ($script:failCount -gt 0) { exit 1 }
exit 0
