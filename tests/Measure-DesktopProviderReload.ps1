# 018: local desktop provider reload experiment.
# Pure ASCII, no BOM (Windows PowerShell 5.1 treats BOM-less UTF-8 as GBK).
#
# Default mode is Check (read-only). Real config changes happen only in Trial
# after the user types START; SelfTest always uses a new temporary directory.

param(
    [ValidateSet("Check", "SelfTest", "Trial", "Restore")]
    [string]$Mode = "Check",
    [string]$ConfigPath = "",
    [string]$ModelsPath = "",
    [string]$RecoveryFile = "",
    [string]$ModelA = "",
    [string]$ModelB = "",
    [int]$ListenTimeoutSec = 120,
    [int]$OldSessionObserveSec = 12,
    [switch]$AcceptExperimentRewrite,
    [switch]$Keep
)

$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

$projectRoot = Split-Path $PSScriptRoot -Parent
$srcDir = Join-Path $projectRoot "src\tray"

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

# The experiment script must not append to the tray log or start tray services.
$script:builtinProviders = @("openai")
$script:ReloadRecoverySuffix = ".mpsc-reload-recovery.json"
$script:ReloadBackupMarker = ".mpsc-reload-backup-"
$script:ReloadMaxRequestBytes = 262144
$script:ReloadReadTimeoutMs = 5000
$script:ReloadMaxAccepts = 64

function Write-TrayLog([string]$msg) { }

function Write-ReloadLine([string]$text = "") {
    Write-Host $text
}

function Get-ReloadFullPath([string]$path) {
    if ([string]::IsNullOrWhiteSpace($path)) { throw "path is empty" }
    return [IO.Path]::GetFullPath($path)
}

function Get-ReloadDefaultConfigPath {
    return (Join-Path (Resolve-CodexRoot) "config.toml")
}

function Get-ReloadRecoveryPath([string]$cfgPath) {
    return ($cfgPath + $script:ReloadRecoverySuffix)
}

function Get-ReloadObjProp($obj, [string]$name) {
    if ($null -eq $obj) { return $null }
    try {
        if ($obj.PSObject.Methods["ContainsKey"] -and $obj.ContainsKey($name)) { return $obj[$name] }
    } catch { }
    try {
        if ($obj -is [System.Collections.IDictionary] -and $obj.Contains($name)) { return $obj[$name] }
    } catch { }
    try {
        $p = $obj.PSObject.Properties[$name]
        if ($p) { return $p.Value }
    } catch { }
    return $null
}

function Test-ReloadHexHash([string]$s) {
    if ($null -eq $s) { return $false }
    return [regex]::IsMatch([string]$s, '^[0-9A-Fa-f]{64}$')
}

function Get-ReloadTopLevelKeyNames([string]$text) {
    $head = Get-TopLevelText $text
    $names = New-Object System.Collections.ArrayList
    foreach ($line in @($head -split "`r?`n")) {
        $m = [regex]::Match($line, '^[ \t]*([A-Za-z0-9_.-]+)[ \t]*=')
        if ($m.Success) { [void]$names.Add($m.Groups[1].Value) }
    }
    return $names.ToArray()
}

function Get-ReloadTopLevelKeyCount([string]$text, [string]$key) {
    $head = Get-TopLevelText $text
    $pat = '(?m)^[ \t]*' + [regex]::Escape($key) + '[ \t]*='
    return @([regex]::Matches($head, $pat)).Count
}

function Get-ReloadCatalogModels([string]$catalogPath) {
    if (-not (Test-Path -LiteralPath $catalogPath)) { throw ("model catalog not found: " + $catalogPath) }
    $text = [IO.File]::ReadAllText($catalogPath)
    if ([string]::IsNullOrWhiteSpace($text)) { throw "model catalog is empty" }
    try {
        $doc = ConvertFrom-JsonSafe $text
    } catch {
        throw ("cannot parse model catalog: " + $_.Exception.GetType().Name)
    }
    $ids = New-Object System.Collections.ArrayList
    $seen = @{}
    foreach ($e in @(Get-ReloadObjProp $doc "models")) {
        if ($null -eq $e) { continue }
        $slug = [string](Get-ReloadObjProp $e "slug")
        $vis = [string](Get-ReloadObjProp $e "visibility")
        if ([string]::IsNullOrWhiteSpace($slug)) { continue }
        if ($vis -eq "hide") { continue }
        if ($seen.ContainsKey($slug)) { continue }
        $seen[$slug] = $true
        [void]$ids.Add($slug)
    }
    return $ids.ToArray()
}

function Get-ReloadModelPair($available, [string]$wantA, [string]$wantB) {
    $list = @($available)
    if ($list.Count -lt 2) { throw "need at least two visible model IDs in the catalog" }
    $a = $wantA
    $b = $wantB
    if (-not $a) { $a = $list[0] }
    if (-not $b) {
        foreach ($id in $list) {
            if ($id -ne $a) { $b = $id; break }
        }
    }
    if ($list -notcontains $a) { throw ("model A is not in the catalog: " + $a) }
    if ($list -notcontains $b) { throw ("model B is not in the catalog: " + $b) }
    if ([string]::Equals($a, $b, [StringComparison]::Ordinal)) { throw "model A and B must be different" }
    return @($a, $b)
}

function Test-ReloadTrayExited {
    $procs = @(Get-Process -Name "LiteGatewayForCodex", "ModelProviderSwitchForCodex" -ErrorAction SilentlyContinue)
    $mutexHeld = $false
    foreach ($mn in @("Local\LiteGatewayForCodex", "Local\ModelProviderSwitchForCodex")) {
        try {
            $m = [System.Threading.Mutex]::OpenExisting($mn)
            try {
                $got = $false
                try { $got = $m.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $got = $true }
                if ($got) { try { $m.ReleaseMutex() } catch { } } else { $mutexHeld = $true }
            } finally { $m.Dispose() }
        } catch [System.Threading.WaitHandleCannotBeOpenedException] {
        } catch {
        }
    }
    return @{
        Exited = (-not ($procs.Count -gt 0) -and -not $mutexHeld)
        ProcessCount = $procs.Count
        MutexHeld = $mutexHeld
    }
}

function Get-ReloadDesktopMainIdentity {
    $procName = "ChatGPT"
    try {
        $resolved = Resolve-ProcName
        if ($resolved) { $procName = [string]$resolved }
    } catch { }
    $parts = New-Object System.Collections.ArrayList
    $all = @(Get-Process -Name $procName -ErrorAction SilentlyContinue | Sort-Object Id)
    foreach ($p in $all) {
        try {
            if ($p.MainWindowHandle -eq 0) { continue }
            $ticks = ""
            try { $ticks = [string]$p.StartTime.ToUniversalTime().Ticks } catch { }
            [void]$parts.Add([string]$p.Id + ":" + $ticks)
        } catch { }
    }
    return @{
        Found = ($parts.Count -gt 0)
        ProcName = $procName
        Identity = ($parts -join ",")
    }
}

function Get-ReloadReadiness([string]$cfgArg, [string]$catalogArg, [switch]$SkipTrayCheck) {
    $blockers = New-Object System.Collections.ArrayList
    $warnings = New-Object System.Collections.ArrayList
    $result = @{
        Ok = $false
        Blockers = $blockers
        Warnings = $warnings
        ConfigPath = ""
        CatalogPath = ""
        RecoveryPath = ""
        OriginalText = $null
        OriginalHash = $null
        Provider = ""
        Model = ""
        AvailableModels = @()
        TrayExited = $false
    }
    $cfgFull = ""
    try {
        if (-not $cfgArg) { $cfgArg = Get-ReloadDefaultConfigPath }
        $cfgFull = Get-ReloadFullPath $cfgArg
        $result.ConfigPath = $cfgFull
    } catch {
        [void]$blockers.Add("config path cannot be resolved: " + $_.Exception.Message)
        return $result
    }
    if (-not (Test-Path -LiteralPath $cfgFull -PathType Leaf)) {
        [void]$blockers.Add("config file not found or not a file: " + $cfgFull)
        return $result
    }
    $cfgDir = [IO.Path]::GetDirectoryName($cfgFull)
    $result.RecoveryPath = Get-ReloadRecoveryPath $cfgFull
    if (-not $SkipTrayCheck) {
        $tray = Test-ReloadTrayExited
        $result.TrayExited = [bool]$tray.Exited
        if (-not $tray.Exited) {
            [void]$blockers.Add("tray is still running (exit the switcher tray only, keep the Codex window open)")
        }
    } else {
        $result.TrayExited = $true
    }
    if (Test-Path -LiteralPath $result.RecoveryPath) {
        [void]$blockers.Add("unfinished recovery record exists: " + $result.RecoveryPath + " (run -Mode Restore first)")
    }
    $journalPaths = New-Object System.Collections.ArrayList
    foreach ($p in @((Join-Path $cfgDir ".tray-pending.json"), (Join-Path $cfgDir ".tray-hot-pending.json"))) {
        if ($journalPaths -notcontains $p) { [void]$journalPaths.Add($p) }
    }
    try {
        $root = Resolve-CodexRoot
        foreach ($name in @(".tray-pending.json", ".tray-hot-pending.json")) {
            $rp = Join-Path $root $name
            if ($journalPaths -notcontains $rp) { [void]$journalPaths.Add($rp) }
        }
    } catch { }
    foreach ($jp in @($journalPaths)) {
        if (Test-Path -LiteralPath $jp) {
            [void]$blockers.Add("transaction/journal file exists: " + $jp)
        }
    }
    $prefix = [IO.Path]::GetFileName($cfgFull) + $script:ReloadBackupMarker
    foreach ($f in @(Get-ChildItem -LiteralPath $cfgDir -Force -ErrorAction SilentlyContinue)) {
        if ([string]$f.Name -like ($prefix + "*")) {
            [void]$blockers.Add("leftover experiment backup exists: " + $f.FullName)
        }
    }
    $snap = $null
    try {
        $snap = Get-FileSnapshot $cfgFull
        if (-not [bool]$snap.Existed) { [void]$blockers.Add("config file disappeared while reading") }
    } catch {
        [void]$blockers.Add("cannot read config file: " + $_.Exception.GetType().Name)
    }
    if ($snap -and [bool]$snap.Existed) {
        $text = [string]$snap.Text
        $result.OriginalText = $text
        $result.OriginalHash = [string]$snap.Hash
        $names = @(Get-ReloadTopLevelKeyNames $text)
        $dupes = @($names | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name })
        if ($dupes.Count -gt 0) {
            [void]$blockers.Add("duplicate top-level TOML keys: " + ($dupes -join ", "))
        }
        $c1 = Get-ReloadTopLevelKeyCount $text "model_provider"
        $c2 = Get-ReloadTopLevelKeyCount $text "model"
        if ($c1 -ne 1) { [void]$blockers.Add("top-level model_provider must appear exactly once (found " + $c1 + ")") }
        if ($c2 -ne 1) { [void]$blockers.Add("top-level model must appear exactly once (found " + $c2 + ")") }
        $prov = Get-TopLevelValue $text "model_provider"
        $mod = Get-TopLevelValue $text "model"
        if ([string]::IsNullOrWhiteSpace($prov)) { [void]$blockers.Add("top-level model_provider is missing or not a quoted value") }
        if ([string]::IsNullOrWhiteSpace($mod)) { [void]$blockers.Add("top-level model is missing or not a quoted value") }
        if (-not [string]::IsNullOrWhiteSpace($prov)) { $result.Provider = [string]$prov }
        if (-not [string]::IsNullOrWhiteSpace($mod)) { $result.Model = [string]$mod }
        try {
            $probe = [IO.File]::Open($cfgFull, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::ReadWrite)
            $probe.Dispose()
        } catch {
            [void]$blockers.Add("config file is locked or not writable: " + $_.Exception.GetType().Name)
        }
    }
    $catalogFull = ""
    try {
        if (-not $catalogArg) { $catalogArg = Join-Path $cfgDir "models.json" }
        $catalogFull = Get-ReloadFullPath $catalogArg
        $result.CatalogPath = $catalogFull
        if (-not (Test-Path -LiteralPath $catalogFull -PathType Leaf)) {
            [void]$blockers.Add("model catalog not found: " + $catalogFull)
        } else {
            $models = @(Get-ReloadCatalogModels $catalogFull)
            $result.AvailableModels = $models
            if ($models.Count -lt 2) {
                [void]$blockers.Add("model catalog needs at least two visible model IDs (found " + $models.Count + ")")
            }
        }
    } catch {
        [void]$blockers.Add("model catalog check failed: " + $_.Exception.Message)
    }
    $result.Ok = ($blockers.Count -eq 0)
    return $result
}

function New-ReloadProviderSpec {
    $opId = [Guid]::NewGuid().ToString("N").Substring(0, 10)
    $a = [Guid]::NewGuid().ToString("N")
    $b = [Guid]::NewGuid().ToString("N")
    return @{
        OpId = $opId
        IdA = ("mpsc_reload_" + $opId + "_a")
        IdB = ("mpsc_reload_" + $opId + "_b")
        TokenA = ("mpsc-test-a-" + $a.Substring(0, 24))
        TokenB = ("mpsc-test-b-" + $b.Substring(0, 24))
    }
}

function New-ReloadProviderSectionText([string]$id, [int]$port, [string]$token) {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("[model_providers." + $id + "]")
    [void]$sb.AppendLine('name = "' + $id + '"')
    [void]$sb.AppendLine('base_url = "http://127.0.0.1:' + [string]$port + '/v1"')
    [void]$sb.AppendLine('wire_api = "responses"')
    [void]$sb.AppendLine('requires_openai_auth = false')
    [void]$sb.AppendLine('experimental_bearer_token = "' + $token + '"')
    return $sb.ToString()
}

function Build-ReloadTrialConfigTexts([string]$origText, $spec, [int]$portA, [int]$portB, [string]$modelA, [string]$modelB) {
    if (Test-ProviderSection $origText $spec.IdA -or (Test-ProviderSection $origText $spec.IdB)) {
        throw "generated temporary provider ID already exists in config"
    }
    $sep = ""
    if (-not ($origText.EndsWith("`n") -or $origText.EndsWith("`r"))) { $sep = "`r`n" }
    $tail = [Environment]::NewLine + [Environment]::NewLine +
        (New-ReloadProviderSectionText $spec.IdA $portA $spec.TokenA) +
        [Environment]::NewLine +
        (New-ReloadProviderSectionText $spec.IdB $portB $spec.TokenB)
    $withSections = $origText + $sep + $tail
    $textA = Set-TopLevelValue $withSections "model_provider" $spec.IdA
    $textA = Set-TopLevelValue $textA "model" $modelA
    $textB = Set-TopLevelValue $textA "model_provider" $spec.IdB
    $textB = Set-TopLevelValue $textB "model" $modelB
    if (-not (Test-TopLevelValue $textA "model_provider" $spec.IdA) -or -not (Test-TopLevelValue $textA "model" $modelA)) {
        throw "generated A config does not contain the target top-level values"
    }
    if (-not (Test-TopLevelValue $textB "model_provider" $spec.IdB) -or -not (Test-TopLevelValue $textB "model" $modelB)) {
        throw "generated B config does not contain the target top-level values"
    }
    if (-not (Test-ProviderSection $textA $spec.IdA) -or -not (Test-ProviderSection $textA $spec.IdB)) {
        throw "generated config is missing a temporary provider section"
    }
    $origHead = Get-TopLevelText $origText
    $origTail = $origText.Substring($origHead.Length)
    if ($origTail.Length -gt 0 -and (-not $textA.Contains($origTail) -or -not $textB.Contains($origTail))) {
        throw "existing provider sections or global tail were not preserved"
    }
    $origGlobalLines = @($origHead -split "`r?`n" | Where-Object { $_ -notmatch '^[ \t]*(model|model_provider)[ \t]*=' })
    $aGlobalLines = @((Get-TopLevelText $textA) -split "`r?`n" | Where-Object { $_ -notmatch '^[ \t]*(model|model_provider)[ \t]*=' })
    $bGlobalLines = @((Get-TopLevelText $textB) -split "`r?`n" | Where-Object { $_ -notmatch '^[ \t]*(model|model_provider)[ \t]*=' })
    if (($origGlobalLines -join "`n") -cne ($aGlobalLines -join "`n") -or ($origGlobalLines -join "`n") -cne ($bGlobalLines -join "`n")) {
        throw "global top-level settings were changed unexpectedly"
    }
    foreach ($p in @($spec.IdA, $spec.IdB)) {
        $authA = Test-ProviderAuthPolicy $textA $p
        if (-not [bool]$authA.Ok) { throw ("generated config failed auth policy: " + (@($authA.Problems) -join "; ")) }
        $authB = Test-ProviderAuthPolicy $textB $p
        if (-not [bool]$authB.Ok) { throw ("generated B config failed auth policy: " + (@($authB.Problems) -join "; ")) }
    }
    return @{
        TextA = $textA
        TextB = $textB
        HashA = (Get-TextSha256 $textA)
        HashB = (Get-TextSha256 $textB)
        CanonicalA = (Get-ReloadCanonicalHash $textA)
        CanonicalB = (Get-ReloadCanonicalHash $textB)
        SectionHashA = (Get-ReloadSectionCanonicalHash $textA ([string]$spec.IdA))
        SectionHashB = (Get-ReloadSectionCanonicalHash $textA ([string]$spec.IdB))
        PreserveCurrent = $false
    }
}

