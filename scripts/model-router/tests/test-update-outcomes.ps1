foreach ($name in @('DT_JOB_ID','DT_JOB_DIR','DT_BUILD_COORDINATOR_ID')) { Remove-Item -LiteralPath ('Env:' + $name) -ErrorAction SilentlyContinue }
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../update-outcomes.ps1')
. (Join-Path $PSScriptRoot '../resolve-model.ps1')
. (Join-Path $PSScriptRoot 'fixtures/bench-proposal-evidence.ps1')

$script:passed = 0
function Assert-True([bool]$Condition, [string]$Name) {
    if (-not $Condition) { throw "FAIL: $Name" }
    $script:passed++
    Write-Output "PASS: $Name"
}
function Write-Provenance([string]$Run, [string]$Chunk, [int]$Attempt, [string]$Model, [bool]$Pass, [string]$At, [string]$Tier = 'standard', [string]$Failure = '', [string]$Category = '', [string]$Diagnosis = '', [string]$Detail = '') {
    $dir = Join-Path $script:repo ".dt-build/$Run/milestones/$Chunk"
    [IO.Directory]::CreateDirectory($dir) | Out-Null
    $name = if ($Attempt -gt 1) { "output-$Attempt-retry.md.provenance.json" } else { 'output-1.md.provenance.json' }
    @{ pass=$Pass; tier=$Tier; resolved_model=$Model; attempt=$Attempt; at=$At; failure_category=$Failure; failure_detail=$Detail; diagnosis=$Diagnosis; category=$Category; chunk_id=$Chunk } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $dir $name)
}
function Run-Update { Initialize-TestBenchEvidence; Update-RouterOutcomes -Now $script:now -SourcesPath $script:sources -BenchInvoker { param($r) (Add-TestBenchEvidence ([pscustomobject]@{gate='pass';raw_gate='pass';better=$r.candidate;tied=$false;shortfall_tasks=0;report_paths=@{markdown='synthetic'};effort_down_qualified=$false})) } }
function Read-Records { @(Get-Content -LiteralPath (Join-Path $script:state 'outcomes.jsonl') | ForEach-Object { $_ | ConvertFrom-Json -DateKind String }) }

