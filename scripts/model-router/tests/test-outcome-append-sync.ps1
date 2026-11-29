foreach ($name in @('DT_JOB_ID','DT_JOB_DIR','DT_BUILD_COORDINATOR_ID')) { Remove-Item -LiteralPath ('Env:' + $name) -ErrorAction SilentlyContinue }
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../update-outcomes.ps1')
$passed = 0
function Assert-True([bool]$Condition, [string]$Name) {
    if (-not $Condition) { throw "FAIL: $Name" }
    $script:passed++; Write-Output "PASS: $Name"
}
$priorState = $env:DT_MODEL_ROUTER_STATE
$temp = Join-Path ([IO.Path]::GetTempPath()) ('router-append-sync-' + [guid]::NewGuid().ToString('N'))
$env:DT_MODEL_ROUTER_STATE = $temp
[void][IO.Directory]::CreateDirectory($temp)
. (Join-Path $PSScriptRoot 'fixtures/router-test-codex-home.ps1')
$fixtureCodexHome = Enter-RouterTestCodexHome
try {
    $state = Get-RouterStateDir
    $path = Join-Path $state 'outcomes.jsonl'
    $provenance = Join-Path $temp 'one.provenance.json'
    $sources = Join-Path $temp 'sources.json'
    [IO.File]::WriteAllText($sources, '[]')
    $started = [pscustomobject]@{dispatch_id='one'; logical_task_id='task'; project=$temp; started_utc='2026-10-01T12:00:00Z'; finished_utc=$null; execution_result='started'; independent_acceptance=$null; duration_ms=$null; attempt=1; lane='codex'; actual_model='gpt-6.1-sol'; category='routine-coding'}
    $finished = $started | ConvertTo-Json | ConvertFrom-Json -DateKind String
    $finished.finished_utc = '2026-10-01T12:01:00Z'; $finished.execution_result = 'success'
    $finished.duration_ms = 60000; $finished.independent_acceptance = $true
    $startRow = ConvertTo-DispatchOutcome $started $provenance
    $finishRow = ConvertTo-DispatchOutcome $finished $provenance
    $prefix = "legacy unparseable evidence`r`n" + ($startRow | ConvertTo-Json -Compress -Depth 20) + "`n"
    [IO.File]::WriteAllText($path, $prefix, [Text.UTF8Encoding]::new($false))
    Write-RouterEvidenceJson $provenance $finished
    Write-RouterPendingOutcome -ProvenancePath $provenance -Record $finished
    Sync-RouterDispatchOutcome $provenance
    $bytes = [IO.File]::ReadAllBytes($path)
    $expectedPrefix = [Text.Encoding]::UTF8.GetBytes($prefix)
    Assert-True ([Convert]::ToBase64String($bytes[0..($expectedPrefix.Length-1)]) -ceq [Convert]::ToBase64String($expectedPrefix)) 'sync preserves every existing byte including malformed legacy evidence'
    $appended = [Text.Encoding]::UTF8.GetString($bytes, $expectedPrefix.Length, $bytes.Length-$expectedPrefix.Length)
    Assert-True (@($appended.TrimEnd("`n").Split("`n")).Count -eq 1 -and ($appended | ConvertFrom-Json).duration_ms -eq 60000) 'sync appends one compressed finished snapshot'
    Assert-True (@(Get-RouterPendingOutcomes $state).Count -eq 1) 'sync leaves pending pointers for update-outcomes'

    $ledger = Read-RouterOutcomeLedger $path
    Assert-True ($ledger.records.Count -eq 1 -and $ledger.records['dispatch:one'].execution_result -eq 'success') 'ledger reader retains latest snapshot'
    Write-RouterOutcomeLedger $path $ledger $ledger.records
    $lines = @([IO.File]::ReadAllLines($path))
    Assert-True ($lines.Count -eq 2 -and $lines[0] -ceq 'legacy unparseable evidence' -and ($lines[1] | ConvertFrom-Json).pass -eq $true) 'ledger writer emits latest values once at first key position'

    # Recreate duplicates to exercise the update merge and drift input, not only the writer.
    [IO.File]::WriteAllText($path, $prefix + ($finishRow | ConvertTo-Json -Compress -Depth 20) + "`n")
    $result = Update-RouterOutcomes -Now ([datetime]'2026-10-02T12:00:00Z') -SourcesPath $sources
    Assert-True ($result.total_records -eq 1 -and $result.first_attempt.total -eq 1 -and $result.first_attempt.accepted -eq 1) 'update merge and drift eligibility count one accepted finished outcome'
    $ledger = Read-RouterOutcomeLedger $path
    Assert-True (@($ledger.raw | Where-Object key).Count -eq 1 -and $ledger.records['dispatch:one'].duration_ms -eq 60000 -and @(Get-RouterPendingOutcomes $state).Count -eq 0) 'update compacts duplicates and drains pending pointers'

    # A late started snapshot or missing verdict must not regress old merge semantics.
    $withoutVerdict = $finishRow | ConvertTo-Json -Depth 20 | ConvertFrom-Json -DateKind String
    $withoutVerdict.independent_acceptance = $null; $withoutVerdict.pass = $null
    [IO.File]::AppendAllText($path, ($startRow | ConvertTo-Json -Compress -Depth 20) + "`n" + ($withoutVerdict | ConvertTo-Json -Compress -Depth 20) + "`n")
    Remove-Item -LiteralPath $provenance
    $result = Update-RouterOutcomes -Now ([datetime]'2026-10-02T12:00:00Z') -SourcesPath $sources
    $row = (Read-RouterOutcomeLedger $path).records['dispatch:one']
    Assert-True ($result.total_records -eq 1 -and $row.execution_result -eq 'success' -and $row.independent_acceptance -eq $true -and $row.pass -eq $true) 'update replay preserves terminal state and earlier independent verdict without provenance'

    # Twenty logical successes must not become thirty attempts / ten failures
    # when the recent successes each have an earlier started snapshot.
    $roster = (Read-RouterRoster).roster
    $slot = Get-RouterEffectiveSlots $roster.jobs.coder 'routine-coding'
    $roster.approved = $true; $roster.approved_at = '2026-10-01T00:00:00Z'
    Write-RouterJsonAtomic (Join-Path $state 'roster.json') $roster
    $driftLines = foreach ($i in 1..20) {
        $r = $finishRow | ConvertTo-Json -Depth 20 | ConvertFrom-Json -DateKind String
        $r.key = "dispatch:drift-$i"; $r.dispatch_id = "drift-$i"; $r.logical_task_id = "drift-task-$i"
        $r.model = $slot.first; $r.lane = $slot.first_vendor
        $r.at = if ($i -le 10) { '2026-08-15T12:00:00Z' } else { '2026-10-01T12:00:00Z' }
        if ($i -gt 10) {
            $s = $r | ConvertTo-Json -Depth 20 | ConvertFrom-Json -DateKind String
            $s.finished_utc = $null; $s.execution_result = 'started'; $s.independent_acceptance = $false; $s.pass = $false
            $s | ConvertTo-Json -Depth 20 -Compress
        }
        $r | ConvertTo-Json -Depth 20 -Compress
    }
    [IO.File]::WriteAllLines($path, [string[]]$driftLines)
    $result = Update-RouterOutcomes -Now ([datetime]'2026-10-02T12:00:00Z') -SourcesPath $sources
    Assert-True ($result.total_records -eq 20 -and $result.first_attempt.total -eq 20 -and $result.first_attempt.accepted -eq 20 -and @(Read-RouterJsonArray (Join-Path $state 'drift-marks.json')).Count -eq 0) 'drift comparison uses finished successes once per key without a false decline'

    $sync = (Get-Command Sync-RouterDispatchOutcome).ScriptBlock.Ast
    $mutexCalls = @($sync.FindAll({param($node) $node -is [Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Use-RouterOutcomeMutex'}, $true))
    Assert-True ($mutexCalls.Count -eq 1 -and $mutexCalls[0].Extent.Text -notmatch '-TimeoutMs') 'sync uses the default mutex timeout rather than a five-second override'

    # Legacy probe lookup sets dictionary keys, so two snapshots acknowledge once.
    $probe = '0123456789abcdef0123456789abcdef'
    $probeStart = @{key=($probe + ':preflight'); source='canary'; run_id='preflight'; lane='codex'; pass=$false; execution_result='started'}
    $probeFinish = $probeStart.Clone(); $probeFinish.execution_result = 'failure'; $probeFinish.duration_ms = 42
    [IO.File]::WriteAllLines($path, @($probeStart,$probeFinish | ForEach-Object { $_ | ConvertTo-Json -Compress }))
    $log = Join-Path $state 'alert-log.jsonl'
    [IO.File]::WriteAllText($log, (@{event='delivered'; key="vendor-error:codex:$probe"; at='2026-10-01T12:00:00Z'} | ConvertTo-Json -Compress) + "`n")
    Complete-RouterProbeRecovery -Vendor codex -StartedAt ([datetimeoffset]'2026-10-02T12:00:00Z')
    $acks = @(Read-RouterAlertEvents $log | Where-Object { $_.event -eq 'acknowledged' })
    Assert-True ($acks.Count -eq 1 -and $acks[0].key -eq "vendor-error:codex:$probe") 'probe lookup acknowledges duplicate started/finished snapshots only once'
    Write-Output "PASS: $passed tests"
} finally {
    $env:DT_MODEL_ROUTER_STATE = $priorState
    Exit-RouterTestCodexHome $fixtureCodexHome
    Remove-Item -LiteralPath $temp -Recurse -Force
}