function Find-ReloadFirstUnquotedEq([string]$s) {
    $quote = [char]0
    for ($i = 0; $i -lt $s.Length; $i++) {
        $ch = $s[$i]
        if ($quote -eq [char]0) {
            if ($ch -eq [char]'"' -or $ch -eq [char]"'") { $quote = $ch; continue }
            if ($ch -eq [char]'#') { return -1 }
            if ($ch -eq [char]'=') { return $i }
        } else {
            if ($quote -eq [char]'"' -and $ch -eq [char]'\') { $i++; continue }
            if ($ch -eq $quote) { $quote = [char]0 }
        }
    }
    return -1
}

function Get-ReloadCanonicalText([string]$text) {
    if ($null -eq $text) { return "" }
    $t = ([string]$text).Replace("`r`n", "`n").Replace("`r", "`n")
    $lines = $t.Split([char]"`n")
    $out = New-Object System.Collections.ArrayList
    $inMulti = $false
    $multiDelim = ""
    foreach ($raw in $lines) {
        $line = [string]$raw
        if ($inMulti) {
            [void]$out.Add($line)
            if ($line.Contains($multiDelim)) { $inMulti = $false; $multiDelim = "" }
            continue
        }
        $trim = $line.Trim()
        if (-not $trim) { continue }
        if ($trim.StartsWith("#")) { [void]$out.Add($trim); continue }
        if ($trim.StartsWith("[") -and $trim.EndsWith("]") -and -not $trim.StartsWith("[[")) {
            $inner = $trim.Substring(1, $trim.Length - 2).Trim()
            [void]$out.Add("[" + $inner + "]")
            continue
        }
        $eq = Find-ReloadFirstUnquotedEq $trim
        if ($eq -gt 0) {
            $left = $trim.Substring(0, $eq).Trim()
            $right = $trim.Substring($eq + 1).Trim()
            [void]$out.Add($left + "=" + $right)
        } else {
            [void]$out.Add($trim)
        }
        $dq = ([regex]::Matches($trim, '"""')).Count
        $sq = ([regex]::Matches($trim, "'''")).Count
        if (($dq % 2) -eq 1) { $inMulti = $true; $multiDelim = '"""' }
        elseif (($sq % 2) -eq 1) { $inMulti = $true; $multiDelim = "'''" }
    }
    return ($out.ToArray() -join "`n")
}

function Test-ReloadFormattingEquivalent([string]$leftText, [string]$rightText) {
    if ($null -eq $leftText -or $null -eq $rightText) { return $false }
    return [string]::Equals((Get-ReloadCanonicalText $leftText), (Get-ReloadCanonicalText $rightText), [StringComparison]::Ordinal)
}

function Get-ReloadCanonicalHash([string]$text) {
    return (Get-TextSha256 (Get-ReloadCanonicalText $text))
}

function Get-ReloadSectionCanonicalHash([string]$text, [string]$id) {
    $body = Get-ProviderSectionBody $text $id
    if ($null -eq $body) { return "" }
    return (Get-TextSha256 (Get-ReloadCanonicalText $body))
}

function Get-ReloadTomlCommentIndex([string]$line) {
    if ($null -eq $line) { return -1 }
    $quote = [char]0
    for ($i = 0; $i -lt $line.Length; $i++) {
        $ch = $line[$i]
        if ($quote -eq [char]0) {
            if ($ch -eq [char]'#') { return $i }
            if ($ch -eq [char]'"' -or $ch -eq [char]"'") {
                if ($ch -eq [char]'"' -and ($i + 2) -lt $line.Length -and $line[$i + 1] -eq [char]'"' -and $line[$i + 2] -eq [char]'"') {
                    return -1
                }
                $quote = $ch
            }
        } else {
            if ($quote -eq [char]'"' -and $ch -eq [char]'\') { $i++; continue }
            if ($ch -eq $quote) { $quote = [char]0 }
        }
    }
    return -1
}

function Test-ReloadTomlKeyPath([string]$s) {
    if ([string]::IsNullOrWhiteSpace($s)) { return $false }
    $seg = '(?:[A-Za-z0-9_-]+|"(?:[^"\\]|\\.)*"|''[^'']*'')'
    $pat = '^[ \t]*' + $seg + '[ \t]*(?:\.[ \t]*' + $seg + '[ \t]*)*$'
    return [regex]::IsMatch($s, $pat)
}

function Update-ReloadMultiLineState([string]$line, [bool]$inMulti, [string]$delim) {
    if ($null -eq $line) { $line = "" }
    $i = 0
    $len = $line.Length
    $quote = [char]0
    while ($i -lt $len) {
        if ($inMulti) {
            if ($delim -eq '"""') {
                if ($line[$i] -eq [char]'\') { $i += 2; continue }
                if (($i + 2) -lt $len -and $line.Substring($i, 3) -eq '"""') {
                    $inMulti = $false
                    $delim = ""
                    $i += 3
                    continue
                }
            } else {
                if (($i + 2) -lt $len -and $line.Substring($i, 3) -eq "'''") {
                    $inMulti = $false
                    $delim = ""
                    $i += 3
                    continue
                }
            }
            $i++
            continue
        }
        $ch = $line[$i]
        if ($quote -ne [char]0) {
            if ($quote -eq [char]'"' -and $ch -eq [char]'\') { $i += 2; continue }
            if ($ch -eq $quote) { $quote = [char]0 }
            $i++
            continue
        }
        if ($ch -eq [char]'#') { break }
        if (($i + 2) -lt $len) {
            $three = $line.Substring($i, 3)
            if ($three -eq '"""' -or $three -eq "'''") {
                $inMulti = $true
                $delim = $three
                $i += 3
                continue
            }
        }
        if ($ch -eq [char]'"' -or $ch -eq [char]"'") { $quote = $ch; $i++; continue }
        $i++
    }
    return @{ InMulti = $inMulti; Delim = $delim }
}

function Add-ReloadFieldMapValue($map, [string]$path, [string]$value) {
    if (-not $map.ContainsKey($path)) { $map[$path] = New-Object System.Collections.ArrayList }
    [void]$map[$path].Add($value)
}

function Get-ReloadFieldMap([string]$text) {
    $map = @{}
    $section = ""
    $inMulti = $false
    $multiDelim = ""
    $multiKey = $null
    $t = ([string]$text).Replace("`r`n", "`n").Replace("`r", "`n")
    foreach ($raw in $t.Split([char]"`n")) {
        $line = [string]$raw
        if ($inMulti) {
            Add-ReloadFieldMapValue $map ([string]$multiKey) $line
            $st = Update-ReloadMultiLineState $line $true $multiDelim
            if (-not [bool]$st.InMulti) {
                $inMulti = $false
                $multiDelim = ""
                $multiKey = $null
            } else {
                $multiDelim = [string]$st.Delim
            }
            continue
        }
        $trim = $line.Trim()
        if (-not $trim) { continue }
        if ($trim.StartsWith("#")) {
            Add-ReloadFieldMapValue $map "#comment" $trim
            continue
        }
        if ($trim.StartsWith("[")) {
            $c = Get-ReloadTomlCommentIndex $trim
            $head = if ($c -ge 0) { $trim.Substring(0, $c).Trim() } else { $trim }
            $path = "(unknown)"
            if ($head.StartsWith("[[") -and $head.EndsWith("]]") -and $head.Length -ge 4) {
                $inner = $head.Substring(2, $head.Length - 4).Trim()
                if (Test-ReloadTomlKeyPath $inner) { $path = "[[" + $inner + "]]" }
            } elseif ($head.StartsWith("[") -and $head.EndsWith("]") -and $head.Length -ge 2) {
                $inner = $head.Substring(1, $head.Length - 2).Trim()
                if (Test-ReloadTomlKeyPath $inner) { $path = "[" + $inner + "]" }
            }
            if ($path -ne "(unknown)") { $section = $path }
            Add-ReloadFieldMapValue $map $path "section"
            continue
        }
        $eq = Find-ReloadFirstUnquotedEq $trim
        $path = "(unknown)"
        $value = $line
        if ($eq -gt 0) {
            $k = $trim.Substring(0, $eq).Trim()
            $v = $trim.Substring($eq + 1).Trim()
            if (Test-ReloadTomlKeyPath $k) {
                if ($section) { $path = $section + "." + $k } else { $path = $k }
                $value = $v
            }
        }
        Add-ReloadFieldMapValue $map $path $value
        $st = Update-ReloadMultiLineState $line $false ""
        if ([bool]$st.InMulti) {
            $inMulti = $true
            $multiDelim = [string]$st.Delim
            if ($path -ne "(unknown)") { $multiKey = $path } else { $multiKey = "(unknown)" }
        }
    }
    return $map
}

function Get-ReloadFieldDiffNames([string]$leftText, [string]$rightText) {
    $leftCanon = Get-ReloadCanonicalText $leftText
    $rightCanon = Get-ReloadCanonicalText $rightText
    if ([string]::Equals($leftCanon, $rightCanon, [StringComparison]::Ordinal)) { return @() }
    $lmap = Get-ReloadFieldMap $leftText
    $rmap = Get-ReloadFieldMap $rightText
    $keys = New-Object System.Collections.ArrayList
    foreach ($k in $lmap.Keys) { if (-not $keys.Contains([string]$k)) { [void]$keys.Add([string]$k) } }
    foreach ($k in $rmap.Keys) { if (-not $keys.Contains([string]$k)) { [void]$keys.Add([string]$k) } }
    $names = New-Object System.Collections.ArrayList
    foreach ($k in $keys) {
        $lv = "<missing>"
        $rv = "<missing>"
        if ($lmap.ContainsKey($k)) { $lv = (@($lmap[$k]) -join [string][char]1) }
        if ($rmap.ContainsKey($k)) { $rv = (@($rmap[$k]) -join [string][char]1) }
        if (-not [string]::Equals($lv, $rv, [StringComparison]::Ordinal)) {
            if (-not $names.Contains([string]$k)) { [void]$names.Add([string]$k) }
        }
    }
    if ($names.Count -eq 0) { [void]$names.Add("(order)") }
    return @($names | Sort-Object)
}

function Get-ReloadMergeRestorePlan($record, [string]$currentText, [string]$origText) {
    $out = @{ Ok = $false; Reason = ""; Text = ""; Hash = ""; Fields = @(); State = "" }
    $idA = "mpsc_reload_" + [string]$record.OpId + "_a"
    $idB = "mpsc_reload_" + [string]$record.OpId + "_b"
    if ([string]::IsNullOrWhiteSpace([string]$record.ModelA) -or
        [string]::IsNullOrWhiteSpace([string]$record.ModelB) -or
        -not (Test-ReloadHexHash ([string]$record.SectionHashA)) -or
        -not (Test-ReloadHexHash ([string]$record.SectionHashB))) {
        $out.Reason = "recovery record lacks experiment merge metadata"
        return $out
    }
    if ([string]::IsNullOrWhiteSpace($currentText)) { $out.Reason = "current config is empty"; return $out }
    if ((Get-ReloadTopLevelKeyCount $currentText "model_provider") -ne 1 -or
        (Get-ReloadTopLevelKeyCount $currentText "model") -ne 1) {
        $out.Reason = "managed top-level keys are missing or duplicated"
        return $out
    }
    $prov = [string](Get-TopLevelValue $currentText "model_provider")
    $model = [string](Get-TopLevelValue $currentText "model")
    if ((Test-StrEq $prov $idA) -and (Test-StrEq $model ([string]$record.ModelA))) {
        $out.State = "A"
    } elseif ((Test-StrEq $prov $idB) -and (Test-StrEq $model ([string]$record.ModelB))) {
        $out.State = "B"
    } else {
        $out.Reason = "managed top-level keys no longer match experiment ownership"
        return $out
    }
    foreach ($pair in @(
        @{ Id = $idA; Hash = [string]$record.SectionHashA },
        @{ Id = $idB; Hash = [string]$record.SectionHashB }
    )) {
        if ((Get-ProviderSectionCount $currentText ([string]$pair.Id)) -ne 1) {
            $out.Reason = "temporary provider section count is not one"
            return $out
        }
        $h = Get-ReloadSectionCanonicalHash $currentText ([string]$pair.Id)
        if (-not (Test-StrEq $h ([string]$pair.Hash))) {
            $out.Reason = "temporary provider section content no longer matches experiment ownership"
            return $out
        }
    }
    $origProv = [string](Get-TopLevelValue $origText "model_provider")
    $origModel = [string](Get-TopLevelValue $origText "model")
    if ([string]::IsNullOrWhiteSpace($origProv) -or [string]::IsNullOrWhiteSpace($origModel)) {
        $out.Reason = "original provider or model is missing from backup"
        return $out
    }
    $sections = @(Get-ConfigSections $currentText)
    $spans = New-Object System.Collections.ArrayList
    foreach ($s in $sections) {
        if ([string]$s.Name -eq ("model_providers." + $idA) -or [string]$s.Name -eq ("model_providers." + $idB)) {
            [void]$spans.Add(@{ Start = [int]$s.Start; End = [int]$s.End })
        }
    }
    if ($spans.Count -ne 2) {
        $out.Reason = "temporary provider sections cannot be isolated for merge"
        return $out
    }
    $merged = $currentText
    foreach ($sp in @($spans | Sort-Object { $_.Start } -Descending)) {
        $merged = $merged.Remove([int]$sp.Start, ([int]$sp.End - [int]$sp.Start))
    }
    try {
        $merged = Set-TopLevelValue $merged "model" $origModel
        $merged = Set-TopLevelValue $merged "model_provider" $origProv
    } catch {
        $out.Reason = "managed top-level keys cannot be restored losslessly"
        return $out
    }
    if ((Get-ProviderSectionCount $merged $idA) -ne 0 -or (Get-ProviderSectionCount $merged $idB) -ne 0) {
        $out.Reason = "temporary provider sections remain after merge"
        return $out
    }
    if (-not (Test-TopLevelValue $merged "model_provider" $origProv) -or
        -not (Test-TopLevelValue $merged "model" $origModel)) {
        $out.Reason = "restored managed top-level keys do not match expected result"
        return $out
    }
    $fields = @(Get-ReloadFieldDiffNames $origText $merged)
    if ($fields.Count -eq 0 -and -not [string]::Equals($merged, $origText, [StringComparison]::Ordinal)) {
        $fields = @("(formatting)")
    }
    $out.Ok = $true
    $out.Text = $merged
    $out.Hash = Get-TextSha256 $merged
    $out.Fields = $fields
    return $out
}

function New-ReloadListener([string]$code, [string]$expectedToken) {
    $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
    return @{
        Code = $code
        Listener = $listener
        Port = $port
        ExpectedToken = $expectedToken
        Accepted = 0
        Closed = $false
    }
}

function Stop-ReloadListener($ln) {
    if (-not $ln) { return }
    if ($ln.Closed) { return }
    $ln.Closed = $true
    try { $ln.Listener.Stop() } catch { }
}

function Stop-ReloadListenerContext($ctx) {
    if (-not $ctx) { return }
    foreach ($ln in @($ctx.Listeners)) { Stop-ReloadListener $ln }
}

function Start-ReloadListenerContext($spec) {
    $a = New-ReloadListener "A" $spec.TokenA
    try {
        $b = New-ReloadListener "B" $spec.TokenB
    } catch {
        Stop-ReloadListener $a
        throw
    }
    $listeners = New-Object System.Collections.ArrayList
    [void]$listeners.Add($a)
    [void]$listeners.Add($b)
    return @{
        Listeners = $listeners.ToArray()
        Events = (New-Object System.Collections.ArrayList)
        ActiveMarker = ""
    }
}

function Send-ReloadHttpResponse($client, [int]$code, [string]$message) {
    try {
        $json = '{"error":{"message":"' + $message + '","type":"invalid_request_error"}}'
        $bodyBytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($json)
        $reason = "OK"
        if ($code -eq 400) { $reason = "Bad Request" }
        elseif ($code -eq 404) { $reason = "Not Found" }
        elseif ($code -eq 413) { $reason = "Payload Too Large" }
        $head = "HTTP/1.1 " + [string]$code + " " + $reason + "`r`n" +
            "Content-Type: application/json`r`n" +
            "Content-Length: " + [string]$bodyBytes.Length + "`r`n" +
            "Connection: close`r`n`r`n"
        $headBytes = [Text.Encoding]::ASCII.GetBytes($head)
        $stream = $client.GetStream()
        $stream.WriteTimeout = 2000
        $stream.Write($headBytes, 0, $headBytes.Length)
        $stream.Write($bodyBytes, 0, $bodyBytes.Length)
        $stream.Flush()
    } catch { }
}

function ConvertFrom-ReloadChunkedBytes([byte[]]$bytes) {
    try {
        $ascii = [Text.Encoding]::ASCII.GetString($bytes)
        $pos = 0
        $ms = New-Object IO.MemoryStream
        while ($pos -lt $ascii.Length) {
            $lineEnd = $ascii.IndexOf("`r`n", $pos)
            if ($lineEnd -lt 0) { break }
            $line = $ascii.Substring($pos, $lineEnd - $pos)
            $semi = $line.IndexOf(';')
            if ($semi -ge 0) { $line = $line.Substring(0, $semi) }
            $size = 0
            if (-not [int]::TryParse($line.Trim(), [Globalization.NumberStyles]::HexNumber, [Globalization.CultureInfo]::InvariantCulture, [ref]$size)) { break }
            $pos = $lineEnd + 2
            if ($size -eq 0) { break }
            if ($pos + $size -gt $bytes.Length) { break }
            $ms.Write($bytes, $pos, $size)
            $pos += $size
            if ($pos + 2 -le $bytes.Length) { $pos += 2 }
        }
        return (New-Object System.Text.UTF8Encoding($false)).GetString($ms.ToArray())
    } catch { return "" }
}

function Read-ReloadHttpRequest($client) {
    $result = @{
        Ok = $false; Method = ""; Path = ""; Headers = @{}
        BodyText = ""; TooLarge = $false; TimedOut = $false
    }
    $stream = $client.GetStream()
    $stream.ReadTimeout = 1000
    $stream.WriteTimeout = 2000
    $ms = New-Object IO.MemoryStream
    $buf = New-Object byte[] 4096
    $deadline = (Get-Date).AddMilliseconds($script:ReloadReadTimeoutMs)
    $headerEnd = -1
    $sepLen = 0
    while ((Get-Date) -lt $deadline) {
        $n = 0
        try { $n = $stream.Read($buf, 0, $buf.Length) }
        catch [System.IO.IOException] {
            if ((Get-Date) -ge $deadline) { $result.TimedOut = $true; break }
            continue
        } catch { break }
        if ($n -le 0) { break }
        if (($ms.Length + $n) -gt $script:ReloadMaxRequestBytes) { $result.TooLarge = $true; break }
        $ms.Write($buf, 0, $n)
        $arr = $ms.ToArray()
        $text = [Text.Encoding]::ASCII.GetString($arr)
        $idx = $text.IndexOf("`r`n`r`n")
        $useLen = 4
        if ($idx -lt 0) {
            $idx = $text.IndexOf("`n`n")
            $useLen = 2
        }
        if ($idx -ge 0) { $headerEnd = $idx; $sepLen = $useLen; break }
    }
    if ($headerEnd -lt 0) { return $result }
    $all = $ms.ToArray()
    $headLen = $headerEnd + $sepLen
    if ($headLen -gt $all.Length) { return $result }
    $headText = [Text.Encoding]::ASCII.GetString($all, 0, $headerEnd)
    $headLines = @($headText -split "`r?`n")
    if ($headLines.Count -eq 0) { return $result }
    $reqParts = @($headLines[0] -split '\s+')
    if ($reqParts.Count -lt 2) { return $result }
    $result.Method = ([string]$reqParts[0]).ToUpperInvariant()
    $target = [string]$reqParts[1]
    $q = $target.IndexOf('?')
    if ($q -ge 0) { $target = $target.Substring(0, $q) }
    $result.Path = $target
    $headers = @{}
    for ($i = 1; $i -lt $headLines.Count; $i++) {
        $line = [string]$headLines[$i]
        $colon = $line.IndexOf(':')
        if ($colon -le 0) { continue }
        $k = $line.Substring(0, $colon).Trim().ToLowerInvariant()
        $v = $line.Substring($colon + 1).Trim()
        if ($headers.ContainsKey($k)) { $headers[$k] = [string]$headers[$k] + "," + $v }
        else { $headers[$k] = $v }
    }
    $result.Headers = $headers
    $bodyBytes = New-Object IO.MemoryStream
    $have = $all.Length - $headLen
    if ($have -gt 0) { $bodyBytes.Write($all, $headLen, $have) }
    $chunked = $false
    if ($headers.ContainsKey("transfer-encoding")) {
        if (([string]$headers["transfer-encoding"]).ToLowerInvariant().Contains("chunked")) { $chunked = $true }
    }
    $contentLength = -1
    if ($headers.ContainsKey("content-length")) {
        $cl = 0
        if ([int]::TryParse([string]$headers["content-length"], [ref]$cl)) { $contentLength = $cl }
    }
    if ($contentLength -gt $script:ReloadMaxRequestBytes) { $result.TooLarge = $true; return $result }
    $needMore = $false
    if ($chunked) {
        $asciiBody = [Text.Encoding]::ASCII.GetString($bodyBytes.ToArray())
        if ($asciiBody.IndexOf("`r`n0`r`n`r`n") -lt 0) { $needMore = $true }
    } elseif ($contentLength -ge 0 -and $bodyBytes.Length -lt $contentLength) {
        $needMore = $true
    }
    while ($needMore -and (Get-Date) -lt $deadline) {
        $n = 0
        try { $n = $stream.Read($buf, 0, $buf.Length) }
        catch [System.IO.IOException] {
            if ((Get-Date) -ge $deadline) { $result.TimedOut = $true; break }
            continue
        } catch { break }
        if ($n -le 0) { break }
        if (($ms.Length + $n) -gt $script:ReloadMaxRequestBytes) { $result.TooLarge = $true; return $result }
        $ms.Write($buf, 0, $n)
        $bodyBytes.Write($buf, 0, $n)
        if ($chunked) {
            $asciiBody = [Text.Encoding]::ASCII.GetString($bodyBytes.ToArray())
            if ($asciiBody.IndexOf("`r`n0`r`n`r`n") -ge 0) { $needMore = $false }
        } elseif ($bodyBytes.Length -ge $contentLength) {
            $needMore = $false
        }
    }
    if ($result.TooLarge) { return $result }
    $rawBody = $bodyBytes.ToArray()
    if ($contentLength -ge 0 -and $rawBody.Length -gt $contentLength) {
        $trim = New-Object byte[] $contentLength
        [Array]::Copy($rawBody, 0, $trim, 0, $contentLength)
        $rawBody = $trim
    }
    if ($chunked) { $result.BodyText = ConvertFrom-ReloadChunkedBytes $rawBody }
    else { $result.BodyText = (New-Object System.Text.UTF8Encoding($false)).GetString($rawBody) }
    $result.Ok = $true
    return $result
}

function New-ReloadStageMarker([string]$stage) {
    $id = [Guid]::NewGuid().ToString("N").Substring(0, 8)
    return ("mpsc-" + [string]$stage + "-" + $id)
}

function Get-ReloadContentText($content) {
    if ($null -eq $content) { return $null }
    if ($content -is [string]) { return [string]$content }
    if ($content -is [System.Collections.IEnumerable]) {
        $sb = New-Object System.Text.StringBuilder
        foreach ($part in @($content)) {
            if ($null -eq $part) { continue }
            if ($part -is [string]) { [void]$sb.Append(" ").Append([string]$part); continue }
            $tx = Get-ReloadObjProp $part "text"
            if ($tx -is [string]) {
                [void]$sb.Append(" ").Append([string]$tx)
            } elseif ($null -ne $tx) {
                $v = Get-ReloadObjProp $tx "value"
                if ($v -is [string]) { [void]$sb.Append(" ").Append([string]$v) }
            } else {
                $c = Get-ReloadObjProp $part "content"
                if ($c -is [string]) { [void]$sb.Append(" ").Append([string]$c) }
            }
        }
        $out = $sb.ToString().Trim()
        if ($out) { return $out }
        return $null
    }
    $text = Get-ReloadObjProp $content "text"
    if ($text -is [string]) { return [string]$text }
    return $null
}

function Get-ReloadLatestUserInputText($bodyDoc) {
    if ($null -eq $bodyDoc) { return $null }
    $inp = Get-ReloadObjProp $bodyDoc "input"
    if ($null -eq $inp) { $inp = Get-ReloadObjProp $bodyDoc "messages" }
    if ($null -eq $inp) { return $null }
    if ($inp -is [string]) { return [string]$inp }
    $items = @($inp)
    if ($items.Count -eq 0) { return $null }
    $hasRole = $false
    foreach ($it in $items) {
        if ($null -eq $it -or $it -is [string]) { continue }
        $role = [string](Get-ReloadObjProp $it "role")
        if ($role) { $hasRole = $true; break }
    }
    if ($hasRole) {
        for ($i = $items.Count - 1; $i -ge 0; $i--) {
            $it = $items[$i]
            if ($null -eq $it -or $it -is [string]) { continue }
            $role = [string](Get-ReloadObjProp $it "role")
            if ($role -eq "user") {
                return (Get-ReloadContentText (Get-ReloadObjProp $it "content"))
            }
        }
        return $null
    }
    $sb = New-Object System.Text.StringBuilder
    foreach ($it in $items) {
        if ($it -is [string]) { [void]$sb.Append(" ").Append([string]$it); continue }
        $t = Get-ReloadContentText $it
        if ($t) { [void]$sb.Append(" ").Append([string]$t) }
    }
    $joined = $sb.ToString().Trim()
    if ($joined) { return $joined }
    return $null
}

function Get-ReloadBPhaseObservation($wait, [string]$modelA, [string]$modelB) {
    if ($null -eq $wait) { return "NO_VALID_REQUEST" }
    if ([string]$wait.Outcome -ne "Inference") { return "NO_VALID_REQUEST" }
    $ev = $wait.Event
    if ($null -eq $ev -or -not [bool]$ev.MarkerMatch) { return "NO_VALID_REQUEST" }
    if ([bool]$ev.UnexpectedCredential) { return "NO_VALID_REQUEST" }
    if ([string]$ev.Endpoint -eq "B" -and [bool]$ev.TokenMatch -and [string]$ev.Model -eq $modelB) { return "B_AND_MODEL_MATCH" }
    if ([string]$ev.Endpoint -eq "A" -and [bool]$ev.TokenMatch -and [string]$ev.Model -eq $modelA) { return "STILL_A" }
    return "PROVIDER_MODEL_MISMATCH"
}

function Get-ReloadSocketEvent($ln, [string]$expectedMarker = "") {
    $client = $null
    try {
        $client = $ln.Listener.AcceptTcpClient()
    } catch {
        return $null
    }
    $ln.Accepted++
    $ev = @{
        Endpoint = [string]$ln.Code
        Port = [int]$ln.Port
        Time = (Get-Date).ToString("o")
        Method = ""
        Path = ""
        Kind = "Limit"
        Model = ""
        TokenMatch = $false
        UnexpectedCredential = $false
        MarkerMatch = $false
        InputParseable = $false
        TooLarge = $false
        TimedOut = $false
    }
    try {
        if ($ln.Accepted -gt $script:ReloadMaxAccepts) {
            Send-ReloadHttpResponse $client 413 ("MPSC_RELOAD_TEST_" + $ln.Code + "_429")
            return $ev
        }
        $req = Read-ReloadHttpRequest $client
        $ev.Method = [string]$req.Method
        $ev.Path = [string]$req.Path
        $ev.TooLarge = [bool]$req.TooLarge
        $ev.TimedOut = [bool]$req.TimedOut
        if ($ev.TooLarge) {
            $ev.Kind = "TooLarge"
            Send-ReloadHttpResponse $client 413 ("MPSC_RELOAD_TEST_" + $ln.Code + "_413")
            return $ev
        }
        if (-not [bool]$req.Ok) {
            $ev.Kind = "Malformed"
            Send-ReloadHttpResponse $client 400 ("MPSC_RELOAD_TEST_" + $ln.Code + "_400")
            return $ev
        }
        $headers = $req.Headers
        $auth = [string]$headers["authorization"]
        $apiKey = [string]$headers["x-api-key"]
        $expected = [string]$ln.ExpectedToken
        if ($auth) {
            $a = $auth.Trim()
            if ($a.Length -gt 7 -and $a.Substring(0, 7).ToLowerInvariant() -eq "bearer ") {
                if ([string]::Equals($a.Substring(7).Trim(), $expected, [StringComparison]::Ordinal)) { $ev.TokenMatch = $true }
                else { $ev.UnexpectedCredential = $true }
            } else {
                $ev.UnexpectedCredential = $true
            }
        }
        if ($apiKey) {
            if ([string]::Equals($apiKey.Trim(), $expected, [StringComparison]::Ordinal)) {
                if (-not $auth) { $ev.TokenMatch = $true }
            } else {
                $ev.UnexpectedCredential = $true
            }
        }
        $kind = "Other"
        if ([string]$req.Method -eq "POST" -and [string]$req.Path -eq "/v1/responses") {
            $kind = "Inference"
        }
        $ev.Kind = $kind
        if ($kind -eq "Inference" -and -not [string]::IsNullOrWhiteSpace([string]$req.BodyText)) {
            try {
                $bodyDoc = ConvertFrom-JsonSafe ([string]$req.BodyText)
                if ($null -ne $bodyDoc) {
                    $m = [string](Get-ReloadObjProp $bodyDoc "model")
                    if ($m) { $ev.Model = $m }
                    $inputText = Get-ReloadLatestUserInputText $bodyDoc
                    if ($null -ne $inputText) {
                        $ev.InputParseable = $true
                        if (-not [string]::IsNullOrEmpty($expectedMarker) -and
                            $inputText.IndexOf($expectedMarker, [StringComparison]::Ordinal) -ge 0) {
                            $ev.MarkerMatch = $true
                        }
                    }
                }
            } catch { }
        }
        if ($kind -eq "Inference") {
            Send-ReloadHttpResponse $client 400 ("MPSC_RELOAD_TEST_" + $ln.Code + "_400")
        } else {
            Send-ReloadHttpResponse $client 404 ("MPSC_RELOAD_TEST_" + $ln.Code + "_404")
        }
    } catch {
        try { Send-ReloadHttpResponse $client 400 ("MPSC_RELOAD_TEST_" + $ln.Code + "_400") } catch { }
    } finally {
        try { if ($client) { $client.Close() } } catch { }
    }
    return $ev
}

function Poll-ReloadListeners($ctx) {
    if (-not $ctx) { return }
    foreach ($ln in @($ctx.Listeners)) {
        if ($ln.Closed) { continue }
        $guard = 0
        try {
            while ($ln.Listener.Pending() -and $guard -lt 16) {
                $guard++
                $ev = Get-ReloadSocketEvent $ln ([string]$ctx.ActiveMarker)
                if ($ev) { [void]$ctx.Events.Add($ev) }
            }
        } catch { }
    }
}

function Wait-ReloadInference($ctx, [int]$fromIndex, [int]$timeoutSec, [string]$cfgPath, [string]$expectedHash, [string]$expectedMarker = "") {
    if ($ctx -and $ctx.ContainsKey("ActiveMarker")) { $ctx.ActiveMarker = [string]$expectedMarker }
    $deadline = (Get-Date).AddSeconds([Math]::Max(1, $timeoutSec))
    while ((Get-Date) -lt $deadline) {
        Poll-ReloadListeners $ctx
        $cur = Get-FileSha256 $cfgPath
        if (-not (Test-StrEq ([string]$cur) ([string]$expectedHash))) {
            throw "EXTERNAL_MODIFICATION: config hash changed while waiting: " + $cfgPath
        }
        for ($i = $fromIndex; $i -lt $ctx.Events.Count; $i++) {
            $ev = $ctx.Events[$i]
            if ([bool]$ev.UnexpectedCredential) {
                return @{ Outcome = "UnexpectedCredential"; Event = $ev }
            }
        }
        for ($i = $fromIndex; $i -lt $ctx.Events.Count; $i++) {
            $ev = $ctx.Events[$i]
            if ([string]$ev.Kind -eq "Inference" -and [bool]$ev.MarkerMatch -and [bool]$ev.InputParseable) {
                return @{ Outcome = "Inference"; Event = $ev }
            }
        }
        Start-Sleep -Milliseconds 100
    }
    return @{ Outcome = "Timeout"; Event = $null }
}

function Send-ReloadSyntheticRequest([int]$port, [string]$method, [string]$path, [string]$token, [string]$bodyText, $ctx = $null) {
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $client.Connect("127.0.0.1", $port)
        $client.ReceiveTimeout = 5000
        $client.SendTimeout = 5000
        $bodyBytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes([string]$bodyText)
        $head = [string]$method + " " + [string]$path + " HTTP/1.1`r`n" +
            "Host: 127.0.0.1:" + [string]$port + "`r`n" +
            "Authorization: Bearer " + [string]$token + "`r`n" +
            "Content-Type: application/json`r`n" +
            "Content-Length: " + [string]$bodyBytes.Length + "`r`n" +
            "Connection: close`r`n`r`n"
        $stream = $client.GetStream()
        $hb = [Text.Encoding]::ASCII.GetBytes($head)
        $stream.Write($hb, 0, $hb.Length)
        if ($bodyBytes.Length -gt 0) { $stream.Write($bodyBytes, 0, $bodyBytes.Length) }
        $stream.Flush()
        $ms = New-Object IO.MemoryStream
        $buf = New-Object byte[] 2048
        $deadline = (Get-Date).AddSeconds(5)
        while ((Get-Date) -lt $deadline) {
            if ($ctx) { Poll-ReloadListeners $ctx }
            if ($stream.DataAvailable) {
                try { $n = $stream.Read($buf, 0, $buf.Length) } catch { break }
                if ($n -le 0) { break }
                $ms.Write($buf, 0, $n)
            } else {
                Start-Sleep -Milliseconds 25
            }
        }
        return [Text.Encoding]::UTF8.GetString($ms.ToArray())
    } finally {
        try { $client.Close() } catch { }
    }
}

function Copy-ReloadBackupWithAcl([string]$cfgPath, [string]$backupPath) {
    if (Test-Path -LiteralPath $backupPath) { throw ("backup path already exists: " + $backupPath) }
    $hash = Copy-NewFile $cfgPath $backupPath
    try {
        $acl = Get-Acl -LiteralPath $cfgPath
        Set-Acl -LiteralPath $backupPath -AclObject $acl
    } catch {
        Remove-FileQuiet $backupPath
        throw ("cannot inherit config access restrictions for backup: " + $_.Exception.GetType().Name)
    }
    $expect = Get-FileSha256 $cfgPath
    if (-not (Test-StrEq ([string]$hash) ([string]$expect))) {
        Remove-FileQuiet $backupPath
        throw "backup digest mismatch"
    }
    return $hash
}

function New-ReloadRecoveryRecord([string]$opId, [string]$cfgPath, [string]$backupPath, [string]$originalHash, $steps, $meta = $null) {
    $stepList = New-Object System.Collections.ArrayList
    foreach ($s in @($steps)) {
        [void]$stepList.Add([ordered]@{ name = [string]$s.Name; expectedHash = [string]$s.ExpectedHash })
    }
    $modelA = ""; $modelB = ""; $canonA = ""; $canonB = ""; $secA = ""; $secB = ""
    $preserve = $false
    if ($meta) {
        $modelA = [string](Get-ReloadObjProp $meta "ModelA")
        $modelB = [string](Get-ReloadObjProp $meta "ModelB")
        $canonA = [string](Get-ReloadObjProp $meta "CanonicalA")
        $canonB = [string](Get-ReloadObjProp $meta "CanonicalB")
        $secA = [string](Get-ReloadObjProp $meta "SectionHashA")
        $secB = [string](Get-ReloadObjProp $meta "SectionHashB")
        $preserve = [bool](Get-ReloadObjProp $meta "PreserveCurrent")
    }
    return [ordered]@{
        opId = [string]$opId
        targetPath = [string]$cfgPath
        backupPath = [string]$backupPath
        originalHash = [string]$originalHash
        steps = $stepList.ToArray()
        modelA = $modelA
        modelB = $modelB
        canonicalA = $canonA
        canonicalB = $canonB
        sectionHashA = $secA
        sectionHashB = $secB
        preserveCurrent = $preserve
    }
}

function New-ReloadRecordMeta($built, [string]$modelA, [string]$modelB) {
    return @{
        ModelA = [string]$modelA
        ModelB = [string]$modelB
        CanonicalA = [string]$built.CanonicalA
        CanonicalB = [string]$built.CanonicalB
        SectionHashA = [string]$built.SectionHashA
        SectionHashB = [string]$built.SectionHashB
        PreserveCurrent = [bool]$built.PreserveCurrent
    }
}

function Save-ReloadRecoveryRecord([string]$recordPath, $record) {
    $json = ($record | ConvertTo-Json -Depth 6 -Compress)
    Write-TextAtomicFile $recordPath $json "reload-recovery"
    if (-not (Test-Path -LiteralPath $recordPath)) { throw "recovery record was not persisted" }
}

function Read-ReloadRecoveryRecord([string]$recordPath, [string]$cfgPath) {
    if (-not (Test-Path -LiteralPath $recordPath -PathType Leaf)) { throw ("recovery record not found: " + $recordPath) }
    try {
        $doc = [IO.File]::ReadAllText($recordPath) | ConvertFrom-Json
    } catch {
        throw ("recovery record cannot be parsed: " + $recordPath)
    }
    $opId = [string](Get-ReloadObjProp $doc "opId")
    $target = [string](Get-ReloadObjProp $doc "targetPath")
    $backup = [string](Get-ReloadObjProp $doc "backupPath")
    $origHash = [string](Get-ReloadObjProp $doc "originalHash")
    if ([string]::IsNullOrWhiteSpace($opId) -or $opId -notmatch '^[0-9a-f]{8,32}$') { throw "recovery record opId is invalid" }
    if (-not (Test-ReloadHexHash $origHash)) { throw "recovery record originalHash is invalid" }
    $targetFull = Get-ReloadFullPath $target
    $cfgFull = Get-ReloadFullPath $cfgPath
    if (-not [string]::Equals($targetFull, $cfgFull, [StringComparison]::OrdinalIgnoreCase)) {
        throw "recovery record does not belong to this config path"
    }
    $backupFull = Get-ReloadFullPath $backup
    $dir = [IO.Path]::GetDirectoryName($cfgFull)
    $bdir = [IO.Path]::GetDirectoryName($backupFull)
    if (-not [string]::Equals($dir, $bdir, [StringComparison]::OrdinalIgnoreCase)) {
        throw "recovery record backup is not in the config directory"
    }
    $expectPrefix = [IO.Path]::GetFileName($cfgFull) + $script:ReloadBackupMarker
    $expectBackupName = $expectPrefix + $opId
    if (-not [string]::Equals([IO.Path]::GetFileName($backupFull), $expectBackupName, [StringComparison]::Ordinal)) {
        throw "recovery record backup name does not match this experiment"
    }
    $steps = New-Object System.Collections.ArrayList
    $first = $true
    foreach ($s in @(Get-ReloadObjProp $doc "steps")) {
        if ($null -eq $s) { throw "recovery record step is invalid" }
        $nm = [string](Get-ReloadObjProp $s "name")
        $eh = [string](Get-ReloadObjProp $s "expectedHash")
        if ([string]::IsNullOrWhiteSpace($nm) -or -not (Test-ReloadHexHash $eh)) {
            throw "recovery record step hash is invalid"
        }
        if ($first -and -not (Test-StrEq $eh $origHash)) {
            throw "recovery record baseline hash does not match original hash"
        }
        $first = $false
        [void]$steps.Add(@{ Name = $nm; ExpectedHash = $eh })
    }
    if ($steps.Count -eq 0) { throw "recovery record has no steps" }
    $modelA = [string](Get-ReloadObjProp $doc "modelA")
    $modelB = [string](Get-ReloadObjProp $doc "modelB")
    $canonA = [string](Get-ReloadObjProp $doc "canonicalA")
    $canonB = [string](Get-ReloadObjProp $doc "canonicalB")
    $secA = [string](Get-ReloadObjProp $doc "sectionHashA")
    $secB = [string](Get-ReloadObjProp $doc "sectionHashB")
    foreach ($h in @($canonA, $canonB, $secA, $secB)) {
        if ($h -and -not (Test-ReloadHexHash $h)) { throw "recovery record experiment hash is invalid" }
    }
    $preserve = [bool](Get-ReloadObjProp $doc "preserveCurrent")
    return @{
        OpId = $opId
        TargetPath = $cfgFull
        BackupPath = $backupFull
        OriginalHash = $origHash
        Steps = $steps.ToArray()
        ModelA = $modelA
        ModelB = $modelB
        CanonicalA = $canonA
        CanonicalB = $canonB
        SectionHashA = $secA
        SectionHashB = $secB
        PreserveCurrent = $preserve
    }
}

function Invoke-ReloadConfigWrite([string]$cfgPath, [string]$newText, [string]$expectedBefore, [string]$expectedAfter, [string]$opId, [string]$stepName) {
    if (-not (Test-Path -LiteralPath $cfgPath -PathType Leaf)) { throw "config file missing before write" }
    $cur = [string](Get-FileSha256 $cfgPath)
    if (-not (Test-StrEq $cur ([string]$expectedBefore))) {
        throw "EXTERNAL_MODIFICATION: config changed before write step " + $stepName
    }
    $dir = [IO.Path]::GetDirectoryName($cfgPath)
    $name = [IO.Path]::GetFileName($cfgPath)
    $tmp = Join-Path $dir ("." + $name + ".mpsc-reload-" + $opId + "." + $stepName + ".tmp")
    $prev = Join-Path $dir ("." + $name + ".mpsc-reload-" + $opId + "." + $stepName + ".previous")
    if (Test-Path -LiteralPath $tmp) { throw ("temporary file already exists: " + $tmp) }
    if (Test-Path -LiteralPath $prev) { throw ("previous-version file already exists: " + $prev) }
    $tmp = $tmp
    $moved = $false
    try {
        $h = Write-NewTextFile $tmp $newText
        if (-not (Test-StrEq ([string]$h) ([string]$expectedAfter))) {
            throw ("prepared temp hash does not match expected step digest: " + $stepName)
        }
        $cur2 = [string](Get-FileSha256 $cfgPath)
        if (-not (Test-StrEq $cur2 ([string]$expectedBefore))) {
            throw "EXTERNAL_MODIFICATION: config changed before replace step " + $stepName
        }
        [IO.File]::Replace($tmp, $cfgPath, $prev)
        $moved = $true
        $tmp = $null
        $prevHash = [string](Get-FileSha256 $prev)
        $targetHash = [string](Get-FileSha256 $cfgPath)
        if (-not (Test-StrEq $prevHash ([string]$expectedBefore))) {
            $candidate = $cfgPath + ".mpsc-reload-candidate-" + $opId
            try { if (-not (Test-Path -LiteralPath $candidate)) { [void](Copy-NewFile $cfgPath $candidate) } } catch { }
            try { [IO.File]::Replace($prev, $cfgPath, [NullString]::Value) } catch { }
            throw "EXTERNAL_MODIFICATION: concurrent change detected during replace step " + $stepName
        }
        if (-not (Test-StrEq $targetHash ([string]$expectedAfter))) {
            $candidate = $cfgPath + ".mpsc-reload-candidate-" + $opId
            try { if (-not (Test-Path -LiteralPath $candidate)) { [void](Copy-NewFile $cfgPath $candidate) } } catch { }
            throw "WRITE_VERIFY_FAILURE: post-write digest mismatch step " + $stepName
        }
        Remove-Item -LiteralPath $prev -Force -ErrorAction Stop
        if ((Test-Path -LiteralPath $prev)) { throw "previous-version file was not removed" }
        if (-not (Test-StrEq ([string](Get-FileSha256 $cfgPath)) ([string]$expectedAfter))) {
            throw "WRITE_VERIFY_FAILURE: final digest mismatch step " + $stepName
        }
        return $expectedAfter
    } finally {
        if ($tmp -and (Test-Path -LiteralPath $tmp)) { try { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } catch { } }
    }
}

function Remove-ReloadArtifacts($record, [string]$recordPath = "") {
    if ($record.BackupPath -and (Test-Path -LiteralPath $record.BackupPath)) {
        Remove-Item -LiteralPath $record.BackupPath -Force -ErrorAction Stop
        if (Test-Path -LiteralPath $record.BackupPath) { throw "backup file still exists" }
    }
    $recPath = $recordPath
    if (-not $recPath) { $recPath = Get-ReloadRecoveryPath $record.TargetPath }
    if (Test-Path -LiteralPath $recPath) {
        Remove-Item -LiteralPath $recPath -Force -ErrorAction Stop
        if (Test-Path -LiteralPath $recPath) { throw "recovery record still exists" }
    }
}

function Invoke-ReloadRestore([string]$cfgPath, [string]$recordPath, [bool]$allowExperimentRewrite = $false) {
    $cfgFull = Get-ReloadFullPath $cfgPath
    $res = @{ Status = "Error"; Message = ""; TargetPath = $cfgFull; RecordPath = $recordPath; BackupPath = "" }
    if (-not (Test-Path -LiteralPath $recordPath -PathType Leaf)) {
        $res.Status = "NoRecord"
        $res.Message = "no recovery record found"
        return $res
    }
    $record = $null
    try {
        $record = Read-ReloadRecoveryRecord $recordPath $cfgFull
    } catch {
        $res.Message = $_.Exception.Message
        return $res
    }
    $res.BackupPath = $record.BackupPath
    if (-not (Test-Path -LiteralPath $record.BackupPath -PathType Leaf)) {
        $res.Message = "backup file is missing; record and current file were preserved"
        return $res
    }
    $curSnap = $null
    try {
        if (Test-Path -LiteralPath $cfgFull -PathType Leaf) { $curSnap = Get-FileSnapshot $cfgFull }
    } catch { $curSnap = $null }
    $backupHash = [string](Get-FileSha256 $record.BackupPath)
    if (-not (Test-StrEq $backupHash $record.OriginalHash)) {
        $res.Status = "PreservedExternal"
        $curHashForStale = ""
        $curTextForStale = ""
        if ($curSnap -and [bool]$curSnap.Existed) {
            $curHashForStale = [string]$curSnap.Hash
            $curTextForStale = [string]$curSnap.Text
        }
        $idAStale = "mpsc_reload_" + [string]$record.OpId + "_a"
        $idBStale = "mpsc_reload_" + [string]$record.OpId + "_b"
        $hasExperimentMarkers = $false
        if ($curTextForStale) {
            if ((Get-ProviderSectionCount $curTextForStale $idAStale) -gt 0 -or
                (Get-ProviderSectionCount $curTextForStale $idBStale) -gt 0) {
                $hasExperimentMarkers = $true
            }
        }
        if ($allowExperimentRewrite -and $curHashForStale -and (Test-StrEq $curHashForStale $backupHash) -and -not $hasExperimentMarkers) {
            try { Remove-ReloadArtifacts $record $recordPath }
            catch {
                $res.Status = "CleanupFailed"
                $res.Message = $_.Exception.Message
                return $res
            }
            $res.Status = "StaleCleanup"
            $res.Message = "current config matches the stale pre-experiment backup and has no experiment providers; backup and record removed without changing config"
            return $res
        }
        $res.Message = "backup digest mismatch; record and current file were preserved"
        if ($curHashForStale -and (Test-StrEq $curHashForStale $backupHash) -and -not $hasExperimentMarkers) {
            $res.Message = $res.Message + "; current config matches backup without experiment markers; rerun Restore with -AcceptExperimentRewrite to remove stale artifacts"
        }
        return $res
    }
    if (-not $curSnap -or -not [bool]$curSnap.Existed) {
        $res.Status = "PreservedExternal"
        $res.Message = "config file is missing; record and backup were preserved"
        return $res
    }
    $currentHash = [string]$curSnap.Hash
    $currentText = [string]$curSnap.Text
    if (Test-StrEq $currentHash $record.OriginalHash) {
        try { Remove-ReloadArtifacts $record $recordPath }
        catch {
            $res.Status = "CleanupFailed"
            $res.Message = $_.Exception.Message
            return $res
        }
        $res.Status = "AlreadyOriginal"
        $res.Message = "config already matches original bytes; backup and record removed"
        return $res
    }
    $knownExperiment = $false
    foreach ($s in @($record.Steps)) {
        if (Test-StrEq ([string]$s.ExpectedHash) $currentHash) { $knownExperiment = $true; break }
    }
    $needMerge = $false
    $isFormatOnly = $false
    if ($knownExperiment -and -not [bool]$record.PreserveCurrent) {
        $needMerge = $false
    } else {
        $needMerge = $true
        if ((Test-ReloadHexHash ([string]$record.CanonicalA)) -or (Test-ReloadHexHash ([string]$record.CanonicalB))) {
            $curCanon = Get-ReloadCanonicalHash $currentText
            if ((Test-ReloadHexHash ([string]$record.CanonicalA)) -and (Test-StrEq $curCanon ([string]$record.CanonicalA))) { $isFormatOnly = $true }
            if ((Test-ReloadHexHash ([string]$record.CanonicalB)) -and (Test-StrEq $curCanon ([string]$record.CanonicalB))) { $isFormatOnly = $true }
        }
    }
    $expectedText = $null
    $expectedHash = [string]$record.OriginalHash
    $updatedFields = @()
    if ($needMerge) {
        $origSnap = $null
        try { $origSnap = Get-FileSnapshot $record.BackupPath } catch { $origSnap = $null }
        if (-not $origSnap -or -not [bool]$origSnap.Existed -or -not (Test-StrEq ([string]$origSnap.Hash) $record.OriginalHash)) {
            $res.Status = "Error"
            $res.Message = "backup snapshot cannot be read consistently; record and current file were preserved"
            return $res
        }
        $origText = [string]$origSnap.Text
        $plan = Get-ReloadMergeRestorePlan $record $currentText $origText
        if (-not [bool]$plan.Ok) {
            $fields = @(Get-ReloadFieldDiffNames $origText $currentText)
            if ($fields.Count -eq 0) { $fields = @("(content)") }
            $res.Status = "PreservedExternal"
            $res.Message = "current config cannot be merged losslessly with the experiment (" + [string]$plan.Reason + "); scene preserved; changed fields: " + ($fields -join ", ")
            return $res
        }
        $allowMerge = $allowExperimentRewrite -or [bool]$record.PreserveCurrent -or $isFormatOnly
        if (-not $allowMerge) {
            $fields = @($plan.Fields)
            if ($fields.Count -eq 0) { $fields = @(Get-ReloadFieldDiffNames $origText $currentText) }
            if ($fields.Count -eq 0) { $fields = @("(content)") }
            $res.Status = "PreservedExternal"
            $res.Message = "current config contains experiment state plus other changes; scene preserved; changed fields: " + ($fields -join ", ") + "; rerun Restore with -AcceptExperimentRewrite to merge while preserving those changes"
            return $res
        }
        $expectedText = [string]$plan.Text
        $expectedHash = [string]$plan.Hash
        $updatedFields = @($plan.Fields)
    }
    $dir = [IO.Path]::GetDirectoryName($cfgFull)
    $name = [IO.Path]::GetFileName($cfgFull)
    $tmp = Join-Path $dir ("." + $name + ".mpsc-reload-" + $record.OpId + ".restore.tmp")
    $prev = Join-Path $dir ("." + $name + ".mpsc-reload-" + $record.OpId + ".restore.previous")
    if (Test-Path -LiteralPath $tmp) { throw ("restore temp already exists: " + $tmp) }
    if (Test-Path -LiteralPath $prev) { throw ("restore previous file already exists: " + $prev) }
    try {
        if ($needMerge) {
            $h = Write-NewTextFile $tmp $expectedText
            if (-not (Test-StrEq ([string]$h) $expectedHash)) { throw "restore temp digest mismatch" }
        } else {
            $h = Copy-NewFile $record.BackupPath $tmp
            if (-not (Test-StrEq ([string]$h) $record.OriginalHash)) { throw "restore copy digest mismatch" }
        }
        $recheck = $null
        try { $recheck = Get-FileSnapshot $cfgFull } catch { $recheck = $null }
        if (-not $recheck -or -not [bool]$recheck.Existed -or
            -not (Test-StrEq ([string]$recheck.Hash) $currentHash) -or
            -not [string]::Equals([string]$recheck.Text, $currentText, [StringComparison]::Ordinal)) {
            $res.Status = "PreservedExternal"
            $res.Message = "config changed before restore replace; scene preserved"
            return $res
        }
        [IO.File]::Replace($tmp, $cfgFull, $prev)
        $tmp = $null
        $prevHash = [string](Get-FileSha256 $prev)
        if (-not (Test-StrEq $prevHash $currentHash)) {
            try { [IO.File]::Replace($prev, $cfgFull, [NullString]::Value) } catch { }
            $res.Status = "PreservedExternal"
            $res.Message = "concurrent change detected during restore; external content preserved"
            return $res
        }
        $post = $null
        try { $post = Get-FileSnapshot $cfgFull } catch { $post = $null }
        $postOk = $false
        if ($post -and [bool]$post.Existed -and (Test-StrEq ([string]$post.Hash) $expectedHash)) {
            if ($needMerge) { $postOk = [string]::Equals([string]$post.Text, $expectedText, [StringComparison]::Ordinal) }
            else { $postOk = $true }
        }
        if (-not $postOk) {
            try { if (Test-Path -LiteralPath $prev) { [IO.File]::Replace($prev, $cfgFull, [NullString]::Value) } } catch { }
            $res.Status = "Error"
            $res.Message = "restored content failed verification; previous scene restored"
            return $res
        }
        Remove-Item -LiteralPath $prev -Force -ErrorAction Stop
        try { Remove-ReloadArtifacts $record $recordPath }
        catch {
            $res.Status = "CleanupFailed"
            $res.Message = $_.Exception.Message
            return $res
        }
        $res.Status = "Restored"
        if ($needMerge) {
            $fieldMsg = ""
            if ($updatedFields.Count -gt 0) { $fieldMsg = " (preserved fields: " + ($updatedFields -join ", ") + ")" }
            $res.Message = "experiment restored with concurrent modifications preserved" + $fieldMsg + "; backup and record removed"
        } else {
            $res.Message = "original config bytes restored; backup and record removed"
        }
        return $res
    } finally {
        if ($tmp -and (Test-Path -LiteralPath $tmp)) { try { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue } catch { } }
    }
}

function Show-ReloadEvent($ev) {
    if ($null -eq $ev) { Write-ReloadLine "  event: none"; return }
    Write-ReloadLine ("  event: time=" + [string]$ev.Time + " endpoint=" + [string]$ev.Endpoint +
        " port=" + [string]$ev.Port + " kind=" + [string]$ev.Kind + " model=" + [string]$ev.Model +
        " tokenMatch=" + [string]$ev.TokenMatch + " unexpectedCredential=" + [string]$ev.UnexpectedCredential +
        " markerMatch=" + [string]$ev.MarkerMatch + " inputParseable=" + [string]$ev.InputParseable)
}

function Show-ReloadReadiness($r, [switch]$SkipTrayCheck) {
    Write-ReloadLine ("config: " + [string]$r.ConfigPath)
    Write-ReloadLine ("current provider: " + [string]$r.Provider + "  model: " + [string]$r.Model)
    if (-not $SkipTrayCheck) {
        Write-ReloadLine ("tray exited: " + [string]$r.TrayExited)
    } else {
        Write-ReloadLine "tray exited: skipped (SelfTest)"
    }
    if ($r.AvailableModels -and @($r.AvailableModels).Count -gt 0) {
        Write-ReloadLine ("visible models: " + (@($r.AvailableModels) -join ", "))
    }
    if (@($r.Blockers).Count -gt 0) {
        Write-ReloadLine "blockers:"
        foreach ($b in @($r.Blockers)) { Write-ReloadLine ("  - " + [string]$b) }
    } else {
        Write-ReloadLine "blockers: none"
    }
    Write-ReloadLine "before Trial: finish in-flight tasks, pause automation, close other instances using this config, and send only non-sensitive test messages."
    Write-ReloadLine "keep the Codex window open; exit only the Lite Gateway for Codex tray."
    Write-ReloadLine ("recovery record path: " + [string]$r.RecoveryPath)
}

function Invoke-ReloadCheckMode {
    $r = Get-ReloadReadiness $ConfigPath $ModelsPath
    Show-ReloadReadiness $r
    if ($r.Ok) {
        Write-ReloadLine "CHECK: READY (read-only; no files changed)"
        return 0
    }
    Write-ReloadLine "CHECK: BLOCKED (read-only; no files changed)"
    return 1
}

function Invoke-ReloadRestoreMode {
    $cfgArg = $ConfigPath
    if (-not $cfgArg) { $cfgArg = Get-ReloadDefaultConfigPath }
    try { $cfgFull = Get-ReloadFullPath $cfgArg } catch {
        Write-ReloadLine ("RESTORE: ERROR " + $_.Exception.Message)
        return 1
    }
    $recPath = $RecoveryFile
    if (-not $recPath) { $recPath = Get-ReloadRecoveryPath $cfgFull }
    $res = Invoke-ReloadRestore $cfgFull $recPath ([bool]$AcceptExperimentRewrite)
    Write-ReloadLine ("config: " + [string]$res.TargetPath)
    Write-ReloadLine ("record: " + [string]$res.RecordPath)
    if ($res.BackupPath) { Write-ReloadLine ("backup: " + [string]$res.BackupPath) }
    Write-ReloadLine ("RESTORE: " + [string]$res.Status + " - " + [string]$res.Message)
    if ($res.Status -eq "PreservedExternal" -or $res.Status -eq "Error" -or $res.Status -eq "CleanupFailed") {
        Write-ReloadLine "The backup and recovery record were kept. Compare the current config with the backup manually; do not overwrite unrelated edits."
        return 1
    }
    return 0
}

$script:reloadSelfTestPass = 0
function Assert-ReloadSelfTest([bool]$cond, [string]$msg) {
    if (-not $cond) { throw ("SelfTest assertion failed: " + $msg) }
    $script:reloadSelfTestPass++
}

function Set-ReloadFileText([string]$path, [string]$text) {
    $enc = New-Object System.Text.UTF8Encoding($false)
    [IO.File]::WriteAllText($path, $text, $enc)
}

function Invoke-ReloadSelfTest() {
    $tmpRoot = Join-Path $env:TEMP ("mpsc-018-selftest-" + [Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $tmpRoot | Out-Null
    $fail = 0
    Write-ReloadLine ("SelfTest root (temporary): " + $tmpRoot)
    try {
        $origText = @'
model = "synthetic-model-a"
model_provider = "synthetic_default"
forced_login_method = "chatgpt"

[model_providers.synthetic_default]
name = "synthetic_default"
base_url = "http://127.0.0.1:9/v1"
wire_api = "responses"
experimental_bearer_token = "placeholder-original"
'@
        $catalogJson = '{"models":[{"slug":"synthetic-model-a","display_name":"Synthetic A","visibility":"list"},{"slug":"synthetic-model-b","display_name":"Synthetic B","visibility":"list"}]}'
        $spec = New-ReloadProviderSpec
        $mPair = Get-ReloadModelPair @("synthetic-model-a", "synthetic-model-b") "" ""
        $origHash1 = Get-TextSha256 $origText

        # 1. Listener A/B each receive one synthetic inference request and
        # record only marker/auth match flags, never request bodies.
        $ctx = Start-ReloadListenerContext $spec
        try {
            $portA = [int]$ctx.Listeners[0].Port
            $portB = [int]$ctx.Listeners[1].Port
            $markerT = New-ReloadStageMarker "test"
            $ctx.ActiveMarker = $markerT
            $respA = Send-ReloadSyntheticRequest $portA "POST" "/v1/responses" $spec.TokenA ('{"model":"synthetic-model-a","input":"selftest ' + $markerT + '"}') $ctx
            Assert-ReloadSelfTest ($respA -match "400" -and $respA -match "MPSC_RELOAD_TEST_A_400") "listener A returns recognizable local 400"
            Poll-ReloadListeners $ctx
            $evA = @($ctx.Events | Where-Object { [string]$_.Kind -eq "Inference" -and [string]$_.Endpoint -eq "A" })
            $evInfo = (@($ctx.Events | ForEach-Object { [string]$_.Endpoint + "/" + [string]$_.Kind + "/" + [string]$_.Model + "/" + [string]$_.TokenMatch + "/" + [string]$_.MarkerMatch + "/" + [string]$_.InputParseable }) -join " | ")
            Assert-ReloadSelfTest ($evA.Count -eq 1 -and [string]$evA[0].Model -eq "synthetic-model-a" -and [bool]$evA[0].TokenMatch -and -not [bool]$evA[0].UnexpectedCredential -and [bool]$evA[0].MarkerMatch -and [bool]$evA[0].InputParseable) ("listener A records model, token match and marker match: " + $evInfo)
            $respB = Send-ReloadSyntheticRequest $portB "POST" "/v1/responses" $spec.TokenB ('{"model":"synthetic-model-b","input":"selftest ' + $markerT + '"}') $ctx
            Assert-ReloadSelfTest ($respB -match "400" -and $respB -match "MPSC_RELOAD_TEST_B_400") "listener B returns recognizable local 400"
            Poll-ReloadListeners $ctx
            $evB = @($ctx.Events | Where-Object { [string]$_.Kind -eq "Inference" -and [string]$_.Endpoint -eq "B" })
            Assert-ReloadSelfTest ($evB.Count -eq 1 -and [string]$evB[0].Model -eq "synthetic-model-b" -and [bool]$evB[0].TokenMatch -and [bool]$evB[0].MarkerMatch) "listener B records model, token and marker match"
            $null = Send-ReloadSyntheticRequest $portA "GET" "/v1/models" $spec.TokenA "" $ctx
            Poll-ReloadListeners $ctx
            $other = @($ctx.Events | Where-Object { [string]$_.Kind -ne "Inference" })
            Assert-ReloadSelfTest ($other.Count -eq 1) "non-inference request is not counted as inference"
            $wrong = Send-ReloadSyntheticRequest $portA "POST" "/v1/responses" "placeholder-wrong" ('{"model":"synthetic-model-a","input":"selftest ' + $markerT + '"}') $ctx
            Poll-ReloadListeners $ctx
            $badEv = @($ctx.Events | Where-Object { [bool]$_.UnexpectedCredential })
            Assert-ReloadSelfTest ($badEv.Count -eq 1 -and -not [bool]$badEv[0].TokenMatch) "unexpected credential is flagged without logging it"
            $null = Send-ReloadSyntheticRequest $portA "POST" "/v1/responses" $spec.TokenA '{"model":"synthetic-model-a","input":"selftest historical-marker-only"}' $ctx
            Poll-ReloadListeners $ctx
            $lastEv = $ctx.Events[$ctx.Events.Count - 1]
            Assert-ReloadSelfTest (-not [bool]$lastEv.MarkerMatch -and [bool]$lastEv.InputParseable) "mismatched marker is recorded without matching"
        } finally {
            Stop-ReloadListenerContext $ctx
        }

        # 2. Normal write A -> B then restore stays byte-for-byte.
        $dir1 = Join-Path $tmpRoot "normal"
        New-Item -ItemType Directory -Path $dir1 | Out-Null
        $cfg1 = Join-Path $dir1 "config.toml"
        $models1 = Join-Path $dir1 "models.json"
        Set-ReloadFileText $cfg1 $origText
        Set-ReloadFileText $models1 $catalogJson
        $built1 = Build-ReloadTrialConfigTexts $origText $spec 18081 18082 "synthetic-model-a" "synthetic-model-b"
        $meta1 = New-ReloadRecordMeta $built1 "synthetic-model-a" "synthetic-model-b"
        $opId1 = [string]$spec.OpId
        $backup1 = $cfg1 + $script:ReloadBackupMarker + $opId1
        $recordPath1 = Get-ReloadRecoveryPath $cfg1
        $null = Copy-ReloadBackupWithAcl $cfg1 $backup1
        $rec1 = New-ReloadRecoveryRecord $opId1 $cfg1 $backup1 $origHash1 @(
            @{ Name = "baseline"; ExpectedHash = $origHash1 },
            @{ Name = "writeA"; ExpectedHash = $built1.HashA },
            @{ Name = "writeB"; ExpectedHash = $built1.HashB }
        ) $meta1
        Save-ReloadRecoveryRecord $recordPath1 $rec1
        $null = Invoke-ReloadConfigWrite $cfg1 $built1.TextA $origHash1 $built1.HashA $opId1 "writeA"
        Assert-ReloadSelfTest ((Get-FileSha256 $cfg1) -eq $built1.HashA) "write A digest matches"
        $null = Invoke-ReloadConfigWrite $cfg1 $built1.TextB $built1.HashA $built1.HashB $opId1 "writeB"
        Assert-ReloadSelfTest ((Get-FileSha256 $cfg1) -eq $built1.HashB) "write B digest matches"
        $res1 = Invoke-ReloadRestore $cfg1 $recordPath1
        Assert-ReloadSelfTest ([string]$res1.Status -eq "Restored") "normal restore succeeds"
        Assert-ReloadSelfTest ((Get-FileSha256 $cfg1) -eq $origHash1) "normal restore returns original bytes"
        Assert-ReloadSelfTest (-not (Test-Path -LiteralPath $backup1) -and -not (Test-Path -LiteralPath $recordPath1)) "normal restore cleans backup and record"
        $ready = Get-ReloadReadiness $cfg1 $models1 -SkipTrayCheck
        Assert-ReloadSelfTest ([bool]$ready.Ok) "readiness check accepts synthetic config without tray"

        # 3. Abnormal interruption: restore from disk record without live state.
        $dir2 = Join-Path $tmpRoot "interrupted"
        New-Item -ItemType Directory -Path $dir2 | Out-Null
        $cfg2 = Join-Path $dir2 "config.toml"
        Set-ReloadFileText $cfg2 $origText
        $opId2 = "1123456789"
        $backup2 = $cfg2 + $script:ReloadBackupMarker + $opId2
        $recordPath2 = Get-ReloadRecoveryPath $cfg2
        $null = Copy-ReloadBackupWithAcl $cfg2 $backup2
        $rec2 = New-ReloadRecoveryRecord $opId2 $cfg2 $backup2 $origHash1 @(
            @{ Name = "baseline"; ExpectedHash = $origHash1 },
            @{ Name = "writeA"; ExpectedHash = $built1.HashA },
            @{ Name = "writeB"; ExpectedHash = $built1.HashB }
        )
        Save-ReloadRecoveryRecord $recordPath2 $rec2
        $null = Invoke-ReloadConfigWrite $cfg2 $built1.TextA $origHash1 $built1.HashA $opId2 "writeA"
        $res2 = Invoke-ReloadRestore $cfg2 $recordPath2
        Assert-ReloadSelfTest ([string]$res2.Status -eq "Restored") "interrupted restore succeeds from disk record"
        Assert-ReloadSelfTest ((Get-FileSha256 $cfg2) -eq $origHash1) "interrupted restore returns original bytes"
        Assert-ReloadSelfTest (-not (Test-Path -LiteralPath $backup2) -and -not (Test-Path -LiteralPath $recordPath2)) "interrupted restore cleans backup and record"

        # 4. Unrelated external edit protection: restore and pre-write checks keep both scenes.
        $dir3 = Join-Path $tmpRoot "external"
        New-Item -ItemType Directory -Path $dir3 | Out-Null
        $cfg3 = Join-Path $dir3 "config.toml"
        Set-ReloadFileText $cfg3 $origText
        $opId3 = "2123456789"
        $backup3 = $cfg3 + $script:ReloadBackupMarker + $opId3
        $recordPath3 = Get-ReloadRecoveryPath $cfg3
        $null = Copy-ReloadBackupWithAcl $cfg3 $backup3
        $rec3 = New-ReloadRecoveryRecord $opId3 $cfg3 $backup3 $origHash1 @(
            @{ Name = "baseline"; ExpectedHash = $origHash1 },
            @{ Name = "writeA"; ExpectedHash = $built1.HashA },
            @{ Name = "writeB"; ExpectedHash = $built1.HashB }
        )
        Save-ReloadRecoveryRecord $recordPath3 $rec3
        $null = Invoke-ReloadConfigWrite $cfg3 $built1.TextA $origHash1 $built1.HashA $opId3 "writeA"
        $externalText = "model = `"external-edit`"`nmodel_provider = `"external`"`n"
        Set-ReloadFileText $cfg3 $externalText
        $writeBlocked = $false
        try {
            $null = Invoke-ReloadConfigWrite $cfg3 $built1.TextB $built1.HashA $built1.HashB $opId3 "writeB"
        } catch {
            if (([string]$_.Exception.Message).StartsWith("EXTERNAL_MODIFICATION")) { $writeBlocked = $true }
        }
        Assert-ReloadSelfTest $writeBlocked "external edit blocks next write"
        Assert-ReloadSelfTest ((Read-ReloadText $cfg3) -eq $externalText) "external edit is not overwritten by aborted write"
        $res3 = Invoke-ReloadRestore $cfg3 $recordPath3
        Assert-ReloadSelfTest ([string]$res3.Status -eq "PreservedExternal") "external edit preserves scene on restore"
        Assert-ReloadSelfTest ((Read-ReloadText $cfg3) -eq $externalText) "external edit remains intact after restore refusal"
        Assert-ReloadSelfTest ((Test-Path -LiteralPath $backup3) -and (Test-Path -LiteralPath $recordPath3)) "external edit keeps backup and record"
        $res3b = Invoke-ReloadRestore $cfg3 $recordPath3 $true
        Assert-ReloadSelfTest ([string]$res3b.Status -eq "PreservedExternal") "explicit restore flag still refuses unrelated external edit"

        # 5. Strict diff judgment: comments are content; pure formatting is
        # equivalent; diff output contains field names only.
        $rewrittenA = $built1.TextA.Replace('model_provider = "' + $spec.IdA + '"', 'model_provider = "' + $spec.IdA + '"' + "`n# codex rewrite marker")
        Assert-ReloadSelfTest ($rewrittenA -ne $built1.TextA) "rewrite fixture differs from experiment snapshot"
        Assert-ReloadSelfTest (-not (Test-ReloadFormattingEquivalent $built1.TextA $rewrittenA)) "comment addition is not formatting-equivalent"
        $formatOnlyA = $built1.TextA.Replace("`r`n", "`n").Replace("[model_providers.synthetic_default]", "  [model_providers.synthetic_default]  ")
        Assert-ReloadSelfTest ($formatOnlyA -ne $built1.TextA) "formatting fixture differs in bytes"
        Assert-ReloadSelfTest (Test-ReloadFormattingEquivalent $built1.TextA $formatOnlyA) "pure formatting rewrite is provably equivalent"
        $badRewrite = Set-TopLevelValue $rewrittenA "model" "synthetic-other"
        Assert-ReloadSelfTest (-not (Test-ReloadFormattingEquivalent $built1.TextA $badRewrite)) "model change is rejected by formatting equivalence"
        $commentDiff = @(Get-ReloadFieldDiffNames $built1.TextA $rewrittenA)
        Assert-ReloadSelfTest ($commentDiff -contains "#comment") "diff names include the changed comment field"
        Assert-ReloadSelfTest (-not (($commentDiff -join " ").Contains("codex rewrite marker"))) "diff output hides changed values"
        $res4dir = Join-Path $tmpRoot "rewrite"
        New-Item -ItemType Directory -Path $res4dir | Out-Null
        $cfg4 = Join-Path $res4dir "config.toml"
        Set-ReloadFileText $cfg4 $origText
        $opId4 = [string]$spec.OpId
        $backup4 = $cfg4 + $script:ReloadBackupMarker + $opId4
        $recordPath4 = Get-ReloadRecoveryPath $cfg4
        $null = Copy-ReloadBackupWithAcl $cfg4 $backup4
        $rec4 = New-ReloadRecoveryRecord $opId4 $cfg4 $backup4 $origHash1 @(
            @{ Name = "baseline"; ExpectedHash = $origHash1 },
            @{ Name = "writeA"; ExpectedHash = $built1.HashA },
            @{ Name = "writeB"; ExpectedHash = $built1.HashB }
        ) $meta1
        Save-ReloadRecoveryRecord $recordPath4 $rec4
        $null = Invoke-ReloadConfigWrite $cfg4 $built1.TextA $origHash1 $built1.HashA $opId4 "writeA"
        Set-ReloadFileText $cfg4 $rewrittenA
        $res4a = Invoke-ReloadRestore $cfg4 $recordPath4
        Assert-ReloadSelfTest ([string]$res4a.Status -eq "PreservedExternal") "rewritten experiment is preserved without explicit flag"
        Assert-ReloadSelfTest (([string]$res4a.Message).Contains("-AcceptExperimentRewrite")) "preserved rewrite message names explicit restore switch"
        Assert-ReloadSelfTest (([string]$res4a.Message).Contains("#comment")) "preserved rewrite message names changed field only"
        Assert-ReloadSelfTest (-not (([string]$res4a.Message).Contains("codex rewrite marker"))) "preserved rewrite message hides changed value"
        $res4b = Invoke-ReloadRestore $cfg4 $recordPath4 $true
        Assert-ReloadSelfTest ([string]$res4b.Status -eq "Restored") "explicit flag merges rewritten experiment"
        $text4 = Read-ReloadText $cfg4
        Assert-ReloadSelfTest ($text4.Contains("# codex rewrite marker")) "explicit merge preserves unrelated comment"
        Assert-ReloadSelfTest ((Test-TopLevelValue $text4 "model_provider" "synthetic_default") -and (Test-TopLevelValue $text4 "model" "synthetic-model-a")) "explicit merge restores original provider and model"
        Assert-ReloadSelfTest ((Get-ProviderSectionCount $text4 $spec.IdA) -eq 0 -and (Get-ProviderSectionCount $text4 $spec.IdB) -eq 0) "explicit merge removes temporary providers"
        Assert-ReloadSelfTest (-not (Test-Path -LiteralPath $backup4) -and -not (Test-Path -LiteralPath $recordPath4)) "explicit merge cleans backup and record"

        # 6. Pure formatting rewrite restore preserves formatting bytes.
        $fmtDir = Join-Path $tmpRoot "format-rewrite"
        New-Item -ItemType Directory -Path $fmtDir | Out-Null
        $cfgFmt = Join-Path $fmtDir "config.toml"
        Set-ReloadFileText $cfgFmt $origText
        $backupFmt = $cfgFmt + $script:ReloadBackupMarker + $opId4
        $recordPathFmt = Get-ReloadRecoveryPath $cfgFmt
        $null = Copy-ReloadBackupWithAcl $cfgFmt $backupFmt
        $recFmt = New-ReloadRecoveryRecord $opId4 $cfgFmt $backupFmt $origHash1 @(
            @{ Name = "baseline"; ExpectedHash = $origHash1 },
            @{ Name = "writeA"; ExpectedHash = $built1.HashA },
            @{ Name = "writeB"; ExpectedHash = $built1.HashB }
        ) $meta1
        Save-ReloadRecoveryRecord $recordPathFmt $recFmt
        $null = Invoke-ReloadConfigWrite $cfgFmt $built1.TextA $origHash1 $built1.HashA $opId4 "writeA"
        Set-ReloadFileText $cfgFmt $formatOnlyA
        $resFmt = Invoke-ReloadRestore $cfgFmt $recordPathFmt
        Assert-ReloadSelfTest ([string]$resFmt.Status -eq "Restored") "formatting-equivalent rewrite restores via lossless merge"
        $textFmt = Read-ReloadText $cfgFmt
        Assert-ReloadSelfTest ($textFmt.Contains("  [model_providers.synthetic_default]  ")) "formatting rewrite preserves unrelated formatting"
        Assert-ReloadSelfTest ((Test-TopLevelValue $textFmt "model_provider" "synthetic_default") -and (Test-TopLevelValue $textFmt "model" "synthetic-model-a")) "formatting merge restores original provider and model"
        Assert-ReloadSelfTest ((Get-ProviderSectionCount $textFmt $spec.IdA) -eq 0 -and (Get-ProviderSectionCount $textFmt $spec.IdB) -eq 0) "formatting merge removes temporary providers"
        Assert-ReloadSelfTest (-not (Test-Path -LiteralPath $backupFmt) -and -not (Test-Path -LiteralPath $recordPathFmt)) "formatting merge cleans backup and record"

        # 6b. Diff names ignore multiline sentinel lines and header trailing
        # comments; unrecognized structures use a fixed placeholder.
        $multiBase = @'
model = "synthetic-model-a"
model_provider = "synthetic_default"

[model_providers.synthetic_default] # header-comment-sentinel-123
name = "synthetic_default"
base_url = "http://127.0.0.1:9/v1"
description = """
multiline-line-one
[multiline-fake-section]
multiline-fake-key = multiline-sentinel-value
"""
'@
        $multiChanged = $multiBase.Replace("multiline-sentinel-value", "multiline-sentinel-new")
        $multiDiff = @(Get-ReloadFieldDiffNames $multiBase $multiChanged)
        $multiJoin = ($multiDiff -join " ")
        Assert-ReloadSelfTest ($multiJoin.Contains("description")) "multiline value diff reports owning field"
        Assert-ReloadSelfTest (-not $multiJoin.Contains("multiline-fake-section") -and -not $multiJoin.Contains("multiline-fake-key") -and -not $multiJoin.Contains("multiline-sentinel-value") -and -not $multiJoin.Contains("multiline-sentinel-new")) "multiline diff hides sentinel content"
        $headerFieldChanged = $multiBase.Replace('base_url = "http://127.0.0.1:9/v1"', 'base_url = "http://127.0.0.1:10/v1"')
        $headerFieldDiff = @(Get-ReloadFieldDiffNames $multiBase $headerFieldChanged)
        $headerFieldJoin = ($headerFieldDiff -join " ")
        Assert-ReloadSelfTest ($headerFieldJoin.Contains("[model_providers.synthetic_default].base_url")) "header trailing comment is stripped from field path"
        Assert-ReloadSelfTest (-not $headerFieldJoin.Contains("header-comment-sentinel-123")) "header field diff hides trailing comment"
        $headerCommentChanged = $multiBase.Replace("# header-comment-sentinel-123", "# header-comment-sentinel-999")
        $headerCommentDiff = @(Get-ReloadFieldDiffNames $multiBase $headerCommentChanged)
        $headerCommentJoin = ($headerCommentDiff -join " ")
        Assert-ReloadSelfTest (-not $headerCommentJoin.Contains("header-comment-sentinel")) "header comment change hides comment content"
        $unknownBase = $multiBase.Replace('name = "synthetic_default"', 'bad key with spaces = unknown-sentinel-value')
        $unknownChanged = $unknownBase.Replace("unknown-sentinel-value", "unknown-sentinel-new")
        $unknownDiff = @(Get-ReloadFieldDiffNames $unknownBase $unknownChanged)
        $unknownJoin = ($unknownDiff -join " ")
        Assert-ReloadSelfTest ($unknownJoin.Contains("(unknown)")) "unrecognized structure uses fixed placeholder"
        Assert-ReloadSelfTest (-not $unknownJoin.Contains("bad key") -and -not $unknownJoin.Contains("unknown-sentinel")) "unrecognized structure hides raw text"

        # 6b2. A line may close one multiline string and open the next one in
        # the same array; following sentinel lines stay under the owner field.
        $arrayBasicBase = @'
model = "synthetic-model-a"
model_provider = "synthetic_default"

[model_providers.synthetic_default]
description = ["""first
end""", """second
[private-marker-basic]
private-key = basic-sentinel-value
end"""]
'@
        $arrayBasicChanged = $arrayBasicBase.Replace("basic-sentinel-value", "basic-sentinel-new")
        $arrayBasicDiff = @(Get-ReloadFieldDiffNames $arrayBasicBase $arrayBasicChanged)
        $arrayBasicJoin = ($arrayBasicDiff -join " ")
        Assert-ReloadSelfTest ($arrayBasicJoin.Contains("description")) "basic array multiline diff reports owner field"
        Assert-ReloadSelfTest (-not $arrayBasicJoin.Contains("private-marker") -and -not $arrayBasicJoin.Contains("private-key") -and -not $arrayBasicJoin.Contains("basic-sentinel-value") -and -not $arrayBasicJoin.Contains("basic-sentinel-new")) "basic array multiline diff hides continuation sentinels"
        $arrayLiteralBase = @'
model = "synthetic-model-a"
model_provider = "synthetic_default"

[model_providers.synthetic_default]
description = ['''first
end''', '''second
[private-marker-literal]
private-key = literal-sentinel-value
end''']
'@
        $arrayLiteralChanged = $arrayLiteralBase.Replace("literal-sentinel-value", "literal-sentinel-new")
        $arrayLiteralDiff = @(Get-ReloadFieldDiffNames $arrayLiteralBase $arrayLiteralChanged)
        $arrayLiteralJoin = ($arrayLiteralDiff -join " ")
        Assert-ReloadSelfTest ($arrayLiteralJoin.Contains("description")) "literal array multiline diff reports owner field"
        Assert-ReloadSelfTest (-not $arrayLiteralJoin.Contains("private-marker") -and -not $arrayLiteralJoin.Contains("private-key") -and -not $arrayLiteralJoin.Contains("literal-sentinel-value") -and -not $arrayLiteralJoin.Contains("literal-sentinel-new")) "literal array multiline diff hides continuation sentinels"

        # 6c. Formatting-only acceptance works when only canonicalB is recorded.
        $canonBDir = Join-Path $tmpRoot "canonical-b-only"
        New-Item -ItemType Directory -Path $canonBDir | Out-Null
        $cfgCB = Join-Path $canonBDir "config.toml"
        Set-ReloadFileText $cfgCB $origText
        $backupCB = $cfgCB + $script:ReloadBackupMarker + $opId4
        $recordPathCB = Get-ReloadRecoveryPath $cfgCB
        $null = Copy-ReloadBackupWithAcl $cfgCB $backupCB
        $textBOnly = Set-TopLevelValue $built1.TextA "model_provider" $spec.IdB
        $textBOnly = Set-TopLevelValue $textBOnly "model" "synthetic-model-b"
        $textBOnly = $textBOnly.Replace("`r`n", "`n").Replace("[model_providers.synthetic_default]", "  [model_providers.synthetic_default]  ")
        $metaBOnly = @{
            ModelA = "synthetic-model-a"; ModelB = "synthetic-model-b"
            CanonicalA = ""; CanonicalB = (Get-ReloadCanonicalHash $textBOnly)
            SectionHashA = [string]$built1.SectionHashA; SectionHashB = [string]$built1.SectionHashB
            PreserveCurrent = $false
        }
        $recCB = New-ReloadRecoveryRecord $opId4 $cfgCB $backupCB $origHash1 @(
            @{ Name = "baseline"; ExpectedHash = $origHash1 },
            @{ Name = "writeA"; ExpectedHash = $built1.HashA },
            @{ Name = "writeB"; ExpectedHash = $built1.HashB }
        ) $metaBOnly
        Save-ReloadRecoveryRecord $recordPathCB $recCB
        $hashBOnly = Get-TextSha256 $textBOnly
        $null = Invoke-ReloadConfigWrite $cfgCB $textBOnly $origHash1 $hashBOnly $opId4 "writeB"
        $resCB = Invoke-ReloadRestore $cfgCB $recordPathCB
        Assert-ReloadSelfTest ([string]$resCB.Status -eq "Restored") "canonicalB-only formatting rewrite restores via lossless merge"
        $textCB = Read-ReloadText $cfgCB
        Assert-ReloadSelfTest ($textCB.Contains("  [model_providers.synthetic_default]  ")) "canonicalB-only merge preserves unrelated formatting"
        Assert-ReloadSelfTest ((Test-TopLevelValue $textCB "model_provider" "synthetic_default") -and (Test-TopLevelValue $textCB "model" "synthetic-model-a")) "canonicalB-only merge restores original keys"
        Assert-ReloadSelfTest (-not (Test-Path -LiteralPath $backupCB) -and -not (Test-Path -LiteralPath $recordPathCB)) "canonicalB-only merge cleans artifacts"

        # 7. Original provider field change: pause by default; explicit merge
        # preserves the edit verbatim and removes only experiment-owned parts.
        $pcDir = Join-Path $tmpRoot "provider-change"
        New-Item -ItemType Directory -Path $pcDir | Out-Null
        $cfgPC = Join-Path $pcDir "config.toml"
        Set-ReloadFileText $cfgPC $origText
        $backupPC = $cfgPC + $script:ReloadBackupMarker + $opId4
        $recordPathPC = Get-ReloadRecoveryPath $cfgPC
        $null = Copy-ReloadBackupWithAcl $cfgPC $backupPC
        $recPC = New-ReloadRecoveryRecord $opId4 $cfgPC $backupPC $origHash1 @(
            @{ Name = "baseline"; ExpectedHash = $origHash1 },
            @{ Name = "writeA"; ExpectedHash = $built1.HashA },
            @{ Name = "writeB"; ExpectedHash = $built1.HashB }
        ) $meta1
        Save-ReloadRecoveryRecord $recordPathPC $recPC
        $null = Invoke-ReloadConfigWrite $cfgPC $built1.TextA $origHash1 $built1.HashA $opId4 "writeA"
        $provChanged = $built1.TextA.Replace('base_url = "http://127.0.0.1:9/v1"', 'base_url = "http://127.0.0.1:10/v1"')
        Assert-ReloadSelfTest ($provChanged -ne $built1.TextA) "provider field fixture differs"
        Set-ReloadFileText $cfgPC $provChanged
        $resPC1 = Invoke-ReloadRestore $cfgPC $recordPathPC
        Assert-ReloadSelfTest ([string]$resPC1.Status -eq "PreservedExternal") "provider field change pauses by default"
        Assert-ReloadSelfTest ((Get-FileSha256 $cfgPC) -eq (Get-TextSha256 $provChanged)) "provider field change stays untouched while paused"
        Assert-ReloadSelfTest ((Test-Path -LiteralPath $backupPC) -and (Test-Path -LiteralPath $recordPathPC)) "provider field change keeps backup and record"
        Assert-ReloadSelfTest (([string]$resPC1.Message).Contains("base_url")) "provider field pause names the changed field"
        Assert-ReloadSelfTest (-not (([string]$resPC1.Message).Contains("127.0.0.1"))) "provider field pause hides changed value"
        $resPC2 = Invoke-ReloadRestore $cfgPC $recordPathPC $true
        Assert-ReloadSelfTest ([string]$resPC2.Status -eq "Restored") "explicit restore preserves provider field change"
        $textPC = Read-ReloadText $cfgPC
        Assert-ReloadSelfTest ($textPC.Contains('base_url = "http://127.0.0.1:10/v1"')) "provider field edit is preserved verbatim"
        Assert-ReloadSelfTest ((Test-TopLevelValue $textPC "model_provider" "synthetic_default") -and (Test-TopLevelValue $textPC "model" "synthetic-model-a")) "provider field merge restores original top-level keys"
        Assert-ReloadSelfTest ((Get-ProviderSectionCount $textPC $spec.IdA) -eq 0 -and (Get-ProviderSectionCount $textPC $spec.IdB) -eq 0) "provider field merge removes temporary providers"
        Assert-ReloadSelfTest (-not (Test-Path -LiteralPath $backupPC) -and -not (Test-Path -LiteralPath $recordPathPC)) "provider field merge cleans backup and record"

        # 8. Unrelated setting addition: pause by default; explicit merge
        # preserves the added setting verbatim.
        $addDir = Join-Path $tmpRoot "unrelated-add"
        New-Item -ItemType Directory -Path $addDir | Out-Null
        $cfgAdd = Join-Path $addDir "config.toml"
        Set-ReloadFileText $cfgAdd $origText
        $backupAdd = $cfgAdd + $script:ReloadBackupMarker + $opId4
        $recordPathAdd = Get-ReloadRecoveryPath $cfgAdd
        $null = Copy-ReloadBackupWithAcl $cfgAdd $backupAdd
        $recAdd = New-ReloadRecoveryRecord $opId4 $cfgAdd $backupAdd $origHash1 @(
            @{ Name = "baseline"; ExpectedHash = $origHash1 },
            @{ Name = "writeA"; ExpectedHash = $built1.HashA },
            @{ Name = "writeB"; ExpectedHash = $built1.HashB }
        ) $meta1
        Save-ReloadRecoveryRecord $recordPathAdd $recAdd
        $null = Invoke-ReloadConfigWrite $cfgAdd $built1.TextA $origHash1 $built1.HashA $opId4 "writeA"
        $addedText = $built1.TextA.Replace("forced_login_method = `"chatgpt`"", "forced_login_method = `"chatgpt`"`napproval_policy = `"never`"")
        Assert-ReloadSelfTest ($addedText -ne $built1.TextA) "unrelated setting fixture differs"
        Set-ReloadFileText $cfgAdd $addedText
        $resAdd1 = Invoke-ReloadRestore $cfgAdd $recordPathAdd
        Assert-ReloadSelfTest ([string]$resAdd1.Status -eq "PreservedExternal") "unrelated setting addition pauses by default"
        Assert-ReloadSelfTest ((Get-FileSha256 $cfgAdd) -eq (Get-TextSha256 $addedText)) "unrelated addition stays untouched while paused"
        Assert-ReloadSelfTest ((Test-Path -LiteralPath $backupAdd) -and (Test-Path -LiteralPath $recordPathAdd)) "unrelated addition keeps backup and record"
        Assert-ReloadSelfTest (([string]$resAdd1.Message).Contains("approval_policy")) "unrelated addition pause names changed field"
        Assert-ReloadSelfTest (-not (([string]$resAdd1.Message).Contains("never"))) "unrelated addition pause hides changed value"
        $resAdd2 = Invoke-ReloadRestore $cfgAdd $recordPathAdd $true
        Assert-ReloadSelfTest ([string]$resAdd2.Status -eq "Restored") "explicit restore preserves unrelated addition"
        $textAdd = Read-ReloadText $cfgAdd
        Assert-ReloadSelfTest ($textAdd.Contains('approval_policy = "never"')) "unrelated added setting is preserved verbatim"
        Assert-ReloadSelfTest ((Test-TopLevelValue $textAdd "model_provider" "synthetic_default") -and (Test-TopLevelValue $textAdd "model" "synthetic-model-a")) "unrelated addition merge restores top-level keys"
        Assert-ReloadSelfTest ((Get-ProviderSectionCount $textAdd $spec.IdA) -eq 0 -and (Get-ProviderSectionCount $textAdd $spec.IdB) -eq 0) "unrelated addition merge removes temporary providers"
        Assert-ReloadSelfTest (-not (Test-Path -LiteralPath $backupAdd) -and -not (Test-Path -LiteralPath $recordPathAdd)) "unrelated addition merge cleans backup and record"

        # 9. Modified temporary section loses ownership even with explicit flag.
        $ownDir = Join-Path $tmpRoot "ownership"
        New-Item -ItemType Directory -Path $ownDir | Out-Null
        $cfgOwn = Join-Path $ownDir "config.toml"
        Set-ReloadFileText $cfgOwn $origText
        $backupOwn = $cfgOwn + $script:ReloadBackupMarker + $opId4
        $recordPathOwn = Get-ReloadRecoveryPath $cfgOwn
        $null = Copy-ReloadBackupWithAcl $cfgOwn $backupOwn
        $recOwn = New-ReloadRecoveryRecord $opId4 $cfgOwn $backupOwn $origHash1 @(
            @{ Name = "baseline"; ExpectedHash = $origHash1 },
            @{ Name = "writeA"; ExpectedHash = $built1.HashA },
            @{ Name = "writeB"; ExpectedHash = $built1.HashB }
        ) $meta1
        Save-ReloadRecoveryRecord $recordPathOwn $recOwn
        $null = Invoke-ReloadConfigWrite $cfgOwn $built1.TextA $origHash1 $built1.HashA $opId4 "writeA"
        $ownChanged = $built1.TextA.Replace("http://127.0.0.1:18081/v1", "http://127.0.0.1:18099/v1")
        Assert-ReloadSelfTest ($ownChanged -ne $built1.TextA) "ownership fixture differs"
        Set-ReloadFileText $cfgOwn $ownChanged
        $resOwn = Invoke-ReloadRestore $cfgOwn $recordPathOwn $true
        Assert-ReloadSelfTest ([string]$resOwn.Status -eq "PreservedExternal") "modified temporary section is not overwritten even with explicit flag"
        Assert-ReloadSelfTest ((Get-FileSha256 $cfgOwn) -eq (Get-TextSha256 $ownChanged)) "ownership refusal keeps current config untouched"
        Assert-ReloadSelfTest ((Test-Path -LiteralPath $backupOwn) -and (Test-Path -LiteralPath $recordPathOwn)) "ownership refusal keeps backup and record"

        # 10. Stale pre-write artifacts: config changed before START, backup matches current, no experiment markers.
        $dir5 = Join-Path $tmpRoot "stale"
        New-Item -ItemType Directory -Path $dir5 | Out-Null
        $cfg5 = Join-Path $dir5 "config.toml"
        $opId5 = "3123456789"
        $backup5 = $cfg5 + $script:ReloadBackupMarker + $opId5
        $recordPath5 = Get-ReloadRecoveryPath $cfg5
        $staleText = $origText + "# codex rewrite after readiness`n"
        Set-ReloadFileText $cfg5 $staleText
        Set-ReloadFileText $backup5 $staleText
        $rec5 = New-ReloadRecoveryRecord $opId5 $cfg5 $backup5 $origHash1 @(
            @{ Name = "baseline"; ExpectedHash = $origHash1 },
            @{ Name = "writeA"; ExpectedHash = $built1.HashA },
            @{ Name = "writeB"; ExpectedHash = $built1.HashB }
        )
        Save-ReloadRecoveryRecord $recordPath5 $rec5
        $staleHash = Get-TextSha256 $staleText
        $res5a = Invoke-ReloadRestore $cfg5 $recordPath5
        Assert-ReloadSelfTest ([string]$res5a.Status -eq "PreservedExternal") "stale backup mismatch is preserved by default"
        Assert-ReloadSelfTest (([string]$res5a.Message).Contains("-AcceptExperimentRewrite")) "stale mismatch message names explicit switch"
        $res5b = Invoke-ReloadRestore $cfg5 $recordPath5 $true
        Assert-ReloadSelfTest ([string]$res5b.Status -eq "StaleCleanup") "explicit flag cleans stale pre-experiment artifacts"
        Assert-ReloadSelfTest ((Get-FileSha256 $cfg5) -eq $staleHash) "stale cleanup leaves current config untouched"
        Assert-ReloadSelfTest (-not (Test-Path -LiteralPath $backup5) -and -not (Test-Path -LiteralPath $recordPath5)) "stale cleanup removes backup and record"

        # 11. P2: B-stage marker binding ignores a late A request, accepts the
        # correctly marked B request, and reports STILL_A when the B-marked
        # request itself hits A.
        $dirMark = Join-Path $tmpRoot "markers"
        New-Item -ItemType Directory -Path $dirMark | Out-Null
        $cfgMark = Join-Path $dirMark "config.toml"
        Set-ReloadFileText $cfgMark $origText
        $markHash = Get-FileSha256 $cfgMark
        $ctxMark = Start-ReloadListenerContext $spec
        try {
            $mPortA = [int]$ctxMark.Listeners[0].Port
            $mPortB = [int]$ctxMark.Listeners[1].Port
            $markA = New-ReloadStageMarker "a"
            $markB = New-ReloadStageMarker "b"
            $markOld = New-ReloadStageMarker "old"
            Assert-ReloadSelfTest ($markA -ne $markB -and $markB -ne $markOld -and $markA -ne $markOld) "each stage marker is independent"
            $ctxMark.ActiveMarker = $markB
            $null = Send-ReloadSyntheticRequest $mPortA "POST" "/v1/responses" $spec.TokenA ('{"model":"synthetic-model-a","input":"late request ' + $markA + '"}') $ctxMark
            $null = Send-ReloadSyntheticRequest $mPortB "POST" "/v1/responses" $spec.TokenB ('{"model":"synthetic-model-b","input":"new request ' + $markB + '"}') $ctxMark
            Poll-ReloadListeners $ctxMark
            $lateEv = @($ctxMark.Events | Where-Object { [string]$_.Endpoint -eq "A" -and [string]$_.Model -eq "synthetic-model-a" })
            Assert-ReloadSelfTest ($lateEv.Count -ge 1 -and -not [bool]$lateEv[0].MarkerMatch -and [bool]$lateEv[0].InputParseable) "late A request does not match the B marker"
            $waitMixed = Wait-ReloadInference $ctxMark 0 2 $cfgMark $markHash $markB
            Assert-ReloadSelfTest ([string]$waitMixed.Outcome -eq "Inference" -and [string]$waitMixed.Event.Endpoint -eq "B" -and [bool]$waitMixed.Event.MarkerMatch) "B wait skips late A and selects marked B request"
            $obsMixed = Get-ReloadBPhaseObservation $waitMixed "synthetic-model-a" "synthetic-model-b"
            Assert-ReloadSelfTest ([string]$obsMixed -eq "B_AND_MODEL_MATCH") "late A then marked B reports B_AND_MODEL_MATCH"
            $markB2 = New-ReloadStageMarker "b"
            $fromMark2 = $ctxMark.Events.Count
            $ctxMark.ActiveMarker = $markB2
            $null = Send-ReloadSyntheticRequest $mPortA "POST" "/v1/responses" $spec.TokenA ('{"model":"synthetic-model-a","input":"still old ' + $markB2 + '"}') $ctxMark
            Poll-ReloadListeners $ctxMark
            $waitStillA = Wait-ReloadInference $ctxMark $fromMark2 2 $cfgMark $markHash $markB2
            Assert-ReloadSelfTest ([string]$waitStillA.Outcome -eq "Inference" -and [string]$waitStillA.Event.Endpoint -eq "A" -and [bool]$waitStillA.Event.MarkerMatch) "B-marked request hitting A is selected"
            $obsStillA = Get-ReloadBPhaseObservation $waitStillA "synthetic-model-a" "synthetic-model-b"
            Assert-ReloadSelfTest ([string]$obsStillA -eq "STILL_A") "B-marked request hitting A reports STILL_A"
            $fromUnparsed = $ctxMark.Events.Count
            $markB3 = New-ReloadStageMarker "b"
            $ctxMark.ActiveMarker = $markB3
            $null = Send-ReloadSyntheticRequest $mPortB "POST" "/v1/responses" $spec.TokenB ('not-json ' + $markB3) $ctxMark
            Poll-ReloadListeners $ctxMark
            $waitUnparsed = Wait-ReloadInference $ctxMark $fromUnparsed 1 $cfgMark $markHash $markB3
            $obsUnparsed = Get-ReloadBPhaseObservation $waitUnparsed "synthetic-model-a" "synthetic-model-b"
            Assert-ReloadSelfTest ([string]$obsUnparsed -eq "NO_VALID_REQUEST") "unparseable body stays unconfirmed"
        } finally {
            Stop-ReloadListenerContext $ctxMark
        }
        Write-ReloadLine ("SelfTest PASS: " + $script:reloadSelfTestPass + "  FAIL: 0")
        return 0
    } catch {
        $fail++
        Write-ReloadLine ("SelfTest FAIL: " + $_.Exception.Message)
        Write-ReloadLine ("SelfTest PASS: " + $script:reloadSelfTestPass + "  FAIL: " + $fail)
        return 1
    } finally {
        if (-not $Keep) {
            try { Remove-Item -LiteralPath $tmpRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        } else {
            Write-ReloadLine ("SelfTest kept: " + $tmpRoot)
        }
    }
}

function Read-ReloadText([string]$path) {
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    return [IO.File]::ReadAllText($path)
}

function Invoke-ReloadTrialMode {
    $r = Get-ReloadReadiness $ConfigPath $ModelsPath
    Show-ReloadReadiness $r
    if (-not [bool]$r.Ok) {
        Write-ReloadLine "TRIAL: BLOCKED by readiness check; no files changed."
        return 1
    }
    $cfg = [string]$r.ConfigPath
    $catalog = [string]$r.CatalogPath
    try {
        $pair = Get-ReloadModelPair $r.AvailableModels $ModelA $ModelB
        $modelA = [string]$pair[0]
        $modelB = [string]$pair[1]
    } catch {
        Write-ReloadLine ("TRIAL: cannot choose models: " + $_.Exception.Message)
        return 1
    }
    $spec = New-ReloadProviderSpec
    $mkdir = [IO.Path]::GetDirectoryName($cfg)
    $opId = $spec.OpId
    $backupPath = $cfg + $script:ReloadBackupMarker + $opId
    $recordPath = Get-ReloadRecoveryPath $cfg
    if (Test-Path -LiteralPath $backupPath) {
        Write-ReloadLine ("TRIAL: backup path already exists: " + $backupPath)
        return 1
    }
    Write-ReloadLine ""
    Write-ReloadLine "TRIAL PLAN"
    Write-ReloadLine ("  config to modify: " + $cfg)
    Write-ReloadLine ("  original provider/model: " + [string]$r.Provider + " / " + [string]$r.Model)
    Write-ReloadLine ("  temporary provider A ID: " + $spec.IdA + "  model: " + $modelA)
    Write-ReloadLine ("  temporary provider B ID: " + $spec.IdB + "  model: " + $modelB)
    Write-ReloadLine ("  backup (same directory, inherits ACL): " + $backupPath)
    Write-ReloadLine ("  recovery record: " + $recordPath)
    Write-ReloadLine "  impact: two temporary provider sections are appended and top-level model/model_provider are changed."
    Write-ReloadLine "  existing provider sections and global login settings are preserved. auth.json is never read."
    Write-ReloadLine "  loopback listeners only; requests are never forwarded; body/auth headers are never printed."
    Write-ReloadLine "  the script restores original config while preserving concurrent modifications in finally; it never stops or starts Codex."
    $answer = Read-Host "Type START and press Enter to begin (anything else cancels)"
    if ([string]$answer -cne "START") {
        Write-ReloadLine "TRIAL: cancelled; no files changed."
        return 0
    }
    $preStartHash = [string](Get-FileSha256 $cfg)
    if (-not (Test-StrEq $preStartHash ([string]$r.OriginalHash))) {
        Write-ReloadLine "TRIAL: config changed after readiness check and before START; no files changed. Wait for Codex to settle, then rerun Check/Trial."
        return 1
    }
    $ctx = $null
    $backupCreated = $false
    $recordSaved = $false
    $abortReason = ""
    $externalDetected = $false
    $baselineEstablished = $false
    $baselineRestartAttempted = $false
    $baselineNote = ""
    $observation = ""
    $continuity = "unconfirmed"
    $conclusion = ""
    $oldSessionObservation = "PENDING_UNVERIFIED"
    $aEvent = $null
    $bEvent = $null
    $extraEvents = New-Object System.Collections.ArrayList
    $exitCode = 1
    $portA = 0
    $portB = 0
    try {
        # Backup and build texts before changing anything.
        $origHash = [string]$r.OriginalHash
        $copiedHash = [string](Copy-ReloadBackupWithAcl $cfg $backupPath)
        $backupCreated = $true
        if (-not (Test-StrEq $copiedHash $origHash)) {
            throw "EXTERNAL_MODIFICATION: config changed while creating backup; no experiment write attempted"
        }
        $ctx = Start-ReloadListenerContext $spec
        $portA = [int]$ctx.Listeners[0].Port
        $portB = [int]$ctx.Listeners[1].Port
        $built = Build-ReloadTrialConfigTexts ([string]$r.OriginalText) $spec $portA $portB $modelA $modelB
        $steps = @(
            @{ Name = "baseline"; ExpectedHash = $origHash },
            @{ Name = "writeA"; ExpectedHash = [string]$built.HashA },
            @{ Name = "writeB"; ExpectedHash = [string]$built.HashB }
        )
        $recordMeta = @{
            ModelA = $modelA; ModelB = $modelB
            CanonicalA = [string]$built.CanonicalA; CanonicalB = [string]$built.CanonicalB
            SectionHashA = [string]$built.SectionHashA; SectionHashB = [string]$built.SectionHashB
            PreserveCurrent = $false
        }
        $record = New-ReloadRecoveryRecord $opId $cfg $backupPath $origHash $steps $recordMeta
        Save-ReloadRecoveryRecord $recordPath $record
        $recordSaved = $true
        Write-ReloadLine ("listener A: http://127.0.0.1:" + [string]$portA + "/v1  listener B: http://127.0.0.1:" + [string]$portB + "/v1")

        # Step A: write temporary sections + top-level A.
        $null = Invoke-ReloadConfigWrite $cfg $built.TextA $origHash ([string]$built.HashA) $opId "writeA"
        Write-ReloadLine "STEP A: temporary config written. Top-level now points to provider A."
        $markerA = New-ReloadStageMarker "a"
        Write-ReloadLine ("Open a NEW blank session in Codex, keep defaults, and send a short message containing this stage marker: " + $markerA)
        $hitA = $false
        for ($attempt = 0; $attempt -le 1 -and -not $hitA; $attempt++) {
            $fromIndex = $ctx.Events.Count
            if ($attempt -eq 0) {
                Write-ReloadLine ("Waiting up to " + [string]$ListenTimeoutSec + " seconds for an inference request to A...")
            } else {
                Write-ReloadLine ("Retrying A after manual restart; waiting up to " + [string]$ListenTimeoutSec + " seconds...")
            }
            $wait = Wait-ReloadInference $ctx $fromIndex $ListenTimeoutSec $cfg ([string]$built.HashA) $markerA
            if ([string]$wait.Outcome -eq "UnexpectedCredential") {
                $ev = $wait.Event
                Show-ReloadEvent $ev
                throw "UNEXPECTED_CREDENTIAL: non-expected credential received at temporary endpoint; trial aborted"
            }
            if ([string]$wait.Outcome -eq "Inference") {
                $ev = $wait.Event
                Show-ReloadEvent $ev
                if ([string]$ev.Endpoint -eq "A" -and [bool]$ev.TokenMatch -and [string]$ev.Model -eq $modelA) {
                    $hitA = $true
                    $aEvent = $ev
                    break
                }
                $baselineNote = "A request hit endpoint " + [string]$ev.Endpoint + " model=" + [string]$ev.Model + " tokenMatch=" + [string]$ev.TokenMatch
            } else {
                $baselineNote = "no inference request hit A before timeout"
            }
            if ($attempt -eq 0) {
                $choice = Read-Host "A was not hit. Type R to retry once after manually restarting Codex normally, or S to stop and restore"
                if ([string]$choice -match '^[Rr]$') {
                    $baselineRestartAttempted = $true
                    Write-ReloadLine "Restart Codex normally now. This script will not stop or start it. Do not close this window."
                    $null = Read-Host "After Codex is running again, press Enter here to continue"
                    $snapAfter = $null
                    try { $snapAfter = Get-FileSnapshot $cfg } catch { $snapAfter = $null }
                    if (-not $snapAfter -or -not [bool]$snapAfter.Existed) {
                        throw "EXTERNAL_MODIFICATION: config file missing during manual restart; baseline not established"
                    }
                    $checkHash = [string]$snapAfter.Hash
                    $rewrittenText = [string]$snapAfter.Text
                    if (-not (Test-StrEq $checkHash ([string]$built.HashA))) {
                        if (-not (Test-ReloadFormattingEquivalent ([string]$built.TextA) $rewrittenText)) {
                            $fields = @(Get-ReloadFieldDiffNames ([string]$built.TextA) $rewrittenText)
                            if ($fields.Count -eq 0) { $fields = @("(content)") }
                            throw ("EXTERNAL_MODIFICATION: config content changed during manual restart at fields: " + ($fields -join ", ") + "; baseline not established")
                        }
                        $textB = Set-TopLevelValue $rewrittenText "model_provider" $spec.IdB
                        $textB = Set-TopLevelValue $textB "model" $modelB
                        if (-not (Test-TopLevelValue $textB "model_provider" $spec.IdB) -or
                            -not (Test-TopLevelValue $textB "model" $modelB) -or
                            -not (Test-ProviderSection $textB $spec.IdA) -or
                            -not (Test-ProviderSection $textB $spec.IdB)) {
                            throw "EXTERNAL_MODIFICATION: reformatted config cannot advance to provider B; baseline not established"
                        }
                        $authB = Test-ProviderAuthPolicy $textB $spec.IdB
                        if (-not [bool]$authB.Ok) {
                            throw "EXTERNAL_MODIFICATION: reformatted config failed auth policy for provider B; baseline not established"
                        }
                        $built.TextA = $rewrittenText
                        $built.HashA = $checkHash
                        $built.TextB = $textB
                        $built.HashB = Get-TextSha256 $textB
                        $built.CanonicalA = Get-ReloadCanonicalHash $rewrittenText
                        $built.CanonicalB = Get-ReloadCanonicalHash $textB
                        $built.SectionHashA = Get-ReloadSectionCanonicalHash $rewrittenText $spec.IdA
                        $built.SectionHashB = Get-ReloadSectionCanonicalHash $rewrittenText $spec.IdB
                        $built.PreserveCurrent = $true
                        $newSteps = @()
                        foreach ($s in @($record.steps)) {
                            $nm = [string](Get-ReloadObjProp $s "name")
                            $eh = [string](Get-ReloadObjProp $s "expectedHash")
                            if ($nm -eq "writeA") { $eh = [string]$built.HashA }
                            elseif ($nm -eq "writeB") { $eh = [string]$built.HashB }
                            $newSteps += [ordered]@{ name = $nm; expectedHash = $eh }
                        }
                        $record["steps"] = $newSteps
                        $record["canonicalA"] = [string]$built.CanonicalA
                        $record["canonicalB"] = [string]$built.CanonicalB
                        $record["sectionHashA"] = [string]$built.SectionHashA
                        $record["sectionHashB"] = [string]$built.SectionHashB
                        $record["preserveCurrent"] = $true
                        Save-ReloadRecoveryRecord $recordPath $record
                        Write-ReloadLine "Codex reformatted config.toml during manual restart; formatting-equivalent experiment snapshot accepted; other content will be preserved on restore."
                    }
                    $markerA = New-ReloadStageMarker "a"
                    Write-ReloadLine ("Now open a NEW blank session in Codex and send a short message containing this stage marker: " + $markerA)
                    $fromIndex = $ctx.Events.Count
                } else {
                    break
                }
            }
        }
        if (-not $hitA) {
            Write-ReloadLine ("BASELINE: not established (" + $baselineNote + ")")
            Write-ReloadLine ("BASELINE RESTART ATTEMPTED: " + [string]$baselineRestartAttempted)
            Write-ReloadLine "BASELINE NOTE: this only means the temporary provider was not observed during this trial; it does not show that configured providers cannot reload."
            $conclusion = "BASELINE_NOT_ESTABLISHED"
            $exitCode = 0
        } else {
        $baselineEstablished = $true
        Write-ReloadLine "BASELINE A ESTABLISHED: local expected 400 hit listener A with the expected model."
        $identBefore = Get-ReloadDesktopMainIdentity
        Write-ReloadLine ("desktop main process baseline: found=" + [string]$identBefore.Found + " identity=" + [string]$identBefore.Identity + " proc=" + [string]$identBefore.ProcName)

        # Step B: only change top-level model_provider and model.
        $markerB = New-ReloadStageMarker "b"
        $null = Invoke-ReloadConfigWrite $cfg $built.TextB ([string]$built.HashA) ([string]$built.HashB) $opId "writeB"
        Write-ReloadLine "STEP B: top-level keys now point to provider B; client stays running."
        Write-ReloadLine ("In the SAME project open a NEW blank session, keep the default selection, send a short message containing this stage marker: " + $markerB)
        $fromB = $ctx.Events.Count
        Write-ReloadLine ("Waiting up to " + [string]$ListenTimeoutSec + " seconds for an inference request after B...")
        $waitB = Wait-ReloadInference $ctx $fromB $ListenTimeoutSec $cfg ([string]$built.HashB) $markerB
        if ([string]$waitB.Outcome -eq "UnexpectedCredential") {
            $ev = $waitB.Event
            Show-ReloadEvent $ev
            throw "UNEXPECTED_CREDENTIAL: non-expected credential received at temporary endpoint; trial aborted"
        }
        if ([string]$waitB.Outcome -eq "Inference") {
            $bEvent = $waitB.Event
            Show-ReloadEvent $bEvent
        }
        $observation = Get-ReloadBPhaseObservation $waitB $modelA $modelB
        $identAfter = Get-ReloadDesktopMainIdentity
        Write-ReloadLine ("desktop main process after B: found=" + [string]$identAfter.Found + " identity=" + [string]$identAfter.Identity)
        if ([bool]$identBefore.Found -and [bool]$identAfter.Found) {
            if (Test-StrEq ([string]$identBefore.Identity) ([string]$identAfter.Identity)) { $continuity = "same" }
            else { $continuity = "changed" }
        } else {
            $continuity = "unconfirmed"
        }
        Write-ReloadLine ("B observation: " + $observation + "  process continuity: " + $continuity)

        # Optional old-session observation window with an independent marker.
        if ($OldSessionObserveSec -gt 0) {
            $markerOld = New-ReloadStageMarker "old"
            $ctx.ActiveMarker = $markerOld
            Write-ReloadLine ("Optional old-session check: in the ORIGINAL A session send a short message containing this marker within " + [string]$OldSessionObserveSec + " seconds: " + $markerOld)
            $oldDeadline = (Get-Date).AddSeconds($OldSessionObserveSec)
            $extraStart = $ctx.Events.Count
            while ((Get-Date) -lt $oldDeadline) {
                Poll-ReloadListeners $ctx
                $cur = [string](Get-FileSha256 $cfg)
                if (-not (Test-StrEq $cur ([string]$built.HashB))) {
                    throw "EXTERNAL_MODIFICATION: config hash changed during old-session observation"
                }
                for ($i = $extraStart; $i -lt $ctx.Events.Count; $i++) {
                    $ev = $ctx.Events[$i]
                    if ([bool]$ev.UnexpectedCredential) {
                        throw "UNEXPECTED_CREDENTIAL: non-expected credential received at temporary endpoint; trial aborted"
                    }
                }
                $foundExtra = $false
                for ($i = $extraStart; $i -lt $ctx.Events.Count; $i++) {
                    $ev = $ctx.Events[$i]
                    if ([string]$ev.Kind -eq "Inference" -and [bool]$ev.MarkerMatch -and [bool]$ev.InputParseable) {
                        $already = $false
                        foreach ($seen in @($extraEvents)) { if ($seen -eq $ev) { $already = $true; break } }
                        if (-not $already) { [void]$extraEvents.Add($ev) }
                        $foundExtra = $true
                    }
                }
                if ($foundExtra) { break }
                Start-Sleep -Milliseconds 150
            }
            if ($extraEvents.Count -gt 0) {
                foreach ($ev in @($extraEvents)) { Show-ReloadEvent $ev }
                $aExtra = @($extraEvents | Where-Object { [string]$_.Endpoint -eq "A" -and [bool]$_.TokenMatch })
                if ($aExtra.Count -gt 0) { $oldSessionObservation = "STILL_A" }
                else {
                    $bExtra = @($extraEvents | Where-Object { [string]$_.Endpoint -eq "B" -and [bool]$_.TokenMatch })
                    if ($bExtra.Count -gt 0) { $oldSessionObservation = "ROUTED_TO_B" }
                    else { $oldSessionObservation = "OTHER_ENDPOINT" }
                }
            } else {
                $oldSessionObservation = "PENDING_UNVERIFIED"
            }
            Write-ReloadLine ("Old-session observation: " + $oldSessionObservation)
        }

        if ($continuity -eq "changed") {
            $conclusion = "UNCONFIRMED_PROCESS_RESTART"
        } elseif ($observation -eq "NO_VALID_REQUEST") {
            $conclusion = "UNCONFIRMED_NO_VALID_REQUEST"
        } elseif ($observation -eq "B_AND_MODEL_MATCH" -and $continuity -ne "same") {
            $conclusion = "UNCONFIRMED_PROCESS_IDENTITY"
        } else {
            $conclusion = $observation
        }
        Write-ReloadLine ("TRIAL RESULT: observation=" + $observation + " continuity=" + $continuity +
            " conclusion=" + $conclusion + " oldSession=" + $oldSessionObservation)
        if ($continuity -eq "same" -and $observation -eq "B_AND_MODEL_MATCH") {
            Write-ReloadLine "The running desktop issued a new-session inference request to B with the expected model without a process restart."
        } elseif ($observation -eq "STILL_A") {
            Write-ReloadLine "The new-session request still hit A; the client did not pick up the top-level change in this trial."
        } elseif ($observation -eq "PROVIDER_MODEL_MISMATCH") {
            Write-ReloadLine "The request reached a temporary endpoint but the provider/model pair did not match the expected B/model."
        } elseif ($observation -eq "NO_VALID_REQUEST") {
            Write-ReloadLine "No valid inference request was observed; model-list or connection activity alone is not proof."
        } else {
            Write-ReloadLine "Process continuity could not confirm an unchanged desktop process; result is unconfirmed."
        }
        $exitCode = 0
        }
    } catch {
        $msg = [string]$_.Exception.Message
        if ($msg.StartsWith("EXTERNAL_MODIFICATION")) {
            $externalDetected = $true
            $abortReason = $msg
            Write-ReloadLine ("TRIAL STOPPED: " + $msg)
            Write-ReloadLine "External modification detected. Both the external file and experiment backup/record are preserved; no overwrite was attempted."
        } else {
            $abortReason = $msg
            Write-ReloadLine ("TRIAL ERROR: " + $msg)
        }
        $exitCode = 1
    } finally {
        # Restore before stopping listeners.
        $safeRestored = $false
        if ($recordSaved) {
            $restoreRes = $null
            try {
                $restoreRes = Invoke-ReloadRestore $cfg $recordPath
            } catch {
                Write-ReloadLine ("TRIAL RESTORE ERROR: " + $_.Exception.Message)
                $restoreRes = @{ Status = "Error"; Message = [string]$_.Exception.Message }
            }
            if ($restoreRes) {
                Write-ReloadLine ("TRIAL RESTORE: " + [string]$restoreRes.Status + " - " + [string]$restoreRes.Message)
                if ([string]$restoreRes.Status -eq "Restored" -or [string]$restoreRes.Status -eq "AlreadyOriginal") { $safeRestored = $true }
                if ([string]$restoreRes.Status -eq "PreservedExternal" -or [string]$restoreRes.Status -eq "Error" -or [string]$restoreRes.Status -eq "CleanupFailed") {
                    $exitCode = 1
                    Write-ReloadLine ("backup kept: " + $backupPath)
                    Write-ReloadLine ("recovery record kept: " + $recordPath)
                    Write-ReloadLine ("To recover manually, close Codex and run: powershell.exe -NoProfile -ExecutionPolicy Bypass -File `"" + $PSCommandPath + "`" -Mode Restore -ConfigPath `"" + $cfg + "`" -RecoveryFile `"" + $recordPath + "`"")
                    Write-ReloadLine "Compare the current config with the backup before editing; do not blindly overwrite external changes."
                }
            }
        } elseif ($backupCreated -and (Test-Path -LiteralPath $backupPath)) {
            try { Remove-Item -LiteralPath $backupPath -Force -ErrorAction SilentlyContinue } catch { }
        }
        Stop-ReloadListenerContext $ctx
        if ($safeRestored) {
            Write-ReloadLine "If the desktop client still caches the temporary test address, restart Codex normally once after restoration and verify the config; this script never terminates Codex processes."
        }
        if ($abortReason) { Write-ReloadLine ("TRIAL ENDED: " + $abortReason) }
        if ($externalDetected) { Write-ReloadLine "TRIAL ENDED: external modification protected." }
        if ($baselineEstablished -and $observation) {
            Write-ReloadLine ("SUMMARY: op=" + $opId + " providerA=" + $spec.IdA + " providerB=" + $spec.IdB +
                " portA=" + [string]$portA + " portB=" + [string]$portB +
                " modelA=" + $modelA + " modelB=" + $modelB + " observation=" + $observation +
                " continuity=" + $continuity + " conclusion=" + $conclusion + " oldSession=" + $oldSessionObservation)
        } elseif ($conclusion -eq "BASELINE_NOT_ESTABLISHED") {
            Write-ReloadLine ("SUMMARY: op=" + $opId + " providerA=" + $spec.IdA + " providerB=" + $spec.IdB +
                " portA=" + [string]$portA + " portB=" + [string]$portB +
                " modelA=" + $modelA + " modelB=" + $modelB + " baseline=NOT_ESTABLISHED" +
                " baselineRestartAttempted=" + [string]$baselineRestartAttempted + " note=" + $baselineNote)
        }
    }
    return $exitCode
}

switch ($Mode) {
    "Check" { $code = Invoke-ReloadCheckMode }
    "SelfTest" { $code = Invoke-ReloadSelfTest }
    "Trial" { $code = Invoke-ReloadTrialMode }
    "Restore" { $code = Invoke-ReloadRestoreMode }
    default { $code = 1 }
}
exit $code
