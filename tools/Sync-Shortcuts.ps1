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
$exe = Join-Path $InstallRoot 'LiteGateway.exe'
$ico = Join-Path $InstallRoot 'src\tray\app.ico'
if (-not (Test-Path -LiteralPath $exe)) {
    throw "LiteGateway.exe not found at: $exe"
}
$iconLocation = if (Test-Path -LiteralPath $ico) { $ico + ',0' } else { $exe + ',0' }

$actionCount = @($EnableStartup, $DisableStartup, $CreateStartMenu, $CreateDesktop | Where-Object { $_ }).Count
if ($actionCount -gt 1) {
    throw 'Cannot specify more than one of -EnableStartup, -DisableStartup, -CreateStartMenu, or -CreateDesktop.'
}

if (-not $StartMenuPath -and (($actionCount -eq 0) -or $CreateStartMenu)) {
    $programsDir = [Environment]::GetFolderPath('Programs')
    if ($programsDir) { $StartMenuPath = Join-Path $programsDir 'Lite Gateway for AI Agent.lnk' }
}
if (-not $StartupPath) {
    $startupDir = [Environment]::GetFolderPath('Startup')
    if ($startupDir) { $StartupPath = Join-Path $startupDir 'Lite Gateway for AI Agent.lnk' }
}
if (-not $DesktopPath -and $CreateDesktop) {
    $desktopDir = [Environment]::GetFolderPath('Desktop')
    if ($desktopDir) { $DesktopPath = Join-Path $desktopDir 'Lite Gateway for AI Agent.lnk' }
}

function Write-LgShortcut([string]$lnkPath) {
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

function Invoke-ShellIconCacheRefresh {
    try {
        if (-not ('LgShellNotify' -as [type])) {
            Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class LgShellNotify {
    [DllImport("shell32.dll")]
    public static extern void SHChangeNotify(int eventId, int flags, IntPtr item1, IntPtr item2);
}
"@
        }
        [LgShellNotify]::SHChangeNotify(0x08000000, 0x0000, [IntPtr]::Zero, [IntPtr]::Zero)
    } catch { }
}

if ($actionCount -eq 0) {
    # Normal build sync: always update Start Menu; update Startup only if it already exists.
    Write-LgShortcut $StartMenuPath
    if (Test-Path -LiteralPath $StartupPath) {
        Write-LgShortcut $StartupPath
    }
    Invoke-ShellIconCacheRefresh
} elseif ($EnableStartup) {
    Write-LgShortcut $StartupPath
    Invoke-ShellIconCacheRefresh
} elseif ($DisableStartup) {
    if (Test-Path -LiteralPath $StartupPath) {
        Remove-Item -LiteralPath $StartupPath -Force
        if (-not $Quiet) { Write-Host ("Removed startup shortcut: " + $StartupPath) }
    }
    Invoke-ShellIconCacheRefresh
} elseif ($CreateStartMenu) {
    if (-not $StartMenuPath) { throw 'Start Menu path could not be resolved.' }
    Write-LgShortcut $StartMenuPath
    Invoke-ShellIconCacheRefresh
} elseif ($CreateDesktop) {
    if (-not $DesktopPath) { throw 'Desktop path could not be resolved.' }
    Write-LgShortcut $DesktopPath
    Invoke-ShellIconCacheRefresh
}
