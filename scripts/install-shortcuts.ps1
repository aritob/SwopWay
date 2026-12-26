param([switch]$AutoStart, [switch]$RemoveLegacyStartup)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$exe = Join-Path $root 'LiteGateway.exe'
if (-not (Test-Path -LiteralPath $exe)) { throw '请先运行 build.ps1。' }
$startMenu = [Environment]::GetFolderPath('Programs')
$startup = [Environment]::GetFolderPath('Startup')
$shell = New-Object -ComObject WScript.Shell
function Write-Shortcut([string]$path) {
    $link = $shell.CreateShortcut($path)
    $link.TargetPath = $exe
    $link.WorkingDirectory = $root
    $link.IconLocation = $exe + ',0'
    $link.Save()
    Write-Host ("已创建：" + $path)
}
Write-Shortcut (Join-Path $startMenu 'Lite Gateway for AI Agent.lnk')
if ($AutoStart) { Write-Shortcut (Join-Path $startup 'Lite Gateway for AI Agent.lnk') }

$legacy = @('Lite Gateway for Claude Code.lnk', 'Lite Gateway for Codex.lnk', 'Model Provider Switch for Codex.lnk') |
    ForEach-Object { Join-Path $startup $_ } | Where-Object { Test-Path -LiteralPath $_ }
foreach ($path in $legacy) { Write-Warning ("检测到旧自启项：" + $path) }
if ($RemoveLegacyStartup -and $legacy.Count -gt 0) {
    $answer = Read-Host '确认已完成切换并删除上述旧自启快捷方式？输入 YES 确认'
    if ($answer -eq 'YES') {
        foreach ($path in $legacy) { Remove-Item -LiteralPath $path; Write-Host ("已移除：" + $path) }
    } else { Write-Host '保留全部旧快捷方式。' }
}
