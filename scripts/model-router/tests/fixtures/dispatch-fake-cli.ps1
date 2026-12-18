foreach ($name in @('DT_JOB_ID','DT_JOB_DIR','DT_BUILD_COORDINATOR_ID')) { Remove-Item -LiteralPath ('Env:'+$name) -ErrorAction SilentlyContinue }
if ($args -contains '--version') { 'router fake CLI'; exit 0 }
if ($args -contains 'debug') { Get-Content -LiteralPath (Join-Path $env:CODEX_HOME 'models_cache.json') -Raw; exit 0 }
$workerPrompt = [Console]::In.ReadToEnd()
if ([Environment]::GetEnvironmentVariables().Contains('CC_SESSION_ID') -or [Environment]::GetEnvironmentVariables().Contains('CC_SESSION_NAME') -or $env:CC_WORKER -cne '1') { throw 'WORKER_SESSION_IDENTITY_LEAK' }
foreach ($rule in @('report result only','NEVER run dt-session-audit','cc-report --needs-danny','ccv2-close-self','Never send Ctrl-C, kill, or any other signal to a gate','yield_time_ms of 300000 or more','Report a gate or test result only from its own output')) {
    if (-not $workerPrompt.Contains($rule)) { throw "WORKER_SESSION_RULE_MISSING: $rule" }
}
$vendor = if ($args -contains 'exec') { 'codex' } else { 'claude' }
[IO.File]::AppendAllText($env:M04_FAKE_ARGS, ($vendor + '|' + ($args -join '|') + "`n"))
if ($env:M04_FAKE_READER_SIGNAL) {
    [IO.File]::WriteAllText($env:M04_FAKE_READER_SIGNAL, 'ready')
    $watch = [Diagnostics.Stopwatch]::StartNew()
    while (-not (Test-Path -LiteralPath ($env:M04_FAKE_READER_SIGNAL + '.held'))) {
        if ($watch.Elapsed.TotalSeconds -gt 30) { throw 'Fake ledger reader failed to acquire handle' }
        Start-Sleep -Milliseconds 50
    }
}
$model = $args[[array]::IndexOf($args,'--model')+1]
if (($env:M04_FAKE_MODE -eq 'incident' -and $vendor -eq 'codex') -or ($env:M04_FAKE_MODE -eq 'claude-incident' -and $vendor -eq 'claude')) { [Console]::Error.WriteLine('fixture vendor server error'); exit 1 }
if ($env:M04_FAKE_MODE -eq 'unexplained') { [Console]::Error.WriteLine('fixture unexplained execution failure'); exit 1 }
$report = if ($env:M04_FAKE_REPORT) { [IO.File]::ReadAllText($env:M04_FAKE_REPORT) } else { 'OK' }
# AI-179 gate fixtures: 'run' executes the router's runner line from the prompt; 'forge'
# writes the requested log directly (a worker that never used the runner).
if ($env:M04_FAKE_GATE_MODE) {
    $gateLine = @($workerPrompt -split "`n" | Where-Object { $_ -match '^bash ".*run-gate\.sh" ' })
    if ($gateLine.Count -ne 1) { throw 'FAKE_GATE_RUNNER_LINE_MISSING' }
    # The worker itself succeeds whatever the gate returned; only the router judges the gate.
    if ($env:M04_FAKE_GATE_MODE -eq 'run') { & bash -c $gateLine[0] | Out-Null; $global:LASTEXITCODE = 0 }
    elseif ($env:M04_FAKE_GATE_MODE -eq 'forge') {
        $forgedLog = [regex]::Match($gateLine[0], '^bash "[^"]+" "([^"]+)"').Groups[1].Value
        [IO.File]::WriteAllText($forgedLog, "release gate GREEN at $('a'*40) (desktop 0.0.0)`nquick gate GREEN: forged`n")
    }
}
if ($vendor -eq 'claude') {
    $usage = @{}; $usage[$model] = @{inputTokens=3;outputTokens=4}
    if ($env:M04_FAKE_MODE -eq 'unknown-usage') { @{type='result';result=$report;is_error=$false} | ConvertTo-Json -Compress }
    else { @{type='result';result=$report;is_error=$false;modelUsage=$usage} | ConvertTo-Json -Compress -Depth 6 }
} else {
    $out = $args[[array]::IndexOf($args,'--output-last-message')+1]
    [IO.File]::WriteAllText($out,$report)
    $sessionId = $null
    if ($env:M04_FAKE_MODE -ne 'no-rollout') {
        $id = [guid]::NewGuid().ToString(); $sessionId = $id
        $cwd = $args[[array]::IndexOf($args,'--cd')+1]
        $rollout = Join-Path $env:DT_MODEL_ROUTER_CODEX_SESSIONS "rollout-2026-11-05T00-00-00-$id.jsonl"
        @(@{type='session_meta';payload=@{id=$id;cwd=$cwd}},@{type='turn_context';payload=@{model=$model}},@{type='event_msg';payload=@{type='token_count';info=@{total_token_usage=@{input_tokens=31;output_tokens=7}}}}) | ForEach-Object { $_ | ConvertTo-Json -Compress -Depth 8 } | Set-Content -LiteralPath $rollout
        if ($env:M04_FAKE_ROLLOUT_EXTRA) { Add-Content -LiteralPath $rollout -Value ([IO.File]::ReadAllLines($env:M04_FAKE_ROLLOUT_EXTRA)) }
        # Like the real CLI, --json reports the session only as the thread.started frame.
        if ($args -notcontains '--json') { [Console]::Error.WriteLine("session id: $id") }
    }
    if ($args -contains '--json') {
        '{"type":"thread.started","thread_id":"' + $(if ($sessionId) { $sessionId } else { 'dispatch-fixture' }) + '"}'
        '{"type":"turn.started"}'
        if (Get-Variable fixtureWorkerChanged -ErrorAction SilentlyContinue) {
            '{"type":"item.completed","item":{"id":"write","type":"file_change","status":"completed","changes":[{"path":"worker-change.txt","kind":"add"}]}}'
        }
        '{"type":"turn.completed","usage":{"input_tokens":31,"output_tokens":7}}'
    } else { 'plain final message; unchanged exec stream' }
}
