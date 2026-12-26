# Isolated Lite Gateway Windows Desktop experiment entry.
# Pure ASCII, no BOM (Windows PowerShell 5.1).
#
# Modes:
#   Check     Read-only prerequisite and isolation check (default).
#   SelfTest  Loopback-only automated protocol/routing self-test in temp dir.
#   Trial     Provision a temporary CODEX_HOME with two synthetic models,
#             two local mock upstreams and the minimal gateway, then guide a
#             manual Windows Desktop trial. Never touches real ~/.codex config.
#   Restore   Stop only the gateway process recorded by this script and clean
#             up an isolated trial directory; verify real config hash unchanged.
#
# The experiment intentionally does not register tray shortcuts, does not write
# real credentials or config, and never stops an existing Codex instance.

param(
    [ValidateSet("Check", "SelfTest", "Trial", "Restore")]
    [string]$Mode = "Check",
    [string]$TrialRoot = "",
    [int]$GatewayPort = 4200,
    [int]$EventTimeoutSec = 180,
    [int]$PackageWaitSec = 120,
    [switch]$Keep
)

$ErrorActionPreference = "Stop"
$projectRoot = Split-Path $PSScriptRoot -Parent
$gatewayDir = Join-Path $projectRoot "src\gateway"
$experimentPy = Join-Path $PSScriptRoot "python\codex\experiment.py"
$unitTestDir = Join-Path $PSScriptRoot "python\codex"

function Write-ExpLine([string]$text = "") {
    Write-Host $text
}

function Resolve-PythonExe {
    $candidates = New-Object System.Collections.ArrayList
    if ($env:LOCALAPPDATA) {
        [void]$candidates.Add((Join-Path $env:LOCALAPPDATA "Programs\Python\Python312\python.exe"))
    }
    $cmd = Get-Command python.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd -and $cmd.Source) { [void]$candidates.Add([string]$cmd.Source) }
    $pyLauncher = Get-Command py.exe -ErrorAction SilentlyContinue | Select-Object -First 1
    foreach ($cand in @($candidates)) {
        if (-not $cand -or -not (Test-Path -LiteralPath $cand)) { continue }
        try {
            $ver = & $cand -c "import sys, fastapi, uvicorn, httpx; print(sys.version.split()[0])" 2>$null
            if ($LASTEXITCODE -eq 0 -and $ver) {
                return @{ Exe = [string]$cand; Version = ([string]($ver | Select-Object -First 1)).Trim() }
            }
        } catch { }
    }
    if ($pyLauncher -and $pyLauncher.Source) {
        try {
            $ver = & $pyLauncher.Source -3 -c "import sys, fastapi, uvicorn, httpx; print(sys.version.split()[0])" 2>$null
            if ($LASTEXITCODE -eq 0 -and $ver) {
                return @{ Exe = [string]$pyLauncher.Source; Version = ([string]($ver | Select-Object -First 1)).Trim(); UseDash3 = $true }
            }
        } catch { }
    }
    return $null
}

function Get-CodexPackageInfo {
    $info = @{
        Found = $false
        Name = "OpenAI.Codex"
        Version = ""
        InstallLocation = ""
        PackageFamilyName = "OpenAI.Codex_2p2nqsd0c76g0"
        AppId = "App"
        Aumid = "OpenAI.Codex_2p2nqsd0c76g0!App"
    }
    try {
        $pkg = @(Get-AppxPackage -Name "OpenAI.Codex" -ErrorAction Stop) | Select-Object -First 1
        if ($pkg) {
            $info.Found = $true
            $info.Version = [string]$pkg.Version
            $info.InstallLocation = [string]$pkg.InstallLocation
            if ($pkg.PackageFamilyName) {
                $info.PackageFamilyName = [string]$pkg.PackageFamilyName
                $info.Aumid = [string]$pkg.PackageFamilyName + "!App"
            }
        }
    } catch { }
    return $info
}

