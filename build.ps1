param([switch]$NoRestore, [string]$Python = '')
$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
Set-Location -LiteralPath $root
$build = Join-Path $root 'build'
$runtime = Join-Path $root 'runtime'
New-Item -ItemType Directory -Force -Path $build, $runtime | Out-Null

# Do not replace a running executable or its loaded runtime.
foreach ($file in @('SwopWay.exe', 'LiteGateway.exe', 'runtime\ui\SwopWay.NativeUi.exe', 'runtime\ui\SwopWay.NativeUi.dll', 'runtime\gateway\swopway-gateway.exe', 'runtime\gateway\_internal\python312.dll')) {
    $path = Join-Path $root $file
    if (Test-Path -LiteralPath $path) {
        try { $handle = [IO.File]::Open($path, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None); $handle.Dispose() }
        catch { throw "文件被占用或无法写入：$path。请先退出 SwopWay 托盘及其网关。" }
    }
}

$pyPrefix = @()
if (-not $Python) {
    $candidate = Join-Path $env:LOCALAPPDATA 'Programs\Python\Python312\python.exe'
    if (Test-Path -LiteralPath $candidate) { $Python = $candidate }
    else {
        $launcher = Get-Command py.exe -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $launcher) { throw '需要 Python 3.12 和 requirements/gateway.txt 中的构建依赖。' }
        $Python = $launcher.Source; $pyPrefix = @('-3.12')
    }
}
& $Python @pyPrefix -c 'import sys,PyInstaller,fastapi,httpx,yaml,uvicorn; assert sys.version_info[:2] == (3,12)'
if ($LASTEXITCODE -ne 0) { throw 'Python 3.12 或网关构建依赖不可用。' }

$versionFile = Join-Path $root 'VERSION'
if (-not (Test-Path -LiteralPath $versionFile -PathType Leaf)) { throw "缺少根目录 VERSION 文件：$versionFile" }
$appVersion = ([IO.File]::ReadAllText($versionFile, [Text.UTF8Encoding]::new($false))).Trim()
if ($appVersion -notmatch '^\d+\.\d+(?:\.\d+)?$') { throw "VERSION 格式无效：$appVersion（应为 X.Y 或 X.Y.Z）" }
$versionParts = $appVersion.Split('.')
$numericVersion = if ($versionParts.Count -eq 2) { "$appVersion.0.0" } else { "$appVersion.0" }

$stamp = [Guid]::NewGuid().ToString('N')
$uiStage = Join-Path $build ('ui-stage-' + $stamp)
$gatewayDist = Join-Path $build ('gateway-stage-' + $stamp)
$gatewayWork = Join-Path $build ('gateway-work-' + $stamp)
$hostStage = Join-Path $build ('SwopWay-' + $stamp + '.exe')

Push-Location (Join-Path $root 'src\native-ui')
try {
    if (-not $NoRestore) {
        & dotnet restore .\SwopWay.NativeUi.csproj -p:NuGetAudit=false --ignore-failed-sources
        if ($LASTEXITCODE -ne 0) { throw 'WinUI 依赖还原失败。' }
    }
    & dotnet publish .\SwopWay.NativeUi.csproj -c Release --no-restore -p:NuGetAudit=false `
        "-p:Version=$appVersion" "-p:AssemblyVersion=$numericVersion" "-p:FileVersion=$numericVersion" `
        "-p:InformationalVersion=$appVersion" -p:IncludeSourceRevisionInInformationalVersion=false -o $uiStage
    if ($LASTEXITCODE -ne 0) { throw 'WinUI 发布失败。' }
} finally { Pop-Location }
foreach ($name in @('SwopWay.NativeUi.exe','App.xbf','MainWindow.xbf','HomeView.xbf','ClaudeSettingsView.xbf','CodexSettingsView.xbf','ModelEditorDialog.xbf','ProviderEditorDialog.xbf','MasterKeyDialog.xbf','SwopWay.NativeUi.pri','Assets\app.ico','Assets\claude-icon.png','Assets\codex-icon.png')) {
    if (-not (Test-Path -LiteralPath (Join-Path $uiStage $name))) { throw "WinUI 资源缺失：$name" }
}

$pyi = @('-m','PyInstaller','--noconfirm','--clean','--onedir','--name','swopway-gateway','--paths',(Join-Path $root 'src'),
    '--hidden-import','uvicorn.logging','--hidden-import','uvicorn.loops.auto','--hidden-import','uvicorn.protocols.http.auto',
    '--hidden-import','uvicorn.protocols.websockets.auto','--hidden-import','uvicorn.lifespan.on',
    '--exclude-module','IPython','--exclude-module','matplotlib','--exclude-module','numpy','--exclude-module','scipy',
    '--exclude-module','pandas','--exclude-module','PyQt5','--exclude-module','tkinter',
    '--exclude-module','win32','--exclude-module','win32api','--exclude-module','win32security','--exclude-module','win32crypt',
    '--exclude-module','win32event','--exclude-module','win32com','--exclude-module','pythoncom','--exclude-module','pywintypes',
    '--exclude-module','win32evtlog','--exclude-module','win32evtlogutil','--exclude-module','win32con','--exclude-module','winerror','--exclude-module','_win32sysloader',
    '--exclude-module','wmi','--distpath',$gatewayDist,'--workpath',$gatewayWork,'--specpath',$build,(Join-Path $root 'tools\gateway_entry.py'))
