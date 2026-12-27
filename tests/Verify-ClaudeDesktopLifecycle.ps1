# Isolated Claude desktop process-path and graceful-close regression.
# The fixture runs from build/, never from the user's installed Claude path.
param()
$ErrorActionPreference = 'Stop'
if (-not [Environment]::UserInteractive) {
    Write-Host 'SKIP: Claude desktop lifecycle requires an interactive desktop session'
    exit 0
}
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
        bool ignoreClose = args.Length > 1 && args[1] == "ignore";
        var form = new Form { ShowInTaskbar = true, Opacity = 0, StartPosition = FormStartPosition.Manual,
                              Location = new Point(-32000, -32000), Text = "Isolated fixture" };
        form.Shown += (sender, e) => { ShowWindow(form.Handle, 4); File.WriteAllText(args[0] + ".shown", "shown"); };
        form.FormClosing += (sender, e) => {
            if (ignoreClose) { File.WriteAllText(args[0] + ".close-request", "requested"); e.Cancel = true; }
            else { File.WriteAllText(args[0], "closed"); }
        };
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
$desktop = $null; $other = $null; $resistant = $null; $replacement = $null; $replacementJob = $null
$resistantMarker = Join-Path $testDir 'resistant-closed.txt'
$replacementMarker = Join-Path $testDir 'replacement-closed.txt'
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

    $resistant = Start-Process -FilePath $desktopExe -ArgumentList @('"' + $resistantMarker + '"', 'ignore') -WindowStyle Hidden -PassThru
    $watch = [Diagnostics.Stopwatch]::StartNew()
    while ($watch.Elapsed.TotalSeconds -lt 10) {
        $resistant.Refresh()
        if ($resistant.HasExited) { throw 'Resistant fixture exited early.' }
        if ($resistant.MainWindowHandle -ne [IntPtr]::Zero) { break }
        Start-Sleep -Milliseconds 100
    }
    if ($resistant.MainWindowHandle -eq [IntPtr]::Zero) { throw 'Resistant fixture window was not ready.' }
    $timeout = Stop-ClaudeDesktopGracefully $info $null 1
    $resistant.Refresh()
    if ($timeout.Ok -or $timeout.Code -ne 'CLIENT_TIMEOUT' -or $resistant.HasExited -or
        -not (Test-Path -LiteralPath ($resistantMarker + '.close-request'))) { throw 'Timeout did not preserve the resistant fixture.' }
    Write-Host 'PASS: timeout cancels without killing the resistant desktop process'

    $approved = Get-ClaudeDesktopProcessSnapshot $info
    if (-not $approved.Ok -or @($approved.Items).Count -ne 1) { throw 'Could not snapshot the resistant fixture.' }
    $replacementJob = Start-Job -ArgumentList $desktopExe, $replacementMarker -ScriptBlock {
        param($exe, $marker)
        Start-Sleep -Milliseconds 600
        $p = Start-Process -FilePath $exe -ArgumentList ('"' + $marker + '"') -WindowStyle Hidden -PassThru
        return [int]$p.Id
    }
    $changed = Stop-ClaudeDesktopGracefully $info $approved.Items 8
    $null = Wait-Job -Job $replacementJob -Timeout 10
    $replacementId = @(Receive-Job -Job $replacementJob | Select-Object -Last 1)
    if ($replacementId.Count -ne 1) { throw 'Replacement fixture did not start.' }
    $replacement = Get-Process -Id ([int]$replacementId[0]) -ErrorAction Stop
    $resistant.Refresh(); $replacement.Refresh()
    if ($changed.Ok -or $changed.Code -ne 'CLIENT_REPLACED' -or $resistant.HasExited -or $replacement.HasExited) {
        throw 'Replacement did not cancel safely.'
    }
    Write-Host 'PASS: replacement during close cancels without killing either desktop process'
} finally {
    if ($replacementJob) {
        try {
            $null = Wait-Job -Job $replacementJob -Timeout 10
            if (-not $replacement) {
                $remainingId = @(Receive-Job -Job $replacementJob -ErrorAction SilentlyContinue | Select-Object -Last 1)
                if ($remainingId.Count -eq 1) { $replacement = Get-Process -Id ([int]$remainingId[0]) -ErrorAction SilentlyContinue }
            }
        } catch { }
        try { Remove-Job -Job $replacementJob -Force -ErrorAction SilentlyContinue } catch { }
    }
    foreach ($item in @(@{ Process = $desktop; Path = $desktopExe }, @{ Process = $other; Path = $otherExe },
                         @{ Process = $resistant; Path = $desktopExe }, @{ Process = $replacement; Path = $desktopExe })) {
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
