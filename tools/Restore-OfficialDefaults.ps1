param([string]$InstallRoot = '', [string]$LocalAppData = '', [string]$CodexHome = '', [switch]$Silent)
$ErrorActionPreference = 'Stop'
$restoreMutex = $null; $mutexOwned = $false
$legacyMutex = $null; $legacyOwned = $false
try {
    $created = $false
    $restoreMutex = New-Object Threading.Mutex($true, 'Local\SwopWay', [ref]$created)
    if (-not $created) {
        if (-not $Silent) { Write-Output '请先退出 SwopWay 托盘，然后重试恢复。' }
        exit 1
    }
    $mutexOwned = $true
    $legacyCreated = $false
    $legacyMutex = New-Object Threading.Mutex($true, 'Local\LiteGatewayForAIAgent', [ref]$legacyCreated)
    if (-not $legacyCreated) {
        if (-not $Silent) { Write-Output '请先退出 SwopWay 托盘，然后重试恢复。' }
        exit 1
    }
    $legacyOwned = $true
    if (-not $InstallRoot) { $InstallRoot = Split-Path $PSScriptRoot -Parent }
    $lgInstallRoot = [IO.Path]::GetFullPath($InstallRoot)
    if ($LocalAppData) { $env:LOCALAPPDATA = [IO.Path]::GetFullPath($LocalAppData) }
    if ($CodexHome) { $env:CODEX_HOME = [IO.Path]::GetFullPath($CodexHome) }
    $script:codexRoot = if ($CodexHome) { $env:CODEX_HOME } elseif ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $env:USERPROFILE '.codex' }
    $script:appDir = Join-Path $lgInstallRoot 'src\tray'
    $lgGatewayDir = Join-Path $lgInstallRoot 'runtime\gateway'
    $lgClaudeConfigPath = Join-Path $lgInstallRoot 'config\config.thin.yaml'
    $cfg = Join-Path $script:codexRoot 'config.toml'
    $catalog = Join-Path $script:codexRoot 'models.json'
    $lastModelFile = Join-Path $script:codexRoot '.tray-last-model.json'
    $appId = 'shell:AppsFolder\OpenAI.Codex_2p2nqsd0c76g0!App'
    $script:builtinProviders = @('openai')
    # Load only function definitions: executing tray.ps1 would start a second UI.
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $script:appDir 'tray.ps1'), [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw '无法加载托盘函数。' }
    foreach ($fn in @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] }, $true))) {
        . ([scriptblock]::Create($fn.Extent.Text))
    }
    foreach ($file in @('settings.ps1', 'claude_ctl.ps1', 'codex_ctl.ps1', 'diagnostics.ps1')) {
        . ([scriptblock]::Create([IO.File]::ReadAllText((Join-Path $script:appDir $file), [Text.Encoding]::UTF8)))
    }
    # Standalone output must not contain configuration or credential details.
    function Write-TrayLog([string]$msg) { }
    $script:procName = Resolve-ProcName
    $script:models = Get-ModelsTable
    $result = Invoke-LiteGatewayRestoreOfficial
    if (-not $Silent) { Write-Output (Protect-DiagnosticText ([string]$result.Summary)) }
    if (-not $result.Ok) { exit 1 }
    exit 0
} catch {
    if (-not $Silent) { Write-Output '恢复未完成，请检查配置并重试。' }
    exit 1
} finally {
    if ($legacyMutex) { if ($legacyOwned) { try { $legacyMutex.ReleaseMutex() } catch { } }; $legacyMutex.Dispose() }
    if ($restoreMutex) { if ($mutexOwned) { try { $restoreMutex.ReleaseMutex() } catch { } }; $restoreMutex.Dispose() }
}
