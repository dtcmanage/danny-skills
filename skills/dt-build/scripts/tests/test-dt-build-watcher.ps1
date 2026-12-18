param()

Set-StrictMode -Version Latest
. (Join-Path $PSScriptRoot '../../../../scripts/lib/runtime-test-admission.ps1')
Enter-RuntimeTestSuite
$ErrorActionPreference = 'Stop'
$env:DT_BUILD_HEADLESS = '1'
$script:passed = 0

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw "ASSERT_FAIL: $Message" }
    $script:passed++
}

function Write-Utf8 {
    param([string]$Path, [string]$Content)
    $parent = Split-Path -Parent $Path
    if ($parent) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Content, [System.Text.UTF8Encoding]::new($false))
}

$scriptDir = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
$repoRoot = (Resolve-Path (Join-Path $scriptDir '..\..\..')).Path
$dtJob = Join-Path $scriptDir 'dt-job.ps1'
$watcher = Join-Path $scriptDir 'dt-build-watcher.ps1'
$templatePath = Join-Path $repoRoot 'skills\dt-pipeline\templates\build-state-template.md'
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("dt-watcher-tests-{0}" -f ([guid]::NewGuid().ToString('N')))
New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null
# Off Windows: 'ping.exe' and 'cmd.exe' stand-ins on PATH (ping -n N waits N seconds; cmd /c runs through sh),
# and Start-Process -WindowStyle (Windows-only) is splatted, so the fixtures below run unchanged.
$HiddenWindow = if ($IsWindows) { @{ WindowStyle = 'Hidden' } } else { @{} }
$HiddenWindowText = if ($IsWindows) { ' -WindowStyle Hidden' } else { '' }
# Windows reports exact process start times; Linux derives them from boot time plus clock ticks, so two reads
# differ by under a millisecond (dt-job's Test-DtJobProcessIdentity allows 100 ms there).
function Test-SameStart([DateTime]$A, [DateTime]$B) { if ($IsWindows) { return $A.Ticks -eq $B.Ticks }; return [Math]::Abs($A.Ticks - $B.Ticks) -le [TimeSpan]::FromMilliseconds(100).Ticks }
if (-not $IsWindows) {
    $exeShimDir = Join-Path $tempRoot 'exe-shims'
    New-Item -ItemType Directory -Path $exeShimDir -Force | Out-Null
    [IO.File]::WriteAllText((Join-Path $exeShimDir 'ping.exe'), "#!/bin/sh`nn=4`nwhile [ `$# -gt 0 ]; do [ `"`$1`" = -n ] && { n=`$2; shift; }; shift; done`nexec sleep `"`$n`"`n")
    [IO.File]::WriteAllText((Join-Path $exeShimDir 'cmd.exe'), "#!/bin/sh`n[ `"`$1`" = /c ] && shift`nexec /bin/sh -c `"`$*`"`n")
    & chmod +x (Join-Path $exeShimDir 'ping.exe') (Join-Path $exeShimDir 'cmd.exe')
    $env:PATH = $exeShimDir + [IO.Path]::PathSeparator + $env:PATH
}

$savedEnv = @{}
foreach ($name in @('DT_BUILD_STATE_DIR', 'DT_MODEL_ROUTER_STATE', 'DT_MODEL_ROUTER_ALERT_TRANSPORT', 'DT_BUILD_COORDINATOR_LAUNCHER', 'DT_BUILD_VENDOR_LIMITS_SCRIPT', 'DT_BUILD_WATCHER_NOW_UTC', 'DT_BUILD_COORDINATOR_ID', 'DT_TEST_DM_LOG', 'DT_TEST_LAUNCH_LOG', 'DT_TEST_DEAD_PID', 'DT_TEST_BLOCKED', 'DT_TEST_RESET_CLAUDE', 'DT_TEST_RESET_CODEX', 'DT_TEST_DTJOB', 'DT_TEST_LIVE_CHILD', 'DT_TEST_LAUNCH_SLEEP_MS', 'DT_TEST_LAUNCH_FAIL', 'DT_TEST_DM_FAIL', 'DT_BUILD_COORDINATOR_LOCK_HELD', 'DT_JOB_ID', 'DT_TEST_TREE_FAIL', 'DT_TEST_KILLABLE', 'DT_TEST_KILL_LOG', 'CLAUDE_CONFIG_DIR', 'CODEX_HOME')) {
    $savedEnv[$name] = [System.Environment]::GetEnvironmentVariable($name)
}

# Isolation: temp registry, temp router state, fake alert transport, fake launcher, fake vendor limits,
# and empty transcript roots so a coordinator's context lookup never reads a real session.
$env:DT_MODEL_ROUTER_STATE = Join-Path $tempRoot 'router-state'
$env:CLAUDE_CONFIG_DIR = Join-Path $tempRoot 'claude-config'
$env:CODEX_HOME = Join-Path $tempRoot 'codex-home'
$env:DT_TEST_DM_LOG = Join-Path $tempRoot 'dms.jsonl'
$env:DT_TEST_LAUNCH_LOG = Join-Path $tempRoot 'launches-fake.jsonl'
$fakeTransport = Join-Path $tempRoot 'fake-alert-transport.ps1'
Write-Utf8 -Path $fakeTransport -Content @'
param($request)
if ($env:DT_TEST_DM_FAIL) { throw 'fake transport down' }
if ($request['kind'] -eq 'secret') { return 'fake-secret' }
if ([string]$request['uri'] -like '*/oauth2/applications/@me') { return [pscustomobject]@{ owner = [pscustomobject]@{ id = '1' } } }
if ([string]$request['uri'] -like '*/messages') {
    $content = ([string]$request['body'] | ConvertFrom-Json).content
    [System.IO.File]::AppendAllText($env:DT_TEST_DM_LOG, (([ordered]@{ content = $content } | ConvertTo-Json -Compress) + "`n"))
}
return [pscustomobject]@{ id = 'fake' }
'@
$env:DT_MODEL_ROUTER_ALERT_TRANSPORT = $fakeTransport
$fakeLauncher = Join-Path $tempRoot 'fake-launcher.ps1'
Write-Utf8 -Path $fakeLauncher -Content @'
param([Alias('Host')][string]$CoordinatorHost, [string]$RunId, [string]$RunFolder, [string]$BuildStatePath, [string]$CoordinatorId)
$HiddenWindow = if ($IsWindows) { @{ WindowStyle = 'Hidden' } } else { @{} }; $HiddenWindowText = if ($IsWindows) { ' -WindowStyle Hidden' } else { '' }
# Same order as the default launcher: lease first (a refusal starts nothing), then the child, then its pid.
[System.IO.File]::WriteAllText((Join-Path $RunFolder 'fake-launcher-started'), $CoordinatorId)
if ($env:DT_TEST_LAUNCH_SLEEP_MS) { Start-Sleep -Milliseconds ([int]$env:DT_TEST_LAUNCH_SLEEP_MS) }
& pwsh -NoProfile -File $env:DT_TEST_DTJOB lease -RunFolder $RunFolder -Action acquire -CoordinatorId $CoordinatorId -Host $CoordinatorHost -LaunchedBy watcher -TtlSec 600 -Json *> $null
if ($LASTEXITCODE -ne 0) { exit 3 }
if ($env:DT_TEST_TREE_FAIL) {
    # The child starts a grandchild (standing in for claude/codex), then recording the child's pid fails;
    # the failure path below is the default launcher's.
    $childPid = $null
    $grandFile = "$($env:DT_TEST_TREE_FAIL).grand"
    try {
        $childScript = "`$g = Start-Process -FilePath 'ping.exe' -ArgumentList '-n','90','127.0.0.1'$HiddenWindowText -PassThru; [System.IO.File]::WriteAllText('$grandFile', [string]`$g.Id); Start-Sleep -Seconds 90"
        $childPid = (Start-Process -FilePath 'pwsh' -ArgumentList '-NoProfile', '-Command', $childScript @HiddenWindow -PassThru).Id
        $deadline = [DateTime]::UtcNow.AddSeconds(30)
        while (-not (Test-Path -LiteralPath $grandFile) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 100 }
        $grandPid = [int](Get-Content -Raw -LiteralPath $grandFile)
        [System.IO.File]::WriteAllText($env:DT_TEST_TREE_FAIL, ([ordered]@{ child = $childPid; grandchild = $grandPid } | ConvertTo-Json -Compress))
        throw 'DT_BUILD_LEASE_FAILED: fake pid record failure'
    }
    catch {
        if ($childPid) { try { [System.Diagnostics.Process]::GetProcessById($childPid).Kill($true) } catch { } }
        & pwsh -NoProfile -File $env:DT_TEST_DTJOB lease -RunFolder $RunFolder -Action release -CoordinatorId $CoordinatorId -Json *> $null
        exit 1
    }
}
if ($env:DT_TEST_CAPACITY) {
    & pwsh -NoProfile -File $env:DT_TEST_DTJOB lease -RunFolder $RunFolder -Action release -CoordinatorId $CoordinatorId -Json *> $null
    Write-Output 'Selected model is at capacity'
    exit 1
}
if ($env:DT_TEST_LAUNCH_FAIL) {
    & pwsh -NoProfile -File $env:DT_TEST_DTJOB lease -RunFolder $RunFolder -Action release -CoordinatorId $CoordinatorId -Json *> $null
    exit 1
}
# Like the default launcher off Windows, detach the child's streams: an inherited stdout pipe would hold
# the watcher's captured launcher call open for the child's whole life.
$Detach = if ($IsWindows) { @{} } else { @{ RedirectStandardOutput = '/dev/null'; RedirectStandardError = (Join-Path $RunFolder "fake-child-$CoordinatorId.stderr") } }
$child = Start-Process -FilePath 'ping.exe' -ArgumentList '-n', '90', '127.0.0.1' @HiddenWindow @Detach -PassThru
& pwsh -NoProfile -File $env:DT_TEST_DTJOB lease -RunFolder $RunFolder -Action renew -CoordinatorId $CoordinatorId -Pid $child.Id -Json *> $null
# The fake coordinator never consumes its trigger; unless told to stay up, it crashes right after launch.
if (-not $env:DT_TEST_LIVE_CHILD) { Stop-Process -Id $child.Id -Force; $child.WaitForExit() }
[System.IO.File]::AppendAllText($env:DT_TEST_LAUNCH_LOG, (([ordered]@{ run_id = $RunId; host = $CoordinatorHost; coordinator_id = $CoordinatorId; build_state_path = $BuildStatePath; pid = $child.Id } | ConvertTo-Json -Compress) + "`n"))
'@
$env:DT_TEST_DTJOB = $dtJob
$env:DT_BUILD_COORDINATOR_LAUNCHER = $fakeLauncher
$fakeLimits = Join-Path $tempRoot 'fake-vendor-limits.ps1'
Write-Utf8 -Path $fakeLimits -Content @'
param([string]$Vendor, [switch]$Json)
$blocked = @(([string]$env:DT_TEST_BLOCKED) -split ',' | Where-Object { $_ }) -contains $Vendor
$reset = if ($Vendor -eq 'claude') { $env:DT_TEST_RESET_CLAUDE } else { $env:DT_TEST_RESET_CODEX }
[ordered]@{ vendor = $Vendor; blocked = $blocked; reason = $null; used_percent = $(if ($blocked) { 99 } else { 10 }); resets_at_utc = $reset } | ConvertTo-Json -Compress
'@
$env:DT_BUILD_VENDOR_LIMITS_SCRIPT = $fakeLimits
$env:DT_TEST_BLOCKED = ''
# Cases here were written against 40k/70k context margins; pin them.
$env:DT_BUILD_CTX_SOFT_MARGIN = '40000'; $env:DT_BUILD_CTX_HARD_MARGIN = '70000'
$deadProcess = Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', 'exit 0' @HiddenWindow -PassThru -Wait
$env:DT_TEST_DEAD_PID = [string]$deadProcess.Id
# Operator fixtures need a standalone caller; restore both identities in teardown.
Remove-Item Env:DT_BUILD_COORDINATOR_ID, Env:DT_JOB_ID -ErrorAction SilentlyContinue
Remove-Item Env:DT_BUILD_WATCHER_NOW_UTC -ErrorAction SilentlyContinue

function Use-Scenario {
    # Each scenario gets its own registry so watcher ticks only see that scenario's runs.
    param([string]$Name)
    $env:DT_BUILD_STATE_DIR = Join-Path $tempRoot "state-$Name"
    Remove-Item Env:DT_BUILD_WATCHER_NOW_UTC -ErrorAction SilentlyContinue
}

function Invoke-DtJob {
    param([string[]]$Arguments)
    $raw = & pwsh -NoProfile -File $dtJob @Arguments -Json
    if ($LASTEXITCODE -ne 0) { throw "dt-job $($Arguments -join ' ') exited $LASTEXITCODE" }
    return (($raw -join "`n") | ConvertFrom-Json)
}

function Invoke-DtJobExpectFail {
    param([string[]]$Arguments)
    $raw = & pwsh -NoProfile -File $dtJob @Arguments -Json 2>&1
    $text = ($raw | ForEach-Object { [string]$_ }) -join "`n"
    # pwsh's error view wraps the message at the console width (80 columns off a terminal on Linux) and
    # prefixes each continuation with "| "; flatten it so a phrase split across lines still matches.
    $flat = (($text -replace '\x1b\[[0-9;]*m', '') -replace '\s*\n\s*(?:\|\s*)?', ' ')
    return [pscustomobject]@{ exit = $LASTEXITCODE; text = $flat; raw = $text }
}

function New-BuildState {
    param([string]$Path, [string]$RunStatus = 'runnable', [int]$Cursor = 0)
    $text = (Get-Content -Raw -LiteralPath $templatePath).Replace('__RUN_STATUS__', $RunStatus).Replace('__LAST_CONSUMED_EVENT_SEQ__', [string]$Cursor).Replace('__UPDATED_UTC__', '2026-10-10T00:00:00Z')
    Write-Utf8 -Path $Path -Content $text
}

function Write-Lease {
    param([string]$RunFolder, [string]$LaunchedBy = 'watcher', [int]$LeasePid = [int]$env:DT_TEST_DEAD_PID, [string]$PidStartUtc = $null, [DateTime]$ExpiresUtc = [DateTime]::UtcNow.AddMinutes(-5), [string]$CoordinatorId = 'old-coordinator')
    $lease = [ordered]@{ coordinator_id = $CoordinatorId; host = 'claude'; session_id = $null; pid = $LeasePid; pid_start_utc = $(if ($PidStartUtc) { $PidStartUtc } else { $null }); launched_by = $LaunchedBy; ttl_sec = 600; acquired_utc = $ExpiresUtc.AddMinutes(-10).ToString('o'); expires_utc = $ExpiresUtc.ToString('o'); released_utc = $null }
    Write-Utf8 -Path (Join-Path $RunFolder 'coordinator.lease') -Content ($lease | ConvertTo-Json)
}

function New-Run {
    param([string]$Name, [string]$PinnedHost = 'claude', [switch]$Unmanaged, [string]$LaunchedBy = 'watcher', [int]$Cursor = 0, [switch]$NoLease, [Nullable[DateTime]]$ExpiresUtc = $null)
    $rf = Join-Path $tempRoot "runs/$Name"
    New-Item -ItemType Directory -Path $rf -Force | Out-Null
    $bs = Join-Path $tempRoot "planning/$Name/_build-state.md"
    New-BuildState -Path $bs -Cursor $Cursor
    $registerArgs = @('register-run', '-RunFolder', $rf, '-BuildStatePath', $bs, '-RunId', $Name, '-PinnedHost', $PinnedHost)
    if (-not $Unmanaged) { $registerArgs += '-Managed' }
    Invoke-DtJob $registerArgs | Out-Null
    if (-not $NoLease) {
        if ($null -ne $ExpiresUtc) { Write-Lease -RunFolder $rf -LaunchedBy $LaunchedBy -ExpiresUtc $ExpiresUtc } else { Write-Lease -RunFolder $rf -LaunchedBy $LaunchedBy }
    }
    return [pscustomobject]@{ run_id = $Name; folder = $rf; state = $bs }
}

function Invoke-Tick {
    param([DateTime]$NowUtc)
    if ($PSBoundParameters.ContainsKey('NowUtc')) { $env:DT_BUILD_WATCHER_NOW_UTC = $NowUtc.ToString('o') } else { Remove-Item Env:DT_BUILD_WATCHER_NOW_UTC -ErrorAction SilentlyContinue }
    $raw = & pwsh -NoProfile -File $watcher
    $code = $LASTEXITCODE
    Remove-Item Env:DT_BUILD_WATCHER_NOW_UTC -ErrorAction SilentlyContinue
    $results = @($raw | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json })
    if ($code -ne 0) { throw "watcher exited $code : $($raw -join ' | ')" }
    return $results
}

function Get-LaunchCount {
    param([string]$RunId)
    if (-not (Test-Path -LiteralPath $env:DT_TEST_LAUNCH_LOG)) { return 0 }
    return @(Get-Content -LiteralPath $env:DT_TEST_LAUNCH_LOG | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.run_id -eq $RunId }).Count
}

function Get-Launches {
    param([string]$RunId)
    if (-not (Test-Path -LiteralPath $env:DT_TEST_LAUNCH_LOG)) { return @() }
    return @(Get-Content -LiteralPath $env:DT_TEST_LAUNCH_LOG | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.run_id -eq $RunId })
}

function Get-DmCount {
    param([string]$RunId)
    if (-not (Test-Path -LiteralPath $env:DT_TEST_DM_LOG)) { return 0 }
    return @(Get-Content -LiteralPath $env:DT_TEST_DM_LOG | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { ([string]$_.content).Contains("run $RunId ") -or ([string]$_.content).Contains("Build $RunId ") }).Count
}

function Get-RunState {
    param([string]$Path)
    $text = Get-Content -Raw -LiteralPath $Path
    $status = if ($text -match '(?m)^run_status:\s*(\S+)') { $Matches[1] } else { $null }
    $cursor = if ($text -match '(?m)^last_consumed_event_seq:\s*(\d+)') { [int]$Matches[1] } else { $null }
    return [pscustomobject]@{ run_status = $status; cursor = $cursor }
}

function Get-LaunchRecords {
    param([string]$RunFolder)
    $path = Join-Path $RunFolder 'launches.jsonl'
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    return @(Get-Content -LiteralPath $path | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json })
}

function Get-JobRecord {
    param([string]$RunFolder, [string]$JobId)
    return (Get-Content -Raw -LiteralPath (Join-Path $RunFolder "jobs/$JobId.json") | ConvertFrom-Json)
}

function Seed-RotationHistory {
    # Existing JSONL format, including watcher rotations that did not carry requested_by/cursor.
    param($Run, [int]$Count, [DateTime]$NowUtc, [string]$ProgressType = 'completed')
    $events = [System.Collections.Generic.List[object]]::new()
    $launches = [System.Collections.Generic.List[object]]::new()
    $seq = 1
    $events.Add([ordered]@{ seq = $seq; job_id = 'run'; ts_utc = $NowUtc.AddMinutes(-59).ToString('o'); type = 'continuation_requested'; status = 'runnable'; reason = 'managed_start' })
    for ($i = 0; $i -lt $Count; $i++) {
        $at = $NowUtc.AddMinutes(-58 + $i * (55.0 / $Count))
        $trigger = $seq
        $launches.Add([ordered]@{ type = 'launch'; trigger_seq = $trigger; host = 'codex'; attempt = 1; launched_utc = $at.ToString('o'); pid = $null; coordinator_id = "healthy-$i"; launcher_exit = 0 })
        $seq++
        $events.Add([ordered]@{ seq = $seq; job_id = "j-$i"; ts_utc = $at.AddSeconds(10).ToString('o'); type = $ProgressType; status = $(if ($ProgressType -eq 'completed') { 'succeeded' } else { 'running' }) })
        $seq++
        $event = [ordered]@{ seq = $seq; job_id = 'run'; ts_utc = $at.AddSeconds(20).ToString('o'); type = 'continuation_requested'; status = 'runnable'; reason = $(if ($i % 2) { 'managed_start' } else { 'context_rotation' }) }
        if ($i % 2) { $event.requested_by = "healthy-$i"; $event.consumed_event_seq = $seq - 1 }
        $events.Add($event)
    }
    Write-Utf8 (Join-Path $Run.folder 'launches.jsonl') ((($launches | ForEach-Object { $_ | ConvertTo-Json -Compress }) -join "`n") + "`n")
    Write-Utf8 (Join-Path $Run.folder 'jobs/events.jsonl') ((($events | ForEach-Object { $_ | ConvertTo-Json -Compress }) -join "`n") + "`n")
    New-BuildState -Path $Run.state -Cursor ($seq - 1)
}

function Wait-JobRunning {
    param([string]$RunFolder, [string]$JobId, [int]$TimeoutSec = 60)
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
    while ([DateTime]::UtcNow -lt $deadline) {
        $r = Get-JobRecord -RunFolder $RunFolder -JobId $JobId
        if ($r.status -eq 'running' -and $r.pid) { return $r }
        Start-Sleep -Milliseconds 250
    }
    throw "TIMEOUT waiting for $JobId to run"
}

function Stop-Job {
    param([string]$RunFolder, [string]$JobId)
    Invoke-DtJob @('cancel', '-RunFolder', $RunFolder, '-JobId', $JobId) | Out-Null
}

function New-CodexRollout {
    # A Codex rollout whose last token_count reports the final input size.
    param([string]$Path, [long[]]$Inputs)
    $lines = @(([ordered]@{ timestamp = [DateTime]::UtcNow.ToString('o'); type = 'session_meta'; payload = [ordered]@{ id = [guid]::NewGuid().ToString(); cwd = 'C:\fixture'; cli_version = '0.0.0' } } | ConvertTo-Json -Compress -Depth 6))
    foreach ($n in $Inputs) {
        $lines += ([ordered]@{ timestamp = [DateTime]::UtcNow.ToString('o'); type = 'event_msg'; payload = [ordered]@{ type = 'token_count'; info = [ordered]@{ total_token_usage = [ordered]@{ input_tokens = $n * 3 }; last_token_usage = [ordered]@{ input_tokens = $n; cached_input_tokens = 1000; output_tokens = 50 } } } } | ConvertTo-Json -Compress -Depth 6)
    }
    Write-Utf8 -Path $Path -Content (($lines -join "`n") + "`n")
}

function Start-RotationFixture {
    # A managed Codex run whose watcher-launched coordinator (a pwsh child with a ping grandchild standing in
    # for codex) is past its hard limit, with an unconsumed event so a free run would relaunch at once.
    param([string]$Name)
    $run = New-Run -Name $Name -PinnedHost 'codex' -NoLease
    $grandFile = Join-Path $tempRoot "$Name.grand"
    $childScript = "`$g = Start-Process -FilePath 'ping.exe' -ArgumentList '-n','120','127.0.0.1'$HiddenWindowText -PassThru; [System.IO.File]::WriteAllText('$grandFile', [string]`$g.Id); Start-Sleep -Seconds 120"
    $coordinatorId = "mc-$Name"
    # Like the real launcher, the coordinator tree carries its tag in the environment (Linux finds re-parented survivors by it).
    $env:DT_BUILD_COORDINATOR_ID = $coordinatorId
    try { $child = Start-Process -FilePath 'pwsh' -ArgumentList '-NoProfile', '-Command', $childScript @HiddenWindow -PassThru }
    finally { Remove-Item Env:DT_BUILD_COORDINATOR_ID -ErrorAction SilentlyContinue }
    $deadline = [DateTime]::UtcNow.AddSeconds(30)
    while (-not (Test-Path -LiteralPath $grandFile) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 100 }
    $grand = [int](Get-Content -Raw -LiteralPath $grandFile)
    $script:spawned += @($child.Id, $grand)
    $childStart = (Get-Process -Id $child.Id).StartTime.ToUniversalTime().ToString('o')
    $lease = [ordered]@{ coordinator_id = $coordinatorId; host = 'codex'; session_id = $null; pid = $child.Id; pid_start_utc = $childStart; launched_by = 'watcher'; ttl_sec = 600; acquired_utc = [DateTime]::UtcNow.AddMinutes(-1).ToString('o'); expires_utc = [DateTime]::UtcNow.AddMinutes(9).ToString('o'); released_utc = $null }
    Write-Utf8 -Path (Join-Path $run.folder 'coordinator.lease') -Content ($lease | ConvertTo-Json)
    $rollout = Join-Path $tempRoot "$Name-rollout.jsonl"
    New-CodexRollout -Path $rollout -Inputs @(50000, 130000)
    $baseline = [ordered]@{ coordinators = [ordered]@{ $coordinatorId = [ordered]@{ coordinator_id = $coordinatorId; host = 'codex'; transcript_path = $rollout; session_id = $null; transcript_source = 'explicit'; baseline_tokens = 50000; marked_utc = [DateTime]::UtcNow.ToString('o') } } }
    Write-Utf8 -Path (Join-Path $run.folder 'context-baseline.json') -Content ($baseline | ConvertTo-Json -Depth 6)
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    return [pscustomobject]@{ run_id = $Name; folder = $run.folder; coordinator_id = $coordinatorId; child = $child.Id; grandchild = $grand }
}