& $Python @pyPrefix @pyi
if ($LASTEXITCODE -ne 0) { throw 'Python 网关打包失败。' }
$gwStage = Join-Path $gatewayDist 'swopway-gateway'
$gwExe = Join-Path $gwStage 'swopway-gateway.exe'
& $gwExe --help | Out-Null
if ($LASTEXITCODE -ne 0) { throw '网关 --help 校验失败。' }
foreach ($command in @('claude','claude-bridge','claude-secrets','codex')) {
    & $gwExe $command --help | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "网关子命令不可用：$command" }
}
$unwanted = @(Get-ChildItem -LiteralPath $gwStage -Recurse -File | Where-Object { $_.Name -match '^(pythoncom|pywintypes|_?win32|pywin32).*\.(pyd|dll)$' })
if ($unwanted.Count -gt 0) { throw '网关运行时包含不应存在的 pywin32 二进制，请检查打包依赖。' }

$csc = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
$sma = Get-ChildItem (Join-Path $env:WINDIR 'Microsoft.NET\assembly\GAC_MSIL\System.Management.Automation') -Recurse -Filter System.Management.Automation.dll | Select-Object -First 1
if (-not (Test-Path -LiteralPath $csc) -or -not $sma) { throw '找不到 .NET Framework 编译器或 Windows PowerShell 5.1 程序集。' }
$asmInfoPath = Join-Path $build ('AssemblyInfo-' + $stamp + '.g.cs')
$asmInfoCode = @"
using System.Reflection;
[assembly: AssemblyTitle("SwopWay")]
[assembly: AssemblyProduct("SwopWay")]
[assembly: AssemblyVersion("$numericVersion")]
[assembly: AssemblyFileVersion("$numericVersion")]
[assembly: AssemblyInformationalVersion("$appVersion")]
"@
[IO.File]::WriteAllText($asmInfoPath, $asmInfoCode, [Text.UTF8Encoding]::new($false))
try {
    & $csc /nologo /warnaserror /target:winexe /platform:x64 "/reference:$($sma.FullName)" /reference:System.Windows.Forms.dll "/win32icon:$root\src\tray\app.ico" "/out:$hostStage" "$root\src\host\launcher.cs" "$asmInfoPath"
    if ($LASTEXITCODE -ne 0) { throw '宿主编译失败。' }
} finally {
    Remove-Item -LiteralPath $asmInfoPath -Force -ErrorAction SilentlyContinue
}

# Build all three components before changing the installed paths; preserve the
# preceding files in build/ if any of the moves fails.
$backup = Join-Path $build ('release-backup-' + $stamp)
New-Item -ItemType Directory -Force -Path $backup | Out-Null
$items = @(
    @{ Stage = $uiStage; Target = (Join-Path $runtime 'ui'); Old = (Join-Path $backup 'ui') },
    @{ Stage = $gwStage; Target = (Join-Path $runtime 'gateway'); Old = (Join-Path $backup 'gateway') },
    @{ Stage = $hostStage; Target = (Join-Path $root 'SwopWay.exe'); Old = (Join-Path $backup 'SwopWay.exe') }
)
$changed = New-Object System.Collections.ArrayList
try {
    foreach ($item in $items) {
        $item.HadOld = Test-Path -LiteralPath $item.Target
        if ($item.HadOld) { Move-Item -LiteralPath $item.Target -Destination $item.Old }
        [void]$changed.Add($item)
        Move-Item -LiteralPath $item.Stage -Destination $item.Target
    }
    $legacyExe = Join-Path $root 'LiteGateway.exe'
    if (Test-Path -LiteralPath $legacyExe) {
        Move-Item -LiteralPath $legacyExe -Destination (Join-Path $backup 'LiteGateway.exe')
    }
} catch {
    for ($i = $changed.Count - 1; $i -ge 0; $i--) {
        $item = $changed[$i]
        if (Test-Path -LiteralPath $item.Target) { Move-Item -LiteralPath $item.Target -Destination (Join-Path $backup ('failed-' + [Guid]::NewGuid().ToString('N'))) }
        if ($item.HadOld -and (Test-Path -LiteralPath $item.Old)) { Move-Item -LiteralPath $item.Old -Destination $item.Target }
    }
    throw
}
foreach ($path in @((Join-Path $root 'SwopWay.exe'), (Join-Path $runtime 'ui\SwopWay.NativeUi.exe'), (Join-Path $runtime 'gateway\swopway-gateway.exe'))) {
    $f = Get-Item -LiteralPath $path
    Write-Host ("{0}  {1} bytes  SHA256 {2}" -f $f.FullName, $f.Length, (Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash)
}
Write-Host "Previous build retained at $backup"

$syncShortcuts = Join-Path $root 'tools\Sync-Shortcuts.ps1'
if ((Test-Path -LiteralPath $syncShortcuts) -and ($root -notmatch '\\build\\')) {
    try {
        & powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File $syncShortcuts -InstallRoot $root
    } catch {
        Write-Warning ("Shortcut icon sync skipped: " + $_.Exception.Message)
    }
}
