# AI-179 gate acceptance and worker-interrupt detection. Fake CLIs and fake gates only;
# no model calls and no real release gates.
foreach ($name in @('DT_JOB_ID','DT_JOB_DIR','DT_BUILD_COORDINATOR_ID')) { Remove-Item -LiteralPath ('Env:'+$name) -ErrorAction SilentlyContinue }
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../dispatch.ps1')
. (Join-Path $PSScriptRoot 'fixtures/router-test-codex-home.ps1')
$scratchBase = if ($env:DT_GATE_TEST_ROOT) { $env:DT_GATE_TEST_ROOT } elseif (-not $IsWindows -and [IO.Directory]::Exists('/dev/shm')) { '/dev/shm' } else { [IO.Path]::GetTempPath() }
$temp = Join-Path $scratchBase ('gate-acceptance-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($temp)
$gateFixtures = Join-Path $PSScriptRoot 'fixtures/gate'
$runner = (Resolve-Path (Join-Path $PSScriptRoot '../run-gate.sh')).Path
$sha = '916292fb32f39e2abf7eb1f9e8e2a52b892cf09e'
$checks = 0
function Check([bool]$Condition, [string]$Name) { if (-not $Condition) { throw "FAIL: $Name" }; $script:checks++; "PASS: $Name" }
function Reject([scriptblock]$Action, [string]$Pattern) { try { & $Action | Out-Null } catch { Check ($_.Exception.Message -match $Pattern) "reject $Pattern ($($_.Exception.Message))"; return }; throw "FAIL: accepted $Pattern" }
function New-GateCase([string]$Name, [string]$Log, [object]$ExitCode = 0, [datetime]$Finished = [datetime]::UtcNow, [object]$Summary) {
    $dir = Join-Path $temp ('case-' + $Name); [void][IO.Directory]::CreateDirectory($dir)
    $logPath = Join-Path $dir 'gate.log'
    $summaryPath = Join-Path $dir 'results/gate-summary.json'
    [IO.File]::WriteAllText($logPath, $Log.Replace('{SUMMARY}', $summaryPath))
    if ($null -ne $ExitCode) {
        $marker = [ordered]@{exit_code=$ExitCode; started_utc=$Finished.AddSeconds(-5).ToString('o'); finished_utc=$Finished.ToString('o'); argv=@('pwsh','-File','deploy/release-gate.ps1','-Quick'); runner='run-gate.sh/1'}
        [IO.File]::WriteAllText($logPath + '.exit.json', ($marker | ConvertTo-Json -Compress))
    }
    if ($Summary) {
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $summaryPath))
        [IO.File]::WriteAllText($summaryPath, ($Summary | ConvertTo-Json -Compress))
    }
    return $logPath
}
$greenQuick = "gate-lock: acquired`nrelease gate at $sha (tree x)`nweb-desktop: exit 0 in 85s`nrelease gate GREEN at $sha (desktop 0.1.33)`nquick gate GREEN: the branch may merge; the release-train gate on main records the shippable gate`nsummary: {SUMMARY} (automatic results are cleaned on exit; recorded release summaries are durable)`n"
$before = [datetime]::UtcNow.AddMinutes(-1)
$saved = @{}
foreach ($name in @('DT_MODEL_ROUTER_STATE','DT_MODEL_ROUTER_ALERT_TRANSPORT','M04_FAKE_ARGS','M04_FAKE_MODE','M04_FAKE_REPORT','M04_FAKE_GATE_MODE','M04_FAKE_ROLLOUT_EXTRA','M04_REPO_ROOT','FAKE_GATE_TEXT','DT_MODEL_ROUTER_CLAUDE_PROJECTS')) { $saved[$name] = [Environment]::GetEnvironmentVariable($name, 'Process') }
$fixture = Enter-RouterTestCodexHome
try {
    # ---- Test-GateAcceptance
    $v = Test-GateAcceptance -LogPath (New-GateCase 'green' $greenQuick) -Kind quick -Sha $sha -NotBeforeUtc $before
    Check ($v.pass -and $v.sha -ceq $sha -and $v.exit_code -eq 0 -and -not $v.summary_checked -and @($v.reasons).Count -eq 0) 'green quick log, exit 0 and absent summary file pass'
    Check ((Format-GateAcceptanceLine $v) -ceq "GATE_ACCEPTANCE: PASSED $sha") 'passed line names the sha'
    $v = Test-GateAcceptance -LogPath (New-GateCase 'green-summary' $greenQuick -Summary @{green=$true; sha=$sha}) -Kind quick -NotBeforeUtc $before
    Check ($v.pass -and $v.summary_checked) 'present green summary file is validated and passes'
    $v = Test-GateAcceptance -LogPath (New-GateCase 'full' ($greenQuick -replace '(?m)^quick gate GREEN.*\n','')) -Kind full -NotBeforeUtc $before
    Check ($v.pass) 'full gate needs no quick line'
    $v = Test-GateAcceptance -LogPath (New-GateCase 'full-as-quick' ($greenQuick -replace '(?m)^quick gate GREEN.*\n','')) -Kind quick -NotBeforeUtc $before
    Check (-not $v.pass -and ($v.reasons -join ';') -match 'quick gate GREEN') 'quick kind requires the quick GREEN line'

    $ai153 = Join-Path $temp 'ai153'; [void][IO.Directory]::CreateDirectory($ai153)
    Copy-Item -LiteralPath (Join-Path $gateFixtures 'ai153-quick-retry.log') -Destination (Join-Path $ai153 'quick-retry.log')
    $v = Test-GateAcceptance -LogPath (Join-Path $ai153 'quick-retry.log') -Kind quick -NotBeforeUtc $before
    $joined = $v.reasons -join '; '
    Check (-not $v.pass -and $joined -match 'exit file missing' -and $joined -match 'release gate GREEN' -and $joined -match 'quick gate GREEN' -and $joined -match 'summary') "AI-153 log fails on every missing marker ($joined)"
    [IO.File]::WriteAllText((Join-Path $ai153 'quick-retry.log.exit.json'), '{"exit_code":0,"started_utc":"' + [datetime]::UtcNow.ToString('o') + '","finished_utc":"' + [datetime]::UtcNow.ToString('o') + '","argv":[],"runner":"run-gate.sh/1"}')
    $v = Test-GateAcceptance -LogPath (Join-Path $ai153 'quick-retry.log') -Kind quick -NotBeforeUtc $before
    Check (-not $v.pass -and $v.exit_code -eq 0 -and ($v.reasons -join ';') -notmatch 'exit file') 'AI-153 log fails even with an exit-0 marker'

    $v = Test-GateAcceptance -LogPath (New-GateCase 'no-exit' $greenQuick -ExitCode $null) -Kind quick -NotBeforeUtc $before
    Check (-not $v.pass -and @($v.reasons).Count -eq 1 -and $v.reasons[0] -match 'exit file missing') 'missing exit file fails'
    $v = Test-GateAcceptance -LogPath (New-GateCase 'exit130' $greenQuick -ExitCode 130) -Kind quick -NotBeforeUtc $before
    Check (-not $v.pass -and $v.exit_code -eq 130 -and $v.reasons[0] -ceq 'gate exited 130') 'exit_code 130 fails'
    $v = Test-GateAcceptance -LogPath (New-GateCase 'red' ($greenQuick + "release gate RED at $sha (desktop 0.1.33)`n")) -Kind quick -NotBeforeUtc $before
    Check (-not $v.pass -and ($v.reasons -join ';') -match 'release gate RED') 'RED line fails'
    $v = Test-GateAcceptance -LogPath (New-GateCase 'interrupted' ($greenQuick + "gate: interrupted by signal 2; exiting 130 (an interrupted gate never passes)`n")) -Kind quick -NotBeforeUtc $before
    Check (-not $v.pass -and ($v.reasons -join ';') -match 'interrupted by signal') 'interrupted line fails'
    $v = Test-GateAcceptance -LogPath (New-GateCase 'sha' $greenQuick) -Kind quick -Sha ('b' * 40) -NotBeforeUtc $before
    Check (-not $v.pass -and ($v.reasons -join ';') -match 'does not match expected') 'sha mismatch fails'
    $v = Test-GateAcceptance -LogPath (New-GateCase 'summary-red' $greenQuick -Summary @{green=$false; sha=$sha}) -Kind quick -NotBeforeUtc $before
    Check (-not $v.pass -and $v.summary_checked -and ($v.reasons -join ';') -match 'green=true') 'present summary with green=false fails'
    $v = Test-GateAcceptance -LogPath (New-GateCase 'summary-sha' $greenQuick -Summary @{green=$true; sha=('c' * 40)}) -Kind quick -NotBeforeUtc $before
    Check (-not $v.pass -and ($v.reasons -join ';') -match 'summary sha') 'present summary with another sha fails'
    $v = Test-GateAcceptance -LogPath (New-GateCase 'no-summary-line' ($greenQuick -replace '(?m)^summary:.*\n','')) -Kind quick -NotBeforeUtc $before
    Check (-not $v.pass -and ($v.reasons -join ';') -match 'gate-summary\.json') 'missing summary line fails'
    $v = Test-GateAcceptance -LogPath (New-GateCase 'stale' $greenQuick -Finished ([datetime]::UtcNow.AddHours(-2))) -Kind quick -NotBeforeUtc $before
    Check (-not $v.pass -and ($v.reasons -join ';') -match 'exit file is stale') 'stale exit file fails'
    $staleLog = New-GateCase 'stale-log' $greenQuick
    [IO.File]::SetLastWriteTimeUtc($staleLog, [datetime]::UtcNow.AddHours(-2))
    $v = Test-GateAcceptance -LogPath $staleLog -Kind quick -NotBeforeUtc $before
    Check (-not $v.pass -and ($v.reasons -join ';') -match 'gate log is stale') 'stale log fails'
    $v = Test-GateAcceptance -LogPath (New-GateCase 'interrupts' $greenQuick) -Kind quick -NotBeforeUtc $before -Interrupts @([pscustomobject]@{timestamp='2026-12-17T09:17:42.567Z'; kind='ctrl-c'; detail='write_stdin'})
    Check (-not $v.pass -and ($v.reasons -join ';') -match 'worker sent 1 interrupt') 'worker interrupts fail an otherwise green gate'
    $badMarker = New-GateCase 'bad-marker' $greenQuick
    [IO.File]::WriteAllText($badMarker + '.exit.json', '{"exit_code":"0","finished_utc":"' + [datetime]::UtcNow.ToString('o') + '","runner":"other"}')
    $v = Test-GateAcceptance -LogPath $badMarker -Kind quick -NotBeforeUtc $before
    Check (-not $v.pass -and ($v.reasons -join ';') -match 'integer exit_code' -and ($v.reasons -join ';') -match 'not written by run-gate') 'string exit_code and foreign runner fail'
    $v = Test-GateAcceptance -LogPath (Join-Path $temp 'missing/gate.log') -Kind full
    Check (-not $v.pass -and ($v.reasons -join ';') -match 'gate log missing') 'missing log fails without throwing'

    # ---- Prompt detection
    Check (Test-GatePromptInvocation 'Run `pwsh -NoProfile -File deploy/release-gate.ps1 -Quick` to completion.') 'gate invocation detected'
    Check (-not (Test-GatePromptInvocation 'Edit the code; do NOT run deploy/release-gate.ps1 yourself.')) 'path-only mention is not a gate run'
    Check ((Get-GatePromptCommand 'Run `pwsh -NoProfile -File deploy/release-gate.ps1 -Quick` to completion > x.log') -ceq 'pwsh -NoProfile -File deploy/release-gate.ps1 -Quick') 'gate command extracted without prose or backticks'
    Check ((Get-GatePromptCommand 'then pwsh -NoProfile -File deploy/release-gate.ps1 -Quick > /tmp/q.log 2>&1') -ceq 'pwsh -NoProfile -File deploy/release-gate.ps1 -Quick') 'gate command extracted without redirection'
    Check ((Get-GatePromptKind 'pwsh -File deploy/release-gate.ps1 -Quick') -eq 'quick' -and (Get-GatePromptKind 'pwsh -File deploy/release-gate.ps1') -eq 'full') 'gate kind defaults from -Quick'

    # ---- Find-WorkerInterrupt
    $scan = Find-WorkerInterrupt -Lane codex -Path (Join-Path $gateFixtures 'ai153-rollout-interrupt.jsonl')
    Check ($scan.scanned -and @($scan.interrupts).Count -eq 1 -and $scan.interrupts[0].kind -eq 'ctrl-c' -and $scan.interrupts[0].timestamp -eq '2026-12-17T09:17:42.567Z' -and $scan.interrupts[0].detail.Length -le 200 -and $scan.interrupts[0].detail -match 'write_stdin') 'AI-153 rollout yields exactly one ctrl-c'
    $scan = Find-WorkerInterrupt -Lane codex -Path (Join-Path $PSScriptRoot 'fixtures/codex-rollout-exec-shape.jsonl')
    Check ($scan.scanned -and @($scan.interrupts).Count -eq 0) 'clean rollout yields none'
    $jsonForm = Join-Path $temp 'json-form.jsonl'
    @(
        (@{timestamp='t1'; type='response_item'; payload=@{type='function_call'; name='write_stdin'; arguments=(@{session_id=3; chars=[string][char]3} | ConvertTo-Json -Compress)}} | ConvertTo-Json -Compress -Depth 5),
        (@{timestamp='t2'; type='response_item'; payload=@{type='function_call'; name='write_stdin'; arguments='{"session_id":3,"chars":"\u001c"}'}} | ConvertTo-Json -Compress -Depth 5),
        (@{timestamp='t3'; type='response_item'; payload=@{type='function_call'; name='write_stdin'; arguments='{"session_id":3,"chars":"","yield_time_ms":300000}'}} | ConvertTo-Json -Compress -Depth 5),
        (@{timestamp='t4'; type='response_item'; payload=@{type='function_call'; name='exec_command'; arguments='{"cmd":"ps aux | grep gate; kill -INT 4242"}'}} | ConvertTo-Json -Compress -Depth 5),
        (@{timestamp='t5'; type='response_item'; payload=@{type='custom_tool_call'; name='exec'; input='const r=await tools.exec_command({cmd:"echo kill; grep -c pkill log"});text(r)'}} | ConvertTo-Json -Compress -Depth 5),
        (@{timestamp='t6'; type='response_item'; payload=@{type='custom_tool_call'; name='exec'; input="const r=await tools.exec_command({cmd:'timeout 5 sleep 1 && /usr/bin/pkill -f release-gate'});text(r)"}} | ConvertTo-Json -Compress -Depth 5),
        (@{timestamp='t7'; type='response_item'; payload=@{type='function_call'; name='shell'; arguments='{"command":["bash","-lc","killall pwsh"]}'}} | ConvertTo-Json -Compress -Depth 5),
        'not json at all'
    ) | Set-Content -LiteralPath $jsonForm
    $scan = Find-WorkerInterrupt -Lane codex -Path $jsonForm
    $kinds = @($scan.interrupts | ForEach-Object { "$($_.timestamp):$($_.kind)" }) -join ','
    Check ($scan.scanned -and $kinds -ceq 't1:ctrl-c,t2:ctrl-c,t4:kill,t6:kill,t7:kill') "JSON-argument and embedded forms classified ($kinds)"
    $scan = Find-WorkerInterrupt -Lane claude -Path (Join-Path $gateFixtures 'claude-stream-killshell.jsonl')
    $kinds = @($scan.interrupts | ForEach-Object { "$($_.timestamp):$($_.kind):$($_.detail.Split(' ')[0])" }) -join ','
    Check ($scan.scanned -and @($scan.interrupts).Count -eq 2 -and $scan.interrupts[0].detail -like 'KillShell*' -and $scan.interrupts[1].detail -match 'pkill') "Claude stream finds KillShell and Bash pkill only ($kinds)"
    $plain = Join-Path $temp 'stderr.log'; [IO.File]::WriteAllText($plain, "plain stderr`nno events`n")
    $scan = Find-WorkerInterrupt -Lane claude -Path $plain
    Check (-not $scan.scanned -and @($scan.interrupts).Count -eq 0) 'plain stderr stream is not a scan'
    foreach ($missing in @($null, '', (Join-Path $temp 'nope.jsonl'))) {
        $scan = Find-WorkerInterrupt -Lane codex -Path $missing
        Check (-not $scan.scanned -and @($scan.interrupts).Count -eq 0) "missing log '$missing' returns scanned=false"
    }
    $unreadable = Join-Path $temp 'unreadable.jsonl'; [IO.File]::WriteAllText($unreadable, '{}')
    if (-not $IsWindows) {
        [IO.File]::SetUnixFileMode($unreadable, [IO.UnixFileMode]::None)
        $scan = Find-WorkerInterrupt -Lane codex -Path $unreadable
        Check (-not $scan.scanned) 'unreadable log returns scanned=false without throwing'
        [IO.File]::SetUnixFileMode($unreadable, [IO.UnixFileMode]'UserRead,UserWrite')
    }
    $env:DT_MODEL_ROUTER_CLAUDE_PROJECTS = Join-Path $temp 'claude-projects'
    $slug = Join-Path $env:DT_MODEL_ROUTER_CLAUDE_PROJECTS '-fixture-repo'; [void][IO.Directory]::CreateDirectory($slug)
    Copy-Item -LiteralPath (Join-Path $gateFixtures 'claude-stream-killshell.jsonl') -Destination (Join-Path $slug '0b6c2f4e-1111-4222-8333-944455556666.jsonl')
    Check ((Find-ClaudeWorkerTranscript -SessionId '0b6c2f4e-1111-4222-8333-944455556666') -like '*-fixture-repo*') 'Claude transcript located by session id'
    Check ($null -eq (Find-ClaudeWorkerTranscript -SessionId '../etc')) 'Claude transcript lookup refuses a non-id'
    Remove-Item Env:DT_MODEL_ROUTER_CLAUDE_PROJECTS

    # ---- Worker rule text
    . (Join-Path $PSScriptRoot '../../worker-session.ps1')
    $rule = Get-WorkerSessionRule
    foreach ($text in @('report result only','NEVER run dt-session-audit','cc-report --needs-danny','ccv2-close-self','Never send Ctrl-C, kill, or any other signal to a gate','write_stdin with empty chars and yield_time_ms of 300000 or more','report that with the tail of its log instead of interrupting it','never from your own reading of partial output')) {
        Check ($rule.Contains($text)) "worker rule contains '$text'"
    }

    # ---- dispatch.ps1 through the real Codex/Claude wrappers and the fake CLI
    $env:DT_MODEL_ROUTER_STATE = Join-Path $temp 'state'; [void][IO.Directory]::CreateDirectory($env:DT_MODEL_ROUTER_STATE)
    $env:M04_FAKE_ARGS = Join-Path $temp 'args.log'; [IO.File]::WriteAllText($env:M04_FAKE_ARGS, '')
    $env:M04_REPO_ROOT = (Resolve-Path (Join-Path $PSScriptRoot '../../..')).Path
    $transport = Join-Path $temp 'alert.ps1'; 'param($request); [pscustomobject]@{id="fixture"}' | Set-Content $transport
    $env:DT_MODEL_ROUTER_ALERT_TRANSPORT = $transport
    @{checked_at=(Get-Date).ToString('o')} | ConvertTo-Json | Set-Content (Join-Path $env:DT_MODEL_ROUTER_STATE 'last-check.json')
    $roster = Get-Content (Join-Path $PSScriptRoot '../../../references/model-router/default-roster.json') -Raw | ConvertFrom-Json
    $roster.approved = $true; $roster.approved_at = '2026-11-05T00:00:00Z'
    $roster | ConvertTo-Json -Depth 30 | Set-Content (Join-Path $env:DT_MODEL_ROUTER_STATE 'roster.json')
    $catalogPath = Join-Path $env:CODEX_HOME 'models_cache.json'; $catalog = Get-Content $catalogPath -Raw | ConvertFrom-Json
    foreach ($catalogRow in $catalog.models) { $catalogRow | Add-Member -Force -NotePropertyName supported_reasoning_levels -NotePropertyValue @(@{effort='low'},@{effort='medium'},@{effort='high'},@{effort='xhigh'}) }
    $catalog | ConvertTo-Json -Depth 12 | Set-Content $catalogPath
    function Get-RouterVendorBlocked { param($Vendor, $UsageReadings) $false }
    function Get-RouterClaudeUsage { $null }
    function Get-RouterCodexUsage { $null }
    $repo = Join-Path $temp 'repo'; [void][IO.Directory]::CreateDirectory($repo)
    & git -C $repo init -q
    & git -C $repo -c user.email=t@example.com -c user.name=t commit --allow-empty -qm fixture
    $fakeGate = Join-Path $temp 'deploy/release-gate.ps1'; [void][IO.Directory]::CreateDirectory((Split-Path -Parent $fakeGate))
    @'
param([switch]$Quick)
$text = [IO.File]::ReadAllText($env:FAKE_GATE_TEXT)
[Console]::Out.Write($text)
if ($text -match '(?m)^release gate GREEN') { exit 0 }
exit 1
'@ | Set-Content -LiteralPath $fakeGate
    $gatePrompt = Join-Path $temp 'gate-prompt.md'
    [IO.File]::WriteAllText($gatePrompt, "Rebase, then run ``pwsh -NoProfile -File $fakeGate -Quick`` to completion with output redirected to a log, and report the result.`n")
    $real = { param($Vendor, $Arguments)
        $adapter = $Arguments.Clone()
        if ($Vendor -ne 'codex') { $adapter.Remove('AllowOutputInProject') }
        $adapter[$Vendor + 'CliPath'] = Join-Path $fixture.root 'dispatch-fake-cli.ps1'
        & (Join-Path $PSScriptRoot "../../../skills/dt-build/scripts/invoke-$Vendor-chunk.ps1") @adapter | Out-Null
    }
    $base = @{ProjectPath=$repo; Category='routine-coding'; PromptPath=$gatePrompt; SelectionReason='gate acceptance fixture'; AdHoc=$true; Lane='codex'}

    # Undeclared gate runs are refused before any launch.
    $o = $base.Clone(); $o.OutputPath = Join-Path $temp 'undeclared.md'
    Reject { Invoke-RouterDispatch $o $real } 'DISPATCH_GATE_UNDECLARED.*-GateLog'
    Check (-not (Test-Path -LiteralPath ($o.OutputPath + '.provenance.json')) -and [IO.File]::ReadAllText($env:M04_FAKE_ARGS) -eq '') 'undeclared gate writes no provenance and launches nothing'
    $cli = & pwsh -NoProfile -File (Join-Path $PSScriptRoot '../dispatch.ps1') -ProjectPath $repo -Category routine-coding -PromptPath $gatePrompt -OutputPath (Join-Path $temp 'cli-undeclared.md') -SelectionReason 'fixture' -AdHoc -Live 2>&1
    $cliCode = $LASTEXITCODE
    Check ($cliCode -eq 2 -and (($cli | Out-String) -match 'DISPATCH_GATE_UNDECLARED.*-GateLog') -and [IO.File]::ReadAllText($env:M04_FAKE_ARGS) -eq '') "dispatch.ps1 exits 2 on an undeclared gate run (exit $cliCode)"
    $o = $base.Clone(); $o.OutputPath = Join-Path $temp 'conflict.md'; $o.GateLog = Join-Path $temp 'x.log'; $o.NotGateRun = $true
    Reject { Invoke-RouterDispatch $o $real } 'DISPATCH_GATE_CONFLICT'
    $mention = Join-Path $temp 'mention.md'; [IO.File]::WriteAllText($mention, "Fix the docs. Do NOT run deploy/release-gate.ps1; the caller runs it.`n")
    $o = $base.Clone(); $o.PromptPath = $mention; $o.OutputPath = Join-Path $temp 'mention.md.out'
    $r = Invoke-RouterDispatch $o $real
    Check ($r.execution_result -eq 'success' -and $r.pass -and $r.interrupt_scan -and @($r.worker_interrupts).Count -eq 0 -and $null -eq (Get-DispatchValue $r 'gate_acceptance') -and @($r.warnings) -notcontains 'WORKER_SENT_INTERRUPT') 'path-only mention dispatches; clean interrupt scan recorded'
    $o = $base.Clone(); $o.OutputPath = Join-Path $temp 'notgate.md'; $o.NotGateRun = $true
    $env:M04_FAKE_ROLLOUT_EXTRA = Join-Path $gateFixtures 'ai153-rollout-interrupt.jsonl'
    $r = Invoke-RouterDispatch $o $real
    Remove-Item Env:M04_FAKE_ROLLOUT_EXTRA
    Check ($r.execution_result -eq 'success' -and $r.pass -and -not $r.failure_category -and @($r.worker_interrupts).Count -eq 1 -and $r.worker_interrupts[0].kind -eq 'ctrl-c' -and @($r.warnings) -contains 'WORKER_SENT_INTERRUPT') '-NotGateRun dispatch with a Ctrl-C stays a warning only'
    $ledgerRow = @(Get-Content (Join-Path $env:DT_MODEL_ROUTER_STATE 'outcomes.jsonl') | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object dispatch_id -eq $r.dispatch_id)[-1]
    Check ($ledgerRow.interrupt_scan -and @($ledgerRow.worker_interrupts).Count -eq 1) 'router outcome row carries the interrupt scan'

    # A worker whose gate writes a non-green log: FAILED, pass=false, acceptance false.
    $env:FAKE_GATE_TEXT = Join-Path $gateFixtures 'ai153-quick-retry.log'
    $env:M04_FAKE_GATE_MODE = 'run'
    [IO.File]::WriteAllText($env:M04_FAKE_ARGS, '')
    $o = $base.Clone(); $o.OutputPath = Join-Path $temp 'red.md'; $o.GateLog = Join-Path $temp 'logs/red-gate.log'
    $printed = [IO.StringWriter]::new(); $priorOut = [Console]::Out; [Console]::SetOut($printed)
    try { $r = Invoke-RouterDispatch $o $real } finally { [Console]::SetOut($priorOut) }
    $prov = Get-Content ($o.OutputPath + '.provenance.json') -Raw | ConvertFrom-Json -Depth 40
    Check (Test-Path -LiteralPath ($o.GateLog + '.exit.json')) 'fake worker ran the router runner line'
    Check ($prov.gate_acceptance.pass -eq $false -and $prov.pass -eq $false -and $prov.failure_category -eq 'acceptance' -and $prov.independent_acceptance -eq $false -and $prov.gate_acceptance.exit_code -eq 1 -and $prov.gate_acceptance.kind -eq 'quick') 'non-green gate: provenance gate_acceptance.pass=false, pass=false, acceptance false'
    Check ($printed.ToString() -match '(?m)^GATE_ACCEPTANCE: FAILED: .*gate exited 1') "GATE_ACCEPTANCE: FAILED line printed ($($printed.ToString().Trim()))"
    Check (@(Get-Content $env:M04_FAKE_ARGS | Where-Object { $_ -like 'codex|*' }).Count -eq 1 -and $prov.termination_reason -match '^GATE_ACCEPTANCE_FAILED') 'gate failure is terminal: one launch, no retry or fallback'
    $workerPromptCopy = Join-Path ([IO.Path]::GetTempPath()) ('dispatch-gate-' + $prov.dispatch_id)
    Check (-not (Test-Path -LiteralPath $workerPromptCopy) -and [IO.File]::ReadAllText($gatePrompt) -notmatch 'run-gate\.sh') 'caller prompt untouched; worker prompt copy removed'

    # The same dispatch through the CLI exits non-zero.
    [IO.File]::WriteAllText($env:M04_FAKE_ARGS, '')
    $cli = & pwsh -NoProfile -File (Join-Path $PSScriptRoot '../dispatch.ps1') -ProjectPath $repo -Category routine-coding -PromptPath $gatePrompt -OutputPath (Join-Path $temp 'cli-red.md') -SelectionReason 'fixture' -AdHoc -Lane codex -GateLog (Join-Path $temp 'logs/cli-red.log') -Live 2>&1
    $cliCode = $LASTEXITCODE
    $cliText = $cli | Out-String
    Check ($cliCode -ne 0 -and $cliText -match 'GATE_ACCEPTANCE: FAILED') "dispatch.ps1 exits non-zero on a failed gate (exit $cliCode)"

    # A worker that writes the log itself instead of using the runner fails (no exit file).
    $env:M04_FAKE_GATE_MODE = 'forge'
    $o = $base.Clone(); $o.OutputPath = Join-Path $temp 'forge.md'; $o.GateLog = Join-Path $temp 'logs/forge.log'; $o.Lane = 'claude'
    $printed = [IO.StringWriter]::new(); $priorOut = [Console]::Out; [Console]::SetOut($printed)
    try { $r = Invoke-RouterDispatch $o $real } finally { [Console]::SetOut($priorOut) }
    Check (-not $r.pass -and $r.gate_acceptance.pass -eq $false -and ($r.gate_acceptance.reasons -join ';') -match 'exit file missing' -and -not $r.interrupt_scan) 'forged log without the runner fails; Claude stream without events is unscanned'

    # A green gate run through the runner passes and is independently accepted.
    $greenText = Join-Path $temp 'green.txt'
    [IO.File]::WriteAllText($greenText, $greenQuick.Replace('{SUMMARY}', (Join-Path $temp 'gone/gate-summary.json')))
    $env:FAKE_GATE_TEXT = $greenText
    $env:M04_FAKE_GATE_MODE = 'run'
    $o = $base.Clone(); $o.OutputPath = Join-Path $temp 'green.md'; $o.GateLog = Join-Path $temp 'logs/green.log'; $o.GateSha = $sha
    $printed = [IO.StringWriter]::new(); $priorOut = [Console]::Out; [Console]::SetOut($printed)
    try { $r = Invoke-RouterDispatch $o $real } finally { [Console]::SetOut($priorOut) }
    Check ($r.pass -and $r.gate_acceptance.pass -and $r.independent_acceptance -eq $true -and -not $r.failure_category -and $r.gate_acceptance.sha -ceq $sha) 'green gate run passes and is accepted'
    Check ($printed.ToString().Trim() -ceq "GATE_ACCEPTANCE: PASSED $sha") 'GATE_ACCEPTANCE: PASSED line printed'
    # The same green log plus a worker Ctrl-C fails.
    $env:M04_FAKE_ROLLOUT_EXTRA = Join-Path $gateFixtures 'ai153-rollout-interrupt.jsonl'
    $o = $base.Clone(); $o.OutputPath = Join-Path $temp 'green-ctrlc.md'; $o.GateLog = Join-Path $temp 'logs/green-ctrlc.log'
    $printed = [IO.StringWriter]::new(); $priorOut = [Console]::Out; [Console]::SetOut($printed)
    try { $r = Invoke-RouterDispatch $o $real } finally { [Console]::SetOut($priorOut) }
    Remove-Item Env:M04_FAKE_ROLLOUT_EXTRA
    Check (-not $r.pass -and -not $r.gate_acceptance.pass -and @($r.warnings) -contains 'WORKER_SENT_INTERRUPT' -and ($r.gate_acceptance.reasons -join ';') -match 'interrupt') 'green log with a worker Ctrl-C fails'
    "SUMMARY: $checks gate-acceptance checks (fake CLIs and fake gates; no model calls)"
} finally {
    Exit-RouterTestCodexHome $fixture
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name], 'Process') }
    Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
}
