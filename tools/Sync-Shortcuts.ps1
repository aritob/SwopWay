param(
    [string]$InstallRoot = '',
    [switch]$EnableStartup,
    [switch]$DisableStartup,
    [switch]$CreateStartMenu,
    [switch]$CreateDesktop,
    [string]$StartMenuPath = '',
    [string]$StartupPath = '',
    [string]$DesktopPath = '',
    [switch]$Quiet
)
$ErrorActionPreference = 'Stop'
if (-not $InstallRoot -and $PSScriptRoot) {
    $InstallRoot = Split-Path -Parent $PSScriptRoot
}
$InstallRoot = ([string]$InstallRoot).Trim()
if ($InstallRoot.Length -gt 3) { $InstallRoot = $InstallRoot.TrimEnd('\', '/') }
$InstallRoot = [IO.Path]::GetFullPath($InstallRoot)
$exe = Join-Path $InstallRoot 'SwopWay.exe'
$ico = Join-Path $InstallRoot 'src\tray\app.ico'
if (-not (Test-Path -LiteralPath $exe)) {
    throw "SwopWay.exe not found at: $exe"
}
$iconLocation = if (Test-Path -LiteralPath $ico) { $ico + ',0' } else { $exe + ',0' }

$actionCount = @($EnableStartup, $DisableStartup, $CreateStartMenu, $CreateDesktop | Where-Object { $_ }).Count
if ($actionCount -gt 1) {
    throw 'Cannot specify more than one of -EnableStartup, -DisableStartup, -CreateStartMenu, or -CreateDesktop.'
}

if (-not $StartMenuPath -and (($actionCount -eq 0) -or $CreateStartMenu)) {
    $programsDir = [Environment]::GetFolderPath('Programs')
    if ($programsDir) { $StartMenuPath = Join-Path $programsDir 'SwopWay.lnk' }
}
if (-not $StartupPath) {
    $startupDir = [Environment]::GetFolderPath('Startup')
    if ($startupDir) { $StartupPath = Join-Path $startupDir 'SwopWay.lnk' }
}
if (-not $DesktopPath -and $CreateDesktop) {
    $desktopDir = [Environment]::GetFolderPath('Desktop')
    if ($desktopDir) { $DesktopPath = Join-Path $desktopDir 'SwopWay.lnk' }
}

function Write-SwShortcut([string]$lnkPath) {
    $dir = Split-Path -Parent $lnkPath
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $shell = New-Object -ComObject WScript.Shell
    $link = $shell.CreateShortcut($lnkPath)
    $link.TargetPath = $exe
    $link.WorkingDirectory = $InstallRoot
    $link.IconLocation = $iconLocation
    $link.Save()
    if (-not $Quiet) { Write-Host ("Synced shortcut: " + $lnkPath + " (icon: " + $iconLocation + ")") }
}

function Remove-LegacyShortcutIfMatched([string]$newLnkPath) {
    if (-not $newLnkPath) { return $false }
    $dir = Split-Path -Parent $newLnkPath
    if (-not $dir) { return $false }
    $legacyPath = Join-Path $dir 'Lite Gateway for AI Agent.lnk'
    if (-not (Test-Path -LiteralPath $legacyPath)) { return $false }
    try {
        $shell = New-Object -ComObject WScript.Shell
        $link = $shell.CreateShortcut($legacyPath)
        $targetLeaf = if ($link.TargetPath) { [IO.Path]::GetFileName($link.TargetPath) } else { '' }
        if ($targetLeaf -ieq 'LiteGateway.exe') {
            Remove-Item -LiteralPath $legacyPath -Force
            if (-not $Quiet) { Write-Host ("Removed legacy shortcut: " + $legacyPath) }
            return $true
        }
    } catch { }
    return $false
}

function Invoke-ShellIconCacheRefresh {
    try {
        if (-not ('SwShellNotify' -as [type])) {
            Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class SwShellNotify {
    [DllImport("shell32.dll")]
    public static extern void SHChangeNotify(int eventId, int flags, IntPtr item1, IntPtr item2);
}
"@
        }
        [SwShellNotify]::SHChangeNotify(0x08000000, 0x0000, [IntPtr]::Zero, [IntPtr]::Zero)
    } catch { }
}

if ($actionCount -eq 0) {
    if ($StartMenuPath) {
        $null = Remove-LegacyShortcutIfMatched $StartMenuPath
        Write-SwShortcut $StartMenuPath
    }
    if ($StartupPath) {
        $hadLegacyStartup = Remove-LegacyShortcutIfMatched $StartupPath
        if ((Test-Path -LiteralPath $StartupPath) -or $hadLegacyStartup) {
            Write-SwShortcut $StartupPath
        }
    }
    if ($DesktopPath) {
        $null = Remove-LegacyShortcutIfMatched $DesktopPath
    }
    Invoke-ShellIconCacheRefresh
} elseif ($EnableStartup) {
    $null = Remove-LegacyShortcutIfMatched $StartupPath
    Write-SwShortcut $StartupPath
    Invoke-ShellIconCacheRefresh
} elseif ($DisableStartup) {
    if (Test-Path -LiteralPath $StartupPath) {
        Remove-Item -LiteralPath $StartupPath -Force
        if (-not $Quiet) { Write-Host ("Removed startup shortcut: " + $StartupPath) }
    }
    $null = Remove-LegacyShortcutIfMatched $StartupPath
    Invoke-ShellIconCacheRefresh
} elseif ($CreateStartMenu) {
    if (-not $StartMenuPath) { throw 'Start Menu path could not be resolved.' }
    $null = Remove-LegacyShortcutIfMatched $StartMenuPath
    Write-SwShortcut $StartMenuPath
    Invoke-ShellIconCacheRefresh
} elseif ($CreateDesktop) {
    if (-not $DesktopPath) { throw 'Desktop path could not be resolved.' }
    $null = Remove-LegacyShortcutIfMatched $DesktopPath
    Write-SwShortcut $DesktopPath
    Invoke-ShellIconCacheRefresh
}
