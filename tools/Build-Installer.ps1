param(
    [string]$Version = '',
    [switch]$SkipBuild,
    [switch]$PortableZip,
    [switch]$NoRestore,
    [string]$Python = ''
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$root = Split-Path -Parent $PSScriptRoot
Set-Location -LiteralPath $root

if (-not $Version) {
    $versionFile = Join-Path $root 'VERSION'
    if (-not (Test-Path -LiteralPath $versionFile -PathType Leaf)) { throw "Missing root VERSION file: $versionFile" }
    $Version = ([IO.File]::ReadAllText($versionFile, [Text.UTF8Encoding]::new($false))).Trim()
}
if ($Version -notmatch '^\d+\.\d+(?:\.\d+)?$') { throw "Invalid version format: $Version (expected X.Y or X.Y.Z)" }
$versionParts = $Version.Split('.')
$numericVersion = if ($versionParts.Count -eq 2) { "$Version.0.0" } else { "$Version.0" }

if (-not $SkipBuild) {
    $buildArgs = @()
    if ($NoRestore) { $buildArgs += '-NoRestore' }
    if ($Python) { $buildArgs += @('-Python', $Python) }
    & powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File (Join-Path $root 'build.ps1') @buildArgs
    if ($LASTEXITCODE -ne 0) { throw 'build.ps1 failed; aborting installer packaging.' }
}

function Copy-FileStrict([string]$Source, [string]$Destination) {
    if (-not (Test-Path -LiteralPath $Source -PathType Leaf)) {
        throw "Required file missing for packaging: $Source"
    }
    $destDir = Split-Path -Parent $Destination
    if (-not (Test-Path -LiteralPath $destDir)) {
        New-Item -ItemType Directory -Force -Path $destDir | Out-Null
    }
    Copy-Item -LiteralPath $Source -Destination $Destination -Force
}

function Copy-DirFiltered([string]$SourceDir, [string]$DestDir) {
    if (-not (Test-Path -LiteralPath $SourceDir -PathType Container)) {
        throw "Required directory missing for packaging: $SourceDir"
    }
    New-Item -ItemType Directory -Force -Path $DestDir | Out-Null
    $base = (Resolve-Path -LiteralPath $SourceDir).Path.TrimEnd('\')
    foreach ($item in (Get-ChildItem -LiteralPath $base -Recurse -Force)) {
        $rel = $item.FullName.Substring($base.Length).TrimStart('\')
        if ($item.PSIsContainer) {
            if ($item.Name -in @('.git', '__pycache__', 'backups')) { continue }
            New-Item -ItemType Directory -Force -Path (Join-Path $DestDir $rel) | Out-Null
        } else {
            if ($item.Extension -ieq '.pdb') { continue }
            $target = Join-Path $DestDir $rel
            $targetParent = Split-Path -Parent $target
            if (-not (Test-Path -LiteralPath $targetParent)) {
                New-Item -ItemType Directory -Force -Path $targetParent | Out-Null
            }
            Copy-Item -LiteralPath $item.FullName -Destination $target -Force
        }
    }
}

$stamp = [Guid]::NewGuid().ToString('N')
$buildRoot = Join-Path $root 'build'
$stageDir = Join-Path $buildRoot ('installer-stage-' + $stamp)
$distDir = Join-Path $root 'dist'
New-Item -ItemType Directory -Force -Path $stageDir, $distDir | Out-Null

try {
    # Whitelist-only staging
    Copy-FileStrict (Join-Path $root 'LiteGateway.exe') (Join-Path $stageDir 'LiteGateway.exe')
    Copy-FileStrict (Join-Path $root 'VERSION') (Join-Path $stageDir 'VERSION')
    Copy-DirFiltered (Join-Path $root 'runtime\ui') (Join-Path $stageDir 'runtime\ui')
    Copy-DirFiltered (Join-Path $root 'runtime\gateway') (Join-Path $stageDir 'runtime\gateway')

    foreach ($name in @('tray.ps1', 'settings.ps1', 'claude_ctl.ps1', 'codex_ctl.ps1', 'diagnostics.ps1', 'model-template.json', 'app.ico')) {
        Copy-FileStrict (Join-Path $root ('src\tray\' + $name)) (Join-Path $stageDir ('src\tray\' + $name))
    }
    Copy-FileStrict (Join-Path $root 'tools\Sync-Shortcuts.ps1') (Join-Path $stageDir 'tools\Sync-Shortcuts.ps1')
    Copy-FileStrict (Join-Path $root 'tools\Restore-OfficialDefaults.ps1') (Join-Path $stageDir 'tools\Restore-OfficialDefaults.ps1')
    Copy-FileStrict (Join-Path $root 'config\config.thin.example.yaml') (Join-Path $stageDir 'config\config.thin.example.yaml')

    # Verify required WinUI runtime assets
    $uiStage = Join-Path $stageDir 'runtime\ui'
    foreach ($name in @(
        'LiteGateway.NativeUi.exe', 'App.xbf', 'MainWindow.xbf', 'HomeView.xbf',
        'ClaudeSettingsView.xbf', 'CodexSettingsView.xbf', 'ModelEditorDialog.xbf',
        'ProviderEditorDialog.xbf', 'MasterKeyDialog.xbf', 'LiteGateway.NativeUi.pri',
        'Assets\app.ico', 'Assets\claude-icon.png', 'Assets\codex-icon.png'
    )) {
        if (-not (Test-Path -LiteralPath (Join-Path $uiStage $name))) {
            throw "Staged WinUI resource missing: $name"
        }
    }

    # Verify gateway executable and reject pywin32 binaries
    $gwStage = Join-Path $stageDir 'runtime\gateway'
    if (-not (Test-Path -LiteralPath (Join-Path $gwStage 'lite-gateway.exe'))) {
        throw 'Staged gateway executable missing.'
    }
    $unwantedGw = @(Get-ChildItem -LiteralPath $gwStage -Recurse -File | Where-Object {
        $_.Name -match '^(pythoncom|pywintypes|_?win32|pywin32).*\.(pyd|dll)$'
    })
    if ($unwantedGw.Count -gt 0) {
        throw ('Staged gateway contains unwanted pywin32 binaries: ' + (($unwantedGw | ForEach-Object Name) -join ', '))
    }

    # Mandatory pre-pack security scan
    $forbiddenNames = @('config.thin.yaml', 'secure.json', 'auth.json')
    $forbiddenExts = @('.dpapi', '.pending', '.log', '.pdb')
    $forbiddenDirs = @('.git', '__pycache__', 'backups')
    foreach ($entry in (Get-ChildItem -LiteralPath $stageDir -Recurse -Force)) {
        if ($entry.PSIsContainer) {
            if ($forbiddenDirs -icontains $entry.Name) {
                throw "Security check failed: forbidden directory in stage: $($entry.FullName)"
            }
        } else {
            if ($forbiddenNames -icontains $entry.Name -or $forbiddenExts -icontains $entry.Extension) {
                throw "Security check failed: forbidden file in stage: $($entry.FullName)"
            }
        }
    }

    $outputs = New-Object System.Collections.ArrayList

    if ($PortableZip) {
        $zipPath = Join-Path $distDir "LiteGateway-Portable-v$Version-win-x64.zip"
        if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
        Compress-Archive -Path (Join-Path $stageDir '*') -DestinationPath $zipPath -CompressionLevel Optimal -Force
        [void]$outputs.Add($zipPath)
    }

    $iscc = $null
    $cmd = Get-Command 'ISCC.exe' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { $iscc = $cmd.Source }
    if (-not $iscc) {
        foreach ($candidate in @(
            (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'),
            (Join-Path $env:ProgramFiles 'Inno Setup 6\ISCC.exe'),
            (Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe')
        )) {
            if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
                $iscc = $candidate
                break
            }
        }
    }
    if (-not $iscc) {
        throw 'Inno Setup 6 compiler (ISCC.exe) not found. Install JRSoftware.InnoSetup first.'
    }

    $zhIsl = Join-Path (Split-Path -Parent $iscc) 'Languages\ChineseSimplified.isl'
    $useZh = if (Test-Path -LiteralPath $zhIsl -PathType Leaf) { '1' } else { '0' }
    Write-Host "Using ISCC: $iscc (ChineseSimplified.isl=$useZh)"

    $issPath = Join-Path $root 'installer\LiteGateway.iss'
    & $iscc "/DMyAppVersion=$Version" "/DMyNumericVersion=$numericVersion" "/DStageDir=$stageDir" "/DUseChineseSimplified=$useZh" $issPath
    if ($LASTEXITCODE -ne 0) { throw "ISCC failed with exit code $LASTEXITCODE" }

    $setupPath = Join-Path $distDir "LiteGateway-Setup-v$Version-x64.exe"
    if (-not (Test-Path -LiteralPath $setupPath -PathType Leaf)) {
        throw "Expected installer not found after ISCC run: $setupPath"
    }
    [void]$outputs.Add($setupPath)

    $checksumLines = New-Object System.Collections.ArrayList
    foreach ($artifact in $outputs) {
        $f = Get-Item -LiteralPath $artifact
        $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $artifact).Hash
        [void]$checksumLines.Add($hash + '  ' + $f.Name)
        Write-Host ("{0}  {1} bytes  SHA256 {2}" -f $f.FullName, $f.Length, $hash)
    }
    $checksumPath = Join-Path $distDir ("SHA256SUMS-v" + $Version + ".txt")
    [IO.File]::WriteAllText($checksumPath, (($checksumLines -join "`n") + "`n"), (New-Object Text.UTF8Encoding($false)))
    Write-Host ('SHA-256 checksums: ' + $checksumPath)
} finally {
    if (Test-Path -LiteralPath $stageDir) {
        Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