function Get-CodexMainProcesses {
    $list = New-Object System.Collections.ArrayList
    try {
        foreach ($p in @(Get-Process -Name "ChatGPT" -ErrorAction SilentlyContinue | Sort-Object Id)) {
            try {
                if ($p.MainWindowHandle -ne 0) {
                    $ticks = ""
                    try { $ticks = [string]$p.StartTime.ToUniversalTime().Ticks } catch { }
                    [void]$list.Add(@{ Id = [int]$p.Id; StartTicks = $ticks; Title = [string]$p.MainWindowTitle })
                }
            } catch { }
        }
    } catch { }
    return @($list.ToArray())
}

function Get-AllCodexProcessCount {
    try { return @(Get-Process -Name "ChatGPT" -ErrorAction SilentlyContinue).Count } catch { return 0 }
}

function Test-PortFree([int]$port) {
    $listener = $null
    try {
        $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $port)
        $listener.Start()
        return $true
    } catch {
        return $false
    } finally {
        if ($listener) { try { $listener.Stop() } catch { } }
    }
}

function Get-RealConfigHashSafe {
    try {
        $p = Join-Path $env:USERPROFILE ".codex\config.toml"
        if (Test-Path -LiteralPath $p) { return (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash }
    } catch { }
    return ""
}

function Get-TrialBlockers([int]$port) {
    $blockers = New-Object System.Collections.ArrayList
    $py = Resolve-PythonExe
    if (-not $py) {
        [void]$blockers.Add("python runtime with fastapi/uvicorn/httpx not found")
    }
    if (-not (Test-Path -LiteralPath $experimentPy)) {
        [void]$blockers.Add("experiment helper missing: " + $experimentPy)
    }
    $pkg = Get-CodexPackageInfo
    if (-not $pkg.Found) {
        [void]$blockers.Add("OpenAI.Codex Windows package not found")
    } else {
        $exe = Join-Path ([string]$pkg.InstallLocation) "app\ChatGPT.exe"
        if (-not (Test-Path -LiteralPath $exe)) {
            [void]$blockers.Add("OpenAI.Codex executable not found: " + $exe)
        }
    }
    if (-not (Get-Command Invoke-CommandInDesktopPackage -ErrorAction SilentlyContinue)) {
        [void]$blockers.Add("Invoke-CommandInDesktopPackage cmdlet not available (Appx module required)")
    }
    $count = Get-AllCodexProcessCount
    if ($count -gt 0) {
        [void]$blockers.Add("an existing Codex process is running (do not take over or stop it; close it manually before an isolated trial)")
    }
    if (-not (Test-PortFree $port)) {
        [void]$blockers.Add("loopback port " + $port + " is already in use; the trial never stops unknown listeners")
    }
    return @{ Blockers = @($blockers.ToArray()); Python = $py; Package = $pkg; CodexCount = $count }
}

function Invoke-CheckMode {
    Write-ExpLine "Lite Gateway isolated Windows Desktop trial - read-only check"
    Write-ExpLine ("project: " + $projectRoot)
    $info = Get-TrialBlockers $GatewayPort
    $py = $info.Python
    if ($py) {
        Write-ExpLine ("python: " + $py.Exe + " (" + $py.Version + ")")
    } else {
        Write-ExpLine "python: missing or missing fastapi/uvicorn/httpx"
    }
    $pkg = $info.Package
    if ($pkg.Found) {
        Write-ExpLine ("package: OpenAI.Codex version=" + $pkg.Version)
        Write-ExpLine ("aumid: " + $pkg.Aumid)
    } else {
        Write-ExpLine "package: OpenAI.Codex not found"
    }
    Write-ExpLine ("existing Codex processes: " + $info.CodexCount)
    Write-ExpLine ("loopback port " + $GatewayPort + " free: " + (Test-PortFree $GatewayPort))
    Write-ExpLine ("real config hash (read-only): " + $(if (Get-RealConfigHashSafe) { "present" } else { "missing" }))
    if ($info.Blockers.Count -gt 0) {
        Write-ExpLine "BLOCKERS:"
        foreach ($b in $info.Blockers) { Write-ExpLine ("  - " + $b) }
        Write-ExpLine "CHECK: BLOCKED (read-only; no files changed)"
        return 1
    }
    Write-ExpLine "Manual trial requirements:"
    Write-ExpLine "  - The trial uses a new temporary CODEX_HOME; real ~/.codex config is never modified."
    Write-ExpLine "  - Close any existing Codex window manually before running -Mode Trial."
    Write-ExpLine "  - Use only synthetic messages; never paste sensitive content into the trial."
    Write-ExpLine "CHECK: READY (read-only; no files changed)"
    return 0
}

function Invoke-SelfTestMode {
    $py = Resolve-PythonExe
    if (-not $py) {
        Write-ExpLine "SelfTest BLOCKED: python runtime with fastapi/uvicorn/httpx not found"
        return 1
    }
    Write-ExpLine "SelfTest: gateway unit tests (temp/loopback only)"
    $oldEap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    $unitCode = 1
    $expCode = 1
    Push-Location $projectRoot
    try {
        & $py.Exe -m unittest discover -s $unitTestDir -p "test_*.py" 2>&1 | ForEach-Object {
            if ($_ -is [System.Management.Automation.ErrorRecord]) { Write-ExpLine ([string]$_.Exception.Message) } else { Write-ExpLine ([string]$_) }
        }
        $unitCode = $LASTEXITCODE
        Write-ExpLine "SelfTest: isolated experiment loopback flow"
        $expArgs = @($experimentPy, "selftest")
        if ($Keep) { $expArgs += "--keep" }
        & $py.Exe @expArgs 2>&1 | ForEach-Object {
            if ($_ -is [System.Management.Automation.ErrorRecord]) { Write-ExpLine ([string]$_.Exception.Message) } else { Write-ExpLine ([string]$_) }
        }
        $expCode = $LASTEXITCODE
    } finally {
        Pop-Location
        $ErrorActionPreference = $oldEap
    }
    if ($unitCode -eq 0 -and $expCode -eq 0) {
        Write-ExpLine "SelfTest RESULT: PASS (unit=0 experiment=0)"
        return 0
    }
    Write-ExpLine ("SelfTest RESULT: FAIL (unit=" + $unitCode + " experiment=" + $expCode + ")")
    return 1
}

function Read-TrialStatus([string]$root) {
    $p = Join-Path $root "status.json"
    if (-not (Test-Path -LiteralPath $p)) { return $null }
    try { return (Get-Content -LiteralPath $p -Raw | ConvertFrom-Json) } catch { return $null }
}

function Get-TrialEventList([string]$eventsPath) {
    $result = New-Object System.Collections.ArrayList
    if (-not (Test-Path -LiteralPath $eventsPath)) { return @() }
    try {
        foreach ($line in @(Get-Content -LiteralPath $eventsPath -ErrorAction Stop)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            try { [void]$result.Add(($line | ConvertFrom-Json)) } catch { }
        }
    } catch { }
    return @($result.ToArray())
}

function Wait-TrialEvent([string]$eventsPath, [int]$fromCount, [scriptblock]$predicate, [int]$timeoutSec, [string]$label) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $timeoutSec) {
        $events = @(Get-TrialEventList $eventsPath)
        for ($i = $fromCount; $i -lt $events.Count; $i++) {
            $ev = $events[$i]
            if (& $predicate $ev) { return $ev }
        }
        Start-Sleep -Milliseconds 400
    }
    Write-ExpLine ("TIMEOUT waiting for " + $label + " after " + $timeoutSec + "s")
    return $null
}

