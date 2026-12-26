# Isolated Claude desktop process-path and graceful-close regression.
# The fixture runs from build/, never from the user's installed Claude path.
param()
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$testDir = Join-Path $root ('build\claude-desktop-lifecycle-' + [Guid]::NewGuid().ToString('N'))
$desktopDir = Join-Path $testDir 'desktop'
$otherDir = Join-Path $testDir 'other'
New-Item -ItemType Directory -Force -Path $desktopDir,$otherDir | Out-Null
$source = Join-Path $testDir 'FakeDesktop.cs'
$desktopExe = Join-Path $desktopDir 'Claude.exe'
$otherExe = Join-Path $otherDir 'Claude.exe'
$desktopMarker = Join-Path $testDir 'desktop-closed.txt'
$otherMarker = Join-Path $testDir 'other-closed.txt'
$code = @'
using System;
using System.Drawing;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows.Forms;
static class FakeDesktop {
    [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr hwnd, int command);
    [STAThread] static void Main(string[] args) {
        var form = new Form { ShowInTaskbar = true, Opacity = 0, StartPosition = FormStartPosition.Manual,
                              Location = new Point(-32000, -32000), Text = "Isolated fixture" };
        form.Shown += (sender, e) => { ShowWindow(form.Handle, 4); File.WriteAllText(args[0] + ".shown", "shown"); };
        form.FormClosing += (sender, e) => File.WriteAllText(args[0], "closed");
        Application.Run(form);
    }
}
'@
[IO.File]::WriteAllText($source, $code, (New-Object Text.UTF8Encoding($false)))
$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
& $csc /nologo /warnaserror /target:winexe /platform:x64 /reference:System.Windows.Forms.dll /reference:System.Drawing.dll "/out:$desktopExe" $source
if ($LASTEXITCODE -ne 0) { throw 'Cannot compile isolated process fixture.' }
Copy-Item -LiteralPath $desktopExe -Destination $otherExe
. (Join-Path $root 'src\tray\claude_ctl.ps1')
$script:test = $null; $script:testHooks = $null
$desktop = $null; $other = $null
try {
    $desktop = Start-Process -FilePath $desktopExe -ArgumentList ('"' + $desktopMarker + '"') -WindowStyle Hidden -PassThru
    $other = Start-Process -FilePath $otherExe -ArgumentList ('"' + $otherMarker + '"') -WindowStyle Hidden -PassThru
    $watch = [Diagnostics.Stopwatch]::StartNew()
    while ($watch.Elapsed.TotalSeconds -lt 10) {
        $desktop.Refresh(); $other.Refresh()
        if ($desktop.HasExited -or $other.HasExited) { throw 'Fixture exited before the test.' }
        if ($desktop.MainWindowHandle -ne [IntPtr]::Zero -and $other.MainWindowHandle -ne [IntPtr]::Zero) { break }
        Start-Sleep -Milliseconds 100
    }
    if ($desktop.MainWindowHandle -eq [IntPtr]::Zero -or $other.MainWindowHandle -eq [IntPtr]::Zero) {
        throw ('Fixture windows were not ready; shown=' + (Test-Path -LiteralPath ($desktopMarker + '.shown')))
    }
    $info = @{ ExePath = $desktopExe; IsMsix = $false; Aumid = '' }
    $matches = @(Get-ClaudeDesktopProcesses $info)
    if ($matches.Count -ne 1 -or $matches[0].Id -ne $desktop.Id) { throw 'Desktop path matching did not isolate the target.' }
    $stopped = Stop-ClaudeDesktopGracefully $info
    $desktop.Refresh(); $other.Refresh()
    if (-not $stopped.Ok -or -not $desktop.HasExited -or -not (Test-Path -LiteralPath $desktopMarker)) { throw 'Target did not close gracefully.' }
    if ($other.HasExited -or (Test-Path -LiteralPath $otherMarker)) { throw 'A different same-name process was touched.' }
    Write-Host 'PASS: exact desktop executable path closes gracefully; same-name process at another path remains running'
} finally {
    foreach ($item in @(@{ Process = $desktop; Path = $desktopExe }, @{ Process = $other; Path = $otherExe })) {
        $proc = $item.Process
        if ($proc) {
            try {
                $proc.Refresh()
                if (-not $proc.HasExited -and [IO.Path]::GetFullPath([string]$proc.Path) -ieq [IO.Path]::GetFullPath([string]$item.Path)) {
                    $proc.Kill(); $null = $proc.WaitForExit(5000)
                }
            } catch { }
        }
    }
}
