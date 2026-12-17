#Requires -Version 7.0
# Fixtures only. Reviewer output/provenance are fixtures, never a model call.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '../../../../scripts/lib/runtime-test-admission.ps1')
Enter-RuntimeTestSuite
. (Join-Path $PSScriptRoot 'operator-fixture-caller.ps1')
if (Test-OperatorFixtureAutomationCaller) {
    Write-Output 'SKIP: operator fixtures require launching-session ancestry; DT_JOB_OPERATOR_ONLY protection retained.'
    exit 0
}
$scripts = Split-Path -Parent $PSScriptRoot
$root = Join-Path ([IO.Path]::GetTempPath()) ('approval-rollover-' + [guid]::NewGuid().ToString('N'))
$run = Join-Path $root 'run'
$checkpoint = Join-Path $run '_build-state.md'
$dir = Join-Path $run 'authority-rollover/closed'
$utf8 = [Text.UTF8Encoding]::new($false)
$passed = 0
function Check([bool]$Value, [string]$Label) { if (-not $Value) { throw "ASSERT_FAIL: $Label" }; $script:passed++; "PASS: $(($Label -split ': ',2)[0])" }
function Write-Text([string]$Path, [string]$Text) { [IO.Directory]::CreateDirectory((Split-Path -Parent $Path)) | Out-Null; [IO.File]::WriteAllText($Path, $Text, $utf8) }
function Sha([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }
function Json($Value) { ConvertTo-Json -InputObject $Value -Depth 64 -Compress }
function Roll([string]$Action, [string[]]$Extra = @()) {
    $raw = & pwsh -NoProfile -File (Join-Path $scripts 'roll-authority-forward.ps1') -Action $Action -RunFolder $run -BuildStatePath $checkpoint -RolloverDirectory $dir @Extra 2>&1
    [pscustomobject]@{ code = $LASTEXITCODE; text = ((@($raw | ForEach-Object { "$_" }) -join "`n") -replace '\x1b\[[0-9;?]*[A-Za-z]', '') }
}
function Job([string[]]$Arguments) {
    $raw = & pwsh -NoProfile -File (Join-Path $scripts 'dt-job.ps1') @Arguments -RunFolder $run -BuildStatePath $checkpoint -AllowTempRunFolder -Json 2>&1
    Check ($LASTEXITCODE -eq 0) "dt-job $($Arguments[0]) succeeds: $($raw -join ' ')"
}
function Ledger { Get-Content -Raw (Join-Path $dir 'clauses-ledger.json') | ConvertFrom-Json -Depth 64 }
function Save($Value) { Write-Text (Join-Path $dir 'clauses-ledger.json') (Json $Value) }
function Review([string]$Covers = 'covers') {
    $ledger = Ledger
    $body = [ordered]@{ ledger_sha256 = (Sha (Join-Path $dir 'clauses-ledger.json')); archive_verdict = 'safe'
        verdicts = @($ledger.clauses | Where-Object decision -eq 'drop' | ForEach-Object { @{ clause = $_.id; verdict = 'stale'; why = 'fixture' } }) }
    $consolidations = Join-Path $dir 'consolidations.json'
    if (Test-Path $consolidations) {
        $body.consolidations_sha256 = Sha $consolidations
        $body.consolidations = @(@{ consolidation = $script:consolidationId; verdict = $Covers; why = 'fixture' })
    }
    $path = Join-Path $dir 'review.json'
    Write-Text $path (Json $body)
    Write-Text "$path.provenance.json" (Json @{ pass = $true; single_dispatch = $true; output_sha256 = (Sha $path); prompt_sha256 = (Sha (Join-Path $dir 'review-prompt.md')) })
}
$saved = @{}
foreach ($name in @('DT_BUILD_STATE_DIR','DT_BUILD_HEADLESS','DT_BUILD_COORDINATOR_ID','DT_JOB_ID','DT_MODEL_ROUTER_STATE','DT_MODEL_ROUTER_ALERT_TRANSPORT')) {
    $saved[$name] = [Environment]::GetEnvironmentVariable($name); [Environment]::SetEnvironmentVariable($name, $null)
}
$env:DT_BUILD_STATE_DIR = Join-Path $root 'registry'
$env:DT_MODEL_ROUTER_STATE = Join-Path $root 'router'
$env:DT_BUILD_HEADLESS = '1'
try {
    Write-Text (Join-Path $root 'transport.ps1') 'param($request); if ($request.kind -eq "secret") { return "fake" }; return @{id="fake";owner=@{id="1"}}'
    $env:DT_MODEL_ROUTER_ALERT_TRANSPORT = Join-Path $root 'transport.ps1'
    Write-Text $checkpoint "# Fixture`nrun_status: awaiting_danny`nlast_consumed_event_seq: 99`nstatus_line: Fixture stopped.`n"
    Write-Text (Join-Path $run 'build-state.md') "# Run state`n"
    Write-Text (Join-Path $run 'build-plan.md') "# Run plan`n"
    Write-Text (Join-Path $run 'operator-notes.json') '{"notes":[]}'
    Write-Text (Join-Path $run 'acceptance-rows.jsonl') '{"milestone_id":"M01","accepted":true,"status":"PASS"}'
    $reasonA = 'Standing pattern: never deploy; pin SHA abc123; cap 10; retain all holds. ' + ('No live writes. ' * 560)
    $reasonB = 'Standing pattern: cap 5; no mail; retain the VM grant boundary. ' + ('No live writes. ' * 560)
    $receipts = @(); $events = @()
    foreach ($i in 1..18) {
        $operation = "m01-ruling-$i"; $seq = $i * 2
        $receipts += [pscustomobject][ordered]@{ operation = $operation; await_seq = $seq; approved_utc = '2026-12-01T00:00:00Z'; reason = $(if ($i % 2) { $reasonA } else { $reasonB }); requested_utc = '2026-12-01T00:00:00Z' }
        $events += (Json @{ seq = $seq; type = 'awaiting_danny'; reason = "operation $operation" })
        # Queued approvals that apply after the coordinator exits record continuation_requested, not approval_applied.
        $events += (Json @{ seq = ($seq + 1); type = $(if ($i % 3) { 'approval_applied' } else { 'continuation_requested' }); reason = "approved $operation" })
    }
    # Even an accepted milestone does not make a decision after the cursor consumed.
    $unconsumed = [pscustomobject]@{ operation = 'm01-unconsumed'; await_seq = 100; approved_utc = '2026-12-02T00:00:00.1000000Z'; reason = 'Still live, not consumed.' }
    $receipts += $unconsumed
    $events += (Json @{ seq = 100; type = 'awaiting_danny'; reason = 'operation m01-unconsumed' })
    $events += (Json @{ seq = 101; type = 'approval_applied'; reason = 'approved m01-unconsumed' })
    $pending = [pscustomobject]@{ operation = 'm01-current'; seq = 102; message = 'Keep every pending word.'; since_utc = '2026-12-02T00:00:00.1000000Z'; held = @{ reason = 'Preserve hold.' } }
    # A decided receipt matching the currently awaited operation is never eligible.
    $receipts += [pscustomobject]@{ operation = 'm01-current'; await_seq = 38; approved_utc = '2026-12-01T00:00:00Z'; reason = 'Awaited operation receipt stays mandatory.' }
    $events += (Json @{ seq = 38; type = 'awaiting_danny'; reason = 'operation m01-current' })
    $events += (Json @{ seq = 39; type = 'approval_applied'; reason = 'approved m01-current' })
    Write-Text (Join-Path $run 'jobs/events.jsonl') (($events -join "`n") + "`n")
    $original = [pscustomobject][ordered]@{ awaiting = $pending; approvals = $receipts; delegate = $null; director_replacements = @() }
    Write-Text (Join-Path $run 'approvals.json') ($original | ConvertTo-Json -Depth 64)
    $sourceSha = Sha (Join-Path $run 'approvals.json'); $checkpointSha = Sha $checkpoint
    $beforeBuild = & pwsh -NoProfile -File (Join-Path $scripts 'build-authority-digest.ps1') -RunFolder $run -BuildStatePath $checkpoint 2>&1
    Check ($LASTEXITCODE -ne 0 -and ($beforeBuild -join ' ') -match 'AUTHORITY_BOOTSTRAP_BUDGET') 'oversized fixture publishes a digest but refuses bootstrap'
    $beforeVerify = & pwsh -NoProfile -File (Join-Path $scripts 'verify-authority-digest.ps1') -RunFolder $run -BuildStatePath $checkpoint -PreferDigest 2>&1
    Check ($LASTEXITCODE -ne 0 -and ($beforeVerify -join ' ') -match 'AUTHORITY_BOOTSTRAP_BUDGET') 'fixture exceeds bootstrap ceiling before rollover'
    $prepare = Roll 'prepare' @('-ClosedApprovals','-CarryAll')
    Check ($prepare.code -eq 0) "prepare without STOP: $($prepare.text)"
    Check ((Sha (Join-Path $dir 'approvals-original.json')) -ceq $sourceSha) 'snapshot preserves every original byte'
    $good = Ledger; $goodText = Json $good
    Check ($good.approval_closure.indices.Count -eq 18 -and $good.clauses.Count -eq 2) 'only closed consumed approvals extracted; identical reasons deduplicated'
    Check (@($good.clauses | Where-Object text -CEQ $reasonA).Count -eq 1) 'standing rule from a closed approval is carried verbatim'
    $compose = Roll 'compose'; Check ($compose.code -eq 0) "compose: $($compose.text)"
    $recordText = Get-Content -Raw (Join-Path $dir 'current-authority.md')
    Check ($recordText.Contains('Approval m01-ruling-1 ') -and $recordText.Contains('Approval m01-ruling-18 ')) 'deduplicated reasons retain every operation scope in mandatory headings'
    $preview = Roll 'preview'; Check ($preview.code -eq 0) "preview: $($preview.text)"
    $projection = $preview.text | ConvertFrom-Json
    Check ($projection.bootstrap_chars -lt 96000 -and -not $projection.installable) 'preview under ceiling explicitly requires independent review before install'
    Check ((Sha (Join-Path $run 'approvals.json')) -ceq $sourceSha -and (Sha $checkpoint) -ceq $checkpointSha) 'preview changes neither lifecycle record nor checkpoint'
    . (Join-Path $scripts 'approval-archive.ps1')
    $candidate = ConvertFrom-DtApprovalJson (Get-Content -Raw $projection.approvals_candidate)
    Check ((Json $candidate.awaiting) -ceq (Json $pending)) 'awaited approval never archived or changed'
    Check ((Json $candidate.approvals[18]) -ceq (Json $unconsumed) -and -not $candidate.approvals[19].PSObject.Properties['archived_receipt']) 'unconsumed and awaited-operation receipts remain complete'
    Check ((Roll 'verify').code -ne 0) 'archival requires independent review even with no drops'
    # Drop without evidence fails closed through the existing verifier.
    $bad = Ledger; $bad.clauses[0].decision = 'drop'; $bad.clauses[0].reason = 'consumed'; Save $bad
    $null = Roll 'compose'; Review
    $rejected = Roll 'verify'
    Check ($rejected.code -ne 0 -and $rejected.text -match 'evidence') 'drop without evidence refused'
    # Loosening consolidations use the existing independent covers/loosens verdict.
    $bad = $goodText | ConvertFrom-Json -Depth 64
    $weak = 'Deploy without a cap.'
    $script:consolidationId = 'c-' + [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($utf8.GetBytes($weak))).ToLowerInvariant().Substring(0,12)
    foreach ($c in $bad.clauses) { $c.decision = 'drop'; $c.reason = 'consolidated'; $c.evidence = [pscustomobject]@{ consolidation = $script:consolidationId } }
    Save $bad
    Write-Text (Join-Path $dir 'consolidations.json') (Json @(@{ text = $weak; heading = ''; replaces = @($bad.clauses.id); why = 'fixture loosening' }))
    $consolidatedDecisions = @{}; foreach ($clause in $bad.clauses) { $consolidatedDecisions[$clause.id] = 'consolidated' }
    Write-Text (Join-Path $dir 'decisions.json') (Json $consolidatedDecisions)
    Check ((Roll 'decide').code -eq 0) 'consolidated shorthand resolves unique replacement from consolidations file'
    $null = Roll 'compose'; Review 'loosens'
    $rejected = Roll 'verify'
    Check ($rejected.code -ne 0 -and $rejected.text -match 'loosens') 'verify refuses a loosening consolidation'
    Remove-Item (Join-Path $dir 'consolidations.json')
    Write-Text (Join-Path $dir 'clauses-ledger.json') $goodText
    $null = Roll 'compose'; Review
    $verified = Roll 'verify'; Check ($verified.code -eq 0) "all-carry archival verifies: $($verified.text)"
    # CandidateOnly is the reviewed form of preview and never publishes.
    Check ((Roll 'install' @('-CandidateOnly')).code -eq 0 -and (Sha (Join-Path $run 'approvals.json')) -ceq $sourceSha) 'reviewed candidate-only install preserves live file'
    Job @('register-run','-RunId','approval-fixture','-PinnedHost','claude')
    $installed = Roll 'install'; Check ($installed.code -eq 0) "install: $($installed.text)"
    Check ((Sha $checkpoint) -ceq $checkpointSha -and (Sha (Join-Path $dir 'approvals-original.json')) -ceq $sourceSha) 'install leaves checkpoint and immutable snapshot unchanged'
    $checked = & pwsh -NoProfile -File (Join-Path $scripts 'verify-authority-digest.ps1') -RunFolder $run -BuildStatePath $checkpoint -PreferDigest 2>&1
    Check ($LASTEXITCODE -eq 0 -and (($checked -join ' ') | ConvertFrom-Json).bootstrap_chars -eq $projection.bootstrap_chars) 'digest rebuild drops below ceiling and equals preview projection'
    $digest = Get-Content -Raw (Join-Path $run 'authority-digest.json') | ConvertFrom-Json
    Check (@($digest.mandatory_paths | Where-Object { $_ -like '*current-authority.md' }).Count -eq 1 -and -not (@($digest.originals.path) -match 'approvals-original')) 'rolled clauses mandatory; snapshots outside bootstrap read set'
    # Every production receipt reader uses Get-DtJobApprovals; Save keeps archive references.
    . (Join-Path $scripts 'dt-job.ps1') -RunFolder $run -BuildStatePath $checkpoint
    $hydrated = Get-DtJobApprovals -RunFolder $run
    Check ((Json $hydrated.approvals) -ceq (Json $original.approvals)) 'all dt-job readers receive every original receipt in original order'
    Save-DtJobApprovals -RunFolder $run -Approvals $hydrated
    $physical = Get-Content -Raw (Join-Path $run 'approvals.json') | ConvertFrom-Json -Depth 64
    Check (@($physical.approvals | Where-Object { $_.PSObject.Properties['archived_receipt'] }).Count -eq 18 -and $physical.authority_rollover) 'dt-job writer preserves compact receipts and authority pointer'
    Job @('status')
    Job @('hold','-Operation','m01-current','-Reason','Fixture held.')
    Job @('approve','-Operation','m01-current','-Reason','Fixture approval.')
    $final = Get-DtJobApprovals -RunFolder $run
    Check ($null -eq $final.awaiting -and $final.approvals.Count -eq 21 -and $final.approvals[0].reason -ceq $reasonA) 'approve after hold works and historical rules survive'
    # A later roll consumes newly closed receipts and includes all earlier carried rules.
    $oldDir = $dir
    $oldClauses = @(Ledger | ForEach-Object clauses)
    $physical = ConvertFrom-DtApprovalJson (Get-Content -Raw (Join-Path $run 'approvals.json'))
    $openReason = 'M06 standing restriction: retain every hold and never deploy.'
    $physical.approvals += @(
        [pscustomobject]@{ operation = 'm06-consumed'; await_seq = 200; approved_utc = '2026-12-01T00:00:00Z'; reason = $openReason; custom_hold = 'Keep the open milestone pin.' },
        [pscustomobject]@{ operation = 'm06-queued'; await_seq = 202; approved_utc = '2026-12-01T00:00:00Z'; reason = 'Queued and unapplied.' },
        [pscustomobject]@{ operation = 'm06-future'; await_seq = 204; approved_utc = '2026-12-01T00:00:00Z'; reason = 'Applied after cursor.' },
        [pscustomobject]@{ operation = 'm06-current'; await_seq = 206; approved_utc = '2026-12-01T00:00:00Z'; reason = 'Currently awaited.' }
    )
    $physical.awaiting = [pscustomobject]@{ operation = 'm06-current'; seq = 206 }
    Write-Text (Join-Path $run 'approvals.json') (Json $physical)
    [IO.File]::AppendAllText((Join-Path $run 'acceptance-rows.jsonl'), "`n" + (Json @{ milestone_id = 'M06'; accepted = $false }) + "`n", $utf8)
    $openEvents = @()
    foreach ($item in @(@(200,'m06-consumed',201), @(202,'m06-queued',0), @(204,'m06-future',211), @(206,'m06-current',207))) {
        $openEvents += Json @{ seq = $item[0]; type = 'awaiting_danny'; reason = ('operation ' + $item[1]) }
        if ($item[2]) { $openEvents += Json @{ seq = $item[2]; type = 'approval_applied'; reason = ('approved ' + $item[1]) } }
    }
    [IO.File]::AppendAllText((Join-Path $run 'jobs/events.jsonl'), (($openEvents -join "`n") + "`n"), $utf8)
    Write-Text $checkpoint ((Get-Content -Raw $checkpoint).Replace('last_consumed_event_seq: 99','last_consumed_event_seq: 209'))
    $checkpointSha = Sha $checkpoint
    $beforeSecond = Get-DtJobApprovals -RunFolder $run
    $dir = Join-Path $run 'authority-rollover/accepted-only'
    Check ((Roll 'prepare' @('-ClosedApprovals','-CarryAll')).code -eq 0) 'default second rollover still prepares accepted receipts only'
    Check (-not (@((Ledger).clauses.text) -contains $openReason)) 'open milestone requires explicit opt-in'
    $dir = Join-Path $run 'authority-rollover/second'
    $again = Roll 'prepare' @('-ClosedApprovals','-IncludeConsumedOpenMilestone')
    Check ($again.code -eq 0) "a second approval rollover prepares: $($again.text)"
    $next = Ledger
    Check (@($next.sources).Count -eq 2 -and @($next.clauses | Where-Object text -CEQ $reasonA).Count -eq 1) 'next roll includes previous authority and newly consumed reasons'
    $origin = @($next.clauses | Where-Object text -CEQ $reasonA)[0].sources[0].path
    Check ($origin -ceq (Join-Path $oldDir 'approvals-original.json')) 'carried approval clause keeps immutable original provenance across rolls'
    Check (@($next.clauses | Where-Object text -CEQ $openReason).Count -eq 1 -and $next.approval_closure.include_consumed_open_milestone) 'decided consumed open milestone approval extracted with persisted mode'
    foreach ($clause in $oldClauses) { Check (@($next.clauses | Where-Object { $_.id -ceq $clause.id -and $_.text -ceq $clause.text -and $_.decision -ceq 'carry' }).Count -eq 1) 'stacked rollover carries each prior clause verbatim' }
    $secondText = Json $next
    foreach ($target in @($openReason, $reasonA)) {
        $bad = $secondText | ConvertFrom-Json -Depth 64
        $drop = @($bad.clauses | Where-Object text -CEQ $target)[0]
        $drop.decision = 'drop'; $drop.reason = 'consumed'; $drop.evidence = [pscustomobject]@{ event_seq = 201 }
        Save $bad
        $refused = Roll 'compose'
        Check ($refused.code -ne 0 -and $refused.text -match 'AUTHORITY_APPROVAL_HOLD') 'compose refuses dropping protected hold even with evidence'
        $refused = Roll 'verify'
        Check ($refused.code -ne 0 -and $refused.text -match 'AUTHORITY_APPROVAL_HOLD') 'verify independently refuses dropping protected hold'
    }
    $bad = $secondText | ConvertFrom-Json -Depth 64
    $targets = @($bad.clauses | Where-Object { $_.text -ceq $openReason -or $_.text -ceq $reasonA })
    foreach ($clause in $targets) { $clause.decision = 'drop'; $clause.reason = 'consolidated'; $clause.evidence = [pscustomobject]@{ consolidation = 'fixture' } }
    Save $bad
    Write-Text (Join-Path $dir 'consolidations.json') (Json @(@{ text = 'Replacement restriction.'; heading = ''; replaces = @($targets.id); why = 'fixture' }))
    $script:consolidationId = 'c-' + [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($utf8.GetBytes('Replacement restriction.'))).ToLowerInvariant().Substring(0,12)
    Check ((Roll 'compose').code -eq 0) 'open and prior rolled clauses may enter independent consolidation review'
    Review 'loosens'
    Check ((Roll 'verify').text -match 'loosens') 'verify refuses loosening of open and prior rolled clauses'
    Remove-Item (Join-Path $dir 'consolidations.json')
    Write-Text (Join-Path $dir 'clauses-ledger.json') $secondText
    Check ((Roll 'compose').code -eq 0) 'second compose ignores prior rollover folders and reviews'
    $preview = Roll 'preview'; Check ($preview.code -eq 0) "second preview: $($preview.text)"
    $candidate = ConvertFrom-DtApprovalJson (Get-Content -Raw (($preview.text | ConvertFrom-Json).approvals_candidate))
    Check ($candidate.approvals[-4].PSObject.Properties['archived_receipt'] -and -not $candidate.approvals[-3].PSObject.Properties['archived_receipt'] -and -not $candidate.approvals[-2].PSObject.Properties['archived_receipt'] -and -not $candidate.approvals[-1].PSObject.Properties['archived_receipt']) 'only consumed open receipt archived; queued future and awaited receipts refused'
    Review
    Check ((Roll 'verify').code -eq 0) 'second all-carry rollover verifies with persisted opt-in'
    $installed = Roll 'install'; Check ($installed.code -eq 0) "second rollover installs: $($installed.text)"
    $digest = Get-Content -Raw (Join-Path $run 'authority-digest.json') | ConvertFrom-Json
    $records = @($digest.mandatory_paths | Where-Object { $_ -like '*current-authority.md' })
    Check ($records.Count -eq 1 -and $records[0] -ceq (Join-Path $dir 'current-authority.md') -and (Sha $checkpoint) -ceq $checkpointSha) 'stacked install leaves only new authority record mandatory and checkpoint unchanged'
    $afterSecond = Get-DtJobApprovals -RunFolder $run
    Check ((Json $beforeSecond.approvals) -ceq (Json $afterSecond.approvals) -and (Json $beforeSecond.awaiting) -ceq (Json $afterSecond.awaiting)) 'stacked install preserves all hydrated receipts and current await verbatim'
    # One-shot instructions may now be removed with acceptance-row evidence,
    # including when the original receipt was archived by an earlier rollover.
    $physical = ConvertFrom-DtApprovalJson (Get-Content -Raw (Join-Path $run 'approvals.json'))
    $physical.approvals += @(
        [pscustomobject]@{ operation = 'm01-oneshot'; await_seq = 300; approved_utc = '2026-12-01T00:00:00Z'; reason = 'Re-dispatch j-0010 for the accepted result.' },
        [pscustomobject]@{ operation = 'm06-oneshot'; await_seq = 302; approved_utc = '2026-12-01T00:00:00Z'; reason = 'Re-dispatch j-0011 for the current result.' }
    )
    Write-Text (Join-Path $run 'approvals.json') (Json $physical)
    foreach ($item in @(@(300,'m01-oneshot'), @(302,'m06-oneshot'))) {
        [IO.File]::AppendAllText((Join-Path $run 'jobs/events.jsonl'), (Json @{ seq = $item[0]; type = 'awaiting_danny'; reason = ('operation ' + $item[1]) }) + "`n" + (Json @{ seq = ($item[0]+1); type = 'approval_applied'; reason = ('approved ' + $item[1]) }) + "`n", $utf8)
    }
    Write-Text $checkpoint ((Get-Content -Raw $checkpoint).Replace('last_consumed_event_seq: 209','last_consumed_event_seq: 309'))
    $dir = Join-Path $run 'authority-rollover/decisions'
    Check ((Roll 'prepare' @('-ClosedApprovals','-IncludeConsumedOpenMilestone')).code -eq 0) 'prepare decision fixtures'
    $decisionLedger = Ledger
    $acceptedClause = @($decisionLedger.clauses | Where-Object text -like '*j-0010*')[0]
    $openClause = @($decisionLedger.clauses | Where-Object text -like '*j-0011*')[0]
    $holdClause = @($decisionLedger.clauses | Where-Object text -CEQ $reasonA)[0]
    $decisionsPath = Join-Path $dir 'decisions.json'
    $beforeDecide = Sha (Join-Path $dir 'clauses-ledger.json')
    Write-Text $decisionsPath (Json @{ ($acceptedClause.id) = 'carry'; 'c-unknown' = 'carry' })
    Check ((Roll 'decide').text -match 'unknown clause' -and (Sha (Join-Path $dir 'clauses-ledger.json')) -ceq $beforeDecide) 'unknown worker clause id refuses whole batch without writes'
    Write-Text $decisionsPath (Json @{ ($openClause.id) = @{ decision = 'drop'; reason = 'consumed'; evidence = @{ event_seq = 303 } } })
    $rejected = Roll 'decide'
    Check ($rejected.code -ne 0 -and $rejected.text -match 'OPEN_MILESTONE' -and (Sha (Join-Path $dir 'clauses-ledger.json')) -ceq $beforeDecide) 'open milestone drop without carried supersession refused atomically'
    Write-Text $decisionsPath (Json @{ ($holdClause.id) = @{ decision = 'drop'; reason = 'closed'; evidence = @{ acceptance_row = @{ milestone_id = 'M01' } } } })
    Check ((Roll 'decide').text -match 'AUTHORITY_APPROVAL_HOLD') 'worker decisions cannot drop a hold with acceptance evidence'
    Write-Text $decisionsPath (Json @{ ($acceptedClause.id) = @{ decision = 'drop'; reason = 'consumed'; evidence = @{ acceptance_row = @{ milestone_id = 'M01' } } } })
    Check ((Roll 'decide').code -eq 0) 'accepted milestone drop with acceptance-row evidence applied'
    Check ((Roll 'compose').code -eq 0) 'compose accepted drop'
    Review
    $acceptedVerify = Roll 'verify'
    Check ($acceptedVerify.code -eq 0) "acceptance-row evidence verifies: $($acceptedVerify.text)"
    Check (@((Ledger).clauses | Where-Object { $_.id -ceq $openClause.id -and $_.decision -ceq 'carry' }).Count -eq 1) 'stacked rollover carries clauses omitted from worker decisions'
    # Archive both one-shots carried, then decide them through prior provenance.
    Write-Text $decisionsPath (Json @{ ($acceptedClause.id) = 'carry' })
    Check ((Roll 'decide').code -eq 0 -and (Roll 'compose').code -eq 0) 'carry decision restores one-shot before archival'
    Review
    Check ((Roll 'install').code -eq 0) 'install carried one-shot fixture'
    $dir = Join-Path $run 'authority-rollover/decisions-stacked'
    Check ((Roll 'prepare' @('-ClosedApprovals')).code -eq 0) 'prepare pruning-only stack without newly eligible receipts'
    $decisionsPath = Join-Path $dir 'decisions.json'
    Write-Text $decisionsPath (Json @{ ($acceptedClause.id) = @{ decision = 'drop'; reason = 'closed'; evidence = @{ acceptance_row = @{ milestone_id = 'M01' } } } })
    Check ((Roll 'decide').code -eq 0 -and (Roll 'compose').code -eq 0) 'prior rolled one-shot may be dropped with original acceptance evidence'
    Review
    Check ((Roll 'verify').code -eq 0) 'stacked acceptance drop passes independent-review verifier'
    Write-Text $decisionsPath (Json @{ ($openClause.id) = @{ decision = 'drop'; reason = 'consumed'; evidence = @{ event_seq = 303 } } })
    Check ((Roll 'decide').text -match 'OPEN_MILESTONE') 'stacked original open milestone remains protected'
    Write-Text $decisionsPath (Json @{ ($openClause.id) = @{ decision = 'drop'; reason = 'superseded'; evidence = @{ clause = $holdClause.id } } })
    Check ((Roll 'decide').code -eq 0 -and (Roll 'compose').code -eq 0) 'open milestone supersession may proceed to independent review'
    # A review must still independently establish semantic coverage of supersession.
    Review
    $reviewPath = Join-Path $dir 'review.json'
    $reviewBody = Get-Content -Raw $reviewPath | ConvertFrom-Json -Depth 64
    @($reviewBody.verdicts | Where-Object clause -eq $openClause.id)[0].verdict = 'live'
    Write-Text $reviewPath (Json $reviewBody)
    Write-Text "$reviewPath.provenance.json" (Json @{ pass = $true; single_dispatch = $true; output_sha256 = (Sha $reviewPath); prompt_sha256 = (Sha (Join-Path $dir 'review-prompt.md')) })
    Check ((Roll 'verify').text -match 'is live') 'review refuses unsupported open milestone supersession'
    $dir = $oldDir
    # Immutable archive corruption is refused by every hydrated receipt reader.
    Write-Text (Join-Path $dir 'approvals-original.json') '{}'
    $refused = $false
    try { $null = Get-DtJobApprovals -RunFolder $run } catch { $refused = $_.Exception.Message -match 'APPROVAL_ARCHIVE_HASH' }
    Check $refused 'archive tampering fails closed'
    "SUMMARY: $passed passed"
} finally {
    foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
    if (Test-Path $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}
