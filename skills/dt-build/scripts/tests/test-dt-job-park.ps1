param([ValidateRange(0,3)][int]$Shard = 0)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../../../../scripts/lib/runtime-test-admission.ps1')
Enter-RuntimeTestSuite
. (Join-Path $PSScriptRoot 'test-shell.ps1')
if ($Shard -eq 0) { Invoke-TestShards -Script $PSCommandPath -Count 3; exit $LASTEXITCODE }
$script:parkPassed = 0; $script:parkFailed = 0
$parkDtJob = Join-Path $PSScriptRoot '../dt-job.ps1'
. $parkDtJob
$parkFixtureBase = if ($env:DT_BUILD_LOG_DIR) { $env:DT_BUILD_LOG_DIR } else { [IO.Path]::GetTempPath() }
$parkTemp = Join-Path $parkFixtureBase ('park-fixtures-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $parkTemp -Force | Out-Null
$savedParkEnv = @{}
foreach ($item in Get-ChildItem Env:) { $savedParkEnv[$item.Name] = $item.Value }
$parkHostProcess = $null
function Check([bool]$Condition, [string]$Message) {
    if ($Condition) { $script:parkPassed++ } else { $script:parkFailed++; Write-Output "ASSERT_FAIL: $Message" }
}
function Case([string]$Name, [scriptblock]$Body) {
    try { & $Body } catch { $script:parkFailed++; Write-Output "ASSERT_FAIL: ${Name}: $($_.Exception.Message) $($_.ScriptStackTrace)" }
}
function Put([string]$Path, $Data) {
    $raw = if ($Data -is [string]) { $Data } else { $Data | ConvertTo-Json -Depth 16 }
    [IO.File]::WriteAllText("$Path.new", $raw); [IO.File]::Move("$Path.new", $Path, $true)
}
function HostConfig { Put (Join-Path $parkTemp 'config.json') $script:parkConfig }
function CallJob([string[]]$ArgsList) {
    $reply = Invoke-TestShell -File $parkDtJob -Arguments ($ArgsList + @('-AllowTempRunFolder','-Json'))
    if ($reply.ExitCode -ne 0) { throw "CLI: $($reply.ErrorText) $($reply.Output)" }
    return (($reply.Output -join "`n") | ConvertFrom-Json -AsHashtable)
}
function Refused([string[]]$Extra, [string]$Code) {
    $reply = Invoke-TestShell -File $parkDtJob -Arguments (@('park','-RunFolder',$script:parkRun,'-JobId','j-0001','-Checkpoint',$script:parkCheckpoint,'-ResumeInstruction','Continue the saved pending work') + $Extra + @('-AllowTempRunFolder','-Json'))
    Check ($reply.ExitCode -ne 0 -and "$($reply.ErrorText) $($reply.Output)" -match $Code) "refusal $Code ($($reply.ErrorText))"
}
function NewRun {
    $script:parkRun = Join-Path $parkTemp ([guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:parkRun -Force | Out-Null
    $script:parkCheckpoint = Join-Path $script:parkRun 'checkpoint.md'
    Put $script:parkCheckpoint 'Pending work: inspect the completed command and continue the authorized build.'
    $job = CallJob @('start','-RunFolder',$script:parkRun,'-Kind','command','-Command','Write-Output fixture-complete')
    $null = CallJob @('wait','-RunFolder',$script:parkRun,'-JobId',$job.job_id,'-Foreground','-TimeoutSec','30')
    # Fixture-only pending ledger: a self-dependency cannot launch a process.
    $r = Get-DtJobRecord -RunFolder $script:parkRun -JobId $job.job_id
    $r.status = 'queued'; $r.exit_code = $null; $r.depends_on = @($r.job_id)
    Save-DtJobRecord -RunFolder $script:parkRun -Record $r
}
function Finish([string]$Id = 'j-0001', [string]$Status = 'succeeded', [int]$ExitCode = 0) {
    $null = Invoke-DtJobLocked -RunFolder $script:parkRun -Action {
        $r = Get-DtJobRecord -RunFolder $script:parkRun -JobId $Id
        $r.status = $Status; $r.exit_code = $ExitCode
        Save-DtJobRecord -RunFolder $script:parkRun -Record $r
    }
}
function Arm([string[]]$Extra = @()) {
    CallJob (@('park','-RunFolder',$script:parkRun,'-JobId','j-0001','-Checkpoint',$script:parkCheckpoint,'-ResumeInstruction','Continue the saved pending work') + $Extra)
}
function RecordPath($Receipt) { Join-Path $script:parkRun "parks/$($Receipt.park_id).json" }
function AwaitPark($Receipt) {
    $null = CallJob @('wait','-RunFolder',$script:parkRun,'-JobId',$Receipt.notifier_job_id,'-Foreground','-TimeoutSec','40')
    return (Get-Content -Raw -LiteralPath (RecordPath $Receipt) | ConvertFrom-Json -AsHashtable)
}
function Posts {
    $file = Join-Path $parkTemp 'posts.jsonl'
    if (Test-Path -LiteralPath $file) { Get-Content -LiteralPath $file | ForEach-Object { $_ | ConvertFrom-Json -AsHashtable } }
}
try {
    foreach ($name in @('CC_WORKER','DT_JOB_ID','DT_BUILD_COORDINATOR_ID','DT_BUILD_HEADLESS','CC_SESSION_ID','CC_HOST_URL')) { [Environment]::SetEnvironmentVariable($name, $null) }
    $env:DT_BUILD_STATE_DIR = Join-Path $parkTemp 'state'
    $env:DT_JOB_PARK_WAIT_SEC = '1'; $env:DT_JOB_PARK_POST_TIMEOUT_MS = '300'
    $env:DT_JOB_HEARTBEAT_SEC = '1'; $env:DT_JOB_STALL_SEC = '12'
    $env:CC_SESSION_ID = 'park-owner'
    $env:DT_JOB_PARK_CGROUP_PATH = Join-Path $parkTemp 'cgroup'
    Put $env:DT_JOB_PARK_CGROUP_PATH '0::/user.slice/ccv2-session-park-owner-g0.scope'
    $script:parkConfig = @{ version = @{ capabilities = @('defer-until-turn-end') }; post = 'ok';
        session = @{ id = 'park-owner'; is_open = $true; engine = 'codex'; conversation_id = 'conversation';
            active_session_id = 'park-owner'; provider_session_id = 'provider'; launch_gen = 0;
            exec_unit = 'ccv2-session-park-owner-g0.scope'; role = 'regular'; segment_status = 'active'; read_only = $false } }
    HostConfig
    $hostFile = Join-Path $PSScriptRoot 'fixtures/dt-job-park/host.py'
    $parkHostProcess = Start-Process python3 -ArgumentList @('"' + $hostFile + '"', '"' + $parkTemp + '"') -PassThru -RedirectStandardOutput (Join-Path $parkTemp 'host.stdout.log') -RedirectStandardError (Join-Path $parkTemp 'host.stderr.log')
    $deadline = [DateTime]::UtcNow.AddSeconds(10)
    while (-not (Test-Path -LiteralPath (Join-Path $parkTemp 'port')) -and [DateTime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 50 }
    $env:CC_HOST_URL = 'http://127.0.0.1:' + [IO.File]::ReadAllText((Join-Path $parkTemp 'port'))
    NewRun
    if ($Shard -eq 1) {
        Case 'identity refusals and cheap guard bypass' {
            foreach ($pair in @(@('CC_WORKER','DT_JOB_PARK_WORKER'), @('DT_JOB_ID','DT_JOB_PARK_WORKER'), @('DT_BUILD_COORDINATOR_ID','DT_JOB_PARK_COORDINATOR'), @('DT_BUILD_HEADLESS','DT_JOB_PARK_COORDINATOR'))) {
                [Environment]::SetEnvironmentVariable($pair[0], 'fixture')
                $before = @(Get-Content (Join-Path $parkTemp 'gets.jsonl') -ErrorAction SilentlyContinue).Count
                Refused @() $pair[1]
                Check ((CallJob @('wait','-RunFolder',$parkRun,'-JobId','j-0001','-TimeoutSec','1')).result -eq 'wait_timeout') "$($pair[0]) guard fails open"
                Check (@(Get-Content (Join-Path $parkTemp 'gets.jsonl') -ErrorAction SilentlyContinue).Count -eq $before) 'cheap check skips HTTP'
                [Environment]::SetEnvironmentVariable($pair[0], $null)
            }
            $env:CC_SESSION_ID = ''; Refused @() 'DT_JOB_PARK_IDENTITY'
            Check ((CallJob @('wait','-RunFolder',$parkRun,'-JobId','j-0001','-TimeoutSec','1')).result -eq 'wait_timeout') 'plain script unchanged'
            $env:CC_SESSION_ID = 'park-owner'; Refused @('-CoordinatorId','fixture') 'DT_JOB_PARK_COORDINATOR'
        }
        Case 'cgroup, session, managed validation' {
            Put $env:DT_JOB_PARK_CGROUP_PATH '0::/wrong.scope'; Refused @() 'DT_JOB_PARK_CGROUP'
            Check ((CallJob @('wait','-RunFolder',$parkRun,'-JobId','j-0001','-TimeoutSec','1')).result -eq 'wait_timeout') 'cgroup uncertainty opens guard'
            Put $env:DT_JOB_PARK_CGROUP_PATH '0::/ccv2-session-park-owner-g0.scope/child'
            foreach ($change in @(@('is_open',$false), @('read_only',$true), @('engine','other'), @('segment_status','staged'), @('role','worker'))) {
                $old = $parkConfig.session[$change[0]]; $parkConfig.session[$change[0]] = $change[1]; HostConfig
                Refused @() 'DT_JOB_PARK_SESSION'; $parkConfig.session[$change[0]] = $old
            }
            HostConfig
            $registry = Get-DtJobRegistryPath
            New-Item -ItemType Directory -Path (Split-Path -Parent $registry) -Force | Out-Null
            Put $registry @{ runs = @(@{ run_folder = $parkRun; managed = $true; run_id = 'managed-fixture'; build_state_path = (Join-Path $parkRun '_build-state.md'); pinned_host = 'codex'; director = $null }) }
            Refused @() 'DT_JOB_PARK_MANAGED'
            Check ((CallJob @('wait','-RunFolder',$parkRun,'-JobId','j-0001','-TimeoutSec','1')).result -eq 'wait_timeout') 'managed guard unchanged'
            Put $registry @{ runs = @() }
        }
        Case 'capability pin and bounded probe' {
            foreach ($version in @(@{}, @{capabilities='defer-until-turn-end'}, @{capabilities=@('other')})) {
                $parkConfig.version = $version; HostConfig; Refused @() 'DT_JOB_PARK_CAPABILITY'
                $w = CallJob @('wait','-RunFolder',$parkRun,'-JobId','j-0001','-TimeoutSec','1')
                Check ($w.result -eq 'wait_timeout' -and -not $w.Contains('code')) 'capability absent: no guard stdout'
            }
            $parkConfig.version = @{capabilities=@('defer-until-turn-end')}; HostConfig
            Check ((CallJob @('wait','-RunFolder',$parkRun,'-JobId','j-0001','-TimeoutSec','1')).result -eq 'park_required') 'eligible guard requires park'
            Check ((CallJob @('wait','-RunFolder',$parkRun,'-JobId','j-0001','-Foreground','-TimeoutSec','1')).result -eq 'wait_timeout') 'Foreground bypass'
            $parkConfig.version_hang = $true; HostConfig
            $clock = [Diagnostics.Stopwatch]::StartNew(); $e = Get-DtJobParkEligibility $parkRun
            Check ($e.code -eq 'DT_JOB_PARK_CAPABILITY' -and $clock.Elapsed.TotalSeconds -lt 2.1) 'probe deadline at most two seconds'
            $parkConfig.Remove('version_hang'); HostConfig
        }
        Case 'input validation and direct terminal' {
            Refused @('-Any','-All') 'DT_JOB_PARK_MODE'
            $reply = Invoke-TestShell -File $parkDtJob -Arguments @('park','-RunFolder',$parkRun,'-JobId','missing','-Json')
            Check ($reply.ErrorText -match 'DT_JOB_PARK_JOBS') 'unknown job validation'
            Put $parkCheckpoint ''; Refused @() 'DT_JOB_PARK_CHECKPOINT'; Put $parkCheckpoint 'saved checkpoint'
            $reply = Invoke-TestShell -File $parkDtJob -Arguments @('park','-RunFolder',$parkRun,'-JobId','j-0001','-Checkpoint',$parkCheckpoint,'-ResumeInstruction','x','-Json')
            Check ($reply.ErrorText -match 'DT_JOB_PARK_RESUME') 'useful resume required'
            Finish; $p = Arm
            Check ($p.result -eq 'finished' -and -not (Test-Path (Join-Path $parkRun 'parks'))) 'terminal wait envelope arms nothing'
        }
    }
    if ($Shard -eq 2) {
        Case 'coalescing and automatic attribution' {
            $p = Arm; $copy = Arm
            Check ($copy.notifier_job_id -eq $p.notifier_job_id -and $copy.request_id -eq $p.request_id) 'duplicate coalesced'
            $saved = Get-Content -Raw (RecordPath $p) | ConvertFrom-Json -AsHashtable
            Check ($saved.owner.id -eq 'park-owner' -and $saved.checkpoint_sha256.Length -eq 64 -and $saved.request_id) 'durable identity/checkpoint/receipt'
            $env:CC_SESSION_ID = 'wrong-inherited-owner'; Finish; $done = AwaitPark $p; $post = @(Posts)[-1]
            Check ($done.outcome -eq 'delivered') 'completion delivered'
            $spec = Get-Content -Raw (Join-Path $parkRun "jobs/$($p.notifier_job_id)/spec.json") | ConvertFrom-Json -AsHashtable
            Check (-not $spec.environment.Contains('CC_SESSION_ID') -and $spec.argument_list.Count -eq 2 -and $spec.argument_list[0] -eq '-ParkRecord') 'notifier receives only its persisted record path and no caller identity'
            Check ($post.headers['X-CC-Session-Id'] -eq 'park-owner' -and -not $post.headers.Contains('Cookie') -and $post.headers.Host.StartsWith('127.0.0.1:') -and $post.peer -eq '127.0.0.1') 'cookie-free loopback session attribution'
            Check ($post.body.defer_until_turn_end -eq $true -and $post.body.text.StartsWith('<task-notification>') -and [Text.Encoding]::UTF8.GetByteCount($post.body.text) -le 4096) 'bounded deferred notification'
            $env:CC_SESSION_ID = 'park-owner'
            Check ((Arm).result -eq 'finished') 'all-terminal repeat returns the ledger directly'
            Refused @('-Retry',$p.park_id) 'DT_JOB_PARK_RETRY'
        }
        foreach ($mode in @('500','not_admitted','hang','reset','no_receipt','uncertain','uncertain_receipt','queued','queued_uncertain','sending','transport_accepted','handoff_uncertain')) {
            Case "delivery $mode" {
                NewRun; $parkConfig.post = $mode; HostConfig
                $before = @(Posts).Count; $p = Arm; Finish -ExitCode 7 -Status failed; $done = AwaitPark $p
                $expected = if ($mode -in @('500','not_admitted')) { 'failed' } elseif ($mode -eq 'queued') { 'delivered' } else { 'unknown' }
                Check ($done.outcome -eq $expected) "$mode outcome $expected (got $($done.outcome))"
                Check (@(Posts)[-1].body.text.Contains('event=failure result=finished') -and @(Posts)[-1].body.text.Contains('j-0001 failed exit=7')) 'actual failure and exit code appear in notification'
                Check (@(Posts).Count -eq $before + 1) "$mode posted once"
                Check ((Get-DtJobRecord -RunFolder $parkRun -JobId 'j-0001').exit_code -eq 7) 'original exit preserved'
                $status = CallJob @('status','-RunFolder',$parkRun,'-JobId',$p.notifier_job_id)
                Check ($status.park_notification.outcome -eq $expected) 'callback outcome visible in status'
                if ($expected -eq 'failed') {
                    $parkConfig.post = 'ok'; HostConfig; $retry = CallJob @('park','-RunFolder',$parkRun,'-Retry',$p.park_id)
                    $retried = AwaitPark $retry
                    Check ($retried.outcome -eq 'delivered' -and $retried.request_id -eq $p.request_id) 'explicit retry reuses receipt'
                } else { Refused @('-Retry',$p.park_id) 'DT_JOB_PARK_RETRY' }
            }
        }
    }
    if ($Shard -eq 3) {
        foreach ($change in @(@('provider_session_id','replacement'), @('launch_gen',1), @('conversation_id','replacement'), @('active_session_id','replacement'), @('is_open',$false))) {
            Case "owner stop $($change[0])" {
                NewRun; $p = Arm; $old = $parkConfig.session[$change[0]]; $parkConfig.session[$change[0]] = $change[1]; HostConfig
                $before = @(Posts).Count; Finish; $done = AwaitPark $p
                Check ($done.outcome -eq 'stopped' -and $done.detail -eq $(if ($change[0] -eq 'is_open') { 'stopped: session closed' } else { 'stopped: owner changed' })) 'owner stop reason'
                Check (@(Posts).Count -eq $before) 'unsafe session receives no POST'
                $parkConfig.session[$change[0]] = $old; HostConfig; Refused @('-Retry',$p.park_id) 'DT_JOB_PARK_RETRY'
            }
        }
        foreach ($mode in @('Any','All')) {
            Case "$mode initial ledger read" {
                NewRun
                $second = Get-DtJobRecord -RunFolder $parkRun -JobId 'j-0001'; $second.job_id = 'j-0002'; $second.depends_on = @('j-0002')
                Save-DtJobRecord -RunFolder $parkRun -Record $second; Finish
                $p = CallJob @('park','-RunFolder',$parkRun,'-JobId','j-0001,j-0002',"-$mode",'-Checkpoint',$parkCheckpoint,'-ResumeInstruction','Continue the saved pending work')
                if ($mode -eq 'All') { Start-Sleep -Seconds 2; Check (@(Posts | Where-Object { $_.body.request_id -eq $p.request_id }).Count -eq 0) 'All still pending'; Finish j-0002 }
                $done = AwaitPark $p
                Check ($done.outcome -eq 'delivered' -and $done.ledger_result.result -eq 'finished') "$mode canonical wait"
                Check (-not ($done.job_ids -contains $p.notifier_job_id)) 'notifier never watches itself'; Finish j-0002
            }
        }
        foreach ($mode in @('missing','invalid','crash','stall')) {
            Case "actionable $mode" {
                # Hold a valid receipt in flight to expose the durable pre-send unknown state.
                if ($mode -eq 'invalid') {
                    $parkConfig.post_delay_sec = 1; HostConfig
                    $env:DT_JOB_PARK_POST_TIMEOUT_MS = '2000'
                }
                NewRun; $p = Arm; $r = Get-DtJobRecord -RunFolder $parkRun -JobId 'j-0001'
                if ($mode -eq 'missing') { Remove-Item -LiteralPath (Join-Path $parkRun 'jobs/j-0001.json') }
                elseif ($mode -eq 'invalid') { Put (Join-Path $parkRun 'jobs/j-0001.json') '{broken' }
                else {
                    $r.status = 'running'; $r.started = [DateTime]::UtcNow.AddMinutes(-5).ToString('o')
                    $r.pid = if ($mode -eq 'crash') { 99999999 } else { $PID }
                    $r.process_start_utc = if ($mode -eq 'crash') { $null } else { Get-DtJobProcessStartUtc -ProcessId $PID }
                    $r.runner_pid = $r.pid; $r.runner_start_utc = $r.process_start_utc
                    Save-DtJobRecord -RunFolder $parkRun -Record $r
                }
                # Run-level status cannot parse the intentionally invalid watched ledger.
                # unknown is persisted before POST and is not proof that the notifier finished.
                # Read only the notifier's own ledger until its runner has actually finished.
                $deadline = [DateTime]::UtcNow.AddSeconds(35)
                $sawUnknown = $false
                do {
                    Start-Sleep -Milliseconds 200
                    $done = Get-Content -Raw (RecordPath $p) | ConvertFrom-Json -AsHashtable
                    if ($done.outcome -eq 'unknown') { $sawUnknown = $true }
                    $notifier = Get-DtJobRecord -RunFolder $parkRun -JobId $p.notifier_job_id
                } while (-not (Test-DtJobTerminal $notifier.status) -and [DateTime]::UtcNow -lt $deadline)
                $done = Get-Content -Raw (RecordPath $p) | ConvertFrom-Json -AsHashtable
                Write-Output "Actionable ${mode}: observed outcome=$($done.outcome)"
                Check (Test-DtJobTerminal $notifier.status) "$mode notifier finished within the unchanged deadline"
                Check ($done.outcome -eq 'delivered') "$mode failure notification delivered"
                $actual = $done.ledger_result
                Check ($(if ($mode -eq 'crash') { @($actual.jobs | Where-Object status -eq 'orphaned').Count -eq 1 } elseif ($mode -eq 'stall') { $actual.result -eq 'stalled' } else { $actual.result -eq 'failure' })) "$mode ledger failure retained"
                if ($mode -eq 'invalid') {
                    $posts = @(Posts | Where-Object { $_.body.request_id -eq $p.request_id })
                    Check $sawUnknown 'invalid ledger fixture observes in-flight unknown without ending the wait'
                    Check ($posts.Count -eq 1 -and $posts[0].body.text.Contains('event=failure result=failure') -and $posts[0].body.text.Contains('Conversion from JSON failed')) 'invalid ledger posts one bounded parse failure notification'
                    $parkConfig.Remove('post_delay_sec'); HostConfig
                    $env:DT_JOB_PARK_POST_TIMEOUT_MS = '300'
                }
            }
        }
        Case 'silent notifier remains active beyond the stall threshold' {
            NewRun
            # Keep the watched fixture queued so its own stall cannot end the notifier early.
            # Disable CPU credit in both real runners: only the notifier's log-folder
            # progress can keep it active. The silent control must actually stall.
            $oldCpu = $env:DT_JOB_ACTIVE_CPU_PERCENT
            $env:DT_JOB_ACTIVE_CPU_PERCENT = '1000000'
            $oldHeartbeat = $env:DT_JOB_HEARTBEAT_SEC
            $env:DT_JOB_HEARTBEAT_SEC = '2'
            try {
            $control = CallJob @('start','-RunFolder',$parkRun,'-Kind','command','-ReadOnly','-Command','Start-Sleep -Seconds 60')
            $p = Arm
            Start-Sleep -Seconds ([int]$env:DT_JOB_STALL_SEC + 4)
            $notifier = Get-DtJobRecord -RunFolder $parkRun -JobId $p.notifier_job_id
            $elapsed = ([DateTime]::UtcNow - (ConvertTo-DtJobUtc $notifier.started)).TotalSeconds
            $status = CallJob @('status','-RunFolder',$parkRun)
            $activity = Get-DtJobActivity -RunFolder $parkRun -Record $notifier
            Write-Output "Silent notifier: elapsed=$elapsed stall_threshold=$env:DT_JOB_STALL_SEC stalled=$($activity.stalled) activity=$($activity.line)"
            Check ($elapsed -gt [int]$env:DT_JOB_STALL_SEC) 'notifier checked after its configured stall threshold'
            Check ($notifier.status -eq 'running' -and -not $activity.stalled -and $p.notifier_job_id -notin $status.stalled) 'actual notifier activity and reported stall list remain unstalled'
            Check ($control.job_id -in $status.stalled) 'silent control without log-folder progress is reported stalled with CPU credit disabled'
            $null = CallJob @('cancel','-RunFolder',$parkRun,'-JobId',$control.job_id)
            Finish
            $done = AwaitPark $p
            Check ($done.outcome -eq 'delivered' -and $done.ledger_result.result -eq 'finished') 'long silent wait completion delivered'
            $log = [IO.File]::ReadAllText((Join-Path $parkRun "jobs/$($p.notifier_job_id)/logs/park-progress.log"))
            Check (([regex]::Matches($log,'foreground wait renewal')).Count -gt 2 -and $activity.file_changes -gt 2) 'renewals produce runner-observed log-folder progress'
            } finally {
                $env:DT_JOB_ACTIVE_CPU_PERCENT = $oldCpu
                $env:DT_JOB_HEARTBEAT_SEC = $oldHeartbeat
            }
        }
    }
}
catch { $script:parkFailed++; Write-Output "ASSERT_FAIL: setup: $($_.Exception.Message) $($_.ScriptStackTrace)" }
finally {
    if ($parkHostProcess) { if (-not $parkHostProcess.HasExited) { $parkHostProcess.Kill($true); $parkHostProcess.WaitForExit() }; $parkHostProcess.Dispose() }
    foreach ($name in @((Get-ChildItem Env:).Name)) { if (-not $savedParkEnv.ContainsKey($name)) { [Environment]::SetEnvironmentVariable($name, $null) } }
    foreach ($name in $savedParkEnv.Keys) { [Environment]::SetEnvironmentVariable($name, $savedParkEnv[$name]) }
    Write-Output "SUMMARY: $script:parkPassed passed, $script:parkFailed failed; fixtures $parkTemp"
    Remove-Item -LiteralPath $parkTemp -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:parkFailed) { exit 1 }
exit 0