function Show-TrialEvent($ev) {
    Write-ExpLine ("EVENT endpoint=" + [string]$ev.endpoint + " model=" + [string]$ev.model +
        " path=" + [string]$ev.path + " pathMatch=" + [string]$ev.path_match +
        " authMatch=" + [string]$ev.auth_match + " stream=" + [string]$ev.stream +
        " historyMarker=" + [string]$ev.history_marker_present + "/" + [string]$ev.history_marker_endpoint +
        " marker=" + [string]$ev.marker)
}

function Write-TrialState([string]$root, $state) {
    $p = Join-Path $root "trial-powershell-state.json"
    $tmp = $p + ".tmp"
    [IO.File]::WriteAllText($tmp, ($state | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $p -Force
}

function Stop-OwnGateway([string]$root) {
    $statePath = Join-Path $root "trial-powershell-state.json"
    if (-not (Test-Path -LiteralPath $statePath)) { return }
    try { $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json } catch { return }
    $procId = 0
    [void][int]::TryParse([string]$state.gatewayPid, [ref]$procId)
    if ($procId -le 0) { return }
    try {
        $p = Get-Process -Id $procId -ErrorAction Stop
        $sameStart = $true
        if ([string]$state.gatewayStartTicks) {
            try { $sameStart = ([string]$p.StartTime.ToUniversalTime().Ticks -eq [string]$state.gatewayStartTicks) } catch { $sameStart = $false }
        }
        $isPython = ($p.ProcessName -match "python")
        if ($isPython -and $sameStart) {
            Stop-Process -Id $procId -Force -ErrorAction Stop
            Write-ExpLine ("stopped trial gateway pid=" + $procId)
        } else {
            Write-ExpLine ("trial gateway pid=" + $procId + " no longer matches recorded identity; not stopped")
        }
    } catch {
        Write-ExpLine ("trial gateway pid=" + $procId + " is not running")
    }
}

function Stop-TrialGitProcesses([string]$root) {
    try {
        $rootLower = $root.ToLowerInvariant()
        $rootSlash = $rootLower.Replace("\", "/")
        $procs = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object {
            $_.ProcessId -ne $PID -and
            [string]$_.Name -match "^(git|git-remote-https)(\.exe)?$" -and
            [string]$_.CommandLine -and (
                ([string]$_.CommandLine).ToLowerInvariant().Contains($rootLower) -or
                ([string]$_.CommandLine).ToLowerInvariant().Contains($rootSlash)
            )
        })
        foreach ($p in $procs) {
            try {
                Stop-Process -Id ([int]$p.ProcessId) -Force -ErrorAction Stop
                Write-ExpLine ("stopped trial git pid=" + [int]$p.ProcessId)
            } catch { }
        }
    } catch { }
}

function Remove-TrialRootSafe([string]$root) {
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try {
            Get-ChildItem -LiteralPath $root -Force -Recurse -ErrorAction SilentlyContinue | ForEach-Object {
                try { $_.Attributes = "Normal" } catch { }
            }
            Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction Stop
            return $true
        } catch {
            if ($attempt -eq 1) { Stop-TrialGitProcesses $root }
            Start-Sleep -Milliseconds 600
        }
    }
    return $false
}

function Invoke-TrialMode {
    Write-ExpLine "Lite Gateway isolated Windows Desktop trial (temporary CODEX_HOME only)"
    $info = Get-TrialBlockers $GatewayPort
    if ($info.Blockers.Count -gt 0) {
        Write-ExpLine "BLOCKERS:"
        foreach ($b in $info.Blockers) { Write-ExpLine ("  - " + $b) }
        Write-ExpLine "TRIAL: BLOCKED (no files or processes changed)"
        return 1
    }
    $py = $info.Python
    $root = $TrialRoot
    if ([string]::IsNullOrWhiteSpace($root)) {
        $root = Join-Path $env:TEMP ("mpsc-022-trial-" + [Guid]::NewGuid().ToString("N").Substring(0, 12))
    }
    $root = [IO.Path]::GetFullPath($root)
    if (Test-Path -LiteralPath $root) {
        Write-ExpLine ("TRIAL: BLOCKED - trial root already exists: " + $root)
        return 1
    }
    New-Item -ItemType Directory -Path $root | Out-Null
    $realHashBefore = Get-RealConfigHashSafe
    $outLog = Join-Path $root "server.out.log"
    $errLog = Join-Path $root "server.err.log"
    $serverArgs = @("`"$experimentPy`"", "serve", "--root", "`"$root`"", "--gateway-port", [string]$GatewayPort)
    $proc = Start-Process -FilePath $py.Exe -ArgumentList $serverArgs -PassThru -WindowStyle Hidden -RedirectStandardOutput $outLog -RedirectStandardError $errLog
    $startTicks = ""
    try { $startTicks = [string]$proc.StartTime.ToUniversalTime().Ticks } catch { }
    $state = @{
        root = $root
        gatewayPid = [int]$proc.Id
        gatewayStartTicks = $startTicks
        gatewayPort = $GatewayPort
        realConfigHashBefore = $realHashBefore
        packageVersion = [string]$info.Package.Version
        startedAt = (Get-Date).ToString("o")
    }
    Write-TrialState $root $state
    try {
        $status = $null
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while ($sw.Elapsed.TotalSeconds -lt 20) {
            $status = Read-TrialStatus $root
            if ($status -and [bool]$status.ready) { break }
            if ($proc.HasExited) { break }
            Start-Sleep -Milliseconds 300
        }
        if (-not $status -or -not [bool]$status.ready) {
            Write-ExpLine "TRIAL: gateway did not become ready"
            if (Test-Path -LiteralPath $errLog) { Write-ExpLine ("stderr tail: " + ((Get-Content -LiteralPath $errLog -ErrorAction SilentlyContinue | Select-Object -Last 5) -join " | ")) }
            return 1
        }
        $state["trialMarker"] = [string]$status.trialMarker
        $state["instanceId"] = [string]$status.instanceId
        Write-TrialState $root $state
        $codexHome = [string]$status.codexHome
        $configPath = [string]$status.configPath
        $catalogPath = [string]$status.catalogPath
        $eventsPath = [string]$status.eventsPath
        Write-ExpLine ("temporary root: " + $root)
        Write-ExpLine ("temporary CODEX_HOME: " + $codexHome)
        Write-ExpLine ("temporary config: " + $configPath)
        Write-ExpLine ("temporary catalog: " + $catalogPath)
        Write-ExpLine ("gateway: " + [string]$status.gatewayUrl + " pid=" + [int]$proc.Id + " instance=" + [string]$status.instanceId)
        Write-ExpLine ("models: " + [string]$status.modelA + ", " + [string]$status.modelB + " (catalog only contains these two synthetic models)")
        Write-ExpLine ("package version: " + [string]$info.Package.Version + "  trial marker: " + [string]$status.trialMarker)
        Write-ExpLine ("events file (structural metadata only): " + $eventsPath)
        Write-ExpLine "Real ~/.codex config will not be modified. This script does not stop or take over existing Codex processes."
        Write-ExpLine "Manual steps after launch:"
        Write-ExpLine "  1. Send a non-sensitive message in a new conversation (for example: trial A 1) and confirm the reply shows OK A ..."
        Write-ExpLine "  2. In the same conversation select Trial Model B and send trial B 2; confirm it echoes the previous A marker."
        Write-ExpLine "  3. Select Trial Model A again and send trial A 3."
        Write-ExpLine "  4. Open a second conversation, select Trial Model B, send trial B 4, then return to the first conversation."
        $answer = Read-Host "Type START to launch isolated Codex with temporary CODEX_HOME, or Q to abort"
        if ($answer -ne "START") {
            Write-ExpLine "TRIAL: cancelled before launching Codex"
            return 0
        }
        $userData = Join-Path $root "user-data"
        New-Item -ItemType Directory -Path $userData -Force | Out-Null
        $exePath = Join-Path ([string]$info.Package.InstallLocation) "app\ChatGPT.exe"
        $launcher = Join-Path $root "launch-isolated-codex.cmd"
        $launcherText = @(
            "@echo off"
            ('set "CODEX_HOME={0}"' -f $codexHome)
            ('start "" /b "{0}" --user-data-dir="{1}"' -f $exePath, $userData)
        ) -join "`r`n"
        [IO.File]::WriteAllText($launcher, $launcherText + "`r`n", (New-Object System.Text.ASCIIEncoding))
        $state["userData"] = $userData
        Write-TrialState $root $state
        $envBefore = $env:CODEX_HOME
        try {
            $env:CODEX_HOME = $codexHome
            Invoke-CommandInDesktopPackage -PackageFamilyName ([string]$info.Package.PackageFamilyName) -AppId ([string]$info.Package.AppId) -Command (Join-Path $env:SystemRoot "System32\cmd.exe") -Args ('/d /s /c ""{0}""' -f $launcher) -PreventBreakaway
        } finally {
            $env:CODEX_HOME = $envBefore
        }
        $mainProc = $null
        $sw = [Diagnostics.Stopwatch]::StartNew()
        while ($sw.Elapsed.TotalSeconds -lt $PackageWaitSec) {
            $mains = @(Get-CodexMainProcesses)
            if ($mains.Count -gt 0) { $mainProc = $mains[0]; break }
            Start-Sleep -Milliseconds 500
        }
        if (-not $mainProc) {
            Write-ExpLine "TRIAL: no Codex main window appeared; gateway remains running for inspection"
            return 1
        }
        $state["desktopPid"] = [int]$mainProc.Id
        $state["desktopStartTicks"] = [string]$mainProc.StartTicks
        Write-TrialState $root $state
        Write-ExpLine ("desktop main pid=" + [int]$mainProc.Id + " startTicks=" + [string]$mainProc.StartTicks)
        $baselineNames = @("config.toml", "models.json", "mpsc-trial-marker.txt")
        $isolatedInUse = $false
        $guardSw = [Diagnostics.Stopwatch]::StartNew()
        while ($guardSw.Elapsed.TotalSeconds -lt 15) {
            $items = @(Get-ChildItem -LiteralPath $codexHome -Force -ErrorAction SilentlyContinue)
            if (@($items | Where-Object { $baselineNames -notcontains [string]$_.Name }).Count -gt 0) { $isolatedInUse = $true; break }
            Start-Sleep -Milliseconds 250
        }
        if (-not $isolatedInUse) {
            Write-ExpLine "TRIAL: temporary CODEX_HOME was not used by Codex; aborting trial"
            return 1
        }
        if ((Get-RealConfigHashSafe) -ne $realHashBefore) {
            Write-ExpLine "TRIAL: real config hash changed after launch; aborting trial"
            return 1
        }
        Write-ExpLine "Confirm the request reaches the gateway only after the desktop sends a message."
        $ev1 = Wait-TrialEvent $eventsPath 0 { param($e) [string]$e.endpoint -eq "A" -and [string]$e.model -eq "model-a" -and [bool]$e.path_match -and [bool]$e.auth_match } $EventTimeoutSec "round 1 model-a"
        if (-not $ev1) { return 1 }
        Show-TrialEvent $ev1
        $after1 = @(Get-TrialEventList $eventsPath).Count
        Write-ExpLine "Check the Codex window displays the complete OK A response including its marker before continuing."
        [void](Read-Host "Press Enter after verifying round 1 display")
        $ev2 = Wait-TrialEvent $eventsPath $after1 { param($e) [string]$e.endpoint -eq "B" -and [string]$e.model -eq "model-b" -and [bool]$e.path_match -and [bool]$e.auth_match -and [bool]$e.history_marker_present -and [string]$e.history_marker_endpoint -eq "A" } $EventTimeoutSec "round 2 model-b with A history"
        if (-not $ev2) { return 1 }
        Show-TrialEvent $ev2
        $after2 = @(Get-TrialEventList $eventsPath).Count
        [void](Read-Host "Press Enter after verifying round 2 display and history echo")
        $ev3 = Wait-TrialEvent $eventsPath $after2 { param($e) [string]$e.endpoint -eq "A" -and [string]$e.model -eq "model-a" -and [bool]$e.path_match -and [bool]$e.auth_match -and [bool]$e.history_marker_present -and [string]$e.history_marker_endpoint -eq "B" } $EventTimeoutSec "round 3 model-a with B history"
        if (-not $ev3) { return 1 }
        Show-TrialEvent $ev3
        $after3 = @(Get-TrialEventList $eventsPath).Count
        [void](Read-Host "Press Enter after verifying round 3 display")
        $ev4 = Wait-TrialEvent $eventsPath $after3 { param($e) [string]$e.endpoint -eq "B" -and [string]$e.model -eq "model-b" -and [bool]$e.path_match -and [bool]$e.auth_match } $EventTimeoutSec "independent conversation model-b"
        if (-not $ev4) { return 1 }
        Show-TrialEvent $ev4
        $mainsNow = @(Get-CodexMainProcesses)
        $sameIdentity = ($mainsNow.Count -gt 0 -and [int]$mainsNow[0].Id -eq [int]$mainProc.Id -and [string]$mainsNow[0].StartTicks -eq [string]$mainProc.StartTicks)
        Write-ExpLine ("desktop main identity continuous: " + $sameIdentity)
        $result = @{
            gatewayPid = [int]$proc.Id
            gatewayInstance = [string]$status.instanceId
            desktopPid = [int]$mainProc.Id
            desktopStartTicks = [string]$mainProc.StartTicks
            desktopIdentitySame = [bool]$sameIdentity
            packageVersion = [string]$info.Package.Version
            trialMarker = [string]$status.trialMarker
            realConfigUnchanged = ($realHashBefore -eq (Get-RealConfigHashSafe))
            rounds = @(
                @{ round = 1; endpoint = [string]$ev1.endpoint; model = [string]$ev1.model; marker = [string]$ev1.marker },
                @{ round = 2; endpoint = [string]$ev2.endpoint; model = [string]$ev2.model; marker = [string]$ev2.marker; historyFrom = [string]$ev2.history_marker_endpoint },
                @{ round = 3; endpoint = [string]$ev3.endpoint; model = [string]$ev3.model; marker = [string]$ev3.marker; historyFrom = [string]$ev3.history_marker_endpoint },
                @{ round = 4; endpoint = [string]$ev4.endpoint; model = [string]$ev4.model; marker = [string]$ev4.marker; historyFrom = [string]$ev4.history_marker_endpoint }
            )
        }
        [IO.File]::WriteAllText((Join-Path $root "trial-result.json"), ($result | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
        Write-ExpLine ("TRIAL RESULT: " + ($result | ConvertTo-Json -Depth 6 -Compress))
        Write-ExpLine "Close the isolated Codex window manually when finished; this script does not stop it."
        return 0
    } finally {
        Stop-OwnGateway $root
        if (-not $Keep) {
            if ($state -and ($state.desktopPid -eq $null) -and (-not (Test-Path -LiteralPath (Join-Path $root "trial-result.json")))) {
                Stop-TrialGitProcesses $root
                if (-not (Remove-TrialRootSafe $root)) { Write-ExpLine ("TRIAL: could not remove temp root: " + $root) }
            } else {
                Write-ExpLine ("TRIAL root kept for review (use -Mode Restore -TrialRoot): " + $root)
            }
        } else {
            Write-ExpLine ("TRIAL root kept: " + $root)
        }
    }
}

function Invoke-RestoreMode {
    $root = $TrialRoot
    if ([string]::IsNullOrWhiteSpace($root)) {
        $candidates = @(Get-ChildItem -LiteralPath $env:TEMP -Directory -Filter "mpsc-022-trial-*" -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending)
        if ($candidates.Count -gt 0) { $root = $candidates[0].FullName }
    }
    if ([string]::IsNullOrWhiteSpace($root) -or -not (Test-Path -LiteralPath $root)) {
        Write-ExpLine "RESTORE: no trial root found (pass -TrialRoot)"
        return 1
    }
    $root = [IO.Path]::GetFullPath($root)
    Stop-OwnGateway $root
    $statePath = Join-Path $root "trial-powershell-state.json"
    $hashOk = $true
    if (Test-Path -LiteralPath $statePath) {
        try {
            $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
            if ([string]$state.realConfigHashBefore) {
                $nowHash = Get-RealConfigHashSafe
                $hashOk = ([string]$state.realConfigHashBefore -eq $nowHash)
            }
        } catch { }
    }
    Write-ExpLine ("real config hash unchanged: " + $hashOk)
    if (-not $hashOk) {
        Write-ExpLine "RESTORE: real config hash differs from trial start; trial never modified it - inspect manually"
        return 1
    }
    if ($Keep) {
        Write-ExpLine ("RESTORE: gateway stopped; temp root kept: " + $root)
        return 0
    }
    Stop-TrialGitProcesses $root
    if (Remove-TrialRootSafe $root) {
        Write-ExpLine ("RESTORE: gateway stopped and temp root removed: " + $root)
        return 0
    }
    Write-ExpLine ("RESTORE: could not remove temp root: " + $root)
    return 1
}

$code = 1
try {
    switch ($Mode) {
        "Check" { $code = Invoke-CheckMode }
        "SelfTest" { $code = Invoke-SelfTestMode }
        "Trial" { $code = Invoke-TrialMode }
        "Restore" { $code = Invoke-RestoreMode }
    }
} catch {
    Write-ExpLine ("ERROR: " + $_.Exception.Message)
    $code = 1
}
exit $code
