param([string]$Source = 'D:\Program Files\Lite Gateway for Claude Code\config\config.thin.yaml')
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$directory = Join-Path $root 'config'
$target = Join-Path $directory 'config.thin.yaml'
$exe = Join-Path $root 'runtime\gateway\lite-gateway.exe'
$store = Join-Path $env:LOCALAPPDATA 'LiteGateway\secrets.dpapi'
$pending = $store + '.pending'
if (-not (Test-Path -LiteralPath $Source)) { throw '找不到旧版 Claude 配置。' }
if (Test-Path -LiteralPath $target) { throw '目标配置已存在，未覆盖。' }
if (Test-Path -LiteralPath $pending) { throw '存在待恢复凭据事务，请先在旧版中处理。' }
if (-not (Test-Path -LiteralPath $exe)) { throw '请先构建统一网关。' }
if (-not (Test-Path -LiteralPath $store)) { throw '找不到现有凭据库，未导入配置。' }
New-Item -ItemType Directory -Force -Path $directory | Out-Null
$sourceHash = (Get-FileHash -LiteralPath $Source -Algorithm SHA256).Hash
$storeHash = (Get-FileHash -LiteralPath $store -Algorithm SHA256).Hash
$temp = Join-Path $directory ('config.import-' + [Guid]::NewGuid().ToString('N') + '.tmp')
try {
    Copy-Item -LiteralPath $Source -Destination $temp
    if ((Get-FileHash -LiteralPath $temp -Algorithm SHA256).Hash -ne $sourceHash -or
        (Get-FileHash -LiteralPath $Source -Algorithm SHA256).Hash -ne $sourceHash) { throw '源配置在复制时发生变化，未导入。' }
    & $exe claude --config $temp --check
    if ($LASTEXITCODE -ne 0) { throw 'Claude 配置与凭据只读校验失败，未导入。' }
    if (Test-Path -LiteralPath $pending) { throw '检测到待恢复事务，未导入。' }
    if ((Get-FileHash -LiteralPath $store -Algorithm SHA256).Hash -ne $storeHash) { throw '凭据库在导入时发生变化，未导入。' }
    if ((Get-FileHash -LiteralPath $Source -Algorithm SHA256).Hash -ne $sourceHash) { throw '源配置在校验期间发生变化，未导入。' }
    if (Test-Path -LiteralPath $target) { throw '目标配置已由其他操作创建，未覆盖。' }
    Move-Item -LiteralPath $temp -Destination $target
    Write-Host '已复制 Claude 配置，凭据密文只读校验前后保持一致。'
} finally {
    if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Force }
}