$saved = $env:DT_MODEL_ROUTER_STATE
$savedTransport = $env:DT_MODEL_ROUTER_ALERT_TRANSPORT
$savedSessions = $env:DT_MODEL_ROUTER_CODEX_SESSIONS
$temp = Join-Path ([IO.Path]::GetTempPath()) ('model-router-outcomes-' + [guid]::NewGuid().ToString('N'))
$env:DT_MODEL_ROUTER_CODEX_SESSIONS = Join-Path $temp 'sessions'
[IO.Directory]::CreateDirectory($env:DT_MODEL_ROUTER_CODEX_SESSIONS) | Out-Null
$stub = Join-Path $temp 'transport.ps1'
Set-Content -LiteralPath $stub -Value @'
param($request)
if ($request.kind -eq 'secret') { return 'fake-secret' }
if ($request.uri -like '*/oauth2/applications/@me') { return [pscustomobject]@{owner=[pscustomobject]@{id='owner'}} }
if ($request.uri -like '*/users/@me/channels') { return [pscustomobject]@{id='dm'} }
if ($request.uri -like '*/messages') { Add-Content -LiteralPath (Join-Path $env:DT_MODEL_ROUTER_STATE 'deliveries.log') -Value $request.body }
return [pscustomobject]@{id='stub'}
'@
$env:DT_MODEL_ROUTER_ALERT_TRANSPORT = $stub
$script:state = Join-Path $temp 'state'
$script:repo = Join-Path $temp 'sample-repo'
$script:sources = Join-Path $temp 'sources.json'
$script:now = [datetime]'2026-09-27T12:00:00Z'
[IO.Directory]::CreateDirectory($script:repo) | Out-Null
$env:DT_MODEL_ROUTER_STATE = $script:state
[IO.Directory]::CreateDirectory($script:state) | Out-Null
. (Join-Path $PSScriptRoot 'fixtures/router-test-codex-home.ps1')
$fixtureCodexHome = Enter-RouterTestCodexHome
try {
    @($script:repo,(Join-Path $temp 'missing-repo')) | ConvertTo-Json | Set-Content -LiteralPath $script:sources
    $defaultRoster = (Read-RouterRoster).roster
    $aliasModel = $defaultRoster.jobs.fast.backup
    $at = '2026-09-20T12:00:00Z'
    Write-Provenance 'sample' 'M01' 1 'haiku' $false $at
    Write-Provenance 'sample' 'M01' 2 'opus' $true $at 'complex'
    Write-Provenance 'sample' 'M02' 1 'haiku' $false $at 'standard' 'environment'
    Write-Provenance 'sample' 'M03' 1 'haiku' $false $at 'standard' 'tooling'
    $first = Run-Update
    $history = Read-Records
    Assert-True (-not $first.PSObject.Properties['table_updates'] -and -not $first.PSObject.Properties['drift_flags'] -and $first.PSObject.Properties['proposal']) 'JSON result exposes roster keys only'
    Assert-True ($history.Count -eq 4 -and $first.new_records -eq 4) 'provenance mining and one record per attempt'
    $a = @($history | Where-Object { $_.key -eq 'sample:M01:1' })[0]
    Assert-True ($a.model -eq $aliasModel -and -not $a.pass -and $a.escalated -and $a.category -eq 'routine-coding' -and $a.source -eq 'dt-build') 'alias, failure, category, and escalation derivation'
    Assert-True ((Run-Update).new_records -eq 0 -and (Read-Records).Count -eq 4) 'idempotent import'
    $acceptanceDir = Join-Path $script:repo '.dt-build/acceptance'
    [IO.Directory]::CreateDirectory($acceptanceDir) | Out-Null
    @{ milestone_id='M04'; lane='claude'; builder=@{ model='haiku' }; status='PASS'; recorded_at_utc=$at; category='code-review' } | ConvertTo-Json -Compress -Depth 5 | Set-Content -LiteralPath (Join-Path $acceptanceDir 'acceptance-rows.jsonl')
    Run-Update | Out-Null
    $accepted = @(Read-Records | Where-Object { $_.key -eq 'acceptance:M04:1' })
    Assert-True ($accepted.Count -eq 1 -and $accepted[0].pass -and $accepted[0].category -eq 'code-review' -and $accepted[0].model -eq $aliasModel) 'acceptance row mining'
    Write-Provenance 'sandbox-blocked' 'review' 1 'gpt-6.1-sol' $false $at 'standard' 'environment' 'code-review' '' 'sandbox_process_blocked'
    @{ milestone_id='blocked'; model='gpt-6.1-sol'; status='FAIL'; at=$at; category='code-review'; failure_category='environment'; failure_detail='sandbox_process_blocked' } | ConvertTo-Json -Compress | Add-Content -LiteralPath (Join-Path $acceptanceDir 'acceptance-rows.jsonl')
    Run-Update | Out-Null
    $blockedRows = @(Read-Records | Where-Object { $_.key -in @('sandbox-blocked:review:1','acceptance:blocked:1') })
    Assert-True ($blockedRows.Count -eq 2 -and @($blockedRows | Where-Object { -not $_.pass -and $_.failure_category -eq 'environment' -and $_.failure_detail -eq 'sandbox_process_blocked' -and -not $_.diagnosis }).Count -eq 2) 'both outcome import paths preserve sandbox failure detail without vendor diagnosis'
    Assert-True ((Run-Update).new_records -eq 0 -and @(Read-Records | Where-Object { $_.failure_detail -eq 'sandbox_process_blocked' }).Count -eq 2) 'specific sandbox outcome details survive idempotent import'

    $rosterState = Join-Path $temp 'roster-state'; $rosterRepo = Join-Path $temp 'roster-repo'
    [IO.Directory]::CreateDirectory($rosterState) | Out-Null
    [IO.Directory]::CreateDirectory($rosterRepo) | Out-Null
    $env:DT_MODEL_ROUTER_STATE = $rosterState; $script:state = $rosterState; $script:repo = $rosterRepo
    @($rosterRepo) | ConvertTo-Json | Set-Content -LiteralPath $script:sources
    $roster = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../../references/model-router/default-roster.json') -Raw | ConvertFrom-Json -Depth 30
    # Legacy drift-swap coverage needs an explicitly unpinned roster.
    $roster.jobs.coder.PSObject.Properties.Remove('first_vendor_pin')
    foreach ($job in @(Get-RouterJobs)) { $roster.jobs.$job.first_effort = Get-RouterJobEffort -Job $job; $roster.jobs.$job.backup_effort = Get-RouterJobEffort -Job $job; foreach ($slot in @('first','backup')) { if ($roster.jobs.$job.PSObject.Properties["${slot}_efforts"]) { $roster.jobs.$job.("${slot}_efforts").standard = $roster.jobs.$job.("${slot}_effort") } } }
    $roster.approved = $true; $roster.approved_at = '2026-09-27T00:00:00Z'
    $roster | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath (Join-Path $rosterState 'roster.json')
    $rosterHash = (Get-FileHash -LiteralPath (Join-Path $rosterState 'roster.json') -Algorithm SHA256).Hash
    Write-Provenance 'roster-analysis' 'M01' 1 'claude-opus-5-5' $true '2026-09-25T12:00:00Z' 'standard' '' 'analysis'
    for ($i=1; $i -le 10; $i++) { Write-Provenance "roster-prior-$i" 'M01' 1 'gpt-6.1-sol' $true '2026-08-01T12:00:00Z' 'complex' '' 'complex-coding' }
    for ($i=1; $i -le 20; $i++) { Write-Provenance "roster-recent-$i" 'M01' 1 'gpt-6.1-sol' ($i -le 17) '2026-09-25T12:00:00Z' 'complex' '' 'complex-coding' }
    foreach ($diagnosis in @('offline','vendor_incident','unexplained')) {
        for ($i=1; $i -le 10; $i++) { Write-Provenance "environment-$diagnosis-$i" 'M01' 1 'gpt-6.1-sol' $false '2026-09-25T12:00:00Z' 'complex' 'environment' 'complex-coding' $diagnosis }
    }
    $environmentAcceptanceDir = Join-Path $script:repo '.dt-build/environment-acceptance'
    [IO.Directory]::CreateDirectory($environmentAcceptanceDir) | Out-Null
    @{ milestone_id='M01'; model='gpt-6.1-sol'; status='FAIL'; at='2026-09-25T12:00:00Z'; category='complex-coding'; failure_category='environment'; diagnosis='vendor_incident' } | ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $environmentAcceptanceDir 'acceptance-rows.jsonl')
    $rosterDrift = Run-Update
    Assert-True (@(Read-Records | Where-Object { $_.key -eq 'roster-analysis:M01:1' -and $_.category -eq 'analysis' }).Count -eq 1) 'approved roster preserves analysis category during import'
    $diagnosed = @(Read-Records | Where-Object failure_category -eq 'environment')
    foreach ($diagnosis in @('offline','vendor_incident','unexplained')) {
        Assert-True (@($diagnosed | Where-Object { $_.diagnosis -eq $diagnosis }).Count -eq $(if ($diagnosis -eq 'vendor_incident') { 11 } else { 10 })) "environment diagnosis preserved: $diagnosis"
    }
    Assert-True ((Run-Update).new_records -eq 0 -and @(Read-Records | Where-Object { $_.failure_category -eq 'environment' -and $_.diagnosis }).Count -eq 31) 'diagnosed rows survive idempotent reimport'
    $marks = @(Read-RouterJsonArray -Path (Join-Path $rosterState 'drift-marks.json'))
    $latest = Read-RouterJsonObject -Path (Join-Path $rosterState 'roster-proposals/latest.json')
    $swap = Read-RouterJsonObject -Path ([string]$latest.proposal)
    Assert-True ($marks.Count -eq 1 -and $marks[0].job -eq 'coder' -and $marks[0].model -eq 'gpt-6.1-sol' -and [math]::Abs($marks[0].recent_rate - 0.85) -lt 0.00001) 'approved roster drift excludes 31 diagnosed environment failures and retains 0.85 quality rate'
    Write-Provenance 'invalid-diagnosis' 'M01' 1 'gpt-6.1-sol' $false '2026-09-25T12:00:00Z' 'complex' 'environment' 'complex-coding' 'unexpected'
    Write-Provenance 'quality-diagnosis' 'M01' 1 'gpt-6.1-sol' $true '2026-08-01T12:00:00Z' 'complex' '' 'complex-coding' 'offline'
    @{ milestone_id='invalid'; model='gpt-6.1-sol'; status='FAIL'; at='2026-09-25T12:00:00Z'; category='complex-coding'; failure_category='environment'; diagnosis='OFFLINE' } | ConvertTo-Json -Compress | Add-Content -LiteralPath (Join-Path $environmentAcceptanceDir 'acceptance-rows.jsonl')
    Run-Update | Out-Null
    $invalid = @(Read-Records | Where-Object { $_.key -in @('invalid-diagnosis:M01:1','quality-diagnosis:M01:1','environment-acceptance:invalid:1') })
    Assert-True ($invalid.Count -eq 3 -and @($invalid | Where-Object { $_.diagnosis }).Count -eq 0) 'unsupported diagnoses and quality-row diagnosis are dropped on both import paths'
    $marks = @(Read-RouterJsonArray -Path (Join-Path $rosterState 'drift-marks.json'))
    Assert-True ([math]::Abs($marks[0].recent_rate - 0.85) -lt 0.00001) 'environment rows with dropped diagnosis remain excluded from quality math'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $rosterState 'alert-log.jsonl'))) 'dot-sourced roster update returns alert without delivery'
    Assert-True (@($rosterDrift.alerts | Where-Object { $_.key -eq 'drift:gpt-6.1-sol:coder:202609' -and $_.message -match 'uses its backup' -and $_.message -match 'swap first and backup' }).Count -eq 1) 'roster drift yields one backup and swap alert'
    Assert-True (@(Test-RouterRoster $swap).Count -eq 0) 'drift swap proposal validates'
    foreach ($job in @(Get-RouterJobs)) { Assert-True ($swap.jobs.$job.first_effort -ceq (Get-RouterJobEffort $job) -and $swap.jobs.$job.backup_effort -ceq (Get-RouterJobEffort $job)) "drift proposal effort $job" }
    Assert-True ($swap.jobs.coder.first -eq 'claude-opus-5-5' -and $swap.jobs.coder.backup -eq 'gpt-6.1-sol' -and (Test-Path -LiteralPath $latest.report)) 'drift writes swap proposal and report'
    Assert-True ((Get-FileHash -LiteralPath (Join-Path $rosterState 'roster.json') -Algorithm SHA256).Hash -eq $rosterHash) 'drift leaves approved roster unchanged'
    Assert-True (@((Run-Update).alerts).Count -eq 0) 'repeat drift emits no duplicate alert'
    $savedNow = $script:now; $script:now = $savedNow.AddDays(40)
    $aged = Run-Update
    Assert-True (@(Read-RouterJsonArray -Path (Join-Path $rosterState 'drift-marks.json')).Count -eq 1 -and @($aged.alerts).Count -eq 0 -and (Test-Path -LiteralPath (Join-Path $rosterState 'roster-proposals/latest.json'))) '40 days without new outcomes retains drift mark and proposal'
    $script:now = $savedNow
    Remove-Item -LiteralPath (Join-Path $rosterState 'drift-marks.json')
    Update-RouterOutcomes -Now $script:now -SourcesPath $script:sources -SendAlerts -BenchInvoker { param($r) (Add-TestBenchEvidence ([pscustomobject]@{gate='pass';raw_gate='pass';better=$r.candidate;tied=$false;shortfall_tasks=0;report_paths=@{markdown='synthetic'};effort_down_qualified=$false})) } | Out-Null
    Assert-True (Test-Path -LiteralPath (Join-Path $rosterState 'deliveries.log')) 'explicit alerts use synthetic transport'
    for ($i=21; $i -le 50; $i++) { Write-Provenance "roster-recent-$i" 'M01' 1 'gpt-6.1-sol' $true '2026-09-25T12:00:00Z' 'complex' '' 'complex-coding' }
    $rosterClear = Run-Update
    Assert-True (@(Read-RouterJsonArray -Path (Join-Path $rosterState 'drift-marks.json')).Count -eq 0 -and @($rosterClear.alerts | Where-Object { $_.key -like 'drift-cleared:*' }).Count -eq 1) 'cleared roster drift removes mark and alerts once'
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $rosterState 'roster-proposals/latest.json'))) 'cleared drift withdraws the pending drift swap proposal'
    $plainLatest = Join-Path $rosterState 'roster-proposals/latest.json'
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $plainLatest) | Out-Null
    Set-Content -LiteralPath $plainLatest -Value '{"schema_version":1,"approved":true}' -Encoding utf8
    Run-Update | Out-Null
    Assert-True (Test-Path -LiteralPath $plainLatest) 'a latest pointer without a proposal field is left alone when no drift marks remain'
    Remove-Item -LiteralPath $plainLatest -Force

    $sequenceState = Join-Path $temp 'sequence-state'; $sequenceRepo = Join-Path $temp 'sequence-repo'
    [IO.Directory]::CreateDirectory($sequenceState) | Out-Null
    [IO.Directory]::CreateDirectory($sequenceRepo) | Out-Null
    $env:DT_MODEL_ROUTER_STATE = $sequenceState; $script:state = $sequenceState; $script:repo = $sequenceRepo
    @($sequenceRepo) | ConvertTo-Json | Set-Content -LiteralPath $script:sources
    for ($i=1; $i -le 10; $i++) { Write-Provenance "analysis-prior-$i" 'M01' 1 'claude-opus-5-5' $true '2026-08-01T12:00:00Z' 'standard' '' 'analysis' }
    for ($i=1; $i -le 20; $i++) { Write-Provenance "analysis-recent-$i" 'M01' 1 'claude-opus-5-5' ($i -le 17) '2026-09-25T12:00:00Z' 'standard' '' 'analysis' }
    Run-Update | Out-Null
    Assert-True (@(Read-Records | Where-Object { $_.category -eq 'analysis' }).Count -eq 30) 'analysis imported before roster retains recorded category'
    $roster | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath (Join-Path $sequenceState 'roster.json')
    $analysisDrift = Run-Update
    Assert-True (@(Read-RouterJsonArray -Path (Join-Path $sequenceState 'drift-marks.json') | Where-Object job -eq 'deep-thinker').Count -eq 1) 'pre-roster analysis records count toward deep-thinker drift'
    for ($i=1; $i -le 10; $i++) { Write-Provenance "coder-prior-$i" 'M01' 1 'gpt-6.1-sol' $true '2026-08-01T12:00:00Z' 'complex' '' 'complex-coding' }
    for ($i=1; $i -le 20; $i++) { Write-Provenance "coder-recent-$i" 'M01' 1 'gpt-6.1-sol' ($i -le 17) '2026-09-25T12:00:00Z' 'complex' '' 'complex-coding' }
    Run-Update | Out-Null
    $latest = Read-RouterJsonObject -Path (Join-Path $sequenceState 'roster-proposals/latest.json')
    $both = Read-RouterJsonObject -Path ([string]$latest.proposal)
    Assert-True (@(Test-RouterRoster $both).Count -eq 0) 'combined drift proposal validates'
    Assert-True ($both.jobs.coder.first -eq 'claude-opus-5-5' -and $both.jobs.'deep-thinker'.first -eq 'gpt-6.1-sol' -and ((Get-Content -LiteralPath $latest.report -Raw) -match 'deep-thinker.*drift threshold met')) 'new proposal swaps every current mark and reports each'
    for ($i=1; $i -le 10; $i++) { Write-Provenance "writer-prior-$i" 'M01' 1 'claude-opus-5-5' $true '2026-08-01T12:00:00Z' 'standard' '' 'long-form-writing' }
    for ($i=1; $i -le 20; $i++) { Write-Provenance "writer-recent-$i" 'M01' 1 'claude-opus-5-5' ($i -le 17) '2026-09-25T12:00:00Z' 'standard' '' 'long-form-writing' }
    Run-Update | Out-Null
    $latest = Read-RouterJsonObject -Path (Join-Path $sequenceState 'roster-proposals/latest.json')
    $allSwapped = Read-RouterJsonObject -Path ([string]$latest.proposal)
    Assert-True (@(Test-RouterRoster $allSwapped).Count -eq 0) 'all drift swaps validate'
    Assert-True ($allSwapped.jobs.coder.first -eq 'claude-opus-5-5' -and $allSwapped.jobs.writer.first -eq 'gpt-6.1-sol' -and ((Get-Content -LiteralPath $latest.report -Raw) -match 'coder.*drift threshold met') -and ((Get-Content -LiteralPath $latest.report -Raw) -match 'writer.*drift threshold met')) 'writer drift proposal retains coder swap and reports both'
    $approval = @(& pwsh -NoProfile -File (Join-Path $PSScriptRoot '../approve-roster.ps1') -DeclineDrift -Job coder 2>&1) -join "`n"
    $marksBefore = @(Read-RouterJsonArray -Path (Join-Path $sequenceState 'drift-marks.json'))
    $proposalBefore = (Get-FileHash -LiteralPath (Join-Path $sequenceState 'roster-proposals/latest.json') -Algorithm SHA256).Hash
    $afterDecline = Run-Update
    $marksAfter = @(Read-RouterJsonArray -Path (Join-Path $sequenceState 'drift-marks.json'))
    $coderRoute = Resolve-RouterModel -Category complex-coding -SkipModelCheck
    Assert-True ($LASTEXITCODE -eq 0 -and $marksBefore.Count -eq 2 -and $marksAfter.Count -eq 2 -and @($marksAfter | Where-Object job -eq 'coder').Count -eq 0 -and $coderRoute.model -eq 'gpt-6.1-sol' -and -not $afterDecline.proposal -and (Get-FileHash -LiteralPath (Join-Path $sequenceState 'roster-proposals/latest.json') -Algorithm SHA256).Hash -eq $proposalBefore) 'decline survives update without re-mark or new proposal'
    for ($i=21; $i -le 50; $i++) { Write-Provenance "coder-recent-$i" 'M01' 1 'gpt-6.1-sol' $true '2026-09-25T12:00:00Z' 'complex' '' 'complex-coding' }
    Run-Update | Out-Null
    Assert-True (@(Read-RouterJsonArray -Path (Join-Path $sequenceState 'drift-declines.json')).Count -eq 0) 'decline removed when model drift clears'
    for ($i=51; $i -le 200; $i++) { Write-Provenance "coder-recent-$i" 'M01' 1 'gpt-6.1-sol' $false '2026-09-25T12:00:00Z' 'complex' '' 'complex-coding' }
    Run-Update | Out-Null
    Assert-True (@(Read-RouterJsonArray -Path (Join-Path $sequenceState 'drift-marks.json') | Where-Object job -eq 'coder').Count -eq 1) 'new drift after clearance is marked again'
    Remove-Item -LiteralPath (Join-Path $sequenceState 'drift-marks.json')
    Update-RouterOutcomes -Now $script:now -SourcesPath $script:sources -SendAlerts -BenchInvoker { param($r) (Add-TestBenchEvidence ([pscustomobject]@{gate='pass';raw_gate='pass';better=$r.candidate;tied=$false;shortfall_tasks=0;report_paths=@{markdown='synthetic'};effort_down_qualified=$false})) } | Out-Null
    $delivered = @(Get-Content -LiteralPath (Join-Path $sequenceState 'alert-log.jsonl') | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.key -eq 'drift:gpt-6.1-sol:coder:202609' -and $_.event -eq 'delivered' })
    Assert-True ((Test-Path -LiteralPath (Join-Path $sequenceState 'deliveries.log')) -and $delivered.Count -eq 1) 'explicit SendAlerts delivers dot-sourced roster alert'

    $timestampState = Join-Path $temp 'timestamp-state'
    $timestampRepo = Join-Path $temp 'timestamp-repo'
    [IO.Directory]::CreateDirectory($timestampState) | Out-Null
    [IO.Directory]::CreateDirectory($timestampRepo) | Out-Null
    $env:DT_MODEL_ROUTER_STATE = $timestampState
    $script:state = $timestampState
    $script:repo = $timestampRepo
    @($timestampRepo) | ConvertTo-Json | Set-Content -LiteralPath $script:sources
    Write-Provenance 'timestamps' 'midnight' 1 'claude-opus-5[1m]' $true '2026-07-16T21:52:00Z'
    Write-Provenance 'timestamps' 'dst-before' 1 'claude-opus-4[1m]' $true '2026-03-08T06:59:00Z'
    Write-Provenance 'timestamps' 'dst-after' 1 'claude-opus-5' $true '2026-03-08T07:01:00Z'
    $acceptanceDir = Join-Path $timestampRepo '.dt-build/timestamps'
    @{ milestone_id='accepted'; model='claude-opus-5[1m]'; status='PASS'; recorded_at_utc='2026-11-01T06:01:00Z' } | ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $acceptanceDir 'acceptance-rows.jsonl')
    Run-Update | Out-Null
    $timestampArchives = @(Get-ChildItem -LiteralPath (Join-Path $timestampState '_archive') -Filter 'outcomes-*.jsonl')
    Assert-True ($timestampArchives.Count -gt 0) 'aged evidence is archived without dropping timestamps'
    $timestamps = @(Read-Records) + @($timestampArchives | ForEach-Object { Get-Content -LiteralPath $_.FullName | ForEach-Object { $_ | ConvertFrom-Json -DateKind String } })
    Assert-True ((@($timestamps | Where-Object key -eq 'timestamps:midnight:1')[0].at) -ceq '2026-07-16T21:52:00.0000000Z') 'provenance UTC timestamp remains exact near midnight'
    Assert-True ((@($timestamps | Where-Object key -eq 'timestamps:dst-before:1')[0].at) -ceq '2026-03-08T06:59:00.0000000Z' -and (@($timestamps | Where-Object key -eq 'timestamps:dst-after:1')[0].at) -ceq '2026-03-08T07:01:00.0000000Z') 'provenance UTC timestamps remain exact across DST'
    Assert-True ((@($timestamps | Where-Object key -eq 'timestamps:accepted:1')[0].at) -ceq '2026-11-01T06:01:00.0000000Z') 'acceptance UTC timestamp remains exact across DST'
    Assert-True ((@($timestamps | Where-Object key -eq 'timestamps:midnight:1')[0].model) -ceq 'claude-opus-5' -and (@($timestamps | Where-Object key -eq 'timestamps:dst-before:1')[0].model) -ceq 'claude-opus-4' -and (@($timestamps | Where-Object key -eq 'timestamps:accepted:1')[0].model) -ceq 'claude-opus-5') 'context tag removed without changing model version'
    $unspecified = [datetime]::SpecifyKind([datetime]'2026-07-16T21:52:00', [DateTimeKind]::Unspecified)
    $unspecifiedAt = ConvertTo-RouterOutcomeUtcTimestamp $unspecified
    Assert-True ($unspecifiedAt -ceq '2026-07-16T21:52:00.0000000Z') 'UTC-named unspecified DateTime is UTC'
    $offsetAt = ConvertTo-RouterOutcomeUtcTimestamp ([datetimeoffset]'2026-07-16T17:52:00-04:00')
    Assert-True ($offsetAt -ceq '2026-07-16T21:52:00.0000000Z') 'DateTimeOffset preserves its offset'

    $env:DT_MODEL_ROUTER_STATE = Join-Path $temp 'live-state'
    # Prove source mining is read-only without inspecting another checkout or live build run.
    $sourceFiles = [System.Collections.Generic.List[string]]::new()
    foreach ($root in @($script:repo)) {
        $build = Join-Path $root '.dt-build'
        if (-not (Test-Path -LiteralPath $build -PathType Container)) { continue }
        foreach ($run in @(Get-ChildItem -LiteralPath $build -Directory)) {
            $folders = @($run.FullName)
            $milestones = Join-Path $run.FullName 'milestones'
            if (Test-Path -LiteralPath $milestones -PathType Container) { $folders += @(Get-ChildItem -LiteralPath $milestones -Directory | ForEach-Object FullName) }
            foreach ($folder in $folders) {
                foreach ($file in @(Get-ChildItem -LiteralPath $folder -File | Where-Object { $_.Name -like '*.provenance.json' -or $_.Name -eq 'acceptance-rows.jsonl' })) { $sourceFiles.Add($file.FullName) }
            }
        }
    }
    $before = @{}
    foreach ($file in $sourceFiles) { $before[$file] = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash }
    $sourceResult = Update-RouterOutcomes -Now $script:now -SourcesPath $script:sources -BenchInvoker { param($r) (Add-TestBenchEvidence ([pscustomobject]@{gate='pass';raw_gate='pass';better=$r.candidate;tied=$false;shortfall_tasks=0;report_paths=@{markdown='synthetic'};effort_down_qualified=$false})) }
    $unchanged = $true
    foreach ($file in $sourceFiles) { if ($before[$file] -ne (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash) { $unchanged = $false; break } }
    Assert-True ($sourceFiles.Count -gt 0 -and $sourceResult.total_records -gt 0 -and $unchanged) 'bounded fixture source mining is read-only'

    # dt-build runs inside a linked worktree: its provenance is mined under the main checkout's repo name.
    $stateBeforeWorktree = $env:DT_MODEL_ROUTER_STATE
    try {
        $wtBase = Join-Path $temp 'worktree-case'
        $wtMain = Join-Path $wtBase 'main-repo'
        $wtLinked = Join-Path $wtBase 'main-repo-feature'
        [IO.Directory]::CreateDirectory($wtMain) | Out-Null
        & git -C $wtMain init -q 2>$null | Out-Null
        & git -C $wtMain -c user.email=t@example.com -c user.name=t commit -q --allow-empty -m init 2>$null | Out-Null
        & git -C $wtMain worktree add -q $wtLinked -b feature-x 2>$null | Out-Null
        $wtDir = Join-Path $wtLinked '.dt-build/wt-run/milestones/M01'
        [IO.Directory]::CreateDirectory($wtDir) | Out-Null
        @{ pass=$false; tier='standard'; resolved_model='gpt-6.1-sol'; attempt=1; at='2026-09-26T12:00:00Z'; failure_category='environment'; diagnosis='unexplained'; termination_reason='ROUTER_UNEXPLAINED'; category='routine-coding'; chunk_id='M01' } | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $wtDir 'output-attempt1.md.provenance.json')
        '{"milestone_id":"M02","attempt":"root-remediation","resolved_model":"gpt-6.1-sol","status":"PASS","accepted_at_utc":"2026-09-26T12:00:00Z"}' | Set-Content -LiteralPath (Join-Path $wtLinked '.dt-build/wt-run/acceptance-rows.jsonl')
        $wtSources = Join-Path $wtBase 'sources.json'
        ConvertTo-Json -InputObject @($wtMain) | Set-Content -LiteralPath $wtSources
        $env:DT_MODEL_ROUTER_STATE = Join-Path $wtBase 'state'
        $null = Update-RouterOutcomes -Now $script:now -SourcesPath $wtSources
        $wtRows = @(Get-Content -LiteralPath (Join-Path $env:DT_MODEL_ROUTER_STATE 'outcomes.jsonl') | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.run_id -eq 'wt-run' })
        $textAttempt = @($wtRows | Where-Object { $_.key -eq 'wt-run:M02:root-remediation' })
        Assert-True ($textAttempt.Count -eq 1 -and $textAttempt[0].attempt -eq 2 -and $textAttempt[0].pass) 'non-numeric acceptance attempt label is mined as a later attempt'
        $wtRows = @($wtRows | Where-Object { $_.key -ne 'wt-run:M02:root-remediation' })
        Assert-True ($wtRows.Count -eq 1 -and $wtRows[0].repo -eq 'main-repo' -and $wtRows[0].diagnosis -eq 'unexplained' -and $wtRows[0].failure_category -eq 'environment') 'linked worktree provenance is mined under the main repo name with its diagnosis'
    } finally { $env:DT_MODEL_ROUTER_STATE = $stateBeforeWorktree }
    $stateBeforeSplit=$env:DT_MODEL_ROUTER_STATE
    try {
        $env:DT_MODEL_ROUTER_STATE=Join-Path $temp 'split-state'
        $main=Join-Path $temp 'split-main';$linked=Join-Path $temp 'split-linked'
        [void][IO.Directory]::CreateDirectory($main)
        & git -C $main init -q
        & git -C $main -c user.email=fixture@example.com -c user.name=fixture commit --allow-empty -qm fixture
        & git -C $main worktree add -qb fixture-linked $linked 2>$null
        $run=Join-Path $main '.dt-build/run-split';[void][IO.Directory]::CreateDirectory($run)
        '{"milestone_id":"M01","attempt":1,"status":"PASS","resolved_model":"gpt-6.1-sol"}' | Set-Content (Join-Path $run 'acceptance-rows.jsonl')
        $ctx=New-RouterDispatchContext -Project $linked -Category routine-coding -LogicalTaskId 'run-split:m01-build'
        Write-RouterDispatchEvidence (Join-Path $linked 'output.provenance.json') ([pscustomobject]@{lane='codex'}) $ctx -ExitCode 0
        $splitSources=Join-Path $temp 'split-sources.json';ConvertTo-Json -InputObject @($main) | Set-Content $splitSources
        $split=Update-RouterOutcomes -SourcesPath $splitSources -Now (Get-Date)
        $splitRows=@(Get-Content (Join-Path $env:DT_MODEL_ROUTER_STATE 'outcomes.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
        Assert-True ($splitRows.Count -eq 1 -and $splitRows[0].key -eq ('dispatch:'+$ctx.dispatch_id) -and $split.first_attempt.total -eq 0) 'main legacy acceptance never duplicates linked-worktree dispatch on first update'
    } finally { $env:DT_MODEL_ROUTER_STATE=$stateBeforeSplit }
    $stateBeforeLegacy=$env:DT_MODEL_ROUTER_STATE
    try {
        $env:DT_MODEL_ROUTER_STATE=Join-Path $temp 'legacy-state'
        $repo=Join-Path $temp 'legacy-repo';[void][IO.Directory]::CreateDirectory($repo)
        $run=Join-Path $repo '.dt-build/run-legacy';[void][IO.Directory]::CreateDirectory($run)
        $ids=@{}
        foreach ($name in @('m02','m06')) {
            $ctx=New-RouterDispatchContext -Project $repo -Category ui-frontend -LogicalTaskId ("run-legacy:$name-build")
            $p=Join-Path $run "$name.provenance.json"
            Write-RouterDispatchEvidence $p ([pscustomobject]@{lane='codex'}) $ctx -ExitCode 0
            Set-RouterDispatchAcceptance -ProvenancePath $p -DispatchId $ctx.dispatch_id -Accepted $true
            $ids[$name]=@{ id=$ctx.dispatch_id; path=$p }
        }
        # Legacy keyed row (no status) beside one result re-recorded three times.
        $lines=@((@{milestone_id='M02';accepted=$true;dispatch_id=$ids.m02.id;provenance_path=$ids.m02.path;attempt=1} | ConvertTo-Json -Compress))
        foreach ($i in 1..3) { $lines+=(@{milestone_id='M06';accepted=$true;status='PASS';dispatch_id=$ids.m06.id;provenance_path=$ids.m06.path;attempt=1} | ConvertTo-Json -Compress) }
        $lines | Set-Content (Join-Path $run 'acceptance-rows.jsonl')
        $legacySources=Join-Path $temp 'legacy-sources.json';ConvertTo-Json -InputObject @($repo) | Set-Content $legacySources
        [void](Update-RouterOutcomes -SourcesPath $legacySources -Now (Get-Date))
        $legacyRows=@(Get-Content (Join-Path $env:DT_MODEL_ROUTER_STATE 'outcomes.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
        $m02=@($legacyRows | Where-Object { $_.key -eq ('dispatch:'+$ids.m02.id) })
        $m06=@($legacyRows | Where-Object { $_.key -eq ('dispatch:'+$ids.m06.id) })
        Assert-True ($m02.Count -eq 1 -and $m02[0].independent_acceptance -eq $true) 'legacy acceptance row without status never overrides producer acceptance with a rejection'
        Assert-True ($m06.Count -eq 1 -and $m06[0].pass -eq $true -and $legacyRows.Count -eq 2) 'three rows with one dispatch_id count as one outcome'
    } finally { $env:DT_MODEL_ROUTER_STATE=$stateBeforeLegacy }
    foreach ($pins in @('first','backup','both','validation')) {
        $script:state = Join-Path $temp "pin-$pins-state"
        $script:repo = Join-Path $temp "pin-$pins-repo"
        [IO.Directory]::CreateDirectory($script:repo) | Out-Null
        $env:DT_MODEL_ROUTER_STATE = $script:state
        ConvertTo-Json -InputObject @($script:repo) | Set-Content $script:sources
        $pinnedRoster = Get-Content (Join-Path $PSScriptRoot '../../../references/model-router/default-roster.json') -Raw | ConvertFrom-Json -Depth 30
        $pinnedRoster.approved = $true; $pinnedRoster.approved_at = '2026-09-27T00:00:00Z'
        if ($pins -in @('backup','validation')) { $pinnedRoster.jobs.coder.PSObject.Properties.Remove('first_vendor_pin') }
        if ($pins -in @('backup','both')) { $pinnedRoster.jobs.coder | Add-Member backup_vendor_pin 'claude' }
        Write-RouterJsonAtomic (Join-Path $script:state 'roster.json') $pinnedRoster
        $approvedHash = (Get-FileHash (Join-Path $script:state 'roster.json')).Hash
        $latestPath = Join-Path $script:state 'roster-proposals/latest.json'
        Write-RouterJsonAtomic $latestPath ([pscustomobject]@{proposal='pending-category.json';report='pending-category.md'})
        $latestHash = (Get-FileHash $latestPath).Hash
        for ($i=1; $i -le 10; $i++) {
            Write-Provenance "pin-prior-$i" 'M01' 1 'gpt-6.1-sol' $true '2026-08-01T12:00:00Z' 'standard' '' 'complex-coding'
            Write-Provenance "pin-recent-$i" 'M01' 1 'gpt-6.1-sol' ($i -le 5) '2026-09-25T12:00:00Z' 'standard' '' 'complex-coding'
        }
        if ($pins -eq 'validation') {
            # Fault injection: the approved roster passes, but the completed swap fails validation.
            Initialize-TestBenchEvidence
            $result = Update-RouterOutcomesLocked -Now $script:now -SourcesPath $script:sources
            $bench = Add-TestBenchEvidence ([pscustomobject]@{gate='pass';raw_gate='pass';better=$pinnedRoster.jobs.coder.backup;tied=$false;shortfall_tasks=0;report_paths=@{markdown='synthetic'};effort_down_qualified=$false})
            $originalValidator = ${function:Test-RouterRoster}
            try {
                function Test-RouterRoster {
                    param([object]$Roster)
                    if (-not $Roster.approved -and $Roster.jobs.coder.first -eq 'claude-opus-5-5') { return 'ROSTER_TEST_REJECTION: completed drift swap' }
                    & $originalValidator -Roster $Roster
                }
                $result.proposal = Complete-RouterDriftBench -Staged $result -BenchResults @{coder=$bench} -Now $script:now
            } finally { ${function:Test-RouterRoster} = $originalValidator }
            Assert-True ($result.requests.Count -eq 1 -and @($result.alerts | Where-Object message -match 'ROSTER_TEST_REJECTION: completed drift swap').Count -eq 1) 'invalid completed drift proposal returns validation alert'
            Send-RouterAlerts -Alerts @($result.alerts) | Out-Null
            Assert-True ((Get-Content (Join-Path $script:state 'deliveries.log') -Raw) -match 'ROSTER_TEST_REJECTION') 'validation error alert delivered through synthetic transport'
            # Repeat through the public entry point so alert propagation cannot be
            # concealed by manually calling the sender above. Only validation is injected.
            Remove-Item -LiteralPath (Join-Path $script:state 'drift-marks.json')
            Remove-Item -LiteralPath (Join-Path $script:state 'deliveries.log')
            $originalCompletion = ${function:Complete-RouterDriftBench}
            $script:validationBenchCalls = 0
            try {
                function Complete-RouterDriftBench {
                    param($Staged, $BenchResults, [datetime]$Now)
                    function Test-RouterRoster {
                        param([object]$Roster)
                        if (-not $Roster.approved -and $Roster.jobs.coder.first -eq 'claude-opus-5-5') { return 'ROSTER_TEST_REJECTION: end-to-end drift swap' }
                        & $originalValidator -Roster $Roster
                    }
                    & $originalCompletion @PSBoundParameters
                }
                # A fresh timestamp gives this validation alert its own delivery key.
                $result = Update-RouterOutcomes -Now ($script:now.AddMinutes(1)) -SourcesPath $script:sources -SendAlerts -BenchInvoker {
                    param($r)
                    $script:validationBenchCalls++
                    Add-TestBenchEvidence ([pscustomobject]@{gate='pass';raw_gate='pass';better=$r.candidate;tied=$false;shortfall_tasks=0;report_paths=@{markdown='synthetic'};effort_down_qualified=$false})
                }
            } finally { ${function:Complete-RouterDriftBench} = $originalCompletion }
            Assert-True ($script:validationBenchCalls -eq 1 -and $result.requests.Count -eq 1 -and @($result.alerts | Where-Object message -match 'ROSTER_TEST_REJECTION: end-to-end drift swap').Count -eq 1) 'public update returns completed-swap validation alert'
            Assert-True ((Get-Content (Join-Path $script:state 'deliveries.log') -Raw) -match 'ROSTER_TEST_REJECTION: end-to-end drift swap') 'public update sends validation alert through synthetic transport'
            Assert-True (-not (Test-Path (Join-Path $script:state 'effort-proposals/coder-standard.json'))) 'rejected public update writes no effort proposal'
        } else {
            $result = Update-RouterOutcomes -Now $script:now -SourcesPath $script:sources -SendAlerts -BenchInvoker { throw 'Pinned jobs must not request a bench' }
            Assert-True ($result.requests.Count -eq 0) "$pins vendor pin prevents bench request"
            Assert-True (@($result.alerts | Where-Object { $_.message -match 'job uses its backup' -and $_.message -match 'no swap proposed, the next research pass decides' }).Count -eq 1) "$pins vendor pin returns backup alert"
            Assert-True ((Get-Content (Join-Path $script:state 'deliveries.log') -Raw) -match 'no swap proposed, the next research pass decides') "$pins vendor pin delivers backup alert"
            $staged = [pscustomobject]@{identity=(ConvertTo-Json $pinnedRoster.jobs -Compress -Depth 30)}
            $completion = Complete-RouterDriftBench -Staged $staged -BenchResults @{coder=[pscustomobject]@{raw_gate='pass';gate='pass';tied=$false;better=$pinnedRoster.jobs.coder.backup}} -Now $script:now
            Assert-True (-not $completion) "$pins vendor pin prevents completion swap"
            $repeat = Update-RouterOutcomes -Now $script:now -SourcesPath $script:sources -BenchInvoker { throw 'Repeated pinned drift must not request a bench' }
            Assert-True ($repeat.requests.Count -eq 0 -and $repeat.alerts.Count -eq 0 -and -not $repeat.proposal) "$pins vendor pin remains protected on repeat update"
        }
        Assert-True (-not $result.proposal -and @(Get-ChildItem (Split-Path $latestPath) -Filter '*-drift.*').Count -eq 0) "$pins drift writes no proposal or report"
        Assert-True ((Get-FileHash $latestPath).Hash -eq $latestHash) "$pins drift preserves pending category latest pointer byte for byte"
        Assert-True ((Get-FileHash (Join-Path $script:state 'roster.json')).Hash -eq $approvedHash) "$pins drift leaves approved roster unchanged"
    }

    $script:state = Join-Path $temp 'exception-state'
    $script:repo = Join-Path $temp 'exception-repo'
    [IO.Directory]::CreateDirectory($script:repo) | Out-Null
    $env:DT_MODEL_ROUTER_STATE = $script:state
    ConvertTo-Json -InputObject @($script:repo) | Set-Content $script:sources
    $exceptionRoster = Get-Content (Join-Path $PSScriptRoot '../../../references/model-router/default-roster.json') -Raw | ConvertFrom-Json -Depth 30
    $exceptionRoster.approved = $true
    $exceptionRoster.approved_at = '2026-11-28T00:00:00Z'
    $exceptionRoster.jobs.coder | Add-Member category_overrides ([pscustomobject]@{'ui-frontend'=[pscustomobject]@{first=[pscustomobject]@{model='gpt-6.2-sol';vendor='codex'}}})
    Write-RouterJsonAtomic (Join-Path $script:state 'roster.json') $exceptionRoster
    foreach ($category in @('complex-coding','ui-frontend')) {
        $model = (Get-RouterEffectiveSlots $exceptionRoster.jobs.coder $category).first
        for ($i=1; $i -le 10; $i++) {
            Write-Provenance "exception-prior-$category-$i" 'M01' 1 $model $true '2026-08-01T12:00:00Z' 'standard' '' $category
            Write-Provenance "exception-recent-$category-$i" 'M01' 1 $model ($i -le 5) '2026-09-25T12:00:00Z' 'standard' '' $category
        }
    }
    # Successful outcomes for the exception model in a category it does not hold
    # must not dilute its UI drift group.
    for ($i=1; $i -le 10; $i++) { Write-Provenance "exception-other-$i" 'M01' 1 'gpt-6.2-sol' $true '2026-09-25T12:00:00Z' 'standard' '' 'complex-coding' }
    $result=Update-RouterOutcomes -Now $script:now -SourcesPath $script:sources -BenchInvoker { throw 'Exception jobs must not request a bench' }
    $marks=@(Read-RouterJsonArray (Join-Path $script:state 'drift-marks.json'))
    Assert-True ($marks.Count -eq 2 -and @($marks | Where-Object { $_.recent_rate -eq 0.5 -and $_.job -eq 'coder' }).Count -eq 2) 'drift groups separate effective holders by model vendor and held categories'
    Assert-True ($result.requests.Count -eq 0 -and -not $result.proposal -and @($result.alerts | Where-Object message -match 'no swap proposed, the next research pass decides').Count -eq 2) 'all holders on exception job alert without bench or swap'
    $staged=[pscustomobject]@{identity=(ConvertTo-Json $exceptionRoster.jobs -Compress -Depth 30)}
    $proposal=Complete-RouterDriftBench -Staged $staged -BenchResults @{coder=[pscustomobject]@{raw_gate='pass';gate='pass';tied=$false;better=$exceptionRoster.jobs.coder.backup}} -Now $script:now
    Assert-True (-not $proposal) 'completion refuses default and exception marks on job with overrides'
    $aliasRoster = $exceptionRoster | ConvertTo-Json -Depth 30 | ConvertFrom-Json -Depth 30
    $aliasRoster.jobs.coder.category_overrides.'ui-frontend' | Add-Member backup ([pscustomobject]@{model='claude-sonnet-5';vendor='claude'})
    Assert-True ((ConvertTo-RouterOutcomeModel 'sonnet' $aliasRoster) -ceq 'claude-sonnet-5') 'alias discovery includes override-only models'
    # Unknown first dispatches must not borrow a verifier verdict from a related
    # attempt/model. Use only disposable ledger state and the locked importer:
    # no provider, benchmark or alert transport is invoked.
    $unknownErrors = [Collections.Generic.List[string]]::new()
    foreach ($case in @('unknown','known-bad','known-good','sticky')) {
        $env:DT_MODEL_ROUTER_STATE = Join-Path $temp "unknown-$case"
        $caseState = Get-RouterStateDir
        $caseSources = Join-Path $caseState 'sources.json'
        [IO.File]::WriteAllText($caseSources, '[]')
        Write-RouterJsonAtomic (Join-Path $caseState 'roster.json') $roster
        $holder = $roster.jobs.'deep-thinker'.first
        $rows = [Collections.Generic.List[object]]::new()
        foreach ($i in 1..10) {
            $rows.Add([pscustomobject]@{key="prior:$i";source='dt-build';attempt=1;pass=$true;model=$holder;category='analysis';lane='claude';at='2026-08-01T12:00:00Z';failure_category=$null})
            $verdict = if ($case -eq 'known-good') { $true } elseif ($case -eq 'known-bad' -or $i -eq 1) { $false } else { $null }
            $rows.Add([pscustomobject]@{key="dispatch:recent-$i";source='dispatch';dispatch_id="recent-$i";logical_task_id="task-$i";attempt=1;pass=$verdict;independent_acceptance=$verdict;model=$holder;category='analysis';lane='claude';at='2026-09-25T12:00:00Z';failure_category=$null;execution_result='success'})
            if ($i -gt 1) {
                # Include a later accepted retry, another model's accepted first
                # attempt, and another model's rejected first attempt.
                $relatedVerdict = $i % 3 -ne 0
                $rows.Add([pscustomobject]@{key="dispatch:related-$i";source='dispatch';dispatch_id="related-$i";logical_task_id="task-$i";attempt=$(if ($i % 3 -eq 1) {2} else {1});pass=$relatedVerdict;independent_acceptance=$relatedVerdict;model='gpt-6.1-sol';category='analysis';lane='codex';at='2026-09-25T13:00:00Z';failure_category=$null;execution_result='success'})
            }
        }
        if ($case -eq 'sticky') { Write-RouterJsonAtomic (Join-Path $caseState 'drift-marks.json') @([pscustomobject]@{model=$holder;job='deep-thinker';marked_at='2026-09-26T12:00:00Z';prior_rate=1.0;recent_rate=0.0}) }
        [IO.File]::WriteAllLines((Join-Path $caseState 'outcomes.jsonl'), [string[]]@($rows | ForEach-Object { $_ | ConvertTo-Json -Compress }))
        $result = Update-RouterOutcomesLocked -Now $script:now -SourcesPath $caseSources
        $marks = @(Read-RouterJsonArray (Join-Path $caseState 'drift-marks.json'))
        $expectedMarks = if ($case -in @('known-bad','sticky')) {1} else {0}
        if ($marks.Count -ne $expectedMarks) { $unknownErrors.Add("${case}: expected $expectedMarks marks, got $($marks.Count)") }
        # Six related rows are known first attempts (three true, three false).
        $expectedTotal = if ($case -in @('unknown','sticky')) {17} else {26}
        $expectedAccepted = if ($case -eq 'known-good') {23} else {13}
        if ($result.first_attempt.total -ne $expectedTotal -or $result.first_attempt.accepted -ne $expectedAccepted) { $unknownErrors.Add("${case}: expected $expectedAccepted/$expectedTotal, got $($result.first_attempt.accepted)/$($result.first_attempt.total)") }
        $persisted = @(Get-Content (Join-Path $caseState 'outcomes.jsonl') | ForEach-Object { $_ | ConvertFrom-Json })
        if ($case -in @('unknown','sticky') -and @($persisted | Where-Object { $_.key -like 'dispatch:recent-*' -and $null -eq $_.pass -and $null -eq $_.independent_acceptance }).Count -ne 9) { $unknownErrors.Add("${case}: unknown evidence changed") }
        if ($case -eq 'known-bad' -and ($marks.Count -ne 1 -or $marks[0].recent_rate -ne 0)) { $unknownErrors.Add('known-bad: ten explicit rejections must flag at zero acceptance') }
    }
    Assert-True ($unknownErrors.Count -eq 0) ('own-dispatch acceptance denominators and sticky drift: ' + ($unknownErrors -join '; '))
    # Like-for-like drift (2026-12-18): a lenient legacy dt-build prior window against a strict
    # dispatch recent window must not read as drift unless the drop is a collapse; within one
    # source the normal 15-point threshold applies.
    foreach ($case in @(
        @{ name='mixed-mild'; priorSource='dt-build'; recentPass=8; expect=0 },
        @{ name='mixed-collapse'; priorSource='dt-build'; recentPass=6; expect=1 },
        @{ name='same-source'; priorSource='dispatch'; recentPass=8; expect=1 })) {
        $env:DT_MODEL_ROUTER_STATE = Join-Path $temp "like-$($case.name)"
        $caseState = Get-RouterStateDir
        $caseSources = Join-Path $caseState 'sources.json'
        [IO.File]::WriteAllText($caseSources, '[]')
        Write-RouterJsonAtomic (Join-Path $caseState 'roster.json') $roster
        $holder = $roster.jobs.'deep-thinker'.first
        $rows = foreach ($i in 1..10) {
            [pscustomobject]@{key="$($case.priorSource):prior-$i";source=$case.priorSource;dispatch_id=$(if ($case.priorSource -eq 'dispatch') {"prior-$i"} else {$null});logical_task_id="ptask-$i";attempt=1;pass=$true;independent_acceptance=$(if ($case.priorSource -eq 'dispatch') {$true} else {$null});model=$holder;category='analysis';lane='claude';at='2026-08-01T12:00:00Z';failure_category=$null;execution_result='success'}
            $ok = $i -le $case.recentPass
            [pscustomobject]@{key="dispatch:recent-$i";source='dispatch';dispatch_id="recent-$i";logical_task_id="task-$i";attempt=1;pass=$ok;independent_acceptance=$ok;model=$holder;category='analysis';lane='claude';at='2026-09-25T12:00:00Z';failure_category=$null;execution_result='success'}
        }
        [IO.File]::WriteAllLines((Join-Path $caseState 'outcomes.jsonl'), [string[]]@($rows | ForEach-Object { $_ | ConvertTo-Json -Compress }))
        $null = Update-RouterOutcomesLocked -Now $script:now -SourcesPath $caseSources
        $marks = @(Read-RouterJsonArray (Join-Path $caseState 'drift-marks.json'))
        Assert-True ($marks.Count -eq $case.expect) "like-for-like drift $($case.name): expected $($case.expect) marks, got $($marks.Count)"
    }
    Write-Output "SUMMARY: $script:passed passed"
} finally { Exit-RouterTestCodexHome $fixtureCodexHome;
    $env:DT_MODEL_ROUTER_STATE = $saved
    $env:DT_MODEL_ROUTER_ALERT_TRANSPORT = $savedTransport
    $env:DT_MODEL_ROUTER_CODEX_SESSIONS = $savedSessions
    Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
}