function ConvertTo-TestUtc {
    param($Value)
    if ($Value -is [DateTime]) { return $Value.ToUniversalTime() }
    return [DateTime]::Parse([string]$Value, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
}

function Test-Alive {
    param([int]$ProcessId)
    return ($null -ne (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue))
}

function Invoke-StubbedRun {
    # One watcher tick for one run, in a process whose watcher functions $Stubs replaces.
    param([string]$RunFolder, [string]$Stubs)
    $raw = & pwsh -NoProfile -Command ". '$watcher'; $Stubs; Invoke-WatcherRun -Entry (Get-DtJobRegistryEntry -RunFolder '$RunFolder') | ConvertTo-Json -Compress -Depth 6"
    if ($LASTEXITCODE -ne 0) { throw "stubbed watcher run exited $LASTEXITCODE : $($raw -join ' | ')" }
    return (@($raw | Where-Object { $_ })[-1] | ConvertFrom-Json)
}

$exitCode = 0
$background = $null
$script:spawned = @()
try {
    & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'test-watcher-guard-override.ps1')
    Assert-True ($LASTEXITCODE -eq 0) 'shared host grants and real refusal watcher regressions pass'
    # ---- wait: -Any, -All, timeout, compact text lines.
    Use-Scenario 'wait'
    $rf = Join-Path $tempRoot 'runs/wait'
    New-Item -ItemType Directory -Path $rf -Force | Out-Null
    $a = Invoke-DtJob @('start', '-RunFolder', $rf, '-Command', 'Start-Sleep 1; ''a''')
    $b = Invoke-DtJob @('start', '-RunFolder', $rf, '-Command', 'Start-Sleep 8; ''b''')
    $any = Invoke-DtJob @('wait', '-RunFolder', $rf, '-JobId', "$($a.job_id),$($b.job_id)", '-Any', '-TimeoutSec', '60')
    Assert-True ($any.result -eq 'finished') "wait -Any finished (got $($any.result))"
    Assert-True (@($any.jobs).Count -eq 1 -and $any.jobs[0].job_id -eq $a.job_id -and $any.jobs[0].status -eq 'succeeded' -and $any.jobs[0].exit_code -eq 0) 'wait -Any returns the first finished job with status and exit code'
    Assert-True ((Test-Path -LiteralPath $any.jobs[0].evidence) -and (@($any.still_running) -contains $b.job_id)) 'wait -Any names evidence and the still-running job'
    $all = Invoke-DtJob @('wait', '-RunFolder', $rf, '-JobId', "$($a.job_id),$($b.job_id)", '-All', '-TimeoutSec', '60')
    Assert-True ($all.result -eq 'finished' -and @($all.jobs).Count -eq 2 -and @($all.still_running).Count -eq 0) 'wait -All returns both jobs'
    $text = @(& pwsh -NoProfile -File $dtJob wait -RunFolder $rf -JobId "$($a.job_id),$($b.job_id)" -All -TimeoutSec 10)
    Assert-True ($text.Count -eq 2 -and $text[0] -match "^$($a.job_id) succeeded exit=0 evidence=\S" -and @($text | Where-Object { $_.Length -gt 400 }).Count -eq 0) 'text wait prints one compact line per finished job'
    $c = Invoke-DtJob @('start', '-RunFolder', $rf, '-Command', 'Start-Sleep 30')
    $started = [DateTime]::UtcNow
    $timeout = Invoke-DtJob @('wait', '-RunFolder', $rf, '-JobId', $c.job_id, '-Any', '-TimeoutSec', '2')
    Assert-True ($timeout.result -eq 'wait_timeout' -and @($timeout.still_running) -contains $c.job_id -and @($timeout.jobs).Count -eq 0) 'wait times out with the still-running ids'
    Assert-True (([DateTime]::UtcNow - $started).TotalSeconds -lt 15) 'wait timeout returns promptly'
    $text = @(& pwsh -NoProfile -File $dtJob wait -RunFolder $rf -JobId $c.job_id -Any -TimeoutSec 1)
    Assert-True ($text[-1] -eq "wait_timeout still_running=$($c.job_id)") 'text wait timeout line names the running ids'
    Stop-Job -RunFolder $rf -JobId $c.job_id
    $bad = Invoke-DtJobExpectFail @('wait', '-RunFolder', $rf, '-JobId', "$($a.job_id),$($b.job_id)", '-TimeoutSec', '5')
    Assert-True ($bad.exit -ne 0 -and $bad.text -match 'exactly one of -Any or -All') 'wait on several jobs requires -Any or -All'
    $single = Invoke-DtJob @('wait', '-RunFolder', $rf, '-JobId', $a.job_id, '-TimeoutSec', '5')
    Assert-True ($single.result -eq 'finished') 'wait on one job needs neither -Any nor -All'

    # ---- lease: acquire conflict, renew, release, renewal by other verbs.
    Use-Scenario 'lease'
    $rf = Join-Path $tempRoot 'runs/lease'
    New-Item -ItemType Directory -Path $rf -Force | Out-Null
    $leaseA = Invoke-DtJob @('lease', '-RunFolder', $rf, '-Action', 'acquire', '-CoordinatorId', 'coord-a', '-Host', 'claude', '-SessionId', 's-1', '-LaunchedBy', 'interactive')
    Assert-True ($leaseA.coordinator_id -eq 'coord-a' -and $leaseA.host -eq 'claude' -and $leaseA.session_id -eq 's-1' -and $leaseA.launched_by -eq 'interactive' -and $null -eq $leaseA.pid) 'lease acquire records holder fields'
    $onDisk = Get-Content -Raw -LiteralPath (Join-Path $rf 'coordinator.lease') | ConvertFrom-Json
    $ttl = ($onDisk.expires_utc - $onDisk.acquired_utc).TotalSeconds
    Assert-True ([Math]::Round($ttl) -eq 600) "default lease TTL is 600 s (got $ttl)"
    $conflict = Invoke-DtJobExpectFail @('lease', '-RunFolder', $rf, '-Action', 'acquire', '-CoordinatorId', 'coord-b')
    Assert-True ($conflict.exit -ne 0 -and $conflict.text -match 'DT_JOB_LEASE_HELD') 'acquire fails while a different unexpired holder exists'
    $notHolder = Invoke-DtJobExpectFail @('lease', '-RunFolder', $rf, '-Action', 'renew', '-CoordinatorId', 'coord-b')
    Assert-True ($notHolder.exit -ne 0 -and $notHolder.text -match 'DT_JOB_LEASE_NOT_HOLDER') 'renew by a non-holder fails'
    $again = Invoke-DtJob @('lease', '-RunFolder', $rf, '-Action', 'acquire', '-CoordinatorId', 'coord-a', '-TtlSec', '30')
    Assert-True ($again.coordinator_id -eq 'coord-a') 'the holder can re-acquire'
    $released = Invoke-DtJob @('lease', '-RunFolder', $rf, '-Action', 'release', '-CoordinatorId', 'coord-a')
    Assert-True ([bool]$released.released_utc -and $released.coordinator_id -eq 'coord-a') 'release keeps the holder identity and expires the lease'
    $leaseB = Invoke-DtJob @('lease', '-RunFolder', $rf, '-Action', 'acquire', '-CoordinatorId', 'coord-b', '-Pid', $PID, '-LaunchedBy', 'watcher')
    Assert-True ($leaseB.coordinator_id -eq 'coord-b' -and $leaseB.pid -eq $PID -and [bool]$leaseB.pid_start_utc) 'acquire after release succeeds and records pid start time'
    $before = (Get-Content -Raw -LiteralPath (Join-Path $rf 'coordinator.lease') | ConvertFrom-Json).expires_utc
    Start-Sleep -Milliseconds 1200
    $env:DT_BUILD_COORDINATOR_ID = 'coord-b'
    Invoke-DtJob @('status', '-RunFolder', $rf) | Out-Null
    Remove-Item Env:DT_BUILD_COORDINATOR_ID
    $after = (Get-Content -Raw -LiteralPath (Join-Path $rf 'coordinator.lease') | ConvertFrom-Json).expires_utc
    Assert-True ($after -gt $before) 'another verb renews the lease when DT_BUILD_COORDINATOR_ID matches the holder'
    $env:DT_BUILD_COORDINATOR_ID = 'someone-else'
    Invoke-DtJob @('status', '-RunFolder', $rf) | Out-Null
    Remove-Item Env:DT_BUILD_COORDINATOR_ID
    $unchanged = (Get-Content -Raw -LiteralPath (Join-Path $rf 'coordinator.lease') | ConvertFrom-Json).expires_utc
    Assert-True ($unchanged -eq $after) 'a non-holder verb leaves the lease alone'
    # An interactive coordinator's shell keeps no env: -CoordinatorId on each call renews its lease, so calls
    # spaced inside the TTL keep it live well past its first window.
    $rf = Join-Path $tempRoot 'runs/lease-interactive'
    New-Item -ItemType Directory -Path $rf -Force | Out-Null
    Invoke-DtJob @('lease', '-RunFolder', $rf, '-Action', 'acquire', '-CoordinatorId', 'coord-i', '-Host', 'claude', '-TtlSec', '8') | Out-Null
    $firstExpiry = ConvertTo-TestUtc (Get-Content -Raw -LiteralPath (Join-Path $rf 'coordinator.lease') | ConvertFrom-Json).expires_utc
    $lapses = 0
    foreach ($i in 1..4) {
        Start-Sleep -Seconds 3
        Invoke-DtJob @('status', '-RunFolder', $rf, '-CoordinatorId', 'coord-i') | Out-Null
        $l = Get-Content -Raw -LiteralPath (Join-Path $rf 'coordinator.lease') | ConvertFrom-Json
        if ((ConvertTo-TestUtc $l.expires_utc) -le [DateTime]::UtcNow -or $l.released_utc -or $l.coordinator_id -ne 'coord-i') { $lapses++ }
    }
    Assert-True ($lapses -eq 0 -and [DateTime]::UtcNow -gt $firstExpiry) "repeated -CoordinatorId calls spaced inside the TTL keep an interactive lease live past its first window ($lapses lapses)"

    # ---- registry: register, re-register replaces, unregister; DT_BUILD_STATE_DIR honored.
    Use-Scenario 'registry'
    $rf = Join-Path $tempRoot 'runs/registry'
    New-Item -ItemType Directory -Path $rf -Force | Out-Null
    $bs = Join-Path $tempRoot 'planning/registry/_build-state.md'
    New-BuildState -Path $bs
    Invoke-DtJob @('register-run', '-RunFolder', $rf, '-BuildStatePath', $bs, '-RunId', 'reg-1', '-PinnedHost', 'codex') | Out-Null
    Invoke-DtJob @('register-run', '-RunFolder', $rf, '-BuildStatePath', $bs, '-RunId', 'reg-1', '-PinnedHost', 'claude', '-Managed') | Out-Null
    $registry = Get-Content -Raw -LiteralPath (Join-Path $env:DT_BUILD_STATE_DIR 'active-runs.json') | ConvertFrom-Json
    Assert-True (@($registry.runs).Count -eq 1 -and $registry.runs[0].pinned_host -eq 'claude' -and $registry.runs[0].managed -eq $true) 're-register replaces the entry in the temp registry'
    $removed = Invoke-DtJob @('unregister-run', '-RunFolder', $rf)
    $registry = Get-Content -Raw -LiteralPath (Join-Path $env:DT_BUILD_STATE_DIR 'active-runs.json') | ConvertFrom-Json
    Assert-True ($removed.removed -eq 1 -and @($registry.runs).Count -eq 0) 'unregister-run removes the entry'

    # ---- consume never moves backwards and never past the last event.
    Use-Scenario 'consume'
    $run = New-Run -Name 'consume-run' -Unmanaged -LaunchedBy 'interactive'
    1..3 | ForEach-Object { Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder, '-Reason', "r$_") | Out-Null }
    Invoke-DtJob @('consume', '-RunFolder', $run.folder, '-Seq', '2') | Out-Null
    Assert-True ((Get-RunState $run.state).cursor -eq 2) 'consume advances the cursor'
    $back = Invoke-DtJob @('consume', '-RunFolder', $run.folder, '-Seq', '1')
    Assert-True ((Get-RunState $run.state).cursor -eq 2 -and $back.last_consumed_event_seq -eq 2) 'consume never moves the cursor backwards'
    Invoke-DtJob @('consume', '-RunFolder', $run.folder, '-Seq', '3') | Out-Null
    $ahead = Invoke-DtJobExpectFail @('consume', '-RunFolder', $run.folder, '-Seq', '9')
    Assert-True ($ahead.exit -ne 0 -and $ahead.text -match 'DT_JOB_CONSUME_AHEAD' -and (Get-RunState $run.state).cursor -eq 3) 'consume past the last event is refused'
    $events = @(Get-Content -LiteralPath (Join-Path $run.folder 'jobs/events.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
    Assert-True ($events.Count -eq 3 -and @($events | Where-Object { $_.type -eq 'continuation_requested' }).Count -eq 3) 'consume appends no event; request-continuation appends one each'
    # A rotating coordinator that consumes after its own continuation request leaves that trigger for the watcher.
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder, '-CoordinatorId', 'rot-a', '-Reason', 'context_rotation') | Out-Null
    Invoke-DtJob @('consume', '-RunFolder', $run.folder, '-CoordinatorId', 'rot-a', '-Seq', '4') | Out-Null
    Assert-True ((Get-RunState $run.state).cursor -eq 3) 'a coordinator never consumes its own continuation request'
    Invoke-DtJob @('consume', '-RunFolder', $run.folder, '-CoordinatorId', 'rot-b', '-Seq', '4') | Out-Null
    Assert-True ((Get-RunState $run.state).cursor -eq 4) 'the successor coordinator consumes it'

    # ---- template fields: insert at position, then a two-line rewrite.
    $template = Get-Content -Raw -LiteralPath $templatePath
    $templateLines = $template -split "\r?\n"
    $u = [array]::IndexOf($templateLines, 'updated_utc: __UPDATED_UTC__')
    Assert-True ($u -ge 0 -and $templateLines[$u + 1] -eq 'run_status: __RUN_STATUS__' -and $templateLines[$u + 2] -eq 'last_consumed_event_seq: __LAST_CONSUMED_EVENT_SEQ__') 'template carries both fields directly under updated_utc'
    Use-Scenario 'template'
    $rf = Join-Path $tempRoot 'runs/template'
    New-Item -ItemType Directory -Path $rf -Force | Out-Null
    $legacyLines = [System.Collections.Generic.List[string]]::new()
    $skip = 0
    foreach ($line in $templateLines) {
        if ($line -match '^(run_status|last_consumed_event_seq):') { continue }
        if ($line -match '^<!-- run_status:') { $skip = 1; continue }
        if ($skip -eq 1) { $skip = 0; if ($line -match '-->\s*$') { continue } }
        $legacyLines.Add($line)
    }
    $legacy = ($legacyLines -join "`r`n").Replace('__UPDATED_UTC__', '2026-10-01T00:00:00Z')
    $legacyPath = Join-Path $tempRoot 'planning/template/_build-state.md'
    Write-Utf8 -Path $legacyPath -Content $legacy
    Invoke-DtJob @('request-continuation', '-RunFolder', $rf, '-BuildStatePath', $legacyPath) | Out-Null
    Invoke-DtJob @('consume', '-RunFolder', $rf, '-BuildStatePath', $legacyPath, '-Seq', '1') | Out-Null
    $inserted = [System.IO.File]::ReadAllText($legacyPath)
    $insertedLines = $inserted -split "`r`n"
    $lu = [array]::IndexOf($insertedLines, 'updated_utc: 2026-10-01T00:00:00Z')
    Assert-True ($lu -ge 0 -and $insertedLines[$lu + 1] -eq 'run_status: runnable' -and $insertedLines[$lu + 2] -eq 'last_consumed_event_seq: 1') 'missing fields are inserted directly under updated_utc'
    $expected = [System.Collections.Generic.List[string]]::new([string[]]($legacy -split "`r`n"))
    $expected.Insert($lu + 1, 'run_status: runnable'); $expected.Insert($lu + 2, 'last_consumed_event_seq: 1')
    Assert-True ($inserted -ceq ($expected -join "`r`n")) 'insert changes nothing else and keeps CRLF line endings'
    $beforeLines = $insertedLines
    Invoke-DtJob @('await-danny', '-RunFolder', $rf, '-BuildStatePath', $legacyPath, '-RunId', 'template-run', '-Operation', 'merge', '-Message', 'Merge ready.') | Out-Null
    $afterLines = [System.IO.File]::ReadAllText($legacyPath) -split "`r`n"
    $diff = @(0..($beforeLines.Count - 1) | Where-Object { $beforeLines[$_] -cne $afterLines[$_] })
    Assert-True ($afterLines.Count -eq $beforeLines.Count -and $diff.Count -eq 1 -and $afterLines[$lu + 1] -eq 'run_status: awaiting_danny') 'a later update rewrites only the field lines in place'
    Invoke-DtJob @('approve', '-RunFolder', $rf, '-BuildStatePath', $legacyPath, '-RunId', 'template-run', '-Operation', 'merge') | Out-Null
    Invoke-DtJob @('consume', '-RunFolder', $rf, '-BuildStatePath', $legacyPath, '-Seq', '3') | Out-Null
    $finalLines = [System.IO.File]::ReadAllText($legacyPath) -split "`r`n"
    $diff = @(0..($beforeLines.Count - 1) | Where-Object { $beforeLines[$_] -cne $finalLines[$_] })
    Assert-True ($diff.Count -eq 1 -and $finalLines[$lu + 2] -eq 'last_consumed_event_seq: 3' -and $finalLines[$lu + 1] -eq 'run_status: runnable') 'two-line rewrite leaves every other line untouched'
    $fresh = Join-Path $tempRoot 'planning/template/fresh.md'
    Write-Utf8 -Path $fresh -Content $template
    Invoke-DtJob @('consume', '-RunFolder', $rf, '-BuildStatePath', $fresh, '-Seq', '2') | Out-Null
    $freshLines = (Get-Content -Raw -LiteralPath $fresh) -split "\r?\n"
    Assert-True ($freshLines.Count -eq $templateLines.Count -and $freshLines[$u + 1] -eq 'run_status: runnable' -and $freshLines[$u + 2] -eq 'last_consumed_event_seq: 2') 'template placeholders are replaced in place'

    # ---- scenario 9: a live waiting coordinator past the old lease window is not replaced.
    Use-Scenario 'live-wait'
    $run = New-Run -Name 'live-wait'
    $job = Invoke-DtJob @('start', '-RunFolder', $run.folder, '-Command', 'Start-Sleep 12')
    # The waiting coordinator is a live process (this test's pid stands in for it).
    Invoke-DtJob @('lease', '-RunFolder', $run.folder, '-Action', 'acquire', '-CoordinatorId', 'waiter', '-Pid', [string]$PID, '-LaunchedBy', 'watcher', '-TtlSec', '4') | Out-Null
    $leaseStart = (Get-Content -Raw -LiteralPath (Join-Path $run.folder 'coordinator.lease') | ConvertFrom-Json).expires_utc
    $waitOut = Join-Path $tempRoot 'live-wait-out.txt'
    $env:DT_BUILD_COORDINATOR_ID = 'waiter'
    $background = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-File', "`"$dtJob`"", 'wait', '-RunFolder', "`"$($run.folder)`"", '-JobId', $job.job_id, '-All', '-TimeoutSec', '60', '-Json') -RedirectStandardOutput $waitOut @HiddenWindow -PassThru
    Remove-Item Env:DT_BUILD_COORDINATOR_ID
    Start-Sleep -Seconds 8
    $leaseNow = (Get-Content -Raw -LiteralPath (Join-Path $run.folder 'coordinator.lease') | ConvertFrom-Json).expires_utc
    Assert-True ($leaseNow -gt $leaseStart -and $leaseNow -gt [DateTime]::UtcNow) 'a blocked wait renews the lease past its original window'
    Invoke-Tick | Out-Null
    Assert-True ((Get-LaunchCount 'live-wait') -eq 0) 'the watcher does not relaunch while the waiting coordinator holds a renewed lease'
    $background.WaitForExit(60000) | Out-Null
    $waitResult = Get-Content -Raw -LiteralPath $waitOut | ConvertFrom-Json
    Assert-True ($waitResult.result -eq 'finished' -and $waitResult.jobs[0].status -eq 'succeeded') 'the waiting coordinator receives the job result'
    $background = $null

    # ---- scenario 3: missed notification; the watcher records it and launches once for that trigger.
    Use-Scenario 'missed'
    $run = New-Run -Name 'missed'
    $job = Invoke-DtJob @('start', '-RunFolder', $run.folder, '-Command', 'Start-Sleep 60')
    $record = Wait-JobRunning -RunFolder $run.folder -JobId $job.job_id
    $seqBefore = @(Get-Content -LiteralPath (Join-Path $run.folder 'jobs/events.jsonl')).Count
    Invoke-DtJob @('consume', '-RunFolder', $run.folder, '-Seq', [string]$seqBefore) | Out-Null
    foreach ($p in @($record.runner_pid, $record.pid)) { if ($p) { Stop-Process -Id ([int]$p) -Force -ErrorAction SilentlyContinue } }
    Start-Sleep -Milliseconds 500
    $t0 = [DateTime]::UtcNow
    Invoke-Tick -NowUtc $t0 | Out-Null
    $record = Get-JobRecord -RunFolder $run.folder -JobId $job.job_id
    Assert-True ($record.status -eq 'orphaned') "the watcher's reconcile records the lost job (status $($record.status))"
    $launches = @(Get-LaunchRecords $run.folder | Where-Object { $_.type -eq 'launch' })
    $lastSeq = (Get-Content -LiteralPath (Join-Path $run.folder 'jobs/events.jsonl') | Select-Object -Last 1 | ConvertFrom-Json).seq
    Assert-True ((Get-LaunchCount 'missed') -eq 1 -and $launches.Count -eq 1 -and $launches[0].trigger_seq -eq $lastSeq -and $launches[0].attempt -eq 1 -and $launches[0].host -eq 'claude') 'one launch for the orphaned-job trigger, recorded with its trigger seq'
    Assert-True ($launches[0].pid -eq (Get-Launches 'missed')[0].pid -and [bool]$launches[0].launched_utc) 'launches.jsonl records the child pid and launch time'
    Invoke-Tick -NowUtc $t0 | Out-Null
    Invoke-Tick -NowUtc $t0.AddSeconds(90) | Out-Null
    Assert-True ((Get-LaunchCount 'missed') -eq 1) 'later ticks inside the retry window launch nothing'

    # ---- scenario 7 (unit level): a running job keeps its pid and start time across a relaunch.
    Use-Scenario 'adopt'
    $run = New-Run -Name 'adopt'
    $job = Invoke-DtJob @('start', '-RunFolder', $run.folder, '-Command', 'Start-Sleep 60')
    $beforeJob = Wait-JobRunning -RunFolder $run.folder -JobId $job.job_id
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    Invoke-Tick | Out-Null
    $afterJob = Get-JobRecord -RunFolder $run.folder -JobId $job.job_id
    Assert-True ((Get-LaunchCount 'adopt') -eq 1) 'the dead coordinator is relaunched'
    Assert-True ($afterJob.status -eq 'running' -and $afterJob.pid -eq $beforeJob.pid -and $afterJob.process_start_utc -eq $beforeJob.process_start_utc -and $afterJob.runner_pid -eq $beforeJob.runner_pid) 'the running job keeps the same pid and start time'
    Stop-Job -RunFolder $run.folder -JobId $job.job_id

    # Managed interactive starts hand over without a lease; a released interactive lease also hands over.
    Use-Scenario 'managed-start'
    foreach ($hostName in @('claude','codex')) {
        $startName = "managed-start-$hostName"
        $startRun = New-Run -Name $startName -PinnedHost $hostName -NoLease
        Invoke-DtJob @('request-continuation','-RunFolder',$startRun.folder,'-CoordinatorId',"start-$hostName",'-Reason','managed_start') | Out-Null
        Assert-True (-not (Test-Path (Join-Path $startRun.folder 'coordinator.lease'))) 'documented interactive managed start acquires no lease'
        Invoke-Tick | Out-Null
        Invoke-Tick | Out-Null
        Assert-True ((Get-LaunchCount $startName) -eq 1) "$hostName adapter managed start launches once"
    }
    Use-Scenario 'managed-release'
    $released = New-Run -Name 'managed-release' -LaunchedBy interactive
    Invoke-DtJob @('request-continuation','-RunFolder',$released.folder) | Out-Null
    Invoke-DtJob @('lease','-RunFolder',$released.folder,'-Action','release','-CoordinatorId','old-coordinator') | Out-Null
    Invoke-Tick | Out-Null
    Assert-True ((Get-LaunchCount 'managed-release') -eq 1 -and (Get-DmCount 'managed-release') -eq 0) 'released interactive lease on a managed run relaunches next tick'
    # A watcher-launched coordinator that released its lease but is still in its final turn is not overlapped.
    $tail = Start-Process -FilePath 'ping.exe' -ArgumentList '-n', '60', '127.0.0.1' @HiddenWindow -PassThru
    try {
        $finalTurn = New-Run -Name 'released-alive' -NoLease
        Invoke-DtJob @('request-continuation','-RunFolder',$finalTurn.folder) | Out-Null
        $tailStart = (Get-Process -Id $tail.Id).StartTime.ToUniversalTime().ToString('o')
        $lease = [ordered]@{ coordinator_id = 'mc-tail'; host = 'claude'; session_id = $null; pid = $tail.Id; pid_start_utc = $tailStart; launched_by = 'watcher'; ttl_sec = 600; acquired_utc = [DateTime]::UtcNow.AddMinutes(-1).ToString('o'); expires_utc = [DateTime]::UtcNow.ToString('o'); released_utc = [DateTime]::UtcNow.ToString('o') }
        Write-Utf8 -Path (Join-Path $finalTurn.folder 'coordinator.lease') -Content ($lease | ConvertTo-Json)
        $aliveTick = @(Invoke-Tick | Where-Object { $_.run_id -eq 'released-alive' })[0]
        Assert-True ((Get-LaunchCount 'released-alive') -eq 0 -and $aliveTick.action -eq 'none' -and $aliveTick.detail -eq 'released coordinator process still alive') "a released watcher lease whose process is still alive does not relaunch ($($aliveTick | ConvertTo-Json -Compress))"
        $tail.Kill(); [void]$tail.WaitForExit(10000)
        Invoke-Tick | Out-Null
        Assert-True ((Get-LaunchCount 'released-alive') -eq 1) 'once that process is gone the next tick relaunches'
    }
    finally { if (-not $tail.HasExited) { $tail.Kill() } }

    # ---- a hand-started (unmanaged) coordinator's context rotation is relaunched and the run adopted as managed.
    Use-Scenario 'interactive-rotation'
    $ir = New-Run -Name 'interactive-rotation' -Unmanaged -LaunchedBy interactive -ExpiresUtc ([DateTime]::UtcNow.AddMinutes(9))
    Invoke-DtJob @('request-continuation','-RunFolder',$ir.folder,'-CoordinatorId','old-coordinator','-Reason','context_rotation') | Out-Null
    Invoke-DtJob @('lease','-RunFolder',$ir.folder,'-Action','release','-CoordinatorId','old-coordinator') | Out-Null
    $irTick = @(Invoke-Tick | Where-Object { $_.run_id -eq 'interactive-rotation' })[0]
    $irEntry = @(Get-Content -Raw -LiteralPath (Join-Path $env:DT_BUILD_STATE_DIR 'active-runs.json') | ConvertFrom-Json).runs | Where-Object { $_.run_id -eq 'interactive-rotation' }
    $irLaunch = @(Get-LaunchRecords $ir.folder | Where-Object { $_.type -eq 'launch' })
    Assert-True ((Get-LaunchCount 'interactive-rotation') -eq 1 -and (Get-DmCount 'interactive-rotation') -eq 0 -and $irTick.action -eq 'launch' -and [string]$irTick.detail -match 'adopted') "an interactive coordinator's context rotation is relaunched by the watcher, with no DM ($($irTick | ConvertTo-Json -Compress -Depth 4))"
    Assert-True ([bool]$irEntry.managed -and $irEntry.adopted_utc -and [string]$irEntry.adopted_reason -match 'context_rotation' -and $irLaunch.Count -eq 1 -and [bool]$irLaunch[0].adopted) 'the adopted run is re-registered as managed and the launch row says adopted'
    # A plain (non-rotation) continuation from a released hand-started lease keeps the old rule: one DM, no launch.
    Use-Scenario 'interactive-plain-release'
    $ip = New-Run -Name 'interactive-plain' -Unmanaged -LaunchedBy interactive -ExpiresUtc ([DateTime]::UtcNow.AddMinutes(9))
    Invoke-DtJob @('request-continuation','-RunFolder',$ip.folder,'-CoordinatorId','old-coordinator') | Out-Null
    Invoke-DtJob @('lease','-RunFolder',$ip.folder,'-Action','release','-CoordinatorId','old-coordinator') | Out-Null
    Invoke-Tick | Out-Null
    Assert-True ((Get-LaunchCount 'interactive-plain') -eq 0 -and (Get-DmCount 'interactive-plain') -eq 1) 'a released hand-started lease without a context_rotation handoff is not relaunched'
    # A rotation by another coordinator than the lease holder is not a handoff.
    Use-Scenario 'interactive-other-holder'
    $io = New-Run -Name 'interactive-other' -Unmanaged -LaunchedBy interactive -ExpiresUtc ([DateTime]::UtcNow.AddMinutes(9))
    Invoke-DtJob @('request-continuation','-RunFolder',$io.folder,'-CoordinatorId','somebody-else','-Reason','context_rotation') | Out-Null
    Invoke-DtJob @('lease','-RunFolder',$io.folder,'-Action','release','-CoordinatorId','old-coordinator') | Out-Null
    Invoke-Tick | Out-Null
    Assert-True ((Get-LaunchCount 'interactive-other') -eq 0) 'a context_rotation requested by a coordinator that is not the lease holder does not adopt the run'
    # An operator note asking for manual relaunch keeps the rotation manual: one DM, no launch.
    Use-Scenario 'interactive-manual'
    $im = New-Run -Name 'interactive-manual' -Unmanaged -LaunchedBy interactive -ExpiresUtc ([DateTime]::UtcNow.AddMinutes(9))
    Invoke-DtJob @('note','-RunFolder',$im.folder,'-Message','Manual relaunch only: I will reopen this run myself.') | Out-Null
    Invoke-DtJob @('request-continuation','-RunFolder',$im.folder,'-CoordinatorId','old-coordinator','-Reason','context_rotation') | Out-Null
    Invoke-DtJob @('lease','-RunFolder',$im.folder,'-Action','release','-CoordinatorId','old-coordinator') | Out-Null
    Invoke-Tick | Out-Null
    $imEntry = @(Get-Content -Raw -LiteralPath (Join-Path $env:DT_BUILD_STATE_DIR 'active-runs.json') | ConvertFrom-Json).runs | Where-Object { $_.run_id -eq 'interactive-manual' }
    Assert-True ((Get-LaunchCount 'interactive-manual') -eq 0 -and (Get-DmCount 'interactive-manual') -eq 1 -and -not [bool]$imEntry.managed) 'an operator note saying manual relaunch keeps a hand-started rotation manual'
    # A paused run is never relaunched, rotation or not.
    Use-Scenario 'interactive-paused'
    $ipz = New-Run -Name 'interactive-paused' -Unmanaged -LaunchedBy interactive -ExpiresUtc ([DateTime]::UtcNow.AddMinutes(9))
    Invoke-DtJob @('request-continuation','-RunFolder',$ipz.folder,'-CoordinatorId','old-coordinator','-Reason','context_rotation') | Out-Null
    Invoke-DtJob @('lease','-RunFolder',$ipz.folder,'-Action','release','-CoordinatorId','old-coordinator') | Out-Null
    (Get-Content -Raw -LiteralPath $ipz.state).Replace('run_status: runnable', 'run_status: awaiting_danny') | Set-Content -LiteralPath $ipz.state -NoNewline
    Invoke-Tick | Out-Null
    Assert-True ((Get-LaunchCount 'interactive-paused') -eq 0) 'a paused hand-started run is not relaunched after its rotation'

    # ---- the 'starting' lease state: a launch holds the run while it boots; bootstrap ends it; overdue boots DM once.
    Use-Scenario 'starting'
    $st = New-Run -Name 'starting' -NoLease
    $stLease = Invoke-DtJob @('lease','-RunFolder',$st.folder,'-Action','acquire','-CoordinatorId','mc-starting','-Host','codex','-LaunchedBy','watcher')
    $stUntil = ConvertTo-TestUtc $stLease.starting_until_utc
    Assert-True ($stLease.state -eq 'starting' -and $stUntil -gt [DateTime]::UtcNow.AddMinutes(14) -and $stUntil -lt [DateTime]::UtcNow.AddMinutes(16)) "a watcher launch acquires the lease in state starting for 15 minutes ($($stLease | ConvertTo-Json -Compress))"
    $iaFolder = Join-Path $tempRoot 'runs/starting-interactive'
    New-Item -ItemType Directory -Path $iaFolder -Force | Out-Null
    $iaLease = Invoke-DtJob @('lease','-RunFolder',$iaFolder,'-Action','acquire','-CoordinatorId','danny-session','-LaunchedBy','interactive')
    Assert-True ($iaLease.state -eq 'running' -and $null -eq $iaLease.starting_until_utc) 'an interactive acquire is running at once'
    Invoke-DtJob @('request-continuation','-RunFolder',$st.folder,'-Reason','managed_start') | Out-Null
    $stTick = @(Invoke-Tick | Where-Object { $_.run_id -eq 'starting' })[0]
    Assert-True ($stTick.action -eq 'none' -and $stTick.detail -eq 'coordinator starting' -and (Get-LaunchCount 'starting') -eq 0) "a booting coordinator with no pid yet is reported starting, not missing ($($stTick | ConvertTo-Json -Compress))"
    $stStatus = Invoke-DtJob @('status','-RunFolder',$st.folder)
    Assert-True ($stStatus.coordinator.state -eq 'starting' -and $stStatus.coordinator.coordinator_id -eq 'mc-starting') "dt-job status shows the coordinator as starting ($($stStatus.coordinator | ConvertTo-Json -Compress))"
    $stRollout = Join-Path $tempRoot 'starting-rollout.jsonl'
    New-CodexRollout -Path $stRollout -Inputs @(30000)
    Invoke-DtJob @('mark-bootstrap','-RunFolder',$st.folder,'-CoordinatorId','mc-starting','-Host','codex','-TranscriptPath',$stRollout) | Out-Null
    $stAfter = Get-Content -Raw -LiteralPath (Join-Path $st.folder 'coordinator.lease') | ConvertFrom-Json
    Assert-True ($stAfter.state -eq 'running' -and $stAfter.booted_utc) 'mark-bootstrap ends the starting state'
    # Past the window with the process still alive: one boot-overdue DM across ticks, and no second coordinator.
    Use-Scenario 'boot-overdue'
    $bo = New-Run -Name 'boot-overdue' -NoLease
    $boProc = Start-Process -FilePath 'ping.exe' -ArgumentList '-n', '60', '127.0.0.1' @HiddenWindow -PassThru
    $script:spawned += @($boProc.Id)
    $boStart = (Get-Process -Id $boProc.Id).StartTime.ToUniversalTime().ToString('o')
    $boLease = [ordered]@{ coordinator_id = 'mc-slow'; host = 'claude'; session_id = $null; pid = $boProc.Id; pid_start_utc = $boStart; launched_by = 'watcher'; state = 'starting'; starting_until_utc = [DateTime]::UtcNow.AddMinutes(-1).ToString('o'); ttl_sec = 600; acquired_utc = [DateTime]::UtcNow.AddMinutes(-16).ToString('o'); expires_utc = [DateTime]::UtcNow.AddMinutes(5).ToString('o'); released_utc = $null }
    Write-Utf8 -Path (Join-Path $bo.folder 'coordinator.lease') -Content ($boLease | ConvertTo-Json)
    Invoke-DtJob @('request-continuation','-RunFolder',$bo.folder) | Out-Null
    $boTicks = @(foreach ($n in 1..2) { @(Invoke-Tick | Where-Object { $_.run_id -eq 'boot-overdue' })[0] })
    $boDms = @(Get-Content -LiteralPath $env:DT_TEST_DM_LOG | ForEach-Object { [string]($_ | ConvertFrom-Json).content } | Where-Object { $_.Contains('mc-slow') })
    Assert-True ($boDms.Count -eq 1 -and $boDms[0].Contains('has not finished starting') -and (Get-LaunchCount 'boot-overdue') -eq 0 -and $boTicks[0].boot_overdue -eq 'sent') "an overdue boot sends one DM and starts no second coordinator ($($boTicks | ConvertTo-Json -Compress -Depth 4))"
    $boStatus = Invoke-DtJob @('status','-RunFolder',$bo.folder)
    Assert-True ($boStatus.coordinator.state -eq 'boot_overdue') 'dt-job status shows boot_overdue past the window'
    Stop-Process -Id $boProc.Id -Force -ErrorAction SilentlyContinue

    # ---- the coordinator tag: Linux finds tagged processes by environment and never counts a job's process.
    if ($IsLinux) {
        $tagScript = Join-Path $tempRoot 'tag-probe.ps1'
        Write-Utf8 -Path $tagScript -Content @'
param([string]$Watcher, [string]$Id)
. $Watcher
@(Get-WatcherTaggedProcesses -CoordinatorId $Id | ForEach-Object { $_.pid }) -join ','
'@
        $env:DT_BUILD_COORDINATOR_ID = 'mc-tagged'
        try {
            $taggedProc = Start-Process -FilePath 'ping.exe' -ArgumentList '-n', '30', '127.0.0.1' -PassThru
            $env:DT_JOB_ID = 'j-tagged-job'
            $jobProc = Start-Process -FilePath 'ping.exe' -ArgumentList '-n', '30', '127.0.0.1' -PassThru
        }
        finally { Remove-Item Env:DT_BUILD_COORDINATOR_ID, Env:DT_JOB_ID -ErrorAction SilentlyContinue }
        $script:spawned += @($taggedProc.Id, $jobProc.Id)
        Start-Sleep -Milliseconds 300
        $found = @(([string](& pwsh -NoProfile -File $tagScript -Watcher $watcher -Id 'mc-tagged')) -split ',' | Where-Object { $_ } | ForEach-Object { [int]$_ })
        Assert-True ($found -contains $taggedProc.Id -and $found -notcontains $jobProc.Id) "the tag scan finds the tagged coordinator process and skips a job process ($($found -join ','))"
        $none = [string](& pwsh -NoProfile -File $tagScript -Watcher $watcher -Id 'mc-tagged-other')
        Assert-True (-not $none.Trim()) 'the tag scan matches the whole id, not a prefix'
        Stop-Process -Id $taggedProc.Id, $jobProc.Id -Force -ErrorAction SilentlyContinue
        # A job started by a tagged coordinator does not inherit the tag.
        Use-Scenario 'job-untagged'
        $ju = New-Run -Name 'job-untagged' -NoLease
        $juOut = Join-Path $tempRoot 'job-untagged-env.txt'
        $env:DT_BUILD_COORDINATOR_ID = 'mc-job-parent'
        try { $juJob = Invoke-DtJob @('start','-RunFolder',$ju.folder,'-Command',"[IO.File]::WriteAllText('$juOut', [string]`$env:DT_BUILD_COORDINATOR_ID + '|' + [string]`$env:DT_JOB_ID)") }
        finally { Remove-Item Env:DT_BUILD_COORDINATOR_ID -ErrorAction SilentlyContinue }
        $juDeadline = [DateTime]::UtcNow.AddSeconds(30)
        while (-not (Test-Path -LiteralPath $juOut) -and [DateTime]::UtcNow -lt $juDeadline) { Start-Sleep -Milliseconds 200 }
        $juText = if (Test-Path -LiteralPath $juOut) { [IO.File]::ReadAllText($juOut) } else { '<missing>' }
        Assert-True ($juText -ceq "|$($juJob.job_id)") "a job started by a tagged coordinator carries no coordinator tag ($juText)"
    }

    # Non-terminal job events after consume cannot launch or notify; terminal completion can.
    foreach ($unmanaged in @($false,$true)) {
        $name = if ($unmanaged) { 'event-filter-interactive' } else { 'event-filter-managed' }
        Use-Scenario $name
        $filtered = New-Run -Name $name -Unmanaged:$unmanaged -LaunchedBy $(if ($unmanaged) { 'interactive' } else { 'watcher' })
        Invoke-DtJob @('request-continuation','-RunFolder',$filtered.folder) | Out-Null
        Invoke-DtJob @('consume','-RunFolder',$filtered.folder,'-Seq','1') | Out-Null
        $eventsPath = Join-Path $filtered.folder 'jobs/events.jsonl'
        foreach ($item in @(@{seq=2;type='process_started';status='running'},@{seq=3;type='recorded';status='queued'})) {
            $item.job_id = 'j-filter-fixture'
            [IO.File]::AppendAllText($eventsPath, (($item | ConvertTo-Json -Compress) + "`n"))
        }
        Invoke-Tick | Out-Null
        Assert-True ((Get-LaunchCount $name) -eq 0 -and (Get-DmCount $name) -eq 0) 'process_started and recorded/queued after consume neither relaunch nor DM'
        [IO.File]::AppendAllText($eventsPath, ((@{seq=4;job_id='j-filter-fixture';type='succeeded';status='succeeded'} | ConvertTo-Json -Compress) + "`n"))
        Invoke-Tick | Out-Null
        if ($unmanaged) { Assert-True ((Get-DmCount $name) -eq 1) 'terminal completion after consume notifies interactive coordinator' }
        else { Assert-True ((Get-LaunchCount $name) -eq 1) 'terminal completion after consume relaunches managed coordinator' }
    }

    # ---- interactive coordinator: one DM per waiting period, never a launch.
    Use-Scenario 'interactive'
    $run = New-Run -Name 'interactive' -LaunchedBy 'interactive'
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    Invoke-Tick | Out-Null
    Invoke-Tick | Out-Null
    Assert-True ((Get-DmCount 'interactive') -eq 1) 'one DM for the first trigger across two ticks'
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    Invoke-Tick | Out-Null
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    Invoke-Tick | Out-Null
    Invoke-Tick | Out-Null
    Assert-True ((Get-DmCount 'interactive') -eq 1) 'three events over several ticks of one waiting period send one DM'
    Invoke-DtJob @('consume', '-RunFolder', $run.folder, '-Seq', '1') | Out-Null
    Invoke-Tick | Out-Null
    Invoke-Tick | Out-Null
    Assert-True ((Get-DmCount 'interactive') -eq 2) 'once the cursor passes the event behind the last DM, the next wait gets one more DM'
    Assert-True ((Get-LaunchCount 'interactive') -eq 0 -and @(Get-LaunchRecords $run.folder).Count -eq 0) 'an interactive coordinator is never replaced'

    # ---- a managed coordinator that consumes per the adapter is not relaunched; one that does not, is.
    Use-Scenario 'consume-adapter'
    $consumer = New-Run -Name 'consume-adapter'
    $control = New-Run -Name 'consume-control'
    foreach ($r in @($consumer, $control)) {
        $j = Invoke-DtJob @('start', '-RunFolder', $r.folder, '-Command', 'Write-Output done')
        $r | Add-Member -NotePropertyName job_id -NotePropertyValue $j.job_id
        $r | Add-Member -NotePropertyName waited -NotePropertyValue (Invoke-DtJob @('wait', '-RunFolder', $r.folder, '-JobId', $j.job_id, '-All', '-TimeoutSec', '60'))
    }
    $waited = $consumer.waited
    $fileSeq = (Get-Content -LiteralPath (Join-Path $consumer.folder 'jobs/events.jsonl') | Select-Object -Last 1 | ConvertFrom-Json).seq
    Assert-True ($waited.result -eq 'finished' -and $waited.last_event_seq -eq $fileSeq -and $fileSeq -gt 0 -and $waited.last_consumed_event_seq -eq 0) "the wait envelope carries last_event_seq ($($waited.last_event_seq) of $fileSeq) and last_consumed_event_seq"
    $jobStatus = Invoke-DtJob @('status', '-RunFolder', $consumer.folder, '-JobId', $consumer.job_id)
    $runStatus = Invoke-DtJob @('status', '-RunFolder', $consumer.folder)
    Assert-True ($jobStatus.last_event_seq -eq $fileSeq -and $jobStatus.last_consumed_event_seq -eq 0 -and $runStatus.last_event_seq -eq $fileSeq -and $runStatus.last_consumed_event_seq -eq 0) 'job and run status envelopes carry both values'
    $unregistered = Join-Path $tempRoot 'runs/consume-unregistered'
    New-Item -ItemType Directory -Path $unregistered -Force | Out-Null
    $bare = Invoke-DtJob @('status', '-RunFolder', $unregistered)
    Assert-True ($bare.PSObject.Properties['last_event_seq'] -and $bare.last_event_seq -eq 0 -and $bare.PSObject.Properties['last_consumed_event_seq'] -and $null -eq $bare.last_consumed_event_seq) 'an unregistered run reports last_event_seq 0 and a null consumed cursor'
    # Per the adapter: handle the events, then consume up to the envelope's last_event_seq.
    $after = Invoke-DtJob @('consume', '-RunFolder', $consumer.folder, '-Seq', [string]$runStatus.last_event_seq)
    Assert-True ($after.last_consumed_event_seq -eq $fileSeq -and (Get-RunState $consumer.state).cursor -eq $fileSeq) 'consume moves the cursor to the envelope seq'
    Invoke-Tick | Out-Null
    Assert-True ((Get-LaunchCount 'consume-adapter') -eq 0 -and @(Get-LaunchRecords $consumer.folder).Count -eq 0) 'a managed run whose coordinator consumed per the adapter is not relaunched on the next tick'
    Assert-True ((Get-LaunchCount 'consume-control') -eq 1) 'the same run without the consume is relaunched on that tick'
    # Two jobs and a wait on one: handle both from run-level status before consuming.
    Use-Scenario 'consume-scoped'
    $scoped = New-Run -Name 'consume-scoped'
    $other = Invoke-DtJob @('start', '-RunFolder', $scoped.folder, '-Command', 'Write-Output a')
    $mine = Invoke-DtJob @('start', '-RunFolder', $scoped.folder, '-Command', 'Write-Output b')
    Invoke-DtJob @('wait', '-RunFolder', $scoped.folder, '-JobId', "$($other.job_id),$($mine.job_id)", '-All', '-TimeoutSec', '60') | Out-Null
    $scopedWait = Invoke-DtJob @('wait', '-RunFolder', $scoped.folder, '-JobId', $mine.job_id, '-All', '-TimeoutSec', '60')
    $scopedStatus = Invoke-DtJob @('status', '-RunFolder', $scoped.folder, '-JobId', $mine.job_id)
    $runWide = Invoke-DtJob @('status', '-RunFolder', $scoped.folder)
    $firstOther = (Get-Content -LiteralPath (Join-Path $scoped.folder 'jobs/events.jsonl') | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.job_id -eq $other.job_id } | Select-Object -First 1).seq
    Assert-True ($scopedWait.last_event_seq -eq ($firstOther - 1) -and $scopedStatus.last_event_seq -eq ($firstOther - 1) -and $runWide.last_event_seq -gt $scopedWait.last_event_seq) "a job-scoped wait and status stop before another job's first unconsumed event ($($scopedWait.last_event_seq), $($scopedStatus.last_event_seq) vs run $($runWide.last_event_seq))"
    Assert-True (@($runWide.jobs | Where-Object { $_.status -ne 'succeeded' }).Count -eq 0) 'run-level status shows both completions handled'
    Invoke-DtJob @('consume', '-RunFolder', $scoped.folder, '-CoordinatorId', 'adapter-consumer', '-Seq', [string]$runWide.last_event_seq) | Out-Null
    Invoke-Tick | Out-Null
    Assert-True ((Get-LaunchCount 'consume-scoped') -eq 0) 'run-level consume after handling both completions leaves nothing to relaunch'

    # ---- scenario 10a: consumed event and finished run produce nothing across ticks.
    Use-Scenario 'quiet'
    $consumed = New-Run -Name 'consumed'
    Invoke-DtJob @('request-continuation', '-RunFolder', $consumed.folder) | Out-Null
    Invoke-DtJob @('consume', '-RunFolder', $consumed.folder, '-Seq', '1') | Out-Null
    $finished = New-Run -Name 'finished'
    Invoke-DtJob @('request-continuation', '-RunFolder', $finished.folder) | Out-Null
    $fin = Invoke-DtJob @('finish', '-RunFolder', $finished.folder)
    Assert-True ($fin.run_status -eq 'finished' -and $fin.unregistered -eq 1 -and (Get-RunState $finished.state).run_status -eq 'finished') 'finish sets finished and unregisters'
    $statusFinished = New-Run -Name 'finished-registered'
    Invoke-DtJob @('request-continuation', '-RunFolder', $statusFinished.folder) | Out-Null
    Invoke-DtJob @('finish', '-RunFolder', $statusFinished.folder) | Out-Null
    Invoke-DtJob @('register-run', '-RunFolder', $statusFinished.folder, '-BuildStatePath', $statusFinished.state, '-RunId', 'finished-registered', '-PinnedHost', 'claude', '-Managed') | Out-Null
    $tq = [DateTime]::UtcNow
    foreach ($offset in @(0, 3, 15, 45)) { Invoke-Tick -NowUtc $tq.AddMinutes($offset) | Out-Null }
    Assert-True ((Get-LaunchCount 'consumed') -eq 0 -and (Get-LaunchCount 'finished') -eq 0 -and (Get-LaunchCount 'finished-registered') -eq 0) 'consumed and finished runs never launch'
    Assert-True ((Get-DmCount 'consumed') -eq 0 -and (Get-DmCount 'finished') -eq 0 -and (Get-DmCount 'finished-registered') -eq 0) 'consumed and finished runs never DM'

    # ---- scenario 10b: approval wait; approve for another operation does not release; approve launches once.
    Use-Scenario 'approval'
    $run = New-Run -Name 'approval'
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    Invoke-DtJob @('consume', '-RunFolder', $run.folder, '-Seq', '1') | Out-Null
    $await = Invoke-DtJob @('await-danny', '-RunFolder', $run.folder, '-Operation', 'merge', '-Message', 'Milestone M02 is ready to merge.')
    Assert-True ($await.run_status -eq 'awaiting_danny' -and $await.alert -eq 'sent' -and (Get-DmCount 'approval') -eq 1) 'await-danny sets awaiting_danny and sends one DM'
    $dm = Get-Content -LiteralPath $env:DT_TEST_DM_LOG | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { ([string]$_.content).Contains('Build approval ') } | Select-Object -First 1
    Assert-True (([string]$dm.content).Contains('Command Center to answer') -and -not ([string]$dm.content).Contains('/dt-build approve')) 'the approval DM explains where to answer without asking for a command'
    $repeat = Invoke-DtJob @('await-danny', '-RunFolder', $run.folder, '-Operation', 'merge', '-Message', 'Milestone M02 is ready to merge.')
    Assert-True ($repeat.alert -eq 'already_sent' -and (Get-DmCount 'approval') -eq 1) 'a repeated await for the same operation sends no second DM'
    $ta = [DateTime]::UtcNow
    foreach ($offset in @(0, 3, 15, 45)) { Invoke-Tick -NowUtc $ta.AddMinutes($offset) | Out-Null }
    Assert-True ((Get-LaunchCount 'approval') -eq 0 -and (Get-DmCount 'approval') -eq 1) 'awaiting_danny produces no launches or DMs across ticks'
    $wrong = Invoke-DtJobExpectFail @('approve', '-RunFolder', $run.folder, '-Operation', 'push')
    $approvals = Get-Content -Raw -LiteralPath (Join-Path $run.folder 'approvals.json') | ConvertFrom-Json
    Assert-True ($wrong.exit -ne 0 -and $wrong.text -match 'DT_JOB_APPROVE_MISMATCH' -and (Get-RunState $run.state).run_status -eq 'awaiting_danny' -and @($approvals.approvals).Count -eq 0) 'approve for a different operation does not release or record'
    $resumeBlocked = Invoke-DtJobExpectFail @('resume', '-RunFolder', $run.folder)
    Assert-True ($resumeBlocked.exit -ne 0 -and $resumeBlocked.text -match 'DT_JOB_RESUME_AWAITING_APPROVAL') 'resume cannot bypass a pending approval'
    Invoke-Tick -NowUtc $ta.AddMinutes(50) | Out-Null
    Assert-True ((Get-LaunchCount 'approval') -eq 0) 'still no launch after the wrong approval'
    $ok = Invoke-DtJob @('approve', '-RunFolder', $run.folder, '-Operation', 'merge')
    $approvals = Get-Content -Raw -LiteralPath (Join-Path $run.folder 'approvals.json') | ConvertFrom-Json
    Assert-True ($ok.run_status -eq 'runnable' -and @($approvals.approvals).Count -eq 1 -and $approvals.approvals[0].operation -eq 'merge' -and [bool]$approvals.approvals[0].approved_utc -and $null -eq $approvals.awaiting) 'approve records {operation, approved_utc} and sets runnable'
    $lastEvent = Get-Content -LiteralPath (Join-Path $run.folder 'jobs/events.jsonl') | Select-Object -Last 1 | ConvertFrom-Json
    Assert-True ($lastEvent.type -eq 'continuation_requested') 'approve appends continuation_requested'
    # A checkpoint rewritten after the approval (a workspace sync reset did this) must not strand the run.
    $stateText = [IO.File]::ReadAllText($run.state)
    [IO.File]::WriteAllText($run.state, ($stateText -replace '(?m)^run_status:.*$', 'run_status: awaiting_danny'))
    Assert-True ((Get-RunState $run.state).run_status -eq 'awaiting_danny') 'fixture reverts run_status after the approval'
    $tb = $ta.AddMinutes(60)
    Invoke-Tick -NowUtc $tb | Out-Null
    Invoke-Tick -NowUtc $tb.AddSeconds(30) | Out-Null
    Assert-True ((Get-LaunchCount 'approval') -eq 1) 'approve produces exactly one new launch'
    Assert-True ((Get-RunState $run.state).run_status -ne 'awaiting_danny' -and (Get-Content -Raw -LiteralPath (Join-Path $run.folder 'watcher-repairs.jsonl')) -match 'restored run_status runnable from approval of merge') 'the watcher restores an approval the checkpoint lost and records the repair'

    # ---- scenario 10d: all stops route to a live director, process death escalates once,
    # and delegated approvals are digested at finish.
    Use-Scenario 'delegate'
    $run = New-Run -Name 'delegate'
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    Invoke-DtJob @('consume', '-RunFolder', $run.folder, '-Seq', '1') | Out-Null
    $env:DT_BUILD_COORDINATOR_ID = 'mc-test'
    try { $refused = Invoke-DtJobExpectFail @('delegate', '-RunFolder', $run.folder, '-Delegate', 'File Sorter session') }
    finally { $env:DT_BUILD_COORDINATOR_ID = $null }
    Assert-True ($refused.exit -ne 0 -and $refused.text -match 'DT_JOB_OPERATOR_ONLY') 'a coordinator cannot set a delegate'
    $registryPath = Join-Path $env:DT_BUILD_STATE_DIR 'active-runs.json'
    $registered = Get-Content -Raw $registryPath | ConvertFrom-Json
    $ownerRun = @($registered.runs | Where-Object run_id -eq 'delegate')[0]
    $ownerRun | Add-Member -NotePropertyName director -NotePropertyValue ([pscustomobject]@{name='File Sorter session';pid=$PID;pid_start_utc=(Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o')}) -Force
    Write-Utf8 $registryPath ($registered | ConvertTo-Json -Depth 20)
    Invoke-DtJob @('delegate', '-RunFolder', $run.folder, '-Delegate', 'File Sorter session') | Out-Null
    $directorPath = Join-Path $run.folder 'approvals.json'
    $directorDoc = Get-Content -Raw $directorPath | ConvertFrom-Json
    Write-Utf8 $directorPath ($directorDoc | ConvertTo-Json -Depth 10)
    $routine = Invoke-DtJob @('await-danny', '-RunFolder', $run.folder, '-Operation', 'source-repair', '-Message', 'Review the repaired source.')
    $pending = (Get-Content -Raw -LiteralPath (Join-Path $run.folder 'approvals.json') | ConvertFrom-Json).awaiting
    Assert-True ($routine.alert -eq 'delegated' -and (Get-DmCount 'delegate') -eq 0 -and $pending.delegated_to -eq 'File Sorter session') 'a routine stop goes to the delegate with no DM'
    Invoke-Tick | Out-Null
    Assert-True ((Get-DmCount 'delegate') -eq 0) 'no DM while the delegate still has time'
    $approvalsPath = Join-Path $run.folder 'approvals.json'
    $doc = Get-Content -Raw -LiteralPath $approvalsPath | ConvertFrom-Json
    $doc.delegate.pid_start_utc = [DateTime]::UtcNow.AddYears(-1).ToString('o')
    Write-Utf8 $approvalsPath ($doc | ConvertTo-Json -Depth 6)
    Invoke-Tick | Out-Null
    Invoke-Tick | Out-Null
    $late = Get-Content -LiteralPath $env:DT_TEST_DM_LOG | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { ([string]$_.content).Contains('Build delegate ') }
    Assert-True (@($late).Count -eq 1 -and ([string]@($late)[0].content).Contains('director session has closed')) 'a closed director DMs Danny once'
    Invoke-DtJob @('approve', '-RunFolder', $run.folder, '-Operation', 'source-repair') | Out-Null
    $doc = Get-Content -Raw -LiteralPath $approvalsPath | ConvertFrom-Json
    Assert-True ($doc.approvals[0].delegated_to -eq 'File Sorter session' -and $doc.delegate.name -eq 'File Sorter session') 'approval records who it was delegated to and the delegate survives'
    $doc.delegate.pid_start_utc = $directorDoc.delegate.pid_start_utc
    Write-Utf8 $approvalsPath ($doc | ConvertTo-Json -Depth 10)
    Invoke-DtJob @('await-danny', '-RunFolder', $run.folder, '-Operation', 'parser-review', '-Message', 'Review the parser.') | Out-Null
    $wrongHold = Invoke-DtJobExpectFail @('hold', '-RunFolder', $run.folder, '-Operation', 'other-op', '-Reason', 'x')
    Assert-True ($wrongHold.exit -ne 0 -and $wrongHold.text -match 'DT_JOB_APPROVE_MISMATCH') 'hold refuses an operation the run is not waiting on'
    $env:DT_BUILD_COORDINATOR_ID = 'mc-test'
    try { $coordHold = Invoke-DtJobExpectFail @('hold', '-RunFolder', $run.folder, '-Operation', 'parser-review', '-Reason', 'x') }
    finally { $env:DT_BUILD_COORDINATOR_ID = $null }
    Assert-True ($coordHold.exit -ne 0 -and $coordHold.text -match 'DT_JOB_OPERATOR_ONLY') 'a coordinator cannot hold its own stop'
    # A watcher-launched coordinator still closing out (this test process stands in for it) blocks approve, not hold.
    $leasePath = Join-Path $run.folder 'coordinator.lease'
    $savedLease = if (Test-Path -LiteralPath $leasePath) { Get-Content -Raw -LiteralPath $leasePath } else { $null }
    $closingFixtureScript = Join-Path $run.folder 'closing-fixture.ps1'
    Write-Utf8 $closingFixtureScript 'Start-Sleep -Seconds 120'
    $closingFixture = Start-Process pwsh -ArgumentList @('-NoProfile','-File', ('"' + $closingFixtureScript + '"')) @HiddenWindow -PassThru
    $liveLease = [ordered]@{ coordinator_id = 'mc-closing'; host = 'codex'; session_id = $null; pid = $closingFixture.Id; pid_start_utc = $closingFixture.StartTime.ToUniversalTime().ToString('o'); launched_by = 'watcher'; ttl_sec = 600; acquired_utc = [DateTime]::UtcNow.AddMinutes(-1).ToString('o'); expires_utc = [DateTime]::UtcNow.AddMinutes(9).ToString('o'); released_utc = $null }
    Write-Utf8 $leasePath ($liveLease | ConvertTo-Json)
    $liveApprove = Invoke-DtJob @('approve', '-RunFolder', $run.folder, '-Operation', 'parser-review')
    Assert-True ($liveApprove.approval_queued -eq 'parser-review') 'approve queues while watcher coordinator closes out'
    Invoke-DtJob @('hold', '-RunFolder', $run.folder, '-Operation', 'parser-review', '-Reason', 'waiting on the tooling fix for reviewer file access') | Out-Null
    Remove-Item -LiteralPath (Join-Path $run.folder 'approval-queued.json') -Force
    Stop-Process -Id $closingFixture.Id
    if ($null -ne $savedLease) { Write-Utf8 $leasePath $savedLease } else { Remove-Item -LiteralPath $leasePath -Force }
    $doc = Get-Content -Raw -LiteralPath $approvalsPath | ConvertFrom-Json
    Assert-True ($doc.awaiting.held.reason -eq 'waiting on the tooling fix for reviewer file access') 'hold records the reason on the pending stop'
    $doc.delegate.pid_start_utc = [DateTime]::UtcNow.AddYears(-1).ToString('o')
    Write-Utf8 $approvalsPath ($doc | ConvertTo-Json -Depth 6)
    Invoke-Tick | Out-Null
    $heldDm = Get-Content -LiteralPath $env:DT_TEST_DM_LOG | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { ([string]$_.content).Contains('before parser-review:') }
    Assert-True (@($heldDm).Count -eq 1 -and ([string]@($heldDm)[0].content) -match 'put it on hold: waiting on the tooling fix for reviewer file access') 'closed director alert preserves the hold reason'
    Invoke-DtJob @('hold', '-RunFolder', $run.folder, '-Operation', 'parser-review', '-Clear') | Out-Null
    Assert-True ($null -eq (Get-Content -Raw -LiteralPath $approvalsPath | ConvertFrom-Json).awaiting.held) 'hold -Clear removes the reason'
    Invoke-DtJob @('approve', '-RunFolder', $run.folder, '-Operation', 'parser-review') | Out-Null
    $prod = Invoke-DtJob @('await-danny', '-RunFolder', $run.folder, '-Operation', 'release-install', '-Message', 'Install the release on production.')
    Assert-True ($prod.alert -eq 'sent' -and (Get-DmCount 'delegate') -eq 3) 'production stop DMs when director is gone'
    Invoke-DtJob @('approve', '-RunFolder', $run.folder, '-Operation', 'release-install') | Out-Null
    $forced = Invoke-DtJob @('await-danny', '-RunFolder', $run.folder, '-Operation', 'vm-snapshot', '-Message', 'Take the snapshot.', '-AlwaysNotify')
    Assert-True ($forced.alert -eq 'sent' -and (Get-DmCount 'delegate') -eq 4) 'AlwaysNotify with a gone director DMs Danny'
    Invoke-DtJob @('approve', '-RunFolder', $run.folder, '-Operation', 'vm-snapshot') | Out-Null
    Invoke-DtJob @('delegate', '-RunFolder', $run.folder, '-Clear') | Out-Null
    Assert-True ($null -eq (Get-Content -Raw -LiteralPath $approvalsPath | ConvertFrom-Json).delegate) 'delegate -Clear removes the delegate'
    Invoke-DtJob @('finish', '-RunFolder', $run.folder) | Out-Null
    $digest = Get-Content -LiteralPath $env:DT_TEST_DM_LOG | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { ([string]$_.content).Contains('run delegate finished') }
    Assert-True (@($digest).Count -eq 1 -and ([string]@($digest)[0].content) -match 'Approved on your behalf: source-repair \(.+ ET, File Sorter session\); parser-review \(.+ ET, File Sorter session\)\.$') "finish sends one digest of delegated approvals ($([string]@($digest)[0].content))"

    # ---- scenario 10c: failed launches honor 2/10/30, stop with one DM, and resume re-arms once.
    Use-Scenario 'retry'
    $run = New-Run -Name 'retry'
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    $t0 = [DateTime]::UtcNow
    $schedule = @(
        @(0, 1), @(60, 1), @(90, 1), @(119, 1), @(121, 2),
        @(300, 2), @(720, 2), @(722, 3),
        @(1800, 3), @(2521, 3), @(2523, 4)
    )
    foreach ($step in $schedule) {
        Write-Utf8 $run.state ((Get-Content -Raw $run.state) -replace '__NEXT_STEP__.*', "__NEXT_STEP__$($step[0])")
        Invoke-Tick -NowUtc $t0.AddSeconds($step[0]) | Out-Null
        Assert-True ((Get-LaunchCount 'retry') -eq $step[1]) "at +$($step[0]) s expected $($step[1]) launches, got $(Get-LaunchCount 'retry')"
    }
    $attempts = @(Get-LaunchRecords $run.folder | Where-Object { $_.type -eq 'launch' })
    Assert-True (($attempts | ForEach-Object { $_.attempt }) -join ',' -eq '1,2,3,4' -and @($attempts | Select-Object -ExpandProperty trigger_seq -Unique).Count -eq 1) 'attempts are numbered per trigger seq'
    Assert-True ((Get-RunState $run.state).run_status -eq 'runnable' -and (Get-DmCount 'retry') -eq 0) 'no stop before the last retry has failed'
    Invoke-Tick -NowUtc $t0.AddSeconds(2600) | Out-Null
    Assert-True ((Get-RunState $run.state).run_status -eq 'awaiting_danny' -and (Get-DmCount 'retry') -eq 1 -and (Get-LaunchCount 'retry') -eq 4) 'after the last failed retry the run stops with one DM'
    $stopDm = Get-Content -LiteralPath $env:DT_TEST_DM_LOG | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { ([string]$_.content).Contains('run retry ') } | Select-Object -First 1
    Assert-True (([string]$stopDm.content).Contains('/dt-build resume retry')) 'the stop DM names resume'
    foreach ($offset in @(2700, 4000, 9000)) { Invoke-Tick -NowUtc $t0.AddSeconds($offset) | Out-Null }
    Assert-True ((Get-LaunchCount 'retry') -eq 4 -and (Get-DmCount 'retry') -eq 1) 'a stopped run stays quiet across ticks'
    Invoke-DtJob @('resume', '-RunFolder', $run.folder) | Out-Null
    Assert-True ((Get-RunState $run.state).run_status -eq 'runnable') 'resume sets runnable'
    Invoke-Tick -NowUtc $t0.AddSeconds(9100) | Out-Null
    Invoke-Tick -NowUtc $t0.AddSeconds(9110) | Out-Null
    Assert-True ((Get-LaunchCount 'retry') -eq 5) 'resume produces exactly one new launch'

    # ---- quota: pinned vendor blocked launches the other host; both blocked launches nothing.
    Use-Scenario 'quota'
    $run = New-Run -Name 'quota-one' -PinnedHost 'claude'
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    $env:DT_TEST_BLOCKED = 'claude'
    Invoke-Tick | Out-Null
    $launch = @(Get-Launches 'quota-one')
    $recorded = @(Get-LaunchRecords $run.folder | Where-Object { $_.type -eq 'launch' })
    Assert-True ($launch.Count -eq 1 -and $launch[0].host -eq 'codex' -and $recorded[0].host -eq 'codex') 'a blocked pinned vendor relaunches on the other host'
    Use-Scenario 'quota-both'
    $run = New-Run -Name 'quota-both' -PinnedHost 'claude'
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    $env:DT_TEST_BLOCKED = 'claude,codex'
    $claudeReset = [DateTime]::UtcNow.AddHours(3)
    $codexReset = [DateTime]::UtcNow.AddHours(1)
    $env:DT_TEST_RESET_CLAUDE = $claudeReset.ToString('o')
    $env:DT_TEST_RESET_CODEX = $codexReset.ToString('o')
    Invoke-Tick | Out-Null
    Invoke-Tick | Out-Null
    $deferred = @(Get-LaunchRecords $run.folder | Where-Object { $_.type -eq 'deferred' })
    Assert-True ((Get-LaunchCount 'quota-both') -eq 0 -and @(Get-LaunchRecords $run.folder | Where-Object { $_.type -eq 'launch' }).Count -eq 0) 'both vendors blocked launches nothing'
    Assert-True ($deferred.Count -eq 1 -and ([DateTime]$deferred[0].resume_after_utc).ToUniversalTime().Ticks -eq $codexReset.Ticks) 'resume_after_utc is the earlier reset, recorded once'
    Assert-True ($deferred[0].reason -match 'claude: 99% used / 1% left, resets .+ ET; codex: 99% used / 1% left, resets .+ ET' -and $deferred[0].reason -notmatch 'T\d{2}:\d{2}') 'deferred quota reason includes both vendors used / left and Eastern resets'
    $env:DT_TEST_BLOCKED = ''

    # ---- both vendors blocked with a stale or missing reset: one deferred row per change, not per tick.
    Use-Scenario 'quota-stale'
    $run = New-Run -Name 'quota-stale' -PinnedHost 'claude'
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    $env:DT_TEST_BLOCKED = 'claude,codex'
    $env:DT_TEST_RESET_CLAUDE = [DateTime]::UtcNow.AddHours(-2).ToString('o')
    $env:DT_TEST_RESET_CODEX = [DateTime]::UtcNow.AddHours(-1).ToString('o')
    $ts = [DateTime]::UtcNow
    foreach ($offset in @(0, 2, 4)) { Invoke-Tick -NowUtc $ts.AddMinutes($offset) | Out-Null }
    Assert-True (@(Get-LaunchRecords $run.folder | Where-Object { $_.type -eq 'deferred' }).Count -eq 1) 'a past reset still reported blocked records one deferred row across ticks'
    $env:DT_TEST_RESET_CLAUDE = ''
    $env:DT_TEST_RESET_CODEX = ''
    foreach ($offset in @(6, 8, 10)) { Invoke-Tick -NowUtc $ts.AddMinutes($offset) | Out-Null }
    $deferred = @(Get-LaunchRecords $run.folder | Where-Object { $_.type -eq 'deferred' })
    Assert-True ($deferred.Count -eq 2 -and $null -eq $deferred[1].resume_after_utc) 'a changed resume time records exactly one new row; unchanged ticks add none'
    Assert-True ((Get-LaunchCount 'quota-stale') -eq 0) 'nothing launches while both vendors stay blocked'
    $env:DT_TEST_BLOCKED = ''

    # ---- a crash right after launch is retried at 2 minutes, without waiting out the 600 s lease.
    Use-Scenario 'crash'
    $run = New-Run -Name 'crash'
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    $tc = [DateTime]::UtcNow
    Invoke-Tick -NowUtc $tc | Out-Null
    $crashLease = Get-Content -Raw -LiteralPath (Join-Path $run.folder 'coordinator.lease') | ConvertFrom-Json
    Assert-True ($crashLease.launched_by -eq 'watcher' -and [bool]$crashLease.pid_start_utc -and ([DateTime]$crashLease.expires_utc).ToUniversalTime() -gt $tc.AddMinutes(5)) 'the launch holds a long lease with the child pid and start time'
    Invoke-Tick -NowUtc $tc.AddSeconds(119) | Out-Null
    Assert-True ((Get-LaunchCount 'crash') -eq 1) 'no retry before 2 minutes'
    Invoke-Tick -NowUtc $tc.AddSeconds(121) | Out-Null
    Assert-True ((Get-LaunchCount 'crash') -eq 2) 'a provably dead coordinator is retried at 2 minutes while its lease is unexpired'

    # ---- a registered managed run with no lease file has no coordinator and launches.
    Use-Scenario 'no-lease'
    $run = New-Run -Name 'no-lease' -NoLease
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    Invoke-Tick | Out-Null
    Assert-True ((Get-LaunchCount 'no-lease') -eq 1) 'a managed run with an unconsumed event and no lease launches'
    $quietRun = New-Run -Name 'no-lease-quiet' -NoLease
    Invoke-Tick | Out-Null
    Assert-True ((Get-LaunchCount 'no-lease-quiet') -eq 0) 'a run with no lease and no unconsumed event launches nothing'

    # ---- a corrupt irreversible.json or context-baseline.json fails only its own step; the run's tick still runs.
    Use-Scenario 'corrupt-steps'
    $run = New-Run -Name 'corrupt-ir' -NoLease
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    Write-Utf8 -Path (Join-Path $run.folder 'irreversible.json') -Content '{ not json'
    $tick = @(Invoke-Tick | Where-Object { $_.run_id -eq 'corrupt-ir' })[0]
    Assert-True ((Get-LaunchCount 'corrupt-ir') -eq 1 -and $tick.action -eq 'launch' -and @($tick.step_errors | Where-Object { $_ -match '^stale irreversible check failed' }).Count -eq 1) "a corrupt irreversible.json still lets the tick launch, and reports the error ($($tick | ConvertTo-Json -Compress))"
    $live = Start-Process -FilePath 'ping.exe' -ArgumentList '-n', '60', '127.0.0.1' @HiddenWindow -PassThru
    try {
        $run = New-Run -Name 'corrupt-baseline' -PinnedHost 'codex' -NoLease
        $liveStart = (Get-Process -Id $live.Id).StartTime.ToUniversalTime().ToString('o')
        $lease = [ordered]@{ coordinator_id = 'mc-live'; host = 'codex'; session_id = $null; pid = $live.Id; pid_start_utc = $liveStart; launched_by = 'watcher'; ttl_sec = 600; acquired_utc = [DateTime]::UtcNow.AddMinutes(-1).ToString('o'); expires_utc = [DateTime]::UtcNow.AddMinutes(9).ToString('o'); released_utc = $null }
        Write-Utf8 -Path (Join-Path $run.folder 'coordinator.lease') -Content ($lease | ConvertTo-Json)
        Write-Utf8 -Path (Join-Path $run.folder 'context-baseline.json') -Content '{ broken'
        $tick = @(Invoke-Tick | Where-Object { $_.run_id -eq 'corrupt-baseline' })[0]
        Assert-True ($tick.action -ne 'error' -and @($tick.step_errors | Where-Object { $_ -match '^context rotation failed' }).Count -eq 1 -and (Get-LaunchCount 'corrupt-baseline') -eq 0 -and -not $live.HasExited) "a corrupt context-baseline.json fails only the rotation step; the tick still decides ($($tick | ConvertTo-Json -Compress))"
    }
    finally { if (-not $live.HasExited) { $live.Kill() } }

    # ---- the same step error on 3 consecutive ticks sends one DM; other runs still tick and the watcher exits 0.
    Use-Scenario 'step-repeat'
    $okRun = New-Run -Name 'step-ok' -NoLease
    Invoke-DtJob @('request-continuation', '-RunFolder', $okRun.folder) | Out-Null
    $live = Start-Process -FilePath 'ping.exe' -ArgumentList '-n', '90', '127.0.0.1' @HiddenWindow -PassThru
    try {
        $run = New-Run -Name 'step-err' -PinnedHost 'codex' -NoLease
        $liveStart = (Get-Process -Id $live.Id).StartTime.ToUniversalTime().ToString('o')
        $lease = [ordered]@{ coordinator_id = 'mc-live'; host = 'codex'; session_id = $null; pid = $live.Id; pid_start_utc = $liveStart; launched_by = 'watcher'; ttl_sec = 600; acquired_utc = [DateTime]::UtcNow.AddMinutes(-1).ToString('o'); expires_utc = [DateTime]::UtcNow.AddMinutes(9).ToString('o'); released_utc = $null }
        Write-Utf8 -Path (Join-Path $run.folder 'coordinator.lease') -Content ($lease | ConvertTo-Json)
        Write-Utf8 -Path (Join-Path $run.folder 'context-baseline.json') -Content '{ broken'
        $ticks = @()
        foreach ($n in 1..4) { $ticks += , @(Invoke-Tick) }
        $errTicks = @($ticks | ForEach-Object { @($_ | Where-Object { $_.run_id -eq 'step-err' })[0] })
        $stepDms = @(Get-Content -LiteralPath $env:DT_TEST_DM_LOG | Where-Object { $_ -match 'run step-err ' -and $_ -match 'same watcher error on 3 ticks in a row' -and $_ -match 'context rotation failed' })
        Assert-True (-not $errTicks[0].PSObject.Properties['step_error_alerts'] -and -not $errTicks[1].PSObject.Properties['step_error_alerts'] -and @($errTicks[2].step_error_alerts)[0].alert -eq 'sent' -and @($errTicks[3].step_error_alerts)[0].alert -eq 'already_sent') "the repeated step error alerts on the third tick only ($($errTicks | ConvertTo-Json -Compress -Depth 5))"
        Assert-True ($stepDms.Count -eq 1 -and (Get-DmCount 'step-err') -eq 1) "a step error repeated on 4 ticks sends exactly one DM ($($stepDms.Count))"
        $okTicks = @($ticks | ForEach-Object { @($_ | Where-Object { $_.run_id -eq 'step-ok' })[0] })
        Assert-True ($okTicks[0].action -eq 'launch' -and (Get-LaunchCount 'step-ok') -ge 1 -and -not $okTicks[0].PSObject.Properties['step_errors'] -and (Get-DmCount 'step-ok') -eq 0) 'another run in the same tick still launches, with no step error or DM'
        $counts = (Get-Content -Raw -LiteralPath (Join-Path $run.folder 'step-errors.json') | ConvertFrom-Json).errors
        Assert-True (@($counts).Count -eq 1 -and [int]@($counts)[0].count -eq 4) 'step-errors.json counts consecutive ticks per error'
        Write-Utf8 -Path (Join-Path $run.folder 'context-baseline.json') -Content '{ "coordinators": {} }'
        Invoke-Tick | Out-Null
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $run.folder 'step-errors.json'))) 'a tick with no step error clears the consecutive count'
        Write-Utf8 -Path (Join-Path $run.folder 'context-baseline.json') -Content '{ broken'
        $again = @(foreach ($n in 1..3) { @(Invoke-Tick | Where-Object { $_.run_id -eq 'step-err' })[0] })
        Assert-True (-not $again[1].PSObject.Properties['step_error_alerts'] -and @($again[2].step_error_alerts)[0].alert -eq 'already_sent' -and (Get-DmCount 'step-err') -eq 1) 'an interrupted streak starts over, and the same error on the same run is never sent twice'
    }
    finally { if (-not $live.HasExited) { $live.Kill() } }

    # ---- successful kills leave best-effort handoff evidence before requesting continuation.
    foreach ($mode in @('automatic', 'empty-trees', 'existing', 'unreadable')) {
        $name = "handoff-$mode"
        Use-Scenario $name
        $hf = Start-RotationFixture -Name $name
        $notePath = Join-Path $hf.folder "coordinator-handoff-$($hf.coordinator_id).md"
        $launchTime = [DateTime]::UtcNow.AddMinutes(-1)
        Write-Utf8 -Path (Join-Path $hf.folder 'launches.jsonl') -Content (([ordered]@{ type = 'launch'; coordinator_id = $hf.coordinator_id; launched_utc = $launchTime.ToString('o'); trigger_seq = 1; launcher_exit = 0; host = 'codex'; attempt = 1; pid = $hf.child } | ConvertTo-Json -Compress) + "`n")
        $seed = ". '$dtJob'; Add-DtJobEvent -RunFolder '$($hf.folder)' -JobId 'j-running' -Type 'started' -Status 'running' -Reason 'working on tests'; Add-DtJobEvent -RunFolder '$($hf.folder)' -JobId 'j-done' -Type 'completed' -Status 'succeeded' -Reason 'checks passed'"
        & pwsh -NoProfile -Command $seed | Out-Null
        Write-Utf8 -Path (Join-Path $hf.folder 'approvals.json') -Content '{ "awaiting": { "operation": "merge", "message": "Waiting for Danny" }, "approvals": [] }'
        if ($mode -eq 'automatic') {
            Write-Utf8 -Path (Join-Path $hf.folder 'worktrees.jsonl') -Content (([ordered]@{ ts_utc = $launchTime.ToString('o'); coordinator_id = $hf.coordinator_id; path = (Join-Path $tempRoot 'coordinator-tree'); branch = 'feat/reuse'; command = 'git worktree add coordinator-tree -b feat/reuse' } | ConvertTo-Json -Compress) + "`n")
            $readRows = @(foreach ($index in 1..6) {
                foreach ($number in 1..(7 - $index)) { [ordered]@{ ts_utc = $launchTime.ToString('o'); coordinator_id = $hf.coordinator_id; path = "d:/fixture/read-$index.json" } | ConvertTo-Json -Compress }
            })
            $readRows += [ordered]@{ ts_utc = $launchTime.ToString('o'); coordinator_id = 'other'; path = 'd:/fixture/other.json' } | ConvertTo-Json -Compress
            Write-Utf8 -Path (Join-Path $hf.folder 'hook-reads.jsonl') -Content ($readRows -join "`n")
        }
        Write-Utf8 -Path (Join-Path $hf.folder "coordinator-$($hf.coordinator_id).log") -Content ("old activity`n" + ('x' * 4000) + "`nlast activity: testing handoff`n")
        if ($mode -eq 'existing') { Write-Utf8 -Path $notePath -Content '# Coordinator-written handoff: keep me' }
        # Only the writer sees the injected read failure; rotation's own ledger reads stay available.
        $stubs = if ($mode -eq 'unreadable') { '$script:realRead = ${function:Read-DtJobText}; function Read-DtJobText { param([string]$Path) if ($Path.EndsWith("events.jsonl") -and @(Get-PSCallStack | Where-Object { $_.FunctionName -eq "Write-WatcherKillHandoff" }).Count) { throw "events unreadable" }; & $script:realRead -Path $Path }' } else { '' }
        $tick = Invoke-StubbedRun -RunFolder $hf.folder -Stubs $stubs
        $rotations = @(Get-Content -LiteralPath (Join-Path $hf.folder 'rotations.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
        $continuations = @(Get-Content -LiteralPath (Join-Path $hf.folder 'jobs/events.jsonl') | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.type -eq 'continuation_requested' -and $_.reason -eq 'context_rotation' })
        Assert-True ($rotations.Count -eq 1 -and $continuations.Count -eq 1 -and $tick.action -eq 'launch') "$mode handoff leaves rotation and continuation working"
        if ($mode -in @('automatic', 'empty-trees')) {
            $note = Get-Content -Raw -LiteralPath $notePath
            Assert-True ($note.StartsWith("# Automatic handoff: $($hf.coordinator_id) (written by the watcher)") -and $note.Contains('j-running: running; working on tests') -and $note.Contains('merge: Waiting for Danny') -and $note.Contains('last activity: testing handoff')) 'kill note names coordinator, active job, pending operation and log activity'
            Assert-True ($note.Length -le 6000 -and -not $note.Contains('old activity') -and $note.Contains('j-done: succeeded; checks passed') -and $note.Contains('continuation_requested: runnable') -and $note -match 'Kill time: \d{1,2}:\d{2} [AP]M ET; launch time: \d{1,2}:\d{2} [AP]M ET' -and $note.Contains('Latest checkpoint:')) 'kill note is bounded, keeps log tail and includes episode and Eastern times'
            Assert-True ((Get-Item -LiteralPath $notePath).LastWriteTimeUtc -le (ConvertTo-TestUtc $continuations[0].ts_utc)) 'handoff exists before continuation is recorded'
            if ($mode -eq 'automatic') {
                Assert-True ($note.Contains("## repeat_reads`n- 6x d:/fixture/read-1.json`n- 5x d:/fixture/read-2.json") -and $note.Contains('- 2x d:/fixture/read-5.json') -and -not $note.Contains('read-6.json') -and -not $note.Contains('other.json')) 'kill note lists the top five paths by count for only the killed coordinator'
            }
            else { Assert-True ($note.Contains("## repeat_reads`nnone")) 'kill note with no hook read ledger says none' }
            if ($mode -eq 'automatic') { Assert-True ($note -match '(?s)## Pending approval.*## Worktrees\n- .*coordinator-tree \[feat/reuse\] recorded created \d{1,2}:\d{2} [AP]M ET.*## Last activity') 'kill handoff lists the killed coordinator worktree between approval and activity' }
            else { Assert-True ($note.Contains("## Worktrees`nnone")) 'kill handoff with no recorded or live trees says none' }
        }
        elseif ($mode -eq 'existing') { Assert-True ((Get-Content -Raw -LiteralPath $notePath) -ceq '# Coordinator-written handoff: keep me') 'kill preserves coordinator-written handoff' }
        else { Assert-True (-not (Test-Path -LiteralPath $notePath)) 'writer failure skips the note without blocking rotation' }
    }

    # ---- a rotation kill that leaves the codex child alive holds the run until every survivor is gone.
    Use-Scenario 'kill-episode'
    $killLog = Join-Path $tempRoot 'kill-calls.txt'
    $env:DT_TEST_KILL_LOG = $killLog
    $rootOnlyStub = 'function Stop-WatcherProcessTree { param([int]$ProcessId) [System.IO.File]::AppendAllText($env:DT_TEST_KILL_LOG, "$ProcessId`n"); if ($ProcessId -eq [int]$env:DT_TEST_KILLABLE) { Stop-Process -Id $ProcessId -Force; Start-Sleep -Milliseconds 500 } }'
    $ep = Start-RotationFixture -Name 'kill-episode'
    $env:DT_TEST_KILLABLE = [string]$ep.child
    $killFailedPath = Join-Path $ep.folder 'kill-failed.json'
    $first = Invoke-StubbedRun -RunFolder $ep.folder -Stubs $rootOnlyStub
    Assert-True (-not (Test-Alive $ep.child) -and (Test-Alive $ep.grandchild) -and [string]$first.rotation -match "^rotation kill failed: $($ep.coordinator_id) pid [0-9, ]*(?<![0-9])$($ep.grandchild)(?![0-9])[0-9, ]* still running" -and [string]$first.rotation -notmatch "(?<![0-9])$($ep.child)(?![0-9])" -and $first.action -eq 'none' -and (Get-LaunchCount 'kill-episode') -eq 0) "root dead, child alive: the tick that opens the episode launches nothing ($($first | ConvertTo-Json -Compress -Depth 5))"
    $episode = Get-Content -Raw -LiteralPath $killFailedPath | ConvertFrom-Json
    $grandStart = (Get-Process -Id $ep.grandchild).StartTime.ToUniversalTime()
    $grandRow = @(@($episode.survivors) | Where-Object { [int]$_.pid -eq $ep.grandchild })
    Assert-True ($episode.coordinator_id -eq $ep.coordinator_id -and $episode.first_seen_utc -and $grandRow.Count -eq 1 -and (Test-SameStart (ConvertTo-TestUtc $grandRow[0].start_utc) $grandStart) -and @(@($episode.survivors) | Where-Object { [int]$_.pid -eq $ep.child }).Count -eq 0) "kill-failed.json lists the survivor pid with its start time, the coordinator, and first_seen_utc ($($episode | ConvertTo-Json -Compress -Depth 5))"
    Remove-Item -LiteralPath $killLog -Force -ErrorAction SilentlyContinue
    $later = @(foreach ($n in 1..2) { Invoke-StubbedRun -RunFolder $ep.folder -Stubs $rootOnlyStub })
    $retried = @(Get-Content -LiteralPath $killLog | Where-Object { $_ } | ForEach-Object { [int]$_ })
    Assert-True (@($later | Where-Object { $_.action -ne 'none' -or [string]$_.rotation -notmatch 'rotation kill failed' }).Count -eq 0 -and (Get-LaunchCount 'kill-episode') -eq 0 -and (Test-Path -LiteralPath $killFailedPath)) "while the survivor lives, later ticks launch nothing ($($later | ConvertTo-Json -Compress -Depth 5))"
    Assert-True (@($retried | Where-Object { $_ -eq $ep.grandchild }).Count -eq 2 -and @($retried | Where-Object { $_ -eq $ep.child }).Count -eq 0) "each later tick retries the survivor's tree kill, never the dead root ($($retried -join ','))"
    Assert-True ((Get-DmCount 'kill-episode') -eq 1 -and [string]$later[-1].rotation -match 'alert already_sent') 'one DM for the whole kill-failed episode'
    $leaseMid = Get-Content -Raw -LiteralPath (Join-Path $ep.folder 'coordinator.lease') | ConvertFrom-Json
    Assert-True (-not $leaseMid.released_utc -and @(Get-Content -LiteralPath (Join-Path $ep.folder 'jobs/events.jsonl') | Where-Object { $_ -match 'context_rotation' }).Count -eq 0) 'the lease stays held and no continuation is requested while the survivor lives'
    Stop-Process -Id $ep.grandchild -Force
    Start-Sleep -Milliseconds 500
    $resolved = Invoke-StubbedRun -RunFolder $ep.folder -Stubs $rootOnlyStub
    $leaseAfter = Get-Content -Raw -LiteralPath (Join-Path $ep.folder 'coordinator.lease') | ConvertFrom-Json
    Assert-True ([string]$resolved.rotation -match '^rotation kill confirmed' -and -not (Test-Path -LiteralPath $killFailedPath) -and $resolved.action -eq 'launch' -and (Get-LaunchCount 'kill-episode') -eq 1) "once the survivor is gone the file is removed and exactly one coordinator launches ($($resolved | ConvertTo-Json -Compress -Depth 5))"
    Assert-True (@(Get-Content -LiteralPath (Join-Path $ep.folder 'jobs/events.jsonl') | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.type -eq 'continuation_requested' -and $_.reason -eq 'context_rotation' }).Count -eq 1 -and $leaseAfter.coordinator_id -ne $ep.coordinator_id) 'the old lease was released and one continuation_requested appended before the relaunch'
    Invoke-StubbedRun -RunFolder $ep.folder -Stubs $rootOnlyStub | Out-Null
    Invoke-Tick | Out-Null
    Assert-True ((Get-LaunchCount 'kill-episode') -eq 1 -and (Get-DmCount 'kill-episode') -eq 1) 'later ticks start no second coordinator and send no second DM'

    # ---- a failed descendant snapshot still kills the root tree but holds the run as an unconfirmed kill.
    Use-Scenario 'snapshot-fail'
    $sf = Start-RotationFixture -Name 'snapshot-fail'
    $snapshotStub = 'function Get-WatcherDescendantProcesses { param([int]$ProcessId) throw "CIM unavailable" }'
    $sfFirst = Invoke-StubbedRun -RunFolder $sf.folder -Stubs $snapshotStub
    Start-Sleep -Milliseconds 500
    $sfEpisode = Get-Content -Raw -LiteralPath (Join-Path $sf.folder 'kill-failed.json') | ConvertFrom-Json
    Assert-True (-not (Test-Alive $sf.child) -and -not (Test-Alive $sf.grandchild)) 'with no descendant snapshot the root tree is still killed'
    Assert-True ($sfFirst.action -eq 'none' -and (Get-LaunchCount 'snapshot-fail') -eq 0 -and [string]$sfFirst.rotation -match "^rotation kill failed: $($sf.coordinator_id) pid $($sf.child) " -and [string]$sfFirst.rotation -match 'descendant snapshot failed: CIM unavailable' -and @($sfEpisode.survivors).Count -eq 1 -and [int]@($sfEpisode.survivors)[0].pid -eq $sf.child) "an unconfirmed kill opens a kill-failed episode listing the root pid ($($sfFirst | ConvertTo-Json -Compress -Depth 5))"
    Assert-True ((Get-DmCount 'snapshot-fail') -eq 1) 'an unconfirmed kill sends one DM'
    $sfNext = Invoke-StubbedRun -RunFolder $sf.folder -Stubs $snapshotStub
    Assert-True ([string]$sfNext.rotation -match '^rotation kill confirmed' -and $sfNext.action -eq 'launch' -and (Get-LaunchCount 'snapshot-fail') -eq 1 -and -not (Test-Path -LiteralPath (Join-Path $sf.folder 'kill-failed.json'))) "the next tick finds the root gone and hands the run to exactly one new coordinator ($($sfNext | ConvertTo-Json -Compress -Depth 5))"

    # ---- a descendant missed by the first snapshot that survives the kill is found by the second and holds the run.
    Use-Scenario 'late-descendant'
    $ld = Start-RotationFixture -Name 'late-descendant'
    $env:DT_TEST_KILLABLE = [string]$ld.child
    $lateStub = $rootOnlyStub + '; $script:snapshotCalls = 0; $script:realDescendants = ${function:Get-WatcherDescendantProcesses}; function Get-WatcherDescendantProcesses { param([int]$ProcessId, $StartUtc) if (-not $script:snapshotCalls) { $script:snapshotCalls = 1; return @() } & $script:realDescendants @PSBoundParameters }'
    $ldFirst = Invoke-StubbedRun -RunFolder $ld.folder -Stubs $lateStub
    $ldEpisodePath = Join-Path $ld.folder 'kill-failed.json'
    $ldEpisode = if (Test-Path -LiteralPath $ldEpisodePath) { Get-Content -Raw -LiteralPath $ldEpisodePath | ConvertFrom-Json } else { $null }
    Assert-True (-not (Test-Alive $ld.child) -and (Test-Alive $ld.grandchild) -and $null -ne $ldEpisode -and @(@($ldEpisode.survivors) | Where-Object { [int]$_.pid -eq $ld.grandchild }).Count -eq 1 -and $ldFirst.action -eq 'none' -and (Get-LaunchCount 'late-descendant') -eq 0) "a survivor missing from the first snapshot is added to the episode by the snapshot after the kill ($($ldFirst | ConvertTo-Json -Compress -Depth 5))"
    Stop-Process -Id $ld.grandchild -Force -ErrorAction SilentlyContinue

    # ---- a corrupt kill-failed.json: the repeated-error DM names the file and says relaunch is held.
    Use-Scenario 'kill-failed-corrupt'
    $kc = New-Run -Name 'kf-corrupt' -PinnedHost 'codex' -NoLease
    Invoke-DtJob @('request-continuation', '-RunFolder', $kc.folder) | Out-Null
    $kcPath = Join-Path $kc.folder 'kill-failed.json'
    Write-Utf8 -Path $kcPath -Content '{ broken'
    $kcTicks = @(foreach ($n in 1..3) { @(Invoke-Tick | Where-Object { $_.run_id -eq 'kf-corrupt' })[0] })
    $kcDms = @(Get-Content -LiteralPath $env:DT_TEST_DM_LOG | ForEach-Object { [string]($_ | ConvertFrom-Json).content } | Where-Object { $_.Contains('run kf-corrupt ') })
    Assert-True (@($kcTicks[0].step_errors | Where-Object { $_.Contains("kill-failed.json ($kcPath)") }).Count -eq 1 -and (Get-LaunchCount 'kf-corrupt') -eq 0) "a corrupt kill-failed.json is reported as that file's step error and launches nothing ($($kcTicks[0] | ConvertTo-Json -Compress -Depth 5))"
    Assert-True ($kcDms.Count -eq 1 -and $kcDms[0].Contains($kcPath) -and $kcDms[0].Contains('Relaunch is held for this run while kill-failed.json exists') -and -not $kcDms[0].Contains('relaunch and stop checks still run')) "the repeated-error DM names kill-failed.json and says relaunch is held ($($kcDms -join ' | '))"

    # ---- ending a kill-failed episode is idempotent: a failed removal or a repeated completion appends nothing.
    Use-Scenario 'complete-idempotent'
    $ci = New-Run -Name 'complete-idem' -PinnedHost 'codex'
    $ciPath = Join-Path $ci.folder 'kill-failed.json'
    Write-Utf8 -Path $ciPath -Content '{ "coordinator_id": "old-coordinator", "survivors": [] }'
    $ciEvents = Join-Path $ci.folder 'jobs/events.jsonl'
    $countRotations = { if (Test-Path -LiteralPath $ciEvents) { @(Get-Content -LiteralPath $ciEvents | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.type -eq 'continuation_requested' -and $_.reason -eq 'context_rotation' }).Count } else { 0 } }
    $complete = ". '$watcher'; try { Complete-WatcherRotation -Entry (Get-DtJobRegistryEntry -RunFolder '$($ci.folder)') -CoordinatorId 'old-coordinator' -NowUtc ([DateTime]::UtcNow) -KillFailedPath '$ciPath'; 'ok' } catch { 'threw' }"
    # Windows: an open handle without delete sharing blocks the removal. Linux unlinks open files, so a
    # read-only run folder blocks it instead (the run lock lives under jobs/locks, which stays writable).
    if ($IsWindows) {
        $held = [System.IO.File]::Open($ciPath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::None)
        try { $blocked = @(& pwsh -NoProfile -Command $complete)[-1] }
        finally { $held.Dispose() }
    }
    else {
        & chmod a-w $ci.folder
        try { $blocked = @(& pwsh -NoProfile -Command $complete)[-1] }
        finally { & chmod u+w $ci.folder }
    }
    $ciLease = Get-Content -Raw -LiteralPath (Join-Path $ci.folder 'coordinator.lease') | ConvertFrom-Json
    Assert-True ($blocked -eq 'threw' -and (& $countRotations) -eq 0 -and (Test-Path -LiteralPath $ciPath) -and -not $ciLease.released_utc) "a kill-failed.json that cannot be removed leaves the lease held and appends nothing ($blocked)"
    $done = @(foreach ($n in 1..2) { @(& pwsh -NoProfile -Command $complete)[-1] })
    $ciLease = Get-Content -Raw -LiteralPath (Join-Path $ci.folder 'coordinator.lease') | ConvertFrom-Json
    Assert-True (($done -join ',') -eq 'ok,ok' -and (& $countRotations) -eq 1 -and -not (Test-Path -LiteralPath $ciPath) -and $ciLease.released_utc) "the first completion removes the file, releases the lease, and appends one continuation; a repeat appends nothing ($($done -join ','), $(& $countRotations))"

    # ---- a live watcher-launched pid is not replaced, even with its lease expired.
    Use-Scenario 'live-pid'
    $run = New-Run -Name 'live-pid'
    $selfStart = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o')
    Write-Lease -RunFolder $run.folder -LaunchedBy 'watcher' -LeasePid $PID -PidStartUtc $selfStart -CoordinatorId 'mc-live'
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    $live = @(Invoke-Tick)
    Assert-True ((Get-LaunchCount 'live-pid') -eq 0 -and $live[0].detail -eq 'coordinator process alive') 'a live watcher-launched coordinator is never replaced'
    $refused = Invoke-DtJobExpectFail @('lease', '-RunFolder', $run.folder, '-Action', 'acquire', '-CoordinatorId', 'danny-session', '-LaunchedBy', 'interactive')
    Assert-True ($refused.exit -ne 0 -and $refused.text -match 'DT_JOB_LEASE_HELD' -and $refused.text -match 'still running') 'acquire is refused while a live watcher-launched pid holds an expired lease'

    # ---- coordinator.lock busy skips the tick.
    Use-Scenario 'busy'
    $run = New-Run -Name 'busy'
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    $held = [System.IO.File]::Open((Join-Path $run.folder 'coordinator.lock'), [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
    try { $busy = @(Invoke-Tick) }
    finally { $held.Dispose() }
    Assert-True ($busy[0].detail -eq 'coordinator lock busy' -and (Get-LaunchCount 'busy') -eq 0 -and @(Get-LaunchRecords $run.folder).Count -eq 0) 'a busy coordinator lock skips the tick'
    Invoke-Tick | Out-Null
    Assert-True ((Get-LaunchCount 'busy') -eq 1) 'the next tick launches once the lock is free'

    # ---- state changed between the unlocked decision and the locked recheck aborts the launch.
    Use-Scenario 'changed'
    $run = New-Run -Name 'changed'
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    $probe = Join-Path $tempRoot 'changed-under-lock.ps1'
    Write-Utf8 -Path $probe -Content @'
param([string]$WatcherScript)
. $WatcherScript
$entry = @(Get-DtJobRegistryRuns)[0]
$script:decisionCalls = 0
$original = ${function:Get-WatcherDecision}
function Get-WatcherDecision {
    param($Entry, $NowUtc)
    $script:decisionCalls++
    # Between the unlocked decision and the recheck, a coordinator consumes the trigger.
    if ($script:decisionCalls -eq 2) {
        Invoke-DtJobLocked -RunFolder $Entry.run_folder -Action { Set-DtJobRunState -BuildStatePath $Entry.build_state_path -Cursor (Get-DtJobLastEventSeq -RunFolder $Entry.run_folder) }
    }
    & $original -Entry $Entry -NowUtc $NowUtc
}
Invoke-WatcherRun -Entry $entry | ConvertTo-Json -Compress
'@
    $changed = (& pwsh -NoProfile -File $probe -WatcherScript $watcher | Select-Object -Last 1) | ConvertFrom-Json
    Assert-True ($changed.action -eq 'none' -and $changed.detail -like 'changed under lock*' -and (Get-LaunchCount 'changed') -eq 0 -and @(Get-LaunchRecords $run.folder).Count -eq 0) "a change under the lock aborts the launch ($($changed.detail))"

    # ---- a launcher that exits non-zero counts as a failed attempt and is retried on schedule.
    Use-Scenario 'launcher-fail'
    $run = New-Run -Name 'launcher-fail'
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    $env:DT_TEST_LAUNCH_FAIL = '1'
    $tf = [DateTime]::UtcNow
    try {
        Invoke-Tick -NowUtc $tf | Out-Null
        Invoke-Tick -NowUtc $tf.AddSeconds(60) | Out-Null
    }
    finally { Remove-Item Env:DT_TEST_LAUNCH_FAIL -ErrorAction SilentlyContinue }
    $failed = @(Get-LaunchRecords $run.folder | Where-Object { $_.type -eq 'launch' })
    $failLease = Get-Content -Raw -LiteralPath (Join-Path $run.folder 'coordinator.lease') | ConvertFrom-Json
    Assert-True ($failed.Count -eq 1 -and $failed[0].launcher_exit -eq 1 -and $null -eq $failed[0].pid -and (Get-LaunchCount 'launcher-fail') -eq 0) 'a failed launcher is recorded as attempt 1 with its exit code and no child'
    Assert-True ([bool]$failLease.released_utc -and $failLease.coordinator_id -eq $failed[0].coordinator_id) 'the failed launcher released the lease it took'
    Invoke-Tick -NowUtc $tf.AddSeconds(121) | Out-Null
    $failed = @(Get-LaunchRecords $run.folder | Where-Object { $_.type -eq 'launch' })
    Assert-True ($failed.Count -eq 2 -and $failed[1].attempt -eq 2 -and (Get-LaunchCount 'launcher-fail') -eq 1) 'the failed attempt is retried at 2 minutes'

    # ---- an interactive acquire racing a launch: exactly one holder, no orphan child.
    Use-Scenario 'race'
    $run = New-Run -Name 'race'
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    $env:DT_TEST_LIVE_CHILD = '1'
    $env:DT_TEST_LAUNCH_SLEEP_MS = '4000'
    $tickOut = Join-Path $tempRoot 'race-tick.txt'
    try {
        $background = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-File', "`"$watcher`"") -RedirectStandardOutput $tickOut @HiddenWindow -PassThru
        $marker = Join-Path $run.folder 'fake-launcher-started'
        $deadline = [DateTime]::UtcNow.AddSeconds(60)
        while (-not (Test-Path -LiteralPath $marker) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 100 }
        Assert-True (Test-Path -LiteralPath $marker) 'the watcher reached its launcher'
        # The launcher is between the watcher's locked recheck and its own lease acquire: Danny resumes now.
        $raceStart = [DateTime]::UtcNow
        $interactive = Invoke-DtJobExpectFail @('lease', '-RunFolder', $run.folder, '-Action', 'acquire', '-CoordinatorId', 'danny-session', '-LaunchedBy', 'interactive')
        $raceWait = ([DateTime]::UtcNow - $raceStart).TotalSeconds
        $background.WaitForExit(60000) | Out-Null
        $background = $null
    }
    finally {
        Remove-Item Env:DT_TEST_LIVE_CHILD, Env:DT_TEST_LAUNCH_SLEEP_MS -ErrorAction SilentlyContinue
    }
    $spawns = @(Get-Launches 'race')
    $raceLease = Get-Content -Raw -LiteralPath (Join-Path $run.folder 'coordinator.lease') | ConvertFrom-Json
    Assert-True ($interactive.exit -ne 0 -and $interactive.text -match 'DT_JOB_LEASE_HELD') "the interactive acquire is refused ($($interactive.text))"
    Assert-True ($raceWait -ge 2) "the interactive acquire waited on coordinator.lock until the launch finished ($raceWait s)"
    Assert-True ($spawns.Count -eq 1 -and $raceLease.coordinator_id -eq $spawns[0].coordinator_id -and $raceLease.pid -eq $spawns[0].pid -and $raceLease.launched_by -eq 'watcher') 'exactly one holder: the one spawned child holds the lease'
    $childStart = Get-Process -Id ([int]$raceLease.pid) -ErrorAction SilentlyContinue
    Assert-True ($null -ne $childStart -and (Test-SameStart ([DateTime]$raceLease.pid_start_utc).ToUniversalTime() $childStart.StartTime.ToUniversalTime())) 'the lease records the live child pid and its start time'
    # Expire the lease while the child lives: acquire is still refused.
    $raceLease.expires_utc = [DateTime]::UtcNow.AddMinutes(-1).ToString('o')
    Write-Utf8 -Path (Join-Path $run.folder 'coordinator.lease') -Content ($raceLease | ConvertTo-Json)
    $expiredLive = Invoke-DtJobExpectFail @('lease', '-RunFolder', $run.folder, '-Action', 'acquire', '-CoordinatorId', 'danny-session', '-LaunchedBy', 'interactive')
    Assert-True ($expiredLive.exit -ne 0 -and $expiredLive.text -match 'still running') 'an expired lease whose watcher-launched pid lives still refuses acquire'
    Stop-Process -Id ([int]$raceLease.pid) -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 300
    $takeover = Invoke-DtJob @('lease', '-RunFolder', $run.folder, '-Action', 'acquire', '-CoordinatorId', 'danny-session', '-LaunchedBy', 'interactive')
    Assert-True ($takeover.coordinator_id -eq 'danny-session') 'once the child is gone the interactive acquire succeeds'

    # ---- coordinators and jobs cannot approve or resume; the operator can.
    Use-Scenario 'operator'
    $run = New-Run -Name 'operator'
    Invoke-DtJob @('await-danny', '-RunFolder', $run.folder, '-Operation', 'merge', '-Message', 'Ready.') | Out-Null
    $env:DT_BUILD_COORDINATOR_ID = 'mc-self'
    try {
        $selfApprove = Invoke-DtJobExpectFail @('approve', '-RunFolder', $run.folder, '-Operation', 'merge')
        $selfResume = Invoke-DtJobExpectFail @('resume', '-RunFolder', $run.folder)
    }
    finally { Remove-Item Env:DT_BUILD_COORDINATOR_ID -ErrorAction SilentlyContinue }
    $approvals = Get-Content -Raw -LiteralPath (Join-Path $run.folder 'approvals.json') | ConvertFrom-Json
    Assert-True ($selfApprove.exit -ne 0 -and $selfApprove.text -match 'DT_JOB_OPERATOR_ONLY' -and @($approvals.approvals).Count -eq 0 -and (Get-RunState $run.state).run_status -eq 'awaiting_danny') 'approve with DT_BUILD_COORDINATOR_ID set is refused and records nothing'
    Assert-True ($selfResume.exit -ne 0 -and $selfResume.text -match 'DT_JOB_OPERATOR_ONLY') 'resume with DT_BUILD_COORDINATOR_ID set is refused'
    $inJob = Invoke-DtJob @('start', '-RunFolder', $run.folder, '-Command', "`$o = (& pwsh -NoProfile -File '$dtJob' approve -RunFolder '$($run.folder)' -Operation merge 2>&1 | ForEach-Object { [string]`$_ }) -join ' '; `$r = (& pwsh -NoProfile -File '$dtJob' resume -RunFolder '$($run.folder)' 2>&1 | ForEach-Object { [string]`$_ }) -join ' '; 'approve=' + `$o + ' resume=' + `$r")
    Invoke-DtJob @('wait', '-RunFolder', $run.folder, '-JobId', $inJob.job_id, '-All', '-TimeoutSec', '90') | Out-Null
    $inJobOut = Get-Content -Raw -LiteralPath (Join-Path $run.folder "jobs/$($inJob.job_id)/stdout.log")
    # A non-tty child pwsh renders the error in ConciseView: ANSI colour codes and wrapped "     | " lines
    # at about 80 columns (Linux). Normalize before matching so the wrap point cannot split the phrase.
    $inJobOut = [regex]::Replace([regex]::Replace(($inJobOut -replace "\x1b\[[0-9;]*m", ''), '\s+\|\s+', ' '), '\s+', ' ')
    Assert-True ($inJobOut -match "DT_JOB_OPERATOR_ONLY: approve is an operator command for the launching session; it cannot run inside dt-job" -and $inJobOut -match "DT_JOB_OPERATOR_ONLY: resume is an operator command for the launching session; it cannot run inside dt-job") "approve and resume inside a dt-job job are refused ($($inJobOut.Substring(0, [Math]::Min(600, $inJobOut.Length))))"
    Assert-True ((Get-RunState $run.state).run_status -eq 'awaiting_danny') 'a job cannot release the boundary'
    $operatorOk = Invoke-DtJob @('approve', '-RunFolder', $run.folder, '-Operation', 'merge')
    Assert-True ($operatorOk.run_status -eq 'runnable') 'the operator path still approves'

    # ---- jobs never inherit the coordinator identity.
    $env:DT_BUILD_COORDINATOR_ID = 'mc-parent'
    $savedLean = $env:DT_BUILD_LEAN_BOOTSTRAP
    $env:DT_BUILD_LEAN_BOOTSTRAP = '1'
    try { $envJob = Invoke-DtJob @('start', '-RunFolder', $run.folder, '-PassEnv', 'DT_BUILD_LEAN_BOOTSTRAP', '-Command', "'coord=[{0}] job=[{1}] lean=[{2}]' -f `$env:DT_BUILD_COORDINATOR_ID, `$env:DT_JOB_ID, `$env:DT_BUILD_LEAN_BOOTSTRAP") }
    finally { Remove-Item Env:DT_BUILD_COORDINATOR_ID -ErrorAction SilentlyContinue; $env:DT_BUILD_LEAN_BOOTSTRAP = $savedLean }
    Invoke-DtJob @('wait', '-RunFolder', $run.folder, '-JobId', $envJob.job_id, '-All', '-TimeoutSec', '60') | Out-Null
    $envOut = (Get-Content -Raw -LiteralPath (Join-Path $run.folder "jobs/$($envJob.job_id)/stdout.log")).Trim()
    $envSpec = Get-Content -Raw -LiteralPath (Join-Path $run.folder "jobs/$($envJob.job_id)/spec.json") | ConvertFrom-Json
    Assert-True ($envOut -eq "coord=[] job=[$($envJob.job_id)] lean=[]" -and -not $envSpec.environment.PSObject.Properties['DT_BUILD_COORDINATOR_ID'] -and -not $envSpec.environment.PSObject.Properties['DT_BUILD_LEAN_BOOTSTRAP']) "coordinator identity and lean bootstrap are not passed to jobs, even through PassEnv ($envOut)"

    # ---- every approval boundary DMs; a repeat of the same boundary does not.
    Use-Scenario 'boundaries'
    $run = New-Run -Name 'boundaries'
    $first = Invoke-DtJob @('await-danny', '-RunFolder', $run.folder, '-Operation', 'merge', '-Message', 'M01 ready.')
    $firstRepeat = Invoke-DtJob @('await-danny', '-RunFolder', $run.folder, '-Operation', 'merge', '-Message', 'M01 ready.')
    $tbd = [DateTime]::UtcNow
    foreach ($offset in @(0, 2, 4)) { Invoke-Tick -NowUtc $tbd.AddMinutes($offset) | Out-Null }
    Assert-True ($first.alert -eq 'sent' -and $firstRepeat.alert -eq 'already_sent' -and $firstRepeat.await_seq -eq $first.await_seq -and (Get-DmCount 'boundaries') -eq 1) 'the same boundary sends one DM across repeats and ticks'
    Invoke-DtJob @('approve', '-RunFolder', $run.folder, '-Operation', 'merge') | Out-Null
    $second = Invoke-DtJob @('await-danny', '-RunFolder', $run.folder, '-Operation', 'merge', '-Message', 'M02 ready.')
    foreach ($offset in @(6, 8)) { Invoke-Tick -NowUtc $tbd.AddMinutes($offset) | Out-Null }
    $keys = @(Get-Content -LiteralPath (Join-Path $run.folder 'notifications.jsonl') | ForEach-Object { ($_ | ConvertFrom-Json).key })
    Assert-True ($second.alert -eq 'sent' -and $second.await_seq -gt $first.await_seq -and (Get-DmCount 'boundaries') -eq 2) 'a second boundary for the same operation sends a new DM'
    Assert-True (($keys -join '|') -eq "dt-build:boundaries:awaiting:merge:$($first.await_seq)|dt-build:boundaries:awaiting:merge:$($second.await_seq)") 'the DM key carries the await event seq'

    # ---- an approval DM that failed to send is retried on later ticks until delivered.
    Use-Scenario 'dm-retry'
    $run = New-Run -Name 'dm-retry'
    $env:DT_TEST_DM_FAIL = '1'
    $tr = [DateTime]::UtcNow
    try {
        $failedAwait = Invoke-DtJob @('await-danny', '-RunFolder', $run.folder, '-Operation', 'push', '-Message', 'Push ready.')
        Invoke-Tick -NowUtc $tr | Out-Null
    }
    finally { Remove-Item Env:DT_TEST_DM_FAIL -ErrorAction SilentlyContinue }
    $pending = @(Get-Content -LiteralPath (Join-Path $run.folder 'notifications.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
    Assert-True ($failedAwait.alert -eq 'failed' -and (Get-DmCount 'dm-retry') -eq 0 -and $pending.Count -eq 1 -and $pending[0].status -eq 'pending') 'a failed approval DM is recorded as pending'
    foreach ($offset in @(2, 4, 6)) { Invoke-Tick -NowUtc $tr.AddMinutes($offset) | Out-Null }
    $rowsAfter = @(Get-Content -LiteralPath (Join-Path $run.folder 'notifications.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
    Assert-True ((Get-DmCount 'dm-retry') -eq 1 -and @($rowsAfter | Where-Object { $_.status -eq 'delivered' }).Count -eq 1) 'a later tick delivers it exactly once'

    # ---- eight productive rotations in an hour exceed the old cap without pausing (legacy and new rows).
    foreach ($progressType in @('completed', 'launched')) {
        Use-Scenario "healthy-$progressType"
        $run = New-Run -Name "healthy-$progressType" -NoLease
        $now = [DateTime]::UtcNow
        Seed-RotationHistory -Run $run -Count 8 -NowUtc $now -ProgressType $progressType
        $tick = @(Invoke-Tick -NowUtc $now)[0]
        Assert-True ($tick.action -eq 'launch' -and (Get-RunState $run.state).run_status -eq 'runnable' -and (Get-DmCount $run.run_id) -eq 0) "eight rotations with new $progressType job events do not pause"
    }

    # ---- a claimed rotation alone never proves progress; bootstrap/identity/cursor failures count.
    $proofScript = Join-Path $tempRoot 'progress-proof.ps1'
    Write-Utf8 $proofScript @'
param([string]$WatcherScript)
. $WatcherScript
$previous = [pscustomobject]@{ launched_utc = '2026-10-11T04:00:00Z'; trigger_seq = 1; coordinator_id = 'previous'; launcher_exit = 0 }
$next = [pscustomobject]@{ launched_utc = '2026-10-11T04:03:00Z'; trigger_seq = 4 }
$job = [pscustomobject]@{ seq = 2; job_id = 'j-0001'; ts_utc = '2026-10-11T04:01:00Z'; type = 'completed'; status = 'failed' }
$continuation = [pscustomobject]@{ seq = 4; job_id = 'run'; ts_utc = '2026-10-11T04:02:00Z'; type = 'continuation_requested'; status = 'runnable'; reason = 'context_rotation'; requested_by = 'previous'; consumed_event_seq = 3 }
function Proof { Test-WatcherProductivePredecessor -Predecessor $previous -Successor $next -Events @($job, $continuation) -Cursor 3 }
$result = [ordered]@{ failed_job_progress = (Proof) }
$job.type = 'recorded'; $job.status = 'queued'; $result.queued_only = Proof
$job.type = 'completed'; $job.status = 'failed'
$job.ts_utc = '2026-10-11T03:59:59Z'; $result.before_launch = Proof
$job.ts_utc = '2026-10-11T04:02:01Z'; $result.after_continuation = Proof
$job.ts_utc = '2026-10-11T04:01:00Z'
$continuation.reason = 'resume'; $result.wrong_reason = Proof
$continuation.reason = 'context_rotation'; $continuation.requested_by = 'intruder'; $result.wrong_holder = Proof
$continuation.requested_by = 'previous'; $continuation.consumed_event_seq = 0; $result.unconsumed_trigger = Proof
$continuation.consumed_event_seq = 3; $previous.launcher_exit = 1; $result.failed_bootstrap = Proof
$previous.launcher_exit = 0; $next.trigger_seq = 5; $result.newer_terminal_trigger = Proof
$continuation.type = 'awaiting_danny'; $result.no_continuation = Proof
$result | ConvertTo-Json -Compress
'@
    $proof = (& pwsh -NoProfile -File $proofScript -WatcherScript $watcher | Select-Object -Last 1) | ConvertFrom-Json
    Assert-True ($proof.failed_job_progress) 'a new failed terminal job is ledger progress'
    Assert-True ($proof.newer_terminal_trigger) 'a detached completion after continuation does not erase productive rotation credit'
    foreach ($case in @('queued_only','before_launch','after_continuation','wrong_reason','wrong_holder','unconsumed_trigger','failed_bootstrap','no_continuation')) {
        Assert-True (-not $proof.$case) "productive predecessor proof rejects $case"
    }

    # ---- thirty productive launches still hit a distinct absolute safety ceiling.
    Use-Scenario 'ceiling'
    $run = New-Run -Name 'ceiling' -NoLease
    $now = [DateTime]::UtcNow
    Seed-RotationHistory -Run $run -Count 30 -NowUtc $now
    $tick = @(Invoke-Tick -NowUtc $now)[0]
    $stop = @(Get-LaunchRecords $run.folder | Where-Object { $_.type -eq 'stopped' })[-1]
    $dm = @(Get-Content $env:DT_TEST_DM_LOG | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.content.Contains('run ceiling ') })[-1]
    Assert-True ($tick.action -eq 'stop' -and $stop.reason -eq 'ceiling' -and $dm.content.Contains('absolute launch safety ceiling')) 'absolute ceiling pauses with its own stop kind and plain DM'
    Invoke-DtJob @('resume', '-RunFolder', $run.folder) | Out-Null
    $tick = @(Invoke-Tick -NowUtc $now.AddSeconds(10))[0]
    Assert-True ($tick.action -eq 'launch') 'resume re-arms the absolute ceiling too'

    # ---- capacity refusals use their own fake-clock budget, never the thrash budget.
    Use-Scenario 'capacity'
    $run = New-Run -Name 'capacity' -NoLease
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder, '-Reason', 'managed_start') | Out-Null
    $now = [DateTime]::UtcNow
    $env:DT_TEST_CAPACITY = '1'
    try {
        $first = @(Invoke-Tick -NowUtc $now)[0]
        $launchRows = @(Get-LaunchRecords $run.folder | Where-Object type -eq 'launch')
        $stream = Join-Path $run.folder "coordinator-$($launchRows[-1].coordinator_id).log"
        Assert-True ($first.action -eq 'launch' -and $launchRows.Count -eq 1 -and (Get-Content $stream -Raw).Contains('Selected model is at capacity')) 'launcher capacity refusal is captured as evidence'
        $waiting = @(Invoke-Tick -NowUtc $now.AddMinutes(4))[0]
        Assert-True ($waiting.action -eq 'none' -and $waiting.detail -match 'capacity backoff') 'first capacity refusal waits five minutes'
        $second = @(Invoke-Tick -NowUtc $now.AddMinutes(5))[0]
        Assert-True ($second.action -eq 'launch' -and @(Get-LaunchRecords $run.folder | Where-Object type -eq 'launch').Count -eq 2) 'capacity retry at five minutes spends no consecutive-thrash budget'
        $waiting = @(Invoke-Tick -NowUtc $now.AddMinutes(14))[0]
        Assert-True ($waiting.action -eq 'none' -and $waiting.detail -match 'capacity backoff') 'second refusal waits ten minutes'
        $third = @(Invoke-Tick -NowUtc $now.AddMinutes(15))[0]
        Assert-True ($third.action -eq 'launch') 'capacity retry at fifteen minutes remains runnable'
        $waiting = @(Invoke-Tick -NowUtc $now.AddMinutes(34))[0]
        Assert-True ($waiting.action -eq 'none' -and $waiting.detail -match 'capacity backoff') 'third refusal waits twenty minutes within the bounded episode'
        $stopTick = @(Invoke-Tick -NowUtc $now.AddMinutes(35))[0]
        $stop = @(Get-LaunchRecords $run.folder | Where-Object type -eq 'stopped')[-1]
        Assert-True ($stopTick.action -eq 'stop' -and $stop.reason -eq 'capacity' -and (Get-RunState $run.state).run_status -eq 'awaiting_danny') 'capacity pauses distinctly at the thirty-five minute bound'
        $dm = @(Get-Content $env:DT_TEST_DM_LOG | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.content.Contains('run capacity ') })[-1]
        Assert-True ($dm.content.Contains('vendor is at capacity') -and $dm.content.Contains('/dt-build resume capacity')) 'bounded capacity stop sends a clear recovery alert'
        Invoke-DtJob @('resume', '-RunFolder', $run.folder) | Out-Null
        $restarted = @(Invoke-Tick -NowUtc $now.AddMinutes(36))[0]
        Assert-True ($restarted.action -eq 'launch') 'operator resume re-arms the capacity budget'
    } finally { Remove-Item Env:DT_TEST_CAPACITY -ErrorAction SilentlyContinue }

    # ---- FS-67 matching exit receipts are authoritative over launch metadata and log text.
    $capacityProbe = Join-Path $tempRoot 'capacity-receipts.ps1'
    Write-Utf8 $capacityProbe @'
param([string]$WatcherScript, [string]$Root)
. $WatcherScript
$cases = @(
    @{ name = 'clean receipt with capacity log'; receipt = '{"coordinator_id":"fixture","exit_code":0,"failure_category":null}'; category = $null; expected = $false },
    @{ name = 'capacity receipt overrides tool_error launch'; receipt = '{"coordinator_id":"fixture","exit_code":1,"failure_category":"capacity"}'; category = 'tool_error'; expected = $true },
    @{ name = 'capacity receipt with zero exit'; receipt = '{"coordinator_id":"fixture","exit_code":0,"failure_category":"capacity"}'; category = $null; expected = $false },
    @{ name = 'tool_error receipt with capacity log overrides capacity launch'; receipt = '{"coordinator_id":"fixture","exit_code":1,"failure_category":"tool_error"}'; category = 'capacity'; expected = $false },
    @{ name = 'clean receipt overrides capacity launch'; receipt = '{"coordinator_id":"fixture","exit_code":0,"failure_category":null}'; category = 'capacity'; expected = $false },
    @{ name = 'no receipt real refusal'; receipt = $null; category = $null; expected = $true },
    @{ name = 'partial unparseable receipt refusal'; receipt = '{"coordinator_id":"fixture",'; category = $null; expected = $true },
    @{ name = 'missing receipt ID refusal'; receipt = '{"exit_code":0,"failure_category":null}'; category = $null; expected = $true },
    @{ name = 'mismatched receipt ID refusal'; receipt = '{"coordinator_id":"other","exit_code":0,"failure_category":null}'; category = $null; expected = $true },
    @{ name = 'matching receipt missing outcome fields'; receipt = '{"coordinator_id":"fixture"}'; category = 'capacity'; expected = $false },
    @{ name = 'quoted capacity text before 60 later lines is not a refusal'; receipt = $null; category = $null; log = ("notes quote: Selected model is at capacity`n" + ((1..60 | ForEach-Object { "work line $_" }) -join "`n")); expected = $false },
    @{ name = 'refusal at the end of a long log is capacity'; receipt = $null; category = $null; log = (((1..60 | ForEach-Object { "work line $_" }) -join "`n") + "`nERROR: Selected model is at capacity"); expected = $true },
    @{ name = 'coordinator killed by host restart is not capacity'; receipt = $null; category = $null; boot = 'future'; expected = $false }
)
$index = 0
$results = @(foreach ($case in $cases) {
    $folder = Join-Path $Root "capacity-receipt-$index"
    New-Item -ItemType Directory -Path $folder | Out-Null
    $logText = if ($case.ContainsKey('log')) { $case['log'] } else { 'Selected model is at capacity' }
    [IO.File]::WriteAllText((Join-Path $folder 'coordinator-fixture.log'), $logText)
    if ($null -ne $case.receipt) { [IO.File]::WriteAllText((Join-Path $folder 'coordinator-fixture.exit.json'), $case.receipt) }
    # 'future' places the boot after the log's last write, as when the host restarts mid-run.
    if ($case.ContainsKey('boot') -and $case['boot'] -eq 'future') { $env:DT_TEST_BOOT_UTC = [DateTime]::UtcNow.AddMinutes(5).ToString('o') } else { Remove-Item Env:DT_TEST_BOOT_UTC -ErrorAction SilentlyContinue }
    $launch = [pscustomobject]@{ coordinator_id = 'fixture'; failure_category = $case.category }
    $actual = Test-WatcherCapacityLaunch -RunFolder $folder -Launch $launch
    [ordered]@{ name = $case.name; passed = ($actual -eq $case.expected) }
    $index++
})
Remove-Item Env:DT_TEST_BOOT_UTC -ErrorAction SilentlyContinue
ConvertTo-Json -InputObject $results -Compress
'@
    $capacityResults = (& pwsh -NoProfile -File $capacityProbe -WatcherScript $watcher -Root $tempRoot | Select-Object -Last 1) | ConvertFrom-Json
    if ($LASTEXITCODE -ne 0) { throw 'capacity receipt probe failed' }
    Assert-True (@($capacityResults).Count -eq 13) 'capacity receipt probe returns every fixture'
    foreach ($result in $capacityResults) { Assert-True $result.passed "capacity classification: $($result.name)" }

    # ---- fingerprint and command helpers, including older launch rows.
    Use-Scenario 'fingerprint'
    $helperProbe = Join-Path $tempRoot 'fingerprint.ps1'
    Write-Utf8 $helperProbe @'
param([string]$WatcherScript, [string]$Root)
. $WatcherScript
$path = Join-Path $Root 'fingerprint.md'
[IO.File]::WriteAllText($path, "## Other`nfirst`n## Next step`nDo the work.`n## Later`nlast`n")
$first = Get-WatcherCheckpointFingerprint $path
[IO.File]::WriteAllText($path, "## Other`nchanged`n## Next step`nDo the work.`n## Later`nchanged`n")
$same = Get-WatcherCheckpointFingerprint $path
$expected = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes("## Next step`nDo the work."))).ToLowerInvariant()
[IO.File]::WriteAllText($path, "## Other`nwhole file`n")
$whole = Get-WatcherCheckpointFingerprint $path
$raw = (Get-FileHash $path -Algorithm SHA256).Hash.ToLowerInvariant()
[IO.File]::WriteAllText((Join-Path $Root 'coordinator-clip.log'), ((1..7 | ForEach-Object { "exec`n`ncommand-$_ " + ('x' * 200) }) -join "`n"))
$commands = Get-WatcherLastCommands -RunFolder $Root -CoordinatorId clip
[ordered]@{ section = ($first -ceq $expected); stable = ($first -ceq $same); fallback = ($whole -ceq $raw); missing = ($null -eq (Get-WatcherCheckpointFingerprint (Join-Path $Root 'missing.md'))); commands = $commands; missing_log = (Get-WatcherLastCommands -RunFolder $Root -CoordinatorId missing) } | ConvertTo-Json -Compress
'@
    $helpers = (& pwsh -NoProfile -File $helperProbe -WatcherScript $watcher -Root $tempRoot | Select-Object -Last 1) | ConvertFrom-Json
    foreach ($check in @('section', 'stable', 'fallback', 'missing')) { Assert-True $helpers.$check "checkpoint fingerprint: $check" }
    $commands = @($helpers.commands -split ' \| ')
    Assert-True ($commands.Count -eq 5 -and $commands[0].StartsWith('command-3') -and $commands[-1].StartsWith('command-7') -and @($commands | Where-Object { $_.Length -ne 160 }).Count -eq 0 -and $helpers.missing_log -eq '') 'command helper retains the last five, clips each, and tolerates missing logs'

    # ---- consecutive thrash judges the last launches, including the most recent episode.
    $decisionProbe = Join-Path $tempRoot 'consecutive-decision.ps1'
    Write-Utf8 $decisionProbe @'
param([string]$WatcherScript, [string]$FixtureFolder, [string]$FixtureStatePath, [DateTime]$CheckAtUtc)
. $WatcherScript
$fingerprint = Get-WatcherCheckpointFingerprint -BuildStatePath $FixtureStatePath
$rows = @(Get-WatcherLaunches -RunFolder $FixtureFolder)
foreach ($row in $rows) { $row | Add-Member -NotePropertyName checkpoint_sha256 -NotePropertyValue $fingerprint }
[IO.File]::WriteAllText((Join-Path $FixtureFolder 'launches.jsonl'), (($rows | ForEach-Object { $_ | ConvertTo-Json -Compress }) -join "`n") + "`n")
$entry = [pscustomobject]@{ run_folder = $FixtureFolder; build_state_path = $FixtureStatePath; managed = $true }
Get-WatcherDecision -Entry $entry -NowUtc $CheckAtUtc | ConvertTo-Json -Compress
'@
    foreach ($productiveIndex in @(0, 2)) {
        Use-Scenario "consecutive-productive-$productiveIndex"
        $run = New-Run -Name "consecutive-productive-$productiveIndex" -NoLease
        $now = [DateTime]::UtcNow
        Seed-RotationHistory -Run $run -Count 3 -NowUtc $now
        $events = @(Get-Content (Join-Path $run.folder 'jobs/events.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
        for ($i = 0; $i -lt 3; $i++) {
            $continuation = $events | Where-Object { $_.job_id -eq 'run' -and $_.seq -eq (3 + 2 * $i) }
            $continuation | Add-Member -NotePropertyName requested_by -NotePropertyValue "healthy-$i" -Force
            $continuation | Add-Member -NotePropertyName consumed_event_seq -NotePropertyValue (2 + 2 * $i) -Force
        }
        $events = @($events | Where-Object { $_.job_id -eq 'run' -or $_.job_id -eq "j-$productiveIndex" })
        Write-Utf8 (Join-Path $run.folder 'jobs/events.jsonl') (($events | ForEach-Object { $_ | ConvertTo-Json -Compress }) -join "`n")
        $decision = (& pwsh -NoProfile -File $decisionProbe -WatcherScript $watcher -FixtureFolder $run.folder -FixtureStatePath $run.state -CheckAtUtc $now.ToString('o') | Select-Object -Last 1) | ConvertFrom-Json
        if ($productiveIndex -eq 0) {
            Assert-True ($decision.action -eq 'stop' -and $decision.stop_kind -eq 'thrash') 'productive L1 does not prevent a thrash stop for unproductive L2 and L3'
            Assert-True (($decision.coordinator_ids -join ',') -ceq 'healthy-1,healthy-2') 'the thrash decision names L2 and L3 in order'
        }
        else {
            Assert-True ($decision.action -eq 'launch') 'productive L3 prevents a thrash stop after unproductive L1 and L2'
        }
    }

    # ---- two consecutive unchanged launches stop; resume permits two more launches.
    Use-Scenario 'consecutive'
    $run = New-Run -Name 'consecutive'
    $now = [DateTime]::UtcNow
    for ($i = 0; $i -lt 2; $i++) {
        Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
        $tick = @(Invoke-Tick -NowUtc $now.AddMinutes(2 * $i))[0]
        Assert-True ($tick.action -eq 'launch') "consecutive launch $i proceeds"
    }
    $launches = @(Get-LaunchRecords $run.folder | Where-Object { $_.type -eq 'launch' })
    Assert-True ($launches[0].checkpoint_sha256 -cmatch '^[0-9a-f]{64}$' -and $launches[0].checkpoint_sha256 -ceq $launches[1].checkpoint_sha256) 'launches record the unchanged lowercase SHA-256'
    Write-Utf8 (Join-Path $run.folder "coordinator-$($launches[-1].coordinator_id).log") "thinking`nexec`n`nGet-Content _build-state.md`noutput`nexec`nrg next-step`n"
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    $tick = @(Invoke-Tick -NowUtc $now.AddMinutes(4))[0]
    $stop = @(Get-LaunchRecords $run.folder | Where-Object { $_.type -eq 'stopped' })[-1]
    $dm = @(Get-Content $env:DT_TEST_DM_LOG | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.content.Contains('run consecutive ') })[-1]
    Assert-True ($tick.action -eq 'stop' -and $stop.reason -eq 'thrash' -and (Get-RunState $run.state).run_status -eq 'awaiting_danny' -and (Get-LaunchCount $run.run_id) -eq 2) 'third decision writes a thrash stop and pauses the run'
    Assert-True ($dm.content.Contains($launches[0].coordinator_id) -and $dm.content.Contains($launches[1].coordinator_id) -and $dm.content.Contains('Get-Content _build-state.md | rg next-step') -and $dm.content.Length -lt 1500) 'thrash alert names both coordinators and the last commands within the DM limit'
    $notifications = @(Get-Content (Join-Path $run.folder 'notifications.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
    Assert-True (@($notifications | Where-Object { $_.key -like 'dt-build:consecutive:launch-thrash:*' }).Count -gt 0) 'thrash alert uses its own notification key'
    Write-Output "SAMPLE_ALERT: $($dm.content)"
    Invoke-DtJob @('resume', '-RunFolder', $run.folder) | Out-Null
    $tick = @(Invoke-Tick -NowUtc $now.AddMinutes(6))[0]
    Assert-True ($tick.action -eq 'launch') 'resume after thrash re-arms the run'
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    $tick = @(Invoke-Tick -NowUtc $now.AddMinutes(8))[0]
    Assert-True ($tick.action -eq 'launch') 'the second launch after resume proceeds'
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    $tick = @(Invoke-Tick -NowUtc $now.AddMinutes(10))[0]
    Assert-True ($tick.action -eq 'stop' -and $tick.detail -like 'stopped (thrash)*') 'unchanged checkpoint stops again after two more launches'

    foreach ($mode in @('changed', 'legacy')) {
        Use-Scenario "consecutive-$mode"
        $run = New-Run -Name "consecutive-$mode"
        for ($i = 0; $i -lt 2; $i++) {
            if ($mode -eq 'changed') { Write-Utf8 $run.state ((Get-Content -Raw $run.state) -replace '__NEXT_STEP__.*', "__NEXT_STEP__$i") }
            Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
            Invoke-Tick -NowUtc $now.AddMinutes(2 * $i) | Out-Null
        }
        if ($mode -eq 'legacy') {
            $rows = @(Get-LaunchRecords $run.folder)
            foreach ($row in $rows) { $row.PSObject.Properties.Remove('checkpoint_sha256') }
            Write-Utf8 (Join-Path $run.folder 'launches.jsonl') (($rows | ForEach-Object { $_ | ConvertTo-Json -Compress }) -join "`n")
        }
        Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
        $tick = @(Invoke-Tick -NowUtc $now.AddMinutes(4))[0]
        Assert-True ($tick.action -eq 'launch' -and (Get-RunState $run.state).run_status -eq 'runnable') "$mode checkpoint history does not trigger the consecutive stop"
    }

    # ---- thrash cap: 6 launches with no job progress, failed DM retry, then resume re-arms.
    Use-Scenario 'cap'
    $run = New-Run -Name 'cap'
    $tk = [DateTime]::UtcNow
    for ($i = 0; $i -lt 6; $i++) {
        # Changed instructions prevent the consecutive stop; the hourly cap still counts these launches.
        Write-Utf8 $run.state ((Get-Content -Raw $run.state) -replace '__NEXT_STEP__.*', "__NEXT_STEP__$i")
        Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
        Invoke-Tick -NowUtc $tk.AddMinutes(2 * $i) | Out-Null
    }
    Assert-True ((Get-LaunchCount 'cap') -eq 6 -and @(Get-LaunchRecords $run.folder | Select-Object -ExpandProperty trigger_seq -Unique).Count -eq 6) 'six triggers launch six times'
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    $env:DT_TEST_DM_FAIL = '1'
    try { Invoke-Tick -NowUtc $tk.AddMinutes(12) | Out-Null }
    finally { Remove-Item Env:DT_TEST_DM_FAIL -ErrorAction SilentlyContinue }
    Assert-True ((Get-LaunchCount 'cap') -eq 6 -and (Get-RunState $run.state).run_status -eq 'awaiting_danny' -and (Get-DmCount 'cap') -eq 0) 'the seventh launch inside 60 minutes stops the run instead'
    foreach ($offset in @(14, 16, 18)) { Invoke-Tick -NowUtc $tk.AddMinutes($offset) | Out-Null }
    $capDm = Get-Content -LiteralPath $env:DT_TEST_DM_LOG | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { ([string]$_.content).Contains('run cap ') }
    Assert-True ((Get-DmCount 'cap') -eq 1 -and ([string]@($capDm)[0].content).Contains('/dt-build resume cap') -and ([string]@($capDm)[0].content).Contains('coordinator thrash') -and (Get-LaunchCount 'cap') -eq 6) 'the failed thrash DM is retried once and names the case and resume'
    Invoke-DtJob @('resume', '-RunFolder', $run.folder) | Out-Null
    Invoke-Tick -NowUtc $tk.AddMinutes(20) | Out-Null
    Assert-True ((Get-LaunchCount 'cap') -eq 7) 'resume re-arms the run under the cap'

    # ---- the first run_status and last_consumed_event_seq lines win for both reader and writer.
    Use-Scenario 'dup-lines'
    $run = New-Run -Name 'dup-lines' -Unmanaged -LaunchedBy 'interactive'
    [System.IO.File]::AppendAllText($run.state, "`nrun_status: finished`nlast_consumed_event_seq: 99`n", [System.Text.UTF8Encoding]::new($false))
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    $dupSummary = Invoke-DtJob @('consume', '-RunFolder', $run.folder, '-Seq', '1')
    $dupLines = @((Get-Content -Raw -LiteralPath $run.state) -split "\r?\n")
    Assert-True ($dupSummary.run_status -eq 'runnable' -and $dupSummary.last_consumed_event_seq -eq 1) 'the reader takes the first field lines, not a later duplicate'
    Assert-True (@($dupLines | Where-Object { $_ -eq 'last_consumed_event_seq: 1' }).Count -eq 1 -and @($dupLines | Where-Object { $_ -eq 'last_consumed_event_seq: 99' }).Count -eq 1 -and @($dupLines | Where-Object { $_ -eq 'run_status: finished' }).Count -eq 1) 'the writer edits the same first lines and leaves the duplicate alone'

    # ---- a managed coordinator that re-acquires its own lease stays watcher-launched and is relaunched after a crash.
    Use-Scenario 'reacquire'
    $run = New-Run -Name 'reacquire' -NoLease
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    $env:DT_TEST_LIVE_CHILD = '1'
    try { Invoke-Tick | Out-Null }
    finally { Remove-Item Env:DT_TEST_LIVE_CHILD -ErrorAction SilentlyContinue }
    $managedSpawn = @(Get-Launches 'reacquire')[0]
    $leaseBefore = Get-Content -Raw -LiteralPath (Join-Path $run.folder 'coordinator.lease') | ConvertFrom-Json
    $env:DT_BUILD_COORDINATOR_ID = $managedSpawn.coordinator_id
    try {
        $reacquired = Invoke-DtJob @('lease', '-RunFolder', $run.folder, '-Action', 'acquire', '-CoordinatorId', $managedSpawn.coordinator_id, '-Host', 'claude')
        $renewed = Invoke-DtJob @('lease', '-RunFolder', $run.folder, '-Action', 'renew', '-CoordinatorId', $managedSpawn.coordinator_id)
        # The coordinator handles its trigger and raises the next event, then crashes before handling that one.
        Invoke-DtJob @('consume', '-RunFolder', $run.folder, '-Seq', [string]@(Get-LaunchRecords $run.folder)[0].trigger_seq) | Out-Null
        Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    }
    finally { Remove-Item Env:DT_BUILD_COORDINATOR_ID -ErrorAction SilentlyContinue }
    $startTicks = { param($v) ([DateTime]$v).ToUniversalTime().Ticks }
    Assert-True ($reacquired.launched_by -eq 'watcher' -and $reacquired.pid -eq $managedSpawn.pid -and (& $startTicks $reacquired.pid_start_utc) -eq (& $startTicks $leaseBefore.pid_start_utc)) "a holder re-acquire without -LaunchedBy or -Pid keeps launched_by, pid, and pid_start_utc ($($reacquired.launched_by), $($reacquired.pid))"
    Assert-True ($renewed.launched_by -eq 'watcher' -and $renewed.pid -eq $managedSpawn.pid -and (& $startTicks $renewed.pid_start_utc) -eq (& $startTicks $leaseBefore.pid_start_utc)) 'a holder renew keeps launched_by, pid, and pid_start_utc'
    $managedProcess = Get-Process -Id ([int]$managedSpawn.pid) -ErrorAction SilentlyContinue
    if ($null -ne $managedProcess) { $managedProcess.Kill(); $managedProcess.WaitForExit(10000) | Out-Null }
    $afterCrash = @(Invoke-Tick | Where-Object { $_.run_id -eq 'reacquire' })
    Assert-True ((Get-LaunchCount 'reacquire') -eq 2 -and $afterCrash.Count -eq 1 -and $afterCrash[0].action -eq 'launch') "after the re-acquired managed coordinator crashes, the watcher relaunches it ($(@($afterCrash | ForEach-Object { $_.detail }) -join '; '))"
    $relaunched = @(Get-Launches 'reacquire')[1]
    $explicit = Invoke-DtJob @('lease', '-RunFolder', $run.folder, '-Action', 'acquire', '-CoordinatorId', $relaunched.coordinator_id, '-LaunchedBy', 'interactive')
    Assert-True ($explicit.launched_by -eq 'interactive') 'an explicit -LaunchedBy on a holder re-acquire is applied'

    # ---- approve and resume refuse while a watcher-launched coordinator is alive, even with its env cleared.
    Use-Scenario 'operator-live'
    $run = New-Run -Name 'operator-live' -NoLease
    Invoke-DtJob @('await-danny', '-RunFolder', $run.folder, '-Operation', 'merge', '-Message', 'Ready.') | Out-Null
    $liveCoordinator = Start-Process -FilePath 'ping.exe' -ArgumentList '-n', '90', '127.0.0.1' @HiddenWindow -PassThru
    try {
        Write-Lease -RunFolder $run.folder -LaunchedBy 'watcher' -LeasePid $liveCoordinator.Id -PidStartUtc $liveCoordinator.StartTime.ToUniversalTime().ToString('o') -ExpiresUtc ([DateTime]::UtcNow.AddMinutes(10)) -CoordinatorId 'mc-live'
        $liveApprove = Invoke-DtJob @('approve', '-RunFolder', $run.folder, '-Operation', 'merge')
        $liveResume = Invoke-DtJobExpectFail @('resume', '-RunFolder', $run.folder)
    }
    finally {
        Stop-Process -Id $liveCoordinator.Id -Force -ErrorAction SilentlyContinue
        $liveCoordinator.WaitForExit(10000) | Out-Null
    }
    $liveApprovals = Get-Content -Raw -LiteralPath (Join-Path $run.folder 'approvals.json') | ConvertFrom-Json
    Assert-True ($liveApprove.approval_queued -eq 'merge' -and $liveApprove.message -match "coordinator $($liveCoordinator.Id) exits" -and @($liveApprovals.approvals).Count -eq 0 -and (Get-RunState $run.state).run_status -eq 'awaiting_danny') 'approve is queued while the watcher coordinator closes out'
    Assert-True ($liveResume.exit -ne 0 -and $liveResume.text -match 'DT_JOB_OPERATOR_ONLY' -and $liveResume.text -match 'mc-live') 'resume is refused while the watcher-launched coordinator lives'
    $goneApprove = Invoke-DtJob @('approve', '-RunFolder', $run.folder, '-Operation', 'merge')
    $goneResume = Invoke-DtJob @('resume', '-RunFolder', $run.folder)
    Assert-True ($goneApprove.run_status -eq 'runnable' -and $goneResume.run_status -eq 'runnable') 'once that pid is gone the operator can approve and resume'

    # ---- a launcher failure after the child starts kills the child's whole tree.
    Use-Scenario 'tree-kill'
    $run = New-Run -Name 'tree-kill' -NoLease
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    $treeFile = Join-Path $tempRoot 'tree-pids.json'
    $env:DT_TEST_TREE_FAIL = $treeFile
    try { Invoke-Tick | Out-Null }
    finally { Remove-Item Env:DT_TEST_TREE_FAIL -ErrorAction SilentlyContinue }
    $treePids = Get-Content -Raw -LiteralPath $treeFile | ConvertFrom-Json
    Start-Sleep -Milliseconds 500
    $survivors = @(@($treePids.child, $treePids.grandchild) | ForEach-Object { Get-Process -Id ([int]$_) -ErrorAction SilentlyContinue } | Where-Object { $_.ProcessName -in @('pwsh', 'PING') })
    $treeLaunch = @(Get-LaunchRecords $run.folder | Where-Object { $_.type -eq 'launch' })
    Assert-True ([int]$treePids.grandchild -gt 0 -and $survivors.Count -eq 0) "the failed launch leaves neither the child nor its grandchild running ($($survivors.Count) survivors)"
    Assert-True ($treeLaunch.Count -eq 1 -and $treeLaunch[0].launcher_exit -eq 1) 'the failed launch is recorded with its exit code'
    $launcherSource = Get-Content -Raw -LiteralPath (Join-Path $scriptDir 'launch-managed-coordinator.ps1')
    Assert-True ($launcherSource.Contains('[System.Diagnostics.Process]::GetProcessById($childPid).Kill($true)') -and -not $launcherSource.Contains('Stop-Process -Id $childPid')) 'the default launcher kills the child tree on its failure path'

    # ---- a resume between the coordinator.lock recheck and the stop leaves the run runnable and sends no stop DM.
    Use-Scenario 'stop-race'
    $run = New-Run -Name 'stop-race'
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    $stopProbe = Join-Path $tempRoot 'stop-race.ps1'
    Write-Utf8 -Path $stopProbe -Content @'
param([string]$WatcherScript, [string]$DtJobScript)
. $WatcherScript
$entry = @(Get-DtJobRegistryRuns)[0]
$seq = Get-DtJobLastEventSeq -RunFolder $entry.run_folder
# Every retry for the trigger is used up, so this tick decides to stop.
for ($i = 1; $i -le $script:WatcherMaxAttempts; $i++) {
    Add-WatcherLaunch -RunFolder $entry.run_folder -Record ([ordered]@{ type = 'launch'; trigger_seq = $seq; host = 'claude'; attempt = $i; launched_utc = [DateTime]::UtcNow.AddHours(-2).ToString('o'); pid = $null; coordinator_id = "old-$i"; launcher_exit = 0 })
}
$script:decisionCalls = 0
$original = ${function:Get-WatcherDecision}
function Get-WatcherDecision {
    param($Entry, $NowUtc)
    $script:decisionCalls++
    $result = & $original -Entry $Entry -NowUtc $NowUtc
    # Danny resumes right after the coordinator.lock recheck, before the stop is written.
    if ($script:decisionCalls -eq 2) { & pwsh -NoProfile -File $DtJobScript resume -RunFolder $Entry.run_folder *> $null }
    $result
}
Invoke-WatcherRun -Entry $entry | ConvertTo-Json -Compress
'@
    $stopRace = (& pwsh -NoProfile -File $stopProbe -WatcherScript $watcher -DtJobScript $dtJob | Select-Object -Last 1) | ConvertFrom-Json
    Assert-True ($stopRace.action -eq 'none' -and $stopRace.detail -like 'changed under run lock*') "the stop sees the resume under the run lock ($($stopRace.detail))"
    Assert-True ((Get-RunState $run.state).run_status -eq 'runnable' -and (Get-DmCount 'stop-race') -eq 0 -and @(Get-LaunchRecords $run.folder | Where-Object { $_.type -eq 'stopped' }).Count -eq 0) 'the run stays runnable, no stop is recorded, and no stop DM is sent'

    # ---- a corrupt registry exits non-zero with one DM per episode until it parses again.
    Use-Scenario 'registry-corrupt'
    $registryFile = Join-Path $env:DT_BUILD_STATE_DIR 'active-runs.json'
    Write-Utf8 -Path $registryFile -Content '{ "runs": [ {'
    $registryDms = { @(if (Test-Path -LiteralPath $env:DT_TEST_DM_LOG) { Get-Content -LiteralPath $env:DT_TEST_DM_LOG | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { ([string]$_.content).Contains('cannot read its run registry') } }).Count }
    $corruptExits = @()
    foreach ($n in 1..2) {
        & pwsh -NoProfile -File $watcher *> $null
        $corruptExits += $LASTEXITCODE
    }
    Assert-True (@($corruptExits | Where-Object { $_ -eq 0 }).Count -eq 0 -and (& $registryDms) -eq 1) "a corrupt registry exits non-zero every tick and DMs once (exits $($corruptExits -join ','), DMs $(& $registryDms))"
    Write-Utf8 -Path $registryFile -Content '{ "runs": [] }'
    & pwsh -NoProfile -File $watcher *> $null
    Assert-True ($LASTEXITCODE -eq 0 -and -not (Test-Path -LiteralPath "$registryFile.error.json")) 'a registry that parses again clears the error'
    Write-Utf8 -Path $registryFile -Content '{ "runs": [ {'
    & pwsh -NoProfile -File $watcher *> $null
    Assert-True ($LASTEXITCODE -ne 0 -and (& $registryDms) -eq 2) 'a new corruption after a clean parse DMs again'

    # ---- wait renews at least every min(60 s, ttl/2).
    $renewSec = @(& pwsh -NoProfile -Command ". '$dtJob'; foreach (`$t in 600, 7200, 100, 4, 1) { Get-DtJobWaitRenewSec ([pscustomobject]@{ ttl_sec = `$t }) }")
    Assert-True (($renewSec -join ',') -eq '60,60,50,2,1') "wait renewal interval is min(60 s, ttl/2) ($($renewSec -join ','))"

    # ---- a resume that beats a cap stop re-arms the cap window, so the next tick launches instead of stopping.
    Use-Scenario 'cap-rearm'
    $run = New-Run -Name 'cap-rearm'
    Invoke-DtJob @('request-continuation', '-RunFolder', $run.folder) | Out-Null
    $rearmProbe = Join-Path $tempRoot 'cap-rearm.ps1'
    Write-Utf8 -Path $rearmProbe -Content @'
param([string]$WatcherScript, [string]$DtJobScript)
. $WatcherScript
$entry = @(Get-DtJobRegistryRuns)[0]
# Six recent launches for earlier triggers fill the run-wide cap, so this tick decides a cap stop.
for ($i = 1; $i -le $script:WatcherRunLaunchCap; $i++) {
    Add-WatcherLaunch -RunFolder $entry.run_folder -Record ([ordered]@{ type = 'launch'; trigger_seq = 1000 + $i; host = 'claude'; attempt = 1; launched_utc = [DateTime]::UtcNow.AddMinutes(-5).ToString('o'); pid = $null; coordinator_id = "cap-$i"; launcher_exit = 0 })
}
$script:decisionCalls = 0
$original = ${function:Get-WatcherDecision}
function Get-WatcherDecision {
    param($Entry, $NowUtc)
    $script:decisionCalls++
    $result = & $original -Entry $Entry -NowUtc $NowUtc
    if ($script:decisionCalls -eq 2) { & pwsh -NoProfile -File $DtJobScript resume -RunFolder $Entry.run_folder *> $null }
    $result
}
$first = Invoke-WatcherRun -Entry $entry
[pscustomobject]@{ first_detail = $first.detail; decision = (& $original -Entry $entry -NowUtc ([DateTime]::UtcNow)).action } | ConvertTo-Json -Compress
'@
    $rearm = (& pwsh -NoProfile -File $rearmProbe -WatcherScript $watcher -DtJobScript $dtJob | Select-Object -Last 1) | ConvertFrom-Json
    $rearmRows = @(Get-LaunchRecords $run.folder | Where-Object { $_.type -eq 'rearmed' })
    Assert-True ($rearm.first_detail -like 'changed under run lock*' -and $rearmRows.Count -eq 1 -and @(Get-LaunchRecords $run.folder | Where-Object { $_.type -eq 'stopped' }).Count -eq 0) "a cap stop beaten by resume writes one re-arm marker and no stop ($($rearm.first_detail))"
    Assert-True ($rearm.decision -eq 'launch') "after the re-arm the next decision is a launch, not another cap stop ($($rearm.decision))"
    $rearmTick = @(Invoke-Tick | Where-Object { $_.run_id -eq 'cap-rearm' })[0]
    Assert-True ($rearmTick.action -eq 'launch' -and (Get-RunState $run.state).run_status -eq 'runnable' -and (Get-DmCount 'cap-rearm') -eq 0) "the next tick launches and the run stays runnable ($($rearmTick.action): $($rearmTick.detail))"

    # ---- a holder re-acquire keeps launched_by, pid, and pid_start_utc only while its lease is unreleased.
    Use-Scenario 'reacquire-released'
    $rf = Join-Path $tempRoot 'runs/reacquire-released'
    New-Item -ItemType Directory -Path $rf -Force | Out-Null
    $holderProc = Start-Process -FilePath 'ping.exe' -ArgumentList '-n', '60', '127.0.0.1' @HiddenWindow -PassThru
    try {
        Invoke-DtJob @('lease', '-RunFolder', $rf, '-Action', 'acquire', '-CoordinatorId', 'mc-hold', '-Host', 'codex', '-LaunchedBy', 'watcher', '-Pid', [string]$holderProc.Id) | Out-Null
        $kept = Invoke-DtJob @('lease', '-RunFolder', $rf, '-Action', 'acquire', '-CoordinatorId', 'mc-hold', '-Host', 'codex')
        Assert-True ($kept.launched_by -eq 'watcher' -and [int]$kept.pid -eq $holderProc.Id -and $kept.pid_start_utc) 'an unreleased holder re-acquire keeps launched_by, pid, and pid_start_utc'
        Invoke-DtJob @('lease', '-RunFolder', $rf, '-Action', 'release', '-CoordinatorId', 'mc-hold') | Out-Null
        $fresh = Invoke-DtJob @('lease', '-RunFolder', $rf, '-Action', 'acquire', '-CoordinatorId', 'mc-hold', '-Host', 'codex')
        Assert-True ($fresh.launched_by -eq 'interactive' -and $null -eq $fresh.pid -and $null -eq $fresh.pid_start_utc -and $null -eq $fresh.released_utc) "a re-acquire after release keeps none of the old identity ($($fresh.launched_by), pid $($fresh.pid))"
    }
    finally { if (-not $holderProc.HasExited) { $holderProc.Kill() } }

    # ---- one failed registry read is retried within the tick before it counts as an error.
    $registryProbe = Join-Path $tempRoot 'registry-retry.ps1'
    Write-Utf8 -Path $registryProbe -Content @'
param([string]$WatcherScript, [int]$Failures)
. $WatcherScript
$script:WatcherRegistryRetryMs = 1
$script:registryCalls = 0
function Get-DtJobRegistryRuns {
    $script:registryCalls++
    if ($script:registryCalls -le $Failures) { throw "registry read failure $script:registryCalls" }
    return @([pscustomobject]@{ run_id = 'from-retry' })
}
try { $runs = @(Read-WatcherRegistry); $outcome = "ok:$($runs[0].run_id)" } catch { $outcome = "error:$($_.Exception.Message)" }
[pscustomobject]@{ outcome = $outcome; calls = $script:registryCalls } | ConvertTo-Json -Compress
'@
    $once = (& pwsh -NoProfile -File $registryProbe -WatcherScript $watcher -Failures 1 | Select-Object -Last 1) | ConvertFrom-Json
    Assert-True ($once.outcome -eq 'ok:from-retry' -and $once.calls -eq 2) "a single failed registry read is retried and succeeds ($($once.outcome), $($once.calls) calls)"
    $twice = (& pwsh -NoProfile -File $registryProbe -WatcherScript $watcher -Failures 2 | Select-Object -Last 1) | ConvertFrom-Json
    Assert-True ($twice.outcome -eq 'error:registry read failure 2' -and $twice.calls -eq 2) "two failed reads surface the error after exactly one retry ($($twice.outcome), $($twice.calls) calls)"
    $watcherText = Get-Content -Raw -LiteralPath $watcher
    Assert-True ($watcherText.Contains('try { $runs = @(Read-WatcherRegistry) }')) 'the watcher reads the registry through the retrying reader'

    # FS-57 watcher consumes an operator receipt after the actual fixture exits.
    Use-Scenario 'queued-approval-exit'
    $run = New-Run 'queued-approval-exit'
    Invoke-DtJob @('await-danny', '-RunFolder', $run.folder, '-Operation', 'fixture-queue-review', '-Message', 'fixture only') | Out-Null
    $releaseClosing = Join-Path $run.folder 'release-closing'
    $closingScript = Join-Path $run.folder 'closing.ps1'
    Write-Utf8 $closingScript "while (-not (Test-Path -LiteralPath '$releaseClosing')) { Start-Sleep -Milliseconds 100 }"
    $closing = Start-Process pwsh -ArgumentList @('-NoProfile','-File', ('"' + $closingScript + '"')) @HiddenWindow -PassThru
    $script:spawned += $closing.Id
    Write-Lease -RunFolder $run.folder -LeasePid $closing.Id -PidStartUtc $closing.StartTime.ToUniversalTime().ToString('o') -CoordinatorId 'closing-queue-fixture'
    Invoke-DtJob @('approve', '-RunFolder', $run.folder, '-Operation', 'fixture-queue-review') | Out-Null
    Invoke-Tick | Out-Null
    Assert-True ((Get-Content -Raw (Join-Path $run.folder 'approval-queued.json') | ConvertFrom-Json).status -eq 'queued') 'watcher leaves receipt queued while correct process lives'
    Write-Utf8 $releaseClosing 'release'
    $closing.WaitForExit()
    Invoke-Tick | Out-Null
    $receipt = Get-Content -Raw (Join-Path $run.folder 'approval-queued.json') | ConvertFrom-Json
    $approval = Get-Content -Raw (Join-Path $run.folder 'approvals.json') | ConvertFrom-Json
    Assert-True ($receipt.status -eq 'applied' -and $approval.approvals.Count -eq 1 -and $approval.approvals[0].status -eq 'applied' -and $approval.approvals[0].operation -eq 'fixture-queue-review') 'watcher persists applied receipt after fixture exits'
    Invoke-Tick | Out-Null
    Assert-True ((Get-Content -Raw (Join-Path $run.folder 'approvals.json') | ConvertFrom-Json).approvals.Count -eq 1) 'watcher receipt application is idempotent'

    # ---- static: the default launcher and the task registration parse, and the task uses the shim.
    foreach ($file in @('launch-managed-coordinator.ps1', 'register-dt-build-watcher.ps1', 'dt-build-watcher.ps1')) {
        $tokens = $null; $errors = $null
        [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $scriptDir $file), [ref]$tokens, [ref]$errors) | Out-Null
        Assert-True (@($errors).Count -eq 0) "$file parses"
    }
    $registerText = Get-Content -Raw -LiteralPath (Join-Path $scriptDir 'register-dt-build-watcher.ps1')
    Assert-True ($registerText.Contains("-Execute 'wscript.exe'") -and $registerText.Contains('run-hidden.vbs') -and $registerText.Contains('New-TimeSpan -Minutes 2')) 'the scheduled task runs through run-hidden.vbs every 2 minutes'
    Assert-True ($registerText.Contains('Environment=CLAUDE_CONFIG_DIR=%h/Claude') -and $registerText.Contains('EnvironmentFile=-%h/.config/command-center-v2/secrets.env')) 'the Linux watcher unit gives headless claude -p coordinators the config dir and long-lived sign-in token'
    $launcherText = Get-Content -Raw -LiteralPath (Join-Path $scriptDir 'launch-managed-coordinator.ps1')
    # Execute the actual prompt/environment assembly, stopping before lease acquisition or process launch.
    $probeText = $launcherText.Substring(0, $launcherText.IndexOf('# The watcher runs this launcher'))
    $probeText = $probeText.Replace('$PSScriptRoot', ("'" + $scriptDir.Replace("'", "''") + "'"))
    $probe = [scriptblock]::Create($probeText + "`n[Text.Encoding]::Unicode.GetString([Convert]::FromBase64String(`$encoded))")
    $parentLean = $env:DT_BUILD_LEAN_BOOTSTRAP
    foreach ($hostName in @('codex', 'claude')) {
        $wrapper = & $probe -CoordinatorHost $hostName -RunId fixture -RunFolder $tempRoot -BuildStatePath (Join-Path $tempRoot '_build-state.md') -CoordinatorId fixture
        Assert-True (($wrapper.Contains("`$env:DT_BUILD_LEAN_BOOTSTRAP = '1'")) -eq ($hostName -eq 'codex')) 'only headless Codex assembly sets the lean bootstrap'
        Assert-True ($wrapper.Contains('read-coordinator-rulebook.ps1') -and $wrapper.Contains('Complete required authorization reads')) 'managed launch retains rulebook and authorization instructions'
    }
    Assert-True ($env:DT_BUILD_LEAN_BOOTSTRAP -ceq $parentLean) 'launcher assembly does not set an interactive/parent environment variable'
    Assert-True ($launcherText.Contains('read-coordinator-rulebook.ps1') -and $launcherText.Contains('Run folder: $runRoot') -and $launcherText.Contains('Checkpoint: $BuildStatePath') -and $launcherText.Contains('canonical context bridge') -and $launcherText.Contains('-LaunchedBy watcher') -and -not $launcherText.Contains('$skillPrefix')) 'the default launcher supplies the bounded resume contract and exact run paths while retaining the watcher lease and canonical bridge'
    $acquireAt = $launcherText.IndexOf('-Action acquire')
    $createAt = $launcherText.IndexOf('-MethodName Create')
    $pidAt = $launcherText.IndexOf('-Action renew -CoordinatorId $CoordinatorId -Pid $childPid')
    $releaseAt = $launcherText.IndexOf('-Action release')
    Assert-True ($acquireAt -gt 0 -and $acquireAt -lt $createAt -and $createAt -lt $pidAt -and $releaseAt -gt $createAt) 'the default launcher takes the lease before starting the child, then records its pid, and releases on failure'
}
catch {
    Write-Output "FAIL: $($_.Exception.Message)"
    Write-Output $_.ScriptStackTrace
    $exitCode = 1
}
finally {
    if ($null -ne $background -and -not $background.HasExited) { $background.Kill($true) }
    foreach ($spawnedPid in $script:spawned) { Get-Process -Id $spawnedPid -ErrorAction SilentlyContinue | Where-Object { @('ping', 'pwsh') -contains $_.ProcessName } | Stop-Process -Force -ErrorAction SilentlyContinue }
    # Fake coordinators told to stay up are ping processes; stop any a failed test left behind.
    if ($env:DT_TEST_LAUNCH_LOG -and (Test-Path -LiteralPath $env:DT_TEST_LAUNCH_LOG)) {
        foreach ($spawn in @(Get-Content -LiteralPath $env:DT_TEST_LAUNCH_LOG | ForEach-Object { $_ | ConvertFrom-Json })) {
            Get-Process -Id ([int]$spawn.pid) -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -ieq 'ping' } | Stop-Process -Force -ErrorAction SilentlyContinue
        }
    }
    foreach ($name in $savedEnv.Keys) { [System.Environment]::SetEnvironmentVariable($name, $savedEnv[$name]) }
    Write-Output "SUMMARY: $script:passed passed"
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}
exit $exitCode
