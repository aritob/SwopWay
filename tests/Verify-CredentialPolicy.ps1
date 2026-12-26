$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
foreach ($file in @('tray.ps1', 'settings.ps1')) {
    $path = Join-Path $root ('src\tray\' + $file)
    $tokens = $null; $errors = $null
    $ast = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw ('Cannot parse ' + $file) }
    foreach ($f in $ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
        . ([scriptblock]::Create($f.Extent.Text))
    }
}
$script:codexRoot = Join-Path $env:TEMP ('lg-policy-' + [Guid]::NewGuid().ToString('N'))
$script:fixtureMode = 'official'
$script:fixtureStore = @{ Exists = $false; Valid = $false; Credentials = @{} }
function Get-LiteGatewayCurrentModeFromText { return $script:fixtureMode }
function Read-LiteGatewaySecureStore { return $script:fixtureStore }
function Merge-ManagedConfigValues($r, $old, $base, $text) { return $r }
function Get-LiteGatewayManagedState { return @{} }
function Require([bool]$condition, [string]$message) { if (-not $condition) { throw $message } }

$providerFixture = 'fictional-provider-key-policy-only'
$localFixture = 'fictional-loopback-token-policy-only'
$controlFixture = 'fictional-control-token-policy-only'
$rows = @(@{ Provider = 'fixture'; Label = 'Fixture'; Preset = 'fixture-model'; Builtin = $false; SkipWrite = $false;
    BaseUrl = 'https://example.test/v1'; WireApi = 'responses'; Token = $providerFixture; TokenReplaced = $true;
    Models = @(@{ Slug = 'fixture-model'; Display = 'Fixture'; Levels = @('low'); Default = 'low' }) })

$official = Get-ProviderSaveConfig $rows @() 'model_provider = "openai"' 'model_provider = "openai"' $true
Require ([bool]$official.Formal) 'Official mode without a store must be formal.'
Require (-not $official.Text.Contains($providerFixture)) 'Official TOML contains a provider credential.'
Require ([string]$official.Sync.Store.Credentials['fixture'].Token -ceq $providerFixture) 'Official save did not stage the provider credential.'
Require ([bool]$official.Sync.Store.LocalToken -and [bool]$official.Sync.Store.ControlToken) 'Official save did not initialize local tokens.'
Require (-not $official.Text.Contains([string]$official.Sync.Store.ControlToken)) 'Official TOML contains the control token.'

$script:fixtureMode = 'api'
$script:fixtureStore = @{ Exists = $true; Valid = $true; LocalToken = $localFixture; ControlToken = $controlFixture;
    Credentials = @{ fixture = @{ BaseUrl = 'https://example.test/v1'; Token = $providerFixture } } }
$api = Get-ProviderSaveConfig $rows @() 'model_provider = "lite_gateway"' 'model_provider = "lite_gateway"' $true
Require ([bool]$api.Formal) 'API mode must be formal.'
Require (-not $api.Text.Contains($providerFixture) -and -not $api.Text.Contains($controlFixture)) 'API TOML contains a protected credential.'
$sections = @(Get-ConfigSections $api.Text | Where-Object { $_.Name -eq 'model_providers.lite_gateway' })
Require ($sections.Count -eq 1) 'API TOML must contain exactly one gateway section.'
$body = $api.Text.Substring($sections[0].HeaderEnd, $sections[0].End - $sections[0].HeaderEnd)
Require ($body.Contains($localFixture)) 'Gateway section must contain the local loopback token.'
Require (($api.Text.Split(@($localFixture), [StringSplitOptions]::None).Count - 1) -eq 1) 'Local token occurs outside the gateway section.'
Require ($body.Contains('http://127.0.0.1:4200/v1')) 'Gateway section does not use the loopback endpoint.'

$expected = Get-LiteGatewayExpectedSectionBody $localFixture
Require ($expected.Contains($localFixture) -and $expected.Contains('http://127.0.0.1:4200/v1')) 'Gateway section template is invalid.'
Require (-not $expected.Contains($providerFixture) -and -not $expected.Contains($controlFixture)) 'Gateway section template contains a protected credential.'

$script:fixtureMode = 'legacy'
$script:fixtureStore = @{ Exists = $false; Valid = $false; Credentials = @{} }
$legacy = Get-ProviderSaveConfig $rows @() '' '' $true
Require (-not [bool]$legacy.Formal -and $legacy.Text.Contains($providerFixture)) 'Legacy transition path no longer behaves as specified.'
$script:fixtureStore = @{ Exists = $true; Valid = $true; LocalToken = $localFixture; ControlToken = $controlFixture;
    Credentials = @{ fixture = @{ BaseUrl = 'https://example.test/v1'; Token = $providerFixture } } }
$protectedLegacy = Get-ProviderSaveConfig $rows @() '' '' $true
Require ([bool]$protectedLegacy.Formal -and -not $protectedLegacy.Text.Contains($providerFixture)) 'Valid secure store must prohibit plaintext writes.'

$script:fixtureMode = 'official'
$script:fixtureStore = @{ Exists = $true; Valid = $false; Error = 'fixture corrupt'; Credentials = @{} }
$blocked = $false
try { $null = Get-ProviderSaveConfig $rows @() '' '' $true } catch { $blocked = $true }
Require $blocked 'Corrupt secure store must be rejected.'
Write-Host 'PASS: official/API protected credentials, loopback token scope, legacy transition and corrupt-store guard'
exit 0
